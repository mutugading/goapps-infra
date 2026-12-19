#!/usr/bin/env bash
# Render every buildable kustomization and schema-validate it. Prints per-dir result; exits 1 if any failed.
set -uo pipefail
K8S="${K8S_VERSION:-1.34.0}"  # cluster is k3s v1.34.x
CRDS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
fail=0
dirs=$(ls -d base/*/ services/*/base/ services/*/overlays/staging/ services/*/overlays/production/ overlays/staging/ overlays/production/ 2>/dev/null)
for d in $dirs; do
  [ -f "${d}kustomization.yaml" ] || continue
  if out=$(kustomize build "$d" 2>&1 | kubeconform -strict -summary -ignore-missing-schemas \
      -kubernetes-version "$K8S" -schema-location default -schema-location "$CRDS" 2>&1); then
    echo "OK   $d"
  else
    echo "FAIL $d"; echo "$out" | sed 's/^/     /'; fail=1
  fi
done
exit $fail
