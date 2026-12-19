# Payroll Service — Deployment Runbook

> Payroll (`services/payroll-service`), own database `payroll_db` on the VPS Postgres. Pattern: `ppc-service-deployment.md`.
> Audience: ops deploying payroll to staging, then production. Facts below come from the manifests in this repo and from
> `goapps-backend/services/payroll/{deploy,docs/runbook-golive.md,docs/database.md}` (read-only reference).
> Business flow after deploy (initial load, rehearsal 202612, go-live 202701) lives in the backend `runbook-golive.md`, not here.

---

## 1. What payroll is, in deployment terms

- Separate Go service, **own database `payroll_db`** (schemas `payroll` and `payroll_stg`, not `public`; ADR 0001 exception, allow-listed in the non-public-schema alert).
- gRPC **50054**, HTTP **8084** (`/healthz`, `/livez`, `/readyz`, `/metrics`). No Ingress: the frontend BFF reaches it over in-cluster gRPC.
- Runtime path: pod -> `pgbouncer-vps` (key `payroll_db`) -> VPS (`192.168.0.60` staging / `192.168.0.40` production), role `payroll_app` only (RLS applies).
- **Jobs connect DIRECT to the VPS, never via PgBouncer** (host/sslmode from ConfigMap `payroll-cli-config`: `PG_HOST`, `PG_SSLMODE=require`). Reason: DDL and session-level advisory locks (`mailer`, `report`) break under `pool_mode = transaction`.
- Deployment is API only. All one-off work is Jobs under `services/payroll-service/{base,overlays/<env>}/jobs/{migrate,templates,cronjobs}`, applied by hand, **not synced by ArgoCD**.
- Image: `ghcr.io/mutugading/payroll-service:<TAG>` (bare-SHA tags). The same `<TAG>` must be used for the Deployment and every Job (the image carries `migrate`, `grants.sql`, `check_ready.sql` and the four CLIs).

Manifests: `services/payroll-service/{base,overlays/staging,overlays/production}`.
ArgoCD apps: `argocd/apps/staging/payroll-service.yaml` (automated sync), `argocd/apps/production/payroll-service.yaml` (**manual sync**).

---

## 2. Secrets (exact names and keys; names only, never values)

Create in **both** `goapps-staging` and `goapps-production`, with different values per environment. Command templates: `base/secrets/secrets-template.yaml` (blocks `payroll-*`) and `docs/db-v2-cutover.md` §1. Passwords from the password manager (`goapps/<env>/postgres/<role>`).

| Secret | Keys | Consumers |
|---|---|---|
| `payroll-db-secret` | `APP_USER`=`payroll_app`, `APP_PASSWORD` | API (`PAYROLL_DATABASE_USER/PASSWORD`), `payroll-report`, `payroll-mailer` |
| | `OWNER_USER`=`payroll_migrator`, `OWNER_PASSWORD` | `payroll-migrate` (both containers) |
| | `ETL_USER`=`payroll_etl`, `ETL_PASSWORD` | `payroll-sync` |
| | `RO_USER`=`payroll_recon`, `RO_PASSWORD` | `payroll-recon` |
| `payroll-pii-secret` | `PAYROLL_PII_KEY`, `PAYROLL_PII_HMAC_KEY` | API, `payroll-sync`, `payroll-mailer` (both keys); `payroll-report` (`PAYROLL_PII_KEY` only) |
| `oracle-credentials` (existing) | `ORACLE_HOST`, `ORACLE_PORT`, `ORACLE_SERVICE` -> `PAYROLL_SYNC_ORACLE_HOST`, `_PORT`, `_SERVICE`; `ORACLE_MGTDAT_USER`, `ORACLE_MGTDAT_PASSWORD` -> `PAYROLL_SYNC_ORACLE_USER`, `_PASSWORD` | `payroll-sync` Job and `payroll-hris-emp-dryrun` CronJob. Account MGTDAT (SELECT on MGTHRIS); no payroll-specific Oracle secret. Same values in staging and production. |
| `payroll-smtp-secret` | `PAYROLL_SMTP_PASSWORD` | `payroll-mailer`, mounted as a file at `/etc/payroll/smtp/PAYROLL_SMTP_PASSWORD` |
| `payroll-report-config` | `PAYROLL_REPORT_COMPANY_NAME`, `_LETTERHEAD` (lines joined by `\|`), `_TRANSFER_FEE` (optional, default 2200), `PAYROLL_SLIP_PERHATIAN`, `PAYROLL_SLIP_CONTACT_IT` | `payroll-report` via `envFrom` (the whole secret) |
| `goapps-auth-secret` (existing) | `JWT_ACCESS_SECRET` | API (must be the same as IAM) |
| `ghcr-secret` (existing) | `.dockerconfigjson` | every payroll pod |

