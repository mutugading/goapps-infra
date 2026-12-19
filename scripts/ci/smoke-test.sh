#!/usr/bin/env bash
# Usage: smoke-test.sh <namespace>. Rollout status for the 7 apps + HTTP health via the API-server service proxy.
set -uo pipefail
NS="$1"; fail=0
for d in finance-service finance-worker finance-cost-orchestrator finance-cost-worker iam-service ppc-service frontend; do
  kubectl rollout status "deploy/$d" -n "$NS" --timeout=180s || { echo "FAIL rollout $d"; fail=1; }
done
# service:port:path (port = readiness-probe port; cost services serve /healthz on 809x; finance-worker has no Service)
for t in finance-service:8080:/healthz iam-service:8081:/healthz ppc-service:8082:/healthz \
         finance-cost-orchestrator:8092:/healthz finance-cost-worker:8093:/healthz frontend:80:/api/health; do
  IFS=: read -r svc port path <<< "$t"
  if kubectl get --raw "/api/v1/namespaces/$NS/services/$svc:$port/proxy$path" >/dev/null; then echo "OK   health $svc"
  else echo "FAIL health $svc"; fail=1; fi
done
exit $fail
