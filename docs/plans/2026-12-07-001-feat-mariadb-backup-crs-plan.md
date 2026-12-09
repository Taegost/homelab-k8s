---
title: "feat: Scheduled MariaDB dumps via mariadb-operator Backup CRs (Issue 83)"
type: feat
date: 2026-12-07
---

# feat: Scheduled MariaDB dumps via mariadb-operator Backup CRs (Issue 83)

## Summary

One mariadb-operator `Backup` CR per MariaDB application database — leantime, wordpress-taegost, wordpress-dng — dumping nightly (01:05/01:20/01:35 ET) to per-app `smb-backups` PVCs on the Unraid `Backups` share, gzip-compressed, 14-day retention. Because failures like a wedged job chain, an absent Backup CR, or share corruption never redden the operator's job, a verification layer rides on top: one shared env-driven verify script, one verify CronJob per app, failing red when the newest dump is missing, corrupt, or stale. Implements [Issue 83](https://github.com/Taegost/homelab-k8s/issues/83) with user-directed deviations from the issue text (see decision log entries in Key Technical Decisions).

---

## Problem Frame

The MariaDB cluster's only redundancy is primary→replica replication — it survives node loss, not cluster-wide loss or an accidental `DROP`. `docs/mariadb-runbooks.md` defers backups entirely ("when an S3-compatible endpoint is available"), so the three MariaDB applications (Leantime project tracker, two WordPress sites) have no logical backup at all. Issue 83 asks for scheduled logical dumps via the operator's native `Backup` CRD to the Unraid `Backups` share — PVC storage, never S3 (this cluster does not talk to B2 by design) — mirroring the pg_dump fleet that landed for Postgres (Issue 82 / `docs/postgres-backups.md`).

The 2026-12-02 portability-first decision chose logical dumps over `PhysicalBackup`: `mariadb-dump` SQL restores across versions and topologies; physical backups are format- and version-bound. That decision existed only in the issue body until now — this plan's documentation captures it durably (U5).

Rationale source: Issue 83 body (goal and acceptance criteria), amended by user decisions on 2026-12-07 (schedule slots, PVC ownership, verification layer, failure proofs, dead-hour check extension).

---

## Requirements

**Backup execution**

- R1. Each of the 3 MariaDB databases — `leantime`, `wordpress-taegost`, `wordpress-dng` — is dumped nightly by its own `Backup` CR in the `mariadb` namespace, at 01:05 / 01:20 / 01:35 ET respectively (5-minute offset from the Postgres slots — different servers, safe to run concurrently, but not on top of them), with `timeZone: America/New_York`, gzip compression, `maxRetention: 336h` (14 days), and `spec.databases` naming exactly its own database.
- R2. Dumps land on the Unraid `Backups` share in per-app folders — `Backups/mariadb/<app>-db-backups/` — via repo-managed `smb-backups` PVCs (subDir template `${pvc.metadata.namespace}/${pvc.metadata.name}`), with all manifests in each app's directory and `namespace: mariadb` set explicitly.
- R3. Every `Backup` CR field is validated against the deployed operator's CRD (chart 26.3.0 — upstream docs describe 26.10.2, and shapes shift between minors) before the manifests are written; nothing is pinned from upstream-doc shape alone.

**Verification**

- R4. Each nightly dump is verified after the fact by a per-app verify CronJob (01:45 / 01:50 / 01:55 ET): the newest `backup.*.sql.gz` in the app's folder exists, passes `gzip -t` integrity, and is no older than `MAX_DUMP_AGE_HOURS` (default 25). Any failure exits non-zero — a green verify job always means a fresh, structurally valid dump exists. An optional `MIN_DUMP_BYTES` content floor (default 0 = disabled, per-app opt-in — KTD4.D3) checks size only when set.
- R5. The verify mechanism is one shared env-driven script in a single ConfigMap; per-app verify CronJobs differ only in environment variables and schedule. No per-app script forks.

**Enforcement**

- R6. The pre-commit dead-hour check (`cronjob-schedule-check.sh`) also validates `Backup` CR schedules: a scheduled Backup reconciles into a Kubernetes CronJob, so the 02:00–02:59 ET spring-forward skip applies identically. The check's staged-content trigger, fleet scan, and test harness all cover `kind: Backup`.

**Documentation**

- R7. Documentation ships with the work: a dedicated process document (`docs/mariadb-backups.md`) with new-app guidance, a compounding-standard entry in `docs/solutions/` capturing the portability-first decision, the runbook's stale S3-only backup section rewritten, a MariaDB restore step in `docs/disaster-recovery.md`, and cross-links from CLAUDE.md and README.

**Proofs**

- R8. One operational verification pass: all 3 backups triggered and confirmed on the share; a visible-failure proof (Backup CR referencing a nonexistent MariaDB); a verify-floor proof (floor above real dump size → red job); one documented test restore into a scratch MariaDB instance with a row-count check; results recorded with dates in the process doc.

---

## Key Technical Decisions

- KTD1. **Dump engine is the native `Backup` CRD — no hand-rolled dump script.** The operator reconciles a scheduled Backup into a CronJob and Job running `mariadb-dump --single-transaction --events --routines`, owns retention (`maxRetention` prunes by filename-parsed date), and derives the dump container image from the MariaDB CR's `mariadb:12.2.2` pin — so no client-image version pin exists to drift (the Postgres fleet's `pg_dump`-image coupling problem does not apply). Follows the repo's research-official-tools doctrine.
- KTD2. **Repo-managed PVCs, referenced by `claimName`.** Each app gets `apps/<app>/persistentvolumeclaim-<app>-db-backups.yaml` (`smb-backups`, RWX, 10Gi nominal); the Backup CR references it via `spec.storage.volume.persistentVolumeClaim.claimName`. The operator-template alternative (`spec.storage.persistentVolumeClaim`) would create PVCs that exist only in-cluster — unacceptable in a GitOps repo.

