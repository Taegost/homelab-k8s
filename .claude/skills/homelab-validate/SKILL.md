---
name: homelab-validate
description: Use when about to commit Kubernetes YAML changes in the homelab-k8s repo. Triggers on "pre-commit check", "validate my manifests", "check before commit", or when staging YAML files and about to commit.
---

# Homelab Validate

Pre-commit verification for the homelab-k8s GitOps repo. Run before every commit that touches `.yaml` or `.yml` files, any `tests/` harness, or either content-selecting check script (`cronjob-schedule-check.sh`, `db-version-pin-check.sh`).

Scripts live in `scripts/` — run them from the repo root. The exception is the repo test suite: six behavior-test harnesses that live in the repo's `tests/` directory (see the last sections — the pre-commit hook invokes them like the scripts below even though they are not part of this skill):

```bash
.claude/skills/homelab-validate/scripts/sync-wave-check.sh
.claude/skills/homelab-validate/scripts/yaml-validity.sh
.claude/skills/homelab-validate/scripts/plaintext-secret-guard.sh
.claude/skills/homelab-validate/scripts/ingressroute-check.sh
.claude/skills/homelab-validate/scripts/longhorn-fsgroup-check.sh
.claude/skills/homelab-validate/scripts/networkpolicy-check.sh
.claude/skills/homelab-validate/scripts/probe-timeout-check.sh
.claude/skills/homelab-validate/scripts/capability-check.sh
.claude/skills/homelab-validate/scripts/env-check.sh
.claude/skills/homelab-validate/scripts/smb-iocharset-check.sh
.claude/skills/homelab-validate/scripts/cronjob-schedule-check.sh
.claude/skills/homelab-validate/scripts/db-version-pin-check.sh
tests/test-db-backup.sh
tests/test-sealed-secrets-key-export.sh
tests/test-mariadb-backup-verify.sh
tests/test-mongodb-backup.sh
tests/test-cronjob-schedule-check.sh
tests/test-db-version-pin-check.sh
```

---

## Sync Wave Check

**Script:** `scripts/sync-wave-check.sh`

Reports staged YAML files missing `sync-wave` annotations.

Only resources needing a **non-default** sync order require the annotation.
Wave `0` is ArgoCD's default — resources at wave 0 should NOT carry it.

For each file listed, decide:
- Is a SealedSecret? → needs wave in BOTH `metadata.annotations` AND `spec.template.metadata.annotations`.
  - **Infrastructure** (consumed by cluster CRD via `passwordSecretRef`): wave `-3`
  - **App-level** (consumed by Deployment via `secretKeyRef`): wave `-1`
- Is a CRD that consumes a SealedSecret from a DIFFERENT namespace (e.g., `passwordSecretRef`)? → wave `-2`.
- Is a Database CRD (CNPG)? → wave `-1`.
- Is a Deployment, Service, IngressRoute, PVC, ConfigMap, NetworkPolicy, or Certificate? → wave `0` — **OMIT the annotation**.

### Wave ordering

| Resource type | Wave | Annotation? |
|---|---|---|
| Infrastructure SealedSecret (consumed by cluster CRD) | `-3` | Required in both metadata AND template |
| Cross-namespace secret consumer (User CRD, PerconaServerMongoDB) | `-2` | Required |
| App-level SealedSecret (consumed by Deployment) | `-1` | Required in both metadata AND template |
| Database CRD (CNPG) | `-1` | Required |
| Deployment, Service, IngressRoute, PVC, ConfigMap, NetworkPolicy, Certificate | `0` | **OMIT — default wave** |

---

## YAML Validity

**Script:** `scripts/yaml-validity.sh`

Validates YAML syntax for every staged `.yaml` or `.yml` file using `python3 -c "import yaml; yaml.safe_load_all(...)"`.

---

## Plaintext Secret Guard

**Script:** `scripts/plaintext-secret-guard.sh`

Plaintext `secret-*.yaml` is gitignored. If any are staged, unstage immediately.

---

## IngressRoute Consistency

