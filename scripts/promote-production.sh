#!/usr/bin/env bash
# Promote staging image tags to production overlays (all services at once).
# Prod tags change ONLY through this script; Image Updater is off for prod. The normal path
# is Actions -> "Release production" (release-production.yml), which calls this script.
#
# Usage:
#   ./scripts/promote-production.sh --dry-run   # show table + commits, no writes
#   ./scripts/promote-production.sh             # write newTag into production overlays
#   PROMOTE_TAGS="svc=tag ..." ./scripts/promote-production.sh
#       write exactly these tags (the release plan's), not the current staging ones;
#       services not listed keep their prod tag
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/.."

DRY_RUN=false
case "${1:-}" in
  "") ;;
  --dry-run) DRY_RUN=true ;;
  *) echo "Usage: $0 [--dry-run]" >&2; exit 2 ;;
esac

# shellcheck source=SCRIPTDIR/lib/yq.sh
. scripts/lib/yq.sh
ensure_yq
# Services + source repo come from services/registry.yaml (deployed, with a production app), in file order.
SERVICES=() REPOS=()
while IFS=' ' read -r svc repo; do SERVICES+=("$svc"); REPOS+=("$repo"); done < <(
  yq -r '.services[] | select(.deployed == true and .apps.production != null) | .name + " " + .repo' services/registry.yaml)
((${#SERVICES[@]} > 0)) || { echo "no services in services/registry.yaml" >&2; exit 1; }
ORG=mutugading

# get_tag <kustomization.yaml> <image-name>: newTag of the images[] entry with that name
get_tag() {
  awk -v img="$2" '
    /^images:/ {in_img=1; next}
    in_img && /^[^ -]/ {in_img=0}
    in_img && /^- name:/ {cur=($3==img)}
    in_img && cur && /newTag:/ {gsub(/"/,"",$2); print $2; exit}
  ' "$1"
}

# set_tag <kustomization.yaml> <image-name> <tag>. Quoted: an all-digit short SHA is a YAML number otherwise.
set_tag() {
  local tmp; tmp="$(mktemp)"
  awk -v img="$2" -v tag="$3" '
    /^images:/ {in_img=1}
    in_img && /^[^ -]/ && !/^images:/ {in_img=0}
    in_img && /^- name:/ {cur=($3==img)}
    in_img && cur && /newTag:/ {sub(/newTag:.*/, "newTag: \"" tag "\"")}
    {print}
  ' "$1" > "$tmp" && cat "$tmp" > "$1" && rm -f "$tmp"
}

declare -a CHANGED=()
printf '%-28s %-22s %s\n' SERVICE "PROD -> STAGING" CHANGED
for i in "${!SERVICES[@]}"; do
  svc="${SERVICES[$i]}"
  stg="services/$svc/overlays/staging/kustomization.yaml"
  prd="services/$svc/overlays/production/kustomization.yaml"
  [[ -f $stg && -f $prd ]] || { echo "missing overlay for $svc" >&2; exit 1; }
  img="$(awk '/^- name:/ {print $3; exit}' "$stg")"
  [[ -n $img ]] || { echo "no image in $stg" >&2; exit 1; }
  new="$(get_tag "$stg" "$img")"; old="$(get_tag "$prd" "$img")"
  if [[ -n ${PROMOTE_TAGS:-} ]]; then
    new="$old"
    for kv in $PROMOTE_TAGS; do [[ ${kv%%=*} == "$svc" ]] && new="${kv#*=}"; done
  fi
  [[ $new =~ ^[a-f0-9]{7,40}$ ]] || { echo "invalid staging tag for $svc: '$new'" >&2; exit 1; }
  if [[ $new == "$old" ]]; then flag=no; else flag=YES; CHANGED+=("$svc|$img|$old|$new|${REPOS[$i]}"); fi
  printf '%-28s %-22s %s\n' "$svc" "$old -> $new" "$flag"
done

if ((${#CHANGED[@]} == 0)); then echo "nothing to promote"; exit 0; fi

[[ -n ${PROMOTE_TAGS:-} ]] || for row in "${CHANGED[@]}"; do
  IFS='|' read -r svc img old new repo <<<"$row"
  echo; echo "== $svc ($repo $old...$new)"
  gh api "repos/$ORG/$repo/compare/$old...$new" \
    -q '.commits[] | "\(.sha[0:7]) \(.commit.message | split("\n")[0])"' 2>/dev/null \
    || echo "warn: could not fetch commits for $svc (gh missing/unauthenticated or tag not found)" >&2
done

if $DRY_RUN; then echo; echo "dry-run: no files written"; exit 0; fi

for row in "${CHANGED[@]}"; do
  IFS='|' read -r svc img _ new _ <<<"$row"
  set_tag "services/$svc/overlays/production/kustomization.yaml" "$img" "$new"
done
echo; git diff --stat
[[ -z ${PROMOTE_TAGS:-} ]] || exit 0

cat <<MSG

Next steps:
  git switch -c promote/prod-$(date +%Y%m%d)
  git commit -am "chore(prod): promote staging tags"
  git push -u origin HEAD   # open PR, review, merge
  Then Actions -> "Release production" with mode=sync-only
  (normally just run "Release production" mode=release: it writes, commits and syncs)
MSG
