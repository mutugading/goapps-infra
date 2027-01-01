#!/usr/bin/env bash
# Gladi kotor initial load (T028i2a, D-68 (1)) di k8s docker-desktop: runbook-golive §1 langkah 2-5, §2, §3 dengan dump
# Oracle terbaru, sebelum staging dan dump 202612 CLOSED tersedia. Bukan bukti ACCEPTANCE L.3 (dump tidak final).
#
# Alur: build image payroll -> muat ke node kind -> ns `payroll-gladi-load` -> Postgres 18.6 in-cluster + bootstrap.sql ->
# secret dummy -> Job payroll-migrate -> check_ready -> data referensi (pengganti API §1 langkah 7: SQL superuser,
# karena Deployment tidak di-rollout di sini; 2 user scope sintetis gladi-maker/gladi-checker) -> daftar MB lewat
# `payroll-admin dept-cost-group add/approve` (§1 langkah 7b, D-133 (2)) -> skrip initial-load runbook §2.3 DIAMBIL DARI
# runbook-golive.md (placeholder diganti, Job payroll-sync + kubectl cp; akun GL dari `sync gl-seed`, D-133 (3)) -> query §2.4
# (d)(e) dan §3 diambil dari runbook -> 0 baris DUMMY-D64 -> `payroll-recon validate -dump` (Job payroll-recon) -> hapus namespace.
# `sync hris-emp` (§2.4 langkah 2-3) TIDAK dijalankan: butuh HRIS Oracle live; (d) jadi informatif, (e) tetap wajib 0.
# Exception ETL (runbook §2.3, D-137 (1)): jumlah per tabel dihitung dari initial-load.log; hanya ATTD_DAYS 1 / ADDITION 9 / ATT_REKAP 1
# (`yymm kotor`) yang diterima, selain itu gladi gagal. (e) dibuktikan bermakna (T244a, D-137 (2)): sesudah load, 1 karyawan aktif
# ber-attachment P34/T57 aktif diberi pe_cost_group='CONTRACT' (lalu (e) harus 1 dan dikembalikan), dan satu lagi dengan attachment
# sintetis (dihapus lagi); keduanya di DB gladi saja. Fungsi adm() 7b diambil apa adanya dari runbook.
#
# Pakai:  DUMP=/mnt/d/DataGripQuery/payroll/dump/_spool_202612_close scripts/local/payroll-initload-gladi.sh
#         SKIP_BUILD=1 ...   (pakai image payroll-service:gladi yang ada)    KEEP=1 ...   (namespace tidak dihapus)
#         SKIP_STEPS="fx-rate" ...   (lewati langkah initial load yang berhenti karena EXCEPTION sumber; hasil tetap MERAH)
# Keluaran $OUT (default /tmp/t028i2a): migrate.log, check_ready.txt, admin.log, initial-load.sh (render), initial-load.log,
# costgroup.txt, postload.txt, dummy.txt, validate.json, durasi.txt. DATA GAJI RIIL: dump hanya disalin ke emptyDir namespace lokal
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
grep -qx "$CTX" < <(kubectl config get-contexts -o name) || { echo "context $CTX tidak ada"; exit 1; }
docker inspect "$NODE" >/dev/null 2>&1 || { echo "node kind $NODE tidak ada"; exit 1; }
[ -f "$RUNBOOK" ] || { echo "runbook tidak ada: $RUNBOOK"; exit 1; }
[ -f "$DUMP/DONE.LST" ] || { echo "$DUMP/DONE.LST tidak ada (spool belum selesai?)"; exit 1; }
mkdir -p "$OUT"; chmod 700 "$OUT"; rm -f "$OUT"/*.log "$OUT"/*.txt "$OUT"/*.json "$OUT"/*.sh "$OUT"/*.yaml

W=$(mktemp -d)
cleanup() {
  restore_seed >/dev/null 2>&1 || true   # seed sintetis (e) dikembalikan juga bila gladi mati di tengah (KEEP=1)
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
# ServiceAccount default dibuat controller sesaat sesudah namespace; Pod yang di-apply lebih cepat ditolak (Forbidden)
for _ in $(seq 1 30); do $K get serviceaccount default >/dev/null 2>&1 && break; sleep 1; done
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
$K create secret generic oracle-credentials --from-literal=ORACLE_HOST=none \
  --from-literal=ORACLE_PORT=1521 --from-literal=ORACLE_SERVICE=none \
  --from-literal=ORACLE_MGTDAT_USER=none --from-literal=ORACLE_MGTDAT_PASSWORD=none >/dev/null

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
-- §1 langkah 7: scope user (di cluster nyata user IAM IT/HR); dua user sintetis untuk 4-eyes payroll-admin (T247)
INSERT INTO payroll.pyr_user_scope (pus_user_id, pus_company_id, pus_division, created_by)
SELECT u, :pco_company_id, d, 'gladi' FROM unnest(ARRAY['gladi-maker','gladi-checker']) u, unnest(ARRAY['SOLO','JAKARTA']) d
ON CONFLICT DO NOTHING;
SELECT :pco_company_id;
SQL
)
echo "== data referensi: CID=$CID"

# ---- 6b. daftar MB lewat payroll-admin (§1 langkah 7b; Job = template payroll-report, command diganti, tanpa secret laporan) ----
# adm() runbook §1 langkah 7b diambil apa adanya (sed dari runbook, placeholder <NS>/<ENV>/<TAG> diisi) dan dijalankan di subshell
# dengan pembungkus: kustomize = overlay yang sudah dirender + patch lokal di langkah 4 (namespace, imagePullPolicy, PG_HOST), kubectl =
# context gladi, yq = Docker. Log ke $OUT/admin.log (tanpa PII); gagal = return non-nol.
ADM_DEF=$(sed -n '/^   adm() {/,/^   }$/p' "$RUNBOOK" | sed -e "s/<NS>/$NS/g" -e 's/<ENV>/staging/g' -e 's/<TAG>/gladi/g')
grep -q 'payroll-admin' <<< "$ADM_DEF" || { echo "fungsi adm() tidak ditemukan di runbook §1 langkah 7b"; exit 1; }
# blok harus benar-benar ditutup `   }` dalam <= 20 baris (kalau tidak, sed menyapu sampai akhir berkas)
[ "$(tail -n1 <<< "$ADM_DEF")" = "   }" ] && [ "$(wc -l <<< "$ADM_DEF")" -le 20 ] || { echo "blok adm() di runbook tidak tertutup rapi"; exit 1; }
admin_job() { # <args JSON>
  echo "\$ adm $1" >> "$OUT/admin.log"
  (
    # shellcheck disable=SC2329  # dipanggil dari adm() hasil eval
    kustomize() { cat "$W/rendered.yaml"; }
    # shellcheck disable=SC2329
    kubectl() { command kubectl --context "$CTX" "$@"; }
    # shellcheck disable=SC2329
    yq() { yq_w "$@"; }
    eval "$ADM_DEF"
    adm "$1"
  ) >> "$OUT/admin.log" 2>&1
}
admin_job "[\"dept-cost-group\",\"add\",\"-company\",\"$CID\",\"-division\",\"SOLO\",\"-dept\",\"MB\",\"-reason\",\"seed D-133 (2) dump 2026-12-22\",\"-actor\",\"gladi-maker\"]" \
  || { echo "payroll-admin add GAGAL"; tail -5 "$OUT/admin.log"; exit 1; }
PDC_ID=$(sed -n 's/^pengajuan #\([0-9]*\) tercatat.*/\1/p' "$OUT/admin.log" | tail -1)
[ -n "$PDC_ID" ] || { echo "id pengajuan MB tidak terbaca"; tail -5 "$OUT/admin.log"; exit 1; }
# 4-eyes: pengaju menyetujui sendiri harus DITOLAK
ADM_LOG_N=$(wc -l < "$OUT/admin.log")
if admin_job "[\"dept-cost-group\",\"approve\",\"-company\",\"$CID\",\"-division\",\"SOLO\",\"-id\",\"$PDC_ID\",\"-actor\",\"gladi-maker\"]"; then
  echo "4-eyes GAGAL: pengaju bisa menyetujui sendiri"; exit 1
