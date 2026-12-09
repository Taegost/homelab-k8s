# MariaDB Runbooks

This document covers day-two operations for the shared MariaDB instance managed by mariadb-operator. For the current MariaDB server version, see the image tag in `apps/mariadb/mariadb-mariadb.yaml`.

---

## Architecture overview

| Component | Detail |
|-----------|--------|
| CRD chart | mariadb-operator-crds (Helm, wave -3) — version: see `apps/manifests/mariadb-operator-crds.yaml` `targetRevision` |
| Operator | mariadb-operator (Helm, wave -2) — version: see `apps/manifests/mariadb-operator.yaml` `targetRevision` |
| MariaDB version | see `image` tag in `apps/mariadb/mariadb-mariadb.yaml` |
| Instances | 2 (primary + 1 replica, anti-affinity across nodes) |
| Storage | `longhorn` PVCs — see rationale below |
| Connection (writes) | `mariadb-primary.mariadb.svc.cluster.local:3306` |
| Connection (reads) | `mariadb-secondary.mariadb.svc.cluster.local:3306` |
| Replication | Async with GTID strict mode, autoFailover enabled |

Applications must connect through the primary service for all write operations. The secondary service is available for read-only queries but is optional — most apps should just use the primary.

### Why Longhorn instead of local-path

The Postgres cluster uses `local-path` because CNPG's streaming replication is explicitly designed around it: the replication provides the data redundancy, and CNPG's failover logic accounts for the fact that pods are node-pinned by their local-path PVC.

MariaDB uses `longhorn` for two reasons:

1. **Pod rescheduling on node failure.** local-path stamps a `nodeAffinity` onto every PV that pins it to a specific node. If that node fails, the pod sits `Pending` indefinitely — it cannot be rescheduled elsewhere. Longhorn PVCs are not node-pinned, so if the primary's node fails the operator can bring the primary pod up on any surviving node immediately, without manual PV/PVC cleanup.

2. **Volume expansion.** local-path ignores capacity limits and does not support reliable PVC expansion. Longhorn supports online volume expansion, which matters here because all app databases share a single cluster PVC and we cannot size per-database.

The trade-off is double-replication overhead (Longhorn block replication + async DB replication). For production-critical WordPress sites this is the right call.

### Per-application databases

Every application gets its own MariaDB database and user. Isolation is enforced at the credential layer — each app's user only has access to its own database.

Unlike the Postgres cluster (where CNPG has no standalone Role CRD and forces roles into the Cluster spec), mariadb-operator provides standalone `Database`, `User`, and `Grant` CRDs. These live in the **owning app's folder** (e.g. `apps/wordpress-sitename/`) with `namespace: mariadb` set on each resource. The app's ArgoCD Application deploys them to the `mariadb` namespace automatically.

---

## First-time setup

Fill in real passwords, seal the root secret, then commit:

```bash
# The mariadb namespace must exist before sealing — kubeseal uses the namespace
# as part of the authenticated encryption and will produce an undecryptable secret
# if the namespace doesn't exist in the cluster at sealing time.
kubectl create namespace mariadb

# Edit apps/mariadb/secret-mariadb-root.yaml and replace both PLACEHOLDER_CHANGE_ME values
# root-password and repl-password must be different from each other

kubeseal --format yaml < apps/mariadb/secret-mariadb-root.yaml > apps/mariadb/sealedsecret-mariadb-root.yaml
rm apps/mariadb/secret-mariadb-root.yaml

git add apps/
git commit -m "Add shared MariaDB cluster with mariadb-operator"
git push
```

ArgoCD will sync in wave order: mariadb-operator-crds (wave -3) → mariadb-operator (wave -2) → MariaDB cluster (wave -1). The CRDs must be registered before the operator starts — the separate CRDs chart ensures this ordering. The cluster takes 2–3 minutes to initialize on first sync as it sets up replication.

Verify the cluster is healthy:

