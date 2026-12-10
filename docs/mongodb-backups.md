# MongoDB Nightly Backups

Every application database on the shared Percona Server for MongoDB (PSMDB) cluster is dumped nightly by its own Kubernetes CronJob and written to the Unraid `Backups` share. This document covers how the mechanism works, the schedule, retention, manual triggers, the restore procedure, and the steps for adding a backup for a new app.

For general MongoDB operations (provisioning users, migrations, credential rotation), see [mongodb-runbooks.md](mongodb-runbooks.md). For the full cluster rebuild sequence, see [disaster-recovery.md](disaster-recovery.md). The Postgres and MariaDB sibling fleets are documented in [postgres-backups.md](postgres-backups.md) and [mariadb-backups.md](mariadb-backups.md).

---

## Architecture

This is the third backup fleet, and the second instance of the single-layer CronJob pattern (Postgres shape, not MariaDB's two-layer design): the repo owns the dump directly — one shared script ConfigMap + per-app CronJobs. The PSMDB operator's native PBM backup CRDs are **not** used: the operator's backup path requires S3-compatible storage, and the cluster never talks to B2/S3 by epic decision (#89). Nightly logical dumps are the recovery layer.

- **Script:** ConfigMap `mongodb-backup-script` in the `mongodb` namespace (`apps/percona-mongodb/configmap-mongodb-backup-script.yaml`), key `mongodb-backup.sh`. Each CronJob mounts it at `/scripts` and runs `sh /scripts/mongodb-backup.sh` — through `sh` because ConfigMap volumes mount files non-executable at mode 0644. **Never fork this script for one app** — per-job environment variables are the only knobs.
- **CronJobs:** one per app, named `<app>-db-backup`, all in the `mongodb` namespace — the engine's namespace, not the app's, because credentials are never duplicated out of `mongodb` (the job reads the app's existing `<app>-db-credentials` Secret there). The manifest files live in each app's own directory (`apps/<app>/cronjob-<app>-db-backup.yaml`) so all of an app's manifests stay in one place, with `namespace: mongodb` set explicitly.
- **Job bounds:** every CronJob sets `activeDeadlineSeconds: 3600` (on `jobTemplate.spec` — CronJobSpec has no such field, and a misplaced one is silently pruned on apply) and `concurrencyPolicy: Forbid`, plus `backoffLimit: 0` — a failed run surfaces immediately and the next nightly attempt is the retry, with no partial-retry ambiguity. The deadline bounds a hung run: one stalled SMB write blocks `mongodump` in uninterruptible I/O, and with `Forbid` a pod wedged forever would silently skip every future nightly run (3600s is ~10x a normal dump — a measured live dump of LibreChat produces a 13,911-byte archive). Two caveats before trusting either knob:
  - **The deadline requests termination; it is not a hard kill.** A `mongodump` wedged in uninterruptible (D-state) I/O can outlive the 3600s with its cursor still open. If a backup Pod is still running past the deadline, investigate manually (`kubectl describe pod` on the job's pod) — do not assume the bound fired and the connection released.
  - **`Forbid` governs scheduled fires only.** A manually created Job (`kubectl create job --from=cronjob/...`) bypasses `concurrencyPolicy` entirely and CAN overlap the nightly run; use the suspend-then-trigger procedure in **Triggering a job manually** when a manual run must not overlap.
- **Connection target:** the replica-set headless service `mongodb-rs0.mongodb.svc.cluster.local:27017` with `readPreference=secondaryPreferred` (set inside the script's URI), so the dump's read load lands on a replica-set secondary rather than the primary.
- **Secondary stepdown reddens the run.** A secondary stepping down mid-dump (e.g. an operator rolling restart, a node drain) kills the dump cursor and the job fails red — accepted; the next night retries. RPO consequence in [Recovery expectations](#recovery-expectations). Avoid scheduling cluster upgrades or disruptive maintenance inside the backup window (see [Upgrading](#upgrading-version-pin-rule)).
- **Output:** `mongodump --gzip --archive` written to a timestamped `<db>-YYYYMMDD-HHMMSS.archive.gz` file. Seconds precision keeps the stamp fixed-width so lexical filename order is chronological (which the retention prune relies on), and narrows the collision window between two runs finishing close together down to same-second finishes — an explicitly accepted residual risk, not an impossibility claim.
- **`gzip -t` is the only integrity check.** Unlike `pg_dump`'s custom format, a mongodump gzip archive carries no internal self-verification that `mongorestore` would refuse loudly — the gzip stream check at publish time is the only structural proof available before the file enters the restore pool.
- **Atomic publish:** the dump never exists under its final `.archive.gz` name until it is complete and verified. Each run writes to a hidden temp path that `mktemp` generates from the `.<db>.XXXXXXXXXX` template in the dump directory — unique per run (the script runs as container PID 1, so a `$$`-based name would collide in every run), and the leading dot keeps it out of both the `<db>-*.archive.gz` retention glob and restore browsing. The script runs `gzip -t` against the temp, checks the size floor, fixes the mode to 0644, then promotes it with a single rename within the same directory. A truncated file can therefore never sit under an `.archive.gz` name, and a kill signal the shell cannot trap (SIGKILL from OOM, eviction, or the deadline fire) strands only the invisible temp — the restore pool never sees a partial dump.
- **Storage:** one `smb-backups` PVC per app (`apps/<app>/persistentvolumeclaim-<app>-db-backups.yaml`, also `namespace: mongodb`), dynamically provisioned onto the Unraid `Backups` share. The PVC name is permanent API surface — see [Unraid layout](#unraid-layout).
- **Credentials:** each job reads the app's **existing** `<app>-db-credentials` Secret in the `mongodb` namespace (single key `password`) via `secretKeyRef` into `DB_PASSWORD`; the username is not secret and arrives as plain `DB_USER` env. mongodump has no `PGPASSWORD`-style env var, so the script constructs the connection URI itself — which makes the password's content load-bearing: **alphanumeric-only** (see [Retention and tuning](#retention-and-tuning)).

---

## Schedule

All times are `America/New_York` (each CronJob sets `timeZone`, so the schedule fires at ET wall-clock). Jobs take 15-minute slots, continuing past the Postgres fleet's 01:00–04:15 window.

| App | DB (`DB_NAME`) | CronJob | Namespace | Schedule (ET) | Cron | Manifest | Secret (`secretKeyRef`) |
|---|---|---|---|---|---|---|---|
| librechat | `LibreChat` | `librechat-db-backup` | `mongodb` | 04:30 | `30 4 * * *` | `apps/librechat/cronjob-librechat-db-backup.yaml` | `librechat-db-credentials` |

Three things are deliberate in this table:

- **04:30 is the next free 15-minute slot past the Postgres fleet's 04:15 window** — different database servers, so concurrency is safe; the stagger spreads NAS write load and keeps the fleets legible side by side (the MariaDB fleet uses a +5-minute offset in the same hours for the same reason). **Nothing is scheduled 02:00–02:59 ET.** That hour does not exist on the America/New_York spring-forward night, and Kubernetes silently skips CronJobs scheduled inside it once a year — no error, just a missing backup. Check the schedule tables in [postgres-backups.md](postgres-backups.md) and this doc before taking a new slot.
- **Do not confuse this fleet's job with the known-red Postgres canary.** The Postgres fleet's `librechat-rag-db-backup` (namespace `postgres`, 03:45 ET, engine CNPG/Postgres) fails **every night on purpose** — it dumps the empty `librechat_rag` database, permanently under its size floor, and is retained as a known-red canary for backup-failure alerting (Issue 90). The MongoDB job is `librechat-db-backup` (no `rag`), in namespace `mongodb`, on a different engine. If the MongoDB job is red, that is a real failure — the canary lives in the other fleet. When debugging, always check the **Namespace** column: two LibreChat-adjacent backup jobs exist by design.
- **Two timezone layers, both load-bearing.** The CronJob's `timeZone: America/New_York` field governs **when the schedule fires** (evaluated by the kube controller, which has tzdata). The container's `TZ` env governs **filename timestamps** — and the percona image ships **no tzdata**, so an IANA name there silently fails: `TZ=America/New_York` renders UTC wall-clock under a garbage zone name, stamping 04:30 ET runs as 09:30. The CronJobs therefore set a POSIX TZ string (`TZ=EST5EDT,M3.2.0/2,M11.1.0/2`) — glibc's documented file-free TZ format, parsed without any tzdata on disk — so archive filenames read ET like this table. The self-contained comment in the CronJob manifest decodes the string's rule parts.

---

## Unraid layout

Dumps land at:

```
/mnt/user/Backups/mongodb/librechat-db-backups/LibreChat-YYYYMMDD-HHMMSS.archive.gz
```

One layer makes up the path: the `smb-backups` StorageClass subDir template (`${pvc.metadata.namespace}/${pvc.metadata.name}`) maps the PVC to `mongodb/librechat-db-backups/`, and the archives land directly in that folder — the flat layout the PG fleet uses. The database name is the filename prefix and does the scoping: published archives read `${DB_NAME}-*.archive.gz` and hidden in-flight temps `.${DB_NAME}.*`, and both the retention listing and the orphan sweep glob those prefixes, so one database's housekeeping can never see another's even if two jobs ever share a PVC.

**The PVC name is permanent.** The subDir template derives the Unraid folder from namespace + PVC name, so renaming `librechat-db-backups` would silently orphan the existing backup history — new dumps would start landing in a fresh empty folder while the old recovery points stay behind under the old name. Never rename; migrate data first if a rename is ever truly required. `reclaimPolicy` on `smb-backups` is `Retain` — deleting the PVC never deletes the backup data on Unraid.

The per-app 10Gi PVC requests are nominal only: SMB-backed volumes are not pre-allocated and the request is effectively ignored — the real ceiling is the share's free space, held in check by retention pruning.

---

## Retention and tuning

Configuration is 100% environment; the script never changes per app.

| Env var | Default | Meaning |
|---|---|---|
| `DB_NAME` | (required) | Database to dump. Also prefixes every artifact filename and anchors the retention/sweep globs. Identifier-style name required (`A-Za-z0-9_-`); a job without it fails immediately. |
| `DB_USER` | (required) | The database user (URI userinfo). Identifier-style name required (`A-Za-z0-9_-`) — a `:` or `@` here would be mis-split by mongodump's URI parser into a cryptic auth failure naming the wrong principal. |
| `DB_PASSWORD` | (required) | Via `secretKeyRef` the app's `<app>-db-credentials` Secret (namespace `mongodb`, key `password`). **Alphanumeric-only** — see the credential rules below. |
| `MONGO_HOST` | `mongodb-rs0.mongodb.svc.cluster.local:27017` | Host:port to dump from (the replica-set headless service). |
| `MIN_DUMP_BYTES` | `4096` | Size floor. A dump smaller than this is deleted and the job fails — a "successful" dump of a few hundred bytes means something is wrong (emptied database, auth against the wrong target). Must be a positive integer **without leading zeros** — rejected outright like `MAX_BACKUPS` (see [the leading-zero guard learning](solutions/logic-errors/posix-shell-arithmetic-leading-zero-guard.md)). |
| `MAX_BACKUPS` | `14` | Newest archives to keep per database (≈ two weeks of nightly recovery points). Must be a positive integer **without leading zeros** — dash octal arithmetic on a `00`-style value would corrupt the prune (see [the leading-zero guard learning](solutions/logic-errors/posix-shell-arithmetic-leading-zero-guard.md)). Optional per CronJob — no job sets it initially. |
| `ORPHAN_GRACE_SECONDS` | `7200` | Orphan-sweep grace in seconds. A hidden temp older than this is culled as stranded; anything younger is kept (see Stranded temp files below). Default is twice the 3600s job deadline. Must be a positive integer **without leading zeros**. |
| `BACKUP_DIR` | `/backups` | Output directory (the job's PVC mount); artifacts land in `$BACKUP_DIR/$DB_NAME`. |
| `TZ` | (from caller) | Filename timestamp zone — the CronJobs set the POSIX string `EST5EDT,M3.2.0/2,M11.1.0/2` (the image ships no tzdata; see Schedule). |

**Floor calibration:** the 4096-byte default is calibrated against a measured live dump of LibreChat at **13,911 bytes** — ~3.4x headroom. This is deliberately tighter than the Postgres fleet's 8192 default: LibreChat's archive is small, and routine chat cleanup could push it under a floor with no headroom, redding the job permanently with no documented why. The corollary cuts the other way, by design: **if LibreChat usage shrinks the database below the floor, the job reddens** — that is the floor doing its job (a suspiciously small archive must not silently enter the restore pool). A red job with "below the MIN_DUMP_BYTES floor" in the log means: check the live database size, and recalibrate the floor in the CronJob only with a measured new baseline.

**Failure semantics, by mechanism:**

- **Every failure EXIT deletes the in-flight temp.** The script installs an EXIT trap after creating the dump temp: mongodump failing, `gzip -t` failing, undersized output, bad credentials — each path removes the temp and exits non-zero, so a red job never leaves a partial file a freshest-filename restore could grab. A green job always means a plausible archive exists in the folder.
- **A KILL strands only the hidden temp.** SIGKILL (deadline fire, OOM, eviction, node loss) runs no trap and strands that run's hidden temp; retention never matches it (leading dot, no `.archive.gz` suffix). The mongodump stderr capture never touches the share at all (container-local `/tmp` — see the redaction paragraph below), so a kill cannot strand the unredacted URI anywhere durable.
- **The next run's sweep reclaims stranded temps.** Every run opens with an orphan sweep (before the credentials check, before this run's `mktemp`) that culls hidden temps matching this database's names older than `ORPHAN_GRACE_SECONDS` (default 7200 = 2x the job deadline). The sweep is a heuristic for stale temps, not proof a writer is dead — a Job wedged in uninterruptible I/O can outlive its deadline, which is exactly why the grace is twice the deadline — and it is fail-safe: a listing or stat failure (SMB hiccup) skips it with a warning and the backup proceeds; nothing is deleted on uncertainty. Pattern reference: [the exit-trap/SIGKILL startup-sweep learning](solutions/best-practices/exit-trap-sigkill-age-grace-startup-sweep.md).
- **A prune failure keeps tonight's dump but fails red.** Retention is housekeeping, not backup: the published archive survives and the job exits non-zero so the share problem gets looked at. A failed directory listing cannot masquerade as an empty backlog — the listing is captured separately from the delete.
- **`gzip -t` before publish.** The full gzip stream is decompressed and CRC-checked before the rename; a truncated or corrupt stream is caught at publish time, not during a 2am restore (see Architecture — the archive format has no other self-verification).
- **Wrong credentials fail fast, visibly, with no partial archive.** An empty `DB_PASSWORD` fails with a plain message pointing at the secretKeyRef (the sealed secret was never filled in, or points at nothing) instead of a cryptic 2am auth failure; a non-alphanumeric password fails with a message pointing at the credential rules below. Either way mongodump never runs, and nothing is published (issue acceptance: bad credentials produce a fast red failure).

**Credential rules (rotation must preserve them):**

- **Passwords for backup-covered users must be alphanumeric-only (`A-Za-z0-9`).** mongodump takes no `PGPASSWORD`-style env var, so the script builds `mongodb://$DB_USER:$DB_PASSWORD@$MONGO_HOST/$DB_NAME?authSource=$DB_NAME&...` — and the URI grammar reserves `@ : / ? # [ ] % & =` plus whitespace; any of those in a password mis-splits the URI into a misleading auth failure (or a percent-escape parse error). The script rejects anything outside `A-Za-z0-9` outright, and its rejection message points here. The standard rotation procedure in [mongodb-runbooks.md](mongodb-runbooks.md) already generates alphanumeric-only passwords — keep doing that. No extra sync is needed for backups: the backup job reads the same `<app>-db-credentials` Secret as the operator, and backup pods are ephemeral, so the next night's run picks up a rotated password with no restart.
- **`ps`-visibility of the URI is accepted.** The full URI (password included) is readable from the process table for the dump's duration. This is the same exposure class the Postgres fleet already accepts with its `PGPASSWORD` environment variable (equally readable from `/proc`) — an accepted trade-off, not an oversight.

**Stderr redaction (why retained logs never contain the password).** mongodump echoes the full URI — password included — into stderr on every connect failure (verified live against the pinned image). The script therefore captures mongodump's stderr to a **container-local temp under `/tmp`** — never under the backup share — redacts it with a constant structural pattern (`sed -E 's#(://)([^:@/]+):([^@/]*)@#\1\2:***@#g'`, which masks the password segment of any `scheme://user:pass@host` URI while keeping username and host legible), re-emits it, and only then acts on the exit code. The capture-to-file form preserves mongodump's exit code exactly (a stderr pipe through sed would mask it behind sed's), and the capture location makes "the password is never retained" structural: a SIGKILL skips every cleanup path, but `/tmp` dies with the container — an unredacted capture on the NAS would strand forever, since the orphan sweep only matches dump-shaped temps.

---

## Snapshot consistency (per-collection)

**mongodump has no single-snapshot guarantee.** Where `pg_dump` takes one consistent snapshot (a single transaction across every table it reads), mongodump reads each collection independently — **each collection is dumped at a different instant**. A document written between two collections' dumps appears in the later dump but not the earlier one. In practice for this fleet: restore-time document counts may differ slightly across collections that were being written mid-dump, and collections are mutually consistent only to within the dump's duration.

This is **accepted** for homelab chat data — stated explicitly here so nobody inherits the Postgres doc's snapshot-consistency claims when reasoning about restore verification. Verify restores per-collection (see the restore procedure) rather than expecting exact cross-collection referential parity at a single instant.

**The `--oplog` upgrade path (documented, not implemented).** Running mongodump with `--oplog` captures the replica set's oplog window during the dump and produces a point-in-time-consistent snapshot. It is not enabled because it requires a role that can read the oplog (the `backup` builtin role) — the `librechat` app user holds `readWrite` on `LibreChat` only and deliberately gains no cluster-level privileges. When consistent snapshots start to matter, the shape is: add a **dedicated `librechat-backup` user** under `spec.users` in `apps/percona-mongodb/perconaservermongodb-mongodb.yaml` with the backup role (authSource `admin`) — never widen the app credential — point the CronJob's `DB_USER`/secret at it, and add `--oplog` to the dump plus `--oplogReplay` awareness to the restore docs. The script would need the flag added; that is a script change, so it is a deliberate upgrade, not a knob.

`--oplog` also widens the dump's scope, and the script is not shaped for it: per the mongodump docs, `--oplog` requires a **full dump of a replica set member** and fails outright when the dump is limited by `--db`, `--collection`, `--dumpDbUsersAndRoles`, or `--query` — and this script's DB-scoped connection URI (the `/$DB_NAME` path segment that makes `LibreChat` the dump target) is exactly such a limiter. The upgrade therefore means switching the script from the per-database URI to a full replica-set dump — a bigger change than appending a flag — and it changes what the archive holds: admin comes with all user and role definitions (an instance-level dump always includes them), config is partially included (a fixed list of its collections; `local` is excluded entirely), and every other user database in the cluster joins `LibreChat`. The restore side must account for those extra namespaces: select with `--nsInclude`/`--nsFrom`/`--nsTo` rather than replaying the whole archive, and never replay `admin` wholesale — with `--drop`, a restore that includes admin removes the live cluster's user credentials and replaces them with the dump's. The dedicated `librechat-backup` user requirement above is unchanged, and this stays documented-only until that deliberate upgrade happens.

---

## Triggering a job manually

```bash
kubectl create job --from=cronjob/librechat-db-backup librechat-db-backup-manual -n mongodb
```

This is an operational command, like `kubectl rollout restart` — GitOps governs committed manifests, not ephemeral Job objects created by hand. The CronJob is unchanged and the next nightly run proceeds normally. Watch it with:

```bash
kubectl logs -n mongodb -l job-name=librechat-db-backup-manual -f
```

A successful run prints a summary line: `Backup OK: db=LibreChat file=... size=...B retained=...`.

**Manual runs are NOT serialized against the nightly run.** `concurrencyPolicy: Forbid` governs scheduled fires only — a Job created by hand bypasses it entirely, so triggering inside the 04:30 ET window can stack a second `mongodump` beside a live one (two overlapping writes cannot corrupt each other — the per-run `mktemp` names are unique — but they race the share and each other's prune). When exclusivity matters, run the full sequence below: suspend, wait out any active run, trigger under the fixed name `librechat-db-backup-manual`, wait for terminal state, check the result, re-arm, then clean up. The fixed name is deliberate — the cleanup steps keep it reusable run after run. Every destructive step (3, 7, 8) is wrapped in a shell guard — step 3 acts on any terminal Job, while steps 7 and 8 act only on a COMPLETE one: a Failed Job is never unsuspended or deleted by this procedure, it stops you and asks for investigation — a pasted block still runs line by line, but a failed check makes each guard print STOP and skip its action. Read each STOP line as a hard stop.

```bash
# 1. Suspend the CronJob so the nightly trigger cannot fire mid-procedure.
kubectl patch cronjob librechat-db-backup -n mongodb -p '{"spec":{"suspend":true}}'

# 2. Wait out any active run. Suspending a CronJob does NOT stop an
#    already-running Job — this step is what actually guarantees exclusivity.
#    STOP — do not continue past a failed check: proceed ONLY when every
#    librechat-db-backup* Job row shows Complete or Failed in CONDITIONS AND the
#    pod listing shows no Running/Terminating backup pod.
kubectl get jobs -n mongodb -o custom-columns='NAME:.metadata.name,ACTIVE:.status.active,CONDITIONS:.status.conditions[*].type' | grep 'librechat-db-backup'
kubectl get pods -n mongodb | grep 'librechat-db-backup'

# 3. Remove any manual Job retained from a previous run — a leftover with
#    the fixed name makes step 4 fail with AlreadyExists. NEVER delete an
#    active Job; the gate is a TERMINAL condition (Complete or Failed).
#    A NotFound here (no retained Job — the normal first-run case) means
#    nothing to delete: continue to step 4. Anything else means the Job is
#    not confirmed terminal or not readable: STOP and investigate.
if CONDS=$(kubectl get job librechat-db-backup-manual -n mongodb -o jsonpath='{.status.conditions[*].type}' 2>&1); then
    case "$CONDS" in
        *Complete*|*Failed*) kubectl delete job librechat-db-backup-manual -n mongodb ;;
        *) echo "STOP: librechat-db-backup-manual not confirmed terminal (conditions: '${CONDS:-none}') — do not delete or proceed; investigate." ;;
    esac
else
    case "$CONDS" in
        *NotFound*) echo "No retained librechat-db-backup-manual Job — nothing to delete, continue to step 4." ;;
        *) echo "STOP: cannot read librechat-db-backup-manual — investigate before continuing. kubectl said:"; echo "$CONDS" ;;
    esac
fi

# 4. Create the manual Job.
kubectl create job --from=cronjob/librechat-db-backup librechat-db-backup-manual -n mongodb

# 5. Wait for the Job to complete (3900s = the 3600s deadline + margin).
#    GATE for steps 6-8: --for=condition=complete observes success only —
#    a Job that fails never turns Complete, so a failure burns the full
#    timeout and then exits non-zero. STOP on failure: do not run steps 6-8;
#    investigate first (describe the Job, check its conditions, describe its pod).
kubectl wait -n mongodb --for=condition=complete --timeout=3900s job/librechat-db-backup-manual \
    || { echo "STOP: job not complete — investigate before cleanup or unsuspend."; false; }

# 6. Check the result — the summary line is "Backup OK: ...". Read the logs
#    BEFORE any cleanup or re-arm; this step deletes nothing.
kubectl logs -n mongodb -l job-name=librechat-db-backup-manual

# 7. Re-arm the nightly schedule — explicitly gated on the Job being
#    COMPLETE, not merely terminal. A Failed job must not be re-armed past:
#    the CronJob stays suspended (a suspended CronJob fires nothing, so a
#    broken job cannot silently stack onto tonight's run) until someone has
#    looked at the failure.
CONDS=$(kubectl get job librechat-db-backup-manual -n mongodb -o jsonpath='{.status.conditions[*].type}')
case "$CONDS" in
    *Complete*) kubectl patch cronjob librechat-db-backup -n mongodb -p '{"spec":{"suspend":false}}' ;;
    *Failed*) echo "STOP: job Failed — do not unsuspend or delete. Investigate first: kubectl logs job/librechat-db-backup-manual -n mongodb" ;;
    *) echo "STOP: job not terminal (conditions: '${CONDS:-none}') — CronJob left suspended; investigate." ;;
esac

# 8. Delete the manual Job so the name is reusable next time — gated on
#    COMPLETE for the same reason as step 7: a Failed Job is kept for
#    investigation (its logs live on the Job object; deleting the Job
#    deletes them). The published archive lives on the SMB share and is
#    not affected by deleting the Job object.
CONDS=$(kubectl get job librechat-db-backup-manual -n mongodb -o jsonpath='{.status.conditions[*].type}')
case "$CONDS" in
    *Complete*) kubectl delete job librechat-db-backup-manual -n mongodb ;;
    *Failed*) echo "STOP: job Failed — keep the Job for investigation: kubectl logs job/librechat-db-backup-manual -n mongodb" ;;
    *) echo "STOP: librechat-db-backup-manual not confirmed terminal (conditions: '${CONDS:-none}') — leave the Job in place and investigate." ;;
esac
```

Don't forget the final unsuspend: a suspended CronJob fires nothing, silently, every night. Also note that a nightly fire arriving while the previous night's Job is still wedged under the deadline is **skipped** by `Forbid` (not queued) — one more reason a red/missing night deserves a look at the share even when the next night goes green.

---

## Restore procedure

Archives restore with `mongorestore --gzip --archive`. Always restore into a **scratch database** first — never over the live database — verify, and only then decide what happens next.

**Restores run as a temporary user holding the built-in `restore` role — created per drill, dropped after.** Neither standing credential works: the app user (`readWrite` on its own database) cannot create or write a differently named scratch database, and `clusterAdmin` — the obvious next guess — manages cluster operations, not data: it holds no `insert`/`createCollection`/`find` on a fresh database, so both the restore and the count verification would fail.

The `restore` role is mongorestore's documented minimum. Per the MongoDB 8.0 docs (Built-In Roles → Backup and Restoration Roles), it "provides the necessary privileges to restore data from backups if the data does not include `system.profile` collection data and you run mongorestore without the `--oplogReplay` option" — both true for this fleet's archives. Its collection-level actions include `insert`, `createCollection`, `createIndex`, and `dropCollection` (which is why the `--drop` path works), but it grants **no `find` on data collections** — read-back is deliberately excluded — so the count verification runs under `readAnyDatabase` alongside it. Both roles are granted on the `admin` database because that is what the creating principal can grant: granting a role scoped to another database requires `grantRole` on that database, and the PSMDB `userAdmin` user holds it only on `admin`. The temp user is created from the `userAdmin` credentials — secret `mongodb-users`, keys `MONGODB_USER_ADMIN_USER` / `MONGODB_USER_ADMIN_PASSWORD` (namespace `mongodb`), the same access pattern as the replica-set checks in [mongodb-runbooks.md](mongodb-runbooks.md) — and dropped again in the cleanup step.

**All commands authenticate with `--host` + `-u` + `-p` — no hand-built connection URIs.** A pasted-together `mongodb://user:pass@host` URI mis-splits on any URI-reserved character in the password (`@ : / ? #` and friends), producing a misleading auth failure naming the wrong cause; the flag form cannot be mis-parsed. Passwords still pass through the command line, so the ps-visibility acceptance in the credential rules above applies equally here.

**Copy the archive to `/tmp` before restoring.** Read the archive from the mounted share (or `kubectl cp` it into the restore pod) into the pod's container-local `/tmp` first, then point `--archive=` at the copy: mongorestore holds the archive open for the whole restore, and reading it directly off the SMB share lets tonight's retention prune (or any manual prune) delete or disturb the open file mid-read. The Postgres fleet's restore doc follows the same rule.

**`--drop` semantics — the one that bites at 2am:**

- **A drill into an EMPTY scratch database needs no `--drop`.** Nothing pre-exists, so the restore writes onto empty collections.
- **A real DR restore — or any restore into a database that already holds data — needs `--drop`.** Without it, every document whose `_id` already exists fails individually (logged; the restore continues with the rest), so re-running a failed restore, or restoring over the recreated-and-empty-but-partially-loaded database, produces a partial merge that can look complete. `--drop` makes each collection deterministic: dropped, then fully written from the archive.

**`--dryRun` is not an integrity proof.** `mongorestore --dryRun` parses the archive's metadata (BSON document headers and collection index) and stops — it proves the archive parses, not that its content restores. The count-verified drill below is the proof.

Worked example — restoring the latest `LibreChat` archive into a scratch database (`LibreChat_restore`):

```bash
# 1. Get an archive. Either grab the newest file from the Unraid share
#    (Backups/mongodb/librechat-db-backups/) or trigger a fresh one
#    via the guarded manual-trigger sequence above.

# 2. Start a restore pod with the pinned backup image (same lockstep tag as
#    the cluster — see Upgrading). Credentials are resolved on the
#    workstation and interpolated into the commands below; they are never
#    written into the pod spec or committed.
USERADMIN_USER=$(kubectl get secret mongodb-users -n mongodb -o jsonpath='{.data.MONGODB_USER_ADMIN_USER}' | base64 -d)
USERADMIN_PW=$(kubectl get secret mongodb-users -n mongodb -o jsonpath='{.data.MONGODB_USER_ADMIN_PASSWORD}' | base64 -d)
kubectl run mongo-restore-test -n mongodb \
  --image=percona/percona-server-mongodb:8.0.19-7 --restart=Never -- sleep infinity
kubectl wait -n mongodb --for=condition=Ready pod/mongo-restore-test --timeout=60s

# 3. Copy the archive in — /tmp first, never restore straight off the share.
kubectl cp /tmp/LibreChat-YYYYMMDD-HHMMSS.archive.gz mongodb/mongo-restore-test:/tmp/restore.archive.gz

# 4. Create the temporary drill user, dropped again in step 7. Two roles,
#    each earning its place (see the privilege notes above): restore covers
#    mongorestore itself — insert/createCollection/createIndex/
#    dropCollection (the --drop path) on non-system collections — but
#    deliberately grants NO find on data collections; readAnyDatabase
#    covers the count verification. A duplicate-user error here means a
#    previous drill aborted before its cleanup: drop the leftover first
#    (see the abort note below the block).
DRILL_PW=$(openssl rand -hex 16)
kubectl exec -n mongodb mongo-restore-test -- mongosh \
  --host mongodb-rs0.mongodb.svc.cluster.local:27017 \
  --authenticationDatabase admin \
  -u "$USERADMIN_USER" -p "$USERADMIN_PW" \
  --quiet \
  --eval "db.getSiblingDB('admin').runCommand({ createUser: 'restore_drill', pwd: '$DRILL_PW', roles: [ { role: 'restore', db: 'admin' }, { role: 'readAnyDatabase', db: 'admin' } ] })"

# 5. Restore into the scratch database. Every connection in this procedure
#    uses --host + -u + -p, never a hand-built mongodb:// URI. The
#    --nsFrom/--nsTo mapping directs the restore (no URI path segment).
kubectl exec -n mongodb mongo-restore-test -- mongorestore \
  --host mongodb-rs0.mongodb.svc.cluster.local:27017 \
  --authenticationDatabase admin \
  -u restore_drill -p "$DRILL_PW" \
  --gzip --archive=/tmp/restore.archive.gz \
  --nsFrom='LibreChat.*' --nsTo='LibreChat_restore.*'

# 6. Sanity-check: countDocuments() on the core collections, restored vs
#    live. Expect small drift: collections written mid-dump (per-collection
#    consistency, above) and documents written after the dump was taken.
for DB in LibreChat_restore LibreChat; do
  kubectl exec -n mongodb mongo-restore-test -- \
    mongosh --host mongodb-rs0.mongodb.svc.cluster.local:27017 \
    --authenticationDatabase admin \
    -u restore_drill -p "$DRILL_PW" \
    "$DB" --quiet \
    --eval '["conversations", "messages", "users"].forEach(c => print(c, db.getCollection(c).countDocuments({})));'
done

# 7. Cleanup: empty the scratch database, then drop the temp user. The
#    restore role drops COLLECTIONS, not databases (dropDatabase is not in
#    the role) — dropping every collection empties the database and it
#    disappears from listings. The user drop needs userAdmin again.
kubectl exec -n mongodb mongo-restore-test -- mongosh \
  --host mongodb-rs0.mongodb.svc.cluster.local:27017 \
  --authenticationDatabase admin \
  -u restore_drill -p "$DRILL_PW" \
  --quiet \
  --eval 'db.getSiblingDB("LibreChat_restore").getCollectionNames().forEach(c => db.getSiblingDB("LibreChat_restore").getCollection(c).drop())'
kubectl exec -n mongodb mongo-restore-test -- mongosh \
  --host mongodb-rs0.mongodb.svc.cluster.local:27017 \
  --authenticationDatabase admin \
  -u "$USERADMIN_USER" -p "$USERADMIN_PW" \
  --quiet \
  --eval 'db.getSiblingDB("admin").runCommand({ dropUser: "restore_drill" })'
kubectl delete pod -n mongodb mongo-restore-test
rm /tmp/LibreChat-YYYYMMDD-HHMMSS.archive.gz
```

**If the drill aborts midway, the temp user must still be dropped — and when you are RETRYING the drill, empty the scratch database BEFORE dropping it.** The drill user outlives a failed run and holds cluster-wide restore and read privileges; the cleanup above is the only thing that removes it. If the pod was already deleted, start it again (step 2) and run the remaining cleanup commands against it.

The retry order matters because the two halves of step 7 run under different credentials: the collection-drop loop authenticates as the drill user, so it fails once that user is gone. A retry into a leftover partial `LibreChat_restore` is also no longer the empty-target drill this procedure describes — without `--drop` every document whose `_id` already exists fails individually, producing a partial merge that can look complete (see the `--drop` semantics above). When retrying: re-create the pod if needed (step 2), run the step-7 collection-drop loop against `LibreChat_restore`, THEN run the step-7 `dropUser` command, then start again from step 2. When NOT retrying, the user drop is the urgent half, but sequence it the same way: run the step-7 collection-drop loop BEFORE the `dropUser` command. The loop authenticates as the drill user, so once that user is gone the scratch database can only be emptied by re-creating the user first (drill step 4); the leftover `LibreChat_restore` is inert in the meantime, so the emptying itself is the half that can wait — not the ordering.

Optionally exercise the real-DR variant under controlled conditions: after the first (empty-scratch, no `--drop`) drill, run the step-5 `mongorestore` a second time **with `--drop`** and re-run the counts — the restore role's `dropCollection` covers that path, and it is the closest rehearsal of the real disaster below.

**Real disaster recovery — restoring into the live `LibreChat` database.** This step replaces live data, but `--drop` is not a database wipe: **it drops each collection present in the ARCHIVE before restoring it — a live collection that is absent from the archive survives untouched,** so the restored result can still contain data outside the recovery point (e.g. a collection created after the dump was taken). When a true full replacement is required, the block below includes a read-only compare step that identifies those live-only collections so they can be dropped explicitly. This is the disaster step, not a drill — confirm twice that the archive is the newest **pre-incident** one (not blindly the newest file on the share) before running it. Rebuild the temporary restore-role user exactly as in drill steps 2 and 4, copy the chosen archive in as in step 3, then:

```bash
# Real-DR restore. Structure: steps 1-2 are read-only listings that the
# full-replacement check in step 5 needs, step 3 is the restore (gated),
# steps 4-5 run only after an exit-0 restore, step 6 cleans up on BOTH
# paths (success and failure).

# 1. Read-only: list the namespaces the archive contains. --dryRun parses
#    the archive metadata and imports nothing; --verbose makes it print
#    one "found collection" line per namespace. mongorestore still
#    connects to the cluster (it reads the server version), so the usual
#    --host/-u/-p auth applies. mongorestore logs to stderr, hence 2>&1.
kubectl exec -n mongodb mongo-restore-test -- mongorestore \
  --host mongodb-rs0.mongodb.svc.cluster.local:27017 \
  --authenticationDatabase admin \
  -u restore_drill -p "$DRILL_PW" \
  --gzip --archive=/tmp/restore.archive.gz \
  --dryRun --verbose 2>&1 | grep 'found collection'

# 2. Read-only: list the live LibreChat collections. Keep both listings
#    from steps 1 and 2 — --drop removes only the collections the archive
#    contains, so step 5 uses this pair to spot live-only ones.
kubectl exec -n mongodb mongo-restore-test -- mongosh \
  --host mongodb-rs0.mongodb.svc.cluster.local:27017 \
  --authenticationDatabase admin \
  -u restore_drill -p "$DRILL_PW" \
  --quiet \
  --eval 'print(db.getSiblingDB("LibreChat").getCollectionNames().sort().join("\n"))'

# 3. Restore into the REAL LibreChat database, replacing what is there.
#    Same-name restore, so no --nsFrom/--nsTo mapping. Plain archive
#    restore — deliberately NO oplog flags (--oplogReplay needs a custom
#    anyAction role; it stays a documented upgrade path only — see
#    Snapshot consistency). GATED: steps 4 and 5 only run when this
#    exits 0.
if kubectl exec -n mongodb mongo-restore-test -- mongorestore \
  --host mongodb-rs0.mongodb.svc.cluster.local:27017 \
  --authenticationDatabase admin \
  -u restore_drill -p "$DRILL_PW" \
  --gzip --archive=/tmp/restore.archive.gz \
  --drop; then

  # 4. Verify counts on the core collections, same loop as drill step 6 —
  #    reachable only after the restore exited 0.
  kubectl exec -n mongodb mongo-restore-test -- mongosh \
    --host mongodb-rs0.mongodb.svc.cluster.local:27017 \
    --authenticationDatabase admin \
    -u restore_drill -p "$DRILL_PW" \
    LibreChat --quiet \
    --eval '["conversations", "messages", "users"].forEach(c => print(c, db.getCollection(c).countDocuments({})));'

  # 5. Full-replacement check (see the --drop semantics above): compare
  #    the live list from step 2 against the archive list from step 1.
  #    Any collection present live but absent from the archive survived
  #    the restore and holds data OUTSIDE the recovery point; drop each
  #    one explicitly when a true full replacement is required:
  #      db.getSiblingDB("LibreChat").getCollection("<live-only-name>").drop()
  #    The restore role's dropCollection covers it (the drill's step-7
  #    collection-drop loop uses the same privilege). A surviving side
  #    collection may be acceptable — but that is a judgment call, and
  #    it should be a made one, not an accident.

else
  echo "STOP: mongorestore did not exit 0 — the step-4 counts were skipped and LibreChat may be partially restored."
  echo "Do NOT resume the Application on an unverified restore."
  echo "Diagnose: the mongorestore output above names tool-level faults (auth, archive, connection); for pod-level faults use kubectl describe pod -n mongodb mongo-restore-test and kubectl logs -n mongodb mongo-restore-test."
  echo "Fix the cause, then REPEAT from the archive-copy step: the cleanup below removes this attempt's drill user, so rebuild the pod and the drill user (drill steps 2 and 4), re-copy the archive (drill step 3), and run this block again."
  echo "A restore counts as succeeded only when one has exited 0 AND the counts verified — resume the Application no earlier."
fi

# 6. Cleanup — runs on BOTH paths. The drill user holds cluster-wide
#    restore and read privileges and must not outlive the attempt,
#    whatever its outcome (same discipline as the drill section's abort
#    note above).
kubectl exec -n mongodb mongo-restore-test -- mongosh \
  --host mongodb-rs0.mongodb.svc.cluster.local:27017 \
  --authenticationDatabase admin \
  -u "$USERADMIN_USER" -p "$USERADMIN_PW" \
  --quiet \
  --eval 'db.getSiblingDB("admin").runCommand({ dropUser: "restore_drill" })'
kubectl delete pod -n mongodb mongo-restore-test
```

See Step 7 in [disaster-recovery.md](disaster-recovery.md) for where this fits in the full rebuild sequence.

---

## Upgrading (version-pin rule)

The backup CronJob pins `image: percona/percona-server-mongodb:8.0.19-7` — an exact tag match to the cluster's pin in `apps/percona-mongodb/perconaservermongodb-mongodb.yaml`. `mongodump` ships with the server (the tools are versioned with it in the percona image), and an older client can fail on newer wire features with no clue in the error text.

**Rule: bump the backup CronJob image tag in the SAME change as the cluster image bump.** Unlike the early Postgres fleet, this is **enforced, not prose**: the `db-version-pin-check.sh` pre-commit check pairs percona-image backup CronJobs against the PSMDB cluster manifest's `image:` pin (exact-tag equality; digest pins rejected) for every engine, and a commit that bumps one side without the other fails the hook. The check even fires on a cluster-image-only commit (the PSMDB cluster manifest is itself a trigger), so the lockstep cannot be half-applied. Both pins sit one grep apart:

```bash
grep -rn "percona-server-mongodb:8" apps/percona-mongodb/perconaservermongodb-mongodb.yaml apps/librechat/cronjob-librechat-db-backup.yaml
```

The same check guards the Postgres fleet (CNPG pairing); the MariaDB engine is not yet covered — its verify jobs pin `mariadb:12.2.2` by prose only.

---

## Trust boundary (accepted)

Dumps are plaintext BSON, gzip-compressed — and compression is not encryption — on the Unraid `Backups` share. The share uses one shared SMB credential with `noperm`/0777 semantics, so anything that can mount any `smb-backups` volume can read or modify every database's dumps — including LibreChat chat histories.

This boundary is **accepted for the on-NAS copy** — it is the homelab's standard backup share model, the same acceptance as the Postgres and MariaDB fleets, and narrowing it was deliberately out of scope. It is NOT acceptable offsite: the future offsite shipper MUST encrypt dumps client-side before upload. Nothing in the mongodump archive format provides confidentiality.

---

## NetworkPolicy contingency

The `mongodb` namespace has no NetworkPolicy today, so the backup jobs need no egress rules. If `mongodb` ever gains a default-deny policy, the backup jobs will need explicit egress rules for **DNS** and **27017** (to reach `mongodb-rs0`).

SMB writes need nothing: the job pod writes to the mounted PVC filesystem, and the SMB CSI **node plugin** does the actual network I/O to Unraid — the pod itself never speaks SMB.

---

## Adding a new app

Each app's backup is two manifest files copied from an existing app plus one schedule decision. No script changes, ever.

1. **Provision the app's MongoDB user first**, per [mongodb-runbooks.md](mongodb-runbooks.md) → "Adding a new application": the user in `spec.users` with `readWrite` on its own database, and the `<app>-db-credentials` Secret (namespace `mongodb`, key `password`). The password must be **alphanumeric-only** — the backup URI cannot carry URI-reserved characters (see the credential rules above), and the script will reject anything else on every run.
2. **Copy the two manifests** from `apps/librechat/` into the new app's directory: `persistentvolumeclaim-<app>-db-backups.yaml` and `cronjob-<app>-db-backup.yaml`. Both set `namespace: mongodb` explicitly — keep that, even though the files live in the app's directory. Set `DB_NAME`, `DB_USER`, the `secretKeyRef` Secret name, and all resource names (CronJob `<app>-db-backup`, PVC `<app>-db-backups`, volumes/mounts). Keep the image tag exactly as committed — it must match the cluster pin, and the pre-commit check enforces it.
3. **Take the next free 15-minute slot OUTSIDE 02:00–02:59 ET**, continuing past the fleets' taken slots (Postgres 01:00–04:15, MariaDB 01:05–01:55, MongoDB 04:30). Check the schedule tables in [postgres-backups.md](postgres-backups.md), [mariadb-backups.md](mariadb-backups.md), and this doc. **DST rationale, again, because this is the step where it gets violated:** 02:00–02:59 ET does not exist on the America/New_York spring-forward night, and Kubernetes silently skips a job scheduled inside it once a year — no error, just a missing backup.
4. **Optionally set `MAX_BACKUPS`** in the job's env to override the 14-archive default (e.g. a high-churn database that should keep more recovery points). `MIN_DUMP_BYTES` also exists — recalibrate only with a measured baseline of the new database's real dump size (see Floor calibration above). `ORPHAN_GRACE_SECONDS` exists too — leave the 7200s default unless a hand-created Job legitimately runs longer than two hours.
5. **Add a row to the schedule table** at the top of this document, including the secret name and namespace.

---

## Post-deploy verification

[Issue 99](https://github.com/Taegost/homelab-k8s/issues/99) tracks the acceptance procedure; its authoritative criteria live in the issue (fetch live with `gh issue view 99`). The dated verification record is appended to this document when complete, in the same shape as the Postgres and MariaDB fleets' records below their procedure sections.

---

## Recovery expectations

- **RPO: up to ~24 hours per database — assuming that night's run succeeded.** Nightly dumps are the recovery layer — a restore loses everything written since that database's last successful nightly dump. A failed run is not retried until the next night (`backoffLimit: 0` — no same-night re-attempt), and a secondary stepdown mid-dump has the same effect as any other failure, so after a failure the newest archive can be up to ~48 hours old (failed runs surface only via CronJob/Job status until backup-failure alerting exists — Issue 90).
- **The Unraid NAS is a single failure domain, and it holds the ONLY copies.** Until the offsite shipper exists, losing the NAS loses the backups along with the cluster. Do not treat the presence of nightly dumps as protection against NAS loss.