#### KTD2.D1. GitOps ownership of backup volumes
**Decision:** Backup destination PVCs are repo-managed manifests referenced by `claimName`, never operator-templated.
**Why:** The repo is the source of truth for cluster state; operator-created PVCs would be invisible to git and unrecoverable by ArgoCD. Matches the Postgres fleet's per-app PVC pattern exactly.
**Source:** user, 2026-12-07 plan synthesis ("This is a GitOps repo and needs to be managed from Git").

- KTD3. **Schedules offset +5 minutes from the Postgres slots; nothing inside 02:00–02:59 ET.** Dumps at 01:05/01:20/01:35 ET, verifies at 01:45/01:50/01:55 ET. MariaDB and Postgres dumps may run concurrently (different servers); the offset keeps NAS write load staggered. The 02:00–02:59 ET hour is skipped fleet-wide — it does not exist on the spring-forward night and Kubernetes CronJobs scheduled inside it silently skip once a year.

#### KTD3.D1. Concurrent-engine scheduling with 5-minute offset
**Decision:** MariaDB slots sit at :05 past each Postgres slot (01:05/01:20/01:35) rather than sharing minutes or moving to a later window.
**Why:** The engines run on entirely different database servers, so concurrency is safe; the user chose near-but-not-on PG slots to stagger load while keeping the fleets legible side by side.
**Source:** user, 2026-12-07 plan synthesis ("we can have both… happen concurrently… moved the MariaDB slots up by 5 minutes (ex. 1:05, 1:20, 1:35)").

- KTD4. **A verification layer rides on top — a dead-man's-switch for failures that never redden a job, not a re-check of dump failures.** The Backup CRD has no verification of its output (confirmed against the deployed CRD and the v26.3.0 job source — KTD4.D2), but the Job's own exit codes already cover the dump-side failure classes: connection, auth, missing database (`mariadb-dump --databases` on a dropped DB exits non-zero), and I/O. What nothing covers without the verify layer: a wedged ForbidConcurrent chain (every subsequent fire skipped while the old Job lives), an absent Backup CR or operator (no job ever runs, nothing goes red), prune-everything after an operator gap, and at-rest corruption on the share after a green job — until Issue 90 alerting exists, a red verify job is the only signal. The layer (R4/R5) is read-only — it never writes, prunes, or deletes anything (the operator owns those) — and its size floor ships disabled (KTD4.D3).

#### KTD4.D1. Verification system mirrors the PG backup approach
**Decision:** Dump verification uses a shared env-driven script ConfigMap plus per-app verify CronJobs with a size floor, integrity check, and freshness window — not operator status conditions alone.
**Why:** The user directed "use a similar system to the PG backups" when told the operator provides no floor or checksum; the PG fleet's core doctrine is that a green job always means a plausible backup file exists.
**Source:** user, 2026-12-07 plan synthesis ("If possible, use a similar system to the PG backups").

#### KTD4.D2. No-verification premise confirmed in operator source
**Decision:** The verify layer stands: the operator's post-dump pipeline performs no plausibility verification of any kind; its only failure signal is process exit codes.
**Why:** Source audit of v26.3.0 (the deployed version) shows the Job runs two containers — an init container (`set -euo pipefail; mariadb-dump … > backup.<ts>.sql.gz`) and a main container running `mariadb-operator backup` (read target file → gzip-compress → push → prune by filename-parsed date). No step checks size, checksum, or restorability; a zero-byte or schema-only dump compresses and pushes green. The deployed CRD schema likewise has no verification-shaped fields (grep of `backups.k8s.mariadb.com` for verif/checksum/md5/sha/integrity/validate/probe: zero hits).
**Source:** research, 2026-12-08 user challenge ("Are you certain that the built-in Backup doesn't do any verification after it does the dump?") — `pkg/builder/batch_builder.go`, `cmd/backup/main.go`, `pkg/compression/backup_compressor.go`, `pkg/backup/processor.go` at tag v26.3.0.

#### KTD4.D3. Size floor ships disabled — verify checks the system, not content
**Decision:** `MIN_DUMP_BYTES` defaults to 0 (floor check skipped); the floor remains a per-app opt-in knob. The verify layer's doctrine: check the backup system (a fresh, structurally valid dump landed), not database content — content assurance is the 14-day retention window plus restore drills (U6).
**Why:** The Job's exit codes already redden every dump-side failure, and a legitimately empty or newly provisioned database dumping tiny is a correct green, not a failure — the repo's phased runbooks create databases before apps first boot, so a default floor would false-alarm through every new app's first nights. For the three established apps the floor's catch band (schema destroyed but database present) was narrow, and the floor cannot distinguish deliberate emptiness from accident anyway — that distinction is what multiple retention generations solve. Amends, does not supersede, KTD4.D1 (floor component only — the shared-script/verify-CronJob system stands).
**Source:** user, 2026-12-08 ("It sounds like the Backup job already throws an error code for the standard failures. Backing up an empty DB isn't a failure, it's entirely possible that a DB could be created days before it's actually populated" — revision approved same day).

- KTD5. **Backup jobs authenticate as the MariaDB superuser via the cluster's existing `rootPasswordSecretKeyRef` (`mariadb-root`, key `root-password`).** The Backup CRD takes no per-app credential refs — the issue's "reuse existing per-app sealed secrets" note and its "wrong secret ref → visible failure" acceptance are both impossible against this CRD. Failure proofs use a nonexistent `mariaDbRef.name` instead (U6). The per-app `<app>-db-credentials` secrets remain untouched.


#### KTD5.D1. Failure-proof substitute for the impossible "wrong secret ref"
**Decision:** The visible-failure acceptance proof is a Backup CR referencing a nonexistent MariaDB (plus the verify floor/empty-folder proofs), not the issue's "wrong secret ref → visible failure".
**Why:** The Backup CRD takes no per-app credential refs — it authenticates as root via the cluster's `rootPasswordSecretKeyRef` — so there is no secret ref to get wrong. The user, told this in the scoping pass, directed the proofs follow the PG backup pattern instead.
**Source:** user, 2026-12-07 plan synthesis ("Again, use what we did for the PG backups as a reference for testing").

