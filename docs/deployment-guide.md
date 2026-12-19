# VPS Deployment Guide v2

Step-by-step untuk reset dan deploy ulang K3s cluster dari awal.

## Prerequisites

Di VPS (staging/production):
- Ubuntu 24.04 LTS
- SSH access dengan root/sudo
- Disk partitions sudah ready:
  - Staging: `/dev/sdb1` → `/staging-goapps-backup`
  - Production: `/dev/sdb1` → `/goapps-backup`
- SSL certificates: `ssl-bundle.crt` dan `ssl-bundle.key`

Di local machine:
- Git repo `goapps-infra` sudah di-push ke GitHub

---

## Step 1: Reset K3s (Jika Ada Instalasi Lama)

```bash
# SSH ke VPS
ssh deploy@[staging-]goapps.mutugading.com

# Cek apakah K3s sudah terinstall
which k3s

# Jika ada, jalankan uninstall script
sudo /usr/local/bin/k3s-uninstall.sh

# Verifikasi sudah bersih
ls /var/lib/rancher  # Harusnya: No such file or directory
ls /etc/rancher       # Harusnya: No such file or directory
```

---

## Step 2: Clone Repository

```bash
# Clone goapps-infra
cd ~
git clone https://github.com/mutugading/goapps-infra.git
cd goapps-infra

# Pastikan scripts executable
chmod +x scripts/*.sh
```

---

## Step 3: Bootstrap K3s Cluster

```bash
# Jalankan bootstrap (install K3s, Helm, namespaces)
./scripts/bootstrap.sh

# Tunggu sampai selesai, verifikasi:
kubectl get nodes
kubectl get namespaces
```

---

## Step 4: Create Secrets (MANUAL - Tidak di Git!)

Lihat template di `base/secrets/secrets-template.yaml` untuk referensi.

### PostgreSQL (VPS)

PostgreSQL berjalan di VPS terpisah (prod `192.168.0.40`, staging `192.168.0.60`), bukan di K3s. Tidak ada `postgres-secret`. Yang dibuat di cluster:

- `<svc>-db-secret` (`iam-db-secret`, `finance-db-secret`, `ppc-db-secret`) di namespace aplikasi -- keys `APP_USER`/`APP_PASSWORD` (runtime, role `<svc>_app`) dan `OWNER_USER`/`OWNER_PASSWORD` (role `<svc>_owner`, dipakai job migrate/seed).
- `pgbouncer-vps-userlist` di namespace `database` -- auth file (scram) untuk `pgbouncer-vps`.

Password role ada di password manager tim (`goapps/<env>/postgres/<role>`). Lihat `docs/secrets-env-inventory.md`.

### MinIO

```bash
kubectl create secret generic minio-secret -n minio \
  --from-literal=MINIO_ROOT_USER=admin \
  --from-literal=MINIO_ROOT_PASSWORD='<STRONG_PASSWORD>'

# Copy ke namespace database
kubectl get secret minio-secret -n minio -o yaml | \
  sed 's/namespace: minio/namespace: database/' | \
  kubectl apply -f -
```

### RabbitMQ

```bash
kubectl create secret generic rabbitmq-secret -n database \
  --from-literal=RABBITMQ_USER=goapps \
  --from-literal=RABBITMQ_PASSWORD='<STRONG_PASSWORD>'
```

### Oracle Credentials (Multiple Schemas)

```bash
kubectl create secret generic oracle-credentials -n go-apps \
  --from-literal=ORACLE_HOST='<ORACLE_IP>' \
  --from-literal=ORACLE_PORT='1521' \
  --from-literal=ORACLE_SERVICE='ORCLPDB1' \
  --from-literal=ORACLE_MGTHRIS_USER='<user>' \
  --from-literal=ORACLE_MGTHRIS_PASSWORD='<PASSWORD>' \
  --from-literal=ORACLE_MGTAPPS_USER='<user>' \
  --from-literal=ORACLE_MGTAPPS_PASSWORD='<PASSWORD>' \
  --from-literal=ORACLE_MGTDAT_USER='<user>' \
  --from-literal=ORACLE_MGTDAT_PASSWORD='<PASSWORD>'
```

