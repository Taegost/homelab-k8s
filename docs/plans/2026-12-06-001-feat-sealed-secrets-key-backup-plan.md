---
title: "feat: SealedSecrets master key backup — monthly export CronJob"
type: feat
status: completed
date: 2026-12-06
deepened: 2026-12-06
---

# feat: SealedSecrets master key backup — monthly export CronJob

## Summary

Automate the monthly export of the Sealed Secrets controller's private keys to the SMB backup share: one native CronJob in `kube-system`, deployed from new files in `apps/sealed-secrets-key-backup/` (PVC + narrow-scoped RBAC + script ConfigMap + the CronJob itself), publishing each export under a UTC-timestamped filename with its sha256 checksum (both written by the same script) and retaining a configurable number of previous exports (default three) as a corruption backstop, plus the restore documentation, a dedicated backup-process doc, and a cluster-upgrade runbook (`docs/cluster-upgrades.md`) covering the kubectl image-tag coupling to k3s upgrades. Implements Issue #88; offsite shipping (#85) and the full restore drill (#86) stay out of scope.

#### Summary.D1. One CronJob, described once
**Decision:** The workload is a single CronJob; the Summary names it once and then lists where its manifests live.
**Why:** The original parenthetical ("a native CronJob … + CronJob in `apps/sealed-secrets/`") read as two different CronJobs.
**Source:** user, 2026-12-07 "Why are there two different cronjobs for this?"

#### Summary.D2. Summary lists the runbook deliverable
**Decision:** The Summary's deliverables enumeration includes the cluster-upgrade runbook (`docs/cluster-upgrades.md`, R8) alongside the restore and process docs.
**Why:** The enumeration was written before R8 (cluster-upgrade runbook) was added and omitted it — a reader scanning only the Summary would miss a whole deliverable.
**Source:** review agent coherence, 2026-12-07 — Summary deliverables list omitted the R8 runbook

---

## Problem Frame

Every SealedSecret in this repo is ciphertext that only the sealed-secrets-controller key can decrypt. If the cluster is lost and that key is not backed up, the entire repo — the whole GitOps DR story — restores as useless encrypted blobs. The controller rotates its key pair every 30 days and old keys are never garbage-collected, so a labeled export captures every generation ever created; `docs/sealed-secrets.md` already documents a manual backup command and says to re-run it after each rotation, but nothing automates that. This plan automates it on a monthly cadence that matches the rotation window.

---

## Requirements

### Backup workload

- R1. PVC, RBAC (ServiceAccount + Role + RoleBinding), and a monthly CronJob deploy via new files in `apps/sealed-secrets-key-backup/` and sync through their own wave-0 ArgoCD Application (`apps/manifests/sealed-secrets-key-backup.yaml`). (Amended by R1.D1.)