Notes:
- `OWNER_USER` **must be `payroll_migrator`** (LOGIN). `payroll_owner` is NOLOGIN and cannot authenticate; objects are still owned by `payroll_owner` because `bootstrap.sql` sets `role = 'payroll_owner'` for `payroll_migrator` in `payroll_db`.
- `payroll_recon` is a LOGIN member of the NOLOGIN group `payroll_ro` (D-77). Do not put `payroll_ro` in `RO_USER`.
- `APP_PASSWORD` must equal the `"payroll_app"` entry in secret `pgbouncer-vps-userlist` (namespace `database`).
- `PAYROLL_REPORT_COMPANY_NAME` is required by the report config; without it `payroll-report bank` fails. Bank branch, escrow account and the two signers are per division in table `pyr_report_division` (D-121), not in the Secret. `PAYROLL_REPORT_LOGO` is optional and needs a file in the image/mount, so it is not part of the Secret.
- Host, port, user and from-address of SMTP are plain env in `mailer-job.yaml` (`mail.mutugading.com:465`, TLS, `mgtpayslip@mutugading.com`); only the password is secret.
- `PAYROLL_PII_KEY` and `PAYROLL_PII_HMAC_KEY`: >= 32 bytes each, **different** (`config.ValidatePIIKeys` rejects equal or sample values outside development). Generate once per environment: `openssl rand -hex 32` twice.

### PII key escrow

Losing either key makes every encrypted PII column (NIK, NPWP, bank account) unreadable; the HMAC key also drives the blind index. So:
1. Generate the two values once, store both in the password manager (`goapps/<env>/payroll/pii_key`, `goapps/<env>/payroll/pii_hmac_key`) **before** creating the Secret, plus one sealed offline copy held by a second person.
2. Never rotate after data is loaded without a re-encryption task of the `pyr_*` columns; no such tool exists yet.
3. Never `base64 -d` a value into a shared terminal, doc, chat or commit. Verify key names only:

```bash
NS=goapps-staging   # or goapps-production
for s in payroll-db-secret payroll-pii-secret oracle-credentials payroll-smtp-secret payroll-report-config; do
  echo "== $s"; kubectl get secret "$s" -n "$NS" -o jsonpath='{.data}' | jq 'keys'
done
kubectl get secret payroll-db-secret -n "$NS" -o jsonpath='{.data.OWNER_USER}' | base64 -d; echo   # must print payroll_migrator
```

---

## 3. DB user map

| Role | Type | Used by | Connection |
|---|---|---|---|
| `payroll_owner` | NOLOGIN, owns DB + objects | (via `payroll_migrator`) | - |
| `payroll_migrator` | LOGIN, limit 2, `role = payroll_owner` in `payroll_db` | `payroll-migrate` (`migrate up` + `grants.sql`) | direct VPS |
| `payroll_app` | LOGIN, limit 40, `search_path=payroll` | API (via PgBouncer), `payroll-report`, `payroll-mailer` (direct) | PgBouncer / direct |
| `payroll_etl` | LOGIN, limit 5, `search_path=payroll_stg` | `payroll-sync` | direct VPS |
| `payroll_recon` | LOGIN, limit 5, read-only, member of `payroll_ro` | `payroll-recon`, `check_ready.sql` | direct VPS |
| `payroll_ro` | NOLOGIN group | holds read grants and `p_ro` RLS policies | - |

Roles, database and schemas come from `bootstrap.sql`, **not** from `scripts/postgres/new-service-db.sh` (that script only knows `<svc>_owner|_app|_ro`).

---

## 4. Order of operations (per environment)

