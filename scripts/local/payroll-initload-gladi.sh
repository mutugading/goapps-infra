#!/usr/bin/env bash
# Gladi kotor initial load (T028i2a, D-68 (1)) di k8s docker-desktop: runbook-golive §1 langkah 2-5, §2, §3 dengan dump
# Oracle terbaru, sebelum staging dan dump 202612 CLOSED tersedia. Bukan bukti ACCEPTANCE L.3 (dump tidak final).
#
# Alur: build image payroll -> muat ke node kind -> ns `payroll-gladi-load` -> Postgres 18.6 in-cluster + bootstrap.sql ->
# secret dummy -> Job payroll-migrate -> check_ready -> data referensi (pengganti API §1 langkah 7: SQL superuser,
# karena Deployment tidak di-rollout di sini) -> skrip initial-load runbook §2.3 DIAMBIL DARI runbook-golive.md
# (placeholder diganti, Job payroll-sync + kubectl cp) -> query §3 diambil dari runbook -> 0 baris DUMMY-D64 ->
# `payroll-recon validate -dump` (Job payroll-recon) -> hapus namespace.
#
# Pakai:  DUMP=/tmp/_spool_t028i2a scripts/local/payroll-initload-gladi.sh
#         SKIP_BUILD=1 ...   (pakai image payroll-service:gladi yang ada)    KEEP=1 ...   (namespace tidak dihapus)
#         SKIP_STEPS="gl-setup" ...   (lewati langkah initial load yang berhenti karena EXCEPTION sumber; hasil tetap MERAH)
#         GL_SETUP_P74=1 ...   (D-114 (3a): flag guard -allow-exceptions -expect-exceptions 4 -allow-exception-match '<P74>'
#                                hanya ke langkah gl-setup; exception lain tetap gagal di kode, hasil boleh HIJAU)
# Keluaran $OUT (default /tmp/t028i2a): migrate.log, check_ready.txt, initial-load.sh (render), initial-load.log,
# postload.txt, dummy.txt, validate.json, durasi.txt. DATA GAJI RIIL: dump hanya disalin ke emptyDir namespace lokal
# (ikut terhapus); keluaran berisi agregat saja. Tidak memakai port host atau stack docker compose.
set -euo pipefail

CTX="${KUBE_CONTEXT:-docker-desktop}"
NS="payroll-gladi-load"
NODE="${KIND_NODE:-desktop-control-plane}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BACKEND="${BACKEND:-$ROOT/../backend}"                      # worktree backend (feat/payroll-fase0-1)
RUNBOOK="$BACKEND/services/payroll/docs/runbook-golive.md"
DUMP="${DUMP:?DUMP=<folder spool berisi DONE.LST>}"
OUT="${OUT:-/tmp/t028i2a}"
LOCAL_TAG="payroll-service:gladi"
JOB_IMAGE="ghcr.io/mutugading/payroll-service:gladi"
PG_IMAGE="postgres:18.6-alpine"
YQ_IMAGE="mikefarah/yq:4.44.3"
YYMM_FROM="${YYMM_FROM:-201712}"
K="kubectl --context $CTX -n $NS"

