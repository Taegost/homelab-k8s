---
title: "MongoDB backup fleet implementation gotchas: POSIX TZ on tzdata-less images, per-engine version pins, incompressible test stubs, POSIX guard idioms"
date: 2026-12-10
category: best-practices
module: mongodb
problem_type: best_practice
component: tooling
severity: high
applies_when:
  - "Writing or reviewing any CronJob that both schedules by wall-clock and stamps filenames with date — on a tzdata-less image the container TZ must be a POSIX string, not an IANA name"
  - "Adding a new database engine with backup jobs, or bumping any cluster image — the CronJob tag moves in the same change and db-version-pin-check.sh's closed registry must learn the engine"
  - "Writing a test harness whose stub emulates an artifact guarded by a size or integrity floor"
  - "Writing POSIX sh that feeds env-derived values into mkdir, globs, URI construction, or arithmetic"
  - "Reviewing comments that assert pipeline state, precedent counts, or wiring status at ship time"
tags:
  - mongodb
  - mongodump
  - backups
  - timezone
  - version-pin
  - posix-sh
  - test-harness
  - stderr-redaction
---

# MongoDB backup fleet implementation gotchas: POSIX TZ on tzdata-less images, per-engine version-pin checks, incompressible test stubs, POSIX guard idioms

## Context

Work for issue 99 (branch `feat/mongodb-nightly-mongodump-backups`, verification PASS; live-cluster verification pending merge) delivered the repo's third nightly logical-backup fleet: nightly `mongodump` of LibreChat's database, built as one shared env-driven script (`apps/percona-mongodb/configmap-mongodb-backup-script.yaml`) plus per-app CronJobs (first consumer: `apps/librechat/cronjob-librechat-db-backup.yaml`), with a behavior harness (`tests/test-mongodb-backup.sh`, 25 cases) and a generalized pre-commit version-pin check (`.claude/skills/homelab-validate/scripts/db-version-pin-check.sh`, 17-case harness in `tests/test-db-version-pin-check.sh`).

The fleet-level design — the single-script pattern, atomic publish, structural stderr redaction, the DST dead-hour rule — is deliberately NOT repeated here. It is documented in [the MongoDB nightly logical backup pattern](../conventions/mongodb-nightly-logical-backup-pattern.md), and the operator procedure in `docs/mongodb-backups.md`. This doc records the four implementation-level learnings from the same work that those docs only name in passing or do not cover at all, because each of them generalizes far beyond this fleet:

1. **Two timezone layers with different accepted formats** — `spec.timeZone` takes an IANA name; the container `TZ` env on a tzdata-less image must be a POSIX TZ string, and the IANA form fails silently there.
2. **The per-engine version-pin check generalization** — how the Postgres-scoped pin check became the engine-aware `db-version-pin-check.sh`, and the design rules (closed engine registry, exact-tag equality, digest rejection, pairwise mode) that any future engine addition must follow.
3. **Test-stub payloads for size-floor-guarded artifacts must be incompressible** — gzip of `/dev/zero` collapses below the floor and fails tests for reasons unrelated to the behavior under test.
4. **The POSIX `case`-glob guard idioms** the script uses for every untrusted env input, and the failure class each one closes.

## Guidance

### 1. Two TZ layers: IANA names for the CronJob, POSIX strings for the container

Kubernetes CronJob schedules and container filename stamps are governed by two different timezone mechanisms, and they accept different formats:

- **`spec.timeZone: America/New_York`** (CronJob spec) governs *when the job fires*. The kube controller evaluates it, and the controller has tzdata — an IANA name is correct here.
- **`TZ` container env** governs *filename timestamps* (`date +%Y%m%d-%H%M%S` in the backup script follows it). The `percona/percona-server-mongodb` image ships **no tzdata** (verified in-image), and under a garbage zone name glibc silently renders UTC wall-clock: `TZ=America/New_York` on this image stamps a 04:30 ET run as `09:30`. No error, no warning, no log line — the only symptom is the wrong stamp in the published filename, which nobody reads until a restore is needed.

The CronJobs therefore set the POSIX TZ string, glibc's documented file-free format that parses without any tzdata on disk (`apps/librechat/cronjob-librechat-db-backup.yaml`, decoded inline in that manifest's comment):

