#!/usr/bin/env bash
# Release deploy: write the planned prod tags, commit + push them to main, sync the prod
# ArgoCD apps one by one in plan order, verify each PreSync migrate result against the plan
# right after its app syncs (before dependents roll), smoke test.
# Run by release-production.yml job "deploy" (self-hosted production runner, environment
# production, after the approval). Rerun-safe: an unchanged tree skips the commit, and a
# sync of an already-synced app is a no-op.
#
# Env in:  MODE=release|sync-only, TAGS ("svc=tag ..."), APPS (prod apps in order),
#          VERIFY ("app:job=version ..." from the plan; DBs migrated by a prod PreSync hook),
#          MANUAL_MIGRATE ("scripts/x-setup.sh ..." changed DBs without a prod hook: fallback),
#          ARGOCD_AUTH_TOKEN (goes to argocd on stdin, never in argv),
#          RUN_URL, PLAN_SHA, DISPATCHED_BY (commit trailers), GITHUB_STEP_SUMMARY.
# The checkout must carry push credentials for main (the release App token).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
NS=goapps-production
SUM="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
: "${MODE:?}" "${APPS:?}" "${ARGOCD_AUTH_TOKEN:?}"
say() { echo "$*"; echo "$*" >> "$SUM"; }
echo "## Deploy ($MODE)" >> "$SUM"

# 1. tags -> main (release only)
if [ "$MODE" = release ] && [ -z "${TAGS:-}" ]; then
  # force=true with nothing to promote: the plan sends no tags; re-sync prod as it is on main
  say "- no tag changes (force): nothing to commit, re-syncing main"
elif [ "$MODE" = release ]; then
  for i in 1 2 3; do
    git fetch -q origin main && git reset -q --hard origin/main
    PROMOTE_TAGS="$TAGS" bash scripts/promote-production.sh
    if git diff --quiet; then say "- tags already on main (rerun): no commit"; break; fi
    git commit -q -am "chore(prod): release ${TAGS// /, }" \
      -m "Release-Run: ${RUN_URL:-local}
Plan-Sha: ${PLAN_SHA:-none}
Dispatched-By: ${DISPATCHED_BY:-local}"
    if git push -q origin HEAD:main; then say "- pushed $(git rev-parse --short HEAD) to main"; break; fi
    [ "$i" = 3 ] && { echo "push to main failed 3 times" >&2; exit 1; }
    echo "push rejected (main moved?), retrying"; sleep 5
  done
fi
DEPLOY_SHA="$(git rev-parse HEAD)"
say "- deploy revision \`$DEPLOY_SHA\`"

# verify <app>: the PreSync hook log of every planned DB of <app> must say
# `MIGRATE_RESULT ok version=<planned max>`. A failed hook already fails the sync; this
# catches a wrong version, `skip` (DB ahead) or a missing line. Stops before dependents.
verify() {
  local kv job want res
  for kv in ${VERIFY:-}; do
    [ "${kv%%:*}" = "$1" ] || continue
    kv="${kv#*:}" job="${kv%%=*}" want="${kv#*=}"
    res="$(kubectl logs "job/$job" -n "$NS" 2>/dev/null | grep '^MIGRATE_RESULT' | tail -1 || true)"
    case "$res" in
      "MIGRATE_RESULT ok version=$want "*) say "- OK   $job: $res" ;;
      "MIGRATE_RESULT skip "*) if [ "$MODE" = sync-only ]; then say "- OK   $job: $res"; else say "- FAIL $job: $res (later apps not synced)"; exit 1; fi ;;
      *) say "- FAIL $job: expected ok version=$want, got '${res:-no MIGRATE_RESULT}' (later apps not synced)"; exit 1 ;;
    esac
  done
}

# 2. sync + wait each app in plan order, then verify its migrate hook; stop at the first
#    failure (dependents untouched)
POD="$(kubectl get pods -n argocd -l app.kubernetes.io/name=argocd-server -o jsonpath='{.items[0].metadata.name}')"
[ -n "$POD" ] || { echo "no argocd-server pod" >&2; exit 1; }
for app in $APPS; do
  echo "::group::sync $app"
  # shellcheck disable=SC2016 # $1/$2 expand in the pod
  if printf '%s\n' "$ARGOCD_AUTH_TOKEN" | kubectl exec -i -n argocd "$POD" -- sh -c '
      read -r ARGOCD_AUTH_TOKEN; export ARGOCD_AUTH_TOKEN
      o="--server localhost:8080 --plaintext"
      argocd app get "$1" $o --hard-refresh >/dev/null &&
      argocd app sync "$1" $o --revision "$2" --prune --timeout 1200 &&
      argocd app wait "$1" $o --timeout 600' sh "$app" "$DEPLOY_SHA"; then
    echo "::endgroup::"; say "- OK   $app"
  else
    echo "::endgroup::"; say "- FAIL $app (later apps not synced)"; exit 1
  fi
  verify "$app"
done

# 3. smoke
if out="$(bash scripts/ci/smoke-test.sh "$NS" 2>&1)"; then rc=0; else rc=$?; fi
echo "$out"; { echo '```'; echo "$out"; echo '```'; } >> "$SUM"
[ "$rc" = 0 ] || exit "$rc"

# a changed DB without a prod hook (plan warning): the release migrates nothing for it
if [ -n "${MANUAL_MIGRATE:-}" ] && [ -n "${MANUAL_MIGRATE// /}" ]; then
  say ""
  say "### ACTION: run these production migrations now (no PreSync hook on production for them)"
  for s in $MANUAL_MIGRATE; do say "- \`$s $NS migrate\`"; done
fi
