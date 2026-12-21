# Runbook: Release production

The only path that changes production: **Actions → Release production → Run workflow** on `main`
(`.github/workflows/release-production.yml`, logic in `scripts/release/{plan,deploy}.sh`).
`Sync ArgoCD` is staging-only.

> Status: P4 (2026-12). finance_db, iam_db and ppc_db migrate on production as an ArgoCD
> **PreSync hook** inside the app sync (same `base/components/migrate-hook` as staging). No manual
> migrate step. Full runbook (dirty DB, lock/deadline, rollback, new service) comes in P5.

## Inputs

| input | use |
|---|---|
| `mode` | `release` = promote the staging tags + sync. `sync-only` = re-sync prod as it is on `main` (no tag change). |
| `oracle_signoff` | Only when the plan says Oracle files changed: DBA ticket (`ABC-123`) or `https://` evidence. The workflow never touches Oracle; the DBA runs `services/finance/deploy/oracle-dba/*.sql`. |
| `force` | `release` with no tag change: sync anyway. |
| `dry_run` | Plan only. No approval, no deploy. Use it to preview. |

## Normal release

1. Run with `dry_run: true` first (optional). Read the job summary: PROD → STAGING table, commits,
   migrations per DB, warnings, blockers.
2. Run with `mode: release` (and `oracle_signoff` if needed).
3. Job **Plan** ends. If it says "Nothing to release", the run is green and stops.
4. Job **Deploy** waits: **Review deployments → production → Approve and deploy**. Then a 5-minute wait timer.
5. Deploy: release App token → commit `chore(prod): release ...` to `main` as `goapps-release-bot[bot]`
   (trailers `Release-Run`, `Plan-Sha`, `Dispatched-By`) → sync each app in plan order
   (migrating services, then their dependents, then frontend), each `sync --revision <sha> --prune` + `wait`,
   stopping at the first failure → verify `MIGRATE_RESULT` (only DBs whose hook runs on production) → smoke.
6. Migrations: the sync of `finance-service-production` / `iam-service-production` / `ppc-service-production`
   first runs the PreSync Job `<svc>-migrate` (direct to `192.168.0.40:5432` as `<svc>_owner`,
   `lock_timeout=10s`, `client_connection_check_interval=5s`, deadline 900s, no retry). Deploy then reads
   `kubectl logs job/<svc>-migrate -n goapps-production | grep MIGRATE_RESULT` and requires
   `ok version=<planned max>`. Anything else (`skip` in mode release, other version, `dirty=`, `error=`,
   no line) fails the job **before** the dependents (worker, frontend) sync, and opens/comments a
   `ci-failure` issue. A hook that exits non-zero already fails the sync itself; old pods keep serving.
   The hook log is kept 1 day (`ttlSecondsAfterFinished`).
7. Only if the summary shows "ACTION: run these production migrations now": a changed DB has no prod hook
   (not the case for finance/iam/ppc). Run the listed `scripts/<svc>-setup.sh goapps-production migrate`.

## Failure / rerun

- Hook failed (`MIGRATE_RESULT error=...` / `dirty=...`): read the hook log (command above), fix the cause.
  `dirty=<V>`: the file `<V>` failed half-way; check `SELECT version, dirty FROM schema_migrations_<svc>` via
  the tunnel, repair by hand, then `migrate force <V-1>` (one-off Job from `overlays/production/jobs`) and
  re-run the release. ArgoCD retry is `limit: 1` on these apps: a dirty DB is never fixed by a retry.
- Plan blocked: fix the cause (register the migration dir in `services/registry.yaml`, add `oracle_signoff`,
  wait for a SHA staging tag) and run again. Nothing was changed.
- Deploy failed after the commit: **Re-run failed jobs**. The commit is skipped (tags already on `main`) and the
  sync resumes. Or run `mode: sync-only`.
- Push rejected 3×: check the App is installed on goapps-infra and is in the `Main Branch Protection` bypass list.

## Setup (done 2026-12-21) and TODO

- GitHub App `goapps-release-bot` (App ID 6320976, Contents RW, installed on goapps-infra only), env
  variable `RELEASE_APP_ID` + env secret `RELEASE_APP_PRIVATE_KEY` on `production`, bypass "always" in
  ruleset 17202732. `production`: reviewer ilramdhan, self-review allowed, wait 5 min, branch `main` only.
- **TODO:** `ARGOCD_TOKEN_PRODUCTION` is still an **organization** secret. Create a new ArgoCD token, store it as a
  `production` **environment** secret with the same name, then delete the org secret.