#### R1.D1. Own app directory and Application, not the controller's
**Decision:** The backup workload lives in `apps/sealed-secrets-key-backup/` with its own wave-0 ArgoCD Application — not in `apps/sealed-secrets/` under the controller's Application (`apps/manifests/sealed-secrets.yaml`, wave -3). The controller's directory and Application revert to controller-only, with a cross-reference comment pointing at the backup app.
**Why:** The backup PVC uses the `smb-backups` StorageClass, which does not exist until smb-csi syncs (wave -1) — and that StorageClass binds volumes immediately (`volumeBindingMode: Immediate`). Hosting the PVC in the controller's wave -3 Application stalls a fresh-rebuild bootstrap: the Pending PVC keeps that Application Progressing, and app-of-apps health gating never applies waves -2/-1, so smb-csi never deploys and the deadlock never resolves.
**Source:** CodeRabbit review finding on PR #94, 2026-12-07; verified real and user-approved as fix.
- R2. Each run exports all labeled key secrets to `//firebird.lan/Backups/kube-system/sealed-secrets-key-backup/` on the SMB backup share under a UTC-timestamped filename (`main-<stamp>.key`; stamps from `date -u +%Y%m%dT%H%M%SZ` are lexicographically sortable, so recency equals sort order) — non-empty, atomic (hidden temp + single rename), containing every key generation — with a matching `main-<stamp>.key.sha256` checksum written by the same script immediately after the key lands. No stable-name `main.key` exists; the newest verified export is the restore source (R7.D2 supersedes Issue #88's stable-filename wording).
- R3. The job fails loudly (non-zero exit, nothing published) when the label selector matches zero secrets — an empty export is a worthless backup, and this same guard catches RBAC/auth breakage because a 403'd export also produces zero output.
- R7. The share retains a configurable number of most recent exports (each with its own checksum): when a run leaves more than the retention count of timestamped exports, the script prunes the oldest — a corrupted or tampered newest export has an immediate in-place fallback. The retention count is a CronJob env var (default 3) — future changes are a git edit, not a script change. (Amended by R7.D2.)

#### R2.D1. SMB share notation, not local Unraid paths
**Decision:** The backup location is written as `//firebird.lan/Backups/kube-system/sealed-secrets-key-backup/`, never as the Unraid-local `/mnt/user/...` path.
**Why:** The location consumers interact with is the SMB share; the server-private mount path is an Unraid implementation detail.
**Source:** user, 2026-12-07 "Don't put the full local Unraid path, use the SMB share notation"

#### R7.D1. Retain the three previous exports
**Decision:** Each run keeps the three most recent previous exports (with their checksums) beside the current pair.
**Why:** Backstop — if one export gets corrupted, an immediate in-place fallback must exist.
**Source:** user, 2026-12-07 "this keeps the previous 3 backups, as a backstop just in case one of them gets corrupted"
**Amended by:** R7.D2 — retention count now configurable (default 3); mechanism changed from suffix rotation to timestamped prune-oldest.

#### R7.D2. Timestamped filenames, prune-oldest, configurable retention
**Decision:** Every export carries a UTC-timestamped filename (`main-<stamp>.key` + matching checksum); pruning deletes the oldest export only when the count exceeds the configured retention (CronJob env var, default 3). No stable-name `main.key`, no suffix rotation.
**Why:** Suffix rotation was unnecessary complexity and recorded nothing about when a backup was taken; the timestamp is self-describing and sortable (recency = sort order, no date arithmetic), and the configurable count avoids a future script edit. Supersedes Issue #88's stable-filename deliverable wording; amends R7.D1's fixed count.
**Source:** user, 2026-12-07 "The filename should include the datetime when it was created, and the pruning can just trim the oldest one when there are more than the designated number of backups … make the number of backups to keep configurable"

### Documentation

- R4. Restore procedure documented: verify the checksum before applying (mismatch = untrusted — do not apply; fall back to the next-most-recent retained export whose checksum verifies), apply the verified export to `kube-system` before the controller starts on a fresh cluster (or apply + restart the controller pod), then verify fleet-wide (all ArgoCD apps reach Synced; any SealedSecret decryption error means a missing key generation), plus the offline proof `kubeseal --recovery-unseal --recovery-private-key main-<stamp>.key < any-sealedsecret.yaml`. The full drill stays in #86.
- R5. Dedicated process doc (schedule, what is exported, retention, trust boundary, restore, and guidance that new apps need no action — the key backup covers all SealedSecrets globally) and a CLAUDE.md "Read Before Acting" pointer. The doc states the staleness reality: the SMB copy covers keys as of the last monthly run; keys rotated since then are not in any backup until the next run succeeds — monthly cadence bounds the exposure window to one rotation cycle.
- R6. No new external dependencies — the automated offsite copy is #85's job, where it must ride encrypted. Bound by KTDs.D1 (no Bitwarden references anywhere in this plan, user directive).
- R8. A cluster-upgrade runbook exists (`docs/cluster-upgrades.md`, new — no k3s upgrade instructions exist anywhere in the repo today): node-by-node k3s upgrade procedure per the official docs, plus the checklist of git artifacts coupled to the cluster version — the `alpine/kubectl` tag in `cronjob-sealed-secrets-key-export.yaml` must be bumped in the same change (KTD1.D1) — with a CLAUDE.md "Read Before Acting" bullet so any upgrade work routes through the runbook first.

#### R5.D1. No compounding-entry deliverable
**Decision:** The plan delivers the process doc and CLAUDE.md pointer only; no `docs/solutions/` entry is created or referenced.
**Why:** Compounding entries are handled by a completely separate process after implementation lands, not as a plan deliverable.
**Source:** user, 2026-12-07 "Don't mention compounding entries, they are handled by a completely different process"

---

## Key Technical Decisions

- **Image: `docker.io/alpine/kubectl:1.35.3`, version-pinned.** A shell-capable image is a hard requirement — the guard script and the atomic temp+rename logic need `/bin/sh`, and kubectl cannot redirect stdout to a file without one. The official `registry.k8s.io/kubectl:v1.35.3` was drafted first but is a distroless go-runner (layer-verified: no shell anywhere in the image) — a container from it fails at `exec` and, with no CronJob-failure alerting in this cluster, would fail silently every month. `bitnami/kubectl` publishes only `latest` + digest tags since the 2025 catalog change (`:latest` is banned by the pre-commit guard) and `bitnamilegacy/kubectl` is frozen at 1.33.4, two minors out of kubectl skew. `alpine/kubectl:1.35.3` (Alpine base + official kubectl binary, existence verified) matches the cluster exactly (v1.35.3+k3s1). It is a third-party Docker Hub image — accepted explicitly, mitigated by the exact-version pin, a single-purpose pod that lives seconds, non-root, all capabilities dropped. The pin is coupled to the cluster: bump this tag in the same change as every k3s upgrade — kubectl's ±1-minor skew tolerance is a safety floor, not a license to drift (amended by KTD1.D1, KTD1.D2).
- **Script ships in a ConfigMap, not inline in the CronJob.** Mirrors the repo-canonical backup pattern (`docs/solutions/conventions/cnpg-nightly-logical-backup-pattern.md`, the repo's pg_dump CronJobs). Keeps guards and atomic-write logic readable and commentable per repo comment standards; ConfigMap volumes mount at 0644 so the container invokes it with `sh /scripts/<name>`. Deliberately not `immutable: true` (the repo uses none; immutable ConfigMaps cannot be patched, turning every script update into a delete/recreate dance) — script changes go through git review + ArgoCD selfHeal only.
- **Integrity checksum per export (`main-<stamp>.key.sha256`), written by the export script itself — not a sidecar container or second job.** The share is world-writable (0777 mount modes); an altered export adopted at restore time is a persistence vector. The script computes the sha256 and publishes it immediately after the key's atomic rename, same atomic pattern, key first and checksum second — a crash between the two leaves a stale or missing checksum, which restore treats as untrusted rather than silently trusting the key. Honest limit: this detects corruption and unsophisticated tampering, not an attacker who controls the share and rewrites both files — and the #86 offline-unseal drill is NOT a whole-export control either (it proves only that the sampled SealedSecret decrypts; append/remove-generation tampering with a recomputed checksum passes it). Whole-export integrity requires an independently authenticated copy — #85's scope. The process doc states this limitation and frames the drill as a decryption proof only. (Amended by KTD3.D1.)
- **In-cluster ServiceAccount token auth, no kubeconfig secret.** kubectl uses the pod's auto-mounted SA token plus injected `KUBERNETES_SERVICE_HOST`/`PORT` env vars. This is the repo's first hand-authored CronJob that calls the API — every existing CronJob sets `automountServiceAccountToken: false`, though operator controllers (cert-manager et al.) also carry automounted tokens — so the manifest sets `automountServiceAccountToken: true` with a comment explaining the deliberate deviation. A missing RoleBinding fails fast with `Forbidden`. Single container, no sidecars; the manifest comments that ephemeral debug containers must not be attached to these pods (they would share the token).
- **Dedicated narrow-scoped RBAC, not the controller's Role.** The existing `sealed-secrets-key-admin` Role (in `apps/sealed-secrets/sealed-secrets-controller.yaml`) grants `create`+`list` but no `get`, and is bound to the controller SA. New separate ServiceAccount `sealed-secrets-key-backup` + Role + RoleBinding in one multi-doc file, scoped as tightly as Kubernetes RBAC allows: a namespaced Role in `kube-system` (never a ClusterRole), verbs `get`+`list` only (no watch, no create, no write), resource `secrets` — the pod reads secrets in `kube-system` and nowhere else in the cluster, and writes nothing anywhere. Label selectors cannot be RBAC-scoped, so within `kube-system` the Role necessarily covers all secrets, not just labeled key secrets; that namespace-local read is the accepted blast radius for a seconds-long monthly pod, per the issue's settled design. The SA is single-purpose and must not be bound to any other workload (commented in the RBAC file). (Amended by KTD5.D1.)
- **Pod security: non-root, drop ALL, no fsGroup.** The `smb-backups` StorageClass mounts with `noperm`, `file_mode=0777`, `dir_mode=0777` — any UID can write, so no fsGroup (that is a Longhorn fix and a no-op for CIFS). Alpine images default to root, so set an explicit `runAsUser` + `runAsNonRoot: true`, `capabilities: drop: [ALL]`, `allowPrivilegeEscalation: false`, `seccompProfile: RuntimeDefault`, matching the db-backup pods. Run `.claude/skills/homelab-image-audit/audit.sh` against `alpine/kubectl:1.35.3` before writing the securityContext (no KB entry covers kubectl images yet — root-generic guidance applies). With `readOnlyRootFilesystem: true`, kubectl's API-discovery cache needs a writable `$HOME/.kube/cache` — mount an emptyDir at `/tmp` and set `HOME=/tmp` (same pattern the sealed-secrets-controller manifest already uses).
- **Schedule `0 5 1 * *`, `timeZone: "America/New_York"`.** Monthly on the 1st at 05:00 ET: outside the 02:00–02:59 ET DST dead hour (the pre-commit CronJob check hard-fails hour-2 schedules) and outside the 01:00–04:15 ET db-backup stagger window, so no SMB share contention.
- **Job bounds follow the backup-CronJob convention.** `concurrencyPolicy: Forbid`, `backoffLimit: 0` (a failed export must surface, not retry-loop), `activeDeadlineSeconds` on `jobTemplate.spec` (CronJobSpec has no such field — misplaced values are silently pruned), `restartPolicy: Never`, history limits 3/3.
- **Plaintext key on the backup share is an accepted risk (user-confirmed, 2026-12-06).** Mirrors the pg-backup trust-boundary wording: accepted on-NAS, forbidden offsite — any future offsite copy (#85's restic/B2 path) must be encrypted client-side before upload. The export contains private keys; treat every `main-<stamp>.key` as sensitive.
- **No new-app guidance burden.** The key backup is cluster-global: new apps using SealedSecrets are covered automatically, which the process doc states explicitly (the issue's "guidance for new applications" acceptance point).

#### KTD1.D1. Image pin is coupled to k3s upgrades
**Decision:** The `alpine/kubectl` tag is bumped in the same change as every k3s cluster upgrade, and the process doc says so.
**Why:** Nothing enforces tag freshness (no pre-commit analog of the Postgres version-pin check exists for this); documenting the coupling at the decision site guards against silent drift.
**Source:** user, 2026-12-07 "when we update the version of k3s in cluster, we also need to update this pin"

#### KTD1.D2. Upgrade coupling lives in a runbook, not just the process doc
**Decision:** The k3s-coupling standard is additionally documented in a new cluster-upgrade runbook (`docs/cluster-upgrades.md`, R8) with a CLAUDE.md routing bullet.
**Why:** No k3s upgrade instructions existed anywhere in the repo — an operator mid-upgrade would never open the backup-process doc where the note lived. Unlike the Postgres version pin, this coupling cannot be pre-commit-enforced (the k3s version is not in git, so a check has nothing to compare against); the runbook plus CLAUDE.md routing is the practical guard.
**Source:** user, 2026-12-07 "the cluster upgrade instructions (if they exist) are documented, or created if not"

#### KTD2.D1. No pg_dump CronJob count
**Decision:** Refer to "the repo's pg_dump CronJobs" without stating a count.
**Why:** The count is subject to change without notice; a hardcoded number goes stale silently.
**Source:** user, 2026-12-07 "Remove the number of pg_dump CronJobs. That number is subject to change without notice"

#### KTD3.D1. Checksum is in-script, not a sidecar
**Decision:** The per-export checksum (`main-<stamp>.key.sha256`) is computed and published by the export script itself, immediately after the key file lands — no sidecar container, no second job.
**Amended by:** R7.D2 — checksum filename carries the export's timestamp stem.
**Why:** "Sidecar" read as a second container; the checksum is one more atomic write in the same script, created immediately after the main file is written.
**Source:** user, 2026-12-07 "Why is this a sidecar? It should be part of the script to create the key immediately after the main file is written"

#### KTD4.D1. "First" claim scoped to hand-authored CronJobs
**Decision:** The SA-token KTD claims "first hand-authored CronJob that calls the API", noting that operator controllers (cert-manager et al.) also carry automounted tokens — not "first API-calling workload".
**Why:** cert-manager's controllers already run `automountServiceAccountToken: true` (apps/cert-manager.yaml lines 12423/12437/12451); the broader claim would mislead a token-exposure audit into stopping at this one job.
**Source:** user, 2026-12-07 approved review agent adversarial's proposal

#### KTD5.D1. RBAC scope stated explicitly
**Decision:** The backup RBAC is a namespaced Role in `kube-system` — `get`+`list` on `secrets` only, no ClusterRole, dedicated single-purpose ServiceAccount — narrow as Kubernetes RBAC allows.
**Why:** The original wording left unclear whether the Role reads one namespace or every secret in the cluster; the user requires narrow scoping.
**Source:** user, 2026-12-07 "Is this using a narrow-scoped SA/role …? It needs to be narrowly scoped"

#### KTDs.D1. No Bitwarden references in this plan
**Decision:** All Bitwarden references are removed from the plan; checksum-mismatch recovery falls back to the retained previous exports (R7), and the staleness statement names no manual copy.
**Why:** Bitwarden has nothing to do with this plan — the user removed it from scope entirely. The only remaining mentions are this entry, the R6 pointer, and the U2 no-reintroduction check, which exist to keep it out.
**Source:** user, 2026-12-07 "Bitwarden has absolutely nothing to do with this plan and all references to it should be removed from the entire plan"

---

## Scope Boundaries

### Deferred to Follow-Up Work

- Offsite shipping of the key backup (#85 — restic/B2 shipper; adds offsite history/retention via snapshots on top of the job's local three-export retention).
- The full restore drill (#86) — this plan documents the procedure and the offline unseal proof; it does not execute a drill.
- CronJob-failure alerting — cluster-wide gap shared with the db-backup jobs (Issue #90); the process doc carries the interim manual check.
- `docs/solutions/base-images-kubectl.md` KB entry — the capability pre-commit check only inspects Deployments, so it is not needed to land this; worth adding if more kubectl workloads appear.

---

## Risks & Dependencies

- **Plaintext private keys on the SMB share.** Accepted by the user; mitigated by Unraid share ACLs and by requiring encryption for any offsite copy. Restores must `rm` the retrieved export after use (`docs/disaster-recovery.md` Step 3 already carries this instruction for the manual copy — keep it consistent).
- **Tampered or corrupted export at restore time.** The 0777 share means anything with share access can read or replace the export; a substituted key adopted at DR is a persistence vector. Mitigated by the checksum file + restore-time verification + the retained previous exports (R7, configurable count) as fallback. Honest limit: neither the checksum nor the #86 offline-unseal drill is a whole-export tamper control — the checksum is written by the same hand as the key, and the drill proves only that the SAMPLED SealedSecret decrypts (an attacker who appends or removes key generations and rewrites the checksum passes both). Detecting modification of the complete export requires an independently authenticated copy (signature or authenticated channel — #85's scope, where the copy must be encrypted client-side anyway); until then the drill remains worth re-running as a decryption proof, not a tamper proof.
- **No CronJob-failure alerting exists.** A monthly failing job is an absent backup on paper only. Interim mitigation: the process doc names the manual check (`kubectl get jobs -n kube-system` after each monthly window) and U3 verifies the first runs; permanent fix is Issue #90's alerting.
- **kubectl/k8s version drift.** kubectl tolerates ±1 minor of skew, so the pinned tag survives one cluster minor bump, but nothing enforces keeping it current — no pre-commit analog of the Postgres version-pin check exists for this (the k3s version is not in git, so a check has nothing to compare against; the R8 runbook + CLAUDE.md routing is the practical guard). Operational note in the process doc and the cluster-upgrade runbook: bump the image tag alongside k3s upgrades.
- **`readOnlyRootFilesystem` vs kubectl discovery cache.** If kubectl cannot write `$HOME/.kube/cache` it fails after discovery; the emptyDir + `HOME=/tmp` setup covers it — verify on first manual trigger (U3).
- **ArgoCD prune semantics.** The `sealed-secrets` Application runs `prune: true, selfHeal: true` against the directory — deleting any of these files later deletes the live resource. Every file carries an explicit `namespace: kube-system`.
- **Dependencies (all verified present):** `smb-creds` Secret in `kube-system` (SMB CSI provisioning), the sealed-secrets controller 0.36.6 with labeled key secrets (8 generations live today), and the `smb-backups` StorageClass with dynamic subDir templating.

---

## High-Level Technical Design

One job, one linear data flow, one trust boundary:

```mermaid
flowchart TB
  CJ["CronJob sealed-secrets-key-export<br/>(monthly 05:00 ET, kube-system)"] -->|"SA token (get+list secrets)"| API["kube-apiserver"]
  API -->|"labeled key secrets, all generations"| TMP["hidden temp file<br/>(same dir, mktemp-style)"]
  TMP -->|"single rename only on success"| KEY["main-<stamp>.key on smb-backups PVC"]
  KEY -->|"script computes sha256 immediately after"| CK["main-<stamp>.key.sha256<br/>(same atomic pattern)"]
  KEY -.->|"prune oldest over retention N"| ROT["timestamped history<br/>main-<stamp>.key × N<br/>(N configurable, default 3)"]
  KEY --> NAS["//firebird.lan/Backups/kube-system/<br/>sealed-secrets-key-backup/ (SMB share)"]
  NAS -.->|"#85: restic/B2 — MUST encrypt client-side"| OFF["Offsite copy"]
  style NAS fill:#f9f,stroke:#333
```

Zero matched secrets → delete temp, exit non-zero, publish nothing. The pink node is the accepted plaintext trust boundary.

---

## Implementation Units

### U1. Backup workload manifests

- **Goal:** The monthly export workload exists in git: PVC, RBAC, script ConfigMap, and CronJob in `apps/sealed-secrets-key-backup/`.
- **Requirements:** R1 (workload deployed via apps/sealed-secrets-key-backup/ and its own Application), R2 (non-empty atomic export of all generations + checksum), R3 (loud zero-match failure), R6 (no new external dependencies).
- **Files (all new, all `namespace: kube-system`, all wave 0 — no sync-wave annotations needed):**
  - `apps/sealed-secrets-key-backup/persistentvolumeclaim-sealed-secrets-key-backup.yaml` — `smb-backups` StorageClass, RWX, 1Gi (nominal; real ceiling is share free space). Resource name must be exactly `sealed-secrets-key-backup` — it names the subdirectory on the Backups share per the StorageClass `subDir` template. Copy the header-comment structure from `apps/firefly3/persistentvolumeclaim-firefly3-db-backups.yaml` (nominal-size note, `reclaimPolicy: Retain` note) — but write the location line per R2.D1's SMB share notation: that file's own location line uses the Unraid-local `/mnt/user/...` path and must not be imitated.
  - `apps/sealed-secrets-key-backup/rbac-sealed-secrets-key-backup.yaml` — one multi-doc file (controller-manifest precedent: `apps/sealed-secrets/sealed-secrets-controller.yaml`): ServiceAccount `sealed-secrets-key-backup`, Role granting `get`+`list` on `secrets` in `kube-system` only, RoleBinding. Comment the accepted blast radius (label selectors cannot be RBAC-scoped) and the single-purpose-SA rule.
  - `apps/sealed-secrets-key-backup/configmap-sealed-secrets-key-export.yaml` — the export script, invoked as `sh /scripts/sealed-secrets-key-export.sh` (ConfigMap volumes mount 0644 — not executable).
  - `apps/sealed-secrets-key-backup/cronjob-sealed-secrets-key-export.yaml` — `schedule: "0 5 1 * *"`, `timeZone: "America/New_York"`, bounds and securityContext per the KTDs; mounts the PVC at the export directory and the ConfigMap at `/scripts`.
  - `tests/test-sealed-secrets-key-export.sh` (new — repo test harness, not a cluster resource, so the namespace/wave header above does not apply) — executable harness for the export script following `tests/test-db-backup.sh`: zero-match stub, 403-shaped stub, label-missing self-cert failure, prune matrix (five runs at retention 3 — count stays 3, oldest pruned, key renamed before checksum), error paths publish nothing. Registered in `.githooks/pre-commit` as a suite trigger.
- **Approach:** Script logic (directional, not spec): query `kubectl get secret -n kube-system -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml`; verify at least one Secret matched (an unmatched selector still exits 0 with an empty List — check the returned item count, not the exit code); self-certify — every item in the List carries the key label or the job fails without publishing (guards a future reviewed-but-mistaken edit that drops the selector, given the Role can read all kube-system secrets); write key and checksum to hidden same-directory temps created `mktemp`-style; once the new export is fully written and validated, promote the temps with single renames to their timestamped final names (stamp from `date -u +%Y%m%dT%H%M%SZ`), key first and checksum second, then prune — if the directory holds more than the retention count of exports, delete the oldest (lexicographically smallest) key+checksum pair until at count (R7) — so a failed run never destroys the last good copy and a first run against an empty directory simply publishes; delete temps on every failure path before exiting non-zero. Stdout carries counts and paths only — never key material (job logs persist and are readable by anyone with pod-log access in kube-system). Use no date arithmetic anywhere — timestamps are sortable strings and pruning is a lexicographic sort, which sidesteps the POSIX leading-zero octal class entirely (see `docs/solutions/logic-errors/posix-shell-arithmetic-leading-zero-guard.md`). Do not reuse `$$` for temp names — the script runs as container PID 1.
- **Execution note:** Run `homelab-image-audit/audit.sh --image alpine/kubectl:1.35.3` before writing the securityContext, and verify the image's shell, entrypoint, and default USER from its Dockerfile or layer listing — the audit script does not check shell presence, and a distroless image was almost chosen here precisely because nothing in the toolchain flags it.
- **Patterns to follow:** `apps/honcho/cronjob-honcho-db-backup.yaml` (full working pod spec: bounds, seccomp, non-root, drop ALL, PVC mount) and `docs/solutions/conventions/cnpg-nightly-logical-backup-pattern.md` (atomic publish, job bounds, `activeDeadlineSeconds` placement).
- **Test scenarios:**
  - Pre-commit suite passes with all four files staged (CronJob schedule check re-validates the whole fleet — expected noise, must stay green).
  - Script review: zero-match guard checks item count (not exit code); the label self-certification assertion exists; every failure path removes both temps before exiting non-zero; checksum is renamed after the key; pruning happens only after the new export validates and only when the export count exceeds retention (first run against an empty directory publishes and prunes nothing).
  - Log review: script prints counts and paths only — no key material can reach stdout.
  - Executable harness: `tests/test-sealed-secrets-key-export.sh` passes — zero-match stub fails without publishing, 403-shaped stub fails identically, label-missing self-cert fails, the five-run prune matrix holds the count at retention with key-before-checksum ordering, and error paths leave no published files.
  - Manifest review: every resource sets `namespace: kube-system`; CronJob carries `timeZone`; `activeDeadlineSeconds` sits on `jobTemplate.spec`.
- **Verification:** Files exist in git, pre-commit passes; live behavior verified in U3.

#### U1.D1. PVC header cites structure only, not the example's path notation
**Decision:** The U1 PVC instruction cites the firefly3 backup PVC for header-comment structure only; the location line follows R2.D1's SMB share notation, and the instruction says so explicitly (that file's own location line uses the Unraid-local `/mnt/user/...` path).
**Why:** The instruction previously claimed the firefly3 header used SMB notation — it does not, so an implementer copying the precedent would reproduce the forbidden notation and violate R2.D1.
**Source:** user, 2026-12-07 approved review agent feasibility's proposal (coherence, documentation concur)

#### U1.D2. Executable test harness for the export script
**Decision:** The export script ships with `tests/test-sealed-secrets-key-export.sh`, registered in `.githooks/pre-commit` so staging any `tests/` harness re-runs the suite with it.
**Why:** Review-only verification expires the moment the script is edited post-landing; the repo's guard-script convention (tests/test-db-backup.sh in the pre-commit suite) catches those regressions before they reach the monthly prod run.
**Source:** user, 2026-12-07 approved review agent test-documentation's proposal

### U2. Documentation set

- **Goal:** Restore procedure, process doc, cluster-upgrade runbook, and cross-references all exist and stay consistent with existing docs.
- **Requirements:** R4 (restore documentation with checksum gate, fallback to retained exports, fleet-wide verification, and offline proof), R5 (process doc + CLAUDE.md pointer + staleness statement), R8 (cluster-upgrade runbook + CLAUDE.md routing bullet). Bound by KTDs.D1 (no Bitwarden references, plan-wide) and R5.D1 (no compounding entry).
- **Dependencies:** U1 (backup workload manifests) — docs describe the files it creates.
- **Files:**
  - `apps/sealed-secrets-key-backup/README.md` (new) — short: what the app deploys, and the restore section from R4 (verify checksum; on mismatch fall back to the next-most-recent export that verifies; apply the newest verified export before the controller starts on a fresh cluster, or apply + `kubectl delete pod -n kube-system -l name=sealed-secrets-controller`; verify logs show "registered private key"; then the fleet-wide check — all ArgoCD apps reach Synced, any SealedSecret decryption error means a missing key generation → re-seal from app-held plaintext). Cross-reference `docs/disaster-recovery.md` Step 3 rather than restating the sequence.
  - `docs/sealed-secrets-key-backup.md` (new) — model on `docs/postgres-backups.md`: architecture, schedule, retention (timestamped export history, configurable count, default 3), share layout in SMB notation, trust boundary (accepted) section with the pg-pattern wording plus the checksum's honest limits, triggering manually, restore procedure, staleness statement (keys rotated since the last monthly run are not in any backup until the next run succeeds), no-alerting note with the interim manual check (`kubectl get jobs -n kube-system` after each monthly window; folds into #90), script-changes-only-via-git note, periodic drill re-run recommendation, upgrade note (bump the kubectl tag with k3s upgrades), and the new-app guidance (covered automatically — no action needed). The export strips each item's server-set metadata (`resourceVersion`/`uid`/`creationTimestamp`) at write time so `kubectl apply -f main-<stamp>.key` works on a fresh cluster too — an unstripped List is a CREATE there and the API server rejects a create carrying `resourceVersion`.
  - `CLAUDE.md` (edit) — add to "Read Before Acting" after the secrets-workflow bullet: `- **SealedSecrets key backup process (schedule, export, restore)** → `docs/sealed-secrets-key-backup.md``, and a cluster-upgrade bullet: `- **Cluster / k3s upgrades (procedure + version-coupled pins)** → `docs/cluster-upgrades.md``.
  - `docs/cluster-upgrades.md` (new) — the runbook R8 requires: node-by-node k3s upgrade procedure per the official k3s docs (link, don't restate), and the version-coupled-artifact checklist seeded with the one known coupling — bump the `alpine/kubectl` tag in `apps/sealed-secrets-key-backup/cronjob-sealed-secrets-key-export.yaml` in the same change (KTD1.D1) — noting why it cannot be pre-commit-enforced (k3s version not in git) and that the CNPG `imageName` ↔ pg_dump pin is the enforced example of the same pattern. Further coupled artifacts get appended as they appear.
  - `docs/sealed-secrets.md` (edit) — "Backing Up the Private Key" gains a pointer to the automated monthly job (that doc's existing content is out of scope here; this plan only adds the pointer).
  - `docs/disaster-recovery.md` (edit) — add the SMB copy (timestamped export history, configurable retention) to the key locations, and make it Step 3's restore source: retrieve the newest export, verify its sha256 first, fall back to the next-most-recent export whose checksum verifies on mismatch (R7; worded without naming any vault product, per KTDs.D1); do not alter the Step 2–3 ordering.
- **Patterns to follow:** `docs/postgres-backups.md` structure and trust-boundary language.
- **Test scenarios:**
  - `Test expectation: none — documentation only.` Verify by reading: internal links resolve, DR ordering not contradicted, no Bitwarden references introduced, and both new docs cross-reference the issue and each other.
- **Verification:** Every file above exists with the cross-references named.

### U3. Deploy and verify

- **Goal:** The workload is live and provably correct; issue acceptance boxes for the deployed state can be checked.
- **Requirements:** R1 (ArgoCD synced), R2 (export lands non-empty with all generations + checksum), R3 (loud failure confirmed as designed).
- **Dependencies:** U1 (backup workload manifests), U2 (documentation set).
- **Approach:** Let ArgoCD sync the `sealed-secrets` Application (no `kubectl apply` — repo rule), then trigger once manually via `kubectl create job --from=cronjob/sealed-secrets-key-export -n kube-system <job-name>` (ad-hoc Job, not ArgoCD-tracked, safe from prune).
- **Test scenarios:**
  - Happy path: manual trigger reaches Running and completes (container starts — a shell-less image would have failed exactly here); a `main-<stamp>.key` exists under `//firebird.lan/Backups/kube-system/sealed-secrets-key-backup/`, is non-empty, and contains one Secret document per key generation (controller never GCs old keys — 8 generations live today); its `main-<stamp>.key.sha256` exists and matches the key.
  - Retention: trigger the manual Job a second time — a second timestamped export appears (its checksum alongside) and, at default retention 3, nothing is pruned; keep triggering until a fifth run prunes the oldest.
  - Checksum gate (scratch copy, share untouched): copy the newest export aside, corrupt one byte, run the documented verify (`sha256sum -c`) — it reports the mismatch; confirm the documented fallback selects the next-most-recent verified export; delete the scratch copy.
  - Offline proof: `kubeseal --recovery-unseal --recovery-private-key main-<stamp>.key < apps/firefly3/sealedsecret-firefly3.yaml` renders a plaintext Secret — name one file explicitly; a bare `sealedsecret-*.yaml` glob is an ambiguous redirect in bash wherever an app dir holds more than one (e.g. `apps/plane`, `apps/firefly3`).
  - Failure path (by inspection, not by breaking prod): zero-match guard logic reviewed in U1; note that RBAC breakage degrades to the same zero-output hard-fail, so auth problems cannot pass silently.
  - Schedule: check `kubectl get cronjob sealed-secrets-key-export -n kube-system -o jsonpath='{.spec.schedule} {.spec.timeZone}'` — must read `0 5 1 * * America/New_York` (hour 5, outside the 02:00–02:59 ET dead hour). `kubectl describe` shows the schedule expression and last-fire time but NOT the next fire time, so assert on the spec fields, not on describe's output.
- **Verification:** All scenarios above pass; note results on Issue #88.

#### U3.D1. Checksum-mismatch gate exercised on a scratch copy
**Decision:** U3 includes a scratch-copy scenario that corrupts a copy of the newest export, runs the documented sha256 verify (expect mismatch reported), and confirms the documented fallback selects the next-most-recent verified export — the live share is never touched.
**Why:** R4's checksum gate and R7's fallback are the restore trust boundary; U3 verified the happy path and retention but never exercised the mismatch path, whose first real execution would otherwise be during an actual DR.
**Source:** user, 2026-12-07 approved review agent test-documentation's proposal

---

## Sources & Research

- Issue #88 body — settled design, verified environment facts, acceptance criteria.
- `apps/sealed-secrets/sealed-secrets-controller.yaml` — controller 0.36.6, existing RBAC shape, wave-0 default, readOnlyRootFilesystem + emptyDir `/tmp` precedent.
- `apps/manifests/sealed-secrets.yaml` — directory-targeted ArgoCD Application, `prune: true, selfHeal: true`.
- `apps/honcho/cronjob-honcho-db-backup.yaml` + `docs/solutions/conventions/cnpg-nightly-logical-backup-pattern.md` — the backup-CronJob convention this plan mirrors.
- `docs/solutions/conventions/smb-iocharset-utf8-mount-standard.md` — `noperm`/0777 mount semantics (why no fsGroup, any UID writes).
- `docs/sealed-secrets.md` ("Backing Up the Private Key", "Restoring…", "Key Rotation") and `docs/disaster-recovery.md` Steps 2–3 — existing manual procedure this automates; restore ordering the new docs must not contradict.
- Live checks (2026-12-06): cluster `v1.35.3+k3s1`; Docker Hub `bitnami/kubectl` tag API (no version tags), `bitnamilegacy/kubectl` (frozen 1.33.4); `registry.k8s.io/kubectl:v1.35.3` manifest + image config (`User: 0`, entrypoint `/bin/kubectl`).
- Security deepening pass (2026-12-06): layer inspection of `registry.k8s.io/kubectl` (distroless go-runner — no shell, the image-KTD driver); `alpine/kubectl:1.35.3` existence verified; live cluster holds 8 labeled key generations; `kubectl apply` of an export-shaped manifest verified via server dry-run.
