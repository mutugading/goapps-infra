#!/usr/bin/env bash
# Self-check for plan.sh: fixture registry/overlays + a fake `gh` (no network).
# Usage: bash scripts/release/plan_test.sh
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
t="$(mktemp -d)"; trap 'rm -rf "$t"' EXIT
mkdir -p "$t/repo/scripts/release" "$t/repo/scripts/lib" "$t/bin"
cp "$ROOT/scripts/release/plan.sh" "$t/repo/scripts/release/"
cp "$ROOT/scripts/lib/yq.sh" "$t/repo/scripts/lib/"

# fake gh: compare -> files from $FILES; trees -> $TREE; contents -> $BODY
cat > "$t/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"/compare/"*) jq -n --arg f "$FILES" '{total_commits: 1, commits: [{sha: "abcdef1234", commit: {message: "feat: x"}}],
                   files: [$f | split(" ")[] | select(. != "") | {status: "added", filename: .}]}' ;;
  *"/git/trees/"*) jq -n --arg t "$TREE" '{truncated: false, tree: [$t | split(" ")[] | select(. != "") | {type: "blob", path: .}]}' ;;
  *"/contents/"*) printf '%s\n' "$BODY" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$t/bin/gh"

reg() {
  cat > "$t/repo/services/registry.yaml" <<'EOF'
version: 1
services:
  - name: api
    repo: be
    source_dir: services/api
    image: img/api
    deployed: true
    apps: {staging: api-staging, production: api-production}
    databases:
      - {name: api_db, engine: postgres, executor: presync-hook, migrate_job: api-migrate, migrations_path: migrations/postgres, hook_envs: [staging, production]}
      - {name: erp, engine: oracle, executor: manual-signoff, migrations_path: deploy/oracle-dba}
  - name: worker
    repo: be
    source_dir: services/api
    image: img/api
    deployed: true
    migrated_by: api
    apps: {staging: worker-staging, production: worker-production}
  - name: pay
    repo: be
    source_dir: services/pay
    image: img/pay
    deployed: false
    apps: {staging: null, production: null}
    databases:
      - {name: pay_db, engine: postgres, executor: presync-hook, migrate_job: pay-migrate, migrations_path: migrations/postgres}
EOF
}
ov() { # ov <svc> <env> <image> <tag>
  mkdir -p "$t/repo/services/$1/overlays/$2"
  printf 'images:\n- name: %s\n  newTag: %s\n' "$3" "$4" > "$t/repo/services/$1/overlays/$2/kustomization.yaml"
}
fail=0
# run <name> <want-rc> <grep-in-summary-or-output> ; env: STG, FILES, TREE, ORACLE_SIGNOFF
run() {
  rm -rf "$t/repo/services"; mkdir -p "$t/repo/services"; reg
  ov api production img/api aaaaaaa; ov api staging img/api "$STG"
  ov worker production img/api aaaaaaa; ov worker staging img/api "$STG"
  ov pay production img/pay latest; ov pay staging img/pay latest
  local rc=0 out
  out="$(PATH="$t/bin:$PATH" GITHUB_OUTPUT=/dev/stdout GITHUB_STEP_SUMMARY=/dev/stdout bash "$t/repo/scripts/release/plan.sh" 2>&1)" || rc=$?
  if [ "$rc" = "$2" ] && grep -qF -- "$3" <<< "$out"; then echo "ok   $1"
  else echo "FAIL $1 (rc=$rc want $2, missing '$3')"; printf "     %s\n" "$out"; fail=1; fi
}
M=services/api/migrations/postgres
STG=aaaaaaa FILES="" TREE="" BODY="" ORACLE_SIGNOFF="" run "no change -> proceed=false, no blocker" 0 "proceed=false"
STG=bbbbbbb FILES="$M/20260101000002_x.up.sql $M/20260101000002_x.down.sql" \
  TREE="$M/20260101000001_a.up.sql $M/20260101000002_x.up.sql" BODY="ALTER TABLE t ADD COLUMN c int;" \
  run "postgres migration -> verify expected max version" 0 "verify=api-production:api-migrate=20260101000002"
STG=bbbbbbb FILES="$M/20260101000002_x.up.sql" TREE="$M/20260101000002_x.up.sql" BODY="" \
  run "hooked DB -> plan says PreSync hook, no manual step" 0 "migrates on production as PreSync hook"
STG=bbbbbbb FILES="$M/1_x.up.sql" TREE="$M/1_x.up.sql" BODY="ALTER TABLE t DROP COLUMN c;" \
  run "contract DDL -> warning" 0 "contract-type DDL"
STG=bbbbbbb FILES="services/api/deploy/oracle-dba/G-1.sql" TREE="services/api/deploy/oracle-dba/G-1.sql" BODY="" \
  run "oracle without sign-off -> blocked" 1 "Oracle files changed"
STG=bbbbbbb FILES="services/api/deploy/oracle-dba/G-1.sql" TREE="services/api/deploy/oracle-dba/G-1.sql" BODY="" ORACLE_SIGNOFF=DBA-42 \
  run "oracle with sign-off -> proceed" 0 "proceed=true"
STG=bbbbbbb FILES="services/api/migrations/clickhouse/1_x.up.sql" TREE="services/api/migrations/clickhouse/1_x.up.sql" BODY="" \
  run "unregistered clickhouse dir -> blocked" 1 "services/api/migrations/clickhouse has .sql migrations but no database"
STG=latest FILES="" TREE="" BODY="" run "staging tag latest -> blocked" 1 "staging tag 'latest' is not a commit SHA"
STG=bbbbbbb FILES="" TREE="$M/1_a.up.sql services/pay/migrations/postgres/1_p.up.sql" BODY="" \
  run "payroll deployed:false with latest tag -> not blocking" 0 "proceed=true"
exit $fail