```yaml
- name: TZ
  value: "EST5EDT,M3.2.0/2,M11.1.0/2"
#   EST5EDT    standard zone EST at UTC-5, daylight zone EDT at UTC-4
#   M3.2.0/2   DST starts: 2nd Sunday of March, at 02:00 local
#   M11.1.0/2  DST ends: 1st Sunday of November, at 02:00 local
```

The script itself never sets a timezone — it explicitly relies on the caller's `TZ` (see the header block of `apps/percona-mongodb/configmap-mongodb-backup-script.yaml`), so the rule lives at the one place a new consumer copies from.

Rejected alternatives, for the record: baking tzdata into the image or mounting `/etc/localtime` both require image/host changes, and the mount conflicts with the fleet's security posture. The POSIX string is the only fix that stays inside the CronJob manifest.

Two adjacent details worth keeping together with the TZ rule:

- **Seconds precision in the stamp is load-bearing.** `%H%M%S` keeps the stamp fixed-width and zero-padded, so lexical filename order IS chronological — the retention prune sorts lexically — and two runs can atomically overwrite each other only by finishing in the same second: seconds precision narrows the collision window to that one edge, an explicitly accepted residual risk. With minutes precision, a DST-confused stamp would also have silently collided instead of merely misleading.
- **The failure is detectable only by reading a published filename.** If a new backup job on this (or any tzdata-less) image ever produces stamps five hours off the schedule table, check the container `TZ` format before anything else — an IANA name slipped in where a POSIX string belongs.

Generalization: on ANY image, decide the two layers separately. IANA names belong in kube-level fields (`spec.timeZone`) evaluated by the controller; container `TZ` may only use an IANA name if the image provably ships tzdata, else use the POSIX string. The silent-failure mode means "it looks fine in dev" proves nothing — compare a produced filename against the wall clock.

### 2. The version-pin check is per-engine, closed-registry, and exact-tag

The repo rule: every backup job's dump-client image tag must EXACTLY equal its own engine's cluster image pin — not same-major, exactly equal. Rationale (from PR 92 review / Issue 90): a dump client older than the server major can fail on newer wire features with no clue in the error text, so a half-applied bump — cluster updated, one CronJob left behind — breaks every nightly dump for that app with zero alerting until a restore is attempted.

The check was generalized from a Postgres-only pin to per-engine (`db-version-pin-check.sh`) in the same change that added the MongoDB fleet, so the second engine could not ship on prose alone. The design rules, all in that one script:

- **Classification by image prefix, pairing within the engine only.** `percona/percona-server-mongodb*` images pair against the PSMDB cluster manifest's `spec.image` (`apps/percona-mongodb/perconaservermongodb-mongodb.yaml`); `ghcr.io/cloudnative-pg/*` and bare/registry-path `postgres` images pair against the CNPG cluster's `spec.imageName` (`apps/postgres/cluster-postgres.yaml`). A mongo job is never measured against the postgres pin or vice versa.
- **The engine registry is a CLOSED set.** An unrecognized image prefix on a `cronjob-*-db-backup.yaml` container FAILs with an "unknown engine" error instead of being skipped — the check must never be extendable by accident, so a new engine's backup jobs cannot ship without explicitly teaching the check the pairing. Adding an engine touches four spots, all in the one file: a branch in the Python `classify_engine`, entries in `ENGINE_LABELS`/`ENGINE_REFS`, a role in the bash materialization loop, and the reference-field read (`imageName` vs `image`).
- **Tag extraction recognizes the colon only in the LAST path segment.** A registry port is not a tag: an earlier version split on the final colon anywhere and read the port of a tagless `registry:5000/postgres` back as version `5000/postgres`, whereupon two such images "matched" instead of failing (PR 92 review). Classification shares this last-segment logic only in the Postgres branch — whose bare/registry-prefixed `postgres` recognition goes by the last path segment, so a registry host/port cannot defeat it — and in tag extraction for both engines; the Percona branch is instead a literal `startswith('percona/percona-server-mongodb')` prefix match, so a registry-prefixed Percona image (e.g. `docker.io/percona/percona-server-mongodb:8.0.19-7`) classifies as unknown and FAILs. That failure is the closed-registry design working as intended — repo convention pins the unprefixed path.
- **Digest-pinned and tagless images are rejected explicitly** with a plain message, not left to fail a hex-vs-tag equality test with a baffling one. Digests are drift-prone for this rule anyway: textual lockstep needs plain tags.
- **Pairwise mode when the cluster reference is absent** (deleted manifest, fresh tree): that engine's jobs are compared pairwise among themselves — never against another engine's pin — so a half-bumped fleet still fails instead of silently passing, with a NOTE line explaining the degraded comparison.
- **The relevant file set is the union of three sources**: working-tree `find`, staged paths (`git diff --cached --diff-filter=ACMR`), and tracked paths (`git ls-files`) — so a tracked job deleted from the working tree without staging the deletion still participates from its index copy. Staged mode reads every file from the index (`git show :path`), so unstaged drift cannot mask or fake a result.
- **A cluster-manifest-only commit still triggers the check** (both cluster manifests are hook triggers alongside `apps/*/cronjob-*-db-backup.yaml`), because lockstep is a fleet property: bumping the cluster side alone must fail against every job still on the old tag. The lockstep cannot be half-applied.

