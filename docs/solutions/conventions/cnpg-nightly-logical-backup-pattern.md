---
title: "CNPG Nightly Logical Backup Pattern: One Env-Driven Script, N Replica-Reading CronJobs"
date: 2026-12-04
last_refreshed: 2026-12-07
category: conventions
module: postgres
problem_type: convention
component: backup
severity: high
applies_when:
  - "Adding a backup for a new app with a CNPG Postgres database"
  - "Choosing where backup jobs connect (replica vs pooler vs primary)"
  - "Scheduling CronJobs in America/New_York near the 2 AM hour"
  - "Deciding dump format and compression for pg_dump backups"
  - "Bumping the CNPG cluster Postgres version"
tags:
  - postgres
  - cnpg
  - backups
  - pg-dump
  - cronjob
  - gitops
  - pgbouncer
  - dst
---

# CNPG nightly logical backup pattern — one shared script, per-app CronJobs, replica reads

## Context

The shared CNPG Postgres cluster had streaming replication only — it survives node loss, but not cluster-wide loss, storage corruption, or an accidental `DROP`. WAL archiving/PITR (`barmanObjectStore`) is deferred indefinitely as unnecessary complexity, so nightly logical dumps are the recovery layer. Ten databases (manyfold, authentik, mealie, n8n, firefly3, litellm, open-webui, librechat_rag, plane, honcho) are each dumped nightly to per-app folders on the Unraid `Backups` share.

The pattern (operator procedure in `docs/postgres-backups.md`):

