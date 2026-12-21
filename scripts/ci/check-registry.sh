#!/usr/bin/env bash
# Guard: services/registry.yaml matches what is actually deployed.
# Fails when, for any env (staging, production):
#   - a deployed service's apps.<env> has no argocd/apps/<env>/*.yaml with that metadata.name
#     and source path services/<name>/overlays/<env>, or its overlay is missing / does not build;
#   - an ArgoCD app in argocd/apps/<env>/ (not infra-*, not ALLOW) is missing from the registry;
#   - a presync-hook DB has no Job <migrate_job>: in the rendered app overlay with the
#     argocd.argoproj.io/hook: PreSync annotation when <env> is in hook_envs, otherwise in
#     overlays/<env>/jobs (manual *-setup.sh path);
#   - a rendered RollingUpdate Deployment has maxUnavailable != 0 (Recreate = singleton, allowed).
# With BACKEND_DIR=<goapps-backend checkout>, also fails when a backend services/<dir>/migrations
# has no registry entry with that source_dir.
#
# Usage: scripts/ci/check-registry.sh   (needs kustomize; yq is fetched if missing)
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
# shellcheck source=SCRIPTDIR/../lib/yq.sh
. scripts/lib/yq.sh
ensure_yq

REG=services/registry.yaml
ALLOW=" mutugading-web-production "  # in argocd/apps but deliberately not released (own cutover)
errs=0
err() { echo "FAIL $*"; errs=$((errs + 1)); }

[ "$(yq -r '.version' "$REG")" = 1 ] || err "$REG: version must be 1"
dups="$(yq -r '.services[].name' "$REG" | sort | uniq -d)"
[ -z "$dups" ] || err "$REG: duplicate names: $dups"

for env in staging production; do
  # name -> source path of every Application in argocd/apps/<env>
  apps="$(yq -N -r 'select(.kind == "Application") | .metadata.name + " " + .spec.source.path' argocd/apps/"$env"/*.yaml)"
  reg_apps=" $(yq -r ".services[] | select(.deployed == true) | .apps.$env // \"\"" "$REG" | tr '\n' ' ') "

  while read -r app _; do
    [[ $app == infra-* || $ALLOW == *" $app "* || $reg_apps == *" $app "* ]] || err "$env: app $app not in $REG"
  done <<< "$apps"

  while read -r svc app; do
    [ -n "$app" ] || continue
    ov="services/$svc/overlays/$env"
    grep -qx "$app $ov" <<< "$apps" || err "$env: $svc: no Application $app with path $ov"
    out="$(kustomize build "$ov" 2>&1)" || { err "$env: $svc: kustomize build $ov: $out"; continue; }

    bad="$(yq -N -r 'select(.kind == "Deployment" and (.spec.strategy.type // "RollingUpdate") == "RollingUpdate"
                  and (.spec.strategy.rollingUpdate.maxUnavailable // "25%") != 0) | .metadata.name' <<< "$out")"
    [ -z "$bad" ] || err "$env: $svc: Deployment(s) with maxUnavailable != 0: $bad"

    while read -r job hook; do
      [ -n "$job" ] || continue
      if [ "$hook" = true ]; then
        n="$(J="$job" yq -N -r 'select(.kind == "Job" and .metadata.name == strenv(J)
               and .metadata.annotations["argocd.argoproj.io/hook"] == "PreSync") | .metadata.name' <<< "$out")"
        [ -n "$n" ] || err "$env: $svc: no PreSync hook Job $job in $ov"
      else
        jout="$(kustomize build --load-restrictor LoadRestrictionsNone "$ov/jobs" 2>&1)" \
          || { err "$env: $svc: kustomize build $ov/jobs: $jout"; continue; }
        n="$(J="$job" yq -N -r 'select(.kind == "Job" and .metadata.name == strenv(J)) | .metadata.name' <<< "$jout")"
        [ -n "$n" ] || err "$env: $svc: no Job $job in $ov/jobs"
      fi
    done < <(S="$svc" E="$env" yq -r '.services[] | select(.name == strenv(S)) | .databases[]?
               | select(.executor == "presync-hook")
               | .migrate_job + " " + ([.hook_envs[]? | select(. == strenv(E))] | length > 0 | tostring)' "$REG")
  done < <(yq -r ".services[] | select(.deployed == true) | .name + \" \" + (.apps.$env // \"\")" "$REG")
done

if [ -n "${BACKEND_DIR:-}" ]; then
  dirs=" $(yq -r '.services[] | select(.repo == "goapps-backend") | .source_dir' "$REG" | tr '\n' ' ') "
  for m in "$BACKEND_DIR"/services/*/migrations; do
    [ -d "$m" ] || continue
    d="${m#"$BACKEND_DIR"/}"; d="${d%/migrations}"
    [[ $dirs == *" $d "* ]] || err "backend: $d has migrations but no entry in $REG"
  done
fi

if [ "$errs" -gt 0 ]; then echo "$errs registry error(s)"; exit 1; fi
echo "OK   $REG consistent with argocd/apps and service overlays"
