---
title: "MongoDB Nightly Logical Backup Pattern: One Env-Driven mongodump Script, N Replica-Reading CronJobs"
date: 2026-12-10
last_refreshed: 2026-12-10
category: conventions
module: mongodb
problem_type: convention
component: background_job
severity: high
applies_when:
  - "Adding a backup for a new app with a PSMDB (Percona Server for MongoDB) database"
  - "Writing or modifying the shared mongodump backup script or its credential handling"
  - "Scheduling CronJobs in America/New_York near the 2 AM hour"
  - "Bumping the PSMDB cluster image version"
  - "Choosing integrity checks or consistency claims for mongodump archives"
tags:
  - mongodb
  - psmdb
  - percona
  - backups
  - mongodump
  - cronjob
  - gitops
  - dst
---

# MongoDB nightly logical backup pattern — one shared script, per-app CronJobs, secondary reads

## Context

The shared PSMDB cluster had replication only — it survives node loss, but not cluster-wide loss, storage corruption, or an accidental `DROP`. The runbook deferred backups to a nonexistent S3 endpoint (PBM, the operator's backup layer, requires S3-compatible storage; epic decision #89 keeps this cluster off S3/B2 entirely), so the cluster's app databases shipped with no backup at all. Issue 99 landed the fleet: one CronJob per app dumping nightly (first slot 04:30 ET, LibreChat) to per-app `smb-backups` PVCs on the Unraid `Backups` share, running one shared env-driven script. This is the third backup fleet and the second instance of the single-layer CronJob pattern — the Postgres sibling is [the CNPG nightly logical backup pattern](cnpg-nightly-logical-backup-pattern.md), the MariaDB sibling (operator Backup CRs + verify layer, a different shape) is [the MariaDB nightly logical backup pattern](mariadb-nightly-logical-backup-pattern.md). The operator procedure is in `docs/mongodb-backups.md`.

The pattern:

- **One shared, env-driven script** — ConfigMap `mongodb-backup-script` in the `mongodb` namespace (`apps/percona-mongodb/configmap-mongodb-backup-script.yaml`). All backup CronJobs mount and run it; per-job environment variables (`DB_NAME`, `DB_USER`, `DB_PASSWORD` via secretKeyRef, optionally `MAX_BACKUPS`/`MIN_DUMP_BYTES`) are the only configuration. Never fork the script for one app.
- **N per-app CronJobs in the engine namespace** — `cronjob-<app>-db-backup.yaml` lives in each app's directory with `namespace: mongodb` set explicitly (the job must read the app's `<app>-db-credentials` Secret there; credentials are never duplicated out of `mongodb`).
- **Bounded runtime, fail-fast retries** — `activeDeadlineSeconds: 3600` on `jobTemplate.spec` (CronJobSpec has no such field; misplaced, it is silently pruned), `concurrencyPolicy: Forbid`, `backoffLimit: 0`, history limits 3/3, non-root UID 1001/GID 0 with all capabilities dropped, `automountServiceAccountToken: false`.
- **Reads a replica-set secondary** — `mongodb-rs0` headless service with `readPreference=secondaryPreferred` in the URI.
- **gzip archives via hidden temp + atomic publish** — `<db>-YYYYMMDD-HHMMSS.archive.gz` published by single same-directory rename after `gzip -t` and a size floor (gotchas 4 and 5).

## Guidance

### The gotcha list

Each of these was a decision with a failure mode behind it. When touching the backup fleet, respect all seven:

1. **The percona image ships NO tzdata — POSIX TZ string, not an IANA name.** Two timezone layers, and they must not be confused: the CronJob's `timeZone: America/New_York` field governs when the schedule fires (evaluated by the kube controller, which has tzdata); the container's `TZ` env governs filename timestamps, and there an IANA name fails *silently* — `TZ=America/New_York` renders UTC wall-clock under a garbage zone name, stamping 04:30 ET runs as 09:30. The CronJobs set `TZ=EST5EDT,M3.2.0/2,M11.1.0/2` — glibc's documented file-free POSIX TZ format (`M3.2.0/2` = 2nd Sunday of March 02:00, `M11.1.0/2` = 1st Sunday of November), parsed without any tzdata on disk. Fixing the stamps by baking tzdata into the image or mounting `/etc/localtime` was rejected: both require image/host changes and the mount conflicts with the fleet's security posture.

2. **mongodump echoes the URI — password included — into stderr on connect failure; redact structurally, never by literal substitution.** The script captures mongodump's stderr to a container-local temp under `/tmp` (never the backup share — a SIGKILL runs no trap, and an unredacted capture stranded on the NAS would never be reclaimed; `/tmp` dies with the container), redacts with a constant structural pattern — `sed -E 's#(://)([^:@/]+):([^@/]*)@#\1\2:***@#g'`, masking the password segment of any `scheme://user:pass@host` URI — re-emits, and only then acts on the exit code. Two load-bearing details: the capture-to-file form preserves mongodump's exit code exactly (a stderr pipe through sed would mask it behind sed's), and the pattern interpolates nothing from the environment, so no password content can crash or silently bypass the redaction the way literal-substitution schemes do (an empty password aborts sed under `set -eu`; metacharacters silently no-op the substitution). The `ps`-visibility of the URI on the command line is the same accepted exposure class as the PG fleet's `PGPASSWORD` — documented, not chased.

