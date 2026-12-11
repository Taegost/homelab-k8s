# Troubleshooting

Cluster-level diagnostics and known gotchas. Add a section here whenever you resolve something non-obvious.

---

## MariaDB operator

### TL;DR — what has actually gone wrong in this cluster

| Incident | Looked like | Actually was | Fix |
|----------|-------------|--------------|-----|
| MariaDB stuck `Ready=False(Updating)` (2026-11-29) | Operator hung / needs restart | Primary pod serving a server cert that expired mid-rolling-update; operator's TLS verification rejects it, update can never finish | Restart primary pod to load the renewed cert. Full runbook: `docs/plans/2026-12-09-001-fix-mariadb-cert-wedge-recovery-plan.md` |
| "Replica" mariadb-0 not replicating | Nov 29 update broke replication | Replication dead since the **May 2026** switchover — zero `0-11-*` GTIDs ever applied; Nov 29 just froze the operator on top | Align `spec.podIndex` with the actual primary and restart the primary pod — operator re-establishes replication; converged via binlog replay 2026-12-09 (no reseed). Reseed only if the primary's binlog history is genuinely incomplete |

If the MariaDB CR is stuck `Ready=False(Updating)` with **zero operator log lines**
(info level) and Backup CRs report "MariaDB not ready" while all pods are 2/2 Running,
suspect a TLS wedge between operator and the **primary** pod before anything else.

### Known issue: operator cert renewal expires the primary's in-memory cert mid-update

**Symptom:** MariaDB CR stuck `Ready=False` / `Updated=False` reason `Updating` for days.
Operator logs silent (no reconcile errors — the failure happens inside the TLS
handshake, below the error-logging layer). All pods Running and Ready. Applications work
fine (they connect via the primary Service and never verify with the operator's client
identity). Operator-generated resources (backup CronJobs, Database/User/Grant syncing)
freeze.

**Cause:** mariadb-operator renews its leaf certificates every ~60 days (90-day life,
renewed at 66%). Renewal only takes effect when a pod restarts — the running `mariadbd`
keeps the old cert in memory. The operator rolls pods via
`updateStrategy: ReplicasFirstPrimaryLast` (replicas first, primary last). If the old
cert **expires inside that window** (or the update is interrupted before the primary is
restarted), the operator can no longer TLS-connect to the primary: every reconcile
aborts mid-handshake. The update that would fix the cert is the thing the cert breakage
blocks — deadlock.

**Diagnosis:**
```bash
# Primary aborting unauthenticated connections from the operator pod IP
kubectl logs -n mariadb mariadb-1 -c mariadb --tail=2000 | grep 'Aborted connection'
# → "[Warning] Aborted connection ... user: 'unauthenticated' host: '10.42.x.x'
#    (This connection closed normally without authentication)"

# Cert validity — compare notAfter against when Ready went False
kubectl get secret -n mariadb mariadb-server-cert -o jsonpath='{.data.tls\.crt}' \
  | base64 -d | openssl x509 -noout -dates

# When did Ready flip?
kubectl get mariadb mariadb -n mariadb -o jsonpath='{.status.conditions[?(@.type=="Ready")].lastTransitionTime}'
```

Confirming signature: the operator connects and aborts every ~30s (client-side TLS
verify failure — the *client* closes, so the server logs "closed normally"), and the
wedge's start time equals the old cert's `notAfter` to the minute.

**Fix:** restart the primary pod (`kubectl delete pod -n mariadb mariadb-<primary>`) so
`mariadbd` loads the renewed cert. Before doing so, disable both promotion paths
(`updateStrategy.type: "Never"` + `replication.primary.autoFailover: false` in
`apps/mariadb/mariadb-mariadb.yaml`) if the replica is stale — otherwise the
now-unwedgeable update flow may switchover to a stale replica
(`FurthestAdvancedReplica` promotes the sole candidate once it has any replication
status). Full guarded procedure:
`docs/plans/2026-12-09-001-fix-mariadb-cert-wedge-recovery-plan.md`.

**Prevention:** upstream mariadb-operator issue #2083 tracks in-place TLS reload
(FLUSH SSL) — upgrade when released. Until then: alert on `Ready=False` > 1h (this
wedge is completely silent), and keep the operator upgraded (v26.10.x hardened
replication/rolling-update orchestration).

### Known issue: broken replica silently never catches up (GTID lineage divergence)

**Symptom:** `ReplicationConfigured=True` condition, both pods Running, but
`SHOW REPLICA STATUS` on the replica returns **zero rows**. No errors anywhere.

**Cause:** after a primary switchover, the operator never re-established replication on
the old primary's pod (observed: switchover 2026-05-03, replication absent since).
`ReplicationConfigured=True` is a stale condition — it does not mean replication is
currently running. Async + semiSync off means nothing surfaces the loss: apps only use
the primary.

Why it never self-healed: the operator patches BOTH `spec.replication.primary.podIndex`
and `status.currentPrimaryPodIndex` on a failover/switchover (v26.3.0
`triggerSwitchover`). Git DECLARED `podIndex: 0`, so ArgoCD selfHeal (`selfHeal: true`)
treated the operator's spec write as drift and reverted it — leaving spec 0 vs status 1.
v26.3.0 gates ALL replication reconciliation on `IsReplicationSwitchoverRequired()` —
while spec.podIndex != status primary, replica configuration AND replica recovery are
both skipped (`pkg/controller/replication/controller.go:142`,
`internal/controller/mariadb_controller_replica_recovery.go:39`). The replication
roles drift to `Unknown`, which also stops any switchover from firing — a silent
total freeze. **Permanent fix (2026-12-09): `podIndex` is NOT declared in git** —
the operator owns it at runtime, exactly like its other persisted defaults (port,
suspend, tls), which selfHeal leaves alone because git never managed them. Check
both fields whenever replication "should have" recovered after a switchover:
```bash
kubectl get mariadb mariadb -n mariadb -o jsonpath='spec={.spec.replication.primary.podIndex} status={.status.currentPrimaryPodIndex}{"\n"}'
```