- KTD6. **Schema truth is the deployed CRD, not upstream docs.** U1 validates every field (`spec.schedule.{cron,suspend}`, `spec.timeZone`, `spec.compression`, `spec.maxRetention`, `spec.databases`, `spec.storage.volume.persistentVolumeClaim.claimName`) against the on-cluster 26.3.0 CRD before committing. The operator and CRDs charts are deliberately version-locked (26.3.0/26.3.0) and bump together with the server image — documented in U5 as the upgrade rule.
- KTD7. **The dead-hour pre-commit check extends to `kind: Backup`.** Research (2026-12-07): mariadb-operator's docs state a scheduled Backup "gets reconciled into a CronJob", with `timeZone` plumbed through — so a Backup scheduled 02:00–02:59 ET is skipped silently once a year, exactly like a hand-written CronJob. Without the extension, the fleet invariant is enforced for one resource type and not the other.

#### KTD7.D1. Dead-hour check extension is in scope
**Decision:** `cronjob-schedule-check.sh` and its harness gain Backup CR selection, scanning, and the same FAIL/WARN rules (U4).
**Why:** The user's conditional directive — extend the verifier if Backups share the CronJob DST problem — resolved to "they do" after online research against the operator's own documentation and the Kubernetes CronJob time-zone semantics.
**Source:** user, 2026-12-07 plan synthesis ("If it will have the same problem as a cronjob, then extend the verifier script to include them") after research confirmed the shared mechanism.

- KTD8. **Accepted operator differences from the PG fleet, documented rather than worked around:** no `activeDeadlineSeconds` on operator-run jobs (detect a wedged backup via Job/Pod status; dump failures do retry via the Backup CR's `backoffLimit`, and `failedJobsHistoryLimit`/`successfulJobsHistoryLimit` are settable on the Backup spec — U1 sets 3/3); partial-atomicity publish (the dump stage writes uncompressed SQL directly to the final `.sql.gz` path, then the compress stage publishes via tmp-file+rename — a kill mid-dump strands a partial plain-SQL file wearing a `.sql.gz` name, which the verify layer's `gzip -t` catches on the next run; KTD8.D1 — size is irrelevant there, a partial file fails the gzip integrity test itself); dump filenames are operator-chosen `backup.<RFC3339 UTC>.sql.gz` (share browsing reads UTC, not ET); a `0-backup-target.txt` bookkeeping file persists in each folder (operator-written, never pruned, ignored by the verify glob); dumps read the primary service (no replica-read option; three small off-peak dumps); retention is age-based (336h), not count-based (effectively ≥14 nightly dumps, occasionally 15 on boundary).

#### KTD8.D1. Publish atomicity precisely scoped
**Decision:** The accepted-difference list distinguishes the two publish stages: the dump stage is non-atomic (writes straight to the final filename), while the compress stage is atomic (tmp file + rename).
**Why:** Source audit showed `compressFile` writes `<file>.tmp`, closes it, removes the original, then renames — compression cannot strand a half-compressed final file. The stranded-file risk lives entirely in the dump init container, which redirects `mariadb-dump` output (uncompressed) into the final `backup.<ts>.sql.gz` path; a kill there leaves plain SQL under a gzip extension, exactly the corruption class the verify layer's `gzip -t` catches.
**Source:** research, 2026-12-08 source audit (`pkg/compression/backup_compressor.go` `compressFile`, `pkg/command/backup.go` `MariadbDump`) at tag v26.3.0.

---

## Scope Boundaries

**Deferred to follow-up work**

- Backup-failure alerting and dead-man's-switch monitoring → [Issue 90](https://github.com/Taegost/homelab-k8s/issues/90); the verify CronJobs join the alerting candidates once it exists.
- Offsite shipping of dumps (B2 shipper with client-side encryption) → the separate offsite issue; the plaintext-on-NAS trust boundary is accepted on-NAS only, same as the PG fleet.
- Restore-CR-based restores against the live cluster — the operator's `Restore` CR writes into the referenced MariaDB instance; the documented restore path is scratch-instance first (U5, U6).

**Out of scope**

- `PhysicalBackup` / mariadb-backup physical dumps — rejected by the 2026-12-02 portability-first decision.
- Any change to the MariaDB cluster CR, the three applications, or their Database/User/Grant CRDs.
- MongoDB backups (different operator, different runbook).

---

## Risks & Dependencies

- **Operator CRD drift (26.3.0 vs upstream 26.10.2 docs).** Fields documented upstream may not exist on-cluster. Mitigation: R3's validate-against-deployed-CRD step in U1; chart versions pinned in `apps/manifests/mariadb-operator{,-crds}.yaml`.
- **A hung backup job has no deadline.** A stalled SMB write can wedge the operator's Job indefinitely (the PG fleet's `activeDeadlineSeconds` rationale). Mitigation: accepted difference (KTD8) — detect via Job/Pod status; nightly cadence retries; verify jobs have their own 900s deadline (U3).
- **Verify job can race a slow dump.** Verify runs 20–40 minutes after its dump starts (per-app gaps per the U1/U3 schedule tables: leantime 40, wordpress-taegost 30, wordpress-dng 20 minutes). Because the dump writes directly to the final `.sql.gz` name from its first byte (KTD8.D1), a dump still writing at verify time is itself the newest file — `gzip -t` fails on the partial plain-SQL file and verify reds **the same night** (a wedged mid-write dump is caught immediately; Risks.D2). Two residual behaviors accepted: a healthy-but-slow dump exceeding its gap would false-red (at MB scale these dumps finish in seconds-to-minutes — 20 minutes is wide headroom), and a dump that never starts (wedged before first byte, Backup CR absent, operator down) leaves yesterday's file newest, so verify stays green until the 25h age check fires the next night — the dead-man's-switch role no cascade could accelerate. Cascading verify off Backup completion was evaluated and rejected (Risks.D2). Documented in U5.
- **Superuser credentials in backup jobs.** Operator-run jobs use root; a compromise of the job pod is a compromise of the cluster. Accepted (operator design); no NetworkPolicy exists in `mariadb` today — the doc carries the same default-deny contingency as the PG doc (U5).
- **Restore-time data loss is up to ~24h, and the NAS holds the only copies** — identical exposure to the PG fleet until the offsite shipper exists; stated in `docs/disaster-recovery.md` (U5).
- **Share capacity** is bounded by free space plus 336h retention pruning; PVC requests are nominal (SMB-backed volumes are not pre-allocated).

