#!/usr/bin/env bash
# Guard (public repo + self-hosted runners): no workflow triggered by pull_request* may run
# a job on a self-hosted runner, so fork PR code can never reach the VPS runners.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# shellcheck source=SCRIPTDIR/../lib/yq.sh
. scripts/lib/yq.sh
ensure_yq
fail=0
for f in .github/workflows/*.yml; do
  # `on` may be a string, list or map: any pull_request* key/value in it counts
  yq -o=json -I=0 '.on' "$f" | grep -q '"pull_request' || continue
  bad="$(yq -r '.jobs | to_entries[] | select((.value."runs-on" | tostring) | test("self-hosted")) | .key' "$f")"
  [ -z "$bad" ] || { echo "FAIL $f: pull_request-triggered workflow runs job(s) on self-hosted: $bad"; fail=1; }
done
[ "$fail" = 0 ] && echo "OK   no pull_request workflow uses a self-hosted runner"
exit "$fail"