### TLS Certificate

```bash
# Create TLS secret untuk Ingress
kubectl create secret tls goapps-tls -n ingress-nginx \
  --cert=ssl-bundle.crt \
  --key=ssl-bundle.key

# Copy ke namespace monitoring
kubectl get secret goapps-tls -n ingress-nginx -o yaml | \
  sed 's/namespace: ingress-nginx/namespace: monitoring/' | \
  kubectl apply -f -

# Create TLS secret untuk Kubernetes Dashboard
kubectl create secret tls dashboard-tls -n kubernetes-dashboard \
  --cert=ssl-bundle.crt \
  --key=ssl-bundle.key
```

### Grafana Admin & SMTP

```bash
kubectl create secret generic grafana-admin-secret -n monitoring \
  --from-literal=admin-user=admin \
  --from-literal=admin-password='<GRAFANA_PASSWORD>'

kubectl create secret generic grafana-smtp-secret -n monitoring \
  --from-literal=password='<SMTP_PASSWORD>'
```

### Backblaze B2 (Cloud Backup)

```bash
kubectl create secret generic s3-cloud-credentials -n database \
  --from-literal=S3_ENDPOINT='s3.us-west-004.backblazeb2.com' \
  --from-literal=S3_BUCKET='goapps-backups' \
  --from-literal=AWS_ACCESS_KEY_ID='<B2_KEY_ID>' \
  --from-literal=AWS_SECRET_ACCESS_KEY='<B2_APP_KEY>'
```

### Container Registry Pull Secret

```bash
kubectl create secret docker-registry ghcr-secret -n go-apps \
  --docker-server=ghcr.io \
  --docker-username='<GITHUB_USERNAME>' \
  --docker-password='<GITHUB_TOKEN>'
```

---

## Step 5: Install Monitoring Stack

```bash
./scripts/install-monitoring.sh

# Tunggu semua pods ready
kubectl get pods -n monitoring -w

# Akses Grafana (via Ingress atau port-forward)
kubectl port-forward svc/prometheus-grafana -n monitoring 3000:80
```

---

## Step 6: Install ArgoCD (GitOps)

```bash
./scripts/install-argocd.sh

# Catat password dari output!

# Akses ArgoCD UI:
kubectl port-forward svc/argocd-server -n argocd 8080:443
```

---

## Step 7: Apply Base Infrastructure

```bash
# Apply semua base configs
make apply-base

# Atau manual:
kubectl apply -k base/namespaces/
kubectl apply -k base/database/  # Redis, RabbitMQ, Oracle (PostgreSQL ada di VPS; PgBouncer = base/pgbouncer-vps via ArgoCD)
kubectl apply -k base/backup/
kubectl apply -k base/observability/  # Jaeger

# Apply alert rules
kubectl apply -f base/monitoring/alert-rules/
```

### Verifikasi Services

```bash
# Database Layer
kubectl get pods -n database

# Jaeger Tracing
kubectl get pods -n observability

# Check Redis & RabbitMQ
kubectl exec -it deploy/redis -n database -- redis-cli ping  # PONG
```

---

## Step 8: Apply ArgoCD Applications

```bash
kubectl apply -f argocd/apps/

# Cek status
kubectl get applications -n argocd
```

---

## Step 9: Deploy Services (Via ArgoCD)

ArgoCD akan auto-sync dari Git berdasarkan branch/tag:
- **Staging**: `main` branch → auto deploy
- **Production**: Release tags (`v1.0.0`) → manual approval

---

## Step 10: Run Database Migrations & Seeds

Tables are **NOT** auto-created on deploy. You must run migrations and seeds manually via K8s Jobs after each service is deployed for the first time (or when new migrations are added).

### How It Works

Each backend service has:
- `migrate-job.yaml` — K8s Job that runs `golang-migrate` to apply SQL migrations
- `seed-job.yaml` — K8s Job that runs the Go seeder binary to insert initial data
- Setup script (`scripts/<service>-setup.sh`) — convenience wrapper that runs both

Seeds use `ON CONFLICT DO NOTHING`, so they are **idempotent** (safe to re-run).

