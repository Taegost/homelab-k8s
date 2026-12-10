# Disaster Recovery

This document covers how to fully restore this cluster from scratch using only this repository and your secure backups.

## What This Repo Can Restore

ArgoCD manages all application state from this Git repository. As long as you have:

1. This repository (public on GitHub — always available)
2. The Sealed Secrets private key backup (automated monthly exports to the Unraid `Backups` share — timestamped history with configurable retention, see [`docs/sealed-secrets-key-backup.md`](sealed-secrets-key-backup.md). Until the Issue #85 offsite shipper exists these exports live **only on that NAS** — losing the NAS along with the cluster loses the only key backups)
3. A working k3s cluster with kube-vip installed

...you can restore the entire stack with no manual re-configuration.

What is **not** restored automatically:
- Persistent volume data (Longhorn snapshots / NFS data must be backed up separately)
- The Sealed Secrets private key itself (restore it manually from the NAS export — Step 3 below)

---

## Recovery Procedure

### Step 1 — Provision a new k3s cluster with kube-vip

Follow your standard cluster provisioning process. kube-vip is managed outside this repo. Reference manifests for the kube-vip DaemonSet used in this cluster are in [`bootstrap/kube-vip/`](../bootstrap/kube-vip/) — see [`bootstrap/README.md`](../bootstrap/README.md) for which values need to be updated for your environment before applying. Confirm the API server VIP is reachable before continuing.

**Before deploying Longhorn:** Disable `multipathd` on all nodes. This daemon is enabled by default on Ubuntu and claims Longhorn block devices, causing CSI mount failures. See [`docs/troubleshooting/troubleshooting-longhorn-stale-mount.md`](troubleshooting/troubleshooting-longhorn-stale-mount.md).

```bash
sudo systemctl disable --now multipathd.service multipathd.socket
```

### Step 2 — Deploy the Sealed Secrets controller

The controller must be deployed before the private key can be restored, because the controller is what creates the namespace and RBAC resources the key will live in.

```bash
kubectl apply -f apps/sealed-secrets/sealed-secrets-controller.yaml
kubectl rollout status deployment sealed-secrets-controller -n kube-system
```

### Step 3 — Restore the Sealed Secrets private key

With the controller running, apply your backed-up key. This must happen **before** ArgoCD syncs any `SealedSecret` resources — if the controller generates a new key before the backup is restored, it will be unable to decrypt any existing `SealedSecret` manifests.

```bash
# Retrieve the newest main-<stamp>.key AND its main-<stamp>.key.sha256 from
# //firebird.lan/Backups/kube-system/sealed-secrets-key-backup/ and save them
# locally (do NOT commit these files). VERIFY the checksum BEFORE applying —
# run it beside the key file. On mismatch the export is untrusted: do NOT
# apply it; fall back to the next-most-recent retained export whose checksum
# verifies. The && gate is load-bearing: pasted as two separate commands, the
# apply would run even when the checksum FAILED.
sha256sum -c main-<stamp>.key.sha256 && kubectl apply -f main-<stamp>.key
```

Then force the controller to restart so it loads the restored key rather than any auto-generated one:

```bash
# Deleting the pod is the recommended approach — the Deployment recreates it immediately
kubectl delete pod -n kube-system -l name=sealed-secrets-controller
```

Verify the controller loaded the restored key rather than generating a new one:

```bash
kubectl logs -n kube-system -l name=sealed-secrets-controller | grep -i key
# Look for: "registered private key" — not "new key written"
```

Delete the local copies of the key and checksum files after confirming the restore succeeded:

```bash
rm main-<stamp>.key main-<stamp>.key.sha256
```

### Step 4 — Re-run the remaining bootstrap steps

Follow [`bootstrap/README.md`](../bootstrap/README.md) to deploy MetalLB, Traefik, and ArgoCD in order. Once ArgoCD is running, connect it to this GitHub repository — it will sync all applications automatically from the current state of the `main` branch.

### Step 5 — Restore the Postgres databases

ArgoCD recreates the databases and roles declaratively, but their data comes from the nightly dumps on the Unraid `Backups` share. Restore each database following the procedure in [`docs/postgres-backups.md`](postgres-backups.md) — including the superuser extension pre-creation that extension-bearing databases (`honcho`, `librechat_rag`) require in any fresh target. Do this before the final verification below — Postgres-backed applications may not report `Healthy` until their data is restored.

**Quiesce each application before restoring its database.** Nothing may write to — or create objects in — the target database mid-restore. Per database, in order:

1. Scale the app's Deployment(s) to 0 in the app's namespace (`kubectl scale deployment --all -n <app-namespace> --replicas=0`).
2. Restore the dump into the empty recreated database.
3. Verify the restored database directly — in a cluster loss there may be no source left to compare against:
   - Per-table row counts against a pre-incident baseline, if one was recorded.
   - Object-count sanity: `psql -c '\dt'` shows the schemas and tables you expect.
   - An app-level smoke test after scaling back up (step 4) — log in, load a record list.
   - Only when a live source still exists may row counts be compared directly; expect drift for writes made after the dump was taken.
4. Scale the application back up.

ArgoCD self-heals scaled-down workloads on its next sync, so suspending the Application in the ArgoCD UI is mandatory for the entire restore and verify — resume only once the restored database has been verified; a resync mid-restore scales the app back up into half-imported data, and scaling it back down races the next sync.

### Step 6 — Restore the MariaDB databases

ArgoCD recreates the MariaDB databases, users, and grants declaratively (the `Database`/`User`/`Grant` CRDs), but their data comes from the nightly dumps on the per-app backup PVCs. In a rebuilt cluster those PVCs re-attach to the same folders on the Unraid `Backups` share, so the pre-incident dumps are exactly where the new cluster expects them. Restore all three MariaDB applications — `leantime`, `wordpress-taegost`, `wordpress-dng` — before the final verification below; MariaDB-backed applications may not report `Healthy` until their data is restored.

**The backup schedules keep firing through the rebuild.** They are reconciled into CronJobs on the kube scheduler, independent of ArgoCD — suspending Applications does not pause them. Suspend each app's Backup CR at Step 6 entry, before any restore work: once ArgoCD has recreated an app's database empty, that night's dump of the EMPTY database lands as the newest `backup.*.sql.gz` and displaces the newest pre-incident dump.

**A dump NEVER pipes directly into the live `mariadb` cluster.** Dumps are restored by piping them into a scratch MariaDB pod, per the restore procedure in [`docs/mariadb-backups.md`](mariadb-backups.md) — never via the operator's `Restore` CR or `bootstrapFrom`, and never as a direct pipe (gunzipping a dump straight into a live primary). The only data that ever reaches the running cluster is verified data loaded from the scratch instance. Per app, in order:

1. Suspend the app's Application in ArgoCD (mandatory for the entire restore and verify — see the note below the list), scale the app's Deployment(s) to 0 in the app's namespace (`kubectl scale deployment --all -n <app-namespace> --replicas=0`), and patch its Backup CR suspended (`kubectl patch backup <app>-db -n mariadb --type=merge -p '{"spec":{"schedule":{"suspend":true}}}'`). The patch sticks only because the Application is suspended — ArgoCD would otherwise self-heal it back to the committed `suspend: false`.
2. Restore the newest **pre-incident** dump from the app's `<app>-db-backups` PVC into a scratch instance — not blindly the newest file, which after the rebuild can be a dump of the empty database (filename timestamps are UTC; ET is UTC-4 or UTC-5 by season when matching a timestamp to the incident date). If retention has already pruned every dump that predates the incident, no recovery point is left — the only survivors are dumps of the rebuilt, empty database. Then load the verified data into the recreated (empty) database, following the restore procedure in [`docs/mariadb-backups.md`](mariadb-backups.md) through its load-from-scratch step, which transfers the verified data into the recreated database before the scratch pod is deleted.
3. Verify the restored database directly — in a cluster loss there may be no source left to compare against:
   - Expected tables present (`SHOW TABLES;`).
   - Plausible per-table row counts against a pre-incident baseline, if one was recorded.
   - An app-level smoke test after resuming the Application (step 4) — log in, load a record list.
4. Resume the suspended Application. Its next sync restores committed state: the Deployments come back up, and — because the Backup CR manifest commits `suspend: false` explicitly — the sync re-applies the committed value and the suspend patch reverts, re-arming the nightly backups. One action lifts both holds, but verify the re-arm instead of assuming it: `kubectl get backup <app>-db -n mariadb -o jsonpath='{.spec.schedule.suspend}'` must print `false` before the schedule counts as live again.

**The Application suspension is mandatory for the entire restore and verify — resume only after the restored database has passed the database-level checks in step 3** (the app-level smoke test is the final check and runs after the resume, per step 4). As with the Postgres restore, ArgoCD self-heals scaled-down workloads on its next sync: a resync mid-import scales the app back up and lets it write into half-imported data, and scaling it back down races the next sync — it would also revert the Backup CR suspend patch, un-suspending the nightly dump into an empty database.

### Step 7 — Restore the MongoDB databases

ArgoCD recreates the MongoDB users declaratively (`spec.users` in `apps/percona-mongodb/perconaservermongodb-mongodb.yaml` plus the per-app credentials secrets), but their data comes from the nightly mongodump archives on the per-app backup PVCs. In a rebuilt cluster those PVCs re-attach to the same folders on the Unraid `Backups` share, so the pre-incident archives are exactly where the new cluster expects them. Restore the MongoDB applications — LibreChat is the only one today — before the final verification below.

**The backup schedule keeps firing through the rebuild.** It is a CronJob on the kube scheduler, independent of ArgoCD — suspending Applications does not pause it. Suspend the `librechat-db-backup` CronJob at Step 7 entry, before any restore work: once ArgoCD has recreated the app's database empty (MongoDB creates databases implicitly on first use), that night's dump of the EMPTY database lands as the newest `LibreChat-*.archive.gz` and displaces the newest pre-incident archive. Keep the schedule suspended until the real restore completes — and do not expect the Application resume to re-arm it: the suspend patch is a live-only field (see step 1), so it persists until step 5 clears it explicitly and verifies.

Per app, in order:

1. Suspend the app's Application in ArgoCD (mandatory for the entire restore and verify — see the note below the list), scale the app's Deployment(s) to 0 in the app's namespace (`kubectl scale deployment --all -n <app-namespace> --replicas=0`), and patch its backup CronJob suspended (`kubectl patch cronjob librechat-db-backup -n mongodb -p '{"spec":{"suspend":true}}'`). The patch is a live-only field — the committed CronJob manifest in the app's directory sets no `suspend` — so ArgoCD's three-way merge retains it across every sync and self-heal, Application suspended or not; nothing clears it except the explicit patch in step 5.
2. **Wait out any in-flight backup Job before touching data.** The suspend patch stops new Job creation but does NOT stop an already-running Job — this step is what prevents the restore from racing a live dump. Proceed only when every `librechat-db-backup*` Job row shows terminal in CONDITIONS (no `ACTIVE` count) and the pod listing shows no Running/Terminating backup pod — the same check as the manual-trigger wait step in [`docs/mongodb-backups.md`](mongodb-backups.md): `kubectl get jobs -n mongodb -o custom-columns='NAME:.metadata.name,ACTIVE:.status.active,CONDITIONS:.status.conditions[*].type' | grep 'librechat-db-backup'` followed by `kubectl get pods -n mongodb | grep 'librechat-db-backup'`. The CronJob's `activeDeadlineSeconds: 3600` bounds the wait in the normal case, but the deadline requests termination — it is not a hard kill: a `mongodump` wedged in uninterruptible (D-state) SMB I/O can outlive it (see the Job-bounds caveats in [`docs/mongodb-backups.md`](mongodb-backups.md)). A backup pod still active past the deadline is itself the fault — investigate it (`kubectl describe pod -n mongodb <pod-name>` on the job's pod) rather than waiting indefinitely.
3. Restore the newest **pre-incident** archive per the restore procedure in [`docs/mongodb-backups.md`](mongodb-backups.md) — not blindly the newest file, which after the rebuild can be a dump of the empty database (archive filenames are ET-stamped; match a timestamp to the incident date). If retention has already pruned every archive that predates the incident, no recovery point is left — the only survivors are dumps of the rebuilt, empty database. The restore runs as a temporary user holding the built-in `restore` role — created via the `userAdmin` credentials (secret `mongodb-users`, keys `MONGODB_USER_ADMIN_USER`/`MONGODB_USER_ADMIN_PASSWORD`), with every command authenticating via `-u`/`-p` flags — into the recreated database **with `--drop`** (without it, duplicate-`_id` documents fail per-document and a partial merge can look complete — see the `--drop` semantics in [`docs/mongodb-backups.md`](mongodb-backups.md)). The full procedure, including creating and dropping the temporary user, lives in [`docs/mongodb-backups.md`](mongodb-backups.md).
4. Verify the restored database directly — in a cluster loss there may be no source left to compare against:
   - `countDocuments()` on the core collections (`conversations`, `messages`, `users`) against a pre-incident baseline, if one was recorded — expect small drift for collections written mid-dump (mongodump has no single-snapshot guarantee) and for writes after the dump was taken.
   - An app-level smoke test after resuming the Application (step 5) — log in, load a chat history.