[ "$CTX" = "docker-desktop" ] || { echo "refusing: context harus docker-desktop (got $CTX)"; exit 1; }
kubectl config get-contexts -o name | grep -qx "$CTX" || { echo "context $CTX tidak ada"; exit 1; }
docker inspect "$NODE" >/dev/null 2>&1 || { echo "node kind $NODE tidak ada"; exit 1; }
[ -f "$RUNBOOK" ] || { echo "runbook tidak ada: $RUNBOOK"; exit 1; }
[ -f "$DUMP/DONE.LST" ] || { echo "$DUMP/DONE.LST tidak ada (spool belum selesai?)"; exit 1; }
mkdir -p "$OUT"; chmod 700 "$OUT"; rm -f "$OUT"/*.log "$OUT"/*.txt "$OUT"/*.json "$OUT"/*.sh "$OUT"/*.yaml

W=$(mktemp -d)
cleanup() {
  rm -rf "$W"
  if [ "${KEEP:-0}" = "1" ]; then echo "KEEP=1: namespace $NS dibiarkan (berisi data gaji: hapus manual)"; return; fi
  kubectl --context "$CTX" delete namespace "$NS" --wait=true --timeout=180s >/dev/null 2>&1 || true
  echo "namespace $NS dihapus"
}
trap cleanup EXIT
T0=$(date +%s)
lap() { echo "$1 $(( $(date +%s) - T0 ))s" >> "$OUT/durasi.txt"; }

rnd() { openssl rand -hex 24; }
PW_SUPER=$(rnd); PW_APP=$(rnd); PW_ETL=$(rnd); PW_RECON=$(rnd); PW_MIG=$(rnd)
psql_su() { $K exec -i payroll-postgres -- psql -X -q -U postgres -d payroll_db -v ON_ERROR_STOP=1 "$@"; }
psql_ro() { $K exec -i payroll-postgres -- env PGPASSWORD="$PW_RECON" psql -X -h payroll-postgres -U payroll_recon -d payroll_db -v ON_ERROR_STOP=1 "$@"; }
yq_w() { docker run --rm -i -v "$W:/w" "$YQ_IMAGE" "$@"; }

# ---- 1. image ----
if [ "${SKIP_BUILD:-0}" != "1" ]; then
  echo "== build $LOCAL_TAG dari $(git -C "$BACKEND" rev-parse --abbrev-ref HEAD)"
  docker build -q -t "$LOCAL_TAG" -f "$BACKEND/services/payroll/Dockerfile" "$BACKEND" >/dev/null
fi
docker tag "$LOCAL_TAG" "$JOB_IMAGE"
for img in "$JOB_IMAGE" "$PG_IMAGE"; do
  docker image inspect "$img" >/dev/null 2>&1 || docker pull "$img" >/dev/null
  docker save --platform linux/amd64 "$img" | docker exec -i "$NODE" ctr -n k8s.io images import - >/dev/null
done
docker image inspect "$YQ_IMAGE" >/dev/null 2>&1 || docker pull -q "$YQ_IMAGE" >/dev/null
docker run --rm --entrypoint cat "$JOB_IMAGE" /app/deploy/check_ready.sql > "$W/check_ready.sql"
EXPECT_VERSION=$(docker run --rm --entrypoint sh "$JOB_IMAGE" -c 'ls /app/migrations' | grep '\.up\.sql$' | sed 's/_.*//' | sort -n | tail -1 | sed 's/^0*//')
echo "== image siap, migrasi terakhir $EXPECT_VERSION"; lap image

# ---- 2. namespace + Postgres + bootstrap (§1 langkah 2) ----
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
    env: [{name: POSTGRES_PASSWORD, value: "$PW_SUPER"}]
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
$K exec -i payroll-postgres -- psql -X -q -U postgres -v ON_ERROR_STOP=1 \
  -v pw_app="$PW_APP" -v pw_etl="$PW_ETL" -v pw_recon="$PW_RECON" -v pw_mig="$PW_MIG" \
  -f - < "$BACKEND/services/payroll/deploy/bootstrap.sql" >/dev/null
echo "== bootstrap.sql selesai"

# ---- 3. secret dummy (kunci = base/secrets/secrets-template.yaml; OWNER_USER = payroll_migrator, T028u2) ----
$K create secret generic payroll-db-secret \
  --from-literal=APP_USER=payroll_app --from-literal=APP_PASSWORD="$PW_APP" \
  --from-literal=OWNER_USER=payroll_migrator --from-literal=OWNER_PASSWORD="$PW_MIG" \
  --from-literal=ETL_USER=payroll_etl --from-literal=ETL_PASSWORD="$PW_ETL" \
  --from-literal=RO_USER=payroll_recon --from-literal=RO_PASSWORD="$PW_RECON" >/dev/null
$K create secret generic payroll-pii-secret --from-literal=PAYROLL_PII_KEY="$(rnd)" --from-literal=PAYROLL_PII_HMAC_KEY="$(rnd)" >/dev/null
$K create secret generic payroll-oracle-sync-secret --from-literal=PAYROLL_SYNC_ORACLE_HOST=none \
  --from-literal=PAYROLL_SYNC_ORACLE_PORT=1521 --from-literal=PAYROLL_SYNC_ORACLE_SERVICE=none \
  --from-literal=PAYROLL_SYNC_ORACLE_USER=none --from-literal=PAYROLL_SYNC_ORACLE_PASSWORD=none >/dev/null

