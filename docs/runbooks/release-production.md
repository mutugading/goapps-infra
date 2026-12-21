# Runbook: Release production

The only path that changes production: **Actions → Release production → Run workflow** on `main`
(`.github/workflows/release-production.yml`, logic in `scripts/release/{plan,deploy}.sh`).
`Sync ArgoCD` is staging-only.

> Status: live since 2026-12-21 (first release run 50743266798). finance_db, iam_db and ppc_db migrate on
> production as an ArgoCD **PreSync hook** inside the app sync (same `base/components/migrate-hook` as
> staging). No manual migrate step. `scripts/*-setup.sh` is only for seed/backfill/emergencies.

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

## Dry-run

`dry_run: true` runs only **Plan** (no approval, no deploy, no commit): prints PROD -> STAGING, commits,
migrations per DB, blockers, and renders + kubeconform-checks the prod overlays with the planned tags. Do it
before every release that carries migrations or Oracle files.

## Failed / dirty migration

1. Read the hook log: `kubectl logs job/<svc>-migrate -n goapps-production | grep -E 'MIGRATE_RESULT|error'`
   (kept 1 day). Old pods keep serving: nothing is broken for users yet.
2. `error=lock`/timeout (see next section) -> retry. `error=up` or `dirty=<V>` -> the file `<V>` failed half-way
   (each file is one transaction, but check `SELECT version, dirty FROM schema_migrations_<svc>` via the
   tunnel as `<svc>_ro`/DBA).
3. Inspect what was applied, repair by hand if needed (DBA), then `migrate force <V-1>` through a one-off Job
   from `services/<svc>/overlays/production/jobs` with a `command` override. **Never** `force <V>` over a
   half-applied file.
4. **Fix forward**: merge a corrected migration with a NEW newer timestamp (never edit a merged file), let it
   reach staging, then run a new release. Retry is `limit: 1`: a dirty DB is never fixed by retrying.

## Lock / timeout

`MIGRATE_RESULT error=...lock timeout` = another session holds `pg_advisory_lock` (a concurrent hook, a manual
`migrate`, or an orphan backend). The hook sets `lock_timeout=10s` and `client_connection_check_interval=5s`,
so a killed pod's backend dies within seconds. If it persists, the DBA checks `pg_stat_activity`
(`application_name`/`state`, `pg_locks` advisory) and `pg_terminate_backend(<pid>)` on the stuck session, then
re-run the failed Deploy job. Deadline kill (exit 137, 900s) leaves `dirty=t`: treat as a dirty migration.

## Migration OK but the rollout fails

The DB is already ahead (expand/contract keeps it compatible with the old image). Do not roll the DB back.
Check `kubectl rollout status` / pod events for the failing Deployment, fix forward with a new release, or
roll the app back (next section). Re-running the release is idempotent: the hook reports `skip` (DB at
version), then the app syncs.

## Rollback

- App: `argocd app rollback <app>-production <history-id>` (or revert the `chore(prod): release` commit on
  `main` via PR and run `mode: sync-only`). The PreSync hook runs again and logs `skip` (DB ahead of the old
  image): this is expected and exit 0.
- DB: **never an automatic `down`.** Migrations are expand/contract, so the old image works on the new schema.
  A real schema revert is a new forward migration, reviewed like any other.
- A revert-only commit by hand is not needed for an emergency: rollback first, then fix git.

## Oracle sign-off

Plan blocks when `services/finance/deploy/oracle-dba/*` changed. The DBA runs the scripts out of band on
Oracle ERP (nothing in this repo or workflow touches Oracle); pass the ticket or evidence URL as
`oracle_signoff`. Do not run Oracle DDL yourself.

## Adding a new service

1. `services/registry.yaml` entry (`source_dir`, `databases`, `apps`, `deployment`, `health`). Use
   `deployed: false` until it ships. The backend CI job "Infra registry check" fails a PR that adds
   `services/<x>/migrations` without an entry here.
2. `services/<svc>/base/hooks/` (migrate Job + `base/components/migrate-hook`), overlays for staging and
   production, `hook_envs: [staging, production]` in the registry. `scripts/ci/check-registry.sh` validates it.
3. ArgoCD Applications in `argocd/apps/{staging,production}/` and `kubectl apply -f` them by hand
   (Applications are not GitOps-managed).
4. New workflow on the self-hosted runners? Add it to the runner group (lesson 1).
5. Payroll: stays `deployed: false` until infra#163 converts `payroll-migrate` to the hook layout (open).

## Lessons from the first release (2026-12-21)

1. The org runner group `goapps-vps` (id 3) is `restricted_to_workflows`. Every new workflow that uses the
   self-hosted runners must be added to `selected_workflows` (`@refs/heads/main`), otherwise the job waits
   forever while runners sit idle. An already-queued job is not picked up after the change: cancel and re-run.
2. Apps sync one by one in plan order (~6 min for 6 apps); a failing app stops the apps after it.
3. Applying the prod Application `retry.limit: 1` needs a manual
   `kubectl apply -f argocd/apps/production/{finance,iam,ppc}-service.yaml` (Applications are not GitOps-managed).