### Finance Service

```bash
# From goapps-infra directory on the VPS
./scripts/finance-setup.sh goapps-staging           # migrate + seed
./scripts/finance-setup.sh goapps-production         # migrate + seed
./scripts/finance-setup.sh goapps-staging migrate    # migrate only
./scripts/finance-setup.sh goapps-staging seed       # seed only
```

**What gets seeded**: UOM master data, RM Category master data.

### IAM Service

```bash
./scripts/iam-setup.sh goapps-staging               # migrate + seed
./scripts/iam-setup.sh goapps-production             # migrate + seed
./scripts/iam-setup.sh goapps-staging migrate        # migrate only
./scripts/iam-setup.sh goapps-staging seed           # seed only
```

**What gets seeded**: Admin user, roles, permissions, menus (3-level hierarchy), CMS content (pages, sections, settings).

### When to Run

| Scenario | Action |
|----------|--------|
| First deploy of a service | `./scripts/<service>-setup.sh <namespace>` (migrate + seed) |
| New migration added (new tables/columns) | `./scripts/<service>-setup.sh <namespace> migrate` |
| New seed data added (e.g., CMS content) | `./scripts/<service>-setup.sh <namespace> seed` |
| Routine deploy (no schema changes) | Nothing — ArgoCD handles the deployment, no migration needed |

### Prerequisites

- The service deployment must already be running (the script reads the image tag from the running deployment)
- For custom admin credentials in production, create `iam-seed-secret` first (see `seed-job.yaml`)

### Troubleshooting

```bash
# Check migration job status
kubectl get jobs -n goapps-staging | grep migrate

# Check seed job logs
kubectl logs job/iam-seed -n goapps-staging

# Check migration pod logs (shows actual error)
kubectl logs -n goapps-staging -l job-name=iam-migrate

# Delete old failed jobs before re-running
kubectl delete job iam-migrate iam-seed -n goapps-staging --ignore-not-found
```

#### Dirty Migration Fix

If migration fails with `error: Dirty database version N. Fix and force version.`:

```bash
# 1. Check current state
# On the VPS (or psql from the LAN, sslmode=require, as iam_owner):
sudo -u postgres psql -d iam_db -c \
  "SELECT version, dirty FROM schema_migrations_iam;"

# 2. Determine the correct version:
#    - If tables already exist in DB, set version to the LAST SUCCESSFULLY APPLIED migration
#    - Check which tables exist to determine the right version number
#    - Example: if all 13 IAM migrations were applied, set version=13

# 3. Fix the dirty flag AND set correct version
sudo -u postgres psql -d iam_db -c \
  "UPDATE schema_migrations_iam SET version = <correct_version>, dirty = false;"

# 4. Re-run migration
kubectl delete job iam-migrate -n goapps-staging --ignore-not-found
./scripts/iam-setup.sh goapps-staging migrate
```

**Common cause**: Migration Job crashed/timed out mid-execution, or tables were created outside of golang-migrate (manual SQL, seed job). The `schema_migrations_*` table tracks which version was last applied — if it doesn't match reality, you must manually correct it.

**For finance service**, replace `schema_migrations_iam` with `schema_migrations_finance` and use `finance_db`.

### Migration Files Reference

| Service | Migration | Description |
|---------|-----------|-------------|
| Finance | 000001 | UOM tables + indexes |
| Finance | 000002 | Audit logs |
| Finance | 000003 | RM Category tables |
| IAM | 000001-000011 | Auth, users, roles, permissions, organizations, menus, sessions, audit |
| IAM | 000012 | CMS tables (mst_cms_page, mst_cms_section, mst_cms_setting) |
| IAM | 000013 | CMS menu entries + permissions |
| Finance | 000004 | Parameter tables (mst_parameter) + indexes |
| IAM | 000014 | Parameter menu entry + 6 permissions + SUPER_ADMIN role_permissions |

---

## Step 11: Verifikasi Final

### Checklist