**Diagnosis (trust GTIDs, not conditions):**
```bash
kubectl exec -n mariadb mariadb-0 -c mariadb -- env MYSQL_PWD="$PW" mariadb -uroot \
  -e "SHOW REPLICA STATUS\G; SELECT @@gtid_binlog_pos, @@gtid_current_pos;"
# Compare against the primary's @@gtid_binlog_pos. Replica pos must contain the
# primary's domain/server sequence (e.g. 0-11-<n>). Absent = never replicated.
```

**Fix (cheapest first):**

1. **Check the lineage before assuming reseed.** Strict mode only rejects when (a) the
   start GTID is missing from the primary's binlog, or (b) a replayed event's sequence
   number is lower than the replica's last applied sequence in that domain. A server-ID
   change alone does NOT trigger rejection — MariaDB sequence numbers are per-domain
   and monotonic across server IDs, so a replica holding `0-10-334` accepts
   higher-sequence `0-11-*` events fine. In the May 2026 switchover the new primary's
   first own transaction was `0-11-335` — the exact sequence continuation of the old
   primary's `0-10-334` — so with never-expiring binlogs the whole post-switchover
   history was replayable. (Initially misdiagnosed here as a counter restart at
   `0-11-1` requiring reseed; falsified 2026-12-09 when un-wedging the operator let
   replication replay from an empty position and converge — no reseed, no 1236.)
2. **Un-wedge + realign:** restart the primary pod (loads the renewed cert), set
   `spec.replication.primary.podIndex` to the actual primary so replication
   reconciliation un-gates, and let the operator's ConfigureReplica re-establish
   replication over the replica's existing data base.
3. **Reseed only if the binlog is genuinely incomplete** (condition (a) above, or an
   observed replication error 1236/1948): configure
   `spec.replication.replica.bootstrapFrom` (PhysicalBackup template) +
   `spec.replication.replica.recovery.enabled: true`, then delete the replica's PVC
   and pod — the operator restores it from a fresh physical backup of the primary.
   Kept as the playbook in
   `docs/plans/2026-12-09-001-fix-mariadb-cert-wedge-recovery-plan.md` (Phase 2
   record — dropped for this incident, not needed).

**Prevention:** alert on replication absence/lag via the exporter metrics (operator
v26.6.0+ exposes replication role labels). Optionally enable
`spec.replication.replica.recovery` + `bootstrapFrom` as automatic-reseed hardening
(not enabled in this cluster as of 2026-12-09).

---

## DNS

### TL;DR — what has actually gone wrong in this cluster

| Incident | Looked like | Actually was | Fix |
|----------|-------------|--------------|-----|
| Authentik migration (2026-04-28) — pod on `ubuntu-server` resolved `postgres-pooler.postgres.svc.cluster.local` to `192.168.5.202` | conntrack race condition | Node's `/etc/resolv.conf` had `search home.diceninjagaming.com`; with `ndots:5` this matched the Pi-hole wildcard before the absolute FQDN was tried | Set DNS Domain to `.` in Proxmox cloud-init; edit `/etc/netplan/50-cloud-init.yaml` |

If a pod is resolving a cluster-internal hostname to `192.168.5.202` (Traefik),
**check the pod's `resolv.conf` search domains first** before assuming conntrack.

---

### Architecture

| Component | Detail |
|-----------|--------|
| In-cluster DNS | CoreDNS — 1 replica, managed by k3s addon controller (`kube-system`) |
| ClusterIP | `10.43.0.10` (service name: `kube-dns`) |
| Upstream DNS | Pi-hole at `192.168.5.247` (primary) and `192.168.5.248` (secondary) |
| Pi-hole wildcard | `*.diceninjagaming.com` → `192.168.5.202` (Traefik ingress) — this is correct and expected |

**Query path (normal):** Pod → kube-proxy → CoreDNS ClusterIP (`10.43.0.10`) → CoreDNS forwards non-cluster domains to Pi-hole.

---

### Known issue: search domain causes wrong IP for cluster-internal hostnames

**Symptom:** A pod consistently resolves a cluster-internal hostname (e.g. `postgres-pooler.postgres.svc.cluster.local`) to `192.168.5.202` (the Traefik ingress IP) instead of the correct ClusterIP. The problem is deterministic on one node and absent on the other.

**Cause:** A node's `/etc/resolv.conf` contains an extra search domain (e.g. `home.diceninjagaming.com`) that gets propagated into pod `resolv.conf` by kubelet. With `ndots:5`, any hostname with fewer than 5 dots triggers search domain expansion before the absolute lookup. `postgres-pooler.postgres.svc.cluster.local` has 4 dots, so the resolver tries:

1. `postgres-pooler.postgres.svc.cluster.local.svc.cluster.local` → NXDOMAIN
2. `postgres-pooler.postgres.svc.cluster.local.cluster.local` → NXDOMAIN
3. `postgres-pooler.postgres.svc.cluster.local.home.diceninjagaming.com` → **Pi-hole wildcard matches → returns `192.168.5.202`**

The absolute lookup (step 4) is never reached.

**Diagnosis:**
```bash
# Check what search domains pods on each node are getting
kubectl exec -n <namespace> <pod> -- cat /etc/resolv.conf

# Check the node's own resolv.conf (SSH to the node)
cat /etc/resolv.conf
resolvectl status
```

**Fix:** Remove the rogue search domain from the node's network configuration. On nodes
provisioned via Proxmox cloud-init, set the **DNS Domain** field to `.` (a single dot) in
the cloud-init tab — this produces `search .` (no domain) on the node, matching the correct
behaviour. Edit `/etc/netplan/50-cloud-init.yaml` directly for an immediate fix without
re-running cloud-init:

```yaml
      nameservers:
        addresses:
          - 192.168.5.1
        search:
          - .
```

```bash
sudo netplan apply
resolvectl status    # confirm the search domain is gone
```

Then restart any affected pods to pick up the corrected `resolv.conf`.

**Prevention:** When provisioning new VMs via Proxmox cloud-init, always explicitly set the
DNS Domain field to `.` rather than leaving it as "use host settings". The Proxmox host's
domain setting propagates into VMs and will corrupt cluster DNS if it matches a Pi-hole
wildcard.

---

### Conntrack race condition (theoretical risk — not yet observed)