# ---- 4. render overlay staging/jobs/{migrate,templates} + patch lokal (di luar repo) ----
cat > "$W/kustomization.yaml" <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: $NS
resources:
- $(realpath --relative-to="$W" "$ROOT/services/payroll-service/overlays/staging/jobs/migrate")
- $(realpath --relative-to="$W" "$ROOT/services/payroll-service/overlays/staging/jobs/templates")
patches:
- path: local.yaml
- target: {kind: Job}
  patch: |-
    - {op: add, path: /spec/template/spec/containers/0/imagePullPolicy, value: IfNotPresent}
- target: {kind: ConfigMap, name: payroll-cli-config}
  patch: |-
    - {op: replace, path: /data/PG_HOST, value: payroll-postgres}
    - {op: replace, path: /data/PG_SSLMODE, value: disable}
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
        env:
        - {name: DATABASE_USER, valueFrom: {secretKeyRef: {name: payroll-db-secret, key: OWNER_USER}}}
        - {name: DATABASE_PASSWORD, valueFrom: {secretKeyRef: {name: payroll-db-secret, key: OWNER_PASSWORD}}}
        - {name: DATABASE_URL, value: "$DBURL"}
      containers:
      - name: payroll-grants
        env:
        - {name: PGHOST, value: payroll-postgres}
        - {name: PGSSLMODE, value: disable}
EOF
kustomize build "$W" | sed "s|IMAGE_TAG|gladi|" > "$W/rendered.yaml"
job_yaml() { yq_w "select(.kind == \"Job\" and .metadata.name == \"$1\")" < "$W/rendered.yaml"; }
yq_w 'select(.kind != "Job")' < "$W/rendered.yaml" | $K apply -f - >/dev/null

# ---- 5. Job payroll-migrate (§1 langkah 3) + check_ready (§1 langkah 5) ----
job_yaml payroll-migrate | $K apply -f - >/dev/null
if ! $K wait --for=condition=complete job/payroll-migrate --timeout=300s >/dev/null 2>&1; then
  $K logs job/payroll-migrate --all-containers > "$OUT/migrate.log" 2>&1 || true
  echo "Job payroll-migrate GAGAL"; tail -20 "$OUT/migrate.log"; exit 1
fi
$K logs job/payroll-migrate --all-containers > "$OUT/migrate.log" 2>&1
psql_ro -v expect_version="$EXPECT_VERSION" -f - < "$W/check_ready.sql" > "$OUT/check_ready.txt"
FAILN=$(grep -c '^FAIL' "$OUT/check_ready.txt" || true)
echo "== migrate OK; check_ready OK=$(grep -c '^OK' "$OUT/check_ready.txt" || true) FAIL=$FAILN"; lap migrate
[ "$FAILN" = "0" ] || { grep '^FAIL' "$OUT/check_ready.txt"; exit 1; }

# ---- 6. data referensi (§1 langkah 7; di cluster nyata lewat API admin) ----
CID=$(psql_su -At <<'SQL'
INSERT INTO payroll.pyr_currency VALUES ('IDR', 2, -2) ON CONFLICT DO NOTHING;
INSERT INTO payroll.pyr_company (pco_code, pco_name) VALUES ('MGT','Mutu Gading') ON CONFLICT DO NOTHING;
SELECT pco_company_id FROM payroll.pyr_company WHERE pco_code='MGT' \gset
INSERT INTO payroll.pyr_division_ref VALUES (:pco_company_id,'SOLO','Solo'),(:pco_company_id,'JAKARTA','Jakarta') ON CONFLICT DO NOTHING;
SELECT :pco_company_id;
SQL
)
echo "== data referensi: CID=$CID"