#### Risks.D1. Verify-dump gap corrected to 20–40 minutes
**Decision:** The verify-vs-dump race risk states the per-app gap range (20/30/40 minutes per the U1/U3 schedule tables), not a single ≥40-minute bound.
**Why:** Only leantime has a 40-minute gap; wordpress-taegost has 30 and wordpress-dng 20. A future schedule edit validated against "≥40" would overstate the freshest-file margin two of three apps actually have.
**Source:** review agent Coherence, 2026-12-07 headless doc review (corroborated by Feasibility and Adversarial).

#### Risks.D2. Race semantics corrected; completion-cascade rejected
**Decision:** The verify-vs-dump race bullet states the real behavior — a mid-dump verify reds the same night on the partial file (`gzip -t`), rather than greening on the previous night's file — and a verify cascade triggered by Backup completion is rejected in favor of the fixed CronJob design.
**Why:** KTD8.D1's source audit showed the dump init container redirects into the final `backup.<ts>.sql.gz` path from the first byte; the earlier analysis assumed a hidden temp file and predicted a silent green on the old file. Same-night red means the cascade's main benefit (immediate wedged-dump detection) already exists, and the no-job failure mode (CR deleted, operator down) is invisible to any completion-triggered design — only the freshness check covers it. A true cascade has no native primitive anyway (needs Argo Workflows/Kueue/custom controller); a `kubectl wait` gate would cost a ServiceAccount, RBAC, and a token on deliberately credential-less read-only pods, coupled to operator-generated job names.
**Source:** research, 2026-12-08 — follow-up to the KTD8.D1 source audit, surfaced by the user's cascade question ("trigger the verification after the Backup completed / hold off on executing until the Backup is finished").

---

## System-Wide Impact

- **Unraid `Backups` share:** 3 new directories under `Backups/mariadb/`, retention-capped, small (WordPress + Leantime databases are MBs).
- **MariaDB primary:** 3 short `mariadb-dump` reads at 01:05/01:20/01:35 ET, staggered against the Postgres fleet's 01:00–04:15 window.
- **ArgoCD:** the three app Applications and the `mariadb` Application (which owns `apps/mariadb/`, gaining the verify script ConfigMap) pick up new files automatically; no Application manifest changes.
- **Pre-commit suite:** the dead-hour check grows Backup CR coverage; the repo test suite grows a fifth harness (`tests/test-mariadb-backup-verify.sh`), and staging any of the backup-script ConfigMaps or test files triggers the whole suite (U4).
- **No changes to any running application workload.**

#### Impact.D1. Postgres fleet window corrected
**Decision:** The MariaDB-primary bullet cites the Postgres fleet's full 01:00–04:15 ET window, not 01:00–01:45.
**Why:** `docs/postgres-backups.md` runs jobs across 01:00–04:15 ET; the 45-minute figure hid the fleet's 03:00–04:15 slots and would mislead future "next free slot" scheduling and any doc mirroring the figure.
**Source:** review agent Coherence, 2026-12-07 headless doc review (corroborated by Documentation).

---

## Acceptance Examples

- AE1. **Given** a healthy MariaDB cluster, **when** the 01:05/01:20/01:35 ET backups fire, **then** each app's folder holds a new `backup.*.sql.gz` and the same-night verify job at 01:45/01:50/01:55 exits 0. Covers R1, R2, R4.
- AE2. **Given** a Backup CR whose cron lands inside 02:00–02:59 ET (or lacks `timeZone`), **when** the pre-commit suite runs, **then** the dead-hour check fails or warns exactly as it would for a CronJob. Covers R6.
- AE3. **Given** a Backup CR whose `mariaDbRef.name` points at a nonexistent MariaDB, **when** it runs, **then** the Job and Backup conditions report failure visibly — no silent skip. Covers R8.
- AE4. **Given** a verify job with `MIN_DUMP_BYTES` set above the real dump size, **when** it runs, **then** it exits non-zero naming the floor — no false green. Covers R4, R8.
- AE5. **Given** a fresh dump on the share, **when** it is piped into a scratch MariaDB instance, **then** restore completes and core-table row counts match the source. Covers R8.
- AE6. **Given** a new app with a MariaDB database, **when** the process doc's new-app steps are followed, **then** three manifests (PVC, Backup CR, verify CronJob) and two schedule decisions (dump slot + verify slot) produce a working, verified backup with no script changes. Covers R5, R7.

#### AE6.D1. New-app artifact count corrected
**Decision:** AE6 counts three manifests (PVC, Backup CR, verify CronJob) and two schedule decisions (dump slot + verify slot), matching U5's new-app steps.
**Why:** The original "two manifests plus one schedule decision" mirrored the Postgres fleet's two-manifest rule and omitted the verify CronJob — an operator following AE6's count would ship an unverified backup, the exact gap this plan closes.
**Source:** review agent Coherence, 2026-12-07 headless doc review (corroborated by Adversarial).

---

## High-Level Technical Design

Per-app wiring (identical for all three apps; only names, databases, and schedules differ):