fi
# hanya keluaran panggilan ini (bukan log sebelumnya) yang dihitung
grep -q 'PERMISSION_DENIED.*4-eyes' < <(tail -n +$((ADM_LOG_N + 1)) "$OUT/admin.log") \
  || { echo "self-approve gagal tanpa PERMISSION_DENIED 4-eyes"; tail -5 "$OUT/admin.log"; exit 1; }
admin_job "[\"dept-cost-group\",\"approve\",\"-company\",\"$CID\",\"-division\",\"SOLO\",\"-id\",\"$PDC_ID\",\"-actor\",\"gladi-checker\"]" \
  || { echo "payroll-admin approve GAGAL"; tail -5 "$OUT/admin.log"; exit 1; }
admin_job "[\"dept-cost-group\",\"list\",\"-company\",\"$CID\",\"-division\",\"SOLO\",\"-actor\",\"gladi-maker\"]" \
  || { echo "payroll-admin list GAGAL"; exit 1; }
$K delete job payroll-admin --wait=true >/dev/null
# §2.4 langkah 1: pra-cek daftar MB >= 1 (payroll_recon)
N_MB=$(psql_ro -At -c "SELECT count(*) FROM payroll.pyr_dept_cost_group WHERE pdcg_company_id = $CID AND pdcg_division = 'SOLO'")
echo "== daftar MB SOLO: $N_MB departemen (pengajuan #$PDC_ID, 4-eyes diuji)"; lap admin
[ "$N_MB" -ge 1 ] || { echo "daftar MB kosong (MB_LIST_EMPTY)"; exit 1; }