```bash
kubectl get mariadb -n mariadb
# NAME      READY   STATUS    PRIMARY POD    AGE
# mariadb   True    Running   mariadb-0      3m

kubectl get pods -n mariadb
# NAME        READY   STATUS    RESTARTS   AGE
# mariadb-0   1/1     Running   0          3m   ← primary
# mariadb-1   1/1     Running   0          2m   ← replica
```

---

## Adding a new application database

Use this workflow when deploying an application that needs a new MariaDB database.
All three CRDs (`Database`, `User`, `Grant`) go in the **app's own folder** with `namespace: mariadb`.

### Phase 1 — Provision the database

**1. Create the database, user, and grant manifests in the app folder:**

**Wave ordering within the ArgoCD Application:**

| Wave | Resources | Reason |
|---|---|---|
| `-3` | `sealedsecret-APPNAME-db-credentials` | Secret must be decrypted before the User CRD (wave -2) reads it |
| `-2` | `User`, `Grant` | User must reference the decrypted secret; Grant must reference the User |
| `-1` | `Database` | Database provisioned before the Deployment starts |
| `0` | `Deployment`, `Service`, `IngressRoute`, PVCs, app secret | Default — everything else |

```yaml
# apps/APPNAME/database-APPNAME.yaml
apiVersion: k8s.mariadb.com/v1alpha1
kind: Database
metadata:
  name: APPNAME
  namespace: mariadb
  annotations:
    argocd.argoproj.io/sync-wave: "-1"
spec:
  mariaDbRef:
    name: mariadb
  characterSet: utf8mb4
  collate: utf8mb4_unicode_ci
```

```yaml
# apps/APPNAME/user-APPNAME.yaml
apiVersion: k8s.mariadb.com/v1alpha1
kind: User
metadata:
  name: APPNAME
  namespace: mariadb
  annotations:
    argocd.argoproj.io/sync-wave: "-2"
spec:
  mariaDbRef:
    name: mariadb
  passwordSecretKeyRef:
    name: APPNAME-db-credentials
    key: password
  # Allow connections from any pod in the cluster.
  host: "%"
  maxUserConnections: 20
```

```yaml
# apps/APPNAME/grant-APPNAME.yaml
apiVersion: k8s.mariadb.com/v1alpha1
kind: Grant
metadata:
  name: APPNAME
  namespace: mariadb
  annotations:
    argocd.argoproj.io/sync-wave: "-2"
spec:
  mariaDbRef:
    name: mariadb
  privileges:
    - ALL PRIVILEGES
  database: APPNAME
  table: "*"
  username: APPNAME
  grantOption: false
```

```yaml
# apps/APPNAME/secret-APPNAME-db-credentials.yaml
# Fill in a strong password, then seal:
#   kubeseal --format yaml < apps/APPNAME/secret-APPNAME-db-credentials.yaml > apps/APPNAME/sealedsecret-APPNAME-db-credentials.yaml
#   rm apps/APPNAME/secret-APPNAME-db-credentials.yaml
#
# Wave -3 — must be decrypted into a real Secret before the User CRD (wave -2)
# attempts to read it. kubeseal preserves this annotation in the SealedSecret output.
apiVersion: v1
kind: Secret
metadata:
  name: APPNAME-db-credentials
  namespace: mariadb
  annotations:
    argocd.argoproj.io/sync-wave: "-3"
type: Opaque
stringData:
  password: PLACEHOLDER_CHANGE_ME
```

> **Password duplication:** If the application pod reads its database password from a separate app-namespace secret (e.g. a combined `apps/APPNAME/secret-APPNAME.yaml` in the `APPNAME` namespace), the database password value must match what is in `sealedsecret-APPNAME-db-credentials` above. Kubernetes pods cannot reference secrets across namespaces, so the credential must appear in both the `mariadb`-namespace secret (for the User CRD) and the app-namespace secret (for the pod). Keep them in sync when rotating passwords.

**2. Create the ArgoCD Application manifest:**

