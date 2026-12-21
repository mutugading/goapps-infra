#!/usr/bin/env bash
# Usage: smoke-test.sh <namespace>. Rollout status for every registry app deployed in that env
# + HTTP health via the API-server service proxy. Targets come from services/registry.yaml
# (deployed, apps.<env> set, smoke != false); health = {service, port, path}, port = the
# readiness-probe port (cost services serve /healthz on 809x; finance-worker has no Service).
set -uo pipefail
NS="$1"; ENV="${NS#goapps-}"; fail=0
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1
# shellcheck source=SCRIPTDIR/../lib/yq.sh
. scripts/lib/yq.sh
ensure_yq || exit 1
SEL=".services[] | select(.deployed == true and .apps.$ENV != null and .smoke != false)"
deploys="$(yq -r "$SEL | .deployment" services/registry.yaml)" || exit 1
targets="$(yq -r "$SEL | select(.health != null) | .health.service + \":\" + (.health.port | tostring) + \":\" + .health.path" services/registry.yaml)" || exit 1
[ -n "$deploys" ] || { echo "FAIL no smoke targets for $ENV in services/registry.yaml"; exit 1; }
for d in $deploys; do
  kubectl rollout status "deploy/$d" -n "$NS" --timeout=180s || { echo "FAIL rollout $d"; fail=1; }
done
for t in $targets; do
  IFS=: read -r svc port path <<< "$t"
  if kubectl get --raw "/api/v1/namespaces/$NS/services/$svc:$port/proxy$path" >/dev/null; then echo "OK   health $svc"
  else echo "FAIL health $svc"; fail=1; fi
done
exit $fail
