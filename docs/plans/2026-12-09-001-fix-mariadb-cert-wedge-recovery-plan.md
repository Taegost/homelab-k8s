---
title: "fix: MariaDB operator wedge — expired cert on primary + 7-month-stale replica"
type: fix
date: 2026-12-09
branch: fix/mariadb-cert-wedge-recovery
blocks: Issue 83 acceptance (U6 post-implementation tests for PR 95), all MariaDB Backup CRs
---

# fix: MariaDB operator wedge — expired cert on primary + 7-month-stale replica

---

## Standing context (read this first after compaction)

- **Recovery status (2026-12-09): Phases 0–1 done, Phase 2 DROPPED, PR C pending merge.**
  Phase 1 (primary pod delete) un-wedged the operator AND unexpectedly re-established
  replication via full binlog replay from an empty position — no reseed needed (proof in
  Phase 1/2 sections below). Replica caught up 14:15 ET: lag 0, `gtid_slave_pos` ==
  primary, mariadb-0 `2/2`, CR `Ready=True`. Remaining: merge PR C (this branch —
  guard revert + `podIndex: 0` triggers the switchover to mariadb-0), then Phase 4
  (U6 + Issue 83).
- PR 95 (MariaDB Backup CRs + verify layer, Issue 83) is **merged** — main @ 5063311.
  ArgoCD synced everything: 3 Backup CRs, 3 verify CronJobs, 3 backup PVCs. Backup CRs
  report "MariaDB not ready" and generate no CronJobs because the MariaDB CR Ready=False.
- **U6 (post-implementation tests) is pending**, blocked on cluster health:
  3 one-shot dumps via ephemeral Backup CRs (no schedule) → confirm `backup.*.sql.gz` on
  share from one-off pod → nonexistent-`mariaDbRef.name` failure proof → MIN_DUMP_BYTES
  floor-override proof + empty-folder proof → verify jobs green vs real dumps →
  wordpress-dng scratch-restore DRILL (stop at gate, delete pod) → append dated
  verification record to `docs/mariadb-backups.md` → update/close Issue 83.
  Feature plan: `docs/plans/2026-12-07-001-feat-mariadb-backup-crs-plan.md`.
- Verify CronJobs already exist and are ArgoCD-managed: leantime 01:45, wordpress-taegost
  01:50, wordpress-dng 01:55 (America/New_York). PVCs Bound.
- Root password works via: `kubectl exec -n mariadb <pod> -c mariadb -- env MYSQL_PWD="$PW" mariadb -uroot ...`
  (PW from `kubectl get secret -n mariadb mariadb-root -o jsonpath='{.data.root-password}' | base64 -d`).

## Root cause (proven)

**Layer 1 — the Nov 29 wedge (what froze the operator):**

| Time (2026-11-29) | Event |
|---|---|
| 05:40:36 | cert-controller renews leaf certs (90-day life, renewed at ~66%). Old server cert expires exactly 06:40:36 |
| 06:32 | operator starts rolling update (`ReplicasFirstPrimaryLast`): deletes replica pod mariadb-0 |
| 06:40:36 | old server cert expires. mariadb-1 (primary, running since Nov 26, updated LAST by design) keeps serving it from memory |
| 06:40:38 | mariadb-0 recreated with NEW cert (valid) |
| 06:40:43 | operator's TLS verification against mariadb-1 fails (expired cert) → update frozen mid-flight → Ready=False(Updating) since |

Evidence: mariadb-1 error log shows operator pod (10.42.0.44) connecting and aborting
mid-handshake every ~30s ("unauthenticated... closed normally without authentication");
new cert SAN/CA verified clean; wedge minute == old cert expiry minute; operator source
v26.3.0 `pkg/sql/sql.go` — pod-targeted connections use
`mariadb-<i>.mariadb-internal.mariadb.svc.cluster.local` (headless FQDN, matches cert
SAN `*.mariadb-internal...`). NOT a pod-IP issue.

Known upstream: mariadb-operator issue **#2083** (open) — leaf cert renewal only takes
effect on pod restart; feature request for in-place FLUSH SSL. No released fix.

**Layer 2 — latent (predates the wedge by 6 months):**

- mariadb-0 GTID = `0-10-334`; primary mariadb-1 = `0-11-863xxx`. **Zero `0-11-*`
  transactions ever applied on mariadb-0** → replication dead since the **May 2026**
  switchover (PrimarySwitched condition 2026-05-03). Redundancy silently absent ~7 months.
