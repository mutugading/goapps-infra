#!/usr/bin/env bash
# Usage: render-prod-diff.sh <base-sha> ; renders production overlays at base vs HEAD into $GITHUB_STEP_SUMMARY.
set -uo pipefail
BASE="$1"; OUT="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
tmp=$(mktemp -d); git worktree add -q --detach "$tmp/base" "$BASE"
res="$tmp/res.md"; : > "$res"
for d in services/*/overlays/production; do
  a=$(cd "$tmp/base" && kustomize build "$d" 2>&1 || true)   # missing at base => error text => shows as added
  b=$(kustomize build "$d" 2>&1 || true)
  df=$(diff -u <(echo "$a") <(echo "$b") | tail -n +3)
  [ -n "$df" ] && printf '### %s\n```diff\n%s\n```\n' "$d" "$df" >> "$res"
done
{ echo "## Production render diff"; if [ -s "$res" ]; then head -c 60000 "$res"; if [ "$(wc -c < "$res")" -gt 60000 ]; then echo "... truncated"; fi; else echo "No rendered production changes."; fi; } >> "$OUT"