**Script:** `scripts/ingressroute-check.sh`

Three rules for every IngressRoute:

| Rule | Internal-only | Public |
|---|---|---|
| Certificate | Uses wildcard cert (in `traefik` namespace) | Has its own explicit Certificate in app namespace |
| IngressRoute namespace | `traefik` (to reference wildcard TLS secret) | App namespace |
| Middleware | MUST include `default-whitelist` (traefik namespace) | MUST NOT include any whitelist middleware |

Override only when the user explicitly directs otherwise for a specific route.

---

## Plaintext Secret Template Verification

**Script:** `scripts/secret-template-verify.sh [directory]`

**MANDATORY** — run against all `secret-*.yaml` files before signing off on work. These files are gitignored, so the script scans the filesystem directly (not `git diff --cached`).

Verifies:
- `sync-wave` present in `metadata.annotations`
- `sync-wave` present in `spec.template.metadata.annotations` (propagates to sealed output)
- Placeholder values use underscores only (no dots or dashes)
- Required fields (`name`, `namespace`) present

### SealedSecret creation rule

**Never create `sealedsecret-*.yaml` files.** They are the output of `kubeseal`, which the user runs after filling in real values. Create only the plaintext `secret-*.yaml` template and provide the `kubeseal` command alongside it. The command must be a single line — never split with backslashes.

---

## Longhorn PVC fsGroup Check

**Script:** `scripts/longhorn-fsgroup-check.sh`

`fsGroup` is required ONLY when the container runs as non-root. Root containers don't need it — they can write to root-owned Longhorn volumes directly. Checks each Longhorn PVC against the Deployment that mounts it.

---

## NetworkPolicy Verification

**Script:** `scripts/networkpolicy-check.sh`

Two hard rules, both enforced as failures:

- Every `from` entry with `podSelector` MUST also have `namespaceSelector` — even if the target pods are in the same namespace. Explicit is safer than implicit.
- No deny-all policies — every `Ingress` policy MUST have at least one `from` block.

The script uses YAML-aware parsing (`yaml.safe_load_all()`). Grep-based heuristics won't work — every NetworkPolicy has `spec.podSelector` (policy's own target pods) which would false-match `from[].podSelector`.

---

## Probe Timeout Check

**Script:** `scripts/probe-timeout-check.sh`

This check runs only when Deployment files are staged. On other commits it exits 0 with SKIP.

Catches exec probes with default (too-short) `timeoutSeconds`. Kubernetes defaults to 1s when omitted, which kills slow CLI commands before they complete.

| CLI pattern | Minimum timeout | Severity |
|---|---|---|
| `rabbitmq-diagnostics`, `rabbitmqctl`, `celery` | 5s | FAIL |
| `redis-cli`, `valkey-cli`, `pg_isready`, `mysqladmin`, `mongosh` | 2s | FAIL |
| Any other exec probe | >1s | WARN (non-blocking) |

Only checks `livenessProbe`, `readinessProbe`, and `startupProbe` with `exec` fields. `httpGet` and `tcpSocket` probes are not checked.

---

## Capability Check

**Script:** `scripts/capability-check.sh`

This check runs only when Deployment files are staged. On other commits it exits 0 with SKIP.

Catches missing capabilities for well-known images when `drop` includes `ALL`. Reads capability requirements from `docs/solutions/` KB files — the KB is the single source of truth. No capability lists are hardcoded in the script.

| Condition | Severity |
|---|---|
| Image matches KB pattern + `drop: [ALL]` + required capabilities missing | FAIL |
| Image matches KB pattern + `drop: [ALL]` + required capabilities present | PASS |
| Image matches KB pattern + KB says no capabilities needed + `add` empty | PASS |
| Image not in KB | not checked (manual Dockerfile review required) |
| No `drop: [ALL]` | not checked |

Adding a new image type only requires adding a KB entry — the script picks it up automatically.

---

## Env Injection Check

**Script:** `scripts/env-check.sh`

