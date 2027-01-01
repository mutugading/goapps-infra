#!/usr/bin/env bash
# IAM Setup Script — runs migration + seed for a given namespace.
# Automatically uses the same image tag as the running iam-service deployment.
#
# Since release P4 a normal release migrates staging AND production through the ArgoCD
# PreSync hook (services/registry.yaml hook_envs): do NOT run `migrate` here for a release.
# Kept for seed, backfill and emergency/manual migrations (docs/runbooks/release-production.md).
#
# Usage:
#   ./scripts/iam-setup.sh <namespace> [action]
#
# Examples:
#   ./scripts/iam-setup.sh goapps-staging          # migrate + seed
#   ./scripts/iam-setup.sh goapps-production        # migrate + seed
#   ./scripts/iam-setup.sh goapps-staging migrate   # migrate only
#   ./scripts/iam-setup.sh goapps-production seed   # seed only
#
# Prerequisites:
#   - iam-service deployment must be running in the target namespace
#   - For custom admin credentials, create iam-seed-secret first (see seed-job.yaml)

set -euo pipefail

NAMESPACE="${1:?Usage: $0 <namespace> [migrate|seed]}"
ACTION="${2:-all}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/db-guard.sh
source "$SCRIPT_DIR/lib/db-guard.sh"
# shellcheck source=lib/render-job.sh
source "$SCRIPT_DIR/lib/render-job.sh"
BASE_DIR="$SCRIPT_DIR/../services/iam-service/base"

# Get image tag from running deployment
IMAGE_TAG=$(kubectl get deployment iam-service -n "$NAMESPACE" \
  -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null | grep -oP ':\K.*$')

if [ -z "$IMAGE_TAG" ]; then
  echo "ERROR: Could not find iam-service deployment in namespace '$NAMESPACE'"
  echo "       Make sure iam-service is deployed and ArgoCD has synced."
  exit 1
fi

echo "==> Namespace: $NAMESPACE"
echo "==> Image tag: $IMAGE_TAG"
echo ""

run_job() {
  local job_name="$1"
  local job_file="$2"
  local component="$3"
  local timeout="${4:-120s}"
  local is_migrate=0
  [ "$component" = "migration" ] && is_migrate=1
  if [ "$is_migrate" = "1" ]; then
    guard_no_backup_running || exit 1
    timeout="${4:-300s}"
  fi

  echo "==> Deleting old $job_name job (if exists)..."
  kubectl delete job "$job_name" -n "$NAMESPACE" --ignore-not-found

  echo "==> Applying $job_name job..."
  render_job "iam-service" "$job_name" "$job_file" | sed "s|IMAGE_TAG|$IMAGE_TAG|" | kubectl apply -n "$NAMESPACE" -f -

  echo "==> Waiting for $job_name to start..."
  kubectl wait --for=condition=Ready pod -l "component=$component" \
    -n "$NAMESPACE" --timeout=60s 2>/dev/null || true

  echo "==> Logs for $job_name:"
  echo "---"
  kubectl wait --for=condition=complete job/"$job_name" -n "$NAMESPACE" --timeout="$timeout" &
  local wait_pid=$!
  sleep 2
  kubectl logs -f "job/$job_name" -n "$NAMESPACE" 2>/dev/null || true
  wait $wait_pid 2>/dev/null

  # Check job status
  local succeeded
  succeeded=$(kubectl get job "$job_name" -n "$NAMESPACE" -o jsonpath='{.status.succeeded}' 2>/dev/null)
  if [ "$succeeded" = "1" ]; then
    echo "==> $job_name: SUCCESS"
  else
    echo "==> $job_name: FAILED"
    echo "    Check: kubectl describe job $job_name -n $NAMESPACE"
    if [ "$is_migrate" = "1" ]; then
      migrate_failure_diagnostics "$job_name" "iam" "$NAMESPACE"
    fi
    exit 1
  fi
  echo ""
}

case "$ACTION" in
  migrate)
    run_job "iam-migrate" "$BASE_DIR/hooks/migrate-job.yaml" "migration"
    ;;
  seed)
    run_job "iam-seed" "$BASE_DIR/seed-job.yaml" "seeder"
    ;;
  all)
    run_job "iam-migrate" "$BASE_DIR/hooks/migrate-job.yaml" "migration"
    run_job "iam-seed" "$BASE_DIR/seed-job.yaml" "seeder"
    ;;
  *)
    echo "Unknown action: $ACTION"
    echo "Usage: $0 <namespace> [migrate|seed]"
    exit 1
    ;;
esac

echo "==> Done!"
