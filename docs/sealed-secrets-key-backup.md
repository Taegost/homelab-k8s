# SealedSecrets Master-Key Backup

Every `sealedsecret-*.yaml` in this repository is ciphertext that only the Sealed Secrets controller's private keys can decrypt. If the cluster is lost and those keys are not backed up, the entire repo — the whole GitOps DR story — restores as useless encrypted blobs. A monthly CronJob in `kube-system` exports every key generation to the Unraid `Backups` share, each export beside its sha256 checksum, retaining a configurable history as a corruption backstop.

This document covers how the mechanism works, the schedule, retention, the trust boundary, manual triggers, and the restore procedure. It implements [Issue #88](https://github.com/Taegost/homelab-k8s/issues/88) (plan: [2026-12-06-001](plans/2026-12-06-001-feat-sealed-secrets-key-backup-plan.md)). For the general Sealed Secrets workflow (creating, updating, sealing), see [sealed-secrets.md](sealed-secrets.md). For the full cluster rebuild sequence, see [disaster-recovery.md](disaster-recovery.md). The app-level summary lives in [apps/sealed-secrets-key-backup/README.md](../apps/sealed-secrets-key-backup/README.md).

---

## Architecture

One CronJob, one linear data flow:

- **CronJob:** `sealed-secrets-key-export` ([apps/sealed-secrets-key-backup/cronjob-sealed-secrets-key-export.yaml](../apps/sealed-secrets-key-backup/cronjob-sealed-secrets-key-export.yaml)), monthly on the 1st at 05:00 ET. It syncs through its own `sealed-secrets-key-backup` ArgoCD Application ([apps/manifests/sealed-secrets-key-backup.yaml](../apps/manifests/sealed-secrets-key-backup.yaml)), separate from the controller's wave -3 Application — the PVC needs the `smb-backups` StorageClass, which does not exist until smb-csi (wave -1) syncs, so hosting the workload in the controller's Application would stall the whole app-of-apps on a fresh rebuild (a Pending PVC keeps that Application Progressing and wave -2/-1 never apply). The four backup files sit at wave 0 (ArgoCD's default) — no sync-wave annotations.
- **What is exported:** every Secret in `kube-system` carrying the label `sealedsecrets.bitnami.com/sealed-secrets-key`, as a single `kubectl get secret -o yaml` `v1/List`, with each item's server-set metadata (`resourceVersion`, `uid`, `creationTimestamp`) stripped at export time so the List also applies on a fresh cluster (see [Restore procedure](#restore-procedure) step 3). The controller rotates its key pair every 30 days and **never garbage-collects old generations** (old SealedSecrets must stay decryptable), so the selector output contains every key ever created — 8 generations live at time of writing (2026-12). One export is therefore enough to decrypt every SealedSecret ever committed.
- **Script:** ConfigMap `sealed-secrets-key-export` ([apps/sealed-secrets-key-backup/configmap-sealed-secrets-key-export.yaml](../apps/sealed-secrets-key-backup/configmap-sealed-secrets-key-export.yaml)), key `sealed-secrets-key-export.sh`, mounted at `/scripts` and invoked as `sh /scripts/sealed-secrets-key-export.sh` — through `sh` because ConfigMap volumes mount files non-executable at mode 0644. Guards, in order: `MAX_EXPORTS` must be a positive integer without leading zeros (dash octal hazard); a selector matching zero secrets fails the job loudly — an empty export is a worthless backup, and a 403'd run produces the same zero output, so RBAC/auth breakage cannot pass silently; every item in the List must carry the key label (self-certification — the Role can read all `kube-system` secrets, so the script proves it archived the right ones); only then is anything published.
- **Atomic publish, order pinned:** the export never exists under its final name until it is complete. Both files are written to hidden same-directory `mktemp` temps and promoted by single renames — key first, checksum second. Every failure *exit* deletes the temps before exiting non-zero; a green job always means a complete key+checksum pair exists. (A pod *kill* — deadline fire, node reboot, OOM — runs no trap and strands the temps; the next run's startup sweep removes files older than 60 minutes, well past this seconds-long job's deadline.) Stdout carries counts and paths only, never key material (job logs persist and are readable by anyone with pod-log access in `kube-system`).
- **Checksum:** each export lands with a `main-<stamp>.key.sha256` beside it, computed and published by the same script immediately after the key — not a sidecar container or second job. The checksum names the bare basename (`sha256sum -c` format), so the pair verifies wherever the two files are copied together.
- **Identity:** a dedicated ServiceAccount/Role/RoleBinding trio, all named `sealed-secrets-key-backup` ([apps/sealed-secrets-key-backup/rbac-sealed-secrets-key-backup.yaml](../apps/sealed-secrets-key-backup/rbac-sealed-secrets-key-backup.yaml)): `get`+`list` on `secrets` in `kube-system` only — never a ClusterRole, no write verbs anywhere. The pod's automounted SA token is its only auth (no kubeconfig Secret to rot); the ServiceAccount is single-purpose and must never be bound to another workload.
- **Image:** `docker.io/alpine/kubectl:1.35.3` — exact-version-pinned and coupled to the cluster version (see [Upgrades](#upgrades-k3s-coupling)).
- **Storage:** PVC `sealed-secrets-key-backup` ([apps/sealed-secrets-key-backup/persistentvolumeclaim-sealed-secrets-key-backup.yaml](../apps/sealed-secrets-key-backup/persistentvolumeclaim-sealed-secrets-key-backup.yaml)), `smb-backups` StorageClass, RWX. The StorageClass subDir template is `${pvc.metadata.namespace}/${pvc.metadata.name}` — the resource name IS the share subdirectory, so renaming the PVC silently relocates the backup history to a fresh empty folder; treat a rename as data loss.

---

## Schedule

Monthly on the 1st at 05:00 `America/New_York` — `schedule: "0 5 1 * *"`, `timeZone: "America/New_York"` (without `timeZone` the schedule would fire in UTC). Two deliberate properties of the slot:

- **Outside 02:00–02:59 ET.** That hour does not exist on the America/New_York spring-forward night, and Kubernetes silently skips jobs scheduled inside it once a year — no error anywhere, just a missing backup. The pre-commit CronJob check hard-fails hour-2 schedules for exactly this reason.
- **Outside the 01:00–04:15 ET db-backup stagger window.** The nightly pg_dump fleet ([postgres-backups.md](postgres-backups.md)) writes to the same SMB share; 05:00 on the 1st never contends with it.

The monthly cadence matches the controller's 30-day key-rotation window — see [Staleness](#staleness).

---

## Retention

The share keeps a configurable number of most recent exports, each with its own checksum: timestamped pairs `main-<stamp>.key` + `main-<stamp>.key.sha256`, oldest pruned when a run leaves more than the configured count.

The knob is the `MAX_EXPORTS` env var on the CronJob — **default 3**. Changing it is a git edit to the CronJob manifest, never a script change. The value must be a positive integer without leading zeros; the script validates it and fails loud before doing anything.

When a run leaves more than `MAX_EXPORTS` exports, the script prunes the oldest (lexicographically smallest — the stamps are fixed-width UTC, so lexical order is chronological order) key+checksum pair. A corrupted or tampered newest export therefore has an immediate in-place fallback at restore time. Pruning runs only after the new export is fully published — a failed run never destroys the last good copy — and a first run against an empty directory publishes and prunes nothing.

---

## Share layout

Exports land on the Unraid NAS at:

```
//firebird.lan/Backups/kube-system/sealed-secrets-key-backup/
```

This is the SMB share path — the location consumers interact with; browse it from any machine mounting the share. Per successful run, two files:

```
main-<stamp>.key          the export — a v1/List of every labeled key Secret
main-<stamp>.key.sha256   its sha256 checksum, sha256sum -c format
```

`<stamp>` is UTC (`date -u +%Y%m%dT%H%M%SZ`), fixed-width and zero-padded, so lexical filename order IS chronological order. There is deliberately **no stable-name `main.key`**: the newest *verified* export is the restore source, and the timestamp records when each backup was taken.

The 1Gi PVC request is nominal only — SMB-backed volumes are not pre-allocated, each export is a few KiB of key material, and the real ceiling is the share's free space, held in check by retention.

---

## Trust boundary (accepted)

The exports are **plaintext private keys** on the Unraid `Backups` share. The share uses one shared SMB credential with `noperm`/0777 semantics, so anything that can mount any `smb-backups` volume can read or replace every export. Treat every `main-<stamp>.key` as sensitive, and `rm` retrieved copies after use.

This boundary is **accepted for the on-NAS copy** — it is the homelab's standard backup share model, the same accepted boundary as the pg_dump dumps (see "Trust boundary (accepted)" in [postgres-backups.md](postgres-backups.md)). It is NOT acceptable offsite: **any** offsite copy — the future restic/B2 shipper ([Issue #85](https://github.com/Taegost/homelab-k8s/issues/85)) — MUST be encrypted client-side before upload. The export format provides no confidentiality whatsoever.

**One location until Issue #85.** Until that offsite shipper exists, these exports live **only on the Unraid NAS** — losing the NAS along with the cluster loses the only key backups. The pg_dumps on the same share carry the identical shared-SPOF caveat ([disaster-recovery.md](disaster-recovery.md)); offsite-encrypted copies are the fix for both.

**The checksum's honest limits.** `main-<stamp>.key.sha256` detects corruption and unsophisticated tampering — a truncated transfer, a bit-flip, a clumsy edit. It does **not** detect an attacker who controls the share and rewrites both files: a checksum written by the same hand as the key proves nothing against that attacker. The offline-unseal drill ([Issue #86](https://github.com/Taegost/homelab-k8s/issues/86); step 7 of the [Restore procedure](#restore-procedure)) is **also not a whole-export tamper control**: it proves only that the one SealedSecret it samples decrypts. An attacker who appends a valid private-key Secret, removes a key generation, or substitutes another generation and recomputes the checksum passes both the checksum verify and the drill — the drill's sample still decrypts while the modified export ships a different key set to the restore. Detecting modification of the *complete* export requires an independently authenticated copy (a signature or an authenticated channel — that is [Issue #85](https://github.com/Taegost/homelab-k8s/issues/85)'s offsite shipper, where the copy must be encrypted client-side anyway). Until then: re-run the drill periodically as a **decryption proof** (it catches dead and corrupted exports), never as a tamper proof, and treat the share's 0777 trust boundary as the standing assumption.

---

## Triggering a run manually

```bash
kubectl create job --from=cronjob/sealed-secrets-key-export -n kube-system <job-name>
```

This is an operational command, like `kubectl rollout restart` — GitOps governs committed manifests, not ephemeral Job objects created by hand. The ad-hoc Job is not ArgoCD-tracked, so the `sealed-secrets-key-backup` Application's `prune` cannot remove it, and the CronJob itself is unchanged. Watch it with:

```bash
kubectl logs -n kube-system -l job-name=<job-name> -f
```

A successful run prints a summary line: `Backup OK: generations=<N> file=... checksum=... retained=<N>` — counts and paths only, never key material. Note that `concurrencyPolicy: Forbid` governs scheduled fires only; a hand-created Job bypasses it. Overlap is unrealistic for a seconds-long monthly job, and the per-run `mktemp` temp names keep even overlapping runs from colliding.

---

## Restore procedure

The full end-to-end drill (executing this against a scratch cluster) is [Issue #86](https://github.com/Taegost/homelab-k8s/issues/86); this is the procedure it will exercise. The rebuild-scenario ordering (controller deploy → key restore → ArgoCD bootstrap) is Steps 2–3 of [disaster-recovery.md](disaster-recovery.md) — do not reorder them.

1. **Retrieve.** From `//firebird.lan/Backups/kube-system/sealed-secrets-key-backup/`, copy the newest `main-<stamp>.key` **and** its `main-<stamp>.key.sha256` to a local scratch directory (never inside the repo).

2. **Verify BEFORE applying** — run beside the key file (the checksum names the bare basename, so the pair verifies wherever the two are copied together):

   ```bash
   sha256sum -c main-<stamp>.key.sha256
   ```

   A mismatch — or a missing/stale checksum — means the export is **untrusted: do not apply it.** Fall back to the next-most-recent retained export whose checksum verifies, and repeat. (A published key without a matching checksum is the designed crash-between-renames shape: the script publishes key first and checksum second, and restore never silently trusts an unverified pair.)

3. **Apply.** `kubectl apply -f main-<stamp>.key` works as-is **on a live cluster and on a fresh one**: the export script strips each item's server-set metadata (`resourceVersion`, `uid`, `creationTimestamp`) at export time, precisely so the List can be applied where the Secrets do not exist yet. An unstripped `kubectl get -o yaml` export would be unrestorable on a fresh cluster — the apply is a CREATE there, and the API server rejects a create carrying `resourceVersion` (`resourceVersion should not be set on objects to be created`). This is pinned by the metadata-strip case in [tests/test-sealed-secrets-key-export.sh](../tests/test-sealed-secrets-key-export.sh).

   - **Fresh cluster:** get the verified export into `kube-system` **before the controller first starts** — a controller that starts clean writes a NEW key, and every existing SealedSecret stays undecryptable. If the controller has already started, apply the export anyway and restart it (next bullet).
   - **Controller already running** (fresh cluster where it auto-started, or repairing a live one): apply the export, then force a restart so it loads the restored keys rather than its generated one:

     ```bash
     kubectl delete pod -n kube-system -l name=sealed-secrets-controller
     ```

4. **Verify the controller registered the restored keys** — not generated new ones:

   ```bash
   kubectl logs -n kube-system -l name=sealed-secrets-controller | grep -i key
   # Look for: "registered private key" — not "new key written"
   ```

5. **Fleet-wide check.** Every ArgoCD application must reach `Synced` / `Healthy`. Any application failing with a `SealedSecret` decryption error means a **missing key generation** — a key created after the newest retained export (see [Staleness](#staleness)). The fix is to re-seal that secret from app-held plaintext per "Updating a Sealed Secret" in [sealed-secrets.md](sealed-secrets.md) and commit.

6. **Back up the post-restore state — do not skip.** The rebuild ordering guarantees the controller generated a **new** key before the export was applied, and every step-5 re-seal was encrypted against that generated key. Until an export captures it, it exists only in-cluster — a cluster+share loss in that window makes exactly the re-sealed secrets permanently undecryptable. Trigger a manual export now instead of waiting out the monthly window (the CronJob exists by this point: the fleet-wide check means every Application has synced, `sealed-secrets-key-backup` included):

   ```bash
   kubectl create job --from=cronjob/sealed-secrets-key-export -n kube-system post-restore-key-export
   kubectl wait --for=condition=complete job/post-restore-key-export -n kube-system --timeout=300s
   ```

   **Do not declare the restore complete before the Job shows Complete.** Creating the Job is not evidence the export succeeded: with `backoffLimit: 0` a failed Job stays failed (no retry), and the monthly manual check watches the scheduled job names, not ad-hoc ones. On timeout or failure, read `kubectl logs -n kube-system -l job-name=post-restore-key-export`, fix the cause, and re-trigger under a **new** name (`kubectl create job --from=cronjob/sealed-secrets-key-export -n kube-system post-restore-key-export-2` then the same `kubectl wait` against it) — Job names are immutable, a retry cannot reuse the old one.

7. **Offline proof (no cluster needed).** Any retained export can be proven against a committed SealedSecret, entirely offline — name ONE file explicitly (a bare `sealedsecret-*.yaml` glob is an ambiguous redirect in bash wherever an app dir holds more than one):

   ```bash
   kubeseal --recovery-unseal --recovery-private-key main-<stamp>.key < apps/firefly3/sealedsecret-firefly3.yaml
   ```

   renders the plaintext `Secret`. This is a **decryption proof, not a tamper control** — see [Trust boundary (accepted)](#trust-boundary-accepted) for exactly what it does and does not catch. Re-run it periodically as the former.

8. **Clean up.** `rm` the retrieved key and checksum files once the restore is confirmed — plaintext private keys do not linger on workstations.

---

## Staleness

The SMB copy covers the keys **as of the last successful monthly run**. Keys rotated since then are in **no** backup until the next run succeeds — and the controller rotates every 30 days while the run interval is a calendar month (28–31 days), so **up to two rotations can land between successful exports**; a failed run stretches the gap by another month. After a known rotation, or any time a fresh copy matters (for example right before planned cluster work), trigger a manual run ([above](#triggering-a-run-manually)).

---

## No failure alerting (interim manual check)

The cluster has no CronJob-failure alerting ([Issue #90](https://github.com/Taegost/homelab-k8s/issues/90)) — a failing monthly job is an absent backup on paper only. By design the job does not retry (`backoffLimit: 0`): the failure must surface, and the next monthly run is the retry. Interim manual check: after each monthly window (the 1st at 05:00 ET), run `kubectl get jobs -n kube-system` and confirm the newest `sealed-secrets-key-export*` job shows `Complete` (`failedJobsHistoryLimit: 3` keeps recent failures inspectable). This check folds into Issue #90 when alerting lands.

---

## Changing the export script

The script ships in the ConfigMap `sealed-secrets-key-export` ([apps/sealed-secrets-key-backup/configmap-sealed-secrets-key-export.yaml](../apps/sealed-secrets-key-backup/configmap-sealed-secrets-key-export.yaml)). Script changes go through git review → merge → ArgoCD `selfHeal` only — never a live `kubectl edit`. The ConfigMap is deliberately **not** `immutable: true` (the repo uses no immutable ConfigMaps; an immutable one cannot be patched, turning every script update into a delete/recreate dance). Its behavior is pinned by [tests/test-sealed-secrets-key-export.sh](../tests/test-sealed-secrets-key-export.sh), which runs in the pre-commit suite whenever either backup script ConfigMap, any `tests/` harness, or either covered check script is staged.

---

## Upgrades (k3s coupling)

The job's `docker.io/alpine/kubectl:1.35.3` tag is pinned to the cluster version: **bump it in the SAME change as every k3s upgrade.** kubectl's ±1-minor skew tolerance is a safety floor, not a license to drift. The checklist, and why this coupling lives in a runbook rather than a pre-commit check, are in [cluster-upgrades.md](cluster-upgrades.md).

---

## New apps

**Nothing to do.** The key backup is cluster-global: the selector exports every labeled key Secret in `kube-system`, so any new app using SealedSecrets is covered automatically by the next monthly run. No per-app manifest, no schedule slot, no table row — unlike the per-app pg_dump backups in [postgres-backups.md](postgres-backups.md).
