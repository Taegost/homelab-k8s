# Concepts

Shared domain vocabulary for this project — entities, named processes, and status concepts with project-specific meaning. Seeded with core domain vocabulary, then accretes as ce-compound and ce-compound-refresh process learnings; direct edits are fine. Glossary only, not a spec or catch-all.

## GitOps Resources

### SealedSecret
A Kubernetes CRD that stores an encrypted Secret. The Sealed Secrets controller decrypts it into a regular Secret at sync time. SealedSecrets are namespace-scoped — a secret sealed for namespace `foo` cannot be decrypted in `bar`. The plaintext form (`secret-*.yaml`) is gitignored; only the sealed form (`sealedsecret-*.yaml`) is committed.

### Sync Wave
An ArgoCD annotation (`argocd.argoproj.io/sync-wave`) that controls the order resources are applied. Negative waves sync first (infrastructure before apps), wave 0 is the default. SealedSecrets at wave -3 must decrypt before CRDs at wave -2 that consume them. Missing annotations cause race conditions where operators read empty secrets.

### IngressRoute
Traefik's CRD for HTTP routing. Replaces the standard Kubernetes Ingress resource. Lives in the `traefik` namespace when using the wildcard cert, or in the app's own namespace when using a per-app cert. Cross-namespace middleware references require `allowCrossNamespace: true`. Routes are evaluated in declaration order — more specific `PathPrefix` rules must come before broader ones to avoid unintended matches.

The namespace split is also the access-control boundary: a route in the `traefik` namespace is internal (subnet-restricted, must carry the whitelist middleware), while an app-namespace route is public. A route's classification comes from its own namespace — a cross-namespace middleware reference is a reference, not a location, so a public route referencing shared traefik middlewares stays public.

### ArgoCD Application
A CRD that declares what to deploy and where. Points at a directory in this repo; ArgoCD reconciles the cluster state to match. The app-of-apps pattern uses a root Application that points at `apps/manifests/`, which contains one Application per app.

## Storage

### Longhorn
The replicated block storage system used for stateful app data. StorageClass `longhorn` — opt-in, not the k3s default. Single-replica deployments must use `strategy: Recreate` to avoid RWO attachment conflicts. Volumes provisioned owned by root; non-root containers need `fsGroup` in pod securityContext.

### fsGroup
A Kubernetes pod securityContext field that causes the kubelet to recursively chown mounted volumes to the specified GID. Solves the "non-root container can't write to root-owned PVC" problem but has a critical side effect: it overwrites strict file permissions (mode 0600) on every mount, breaking applications like RabbitMQ that require owner-only access to cookie files. When `fsGroup` is incompatible, use an init container to set ownership instead.

### multipathd
A Linux daemon that claims block devices for multi-path I/O in enterprise SAN environments. Enabled by default on Ubuntu even on single-path hardware. Aggressively claims Longhorn's iSCSI-backed volumes via device-mapper, preventing the CSI driver from mounting them. Must be disabled on all cluster nodes before deploying Longhorn.

### Multimedia PV
The shared SMB-backed media volume that every *arr app mounts at `/multimedia`, backed by a static PV/PVC pair pointing at the Unraid Multimedia share root. Unlike per-app Longhorn config volumes, one multimedia volume serves the whole arr-stack simultaneously, so its CIFS mount options act globally across apps — `cache=none` makes every directory walk a network round trip and multiplies startup scan cost for every pod mounting it.

## TLS & Certificates

