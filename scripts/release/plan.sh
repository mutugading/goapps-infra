#!/usr/bin/env bash
# Release plan (read-only): what a production release would change, and whether it may run.
# Used by .github/workflows/release-production.yml (job "plan"); safe to run locally.
#
# For every goapps service in services/registry.yaml (deployed, apps.production set,
# goapps_release != false) it compares the production overlay tag with the staging one,
# lists the commits (gh api compare) and the migration files per registry database, and
# decides. Blockers (exit 1):
#   - a tag that is not a bare commit SHA (prod always; staging in mode=release)
#   - a changed oracle/manual-signoff DB without ORACLE_SIGNOFF (URL or TICKET-123)
#   - a changed DB whose engine/executor has no automatic path (clickhouse, executor none)
#   - a .sql dir under services/*/migrations/** or services/*/deploy/oracle-dba at the new
#     staging ref that maps to no registry database (unregistered migrations)
#   - a compare that fails (tag not found in the source repo)
#
# Env in:  MODE=release|sync-only (default release), FORCE=true|false, ORACLE_SIGNOFF,
#          REG (default services/registry.yaml), ORG (default mutugading),
#          GITHUB_OUTPUT / GITHUB_STEP_SUMMARY (default: stdout).
# Outputs: proceed, changed, tags ("svc=tag ..." changed only), apps (prod apps in sync
#          order), verify ("app:job=version ..." for DBs whose hook runs on production),
#          manual_migrate ("setup-script ..." changed DBs without a prod hook yet).
# Needs:   yq v4 (fetched if missing), jq, gh (authenticated; repos are public), git.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# shellcheck source=SCRIPTDIR/../lib/yq.sh
. scripts/lib/yq.sh
ensure_yq

MODE="${MODE:-release}" FORCE="${FORCE:-false}" ORACLE_SIGNOFF="${ORACLE_SIGNOFF:-}"
REG="${REG:-services/registry.yaml}" ORG="${ORG:-mutugading}"
OUT="${GITHUB_OUTPUT:-/dev/stdout}" SUM="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
case "$MODE" in release | sync-only) ;; *) echo "MODE must be release or sync-only" >&2; exit 2 ;; esac
SHA_RE='^[a-f0-9]{7,40}$'
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
blockers=() warnings=() tags=() verify=() manual=() rows=() details=()

block() { blockers+=("$*"); }
warn() { warnings+=("$*"); }
# tag_of <kustomization.yaml> <image>
tag_of() { I="$2" yq -r '.images[]? | select(.name == strenv(I)) | .newTag // ""' "$1"; }

# compare <repo> <base> <head>: writes $tmp/cmp-<repo>-<base>-<head>.{files,commits}; 1 on error.
# The API caps files at 300 (and commits at 250); then fall back to a blobless clone.
compare() {
  local k="$tmp/cmp-$1-$2-$3"
  [ -f "$k.files" ] && return 0
  local j
  j="$(gh api "repos/$ORG/$1/compare/$2...$3" 2>/dev/null)" || return 1
  if [ "$(jq '.files | length' <<< "$j")" -ge 300 ] || [ "$(jq '.total_commits' <<< "$j")" -gt 250 ]; then
    local d; d="$(clone "$1")" || return 1
    git -C "$d" diff --name-status --no-renames "$2" "$3" | awk '{s = ($1 == "D") ? "removed" : "changed"; print s " " $2}' > "$k.files"
    git -C "$d" log --format='%h %s' "$2..$3" > "$k.commits"
  else
    jq -r '.files[] | .status + " " + .filename' <<< "$j" > "$k.files"
    jq -r '.commits[] | .sha[0:7] + " " + (.commit.message | split("\n")[0])' <<< "$j" > "$k.commits"
  fi
}
# tree <repo> <ref>: every file path at ref (cached)
tree() {
  local k="$tmp/tree-$1-$2"
  if [ ! -f "$k" ]; then
    local j; j="$(gh api "repos/$ORG/$1/git/trees/$2?recursive=1" 2>/dev/null)" || return 1
    if [ "$(jq '.truncated' <<< "$j")" = true ]; then
      local d; d="$(clone "$1")" || return 1
      git -C "$d" ls-tree -r --name-only "$2" > "$k"
    else
      jq -r '.tree[] | select(.type == "blob") | .path' <<< "$j" > "$k"
    fi
  fi
  cat "$k"
}
clone() {
  local d="$tmp/git-$1"
  [ -d "$d" ] || git clone -q --filter=blob:none --no-checkout "https://github.com/$ORG/$1.git" "$d" >&2 || return 1
  echo "$d"
}
raw() { gh api -H 'Accept: application/vnd.github.raw' "repos/$ORG/$1/contents/$2?ref=$3" 2>/dev/null; }

