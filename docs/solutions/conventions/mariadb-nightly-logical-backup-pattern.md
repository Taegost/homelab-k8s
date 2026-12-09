---
title: "MariaDB Nightly Logical Backup Pattern: Operator Backup CRs, One Env-Driven Verify Script, Root-Secret Auth"
date: 2026-12-08
last_refreshed: 2026-12-08
category: conventions
module: mariadb
problem_type: convention
component: backup
severity: high
applies_when:
  - "Adding a backup for a new app with a MariaDB database"
  - "Choosing between logical (mariadb-dump) and physical (mariadb-backup) backups"
  - "Scheduling Backup CRs in America/New_York near the 2 AM hour"
  - "Wiring verification for operator-produced backups that go green on anything"
  - "Bumping the mariadb-operator chart, CRDs chart, or MariaDB server image"
tags:
  - mariadb
  - mariadb-operator
  - backups
  - mariadb-dump
  - backup-crd
  - cronjob
  - gitops
  - dst
---

# MariaDB nightly logical backup pattern — operator Backup CRs, one shared verify script, UTC filenames

## Context

The shared MariaDB cluster had primary→replica replication only — it survives node loss, but not cluster-wide loss or an accidental `DROP`. `docs/mariadb-runbooks.md` deferred backups to a nonexistent S3 endpoint, so the three MariaDB databases (leantime, wordpress-taegost, wordpress-dng) shipped with no logical backup at all. Issue 83 landed the fleet: one mariadb-operator `Backup` CR per app dumping nightly (01:05/01:20/01:35 ET) to per-app `smb-backups` PVCs on the Unraid `Backups` share, plus one verify CronJob per app (01:45/01:50/01:55 ET) that reds unless a fresh, gzip-valid dump exists. The Postgres sibling of this pattern is [the CNPG nightly logical backup pattern](cnpg-nightly-logical-backup-pattern.md); the operator procedure is in `docs/mariadb-backups.md`.

The pattern:

- **Native `Backup` CRD — no hand-rolled dump script, no dump image.** The operator reconciles each scheduled Backup into a CronJob → Job: an init container runs `mariadb-dump --single-transaction --events --routines` into the final `backup.<RFC3339 UTC>.sql.gz` filename; a main container compresses, pushes to the PVC, and prunes by filename-parsed date (`maxRetention: 336h` = age-based 14 days). Manifests live in each app's directory with `namespace: mariadb` set explicitly.
- **One shared, env-driven verify script** — ConfigMap `mariadb-backup-verify-script` (`apps/mariadb/configmap-mariadb-backup-verify-script.yaml`). All 3 verify CronJobs mount and run it; per-job environment variables (`BACKUP_DIR`, `MAX_DUMP_AGE_HOURS`, optional `MIN_DUMP_BYTES`) are the only configuration. Read-only by doctrine; the backup PVC is mounted `readOnly: true`.
- **Root-secret auth, and nothing else.** The Backup CRD takes no per-app credential refs; dump jobs authenticate via the MariaDB cluster's existing `rootPasswordSecretKeyRef` (`mariadb-root` / `root-password`).

## Guidance

### The gotcha list

Each of these was a decision with a failure mode behind it. When touching the backup fleet, respect all ten:

1. **Portability-first: logical dumps, never `PhysicalBackup` (decision 2026-12-02).** `mariadb-dump` SQL restores across MariaDB versions and topologies; physical copies made by `mariadb-backup` are format- and version-bound — a physical backup taken on one server version restores only onto that exact version. That is the wrong trade for a homelab whose disaster-recovery model is "ArgoCD rebuilds the cluster, then data is piped back in": the rebuilt cluster may run a newer MariaDB, and the backups must still restore onto it. The `PhysicalBackup` CRD remains unused cluster-wide.

2. **A scheduled Backup IS a CronJob — it inherits the DST gotcha.** mariadb-operator reconciles scheduled Backups into Kubernetes CronJobs with `timeZone` plumbed through, so a Backup scheduled inside 02:00–02:59 ET is silently skipped once a year on the America/New_York spring-forward night — exactly like a hand-written CronJob, with no error anywhere. This is why the pre-commit dead-hour check (`cronjob-schedule-check.sh`) selects `kind: Backup` as well as `kind: CronJob`: a fleet invariant enforced for one resource type and not the other is not enforced. `timeZone: America/New_York` on every Backup is load-bearing — without it the schedule fires in UTC.