Known remaining gap: the MariaDB engine is not covered — its verify jobs pin `mariadb:12.2.2` by prose only (lower severity because that script needs only `sh`/`gzip`/`stat`, but the same lockstep argument applies).

### 3. Test stubs for size-floor-guarded artifacts must use incompressible payloads

`tests/test-mongodb-backup.sh` stubs `mongodump` via PATH, and the happy-path stub writes `head -c 65536 /dev/urandom | gzip` as the fake archive. The first build attempt used `/dev/zero` and every floor-adjacent case failed mysteriously: gzip of zeros collapses ~65536 bytes to tens of archive bytes (the harness comment records ~20000:1 on longer runs — the harness header says "65536 zero bytes become ~40 archive bytes"), which lands far below the script's `MIN_DUMP_BYTES=4096` floor. The script then — correctly — deleted the stub dump as undersized. Tests failed for payload reasons unrelated to the behavior each case exercises, which is the worst failure shape a harness can have: green-to-red flips that look like regressions in the script.

The rule, and its one exception:

- **Any stub payload that must clear a size floor must be incompressible** — `/dev/urandom` (or equivalent), never `/dev/zero`. Assert `size >= requested`, never equality; compression adds no deterministic margin.
- **`/dev/zero` remains correct for raw (non-gzip) stubs** — the harness's `MONGODUMP_RAW=1` knob writes zeros deliberately, because those cases assert that `gzip -t` fails on structure, which any non-gzip bytes trigger regardless of compressibility.

Same harness produced a second correction worth recording: the planned redaction test scenario "empty password + mongodump rc=1" was unreachable, because the script's empty-password guard aborts before mongodump ever runs. The behavior was covered instead through the `MONGODUMP_ERRLINE` knob — a stub stderr line containing an empty password segment exercises the structural redaction `sed` directly. When a planned test scenario turns out to be unreachable, find the layer that actually reaches the code under test rather than loosening the guard.

A meta-lesson from the same verification round: three documentation assertions were caught stale at ship time (a harness header claiming the suite was "NOT yet wired into pre-commit" after it was wired; inert snapshot copies plus a misleading comment in the hook; a false "1/1 precedent" claim in a CronJob comment). Any comment that asserts pipeline state, precedent counts, or wiring status must be re-verified against the shipped state in the same change that ships it — all three were fixed in `decc952`.

### 4. POSIX guard idioms: three `case`-glob shapes, one per input class

Every untrusted env input in the backup script is validated by a POSIX `case` glob before use. Three shapes, each closing a specific failure class (all in `apps/percona-mongodb/configmap-mongodb-backup-script.yaml`):

**Numeric knobs** (`MIN_DUMP_BYTES`, `MAX_BACKUPS`, `ORPHAN_GRACE_SECONDS`):

```sh
case "$MAX_BACKUPS" in
    ''|*[!0-9]*|0*|??????????*)
        echo "ERROR: MAX_BACKUPS must be a positive integer of at most 9 digits (got: '$MAX_BACKUPS')." >&2
        exit 1
        ;;
esac
```