3. **No PGPASSWORD equivalent: the URI is built by string concatenation, so password charset is load-bearing — alphanumeric-only.** The URI grammar reserves `@ : / ? # [ ] % & =` plus whitespace; any of those mis-splits the URI into a cryptic auth failure naming the wrong principal (or a percent-escape parse error). The script rejects any password outside `A-Za-z0-9` and any empty value, fail-fast, with messages pointing at the runbook's rotation rule. The same identifier guard (`A-Za-z0-9_-`) covers `DB_NAME` and `DB_USER`, which feed `mkdir -p $BACKUP_DIR/$DB_NAME`, every retention/sweep glob, and the URI userinfo. And the `/$DB_NAME` path segment is the DUMP TARGET — `authSource` only selects the authentication database; without the segment mongodump attempts every database the user can read (red under single-db grants, silently-wrong under broader ones).

4. **`gzip -t` is the only integrity check — add none, assume none.** Unlike pg_dump's custom format (internally checksummed, refused loudly by pg_restore), a mongodump `--gzip` archive carries no internal self-verification mongorestore would enforce: it is a BSON stream inside gzip, and a truncated stream surfaces only as a restore-time read error. The script decompresses the whole stream (`gzip -t`) and checks the size floor before the atomic rename, so corruption is caught at publish time, not at 2am. Nothing downstream re-checks; the publish gate is the fleet's entire structural proof.

5. **mongodump has no single-snapshot guarantee — do not inherit pg_dump's consistency claims.** Each collection is dumped at a different instant; a document written mid-dump appears in one collection's dump but not another's. Restore-time document counts may drift slightly across concurrently-written collections, and restore verification must be per-collection, not cross-collection parity at an instant. The fix (`--oplog` for a point-in-time-consistent dump) requires the `backup` builtin role the app user deliberately lacks — the documented upgrade path is a dedicated `<app>-backup` user so the app credential gains no backup privileges, never widening the app user.

6. **Version lockstep per engine, enforced not prose.** Backup job images pair exactly with their engine's cluster pin — percona-image CronJobs against the PSMDB cluster's `image:` (`apps/percona-mongodb/perconaservermongodb-mongodb.yaml`), CNPG-image CronJobs against `apps/postgres/cluster-postgres.yaml` `imageName:` — enforced by the generalized `db-version-pin-check.sh` pre-commit check (exact-tag equality, digest pins rejected, and a cluster-manifest-only commit still triggers the check, so the lockstep cannot be half-applied). An older mongodump can fail on newer wire features with no clue in the error text. The MariaDB engine is the known remaining gap (its verify jobs pin `mariadb:12.2.2` by prose only — lower severity because that script needs only `sh`/`gzip`/`stat`).

7. **Secondary stepdown mid-dump reddens the run — schedule upgrades outside the window.** `readPreference=secondaryPreferred` keeps read load off the primary, but a secondary stepping down mid-dump (operator rolling restart, node drain) kills the cursor and fails the run; with `backoffLimit: 0` the retry is tomorrow night and the RPO stretches toward 48h. Avoid scheduling cluster upgrades or disruptive maintenance inside the backup window; a one-off red night after maintenance is expected and self-heals.

Shared with both siblings (same mechanisms, same rationale): the DST dead-hour rule — nothing scheduled 02:00–02:59 ET, the hour that does not exist on the America/New_York spring-forward night; hidden-temp atomic publish with the EXIT-trap/SIGKILL-orphan-sweep pair (generalized in `docs/solutions/best-practices/exit-trap-sigkill-age-grace-startup-sweep.md`); the leading-zero numeric-guard class on every arithmetic knob (`docs/solutions/logic-errors/posix-shell-arithmetic-leading-zero-guard.md`); prune-failure-keeps-tonight's-dump; the plaintext trust boundary (accepted on-NAS, client-side encryption mandatory for any future offsite shipper); and the default-deny NetworkPolicy contingency (this fleet would need DNS + 27017 egress).

## Why This Matters

