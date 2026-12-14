#!/usr/bin/env bash
# Gladi lokal Job `payroll-migrate` (T028u, D-66 C(2)) di k8s docker-desktop, sebelum merge + kubeconfig staging.
#
# Alur: build image payroll dari backend (atau pakai IMAGE yang ada) -> muat ke node kind -> namespace
# `payroll-gladi` -> Postgres 18.6 in-cluster + bootstrap.sql -> secret dummy (bentuk template T028s) -> render
# overlays/staging/jobs/migrate dengan namespace/host/sslmode/pullPolicy ditimpa kustomization LOKAL (berkas overlay asli
# tidak disentuh) -> Job dijalankan 2x (idempoten) -> check_ready.sql sebagai payroll_recon -> dump ACL -> hapus namespace.
#
# Pakai:  scripts/local/payroll-migrate-gladi.sh            (build image dari $BACKEND, lalu gladi)
#         SKIP_BUILD=1 scripts/local/payroll-migrate-gladi.sh   (pakai image payroll-service:gladi yang sudah ada)
#         KEEP=1 ...                                         (jangan hapus namespace, untuk inspeksi)
# Keluaran: $OUT (default /tmp/t028u): run{1,2}-{migrate,grants}.log, check_ready.txt, acl-run{1,2}.txt, rendered.yaml.
# Tidak memakai port host atau stack dev docker compose: semua di dalam cluster (Service ClusterIP).
set -euo pipefail

CTX="${KUBE_CONTEXT:-docker-desktop}"
NS="payroll-gladi"
NODE="${KIND_NODE:-desktop-control-plane}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BACKEND="${BACKEND:-$ROOT/../backend}"                      # worktree backend (feat/payroll-fase0-1)
OUT="${OUT:-/tmp/t028u}"
LOCAL_TAG="payroll-service:gladi"
JOB_IMAGE="ghcr.io/mutugading/payroll-service:gladi"        # nama yang dipakai manifest; di-tag lokal, tidak di-pull
PG_IMAGE="postgres:18.6-alpine"                             # sama dengan container payroll-grants di migrate-job.yaml
K="kubectl --context $CTX -n $NS"

[ "$CTX" = "docker-desktop" ] || { echo "refusing: context harus docker-desktop (got $CTX)"; exit 1; }
kubectl config get-contexts -o name | grep -qx "$CTX" || { echo "context $CTX tidak ada"; exit 1; }
docker inspect "$NODE" >/dev/null 2>&1 || { echo "node kind $NODE tidak ada (cluster docker-desktop kind?)"; exit 1; }
[ -d "$BACKEND/services/payroll" ] || { echo "BACKEND=$BACKEND bukan worktree backend payroll"; exit 1; }
mkdir -p "$OUT"; rm -f "$OUT"/*.log "$OUT"/*.txt "$OUT"/rendered.yaml

cleanup() {
  if [ "${KEEP:-0}" = "1" ]; then echo "KEEP=1: namespace $NS dibiarkan"; return; fi
  kubectl --context "$CTX" delete namespace "$NS" --wait=true --timeout=120s >/dev/null 2>&1 || true
  echo "namespace $NS dihapus"
}
trap cleanup EXIT

rnd() { openssl rand -hex 12; }
PW_SUPER=$(rnd); PW_APP=$(rnd); PW_ETL=$(rnd); PW_RECON=$(rnd); PW_MIG=$(rnd)

# ---- 1. image ----
if [ "${SKIP_BUILD:-0}" != "1" ]; then
  echo "== build $LOCAL_TAG"
  docker build -q -t "$LOCAL_TAG" -f "$BACKEND/services/payroll/Dockerfile" "$BACKEND" >/dev/null
fi
docker tag "$LOCAL_TAG" "$JOB_IMAGE"
for img in "$JOB_IMAGE" "$PG_IMAGE"; do
  docker image inspect "$img" >/dev/null 2>&1 || docker pull "$img" >/dev/null
  echo "== muat $img ke $NODE"
  docker save --platform linux/amd64 "$img" | docker exec -i "$NODE" ctr -n k8s.io images import - >/dev/null
done

# artefak dari image (membuktikan Dockerfile membawa berkas yang dibutuhkan Job)
docker run --rm --entrypoint cat "$JOB_IMAGE" /app/deploy/check_ready.sql > "$OUT/check_ready.sql"
EXPECT_VERSION=$(docker run --rm --entrypoint sh "$JOB_IMAGE" -c 'ls /app/migrations' | grep '\.up\.sql$' | sed 's/_.*//' | sort -n | tail -1 | sed 's/^0*//')
echo "== versi migrasi terakhir di image: $EXPECT_VERSION"