```mermaid
flowchart TB
  subgraph ns["mariadb namespace"]
    BCR["Backup &lt;app&gt;-db\nschedule.cron 01:05/01:20/01:35 ET\ntimeZone, gzip, maxRetention 336h\ndatabases: [&lt;db&gt;]"]
    OP["mariadb-operator 26.3.0\nreconciles Backup -> CronJob -> Job"]
    ROOT["Secret mariadb-root\nkey root-password"]
    PVC["PVC &lt;app&gt;-db-backups\nstorageClassName: smb-backups"]
    VCJ["CronJob &lt;app&gt;-backup-verify\n01:45/01:50/01:55 ET"]
    CM["ConfigMap mariadb-backup-verify-script\none shared, env-driven script"]
  end
  PRI["mariadb-primary:3306\n(shared cluster)"]
  UNR["Unraid Backups share\nBackups/mariadb/&lt;app&gt;-db-backups/"]
  BCR -->|watched by| OP
  OP -->|creates| CJ["operator CronJob\n(ForbidConcurrent)"]
  CJ -->|Job, auth as root via| ROOT
  CJ -->|mariadb-dump --databases &lt;db&gt; --single-transaction| PRI
  CJ -->|backup.&lt;UTC-ts&gt;.sql.gz| PVC
  PVC -->|"subDir ${ns}/${pvc-name}"| UNR
  CM -->|mounted script| VCJ
  PVC -->|mounted read-only| VCJ
  VCJ -->|"newest file: gzip -t, age; size floor opt-in"| UNR
```

Two failure surfaces, deliberately separate: the operator's job answers "did the dump pipeline exit 0" — connection, auth, missing-database, and I/O failures redden the Job. The verify job answers "is a fresh, structurally valid dump on the share" — the classes no job ever reddens: a wedged ForbidConcurrent chain, an absent Backup CR or operator, prune-everything after an operator gap, and at-rest corruption. Database content is out of scope for both — content assurance is the retention window plus restore drills (KTD4.D3).

---

## Implementation Units

### U1. Per-app Backup CRs and PVCs — 3 apps

- **Goal:** Three declarative nightly backups dumping each app's database to its own repo-managed PVC folder.
- **Requirements:** R1 (3 CRs, schedules, gzip, retention, per-DB), R2 (PVCs + app-dir placement), R3 (schema validated against deployed CRD).
- **Dependencies:** none.
- **Files:**
  - `apps/leantime/persistentvolumeclaim-leantime-db-backups.yaml`, `apps/leantime/backup-leantime-db.yaml`
  - `apps/wordpress-taegost/persistentvolumeclaim-wordpress-taegost-db-backups.yaml`, `apps/wordpress-taegost/backup-wordpress-taegost-db.yaml`
  - `apps/wordpress-dng/persistentvolumeclaim-wordpress-dng-db-backups.yaml`, `apps/wordpress-dng/backup-wordpress-dng-db.yaml`