### ClusterIssuer
A cert-manager resource that defines how to obtain TLS certificates from an ACME CA (Let's Encrypt). Each ClusterIssuer has its own ACME account and DNS credentials. In this project, issuers are scoped to specific Route53 hosted zones: `letsencrypt-diceninjagaming-prod` for `*.diceninjagaming.com`, `letsencrypt-taegost-prod` for `*.taegost.com`. A Certificate must reference the issuer that has access to its domain's hosted zone.

### DNS-01 Challenge
An ACME challenge type where cert-manager proves domain ownership by creating a TXT record (`_acme-challenge.<domain>`) in Route53. Used for wildcard certs and when HTTP-01 isn't possible. The challenge takes 1-3 minutes after the TXT record is created. If the challenge is stuck, check cert-manager logs for "zone not found" — this means the issuer's credentials don't have access to the domain's hosted zone.

## Authentication

### OIDC (OpenID Connect)
An identity layer on top of OAuth 2.0 used for SSO. In this project, Authentik acts as the identity provider. Applications register as either "public" (PKCE, no client secret) or "confidential" (client secret required). Mismatching the client type causes `invalid_client` errors during token exchange.

### PKCE (Proof Key for Code Exchange)
An OAuth 2.0 extension for public clients that cannot securely store client secrets. The client generates a code_verifier/code_challenge pair instead of sending a client_secret. Applications using PKCE must be registered as "public" clients in the identity provider — registering as "confidential" causes the IdP to reject the token exchange.

## Operators

### CNPG (CloudNativePG)
The PostgreSQL operator managing the shared Postgres cluster. Uses CRDs: `Cluster` (instances, storage), `Database` (database creation), `Role` (managed roles declared in the Cluster spec). App connections go through PgBouncer at `postgres-pooler.postgres.svc.cluster.local:5432`.

### Percona MongoDB Operator
The MongoDB operator managing the shared MongoDB cluster. Uses `PerconaServerMongoDB` CRD. Reads credentials from SealedSecrets at creation time — if secrets aren't decrypted yet (wrong sync wave), the operator generates random credentials that persist across syncs.

### mariadb-operator
The MariaDB operator managing the shared MariaDB cluster. Uses standalone CRDs: `Database`, `User`, `Grant` — these live in the app's own folder with `namespace: mariadb`. Unlike Postgres (where roles are in the Cluster spec), MariaDB uses separate CRDs per app.

## Deployment Patterns

### SSH Sandbox
A deployment pattern where an AI agent executes code in an isolated pod via SSH. The agent and sandbox run as separate Deployments in the same namespace. The sandbox runs sshd with specific capabilities (SETUID, SETGID, SYS_CHROOT, CHOWN, AUDIT_WRITE) and `allowPrivilegeEscalation: true`. NetworkPolicy isolates the sandbox: ingress restricted to the agent pod, egress limited to DNS and open internet (cluster CIDR and local network blocked via `ipBlock.except`). SSH keypairs authenticate the agent to the sandbox; the host keypair must be generated first because `known_hosts` derives from it.

### Base-Image Knowledge Base
A set of markdown files in `docs/solutions/base-images-*.md` that map container image types to their required Linux capabilities, privilege models, and port conventions. The pre-commit capability-check and the image-audit script auto-discover entries from this KB. Adding support for a new image type requires only creating a new KB file.

### Pre-Commit Validation Suite
The automated check suite in `.githooks/pre-commit` that runs on every YAML commit. Some checks are always-on; others fire only when their resource types are staged, and the split changes as checks are added — the suite doc under `docs/solutions/tooling-decisions/` is the authoritative list, not here. Only two checks select targets by staged content, so file naming cannot bypass those (SMB iocharset, CronJob/Backup schedule). The probe-timeout, capability, and env-injection checks gate on a staged filename containing `deployment` — a Deployment manifest in an unconventionally named file (e.g. `workload.yaml`) may not trigger them. The `/homelab-validate` skill runs the same suite manually.

### memory-tier
A node label (`memory-tier=small`) that signals a node has limited memory. Lightweight workloads prefer small nodes (`operator: In`); heavy workloads avoid them (`operator: NotIn`). Uses `preferredDuringSchedulingIgnoredDuringExecution` — if all nodes carry the label, pods still schedule. Applied to control placement of memory-heavy apps (browsers, databases) vs lightweight services (API servers, agents).

### MU Plugin (Must-Use Plugin)
A WordPress plugin in `wp-content/mu-plugins/` that loads before regular plugins and cannot be deactivated through the admin UI. Used in this project for the internal loopback rewriter that prevents WordPress self-requests from leaving the cluster.

### Derived Image
A container image that inherits from an upstream base image and adds application-specific layers (Python packages, system tools, config files). Used when the base image's install tree is immutable at runtime — packages must be baked in at build time. The deployment uses a mutable tag (e.g., `v2026`) with `imagePullPolicy: Always` so rebuilds are picked up automatically; immutable version tags are available for rollback.

### Dead Hour
The 02:00–02:59 ET window lost to the DST spring-forward transition. Kubernetes silently skips any CronJob scheduled inside it once a year — no error, just a missing run. The pre-commit CronJob schedule check hard-fails hour-2 schedules with `timeZone: America/New_York`/`US/Eastern` and re-validates the whole `apps/` CronJob and Backup fleet on any CronJob or Backup change — scheduled mariadb-operator Backup CRs reconcile into CronJobs (schedule at the nested `spec.schedule.cron`), so the dead-hour rule covers them identically. New schedules pick an hour outside 02:00–02:59 ET and clear of the slots already taken by the staggered db-backup fleet.

## Backup Patterns

### Atomic Publish
The practice of writing a backup artifact to a hidden same-directory temp file and promoting it to its final name with a single rename, so no consumer ever sees a partial file under the final name.

When an artifact and its checksum publish together, the artifact renames first and the checksum second — a crash between renames leaves an artifact without a valid checksum (treated as untrusted, never applied) rather than a checksummed partial. Hidden dot-file temp names never match retention globs, so temps are invisible to pruning by design. Producers that cannot publish atomically at every stage (an operator's dump job writing straight into the final name) are not trusted by naming — the [Dead Man's Switch](#dead-mans-switch) reds the stranded partial instead.

### Orphan Sweep
The startup-time cleanup that removes temp files stranded by a previous killed run, using an age threshold at or above the job's maximum possible runtime so a live concurrent run's temp is never reaped.
*Avoid:* stale-temp sweep

Best-effort by design — a failed sweep never fails the backup run. It is the only cleaner for hidden temps: an EXIT trap covers graceful exits only (kills run no trap), and retention globs skip dot-files. See also [Atomic Publish](#atomic-publish).

### Dead Man's Switch
A scheduled verification job that goes red when the expected backup artifact is missing, structurally invalid, or stale — the compensating control for failures that leave every producing job green, such as a wedged schedule chain, an absent or dead producer, mass pruning, or at-rest corruption.

Read-only by doctrine: it never writes, prunes, or repairs, and mounts its target read-only so it physically cannot. A freshness window slightly longer than the production cadence tolerates one clean miss and reds on the second consecutive one. See also [Atomic Publish](#atomic-publish).

### Version-Pin Lockstep
The invariant that a backup job's database-client image tag exactly matches its engine cluster's server image pin — dump-client/server version skew breaks dumps silently (a pg_dump or mongodump older than the server major can fail every nightly dump with no alerting). A cluster image bump must bump the paired backup job tags in the same PR. Enforced at commit time by the version-pin pre-commit check, which classifies each backup CronJob's image by engine and pairs it against that engine's cluster manifest pin with exact-tag equality. The engine registry is closed — an image the check cannot classify fails the commit rather than being skipped, so a new engine cannot ship unpaired by accident.

## Web Crawling

### fastCRW
The self-hosted web-crawling service at the center of the crawling stack: a REST API plus an MCP endpoint that scrape, crawl, map, and search the web, escalating fetches through the [Renderer Ladder](#renderer-ladder) and routing search through SearXNG.

### Renderer Ladder
fastCRW's escalation order for fetching a page: plain HTTP → impersonated HTTP (real Chrome TLS fingerprint, in-process, fires only on anti-bot walls) → LightPanda (lightweight JS renderer, CDP) → Chrome-Stealth (anti-detection Chromium fallback). fastCRW auto-escalates based on response quality; per-host preferences are learned in memory. LightPanda answers CDP only when the Host header is an IP literal, `localhost:`, or its `--advertise-host` value — the advertised host must equal the host in the configured LightPanda WebSocket URL, or the tier silently degrades to Chrome-Stealth.

### crw_* tool surface
The MCP tool names the supported client (crw-mcp) exposes against fastCRW — `crw_search`, `crw_scrape`, and siblings. Seeing `firecrawl_*` tool names instead signals the wrong client is wired up (firecrawl-mcp), whose search requests this server rejects.
*Avoid:* treating firecrawl_* names as aliases of the same tools

### crw-mcp modes
The two ways the MCP client connects to fastCRW: proxy mode (points at the deployed service, authenticates with an API key) and embedded mode (in-process, no service URL). Each mode reads its own environment variable names — variables for one mode are silently ignored by the other, so a mode mismatch leaves config dead with no error.

## Hermes Agent

### Hermes Webapp
The browser UI for Hermes (Desktop-in-a-browser), served by the gateway on port 9120 and configured via `/opt/data/config.yaml` (`webapp.*` keys — read only at gateway start, not hot-reloaded). Replaces the deprecated dashboard (port 9119, env-driven SPA) as the primary web surface. Behind a non-loopback `webapp.host` the sign-in gate fails closed unless a provider is registered — the existing `HERMES_DASHBOARD_OIDC_*` env block registers the `self_hosted` provider (shared with the dashboard; no password provider needed). The Webapp builds its OIDC callback from `webapp.public_url` (it ignores `HERMES_DASHBOARD_PUBLIC_URL`) and trusts `X-Forwarded-*` headers only from sources in `dashboard.trusted_proxies`.

## Notifications

### Notification Hub (ntfy)
The single self-hosted pub/sub endpoint every source notifies through — `apps/ntfy/`, publicly served at `ntfy.taegost.com`. Clients POST to a topic URL to publish; authenticated clients subscribe (web UI, phone, SSE) to receive. All durable state (12h message cache, users, tokens) lives in the shared CNPG Postgres cluster via `database-url`, connected direct to `postgres-rw` — no PVC, single replica on purpose (ntfy's cluster mode is experimental and rate-limit buckets are per-pod without it). See `docs/notifications.md`.

### Notification Router (Apprise)
Apprise API (`apps/apprise/`, `apprise.taegost.com`) — the translation layer for sources that speak Apprise but not ntfy, and the seam for re-pointing sources at a different destination without touching them. Its only public surfaces are the rate-limited `/notify/{key}` route and the app's own admin-login-gated UI (single-layer auth — no SSO; upstream supports HTTP Basic only), and stateless mode is disabled so payloads never carry destination URLs. Config groups are hand-built state on the `/config` PVC with no git source — the PVC is the sole copy and is treated as secret material, deliberately not backed up.

### Deny-All Default Access
ntfy's `auth-default-access: deny-all` posture: an unauthenticated request can neither list, subscribe to, nor publish to any topic — a topic name is not a credential. Access exists only through explicit grants: the `taegost` admin user and `auth-access` ACL entries in the server ConfigMap. Sources get their own write-only credential scoped to their own topic.

### Declarative Auth
ntfy auth state provisioned entirely from git: `NTFY_AUTH_USERS` / `NTFY_AUTH_TOKENS` from a SealedSecret plus `auth-access` ACLs in the ConfigMap, reconciled into the database at every pod startup. Config-listed entries are the single source of truth — removing an entry deletes the user/token on the next restart; UI/API password changes against a provisioned user return 409, so rotation is edit-secret + rollout restart. A fresh database rebuilds identical auth state from env; only the message cache is real database state. Never create users through the UI.

### Config Group + Per-Key Access Mode
Apprise's unit of delegation: one named stateful configuration (`{key}`) holding destination URL(s), with its own Basic credential pair and one access mode (`user` | `locked` | `public` | `disabled`). A source knows exactly one key and one credential — nothing about where the notification lands. With `APPRISE_CONFIG_LOCK=yes`, keys created via `POST /auth/{key}` default to `locked` when `access` is omitted, so groups are created with explicit `user` access; `POST /move/{key}` relocates a group (config, credentials, access) to a fresh key and is the rotation primitive.

## Relationships

- **SealedSecrets** must decrypt (wave -3) before **Percona MongoDB Operator** or **mariadb-operator** CRDs (wave -2) read them
- **CNPG Database** CRDs (wave -1) must exist before application Deployments (wave 0) connect
- **Longhorn** volumes require **fsGroup** for non-root containers, but **fsGroup** is incompatible with **RabbitMQ**'s Erlang cookie (use init container instead)
- **multipathd** must be disabled before **Longhorn** can attach iSCSI volumes
- **Multimedia PV** mount options are global to the whole *arr stack — `cache=none` multiplied startup scan cost for every mounting app, crash-looping the Python app (Bazarr) under its liveness probe budget while the .NET apps merely burned extra startup CPU

## Flagged Ambiguities

- "probe" refers to Kubernetes health probes (liveness, readiness, startup) — not network probes or database connection probes
- "secret" in this repo means either a Kubernetes Secret resource or a SealedSecret — context determines which; the plaintext `secret-*.yaml` files are gitignored artifacts