# ---- 2. namespace + Postgres ----
kubectl --context "$CTX" get namespace "$NS" >/dev/null 2>&1 && { echo "namespace $NS sudah ada: hapus dulu"; trap - EXIT; exit 1; }
kubectl --context "$CTX" create namespace "$NS" >/dev/null
$K apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: payroll-postgres, labels: {app: payroll-postgres}}
spec:
  containers:
  - name: postgres
    image: $PG_IMAGE
    imagePullPolicy: IfNotPresent
    env:
    - {name: POSTGRES_PASSWORD, value: "$PW_SUPER"}
    volumeMounts: [{name: data, mountPath: /var/lib/postgresql}]
    readinessProbe: {exec: {command: [pg_isready, -U, postgres]}, periodSeconds: 2}
  volumes: [{name: data, emptyDir: {}}]
---
apiVersion: v1
kind: Service
metadata: {name: payroll-postgres}
spec:
  selector: {app: payroll-postgres}
  ports: [{port: 5432, targetPort: 5432}]
EOF
$K wait --for=condition=ready pod/payroll-postgres --timeout=180s >/dev/null
echo "== $($K exec payroll-postgres -- psql -U postgres -XAtc 'select version()' | cut -c1-40)"

# bootstrap.sql: sekali, sebagai superuser (cluster-level, bukan bagian Job)
$K exec -i payroll-postgres -- psql -X -q -U postgres -v ON_ERROR_STOP=1 \
  -v pw_app="$PW_APP" -v pw_etl="$PW_ETL" -v pw_recon="$PW_RECON" -v pw_mig="$PW_MIG" \
  -f - < "$BACKEND/services/payroll/deploy/bootstrap.sql" >/dev/null
echo "== bootstrap.sql selesai"

# ---- 3. secret (nilai dummy; kunci = base/secrets/secrets-template.yaml). Job migrate memakai OWNER_*. ----
# Login migrasi di bootstrap.sql adalah payroll_migrator (otomatis ROLE payroll_owner); template juga mengisi OWNER_USER
# dengan `payroll_migrator` (T028u2; `payroll_owner` NOLOGIN tidak bisa login). OWNER_LOGIN hanya untuk uji override.
$K create secret generic payroll-db-secret \
  --from-literal=APP_USER=payroll_app --from-literal=APP_PASSWORD="$PW_APP" \
  --from-literal=OWNER_USER="${OWNER_LOGIN:-payroll_migrator}" --from-literal=OWNER_PASSWORD="$PW_MIG" \
  --from-literal=ETL_USER=payroll_etl --from-literal=ETL_PASSWORD="$PW_ETL" \
  --from-literal=RO_USER=payroll_recon --from-literal=RO_PASSWORD="$PW_RECON" >/dev/null

# ---- 4. render overlay staging + patch lokal (di luar repo) ----
W=$(mktemp -d)
trap 'rm -rf "$W"; cleanup' EXIT
cat > "$W/kustomization.yaml" <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: $NS
resources:
- $(realpath --relative-to="$W" "$ROOT/services/payroll-service/overlays/staging/jobs/migrate")
patches:
- path: local.yaml
EOF
DBURL="postgres://\$(DATABASE_USER):\$(DATABASE_PASSWORD)@payroll-postgres:5432/payroll_db?sslmode=disable&x-migrations-table=schema_migrations_payroll&options=-c%20lock_timeout%3D10s%20-c%20statement_timeout%3D0"
cat > "$W/local.yaml" <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: payroll-migrate
spec:
  template:
    spec:
      initContainers:
      - name: payroll-migrate
        imagePullPolicy: IfNotPresent
        env:   # urutan USER, PASSWORD, URL wajib: referensi variabel di value hanya diekspansi dari variabel yang sudah didefinisikan
        - {name: DATABASE_USER, valueFrom: {secretKeyRef: {name: payroll-db-secret, key: OWNER_USER}}}
        - {name: DATABASE_PASSWORD, valueFrom: {secretKeyRef: {name: payroll-db-secret, key: OWNER_PASSWORD}}}
        - {name: DATABASE_URL, value: "$DBURL"}
      containers:
      - name: payroll-grants
        env:
        - {name: PGHOST, value: payroll-postgres}
        - {name: PGSSLMODE, value: disable}
EOF
kustomize build "$W" | sed "s|IMAGE_TAG|gladi|" > "$OUT/rendered.yaml"
grep -c 'kind: Job' "$OUT/rendered.yaml" | sed 's/^/== Job di render: /'
# hanya Job migrate yang dijalankan (sync/report/mailer/recon = template per CLI, butuh argumen dan Oracle)
kustomize build "$W" | sed "s|IMAGE_TAG|gladi|" | awk 'BEGIN{RS="---\n"; ORS="---\n"} /name: payroll-migrate\n/ && /kind: Job/ {print}' > "$OUT/migrate-job-rendered.yaml"
[ -s "$OUT/migrate-job-rendered.yaml" ] || { echo "Job payroll-migrate tidak ketemu di render"; exit 1; }