`NS` = `goapps-staging` | `goapps-production`; `ENV` = `staging` | `production`; `HOST` = `192.168.0.60` | `192.168.0.40`.

### Step 1 — secrets
Create the five secrets (§2). Verify with the loop in §2.

### Step 2 — bootstrap (DBA, once per cluster, as superuser on the VPS)
Copy `deploy/bootstrap.sql` from the backend repo (`services/payroll/deploy/bootstrap.sql`, same file as the dev stack's) to the VPS and run:
```bash
sudo -u postgres psql -X -v ON_ERROR_STOP=1 \
  -v pw_app='<..>' -v pw_etl='<..>' -v pw_recon='<..>' -v pw_mig='<..>' \
  -f bootstrap.sql
```
(Passwords per `goapps/<env>/postgres/<role>`; avoid shell history, e.g. `\set` lines from a hidden prompt.) It creates the roles, `payroll_db`, schemas `payroll` / `payroll_stg`, CONNECT/TEMP and USAGE grants, and (only if the roles exist) CONNECT + read for `monitor` and `backup_ro`.
Idempotency: it is a one-time `CREATE`; on an existing cluster do not re-run, diff first.

### Step 3 — pg_hba, exporter, backup (DBA, on the VPS)
`new-service-db.sh` steps 4-6 are hard-wired to `<svc>_owner,<svc>_app`, so for payroll do them by hand, same effect (backup the file first, `pg_reload_conf()`, check `pg_hba_file_rules` for errors):
- **pg_hba**: `hostssl payroll_db payroll_app,payroll_etl,payroll_recon,payroll_migrator 192.168.0.0/24 scram-sha-256`, before the `hostssl all ilham,...` anchor line.
- **monitor**: append `,payroll_db` to the DATABASE column of the `host ... monitor 127.0.0.1/32` line, and to `--include-databases=` in `/etc/default/prometheus-postgres-exporter` (then `systemctl restart prometheus-postgres-exporter`); raise `monitor` CONNECTION LIMIT by 1.
- **backup**: add `payroll_db` to `DATABASES="..."` in `/etc/goapps/pg-backup.env`.
- Already in git (no action): Grafana `datname` regex and deadlock alert include `payroll_db`; the non-public-schema alert allow-lists `payroll_db.payroll|payroll_stg` (see `postgres-vps-monitoring.md`).

> TODO (not verifiable from this repo): whether the VPS `pg_hba.conf` and `pg-backup.env` of each environment already carry `payroll_db`. Check with `sudo grep payroll_db /etc/postgresql/18/main/pg_hba.conf /etc/goapps/pg-backup.env` before editing.

### Step 4 — PgBouncer
`base/pgbouncer-vps/pgbouncer.ini` and both overlay `pgbouncer.ini` already define key `payroll_db`. Add `"payroll_app" "<password>"` to secret `pgbouncer-vps-userlist` (namespace `database`; see `docs/db-v2-cutover.md` §1), then **always restart** (the ConfigMap has no hash suffix, so a sync alone does not reload it; skipping this gives `no such database: payroll_db`):
```bash
kubectl rollout restart deploy/pgbouncer-vps -n database && kubectl rollout status deploy/pgbouncer-vps -n database
```

### Step 5 — register the ArgoCD Application (one-time, manual)
Nothing applies `argocd/apps/**` automatically (same trap as PPC, see `ppc-service-deployment.md` Step 5a):
```bash
kubectl apply -f argocd/apps/staging/payroll-service.yaml      # staging cluster
kubectl apply -f argocd/apps/production/payroll-service.yaml   # production cluster
```
The overlay `images.newTag` is `latest` until Image Updater writes a bare-SHA tag after the first CI build; with no image in GHCR the pod goes `ImagePullBackOff`.
> TODO: record here the first image tag / CI workflow name once the first build exists (not in this repo yet).

### Step 6 — NetworkPolicy for the Jobs (deny ingress to CLI/migrate pods)
No separate apply: NetworkPolicy `payroll-jobs-deny-ingress` is part of `jobs/migrate` and goes in with Step 7, so it exists before any CLI Job runs. The API's own policy is in `base/networkpolicy.yaml` and is synced by ArgoCD.

### Step 7 — migrate (+ grants), one Job, before the rollout
`<TAG>` = the image tag for this release (the Deployment's tag once Image Updater has written it, else the GHCR SHA tag).
```bash
kustomize build services/payroll-service/overlays/$ENV/jobs/migrate | sed "s|IMAGE_TAG|<TAG>|" | kubectl apply -f -
kubectl wait -n $NS --for=condition=complete job/payroll-migrate --timeout=10m
kubectl logs -n $NS job/payroll-migrate --all-containers
```
This renders ConfigMap `payroll-cli-config` + Job `payroll-migrate` + NetworkPolicy `payroll-jobs-deny-ingress` (nothing else; `jobs/templates` is never applied as a set), which must exist before any CLI Job (Step 9). The Job has two parts:
1. initContainer `payroll-migrate`: `migrate up` (version table **`schema_migrations_payroll`** in schema `payroll`, via `x-migrations-table`), then copies `/app/deploy/grants.sql` to an emptyDir.
2. container `payroll-grants` (`postgres:18.6-alpine`): `psql -f grants.sql` as `payroll_migrator`. Migrations carry no GRANT/REVOKE (ADR 0001); without this step new tables are not visible to `payroll_app`/`payroll_recon`.

If grants fail on `lock_timeout` (10 s): `kubectl delete job payroll-migrate -n $NS`, re-apply (`migrate up` is then a no-op). `ttlSecondsAfterFinished` is 3600, so delete the finished Job before re-running within the hour. Dirty migration: `migration-troubleshooting.md`.

### Step 8 — check_ready (read-only gate before the rollout)
Needs `psql` and network access to the VPS (e.g. from the DBA host); `<N>` = last migration number in the image (`ls services/payroll/migrations/postgres | tail -1` in the backend repo). `grep -c '^FAIL'` must print 0.
```bash
psql "postgres://payroll_recon@$HOST:5432/payroll_db?sslmode=require" -v ON_ERROR_STOP=1 \
     -v expect_version=<N> -f check_ready.sql > /tmp/check_ready.txt   # file is /app/deploy/check_ready.sql in the image
grep -c '^FAIL' /tmp/check_ready.txt
```

### Step 9 — IAM migrate (menu, permissions, roles live in IAM, not in `payroll_db`)
`payroll_db` has no seed Job. Payroll's menu and `payroll.*` permissions come from **IAM** migrations (backend `services/iam/migrations/postgres/`: `…seed_payroll_menu_and_permissions`, `…seed_payroll_master_global_permissions`, `…seed_payroll_component_permissions`, `…seed_payroll_taxstatus_permission`). Skip this and the pages load by URL while the sidebar stays empty (the PPC incident, `ppc-service-deployment.md` Step 6b). Run with the IAM image that contains them:
```bash
./scripts/iam-setup.sh $NS migrate      # database iam_db, table schema_migrations_iam
```
Then check as a DBA on the VPS: `SELECT version, dirty FROM schema_migrations_iam;` on `iam_db` shows `dirty = false` and a version at or above the payroll migrations. Users must log out and in again to see the menu.

### Step 10 — rollout and reference data
1. Sync the Application. Staging is automatic. **Production is manual** (ArgoCD web UI, one app; the `Sync ArgoCD` workflow syncs ALL production apps with `--prune`, see PPC runbook §4).
2. `kubectl rollout status deploy/payroll-service -n $NS`; `kubectl get pods -n $NS -l app=payroll-service`; `/healthz` `/readyz` healthy; `kubectl get servicemonitor payroll-service -n $NS`.
3. Reference data (once, API with `payroll.*` admin): currency IDR, company MGT (note `<CID>`), divisions SOLO and JAKARTA, user scopes. Optional mail accounts: `seed_mail_account.sql` as `payroll_migrator`. Steps and variables: backend `runbook-golive.md` §1 (7)-(8).
4. Two API accounts must exist before rehearsal/go-live: maker and checker (maker != checker, D-80 (5)); see backend `runbook-golive.md` §0.
5. Before any BANK export (`payroll-report bank` or the BANK API), fill the bank text per division in UI master company "Laporan bank per divisi" (table `pyr_report_division`, D-121): SOLO and JAKARTA each need bank branch, escrow account, signer 1 and signer 2 (name + title). Without a complete row the export fails; there is no fallback to Secret values.

Production differences: namespace `goapps-production`, VPS `192.168.0.40`, manual ArgoCD sync, real data only (D-68; `sync dummy-*` refuses `APP_ENV=production`).

---

## 5. Operator CLI Jobs (templates)

Four templates, rendered per environment, **not applied as a set**: render, set the image tag, pick one Job with `yq`, set `args`, apply. `ConfigMap payroll-cli-config` (Step 7) must already exist. Each Job has `backoffLimit: 0` and `ttlSecondsAfterFinished: 3600`. Output goes to `/out` (emptyDir, salary data): `kubectl cp` it out before the pod disappears; `/tmp` is writable, the root filesystem is read-only. `APP_ENV` comes from the overlay patch `cli-app-env.yaml` (`staging` | `production`).

```bash
kustomize build services/payroll-service/overlays/$ENV/jobs/templates | sed "s|IMAGE_TAG|<TAG>|" \
  | yq 'select(.metadata.name == "payroll-<cli>") | .spec.template.spec.containers[0].args = [<ARGS>]' | kubectl apply -f -
kubectl logs -n $NS -f job/payroll-<cli>
```

| Job | DB role / DSN env | Example `args` (verified against CLI `-h` by T028v) |
|---|---|---|
| `payroll-sync` | `payroll_etl` / `PAYROLL_ETL_DSN` | `["att","-dsn","$(PAYROLL_ETL_DSN)","-company","<CID>","-yymm","202701","-division","SOLO"]`, `["snapshot","-dsn","$(PAYROLL_ETL_DSN)","-company","<CID>","-yymm","202701","-division","SOLO"]` |
| `payroll-report` | `payroll_app` / `PAYROLL_APP_DSN` | `["bank","-yymm","202701","-division","SOLO","-company","<CID>","-transfer-date","<YYYY-MM-DD>","-out","/out/bank.xlsx"]`, `["slip","-yymm","202701","-division","SOLO","-company","<CID>","-out","/out/slip"]`, `["gl","-yymm","202701","-division","SOLO","-company","<CID>","-out","/out/gl.xlsx"]` |
| `payroll-mailer` | `payroll_app` / `PAYROLL_APP_DSN` | `["create","-yymm","202701","-division","SOLO","-company","<CID>"]`, `["send","-batch","<BATCH>","-yymm","202701","-division","SOLO","-company","<CID>","-wait"]` |
| `payroll-recon` | `payroll_recon` / `PAYROLL_RECON_DSN` | `["diff","-yymm","202701","-division","SOLO","-company","<CID>","-target","run:<RUN_ID>","-out","/out/recon.json"]` |

- `payroll-sync` initial load runs a script (`command` overridden, `activeDeadlineSeconds`, memory 4Gi, dump copied into `/out/dump`): full procedure in backend `runbook-golive.md` §2.3. `payroll-recon validate ... -dump` also needs the memory raised to 4Gi.
- `PAYROLL_*_DSN` use `host=$(PAYROLL_PG_HOST) port=5432 dbname=payroll_db ... sslmode=$(PAYROLL_PG_SSLMODE)`, built from the ConfigMap and `payroll-db-secret` inside each Job; pass `-dsn "$(PAYROLL_ETL_DSN)"` for `sync`.
- `payroll-recon` against production must point at a **copy** database for the legacy comparison (backend `runbook-golive.md` §5.2); `PAYROLL_RECON_DSN` then needs overriding.
- `payroll-mailer` and `payroll-report` hold an advisory lock per session: keep `PG_HOST` on the VPS, never `pgbouncer-vps`.
- Full flag sets: `docs/runbook-golive.md` of the backend (§2-§5); each CLI prints its usage with `-h`.

### Scheduled slip mailer (CronJob `payroll-mailer`, T224, D-123)

Slip batches are queued from the UI/API (`/hr/payroll/distribution`); `payroll-api` never talks SMTP. Sending is done by CronJob `payroll-mailer` (`base/jobs/cronjobs/payroll-mailer.yaml`): `*/5 * * * *` Asia/Jakarta, `concurrencyPolicy: Forbid`, runs `mailer send-due -yes` (all DRAFT/RUNNING batches whose scheduled time is empty or due, one batch per lock). Same secrets/env/securityContext as the `payroll-mailer` Job template. Applied by hand, not by ArgoCD.

- **Ships `suspend: true`** in base and both overlays. It sends REAL email: open it only after T028g5 (SMTP proven from the cluster) **and** go-live of the period being sent.
- Render and apply (CronJob only; the `hris-emp` dry-run lives in the same kustomization):
  ```bash
  kustomize build services/payroll-service/overlays/$ENV/jobs/cronjobs | sed "s|IMAGE_TAG|<TAG>|" \
    | yq 'select(.metadata.name == "payroll-mailer")' | kubectl apply -f -
  ```
- Open / close: `kubectl patch cronjob payroll-mailer -n $NS -p '{"spec":{"suspend":false}}'` (and `true` to stop). Re-applying the manifest resets it to suspended; patch again afterwards.
- **DSN must be a direct Postgres connection**, never PgBouncer: `send-due` uses a session-level `pg_try_advisory_lock` per batch, which breaks under `pool_mode = transaction`. The CronJob builds `PAYROLL_APP_DSN` from ConfigMap `payroll-cli-config` (`PG_HOST` = the VPS, as the Job templates do); do not point `PG_HOST` at `pgbouncer-vps`.
- **Known failure loop:** if a batch was created from run X but the ACTIVE run is now Y, `send-due` fails with "batch dibuat dari run X, ACTIVE sekarang Y" and the Job exits 1 on **every** tick (every 5 min, a failed Job each time, Grafana backup/job alerts) until the batch is cancelled from the UI (`Cancel`, reason >= 5 characters) or the run is restored. Cancel the stale batch; do not delete the failed Jobs as a fix.
- Check: `kubectl get cronjob,job -n $NS -l component=cli`; logs `kubectl logs -n $NS job/<job>` (one line per batch plus `batch_diproses=N`).
- Rollback = suspend. Items already SENT are not re-sent; failed ones follow the retry rules in the app (Retry/Resend from the UI).

---

## 6. Rollback

```bash
kubectl rollout undo deployment/payroll-service -n goapps-production
# or from the ArgoCD UI: roll back payroll-service-production to the previous revision
```
Image Updater writes a new tag to git; roll back by reverting that commit too, otherwise the next sync re-applies it.

**Migrations are not auto-reverted.** `grants.sql` is declarative and re-run on every migrate Job, so a forward fix is preferred. If a migration must come out, run `migrate ... down 1` deliberately as `payroll_migrator` with the **same image tag as the migration that is being undone**, then re-run the migrate Job (grants). Afterwards check the dirty flag (version table in schema `payroll`):
```sql
SELECT version, dirty FROM payroll.schema_migrations_payroll;
-- dirty = true: the migration aborted mid-way; fix the schema by hand, then
-- UPDATE payroll.schema_migrations_payroll SET dirty = false WHERE version = <n>;   -- needs the owner; payroll_app has SELECT only
```
> TODO: there is no `down` Job template. A one-off Job would reuse `base/jobs/migrate/migrate-job.yaml` with the initContainer command changed to `/app/migrate -path /app/migrations -database "$DATABASE_URL" down 1`; not exercised yet.

Business rollback of a go-live period (do not run `bank`, `slip`, `mailer send`; `cancel` batches) is in backend `runbook-golive.md` §5 (4). General dirty-migration drill: `migration-troubleshooting.md`.

---

## 7. Backup and alerting

- `payroll_db` is dumped by `pg-backup.timer` on the VPS when listed in `DATABASES` of `/etc/goapps/pg-backup.env` (Step 3); `backup_ro` has CONNECT and SELECT on `payroll` / `payroll_stg` from `bootstrap.sql`. The old in-cluster CronJobs (`base/backup/cronjobs`) are not involved.
- The dump contains encrypted PII and salary data; it is useless without the PII keys, which are **not** in the backup. Keep the escrow of §2 separate.
- Alerts: PostgreSQL alerts in `postgres-vps-alerts.yaml` already include `payroll_db` (deadlocks) and allow-list its schemas; see `postgres-vps-monitoring.md`. The service dashboard variable lists `payroll-service`. `base/monitoring/` is applied by hand (`install-monitoring.sh`), not by ArgoCD.