**What it is:** Linux conntrack has a race condition with concurrent UDP DNS queries. When a
pod fires A and AAAA record requests simultaneously, kube-proxy NATs both toward the CoreDNS
ClusterIP. If two queries from different pods share a similar 5-tuple at the same moment,
conntrack can deliver the response from one query to the other pod's socket — causing an
arbitrary IP to be returned for an unrelated hostname. Because `*.diceninjagaming.com` is
always in flight (it legitimately resolves to `192.168.5.202`), those responses are the most
common swap target when the race fires.

**Current status:** This cluster has not had a confirmed conntrack incident. The Authentik
migration incident (2026-04-28) initially appeared to match — one pod was consistently
returning `192.168.5.202` for a cluster-internal hostname — but investigation showed the
actual cause was the search domain issue documented above. Pods use `10.43.0.10` directly
through kube-proxy, so the theoretical risk exists but has not materialised in practice.

**What we tried:** NodeLocal DNSCache was deployed (lablabs Helm chart,
`lablabs.github.io/k8s-nodelocaldns-helm`) and ran successfully as a DaemonSet. However,
it did not resolve the incident and was subsequently removed. The reasons it was ineffective:

1. The lablabs chart sets up NOTRACK iptables rules for the link-local IP (`169.254.20.11`)
   but does **not** configure k3s to inject that IP into pod `resolv.conf`.
2. Both nodes' pods still showed `nameserver 10.43.0.10` — the agent was running but
   intercepting nothing.
3. Making it effective would require adding `cluster-dns=169.254.20.11` to
   `/etc/rancher/k3s/config.yaml` on every node and restarting k3s — an out-of-band,
   non-GitOps step.
4. The root cause turned out to be the search domain, not conntrack, so the fix wasn't needed.

The archived manifests live in `archived/nodelocaldns/` if this ever needs to be revisited.

**If conntrack does become a confirmed problem:** Deploy NodeLocal DNSCache and additionally
configure every k3s node's kubelet to use `169.254.20.11` as the cluster DNS:

```bash
# Add to /etc/rancher/k3s/config.yaml on every node, then restart k3s / k3s-agent
kubelet-arg:
  - "cluster-dns=169.254.20.11"
```

Without this kubelet change, pods still use `10.43.0.10` and the conntrack path is unchanged
regardless of whether the DaemonSet is running.

---

### Troubleshooting DNS resolution from inside a pod

Run a throwaway debug pod (uses `dnsutils` which includes `dig` and `nslookup`):

```bash
kubectl run dns-debug --image=registry.k8s.io/e2e-test-images/jessie-dnsutils:1.3 \
  --restart=Never -it --rm -- bash
```

Inside the pod:

```bash
# Check what DNS server the pod is using
cat /etc/resolv.conf

# Test cluster-internal resolution
nslookup kubernetes.default.svc.cluster.local

# Test external resolution
nslookup github.com

# Get full resolution path with timing (useful for diagnosing timeouts)
dig kubernetes.default.svc.cluster.local +stats

# Check which IP a hostname resolves to
dig +short sonarr.home.diceninjagaming.com
# Expected: 192.168.5.202 (Traefik) — this is correct for *.diceninjagaming.com
```

---

### Gotchas

**`*.diceninjagaming.com` always resolves to `192.168.5.202` — this is correct.**
Pi-hole has a wildcard DNS record pointing all `*.diceninjagaming.com` subdomains to the
Traefik ingress IP. Any pod querying a `diceninjagaming.com` hostname will receive
`192.168.5.202`. This is only a problem when a node search domain causes a cluster-internal
FQDN to be expanded into a `*.diceninjagaming.com` match before the absolute lookup is tried
(see search domain issue above).

**CoreDNS is managed by the k3s addon controller, not ArgoCD.**
The CoreDNS `Deployment` in `kube-system` is owned by k3s's `objectset.rio.cattle.io` addon
controller. Direct edits via `kubectl` or ArgoCD patches will be reverted. Changes to CoreDNS
configuration must go through a `coredns-custom` ConfigMap (for Corefile changes) or the
addon manifest on the server node at `/var/lib/rancher/k3s/server/manifests/`.

---

## ArgoCD Sync Wave / SealedSecrets

### SealedSecret deploys at wave 0 instead of its declared wave

**Symptom:** An app's first-ever sync fails. MariaDB `User` or `Grant` CRDs (wave `-2`)
report that the credentials `Secret` doesn't exist. Manually syncing the `SealedSecret`
alone lets everything else proceed. The `SealedSecret` manifest has
`argocd.argoproj.io/sync-wave: "-3"` in it but ArgoCD ignores it.

**Cause (confirmed — wordpress-taegost, 2026-05-22):** The sync-wave annotation was placed
inside `spec.template.metadata.annotations` rather than the `SealedSecret` resource's own
`metadata.annotations`. `spec.template.metadata.annotations` is kubeseal's passthrough
mechanism — it propagates to the decrypted `Secret`, not to the `SealedSecret` resource.
ArgoCD reads wave ordering only from the top-level `metadata.annotations` of the resource it
is syncing, so it treated every affected `SealedSecret` as wave `0`.

**Affected resources (fixed in this commit):**
- `apps/wordpress-taegost/sealedsecret-wordpress-taegost-db-credentials.yaml` — wave `-3`
- `apps/wordpress-taegost/sealedsecret-wordpress-taegost-keys.yaml` — wave `-1`
- `apps/wordpress-taegost/sealedsecret-wordpress-taegost.yaml` — wave `-1`
- `apps/wordpress-dng/sealedsecret-wordpress-dng-db-credentials.yaml` — wave `-3`
- `apps/wordpress-dng/sealedsecret-wordpress-dng.yaml` — wave `-1`
- `apps/wordpress-dng/sealedsecret-wordpress-dng-keys.yaml` — wave `-1`

**Fix:** Add `argocd.argoproj.io/sync-wave` to `metadata.annotations` directly on the
`SealedSecret` resource. The `spec.template.metadata.annotations` copy can remain — it
correctly propagates the wave to the underlying `Secret` and does no harm.

**Prevention:** See `docs/sealed-secrets.md` — "ArgoCD Sync Wave Ordering" section. When
creating any new `SealedSecret` that needs wave ordering, always add the annotation in both
locations.

**Diagnosis:**
```bash
# Check where the sync-wave annotation actually lives on a SealedSecret
grep -A5 "^metadata:" apps/<app>/sealedsecret-*.yaml | grep sync-wave
# If the only hit is indented under "spec:" → the annotation is in the wrong place
grep -n "sync-wave" apps/<app>/sealedsecret-*.yaml
```

