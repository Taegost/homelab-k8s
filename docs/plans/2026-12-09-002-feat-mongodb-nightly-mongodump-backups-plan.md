---
title: "feat: Nightly mongodump backups for PSMDB app databases (LibreChat)"
type: feat
date: 2026-12-09
issue: 99
status: completed
---

# feat: Nightly mongodump backups for PSMDB app databases (LibreChat)

## Summary

Nightly logical dump of the LibreChat MongoDB database to the Unraid Backups share — the repo's third backup fleet, following the Postgres single-layer CronJob pattern's shape, with the version-pin pre-commit check generalized to guard both database engines, a sixth repo test harness, and a full backup runbook. Satisfies the issue #99 acceptance criteria — the authoritative list lives in the issue, never in this plan (U7.D3).

---

## Problem Frame

Every application database on a shared engine gets a scheduled logical dump to the Unraid `Backups` share — Postgres (#82) and MariaDB (#83) already have theirs. MongoDB has none: the PSMDB cluster manifest carries a stale "Backups: deferred" comment claiming PITR/S3 is the only backup path, but the epic decision (#89) is that this cluster never talks to B2/S3, so operator PBM backup CRDs are out. The LibreChat database (the cluster's only app DB) has zero backup coverage today.

All load-bearing facts below were verified live against the cluster and the pinned image on 2026-12-09: `mongodump`/`mongorestore` ship in `percona/percona-server-mongodb:8.0.19-7` at `/usr/bin` (tools versioned with the server); the `mongodb-rs0` headless service fronts a healthy 3-member replica set; a real dump of `LibreChat` with `readPreference=secondaryPreferred` produced a 13,911-byte archive and a `mongorestore --dryRun` passed.

---

## Requirements

**Backup capability**

- R1. Nightly dump at 04:30 ET (`30 4 * * *`, `timeZone: America/New_York`) of db `LibreChat`, artifacts landing at `Backups/mongodb/librechat-db-backups/LibreChat/` on Unraid via an `smb-backups` PVC (next free 15-minute slot past the 04:15 PG window, outside the 02:00–02:59 dead hour).
- R2. One shared env-driven script ConfigMap (`mongodb-backup-script`, ns `mongodb`) — per-CronJob env vars are the only knobs; the script is never forked per app.
- R3. Atomic publish: hidden unique temp file → `gzip -t` integrity check → `MIN_DUMP_BYTES` floor → single same-directory rename; every failure path before publish deletes the temp and exits non-zero.
- R4. Retention and hygiene: `MAX_BACKUPS=14` prune; prune failure keeps tonight's dump but fails red; startup orphan sweep of stale hidden temps with grace 2× the job deadline.
- R5. Reads prefer a replica-set secondary (`readPreference=secondaryPreferred` via the `mongodb-rs0` headless service); the dump job's image tag exactly matches the cluster image pin (`percona/percona-server-mongodb:8.0.19-7`), and any cluster image bump bumps the job tag in the same PR.

**Failure visibility and safety**

- R6. Bad credentials produce a fast, visible red failure with no partial archive published (issue acceptance).
- R7. The database password never appears in retained job logs — mongodump stderr is redacted before emission (mongodump echoes the full URI including password on connect failure).
- R8. Job security posture: non-root UID 1001 / GID 0 (verified in-image), capabilities drop ALL, `seccompProfile: RuntimeDefault`, `automountServiceAccountToken: false`, `backoffLimit: 0`, `activeDeadlineSeconds: 3600` on `jobTemplate.spec`, `concurrencyPolicy: Forbid`, history limits 3/3.

**Repo guard rails**

- R9. A sixth repo test harness (`tests/test-mongodb-backup.sh`) covering the script's guard matrices, publish/prune/sweep behavior, redaction, and mongodump argv contract, wired into pre-commit item 15 with the new ConfigMap as a trigger (user decision 2026-12-09: include the harness now, not later).
- R10. The version-pin check is generalized to per-engine pairing — CronJobs running percona images pair against the PSMDB cluster's `image:` pin, CNPG-image CronJobs against `cluster-postgres.yaml`'s `imageName:`, exact-tag equality enforced for both (user decision 2026-12-09: option 1, generalize rather than dodge the filename glob).

**Documentation and restore**

- R11. New `docs/mongodb-backups.md` mirroring `docs/postgres-backups.md` (schedule table with the 04:30 slot, retention, guarded manual-trigger sequence, restore procedure, new-app steps), cross-linked from `docs/mongodb-runbooks.md`; all stale "backups deferred" surfaces replaced.
- R12. One documented test restore into a scratch MongoDB with a doc-count sanity check (issue acceptance), and compounding-standards updates: CLAUDE.md, README, the pre-commit suite doc, and a new solution-doc pattern entry.

---

## Key Technical Decisions

### KTD1. Third backup fleet, second instance of the single-layer CronJob pattern — Postgres shape, not MariaDB

The repo owns the dump directly (no PBM/S3 by the #89 epic decision), so the Postgres single-layer shape applies: one shared script ConfigMap + per-app CronJobs. MariaDB's two-layer design (operator Backup CRs + repo verify CronJobs) exists only because that operator owns the dump itself; nothing carries over except doc conventions.

#### KTD1.D1. Instance count corrected — third fleet, second pattern instance
**Decision:** Summary and KTD1 title say "third backup fleet, second instance of the single-layer CronJob pattern" instead of "third instance of the pattern".
**Why:** KTD1's body excludes MariaDB from the pattern (the operator owns that dump; nothing carries over), so only Postgres and MongoDB are pattern instances — the old count contradicted the document's own detail.
**Source:** review agent Coherence, 2026-12-09 headless doc-review (applied at user request without ratification; user review pending)

### KTD2. Engine-namespace placement, app-dir manifests

CronJob `librechat-db-backup` and PVC `librechat-db-backups` deploy to ns `mongodb`, where the credentials Secret already lives — credentials are never duplicated out of the engine namespace (the placement decision recorded in issue #99, mirroring the implemented pg_dump fleet). Manifest files live in `apps/librechat/` so all of the app's manifests stay in one place; the script ConfigMap lives in `apps/percona-mongodb/` beside its engine sibling. Both existing ArgoCD Applications already cover these paths with `directory.recurse: true` (verified: `apps/manifests/librechat.yaml`, `apps/manifests/percona-mongodb.yaml`). No sync-wave annotations — everything syncs at wave 0, matching the `configmap-db-backup-script.yaml` precedent. No name collision with the PG sibling `librechat-rag-db-backup` (different namespace, different PVC folder).

### KTD3. Version-pin check becomes engine-aware and is renamed `db-version-pin-check.sh`

User decision (option 1, 2026-12-09). The existing check sweeps every `cronjob-*-db-backup.yaml` in `apps/` and pairs each against the CNPG cluster pin — the issue's planned filename would fail every commit forever. Rather than dodge the glob with a different filename, the check learns two reference pairs: percona-image CronJobs against `apps/percona-mongodb/perconaservermongodb-mongodb.yaml` `image:`, CNPG/postgres-image CronJobs against `apps/postgres/cluster-postgres.yaml` `imageName:`. Exact-tag equality and digest-pin rejection carry over unchanged. The script and its harness are renamed (`postgres-version-pin-check.sh` → `db-version-pin-check.sh`, `tests/test-postgres-version-pin-check.sh` → `tests/test-db-version-pin-check.sh`) because the old name becomes actively misleading; the rename follows repo rename discipline (grep every occurrence, change all in one commit). Enforcement is two-sided: the check classifies per engine, and the pre-commit item-14 trigger regex gains `|^apps/percona-mongodb/perconaservermongodb-mongodb\.yaml$` so a commit bumping only the PSMDB cluster image (no backup CronJob touched) still runs the check. The mongo image-lockstep rule (cluster image bump ⇒ backup job tag bump in the same PR) is now enforced, not prose.

#### KTD3.D1. Harness keeps the db token in its name
**Decision:** The harness renames to `tests/test-db-version-pin-check.sh`, mirroring `db-version-pin-check.sh`.
**Why:** The corpus pairs every harness with its check script by shared name (`cronjob-schedule-check.sh` ↔ `tests/test-cronjob-schedule-check.sh`); dropping the `db` token from the harness only would drift that lookup convention.
**Source:** review agent Documentation, 2026-12-09 headless doc-review (applied at user request without ratification; user review pending)

#### KTD3.D2. Item-14 trigger learns the PSMDB cluster manifest
**Decision:** The pre-commit item-14 trigger regex gains the PSMDB cluster manifest path so mongo-only cluster-image bumps fire the version-pin check.
**Why:** The trigger matched only `cluster-postgres.yaml` and `cronjob-.*-db-backup.yaml`; a PSMDB-only image bump would ship ungated — the exact half-applied lockstep violation this KTD claims to enforce.
**Source:** review agent Feasibility, 2026-12-09 headless doc-review (applied at user request without ratification; user review pending)

### KTD4. Timezone strategy — two separate layers

The CronJob's `timeZone: America/New_York` field governs when the schedule fires (evaluated by kube-controller-manager on nodes that have tzdata). The container's `TZ` env governs filename timestamping — and the percona image ships **no tzdata** (verified live): `TZ=America/New_York` inside the container silently renders UTC wall-clock with a garbage zone name, stamping 04:30 ET runs as 09:30. The CronJob therefore sets `TZ=EST5EDT,M3.2.0/2,M11.1.0/2` (POSIX TZ string, parsed by glibc without tzdata — verified rendering correct ET times in-image), with a self-contained comment in the manifest explaining the string — nobody reading the CronJob should need this plan to decode it (KTD4.D2). Retention's lexical-order arithmetic is unaffected either way (fixed-width stamps).

#### KTD4.D1. External research validates the POSIX TZ string choice
**Decision:** Keep `TZ=EST5EDT,M3.2.0/2,M11.1.0/2` — option 1 of the four ranked 2026-12-10; the Sources section now records the external citations behind the ranking.
**Why:** User challenged whether common solutions were researched before the options were ranked (they had not been — sibling implementations plus live in-image verification only). Follow-up research: the glibc manual documents the POSIX TZ string as the file-free TZ format (zone *names* are lookup keys into the tzdata database, which the percona image lacks), and the common container-TZ fixes each fail this design's constraints (tzdata-in-image requires image builds; `/etc/localtime` host mount conflicts with R8 hardening). The ranking stands, now sourced.
**Source:** user challenge during 2026-12-10 plan review; citations in Sources & Research

#### KTD4.D2. KTD4 ratified; TZ string carries a self-contained manifest comment
**Decision:** User ratified KTD4 as-is (2026-12-10, "Keep KTD4"). The CronJob's `TZ` env var ships with a self-contained comment: the image ships no tzdata so `TZ=America/New_York` silently renders UTC (04:30 runs stamp 09:30), the POSIX string is glibc's documented file-free format, and the rule parts decoded (`M3.2.0/2` = second Sunday of March 02:00, `M11.1.0/2` = first Sunday of November).
**Why:** User directive — the manifest reader must not have to go looking up why the string looks like that. The plan is a dated record; the manifest is the living surface future operators actually read. This also resolves the "user review pending" provenance on KTD4's review entries.
**Source:** user, 2026-12-10 plan review

### KTD5. Credential handling — URI construction, charset guard, stderr redaction

The Secret `librechat-db-credentials` (ns `mongodb`, verified single key `password`) feeds `DB_PASSWORD` via `secretKeyRef`; the username is not secret and arrives as plain `DB_USER` env. mongodump has no `PGPASSWORD`-style env var, so the script constructs a URI. Two verified failure modes shape the contract: (a) the password must be **alphanumeric-only** (reject `*[!A-Za-z0-9]*`) and **non-empty** — empty `DB_USER`/`DB_PASSWORD` values fail fast with a clear message (mirroring the PG sibling's missing-or-empty guard) instead of surfacing as a cryptic 2am auth failure. The allowlist exists for URI-construction safety — it closes every URI-parsing break (`@ : / ? # [ ] % & =`, whitespace, percent-escapes; `%` fails loudly as "invalid URL escape", `@`/`:` mis-split into a misleading auth failure) — and the rejection message points at the runbook's alphanumeric-only rotation rule. Redaction correctness no longer depends on the charset (see (b) and KTD5.D2): the allowlist is belt, not load-bearing. (b) mongodump echoes the full URI including password into stderr on every connect failure, so the script captures stderr to a **container-local temp under `/tmp`** (never under `$BACKUP_DIR` — U1.D3), redacts it with a **constant structural pattern** — `sed -E 's#(://)([^:@/]+):([^@/]*)@#\1\2:***@#g'`, which masks the password segment of any `scheme://user:pass@host` URI while keeping username and host legible — re-emits, deletes the temp, and preserves the exit code (no pipe-masking). The pattern interpolates nothing, so no password content (empty, metacharacter, or `@`-containing) can crash or silently no-op the redaction; for the guarded alphanumeric class it is exact, and for guard-violating values it still fires best-effort (a password containing `@` truncates the mask at the first `@`). The `ps`-visibility warning mongodump prints about URI passwords is the same exposure class as the PG fleet's accepted `PGPASSWORD` model — documented as accepted, not chased.

#### ~~KTD5.D1. Password guard tightened from URI-denylist to alphanumeric allowlist~~
**Status:** Superseded by KTD5.D2 (2026-12-10) — the allowlist itself stands, but its redaction rationale is obsolete: redaction no longer uses literal password substitution.
**Decision:** The password charset guard rejects any non-alphanumeric character (`*[!A-Za-z0-9]*`) instead of only URI-reserved characters.
**Why:** The runbook rotation rule the guard already cites is alphanumeric-only; a denylist would admit sed metacharacters (`* ^ $ \`) whose redaction silently no-ops — breaking R7 (password never in retained logs) with no error to notice. The allowlist makes plain sed substitution byte-exact for every accepted password and closes the URI-parsing classes in the same stroke.
**Source:** review agent Security-lens, 2026-12-09 headless doc-review (applied at user request without ratification; user review pending)

#### KTD5.D2. Redaction redesigned: constant structural URI pattern replaces literal password substitution
**Decision:** The stderr redaction step uses a constant sed expression — `sed -E 's#(://)([^:@/]+):([^@/]*)@#\1\2:***@#g'` — masking the password segment of the URI userinfo (username and host stay legible) instead of substituting the literal password bytes. The alphanumeric allowlist survives for URI-construction safety only; empty `DB_USER`/`DB_PASSWORD` values are rejected up front as fail-fast validation. Supersedes KTD5.D1's byte-exact-literal rationale.
**Why:** The literal approach coupled redaction correctness to password content: an empty password aborted sed under `set -eu` ("no previous regular expression") on exactly the auth-failure path, and any escaping drift silently no-ops the substitution. The structural pattern interpolates nothing — no content class can crash or bypass it; it is exact for the guarded alphanumeric fleet and best-effort (the mask truncates at the first `@`) for violations. User designed and chose this during the 2026-12-10 walk-through.
**Source:** user, 2026-12-10 doc-review walk-through (user-designed fix; supersedes review agent Security-lens's KTD5.D1 resolution)

### KTD6. Publish pipeline and floor calibration

Pipeline: hidden `mktemp` `.${DB_NAME}.XXXXXXXXXX` in the dump directory → `gzip -t` integrity check (the `.archive.gz` stream has no internal format self-verification the way pg custom format has — verified `gzip` present in-image) → `MIN_DUMP_BYTES` floor → `chmod 0644` → single same-directory rename to `${DB_NAME}-%Y%m%d-%H%M%S.archive.gz`. Two calibrated deviations from the PG defaults, both with measured justification: the floor defaults to **4096** not 8192 (live dump measured 13,911 B — the inherited floor leaves ~5.7 KB headroom, and routine chat cleanup could push the archive under it, redding the job permanently with no documented why); and stamps use **seconds** precision, not the minutes the issue sketched (two runs finishing in the same minute would atomically overwrite — one recovery point silently vanishes; seconds precision is free and preserves the sibling's "both complete dumps survive" invariant verbatim).

### KTD7. Per-collection dump consistency accepted; `--oplog` path documented, not implemented

mongodump has no equivalent of pg_dump's single-snapshot guarantee — each collection dumps at a different instant. `--oplog` would fix it but requires a backup role the `librechat` user (readWrite on `LibreChat` only) lacks; granting it means new PSMDB `spec.users` entries, ideally a dedicated `librechat-backup` user so the app credential gains no backup privileges. For homelab chat data, per-collection inconsistency is accepted and stated explicitly in the runbook (restore counts may differ slightly across collections written mid-dump); the oplog/dedicated-user upgrade path is documented for the day it matters. The docs must not silently inherit the PG doc's consistency claims.

### KTD8. Restore procedure — clusterAdmin, scratch namespace, `--drop` semantics

The app user cannot create or write a scratch database, so restore drills run as clusterAdmin (existing access pattern in `docs/mongodb-runbooks.md`: `mongodb-users` secret key `MONGODB_CLUSTER_ADMIN_PASSWORD`, authSource admin) with `--nsFrom='LibreChat.*' --nsTo='LibreChat_restore.*'`. Semantics spelled out in docs: real DR restores need `--drop` (without it, duplicate-`_id` documents fail per-document and mongorestore returns a partial merge that can look green); a drill into an empty scratch namespace needs no `--drop`; `--dryRun` only parses metadata and is not an integrity proof. Archives are copied to `/tmp` before restore so the nightly prune can't race an SMB-open file (the PG restore doc already does this — carried over).

---

## Scope Boundaries

- PSMDB operator PBM/PITR backups — excluded by the #89 epic decision (cluster never talks to S3/B2).
- `--oplog` consistent snapshots and a dedicated `librechat-backup` user — documented upgrade path only (KTD7).
- Additional app databases — one DB in scope (`LibreChat`); the script's env knobs are the extension point for future apps.
- Alerting on red backup jobs — Issue 90/91 territory.
- NetworkPolicy for ns `mongodb` — none exists today (verified); the runbook documents the contingency (job would need DNS + 27017 egress) without adding one.
- Extending the version-pin check to the MariaDB engine — real latent gap (the three verify CronJobs pin `mariadb:12.2.2` by prose only — the same-PR lockstep rule lives in a manifest comment, nothing enforces it), deferred as follow-up. Severity is lower than the PG class, re-verified 2026-12-10: the verify script uses only `sh`/`gzip`/`stat`, so image drift degrades consistency and per-tag audit comments, not verification itself — the gap becomes outage-class only if the script ever grows mariadb-client usage.

### Deferred to Follow-Up Work

- MariaDB pin-lockstep coverage in `db-version-pin-check.sh` (pair `mariadb:` images against the MariaDB cluster CR).
- Alerting on backup job failures (Issues 90/91).
- Optional KB entry `docs/solutions/base-images-percona-mongodb.md` for the image-audit skill (today's audit falls through to root-generic guidance; explicit UID suppresses the WARN anyway).

---

## Risks & Dependencies

- **Image coupling dependency:** the job tag is locked to `apps/percona-mongodb/perconaservermongodb-mongodb.yaml` `image: percona/percona-server-mongodb:8.0.19-7` — enforced by the generalized check (R10), so the dependency is guarded at commit time.
- **Secondary stepdown mid-dump** (e.g. operator rolling restart): cursor dies, job goes red, next-night retry; RPO stretches toward 48h. Documented in the runbook with guidance to avoid scheduling cluster upgrades inside the backup window.
- **SMB write hang** (established pattern): `activeDeadlineSeconds` kill strands only the hidden temp; the next run's sweep reclaims it. Worded by mechanism in docs.
- **Floor miscalibration:** measured 13,911 B vs 4096 floor leaves ~3.4× headroom; if LibreChat usage shrinks the DB the job reddens by design — the runbook's schedule table documents the calibration basis so a red job is diagnosable.
- **Confusable red jobs:** the PG fleet already carries the deliberately-red `librechat-rag` canary; every doc table names both LibreChat-adjacent jobs distinctly (namespace + engine column) so a red mongo job is never mistaken for the known-red PG canary.

---

## High-Level Technical Design

The script's per-run pipeline (the load-bearing flow every other decision hangs off):

```mermaid
flowchart TB
  A[Pod fires 04:30 ET] --> B[Env guards: DB_NAME, DB_USER,<br/>numeric knobs incl. leading-zero class,<br/>password alphanumeric-only]
  B --> C[Orphan sweep: hidden temps older than 7200s<br/>best-effort, before credential use]
  C --> D["mktemp .LibreChat.XXXXXXXXXX<br/>in /backups/LibreChat/"]
  D --> E["mongodump --uri mongodb://…@mongodb-rs0…/LibreChat<br/>?authSource=LibreChat&readPreference=secondaryPreferred<br/>--gzip --archive=$TMP"]
  E --> F{rc == 0?}
  F -->|no| G[Redact password from captured stderr,<br/>emit, delete temp, exit red]
  F -->|yes| H[gzip -t integrity check on temp]
  H --> I{size >= MIN_DUMP_BYTES?}
  I -->|no| J[Delete temp, exit red]
  I -->|yes| K[chmod 0644, single rename to<br/>LibreChat-YYYYMMDD-HHMMSS.archive.gz]
  K --> L[Prune beyond MAX_BACKUPS=14:<br/>listing failure keeps dump, exits red]
```

---

## Implementation Units

### U1. Shared mongodump script ConfigMap

- **Goal:** The engine's single backup script, env-driven, with the full publish/prune/sweep contract.
- **Requirements:** R2, R3, R4, R6, R7 (failure visibility and publish contract)
- **Dependencies:** none
- **Files:** `apps/percona-mongodb/configmap-mongodb-backup-script.yaml` (new); behavior under test in `tests/test-mongodb-backup.sh` (U4)
- **Approach:** Mirror `apps/postgres/configmap-db-backup-script.yaml` structure — POSIX `#!/bin/sh`, `set -eu`, invoked as `sh /scripts/mongodb-backup.sh` (ConfigMap volumes mount non-executable). Env knobs: `DB_NAME` (required), `DB_USER` (required), `DB_PASSWORD` (from secretKeyRef), `MONGO_HOST` (default `mongodb-rs0.mongodb.svc.cluster.local:27017`), `MIN_DUMP_BYTES=4096`, `MAX_BACKUPS=14`, `ORPHAN_GRACE_SECONDS=7200`, `BACKUP_DIR=/backups`. Dump directory is `$BACKUP_DIR/$DB_NAME` (`mkdir -p`), so artifacts land at `/backups/LibreChat/LibreChat-*.archive.gz` and every glob (temps, retention, sweep) is scoped inside it. Guards in order: non-empty `DB_NAME`/`DB_USER`, each with an identifier charset guard (reject `*[!A-Za-z0-9_-]*` — both feed the dump-path globs and the URI userinfo); the `''|*[!0-9]*|0*` numeric class on all three numeric knobs (leading-zero octal rejection — documented bug class); password guards in order — empty-value rejection first (fail-fast with a clear message, mirroring the PG sibling; a cryptic 2am auth failure is the alternative), then the alphanumeric allowlist (reject `*[!A-Za-z0-9]*`, per KTD5 — URI-construction safety; redaction no longer depends on it, KTD5.D2) pointing at the runbook rotation rule. Orphan sweep precedes credential checks. `mongodump` runs with stderr captured to a **container-local temp (`mktemp` under `/tmp`), never under `$BACKUP_DIR`** — a SIGKILL mid-dump (the SMB-hang pattern) skips redaction, and a capture file on the share would strand the unredacted URI there; the orphan sweep only covers dump-shaped temps, while /tmp dies with the container (U1.D3). On any exit path the captured stderr is redacted with the constant structural pattern (KTD5.D2), re-emitted, the temp deleted, then rc is acted on. URI is `mongodb://$DB_USER:$DB_PASSWORD@$MONGO_HOST/$DB_NAME?authSource=$DB_NAME&readPreference=secondaryPreferred` — the `/$DB_NAME` path segment is the dump target; `authSource` alone selects only the authentication database, and without the segment mongodump attempts every database the user can read. Post-dump: `gzip -t`, floor, `chmod 0644`, rename with `%Y%m%d-%H%M%S` stamps, prune via `ls -1 | sort -r | tail -n +$((MAX_BACKUPS+1))` with listing failure → exit 1 (dump kept). Success summary line names db, file, size, retained count. Comments document: the POSIX-TZ dependency for stamps (KTD4), the password-echo redaction reason, the accepted `ps`-visibility trade-off.
- **Patterns to follow:** `apps/postgres/configmap-db-backup-script.yaml` (structure, guard idiom, sweep, prune-failure semantics); `docs/solutions/logic-errors/posix-shell-arithmetic-leading-zero-guard.md`; `docs/solutions/best-practices/exit-trap-sigkill-age-grace-startup-sweep.md`
- **Test scenarios:** enumerated in U4 (the harness is this unit's test surface).
- **Verification:** U4 harness green against the staged ConfigMap; first live run in U7.

#### U1.D1. URI pins the /$DB_NAME dump-target segment
**Decision:** The mongodump URI is `mongodb://$DB_USER:$DB_PASSWORD@$MONGO_HOST/$DB_NAME?authSource=$DB_NAME&readPreference=secondaryPreferred`, with the `/$DB_NAME` path segment asserted in U4's argv contract.
**Why:** `authSource` selects the authentication database, not the dump target — without the segment mongodump attempts every database the user can read, reddening the first live run under single-db grants (or silently dumping unintended databases if grants ever broaden). The U4 stub replaces mongodump, so only a pinned contract catches it.
**Source:** review agent Coherence, 2026-12-09 headless doc-review (applied at user request without ratification; user review pending)

#### U1.D2. Charset guards on DB_NAME and DB_USER
**Decision:** `DB_NAME` and `DB_USER` gain identifier charset guards (reject `*[!A-Za-z0-9_-]*`), mirrored in U4's guard matrix.
**Why:** Both knobs feed `mkdir -p $BACKUP_DIR/$DB_NAME`, every retention/sweep glob, and the URI userinfo. Today's repo-trusted env pins are safe, but the script is the designed extension point for future apps — an unvalidated value would produce confusing dump-path scoping or the same misleading auth-failure mis-split the password guard exists to prevent.
**Source:** review agent Security-lens, 2026-12-09 headless doc-review (applied at user request without ratification; user review pending)

#### U1.D3. Stderr capture pinned to container-local /tmp
**Decision:** The stderr capture temp comes from `mktemp` under `/tmp`, is deleted on every exit path, and is never created under `$BACKUP_DIR`; U4's harness asserts no stderr capture temp ever appears under the dump directory. The sed step is the constant structural pattern from KTD5.D2 (glossed pointer — that entry governs the redaction redesign).
**Why:** The plan left the capture location unspecified; the natural mirror-the-sibling choice is `mktemp` in the dump directory, and a SIGKILL there strands the unredacted URI-with-password on the shared NAS indefinitely — the orphan sweep only matches dump-shaped temps. Container-local /tmp dies with the container, making "never retained" structural rather than accidental.
**Source:** user, 2026-12-10 doc-review walk-through (approved review agent Security-lens's proposal after clarifying the threat model)

### U2. Backup CronJob + PVC

- **Goal:** The scheduled consumer of the script: nightly 04:30 ET dump into the SMB-backed PVC.
- **Requirements:** R1, R5, R8 (schedule, secondary reads, security posture)
- **Dependencies:** U1 (the script ConfigMap it mounts)
- **Files:** `apps/librechat/cronjob-librechat-db-backup.yaml` (new), `apps/librechat/persistentvolumeclaim-librechat-db-backups.yaml` (new)
- **Approach:** Mirror `apps/librechat/cronjob-librechat-rag-db-backup.yaml` field-for-field with the mongo dialect: ns `mongodb`; `schedule: "30 4 * * *"`, `timeZone: "America/New_York"`; history 3/3; `concurrencyPolicy: Forbid`; `backoffLimit: 0`; `activeDeadlineSeconds: 3600` on `jobTemplate.spec` (CronJobSpec has no such field — misplaced is silently pruned); `automountServiceAccountToken: false`; pod `seccompProfile: RuntimeDefault` + `runAsNonRoot: true`; container `runAsUser: 1001`, `runAsGroup: 0` (verified in-image: `uid=1001(mongodb) gid=0`), `allowPrivilegeEscalation: false`, `capabilities: drop: [ALL]`; `restartPolicy: Never`; image `percona/percona-server-mongodb:8.0.19-7` with the lockstep comment; `command: ["sh", "/scripts/mongodb-backup.sh"]`; env `DB_NAME=LibreChat`, `DB_USER=librechat`, `TZ=EST5EDT,M3.2.0/2,M11.1.0/2` (with the self-contained comment above the env var, per KTD4.D2: image ships no tzdata → `TZ=America/New_York` silently renders UTC, stamping 04:30 runs as 09:30; this POSIX string is glibc's documented file-free format — `M3.2.0/2` second Sunday of March 02:00, `M11.1.0/2` first Sunday of November), and `DB_PASSWORD` via `secretKeyRef` → `librechat-db-credentials` key `password`; ConfigMap volume at `/scripts` readOnly + PVC volume at `/backups`; resources mirroring the PG sibling (10m/64Mi requests, 500m/256Mi limits). PVC: `ReadWriteMany`, `storageClassName: smb-backups`, 10Gi nominal — the PVC name is the permanent Unraid folder name (`Backups/mongodb/librechat-db-backups/`); no fsGroup (SMB share is `noperm`/0777 — fsGroup is a Longhorn-only concern). No sync-wave annotations (wave 0 default, KTD2).
- **Patterns to follow:** `apps/librechat/cronjob-librechat-rag-db-backup.yaml`, `apps/librechat/persistentvolumeclaim-librechat-rag-db-backups.yaml`
- **Test expectation:** none — declarative manifests; schedule legality is enforced automatically by the content-selected `cronjob-schedule-check.sh` fleet re-validation, and runtime behavior is proven by U7.
- **Verification:** pre-commit fleet checks pass on the staged manifests; U7 live proofs.

### U3. Generalize the version-pin check to per-engine pairing

- **Goal:** The pin check guards both engines; the issue's filename survives; the lockstep invariant is enforced for MongoDB.
- **Requirements:** R10, supports R5
- **Dependencies:** U2 (the mongo CronJob the check must classify — the check can be built first, but its fleet scan only sees the new file once U2 exists)
- **Files:** `.claude/skills/homelab-validate/scripts/postgres-version-pin-check.sh` → rename to `db-version-pin-check.sh`; `tests/test-postgres-version-pin-check.sh` → rename to `tests/test-db-version-pin-check.sh`; reference updates in `.githooks/pre-commit` (STAGED filter regex; item-14 comment/SKIP label naming both cluster references; snapshot copy list; **item-14 trigger regex gains `|^apps/percona-mongodb/perconaservermongodb-mongodb\.yaml$`** so a mongo-only cluster-image bump runs the check — KTD3.D2), `.claude/skills/homelab-validate/SKILL.md` (6 rename references + stale harness-count phrasings), `docs/cluster-upgrades.md` (script name in prose), `CLAUDE.md` (pre-commit table row), `docs/solutions/tooling-decisions/pre-commit-validation-suite.md`, and `CONCEPTS.md` (Version-Pin Lockstep entry references the check generically — no literal script path to update, verify only)
- **Approach:** Keep the existing skeleton (fleet scan via `find apps -name 'cronjob-*-db-backup.yaml'`, staged and `git ls-files` globs, pairwise mode without a cluster manifest). Classify each matched CronJob by its container image: `percona/percona-server-mongodb*` pairs against the PSMDB cluster reference (`apps/percona-mongodb/perconaservermongodb-mongodb.yaml` `image:`); anything CNPG/postgres pairs against `apps/postgres/cluster-postgres.yaml` `imageName:`. Exact-tag equality and digest-pin rejection unchanged. Unrecognized image prefixes fail with a "unknown engine" error rather than silently skipping — the check must never be extendable by accident. Rename per repo discipline: `grep -rn postgres-version-pin` must return zero hits across living docs and tooling after the change, single commit — dated records under `docs/plans/` and `docs/pull_requests/` are immutable history and explicitly out of scope (e.g. `grep -rn postgres-version-pin . --exclude-dir=.git | grep -v -e 'docs/plans/' -e 'docs/pull_requests/'` returns nothing).
- **Patterns to follow:** existing pairwise mode and error style in the current script; `tests/test-postgres-version-pin-check.sh` fixture style (temp repo trees with fake cluster + CronJob manifests)
- **Test scenarios:** per-engine exact-match passes (percona CronJob + PSMDB ref; CNPG CronJob + CNPG ref — the existing case); percona CronJob vs wrong percona tag → FAIL with the per-engine reference named; mixed-fleet repo (one PG + one mongo CronJob, each correctly paired) → PASS; unknown image prefix → FAIL "unknown engine"; digest-pinned image → FAIL (rejection carries over); mongo CronJob present but PSMDB cluster manifest absent → pairwise-mode behavior consistent with the existing missing-reference path; rename hygiene → no dangling `postgres-version-pin` references repo-wide.
- **Verification:** harness green; `/homelab-validate` passes with the new CronJob staged; a deliberate wrong-tag fixture fails; stage only `apps/percona-mongodb/perconaservermongodb-mongodb.yaml` and run the hook — the version-pin check must fire with the PSMDB pairing (proves the KTD3.D2 trigger regex actually selects the manifest; unstage after — U3.D3).

#### U3.D1. Rename sweep scope — living docs only, dated records immutable
**Decision:** SKILL.md and `docs/cluster-upgrades.md` join U3's Files list, and the zero-hits grep gate excludes `docs/plans/` and `docs/pull_requests/`.
**Why:** SKILL.md carries 6 `postgres-version-pin` references and cluster-upgrades.md 1 (verified) — dead operator paths after the rename. The original "zero hits across the repo" criterion is unmeetable: dated records under `docs/plans/` and `docs/pull_requests/` legitimately keep the historical name and must not be rewritten.
**Source:** review agent Documentation, 2026-12-09 headless doc-review (applied at user request without ratification; user review pending)

#### U3.D2. CONCEPTS.md note corrected — no literal script name to update
**Decision:** The U3 Files note for CONCEPTS.md reads "references the check generically — no literal script path to update, verify only."
**Why:** The Version-Pin Lockstep entry says "the version-pin pre-commit check" with zero literal `postgres-version-pin` strings; the original note ("entry names the script") would send the implementer hunting for an edit target that isn't there.
**Source:** review agent Coherence, 2026-12-09 headless doc-review (applied at user request without ratification; user review pending)

#### U3.D3. Trigger-regex path exercised at implement time
**Decision:** U3's Verification gains a stage-only-PSMDB-manifest step: stage `apps/percona-mongodb/perconaservermongodb-mongodb.yaml` alone, run the pre-commit hook, and confirm the version-pin check fires with the PSMDB pairing.
**Why:** No other planned step stages only that manifest, so the new trigger branch (KTD3.D2) would ship live without ever executing — the offline harness tests the script, not the hook-to-regex-to-invocation wiring.
**Source:** user, 2026-12-10 doc-review walk-through (approved review agent Test-documentation's proposal)

### U4. Repo test harness for the mongodump script

- **Goal:** Sixth behavior harness encoding the script's full contract, wired to run from the staged index.
- **Requirements:** R9 (harness coverage)
- **Dependencies:** U1 (the script under test)
- **Files:** `tests/test-mongodb-backup.sh` (new)
- **Approach:** Mirror `tests/test-db-backup.sh`: POSIX sh, `die`/`begin_case`/`end_case`/`a_rc`/`a_eq`/`a_grep` helpers, `mktemp -d` + cleanup trap, `TZ=UTC` pinned, script extracted from the staged git index (`git show :apps/percona-mongodb/configmap-mongodb-backup-script.yaml`, working-tree fallback, awk strips the block-scalar indent, sanity-check shebang + `grep mongodump`). Stub `mongodump` on PATH with env knobs `MONGODUMP_BYTES`/`MONGODUMP_RC`/`MONGODUMP_ERRLINE`; the stub parses `--archive=` (the argv form U1 pins), records full argv to a capture file, and writes a gzip-valid payload of the requested size (e.g. `head -c N /dev/zero | gzip`) so `gzip -t` passes on the happy path. `rm`/`ls` stubs reuse the PG harness's refusal patterns for prune-failure and listing-failure cases. Fixtures seed `$BACKUP_DIR/$DB_NAME/` with `<DB>-202501XX-000000.archive.gz` files; `touch -t 202001010000` for deterministic ages, never sleeps.
- **Test scenarios:**
  - Guard matrices: empty `DB_NAME`; empty `DB_USER`; **empty `DB_PASSWORD`** → red with the fail-fast message (KTD5.D2); `DB_NAME`/`DB_USER` containing path or glob characters (`/ . * [`) → red; password containing each of `@ : / % * \` and whitespace → red with the rotation-rule message (alphanumeric-only guard, KTD5); `MAX_BACKUPS`/`MIN_DUMP_BYTES`/`ORPHAN_GRACE_SECONDS` over `'' 0 00 010 09 5 10 abc ' 5' +5` → only plain positive integers accepted.
  - Dump failure: stub rc=1 with `MONGODUMP_ERRLINE` embedding the password → job red, **captured output shows `scheme://user:***@host` and contains no password bytes** (structural redaction, KTD5.D2), **no stderr capture temp exists under `$BACKUP_DIR`** (capture-pin case, U1.D3), no `.archive.gz` published, no hidden temp left.
  - Redaction robustness: `MONGODUMP_ERRLINE` shaped as `scheme://user:pa@ss@host/db` (guard-violating userinfo) → no sed crash, first userinfo segment masked (best-effort fires); empty-password env with rc=1 → redaction still fires, exit red.
  - Argv contract: capture file asserts `--gzip`, `--archive=<temp path>`, and a URI containing the `/LibreChat` dump-target segment, `authSource=LibreChat`, and `readPreference=secondaryPreferred` — a regression dropping `--gzip` (restore-side "invalid archive" failures) or the db segment (all-databases dump attempt) is caught in-harness.
  - Integrity: stub writes raw non-gzip bytes → `gzip -t` fails → temp deleted, red, nothing published.
  - Undersized: stub writes valid gzip below the floor → temp deleted, red.
  - Happy path: archive published at `$BACKUP_DIR/$DB_NAME/LibreChat-20??????-??????.archive.gz` (stamp-shape assert), summary line, mode 0644.
  - Retention: seed 20 → exactly 14 retained, newest kept.
  - Prune failure: `ls` stub fails → dump kept, job red.
  - Orphan sweep: aged hidden temp (old mtime) culled; fresh hidden temp kept; cross-DB hidden files untouched; sub-grace kept.
  - Grace guard: non-numeric grace rejected before the sweep.
  - Temp uniqueness: two same-shell `mktemp` derivations never collide (PID-1 safety).
- **Patterns to follow:** `tests/test-db-backup.sh` (structure, stub style, case numbering), `tests/test-mariadb-backup-verify.sh` (`a_no_grep` helper if needed for the redaction case)
- **Verification:** all cases green via the hook's index-snapshot flow; staging a deliberately broken script ConfigMap alongside the harness fails the suite.

### U5. Pre-commit hook wiring and standards-doc trigger updates

- **Goal:** The new ConfigMap and harness actually run in the suite; every count/enumeration that says "five harnesses / three ConfigMaps" is bumped.
- **Requirements:** R9 (wiring)
- **Dependencies:** U3 (renamed check script paths), U4 (the new harness)
- **Files:** `.githooks/pre-commit`; `CLAUDE.md`; `.claude/skills/homelab-validate/SKILL.md` (final harness-count phrasings — U3's five-count is the pre-U4 state, U5 lands the six-count end state, U5.D2); `docs/solutions/tooling-decisions/pre-commit-validation-suite.md`
- **Approach:** Five hook edits, exactly: (1) item-15 trigger regex gains `|^apps/percona-mongodb/configmap-mongodb-backup-script\.yaml$`; (2) snapshot `mkdir -p` gains `"$SNAP/apps/percona-mongodb"`; (3) copy list gains the ConfigMap and `tests/test-mongodb-backup.sh` (and the U3 renames); (4) run list gains the sixth `bash "$SNAP/tests/test-mongodb-backup.sh" || FAILED=1`; (5) item-15 label/SKIP message and "all five" counts become six, with the new ConfigMap named. CLAUDE.md: pre-commit table row for the version-pin check (renamed, both engines described), repo-test-suite row enumerates six harnesses and four ConfigMaps, conditional-trigger prose updated, Read Before Acting gains the `docs/mongodb-backups.md` pointer (created in U6 — same PR, so the pointer is not dangling), repo-structure tree gains the new files. Suite doc: trigger table and all "three backup-script ConfigMaps / five harnesses" phrasings → four/six with the new names.
- **Patterns to follow:** the existing item-15 block; PR #95's equivalents for the MariaDB additions
- **Test expectation:** none — wiring proven by U3/U4 harnesses firing through the hook; staging the new ConfigMap re-runs all six.
- **Verification:** staging only `configmap-mongodb-backup-script.yaml` triggers the six-harness suite; grep for "five harness"/"three backup-script" scoped to living docs — excluding `docs/plans/`, `docs/pull_requests/`, `docs/superpowers/`, and `docs/audit-*` (dated records are immutable history and legitimately keep old counts, U5.D1) — returns nothing stale.

#### U5.D1. Verification greps scoped to living docs
**Decision:** The "five harness"/"three backup-script" verification grep excludes `docs/plans/`, `docs/pull_requests/`, `docs/superpowers/`, and `docs/audit-*`; U6's deferral check targets its two named stale surfaces instead of a bare `grep deferred` (glossed pointer — this decision governs both units' verification gates).
**Why:** The unscoped greps match immutable dated records (this plan itself, PR remediation docs, superpowers session records) and unrelated PG WAL prose ("deferred indefinitely") — the gate can never return clean after a perfect implementation, which teaches implementers to ignore verification gates.
**Source:** user, 2026-12-10 doc-review walk-through (approved review agents Coherence, Feasibility, Documentation's convergent proposal)

#### U5.D2. SKILL.md final harness-count ownership assigned to U5
**Decision:** `.claude/skills/homelab-validate/SKILL.md` joins U5's Files list owning the final six-harness count; U3's count fix (five) is explicitly the pre-U4 state.
**Why:** U3 corrects the stale count to today's five, U4 adds the sixth harness, and no unit owned the end-state update — the doc would finish implementation still saying five while U5's own grep gate reds on a file nobody is scoped to fix.
**Source:** user, 2026-12-10 doc-review walk-through (approved review agent Documentation's proposal)

### U6. Documentation bundle

- **Goal:** The runbook, cross-links, stale-surface replacements, and the compounding pattern doc.
- **Requirements:** R11, R12 (docs and standards)
- **Dependencies:** U1 (script semantics described), U2 (schedule/PVC facts), U3 (lockstep rule), KTD7/KTD8 (consistency and restore semantics)
- **Files:** `docs/mongodb-backups.md` (new); `docs/mongodb-runbooks.md` (replace the "Enabling backups (deferred)" section); `apps/percona-mongodb/perconaservermongodb-mongodb.yaml` (replace the stale `# --- Backups: deferred ---` comment block); `docs/disaster-recovery.md` (new "Step 7 — Restore the MongoDB databases" mirroring Steps 5–6: quiesce LibreChat, suspend the `librechat-db-backup` CronJob at entry, restore per `docs/mongodb-backups.md`, verify, re-arm — carrying the schedules-keep-firing warning; the existing "### Step 7 — Verify" renumbers to Step 8 with its internal cross-references updated in the same edit — U6.D3); `docs/solutions/conventions/mongodb-nightly-logical-backup-pattern.md` (new); `README.md` (backup mention + docs tree entry)
- **Approach:** `docs/mongodb-backups.md` mirrors `docs/postgres-backups.md`'s section set: architecture, schedule table (App | DB | CronJob | ns | Schedule ET | cron | Manifest | Secret — with `librechat` at 04:30 and a note that the PG fleet's `librechat-rag` canary is a different, known-red job), Unraid layout, retention/tuning env-var table + failure semantics worded by mechanism (EXIT deletes temps; KILL strands them; sweep reclaims), the guarded manual-trigger sequence (suspend → wait out in-flight → create `-manual` Job → wait → logs → gated unsuspend/delete), restore procedure per KTD8 (clusterAdmin, scratch ns, `--drop` semantics, `/tmp` copy first, `countDocuments` sanity), upgrading (pin lockstep now enforced by `db-version-pin-check.sh`), trust boundary (plaintext dumps on the share — accepted class), NetworkPolicy contingency, adding a new app, and a per-collection-consistency note (KTD7). Runbook's deferred-backups section becomes a pointer to the new doc. The DR guide gains a full MongoDB restore step (not a bare cross-reference) mirroring the Postgres/MariaDB steps — including the warning that backup schedules keep firing through a rebuild independent of ArgoCD, so the newest archive may be a dump of the recreated-empty database; the schedule stays suspended until the real restore completes. The PSMDB manifest comment block is replaced with a two-line pointer to the backup CronJob and doc. Pattern solution doc mirrors `cnpg-nightly-logical-backup-pattern.md`/`mariadb-nightly-logical-backup-pattern.md` with the mongo-dialect gotchas (tzdata, password echo/redaction, URI charset, gzip -t, no snapshot consistency).
- **Patterns to follow:** `docs/postgres-backups.md` (structure), `docs/mariadb-backups.md` (verification-layer wording style, slot-offset note), `docs/solutions/conventions/cnpg-nightly-logical-backup-pattern.md`
- **Test expectation:** none — documentation.
- **Verification:** every cross-link resolves; both named stale surfaces are gone — the runbook's "Enabling backups (deferred)" section replaced and the PSMDB manifest's `# --- Backups: deferred ---` comment block replaced (scoped to these two surfaces per U5.D1 — a bare `grep deferred` also matches immutable dated records and unrelated PG WAL prose, so it can never return clean).

#### U6.D1. Pattern-doc family lives under docs/solutions/conventions/
**Decision:** The new MongoDB nightly-backup pattern doc is created at `docs/solutions/conventions/mongodb-nightly-logical-backup-pattern.md`, and the unit's "Patterns to follow" reference points at `docs/solutions/conventions/cnpg-nightly-logical-backup-pattern.md`.
**Why:** Both sibling pattern docs (CNPG, MariaDB) live in `conventions/`; the original `best-practices/` paths pointed at a folder that holds neither sibling, splitting the three-engine pattern family across categories for no stated reason.
**Source:** review agent Coherence, 2026-12-09 doc-review (flagged independently by coherence, feasibility, documentation)

#### U6.D2. DR guide gets a full restore step, not a cross-reference
**Decision:** The `docs/disaster-recovery.md` change is a full "Step 7 — Restore the MongoDB databases" mirroring Steps 5–6 (quiesce app, suspend the backup CronJob at entry, restore, verify, re-arm), not a bare MongoDB restore cross-reference.
**Why:** After this plan lands, a full-rebuild operator following the DR guide restores Postgres and MariaDB but finds no MongoDB step — LibreChat chat data never restored. The MariaDB step's warning applies verbatim: schedules keep firing through a rebuild, so the nightly dump of the recreated-empty DB becomes the newest archive an operator could restore over pre-incident data.
**Source:** review agent Documentation, 2026-12-09 headless doc-review (applied at user request without ratification; user review pending)

#### U6.D3. DR guide insertion renumbers existing Step 7
**Decision:** The MongoDB restore step lands as Step 7 and the existing "### Step 7 — Verify" renumbers to Step 8, with every internal cross-reference to the old Step 7 updated in the same edit.
**Why:** docs/disaster-recovery.md:116 already carries "Step 7 — Verify" — inserting without renumbering produces two Step 7 headings and breaks cross-references. The repo has direct precedent: the PR #95 remediation plan renumbered an existing step for exactly this kind of insertion, and nothing outside the DR doc references "Step 7".
**Source:** user, 2026-12-10 doc-review walk-through (approved review agents Coherence, Feasibility, Documentation's convergent proposal)

### U7. Post-deploy verification and acceptance proofs

- **Goal:** The issue's acceptance proven live and recorded.
- **Requirements:** R1, R6, R12 (dump landing, failure path, documented restore)
- **Dependencies:** U2 (deployed CronJob), U6 (runbook to record against) — runs post-merge
- **Files:** `docs/mongodb-backups.md` (append the verification record)
- **Approach:** Pre-sync gate: `kubectl apply --dry-run=server --validate=strict` over the plan's new/changed manifests (at minimum `apps/librechat/cronjob-librechat-db-backup.yaml`) — strict field validation makes silent pruning (e.g. a misplaced `activeDeadlineSeconds`) a hard pre-deploy error instead of a missing deadline. Post-deploy belt: `kubectl -n mongodb get cronjob librechat-db-backup -o jsonpath='{.spec.jobTemplate.spec.activeDeadlineSeconds}'` returns `3600` — the deployed object carries the deadline after admission and ArgoCD sync had their say (U7.D4). Then follow the runbook's guarded manual-trigger sequence once: share-side file appears under `Backups/mongodb/librechat-db-backups/LibreChat/`, and the published filename's wall-clock matches the local trigger time in ET (first scheduled 04:30 run stamps ~04:30, never ~09:30 — a `TZ=America/New_York` reversion renders UTC, KTD4); `mongodump --version` in-pod confirms the tools vintage. Wrong-password proof: temporarily point a manual Job at a bad password → fast red, no partial archive on the share, **no password bytes in logs** (redaction proven live). Floor proof: manual run with inflated `MIN_DUMP_BYTES` → red, temp cleaned. Retention proof: manual run with `MAX_BACKUPS=2` against seeded files → prune honors it. Restore drill per KTD8: copy newest archive to `/tmp`, `mongorestore --gzip --archive` as clusterAdmin into `LibreChat_restore`, `countDocuments()` on core collections vs live; then a second pass with `--drop` added against the now-populated `LibreChat_restore` (re-verify `countDocuments()`) so the real-DR variant — the one that can silently partial-merge on duplicate `_id` — is exercised once under controlled conditions; drop the scratch ns. Append a dated verification record to the runbook (the #82/#83 acceptance shape).
- **Test scenarios:** none — this unit IS the live test surface for the fleet.
- **Verification:** every issue #99 acceptance checkbox demonstrable — fetch the authoritative checkbox list from the issue at verification time (`gh issue view 99`); the plan deliberately never restates or counts it (U7.D3); verification record merged.

#### U7.D1. TZ stamp-rendering proof added to first-run checks
**Decision:** The first-run verification asserts the published archive filename's wall-clock matches ET local time (~04:30 on the first scheduled run, never ~09:30).
**Why:** U4 pins `TZ=UTC` for determinism and the share-side check only asserted file presence — a reverted `TZ` value would pass every planned check while mislabeling every stamp five hours off the runbook's schedule table. The env-var comment is otherwise the sole regression guard once the live no-tzdata verification fades.
**Source:** review agent Test-documentation, 2026-12-09 headless doc-review (applied at user request without ratification; user review pending)

#### U7.D2. Restore drill exercises the --drop path
**Decision:** The U7 drill adds a second `mongorestore --gzip --archive --drop` pass against the populated scratch namespace before dropping it.
**Why:** Real-DR restores need `--drop` — the variant KTD8 warns can silently partial-merge on duplicate `_id` and look green. A drill into an empty scratch ns never reaches it, leaving the dangerous path prose-only until the first actual disaster.
**Source:** review agent Test-documentation, 2026-12-09 headless doc-review (applied at user request without ratification; user review pending)

#### U7.D3. Acceptance criteria stay issue-authoritative — plan never enumerates or counts them
**Decision:** The plan does not restate issue #99's acceptance criteria anywhere; the Summary and U7 Verification reference the issue, and U7's verification step fetches the live checkbox list (`gh issue view 99`) at execution time instead of comparing against a plan-time copy.
**Why:** User directive 2026-12-10 — the criteria are mutable ("subject to change at any time"); the issue is the authoritative stance, so any agent that needs them must fetch them from the issue. A plan-time enumeration (the reviewer's residual #7 suggestion) would drift silently whenever the issue's checkboxes change and would turn a dated plan into a false source of truth. Residual #7 is resolved by this decision — deliberately opposite to the reviewer's proposed fix.
**Source:** user, 2026-12-10 plan review

#### U7.D4. Deployed-spec verification: server-side dry-run gate + deadline readback
**Decision:** U7 gains a `kubectl apply --dry-run=server --validate=strict` gate over the plan's new/changed manifests before sync, plus a post-deploy jsonpath readback asserting the CronJob's deployed `spec.jobTemplate.spec.activeDeadlineSeconds` is `3600`.
**Why:** A misplaced `activeDeadlineSeconds` is silently pruned by the API server — no source-side check can see that. The dry-run exercises the cluster's real admission schema (strict mode errors on unknown/misplaced fields, including CRD schemas for custom resources), and the readback proves the running object kept the field after webhooks and ArgoCD sync. With `concurrencyPolicy: Forbid`, a missing deadline means one SMB hang silently skips every future nightly run. User chose the dry-run=server mechanism over a pre-commit structural assertion during the walk-through — it keeps hooks offline-only and validates against the live schema instead of a guessed one.
**Source:** user, 2026-12-10 doc-review walk-through (user-designed mechanism; resolves review agent Test-documentation's underlying finding)

---

## Sources & Research

- Issue #99 (spec, pre-decided constraints, acceptance criteria); issues #82/#83/#89/#90/#91 for pattern lineage and exclusions.
- Sibling implementations read in full: `apps/postgres/configmap-db-backup-script.yaml`, `apps/librechat/cronjob-librechat-rag-db-backup.yaml`, `apps/librechat/persistentvolumeclaim-librechat-rag-db-backups.yaml`, `tests/test-db-backup.sh`, `tests/test-mariadb-backup-verify.sh`, `.githooks/pre-commit` (items 14–15 quoted and verified), `.claude/skills/homelab-validate/scripts/postgres-version-pin-check.sh` (selectors verified), `docs/postgres-backups.md`, `docs/mariadb-backups.md`, `apps/percona-mongodb/perconaservermongodb-mongodb.yaml`, `docs/mongodb-runbooks.md`.
- Live verification 2026-12-09 (cluster + image): `mongodump`/`mongorestore`/`mongosh` at `/usr/bin`; image user `uid=1001(mongodb) gid=0`; **no tzdata** — POSIX TZ string renders correct ET, `America/New_York` renders UTC wall-clock; `mongodb-rs0` headless svc, 3-member rs0 (PRIMARY + 2 SECONDARY), PSMDB `ready`; secret `librechat-db-credentials` single key `password`; real secondaryPreferred dump of `LibreChat` = 13,911 bytes; `mongorestore --dryRun` rc=0; wrong password echoes unredacted URI and fails rc=1 in <1s; no NetworkPolicies reference ns `mongodb`.
- Institutional learnings: `docs/solutions/conventions/cnpg-nightly-logical-backup-pattern.md`, `docs/solutions/conventions/mariadb-nightly-logical-backup-pattern.md`, `docs/solutions/best-practices/exit-trap-sigkill-age-grace-startup-sweep.md`, `docs/solutions/logic-errors/posix-shell-arithmetic-leading-zero-guard.md`, `docs/solutions/tooling-decisions/pre-commit-validation-suite.md`, `docs/solutions/best-practices/security-context-audit-pattern.md`, `docs/solutions/conventions/smb-iocharset-utf8-mount-standard.md`, `docs/solutions/conventions/sync-wave-ordering.md`.
- External research: not run at plan generation (2026-12-09) — two direct sibling implementations plus live-cluster verification covered every open question (announced per skill Phase 1.2). Follow-up 2026-12-10 after the user challenged TZ-handling research discipline (KTD4.D1): glibc manual "TZ Variable" (sourceware) — POSIX TZ strings are the documented tzdata-free format, zone names require `/usr/share/zoneinfo` (absent from the percona image; matches live verification); Kubernetes CronJob docs — `spec.timeZone` (1.27+) takes an IANA name and governs firing only, `CRON_TZ` in the schedule string is rejected (cronradar writeup); container-TZ practice guides (howtogeek, oneuptime 2026-02-08, itime.day) — containers default to UTC; common fixes are TZ env + tzdata installed, read-only `/etc/localtime` host mount, or tzdata baked into the image build; the "stick with UTC" school (oneuptime) exists but is rejected here for PG-fleet ET stamp parity and the U7 first-run acceptance (~04:30 stamp, never ~09:30).