- **Approach:** PVCs mirror the Postgres backups shape (`ReadWriteMany`, `storageClassName: smb-backups`, 10Gi nominal, `namespace: mariadb`). Backup CRs (`k8s.mariadb.com/v1alpha1`) set `mariaDbRef.name: mariadb`, `schedule.cron` per the table below, `schedule.suspend: false`, `timeZone: America/New_York`, `compression: gzip`, `maxRetention: 336h`, `databases: [<db>]`, and `storage.volume.persistentVolumeClaim.claimName: <app>-db-backups`, plus `failedJobsHistoryLimit: 3` / `successfulJobsHistoryLimit: 3` (settable on the Backup spec — source-verified at v26.3.0; inspectable failures pending Issue 90). Before writing any manifest, validate each field against the deployed CRD (`kubectl get crd backups.k8s.mariadb.com -o yaml` / `kubectl explain backup.spec --api-version=k8s.mariadb.com/v1alpha1`) — the deployed operator is 26.3.0 and upstream docs describe 26.10.2. No sync-wave annotations: everything here syncs at wave 0 and the operator re-reconciles (expect the sync-wave check's informational `NO WAVE` line for `kind: Backup` — non-blocking). PVC names are permanent API surface: the subDir template makes the PVC name the share folder name, and renaming one relocates backup history to a fresh empty folder.

  Per-app parameters (the only differences across the three):

  | App | Database | Backup CR | Schedule (ET) | Cron | Verify (ET, U3) |
  |---|---|---|---|---|---|
  | leantime | `leantime` | `leantime-db` | 01:05 | `5 1 * * *` | 01:45 |
  | wordpress-taegost | `wordpress-taegost` | `wordpress-taegost-db` | 01:20 | `20 1 * * *` | 01:50 |
  | wordpress-dng | `wordpress-dng` | `wordpress-dng-db` | 01:35 | `35 1 * * *` | 01:55 |

- **Patterns to follow:** PVC shape from `apps/arr-stack/sonarr/persistentvolumeclaim-sonarr-backups.yaml` and the Postgres backups PVCs; manifest-in-app-dir-with-explicit-namespace from `apps/leantime/database-leantime.yaml`; CRD comment style (why-annotations for future Mike) per CLAUDE.md.
- **Test scenarios:**
  - All 6 manifests pass the full pre-commit suite (`/homelab-validate`) — YAML validity, `:latest` guard, dead-hour check (now Backup-aware after U4).
  - Digest check: the 3 Backup CRs differ only in name, database, cron minute, and PVC claimName; the 3 PVCs only in name.
  - Schema check: every spec field in the manifests exists in the deployed CRD's schema (the R3 validation, re-run as a diff-time check).
  - Schedule audit: all six schedules (3 backups + 3 verifies, U3) avoid hour 2; one grep over `apps/*/backup-*-db.yaml` and `apps/*/cronjob-*-backup-verify.yaml`.
- **Verification:** Pre-commit suite green; after deploy, each Backup CR reports a generated CronJob in `mariadb` (full happy-path proof is U6).

### U2. Shared verify script ConfigMap

- **Goal:** One env-driven, read-only dump verifier implementing the floor/integrity/freshness doctrine — the compensating control for the operator's green-but-empty failure mode.
- **Requirements:** R4 (floor, gzip -t, age, non-zero exits), R5 (one shared script, env-only knobs).
- **Dependencies:** none (deployed alongside U3).
- **Files:**
  - `apps/mariadb/configmap-mariadb-backup-verify-script.yaml` (new; `namespace: mariadb`)
  - `tests/test-mariadb-backup-verify.sh` (new; harness, wired in U4)
- **Approach:** ConfigMap carries a POSIX `sh` script, run via `sh` (ConfigMap volumes mount non-executable). Env contract: `BACKUP_DIR=/backups`, `MIN_DUMP_BYTES` (default 0 = floor disabled — KTD4.D3), `MAX_DUMP_AGE_HOURS` (default 25), `TZ=America/New_York` (age math and messages). Logic: find the newest `backup.*.sql.gz` in `BACKUP_DIR` → missing or empty folder → fail naming the folder; `gzip -t` → truncated/corrupt → fail naming the file; size floor only when `MIN_DUMP_BYTES` > 0 → undersized → fail naming floor and size; age (file mtime vs now) → stale → fail naming age. Every failure exits non-zero with a one-line cause; success prints a summary line (`Verify OK: app folder file size age`). Numeric env guards reject non-numeric, negative, and leading-zero values outright (dash reads `00`/`010` as octal; see `docs/solutions/logic-errors/posix-shell-arithmetic-leading-zero-guard.md`), with one carve-out: `MIN_DUMP_BYTES` accepts a bare `0` as floor-disabled, while `MAX_DUMP_AGE_HOURS` must be positive. The script NEVER writes, prunes, or deletes — the operator owns retention. It mounts the PVC read-only (U3), which also makes accidents structurally impossible. Confirm `gzip` exists in the `mariadb:12.2.2` image during implementation; if absent, substitute the image's integrity tool and record it.
- **Patterns to follow:** Script and ConfigMap shape from `apps/postgres/configmap-db-backup-script.yaml`; harness shape from `tests/test-db-backup.sh` (self-contained POSIX sh, script extracted from the ConfigMap block scalar, stubbed binaries via PATH, one PASS line per case).
- **Test scenarios** (in `tests/test-mariadb-backup-verify.sh`):
  - Happy path: plausible file above floor, fresh → exit 0, summary line.
  - Empty folder: no `backup.*.sql.gz` → non-zero, message names the folder.
  - Truncated gzip: file cut mid-stream (still above floor) → `gzip -t` fails → non-zero.
  - Undersized: valid gzip below floor (floor set explicitly) → non-zero, message names floor and actual size.
  - Floor disabled: `MIN_DUMP_BYTES=0` with a tiny-but-valid gzip → exit 0, floor skipped (KTD4.D3 default posture).
  - Stale: valid file with mtime older than `MAX_DUMP_AGE_HOURS` → non-zero, message names the age.
  - Newest-file selection: older files present, newest is the corrupt one → fails on the newest, not the old ones.
  - Leading-zero / non-numeric `MIN_DUMP_BYTES` and `MAX_DUMP_AGE_HOURS` → rejected outright, non-zero.
  - Read-only posture: script run against a read-only mount → no write attempted anywhere in any scenario.
- **Verification:** Harness passes standalone (`bash tests/test-mariadb-backup-verify.sh`); pre-commit suite green with the ConfigMap staged.

### U3. Per-app verify CronJobs — 3 apps

- **Goal:** One verify CronJob per app, byte-identical except app-derived names, env, and schedule; mounted read-only.
- **Requirements:** R4 (post-dump verification at 01:45/01:50/01:55 ET), R5 (uniform, env-driven).
- **Dependencies:** U1 (PVCs), U2 (script ConfigMap).
- **Files:**
  - `apps/leantime/cronjob-leantime-backup-verify.yaml`, `apps/wordpress-taegost/cronjob-wordpress-taegost-backup-verify.yaml`, `apps/wordpress-dng/cronjob-wordpress-dng-backup-verify.yaml` (all `namespace: mariadb`)
- **Approach:** CronJobs follow the Postgres backup-job precedent (`apps/firefly3/cronjob-firefly3-cron.yaml` and the pg_dump fleet): `timeZone: America/New_York`, `concurrencyPolicy: Forbid`, `backoffLimit: 0`, `activeDeadlineSeconds: 900` on `jobTemplate.spec` (SMB stat/list can stall; a wedged verify must not linger), `successfulJobsHistoryLimit: 3` / `failedJobsHistoryLimit: 3` (inspectable failures pending Issue 90), `automountServiceAccountToken: false`, `seccompProfile: RuntimeDefault`, `runAsNonRoot: true`, `allowPrivilegeEscalation: false`, `capabilities.drop: [ALL]`. Container image `mariadb:12.2.2` (exact server pin; the script needs only sh + gzip + stat) — run `.claude/skills/homelab-image-audit/audit.sh --image mariadb:12.2.2 --type mariadb` before writing the securityContext and treat its output as authoritative. Mounts: U2 ConfigMap at `/scripts` (run `sh /scripts/mariadb-backup-verify.sh`), app PVC at `/backups` **readOnly: true**. Env: `TZ`, optional per-app `MIN_DUMP_BYTES`/`MAX_DUMP_AGE_HOURS` overrides (no app sets a floor initially — floor defaults to 0/disabled per KTD4.D3).
- **Patterns to follow:** `apps/firefly3/cronjob-firefly3-cron.yaml`; the pg_dump CronJobs (`apps/honcho/cronjob-honcho-db-backup.yaml`) for history limits and job bounds.
- **Test scenarios:**
  - All 3 manifests pass the pre-commit suite; schedules land at 01:45/01:50/01:55 ET, none inside 02:00–02:59.
  - Digest check: the 3 CronJobs differ only in resource names, PVC claimName, and cron minute.
  - PVC mounts are `readOnly: true` in all 3 (grep check).
  - Manual trigger of one verify job against a folder holding a real dump → exit 0, summary line (full matrix exercised in U6).
- **Verification:** Pre-commit green; one manual green verify before merge (full proofs in U6).

### U4. Dead-hour check extension and harness wiring

- **Goal:** The 02:00–02:59 ET fleet invariant is enforced for `Backup` CRs exactly as for CronJobs, and the verify script's harness runs in the pre-commit suite.
- **Requirements:** R6 (check covers Backup CRs), R5 (harness for the shared script).
- **Dependencies:** U1 (Backup CRs exist to scan), U2 (harness exists to wire).
- **Files:**
  - `.claude/skills/homelab-validate/scripts/cronjob-schedule-check.sh` (edit)
  - `tests/test-cronjob-schedule-check.sh` (edit — new cases)
  - `.githooks/pre-commit` (edit — triggers)
  - `CLAUDE.md` (edit — check table rows for the dead-hour check and the repo test suite)
- **Approach:** Extend the schedule check's shared Python checker to accept two resource shapes: `kind: CronJob` reading `spec.schedule` + `spec.timeZone` (unchanged), and `kind: Backup` reading `spec.schedule.cron` + `spec.timeZone` — identical FAIL/WARN rules (dead-hour FAIL; full-coverage hour WARN; absent `timeZone` with hour-2 WARN). Update the staged-content prefilter to trigger on `kind: Backup` as well as `kind: CronJob`, and extend the apps/ fleet scan to include Backup CRs (same rationale as CronJobs: it is a fleet invariant). Add harness cases mirroring the CronJob matrix: Backup in dead hour FAIL, hourly WARN, absent timeZone WARN, healthy pass, staged-trigger selection. In `.githooks/pre-commit`: the test-suite trigger gains `apps/mariadb/configmap-mariadb-backup-verify-script.yaml`, and the suite invocation gains `tests/test-mariadb-backup-verify.sh` (staging any backup-script ConfigMap, test, or covered check re-runs the whole suite, now five harnesses). CLAUDE.md's pre-commit table: dead-hour check row now says CronJob **and Backup** schedules; repo test suite row names the fifth harness and its coverage (verify guard matrix: missing/truncated/undersized/stale, newest-file selection, leading-zero rejection).
- **Patterns to follow:** The existing check's own structure (single shared Python program, staged-index selection, fleet scan); harness conventions in `tests/test-cronjob-schedule-check.sh`; hook trigger pattern at `.githooks/pre-commit` lines around the existing test-suite block.
- **Test scenarios:**
  - Extended harness: all new Backup-shape cases pass alongside the existing CronJob matrix (no regression).
  - Live check: staging a synthetic dead-hour Backup CR fails the check; the real U1 CRs pass.
  - Hook: staging only `configmap-mariadb-backup-verify-script.yaml` triggers all five harnesses; staging a Backup CR yaml triggers the schedule check.
- **Verification:** `bash tests/test-cronjob-schedule-check.sh` and `bash tests/test-mariadb-backup-verify.sh` green; a deliberate dead-hour Backup fixture rejected end-to-end through `.githooks/pre-commit`.

### U5. Documentation

- **Goal:** The process is documented for operators and future apps; the portability-first decision and the pattern are recorded as compounding standards.
- **Requirements:** R7 (process doc, solutions entry, runbook rewrite, DR step, cross-links).
- **Dependencies:** U1–U3 (what the docs describe), U4 (check behavior the CLAUDE.md table documents).
- **Files:**
  - `docs/mariadb-backups.md` (new — dedicated process document)
  - `docs/solutions/conventions/mariadb-nightly-logical-backup-pattern.md` (new — compounding standard, YAML frontmatter `module`/`tags`/`problem_type`)
  - `docs/mariadb-runbooks.md` (rewrite "Enabling backups (deferred)" — currently says S3-only, which is wrong: the Backup CRD supports PVC/volume storage and this cluster never talks to B2; the section becomes a pointer to the process doc)
  - `docs/disaster-recovery.md` (add a MariaDB step: nightly dumps exist on the Backups share, restore procedure pointer, ~24h RPO, NAS-is-the-only-copy caveat; mirror the Postgres note)
  - `CLAUDE.md` ("Read Before Acting" gains: MariaDB backup process → `docs/mariadb-backups.md`; Shared MariaDB section gains a backups line; Repository Structure tree gains the doc)
  - `README.md` (MariaDB/docs sections gain the link; tree gains the file)
- **Approach:** The process doc mirrors `docs/postgres-backups.md`'s shape: architecture (native Backup CRD → operator CronJob → Job, root-secret auth, PVC destinations), schedule table (all 6 jobs — 3 dumps, 3 verifies — with the +5-minute offset rationale and the dead-hour rule stated again because new-app steps are where it gets violated), Unraid layout (UTC `backup.<ts>.sql.gz` filenames — browsing reads UTC, deliberately not fought; plus the operator's `0-backup-target.txt` bookkeeping file, which persists in each folder — not a dump, never pruned, ignored by the verify glob), retention (age-based 336h vs the PG fleet's count-based 14 — semantics and the ≥14 guarantee), manual trigger (ephemeral one-shot Backup CR without `schedule`, created by hand like `kubectl create job` — GitOps governs committed manifests, not operational objects; plus the `schedule.suspend` toggle), the restore procedure (scratch-instance-first: one-off `mariadb:12.2.2` pod, emptyDir storage, backup PVC mounted read-only, `gunzip < dump | mariadb` on localhost, row-count check, delete pod — and the DR-into-rebuilt-cluster path via the operator's `Restore`/`bootstrapFrom`, with the live-cluster warning), verification layer semantics (what green means for the operator's job vs the verify job — the layer checks the backup system, not database content; content assurance is the 14-day retention window plus the U6 restore drill; the size floor is a per-app opt-in, off by default — KTD4.D3), the upgrade rule (operator chart, CRDs chart, and server image bump together; no client-image pin exists to drift), the accepted plaintext trust boundary and offsite-encryption requirement, the default-deny NetworkPolicy contingency, and step-by-step new-app guidance (copy the PVC + Backup CR pair and the verify CronJob, take the next free slot outside 02:00–02:59, add the row to the table). The solutions entry records: portability-first (logical over physical, 2026-12-02), the reconciled-into-CronJob DST gotcha (why the check covers Backups), no-floor/no-checksum operator reality and the verify-layer compensating control, UTC filenames, root-secret auth, and the version-lock upgrade rule. Both docs carry the issue's troubleshooting note: logical-path dump failures tied to `innodb_log_file_size` on the log-copy step — check that first if dumps fail.
- **Test expectation:** none — documentation; reviewed for accuracy against the shipped manifests in U6.
- **Verification:** Doc schedule table matches U1/U3 tables exactly; runbook, DR, CLAUDE.md, README links resolve; solutions frontmatter follows the category's existing shape.

### U6. Operational verification — triggers, failure proofs, test restore

- **Goal:** Execute Issue 83's acceptance: 3 dumps confirmed on the share, visible-failure proof, floor proof, documented test restore — results recorded with dates.
- **Requirements:** R1/R2 (dumps landing), R8 (proofs and record).
- **Dependencies:** U1–U3 (deployed), U5 (doc to record into).
- **Files:**
  - `docs/mariadb-backups.md` (append dated verification record)
- **Approach:** After ArgoCD syncs, trigger each backup manually with an ephemeral one-shot Backup CR (`kubectl apply` a manifest without `schedule` referencing the same PVC — operational, not committed) and confirm each `backup.*.sql.gz` on the share, independently of job logs (list the share from a one-off pod mounting the PVCs, as the PG verification did). Visible-failure proof: an ephemeral Backup CR with `mariaDbRef.name` pointing at a nonexistent MariaDB → Job fails and Backup conditions report the failure (the issue's "wrong secret ref" acceptance is impossible against this CRD — the nonexistent-ref proof is the agreed substitute). Floor-mechanism proof (the floor ships disabled — KTD4.D3; this exercises the opt-in path): manually trigger one verify Job with `MIN_DUMP_BYTES` set above the real dump size → non-zero exit naming the floor; also run one verify against an empty folder (fresh PVC) → non-zero naming the folder. Test restore: newest `wordpress-dng` dump (WordPress is the highest-value, simplest-schema target) piped into a scratch MariaDB instance — one-off `mariadb:12.2.2` pod with emptyDir storage and the backup PVC mounted read-only, `gunzip < /backups/backup.*.sql.gz | mariadb` on localhost, row-count sanity check against the live source, delete the pod. Append the dated verification record to `docs/mariadb-backups.md`; close Issue 83 with pointers.
- **Test scenarios:**
  - 3 one-shot backups complete; 3 dumps exist in their folders with plausible sizes (covers AE1's dump half).
  - Nonexistent-ref Backup fails visibly — Job Failed, Backup conditions report the error (covers AE3).
  - Floor-override verify Job exits non-zero naming the floor; empty-folder verify exits non-zero naming the folder (covers AE4).
  - Verify jobs against real dumps exit 0 with the summary line (covers AE1's verify half).
  - Restore round-trips: gunzip pipe completes, `wp_posts` (or each site's core table) row counts match the live source, scratch pod deleted (covers AE5).
- **Verification:** Issue 83's acceptance criteria demonstrably met; verification record committed; issue closed with pointers to the process doc.

---

## Sources & Research

- Issue 83 — the origin request: https://github.com/Taegost/homelab-k8s/issues/83
- mariadb-operator logical backup docs — storage types (PVC/volume), `schedule.cron`, `maxRetention`, `compression`, `databases`, one-time backups, and the load-bearing line "This resource gets reconciled into a CronJob": https://github.com/mariadb-operator/mariadb-operator/blob/main/docs/logical_backup.md
- Kubernetes CronJob docs — `spec.timeZone` semantics: https://kubernetes.io/docs/concepts/workloads/controllers/cron-jobs/#time-zones
- Deployed-CRD verification (2026-12-07): `backups.k8s.mariadb.com` schema on-cluster (chart 26.3.0) — `spec.schedule` object form, `spec.timeZone`, storage paths, no image field (derived from the MariaDB CR), no per-app secret refs (root auth via `rootPasswordSecretKeyRef`), `ForbidConcurrent` on the generated CronJob; cross-checked against upstream v26.3.0 source (`pkg/builder/batch_builder.go`, `api/v1alpha1/backup_keys.go`)
- `apps/mariadb/mariadb-mariadb.yaml` — root secret ref (`mariadb-root` / `root-password`), image pin, 2 replicas; `apps/mariadb/sealedsecret-mariadb-root.yaml`
- `apps/leantime/database-leantime.yaml`, `apps/wordpress-{taegost,dng}/database-*.yaml` — database names, app-dir placement with `namespace: mariadb`, wave -1 precedents for DB CRDs
- `docs/plans/2026-12-03-001-feat-nightly-pgdump-backups-plan.md` + `docs/postgres-backups.md` — the reference implementation: uniformity doctrine, floor/atomic-publish semantics, doc structure, verification-record format
- `.claude/skills/homelab-validate/scripts/cronjob-schedule-check.sh` — current CronJob-only selection, shared-Python structure, FAIL/WARN rules; `.githooks/pre-commit` trigger conditions
- `docs/solutions/logic-errors/posix-shell-arithmetic-leading-zero-guard.md` — the octal-guard class the verify script's env validation must reject
- Operator source audit at the deployed tag (2026-12-08, user-challenged verification of the no-verification premise): `pkg/builder/batch_builder.go` (two-container Job — `mariadb-dump` init container + `mariadb-operator backup` main container; CronJob `TimeZone` plumbed from `spec.timeZone`; podSecurityContext defaults to the mysql user/group; `backoffLimit` and job-history limits settable on the Backup spec), `cmd/backup/main.go` + `pkg/compression/backup_compressor.go` + `pkg/backup/processor.go` (post-dump flow = read target file → compress → push → prune by filename-parsed RFC3339 date; compression publishes tmp-file+rename; **no size, checksum, or restore verification anywhere**) — https://github.com/mariadb-operator/mariadb-operator/tree/v26.3.0
- `docs/mariadb-runbooks.md` "Enabling backups (deferred)" — the stale S3-only section U5 rewrites
