# Postgres Nightly Backups

Every database on the shared CNPG Postgres cluster is dumped nightly by its own Kubernetes CronJob and written to the Unraid `Backups` share. This document covers how the mechanism works, the schedule, retention, manual triggers, the restore procedure, and the steps for adding a backup for a new app.

For general Postgres operations (provisioning databases, roles, extensions, migrations), see [postgres-runbooks.md](postgres-runbooks.md). For the full cluster rebuild sequence, see [disaster-recovery.md](disaster-recovery.md).

---

## Architecture

One shared, env-driven backup script runs for all apps; only per-app environment variables and schedules differ.

- **Script:** ConfigMap `db-backup-script` in the `postgres` namespace (`apps/postgres/configmap-db-backup-script.yaml`), key `db-backup.sh`. Each CronJob mounts it at `/scripts` and runs `sh /scripts/db-backup.sh` — through `sh` because ConfigMap volumes mount files non-executable at mode 0644. **Never fork this script for one app** — per-job environment variables are the only knobs.
- **CronJobs:** one per app, named `<app>-db-backup`, all in the `postgres` namespace. The manifest files live in each app's own directory (`apps/<app>/cronjob-<app>-db-backup.yaml`) so all of an app's manifests stay in one place, with `namespace: postgres` set explicitly.
- **Job bounds:** every CronJob sets `activeDeadlineSeconds: 3600` (on `jobTemplate.spec` — CronJobSpec has no such field, and a misplaced one is silently pruned on apply) and `concurrencyPolicy: Forbid`. The deadline bounds a hung run — one stalled SMB write blocks `pg_dump` in uninterruptible I/O, and an unbounded pod holds its replica snapshot open; with `hot_standby_feedback=on` that pins xmin on the primary and blocks autovacuum (3600s is ~10x a normal dump). Two caveats before trusting either knob:
  - **The deadline requests termination; it is not a hard kill.** A `pg_dump` wedged in uninterruptible (D-state) I/O — exactly the stalled-SMB-write case this deadline exists for — can outlive the 3600s with its database connection and replica snapshot still open. If a backup Pod is still running past the deadline, investigate manually (`kubectl describe pod` on the job's pod, then a node-level check for D-state processes) — do not assume the bound fired and the snapshot released.
  - **`Forbid` governs scheduled fires only.** It skips a nightly trigger that would stack on a still-running run instead of queuing it — that is its entire scope. A manually created Job (`kubectl create job --from=cronjob/...`) bypasses `concurrencyPolicy` entirely and CAN overlap the nightly run; use the suspend-then-trigger procedure in **Triggering a job manually** when a manual run must not overlap.
- **Connection target:** the CNPG **replica** service `postgres-ro.postgres.svc.cluster.local:5432` — never the PgBouncer pooler. `pg_dump` is incompatible with PgBouncer's transaction pooling mode (the same exception class as advisory locks — see the pooler notes in [postgres-runbooks.md](postgres-runbooks.md)), and dumping the replica keeps the read load entirely off the primary.
- **Dump safety on the replica:** `hot_standby_feedback: "on"` is set under `spec.postgresql.parameters` in `apps/postgres/cluster-postgres.yaml`. Without it, WAL replay on the standby can cancel a long dump read ("canceling statement due to conflict with recovery") once `max_standby_streaming_delay` (default 30s) expires — loud in the Job log, but that night's backup silently doesn't happen. The parameter makes the standby report its query snapshots to the primary, holding back vacuum cleanup while replica queries run.
- **Output:** `pg_dump --format=custom` written to a timestamped `<db>-YYYYMMDD-HHMMSS.dump` file (no gzip pipe — custom format is already zlib-compressed internally, and a gzip pipe would mask `pg_dump`'s exit code behind gzip's). Custom format is also the only format `pg_restore` can restore selectively. The seconds-precision stamp is fixed-width, so lexical filename order is chronological (which the retention prune relies on).
- **Atomic publish:** the dump never exists under its final `.dump` name until it is complete and verified. Each run writes to a hidden temp path that `mktemp` generates from the `.<db>.XXXXXXXXXX` template in the same directory — unique per run, so two overlapping runs (a manual Job beside the nightly one, which `concurrencyPolicy` cannot prevent) each hold their own in-flight file; the leading dot keeps it out of both the `<db>-*.dump` retention glob and restore browsing. The script fixes the mode to 0644 immediately after creating the temp (mktemp creates 0600; the published dump must stay browsable on the SMB share), checks the size floor against the temp, then promotes it with a single rename within the same directory. A truncated file can therefore never sit under a `.dump` name, and a kill signal the shell cannot trap (SIGKILL from OOM or eviction) strands only the invisible temp — the restore pool never sees a partial dump, and the next run's orphan sweep reclaims the stranded temp (see [Retention and tuning](#retention-and-tuning)).
- **Storage:** one `smb-backups` PVC per app (`apps/<app>/persistentvolumeclaim-<app>-db-backups.yaml`, also `namespace: postgres`), dynamically provisioned onto the Unraid `Backups` share.

Credentials are never duplicated: each job reads the app's **existing** `<app>-db-credentials` Secret in the `postgres` namespace (keys `username`/`password`) via `envFrom`. No app-namespace copy exists or is needed.

---

## Schedule

All times are `America/New_York` (each CronJob sets `timeZone`, and the container env sets `TZ=America/New_York` so dump filename timestamps read ET too). Jobs run 15 minutes apart across the window 01:00–04:30 ET.

| App | DB name (`DB_NAME`) | CronJob | Schedule (ET) | Cron expression | Manifest | Secret (`envFrom`) |
|---|---|---|---|---|---|---|
| manyfold | `manyfold` | `manyfold-db-backup` | 01:00 | `0 1 * * *` | `apps/manyfold/cronjob-manyfold-db-backup.yaml` | `manyfold-db-credentials` |
| authentik | `authentik` | `authentik-db-backup` | 01:15 | `15 1 * * *` | `apps/authentik/cronjob-authentik-db-backup.yaml` | `authentik-db-credentials` |
| mealie | `mealie` | `mealie-db-backup` | 01:30 | `30 1 * * *` | `apps/mealie/cronjob-mealie-db-backup.yaml` | `mealie-db-credentials` |
| n8n | `n8n` | `n8n-db-backup` | 01:45 | `45 1 * * *` | `apps/n8n/cronjob-n8n-db-backup.yaml` | `n8n-db-credentials` |
| firefly3 | `firefly3` | `firefly3-db-backup` | 03:00 | `0 3 * * *` | `apps/firefly3/cronjob-firefly3-db-backup.yaml` | `firefly3-db-credentials` |
| litellm | `litellm` | `litellm-db-backup` | 03:15 | `15 3 * * *` | `apps/litellm/cronjob-litellm-db-backup.yaml` | `litellm-db-credentials` |
| open-webui | `open-webui` | `open-webui-db-backup` | 03:30 | `30 3 * * *` | `apps/open-webui/cronjob-open-webui-db-backup.yaml` | `open-webui-db-credentials` |
| librechat (RAG) | `librechat_rag` | `librechat-rag-db-backup` | 03:45 | `45 3 * * *` | `apps/librechat/cronjob-librechat-rag-db-backup.yaml` | `librechat-rag-db-credentials` |
| plane | `plane` | `plane-db-backup` | 04:00 | `0 4 * * *` | `apps/plane/cronjob-plane-db-backup.yaml` | `plane-db-credentials` |
| honcho | `honcho` | `honcho-db-backup` | 04:15 | `15 4 * * *` | `apps/honcho/cronjob-honcho-db-backup.yaml` | `honcho-db-credentials` |
| ntfy | `ntfy` | `ntfy-db-backup` | 04:30 | `30 4 * * *` | `apps/ntfy/cronjob-ntfy-db-backup.yaml` | `ntfy-db-credentials` |

Four things are deliberate in this table:

- **Nothing is scheduled 02:00–02:59 ET.** That hour does not exist on the America/New_York spring-forward night, and Kubernetes silently skips CronJobs scheduled inside it once a year — the job just never fires that night, with no error anywhere. Every schedule is deliberately outside that hour, so the fleet simply stretches 01:00–02:00 and 03:00–04:30 on the DST night.
- **The librechat job is the one irregular name.** Its CronJob, PVC, secret, and Unraid folder all use `librechat-rag` (hyphenated) because `librechat_rag` is the database name, not the app name. Don't "fix" it — the manifest matches the deployed secret name in the `postgres` namespace.
- **`librechat-rag-db-backup` fails EVERY night, on purpose.** The `librechat_rag` database is empty (0 rows — LibreChat's RAG feature unused), so its schema-only dump is ~5.8 KB, permanently under the 8192-byte `MIN_DUMP_BYTES` floor. Operator decision 2026-12-07: leave it red. The failure is retained deliberately as (1) a known-red canary for testing backup-failure monitoring/alerting (Issue 90), and (2) a standing reminder to decide whether LibreChat should be deprecated from the cluster at all. If you are debugging backups and this ONE job is red, that is expected — every other red job is a real failure. Revisit if LibreChat is deprecated (job and PVC go away with the app) or RAG starts holding data (dump grows past the floor and the job goes green on its own).
- **The ntfy slot (04:30) is shared with librechat's MongoDB dump.** The Postgres `ntfy-db-backup` fires at the same minute as librechat's `mongodump` CronJob (PSMDB, different engine and target) — an accepted overlap, not a collision; the 15-minute slots in this window were exhausted. Recorded as SWI.D1 in the notification-hub plan. ntfy is also the newest app on the list: its dump, database, and role all follow the standard pattern in [notifications.md](notifications.md).

---

## Unraid layout

Dumps land at:

```
/mnt/user/Backups/postgres/<app>-db-backups/<db>-YYYYMMDD-HHMMSS.dump
```

Each app's PVC maps to its own folder via the `smb-backups` StorageClass subDir template (`${pvc.metadata.namespace}/${pvc.metadata.name}`) — e.g. honcho's dumps are in `Backups/postgres/honcho-db-backups/`. Filename timestamps are Eastern Time (the jobs set `TZ=America/New_York`), so what you see browsing the share matches the schedule table above.

The per-app 10Gi PVC requests are nominal only: SMB-backed volumes are not pre-allocated and the request is effectively ignored — the real ceiling is the share's free space, held in check by retention pruning.

---

## Retention and tuning

Configuration is 100% environment; the script never changes per app.

| Env var | Default | Meaning |
|---|---|---|
| `DB_NAME` | (required) | Database to dump. A job without it fails immediately. |
| `username` / `password` | (required) | Via `envFrom` the app's `<app>-db-credentials` Secret; the script maps them to `PGUSER`/`PGPASSWORD`. |
| `MIN_DUMP_BYTES` | `8192` | Size floor. A dump smaller than this is deleted and the job fails — a "successful" dump of a few hundred bytes means something is wrong (emptied database, auth against the wrong schema). Must be a positive integer **without leading zeros** — rejected outright like `MAX_BACKUPS` (see [the leading-zero guard learning](solutions/logic-errors/posix-shell-arithmetic-leading-zero-guard.md); there the guard also stops the size comparison from erroring inside an `if`-condition, where `set -e` does not fire and every dump would silently pass the floor). |
| `MAX_BACKUPS` | `14` | Newest dumps to keep per database (≈ two weeks of nightly recovery points). Must be a positive integer **without leading zeros** — the script rejects `00`-style values outright (dash octal arithmetic would corrupt the prune; see [the leading-zero guard learning](solutions/logic-errors/posix-shell-arithmetic-leading-zero-guard.md)). Optional per CronJob — no job sets it initially, so every app uses the default. |
| `ORPHAN_GRACE_SECONDS` | `7200` | Orphan-sweep grace in seconds. A hidden temp file older than this is culled as stranded; anything younger is kept (see the Stranded temp files note below). Default is twice the 3600s job deadline — a heuristic margin, not proof the writer is dead. Must be a positive integer **without leading zeros** — rejected outright like `MAX_BACKUPS`. |
| `BACKUP_DIR` | `/backups` | Output directory (the job's PVC mount). |
| `TZ` | (from caller) | Filename timestamp zone — the CronJobs set `America/New_York`. |

**Failure semantics:** the dump never exists under a `.dump` name until it is complete and verified. Every failure path before the publish — `pg_dump` failing, mid-write abort, undersized output, bad credentials — deletes the in-flight temp file before exiting non-zero; the dump becomes visible to retention and restore only via the atomic publish after the size floor passes, so a red job never leaves a partial file that a freshest-filename restore could grab. A prune failure is the one exception that keeps its file: it is a housekeeping error, not a backup error — tonight's published dump is KEPT and the job still fails red so the share problem gets looked at. A green job always means a plausible dump file exists in the folder; a red prune job still means tonight's backup exists. Retained failed-job history (`failedJobsHistoryLimit: 3`) keeps the last few failures inspectable until backup-failure alerting exists (tracked in Issue 90).

**Stranded temp files.** A kill the shell cannot trap — SIGKILL from OOM, eviction, or node loss — dies before the failure-path cleanup runs and strands that run's hidden temp file forever: retention never matches it (leading dot, no `.dump` suffix), so the share would slowly accumulate invisible orphans. The script sweeps them on every run, before the dump: it lists hidden temps for **this database only** (never another database's temps, never published dumps) and applies a single gate — age ≥ `ORPHAN_GRACE_SECONDS` (default 7200) → culled as stranded; anything younger is kept.

**The sweep is a heuristic for stale temps, not proof a writer is dead.** A temp past grace is *assumed* stranded, not proven stranded: a Job wedged in uninterruptible (D-state) I/O can outlive its 3600s deadline (see [Architecture](#architecture)), which is exactly why the default grace is twice the deadline — the margin is an assumption of stranding, not evidence. The sweep is fail-safe: a listing or stat failure (SMB hiccup) skips it with a warning and the backup proceeds — housekeeping never blocks a backup, and nothing is deleted on uncertainty.

**Limits, stated plainly:** the sweep does **not** fence concurrent live runs. `mktemp` uniqueness (see Atomic publish) prevents name collisions between overlapping runs, but it does **not** protect a live run's temp from the sweep — only the grace margin does that, and only heuristically. And no cross-node mutual exclusion exists in shell + SMB — `flock` would be client-kernel-local. The grace is tunable per CronJob via `ORPHAN_GRACE_SECONDS`.

---

## Triggering a job manually

```bash
kubectl create job --from=cronjob/<app>-db-backup -n postgres <job-name>
```

This is an operational command, like `kubectl rollout restart` — GitOps governs committed manifests, not ephemeral Job objects created by hand. The CronJob is unchanged and the next nightly run proceeds normally. Watch it with:

```bash
kubectl logs -n postgres -l job-name=<job-name> -f
```

A successful run prints a summary line: `Backup OK: db=<db> file=... size=...B retained=...`.

**Manual runs are NOT serialized against the nightly run.** `concurrencyPolicy: Forbid` governs scheduled fires only — a Job created by hand bypasses it entirely, so triggering inside the 01:00–04:30 ET window can stack a second `pg_dump` beside a live one. When exclusivity matters, run the full sequence below: suspend, wait out any active run, trigger under the fixed name `<app>-db-backup-manual`, wait for terminal state, check the result, re-arm, then clean up. The fixed name is deliberate — step 3 (cleanup of a retained Job) and step 8 (delete after inspection) keep it reusable run after run. Every destructive step (3, 7, 8) is wrapped in a shell guard that only acts on a terminal Job — a pasted block still runs line by line, but a failed check makes each guard print STOP and skip its action, so no destructive command can fire on an unverified Job. Read each STOP line as a hard stop.

```bash
# 1. Suspend the CronJob so the nightly trigger cannot fire mid-procedure.
kubectl patch cronjob <app>-db-backup -n postgres -p '{"spec":{"suspend":true}}'

# 2. Wait out any active run. Suspending a CronJob does NOT stop an
#    already-running Job — this step is what actually guarantees exclusivity.
#    STOP — do not continue past a failed check: proceed ONLY when every
#    <app>-db-backup* Job row shows Complete or Failed in CONDITIONS AND the
#    pod listing shows no Running/Terminating backup pod.
#    Why two commands: a scheduled Job can exist briefly with no Pod counted
#    yet, so an empty ACTIVE column is NOT "done"; and a Pod that is already
#    Terminating does not stop a Job's condition from being stale — the
#    condition column plus the pod listing together are the gate. The
#    explicit columns also avoid version drift: newer kubectl output renders
#    the plain `kubectl get jobs` NAME/STATUS table without the active count.
kubectl get jobs -n postgres -o custom-columns='NAME:.metadata.name,ACTIVE:.status.active,CONDITIONS:.status.conditions[*].type' | grep '<app>-db-backup'
kubectl get pods -n postgres | grep '<app>-db-backup'

# 3. Remove any manual Job retained from a previous run — a leftover with
#    the fixed name makes step 4 fail with AlreadyExists. NEVER delete an
#    active Job, and do NOT gate the delete on an empty .status.active:
#    empty also occurs before the first Pod is counted and while a Pod
#    terminates, so it proves nothing. The gate is a TERMINAL condition —
#    delete only when the jsonpath output contains Complete or Failed.
#    A NotFound here (no retained Job at all — the normal first-run case)
#    means nothing to delete: continue to step 4. Anything else (empty
#    output, Active, any non-NotFound kubectl error) means the Job is not
#    confirmed terminal or not readable: do NOT delete — STOP and
#    investigate before touching anything.
#    stderr is captured into $CONDS (2>&1) so the failure branch can tell
#    a real NotFound from an API/RBAC/network error without a second call —
#    kubectl's NotFound message is the only failure text that may continue.
if CONDS=$(kubectl get job <app>-db-backup-manual -n postgres -o jsonpath='{.status.conditions[*].type}' 2>&1); then
    case "$CONDS" in
        *Complete*|*Failed*) kubectl delete job <app>-db-backup-manual -n postgres ;;
        *) echo "STOP: <app>-db-backup-manual not confirmed terminal (conditions: '${CONDS:-none}') — do not delete or proceed; investigate." ;;
    esac
else
    case "$CONDS" in
        *NotFound*) echo "No retained <app>-db-backup-manual Job — nothing to delete, continue to step 4." ;;
        *) echo "STOP: cannot read <app>-db-backup-manual — investigate before continuing. kubectl said:"; echo "$CONDS" ;;
    esac
fi

# 4. Create the manual Job.
kubectl create job --from=cronjob/<app>-db-backup <app>-db-backup-manual -n postgres

# 5. Wait for the Job to complete (3900s = the 3600s deadline + margin).
#    GATE for steps 6-8: --for=condition=complete observes success only —
#    a Job that fails never turns Complete, so a failure burns the full
#    timeout and then exits non-zero.
#    STOP — do not continue past a failed check: if this command fails, do
#    NOT run steps 6-8; investigate first (describe the Job, check its
#    conditions, describe its pod — see the note below this block).
kubectl wait -n postgres --for=condition=complete --timeout=3900s job/<app>-db-backup-manual \
    || { echo "STOP: job not complete — investigate before cleanup or unsuspend."; false; }

# 6. Check the result — the summary line is "Backup OK: ...". Read the logs
#    BEFORE any cleanup or re-arm; this step deletes nothing.
kubectl logs -n postgres -l job-name=<app>-db-backup-manual

# 7. Re-arm the nightly schedule — explicitly gated on the Job being
#    TERMINAL (Complete or Failed) so a pasted block cannot unsuspend past
#    a failed gate: anything else leaves the CronJob suspended for
#    investigation. (A Failed Job passes here too — but only AFTER you
#    investigated it per step 5's gate and the note below this block.)
CONDS=$(kubectl get job <app>-db-backup-manual -n postgres -o jsonpath='{.status.conditions[*].type}')
case "$CONDS" in
    *Complete*|*Failed*) kubectl patch cronjob <app>-db-backup -n postgres -p '{"spec":{"suspend":false}}' ;;
    *) echo "STOP: job not terminal (conditions: '${CONDS:-none}') — CronJob left suspended; investigate." ;;
esac

# 8. Delete the manual Job so the name is reusable next time — same
#    terminal-condition guard as step 3: deletes only on Complete or
#    Failed, never on an active or ambiguous Job. The published dump lives
#    on the SMB share and is not affected by deleting the Job object.
#    STOP — a non-matching check means the Job is not terminal: leave it
#    in place and investigate.
CONDS=$(kubectl get job <app>-db-backup-manual -n postgres -o jsonpath='{.status.conditions[*].type}')
case "$CONDS" in
    *Complete*|*Failed*) kubectl delete job <app>-db-backup-manual -n postgres ;;
    *) echo "STOP: <app>-db-backup-manual not confirmed terminal (conditions: '${CONDS:-none}') — leave the Job in place and investigate." ;;
esac
```

Step 5's `--for=condition=complete` observes **success only** — it says nothing about failure, and a Job that fails never turns `Complete`, so `kubectl wait` burns the full 3900s and then exits non-zero. That non-zero exit is the gate for steps 6-8: on a timeout or error, do not continue — inspect first: `kubectl describe job <app>-db-backup-manual -n postgres` (check the `Complete`/`Failed` conditions) and `kubectl get pod -n postgres -l job-name=<app>-db-backup-manual` followed by `kubectl describe pod` on it. Steps 7 and 8 re-derive the terminal state from the Job's conditions themselves, so the unsuspend and the delete still cannot fire on an active or ambiguous Job even if the step 5 gate is pasted past. **Unsuspend only after the Job is terminal — success, or a failure you have investigated.** The D-state caveat from [Architecture](#architecture) applies here too: a `pg_dump` wedged in uninterruptible I/O can outlive the deadline with its replica snapshot still open, so a pod that is still running past the timeout needs manual investigation (not a blind delete) before re-arming — unsuspending while it is wedged schedules a fresh nightly run on top of the exact problem the deadline exists to bound.

Don't forget the final unsuspend: a suspended CronJob fires nothing, silently, every night.

---

## Restore procedure

Dumps restore with `pg_restore`. Always restore into a **scratch database** first — never over the live database — verify, and only then decide what happens next.

**Extension-bearing databases need superuser preparation.** `honcho` (pgvector: `vector`, `btree_gin`) and `librechat_rag` (pgvector: `vector`) emit `CREATE EXTENSION` statements in their dumps. The app role cannot run `CREATE EXTENSION` — it is non-superuser by design and there is no way to grant it (see [the pgvector solutions doc](solutions/integration-issues/postgres-pgvector-extension-requires-superuser.md)). In any **fresh** target — a scratch database or a rebuilt cluster — a superuser MUST pre-create the extensions before `pg_restore`, or the restore errors on those statements and exits non-zero even though the rest of the data restored. Plain databases (no extensions) need no preparation.

Worked example — restoring the latest `honcho` dump into a scratch database:

**Why the worked example (and every restore TEST) uses `honcho`, not a plain database like `mealie`:** plain databases restore trivially — there is nothing to get wrong. The hard path is the extension-bearing database: `pg_dump` emits `CREATE EXTENSION` statements the app role cannot execute, so a superuser pre-create step is REQUIRED, and it is the only step that can silently break (e.g. after a rebuilt cluster, or if someone "simplifies" the procedure). Testing with `honcho` (pgvector + `btree_gin`) exercises exactly that step; testing with `mealie` would prove only that `pg_restore` runs.

```bash
# 1. Get a dump. Either grab the newest file from the Unraid share
#    (Backups/postgres/honcho-db-backups/) or trigger a fresh one:
kubectl create job --from=cronjob/honcho-db-backup -n postgres honcho-restore-test
# ...wait for it to complete, then copy the new .dump from Unraid to /tmp locally.

# 2. Create the scratch database as superuser (the app role cannot CREATE DATABASE).
#    The superuser access pattern is exec into the primary pod as -U postgres —
#    same convention as docs/postgres-runbooks.md and apps/honcho/README.md.
kubectl exec -n postgres $(kubectl get pod -n postgres -l role=primary -o jsonpath='{.items[0].metadata.name}') -- \
  psql -U postgres -c "CREATE DATABASE honcho_restore_test OWNER honcho;"

# 3. Extension-bearing database only: pre-create the extensions as superuser,
#    in the scratch database, BEFORE pg_restore.
kubectl exec -n postgres $(kubectl get pod -n postgres -l role=primary -o jsonpath='{.items[0].metadata.name}') -- \
  psql -U postgres -d honcho_restore_test -c "CREATE EXTENSION vector; CREATE EXTENSION btree_gin;"

# 4. Run a restore pod with the app role's credentials, copy the dump in, restore.
#    Restore against postgres-rw (the cluster service), not the pooler — the same
#    connection rule as the migration workflow in docs/postgres-runbooks.md.
PGPASS=$(kubectl get secret honcho-db-credentials -n postgres -o jsonpath='{.data.password}' | base64 -d)
kubectl run pg-restore -n postgres --image=postgres:18.3 --restart=Never \
  --env='PGPASSWORD='"${PGPASS}" -- sleep infinity
kubectl wait -n postgres --for=condition=Ready pod/pg-restore --timeout=60s
kubectl cp /tmp/honcho-YYYYMMDD-HHMMSS.dump postgres/pg-restore:/tmp/restore.dump
kubectl exec -n postgres pg-restore -- env \
  pg_restore \
  --host=postgres-rw.postgres.svc.cluster.local \
  --username=honcho \
  --dbname=honcho_restore_test \
  --no-owner \
  --role=honcho \
  /tmp/restore.dump

# 5. Sanity-check: list the restored tables, pick a core one, and compare its
#    row count against the source database.
kubectl exec -n postgres pg-restore -- psql \
  --host=postgres-rw.postgres.svc.cluster.local \
  --username=honcho --dbname=honcho_restore_test \
  -c "SELECT table_name FROM information_schema.tables WHERE table_schema='public' ORDER BY 1;"
kubectl exec -n postgres pg-restore -- psql \
  --host=postgres-rw.postgres.svc.cluster.local \
  --username=honcho --dbname=honcho_restore_test \
  -c "SELECT COUNT(*) FROM <core-table>;"
kubectl exec -n postgres $(kubectl get pod -n postgres -l role=primary -o jsonpath='{.items[0].metadata.name}') -- \
  psql -U postgres -d honcho -c "SELECT COUNT(*) FROM <core-table>;"

# 6. Drop the scratch database and clean up.
kubectl exec -n postgres $(kubectl get pod -n postgres -l role=primary -o jsonpath='{.items[0].metadata.name}') -- \
  psql -U postgres -c "DROP DATABASE honcho_restore_test;"
kubectl delete pod -n postgres pg-restore
rm /tmp/honcho-YYYYMMDD-HHMMSS.dump
```

For a real disaster recovery into a rebuilt cluster, the same procedure applies per database: recreate the database and role via ArgoCD (they are declarative — `spec.managed.roles` and the `Database` CRDs), pre-create extensions for `honcho` and `librechat_rag` as superuser, then restore each dump into its database. See the Postgres step in [disaster-recovery.md](disaster-recovery.md).

---

## Upgrading Postgres (version-pin rule)

The 11 backup CronJobs pin `image: postgres:18.3` — an exact major-version match to the cluster's `ghcr.io/cloudnative-pg/postgresql:18.3` pin in `apps/postgres/cluster-postgres.yaml`. `pg_dump` must be **at least the server's major version** to dump reliably, so a client older than the server can silently produce broken dumps.

**Rule: bump the 11 CronJob image tags in the SAME change as the cluster `imageName` bump.** Both pins sit one grep apart:

```bash
grep -rn "postgres.*:18" apps/postgres/cluster-postgres.yaml apps/*/cronjob-*-db-backup.yaml
```

---

## Trust boundary (accepted)

Dumps are plaintext on the Unraid `Backups` share. The share uses one shared SMB credential with `noperm`/0777 semantics, so anything that can mount any `smb-backups` volume can read or modify every database's dumps — including Authentik identities and Firefly III financial records.

This boundary is **accepted for the on-NAS copy** — it is the homelab's standard backup share model, and narrowing it was deliberately out of scope. It is NOT acceptable offsite: the future B2 shipper MUST encrypt dumps client-side before upload. pg_dump custom format compresses but never encrypts — nothing in the dump format provides confidentiality.

---

## NetworkPolicy contingency

The `postgres` namespace has no default-deny NetworkPolicy today, so the backup jobs need no egress rules. If `postgres` ever gains a default-deny policy, the backup jobs will need explicit egress rules for **DNS** and **5432** (to reach `postgres-ro`).

SMB writes need nothing: the job pod writes to the mounted PVC filesystem, and the SMB CSI **node plugin** does the actual network I/O to Unraid — the pod itself never speaks SMB.

---

## Adding a new app

Each app's backup is two manifest files copied from an existing app plus one schedule decision. No script changes, ever.

1. **Copy the two manifests** from any existing app into the new app's directory:
   `persistentvolumeclaim-<app>-db-backups.yaml` and `cronjob-<app>-db-backup.yaml` (e.g. copy honcho's pair). Both set `namespace: postgres` explicitly — keep that, even though the files live in the app's directory.
2. **Set the app-specific values:** `DB_NAME` (the database created for the app), the `envFrom` Secret name (`<app>-db-credentials` — it must already exist in the `postgres` namespace with keys `username`/`password`, which it does if the database was provisioned per [postgres-runbooks.md](postgres-runbooks.md)), and all resource names (CronJob `<app>-db-backup`, PVC `<app>-db-backups`, volumes/mounts).
3. **Take the next free 15-minute slot OUTSIDE 02:00–02:59 ET**, within (or extending past) the 01:00–04:30 window. Check the schedule table at the top of this doc for the taken slots; extend past 04:30 if the window is full. **DST rationale, again, because this is the step where it gets violated:** 02:00–02:59 ET does not exist on the America/New_York spring-forward night, and Kubernetes silently skips a job scheduled inside it once a year — no error, just a missing backup. Never schedule in that hour.
4. **Optionally set `MAX_BACKUPS`** in the job's env to override the 14-dump default (e.g. a high-churn database that should keep more recovery points). `MIN_DUMP_BYTES` also exists if a floor different from 8192 is warranted — rare. `ORPHAN_GRACE_SECONDS` also exists (orphan-sweep grace, see [Retention and tuning](#retention-and-tuning)) — leave the 7200s default unless a hand-created Job legitimately runs longer than two hours.
5. **Add a row to the schedule table** at the top of this document, including the secret name and any naming irregularity.

---

## Post-deploy verification

[Issue 91](https://github.com/Taegost/homelab-k8s/issues/91) tracks the acceptance procedure: manual triggers of all 10 jobs, the wrong-password failure proof, the undersized-floor failure proof, the `honcho` test restore (exercising the superuser extension pre-creation), and the retention check. The dated verification record is appended to this document when complete.

---

## Verification record 2026-12-07 (Issue 91, steps 1–3)

Verified against deployed state `fa7d45b` (PR #92), all on 2026-12-07. Steps 1–3 ran first; steps 4–5 after an operator walkthrough settled the procedure (honcho for the restore — extension-bearing hard path; `MAX_BACKUPS` override rather than seeded fake dumps for retention).

### Step 1 — happy path, manual trigger of all 10 jobs

Each CronJob triggered by hand (`kubectl create job --from=cronjob/<name> -n postgres verify91-<app>`), 2026-12-07 ~10:26 ET. File existence and sizes confirmed independently on the SMB share by a one-off pod mounting all 10 backup PVCs — not just trusted from job logs.

| App | Job result | Dump size (B) | On share |
|---|---|---|---|
| manyfold | ✅ exit 0 | 92,610,537 | ✅ |
| authentik | ✅ exit 0 | 27,808,346 | ✅ |
| mealie | ✅ exit 0 | 344,437 | ✅ |
| n8n | ✅ exit 0 | 1,132,242 | ✅ |
| firefly3 | ✅ exit 0 | 1,381,643 | ✅ |
| litellm | ✅ exit 0 | 22,871,354 | ✅ |
| open-webui | ✅ exit 0 | 2,475,322 | ✅ |
| plane | ✅ exit 0 | 695,905 | ✅ |
| honcho | ✅ exit 0 | 44,133,255 | ✅ |
| librechat-rag | ❌ exit 1 — size floor | — (removed) | folder empty |

**Result: 9/10 pass.** The failure is the script working as designed, not a defect — see finding below.

**Finding — `librechat_rag` fails the size floor every night.** The database is *empty*: `langchain_pg_collection` and `langchain_pg_embedding` both hold 0 rows (LibreChat's RAG feature is not in use), so the dump is schema-only at **5,777 bytes**, permanently under the 8,192-byte default floor. Both the nightly run (2026-12-07 03:45 ET) and the manual trigger failed identically, and the folder has never held a dump. **Resolved same day — leave it red deliberately**: the failure doubles as a known-red canary for testing backup-failure alerting (Issue 90) and as a reminder to decide whether LibreChat stays in the cluster. See the Schedule section above for the standing note.

### Step 2 — failure path, bad credentials

One-off Job `verify91-badpw` (ephemeral, not committed): same `db-backup-script` ConfigMap, correct username, deliberately wrong password, `emptyDir` output so the real share is never touched.

- Job **Failed** (exit code 1), `pg_dump: error: ... FATAL: password authentication failed for user "honcho"`
- Trap fired: `ERROR: backup failed (rc=1) -- removed partial dump /backups/.honcho.APpmOFwfnf` — the hidden `mktemp` temp was removed; no file kept anywhere.

### Step 3 — failure path, undersized floor

One-off Job `verify91-bigfloor` (ephemeral, not committed): real `mealie` backup Job — live credentials, real `mealie-db-backups` PVC — with `MIN_DUMP_BYTES=1073741824` (1 GiB, far above mealie's ~344 KB dump). Mealie's folder held exactly 2 dumps before the run.

- Job **Failed** (exit code 1): `ERROR: dump for mealie is 344437 bytes -- below the MIN_DUMP_BYTES floor (1073741824); removed, failing.`
- Folder re-listed after: **still exactly the same 2 dumps** — the completed-but-undersized dump never entered the restore pool.

### Step 4 — test restore, extension-bearing (`honcho`) — 2026-12-07

Fresh dump triggered first (`honcho-20261207-105149.dump`, 44.4 MB) so live-database drift during the comparison was seconds, not hours. The restore client was a one-off `postgres:18.3` pod with the `honcho-db-backups` PVC mounted read-only (dump read straight off the share — no `kubectl cp` hop) and `PGPASSWORD` injected via `secretKeyRef`, never written into the pod spec.

1. Superuser `CREATE DATABASE honcho_restore_test OWNER honcho` — ✅
2. Superuser pre-create in scratch: `CREATE EXTENSION vector; CREATE EXTENSION btree_gin;` — ✅ (the step this test exists to prove)
3. `pg_restore --no-owner --role=honcho -h postgres-rw` as the `honcho` role — completed. **4 errors ignored, all expected and benign:**
   - 2× `must be owner of extension` on `COMMENT ON EXTENSION` (cosmetic comments; only the extension owner may set them, the objects themselves restored)
   - `function user_search already exists` + `permission denied for function user_search` — `user_search` is created by CNPG's PgBouncer bootstrap in **every** database, so the dump's copy collides with the pre-existing one; the existing function is the one PgBouncer actually uses, nothing to fix
   - Expect exactly these 4 on any honcho restore; a DIFFERENT error count or error class is a real problem.
4. Table inventory: **21/21 tables present**, identical list.
5. Row counts (actual `COUNT(*)`, both sides):

   | Table | Source (live) | Restored | |
   |---|---|---|---|
   | sessions | 293 | 293 | ✅ |
   | session_peers | 687 | 687 | ✅ |
   | documents | 420 | 420 | ✅ |
   | collections | 17 | 17 | ✅ |
   | peers | 29 | 29 | ✅ |
   | tenants | 1 | 1 | ✅ |
   | queue | 49 | 49 | ✅ |
   | messages | 5513 | 5512 | ✅ at snapshot |
   | message_embeddings | 5513 | 5512 | ✅ at snapshot |

   The two −1 rows are one message Hermes wrote **after** the dump: the live DB's newest `messages.created_at` (10:52:48 ET) postdates the dump stamp (10:51:49 ET). `messages` and `message_embeddings` moved together — dump internally consistent, restore exact at snapshot.
6. Scratch DB dropped, pods/jobs deleted. ✅

### Step 5 — retention prune (`MAX_BACKUPS` override) — 2026-12-07

Operator choice: override `MAX_BACKUPS` on a real run instead of pre-seeding fake dumps — same prune arithmetic at 2 as at 14, and nothing synthetic ever touches the restore pool. Mealie folder held 2 real dumps; one-off Job ran the real backup with `MAX_BACKUPS=2`:

- Job green: `Backup OK: db=mealie file=/backups/mealie-20261207-105602.dump size=344437B retained=2`
- Folder after: exactly 2 files — the new dump (10:56 ET) plus the prior one (10:26 ET); the OLDEST (01:30 ET nightly) was pruned. Newest-`MAX_BACKUPS`-kept semantics confirmed on the share, not just in the log.

---

## Recovery expectations

- **RPO: up to ~24 hours per database — assuming that night's run succeeded.** Nightly dumps are the recovery layer — a restore loses everything written since that database's last successful nightly dump. A failed run is not retried until the next night, so after a failure the newest dump can be up to ~48 hours old (failed runs surface only via CronJob/Job status until backup-failure alerting exists — Issue 90). WAL archiving / point-in-time recovery remains deferred indefinitely (unnecessary complexity for now — revisit only if point-in-time recovery becomes a real need).
- **The Unraid NAS is a single failure domain, and it holds the ONLY copies.** Until the offsite B2 shipper exists, losing the NAS loses the backups along with the cluster. Do not treat the presence of nightly dumps as protection against NAS loss.