---

## MongoDB 8 Pods Crash-Looping on Startup

### MongoDB 8 exits with SIGILL (Illegal instruction)

**Symptom:** MongoDB 8.x pods fail to start and enter `CrashLoopBackOff`. The
mongod container exits immediately — `kubectl logs` shows nothing or a truncated
startup line. The kernel logs on the node contain:

```
traps: mongod[<pid>] trap invalid opcode ip:<addr> sp:<addr> error:0 in mongod[<addr>+<offset>]
```

The operator logs show the replica set never initialising because all three pods
are crash-looping:

```
kubectl logs -n psmdb-operator -l app.kubernetes.io/name=percona-server-mongodb-operator
```

**Cause (confirmed — 2026-05-23):** MongoDB 8.x binaries are compiled for the
`x86-64-v3` microarchitecture level (requires AVX, AVX2, BMI, FMA, F16C, LZCNT,
MOVBE, XSAVE). Many hypervisors default to a v2-level CPU type (e.g. Proxmox
defaults to `x86-64-v2-AES`), which lacks several of these instruction sets —
notably AVX and AVX2. When the mongod binary executes an instruction not present
on the vCPU, the kernel delivers `SIGILL` and the process dies.

This applies to all cluster nodes that share the same VM CPU type. The operator
sees all three pods crash-looping and cannot form the replica set.

**Verify CPU compatibility from inside a node:**

```bash
# SSH to any Kubernetes node and run:
grep -o 'avx[^ ]*' /proc/cpuinfo | sort -u
```

If the output includes both `avx` and `avx2`, the CPU supports x86-64-v3 and
MongoDB 8 will run. If either is missing, the CPU is at x86-64-v2 or lower.

**Fix:** Change the VM CPU type to `x86-64-v3` (or `host`) in your hypervisor:

- **Proxmox:** Shut down the VM → **Hardware → Processors → Type** → change from
  `x86-64-v2-AES` to `x86-64-v3` → start the VM.
- **Other hypervisors:** Look for the CPU model or CPU feature level setting in
  the VM configuration. Set it to `x86-64-v3`, `host`, or `host-passthrough`.
  Consult your hypervisor's documentation for the exact setting name.

The mongod pods will start successfully on next attempt. No manifest changes
required — this is a host-level fix.

**Prevention:** All Kubernetes node VMs should expose `x86-64-v3` (or `host`)
CPU features to the guest. This provides the instruction set expected by modern
server software — MongoDB 8 and increasingly other database and ML workloads. If
the hypervisor or bare-metal host does not support x86-64-v3, use MongoDB 7.x
instead; it only requires x86-64-v2. See `docs/mongodb-runbooks.md`.

---

## MongoDB Replica Set ID Mismatch

### Cluster stuck in `error` state with `InvalidReplicaSetConfig` in mongod logs

**Symptom:** ArgoCD shows the `perconaservermongodb` (psmdb) resource as `Degraded`
or in `error` state. Pod logs contain the error:

```
replica set IDs do not match, ours: <id-A>; remote node's: <id-B>
```

The operator logs show:

```
Reconcile Cluster: handle ReplicaSetNoPrimary: get standalone mongo client:
ping mongo: connection() error occurred during connection handshake:
auth error: sasl conversation error: AuthenticationFailed
```

And mongod logs from the failing pod show:

```
UserNotFound: Could not find user "clusterMonitor" for db "admin"
ReadConcernMajorityNotAvailableYet: Read concern majority reads are currently not possible.
collection [local.oplog.rs] not found
```

**Cause (confirmed — 2026-05-24):** The SealedSecrets referenced by the
`PerconaServerMongoDB` CRD (`spec.secrets.users`, `spec.secrets.keyFile`,
`spec.secrets.encryptionKey`) were deployed **without sync wave annotations**.
ArgoCD applied the CRD and SealedSecrets concurrently. The Percona operator saw
the CRD before the SealedSecret controller had decrypted the secrets into actual
Kubernetes Secrets. The operator auto-generated random credentials (including a
random keyfile) and bootstrapped the replica set with them.

When the SealedSecret controller eventually decrypted the real secrets, the
operator detected the mismatch and attempted to reconfigure the cluster. This
resulted in a split-brain:

- Some pods stored the auto-generated credentials and their associated
  `replicaSetId` in their local database.
- Other pods (or the same pods after restart) stored the real credentials
  and a different `replicaSetId`.
- The operator could not authenticate to fix the cluster because the
  credentials in the Secret no longer matched what mongod expected.
- The operator also created an `internal-mongodb-users` shadow secret
  containing cached auto-generated values, which survived naive cleanup.

**Fix — GitOps method (no sync pauses, no kubectl patching ArgoCD):**

**Step 1 — Remove the CRD from git so ArgoCD prunes it:**

```bash
mv apps/percona-mongodb/perconaservermongodb-mongodb.yaml /tmp/perconaservermongodb-mongodb.yaml.bak
git checkout -b fix/mongodb-replica-set-reset
git rm apps/percona-mongodb/perconaservermongodb-mongodb.yaml
git commit -m "fix: temporarily remove MongoDB cluster CRD to reset replica set"
git push -u origin fix/mongodb-replica-set-reset
```

Wait for ArgoCD to sync and prune the `PerconaServerMongoDB` resource
(all mongodb pods terminate).

**Step 2 — Wipe PVCs and secrets from the cluster:**

```bash
# Verify no mongodb pods remain
kubectl get pods -n mongodb
# Should show "No resources found"

# Delete stale PVCs (contain wrong replicaSetId)
kubectl delete pvc --all -n mongodb

# Delete all Secrets — including the internal-mongodb-users shadow secret
# the operator created from auto-generated values
kubectl delete secret --all -n mongodb

# Wait a few seconds for SealedSecret controller to repopulate from sealed secrets
sleep 5
kubectl get secret -n mongodb
# Should show: mongodb-users, mongodb-keyfile, mongodb-encryption-key
```

**Step 3 — Restore the CRD in git so ArgoCD re-creates it:**