This check runs only when Deployment files are staged. On other commits it exits 0 with SKIP.

Warns when Deployments have no `envFrom` or `env` blocks. All findings are WARN — this check never blocks commits. It catches accidental omissions (e.g., a new Deployment created without copying the namespace-standard envFrom block).

Checks main containers only (`spec.containers`), not init containers — init containers legitimately have no env injection.

---

## SMB iocharset Check

**Script:** `scripts/smb-iocharset-check.sh`

This check runs on every commit touching `.yaml` or `.yml` files. It reads staged (index) content via `git show ":<path>"` and greps it for `smb.csi.k8s.io`; when no SMB manifest is staged it exits PASS immediately, so file naming cannot bypass it.

Catches SMB storage manifests that mount without `iocharset=utf8`:

- StorageClass with `provisioner: smb.csi.k8s.io` — the option must be in the TOP-LEVEL `mountOptions` list. StorageClass has no spec field; an option nested under `spec.mountOptions` silently does nothing.
- PersistentVolume with `spec.csi.driver: smb.csi.k8s.io` — the option must be in `spec.mountOptions`. A top-level `mountOptions` on a PV is silently ignored.

Enforcement is kind-aware: each placement rule is checked against the matching kind only. Non-SMB storage manifests (NFS, Longhorn, local-path) are never flagged.

---

## CronJob Schedule Check

**Script:** `scripts/cronjob-schedule-check.sh`

This check runs on every commit touching `.yaml` or `.yml` files. It selects CronJob manifests by staged (index) content (`kind: CronJob`, bare or quoted), so file naming cannot bypass it — then re-validates the ENTIRE `apps/` CronJob fleet from the working tree, because the rule below is a fleet invariant, not a per-change rule.

Catches CronJobs scheduled inside the DST spring-forward dead hour:

- On the spring-forward night (second Sunday in March in the US), local time jumps 02:00 → 03:00, so **02:00–02:59 America/New_York does not exist once a year**. Kubernetes silently skips a cron fire whose local time never occurs — no error, no Event, no failed job. A nightly job pinned to hour 2 ET loses one night every year with zero surfacing.
- **FAIL** when the hour field includes 2 and `spec.timeZone` is `America/New_York` (or its IANA link `US/Eastern`). Minute offsets inside hour 2 do not help — the whole 02:00–02:59 range vanishes. Move the schedule out of hour 2 entirely.
- **WARN** (non-blocking) for a full-coverage hour field (`*`, `*/1`, `0-23`) in ET — a true hourly job loses nothing material from the skipped fire.
- **WARN** (non-blocking) for an absent `spec.timeZone` when the hour field includes 2 — the job fires at 02:xx UTC (harmless for DST), but that is rarely what an operator writing "2 AM" meant.

Hour-field expansion supports `*`, `*/n`, `a`, `a/n`, `a-b` (cron-style wrap), `a-b/n`, and comma lists of those; a stepped single number `a/n` is an OPEN range (Kubernetes parses `N/step` as N-max/step, so `0/2` fires at 0,2,…,22 and hits hour 2). `@`-descriptors (`@hourly`, `@daily`, …) are expanded to their equivalent hour sets. Anything unparseable warns instead of silently passing. Only the ET dead hour is enforced — other timezones' own DST transitions are out of scope.

---

## DB Version Pin Check

**Script:** `scripts/db-version-pin-check.sh`

This check runs only when a cluster reference manifest (`apps/postgres/cluster-postgres.yaml` or `apps/percona-mongodb/perconaservermongodb-mongodb.yaml`) or any `apps/*/cronjob-*-db-backup.yaml` is staged. On other commits it exits 0 with SKIP. When run manually with nothing staged it operates on the working tree, so it stays human-runnable.

Enforces EXACT version lockstep per database engine — each backup job is paired with its OWN engine's cluster pin:

