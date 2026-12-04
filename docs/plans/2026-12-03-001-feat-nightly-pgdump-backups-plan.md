---
title: "feat: Nightly pg_dump backups for all CNPG Postgres databases (Issue 82)"
type: feat
date: 2026-12-03
status: completed
---

# feat: Nightly pg_dump backups for all CNPG Postgres databases (Issue 82)

## Summary

One uniform nightly `pg_dump` backup per Postgres database — 10 databases on the shared CNPG cluster, each dumped by its own CronJob running in the `postgres` namespace, writing custom-format dumps to per-app folders on the Unraid `Backups` share through the existing `smb-backups` StorageClass. One shared env-driven script drives all apps; manifests stay in each app's directory. Implements [Issue 82](https://github.com/Taegost/homelab-k8s/issues/82) with user-directed deviations from the issue text (see the decision log in Key Technical Decisions).

---

## Problem Frame

The cluster's Postgres redundancy is CNPG streaming replication — it survives node loss, but not cluster-wide loss (both nodes, storage corruption, or an accidental `DROP`). `docs/postgres-runbooks.md` defers WAL archiving/PITR pending an S3 endpoint, so today there is no logical backup at all. The only recent database dump is a hand-run `pg_dump` of honcho before its v3.7.0 upgrade. Issue 82 asks for automated nightly logical dumps to the Unraid `Backups` share as the interim disaster-recovery layer, with offsite shipping deferred to a separate B2 issue.

Rationale source: Issue 82 body (goal and acceptance criteria), confirmed and amended by user interview on 2026-12-03.

---

## Requirements

**Backup execution**

- R1. Each of the 10 CNPG databases — manyfold, authentik, mealie, n8n, firefly3, litellm, open-webui, librechat_rag, plane, honcho — is dumped nightly on a staggered schedule from 01:00 to 04:15 `America/New_York`, 15 minutes apart, with no job scheduled inside 02:00–02:59 ET (that hour does not exist on the spring-forward night, and Kubernetes silently skips jobs scheduled inside it once a year).
- R2. Dumps land on the Unraid `Backups` share in a per-app folder — `Backups/postgres/<app>-db-backups/` — via one dynamically provisioned `smb-backups` PVC per app (subDir template `${pvc.metadata.namespace}/${pvc.metadata.name}`).
- R3. Dump format is `pg_dump --format=custom` written directly to a timestamped `.dump` file (no gzip pipe); restores use `pg_restore`.
- R4. Jobs connect to `postgres-ro.postgres.svc.cluster.local:5432` (the replica service, bypassing the transaction-mode PgBouncer pooler) using the existing `<app>-db-credentials` Secret in the `postgres` namespace (keys `username`/`password`). No new secrets are created.

**Failure behavior and retention**

- R5. A job exits non-zero when the dump command fails or the output file is smaller than a configurable size floor; a green job always means a plausible backup file exists.
- R6. Each job prunes its own folder to the newest `MAX_BACKUPS` dumps (default 14 when unset), configurable per app through the CronJob's environment.

**Uniformity and documentation**