4. `ARGOCD_TOKEN_PRODUCTION` is still an org secret (see TODO below).
5. Idea, not implemented: sync independent apps without migrations in parallel.
6. App OutOfSync with only `Job/<svc>-migrate` listed = a migrate Job created OUTSIDE ArgoCD (`scripts/<svc>-setup.sh`
   or `kubectl apply -k .../jobs`) without the `argocd.argoproj.io/hook` annotation. ArgoCD compares hook Jobs only
   while they carry that annotation; a same-name Job without it is an extraneous resource of the app (ArgoCD
   2.13 `controller/state.go`: hooks are skipped by `isHook(live)`). Fixed by keeping `hook: PreSync` in
   `base/hooks/migrate-job.yaml` (manual path too). Clear an existing one without re-running a migration:
   check it is finished and un-annotated, then `kubectl -n goapps-production delete job <svc>-migrate` and refresh
   the app. The next release recreates the hook Job anyway (BeforeHookCreation).

## Setup (done 2026-12-21) and TODO

- GitHub App `goapps-release-bot` (App ID 6320976, Contents RW, installed on goapps-infra only), env
  variable `RELEASE_APP_ID` + env secret `RELEASE_APP_PRIVATE_KEY` on `production`, bypass "always" in
  ruleset 17202732. `production`: reviewer ilramdhan, self-review allowed, wait 5 min, branch `main` only.
- `ARGOCD_TOKEN_*`: replace the admin tokens with the least-privilege `ci` account, see "ArgoCD CI token" below.

## ArgoCD CI token

Account `ci` (apiKey only, no login) with `role:ci`: `applications get` + `sync` on `goapps/*-staging` and
`goapps/*-production` only (covers `app get --hard-refresh`, `app sync`, `app wait`). Defined in
`scripts/argocd-values.yaml`, applied by `scripts/install-argocd.sh` (`-f` common + per-env `argocd-values-<env>.yaml`; `ENVIRONMENT=production|staging` is required). Only `argocd-cm` (`accounts.ci`)
and `argocd-rbac-cm` change; the upgrade restarts the ArgoCD pods briefly (cm checksum), apps keep running.
Do **production first**, then staging. `<env>` = `production` | `staging`, `<alias>` = the ssh alias of that server.

**a) On the server** (dry-run first, then apply):

```bash
cd ~/goapps-infra && git pull
helm repo add argo https://argoproj.github.io/argo-helm 2>/dev/null; helm repo update argo
export ENVIRONMENT=production   # or staging, on the staging server
helm template argocd argo/argo-cd -n argocd --version 7.7.5 \
  -f scripts/argocd-values.yaml -f scripts/argocd-values-${ENVIRONMENT}.yaml | kubectl diff -f -
```

Expect only: `argocd-cm` `accounts.ci`, `argocd-rbac-cm` `policy.csv`, `checksum/*` pod annotations and the
`argocd-redis-secret-init` helm-hook Job. **STOP** if the diff shows anything else (especially `url`,
`server.rootpath`, `server.insecure` or Deployment args): do not run the script, fix the values files first.
Then:

```bash
ENVIRONMENT=<env> ./scripts/install-argocd.sh
```

**b) Generate the token into a 0600 file** (admin password is read silently, nothing in argv):

```bash
umask 077; read -rs ARGOCD_ADMIN_PW; echo
POD=$(kubectl get pods -n argocd -l app.kubernetes.io/name=argocd-server -o jsonpath='{.items[0].metadata.name}')
printf '%s\n' "$ARGOCD_ADMIN_PW" | kubectl exec -i -n argocd "$POD" -- sh -c '
  read -r PW; S="--server localhost:8080 --plaintext"
  argocd login localhost:8080 --plaintext --username admin --password "$PW" >/dev/null &&
  argocd account generate-token --account ci --id gha-<env>-$(date +%F) $S' > ~/.argocd-<env>-token
unset ARGOCD_ADMIN_PW; wc -c ~/.argocd-<env>-token   # non-empty
```

**c) From the Mac** (environments `production` and `staging` both exist):

```bash
ssh <alias> 'cat ~/.argocd-production-token && rm ~/.argocd-production-token' | tr -d '\r\n' \
  | gh secret set ARGOCD_TOKEN_PRODUCTION -R mutugading/goapps-infra --env production
ssh <alias> 'cat ~/.argocd-staging-token && rm ~/.argocd-staging-token' | tr -d '\r\n' \
  | gh secret set ARGOCD_TOKEN_STAGING -R mutugading/goapps-infra --env staging
```

An environment secret overrides the org secret of the same name.

**d) Verify, then clean up.** Verify: run `Sync ArgoCD` (staging; uses the `staging` env secret), and for production a
`release-production` run (approval gate; a real release is the only test that syncs prod). Only after both are green:

```bash
# on each server, inside the argocd-server pod after an admin login: list + delete the old admin tokens
argocd account get --account admin --server localhost:8080 --plaintext      # token ids
argocd account delete-token --account admin <id> --server localhost:8080 --plaintext
# on the Mac: drop the org secrets, plus the unused ARGOCD_PASSWORD_* / ARGOCD_SERVER_* (no workflow uses them)
gh secret list --org mutugading | grep ARGOCD
gh secret delete ARGOCD_TOKEN_PRODUCTION --org mutugading   # repeat for _STAGING, ARGOCD_PASSWORD_*, ARGOCD_SERVER_*
```

**Rollback:** set the env secret back to an admin token (`argocd account generate-token` as admin) with the same
`gh secret set ... --env <env>`; the `ci` account can stay.