- **One shared, env-driven script** — ConfigMap `db-backup-script` in the `postgres` namespace (`apps/postgres/configmap-db-backup-script.yaml`). All 10 CronJobs mount and run it; per-job environment variables (`DB_NAME`, optionally `MAX_BACKUPS`/`MIN_DUMP_BYTES`) are the only configuration. Never fork the script for one app.
- **N per-app CronJobs** — `cronjob-<app>-db-backup.yaml` lives in each app's directory with `namespace: postgres` set explicitly (the job must read the app's `<app>-db-credentials` Secret there; credentials are never duplicated out of `postgres`). Manifests stay beside the app's other files, matching the WordPress-sites/MariaDB-CRDs precedent.
- **Bounded runtime** — every CronJob sets `activeDeadlineSeconds: 3600` (on `jobTemplate.spec` — CronJobSpec has no such field; misplaced, it is silently pruned on apply; a stalled SMB write leaves `pg_dump` stuck in uninterruptible I/O holding the replica snapshot open; with `hot_standby_feedback=on` that pins xmin on the primary and blocks autovacuum — 3600s is ~10x a normal dump; the deadline REQUESTS termination — it cannot guarantee release of a process blocked in uninterruptible I/O, which can retain its replica snapshot (and, with `hot_standby_feedback=on`, keep pinning xmin) beyond the bound; a backup Pod still running past the deadline needs manual investigation, not the assumption that the bound fired — see `docs/postgres-backups.md` → "Job bounds" for the stuck-Pod procedure) and `concurrencyPolicy: Forbid` (Forbid skips a stacked SCHEDULED fire — e.g. the next nightly slot arriving while the previous night's Job is still wedged under the deadline; it does NOT block a manually created Job, because `kubectl create job --from=cronjob/...` bypasses concurrencyPolicy entirely — for a guaranteed-exclusive manual run use the suspend-then-trigger procedure in `docs/postgres-backups.md` → "Triggering a job manually").
- **Reads the replica** — `postgres-ro.postgres.svc.cluster.local:5432`, not the pooler and not the primary.
- **Custom-format dumps** — `pg_dump --format=custom` written to `<db>-YYYYMMDD-HHMMSS.dump` on a per-app `smb-backups` PVC, via a hidden temp + atomic rename (gotcha 4).

## Guidance

### The gotcha list

Each of these was a decision with a failure mode behind it. When touching the backup fleet, respect all eight:

1. **Replica, never the pooler.** `pg_dump` is incompatible with PgBouncer transaction pooling — the pooler hands server connections back between transactions, breaking pg_dump's snapshot and sequence synchronization. This is the same exception class as advisory locks (`docs/postgres-runbooks.md`), but backup jobs bypass the pooler entirely by targeting `postgres-ro`, which also keeps read load off the primary.

2. **Custom format, no gzip pipe.** Custom format is already zlib-compressed internally; wrapping gzip double-compresses for near-zero gain, and a gzip pipe masks `pg_dump`'s exit code behind gzip's. The direct `--file=` write keeps failure detection exact.

3. **Version-pin coupling.** The 10 CronJobs pin `postgres:18.3`, exactly matching the cluster's `ghcr.io/cloudnative-pg/postgresql:18.3` in `apps/postgres/cluster-postgres.yaml`. `pg_dump` must be >= the server's major version — an older client can silently produce broken dumps. Any cluster `imageName` bump MUST bump the 10 CronJob tags in the same change; both pins are one grep apart (`grep -rn "postgres.*:18" apps/postgres/cluster-postgres.yaml apps/*/cronjob-*-db-backup.yaml` — the `.*` matters: the cluster pin is `postgresql:18.3`, so a bare `postgres:18` pattern matches only the CronJob tags and silently skips the pin that drives the bump).

4. **Failure-loud semantics: hidden temp + atomic publish.** The dump is never written under its final `.dump` name. Each run writes to a hidden per-invocation temp created by `mktemp "$BACKUP_DIR/.${DB_NAME}.XXXXXXXXXX"` (unique per run — do NOT use a PID in the name: the script runs as container PID 1, so `$$` is `1` in every run and two overlapping runs would share one temp file on the RWX PVC; the leading dot keeps the name out of both the `<db>-*.dump` retention glob and restore browsing), checks the `MIN_DUMP_BYTES` floor (default 8192) against the temp, then promotes it with a single same-directory rename. Every failure path before the publish — dump failure, mid-write abort, undersized output, bad credentials — deletes the in-flight temp before exiting non-zero. The scheme is signal-immune: a SIGKILL from OOM or eviction (which the shell cannot trap) strands only the disposable temp, and the restore pool never sees a partial `.dump` for a freshest-filename restore to grab. Stranded temps are reclaimed, not merely tolerated: every run opens with an orphan sweep (before the credentials check and before this run's `mktemp`) that culls hidden temps older than `ORPHAN_GRACE_SECONDS` — default 7200, twice the 3600s deadline, so a live run's temp is never culled; past-grace age is an assumption of stranding, not proof. The sweep is best-effort: on failure it WARNs and the backup proceeds. The trap-vs-kill semantics and the sweep pattern are generalized in `docs/solutions/best-practices/exit-trap-sigkill-age-grace-startup-sweep.md`. After the publish, a prune failure is a housekeeping error, not a backup error: tonight's published dump is KEPT and the job still fails red. A green job always means a plausible dump exists.

5. **No schedules inside 02:00–02:59 ET.** That hour does not exist on the America/New_York spring-forward night, and Kubernetes silently skips CronJobs scheduled inside it once a year — no error, just a missing backup. The fleet is staggered 01:00–04:15 ET in 15-minute slots with that hour deliberately empty. When adding an app, take the next free slot outside it.

6. **Default-deny NetworkPolicy contingency.** The `postgres` namespace has no default-deny today. If it ever gains one, the backup jobs need DNS + 5432 egress rules. SMB writes need nothing — the job pod writes to the mounted PVC filesystem and the CSI node plugin does the network I/O.

7. **Standby replay conflicts are neutralized by `hot_standby_feedback`.** A long `pg_dump` read on a standby can be canceled by WAL replay ("canceling statement due to conflict with recovery"; default `max_standby_streaming_delay` 30s) — loud in the Job log, but that night's backup is lost. `hot_standby_feedback: "on"` under `spec.postgresql.parameters` in `apps/postgres/cluster-postgres.yaml` is the canonical fix. Fallback if a dump still cancels: run that database's dump manually against `postgres-rw` (precedent: the honcho pre-upgrade dump) and investigate.

8. **Plaintext trust boundary: accepted on-NAS, forbidden offsite.** Dumps are plaintext on the shared-credential Unraid `Backups` share (`noperm`, 0777) — accepted for the on-NAS copy as the homelab's standard share model. Any future offsite (B2) shipper MUST encrypt client-side before upload; custom format compresses but never encrypts.

## Why This Matters

- **The un-backed-up state is silent.** Without a backup step in the add-an-app workflow, a new database ships with no recovery path until someone notices — nothing warns at deploy time. The backup manifests are part of provisioning, not a follow-up.
- **Wrong-connection-target failures are subtle.** Through the pooler, pg_dump fails with confusing snapshot/sequence errors or hangs; against the primary, it works but loads the primary nightly. Both mistakes look "mostly fine" until a restore is needed.
- **The DST skip is invisible for a year.** A `0 2 * * *` schedule works every night except one, when the job simply doesn't fire — and the retention window quietly shrinks by one. Nothing alerts; the gap is found at restore time.
- **Retention defaults are per-app knobs, not per-app scripts.** `MAX_BACKUPS` (default 14) is env on the CronJob. A high-churn app overrides it by adding one env var — never by forking the shared script.

## When to Apply

- Adding a backup for a new app with a CNPG database — copy the two manifests from an existing app, set `DB_NAME`/secret/schedule, take a free slot outside 02:00–02:59 ET, and add the row to the schedule table in `docs/postgres-backups.md`. Steps are in that doc's "Adding a new app" section.
- Reviewing or modifying any of the 10 backup CronJobs or the shared script ConfigMap.
- Planning a Postgres major/patch upgrade on the cluster — plan the 10 CronJob image bumps in the same change.
- Designing the offsite (B2) backup shipper — client-side encryption is a hard requirement.

## Examples

Per-app diffs are the complete set — resource names (file names, CronJob/PVC names), `DB_NAME`, secret name, schedule. Everything else is byte-identical:

```yaml
# apps/<app>/cronjob-<app>-db-backup.yaml (excerpt — the only per-app lines)
metadata:
  name: honcho-db-backup
  namespace: postgres        # NOT the app's namespace — reads the db-credentials Secret there
spec:
  schedule: "15 4 * * *"     # ET slot, never inside 02:00–02:59
  timeZone: "America/New_York"
...
              env:
                - name: DB_NAME
                  value: honcho
              envFrom:
                - secretRef:
                    name: honcho-db-credentials   # keys username/password, namespace postgres
```

One irregularity to expect, not "fix": the librechat RAG job uses `librechat-rag` (hyphenated) in the CronJob name, PVC name, secret name, and Unraid folder — `librechat_rag` is the database name, not the app name.

## Related

- `docs/solutions/logic-errors/posix-shell-arithmetic-leading-zero-guard.md` — MAX_BACKUPS input is strictly validated: leading-zero values are rejected outright, because dash octal arithmetic would otherwise corrupt the prune into silently deleting the entire backup history
- `docs/solutions/best-practices/exit-trap-sigkill-age-grace-startup-sweep.md` — generalizes gotcha 4's SIGKILL gap into the trap-plus-startup-sweep pattern; the SealedSecrets key-export CronJob is the higher-stakes second instance (its stranded temps hold the plaintext master key)
- `docs/postgres-backups.md` — the operator process doc: schedule table, retention, manual triggers, restore procedure, new-app steps
- `docs/postgres-runbooks.md` — pooler-exception class, database/role provisioning, extension creation
- `apps/postgres/configmap-db-backup-script.yaml` — the shared script and its full inline rationale
- `apps/postgres/cluster-postgres.yaml` — `hot_standby_feedback` parameter and the version pin
- `docs/solutions/integration-issues/postgres-pgvector-extension-requires-superuser.md` — why restores into fresh targets need superuser extension pre-creation
- `docs/plans/2026-12-03-001-feat-nightly-pgdump-backups-plan.md` — the plan and full decision log