acl_dump() { # <file>
  $K exec payroll-postgres -- psql -X -At -U postgres -d payroll_db -c "
    select 'rel',   n.nspname, c.relname, c.relkind, coalesce(c.relacl::text,'') from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname in ('payroll','payroll_stg') order by 2,3
    " -c "
    select 'col',   n.nspname, c.relname||'.'||a.attname, '', a.attacl::text from pg_attribute a join pg_class c on c.oid=a.attrelid join pg_namespace n on n.oid=c.relnamespace where n.nspname in ('payroll','payroll_stg') and a.attacl is not null order by 2,3
    " -c "
    select 'fn',    n.nspname, p.proname||'('||pg_get_function_identity_arguments(p.oid)||')', '', coalesce(p.proacl::text,'') from pg_proc p join pg_namespace n on n.oid=p.pronamespace where n.nspname in ('payroll','payroll_stg') order by 2,3
    " -c "
    select 'nsp',   nspname, '', '', coalesce(nspacl::text,'') from pg_namespace where nspname in ('payroll','payroll_stg') order by 2
    " -c "
    select 'defacl', coalesce(n.nspname,'*'), pg_get_userbyid(d.defaclrole), d.defaclobjtype::text, d.defaclacl::text from pg_default_acl d left join pg_namespace n on n.oid=d.defaclnamespace order by 2,3,4
    " > "$1"
}

run_job() { # <n>
  local n=$1 pod
  $K delete job payroll-migrate --ignore-not-found --wait=true >/dev/null
  $K apply -f "$OUT/migrate-job-rendered.yaml" >/dev/null
  # ConfigMap payroll-cli-config ikut di jobs/migrate; networkpolicy dan templates tidak di-apply
  echo "== Job payroll-migrate, run $n"
  if ! $K wait --for=condition=complete job/payroll-migrate --timeout=240s >/dev/null 2>&1; then
    echo "Job run $n GAGAL / timeout"; $K get pods -l job-name=payroll-migrate || true
    pod=$($K get pod -l job-name=payroll-migrate -o name | head -1)
    $K logs "$pod" -c payroll-migrate > "$OUT/run$n-migrate.log" 2>&1 || true
    $K logs "$pod" -c payroll-grants > "$OUT/run$n-grants.log" 2>&1 || true
    $K describe "$pod" | tail -30; cat "$OUT/run$n-migrate.log" "$OUT/run$n-grants.log" | tail -30
    exit 1
  fi
  pod=$($K get pod -l job-name=payroll-migrate -o name | head -1)
  $K logs "$pod" -c payroll-migrate > "$OUT/run$n-migrate.log" 2>&1
  $K logs "$pod" -c payroll-grants  > "$OUT/run$n-grants.log" 2>&1
  echo "   migrate: $(tail -1 "$OUT/run$n-migrate.log" | cut -c1-120) | grants: $(wc -l < "$OUT/run$n-grants.log") baris log"
  acl_dump "$OUT/acl-run$n.txt"
}

# ---- 5. Job 2x ----
# ConfigMap + NetworkPolicy (bagian render yang bukan Job) ikut di-apply sekali.
kustomize build "$W" | sed "s|IMAGE_TAG|gladi|" | awk 'BEGIN{RS="---\n"; ORS="---\n"} !/kind: Job/ {print}' | $K apply -f - >/dev/null
run_job 1
run_job 2
if diff -q "$OUT/acl-run1.txt" "$OUT/acl-run2.txt" >/dev/null; then echo "== ACL run1 == run2 (idempoten): $(wc -l < "$OUT/acl-run1.txt") baris"; else echo "== ACL run1 != run2"; diff "$OUT/acl-run1.txt" "$OUT/acl-run2.txt" | head -20; exit 1; fi

# ---- 6. check_ready.sql sebagai payroll_recon (dijalankan dari pod postgres, host Service) ----
$K exec -i payroll-postgres -- env PGPASSWORD="$PW_RECON" psql -X -h payroll-postgres -U payroll_recon -d payroll_db \
  -v ON_ERROR_STOP=1 -v expect_version="$EXPECT_VERSION" -f - < "$OUT/check_ready.sql" > "$OUT/check_ready.txt"
OKN=$(grep -c '^OK' "$OUT/check_ready.txt" || true); FAILN=$(grep -c '^FAIL' "$OUT/check_ready.txt" || true)
echo "== check_ready: OK=$OKN FAIL=$FAILN"
grep -v '^OK' "$OUT/check_ready.txt" || true
[ "$FAILN" = "0" ] || exit 1
echo "== GLADI HIJAU (log di $OUT)"