```yaml
# apps/manifests/APPNAME.yaml
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: APPNAME
  namespace: argocd
  annotations:
    argocd.argoproj.io/sync-wave: "0"
spec:
  project: default
  source:
    repoURL: https://github.com/Taegost/homelab-k8s
    targetRevision: HEAD
    path: apps/APPNAME
    directory:
      recurse: true
  destination:
    server: https://kubernetes.default.svc
    namespace: APPNAME
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
```

**3. Seal the credentials, commit, and sync:**

```bash
# Create the mariadb namespace if it doesn't already exist — required before sealing.
# kubeseal hashes the namespace into the ciphertext; sealing before the namespace
# exists produces a secret the controller cannot decrypt.
kubectl create namespace mariadb --dry-run=client -o yaml | kubectl apply -f -

kubeseal --format yaml < apps/APPNAME/secret-APPNAME-db-credentials.yaml > apps/APPNAME/sealedsecret-APPNAME-db-credentials.yaml
rm apps/APPNAME/secret-APPNAME-db-credentials.yaml

git add apps/
git commit -m "Add APPNAME: provision MariaDB database and user"
git push
```

Sync ArgoCD and verify:

```bash
kubectl get database,user,grant -n mariadb
```

### Phase 2 — Deploy the application

Add the application's `Deployment`, `Service`, `IngressRoute`, and any other manifests to `apps/APPNAME/`. The connection string for the app:

> **`fsGroup` is required for any Deployment that mounts a Longhorn PVC.** Fresh
> Longhorn volumes are provisioned owned by root — a non-root container cannot
> write to them without it. Set `fsGroup` in `spec.template.spec.securityContext`
> to the GID the container runs as. Check the image's Dockerfile first; do not
> assume it matches another app in the stack.

```text
host:     mariadb-primary.mariadb.svc.cluster.local
port:     3306
database: APPNAME
user:     APPNAME
password: (from sealedsecret-APPNAME-db-credentials)
```

Commit, push, and sync. ArgoCD picks up the new manifests automatically.

### Phase 3 — Smoke test

Verify the application is healthy and can read/write its database.

**The deployment is not complete until the backup trio is onboarded:** the `<app>-db-backups` PVC, the `<app>-db` Backup CR, and the `<app>-backup-verify` CronJob, added per the "Adding a new app" steps in [`docs/mariadb-backups.md`](mariadb-backups.md) — including a dump slot and verify slot outside 02:00–02:59 ET and clear of the already-taken slots. An app without them has no recovery path and no dead-man's-switch.

---

## Backups

Nightly logical backups exist: every MariaDB application database is dumped by the operator's native `Backup` CRD to per-app folders on the Unraid `Backups` share (gzip-compressed, 14-day retention), with a per-app verify CronJob failing red unless a fresh, intact dump landed. Schedules, retention, manual triggers, the restore procedure, and new-app steps are in [`docs/mariadb-backups.md`](mariadb-backups.md).

---

## Expanding the cluster storage

Longhorn supports online PVC expansion without downtime:

```bash
# Patch the MariaDB resource to request more storage
kubectl patch mariadb mariadb -n mariadb --type=merge \
  -p '{"spec":{"storage":{"size":"50Gi"}}}'

# Longhorn will expand the underlying volumes automatically.
# Verify the new size:
kubectl get pvc -n mariadb
```

---

## Upgrading the operator

The operator version lives in two ArgoCD Application manifests that must move **in lockstep** (the operator crashes if the CRDs chart is older than the operator expects):

1. `apps/manifests/mariadb-operator-crds.yaml` → `targetRevision` (wave -3)
2. `apps/manifests/mariadb-operator.yaml` → `targetRevision` (wave -2)
3. `apps/mariadb-operator/values.yaml` → header comment version

Bump all three in one commit. Before bumping, read the release notes for every version you skip plus the per-version upgrade guides upstream (`docs/releases/UPGRADE_*.md` in the mariadb-operator repo) — the guides carry required migration steps (e.g. 26.6.0/26.10.0/26.10.1 mandated the data-plane update described below). The MariaDB **server** image (`spec.image`, currently `mariadb:12.2.2`) is a separate pin the operator never touches; a server bump is its own procedure, not part of an operator upgrade.