```bash
cp /tmp/perconaservermongodb-mongodb.yaml.bak apps/percona-mongodb/perconaservermongodb-mongodb.yaml
git add apps/percona-mongodb/perconaservermongodb-mongodb.yaml
git commit -m "fix: restore MongoDB cluster CRD with clean bootstrap"
git push
```

ArgoCD syncs, operator bootstraps a fresh 3-node replica set with all secrets
present and consistent. The sync wave annotations (added in commit `eb9faa2` — "fix: add sync wave annotations to MongoDB secrets and cluster CRD")
ensure SealedSecrets decrypt at wave `-3` before the CRD applies at wave `-2`,
preventing recurrence.

**Step 4 — Merge to main:**

```bash
# Create PR from fix/mongodb-replica-set-reset → main
# After merge, ArgoCD reconciles and the cluster reaches ready state
```

**Prevention:** Every `SealedSecret` that a CRD or operator reads must carry an
`argocd.argoproj.io/sync-wave` annotation in `metadata.annotations` set to `-3`
(or at least one wave earlier than the consuming CRD). See the sync wave
annotation checker in `docs/sealed-secrets.md` and the mandatory pre-commit
verification in `CLAUDE.md`.

**Diagnosis — check replica set IDs across pods:**

```bash
CLUSTER_ADMIN_PASSWORD=$(kubectl get secret mongodb-users -n mongodb \
  -o jsonpath='{.data.MONGODB_CLUSTER_ADMIN_PASSWORD}' | base64 -d)

for pod in mongodb-rs0-0 mongodb-rs0-1 mongodb-rs0-2; do
  echo "=== $pod ==="
  kubectl exec -n mongodb $pod -c mongod -- \
    mongosh -u clusterAdmin -p "$CLUSTER_ADMIN_PASSWORD" \
    --authenticationDatabase admin \
    --eval 'db.getSiblingDB("local").system.replset.findOne()._id' \
    --quiet 2>/dev/null || echo "FAILED"
done
```

If two pods show the same `_id` and a third shows a different one (or all three
differ), the replica set is split-brained and needs the full reset procedure above.

---

## Longhorn Volumes

### Volume stuck with "already mounted or mount point busy" — multipathd interference

**Symptom:** Pod crashloops with `MountVolume.MountDevice failed: already mounted or mount point busy`. `/proc/mounts` and `findmnt` show nothing mounted at the target path. Longhorn UI shows the volume as attached. Same globalmount GUID persists across pod restarts.

**Cause:** `multipathd` claims Longhorn block devices via device-mapper, preventing the CSI driver from mounting them. Device-mapper mappings survive daemon restarts — disabling the service alone doesn't clear them.

**Fix:** Disable `multipathd` on all nodes AND remove stale device-mapper entries (`dmsetup remove`). Full procedure in [`docs/troubleshooting/troubleshooting-longhorn-stale-mount.md`](troubleshooting/troubleshooting-longhorn-stale-mount.md).

### ext4 `lost+found` breaks apps that expect an empty data directory

Longhorn volumes formatted with ext4 contain a `lost+found` directory at the
volume root, owned by root:root (mode 700). An application that checks whether
its data directory is empty will see `lost+found` and assume existing data is
present — it then tries to read metadata files that don't exist and fails.

**Symptoms:**
- App fails on startup with "failed to infer version" or "database not found"
- PVC is brand new or was just recreated
- `lost+found` directory visible if you can exec into the pod or inspect the volume

**Affected apps:** Meilisearch (v1.35.1 confirmed; earlier versions likely)

**Fix:** Point the app's data path at a subdirectory of the volume. The app
creates the subdirectory on first start (it has write permission via `fsGroup`),
and `lost+found` stays harmlessly at the volume root.

```yaml
# Before (broken):
env:
  - name: MEILI_DB_PATH
    value: /meili_data

# After (fixed):
env:
  - name: MEILI_DB_PATH
    value: /meili_data/db
```

**General rule:** Any app that initializes a database on an empty volume should
store its data in a subdirectory, not at the volume root. This avoids the
`lost+found` false-positive on ext4-formatted volumes.

### Containers that default to root need explicit `runAsUser`

Images that run as root by default (most official Docker images: `python:*-slim`,
`node:*-alpine`, `postgres:*-alpine`, `redis:*-alpine`) will be rejected by
Kubernetes when `runAsNonRoot: true` is set without an explicit `runAsUser`.

**Symptoms:**
- Pod stuck in `CreateContainerConfigError` or init container fails immediately
- Event: `container has runAsNonRoot and image will run as root`
- Container never produces logs

**Fix:** Always set `runAsUser` and `runAsGroup` alongside `runAsNonRoot: true`
when the image doesn't declare a non-root `USER` in its Dockerfile.

```yaml
# Broken — image runs as root, Kubernetes rejects:
securityContext:
  runAsNonRoot: true

# Fixed — explicit UID, Kubernetes sets the process UID:
securityContext:
  runAsUser: 1000
  runAsGroup: 1000
  runAsNonRoot: true
```

**Note:** `redis:*-alpine` is an exception — it runs as the `redis` user (UID
999). Still set `runAsUser: 999` explicitly; don't rely on defaults.

**Check an image's user before writing the securityContext:**
```bash
docker inspect <image> | jq '.[0].Config.User' 2>/dev/null
# Or check the Dockerfile: grep "^USER" Dockerfile
```
Empty string or `"0"` → image runs as root → set `runAsUser`.

---

## Plane

Plane CE project management platform initial deployment troubleshooting (June 2026). Full details in [`docs/troubleshooting/troubleshooting-plane.md`](troubleshooting/troubleshooting-plane.md).

### TL;DR — what has actually gone wrong