- Why it never self-healed: git/ArgoCD held `spec.replication.primary.podIndex` at 0
  while the operator's `status.currentPrimaryPodIndex` moved to 1 in the May switchover
  (the operator patches BOTH halves — v26.3.0 `triggerSwitchover` writes
  `spec.podIndex` then status; ArgoCD selfHeal reverted the spec half because git
  DECLARED the field, making the operator's write drift). v26.3.0 gates ALL replication
  reconciliation on `IsReplicationSwitchoverRequired()` (spec.podIndex != status
  primary): while mismatched, replica configuration AND replica recovery are both
  skipped (pkg/controller/replication/controller.go:142,
  internal/controller/mariadb_controller_replica_recovery.go:39). Replication roles
  drifted to `Unknown`, so no switchover fired either — a silent total freeze.
  **Fix for this class: never declare `podIndex` in git** (see Phase 3).
- `ReplicationConfigured=True` condition is stale-true from 2026-05-02.
- GTID lineages: originally diagnosed as disjoint — mariadb-1's own counter believed
  to have restarted at `0-11-1` after the May promotion (below mariadb-0's
  `0-10-334`) → strict-mode rejection → "reseed required". **FALSIFIED in Phase 1:**
  GTID sequence numbers are per-domain and monotonic across server IDs — mariadb-1's
  first own transaction after the May promotion was `0-11-335`, the exact sequence
  continuation of mariadb-0's `0-10-334`. With `binlog_expire_logs_seconds=0` the
  primary's binlog holds every event since the promotion, so replay-from-empty
  converges correctly. No reseed was needed.

**Danger identified:** with the update un-wedged, `triggerSwitchover` →
`FurthestAdvancedReplica()` could promote mariadb-0 (sole candidate once replication
status exists) → **7-month-stale data becomes primary**. Both promotion paths must be
disabled during recovery: `updateStrategy.type: Never` (blocks rolling-update switchover)
+ `primary.autoFailover: false` (blocks failover).

## Recovery plan (approved by Mike 2026-12-09)

### Phase 0 — PR A (this branch): guards + docs
`apps/mariadb/mariadb-mariadb.yaml`:
- add `updateStrategy: {type: "Never"}` (enum value verified in v26.3.0 types)
- `replication.primary.autoFailover: false`
- `replication.primary.podIndex: 0 → 1` — align spec with the actual primary.
  Without this the operator skips replication configuration AND replica recovery
  entirely (v26.3.0 `IsReplicationSwitchoverRequired()` gate — see Layer 2 above);
  Phases 1–2 would be dead on arrival. Revert to 0 in Phase 3.
Plus this plan doc and the troubleshooting.md section. NOTE: Ready stays False until
Phase 3 restores the strategy — expected, do not "fix".

### Phase 1 — restart primary
`kubectl delete pod -n mariadb mariadb-1` (~1–2 min outage: leantime, wordpress-dng,
wordpress-taegost). New cert loaded → operator reconnects → with podIndex now matching
(Phase 0), the replication phase finally configures mariadb-0 as a replica of mariadb-1
(this was blocked since May by the switchover-required gate). ~~Expect the replica
threads to fail with GTID strict-mode out-of-order (error 1236)~~ — **prediction
falsified**: the operator's ConfigureReplica started replication from an EMPTY GTID
position (server log: replication starts at GTID position `''`), so no strict-mode
rejection is possible. Both threads came up `Yes` and replayed the primary's entire
retained binlog (~864k transactions in ~77 min wall). mariadb-0's pre-freeze data
(every event through `0-10-334`, where it froze as the demoted primary) was the
correct replay base all along.
Watch: `kubectl get mariadb mariadb -n mariadb` conditions; operator logs
`kubectl logs -n mariadb-operator deploy/mariadb-operator` for "Triggering MariaDB
switchover" — should NOT appear. If operator still wedged after 5 min, restart operator
deployment once (fresh socket), then re-check.

### Phase 2 — PR B: reseed stale replica via documented recovery — DROPPED 2026-12-09

**Not needed.** Phase 1's replay-from-empty converged correctly: mariadb-1's binlog
starts at `0-11-335` (per-domain sequence continuation of mariadb-0's `0-10-334`) and
retention never expires, so the complete post-switchover history was replayable on
mariadb-0's correct pre-freeze base. Caught up 2026-12-09 14:15 ET:
`Seconds_Behind_Master: 0`, `gtid_slave_pos = 0-11-864526` == primary, mariadb-0
`2/2`, CR `Ready=True`. The `bootstrapFrom`/`recovery.enabled` blocks were never
added. Original Phase 2 text, kept for a future occurrence where the binlog history
is genuinely incomplete: add `replication.replica.bootstrapFrom` (PhysicalBackup
template, backup PVC on `smb-backups`) + `replication.replica.recovery.enabled: true`,
then delete the replica's PVC (`kubectl delete pvc -n mariadb storage-mariadb-0
--wait=false`) and pod — the operator restores it from a fresh physical backup of the
primary. Docs: mariadb-operator v26.3.0 `docs/replication.md` "Replica recovery".

### Phase 3 — PR C: restore normal (branch fix/mariadb-cert-wedge-recovery-prc)
Revert PR A guards: delete `updateStrategy` (default `ReplicasFirstPrimaryLast`
returns), `autoFailover: true`, and **comment out `podIndex` entirely** — do NOT
re-declare it. Root-cause insight (Mike's): the May freeze was armed by git
*declaring* podIndex, not by its value. v26.3.0 failover/switchover works by the
operator patching `spec.podIndex` to the promoted pod; a git-declared field makes
that write "drift" that ArgoCD selfHeal (`selfHeal: true` on this app) reverts →
spec/status mismatch → v26.3.0 gates ALL replication reconciliation → freeze.
Undeclared, the field behaves like the operator's other persisted defaults
(`port: 3306`, `suspend: false`, `tls.enabled`, `replication.agent.*` — 23 fields
verified living un-declared on the CR with the app Synced/Healthy): git never
manages it, selfHeal leaves it alone, failover is fully hands-free.

Switchover still fires once from this merge: git removal → nil → operator's
`setSpecDefaults` (v26.3.0 mariadb_controller.go:919, a PERSISTED patch) writes its
default `0` → `0 ≠ status 1` → mismatch → switchover to the now-caught-up mariadb-0
(safe: check 1 below verified lag 0 and GTID parity BEFORE merge). No
`recovery.enabled`/`bootstrapFrom` to keep — Phase 2 was dropped. Operator
completes: switchover to mariadb-0 (brief write pause during `ConfigurePrimary`),
mariadb-1 reconfigured as replica, Ready=True.

Verification — timing matters: merging PR C itself triggers the switchover (the
operator defaulting reintroduces the spec/status mismatch), so run check 1 BEFORE
merging PR C. `ConfigurePrimary` (v26.3.0 config.go:44-58) runs `STOP ALL SLAVES` +
`RESET SLAVE ALL` and resets `gtid_slave_pos` on the promoted pod, so replica checks
on mariadb-0 are only valid pre-promotion:
1. Before merging PR C (mariadb-0, still replica): `SHOW REPLICA STATUS\G` — both
   threads `Yes`, `Seconds_Behind_Source` ~0, `gtid_slave_pos` contains `0-11-*`.
   **EXECUTED 2026-12-09 14:15 ET: threads Yes, `Seconds_Behind_Master: 0`,
   `gtid_slave_pos = 0-11-864526` == primary's `gtid_binlog_pos`. PASS.**
2. After Phase 3 completes and Ready=True (mariadb-1, now the replica): same
   checks on mariadb-1.

### Phase 4 — U6 + Issue 83
Execute U6 per feature plan, append verification record to `docs/mariadb-backups.md`,
update Issue 83, close if acceptance met.

## Prevention (post-recovery, ranked)

1. PrometheusRule: alert MariaDB Ready=False >1h, replication absence/lag, backup job
   staleness (wedge was silent 10 days).
2. Upgrade operator 26.3.0 → 26.10.2 (replication/rolling-update hardening). After
   recovery only — not mid-repair.
3. ~~Keep replica recovery enabled~~ (dropped with Phase 2 — the recovery blocks
   were never added; consider enabling `replication.replica.recovery` as general
   hardening in a separate change).
4. Track upstream #2083 (in-place TLS reload); upgrade when released.

## Diagnosis playbook (what was run, reusable)

```bash
# CR state
kubectl get mariadb mariadb -n mariadb -o jsonpath='{range .status.conditions[*]}{.type}={.status}({.reason}){"\n"}{end}'

# Replication truth on each pod
kubectl exec -n mariadb mariadb-0 -c mariadb -- env MYSQL_PWD="$PW" mariadb -uroot -e "SHOW REPLICA STATUS\G"
kubectl exec -n mariadb mariadb-0 -c mariadb -- env MYSQL_PWD="$PW" mariadb -uroot -e "SELECT @@gtid_binlog_pos, @@gtid_current_pos;"

# Operator behavior
kubectl logs -n mariadb-operator deploy/mariadb-operator --since=2m | grep -vE '"level":"debug"'

# Server-side connection aborts (TLS handshake failures show as unauthenticated)
kubectl logs -n mariadb mariadb-1 -c mariadb --tail=2000 | grep -E 'Aborted connection'

# Cert facts
kubectl get secret -n mariadb mariadb-server-cert -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -dates -ext subjectAltName

# Operator netns probe (ephemeral debug container)
kubectl debug -n mariadb-operator <operator-pod> --image=nicolaka/netshoot:latest --profile=general -- sleep 600
kubectl exec -n mariadb-operator <operator-pod> -c debugger-<id> -- ss -tn
```