# ---- 7. initial load: skrip runbook §2.3 apa adanya, placeholder diisi dari dump ----
rows() { echo $(( $(wc -l < "$DUMP/$1.psv") - 1 )); }
# spool SQL*Plus Windows ber-CRLF: \r dibuang dulu, kalau tidak nama kolom terakhir (DEPT_FIELD_01\r) tidak cocok
N_FX_BOOK=$(awk -F'|' '{sub(/\r$/,"")} NR==1{for(i=1;i<=NF;i++)c[$i]=i;next}
  {f=$c["CER_CONV_FM_CURR_CODE"];t=$c["CER_CONV_TO_CURR_CODE"];r=$c["CER_EXG_RATE_TYPE"];gsub(/ /,"",f);gsub(/ /,"",t);gsub(/ /,"",r)}
  toupper(f)=="IDR"&&toupper(t)=="USD"&&toupper(r)=="B"{n++} END{print n+0}' "$DUMP/FM_EXCHANGE_RATE.psv")
sed -n "/^cat > \/tmp\/initial-load.sh <<'EOF'$/,/^EOF$/p" "$RUNBOOK" | sed '1d;$d' | sed \
  -e "s/<CID>/$CID/g" \
  -e "s/<N_MASTER>/$(rows MGT_PAYROLL_COMPNT_MASTER)/; s/<N_TEMPLATE>/$(rows MGT_PAYROLL_COMPNT_TEMPLATE)/" \
  -e "s/<N_EMP>/$(rows MGT_PAYROLL_EMP)/; s/<N_COMPE>/$(rows MGT_PAYROLL_COMPNT_EMP)/" \
  -e "s/<N_ADDITION>/$(rows MGT_PAYROLL_ADDITION)/; s/<N_ABNORMAL>/$(rows MGT_PAYROLL_ABNORMAL_PREMI)/" \
  -e "s/<N_REKAP>/$(rows MGT_PAYROLL_ATT_REKAP)/; s/<N_REKAP_ADD>/$(rows MGT_PAYROLL_ATT_REKAP_ADD)/; s/<N_SCH>/$(rows MGT_PAYROLL_SCH_REKAP)/" \
  -e "s/<N_MAIN>/$(rows MGT_PAYROLL_MAIN)/; s/<N_DETAIL>/$(rows MGT_PAYROLL_DETAIL)/" \
  -e "s/<N_THR_MAIN>/$(rows MGT_THR_MAIN)/; s/<N_THR_DETAIL>/$(rows MGT_THR_DETAIL)/" \
  -e "s/<N_FX_BOOK>/$N_FX_BOOK/" \
  > "$W/initial-load.sh"
grep -q 'INITIAL-LOAD-OK' "$W/initial-load.sh" || { echo "blok initial-load.sh tidak ditemukan di runbook §2.3"; exit 1; }
# D-133 (3): go-live tanpa gl-setup/cost-group dari Oracle; akun GL dari gl-seed (guard tetap 1335 baris + 4 P74)
if grep -Eq "^[$]S (gl-setup|cost-group) " "$W/initial-load.sh" || ! grep -q "^[$]S gl-seed " "$W/initial-load.sh"; then
  echo "skrip runbook §2.3 masih memuat gl-setup/cost-group atau tanpa gl-seed (D-133 (3))"; exit 1
fi
[ "$(rows MGT_PAYROLL_SETUP)" = "1335" ] || { echo "MGT_PAYROLL_SETUP $(rows MGT_PAYROLL_SETUP) baris, gl-seed butuh 1335 (dump 2026-12-22)"; exit 1; }
# SKIP_STEPS="gl-setup ..." (gladi saja): buang langkah yang diketahui berhenti karena EXCEPTION data sumber supaya langkah
# sesudahnya tetap teruji. Bukan -allow-exceptions: langkah itu tidak dijalankan sama sekali, dan hasilnya MERAH.
for s in ${SKIP_STEPS:-}; do
  grep -q "^\$S $s " "$W/initial-load.sh" || { echo "SKIP_STEPS: langkah $s tidak ada di skrip runbook"; exit 1; }
  sed -i "/^\$S $s /d" "$W/initial-load.sh"; echo "== SKIP_STEPS: $s dilewati (gladi)"
done
if grep -n '<[A-Z_]*>' "$W/initial-load.sh"; then echo "placeholder runbook belum terisi (lihat di atas)"; exit 1; fi
cp "$W/initial-load.sh" "$OUT/initial-load.sh"
# render Job persis seperti runbook (yq: activeDeadlineSeconds, limit memori, command sh -c, args = skrip)
job_yaml payroll-sync | yq_w '.spec.activeDeadlineSeconds = 14400
    | .spec.template.spec.containers[0].resources.limits.memory = "4Gi"
    | .spec.template.spec.containers[0].command = ["/bin/sh","-c"]
    | .spec.template.spec.containers[0].args = [load_str("/w/initial-load.sh")]' > "$W/sync-job.yaml"
$K apply -f "$W/sync-job.yaml" >/dev/null
copy_dump() { # <job> [folder]: tunggu pod Running, salin dump (DONE.LST terakhir); default = seluruh *.psv dari $DUMP
  local pod src="${2:-}"
  for _ in $(seq 1 90); do
    pod=$($K get pod -l job-name="$1" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    [ -n "$pod" ] && [ "$($K get pod "$pod" -o jsonpath='{.status.phase}')" = Running ] && break
    sleep 2
  done
  [ -n "$pod" ] || { echo "pod $1 tidak jalan"; exit 1; }
  $K exec "$pod" -- mkdir -p /out/dump
  if [ -z "$src" ]; then
    src="$W/dump"; mkdir -p "$src"; find "$DUMP" -maxdepth 1 -name '*.psv' -exec ln -sf {} "$src/" \;
  fi
  tar -C "$src" -chf - . | $K exec -i "$pod" -- tar -C /out/dump -xf -
  $K exec "$pod" -- touch /out/dump/DONE.LST
}
copy_dump payroll-sync; lap dump-copied-sync
echo "== initial load berjalan (log: $OUT/initial-load.log)"
$K logs -f job/payroll-sync > "$OUT/initial-load.log" 2>&1 || true
# kube-apiserver docker-desktop bisa restart saat memori penuh (salary-legacy 4Gi): `logs -f` putus, pod tetap jalan.
# Tunggu Job selesai (succeeded/failed) dengan toleransi error API, lalu ambil log utuh sekali lagi.
job_done() { # <job> <detik maks>
  local st=""
  for _ in $(seq 1 $(( $2 / 10 ))); do
    st=$($K get job "$1" -o jsonpath='{.status.succeeded}{.status.failed}' 2>/dev/null || true)
    [ -n "$st" ] && return 0; sleep 10
  done
  return 1
}
job_done payroll-sync 14400 || echo "Job payroll-sync belum selesai dalam 4 jam"
$K logs job/payroll-sync > "$OUT/initial-load.log" 2>&1 || true
lap initial-load
if ! grep -q '^INITIAL-LOAD-OK' "$OUT/initial-load.log"; then
  echo "INITIAL LOAD GAGAL"; tail -25 "$OUT/initial-load.log"
  $K get pod -l job-name=payroll-sync -o jsonpath='{.items[0].status.containerStatuses[0].state}'; echo; exit 1
fi
$K delete job payroll-sync --wait=true >/dev/null   # emptyDir berisi dump ikut terhapus (runbook §2.3)
# bukti gl-seed (D-133 (3), T028i2b (3)): src=1335, tepat 4 EXCEPTION P74 JAKARTA, seed selesai
GL_SEED=$(grep -m1 '^MGT_PAYROLL_SETUP ' "$OUT/initial-load.log" | sed 's/ sha256=.*//' | tr -s ' ' || true)
GL_EXC=$(awk '/^MGT_PAYROLL_SETUP /{f=1;next} f&&/^  EXCEPTION/{n++} f&&!/^  /{f=0} END{print n+0}' "$OUT/initial-load.log")
GL_EXC_P74=$(awk '/^MGT_PAYROLL_SETUP /{f=1;next} f&&/^  EXCEPTION .*komponen POTONGAN 74 \(JAKARTA\) tanpa peta sysid/{n++} f&&!/^  /{f=0} END{print n+0}' "$OUT/initial-load.log")
grep -q 'seed selesai; 4 exception P74 JAKARTA dilewati' "$OUT/initial-load.log" && GL_OK=1 || GL_OK=0
echo "gl-seed: $GL_SEED exception=$GL_EXC p74=$GL_EXC_P74 seed_selesai=$GL_OK" > "$OUT/glseed.txt"
echo "== INITIAL-LOAD-OK; $(cat "$OUT/glseed.txt")"
[ "$GL_OK" = 1 ] && [ "$GL_EXC" = 4 ] && [ "$GL_EXC_P74" = 4 ] || { echo "gl-seed tidak sesuai D-133 (3)"; exit 1; }
# Exception ETL (runbook §2.3, D-137 (1)): selain MGT_PAYROLL_SETUP (dijaga gl-seed di atas), hanya tepat
# ATTD_DAYS 1 / ADDITION 9 / ATT_REKAP 1 (`yymm kotor`) yang diterima; tabel/jumlah lain = gagal. Dihitung dari ringkasan `exc=N` dan
# dari baris `  EXCEPTION <TABEL> ...` (keduanya harus sama dengan yang diharapkan).
EXC_EXPECT="MGT_PAYROLL_ADDITION=9 MGT_PAYROLL_ATTD_DAYS=1 MGT_PAYROLL_ATT_REKAP=1"
EXC_SUM=$(awk '/^[A-Za-z_]+(\[[A-Z]+\])? +src=/ && /exc=[0-9]+/ {t=$1; sub(/\[.*/,"",t); match($0,/exc=[0-9]+/); n=substr($0,RSTART+4,RLENGTH-4)+0
    if (n>0 && t!="MGT_PAYROLL_SETUP") c[t]+=n} END{for (t in c) print t"="c[t]}' "$OUT/initial-load.log" | LC_ALL=C sort | paste -sd' ')
EXC_LINES=$(awk '/^  EXCEPTION /{t=$2; if (t!="MGT_PAYROLL_SETUP") c[t]++} END{for (t in c) print t"="c[t]}' "$OUT/initial-load.log" | LC_ALL=C sort | paste -sd' ')
EXC_KOTOR=$(grep -Ec '^  EXCEPTION MGT_PAYROLL_(ATTD_DAYS|ADDITION|ATT_REKAP) baris [0-9]+: [A-Z_]+ ".*" bukan yymm$' "$OUT/initial-load.log" || true)
echo "exception ETL (selain SETUP): ringkasan=[$EXC_SUM] baris=[$EXC_LINES] yymm_kotor=$EXC_KOTOR diharapkan=[$EXC_EXPECT] yymm_kotor=11" > "$OUT/exceptions.txt"
cat "$OUT/exceptions.txt"
[ "$EXC_SUM" = "$EXC_EXPECT" ] && [ "$EXC_LINES" = "$EXC_EXPECT" ] && [ "$EXC_KOTOR" = 11 ] \
  || { echo "exception ETL tidak sesuai D-137 (1): berhenti (runbook §2.3)"; exit 1; }

# ---- 7a. uji negatif gl-seed (D-133 (3), guard D-114 (3) yang diwarisi): dump SETUP dengan 1 akun dikosongkan (1335 baris tetap, tapi exception
# jadi 5, bukan tepat 4 P74) harus ditolak: exit non-nol, pesan rollback, tidak ada perubahan di pyr_gl_setup (Job payroll-sync sekali pakai) ----
GLS_BEFORE=$(psql_su -At -c "SELECT count(*) || '/' || md5(string_agg(t::text, '|' ORDER BY t::text)) FROM payroll.pyr_gl_setup t")
mkdir -p "$W/negdump"
awk -F'|' 'BEGIN{OFS="|"} NR==2{$6="";$7=""} {print}' "$DUMP/MGT_PAYROLL_SETUP.psv" > "$W/negdump/MGT_PAYROLL_SETUP.psv"
cat > "$W/glseed-neg.sh" <<EOF
set -u
until [ -f /out/dump/DONE.LST ]; do sleep 2; done
/app/payroll-sync gl-seed -dir /out/dump -dsn "\$PAYROLL_ETL_DSN" -company $CID
echo "GLSEED-RC=\$?"
EOF
job_yaml payroll-sync | yq_w '.spec.activeDeadlineSeconds = 900
    | .spec.template.spec.containers[0].command = ["/bin/sh","-c"]
    | .spec.template.spec.containers[0].args = [load_str("/w/glseed-neg.sh")]' | $K apply -f - >/dev/null
copy_dump payroll-sync "$W/negdump"
job_done payroll-sync 900 || echo "Job gl-seed negatif belum selesai dalam 15 menit"
$K logs job/payroll-sync > "$W/glseed-neg.log" 2>&1 || true
$K delete job payroll-sync --wait=true >/dev/null
GLS_AFTER=$(psql_su -At -c "SELECT count(*) || '/' || md5(string_agg(t::text, '|' ORDER BY t::text)) FROM payroll.pyr_gl_setup t")
GLS_NEG_RC=$(sed -n 's/^GLSEED-RC=//p' "$W/glseed-neg.log")
grep -q 'akun tidak terurai' "$W/glseed-neg.log" && GLS_NEG_MSG=1 || GLS_NEG_MSG=0
grep -q 'rollback; D-133 (3)' "$W/glseed-neg.log" && GLS_NEG_RB=1 || GLS_NEG_RB=0
grep -c '^  EXCEPTION' "$W/glseed-neg.log" > "$W/glseed-neg-exc.txt" || true
echo "gl-seed negatif (1 akun kosong): rc=$GLS_NEG_RC (diharapkan non-nol) pesan_akun_tidak_terurai=$GLS_NEG_MSG pesan_rollback=$GLS_NEG_RB exception=$(cat "$W/glseed-neg-exc.txt") (diharapkan 5) pyr_gl_setup_tidak_berubah=$([ "$GLS_BEFORE" = "$GLS_AFTER" ] && echo 1 || echo 0)" | tee "$OUT/glseed-neg.txt"
[ -n "$GLS_NEG_RC" ] && [ "$GLS_NEG_RC" != 0 ] && [ "$GLS_NEG_MSG" = 1 ] && [ "$GLS_NEG_RB" = 1 ] && [ "$(cat "$W/glseed-neg-exc.txt")" = 5 ] && [ "$GLS_BEFORE" = "$GLS_AFTER" ] \
  || { echo "uji negatif gl-seed GAGAL: exception selain 4 P74 harus ditolak dan tidak mengubah pyr_gl_setup"; tail -8 "$W/glseed-neg.log"; exit 1; }

# ---- 7b. §2.4: hris-emp DILEWATI (butuh HRIS live); cek (d)(e) diambil dari runbook ----
sed -n "/<<'SQL2'$/,/^SQL2$/p" "$RUNBOOK" | sed '1d;$d' | sed "s/<CID>/$CID/g" > "$W/costgroup.sql"
grep -q 'contract_p34_t57' "$W/costgroup.sql" || { echo "blok SQL §2.4 tidak ditemukan di runbook"; exit 1; }
psql_ro -P pager=off -f - < "$W/costgroup.sql" > "$OUT/costgroup.txt"
# (e) harus 0 (GROUP BY: tanpa baris = 0); (d) informatif di gladi (tanpa hris-emp semua karyawan aktif belum bergrup)
e_count() { sed -n '/contract_p34_t57/,$p' "$1" | awk -F'|' 'NF==2 && $2 ~ /^ *[0-9]+ *$/{s+=$2} END{print s+0}'; }
CONTRACT_P34_T57=$(e_count "$OUT/costgroup.txt")
AKTIF_TANPA_CG=$(sed -n '/aktif_tanpa_cost_group/,/contract_p34_t57/p' "$OUT/costgroup.txt" | awk -F'|' 'NF==2 && $2 ~ /^ *[0-9]+ *$/{s+=$2} END{print s+0}')
echo "== §2.4: hris-emp dilewati (gladi tanpa HRIS); (d) aktif_tanpa_cost_group=$AKTIF_TANPA_CG (informatif), (e) contract_p34_t57=$CONTRACT_P34_T57"

# ---- 7c. (e) harus bermakna (T244a, D-137 (2)): semai CONTRACT pada karyawan ber-P34/T57 aktif, (e) harus 1, lalu kembalikan ----
# Hanya di DB gladi (superuser); NIK hanya di variabel shell, tidak ditulis ke log/keluaran (hanya jumlah).
# Attachment dicocokkan lewat pec_component_sysid -> pyr_component_legacy_map (pec_type/pec_id nullable sejak migrasi 000023 dan tidak diisi
# AttachmentRepository.Upsert); yang sintetis sengaja tanpa pec_type/pec_id supaya celah itu ikut teruji.
P34_T57_SYSID="SELECT m.pclm_sysid FROM payroll.pyr_component_legacy_map m WHERE m.pclm_company_id = e.pe_company_id
    AND ((m.pclm_legacy_type = 'Potongan' AND m.pclm_legacy_id = 34) OR (m.pclm_legacy_type = 'Tunjangan' AND m.pclm_legacy_id = 57))"
ATT_KEY="c.pec_company_id = e.pe_company_id AND c.pec_nik = e.pe_nik AND c.pec_division = e.pe_division AND c.pec_component_sysid IN ($P34_T57_SYSID)"
SEED_NIK=""; SEED_DIV=""; SEED_ORIG=""; SEED_MODE=""; E_RES=""
restore_seed() { # idempoten: hapus attachment sintetis (mode synth) dan kembalikan pe_cost_group semula
  [ -n "$SEED_NIK" ] || return 0
  if [ "$SEED_MODE" = synth ]; then
    psql_su -q -v nik="$SEED_NIK" -v div="$SEED_DIV" >/dev/null <<SQL
DELETE FROM payroll.pyr_employee_component WHERE pec_company_id = $CID AND pec_nik = :'nik' AND pec_division = :'div' AND updated_by = 'gladi-synth';
SQL
  fi
  psql_su -q -v nik="$SEED_NIK" -v div="$SEED_DIV" -v orig="$SEED_ORIG" >/dev/null <<SQL
UPDATE payroll.pyr_employee SET pe_cost_group = CASE WHEN :'orig' = '<NULL>' THEN NULL ELSE :'orig' END
 WHERE pe_company_id = $CID AND pe_nik = :'nik' AND pe_division = :'div';
SQL
  SEED_NIK=""
}
e_seed() { # <mode: exist|synth>: set CONTRACT (+ attachment sintetis bila synth), jalankan (e) runbook, kembalikan; hasil (e) di $E_RES
  local mode="$1" row
  E_RES=""
  # bukan command substitution untuk seluruh fungsi: query gagal = `set -e` menghentikan gladi (beda dari "tidak ada kandidat")
  if [ "$mode" = exist ]; then
    row=$(psql_su -At -F'|' <<SQL
SELECT e.pe_nik, e.pe_division, coalesce(e.pe_cost_group, '<NULL>') FROM payroll.pyr_employee e
 WHERE e.pe_company_id = $CID AND e.pe_sts_payroll = 2
   AND EXISTS (SELECT 1 FROM payroll.pyr_employee_component c WHERE $ATT_KEY AND c.pec_frz_flag = 2)
 ORDER BY e.pe_nik, e.pe_division LIMIT 1;
SQL
)
  else # karyawan aktif tanpa baris P34/T57 sama sekali (aktif maupun beku: PK attachment = sysid)
    row=$(psql_su -At -F'|' <<SQL
SELECT e.pe_nik, e.pe_division, coalesce(e.pe_cost_group, '<NULL>') FROM payroll.pyr_employee e
 WHERE e.pe_company_id = $CID AND e.pe_sts_payroll = 2 AND NOT EXISTS (SELECT 1 FROM payroll.pyr_employee_component c WHERE $ATT_KEY)
 ORDER BY e.pe_nik DESC, e.pe_division LIMIT 1;
SQL
)
  fi
  if [ -z "$row" ]; then
    echo "(e) sintetis mode $mode: SKIP, tidak ada karyawan aktif yang memenuhi syarat ($mode)"; E_RES="SKIP"; return 0
  fi
  IFS='|' read -r SEED_NIK SEED_DIV SEED_ORIG <<< "$row"; SEED_MODE="$mode"
  if [ "$mode" = synth ]; then
    psql_su -q -v nik="$SEED_NIK" -v div="$SEED_DIV" >/dev/null <<SQL
INSERT INTO payroll.pyr_employee_component (pec_company_id, pec_nik, pec_division, pec_component_sysid, pec_name, pec_frz_flag, updated_by)
SELECT $CID, :'nik', :'div', m.pclm_sysid, 'gladi-sintetis', 2, 'gladi-synth'
  FROM payroll.pyr_component_legacy_map m WHERE m.pclm_company_id = $CID AND m.pclm_legacy_type = 'Potongan' AND m.pclm_legacy_id = 34
 ORDER BY m.pclm_legacy_division LIMIT 1;
SQL
    # harus benar-benar masuk (tanpa peta sysid P34 INSERT menyisip 0 baris dan tes jadi kosong)
    [ "$(psql_su -At -v nik="$SEED_NIK" -v div="$SEED_DIV" <<SQL
SELECT count(*) FROM payroll.pyr_employee_component WHERE pec_company_id = $CID AND pec_nik = :'nik' AND pec_division = :'div'
   AND updated_by = 'gladi-synth' AND pec_type IS NULL AND pec_id IS NULL;
SQL
)" = 1 ] || { echo "attachment sintetis tidak tersemai (peta sysid P34 tidak ada?)"; exit 1; }
  fi
  psql_su -q -v nik="$SEED_NIK" -v div="$SEED_DIV" >/dev/null <<SQL
UPDATE payroll.pyr_employee SET pe_cost_group = 'CONTRACT' WHERE pe_company_id = $CID AND pe_nik = :'nik' AND pe_division = :'div';
SQL
  psql_ro -P pager=off -f - < "$W/costgroup.sql" > "$W/costgroup-$mode.txt"
  E_RES=$(e_count "$W/costgroup-$mode.txt")
  restore_seed
}
e_seed exist; E_EXIST="$E_RES"
e_seed synth; E_SYNTH="$E_RES"
psql_ro -P pager=off -f - < "$W/costgroup.sql" > "$W/costgroup-after.txt"
E_AFTER=$(e_count "$W/costgroup-after.txt")
N_CONTRACT_AFTER=$(psql_su -At -c "SELECT count(*) FROM payroll.pyr_employee WHERE pe_cost_group = 'CONTRACT'")
N_SYNTH_AFTER=$(psql_su -At -c "SELECT count(*) FROM payroll.pyr_employee_component WHERE updated_by = 'gladi-synth'")
echo "(e) sintetis: attachment_ada=$E_EXIST attachment_sintetis_sysid_saja=$E_SYNTH (diharapkan 1/1); sesudah dikembalikan: (e)=$E_AFTER contract=$N_CONTRACT_AFTER attachment_sintetis=$N_SYNTH_AFTER (diharapkan 0/0/0)" | tee "$OUT/e-sintetis.txt"
[ "$E_SYNTH" = 1 ] && { [ "$E_EXIST" = 1 ] || [ "$E_EXIST" = SKIP ]; } && [ "$E_AFTER" = 0 ] && [ "$N_CONTRACT_AFTER" = 0 ] && [ "$N_SYNTH_AFTER" = 0 ] \
  || { echo "(e) sintetis GAGAL (cek (e) §2.4 tidak mendeteksi CONTRACT ber-P34/T57 aktif, atau pemulihan tidak bersih)"; exit 1; }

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
job_done payroll-recon 3600 || echo "Job payroll-recon belum selesai dalam 1 jam"
$K logs job/payroll-recon > "$W/recon.log" 2>&1 || true
lap validate
$K get pod -l job-name=payroll-recon -o jsonpath='{.items[0].status.containerStatuses[0].state}' > "$OUT/recon-state.txt" || true
grep -v '^VALIDATE-JSON\|^{\|^ ' "$W/recon.log" | tail -20 > "$OUT/recon-tail.log" || true   # tanpa JSON; agregat/pesan saja
sed -n '/^VALIDATE-JSON-BEGIN$/,/^VALIDATE-JSON-END$/p' "$W/recon.log" | sed '1d;$d' > "$OUT/validate.json"
VRC=$(sed -n 's/^VALIDATE-RC=//p' "$W/recon.log")
grep -v '^VALIDATE-\|^{' "$W/recon.log" | grep -v '^ ' | tail -5 || true
$K delete job payroll-recon --wait=true >/dev/null

echo "== ringkasan: check_ready FAIL=$FAILN, MB=$N_MB, $(cat "$OUT/glseed.txt"), contract_p34_t57=$CONTRACT_P34_T57, d65_numerik=$D65, DUMMY-D64=$TOTAL_DUMMY, validate rc=$VRC (periode $YYMM_FROM-$YYMM_TO)"
cat "$OUT/durasi.txt"
if [ "$D65" != "0" ] || [ "$TOTAL_DUMMY" != "0" ] || [ "$VRC" != "0" ] || [ "$CONTRACT_P34_T57" != "0" ] || [ -n "${SKIP_STEPS:-}" ]; then
  echo "== GLADI MERAH"; exit 1
fi
echo "== GLADI INITIAL LOAD HIJAU (log di $OUT)"
