# MariaDB Nightly Backups

Every MariaDB application database — leantime, wordpress-taegost, wordpress-dng — is dumped nightly by mariadb-operator's native `Backup` CRD and written to the Unraid `Backups` share. A second layer, one verify CronJob per app, fails red unless a fresh, structurally valid dump actually landed. This document covers how the mechanism works, the schedule, retention, manual triggers, the restore procedure, and the steps for adding a backup for a new app.

For general MariaDB operations (provisioning databases, users, grants, migrations), see [mariadb-runbooks.md](mariadb-runbooks.md). For the full cluster rebuild sequence, see [disaster-recovery.md](disaster-recovery.md).

---

## Architecture

There is no hand-rolled dump script and no separate dump image. The backup engine is mariadb-operator itself:

- **Backup CR:** one per app — `k8s.mariadb.com/v1alpha1`, kind `Backup`, named `<app>-db`, all in the `mariadb` namespace. The manifest lives in the app's own directory (`apps/<app>/backup-<app>-db.yaml`) with `namespace: mariadb` set explicitly, same as the app's Database/User/Grant CRDs. The CR names exactly its own database (`spec.databases: [<db>]` — **never omit it**: the cluster is shared, and omitting `databases` backs up ALL databases on it), sets `compression: gzip`, `maxRetention: 336h`, and points at the app's repo-managed PVC. Each CR also sets `failedJobsHistoryLimit: 3` / `successfulJobsHistoryLimit: 3` so recent failures stay inspectable until backup-failure alerting exists (Issue 90).
- **Reconciliation:** the operator watches each Backup and reconciles it into a Kubernetes CronJob → Job — the operator's own line is that a scheduled Backup "gets reconciled into a CronJob". That reconciliation is why the dead-hour rule in [Schedule](#schedule) applies to Backups exactly as to hand-written CronJobs, and why the pre-commit schedule check validates both resource kinds.
- **The dump Job is two containers** (verified against the deployed operator source at v26.3.0): an init container runs `mariadb-dump --single-transaction --events --routines`, redirecting into the final `backup.<timestamp>.sql.gz` filename; a main container then runs `mariadb-operator backup` — read the dump file, gzip-compress it, push it to the PVC, and prune files older than `maxRetention` by filename-parsed date. No step in that pipeline checks size, checksum, or restorability — see [Verification layer](#verification-layer).
- **Auth is root, and only root.** The Backup CRD takes **no per-app credential refs** — there is no secret ref to get wrong. The dump job authenticates through the MariaDB cluster's existing `rootPasswordSecretKeyRef` (secret `mariadb-root`, key `root-password` — sealed in `apps/mariadb/sealedsecret-mariadb-root.yaml`). The per-app `<app>-db-credentials` secrets are not referenced by backups and stay untouched.
- **Dumps read the primary** (`mariadb-primary.mariadb.svc.cluster.local`). The operator offers no replica-read option; three small off-peak dumps at 01:05/01:20/01:35 ET are an acceptable read load.
- **Destination PVC:** one `smb-backups` PVC per app (`apps/<app>/persistentvolumeclaim-<app>-db-backups.yaml`, `namespace: mariadb`), referenced via `spec.storage.volume.persistentVolumeClaim.claimName`. **Never** the operator-templated `spec.storage.persistentVolumeClaim` form — that would create PVCs invisible to git and unrecoverable by ArgoCD. The PVC name is permanent API surface: the `smb-backups` subDir template makes the PVC name the share folder name, so renaming one relocates the app's backup history to a fresh empty folder. Pick the name once and keep it.
- **No job deadline on dumps (accepted difference from the Postgres fleet).** Operator-run backup Jobs carry no `activeDeadlineSeconds`. A wedged dump is detected via Job/Pod status and the nightly cadence retries — see [Troubleshooting](#troubleshooting). The verify CronJobs, which the repo owns end to end, *do* carry a 900s deadline.

---

## Schedule

All times are `America/New_York` (the Backup CRs and verify CronJobs each set `timeZone`; the verify jobs also set `TZ` so their output reads ET). MariaDB slots sit **+5 minutes past the Postgres fleet's slot in the same hour** — different database servers, so concurrency is safe; the offset staggers NAS write load and keeps the two fleets legible side by side.

| App | Database | Backup CR (dump) | Dump (ET) | Cron | Verify CronJob | Verify (ET) | Cron | Dump→verify gap |
|---|---|---|---|---|---|---|---|---|
| leantime | `leantime` | `leantime-db` | 01:05 | `5 1 * * *` | `leantime-backup-verify` | 01:45 | `45 1 * * *` | 40 min |
| wordpress-taegost | `wordpress-taegost` | `wordpress-taegost-db` | 01:20 | `20 1 * * *` | `wordpress-taegost-backup-verify` | 01:50 | `50 1 * * *` | 30 min |
| wordpress-dng | `wordpress-dng` | `wordpress-dng-db` | 01:35 | `35 1 * * *` | `wordpress-dng-backup-verify` | 01:55 | `55 1 * * *` | 20 min |

Manifests per app, all in the app's directory and all `namespace: mariadb`: `backup-<app>-db.yaml`, `cronjob-<app>-backup-verify.yaml`, `persistentvolumeclaim-<app>-db-backups.yaml` (e.g. `apps/leantime/backup-leantime-db.yaml`).

Two things are deliberate in this table:

- **Nothing is scheduled 02:00–02:59 ET.** That hour does not exist on the America/New_York spring-forward night, and Kubernetes silently skips CronJobs scheduled inside it once a year — the job just never fires that night, with no error anywhere. Because scheduled Backups reconcile into CronJobs, a Backup CR scheduled inside the hour inherits the identical skip. The pre-commit dead-hour check (`cronjob-schedule-check.sh`) enforces the rule for **both** kinds — CronJobs and Backup CRs alike. `timeZone: America/New_York` on every schedule is what makes the local-time cron correct year-round; never drop it.
- **The verify gap is 20–40 minutes by app.** Verify runs 20–40 minutes after its dump starts. Because the dump init container writes to its final filename from the first byte (see [Verification layer](#verification-layer)), a dump still writing at verify time IS the newest file — `gzip -t` fails on the partial plain-SQL file and verify reds the **same night**. A healthy-but-slow dump exceeding its gap would false-red; at MB scale these dumps finish in seconds to minutes, so the gap is wide headroom.

---

## Unraid layout

Dumps land at:

```
/mnt/user/Backups/mariadb/<app>-db-backups/backup.<RFC3339 UTC>.sql.gz
```

Each app's PVC maps to its own folder via the `smb-backups` StorageClass subDir template (`${pvc.metadata.namespace}/${pvc.metadata.name}`) — e.g. leantime's dumps are in `Backups/mariadb/leantime-db-backups/`.

Three things to know about the files:

- **Filenames read UTC, not ET.** `backup.<RFC3339 UTC>.sql.gz` is operator-chosen naming — deliberately not fought (overriding it would couple the repo to operator internals). Match a dump to its schedule slot by converting: ET is UTC-4 (EDT) or UTC-5 (EST), so tonight's 01:05 ET leantime dump is stamped `05:05Z` or `06:05Z` depending on the season.
- **`0-backup-target.txt` in each folder is not a dump.** It is operator bookkeeping for the backup target, written once when the folder is first used. It is never pruned, and the verify layer's `backup.*.sql.gz` glob ignores it. Leave it alone.
- **The per-app 10Gi PVC requests are nominal only:** SMB-backed volumes are not pre-allocated and the request is effectively ignored — the real ceiling is the share's free space, held in check by retention pruning.

---

## Retention

Retention is **age-based** on the Backup CR: `maxRetention: 336h` = 14 days. After each push the operator prunes dumps whose filename-parsed date is older than 336 hours. On a nightly cadence that guarantees **at least 14 nightly recovery points** — occasionally 15 on a boundary, when the prune runs while the oldest dump is still hours short of the 336h line and it survives one more cycle.

Contrast with the Postgres fleet, which prunes by **count** (`MAX_BACKUPS: 14` keeps exactly 14 files). The guarantee is equivalent in practice — roughly two weeks of nightly recovery points — but the pruning semantics differ, so do not expect the MariaDB folders to hold a fixed file count.

Retention belongs entirely to the operator: nothing else prunes, and the verify layer is read-only by doctrine (see below). `reclaimPolicy` on `smb-backups` is `Retain` — deleting a backup PVC never deletes the data on Unraid.

---

## Verification layer

**Two failure surfaces, deliberately separate.** The operator's dump Job answers "did the dump pipeline exit 0" — its exit codes already redden every dump-side failure class: connection refused, authentication, a missing database (`mariadb-dump --databases` on a dropped database exits non-zero), and I/O errors. Failed Jobs retry within the night per the Job's `backoffLimit`, and history limits keep the last few inspectable.

The per-app verify CronJob answers the question no dump-side job ever reddens: **is a fresh, structurally valid dump actually on the share?** It exists for the failure classes that leave every job green:

- a **wedged `ForbidConcurrent` chain** — the operator's generated CronJob skips every subsequent fire while the old Job lives on;
- an **absent Backup CR or operator** — nothing ever runs, so nothing ever goes red;
- **prune-everything** after an operator gap;
- **at-rest corruption** on the share after a green job.

Until backup-failure alerting lands (Issue 90), a red verify job is the only signal for any of these.

**What a green verify means, precisely:** the newest `backup.*.sql.gz` in the app's folder exists, passes `gzip -t` integrity (full decompression + CRC — the cheapest whole-content structural proof), and is no older than `MAX_DUMP_AGE_HOURS` (default 25). Success prints one summary line: `Verify OK: dir=... file=... size=...B age=...h`. The script — ConfigMap `mariadb-backup-verify-script` (`apps/mariadb/configmap-mariadb-backup-verify-script.yaml`), mounted at `/scripts` and run through `sh` because ConfigMap volumes mount non-executable — is **one shared, env-driven script for the whole fleet; per-CronJob environment variables are the only knobs; never fork it for one app**. It is READ-ONLY: it never writes, prunes, or deletes (the operator owns retention), and each verify CronJob mounts the backup PVC `readOnly: true`, which makes a write bug structurally impossible. The verify pods are deliberately credential-less: no ServiceAccount token, all capabilities dropped, running as the image's `mysql` user (999).

**Why the freshness window is 25h and not 24h:** verify runs 20–40 minutes after its dump, so a healthy dump is minutes old. If tonight's dump never starts (Backup CR deleted, operator down, wedged before the first byte), yesterday's file sits at ~24h40m at verify time — still green tonight. The **second** consecutive miss goes red the next night at ~48h. One clean missed dump is tolerated; a broken pipeline is caught on the following night. That is the dead-man's-switch cadence.

**The verify layer checks the backup SYSTEM, not database content.** Content is out of scope for both jobs — a schema-only dump of an emptied database is a correct green, not a failure. Content assurance comes from the 14-day retention window (multiple generations, so one bad night cannot be the newest truth) plus restore drills (see [Restore procedure](#restore-procedure)). This is also why the size floor ships **disabled**: `MIN_DUMP_BYTES` defaults to 0 and no app sets it. A legitimately empty or newly provisioned database dumping tiny is a correct green — the repo's phased runbooks create each database days before the app populates it, so a default floor would false-alarm through every new app's first nights. An app opts in by adding `MIN_DUMP_BYTES` to its verify CronJob env; an undersized dump is *reported*, never removed — the script deletes nothing.

**Partial-file semantics.** The operator's publish is only half-atomic: the dump init container redirects uncompressed SQL straight into the final `.sql.gz` name from its first byte, while only the compress stage publishes atomically (tmp file + rename). A kill mid-dump can therefore strand a partial plain-SQL file wearing a gzip name — which cannot pass `gzip -t`, so the verify layer reds it on its next run, usually the same night since the partial file is the newest one at verify time.

---

## Triggering a backup manually

**One-shot Backup CR (a dump now).** The operator's equivalent of `kubectl create job --from=cronjob/...`: apply an ephemeral Backup CR with **no `schedule`** and the operator runs it once, immediately. This is an operational object created by hand — GitOps governs committed manifests, not operational objects; the nightly CRs are unchanged.

```bash
# Check first that no backup Job for the app is still running — a one-shot
# bypasses concurrency controls, and two dumps to one folder at once is
# pointless load on the primary.
kubectl get jobs -n mariadb | grep '<app>'

kubectl apply -f - <<'EOF'
apiVersion: k8s.mariadb.com/v1alpha1
kind: Backup
metadata:
  name: leantime-db-manual
  namespace: mariadb
spec:
  mariaDbRef:
    name: mariadb
  compression: gzip
  databases:
    - leantime
  storage:
    volume:
      persistentVolumeClaim:
        claimName: leantime-db-backups
EOF
```

Watch it with `kubectl get backup leantime-db-manual -n mariadb -o yaml` (conditions) and the generated Job's logs; delete the CR when done. Name one-shots distinctively (`<app>-db-manual`) so they never collide with the nightly CRs.

**Suspending a schedule.** `spec.schedule.suspend: true` pauses the nightly trigger; the operator propagates it to the generated CronJob. For anything longer than a few minutes, change the committed manifest instead of patching live — the apps sync with ArgoCD self-heal, which reverts live patches on its next sync:

```bash
kubectl patch backup <app>-db -n mariadb --type=merge \
  -p '{"spec":{"schedule":{"suspend":true}}}'
```

Don't forget the re-arm: a suspended backup fires nothing, silently, every night.

---

## Restore procedure

Dumps are plain SQL — restoring is a pipe into a running MariaDB, not a `pg_restore`-style tool. The dump never pipes directly into the running cluster: always restore into a **scratch instance** first, verify there, and only then load the verified data into the target.

The scratch instance is a one-off `mariadb:12.2.2` pod: `emptyDir` for its data directory, the app's backup PVC mounted **read-only** (dumps are read straight off the share — no copy hop). The image's entrypoint initializes a fresh datadir on the `emptyDir` and starts `mariadbd`; it refuses to initialize without a root password, so give it a throwaway value. Because that throwaway password is committed in this document, root is locked down with `MARIADB_ROOT_HOST: localhost`: the image default (`%`) would create `root@'%'`, reachable cluster-wide by pod IP, while `localhost` keeps root on the pod's Unix socket — no TCP root login exists. The `kubectl exec` restore commands run through the socket, so they are unaffected. The pod is deleted at the end.

Worked example — the latest `wordpress-dng` dump (WordPress is the highest-value, simplest-schema target):

```yaml
# Scratch pod — apply by hand, delete when done. NEVER commit this.
apiVersion: v1
kind: Pod
metadata:
  name: mariadb-restore-test
  namespace: mariadb
spec:
  restartPolicy: Never
  containers:
    - name: mariadb
      image: mariadb:12.2.2
      env:
        # Throwaway password for the SCRATCH instance only — the entrypoint
        # refuses to initialize a fresh datadir without one.
        - name: MYSQL_ROOT_PASSWORD
          value: scratch-only
        # Root host defaults to '%', creating root@'%' — reachable cluster-wide
        # by pod IP, with no NetworkPolicy selecting this pod. 'localhost' keeps
        # root on the Unix socket (no TCP root login); the kubectl exec restore
        # commands below run through the socket and are unaffected.
        - name: MARIADB_ROOT_HOST
          value: localhost
      volumeMounts:
        - name: data
          mountPath: /var/lib/mysql
        - name: backups
          mountPath: /backups
          readOnly: true
  volumes:
    - name: data
      emptyDir: {}
    - name: backups
      persistentVolumeClaim:
        # The app's backup PVC — same claimName as in backup-wordpress-dng-db.yaml
        claimName: wordpress-dng-db-backups
```

```bash
kubectl apply -f scratch-pod.yaml
kubectl wait -n mariadb --for=condition=Ready pod/mariadb-restore-test --timeout=180s

# Select the recovery point BEFORE importing — the folder holds up to 14
# retained dumps. The default below is the drill's: the newest file. In DR
# the newest dump can be of the EMPTY database; in partial recovery, of the
# DAMAGED database. Set DUMP per the DR / partial-recovery paragraph rules
# below; no pre-incident / pre-damage survivor = no recovery point — stop
# and reassess.
DUMP=$(kubectl exec -n mariadb mariadb-restore-test -- sh -c 'ls -1t /backups/backup.*.sql.gz | head -n 1')  # drill default: newest file
# To select a specific recovery point (DR / partial recovery):
#   kubectl exec -n mariadb mariadb-restore-test -- sh -c 'ls -1 /backups/backup.*.sql.gz'
#   DUMP=/backups/backup.<timestamp>.sql.gz  # the pre-incident / pre-damage file
# Restore the selected dump: a bare backup.*.sql.gz wildcard does NOT fail —
# the glob expands and gunzip feeds ALL retained dumps into mariadb as one
# interleaved import that still exits 0. gzip -t validates the whole archive
# BEFORE import — the pipe cannot propagate a gunzip failure through the
# mariadb client's exit status (the image's /bin/sh is dash, which has no
# pipefail), so a corrupt gzip trailer detected after usable SQL was emitted
# would still report success. DUMP rides in as $1 — the workstation-side
# filename reaches the in-pod shell without quoting games.
kubectl exec -n mariadb mariadb-restore-test -- sh -c \
  'gzip -t "$1" && gunzip -c "$1" | mariadb -uroot -p"$MYSQL_ROOT_PASSWORD"' sh "$DUMP"

# Sanity-check: table inventory plus a core-table row count (wp_posts is the
# default WordPress prefix; adjust if the site uses a custom one). Each exec is
# a fresh client session with no database selected — pass -D or every query
# dies with "No database selected".
kubectl exec -n mariadb mariadb-restore-test -- sh -c \
  'mariadb -uroot -p"$MYSQL_ROOT_PASSWORD" -D wordpress-dng -e "SHOW TABLES;"'
kubectl exec -n mariadb mariadb-restore-test -- sh -c \
  'mariadb -uroot -p"$MYSQL_ROOT_PASSWORD" -D wordpress-dng -e "SELECT COUNT(*) FROM wp_posts;"'

# Resolve live-cluster values once, up front — the drill-only compare below
# and the DR / partial-recovery load further down both reuse them, so a DR
# operator who skips the compare block still resolves them.
ROOTPW=$(kubectl get secret mariadb-root -n mariadb -o jsonpath='{.data.root-password}' | base64 -d)
# Ask the cluster which pod is primary right now — it moves on failover, so
# never hardcode the pod name. (Same value as the PRIMARY column of
# `kubectl get mariadb mariadb -n mariadb`.)
PRIMARY_POD=$(kubectl get mariadb mariadb -n mariadb -o jsonpath='{.status.currentPrimary}')

# Compare against the live source — this block is restore DRILL only; the
# values resolved above it are not. In a real cluster loss there is no source
# left to compare against; verify structurally instead (expected tables
# present, plausible row counts, app-level smoke test after scaling back up).
# Expect drift for writes made after the dump was taken.
kubectl exec -n mariadb "$PRIMARY_POD" -- mariadb -uroot -p"$ROOTPW" \
  -e 'SELECT COUNT(*) FROM `wordpress-dng`.`wp_posts`;'

# DRILL: STOP HERE — delete the scratch pod instead (below). The load and
# live-verify that follow overwrite the live database's tables; they are for
# DR and partial recovery only, after the application is suspended and its
# Deployments scaled to 0.
#
# Load the verified data into the target BEFORE any cleanup, in two steps.
# ROOTPW and PRIMARY_POD are the values resolved up front; MYSQL_PWD carries
# the root password into the client without -p quoting.
#
# Step 1 stages the dump as a file inside the scratch pod rather than piping
# exec-to-exec: a pipe reports only the receiver's exit status, so a
# mariadb-dump that dies mid-stream after emitting some tables would exit 0
# on the load side and silently drop every table after the failure point.
# Staged as a file, the dump-side failure surfaces in step 1's own exit
# status (plus the test -s zero-byte guard); a receiver-side failure — a
# mariadb client error mid-import in step 2 — still surfaces as that
# command's exit status.
#
# The staged dump names exactly the affected database — no --databases, which
# would emit CREATE DATABASE/USE for a database that already exists (created
# empty by the Database CRD); the default-DB argument on each step scopes it.
#
# The load REPLACES the target's tables wholesale: the dump's default
# add-drop-table emits DROP TABLE IF EXISTS before each CREATE (with
# FOREIGN_KEY_CHECKS=0 in its header), so every table in the dump is dropped
# and recreated — what both an empty DR target and a damaged partial-recovery
# target want — while tables absent from the dump survive untouched. The dump
# flags match the nightly Backup CR's own flags (--routines --events), so
# stored procedures, functions, and events survive the transfer; no
# --single-transaction: the scratch instance is idle, nothing writes to it.
# Routines in the dump are dropped-and-recreated in the target — each is
# preceded by its conditional DROP, the same wholesale-replace semantics as
# tables — while routines absent from the dump survive untouched.

# Step 1 — stage the dump inside the scratch pod.
kubectl exec -n mariadb mariadb-restore-test -- sh -c \
  'mariadb-dump -uroot -p"$MYSQL_ROOT_PASSWORD" --routines --events wordpress-dng > /tmp/load.sql && test -s /tmp/load.sql'

# Step 2 — transfer the staged file into the live target.
kubectl exec -n mariadb mariadb-restore-test -- cat /tmp/load.sql \
  | kubectl exec -i -n mariadb "$PRIMARY_POD" \
      -- env MYSQL_PWD="$ROOTPW" mariadb -uroot wordpress-dng

# Verify on the LIVE primary before deleting anything — the scratch pod holds
# the only VERIFIED copy until this passes. Compare the full table inventory,
# not one table's count: a truncated transfer leaves later tables missing
# while an early-alphabet table's count still looks right. This is a SUBSET
# check, not an equality diff: every table in the dump must exist live, but
# extra live-only tables do NOT fail it — partial recovery legitimately keeps
# tables created after the selected dump (the load leaves absent tables
# untouched); DR's freshly loaded target matches scratch exactly, which also
# passes. grep -vxFf prints scratch lines with no exact live counterpart —
# any output is a dumped table missing live (a truncated or failed load);
# exact-line matching, order-independent — no sort or collation dependency.
# The `|| true` is load-bearing: grep exits 1 when it selects NOTHING — which
# is the PASS case — so without `|| true` the assignment would break the &&
# chain on success and the success echo would never print. The && chain plus
# `test -s` guards failed reads: a redirect creates its file even when the
# exec fails, so two failed reads would otherwise produce two empty files
# that compare "equal"; each query must succeed and the scratch read must be
# non-empty before the comparison means anything. The two workstation-side
# /tmp files are disposable; the row-count spot check below adds a content
# sample on top of the inventory check.
kubectl exec -n mariadb mariadb-restore-test -- sh -c \
  'mariadb -uroot -p"$MYSQL_ROOT_PASSWORD" -D wordpress-dng -e "SHOW TABLES;"' > /tmp/scratch-tables.txt \
  && kubectl exec -n mariadb "$PRIMARY_POD" -- env MYSQL_PWD="$ROOTPW" \
       mariadb -uroot -D wordpress-dng -e "SHOW TABLES;" > /tmp/live-tables.txt \
  && test -s /tmp/scratch-tables.txt \
  && MISSING=$(grep -vxFf /tmp/live-tables.txt /tmp/scratch-tables.txt || true) \
  && test -z "$MISSING" && echo "all dumped tables present live"
# If the success echo did not print, the verify FAILED — a query errored, the
# scratch read came back empty, or dumped tables are missing live. List them:
#   printf '%s\n' "$MISSING"
kubectl exec -n mariadb "$PRIMARY_POD" -- env MYSQL_PWD="$ROOTPW" \
  mariadb -uroot -D wordpress-dng -e "SELECT COUNT(*) FROM wp_posts;"

# Clean up — the scratch instance, its emptyDir, and the staged /tmp/load.sql
# (on the container filesystem) all disappear with the pod; nothing leaks.
kubectl delete pod -n mariadb mariadb-restore-test
```

**Disaster recovery into a rebuilt cluster.** ArgoCD recreates the Backup CRs and backup PVCs; because the `smb-backups` subDir template derives the share path from namespace + PVC name, the recreated PVCs re-attach to the **same folders** on the Unraid share — the pre-incident dumps are exactly where the new cluster expects them. Then, per database: recreate the database via ArgoCD (the `Database`/`User`/`Grant` CRDs, per [mariadb-runbooks.md](mariadb-runbooks.md)); suspend the application (its Application in ArgoCD, its Deployments scaled to 0, and its Backup CR set `suspend: true` — the schedules keep firing through the rebuild, and a dump of the emptied database would displace the newest pre-incident file); restore the newest **pre-incident** dump into a scratch instance via the procedure above (set `DUMP` explicitly at the selection step; the operator's `Restore` CR / `bootstrapFrom` path is deliberately not used in this repo), then load the verified data into the recreated database from the scratch instance; then resume the Application (its sync restores committed replicas and re-arms the suspended backup in one action). See Step 6 — Restore the MariaDB databases in [disaster-recovery.md](disaster-recovery.md).

**Partial recovery (healthy cluster).** When only one database is damaged and the cluster itself is healthy, the same procedure loads the verified data into a **populated** target: suspend the application (its Application in ArgoCD — the same self-heal rule as DR — its Deployments scaled to 0, and its Backup CR set `suspend: true`: a nightly fire mid-repair would dump the damaged database and make it the newest file, poisoning the next 24h's dump selection; the resume re-arms it), restore the newest dump **predating the damage** into a scratch instance per the worked procedure above (set `DUMP` to it at the procedure's selection step — the newest-file default is the drill path only, never blindly the newest file here: if a nightly ran after the damage, the newest dump already contains it, and loading it re-applies the damage — filename timestamps are UTC, the same matching rule as DR; if no pre-damage dump survives retention, there is no recovery point — stop and reassess rather than reload the damage), verify it, then run the load and live-verify steps from the worked procedure unchanged — the staged dump of exactly the affected database, transferred into the live primary resolved dynamically (`kubectl get mariadb mariadb -n mariadb -o jsonpath='{.status.currentPrimary}'` — never hardcode the ordinal; gotcha 10 in [mariadb-nightly-logical-backup-pattern.md](solutions/conventions/mariadb-nightly-logical-backup-pattern.md)), and the live-side table-inventory compare, before resuming the application. The scratch hop still matters here: the target still holds data, so a content-bad dump discovered mid-direct-pipe destroys remaining good rows; discovered on scratch, the same bad dump costs a pod delete.

> **NEVER run a Restore against the live cluster.** The `Restore` CR writes into the MariaDB instance it references — pointing it at the shared `mariadb` cluster overwrites the live databases with the dump's contents. Restores run in scratch instances — for drills, and as the staging point for seeding a rebuilt cluster's databases (DR) — never the running one. The general rule, for a drill as for DR: the dump never pipes directly into the running cluster — it restores into a scratch instance, is verified there, and only the verified data is loaded into the target (empty in DR, populated in partial recovery).

---

## Troubleshooting

- **If dumps fail, check `innodb_log_file_size` first.** Known operator caveat (Issue 83 research): logical-path dump failures have been tied to `innodb_log_file_size` on the log-copy step. Check that setting before deeper debugging.
- **A dump Job wedged (Running for hours).** Operator-run backup Jobs carry no `activeDeadlineSeconds` (accepted difference from the Postgres fleet — see [Architecture](#architecture)). Find it with `kubectl get jobs,pods -n mariadb | grep <app>`, then `kubectl describe pod` on the job's pod. A wedged Job under the generated CronJob's `ForbidConcurrent` policy blocks every subsequent nightly fire — once investigated, delete the stuck Job so the schedule can proceed.
- **Backup status and conditions:** `kubectl get backup <app>-db -n mariadb -o yaml` reports the last Job's outcome in `.status.conditions`; the Job/pod describe output names the cause.
- **Operator logs** (portable selector, per [mariadb-runbooks.md](mariadb-runbooks.md)): `kubectl get pods -A -l app.kubernetes.io/name=mariadb-operator`, then `kubectl logs -n mariadb-operator -l app.kubernetes.io/name=mariadb-operator`.
- **A red verify job** means the newest dump is missing, fails `gzip -t`, or is stale (>25h) — the failure classes no dump-side job ever reddens (wedged chain, absent CR/operator, prune-everything, at-rest corruption). The verify log line names the folder, file, and cause; start there.

---

## Upgrading MariaDB (version-lock rule)

The backup stack has one version surface, deliberately kept tight:

| Pin | Where | Today |
|---|---|---|
| Operator chart | `apps/manifests/mariadb-operator.yaml` `targetRevision` | 26.3.0 |
| CRDs chart | `apps/manifests/mariadb-operator-crds.yaml` `targetRevision` | 26.3.0 |
| Server image | `apps/mariadb/mariadb-mariadb.yaml` | `mariadb:12.2.2` |
| Verify CronJob image | `apps/{leantime,wordpress-taegost,wordpress-dng}/cronjob-*-backup-verify.yaml` | `mariadb:12.2.2` |

**Rule: bump all four in the same change.** The operator and CRDs charts are version-locked to each other; the server image and the verify CronJob pins must move together (the verify script needs only `sh`, `gzip`, and `stat` — all in the server image — so it rides the server tag).

The dump itself has **no client-image pin to drift**: the operator derives the dump container image from the MariaDB CR's `image` field, so the dump tooling can never be older than the server. The Postgres fleet's `pg_dump`-version coupling does not exist here — it moved to the verify image instead, which is why that pin is in the table.

Schema truth is the **deployed CRD, not upstream docs** — field shapes shift between operator minors (upstream docs describe 26.10.2; this cluster runs 26.3.0). Before committing any new Backup field, validate it on-cluster:

```bash
kubectl explain backup.spec --api-version=k8s.mariadb.com/v1alpha1
```

Both halves of the lockstep are one grep apart:

```bash
grep -rn "mariadb:12" apps/mariadb/ apps/*/cronjob-*-backup-verify.yaml
grep -n "targetRevision: 26" apps/manifests/mariadb-operator.yaml apps/manifests/mariadb-operator-crds.yaml
```

---

## Trust boundary (accepted)

Dumps are plaintext SQL, gzip-compressed — and compression is not encryption — on the Unraid `Backups` share. The share uses one shared SMB credential with `noperm`/0777 semantics, so anything that can mount any `smb-backups` volume can read or modify every database's dumps — including Authentik identities and both WordPress sites' content.

This boundary is **accepted for the on-NAS copy** — the same model and the same acceptance as the Postgres fleet. It is NOT acceptable offsite: the future offsite shipper MUST encrypt dumps client-side before upload. Nothing in `mariadb-dump` output provides confidentiality.

---

## NetworkPolicy contingency

The `mariadb` namespace has no default-deny NetworkPolicy today, so neither the operator-run dump Jobs nor the verify CronJobs need egress rules. If `mariadb` ever gains a default-deny policy:

- the **dump Jobs** need explicit egress for **DNS** and **3306** (they connect to `mariadb-primary`);
- the **verify CronJobs** need DNS only — they speak to nothing over the network. SMB writes need nothing for either: the job pods touch the mounted PVC filesystem, and the SMB CSI **node plugin** does the actual network I/O to Unraid.

---

## Adding a new app

Each app's backup is **three manifest files copied from an existing app plus two schedule decisions**. No script changes, ever.

1. **Copy the three manifests** from any existing app into the new app's directory: `persistentvolumeclaim-<app>-db-backups.yaml`, `backup-<app>-db.yaml`, and `cronjob-<app>-backup-verify.yaml` (copy leantime's trio). All three set `namespace: mariadb` explicitly — keep that, even though the files live in the app's directory.
2. **Set the app-specific values:** resource names (Backup `<app>-db`, PVC `<app>-db-backups`, CronJob `<app>-backup-verify`), the PVC `claimName` in **both** the Backup CR and the verify CronJob, and `spec.databases: [<db>]` — exactly the database created per [mariadb-runbooks.md](mariadb-runbooks.md). **Never omit `databases`:** omitting it backs up ALL databases on the shared cluster. No credentials anywhere: the dump authenticates as root via the cluster's `rootPasswordSecretKeyRef`, and the verify job needs none (read-only, no API access).
3. **Two schedule decisions: a dump slot and a verify slot**, both OUTSIDE 02:00–02:59 ET and clear of the taken slots (dumps 01:05/01:20/01:35, verifies 01:45/01:50/01:55 ET). Take the verify 20–40 minutes after its dump. **DST rationale, again, because this is the step where it gets violated:** 02:00–02:59 ET does not exist on the America/New_York spring-forward night, and Kubernetes silently skips a schedule inside it once a year — no error, just a missing backup. The pre-commit dead-hour check enforces this for Backup CRs and CronJobs alike, and `timeZone: America/New_York` on both is what makes the local-time cron correct year-round — never drop it.
4. **Optionally set verify env overrides:** `MIN_DUMP_BYTES` (floor — ships disabled, leave unset unless this app needs a floor) and `MAX_DUMP_AGE_HOURS` (freshness window — the 25h default is right for nightly cadence). See [Verification layer](#verification-layer) for the semantics.
5. **Add a row to the schedule table** at the top of this document.

---

## Verification record

**2026-12-09 — operational verification pass (Issue 83 acceptance).** Executed ~15:05–15:15 ET, immediately after the cert-wedge recovery completed (cluster Ready, all Backup CRs `Scheduled`, CronJobs generated ~14:35 ET). All fixtures were ephemeral `kubectl apply` test resources (`u6-*`), deleted after the pass; nothing test-made persists in git or the cluster.

1. **One-shot dumps land on the share (R1).** Three ephemeral Backup CRs (no `schedule`) — `u6-test-leantime`, `u6-test-wordpress-dng`, `u6-test-wordpress-taegost` — each completed `1/1` in ~10 s. Share listing from a one-off pod mounting all three PVCs read-only:
   - `leantime-db-backups/backup.2026-12-09T20:05:26Z.sql.gz` — 16,969 B
   - `wordpress-dng-db-backups/backup.2026-12-09T20:05:25Z.sql.gz` — 464,240 B
   - `wordpress-taegost-db-backups/backup.2026-12-09T20:05:25Z.sql.gz` — 1,625,778 B

   These three dumps remain on the share (valid data; the operator's 14-day retention prunes them in due course).
2. **Visible-failure proof (R8 / AE3).** Ephemeral Backup CR `u6-test-bad-ref` with `mariaDbRef.name: nonexistent-mariadb` → Backup CR reports `Complete=False (Failed)` with message **"MariaDB not found"**. Deviation from the plan's prediction: no Job is ever created — the operator fails at reconcile time, one level earlier than "Job fails". The failure is visible on the Backup CR's status either way.
3. **Verify-floor proof (R8 / AE4).** Verify-script Job with `MIN_DUMP_BYTES=999999999` against leantime's real 16,969 B dump → exit non-zero: `ERROR: newest dump ... is 16969 bytes -- below the MIN_DUMP_BYTES floor (999999999).`
4. **Empty-folder proof (R8 / AE4).** Verify-script Job against a fresh `smb-backups` PVC (empty folder) → exit non-zero: `ERROR: no backup.*.sql.gz exists in /backups -- nothing dumped (absent Backup CR, down operator, wedged chain, or pruned folder); no dump-side job could have gone red for this.`
5. **Verify jobs green against real dumps (R8 / AE1 verify half).** `kubectl create job --from=cronjob/<app>-backup-verify` for all three apps → each `Complete 1/1` in ~4 s with `Verify OK: dir=/backups file=... size=...B age=0h`.
6. **Test restore, row-count parity (R8 / AE5).** Newest `wordpress-dng` dump gunzip-piped into a scratch `mariadb:12.2.2` server (one-off pod, emptyDir datadir, backup PVC mounted read-only, `--skip-networking`): `wp_posts=46`, `wp_postmeta=262`, `wp_options=380`, `tables=18` — **exact match** against the live primary. Scratch pod deleted afterward.

   Re-run note (cost an hour if rediscovered): `docker-entrypoint.sh mariadbd &` runs an init dance that starts a **temporary** server on the same socket and then stops it — a naive socket-wait matches the temp server and the restore pipe dies with `ERROR 2026 (HY000): TLS/SSL error: unexpected eof while reading`. Sleep past the init (~45 s) before trusting the socket; the restore procedure above in this doc already sequences this correctly.
7. **Residue.** `smb-backups` has `reclaimPolicy: Retain` — the deleted `u6-empty-test` PVC leaves its (empty) subfolder on the Unraid share. Harmless; remove by hand on the NAS if it bothers you.

Acceptance for [Issue 83](https://github.com/Taegost/homelab-k8s/issues/83) — all criteria met. First scheduled nightly run fired 01:05–01:55 ET the following night as the end-to-end confirmation.

---

## Recovery expectations

- **RPO: up to ~24 hours per database — assuming that night's run succeeded.** Nightly dumps are the recovery layer — a restore loses everything written since that database's last successful nightly dump. A failed dump Job retries within the night, but if every attempt fails, the newest dump can be up to ~48 hours old; until backup-failure alerting exists (Issue 90), failures surface only via Backup/Job status and the verify CronJobs.
- **The Unraid NAS is a single failure domain, and it holds the ONLY copies.** Until the offsite shipper exists, losing the NAS loses the backups along with the cluster. Do not treat the presence of nightly dumps as protection against NAS loss.