The single pattern rejects four classes at once: empty (`''`), non-numeric (`*[!0-9]*`), leading-zero (`0*`), and overflow-length (`??????????*` — any value of 10+ digits). The leading-zero class exists because dash reads leading-zero literals as octal — `$((010 + 1))` is 9 — so a `00`-style retention value can corrupt the prune arithmetic (deleting the entire backup history on a green job). The overflow class exists because dash SILENTLY wraps a 19-digit literal (`$((9999999999999999999 + 1))` → `-9223372036854775808`), handing the prune's `tail -n +N` a garbage N that can select the entire pool for deletion, while the same operand in an `[ -lt/-ge ]` comparison aborts with a cryptic "Illegal number" instead. The 9-digit cap keeps every accepted value under 1e9, so `$((MAX_BACKUPS + 1))` can never wrap POSIX integer arithmetic. The deep mechanics have their own doc: [the POSIX shell arithmetic leading-zero guard](../logic-errors/posix-shell-arithmetic-leading-zero-guard.md) — this section records the idiom shape the fleet applies. One subtlety verified under dash: a non-numeric value that reaches arithmetic inside an `if` condition does NOT trip `set -e` — the guard must run before anything feeds the number into arithmetic, or the failure is silent.

**Path/URI identifiers** (`DB_NAME`, `DB_USER`):

```sh
case "$DB_NAME" in
    *[!A-Za-z0-9_-]*) ... exit 1 ;;
esac
```

These values feed `mkdir -p $BACKUP_DIR/$DB_NAME`, every retention/sweep glob, and the URI userinfo. A stray `/` rescopes the dump path; a `:` or `@` mis-splits the URI into a cryptic auth failure naming the wrong principal. The allowlist closes path-traversal, glob-metacharacter, and URI-delimiter classes with one glob.

**Passwords** (`DB_PASSWORD`):

```sh
case "$DB_PASSWORD" in
    *[!A-Za-z0-9]*) ... exit 1 ;;
esac
```

Alphanumeric-only allowlist — reject, never escape. The URI grammar reserves `@ : / ? # [ ] % & =` plus whitespace, and percent-encoding a secret adds a second failure mode (wrong encoding silently produces a wrong credential) on top of the first. Because the stderr redaction is a constant structural pattern that interpolates nothing from the environment, this guard is purely URI-construction safety — the redaction cannot be bypassed by password content. Order matters too: the empty-password check runs before the charset check, with a message pointing at the `secretKeyRef` (the common cause is a sealed secret never filled in), and both run before mongodump.

## Why This Matters

- **The TZ failure is silent in the worst direction.** The job fires correctly (the controller layer works), the dump succeeds, the archive publishes — only the filename says 09:30 instead of 04:30. A year later, an operator looking for "the backup from last night at 04:30" finds nothing and may conclude backups stopped. Nothing in `kubectl` output ever reveals it.
- **Un-enforced lockstep is prose, and prose rots.** The MariaDB engine's prose-only pin shows the failure mode: the rule exists in a doc nobody reads at bump time. Generalizing the check when the second engine arrived cost one afternoon; a silently broken nightly dump fleet costs months of missed backups discovered at restore time.
- **A closed registry converts "unknown" from a blind spot into a build failure.** The open-registry alternative (skip unknown engines) means the third engine ships unpinned by default — exactly the half-applied state the check exists to prevent.
- **Harness failures must fail for the reason under test.** A compressible stub payload couples every floor-adjacent test to gzip arithmetic; the suite stops being evidence about the script and starts being evidence about the stub.
- **Input guards are cheapest at the boundary, in POSIX, before arithmetic.** Each of these guards is two lines, runs in milliseconds, and replaces a failure class that otherwise surfaces as 2am silent data loss (octal prune), cryptic auth errors (URI mis-split), or a leaked password (unredacted stderr).

## When to Apply

- Writing or reviewing any CronJob (or container) that both schedules by wall-clock AND stamps filenames with `date` — decide the two TZ layers independently; on an image without tzdata, container `TZ` must be a POSIX string.
- Bumping any database cluster image, adding a backup-covered app, or adding a new database engine with backup jobs — the CronJob tag moves in the same change, and a new engine means explicitly extending `db-version-pin-check.sh`'s registry (four edits, one file).
- Writing a test harness whose stub emulates an artifact guarded by a size/integrity floor — incompressible payload, `>=` assertions; reserve compressible payloads for structure-only cases.
- Writing POSIX sh that feeds env-derived values into `mkdir`, globs, URI construction, or `$((...))` arithmetic — apply the three guard shapes at the top of the script, before anything consumes the value.

## Examples