- [ ] Migrations applied: `kubectl get jobs -n goapps-staging | grep migrate`
- [ ] Seeds applied: `kubectl get jobs -n goapps-staging | grep seed`
- [ ] K3s cluster running: `kubectl get nodes`
- [ ] All namespaces created: `kubectl get ns`
- [ ] PostgreSQL running on the VPS: `systemctl status postgresql` (on .40/.60)
- [ ] PgBouncer running: `kubectl get pods -n database -l app=pgbouncer-vps`
- [ ] Redis running: `kubectl get pods -n database -l app=redis`
- [ ] RabbitMQ running: `kubectl get pods -n database -l app=rabbitmq`
- [ ] MinIO running: `kubectl get pods -n minio`
- [ ] Prometheus/Grafana running: `kubectl get pods -n monitoring`
- [ ] Loki/Promtail running: `kubectl get pods -n monitoring -l app=loki`
- [ ] Jaeger running: `kubectl get pods -n observability`
- [ ] ArgoCD running: `kubectl get pods -n argocd`
- [ ] Backup CronJobs scheduled: `kubectl get cronjobs -n database`
- [ ] Alert rules imported: Check Grafana Alerting

---

## Environment-Specific Paths

| Environment | Backup Mount | Clone Command |
|-------------|--------------|---------------|
| **Staging** | `/staging-goapps-backup` | `kubectl apply -k overlays/staging/backup/` |
| **Production** | `/goapps-backup` | `kubectl apply -k overlays/production/backup/` |

> The `overlays/{staging,production}/backup-patch.yaml` files this table used to point at are
> **dead** -- no kustomization references them. The live `hostPath` patches are inside
> `overlays/{staging,production}/backup/kustomization.yaml`.

---

## Troubleshooting

### Pod tidak start
```bash
kubectl describe pod <pod-name> -n <namespace>
kubectl logs <pod-name> -n <namespace>
```

### Database connection issues
```bash
kubectl run test-pg --rm -it --image=postgres:18-alpine -- \
  psql -h pgbouncer-vps.database -U <svc>_app -d <svc>_db
```

### Oracle connectivity test
```bash
# Check outbound to Oracle port
kubectl run test-net --rm -it --image=busybox -- /bin/sh -c \
  "nc -vz <ORACLE_IP> 1521"
```

---

## Quick Commands Reference

| Command | Description |
|---------|-------------|
| `make status` | Cluster overview |
| `make logs-postgres` | (obsolete: Postgres is on the VPS; use `journalctl -u postgresql` there) |
| `make backup-now` | Manual MinIO disk backup (Postgres backups run on the VPS) |
| `make port-forward-grafana` | Access Grafana locally |
| `make port-forward-argocd` | Access ArgoCD locally |
| `make port-forward-jaeger` | Access Jaeger UI |

---

## Architecture Summary

```
┌─────────────────────────────────────────────────────────────────┐
│                        VPS Cluster                              │
├─────────────┬───────────────────────────────────────────────────┤
│ Namespace   │ Components                                        │
├─────────────┼───────────────────────────────────────────────────┤
│ database    │ PostgreSQL, PgBouncer, Redis, RabbitMQ, Exporter │
│ minio       │ MinIO (Object Storage)                           │
│ monitoring  │ Prometheus, Grafana, Loki, Promtail, Alertmanager│
│ observability│ Jaeger (Tracing)                                 │
│ argocd      │ ArgoCD (GitOps)                                  │
│ go-apps     │ finance-service, iam-service, etc.               │
│ ingress-nginx│ NGINX Ingress Controller                        │
│ k8s-dashboard│ Kubernetes Dashboard                            │
└─────────────┴───────────────────────────────────────────────────┘
```

---

## Promote ke Production

Image Updater hanya aktif di staging. Tag production berubah hanya lewat PR promote:

```bash
./scripts/promote-production.sh --dry-run   # tabel prod -> staging + daftar commit
./scripts/promote-production.sh             # tulis newTag staging ke overlays/production
git switch -c promote/prod-$(date +%Y%m%d) && git commit -am "chore(prod): promote staging tags"
# push, PR, merge, lalu jalankan workflow "Sync ArgoCD" dengan environment=production
```

Semua 7 service dipromosikan sekaligus; review diff PR sebagai approval tunggal.