5. Resume the suspended Application, then clear the CronJob suspend patch explicitly. The resume's next sync restores committed state — the Deployments come back up — but it does NOT touch the suspend patch: the field is live-only (the committed CronJob manifest sets no `suspend`), so ArgoCD retains it across syncs and self-heal, and the schedule would otherwise stay suspended silently, firing nothing, every night. Clear it with `kubectl patch cronjob librechat-db-backup -n mongodb -p '{"spec":{"suspend":false}}' --type=merge`, then verify with `kubectl get cronjob librechat-db-backup -n mongodb -o jsonpath='{.spec.suspend}'` — it must print `<nil>` or `false` before proceeding (`true` means the nightly schedule is still suspended).

**The Application suspension is mandatory for the entire restore and verify — resume only after the restored database has passed the database-level checks in step 4** (the app-level smoke test is the final check and runs after the resume, per step 5). As with the Postgres and MariaDB restores, ArgoCD self-heals scaled-down workloads on its next sync: a resync mid-import scales the app back up and lets it write into half-imported data, and scaling it back down races the next sync. Note the suspend patch itself is NOT at risk from a resync — it is live-only and survives syncs and self-heal — which is exactly why step 5 must clear it explicitly.

### Step 8 — Verify

Check that all applications reach `Synced` / `Healthy` status in the ArgoCD UI. If any application fails to sync due to a `SealedSecret` decryption error, the most likely cause is that the private key restore in Step 3 did not complete correctly. Re-check the controller logs:

```bash
kubectl logs -n kube-system -l name=sealed-secrets-controller | grep -i key
```

---

## Persistent Data

Longhorn handles replicated block storage for stateful applications. Longhorn's own backup and restore process (to S3 or NFS) is outside the scope of this document but should be configured for any stateful workload.

NFS-backed volumes (used for large media libraries) are not replicated by Kubernetes — their durability depends on the underlying NFS server.

---

## PostgreSQL Recovery

> Nightly logical backups now exist: every database on the shared Postgres cluster is dumped by its own CronJob to the Unraid `Backups` share. Schedules, retention, and the restore procedure are in [`docs/postgres-backups.md`](postgres-backups.md).
>
> WAL archiving and point-in-time recovery (PITR) remain **deferred indefinitely** — the nightly dumps are the recovery layer, and WAL archiving is unnecessary complexity for now.
>
> **Accepted RPO: up to ~24 hours per database — assuming that night's run succeeded.** A restore loses everything written since the database's last successful nightly dump. A failed run is not retried until the next night (`backoffLimit: 0` — no same-night re-attempt), so after a failure the newest dump can be up to ~48 hours old; until backup-failure alerting exists (tracked in Issue 90), failed runs surface only via CronJob/Job status.
>
> **The NAS holds the only backup copies.** Until the offsite B2 shipper exists, losing the Unraid NAS loses the backups along with the cluster — the nightly dumps are not protection against NAS loss.