### The data-plane and `autoUpdateDataPlane`

Every MariaDB pod carries two containers sourced from the operator's own image — the **init container** (renders replication/TLS config at pod start) and the **agent sidecar** (serves replication probes, orchestrates physical backups). Together they are the "data-plane". The version lives only in the StatefulSet pod template — operator-owned, never in git, so ArgoCD cannot fight it.

The MariaDB CR sets `updateStrategy.autoUpdateDataPlane: true` (see `apps/mariadb/mariadb-mariadb.yaml`):

- **`false`** (upstream default): the data-plane freezes at its current version. Operator upgrades do not touch the pods until the flag is flipped.
- **`true`**: when the operator image version changes, the operator rewrites the pod template and the StatefulSet rolls every pod — `ReplicasFirstPrimaryLast`, so the replica restarts and catches up first; the primary is never touched unless the replica came back healthy. A bad data-plane therefore stalls safely on the replica.

**Why this repo keeps it `true` despite upstream suggesting reverting after each roll:** upstream's suggestion is fleet blast-radius control — with the flag set, an operator upgrade simultaneously restarts every MariaDB instance in the fleet, so multi-cluster operators prefer upgrading the operator first, then flipping clusters one at a time. Here there is one MariaDB CR and two pods, operator upgrades are deliberate human-merged PRs, and **every 26.x upgrade guide so far has required the data-plane to track the operator** — an unsupported new-operator/old-data-plane combination. Keeping the flag true makes upgrades correct by construction (the mismatch failure mode cannot happen) and keeps an upgrade to a single commit: the set-flag → upgrade → revert-flag dance cannot be expressed in one PR anyway, because ArgoCD syncs branch HEAD, not intermediate commits. If a second MariaDB cluster is ever added, revisit — that is the point where upstream's canary concern becomes real.

### What to expect on merge

ArgoCD syncs in wave order: CRDs app (-3) → operator app (-2). The new operator then rolls `mariadb-1` (replica), waits for it to rejoin and catch up, then rolls `mariadb-0` (primary). Expect seconds of write unavailability during the primary restart; async replication is caught up before it happens, so no data loss. Verify after the roll:

```bash
# Data-plane containers now match the operator version:
kubectl get sts mariadb -n mariadb -o jsonpath='{range .spec.template.spec.initContainers[*]}{.name}: {.image}{"\n"}{end}{range .spec.template.spec.containers[*]}{.name}: {.image}{"\n"}{end'

# Cluster healthy, no replication lag:
kubectl get mariadb -n mariadb mariadb
kubectl get pods -n mariadb
```

---

## Troubleshooting

### Cluster not reaching Ready state

```bash
kubectl describe mariadb mariadb -n mariadb
kubectl get events -n mariadb --sort-by='.lastTimestamp'

# Operator logs — installed in the mariadb-operator namespace (see apps/manifests/mariadb-operator.yaml).
# If unsure, locate the operator pod first with the portable label selector:
#   kubectl get pods -A -l app.kubernetes.io/name=mariadb-operator
kubectl logs -n mariadb-operator -l app.kubernetes.io/name=mariadb-operator
```

### Replication lag or replica not syncing

```bash
kubectl get mariadb mariadb -n mariadb -o jsonpath='{.status}' | jq
```

### User or Grant not applying

```bash
kubectl describe user APPNAME -n mariadb
kubectl describe grant APPNAME -n mariadb
# Check that the sealedsecret was decrypted successfully:
kubectl get secret APPNAME-db-credentials -n mariadb
```

### SealedSecret exists but Secret was never created

Same troubleshooting steps as Postgres — see `docs/troubleshooting.md` and check the sealed-secrets controller logs:

```bash
kubectl logs -n kube-system -l name=sealed-secrets-controller
```
