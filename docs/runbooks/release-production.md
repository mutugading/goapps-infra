# Runbook: Release production

The only path that changes production: **Actions → Release production → Run workflow** on `main`
(`.github/workflows/release-production.yml`, logic in `scripts/release/{plan,deploy}.sh`).
`Sync ArgoCD` is staging-only.

> Status: P3 (2026-12). Production has **no PreSync migrate hook yet** (P4). Until P4 merges,
> run the prod migrations by hand **after** the deploy job, as the summary tells you.
> Full runbook (dirty DB, lock/deadline, rollback, new service) comes in P5.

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
6. **P3 only:** if the summary shows "ACTION: run the production migrations now", run on the prod host:
   `./scripts/finance-setup.sh goapps-production migrate` (and/or `iam`/`ppc`), then re-check the app.

## Failure / rerun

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