---

## MariaDB Recovery

> Nightly logical backups now exist: every MariaDB application database is dumped by mariadb-operator's native `Backup` CRD to per-app folders on the Unraid `Backups` share (`Backups/mariadb/<app>-db-backups/`). Schedules, retention, and the restore procedure are in [`docs/mariadb-backups.md`](mariadb-backups.md). In a rebuilt cluster the recreated backup PVCs re-attach to the same share folders, and per-database data is restored via the scratch-instance procedure in [`docs/mariadb-backups.md`](mariadb-backups.md) (Step 6 above) — **a dump never pipes directly into the live cluster** (a `Restore` CR writes into the instance it references, so that path is not used at all).
>
> **Accepted RPO: up to ~24 hours per database — assuming that night's run succeeded.** A restore loses everything written since the database's last successful nightly dump. If that night's dump attempts all failed, the newest dump can be up to ~48 hours old; until backup-failure alerting exists (tracked in Issue 90), failures surface only via Backup/Job status and the per-app verify CronJobs.
>
> **The NAS holds the only backup copies.** Until the offsite shipper exists, losing the Unraid NAS loses the backups along with the cluster — the nightly dumps are not protection against NAS loss.

---

## Key Contacts and Locations

| Item | Location |
|------|---------|
| Sealed Secrets master keys | Automated monthly exports: `//firebird.lan/Backups/kube-system/sealed-secrets-key-backup/` (see [`docs/sealed-secrets-key-backup.md`](sealed-secrets-key-backup.md)) |
| GitHub repository | https://github.com/Taegost/homelab-k8s |
| Cluster node IPs | See [`bootstrap/README.md`](../bootstrap/README.md) |