- R7. All 10 CronJobs use one shared script from a single ConfigMap and differ only in environment variables (database name) and schedule; manifest files live in each app's directory under `apps/<app>/`.
- R8. Documentation ships with the work: a dedicated backup process document with new-app guidance, a compounding-standard entry in `docs/solutions/`, and cross-links from the Postgres runbook, root README, and any other applicable place.
- R9. One documented test restore (`pg_restore` into a scratch database with a row-count sanity check) and one demonstrated failure path (bad password produces a non-zero exit) are executed and recorded — tracked in [Issue 91](https://github.com/Taegost/homelab-k8s/issues/91), whose body carries the full procedure and acceptance checklist.

#### R9.D1. Execution tracked in a dedicated Issue
**Decision:** R9's proofs are executed and recorded under [Issue 91](https://github.com/Taegost/homelab-k8s/issues/91), which carries the complete procedure (all-10 manual triggers, wrong-password proof, undersized-floor proof, `honcho` restore with extension pre-creation, retention check) and the acceptance checklist in its body; U4 executes against that Issue rather than tracking only inside the plan.
**Why:** User directive — post-deploy verification needs tracker-level visibility, self-contained in the Issue body, so it survives independent of the plan document.
**Source:** user, 2026-12-03 plan edit session ("An Issue should be opened to track this separately, with all required information put in its body").

#### Requirements.D1. R1 names the schedule window and 02:00–02:59 gap; DST rationale appears in both docs
**Decision:** R1 states the full 01:00–04:15 window and the reason nothing is scheduled 02:00–02:59 ET, and U3 requires the DST rationale in both the process doc's new-app guidance and the solutions entry's gotcha list.
**Why:** User correction — the requirement previously said only "starting 01:00, 15 minutes apart," hiding the deliberate time jump; the gap's reason must live in the backup documentation and the compounding standard, not only in the plan.
**Source:** user, 2026-12-03 plan edit session ("R1 still says 'starting at 01:00' and doesn't reference the time jump between 2 and 3am. Also, we need to make sure that gap is explicitly noted in the backup and standards documentation").

#### Requirements.D2. Retention is per-app configurable, default 14
**Decision:** Prune count comes from a `MAX_BACKUPS` env var per CronJob; the script defaults to 14 when it is unset.
**Why:** User directive — retention should be tunable per app (e.g. a high-churn database keeping more dumps) without a script change, while every app that doesn't care gets the 14-dump default from Issue 82.
**Source:** user, 2026-12-03 plan edit session ("For R6, I would like to have the backup retention configurable per-app, with a 14-day default if not specified. Make sure that change is propagated to all the Implementation tasks as well").

---

## Key Technical Decisions

- KTD1. **One shared backup script as a single ConfigMap in `postgres` (`apps/postgres/`), driven entirely by env vars.** Ten identical CronJob specs; only app-derived resource names, `DB_NAME`, secret name, and schedule differ. Matches the user's minimum-working-parts directive — amended by Requirements.D2 (retention per-app tunable via `MAX_BACKUPS`, default 14 when unset; no app sets an override initially, so the specs stay identical).

#### KTD1.D1. KTD1 diff list corrected to match U2
**Decision:** KTD1's exception list reads "only app-derived resource names, `DB_NAME`, secret name, and schedule differ" — matching the U2 Goal's exception list and the per-app parameter table, instead of the narrower "only `DB_NAME` and schedule differ".
**Why:** The narrower list contradicted the U2 Goal and the Risks secret-name irregularity note (librechat's hyphenated secret); a reader taking KTD1 at face value would miss those diffs — the exact copy error the U2 table exists to prevent.
**Source:** review agent coherence, 2026-12-03 doc-review round 1.
- KTD2. **Client image pinned to `postgres:18.3`** — exact match to the cluster's `ghcr.io/cloudnative-pg/postgresql:18.3` pin in `apps/postgres/cluster-postgres.yaml`. Cluster upgrades must bump this tag in the same change (documented in the process doc).
- KTD3. **Read from the replica (`postgres-ro`), never the pooler.** `pg_dump` is incompatible with PgBouncer transaction pooling — the exception class already documented in `docs/postgres-runbooks.md`. Dumping the replica also keeps read load off the primary. Made dump-safe by `hot_standby_feedback: "on"` on the Cluster (KTD3.D1): without it, WAL replay on the standby can cancel a long dump read after `max_standby_streaming_delay` (default 30s).

#### KTD3.D1. Replica reads made dump-safe by hot_standby_feedback
**Decision:** KTD3's replica reads are backed by `hot_standby_feedback: "on"` under `spec.postgresql.parameters` in `apps/postgres/cluster-postgres.yaml` (U2 edit) — the KTD no longer relies on the standby's default replay behavior.
**Why:** `pg_dump` scans can outlive `max_standby_streaming_delay` (default 30s), and the standby then cancels the query ("canceling statement due to conflict with recovery") — the failure is loud in the Job log but that night's backup silently doesn't happen. The parameter is the canonical fix; CNPG applies it with a one-at-a-time instance restart.
**Source:** user, 2026-12-04 review adjudication (selected variant 1a and directed the out-of-scope amendment — Scope Boundaries.D2).
- KTD4. **No NetworkPolicy added.** The `postgres` namespace has no default-deny; SMB writes go through the CSI-mounted filesystem (the node plugin does the network I/O, not the job pod), so pods need no SMB egress. If `postgres` ever gains default-deny, the jobs need DNS + 5432 egress rules — noted in the process doc.
- KTD5. **`timeZone: America/New_York` on every CronJob** per existing repo convention (`apps/firefly3/cronjob-firefly3-cron.yaml`); otherwise schedules are UTC. The container env also sets `TZ=America/New_York` so dump filename timestamps match the ET schedule, the doc table, and Unraid browsing (U1 env contract) — otherwise stamps render in UTC (KTD5.D1).

#### KTD5.D1. TZ env var keeps filename stamps on Eastern Time
**Decision:** KTD5's `timeZone` setting is joined by `TZ=America/New_York` in the container env of all 10 jobs, so dump filename timestamps read ET.
**Why:** `timeZone` controls only when cron fires — the postgres image's clock stays UTC, so the 01:00 ET job would stamp `...-0600`. Retention is unaffected (UTC sorts monotonically), but every filename, the doc table, and Unraid browsing would disagree with the ET schedule by 4–5 hours.
**Source:** user, 2026-12-04 approved review agent feasibility/adversarial's proposal.

#### Key Technical Decisions.D1. Backup jobs run in the postgres namespace; no secret duplication
**Decision:** All 10 backup CronJobs and their PVCs deploy to the `postgres` namespace, reading the existing `<app>-db-credentials` secrets there; no credential secret is copied into any app namespace. Per-app backup folders are preserved through per-app PVC names, which the `smb-backups` subDir template (`${namespace}/${pvc-name}`) maps to `Backups/postgres/<app>-db-backups/`.
**Why:** The issue assumed the per-app `username`/`password` secret existed in each app's namespace — it does not (app namespaces use ad-hoc names/keys like `n8n`/`database-password`). The user ruled that duplicating a secret that should only live in `postgres` is unacceptable, and accepted `Backups/postgres/` as the share root as long as each app gets its own folder. Bound units: U2 (all files), U3 (doc layout description).
**Source:** user, 2026-12-03 plan interview ("If per-app namespacing means we have to duplicate a secret that should ONLY be in the postgres namespace, then that option is out… It's fine if all of the backups happen under a `postgres` share, as long as they go into individually-named folders for each app").

#### Key Technical Decisions.D2. Per-app manifests stay in the app folder despite targeting the postgres namespace
**Decision:** `cronjob-<app>-db-backup.yaml` and `persistentvolumeclaim-<app>-db-backups.yaml` live under `apps/<app>/` with `namespace: postgres` set explicitly.
**Why:** The user wants one place per app for all modifications to that app, consistent with the existing standard (WordPress CRDs in app dirs → `mariadb` namespace). ArgoCD Applications here use `project: default`, which places no destination restrictions. Bound units: U2 (file placement).
**Source:** user, 2026-12-03 plan interview ("I would like to keep the manifests for each application within the app folder itself, even though it's going in a different namespace").

#### Key Technical Decisions.D3. Drop the pg_dumpall globals job
**Decision:** No `pg_dumpall --globals-only` CronJob; git is the source of truth for roles and passwords.
**Why:** Roles and passwords are already fully declarative (`spec.managed.roles` in `apps/postgres/cluster-postgres.yaml` + sealed secrets); repo convention forbids manual role changes, so the globals dump could only capture drift that should not exist. A rebuild via ArgoCD recreates everything the globals dump would have captured.
**Source:** user, 2026-12-03 plan interview ("Yes, drop the globals job. That stuff is in source control").

#### Key Technical Decisions.D4. Custom format, no gzip pipe
**Decision:** `pg_dump --format=custom` writes the `.dump` file directly; no gzip in the pipeline.
**Why:** Custom format is already zlib-compressed internally — the gzip pipe double-compresses for near-zero gain, wastes CPU nightly, and adds a pipe whose exit-code masking complicates failure detection. Bound units: U1 (script), U3 (restore procedure).
**Source:** user, 2026-12-03 plan interview (selected option 2a, "custom format, no gzip").

#### Key Technical Decisions.D5. Failure alerting deferred to Issue 90
**Decision:** Failure visibility in this plan is a non-zero exit plus retained failed-job history (`failedJobsHistoryLimit: 3`); no notification mechanism is built here. Alerting — including a dead-man's switch for jobs that never run — is scoped to Issue 90, which explicitly enumerates these 10 backup CronJobs for hook-up once implemented.
**Why:** The repo has no alerting stack, and the user chose to build it as a dedicated mechanism rather than expand this issue's scope.
**Source:** user, 2026-12-03 plan interview ("Create a new Issue to implement a monitoring and alerting mechanism. Defer this specific requirement to that Issue, and make sure it's specifically enumerated in the new Issue to be revisited once implemented").

---

## Scope Boundaries

**Deferred to follow-up work**

- Backup-failure alerting and dead-man's-switch monitoring → [Issue 90](https://github.com/Taegost/homelab-k8s/issues/90), which enumerates the 10 backup CronJobs by name for revisiting.
- AE4 validation (walking the process doc's new-app steps end-to-end against a real add) → deferred by the user 2026-12-03: validate when the next app with a CNPG database is added, and fix the instructions then if they mislead.
- Offsite shipping of dumps to B2 → the separate offsite-shipper issue referenced by Issue 82.
- WAL archiving / PITR via `barmanObjectStore` → deferred indefinitely: nightly dumps are the recovery layer for now, WAL archiving is unnecessary complexity, and it can be revisited in the future if point-in-time recovery becomes a real need (`docs/postgres-runbooks.md`'s deferral note is updated to say the same — U3).

**Out of scope**

- MariaDB and MongoDB backups (different operators, different runbooks).
- Restoring or migrating databases between clusters (existing runbook procedures cover this).
- Any change to application Deployments, the pooler, or the CNPG Cluster itself — unless necessary to the backup mechanism. The one such change in this plan: enabling `hot_standby_feedback` on the Cluster (Scope Boundaries.D2).

#### Scope Boundaries.D1. WAL archiving/PITR deferred indefinitely
**Decision:** WAL archiving / PITR (`barmanObjectStore`) stays out of scope with no triggering condition — not pending an S3 endpoint as the runbook previously said. Revisit only if point-in-time recovery becomes a real future need; U3 updates the runbook's deferral note to match.
**Why:** User directive — nightly logical dumps cover the recovery need; WAL archiving is unnecessary complexity for now.
**Source:** user, 2026-12-03 plan edit session ("WAL archiving/PITR is deferred indefinitely. We can revisit it in the future, but for now it's unnecessary complexity").

#### Scope Boundaries.D2. CNPG Cluster changes allowed when necessary — hot_standby_feedback is one
**Decision:** The out-of-scope line for "application Deployments, the pooler, or the CNPG Cluster itself" carries "unless necessary to the backup mechanism", and this plan includes one such change: `hot_standby_feedback: "on"` under `spec.postgresql.parameters` in `apps/postgres/cluster-postgres.yaml` (U2 edit), protecting replica dumps from WAL-replay cancellation (Risks.D3, KTD3.D1). Touchpoints: U2 (Files + Approach, rolling-restart caveat), System-Wide Impact (one-time rolling restart), U3 (runbook standby note + solutions gotcha).
**Why:** A long `pg_dump` read on a standby can be canceled by a recovery conflict (default `max_standby_streaming_delay` 30s) — the failure is loud but the backup silently doesn't happen that night; the parameter is the canonical fix and costs one rolling restart.
**Source:** user, 2026-12-04 review adjudication ("1a. Also amend the 'out of scope' line for the CNPG cluster change to include 'unless necessary'. This is a necessary change").

---

## Risks & Dependencies

- **Replica unavailable at dump time fails that night's backup** (loud, by design). Mitigation: next nightly run retries; retention of 14 cushions single-night gaps; Issue 90 will eventually alert on repeats.
- **Client/server version skew after a Postgres upgrade.** `pg_dump` must be >= server major. Mitigation: process doc instructs bumping the CronJob image tag in the same PR as the cluster `imageName` bump; both pins sit one grep apart.
- **Unraid share capacity.** The `smb-backups` StorageClass provisions onto an existing SMB share, which does not pre-allocate space the way an in-cluster PVC does — the 10Gi PVC requests are effectively ignored, and the real ceiling is the share's free space. 10 DBs × 14 custom-format dumps are typically much smaller than live data, and retention prunes automatically.
- **Extension-bearing databases need superuser preparation before any fresh restore.** Both `honcho` (pgvector, btree_gin — `apps/honcho/README.md`) and `librechat_rag` (pgvector) emit `CREATE EXTENSION` statements in their dumps; restoring into any fresh target — a scratch database or a rebuilt cluster — as the app role fails with `permission denied to create extension`. The documented restore procedure pre-creates extensions as superuser before `pg_restore` (see `docs/solutions/integration-issues/postgres-pgvector-extension-requires-superuser.md`).
- **Accepted trust boundary: dumps are plaintext on a shared-credential share.** Dumps — including Authentik identities and Firefly III financial records — land on the Unraid `Backups` share, which any `smb-backups` consumer can read and modify (one shared Unraid credential, `noperm`, mode 0777). The operator explicitly accepts this boundary for the on-NAS copy; the offsite B2 shipper must encrypt client-side before upload (pg_dump custom format compresses but never encrypts).

#### Risks.D1. Plaintext dump trust boundary accepted; offsite copies must be encrypted
**Decision:** The on-NAS plaintext exposure of dumps on the `smb-backups` share is accepted as-is — no isolation change is made. The future B2 offsite shipper is required to encrypt dumps client-side before upload.
**Why:** The share's single-credential `noperm`/0777 model is the homelab's accepted backup standard; narrowing it would expand this issue's scope. Offsite copies leaving the house are a different boundary — custom-format dumps compress but never encrypt, so encryption must be an explicit requirement there.
**Source:** user, 2026-12-03 review adjudication (P2.7: "P2.7 is accepted and the planned offsite mechanism will be encrypted").
- **Secret-name irregularity:** the librechat_rag job reads `librechat-rag-db-credentials` (hyphenated), all others read `<app>-db-credentials`. Called out in the U2 table so the one manifest that differs is expected, not a copy error.
- **Standby replay conflicts can cancel a replica dump.** A long `pg_dump` read on the replica can be canceled by WAL replay ("canceling statement due to conflict with recovery"; default `max_standby_streaming_delay` is 30s) — loud, but that night's backup is lost. Mitigated in-plan: `hot_standby_feedback: "on"` on the Cluster (U2, Scope Boundaries.D2) holds back vacuum cleanup on the primary while replica queries run. Fallback if a dump still cancels: run that database's dump manually against `postgres-rw` (precedent: the honcho pre-upgrade dump) and investigate.
- **Restore-time data loss is up to ~24h, and the only backup copies live on the NAS.** Nightly dumps are the recovery layer (WAL/PITR deferred indefinitely — Scope Boundaries.D1), so a restore loses everything since that database's last successful nightly run. Until the offsite B2 shipper exists, the Unraid NAS is a single failure domain holding the only copies — NAS loss takes the backups with it. `docs/disaster-recovery.md` states both (U3).

#### Risks.D2. SMB-backed PVCs do not enforce the requested size
**Decision:** The capacity risk is stated against the Unraid share's free space, not the PVC requests: SMB-backed volumes are not pre-allocated and the requested storage is effectively ignored, so the per-app 10Gi requests are nominal only.
**Why:** User correction — the previous mitigation implied the 10Gi PVC requests bounded usage; on an existing SMB share they do nothing, and the honest ceiling is share free space plus retention pruning.
**Source:** user, 2026-12-03 plan edit session ("Since these are on an existing SMB share, it doesn't pre-allocate space like an in-cluster PVC. Specifying the cluster size is effectively ignored in this case").

#### Risks.D3. Standby replay conflicts mitigated by hot_standby_feedback
**Decision:** The replay-conflict risk is stated in the risk list with its in-plan mitigation (`hot_standby_feedback: "on"` on the Cluster — U2, Scope Boundaries.D2) and a per-database fallback (manual dump against `postgres-rw`, honcho pre-upgrade precedent).
**Why:** The risk was previously unstated; without the parameter, a long replica dump can be canceled by WAL replay and that night's backup is lost — loud in the Job log, invisible in any backup inventory until restore time.
**Source:** user, 2026-12-04 review adjudication (variant 1a — real fix chosen over a note: "Is there a better way to solve this particular issue other than just making a note and pretending it's somebody elses problem?").

#### Risks.D4. Restore-point expectations stated: ~24h RPO, single-copy NAS
**Decision:** The risk list states the accepted recovery point (up to ~24h of writes lost on restore — nightly dumps, WAL/PITR deferred per Scope Boundaries.D1) and that the Unraid NAS holds the only backup copies until the B2 offsite shipper exists; `docs/disaster-recovery.md` carries both (U3).
**Why:** Both deferrals are prior user decisions, but no doc told a restoring operator what is actually lost, or that NAS loss takes the backups with the cluster — mid-incident readers would assume better protection than exists.
**Source:** user, 2026-12-04 approved review agent adversarial's proposal.

---

## System-Wide Impact

- **Unraid `Backups` share:** ~10 new directories under `Backups/postgres/`, modest steady-state size (retention-capped).
- **CNPG replica:** 10 sequential `pg_dump` reads between 01:00 and 04:15 local, staggered 15 minutes; each dump is short (small databases). Read load is spread and lands on the replica, not the primary.
- **ArgoCD:** each app's Application picks up its two new files automatically; no Application manifest changes. The `postgres` Application (which owns `apps/postgres/`) gains the shared ConfigMap.
- **CNPG one-time rolling restart:** `hot_standby_feedback` changes `spec.postgresql.parameters`, and CNPG restarts instances one at a time on parameter changes (Scope Boundaries.D2) — brief connection blips during the U2 deploy, no data impact.
- **No changes to any running application workload.**

---

## Acceptance Examples

- AE1. **Given** valid credentials and a reachable replica, **when** the job runs, **then** a `<db>-YYYYMMDD-HHMM.dump` file exists at `Backups/postgres/<app>-db-backups/`, at or above the size floor, and the Job exits 0. Covers R1–R5.
- AE2. **Given** a wrong password, **when** the job runs, **then** the Job exits non-zero and no undersized output file is kept. Covers R5, R9.
- AE3. **Given** 15 dumps already exist in an app's folder, **when** the next job completes with `MAX_BACKUPS` unset, **then** only the 14 newest remain. Covers R6.
- AE4. **Given** a new app with a CNPG database, **when** the process doc's new-app steps are followed, **then** two manifest files and one schedule slot produce a working backup with no script changes. Covers R7, R8.

---

## High-Level Technical Design

Every app gets the same wiring; only env vars and schedule differ:

```mermaid
flowchart TB
  subgraph ns["postgres namespace"]
    SEC["Secret &lt;app&gt;-db-credentials\nkeys: username, password"]
    CM["ConfigMap db-backup-script\none shared, env-driven script"]
    CJ["CronJob &lt;app&gt;-db-backup\npostgres:18.3, staggered 01:00-04:15 ET"]
    POD["Job pod\nruns script from CM"]
    PVC["PVC &lt;app&gt;-db-backups\nstorageClassName: smb-backups"]
    RO["postgres-ro:5432\nCNPG replica service"]
  end
  SEC -->|envFrom| POD
  CM -->|mounted script| POD
  CJ -->|creates| POD
  POD -->|"pg_dump -Fc (bypasses PgBouncer)"| RO
  POD -->|"writes &lt;db&gt;-YYYYMMDD-HHMM.dump"| PVC
  PVC -->|"subDir ${ns}/${pvc-name}"| UNR["Unraid Backups share\nBackups/postgres/&lt;app&gt;-db-backups/"]
```

Script flow (identical for every app): read `DB_NAME`, `MIN_DUMP_BYTES` (8192), `MAX_BACKUPS` (14) from env, credentials from envFrom → `pg_dump -Fc` to a timestamped file → abort non-zero if dump fails or file is under the floor → prune to the newest `MAX_BACKUPS` `.dump` files → exit 0.

#### High-Level Technical Design.D1. Diagram CronJob node renamed to bare resource name
**Decision:** The mermaid CronJob node label reads "CronJob &lt;app&gt;-db-backup" (bare resource name), matching the diagram's other nodes and the `kubectl create job --from=cronjob/<app>-db-backup` commands in U2 and U4; the `cronjob-` prefix remains the file-name convention only.
**Why:** The node previously showed the file-style name `cronjob-<app>-db-backup`; an implementer naming the resource from the diagram would deploy `cronjob-manyfold-db-backup` and every `--from=cronjob/manyfold-db-backup` trigger command would fail with "not found".
**Source:** review agent coherence, 2026-12-03 doc-review round 1.

---

## Implementation Units

### U1. Shared backup script ConfigMap

- **Goal:** One env-driven backup script, mounted by all 10 CronJobs, implementing dump-verify-prune with failure-loud semantics.
- **Requirements:** R3 (custom format, direct write), R5 (non-zero on failure/undersized), R6 (prune to `MAX_BACKUPS`, default 14).
- **Dependencies:** none.
- **Files:**
  - `apps/postgres/configmap-db-backup-script.yaml` (new; `namespace: postgres`, wave 0 — no annotation needed)
- **Approach:** ConfigMap carries a POSIX `sh` script. Env contract: `DB_NAME`, `MIN_DUMP_BYTES` (default 8192), `MAX_BACKUPS` (default 14), `BACKUP_DIR=/backups`, `TZ=America/New_York` (filename stamps match the ET schedule — KTD5.D1), plus envFrom the app's credentials Secret exposing `username`/`password` (script maps them to `PGUSER`/`PGPASSWORD`). Script runs `pg_dump --format=custom --host=postgres-ro.postgres.svc.cluster.local --file="$BACKUP_DIR/${DB_NAME}-$(date +%Y%m%d-%H%M).dump" "$DB_NAME"` under `set -eu`; on any failed `pg_dump` run the script removes the in-progress dump file before exiting non-zero (EXIT/ERR trap or explicit `rm` in the failure branch), so a truncated file never enters the restore pool. On success, checks the file size against the floor (removing the file before exiting non-zero if undersized), then prunes to the newest `MAX_BACKUPS` `${DB_NAME}-*.dump` files — the prune tolerates an empty delete list (`xargs -r rm -f` or a guarded loop), so folders holding fewer than `MAX_BACKUPS` files still exit 0. Every failure path exits non-zero with a clear message — a green job always means a plausible dump exists.
- **Patterns to follow:** ConfigMap shape from `apps/honcho/configmap-honcho.yaml`; comment standard per CLAUDE.md (future-Mike-at-2am).
- **Test scenarios** (manual — repo has no unit-test harness for ConfigMap scripts; executed live in U4):
  - Happy path: valid creds, reachable replica → `.dump` file created, exit 0.
  - Undersized output: floor set above actual dump size → file removed, exit non-zero, message names the floor.
  - Bad credentials: wrong password → `pg_dump` fails, exit non-zero, no file kept.
  - Mid-write failure: `pg_dump` aborted mid-run → no partial `.dump` file remains, exit non-zero.
  - Empty prune list: folder holds fewer than `MAX_BACKUPS` dumps → prune is a no-op, job exits 0.
  - Retention default: `MAX_BACKUPS` unset, 15 pre-seeded dumps → 14 newest remain, oldest deleted.
  - Retention override: `MAX_BACKUPS=5`, 8 pre-seeded dumps → 5 newest remain.
  - Prune scope: files for other DB names in the same folder are never deleted (glob is `${DB_NAME}-*`; per-app PVCs make this a belt-and-braces check).
- **Verification:** Pre-commit suite passes on the staged file; U4 exercises the happy-path, undersized-floor, bad-credentials, and retention scenarios live — the mid-write-failure and prune-scope checks are U1 design-time checks.

#### U1.D1. Failure-path cleanup and empty-list-safe prune added from review
**Decision:** The script deletes the in-progress dump file on every failure path (not only the undersized branch), and prunes with an empty-list-safe invocation.
**Why:** A dump that dies mid-write leaves a truncated file that can pass the size floor and sit in the restore pool for up to 14 days; and for each app's first ~13 nights the prune delete list is empty, where a bare `xargs rm` exits non-zero and turns successful backups into red jobs (~130 false failures across the fleet).
**Source:** user, 2026-12-03 approved review findings P1.4 and P2.5.

#### U1.D2. TZ=America/New_York added to the env contract
**Decision:** The script's env contract includes `TZ=America/New_York`, set as container env on all 10 CronJobs, so `$(date +%Y%m%d-%H%M)` stamps filenames in ET.
**Why:** Without it the postgres image defaults to UTC and the 01:00 ET job stamps `...-0600` — mechanically harmless (sort order and retention are TZ-agnostic) but every human-facing surface (filenames, doc table, Unraid browsing, incident correlation) disagrees with the ET schedule by 4–5 hours.
**Source:** user, 2026-12-04 approved review agent feasibility/adversarial's proposal.

### U2. Per-app PVCs and CronJobs — 10 apps

- **Goal:** One backup PVC + one CronJob per app, byte-identical except app-derived resource names (file names, CronJob and PVC names), `DB_NAME`, secret name, and schedule; all deployed to `postgres` from app directories.
- **Requirements:** R1 (all 10 DBs, staggered across the 01:00–04:15 ET window), R2 (per-app `smb-backups` PVC), R4 (existing postgres-ns secret, replica endpoint), R6 (`MAX_BACKUPS` plumbed per CronJob, default 14), R7 (identical manifests, env-var-driven).
- **Dependencies:** U1 (shared backup script).
- **Files** (new files carry `namespace: postgres`, wave 0; the last entry edits an existing file):
  - `apps/manyfold/persistentvolumeclaim-manyfold-db-backups.yaml`, `apps/manyfold/cronjob-manyfold-db-backup.yaml`
  - `apps/authentik/persistentvolumeclaim-authentik-db-backups.yaml`, `apps/authentik/cronjob-authentik-db-backup.yaml`
  - `apps/mealie/persistentvolumeclaim-mealie-db-backups.yaml`, `apps/mealie/cronjob-mealie-db-backup.yaml`
  - `apps/n8n/persistentvolumeclaim-n8n-db-backups.yaml`, `apps/n8n/cronjob-n8n-db-backup.yaml`
  - `apps/firefly3/persistentvolumeclaim-firefly3-db-backups.yaml`, `apps/firefly3/cronjob-firefly3-db-backup.yaml`
  - `apps/litellm/persistentvolumeclaim-litellm-db-backups.yaml`, `apps/litellm/cronjob-litellm-db-backup.yaml`
  - `apps/open-webui/persistentvolumeclaim-open-webui-db-backups.yaml`, `apps/open-webui/cronjob-open-webui-db-backup.yaml`
  - `apps/librechat/persistentvolumeclaim-librechat-rag-db-backups.yaml`, `apps/librechat/cronjob-librechat-rag-db-backup.yaml`
  - `apps/plane/persistentvolumeclaim-plane-db-backups.yaml`, `apps/plane/cronjob-plane-db-backup.yaml`
  - `apps/honcho/persistentvolumeclaim-honcho-db-backups.yaml`, `apps/honcho/cronjob-honcho-db-backup.yaml`
  - `apps/postgres/cluster-postgres.yaml` (existing file — one edit: add `hot_standby_feedback: "on"` under `spec.postgresql.parameters`; see Scope Boundaries.D2)
- **Approach:** PVCs mirror the arr-stack backups shape (`ReadWriteMany`, `storageClassName: smb-backups`, 10Gi — nominal only, SMB-backed volumes are not pre-allocated and ignore the request (Risks.D2); reclaim is Retain at the StorageClass). CronJobs follow the repo precedent `apps/firefly3/cronjob-firefly3-cron.yaml`: `timeZone: America/New_York`, `backoffLimit: 0` (a failed run surfaces immediately; the next nightly attempt retries — no partial-retry ambiguity), `automountServiceAccountToken: false`, pod `seccompProfile: RuntimeDefault`, container `runAsNonRoot: true` (UID/GID 999, matching the postgres image's `postgres` user), `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`. `successfulJobsHistoryLimit: 3` / `failedJobsHistoryLimit: 3` — slightly above the firefly3 precedent (1/1) so the last few failures stay inspectable pending Issue 90 alerting. Container mounts the U1 ConfigMap script and the app's PVC at `/backups`; envFrom the credentials Secret. No CronJob sets `MAX_BACKUPS` initially — retention is per-app tunable by adding the env var, and unset means the script's default of 14 (R6), so the per-app parameter table below remains the complete diff. The container invokes the script through `sh` (`command: [sh, /scripts/db-backup.sh]`) because ConfigMap volumes mount files non-executable at mode 0644. Before writing the securityContext, run `.claude/skills/homelab-image-audit/audit.sh --image postgres:18.3 --type postgres` per CLAUDE.md — the postgres base image is not yet in the capability KB, so treat the audit output as authoritative over the defaults above. One existing-file edit rides with this unit: `apps/postgres/cluster-postgres.yaml` gains `spec.postgresql.parameters.hot_standby_feedback: "on"` — without it, WAL replay on the replica can cancel a dump mid-read (Risks.D3); CNPG restarts instances one at a time when `postgresql.parameters` changes, so expect a single rolling restart on deploy. Container env sets `TZ=America/New_York` on all 10 jobs (uniform, not a per-app diff) so filename timestamps match the ET schedule (U1 env contract, KTD5.D1).

  Per-app parameters (the only differences across the 10):

  | App | DB name (`DB_NAME`) | Secret (`envFrom`) | Schedule (ET) |
  |---|---|---|---|
  | manyfold | `manyfold` | `manyfold-db-credentials` | `0 1 * * *` |
  | authentik | `authentik` | `authentik-db-credentials` | `15 1 * * *` |
  | mealie | `mealie` | `mealie-db-credentials` | `30 1 * * *` |
  | n8n | `n8n` | `n8n-db-credentials` | `45 1 * * *` |
  | firefly3 | `firefly3` | `firefly3-db-credentials` | `0 3 * * *` |
  | litellm | `litellm` | `litellm-db-credentials` | `15 3 * * *` |
  | open-webui | `open-webui` | `open-webui-db-credentials` | `30 3 * * *` |
  | librechat | `librechat_rag` | `librechat-rag-db-credentials` | `45 3 * * *` |
  | plane | `plane` | `plane-db-credentials` | `0 4 * * *` |
  | honcho | `honcho` | `honcho-db-credentials` | `15 4 * * *` |

  Bound by Key Technical Decisions.D1 (postgres-ns placement, no secret duplication), Key Technical Decisions.D2 (manifests in app dirs), and Key Technical Decisions.D5 (failure history, not alerting).
- **Patterns to follow:** PVC shape from `apps/arr-stack/sonarr/persistentvolumeclaim-sonarr-backups.yaml`; CronJob shape from `apps/firefly3/cronjob-firefly3-cron.yaml`; cross-namespace deployment from `apps/wordpress-dng/database-wordpress-dng.yaml`.
- **Test scenarios:**
  - All 20 manifests pass the full pre-commit suite (`/homelab-validate`) — sync-wave, YAML validity, `:latest` guard, env checks.
  - Every resource sets `namespace: postgres` while living under `apps/<app>/` (ArgoCD applies it via the app's Application; `project: default` permits it).
  - Manual trigger of one CronJob (`kubectl create job --from=cronjob/manyfold-db-backup -n postgres <name>`) completes with exit 0 and a `.dump` file appears at `Backups/postgres/manyfold-db-backups/` on Unraid.
  - Digest check: the 10 manifests differ from each other only in app-derived resource names (file names, CronJob and PVC names), `DB_NAME`, secret name, and schedule.
  - Schedule audit: each of the 10 `schedule:` fields matches the per-app table above, and no hour field equals `2` — the 02:00–02:59 ET DST gap must stay empty (U2.D1). One grep: `grep -H "schedule:" apps/*/cronjob-*-db-backup.yaml`.
- **Verification:** Pre-commit suite green on all staged files; one manual trigger verified end-to-end before merge (full sweep in U4).

#### U2.D1. Schedules avoid the 02:00–02:59 ET hour entirely
**Decision:** The four jobs originally slotted 02:00–02:45 (firefly3, litellm, open-webui, librechat) run 03:00–03:45 ET; plane and honcho shift to 04:00 and 04:15 to make room.
**Why:** The 02:00 hour does not exist on the America/New_York spring-forward night, so Kubernetes CronJobs with an explicit timeZone silently skip it once a year. Keeping every schedule outside 02:00–02:59 removes the gap with no doc caveat, per the user's directive.
**Source:** user, 2026-12-03 review adjudication (P3.9: "set it to be 3-3:45am. that'll fix the problem without anything else needed").

#### U2.D2. cluster-postgres.yaml edit rides with U2: hot_standby_feedback
**Decision:** U2's file list gains one existing-file edit — `apps/postgres/cluster-postgres.yaml` adds `hot_standby_feedback: "on"` under `spec.postgresql.parameters` — applied in the same change as the CronJobs, with the rolling-restart caveat noted in Approach and System-Wide Impact.
**Why:** The backup mechanism reads the replica; without the parameter, standby WAL replay can cancel a dump (Risks.D3). Scope Boundaries.D2 records the user's out-of-scope amendment making this change in-scope.
**Source:** user, 2026-12-04 review adjudication (variant 1a).

#### U2.D3. Schedule audit added to test scenarios
**Decision:** U2's test scenarios include a schedule audit: the 10 `schedule:` fields match the per-app parameter table and no hour field equals `2` (the 02:00–02:59 ET DST gap — U2.D1).
**Why:** The digest check treats `schedule` as an allowed diff, so a typo'd hour (e.g. `0 2 15 * *`) passed every listed check — reintroducing the once-a-year silent skip R1 exists to prevent and colliding the stagger.
**Source:** user, 2026-12-04 approved review agent test-documentation's proposal.

### U3. Documentation

- **Goal:** The process is documented for operators and for adding future apps; recorded as a compounding standard.
- **Requirements:** R8 (process doc + solutions entry + cross-links).
- **Dependencies:** U1 (script contract), U2 (manifest layout, schedule table).
- **Files:**
  - `docs/postgres-backups.md` (new — dedicated process document)
  - `docs/solutions/conventions/cnpg-nightly-logical-backup-pattern.md` (new — compounding standard, YAML frontmatter with `module`, `tags`, `problem_type`)
  - `docs/postgres-runbooks.md` (add a "Nightly logical backups" section linking the process doc; the existing "backups deferred" note gains a pointer and changes to indefinite deferral — nightly dumps are the recovery layer, WAL/PITR is unnecessary complexity for now, revisit in the future; the pooler-exception sentence gains the backup jobs' direct-replica connection and the standby-conflict note that `hot_standby_feedback` is enabled for dump stability (KTD3.D1); the architecture table's WAL-archiving row changes from "Deferred — will be configured when an S3-compatible endpoint is available" to indefinite deferral pointing at the process doc; the "Adding a new application" Phase 1 checklist gains a step — wire up the app's backup (CronJob + PVC per the process doc) as part of adding the database, not after)
  - `docs/disaster-recovery.md` (amend the Postgres note — nightly dumps to the Unraid Backups share now exist, WAL/PITR remains deferred indefinitely (unnecessary complexity for now; revisit in the future), the accepted RPO is up to ~24h (a restore loses everything since that database's last successful nightly dump), and until the offsite B2 shipper exists the NAS holds the only backup copies, so NAS loss loses them too — and add a Postgres restore step to the recovery sequence pointing at the process doc's restore procedure)
  - `CLAUDE.md` (one line under "Read Before Acting": Postgres backup process → `docs/postgres-backups.md`; also add `postgres-backups.md` to the Repository Structure tree's `docs/` listing)
  - `README.md` (the Postgres section gains a line linking `docs/postgres-backups.md`; the Repository Structure tree's `docs/` listing gains the file)
  - `apps/postgres/cluster-postgres.yaml` (rewrite the stale header comment — WAL archiving is no longer "pending an S3-compatible endpoint"; it is deferred indefinitely with nightly dumps as the recovery layer, pointing at `docs/postgres-backups.md`. The `spec.postgresql.parameters` edit itself is U2's — Scope Boundaries.D2)
- **Approach:** The process doc covers: architecture (per-app CronJob in `postgres`, shared script, replica endpoint), Unraid layout, retention (per-app `MAX_BACKUPS` env var, default 14) and the size floor, how to trigger a job manually, the restore procedure (`pg_restore` into a scratch database with superuser pre-creation of extensions — pgvector, btree_gin — for extension-bearing databases in any fresh target, row-count check), the version-pin upgrade rule (any cluster image bump must update the 10 CronJob `postgres:` tags in the same change — KTD2), the accepted plaintext trust boundary and the offsite-encryption requirement for the future B2 shipper, the default-deny contingency (if `postgres` ever gains a default-deny NetworkPolicy, the jobs need DNS + 5432 egress rules — KTD4), and step-by-step guidance for adding a new app (copy the two manifests, take the next free schedule slot outside 02:00–02:59 ET — that hour does not exist on the America/New_York spring-forward night, and Kubernetes silently skips any job scheduled inside it once a year — optionally set `MAX_BACKUPS` to override the 14-dump default, and add the row to the doc's table). The solutions entry records the pattern and the gotchas: replica-not-pooler, custom format without gzip, version-pin coupling to the cluster image, failure-loud semantics, no schedules inside the 02:00–02:59 DST gap, the default-deny NetworkPolicy contingency, and standby replay conflicts neutralized by `hot_standby_feedback` (postgres-rw as the per-database fallback).
- **Test expectation:** none — documentation; reviewed for accuracy against the shipped manifests in U4.
- **Verification:** Doc table matches the U2 schedule table exactly; runbook, README, and CLAUDE.md links resolve.

#### U3.D1. Restore requires superuser extension pre-creation; disaster-recovery doc amended
**Decision:** The documented restore procedure pre-creates extensions (pgvector, btree_gin) as superuser in any fresh target database before `pg_restore`, and `docs/disaster-recovery.md` is amended to state nightly dumps exist and to point its recovery sequence at the process doc.
**Why:** pg_dump emits `CREATE EXTENSION`, which the app role cannot run in a fresh database — the original procedure errored for both extension-bearing databases (honcho, librechat_rag), whether the target was a scratch database or a rebuilt cluster. The DR doc still said Postgres had no off-cluster backup, which would steer a cluster-loss recovery away from the dumps this plan creates.
**Source:** user, 2026-12-03 approved review findings P1.1 and P1.2.

#### U3.D2. Runbook new-app checklist gains the backup step
**Decision:** The runbook's "Adding a new application" Phase 1 checklist gains a step: wire up the new app's backup (CronJob + PVC per the process doc) as part of adding the database, not after.
**Why:** The runbook's phased new-app workflow is the repo's canonical add-an-app path; without a backup step there, the next database ships unbacked-up until someone remembers — the process doc's guidance is never surfaced at the moment it's needed, recreating the silent un-backed-up state this plan exists to eliminate.
**Source:** user, 2026-12-04 approved review agent documentation's proposal.

#### U3.D3. README.md added to U3's files
**Decision:** U3's Files list includes `README.md` — the Postgres section gains a link to `docs/postgres-backups.md` and the Repository Structure tree gains the file — and U3's verification checks README links resolve.
**Why:** R8 promises cross-links "from the Postgres runbook, root README, and any other applicable place," but U3's file list never touched README.md, so the promised link had no owner and no check.
**Source:** user, 2026-12-04 approved review agent documentation/scope-guardian's proposal.

#### U3.D4. Stale S3-pending WAL framing retired everywhere U3 touches
**Decision:** U3 rewrites the `cluster-postgres.yaml` header comment (WAL archiving no longer "pending an S3-compatible endpoint" — deferred indefinitely, pointing at `docs/postgres-backups.md`) and amends the runbook architecture table's WAL-archiving row to match.
**Why:** Scope Boundaries.D1 retired the S3-pending framing, but it survives in two files U3 didn't list — and the version-skew mitigation sends operators into `cluster-postgres.yaml` on every upgrade, where the stale comment still directs re-adding the rejected ScheduledBackup.
**Source:** user, 2026-12-04 approved review agent documentation/feasibility's proposal.

#### U3.D5. Process-doc content list gains KTD2 upgrade rule and KTD4 contingency
**Decision:** U3's process-doc enumeration includes the version-pin upgrade rule (any cluster image bump must update the 10 CronJob `postgres:` tags in the same change — KTD2) and the default-deny contingency (if `postgres` ever gains a default-deny NetworkPolicy, the jobs need DNS + 5432 egress rules — KTD4); the solutions-entry gotcha list gains the default-deny contingency.
**Why:** Both KTDs promise their content "(noted) in the process doc," but U3's content list — the list the implementer executes — omitted both, so the doc would ship without them and both protections would regress to tribal knowledge.
**Source:** user, 2026-12-04 approved review agent coherence/scope-guardian's proposal.

#### U3.D6. Disaster-recovery amend states the ~24h RPO and single-copy NAS caveat
**Decision:** U3's `docs/disaster-recovery.md` amendment states the accepted recovery point (up to ~24h of writes lost — everything since the database's last successful nightly dump) and that the NAS holds the only backup copies until the offsite B2 shipper exists.
**Why:** The amend previously said only "nightly dumps now exist, WAL/PITR deferred indefinitely" — mid-incident that reads as "covered," not "you lose up to a day of writes," and nothing warned that NAS loss takes the backups with the cluster (Risks.D4).
**Source:** user, 2026-12-04 approved review agent adversarial's proposal.

### U4. Operational verification — restore and failure proofs

- **Goal:** Execute Issue 82's acceptance: all 10 jobs dump successfully, one documented test restore, one demonstrated failure path — tracked and checked off in [Issue 91](https://github.com/Taegost/homelab-k8s/issues/91).
- **Requirements:** R1 (all 10 dumping), R9 (test restore + failure proof, recorded).
- **Dependencies:** U2 (jobs deployed), U3 (doc to record results in).
- **Files:**
  - `docs/postgres-backups.md` (append dated verification record)
- **Approach:** After ArgoCD syncs, trigger each CronJob manually (`kubectl create job --from=cronjob/<name> -n postgres`) rather than waiting a night, and confirm each `.dump` on Unraid. Failure proof: run a one-off Job in `postgres` using the same script ConfigMap with a deliberately wrong password (ephemeral `kubectl`-created Job, not a committed manifest) and confirm non-zero exit and that no partial dump file remains in the app's backup folder — GitOps is not violated; ephemeral test jobs are operational, like `kubectl rollout restart`. Undersized-floor proof: run one backup Job with `MIN_DUMP_BYTES` set above the actual dump size; confirm non-zero exit and the output file removed. Test restore: `pg_restore` the `honcho` dump — smallest, and extension-bearing (pgvector, btree_gin), so the superuser pre-creation path is exercised; plain databases restore trivially by comparison, not the reverse — into a scratch database (superuser pre-creates the extensions, then the runbook's restore procedure), row-count sanity check, drop the scratch database. Record all results with dates in the process doc; Issue 91's acceptance boxes can then be checked, closing Issue 91 and then Issue 82.
- **Test scenarios:**
  - All 10 manual triggers exit 0; 10 `.dump` files exist in their per-app folders with plausible sizes.
  - Wrong-password Job exits non-zero and leaves no output file (covers AE2 live — both clauses).
  - Undersized-floor Job (floor set above actual dump size) exits non-zero with the output file removed.
  - Test restore round-trips: superuser pre-creates extensions, `pg_restore` succeeds, row counts match the source, scratch DB dropped.
  - Retention observed or pre-seeded per U1's retention scenarios (covers AE3).
- **Verification:** Issue 82's four acceptance criteria demonstrably met; verification record committed to the process doc; Issue 91's boxes checked and closed; Issue 82 closed with pointers to the process doc and Issue 91.

#### U4.D1. Undersized-floor live proof added; restore target is extension-bearing
**Decision:** U4's live checks add the undersized-floor failure branch, and the restore proof targets `honcho` (extension-bearing) rather than any plain database.
**Why:** The floor branch is R5's failure invariant and previously shipped unexercised live; restoring an extension-bearing database exercises the superuser pre-creation step the plain path never touches.
**Source:** user, 2026-12-03 approved review findings P2.6 and P1.1.

#### U4.D2. Wrong-password proof checks both AE2 clauses
**Decision:** U4's wrong-password scenario verifies non-zero exit **and** that no output file is kept, and the Approach instructs checking the app's backup folder for leftovers.
**Why:** AE2 has two clauses; the scenario previously checked only exit status while claiming "(covers AE2 live)" — the file-removal check belonged to a different failure branch (undersized floor), so a broken auth-path cleanup would ship green and let stale partial dumps sit beside real ones, where a freshest-filename restore grabs the corrupt file.
**Source:** user, 2026-12-04 approved review agent test-documentation's proposal.

---

## Sources & Research

- Issue 82 — the origin request: https://github.com/Taegost/homelab-k8s/issues/82
- Issue 90 — alerting deferral target (enumerates these CronJobs): https://github.com/Taegost/homelab-k8s/issues/90
- Issue 91 — verification tracking target (restore + failure proofs, full procedure in body): https://github.com/Taegost/homelab-k8s/issues/91
- `apps/postgres/cluster-postgres.yaml` — version pin (18.3), 10 managed roles, `postgres-ro` availability (2 instances), superuser secret
- `apps/postgres/pooler-postgres.yaml` — `poolMode: transaction` (why `pg_dump` bypasses it)
- `docs/postgres-runbooks.md` — pooler-exception class, existing `pg_dump`/`pg_restore` restore procedure
- `apps/infrastructure/storage/storageclass-smb-backups.yaml` — subDir template, Retain, `noperm/0777` mount options (any non-root UID can write)
- `apps/firefly3/cronjob-firefly3-cron.yaml` — repo CronJob precedent (timeZone, backoff, securityContext)
- `apps/arr-stack/sonarr/persistentvolumeclaim-sonarr-backups.yaml` — backups PVC precedent
- `apps/wordpress-dng/database-wordpress-dng.yaml` + `apps/manifests/n8n.yaml` — cross-namespace deployment precedent (`project: default`)
- Assumption audit (2026-12-03): verified the issue's DB list, replica service, version pin, StorageClass shape, and secret existence; disproved the issue's app-namespace credential assumption (secrets `username`/`password` exist only in `postgres`) and its SMB-egress assumption (CSI mounts need no pod egress).