3. **The operator's green job ≠ valid dump — no floor, no checksum, no verification of any kind.** Source audit at the deployed tag (v26.3.0): the post-dump pipeline is read → gzip-compress → push → prune, with no size, checksum, or restorability check anywhere; a zero-byte or schema-only dump compresses and pushes green. The verify layer is the compensating control: one env-driven script checking that the NEWEST `backup.*.sql.gz` exists, passes `gzip -t`, and is younger than `MAX_DUMP_AGE_HOURS` (25h default — one clean missed dump stays green, the second consecutive miss reds at ~48h). It is a dead-man's-switch for the failures no dump-side job ever reddens: a wedged `ForbidConcurrent` chain, an absent Backup CR or operator, prune-everything after an operator gap, and at-rest corruption after a green job.

4. **The size floor ships DISABLED — verify checks the backup system, not database content.** `MIN_DUMP_BYTES` defaults to 0 and no app sets it. An empty or freshly provisioned database dumping tiny is a correct green (the runbooks create databases days before apps populate them, so a default floor would false-alarm through every new app's first nights), and a schema-only dump of an emptied database is not a backup failure — content assurance belongs to the 14-day retention window plus restore drills, not a job exit code. An app opts in per-CronJob when a floor is genuinely warranted; an undersized dump is reported, never removed.

5. **Dump publish is half-atomic — `gzip -t` is the net.** The dump init container redirects uncompressed SQL straight into the final `.sql.gz` name from its first byte (non-atomic); only the compress stage publishes atomically (tmp file + rename). A kill mid-dump can strand plain SQL wearing a gzip name — which cannot pass `gzip -t`, so the verify layer reds it, usually the same night since the partial file is the newest one at verify time.

6. **Dump filenames are operator-chosen UTC.** `backup.<RFC3339 UTC>.sql.gz` — browsing the share reads UTC while the schedules read ET. Deliberately not fought: overriding operator naming would couple the repo to operator internals for a cosmetic win. Convert when matching a file to its slot (ET = UTC-4 or UTC-5 by season). Each folder also holds `0-backup-target.txt` — operator bookkeeping, never pruned, ignored by the verify glob; leave it alone.

7. **Auth is root, and there is nothing to get wrong.** The Backup CRD takes no per-app credential refs — the dump authenticates via the MariaDB CR's `rootPasswordSecretKeyRef`. The "wrong secret ref" failure class does not exist on this CRD, so failure proofs use a nonexistent `mariaDbRef.name` instead. The corollary is accepted operator design: a compromise of a backup pod is a compromise of the cluster (root credentials).

8. **Version-lock upgrade rule.** The operator chart, CRDs chart, MariaDB server image, and the 3 verify CronJob image pins move in ONE change. The dump itself has no client pin to drift — the operator derives the dump image from the MariaDB CR's `image` field — so the version coupling moved to the verify image: it pins `mariadb:12.2.2` beside the server and must bump with it. Schema truth is the deployed CRD, not upstream docs (shapes shift between operator minors — upstream documents 26.10.2, the cluster runs 26.3.0); validate new Backup fields with `kubectl explain backup.spec --api-version=k8s.mariadb.com/v1alpha1` before committing.

9. **Known failure class: `innodb_log_file_size` on the log-copy step.** Operator caveat from Issue 83 research: logical-path dump failures have been tied to `innodb_log_file_size`. If dumps fail, check that setting first before deeper debugging. Beyond it, the same default-deny NetworkPolicy contingency and plaintext trust boundary as the Postgres fleet apply: no default-deny in `mariadb` today (dump Jobs would need DNS + 3306, verify Jobs DNS only), and dumps are plaintext on the shared-credential Backups share — accepted on-NAS, client-side encryption mandatory for any future offsite shipper.

10. **Restore drills resolve the live primary dynamically — never hardcode the pod.** The primary moves on failover; during Issue 83 verification the live primary was `mariadb-1`, so a drill that hardcoded `mariadb-0` was aimed at the **replica** and compared against stale data. Ask the cluster which pod is primary right now and exec through that:

    ```bash
    PRIMARY_POD=$(kubectl get mariadb mariadb -n mariadb -o jsonpath='{.status.currentPrimary}')
    kubectl exec -n mariadb "$PRIMARY_POD" -- mariadb -uroot -p"$ROOTPW" \
      -e 'SELECT COUNT(*) FROM `wordpress-dng`.`wp_posts`;'
    ```

    Found by the verification round (fixed alongside the restore-drill rewrite in `docs/mariadb-backups.md`); applies to every step in that doc that execs into the live cluster.

## Why This Matters

- **The un-backed-up state was the norm here until 2026-12.** The runbook deferred backups to an S3 endpoint that was never going to exist — but the Backup CRD always supported PVC/volume storage. A deferral that reads as "blocked on infrastructure" when the capability already exists is worse than no deferral: nobody schedules the work.
- **A green operator job proves nothing about the dump.** Without the verify layer, every failure class that matters — wedged chain, absent CR/operator, prune-everything, at-rest corruption — is invisible until restore time. A green verify job always means a fresh, structurally valid dump exists.
- **The DST skip is invisible for a year.** A Backup scheduled in 02:00–02:59 ET works every night except one, when it simply doesn't fire. Nothing alerts; the gap is found at restore time.
- **Portability is the whole DR model.** The homelab rebuilds from ArgoCD and pipes data back; version-bound physical backups would break that contract on the first server version bump.
- **A drill pointed at the replica reports plausible garbage.** Row counts from a lagging replica look like data loss — or hide it — and send the operator debugging the wrong server mid-recovery. Resolving the primary through the cluster's status (gotcha 10), not a constant in the script, is what keeps a drill honest.

## When to Apply

- Adding a backup for a new app with a MariaDB database — copy the three manifests (PVC, Backup CR, verify CronJob), take a dump slot + verify slot outside 02:00–02:59 ET, add the schedule-table row. Steps are in `docs/mariadb-backups.md` → "Adding a new app".
- Reviewing or modifying any Backup CR, verify CronJob, or the shared verify script ConfigMap.
- Planning a mariadb-operator upgrade or a MariaDB server image bump — all four version pins move together.
- Designing the offsite backup shipper — client-side encryption is a hard requirement.
- Debugging failed MariaDB dumps — check `innodb_log_file_size` first.
- Running a restore drill or comparing restored data against the live cluster — resolve the primary via the MariaDB CR's status before exec'ing; never assume the pod ordinal.

## Examples

Per-app diffs are the complete set — resource names (Backup CR/PVC/CronJob), `databases`, the PVC `claimName` in both files, and the cron minutes. Everything else is byte-identical:

```yaml
# apps/<app>/backup-<app>-db.yaml (excerpt — the only per-app lines)
metadata:
  name: leantime-db
  namespace: mariadb            # NOT the app's namespace — the operator reconciles there
spec:
  schedule:
    cron: "5 1 * * *"           # ET slot, never inside 02:00–02:59
    suspend: false
  timeZone: America/New_York
  databases:
    - leantime                  # exactly this app's DB — omitting backs up ALL databases
  storage:
    volume:
      persistentVolumeClaim:
        claimName: leantime-db-backups    # PVC name = share folder name; permanent
```

One naming subtlety to expect, not "fix": the Backup CR is named `<app>-db` while the verify CronJob is `<app>-backup-verify` and the PVC is `<app>-db-backups` — three suffixes, each load-bearing (the PVC name IS the share folder name, so it can never be renamed casually).

## Related

- `docs/mariadb-backups.md` — the operator process doc: schedule table, retention, manual triggers, restore procedure, new-app steps
- `apps/mariadb/configmap-mariadb-backup-verify-script.yaml` — the shared verify script and its full inline rationale
- `apps/mariadb/mariadb-mariadb.yaml` — server image pin and `rootPasswordSecretKeyRef`
- `docs/solutions/conventions/cnpg-nightly-logical-backup-pattern.md` — the Postgres sibling pattern (replica reads, count-based retention, pg_dump version coupling)
- `docs/solutions/logic-errors/posix-shell-arithmetic-leading-zero-guard.md` — the env-guard class the verify script applies to `MIN_DUMP_BYTES`/`MAX_DUMP_AGE_HOURS` (bare `0` carve-out = floor disabled)
- `docs/mariadb-runbooks.md` — Database/User/Grant provisioning for new apps
- `docs/plans/2026-12-07-001-feat-mariadb-backup-crs-plan.md` — the plan and full decision log (KTD1–KTD8)