The three guard shapes as actually shipped (excerpted from `apps/percona-mongodb/configmap-mongodb-backup-script.yaml`):

```sh
# Numeric: rejects empty, non-numeric, leading-zero (octal), AND overflow-length in one glob
case "$MIN_DUMP_BYTES" in
    ''|*[!0-9]*|0*|??????????*) echo "ERROR: ..." >&2; exit 1 ;;
esac

# Identifier: DB_NAME / DB_USER (path segments, globs, URI userinfo)
case "$DB_NAME" in
    *[!A-Za-z0-9_-]*) echo "ERROR: ..." >&2; exit 1 ;;
esac

# Password: alphanumeric-only allowlist (URI grammar rejects the rest)
case "$DB_PASSWORD" in
    *[!A-Za-z0-9]*) echo "ERROR: ..." >&2; exit 1 ;;
esac
```

The structural stderr redaction that runs before any rc-based branching (password masked, username and host kept legible; capture lives under container-local `/tmp`, never the SMB share):

```sh
mongodump --uri="$URI" --gzip --archive="$DUMP_TMP" 2>"$ERR_CAP" || MRC=$?
if [ -s "$ERR_CAP" ]; then
    sed -E 's#(://)([^:@/]+):([^@/]*)@#\1\2:***@#g' "$ERR_CAP" >&2 || :
fi
```

The harness stub payload rule (excerpted from `tests/test-mongodb-backup.sh`):

```sh
if [ "${MONGODUMP_RAW:-0}" = "1" ]; then
    head -c "${MONGODUMP_BYTES:-65536}" /dev/zero > "$out"   # structure-only case: fine
else
    # Incompressible payload: gzip of /dev/urandom stays >= the requested
    # size, so the archive clears the MIN_DUMP_BYTES floor. /dev/zero
    # would compress ~20000:1 and break every floor case.
    head -c "${MONGODUMP_BYTES:-65536}" /dev/urandom | gzip > "$out"
fi
```

Engine classification in the check (excerpted from `.claude/skills/homelab-validate/scripts/db-version-pin-check.sh`) — tag extraction uses last-path-segment matching for both engines, but classification does only in the Postgres branch (the Percona branch is a literal prefix match, so a registry-prefixed Percona image falls through to the `None` that becomes a FAIL upstream):

```python
def classify_engine(img):
    if img.startswith('percona/percona-server-mongodb'):
        return 'psmdb'
    if img.startswith('ghcr.io/cloudnative-pg/'):
        return 'cnpg'
    repo = img.rsplit('/', 1)[-1]
    if repo == 'postgres' or repo.startswith(('postgres:', 'postgres@')):
        return 'cnpg'
    return None   # caller FAILs: "unknown engine" — never a skip
```

## Related

- `docs/solutions/conventions/mongodb-nightly-logical-backup-pattern.md` — the fleet-level pattern (shared script, atomic publish, redaction, TZ at pattern level); this doc is the implementation-depth complement
- `docs/mongodb-backups.md` — the operator runbook (schedules, floor calibration, restore drill, manual triggers)
- `apps/percona-mongodb/configmap-mongodb-backup-script.yaml` — the shipped script; every guard idiom and the redaction pattern quoted above
- `apps/librechat/cronjob-librechat-db-backup.yaml` — the two-TZ-layer manifests in shipped form (IANA `timeZone` + POSIX `TZ`, with the decoded string in comments)
- `.claude/skills/homelab-validate/scripts/db-version-pin-check.sh` — the generalized per-engine check (closed registry, pairwise mode, three-source file set)
- `tests/test-mongodb-backup.sh` (25 cases) and `tests/test-db-version-pin-check.sh` (17 cases) — the behavior harnesses
- `docs/solutions/logic-errors/posix-shell-arithmetic-leading-zero-guard.md` — the arithmetic mechanics behind the `0*` guard class
- `docs/solutions/best-practices/exit-trap-sigkill-age-grace-startup-sweep.md` — the EXIT-trap/SIGKILL-sweep pattern behind the publish pipeline, and the staged-index extraction discipline the harnesses follow
- `docs/solutions/tooling-decisions/pre-commit-validation-suite.md` — where checks #14 (version pin) and #15 (test suite) sit in the hook
- `docs/plans/2026-12-09-002-feat-mongodb-nightly-mongodump-backups-plan.md` — the plan and decision log for the branch that produced these learnings