SEL='.services[] | select(.deployed == true and .apps.production != null and .goapps_release != false)'
SVCS="$(yq -r "$SEL | .name" "$REG")"
[ -n "$SVCS" ] || { echo "no release services in $REG" >&2; exit 1; }
# every registered migrations dir (deployed or not): "<repo>:<source_dir>/<migrations_path>"
# shellcheck disable=SC2016 # yq variables
REGDIRS=" $(yq -r '.services[] | .repo as $r | .source_dir as $s | .databases[]? | $r + ":" + $s + "/" + .migrations_path' "$REG" | tr '\n' ' ') "
scanned=" "

for svc in $SVCS; do
  S="$svc" yq -o=json "$SEL | select(.name == strenv(S))" "$REG" > "$tmp/svc.json"
  repo="$(jq -r .repo "$tmp/svc.json")" src="$(jq -r .source_dir "$tmp/svc.json")" img="$(jq -r .image "$tmp/svc.json")"
  prd="$(tag_of "services/$svc/overlays/production/kustomization.yaml" "$img")"
  stg="$(tag_of "services/$svc/overlays/staging/kustomization.yaml" "$img")"
  [[ $prd =~ $SHA_RE ]] || block "$svc: production tag '$prd' is not a commit SHA"
  if [[ ! $stg =~ $SHA_RE ]]; then
    [ "$MODE" = sync-only ] || block "$svc: staging tag '$stg' is not a commit SHA"
    rows+=("| $svc | \`$prd\` | \`$stg\` | invalid |"); continue
  fi
  if [ "$prd" = "$stg" ]; then rows+=("| $svc | \`$prd\` | \`$stg\` | — |"); continue; fi
  rows+=("| $svc | \`$prd\` | \`$stg\` | **YES** ([diff](https://github.com/$ORG/$repo/compare/$prd...$stg)) |")
  [ "$MODE" = release ] || continue
  tags+=("$svc=$stg")
  [[ $prd =~ $SHA_RE ]] || continue
  if ! compare "$repo" "$prd" "$stg"; then block "$svc: cannot compare $repo $prd...$stg (tag missing?)"; continue; fi
  k="$tmp/cmp-$repo-$prd-$stg"
  if [ ! -f "$k.shown" ]; then
    touch "$k.shown"
    n="$(wc -l < "$k.commits" | tr -d ' ')"
    details+=("<details><summary>$repo <code>$prd...$stg</code>: $n commit(s)</summary>" "" '```' "$(head -50 "$k.commits")" '```' "</details>" "")
  fi

  # unregistered migration dirs at the new ref (once per repo+ref)
  if [[ $scanned != *" $repo@$stg "* ]]; then
    scanned+="$repo@$stg "
    if paths="$(tree "$repo" "$stg")"; then
      while read -r d; do
        [ -n "$d" ] || continue
        [[ $REGDIRS == *" $repo:$d "* ]] || block "$repo@$stg: $d has .sql migrations but no database in $REG (unregistered)"
      done < <(grep -E '^services/[^/]+/(migrations|deploy/oracle-dba)/.*\.sql$' <<< "$paths" | grep -v '/testdata/' \
                 | xargs -r -n1 dirname | sort -u)
    else
      block "$svc: cannot list $repo@$stg"
    fi
  fi

  # changed files per registry database of this service
  while IFS=$'\t' read -r db engine executor mpath job hooked; do
    dir="$src/$mpath/"
    files="$(awk -v d="$dir" '$1 != "removed" && index($2, d) == 1 && $2 ~ /\.sql$/ && $2 !~ /\/testdata\// {print $2}' "$k.files")"
    [ -n "$files" ] || continue
    details+=("**$db** ($engine, $executor):" "" '```' "$files" '```' "")
    case "$engine/$executor" in
      postgres/presync-hook)
        maxv="$(tree "$repo" "$stg" | awk -v d="$dir" 'index($0, d) == 1' | sed -n 's#.*/0*\([0-9][0-9]*\)_[^/]*\.up\.sql$#\1#p' | sort -n | tail -1)"
        if [ "$hooked" = true ]; then
          verify+=("$(jq -r .apps.production "$tmp/svc.json"):$job=$maxv")
          details+=("$db migrates on production as PreSync hook \`$job\` during the sync; deploy verifies \`MIGRATE_RESULT ok version=$maxv\`." "")
        else
          script="scripts/${svc%-service}-setup.sh"
          manual+=("$script")
          warn "$db: production has no PreSync hook yet: AFTER the deploy job run \`$script goapps-production migrate\` (expect version $maxv)"
        fi
        # shellcheck disable=SC2013 # paths have no spaces
        for f in $(grep '\.up\.sql$' <<< "$files"); do
          body="$(raw "$repo" "$f" "$stg")" || { warn "$f: could not read"; continue; }
          grep -Eiq 'DROP[[:space:]]+(COLUMN|TABLE)|RENAME|ALTER[[:space:]]+COLUMN[^;]*TYPE|SET[[:space:]]+NOT[[:space:]]+NULL' <<< "$body" \
            && warn "$f: contract-type DDL (DROP/RENAME/TYPE/NOT NULL): old pods must still work with it (expand/contract)"
          if grep -Eiq 'CREATE[[:space:]]+(UNIQUE[[:space:]]+)?INDEX' <<< "$body" && ! grep -Eiq 'CONCURRENTLY|CREATE[[:space:]]+TABLE' <<< "$body"; then
            warn "$f: CREATE INDEX without CONCURRENTLY on an existing table (locks writes)"
          fi
        done
        ;;
      oracle/manual-signoff)
        if [[ $ORACLE_SIGNOFF =~ ^(https://[^[:space:]]+|[A-Z]+-[0-9]+)$ ]]; then
          warn "$db: Oracle changes signed off by $ORACLE_SIGNOFF (the DBA runs them; this workflow never connects to Oracle)"
        else
          block "$db: Oracle files changed; re-run with oracle_signoff = DBA ticket (ABC-123) or https:// evidence URL"
        fi
        ;;
      *) block "$db: engine $engine / executor $executor has no automatic path; add a hook Job first" ;;
    esac
  done < <(jq -r '.databases[]? | [.name, .engine, .executor, .migrations_path, (.migrate_job // "-"),
                   ((.hook_envs // []) | index("production") != null | tostring)] | @tsv' "$tmp/svc.json")
done

# sync order: services with a presync-hook DB, then migrated_by dependents, then the rest
apps="$(yq -r "[$SEL] | (map(select(.databases[]?.executor == \"presync-hook\")) | unique_by(.name))
  + map(select(.migrated_by != null)) + map(select(.migrated_by == null and ([.databases[]? | select(.executor == \"presync-hook\")] | length) == 0))
  | .[].apps.production" "$REG" | tr '\n' ' ')"

changed=false; [ ${#tags[@]} -eq 0 ] || changed=true
proceed=true
if [ ${#blockers[@]} -gt 0 ]; then proceed=false
elif [ "$MODE" = release ] && [ "$changed" = false ] && [ "$FORCE" != true ]; then proceed=false; fi

{
  echo "## Release plan ($MODE)"
  echo
  echo "| Service | Production | Staging | Change |"
  echo "|---|---|---|---|"
  printf '%s\n' "${rows[@]}"
  echo
  if [ ${#blockers[@]} -gt 0 ]; then echo "### BLOCKED"; printf -- '- %s\n' "${blockers[@]}"; echo
  elif [ "$proceed" = false ]; then echo "**Nothing to release**: production already runs the staging tags (use force or mode=sync-only to re-sync)."; echo
  else echo "Sync order: \`$apps\`"; echo; fi
  if [ ${#warnings[@]} -gt 0 ]; then echo "### Warnings"; printf -- '- %s\n' "${warnings[@]}"; echo; fi
  if [ ${#details[@]} -gt 0 ]; then echo "### Commits and migrations"; echo; printf '%s\n' "${details[@]}"; fi
} >> "$SUM"

{
  echo "proceed=$proceed"
  echo "changed=$changed"
  echo "tags=${tags[*]:-}"
  echo "apps=$apps"
  echo "verify=${verify[*]:-}"
  echo "manual_migrate=$(printf '%s\n' "${manual[@]:-}" | sort -u | tr '\n' ' ')"
} >> "$OUT"

[ ${#blockers[@]} -eq 0 ] || { printf 'BLOCKED: %s\n' "${blockers[@]}" >&2; exit 1; }
