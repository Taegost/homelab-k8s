# Sealed Secrets master-key backup

One ArgoCD Application — [`apps/manifests/sealed-secrets-key-backup.yaml`](../manifests/sealed-secrets-key-backup.yaml), wave 0 (the default; it only needs to order after smb-csi at -1), `prune: true, selfHeal: true` — points at this directory and deploys the monthly master-key backup workload:

- `persistentvolumeclaim-sealed-secrets-key-backup.yaml` — `smb-backups` PVC for the key exports; the resource name IS the share subdirectory, so renaming it relocates the backup history
- `rbac-sealed-secrets-key-backup.yaml` — ServiceAccount/Role/RoleBinding for the export job: `get`+`list` on secrets in `kube-system` only, single-purpose identity
- `configmap-sealed-secrets-key-export.yaml` — the export script (invoked via `sh`; changes via git only)
- `cronjob-sealed-secrets-key-export.yaml` — the monthly master-key export (`0 5 1 * *`, `America/New_York`, `MAX_EXPORTS=3`)

Why this is its own Application and not part of the controller's ([`apps/manifests/sealed-secrets.yaml`](../manifests/sealed-secrets.yaml), wave -3): the PVC needs the `smb-backups` StorageClass, which does not exist until smb-csi (wave -1) syncs. A Pending PVC inside the wave -3 Application keeps that Application Progressing, and the app-of-apps would stall before smb-csi ever applies — a full-rebuild deadlock. See the Application manifest's header for the full rationale.

The controller itself ([`sealed-secrets-controller.yaml`](../sealed-secrets/sealed-secrets-controller.yaml)) is NOT deployed from here.

Operator documentation — schedule, retention, trust boundary, manual trigger, full-length restore procedure: [`docs/sealed-secrets-key-backup.md`](../../docs/sealed-secrets-key-backup.md). General Sealed Secrets workflow (sealing, updating, rotation): [`docs/sealed-secrets.md`](../../docs/sealed-secrets.md).

## Restoring the keys (summary)

Condensed — the full-length procedure (including the offline `kubeseal --recovery-unseal` proof and the crash-between-renames rationale) is [`docs/sealed-secrets-key-backup.md`](../../docs/sealed-secrets-key-backup.md); the full rebuild sequence is [Step 3 of `docs/disaster-recovery.md`](../../docs/disaster-recovery.md). Do not reorder the rebuild steps.

1. Retrieve the newest `main-<stamp>.key` **and** its `main-<stamp>.key.sha256` from `//firebird.lan/Backups/kube-system/sealed-secrets-key-backup/`.
2. **Verify the checksum BEFORE applying** (`sha256sum -c main-<stamp>.key.sha256`, run beside the key file). A mismatch means the export is untrusted — do not apply it; fall back to the next-most-recent retained export whose checksum verifies.
3. Apply the newest **verified** export to `kube-system` — before the controller first starts on a fresh cluster; on a cluster where the controller is already running, apply it and restart the controller: `kubectl delete pod -n kube-system -l name=sealed-secrets-controller`
4. Confirm the controller logs show `registered private key` — **not** `new key written`.
5. Fleet-wide: every ArgoCD app reaches `Synced`. Any `SealedSecret` decryption error means a missing key generation — re-seal that secret from app-held plaintext ([`docs/sealed-secrets.md`](../../docs/sealed-secrets.md)).
6. Trigger a fresh export so the controller-generated key (and any step-5 re-seals against it) is captured **now**, not next month: `kubectl create job --from=cronjob/sealed-secrets-key-export -n kube-system post-restore-key-export`, then wait for the Job to complete (`kubectl wait --for=condition=complete job/post-restore-key-export -n kube-system --timeout=300s`) — do not declare the restore done before it shows Complete.
7. `rm` the retrieved files — they are plaintext private keys.