# ---- 7. initial load: skrip runbook §2.3 apa adanya, placeholder diisi dari dump ----
rows() { echo $(( $(wc -l < "$DUMP/$1.psv") - 1 )); }
# spool SQL*Plus Windows ber-CRLF: \r dibuang dulu, kalau tidak nama kolom terakhir (DEPT_FIELD_01\r) tidak cocok
N_FX_BOOK=$(awk -F'|' '{sub(/\r$/,"")} NR==1{for(i=1;i<=NF;i++)c[$i]=i;next}
  {f=$c["CER_CONV_FM_CURR_CODE"];t=$c["CER_CONV_TO_CURR_CODE"];r=$c["CER_EXG_RATE_TYPE"];gsub(/ /,"",f);gsub(/ /,"",t);gsub(/ /,"",r)}
  toupper(f)=="IDR"&&toupper(t)=="USD"&&toupper(r)=="B"{n++} END{print n+0}' "$DUMP/FM_EXCHANGE_RATE.psv")
N_DEPT=$(awk -F'|' '{sub(/\r$/,"")} NR==1{for(i=1;i<=NF;i++)c[$i]=i;next}{g=$c["DEPT_FIELD_01"];gsub(/[ \t\r]/,"",g)} g!=""{n++} END{print n+0}' "$DUMP/FM_DEPARTMENT.psv")
sed -n "/^cat > \/tmp\/initial-load.sh <<'EOF'$/,/^EOF$/p" "$RUNBOOK" | sed '1d;$d' | sed \
  -e "s/<CID>/$CID/g" \
  -e "s/<N_MASTER>/$(rows MGT_PAYROLL_COMPNT_MASTER)/; s/<N_TEMPLATE>/$(rows MGT_PAYROLL_COMPNT_TEMPLATE)/" \
  -e "s/<N_EMP>/$(rows MGT_PAYROLL_EMP)/; s/<N_COMPE>/$(rows MGT_PAYROLL_COMPNT_EMP)/" \
  -e "s/<N_ADDITION>/$(rows MGT_PAYROLL_ADDITION)/; s/<N_ABNORMAL>/$(rows MGT_PAYROLL_ABNORMAL_PREMI)/" \
  -e "s/<N_REKAP>/$(rows MGT_PAYROLL_ATT_REKAP)/; s/<N_REKAP_ADD>/$(rows MGT_PAYROLL_ATT_REKAP_ADD)/; s/<N_SCH>/$(rows MGT_PAYROLL_SCH_REKAP)/" \
  -e "s/<N_MAIN>/$(rows MGT_PAYROLL_MAIN)/; s/<N_DETAIL>/$(rows MGT_PAYROLL_DETAIL)/" \
  -e "s/<N_THR_MAIN>/$(rows MGT_THR_MAIN)/; s/<N_THR_DETAIL>/$(rows MGT_THR_DETAIL)/" \
  -e "s/<N_SETUP>/$(rows MGT_PAYROLL_SETUP)/; s/<N_FX_BOOK>/$N_FX_BOOK/; s/<N_DEPT_FIELD01>/$N_DEPT/" \
  > "$W/initial-load.sh"
grep -q 'INITIAL-LOAD-OK' "$W/initial-load.sh" || { echo "blok initial-load.sh tidak ditemukan di runbook §2.3"; exit 1; }
# SKIP_STEPS="gl-setup ..." (gladi saja): buang langkah yang diketahui berhenti karena EXCEPTION data sumber supaya langkah
# sesudahnya tetap teruji. Bukan -allow-exceptions: langkah itu tidak dijalankan sama sekali, dan hasilnya MERAH.
for s in ${SKIP_STEPS:-}; do
  grep -q "^\$S $s " "$W/initial-load.sh" || { echo "SKIP_STEPS: langkah $s tidak ada di skrip runbook"; exit 1; }
  sed -i "/^\$S $s /d" "$W/initial-load.sh"; echo "== SKIP_STEPS: $s dilewati (gladi)"
done
# GL_SETUP_P74=1: cabang (a) D-114 (3) runbook §2.3. Hanya langkah gl-setup yang diberi flag; guard di kode (T028i2c)
# menolak bila exception bukan tepat 4 x teks P74, jadi dump dengan exception lain tetap MERAH.
GL_P74_MSG='komponen POTONGAN 74 (JAKARTA) tanpa peta sysid di pyr_component_legacy_map'
if [ "${GL_SETUP_P74:-0}" = "1" ]; then
  case " ${SKIP_STEPS:-} " in *" gl-setup "*) echo "GL_SETUP_P74=1 dan SKIP_STEPS=gl-setup tidak boleh bersamaan"; exit 1 ;; esac
  [ "$(grep -c "^\$S gl-setup " "$W/initial-load.sh")" = "1" ] || { echo "GL_SETUP_P74: langkah gl-setup tidak tepat satu"; exit 1; }
  sed -i "/^\\\$S gl-setup /s/\$/ -allow-exceptions -expect-exceptions 4 -allow-exception-match '$GL_P74_MSG'/" "$W/initial-load.sh"
  grep -q -- "-allow-exception-match '$GL_P74_MSG'\$" "$W/initial-load.sh" || { echo "GL_SETUP_P74: flag gagal ditambahkan"; exit 1; }
  echo "== GL_SETUP_P74: gl-setup dengan guard D-114 (3a)"