- **The un-backed-up state was real here until 2026-12.** The runbook deferred backups to an S3 endpoint the cluster will never have — but the single-layer CronJob pattern needs no new infrastructure. A deferral that reads as "blocked on infrastructure" when the pattern already exists is worse than no deferral: nobody schedules the work.
- **The password-echo failure mode leaks silently.** A wrong credential is the most common backup failure, and mongodump's connect-failure stderr contains the full URI — into pod logs that are retained. Without capture-redact-emit, every auth failure prints the password; with literal-substitution redaction, an empty or metacharacter password bypasses the redaction exactly on that failure path.
- **A gzip-name archive proves nothing about its content.** With no format-level checksum, a truncated or corrupt archive sits in the restore pool looking normal until a restore reads it — hence `gzip -t` + size floor at publish, and `--dryRun` explicitly demoted from "integrity proof" to "metadata parse".
- **The consistency claim you inherit is the one you verify against.** Reasoning from the Postgres doc ("dump internally consistent at snapshot") would make a small cross-collection count drift look like data loss instead of the dump mechanism behaving as documented.
- **The DST skip is invisible for a year**, and the TZ layers fail in opposite directions: drop `timeZone` and the slot fires five hours off; use an IANA container TZ and the *filename* reads five hours off while the job fires correctly — the stamp drift is the only symptom.

## When to Apply

- Adding a backup for a new app with a PSMDB database — copy the two manifests from an existing app, set `DB_NAME`/`DB_USER`/secret/schedule, take a free slot outside 02:00–02:59 ET, add the schedule-table row. Steps are in `docs/mongodb-backups.md` → "Adding a new app".
- Reviewing or modifying the shared script ConfigMap or any backup CronJob — especially anything touching credential handling, the URI, or the publish pipeline.
- Rotating a backup-covered user's password — keep it alphanumeric-only (gotcha 3); no backup-side sync needed (pods are ephemeral).
- Planning a PSMDB cluster image bump — the backup CronJob tags move in the same change (gotcha 6).
- Writing or reviewing backup tooling for any engine that builds connection URIs from secrets — gotchas 2 and 3 generalize (capture-redact-emit; charset as a load-bearing input).
- Restoring a mongodump archive or writing restore docs — `--drop` semantics, `/tmp` copy first, per-collection verification (gotchas 4 and 5).

## Examples

Per-app diffs are the complete set — resource names (file names, CronJob/PVC names), `DB_NAME`, `DB_USER`, secret name, and the cron slot. Everything else is byte-identical:

```yaml
# apps/<app>/cronjob-<app>-db-backup.yaml (excerpt — the only per-app lines)
metadata:
  name: <app>-db-backup
  namespace: mongodb           # NOT the app's namespace — reads the db-credentials Secret there
spec:
  schedule: "30 4 * * *"       # ET slot, never inside 02:00–02:59
  timeZone: "America/New_York"
...
              env:
                - name: DB_NAME
                  value: LibreChat
                - name: DB_USER
                  value: librechat
                - name: TZ
                  value: "EST5EDT,M3.2.0/2,M11.1.0/2"   # POSIX string — image has no tzdata
                - name: DB_PASSWORD
                  valueFrom:
                    secretKeyRef:
                      name: librechat-db-credentials    # key password, namespace mongodb
```

The script's URI contract, pinned by the test harness's argv check — the `/$DB_NAME` segment is the dump target, not `authSource`:

```
mongodb://$DB_USER:$DB_PASSWORD@$MONGO_HOST/$DB_NAME?authSource=$DB_NAME&readPreference=secondaryPreferred
```

## Related

- `docs/mongodb-backups.md` — the operator process doc: schedule table, retention, manual triggers, restore procedure, new-app steps
- `apps/percona-mongodb/configmap-mongodb-backup-script.yaml` — the shared script and its full inline rationale
- `apps/percona-mongodb/perconaservermongodb-mongodb.yaml` — the cluster image pin and `spec.users` (the dedicated-backup-user upgrade path adds its user here)
- `apps/librechat/cronjob-librechat-db-backup.yaml` — the first consumer CronJob, with the self-contained POSIX-TZ comment
- `docs/solutions/conventions/cnpg-nightly-logical-backup-pattern.md` — the Postgres sibling (single-snapshot pg_dump, custom-format integrity, replica reads)
- `docs/solutions/conventions/mariadb-nightly-logical-backup-pattern.md` — the MariaDB sibling (operator Backup CRs + verify layer — the other shape a fleet can take)
- `docs/solutions/logic-errors/posix-shell-arithmetic-leading-zero-guard.md` — the numeric-guard class on `MAX_BACKUPS`/`MIN_DUMP_BYTES`/`ORPHAN_GRACE_SECONDS`
- `docs/solutions/best-practices/exit-trap-sigkill-age-grace-startup-sweep.md` — the trap-plus-startup-sweep pattern behind the publish/stranded-temp semantics
- `docs/solutions/best-practices/mongodb-backup-fleet-implementation-gotchas.md` — the implementation-depth complement: POSIX-vs-IANA TZ formats, the per-engine version-pin check's design rules, incompressible harness stub payloads, the guard idioms
- `docs/mongodb-runbooks.md` — user provisioning and credential rotation (alphanumeric-only) for backup-covered users
- `docs/plans/2026-12-09-002-feat-mongodb-nightly-mongodump-backups-plan.md` — the plan and full decision log (KTD1–KTD8)
