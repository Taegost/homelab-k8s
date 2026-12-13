# homelab-k8s

A production-style Kubernetes homelab built on [k3s](https://k3s.io/), managed via GitOps with [ArgoCD](https://argo-cd.readthedocs.io/). This repository is intended to be a learning resource as much as a working infrastructure — every design decision is documented inline.

---

## Table of Contents

- [Architecture Overview](#architecture-overview)
- [Core Stack](#core-stack)
- [Repository Structure](#repository-structure)
- [Bootstrap Order](#bootstrap-order)
- [Secrets Management](#secrets-management)
- [TLS Certificates (cert-manager)](#tls-certificates-cert-manager)
- [Adding a New Application](#adding-a-new-application)
- [Disaster Recovery](#disaster-recovery)
- [Prerequisites](#prerequisites)

---

## Architecture Overview

```
                        ┌─────────────────────────────────────────┐
                        │              k3s Cluster                │
                        │                                         │
                        │   ┌───────────┐    ┌───────────┐        │
                        │   │  Node 001 │    │  Node 002 │  ...   │
                        │   │ (cp+work) │    │ (cp+work) │        │
                        │   └───────────┘    └───────────┘        │
                        │                                         │
                        │   kube-vip (control plane VIP)          │
                        │   MetalLB  (LoadBalancer IPs)           │
                        │   Traefik  (Ingress / TLS)              │
                        │   ArgoCD   (GitOps controller)          │
                        │   Sealed Secrets (secret management)    │
                        |   Longhorn (Replicated storage)         |
                        └─────────────────────────────────────────┘
                                          │
                                    GitHub Repo
                              (this repo — source of truth)
```

The cluster runs **multiple combined control-plane/worker nodes** for high availability. [kube-vip](https://kube-vip.io/) provides a virtual IP for the control plane API server and is managed outside of this repo (installed at cluster provisioning time). Everything else is managed here.

---

## Core Stack

| Component | Purpose | Namespace |
|-----------|---------|-----------|
| [kube-vip](https://kube-vip.io/) | Control plane VIP (HA API server) | `kube-system` |
| [MetalLB](https://metallb.universe.tf/) | LoadBalancer IP allocation (L2/ARP mode) | `metallb-system` |
| [Traefik](https://traefik.io/) | Ingress controller, TLS termination | `traefik` |
| [cert-manager](https://cert-manager.io/) | Automatic TLS via Let's Encrypt DNS-01 (Route53) | `cert-manager` |
| [ArgoCD](https://argo-cd.readthedocs.io/) | GitOps — syncs this repo to the cluster | `argocd` |
| [Sealed Secrets](https://github.com/bitnami-labs/sealed-secrets) | Encrypted secrets safe for public repos | `sealed-secrets` |
| [Longhorn](https://longhorn.io/) | Replicated persistent storage | `longhorn-system` |

> **Why these choices?**
> - **MetalLB over kube-vip for services**: kube-vip handles the _control plane_ VIP; MetalLB handles _LoadBalancer-type services_ (like Traefik's external IP). They serve different layers.
> - **Traefik over NGINX**: Traefik has native Kubernetes CRD support (`IngressRoute`), a built-in dashboard, and excellent integration with cert-manager. It handles TLS termination using certificates managed by cert-manager. Traefik also resolves `ExternalName` service addresses directly from the Kubernetes API rather than via CoreDNS — this means `ExternalName` services can use raw IP addresses, which makes proxying to non-cluster infrastructure clean and ArgoCD-friendly. Other ingress controllers (NGINX, HAProxy) resolve ExternalName through CoreDNS, which rejects raw IPs. See `apps/traefik/external/README.md`.
> - **cert-manager for TLS**: Traefik Community Edition cannot handle Let's Encrypt challenges across multiple replicas — the challenge response must reach the specific instance that initiated it, which is impossible to guarantee in an HA setup. cert-manager solves this cleanly by handling the full ACME lifecycle independently via DNS-01 challenges (no HTTP traffic required), storing certificates as Kubernetes Secrets that Traefik reads directly.
> - **Sealed Secrets over External Secrets Operator**: ESO requires an external secret store (Vault, AWS SSM, etc.). Sealed Secrets keeps everything self-contained and is ideal for a public portfolio repo where you want to commit encrypted secrets directly.
>
> - **Certificate namespace strategy:** Wildcard certificates used by multiple services are issued into the `traefik` namespace.`IngressRoute` resources for those services will also live in the `traefik` namespace so they can reference the wildcard certificates directly. Per-app explicit certificates (e.g. for publicly exposed services) are issued into the app's own namespace alongside its `IngressRoute`, keeping that app fully self-contained. `cert-manager` itself lives in its own namespace and manages issuance for both patterns via `ClusterIssuer` resources.

---

## Deployed Applications

| Application | Purpose | Namespace |
|-------------|---------|-----------|
| [Apprise API](https://github.com/caronc/apprise-api) | Notification router — forwards Apprise-speaking sources to the ntfy hub (per-key Basic, native admin login — no SSO) | `apprise` |
| [Arr stack](https://wiki.servarr.com/) | Media automation (Sonarr, Radarr, Prowlarr, etc) | `arr-stack` |
| [Authentik](https://goauthentik.io/) | Identity provider — SSO, LDAP, ForwardAuth | `authentik` |
| AWS DDNS | Route53 dynamic DNS updater (custom image) | `aws-ddns` |
| [Firefly III](https://www.firefly-iii.org/) | Personal finance manager | `firefly3` |
| [Leantime](https://leantime.io/) | Project management | `leantime` |
| [LiteLLM](https://docs.litellm.ai/) | LLM API proxy — OpenAI-compatible gateway to multiple providers | `litellm` |
| [Manyfold](https://manyfold.app/) | 3D model library | `manyfold` |
| [Mealie](https://mealie.io/) | Recipe manager and meal planner | `mealie` |
| [n8n](https://n8n.io/) | Workflow automation | `n8n` |
| [ntfy](https://ntfy.sh) | Notification hub — HTTP pub/sub with Postgres-backed state, deny-all auth | `ntfy` |
| [Open WebUI](https://openwebui.com/) | Web chat interface for AI models (backed by LiteLLM) | `open-webui` |
| [Plane](https://plane.so/) | Project management (issues, cycles, views) | `plane` |
| [SearXNG](https://github.com/searxng/searxng) | Privacy-respecting meta search engine | `searxng` |
| [DiceNinjaGaming WordPress](https://wordpress.org/) | WordPress site for the DiceNinjaGaming blog | `wordpress-dng` |
| [WordPress (taegost.com)](https://wordpress.org/) | Mike's professional portfolio and blog | `wordpress-taegost` |
| [LibreChat](https://www.librechat.ai/) | Unified AI chat — MongoDB, Meilisearch, Redis, RAG API | `librechat` |

Most applications share a single [CloudNativePG](https://cloudnative-pg.io/) PostgreSQL 18
cluster (`apps/postgres/`) via per-app roles and databases. Connections go through a PgBouncer
pooler (`postgres-pooler.postgres.svc.cluster.local`). See [docs/postgres-runbooks.md](docs/postgres-runbooks.md)
for the workflow for adding or migrating a database-backed application. Each database is backed
up nightly to the Unraid `Backups` share — see [docs/postgres-backups.md](docs/postgres-backups.md)
for the schedule, retention, and restore procedure.

A shared [MariaDB](https://mariadb.org/) cluster (managed by [mariadb-operator](https://github.com/mariadb-operator/mariadb-operator)) is also available for apps that require MySQL-compatible storage. See [docs/mariadb-runbooks.md](docs/mariadb-runbooks.md) for the workflow. Each MariaDB database is backed
up nightly to the Unraid `Backups` share — see [docs/mariadb-backups.md](docs/mariadb-backups.md)
for the schedule, retention, and restore procedure.

A shared [MongoDB](https://www.mongodb.com/) 8 cluster (managed by [Percona
Operator for MongoDB](https://docs.percona.com/percona-operator-for-mongodb/))
is available for apps that need a document database. See
[docs/mongodb-runbooks.md](docs/mongodb-runbooks.md) for the workflow. Each
MongoDB application database is backed up nightly to the Unraid `Backups`
share — see [docs/mongodb-backups.md](docs/mongodb-backups.md) for the
schedule, retention, and restore procedure.

> **CPU requirement:** MongoDB 8.x requires `x86-64-v3` CPU microarchitecture
> level (AVX, AVX2, etc.). All Kubernetes node VMs must expose `x86-64-v3` (or
> `host`) CPU features to the guest. If your hardware does not support
> x86-64-v3, use MongoDB 7.x instead. See `docs/mongodb-runbooks.md`.

---

## Repository Structure

```
homelab-k8s/
│
├── apps/                         # One directory per application
│   ├── manifests/                # ArgoCD Application manifests (one per app)
│   ├── argocd/                   # ArgoCD self-management manifests
│   ├── metallb/                  # MetalLB configuration
│   ├── traefik/                  # Traefik ingress controller
│   ├── sealed-secrets/           # Sealed Secrets controller
│   └── <app-name>/               # Add new apps here (see below)
│
├── archived/                     # Evaluated and deliberately removed components
│   └── README.md                 # Explains what's here and why each was removed
│
├── bootstrap/                    # One-time manual bootstrap scripts/manifests
│   │                             # These are applied once to get ArgoCD running.
│   │                             # After that, ArgoCD takes over.
│   └── ...
│
├── docs/                         # Extended documentation
│   ├── sealed-secrets.md         # How to create and rotate sealed secrets
│   ├── postgres-backups.md       # Nightly pg_dump backups: schedule, retention, restore procedure
│   ├── postgres-runbooks.md      # Day-two Postgres operations and migration workflow
│   ├── mariadb-backups.md        # Nightly MariaDB Backup CR dumps: schedule, retention, restore procedure
│   ├── mongodb-backups.md        # Nightly mongodump backups: schedule, retention, restore procedure
│   ├── disaster-recovery.md      # What to do if you rebuild the cluster|
│   ├── storage.md                # Documentation about storage decisions
│   └── troubleshooting.md        # Common troubleshooting scenarios and issues we've come across
│
├── .gitignore                    # Prevents accidental secret commits
├── app-of-apps.yaml              # Root ArgoCD Application — bootstraps autodiscovery
└── README.md                     # You are here
```

**Why is each app in its own directory instead of using Helm chart values files?**
Each app directory contains raw Kubernetes manifests and/or Helm `values.yaml` overrides managed by ArgoCD's `Application` CRD. This gives you full visibility into what is deployed without requiring Helm to be installed locally. Helm is used as a rendering engine by ArgoCD where appropriate, but you never need to run `helm install` manually.

---

## Bootstrap Order

The cluster components have hard dependencies on each other and must be bootstrapped in a specific order. See [bootstrap/README.md](bootstrap/README.md) for the full step-by-step instructions.

---

## Secrets Management

This repository is **public**. No plaintext secrets are ever committed here.

All secrets use [Sealed Secrets](https://github.com/bitnami-labs/sealed-secrets):

1. Create a normal Kubernetes `Secret` manifest locally (**do not commit this file**).
2. Encrypt it with `kubeseal`: `kubeseal --format yaml < my-secret.yaml > my-sealed-secret.yaml`
3. Commit `my-sealed-secret.yaml` — it is safe to store publicly.
4. The Sealed Secrets controller in the cluster decrypts it at apply time.

> ⚠️ **Important:** The Sealed Secrets controller's private key is tied to your cluster. If you rebuild your cluster, you must restore the private key from backup before any `SealedSecret` can be decrypted. See [docs/disaster-recovery.md](docs/disaster-recovery.md).

See [docs/sealed-secrets.md](docs/sealed-secrets.md) for full instructions including key backup and rotation.

---

## TLS Certificates (cert-manager)

TLS certificates are issued automatically by cert-manager via Let's Encrypt DNS-01 challenges against Route53. Each public domain requires its own `ClusterIssuer` and a dedicated set of AWS credentials.

### Adding Route53 credentials for a new domain

When adding a new domain (e.g. a second public-facing site on a different hosted zone), create a new IAM user in AWS with the following policy. Replace `ZONE_ID_HERE` with the Route53 Hosted Zone ID for the domain (visible in the Route53 console under "Hosted zones").

```json
{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Effect": "Allow",
            "Action": [
                "route53:GetChange",
                "route53:ListHostedZones",
                "route53:ListHostedZonesByName"
            ],
            "Resource": "*"
        },
        {
            "Effect": "Allow",
            "Action": [
                "route53:ListResourceRecordSets",
                "route53:ChangeResourceRecordSets"
            ],
            "Resource": [
                "arn:aws:route53:::hostedzone/ZONE_ID_HERE"
            ]
        }
    ]
}
```

Once the IAM user is created, generate an access key and seal it as a `Secret` in the `cert-manager` namespace — use `apps/cert-manager/secret-route53-credentials-taegost.yaml` as a template. Then add staging and production `ClusterIssuer` manifests following the pattern in `apps/cert-manager/clusterissuer-taegost-*.yaml`.

Always verify the staging issuer reaches `Ready=True` before enabling the production issuer — see the comment block in the staging ClusterIssuer for rationale.

---

## Adding a New Application

1. Create a directory under `apps/<app-name>/`.
2. Add your manifests (or a `values.yaml` for Helm-based apps).
3. Create `apps/manifests/<app-name>.yaml` — an ArgoCD `Application` manifest pointing at `apps/<app-name>/`.
4. Commit and push — ArgoCD will detect and sync the new app automatically.

Each app lives in its own namespace. Namespaces are created automatically by ArgoCD via the `CreateNamespace=true` sync option — you do not need to create them manually.

### Application Namespaces

Each application runs in its own namespace by default. However, tightly coupled
applications that are always deployed together and communicate with each other
may share a namespace. In that case, all manifests for those applications live
under a single shared directory in `apps/`, managed by a single ArgoCD
Application. The shared directory follows the same structure as a single-app
directory, with per-app subdirectories for organization.

When adding a new application, decide upfront whether it belongs in an existing
shared namespace or warrants its own. This decision is difficult to reverse
cleanly once storage and other namespace-scoped resources exist.

### Infrastructure Resources

Cluster-scoped resources (StorageClasses, ClusterIssuers, etc.) that are not
owned by any single application live under `apps/infrastructure/`, organized
by function:

```text
apps/infrastructure/
  storage/      — StorageClasses for SMB and NFS shares
  networking/   — cluster-wide NetworkPolicies, etc. (reserved for future use)
```

This directory is managed by a dedicated `infrastructure` ArgoCD Application
(sync wave `-1`) with `recurse: true`, so new resources are picked up
automatically by dropping files into the appropriate subdirectory.

Do not put cluster-scoped resources inside an application's own directory —
they would be owned by that application's ArgoCD sync, making them fragile to
remove and misleading to future readers.

### Shared Storage

Storage is provisioned dynamically by CSI drivers running as cluster-wide
DaemonSets. **SMB (`apps/manifests/smb-csi.yaml`, sync wave `-1`) is the
default for all deployed applications.** NFS (`apps/manifests/nfs-csi.yaml`)
is installed for reference but not used by any deployed application.

Three StorageClasses are available, defined in `apps/infrastructure/storage/`:

| StorageClass | Backend | Access | Use |
|---|---|---|---|
| `longhorn` | Longhorn replicated block | RWO/RWX | App config and data — see `docs/storage.md` |
| **`smb-backups`** | Unraid Backups (SMB) | RWX | **Primary** backup storage — default for all app backup volumes |
| `nfs-backups` | Unraid Backups (NFS) | RWX | Reference-only — kept for future flexibility, not used by any deployed app |

- **`smb-backups`** provisions a dedicated subdirectory per PVC
  (`<namespace>/<pvc-name>`) on the Unraid Backups share. **This is the
  default choice for all application backup volumes.**
- **`nfs-backups`** is functionally identical but over NFS instead of SMB.
  It exists for reference; no deployed application uses it. If you need a
  second backup path (e.g. different NAS share), use this as a template.

All three StorageClasses use `reclaimPolicy: Retain` — deleting a PVC never
deletes data on the NAS. Released PVs must be manually cleaned up.

To add backup storage to a new application:

```yaml
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: <app-name>-backups   # becomes the subdirectory name on the NAS
  namespace: <app-namespace> # becomes the parent directory on the NAS
spec:
  accessModes:
    - ReadWriteMany
  storageClassName: smb-backups
  resources:
    requests:
      storage: 10Gi          # not enforced at the NAS level
```

---

## Disaster Recovery

If you need to rebuild your cluster from scratch:

1. Restore the Sealed Secrets private key (from your secure backup) **before** applying any manifests.
2. Re-run the bootstrap steps in order.
3. Point ArgoCD at this repository — it will restore all applications automatically.

Full instructions: [docs/disaster-recovery.md](docs/disaster-recovery.md)

---

## Prerequisites

To work with this repository locally you will need:

| Tool | Purpose |
|------|---------|
| `kubectl` | Interact with the cluster |
| `kubeseal` | Encrypt secrets for this repo |
| `helm` | Render Helm charts locally for inspection (optional) |
| `argocd` CLI | Interact with ArgoCD (optional) |

You do **not** need Helm installed to deploy applications — ArgoCD handles chart rendering server-side.