- **CNPG (Postgres):** CronJobs running `ghcr.io/cloudnative-pg/*` or postgres images pair against `apps/postgres/cluster-postgres.yaml` `spec.imageName` — pg_dump lockstep.
- **PSMDB (MongoDB):** CronJobs running `percona/percona-server-mongodb` images pair against `apps/percona-mongodb/perconaservermongodb-mongodb.yaml` `spec.image` — mongodump lockstep.
- The engine registry is a CLOSED set: an unrecognized image prefix FAILs with an "unknown engine" error naming the image — a backup job is never silently skipped, and adding an engine requires teaching the check the pairing explicitly.
- The version is the tag after the colon in the image's LAST path segment — `ghcr.io/cloudnative-pg/postgresql:18.3` → `18.3`, `postgres:18.3` → `18.3`, `registry:5000/postgres:18.3` → `18.3`, `percona/percona-server-mongodb:8.0.19-7` → `8.0.19-7`. A registry port is not a tag: `registry:5000/postgres` is tagless and FAILs.
- **FAIL** when any backup job's image tag differs from its engine's cluster pin. A dump client (pg_dump / mongodump) older than the server's major version breaks every nightly dump for that app, with no alerting until a restore is attempted — hence exact equality, not just same-major.
- **FAIL** on digest-pinned or tagless images — they cannot participate in textual lockstep.
- The check always evaluates the whole relevant file set (both cluster references + every backup job), not just the staged ones: staging only one cluster still compares it against all of that engine's backup jobs, read at their index content. Without an engine's cluster reference its jobs are compared pairwise among themselves (never against another engine's pin), so a half-bumped fleet still fails.

---

## Backup Script Behavior Tests

**Script:** `tests/test-db-backup.sh` (repo `tests/` directory — the suite members outside this skill's `scripts/`)

Item 15 of the pre-commit hook runs all six `tests/test-*.sh` harnesses together as one suite, whenever any of the four backup-script ConfigMaps (`configmap-db-backup-script.yaml`, `configmap-sealed-secrets-key-export.yaml`, `configmap-mariadb-backup-verify-script.yaml`, `configmap-mongodb-backup-script.yaml`), ANY `tests/` harness, or either covered check script (`cronjob-schedule-check.sh`, `db-version-pin-check.sh`) is staged. On other commits it exits 0 with SKIP. The harnesses ARE invoked by the pre-commit hook even though they live in `tests/` rather than `.claude/skills/homelab-validate/scripts/` — they are self-contained behavior test suites (their own die()/begin_case/end_case assertion harnesses), not repo-scanning checks, so they belong beside the other test harnesses, not beside the check scripts. Because the hook's YAML-only early exit would never see a `.sh` file, staging any of the non-YAML triggers also runs the full suite.

The harness extracts the shared nightly pg_dump backup script from the ConfigMap YAML block scalar at run time — never a copy-pasted duplicate, so it always tests exactly what is being committed — and runs it under `sh` (mirroring the CronJobs) with stub `pg_dump` (and, for the prune-failure case, stub `rm`) on PATH. No cluster, no database, no python; total runtime is well under a second.

Asserts the script's guarantees end to end:

- `MAX_BACKUPS` guard rejects `0`, `00`, `010`, `09`, `abc` (positive-integer message, exit 1) — leading zeros parse as octal in dash arithmetic and would corrupt the prune.
- `MIN_DUMP_BYTES` guard rejects `abc`, `00`, `0` — a bad floor would otherwise silently pass every dump from inside an `if` condition, where `set -e` never fires.
- A pg_dump failure mid-write exits 1 and leaves zero `*.dump` and zero `*.tmp` files (the EXIT trap removes the partial temp).
- An undersized dump (below the floor) is removed and the job fails with the floor message.
- Happy path exits 0 with exactly one `*.dump` named at seconds precision (`*-YYYYMMDD-HHMMSS.dump`), zero `*.tmp`, and the `Backup OK:` summary.
- Retention: 20 seeded old dumps plus `MAX_BACKUPS=14` leaves exactly 14.
- A prune failure exits 1 but KEEPS tonight's published dump (housekeeping error, not a backup error).
- SIGKILL mid-dump leaves zero `*.dump` — the shell cannot trap it, so only the disposable dot-tmp file is stranded.

---

## CronJob Schedule Check Tests

**Script:** `tests/test-cronjob-schedule-check.sh` (repo `tests/` directory — shares the suite trigger described above)

Proves the CronJob DST dead-hour check's severity boundaries and hour-expansion matrix. Each case builds a throwaway `git init` fixture repo under `mktemp -d`, stages one CronJob manifest, and runs the check script IN PLACE with cwd = the fixture — the script derives everything from `git rev-parse --show-toplevel` and cwd-relative git commands, so the real repo's index and `apps/` fleet are never read or mutated.

Asserts:

- ET `0 2 * * *` FAILs (exit 1) with the spring-forward message and the remediation hint; `15 1 * * *` PASSes.
- Comma (`1,2,3`), forward range (`1-5`), and cron wraparound (`22-2` → 22,23,0,1,2) hour fields covering hour 2 all FAIL in ET.
- Stepped single-number tokens follow Kubernetes (robfig/cron v3) open-range semantics: `0/2` (hours 0,2,…,22) FAILs in ET, `1/2` (1,3,…,23) PASSes.
- Quoted `kind: "CronJob"` manifests are caught on both paths — staged (prefilter) and working-tree `apps/` (fleet scan).
- `*/12` (hours 0,12) PASSes — a step hour field that skips 2 has no exposure.
- `US/Eastern` (the IANA link) FAILs at hour 2 exactly like `America/New_York`.
- Full-coverage hourly ET (`0 * * * *`) and absent `spec.timeZone` at hour 2 WARN only (exit 0) — the severity map is contractual, so every WARN case also asserts no FAIL appears.
- Unparseable schedules (bad hour token, wrong field count) WARN with "not checked" — never a silent pass.
- Fleet-scan scoping: an untracked bad CronJob under the fixture's `apps/` fails through the fleet branch with the fixture-relative path named, which doubles as isolation proof — that path can only appear if the scan resolved to the fixture, not the real (clean) fleet.

---

## DB Version Pin Check Tests

**Script:** `tests/test-db-version-pin-check.sh` (repo `tests/` directory — shares the suite trigger described above)

Proves the version-lockstep check with the same fixture-repo isolation, exercising BOTH production modes: staged mode (fixture files git-added — what the hook validates) and working-tree mode (nothing staged — the documented human-runnable fallback). The check pairs each backup job with its own engine's cluster pin (CNPG/postgres jobs ↔ `cluster-postgres.yaml` `imageName`; PSMDB/mongodb jobs ↔ `perconaservermongodb-mongodb.yaml` `image`), so the fixture coverage spans both pairings — an unknown engine prefix, a percona-tag skew against the PSMDB pin, and a CNPG-tag skew against the CNPG pin must all FAIL with the per-engine reference named.

Asserts:

- Cluster + 10 backup jobs all at `:18.3` PASS in staged mode, with the summary counting all 10 jobs.
- One job at `:17.9` among ten FAILs and NAMES the offending file (`apps/<app>/cronjob-<app>-db-backup.yaml`) with both the skewed tag and the reference pin.
- A digest-pinned cluster `imageName` FAILs with the explicit plain-tag rejection (digests cannot participate in textual lockstep).
- Without a cluster manifest, uniform jobs PASS pairwise and skewed jobs FAIL pairwise (working-tree mode) — a half-bumped fleet never silently passes.
- A tracked backup job deleted from the working tree WITHOUT staging the deletion is still compared at its index content: staging a cluster tag bump FAILs against the deleted job's stale tag (its index copy is what the commit would ship).
- A tagless registry-port image (`registry:5000/postgres`) FAILs — the port is never misread as the version — while `registry:5000/postgres:18.3` extracts `18.3` and locksteps.
- Guard edges: no relevant files at all early-exits PASS; a single job with no cluster passes trivially (the job is its own reference — lockstep is unenforced for a one-job fleet, which is exactly why the cluster manifest matters).