| Incident | Looked like | Actually was | Fix |
|----------|-------------|--------------|-----|
| RabbitMQ crash-loop (×3) | OOMKill → still crashing after memory fix → still crashing after DAC fix | (1) cgroup-blind watermark (2) probes need `CAP_DAC_OVERRIDE` to read cookie (3) default 1s probe timeout too short for `rabbitmq-diagnostics` | Absolute watermark ConfigMap + `DAC_OVERRIDE` capability + `timeoutSeconds: 10` + CPU 1000m |
| plane-admin/web crash | Nginx config error | `setgid(101)` needs `CAP_SETGID` + `CAP_SETUID` — only `CHOWN` was added | Add `SETGID` + `SETUID` |
| plane-live crash (×3) | No logs → env error → 404 on probes | (1) Zero env vars injected (2) `API_BASE_URL` required but missing (3) WebSocket server — HTTP probes always 404 | `envFrom` + `env` blocks; add `API_BASE_URL` to ConfigMap; TCP socket probes |
| plane-space crash (×2) | Readiness probe 404 → connection refused/timeout | (1) Router `basename="/spaces/"` — `/` returns 404 (2) API down → page render hangs → probe timeout | Probe path `/spaces/` + `timeoutSeconds: 10` |
| plane-api crash (×3) | RabbitMQ connection refused → SECRET_KEY error → health probe 404 | (1) RabbitMQ cascade (2) `SECRET_KEY` env not mapped (3) `/api/health/` doesn't exist in v1.3.1 | Fix RabbitMQ; map `SECRET_KEY` → `live-server-secret-key`; probe path `/` |
| ArgoCD sync stuck | OutOfSync — Job can't update | Kubernetes Jobs have immutable `spec.template` — can't patch completed Job | `kubectl delete job plane-migrator -n plane` |
| Admin setup blank page | React hydration error / loading spinner | Admin React Router `basename="/god-mode/"` can't match URL `/god-mode` without trailing slash. Upstream fix in [PR #9070](https://github.com/makeplane/plane/pull/9070) | Type `/god-mode/` with trailing slash in browser |

**Key takeaways:** Always check what `/proc/meminfo` reports from inside a container vs the cgroup limit. Never assume Kubernetes probe defaults (`timeoutSeconds: 1`) are sufficient for CLI-based exec probes. Always verify probe paths return 2xx from inside the container. Capabilities dropped by default (`ALL`) must be explicitly re-added for every syscall the process makes — dropping `DAC_OVERRIDE` silently breaks root's ability to read non-root files.

---

## arr-stack

### Bazarr crash-loops — container dies at exactly ~120s, never reaches Ready

**Symptoms:** Bazarr pod crash-loops (~320 restarts/day), liveness probe
fails with `context deadline exceeded (Client.Timeout exceeded while
awaiting headers)` on `/api/system/ping` once the port is bound. Container
exit code 0 / reason `Completed` (graceful s6 SIGTERM handling masks the
kubelet kill). CPU pegged at the cgroup limit during startup; memory normal.

**Root cause:** Bazarr's startup library scan runs ~106 Python worker
threads over the multimedia SMB mount, which commit 8cc4d51 configured
with `cache=none` (every directory walk = network round trip). The scan
starves the Python GIL, so the HTTP event loop cannot answer the probe
within the default 1s timeout. Liveness kills the container at
`initialDelay 30 + 3 × 30s = ~90s` — always mid-scan; the restart resets
the scan to zero, so it never finishes. Extra CPU quota doesn't help: only
one Python thread runs bytecode at a time regardless of cores.

**Fix:** `startupProbe` with a 30-min budget (10s × 180) + explicit
`timeoutSeconds: 3` on readiness/liveness. While the startupProbe hasn't
passed, kubelet runs no liveness/readiness probes at all. Full write-up:
[`docs/solutions/performance-issues/bazarr-crash-loop-startup-probe-gil-smb.md`](solutions/performance-issues/bazarr-crash-loop-startup-probe-gil-smb.md).
Same risk class: Sonarr/Radarr/Whisparr share the mount (they survive only
because .NET answers probes from its thread pool).

---

## SearXNG

### TL;DR — what has actually gone wrong in this cluster