elif [ -n "${GL_SETUP_P74:-}" ] && [ "$GL_SETUP_P74" != "0" ]; then
  echo "GL_SETUP_P74 harus 0 atau 1"; exit 1
fi
if grep -n '<[A-Z_]*>' "$W/initial-load.sh"; then echo "placeholder runbook belum terisi (lihat di atas)"; exit 1; fi
cp "$W/initial-load.sh" "$OUT/initial-load.sh"
# render Job persis seperti runbook (yq: activeDeadlineSeconds, limit memori, command sh -c, args = skrip)
job_yaml payroll-sync | yq_w '.spec.activeDeadlineSeconds = 14400
    | .spec.template.spec.containers[0].resources.limits.memory = "4Gi"
    | .spec.template.spec.containers[0].command = ["/bin/sh","-c"]
    | .spec.template.spec.containers[0].args = [load_str("/w/initial-load.sh")]' > "$W/sync-job.yaml"
$K apply -f "$W/sync-job.yaml" >/dev/null
copy_dump() { # <job>: tunggu pod Running, salin dump (DONE.LST terakhir)
  local pod
  for _ in $(seq 1 90); do
    pod=$($K get pod -l job-name="$1" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    [ -n "$pod" ] && [ "$($K get pod "$pod" -o jsonpath='{.status.phase}')" = Running ] && break
    sleep 2
  done
  [ -n "$pod" ] || { echo "pod $1 tidak jalan"; exit 1; }
  $K exec "$pod" -- mkdir -p /out/dump
  mkdir -p "$W/dump"; find "$DUMP" -maxdepth 1 -name '*.psv' -exec ln -sf {} "$W/dump/" \;
  tar -C "$W/dump" -chf - . | $K exec -i "$pod" -- tar -C /out/dump -xf -
  $K exec "$pod" -- touch /out/dump/DONE.LST
}
copy_dump payroll-sync; lap dump-copied-sync
echo "== initial load berjalan (log: $OUT/initial-load.log)"
$K logs -f job/payroll-sync > "$OUT/initial-load.log" 2>&1 || true
$K wait --for=condition=complete job/payroll-sync --timeout=60s >/dev/null 2>&1 || true
lap initial-load
if ! grep -q '^INITIAL-LOAD-OK' "$OUT/initial-load.log"; then
  echo "INITIAL LOAD GAGAL"; tail -25 "$OUT/initial-load.log"
  $K get pod -l job-name=payroll-sync -o jsonpath='{.items[0].status.containerStatuses[0].state}'; echo; exit 1
fi
$K delete job payroll-sync --wait=true >/dev/null   # emptyDir berisi dump ikut terhapus (runbook §2.3)
echo "== INITIAL-LOAD-OK"

# ---- 8. cek pasca-load §3 (query diambil dari runbook) + DUMMY-D64 ----
sed -n "/<<'SQL'$/,/^SQL$/p" "$RUNBOOK" | sed '1d;$d' | sed "s/<CID>/$CID/g" > "$W/postload.sql"
grep -q 'd65_numerik' "$W/postload.sql" || { echo "blok SQL §3 tidak ditemukan di runbook"; exit 1; }
psql_ro -P pager=off -f - < "$W/postload.sql" > "$OUT/postload.txt"
# DUMMY-D64 (D-68 (1)): jumlah baris ber-created_by/updated_by DUMMY-D64 di semua tabel payroll (harus 0)
TOTAL_DUMMY=$(psql_su -At <<'SQL'
SELECT coalesce(sum((xpath('/row/n/text()', query_to_xml(format(
         'SELECT count(*) AS n FROM payroll.%I WHERE %I = %L', table_name, column_name, 'DUMMY-D64'), false, true, '')))[1]::text::bigint), 0)
  FROM information_schema.columns WHERE table_schema = 'payroll' AND column_name IN ('created_by', 'updated_by');
SQL
)
echo "DUMMY-D64 total=$TOTAL_DUMMY" > "$OUT/dummy.txt"
D65=$(psql_ro -At <<SQL | tail -1
SELECT set_config('app.scopes', '$CID:SOLO,$CID:JAKARTA', false) \\g /dev/null
SELECT count(*) FROM payroll.pyr_salary_head WHERE psh_remarks = '[ETL:SYNTHETIC_MAIN D-35.2]' AND psh_emp_type ~ '^[0-9]+\$';
SQL
)
echo "== pasca-load: $OUT/postload.txt; d65_numerik=$D65; DUMMY-D64=$TOTAL_DUMMY"
YYMM_TO=$(awk -F'|' 'NR>1{print $1}' "$DUMP/MGT_PAYROLL_MAIN.psv" | sort -n | tail -1)

# ---- 9. recon validate -dump (T032b, §3) lewat Job payroll-recon ----
cat > "$W/validate.sh" <<EOF
set -u
until [ -f /out/dump/DONE.LST ]; do sleep 5; done
/app/payroll-recon validate -company $CID -yymm-from $YYMM_FROM -yymm-to $YYMM_TO -dump /out/dump -out /out/validate.json -dsn "\$PAYROLL_RECON_DSN"
rc=\$?
echo "VALIDATE-JSON-BEGIN"; cat /out/validate.json; echo; echo "VALIDATE-JSON-END"
echo "VALIDATE-RC=\$rc"
EOF
job_yaml payroll-recon | yq_w '.spec.activeDeadlineSeconds = 3600
    | .spec.template.spec.containers[0].resources.limits.memory = "4Gi"
    | .spec.template.spec.containers[0].command = ["/bin/sh","-c"]
    | .spec.template.spec.containers[0].args = [load_str("/w/validate.sh")]' | $K apply -f - >/dev/null
copy_dump payroll-recon
$K logs -f job/payroll-recon > "$W/recon.log" 2>&1 || true
lap validate
$K get pod -l job-name=payroll-recon -o jsonpath='{.items[0].status.containerStatuses[0].state}' > "$OUT/recon-state.txt" || true
grep -v '^VALIDATE-JSON\|^{\|^ ' "$W/recon.log" | tail -20 > "$OUT/recon-tail.log" || true   # tanpa JSON; agregat/pesan saja
sed -n '/^VALIDATE-JSON-BEGIN$/,/^VALIDATE-JSON-END$/p' "$W/recon.log" | sed '1d;$d' > "$OUT/validate.json"
VRC=$(sed -n 's/^VALIDATE-RC=//p' "$W/recon.log")
grep -v '^VALIDATE-\|^{' "$W/recon.log" | grep -v '^ ' | tail -5 || true
$K delete job payroll-recon --wait=true >/dev/null

echo "== ringkasan: check_ready FAIL=$FAILN, d65_numerik=$D65, DUMMY-D64=$TOTAL_DUMMY, validate rc=$VRC (periode $YYMM_FROM-$YYMM_TO)"
cat "$OUT/durasi.txt"
if [ "$D65" != "0" ] || [ "$TOTAL_DUMMY" != "0" ] || [ "$VRC" != "0" ] || [ -n "${SKIP_STEPS:-}" ]; then echo "== GLADI MERAH"; exit 1; fi
echo "== GLADI INITIAL LOAD HIJAU (log di $OUT)"