| Incident | Looked like | Actually was | Fix |
|----------|-------------|--------------|-----|
| Empty/0 results from named engines (2026-09-03) | WAN IP reputation blocks (DDG CAPTCHA, karmasearch 403) | Real for DDG/karmasearch/startpage; google was mislabeled — the scrape engine upstream-disabled itself | PR #65 pruned dead engines; DDG re-enabled 2026-11-30 (PR #79) after IP flag decayed + upstream fix |
| google returns 0, no errors in logs (2026-11-30) | IP blocking again | Upstream breakage: Google serves the engine a JS-only redirect shell (HTTP 200, `/httpservice/retry/enablejs`), parser finds nothing, logs nothing | Wait for upstream engine fix + image bump (issue #6835). google cse covers Google results meanwhile |
| brave `TooManyRequests` (2026-11-30) | Rate-limiting / IP flag | Upstream engine bug fixed 2026-10-19 (d47cb96); our image was 3 months stale | Image bump 2026.9.3 → 2026.11.29 (PR #78) |
| `duckduckgo` pin returns healthy count while DDG is removed | DDG working | `engines=` pin silently falls back to the whole category when the engine isn't in the loaded set | Cross-check the remove list; a removed engine can fake a healthy number |
| GUI Preferences shows engines unchecked that config enables | Config not applied | Browser cookie holds a stale saved engine set | GUI Preferences → Restore defaults |

### Engine verification method (the whole session's playbook)

1. **Per-engine loop, fresh query** (recently-used queries come from the
   Valkey cache and prove nothing):

   ```bash
   for e in "duckduckgo" "google cse" brave bing mojeek; do
     curl -sG "https://searxng.diceninjagaming.com/search" --data-urlencode "q=<FRESH QUERY>" \
       --data-urlencode "format=json" --data-urlencode "engines=$e" \
       | python3 -c "import sys,json;print('$e:',len(json.load(sys.stdin).get('results',[])))"
   done
   ```

   Pin with `engines=` tests engine *reachability* — it bypasses the
   disabled flag. Default-search inclusion is only proven by an unpinned
   query plus the engine Counter.

2. **Logs for the smoking gun** (which failure class):

   `kubectl logs -n searxng -l app=searxng --since=1h | grep -iE "captcha|denied|suspended|TooMany"`

3. **Decision order before blaming the WAN IP:**

   1. Stale image: check the pinned tag date vs upstream releases — engine
      breakage is fixed upstream within weeks and looks exactly like an IP
      block. Diff upstream engine-file history (GitHub commits API, path
      filter) between our tag and current.
   2. Cross-instance evidence: `searx.space/data/instances.json` per-engine
      `error_rate` — a failure common across many public instances on
      multiple versions = upstream breakage. Caveat: public-instance rates
      reflect public-scale volume; brave failed 11/12 public instances the
      same day it worked fine here.
   3. Faithful engine replay from a shell with the same egress IP:
      read the engine's `request()` at our image commit (raw.githubusercontent
      URL), replay it with `curl_cffi` + the engine's impersonation, and
      count the engine's parser markers in the response. `pip install
      curl_cffi` if needed. Only *after* an image bump + common-failure
      evidence does CAPTCHA/AccessDenied in logs point at IP reputation.
   4. IP-reputation recovery: same egress IP from a home LAN browser, visit
      the engine, solve the CAPTCHA if offered.

4. **Failure signatures worth memorizing:**

   | signature | meaning |
   |---|---|
   | 0 results, zero log lines, HTTP 200 upstream | parser/upstream breakage (google JS-wall case) |
   | `SearxEngineTooManyRequestsException` | can be engine bug (brave case) — check upstream before blaming volume |
   | `SearxEngineAccessDeniedException` / 403 | IP reputation OR engine bug (bitbucket-style login wall, sourcehut 404) — replay to discriminate |
   | engine pin returns healthy count | removed-engine fallback lie — verify against the remove list |
   | silent 200 + tiny body | login shell (bitbucket) or JS shell — inspect the actual page text |

### Engine-config semantics (why settings behave the way they do)

- `use_default_settings` (mapping form) + `engines.remove` prunes engines;
  a user `engines:` block with matching `name` merges over the default via
  recursive `update_dict` (searx/settings_loader.py) — override `disabled`
  and `categories` by name.
- Category `general` = fires on every default search. Upstream disables
  big-name engines for *public-instance* reliability; a private instance
  overrides them back on, one by one, after live verification from our IP.
- SearXNG has no FlareSolverr hook (zero code matches, verified); CAPTCHA
  recovery is browser-from-same-IP, and engine re-adds should wait for
  upstream fixes (e.g. DDG: firefox impersonation fix 2d500cb).

### Full engine inventory, rationale, and do-not-re-enable list

See `docs/searxng.md`.

---

## fastCRW

### MCP client misconfigured — search tool dead, scrape works

**Symptom:** `firecrawl_search` fails on every call with
`Invalid search request: unknown variant 'alexandria'`, while
`firecrawl_scrape` works. Tool names are `firecrawl_*` (Firecrawl's client)
instead of `crw_*` (fastCRW's own `crw-mcp` client).

**TL;DR — what has actually gone wrong**

| Incident | Looked like | Actually was | Fix |
|----------|-------------|--------------|-----|
| Search dead (2026-12-11) | fastCRW 0.55.0 server bug | Claude Code's `fastcrw` MCP connection served by Firecrawl's `firecrawl-mcp` from `~/.claude.json` (user scope), which always appends `alexandria` to search `sources` — the server's strict enum rejects it. The `crw-mcp` entry in `~/.claude/settings.json` never ran (name collision, other file wins) | One config home per name; remove stale user-scope entries; `crw-mcp` with `CRW_API_URL`/`CRW_API_KEY` (NOT the `FASTCRW_*` names the vendor docs show); restart Claude Code |

Full write-up: `docs/solutions/integration-issues/fastcrw-mcp-client-config-mismatch.md`.
Setup reference: `docs/fastcrw-mcp.md` → "Claude Code client setup".

Key check: `claude mcp get fastcrw` prints the effective definition (Scope +
Command) — the file you edited may not be the one being read.

---

## Hermes Agent

### Honcho peer routing — Desktop sessions write to a ghost `uid-10000` peer

**Symptom:** New Desktop chats keep writing to a peer named `uid-10000`
instead of the canonical peer — turn-start memory injection shows the
ghost peer's (divergent) representation, and `user`-scope memory search
from Desktop returns the ghost peer's content while other surfaces see
the canonical peer's.

**TL;DR — what has actually gone wrong**

| Incident | Looked like | Actually was | Fix |
|----------|-------------|--------------|-----|
| Desktop memory split (2026-11-30) | `userPeerAliases` edit ignored — suspected config-not-reloaded, then a JWT-claim bypass | Alias keys are matched against the **raw** runtime identity **before** sanitization. Desktop identifies the machine owner as `uid:10000` (colon); the peer name `uid-10000` is its sanitized ghost, so a hyphenated alias key never matches and the resolver falls through to the sanitized raw ID — the ghost peer | Key the alias by the raw ID: `"uid:10000": "<peer>"` (keeping the hyphen key too is harmless), restart the agent, verify in a **new** chat — peer binding is fixed at session creation |

Full write-up: [`docs/troubleshooting/hermes.md`](troubleshooting/hermes.md) —
"Honcho peer routing" (2026-11-30). Configuration guidance:
[`apps/honcho/README.md`](../apps/honcho/README.md) — "Gateway Identity
Mapping" / "`userPeerAliases` keys are raw runtime IDs".

---

## Application Configuration

### Wrong env var names — app connects with defaults, not configured values

**Symptoms:** App connects with default credentials ("no such user", "access
denied"), uses default database name, or ignores configured values. Despite
SealedSecret having the correct values, the app acts like it wasn't configured.

**Root cause:** The manifest sets env var names that don't match what the app
reads. Every app uses its own naming convention — `DB_USER` vs `POSTGRES_USER`
vs `PGUSER`, `DB_NAME` vs `POSTGRES_DB` vs `PGDATABASE`. There is no standard.

**Fix:** Read the app's configuration in tiered order:
1. Dockerfile — `ENV` defaults
2. Example config (e.g., `librechat.example.yaml`) — documented env var names
3. Helm values.yaml or docker-compose.yml — working env var names
4. Config source code (`config.py`, `config.js`) — only when tiers 1-3 are silent

Never assume `DB_*` prefix. Never copy env var names from another app.

### CRD field format errors — operator rejects the resource

**Symptoms:** ArgoCD shows OutOfSync with "required value", "invalid type", or
"some validation rules were not checked." The operator refuses to apply the CRD.

**Root cause:** Nested field structure doesn't match the CRD schema. Common
pattern: wrapping direct fields in an unnecessary object level. Example:
`roles: [{ role: { name: "readWrite", db: "LibreChat" } }]` when the schema
expects `roles: [{ name: "readWrite", db: "LibreChat" }]`.

**Fix:** Check the operator's CRD documentation or existing working examples in
the repo for the exact field format. Never guess nesting — a validated working
example is authoritative.

### Config schema violations at app startup

**Symptoms:** App logs ZodError/validation errors on its config file and exits.
"The config file at /app/config.yaml is invalid."

**Root cause:** Config file values don't match the app's expected schema. Common
patterns:
- Field set to empty string (`""`) but schema expects an object or the field to
  be omitted entirely
- Array field is empty (`[]`) but schema has `min: 1` requirement
- Required field is missing but was assumed to have a default

**Fix:** Read the app's example config file and check field types. An empty
string is not the same as an omitted optional field. Arrays may have minimum
length requirements. When in doubt, start from the example config and only
change the values you need.

---

## WordPress

### wp-admin spins indefinitely (no error, no timeout)

**Symptom:** Frontend loads fine. Any `/wp-admin` page shows an infinite spinner.
No errors in WordPress logs, pod logs, or PHP error logs. Browser dev tools show
the request hanging — no HTTP error code returned.

**Root cause (two-fold):**

1. **Slow loopback requests:** WordPress makes HTTP requests to its own public
   domain (e.g. `https://taegost.com/wp-cron.php`). In Kubernetes, these leave
   the cluster, hit the public load balancer, and return — adding significant
   latency per request. Multiple such loopbacks (cron, Site Health, plugin update
   checks) stack up and exhaust PHP execution time or deadlock.

2. **Defective plugin:** Even after loopback speed is fixed, a rogue plugin can
   stall during `admin_init` or a scheduled task. In the confirmed case
   (taegost.com, 2026-06-01), **WP Dark Mode** (`wp-dark-mode/plugin.php`) was
   the culprit.

**Diagnosis — test loopback speed:**

```bash
kubectl exec -it deployment/wordpress-taegost -n wordpress-taegost -- bash -c \
  'curl -o /dev/null -s -w "internal-svc: %{time_total}s\n" http://wordpress-taegost.wordpress-taegost.svc.cluster.local/wp-cron.php;
   curl -o /dev/null -s -w "public-domain: %{time_total}s\n" https://taegost.com/wp-cron.php'
```

Public-domain time significantly higher than internal-svc → loopback is leaving
the cluster. Internal ~0.4s, public ~1.1s is a confirmed slow loopback.

**Diagnosis — isolate a plugin hang:**

1. Rename the entire `wp-content/plugins` directory inside the pod:
   ```bash
   kubectl exec -n wordpress-taegost deployment/wordpress-taegost -- \
     mv /var/www/html/wp-content/plugins /var/www/html/wp-content/plugins_disabled
   ```
   If login works → a plugin is at fault.

2. Restore the directory and perform a **binary search** — disable half the
   plugins, test, halve the suspect set, repeat. Continue until the single
   guilty plugin is identified.

3. Remove the plugin permanently:
   ```bash
   kubectl exec -n wordpress-taegost deployment/wordpress-taegost -- \
     rm -rf /var/www/html/wp-content/plugins/wp-dark-mode
   ```

**Fix — internal loopback rewrite (permanent):**

Deploy a WordPress MU plugin via ConfigMap that intercepts HTTP requests to the
public domain and rewrites them to the internal Kubernetes Service URL. The plugin
only activates when `KUBERNETES_SERVICE_HOST` is set, so it's safe to leave active
in all environments.

See `apps/wordpress-taegost/configmap-wordpress-loopback-plugin.yaml` for the
reusable ConfigMap. To deploy for a new site, copy it and change the two
`define()` constants at the top:
- `INTERNAL_LOOPBACK_TARGET_URL` — the public domain WordPress uses for self-requests
- `INTERNAL_LOOPBACK_SERVICE_URL` — the internal Kubernetes Service URL

Mount it in the Deployment as a `subPath` volume:
```yaml
containers:
  - name: wordpress
    volumeMounts:
      - name: mu-plugin-loopback
        mountPath: /var/www/html/wp-content/mu-plugins/loopback-internal.php
        subPath: loopback-internal.php
volumes:
  - name: mu-plugin-loopback
    configMap:
      name: wordpress-loopback-plugin
      defaultMode: 0644
```

After deploying, verify loopback timing is under 0.5s.

**Prevention:**
- Every WordPress site in Kubernetes should include the loopback rewrite plugin
  at deployment time. Loopback requests to the public domain always leave the
  cluster and re-enter through the load balancer — the plugin eliminates this
  latency at zero cost.
- When `wp-admin` hangs without errors, plugins are the prime suspect. Binary
  search deactivation isolates the culprit quickly.

**Clearing a stuck cron lock (optional):**

If the cron lock is suspected, clear it without WP-CLI:
```sql
DELETE FROM wp_options WHERE option_name = 'cron.lock';
```

---

## NetworkPolicy

### podSelector without namespaceSelector — traffic blocked across namespaces

**Symptoms:** "Bad Gateway" or "Connection refused" from Traefik despite healthy
pods, correct IngressRoute, and correct Service endpoints. Traffic between pods
in different namespaces fails silently.

**Root cause:** NetworkPolicy `from.podSelector` only matches pods in the
**same namespace** as the policy. If the policy is in namespace `librechat` and
Traefik pods are in namespace `traefik`, the `podSelector` won't match them.

**Fix:** Always add `namespaceSelector` alongside `podSelector` in every `from`
entry — even when the target pods are in the same namespace. Explicit is safer
than implicit.

```yaml
# Broken — only matches pods in the policy's own namespace:
ingress:
  - from:
      - podSelector:
          matchLabels:
            app.kubernetes.io/name: traefik

# Fixed — explicitly names the namespace:
ingress:
  - from:
      - namespaceSelector:
          matchLabels:
            kubernetes.io/metadata.name: traefik
        podSelector:
          matchLabels:
            app.kubernetes.io/name: traefik
```

### Deny-all policy — no traffic allowed

**Symptoms:** All traffic to pods in the namespace is blocked, even from
services that should have access.

**Root cause:** NetworkPolicy has `policyTypes: [Ingress]` but no `ingress.from`
block. This is a deny-all policy — it blocks all incoming traffic.

**Fix:** Add explicit `from` entries for every source that should be allowed.
Deny-all policies are never warranted in this cluster — remove the policy or
add the required `from` entries.
