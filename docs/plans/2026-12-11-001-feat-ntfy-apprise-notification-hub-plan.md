---
title: "feat: ntfy + Apprise notification hub"
type: feat
date: 2026-12-11
status: completed
issue: https://github.com/Taegost/homelab-k8s/issues/105
---

# feat: ntfy + Apprise notification hub

---

## Summary

Deploy ntfy v2.38.4 (notification hub) and Apprise API v2.4.0 (notification router) as two new public ArgoCD-managed apps — `ntfy.taegost.com` and `apprise.taegost.com` — with auth on from the first deploy, all ntfy state in the shared CNPG Postgres cluster, nightly backups, scoped NetworkPolicies, and a `docs/notifications.md` runbook. No sources get wired in this plan; each source is its own follow-up.

---

## Problem Frame

The cluster has no notification service: nothing in this repo can push an alert, and the apps that can notify have nothing to notify. Issue #105 settles ntfy as the hub (broadest native source support, already Kyllene's transport) and Apprise API as the router (one credential for sources that speak Apprise but not ntfy; the seam for adding destinations later without touching sources). The issue's compatibility bar — *arr, Uptime Kuma, Gatus, WUD, Grafana, Alertmanager, ArgoCD, Home Assistant, off-cluster game servers — defines what the install must accept, not what it wires up.

The issue leaves five open questions. All are resolved in this plan's walkthrough: public hostnames (both, taegost.com), declarative token provisioning, 12h retention, Apprise deployed day one, and the cluster-down alert path deferred to its own follow-up issue.

Issue #105's acceptance checklist is authoritative — re-fetch it at execution time (`gh issue view 105`) rather than relying on this plan's paraphrase.

---

## Requirements

### Hub (ntfy)

- R1. ntfy deployed via ArgoCD (`apps/ntfy/` + `apps/manifests/ntfy.yaml`), image pinned to the current stable at install time (v2.38.4 at planning), single replica.
- R2. All ntfy durable state (message cache, users/ACLs/tokens, usage counters) lives in the shared CNPG Postgres cluster via `database-url`, connecting direct to `postgres-rw.postgres.svc.cluster.local:5432` — no PVC, no SQLite.
- R3. The ntfy database and role are provisioned through the phased workflow in `docs/postgres-runbooks.md` (managed role in `apps/postgres/cluster-postgres.yaml`, database, two identical secrets) before the Deployment exists.
- R4. Nightly pg_dump of the ntfy database to the SMB backup share (04:30 ET slot), one manual run verified green before close, restore flow documented.
- R5. Auth from first deploy: `auth-default-access: deny-all` — an unauthenticated request cannot list, subscribe to, or publish to any topic (curl-verified negative tests).
- R6. Web UI behind ntfy's own login (`enable-login` + `require-login`, `enable-signup: false`); admin account `taegost`; the phone/web clients subscribe authenticated.
- R7. Declarative provisioning: users (bcrypt hashes), bearer tokens, and the database URL arrive via env from a SealedSecret; ACLs live in the ConfigMap config; a pod restart on a fresh database rebuilds identical auth state from git.

### Router (Apprise)

- R8. Apprise API deployed via ArgoCD (`apps/apprise/` + `apps/manifests/apprise.yaml`), image pinned `caronc/apprise:2.4.0`, single replica, `strategy: Recreate`, persistent config on a Longhorn RWO PVC.
- R9. Public surface is `/notify/{key}` only, authenticated by per-key Basic credentials plus a Traefik rate-limit middleware; admin/config routes (`/`, `/config`, `/details`) sit behind the Authentik forward-auth middleware; the stateless `/notify` (URLs-in-body) endpoint is disabled entirely.
- R10. Hardening env set: `APPRISE_AUTH_REQUIRED=yes`, per-key `user` access mode, `STRICT_MODE=yes`, `APPRISE_ALLOW_SERVICES=ntfy`, `APPRISE_STATEFUL_MODE=simple`, `APPRISE_STATELESS_MODE=disabled`, `APPRISE_ATTACH_SIZE=0`, `APPRISE_ATTACH_REJECT_URL=internal`, `APPRISE_ALLOW_TEMPLATES=no`, `APPRISE_CONFIG_LOCK=yes`, `APPRISE_TRUSTED_ORIGINS=https://apprise.taegost.com`.
- R11. Apprise→ntfy works end to end over the in-cluster route: a POST to `/notify/{key}` arrives as an ntfy notification.

#### R10.D1. APPRISE_STATELESS_MODE=disabled added to hardening env set

**Decision:** R10 (Apprise hardening env) gains `APPRISE_STATELESS_MODE=disabled`, and U6 (e2e proof) gains a stateless-rejection negative test.
**Why:** R9 promised the stateless `/notify` endpoint disabled entirely, but none of R10's original ten env vars did it — upstream's only control is `APPRISE_STATELESS_MODE=disabled`. Without it the app ships with URLs-in-body publishing enabled on a public hostname, defeating the one-credential model.
**Source:** user, 2026-12-11 doc-review walkthrough

#### R9.D1. Public Apprise surface recorded as superseding issue #105's internal-only line

**Decision:** Apprise's public `/notify/{key}` surface (R9) supersedes issue #105's original "internal-only" scope for Apprise; the issue's acceptance criteria were amended to match on 2026-12-12.
**Why:** Off-cluster sources that speak Apprise but not ntfy need a public path while admin/config routes stay behind Authentik — the issue's original acceptance line would read as unmet at close-out. The amendment keeps issue and plan in lockstep.
**Source:** user, 2026-12-12 approved review agent product-lens's proposal, doc-review round 1

### Exposure and network

- R12. Per-app certificates for both hostnames issued directly from `letsencrypt-taegost-prod` (no staging pass — KTD8.D1), IngressRoutes in each app's namespace with `default-headers`; no Authentik middleware on any ntfy route.
- R13. NetworkPolicies: ntfy ingress from Traefik plus the apprise namespace (namespaceSelector, ntfy service port only — the KTD7 route), egress kube-dns + postgres namespace 5432 only; Apprise ingress from Traefik only, egress kube-dns + ntfy namespace only. Egress to cluster services expressed as namespaceSelectors, never `ipBlock` to MetalLB IPs or public URLs (hairpin rule).
- R16. Public DNS for both hostnames via the existing aws-ddns Route53 updaters — `ntfy.taegost.com` and `apprise.taegost.com` added to the `DOMAIN` list in `apps/aws-ddns/deployment-aws-ddns-taegost.yaml` (one edit, both records; Apprise's is pre-staged for U5). Records verified resolving to the cluster IP before any external verification.

#### R13.D1. ntfy ingress admits the apprise namespace

**Decision:** R13's ntfy NetworkPolicy ingress allowlist is Traefik plus the apprise namespace via namespaceSelector, scoped to the ntfy service port only; Apprise's ingress stays Traefik-only.
**Why:** KTD7's in-cluster Apprise→ntfy route and R11's e2e proof require exactly that traffic, but "ntfy ingress from Traefik only" dropped it — the R13 line matched the default-deny posture everywhere except the one flow the plan exists to prove. Service-port scoping keeps the admission minimal.
**Source:** user, 2026-12-12 approved review agent feasibility's proposal, doc-review round 1

### Documentation and seams

- R14. `docs/notifications.md` in house style: architecture, security model, the issue's source→path table, provisioning/rotation procedures, verification, restore, and the `?auth=` query-param policy (headers everywhere a source supports them).
- R15. The 4096-byte ntfy message limit (the default `message-size-limit`, kept at default deliberately — raising it is untested upstream and breaks FCM/APNS delivery) is documented (Apprise accepts 7800-byte bodies — messages between 4K and 7.8K fail at ntfy with HTTP 400), and the end-to-end test exercises an over-limit message so the failure shape is known.

---

## Key Technical Decisions

**Grouping:** hub storage · auth · topology · exposure · router.

### KTD1. ntfy state in shared Postgres, direct to primary, no PVC

`database-url` moves the message cache, user manager, and usage counters into the shared CNPG cluster; the PG backend has been ntfy.sh's production storage since the experimental label was dropped (v2.27.0). Nightly pg_dump covers it for free, and the auth database stops being a PVC-rebuild concern. ntfy maintains its own long-lived connection pool (defaults 10 conns), so it connects direct to `postgres-rw.postgres.svc.cluster.local:5432`, bypassing the PgBouncer pooler — the pooler's transaction mode with pgx prepared statements is unverified territory, and the runbook's direct-connection exception list is extended by U7 to cover this case (KTD1.D2). Setting `cache-file`, `auth-file`, or `web-push-file` alongside `database-url` is a fatal startup error in ntfy — the config must not contain them. With attachments disabled, no filesystem state remains: no PVC, and `strategy: RollingUpdate` replaces Recreate.

#### KTD1.D1. ntfy storage moved from SQLite-on-Longhorn to shared Postgres

**Decision:** ntfy uses `database-url` against the shared CNPG cluster instead of a Longhorn PVC with SQLite files.
**Why:** The user read the ntfy docs mid-walkthrough and chose the Postgres backend so the existing cluster, its HA, and its nightly backups carry the notification state; it also eliminates the PVC and the fsGroup story entirely.
**Source:** user, 2026-12-11 settings walkthrough

#### KTD1.D2. Direct-connection warrant points at the runbook's exception list

**Decision:** KTD1's warrant now says U7 extends the runbook's direct-connection exception list with ntfy's case (long-lived pool + pgx prepared statements under transaction pooling) instead of claiming the repo already sanctions it; `docs/postgres-runbooks.md` joins U7's Files list.
**Why:** The runbook's exception list is closed and did not name ntfy's reason — the old wording would leave notifications.md and the runbook disagreeing after landing, inviting a future "fix" that moves ntfy onto the pooler and reintroduces the breakage KTD1 exists to avoid.
**Source:** user, 2026-12-12 approved review agent adversarial's proposal, doc-review round 1

### KTD2. Declarative auth, secrets split by sensitivity

Users (`NTFY_AUTH_USERS`, bcrypt hashes), tokens (`NTFY_AUTH_TOKENS`), and the database URL (`NTFY_DATABASE_URL`) arrive as env from a SealedSecret — hashes and bearer tokens never sit in git or the ArgoCD UI. ACLs (`auth-access`) stay in the ConfigMap `server.yml` where they are reviewable. Provisioning semantics: config-listed users are created/updated at startup; removing an entry deletes the user on next restart; manually-created users added to config become provisioned (and deletable by later removal). UI/API password changes to provisioned users return 409 — rotation is edit-secret + rollout restart. Consequence the docs must carry: `NTFY_AUTH_USERS` is the single source of truth for users; never create users through the UI; never remove an entry casually. Day one: `taegost` (admin) and `apprise` (write-only on the test topic). Token cap: 60 per user, hardcoded.

### KTD3. Single replica everywhere; no cluster mode

ntfy is one replica: without the experimental cluster mesh, subscriber fan-out is per-pod (a publish on pod A misses pod B's streams except via a 1-second DB-tail lag path), rate-limit token buckets stay per-pod, and there is no graceful drain. The cluster mode itself is documented "experimental and not ready for production," requires a private inter-node listener that "must not be publicly reachable," and its option names are still churning — the user's assessment ("far more hassle than it's worth for DR") matches upstream's own maturity language. Node-failure survival comes from CNPG's HA (the data) plus ordinary pod rescheduling (~1 min, zero data loss). Apprise is one replica per upstream's own Kubernetes example; multi-replica stateful is undocumented and multi-replica stateless defeats the credential model (KTD6).

### KTD4. Authentik guards Apprise's UI only; ntfy uses its native login

ntfy's API serves topics at arbitrary root paths — the same paths a browser loads the web app from — so there is no path set that covers the UI without also covering machine traffic, and forward-auth answers non-browser clients with an SSO redirect they cannot complete. ntfy's native stack (`deny-all` + `enable-login` + `require-login`) already walls the entire app. Apprise splits cleanly (`/notify/` is a stable prefix), so its admin/config routes take the Authentik forward-auth middleware with the specific route ordered before the catch-all, following the existing prowlarr pattern and the hermes route-ordering lesson. The Authentik provider for `apprise.taegost.com` is a manual UI step sequenced before Apprise verification.

#### KTD4.D1. Authentik requirement dropped for ntfy

**Decision:** No Authentik forward-auth on any ntfy route; ntfy authenticates exclusively through its own login and tokens.
**Why:** The user originally wanted both apps behind Authentik; after the path-overlap walkthrough (topic URLs serve both the web app and the API) they accepted native-only auth for ntfy and confirmed Authentik for Apprise's admin surface.
**Source:** user, 2026-12-11 settings walkthrough

### KTD5. Traefik `writeTimeout: 0`, keep `readTimeout: 320s`

Live-streaming subscriptions (SSE) are severed when an entrypoint's response-write deadline expires. This repo pins both websecure responding timeouts to 320s as fastCRW scrape insurance, and `writeTimeout` is the knob that cuts ntfy's streams at 320s — `readTimeout` only bounds reading the request, which completes in milliseconds and was never the bottleneck (the values file's own comment says so). The fix sets `writeTimeout: 0` (restoring Traefik's unlimited-write default) and keeps `readTimeout: 320s` with its fastCRW insurance intact; the comment block is rewritten to document both rationales. fastCRW loses only proxy-side insurance — its engine still self-terminates scrapes at ~305s. The user confirmed removing the stream-killing cap during the walkthrough (initially framed as `readTimeout: 0`); flow analysis against the actual values file corrected the knob before this plan was written. Idle connections stay capped by `idleTimeout` (180s), which healthy streams never touch (45s keepalive).

#### KTD5.D1. Stream-timeout fix retargeted from readTimeout to writeTimeout

**Decision:** Remove the websecure response-write cap (`writeTimeout: 0`) rather than the request-read cap.
**Why:** The user approved "remove the 60s cap" based on the research framing of that session; reading `apps/traefik/values.yaml` showed the repo already pins 320s on both knobs and that writes are what sever SSE. The decision substance (streams must survive) is unchanged; the knob and the fastCRW comment context are corrections from evidence.
**Source:** research, 2026-12-11 flow analysis vs apps/traefik/values.yaml

### KTD6. Apprise is stateful, single-replica, key-plus-credentials

Stateless mode requires every caller to embed destination URLs (tokens included) in each POST — it breaks the design where an external app knows exactly one credential and nothing downstream, and `locked` keys cannot use it at all. Stateful multi-replica on RWX is undocumented upstream (code shows deliberate shared-directory support, but zero official examples or tests). So: 1 replica, RWO Longhorn `/config`, `Recreate`. Each source gets its own config group with `user` access mode — a real username/password pair scoped to that group — plus the group key. The `/notify` payload never carries destination URLs.

### KTD7. Apprise→ntfy rides the in-cluster service URL

The config group's destination is `ntfy://<credentials>@ntfy.ntfy.svc.cluster.local:<port>/<topic>` (plain `ntfy://` — `ntfys://` would attempt TLS in-cluster and fail), carrying the `apprise` service user's credentials, write-only on the target topic. The MetalLB hairpin rule applies: Apprise never calls ntfy's public URL; the NetworkPolicy expresses the target as a namespaceSelector on the ntfy namespace. With `APPRISE_ALLOW_SERVICES=ntfy` and `APPRISE_ATTACH_SIZE=0`, Apprise needs no internet egress at all — its egress is DNS plus the ntfy namespace.

### KTD8. Per-app certificates on the taegost.com issuers

Both hostnames get per-app Certificates issued directly from `letsencrypt-taegost-prod` — no staging pass (KTD8.D1) — with IngressRoutes in each app's namespace: the mealie/manyfold pattern and the issue's stated convention, not the traefik-namespace wildcard the fastcrw route uses.

#### KTD8.D1. Staging-issuer pass skipped

**Decision:** Certificates for both hostnames issue directly from `letsencrypt-taegost-prod`; the staging-first-then-flip step is dropped from R12, U3, and U4.
**Why:** Staging-first was insurance for the initial cert-manager/DNS-01 bootstrap, not a per-app requirement — the fleet's dozen-plus existing per-app certs prove the issuance flow. Skipping it removes a two-sync dance and a throwaway cert per hostname.
**Source:** user, 2026-12-11 plan walkthrough

### KTD9. Message-size limit kept at the 4096-byte default, documented

ntfy's message limit is 4096 bytes — the default of the configurable `message-size-limit`, kept at default deliberately: raising it is untested upstream and breaks FCM/APNS push delivery. The Apprise ntfy plugin allows 7800-byte bodies. Messages between 4K and 7.8K pass Apprise and fail at ntfy with HTTP 400. The limit is documented in `docs/notifications.md` and the runbook notes the symptom; the e2e verification includes an over-limit message so the failure shape is observed once, deliberately.

---

## Scope Boundaries

- **Wiring any source** (Sonarr, WUD, Gatus, Uptime Kuma, Grafana, Alertmanager, ArgoCD, Home Assistant, game servers) — each is its own follow-up PR once the endpoints exist; per-source ntfy users/tokens are created then, not now.
- **Phone-side client choice** — being evaluated separately; changes nothing server-side for Android/web clients. If the evaluation selects the iOS app, instant delivery additionally requires server-side `upstream-base-url: https://ntfy.sh` (a config/PR change; message poll requests are then forwarded to ntfy.sh) — Scope.D1.
- **Monitoring stack** — separate decision; every candidate has an ntfy path.
- **Cluster-down alert path** (issue open question 1) — deferred to its own follow-up issue per user decision; the issue requires an answer only before the first source wires up.
- **Kyllene Android server-URL support and Unraid's notification agent** — unverified upstream; exceptions to design around during wiring, not deployment blockers.
- **Web push, email publishing, attachments (both apps)** — off; enablement later is a config/PR change.

#### Scope.D1. Phone-client line qualified for the iOS case

**Decision:** The phone-side client boundary now states it holds for Android/web clients only: selecting the iOS app additionally requires server-side `upstream-base-url: https://ntfy.sh`, which forwards message poll requests to ntfy.sh.
**Why:** Without the caveat, an iOS selection gets misdiagnosed as a client bug during the separate evaluation — the server piece is this plan's surface even though the choice itself is not.
**Source:** user, 2026-12-12 approved review agent adversarial's proposal, doc-review round 1

### Deferred to Follow-Up Work

- Follow-up issue: failure-independent notification path for cluster-down alerts (Unraid → public ntfy.sh or an equivalent external route).
- Follow-up PRs: per-source wiring (ntfy users/tokens or Apprise groups + docs rows), one per source.
- Later option: Apprise `APPRISE_ALLOW_SERVICES` widening when a second destination (Telegram, email) is added — one env change + restart.

---

## Risks & Dependencies

- **Traefik change is entrypoint-global** — every websecure route loses the 320s write cap. Mitigation: fastCRW self-limits at ~305s; comment rewrite documents the rationale; post-change verification holds an SSE stream past 320s and spot-checks a fastCRW scrape still completes.
- **CNPG managed-role addition behavior** — adding a role to `cluster-postgres.yaml` may trigger instance reconciliation; verify CNPG's behavior for managed-role changes at execution (no data risk; avoid surprise restarts during the day).
- **Apprise securityContext is audit-gated** — the image runs supervisord/nginx as root with no USER directive; the actual context (UID, capabilities, tmp mounts for `/run`, `/var/log/nginx`, `/var/lib/nginx` under a read-only rootfs) comes from `.claude/skills/homelab-image-audit/audit.sh --image caronc/apprise:2.4.0 --type <type>`, adding a base-image KB entry if the type is unknown. Same gate for `binwiederhier/ntfy:v2.38.4`.
- **ntfy readiness is DB-blind** — `/v1/health` and `/v1/ready` are auth-exempt (verified in source) but do not check Postgres without clustering; a PG outage leaves ntfy Ready while publishes fail. Accepted for a homelab; documented, with `ntfy_db_up` noted as the metric that would catch it.
- **Rate-limit double stack** — Traefik's rateLimit is per-pod (×2 with two Traefik replicas) and NAT'd clients share a bucket; ntfy enforces its own visitor limits underneath. Mitigation: set the Traefik limit comfortably above ntfy's `visitor-request-limit` defaults, copy the n8n webhook rate-limit middleware shape, verify with a deliberate 429 test.
- **Dual-secret password sync** — the DB password lives in two SealedSecrets (postgres ns for CNPG, ntfy ns for `database-url`); a mismatch CrashLoops with auth failures. Rotation procedure documented in `docs/notifications.md`.
- **Schema upgrades are one-way** — pre-upgrade manual backup trigger before any ntfy image bump; downgrades unsupported (newer schema refuses older binaries).
- **Authentik provider is a manual dependency** — Apprise UI verification blocks on the forward-auth provider existing; sequenced explicitly in U6.
- **Probes vs first-boot migrations** — ntfy runs PG schema migrations before serving; startupProbe with a generous budget (httpGet probes — no exec-probe timeout concerns).

---

## System-Wide Impact

- `apps/traefik/values.yaml` changes affect every websecure route in the cluster (write side only; see KTD5).
- `apps/postgres/cluster-postgres.yaml` gains a managed role — shared-cluster touch, verify reconciliation behavior (risk above).
- The backup fleet gains a 04:30 ET slot, deliberately shared with librechat's MongoDB dump (`apps/librechat/cronjob-librechat-db-backup.yaml`) — accepted overlap (different engine and target: mongodump on PSMDB vs pg_dump on CNPG; 15-minute slots are nearly exhausted). Stagger-policy revisit tracked in its own issue; 02:00–02:59 dead hour avoided. The CronJob image must pin exactly `postgres:18.3` to satisfy `db-version-pin-check.sh` lockstep with `cluster-postgres.yaml`.
- Two new public hostnames on taegost.com (DNS-01 via the existing taegost Route53 credentials; no new issuer infrastructure).
- `apps/aws-ddns/deployment-aws-ddns-taegost.yaml` gains two records — the Route53 updater starts routing both hostnames to the cluster's public IP. This is the prerequisite for every external check (curl, SSO redirects, phone clients); cert DNS-01 uses TXT records and would succeed regardless, but without the A records the hostnames resolve nowhere.

#### SWI.D1. 04:30 backup slot kept; MongoDB overlap accepted

**Decision:** ntfy's nightly pg_dump stays at 04:30 ET, sharing the slot with librechat's MongoDB dump rather than moving to 04:45 ET as the review proposed.
**Why:** 15-minute slots are nearly exhausted; the only collision is a mongodump on a different engine and target (PSMDB vs CNPG), which the user judged acceptable. A fleet-wide move to 5-minute staggering is deferred to a dedicated issue.
**Source:** user, 2026-12-11 doc-review walkthrough

---

## Documentation / Operational Notes

`docs/notifications.md` (U7) carries: architecture diagram, the source→path compatibility table from issue #105, the security model (deny-all, per-source write-only credentials, the `?auth=` policy — headers everywhere a source supports them, query param only where a source cannot, then called out by name, and never commit, paste into tickets, or leave in shell history a URL carrying `?auth=` — share the bare topic URL and keep the token in the client's credential store; plus the Apprise config DB on the `/config` PVC stores group destination URLs and per-key credentials in plaintext — the PVC is secret material, intentionally not backed up since groups are re-creatable via the UI, and any future backup of it must be treated as secret), declarative state discipline (single source of truth, deletion-on-removal, 409 rotation), credential rotation procedures (ntfy tokens = edit secret + restart; Apprise keys = `/move/{key}`; DB password = both secrets + CNPG), the restore flow (scale ntfy to 0 → pg_restore into a scratch database via `postgres-rw`, verify → promote to the live ntfy database → scale up, per the scratch-first discipline in `docs/postgres-backups.md`; users/tokens self-heal from env — U7.D3), the 4KB limit (KTD9), and verification commands. CLAUDE.md gains the two app rows in Repository Structure and the docs listing.

---

## High-Level Technical Design

```mermaid
flowchart TB
  subgraph future["Future sources (wired in follow-up PRs)"]
    ARR["*arr / WUD / Gatus / Kuma"]
    EXT["Off-cluster game servers"]
  end
  PHONE["Phone + web (authenticated)"]
  subgraph cluster["homelab-k8s"]
    TRAEFIK["Traefik websecure :443"]
    NTFY["ntfy (1 replica, no PVC)"]
    APPRISE["Apprise API (1 replica, /config PVC)"]
    AUTH["Authentik forward-auth"]
    PG[("CNPG Postgres -rw")]
    SMB[("Unraid SMB backups")]
    BACKUP["ntfy db-backup CronJob"]
  end
  ARR -->|"Bearer token, ntfy.taegost.com"| TRAEFIK
  EXT -->|"Basic per-key, apprise.taegost.com/notify/{key}"| TRAEFIK
  PHONE -->|"login + SSE streams"| TRAEFIK
  TRAEFIK --> NTFY
  TRAEFIK -->|"/notify/{key} (rateLimit, no SSO)"| APPRISE
  TRAEFIK -->|"UI routes"| AUTH
  AUTH -.->|"forward-auth"| APPRISE
  APPRISE -->|"ntfy:// in-cluster svc, apprise user"| NTFY
  NTFY -->|"database-url (all state)"| PG
  PG -.->|"pg_dump reads"| BACKUP
  BACKUP -->|"nightly dump 04:30 ET"| SMB
```

Deploy order (each step verifiable before the next): Traefik timeout change → Postgres role + secrets (runbook Phase 1) → ntfy app + aws-ddns records + backup CronJob (Phase 2) → ntfy verification (Phase 3, incl. SSE >320s) → Apprise app → Authentik provider (manual) → Apprise config group + e2e → docs.

---

## Implementation Units

### U1. Traefik websecure `writeTimeout: 0`

**Goal:** Streaming responses on websecure survive past 320s; fastCRW read-side insurance and rationale preserved.
**Requirements:** R6 (authenticated streaming works), R12 adjacency (ntfy route quality).
**Dependencies:** none.
**Files:** `apps/traefik/values.yaml` (modify the websecure `respondingTimeouts` block and its comment), `docs/fastcrw-mcp.md` (update its description of the pinned timeouts), `docs/solutions/best-practices/fastcrw-major-version-upgrade-traps.md` (retarget Trap 4's writeTimeout=320s check to readTimeout only).
**Approach:** Set `writeTimeout: 0`, keep `readTimeout: 320s`. Rewrite the comment block per repo comment standards, retaining everything the current block documents: fastCRW scrape insurance on the read side, the chart-default-drift insurance note, the public unauthenticated routes (wordpress, authentik) returning to unlimited writeTimeout as an accepted trade-off (stock Traefik posture), the original unlimited-write default being restored so ntfy SSE streams live, the entrypoint-global scope, and the shortest-hop debugging note. Bound by KTD5 (writeTimeout, not readTimeout).
**Patterns to follow:** existing comment block in `apps/traefik/values.yaml` (60–76); `docs/plans/` cross-reference convention in newer headers.
**Test scenarios:**
- After rollout, `curl -N` an authenticated ntfy SSE stream (requires U3/U4) and hold it >320s without disconnect — the definitive empirical check.
- Confirm a long fastCRW scrape still completes (spot-check after rollout).
**Verification:** Traefik pods rolled; `kubectl get ingressroute` unaffected; the SSE hold test passes in U4; both fastCRW docs no longer describe a 320s write cap.

#### U1.D1. fastCRW docs added to U1's file list

**Decision:** U1 (Traefik timeout change) also updates `docs/fastcrw-mcp.md` and `docs/solutions/best-practices/fastcrw-major-version-upgrade-traps.md`.
**Why:** Both committed docs describe the current 320s/320s pins; leaving them stale means the trap doc's Trap 4 would instruct a future reader to "fix" writeTimeout back to 320s, silently re-breaking ntfy SSE streams.
**Source:** user, 2026-12-11 doc-review walkthrough

#### U1.D2. Comment rewrite retains all current rationales

**Decision:** U1's (Traefik timeout change) comment-rewrite spec explicitly retains the chart-default-drift insurance note and the public-unauthenticated-route trade-off (wordpress/authentik routes return to unlimited writeTimeout — stock Traefik posture), alongside the fastCRW and ntfy rationales.
**Why:** The current values.yaml comment documents those two trade-offs; the original rewrite list named neither, so an implementer following it verbatim would erase documented reasoning. Also corrected the Requirements citation from R7 (declarative provisioning) to R6 (authenticated streaming) — R6 is the streaming-auth requirement.
**Source:** user, 2026-12-11 doc-review walkthrough (review FYI observations)

### U2. Postgres role, database, and secret pair for ntfy

**Goal:** The ntfy database, `ntfy` role, and both identical secrets exist and are verified before any ntfy workload.
**Requirements:** R3 (phased provisioning per runbook).
**Dependencies:** none (parallel-safe with U1).
**Files:** `apps/postgres/cluster-postgres.yaml` (modify: managed role `ntfy`), `apps/ntfy/database-ntfy.yaml` (new Database CRD, namespace `postgres`), `apps/ntfy/sealedsecret-ntfy-db-credentials.yaml` (new, namespace `postgres`), `apps/manifests/ntfy.yaml` (new ArgoCD Application — manifest only, no workload resources; moved from U3 per U2.D3).
**Approach:** Follow `docs/postgres-runbooks.md` Phase 1 exactly: add the role to `spec.managed.roles`, create the database via the Database CRD, and write the plaintext `secret-ntfy-db-credentials.yaml` with an underscore-only placeholder plus the single-line `kubeseal` command alongside it (namespace `postgres` only — the ntfy-ns copy of the DB password is U3's `database_url` key, not a second seal here; the namespace must exist or be dry-run-created before sealing per `docs/sealed-secrets.md` Step 0). Division of labor, plan-wide: the implementor creates `secret-*.yaml` files with placeholders and documents the kubeseal commands; the operator fills real values and runs the seals manually — the implementor never seals. Verify CNPG reconciles the role (check managed role status) and note whether the cluster restarted. Bound by KTD1 (direct-to-primary target).
**Patterns to follow:** mealie/honcho role entries in `cluster-postgres.yaml`; `docs/sealed-secrets.md` workflow.
**Test scenarios:**
- `kubectl get managedrole`-equivalent status shows `ntfy` reconciled; `psql` via the postgres pod confirms the role can connect to database `ntfy` and nothing else.
- Pre-commit suite passes (plaintext-secret guard, YAML validity).
**Verification:** Runbook Phase 1 checklist green; the `postgres`-namespace secret is sealed (by the operator) and in place. Cross-namespace identity — the same DB password inside U3's `sealedsecret-ntfy.yaml` `database_url` — is verified in U4, where the ntfy-ns secret first exists. The ArgoCD Application `apps/manifests/ntfy.yaml` is picked up by app-of-apps from this unit onward (U2.D3).

#### U2.D1. Database CRD added to U2 file list

**Decision:** U2 (Postgres provisioning) creates the ntfy database via a standalone Database CRD — `apps/ntfy/database-ntfy.yaml`, namespace `postgres` — matching the mealie pattern (`apps/mealie/database-mealie.yaml`).
**Why:** The unit's Approach already said "create the database" per runbook Phase 1, but the Files list omitted the CRD that carries it; an implementer executing the Files line verbatim would skip a required artifact.
**Source:** review agent coherence

#### U2.D2. U2 scoped to the postgres-ns secret; operator seals all secrets

**Decision:** U2 (Postgres provisioning) creates and verifies only the `postgres`-namespace secret; the ntfy-ns copy of the DB password is U3's `database_url` key (cross-checked in U4). Plan-wide: the implementor writes `secret-*.yaml` placeholder files and documents kubeseal commands; the operator fills values and runs the seals manually.
**Why:** U2's original verification demanded a secret only U3 creates, and its seal instruction implied the implementer seals. Neither matches the workflow — the operator seals every secret by hand per `docs/sealed-secrets.md`.
**Source:** user, 2026-12-11 doc-review walkthrough

#### U2.D3. ArgoCD Application manifest moved from U3 to U2

**Decision:** `apps/manifests/ntfy.yaml` (the ArgoCD Application) is created in U2 (Postgres provisioning), not U3; U3's "picked up by app-of-apps automatically" verification line moves to U2 with it.
**Why:** U2's Approach follows runbook Phase 1 "exactly," and Phase 1's first step is creating the Application manifest — without it nothing watches `apps/ntfy/`, so the Database CRD and postgres-namespace secret never deploy and U2's own verifications cannot pass.
**Source:** user, 2026-12-12 approved review agent feasibility's proposal, doc-review round 1

### U3. ntfy application manifests

**Goal:** ntfy runs as a pinned single replica with deny-all auth, PG-backed state, Traefik-only ingress, and its nightly backup job.
**Requirements:** R1 (deployed, pinned, single replica), R2 (PG state, no PVC), R4 (backup CronJob), R5 (deny-all), R6 (web login), R7 (declarative secrets), R12 (cert + route), R13 (NetworkPolicy), R16 (public DNS records via aws-ddns).
**Dependencies:** U2 (Postgres provisioning).
**Files:** `apps/ntfy/configmap-ntfy-server.yaml`, `apps/ntfy/deployment-ntfy.yaml`, `apps/ntfy/service-ntfy.yaml`, `apps/ntfy/ingressroute-ntfy.yaml`, `apps/ntfy/certificate-ntfy.yaml`, `apps/ntfy/networkpolicy-ntfy.yaml`, `apps/ntfy/sealedsecret-ntfy.yaml` (namespace `ntfy`: keys `auth_users`, `auth_tokens`, `database_url`), `apps/ntfy/cronjob-ntfy-db-backup.yaml`, `apps/ntfy/persistentvolumeclaim-ntfy-db-backups.yaml`, `apps/aws-ddns/deployment-aws-ddns-taegost.yaml` (modify: add both hostnames to the `DOMAIN` list).
**Approach:** ConfigMap `server.yml` (non-secret): `base-url: https://ntfy.taegost.com`, `listen-http: ":2586"` (unprivileged — final port confirmed by the image audit), `auth-default-access: deny-all`, `enable-login`/`require-login: true`, `enable-signup: false`, `behind-proxy: true`, `cache-duration: "12h"`, `auth-access` ACLs (`apprise` write-only on the test topic), NO `cache-file`/`auth-file`/`web-push-file` (fatal with `database-url`). SealedSecret env (per U2.D2: implementor writes `secret-ntfy.yaml` with underscore-only placeholders + the single-line kubeseal command; the operator fills values — bcrypt hashes via `ntfy user hash` — and seals): `NTFY_AUTH_USERS` (`taegost` bcrypt admin + `apprise` user), `NTFY_AUTH_TOKENS` (the apprise token), `NTFY_DATABASE_URL` (`postgres://ntfy:...@postgres-rw.postgres.svc.cluster.local:5432/ntfy` + pool params). Deployment: image `binwiederhier/ntfy:v2.38.4`, 1 replica, RollingUpdate, `ntfy serve`, securityContext from `audit.sh --image binwiederhier/ntfy:v2.38.4` (expect non-root + drop ALL + fsGroup n/a, read-only rootfs candidate — no writable paths), startupProbe/httpGet `/v1/health` generous budget, readiness `/v1/ready`. Backup CronJob per `docs/postgres-backups.md` new-app steps: 04:30 ET, `timeZone: America/New_York`, image exactly `postgres:18.3`, envFrom the db-credentials secret, smb-backups PVC. Certificate: prod issuer directly, no staging pass (KTD8.D1). Public DNS (R16): add `ntfy.taegost.com apprise.taegost.com` to the `DOMAIN` env list in `apps/aws-ddns/deployment-aws-ddns-taegost.yaml` — the updater maintains the zone's Route53 A records on its recheck interval; both records land in this unit's single edit (Apprise's is pre-staged so its unit needs no DNS change). Run the image audit and add a base-image KB entry before writing securityContext (repo rule; never copy another app's context). Networkpolicy-ntfy.yaml implements R13: ntfy ingress from Traefik plus the apprise namespace (namespaceSelector, ntfy service port only — the KTD7 route per R13.D1). Bound by KTD1, KTD2, KTD3, KTD8.
**Patterns to follow:** `apps/mealie/certificate-mealie.yaml` + `ingressroute-mealie.yaml`; `apps/fastcrw/deployment-fastcrw.yaml` (securityContext, `automountServiceAccountToken: false`); `apps/searxng/configmap-searxng.yaml` (file-bearing ConfigMap + subPath gotcha comment); `apps/mealie/cronjob-mealie-db-backup.yaml`.

#### U3.D1. aws-ddns records added to U3

**Decision:** U3 (ntfy manifests) also adds `ntfy.taegost.com` and `apprise.taegost.com` to the `DOMAIN` list in `apps/aws-ddns/deployment-aws-ddns-taegost.yaml` (new R16), with a `dig` resolution check in its test scenarios.
**Why:** Public DNS records are not automatic — the aws-ddns Route53 updaters maintain them from per-zone `DOMAIN` lists. Without the entries, both hostnames resolve nowhere and every external check (U4 curl, U6 SSO/e2e, phone clients) fails regardless of cert and IngressRoute correctness. The user caught the omission during the review walkthrough; neither the plan nor any of the 7 reviewers had connected the "public DNS must exist" residual to the aws-ddns mechanism.
**Source:** user, 2026-12-11 doc-review walkthrough

#### U3.D2. R16 added to U3's Requirements line

**Decision:** U3's (ntfy manifests) Requirements line now lists R16 (public DNS records via aws-ddns), closing the coverage gap U3.D1 left.
**Why:** U3.D1 assigned the aws-ddns DOMAIN-list edit to U3, but the Requirements line omitted R16 — a coverage check built from Requirements lines read the DNS work as orphaned, since every other R-ID appears in some unit's Requirements line.
**Source:** review agent coherence, 2026-12-11 doc-review round 1

**Test scenarios:**
- Pre-commit suite green (sync waves on the SealedSecret at −1 in both annotation locations, IngressRoute check, NetworkPolicy namespaceSelector check, probe check, DB version pin on the CronJob image, dead-hour check at 04:30).
- ArgoCD sync creates everything; pod goes Ready after migrations.
- Manifest review: no `cache-file`/`auth-file`/`web-push-file` present anywhere.
- External DNS: `dig +short ntfy.taegost.com apprise.taegost.com` returns the cluster's public IP after one aws-ddns recheck cycle (records were absent before this plan — not pre-existing).
**Verification:** Pod Running/Ready; ArgoCD app Healthy (the Application manifest itself landed in U2 per U2.D3).

### U4. ntfy verification (runbook Phase 3)

**Goal:** Every auth and delivery property proven with curl before Apprise exists.
**Requirements:** R5 (deny-all negative tests), R6 (login), R4 (backup green), R7 (declarative state), R15 (4KB ceiling observed).
**Dependencies:** U3, U1 (SSE test).
**Files:** none — verification procedures recorded into `docs/notifications.md` in U7.
**Approach:** First-boot logs checked for provisioning errors (users/tokens created — the 60-token cap and malformed-list failure modes live here). Negative tests: anonymous list/subscribe/publish → 403; `apprise` token read attempt on its topic → 403; `apprise` token publish to a foreign topic → 403. Positive: admin login via web UI; token publish → subscribed client receives. SSE hold >320s (U1's empirical check). Over-limit message (>4096 bytes) → observe the HTTP 400 shape. Cert: prod-issued on first sync (KTD8.D1 — no staging pass or flip). Trigger one manual backup run → green, dump present on SMB, size sane.
**Test scenarios:**
- Each negative test returns the expected status (no topic list, no subscribe, no publish without credentials).
- Restart the pod: users/tokens/ACLs identical (declarative self-heal), 12h cache intact via PG.
**Verification:** All checks green; findings folded into U7's doc content.

### U5. Apprise application manifests

**Goal:** Apprise runs pinned, persistent, hardened, with the split public surface.
**Requirements:** R8 (deployed, pinned, persistent), R9 (notify public + rate limit + Authentik on admin), R10 (hardening envs), R12 (cert + route), R13 (NetworkPolicy).
**Dependencies:** U3 (ntfy service must exist as the destination).
**Files:** `apps/apprise/deployment-apprise.yaml`, `apps/apprise/service-apprise.yaml`, `apps/apprise/ingressroute-apprise.yaml`, `apps/apprise/middleware-apprise-notify-ratelimit.yaml`, `apps/apprise/certificate-apprise.yaml`, `apps/apprise/networkpolicy-apprise.yaml`, `apps/apprise/persistentvolumeclaim-apprise-config.yaml`, `apps/apprise/sealedsecret-apprise.yaml` (keys: `admin-user`, `admin-password`, `web-auth-secret`), `apps/manifests/apprise.yaml`.
**Approach:** Env set per R10 (all values inline except the three secret keys, which arrive via `secret-apprise.yaml` placeholders — per U2.D2 the operator fills values and seals). During the image audit, resolve the probe-auth question: verify whether GET `/status` is auth-exempt in apprise-api 2.4.0 under `APPRISE_AUTH_REQUIRED=yes` (kubelet httpGet probes cannot send credentials); if it is auth-gated, exempt `/status` inside the pod via an nginx `location-override.conf` (the upstream-documented override mechanism) — do not weaken `APPRISE_AUTH_REQUIRED` and do not route probes through Traefik. securityContext from `audit.sh --image caronc/apprise:2.4.0 --type <type>` — expect root-supervisord image; the audited context decides UID/fsGroup; readOnlyRootFilesystem likely requires tmp emptyDirs for `/run`, `/var/log/nginx`, `/var/lib/nginx` plus `/tmp`; add the KB entry if type unknown. PVC: Longhorn RWO 1Gi `/config`; `/attach` unwritten (`ATTACH_SIZE=0`). IngressRoute: two routes — `PathPrefix(/notify)` first with `default-headers` + the rate-limit middleware (no Authentik), catch-all `/` with `default-headers` + `authentik` — explicit ordering per the hermes lesson, with per-path auth comments. NetworkPolicy: ingress traefik→8000; egress DNS + namespaceSelector ntfy on the ntfy port; no internet. Bound by KTD4, KTD6, KTD7, KTD8.
**Patterns to follow:** `apps/arr-stack/prowlarr/ingressroute-prowlarr.yaml` (route split with API-vs-SSO middleware); `apps/traefik/middlewares/middleware-authentik.yaml` (cross-ns reference form); `middleware-n8n-webhook-ratelimit.yaml` (rateLimit shape); `apps/fastcrw/networkpolicy-fastcrw.yaml` (egress structure, minus the internet block).
**Test scenarios:**
- Pre-commit green (all YAML checks).
- Anonymous POST to `/notify/{key}` without credentials → 401/403.
- Pod reaches Ready with probes on `/status` under `APPRISE_AUTH_REQUIRED=yes` (either the endpoint is auth-exempt, or the nginx override exempts it — if neither, stop and reassess before proceeding).
- Browser to `https://apprise.taegost.com/` without Authentik session → redirected to SSO (after U6 provider exists; before that, expect the forward-auth failure — sequence accordingly).
**Verification:** Pod Ready (probes `/status`), ArgoCD Healthy, route split behaves as above.

#### U5.D1. Probe-auth question made an explicit audit gate

**Decision:** U5 (Apprise manifests) verifies `/status` auth-exemption during the image audit; if auth-gated, kubelet probes hit an nginx `location-override.conf` exemption inside the pod.
**Why:** `APPRISE_AUTH_REQUIRED=yes` may 401 the unauthenticated probe path — kubelet httpGet cannot send credentials — leaving the pod never-Ready at first deploy. The audit gate plus documented override fallback resolves this before deploy instead of during it, without weakening R10's auth posture.
**Source:** user, 2026-12-11 doc-review walkthrough

### U6. Authentik provider, config group, end-to-end proof

**Goal:** The manual Authentik step done; one Apprise config group routes to ntfy; the full chain proven.
**Requirements:** R9 (admin behind Authentik), R11 (Apprise→ntfy e2e), R10 (stateless mode disabled, verified), R15 (over-limit e2e failure path), R6 adjacency (phone-credentialed subscribe).
**Dependencies:** U5, U4.
**Files:** none committed (Authentik provider is cluster state via UI; document in U7).
**Approach:** Manual: create the forward-auth provider + app for `apprise.taegost.com` in the Authentik UI (no blueprints exist in-repo). Then via the Apprise UI (through SSO, then admin login): create config group keyed for the e2e test with `user` access mode and destination `ntfy://<apprise credentials>@ntfy.ntfy.svc.cluster.local:<port>/<test topic>` — plain `ntfy://`, verify the port syntax against the Apprise ntfy plugin at implementation. E2E: POST `/notify/{key}` with the key's Basic credentials → notification appears for the subscribed admin client. Negative: wrong credentials → 401; burst past the Traefik rate limit → 429 observed.
**Test scenarios:**
- E2E POST arrives as an ntfy notification on the test topic within seconds.
- Deliberate 429: rapid-fire POSTs exceed the Traefik limit and get throttled before ntfy's own limits.
- Apprise admin UI unreachable without an Authentik session.
- Config persistence: restart the Apprise pod after the config group exists → group still present in the UI and the e2e POST still delivers — the `/config` PVC is the sole copy of hand-built state (nothing in git rebuilds it; R8).
- Stateless rejection: authenticated POST to `/notify` (no key) with `urls=` in the body → 4xx — proves `APPRISE_STATELESS_MODE=disabled` (R10) actually rejects URLs-in-body publishing.
- Over-limit e2e: POST a body strictly over 4096 bytes, up to the 7800-byte plugin ceiling (4097–7800), to `/notify/{key}` — passes Apprise's 7800-byte plugin limit, fails at ntfy's 4K ceiling → observe and record the ntfy-side HTTP 400 shape (R15's promised end-to-end failure path; U4 covers only the direct-to-ntfy variant).
**Verification:** All green; the e2e steps and secret/placeholder names recorded for U7 — never credential values. Live credentials stay in the Apprise config DB and SealedSecrets; `docs/notifications.md` carries placeholders only.

#### U6.D1. No credential values into documentation

**Decision:** U6 (e2e proof) records steps and secret/placeholder names for U7 (documentation) — never live credential values.
**Why:** The original verification line said "credential values and steps recorded for U7," which would commit live Apprise/ntfy credentials to git via `docs/notifications.md` — a direct violation of the repo's no-plaintext-secrets rule.
**Source:** user, 2026-12-11 doc-review walkthrough

#### U6.D2. Apprise restart-persistence test added

**Decision:** U6 (e2e proof) restarts the Apprise pod after the config group exists and re-verifies the group and delivery.
**Why:** Apprise's config groups are hand-built PVC state with no git source — unlike ntfy, where a restart test verifies declarative self-heal. Per-app filesystem/PVC handling varies widely and this repo has a history of PVC/permission problems; a wrong mountPath passes day-one e2e and silently drops the groups on first reschedule. DB-privilege checks by contrast follow the proven runbook standard and were deliberately not added (fix 9, skipped).
**Source:** user, 2026-12-11 doc-review walkthrough

#### U6.D3. Over-limit e2e bound tightened to strictly-over-4096

**Decision:** U6's over-limit e2e test posts a body strictly over 4096 bytes (4097–7800), not the previous "4096–7800" range.
**Why:** ntfy rejects only messages larger than the limit — a 4096-byte body is accepted and would deliver, making the old inclusive lower bound capable of passing a test that proved nothing about R15's failure path.
**Source:** user, 2026-12-12 approved review agent coherence's proposal, doc-review round 1

#### U6.D4. R10 and R15 added to U6's Requirements line

**Decision:** U6's Requirements line now also lists R10 (stateless mode disabled — proven by the stateless-rejection test) and R15 (over-limit e2e failure path).
**Why:** U6 runs tests for both requirements but its Requirements line named neither, so a coverage check built from Requirements lines read R10 and R15 as verified nowhere.
**Source:** user, 2026-12-12 approved review agent coherence's proposal, doc-review round 1

### U7. Documentation

**Goal:** `docs/notifications.md` exists in house style and carries everything this plan learned; CLAUDE.md reflects the new apps.
**Requirements:** R14 (doc content), R15 (ceiling documented).
**Dependencies:** U4, U6 (their findings feed the doc).
**Files:** `docs/notifications.md` (new), `docs/postgres-backups.md` (schedule-table row + CronJob count 10→11 + window-scope sentences per U7.D5), `docs/postgres-runbooks.md` (extend the direct-connection exception list with ntfy's case per KTD1.D2), `CLAUDE.md` (Repository Structure rows + docs list + Certificates staging-first convention per U7.D4), `README.md` (structure listing, if it enumerates apps), `CONCEPTS.md` (new domain vocabulary).
**Approach:** Content per Documentation / Operational Notes above. `docs/postgres-backups.md` gains the ntfy row in its schedule table (04:30 ET, shared with librechat's MongoDB dump per SWI.D1) and the fleet CronJob count 10→11 — its own new-app procedure step 5 mandates the row. `CONCEPTS.md` gains the new domain terms — notification hub (ntfy), notification router (Apprise), deny-all default access, declarative auth, config group + per-key access mode — following the file's existing entry shape. Follow the postgres-runbooks house shape: architecture overview with why, phased procedures, expected-output comments, single-line kubeseal, gotcha paragraphs (4KB limit, dual-secret sync, deletion-on-removal, DB-blind readiness, rate-limit double stack).
**Test scenarios:** none — documentation unit; accuracy reviewed against U4/U6 results.
**Verification:** Doc review pass: every verification command from U4/U6 appears and is correct.

#### U7.D1. postgres-backups.md added to U7's file list

**Decision:** U7 (documentation) also updates `docs/postgres-backups.md` — new ntfy schedule-table row (04:30 ET, shared slot per SWI.D1) and fleet CronJob count 10→11; per U7.D5, also the window-scope sentences (the 01:00–04:15 ET fleet-window figure and the DST-night stretch in the dead-hour note) extended to include 04:30.
**Why:** The runbook's own new-app procedure (step 5) mandates the schedule-table row; omitting it leaves the fleet doc stale the moment U3's CronJob lands.
**Source:** user, 2026-12-11 doc-review walkthrough

#### U7.D2. Security-model FYI additions folded into doc content

**Decision:** U7's (documentation) security-model content also carries the Apprise `/config` PVC plaintext-credentials note (secret material, intentionally unbacked, any future backup treated as secret) and the `?auth=` URL-leakage rule (never commit/paste/history a URL carrying `?auth=`).
**Why:** Credentials at rest on the PVC and token-bearing URLs in shell history/logs are real leak paths the review surfaced as observations; one sentence each in the runbook closes them. The plan diagram also now shows the backup CronJob as its own workload (not the ntfy pod) and U5's dependency line no longer self-negates on U2.
**Source:** user, 2026-12-11 doc-review walkthrough (review FYI observations)

#### U7.D3. Restore flow rewritten to scratch-first

**Decision:** The restore flow U7 documents is: scale ntfy to 0 → pg_restore into a scratch database via `postgres-rw`, verify → promote to the live ntfy database → scale up; users/tokens self-heal from env.
**Why:** The old phrasing restored directly over the live database, contradicting the scratch-first restore discipline `docs/postgres-backups.md` already mandates — the runbook must not teach the shortcut the fleet doc exists to prevent.
**Source:** user, 2026-12-12 approved review agent documentation's proposal, doc-review round 1

#### U7.D4. CLAUDE.md scope extended to the Certificates staging-first line

**Decision:** U7's CLAUDE.md edit also updates the Certificates section's "always test with the staging issuer first" line to record the KTD8.D1 convention: prod-direct is acceptable when the fleet's existing per-app certs already prove the issuance flow; staging-first remains the rule for genuinely new issuance setups.
**Why:** Otherwise the repo's instruction file contradicts the cluster's decided practice the moment this plan lands, and the first implementer following CLAUDE.md re-introduces the two-sync dance KTD8.D1 removed.
**Source:** user, 2026-12-12 approved review agent documentation's proposal, doc-review round 1

#### U7.D5. U7.D1 extended to the backup-window prose

**Decision:** U7.D1's postgres-backups.md update also rewrites both window-scope sentences — the "01:00–04:15 ET" fleet-window figure in the schedule intro and the DST-night stretch in the dead-hour note — to include 04:30.
**Why:** The new 04:30 table row contradicts both sentences the moment it lands; the doc's own next-free-slot logic would misjudge which slots remain.
**Source:** user, 2026-12-12 approved review agents coherence and documentation's proposal, doc-review round 1

---

## Sources & Research

- Issue #105 (origin): https://github.com/Taegost/homelab-k8s/issues/105 — goal, scope, security model, source compatibility table, open questions.
- ntfy docs: https://docs.ntfy.sh/config/ — PostgreSQL backend (database-url semantics, pool tuning, "must not set cache-file/auth-file"), declarative access control (auth-users/auth-access/auth-tokens, provisioning semantics), rate limits, behind-proxy, clustering ("experimental and not ready for production"; listener "must not be publicly reachable"), health endpoints.
- ntfy source/releases: `cmd/serve.go` config validation (fatal error pairing), `message/tail.go` (1s DB tail), releases v2.27.0 (PG label dropped) → v2.38.4 (2026-12-08, security fixes incl. X-Forwarded-For parsing).
- Apprise API: https://github.com/caronc/apprise-api README + https://appriseit.com/api/ — stateless vs stateful payloads (URLs-in-body vs key-only), auth env vars and per-key access modes, STRICT_MODE, ALLOW_SERVICES, attach guards, TRUSTED_ORIGINS, official k8s example (1 replica, Recreate); issues #212 (blessed k8s shape), #262, #393.
- Apprise ntfy plugin: `body_maxlen = 7800` vs ntfy's 4096 hard cap.
- Traefik: `apps/traefik/values.yaml:60-76` (320s pins, fastCRW rationale, "readTimeout was never the bottleneck"); Traefik v3 respondingTimeouts semantics (writeTimeout covers response writes).
- Repo patterns: `apps/mealie/` (per-app cert, public app), `apps/arr-stack/prowlarr/ingressroute-prowlarr.yaml` (API/SSO route split), `apps/traefik/middlewares/middleware-authentik.yaml`, `apps/fastcrw/` (securityContext/NetworkPolicy conventions), `middleware-n8n-webhook-ratelimit.yaml`, `apps/cert-manager/clusterissuer-taegost-*.yaml`.
- Institutional: `docs/solutions/runtime-errors/metallb-hairpin-networkpolicy-egress.md` (namespaceSelector egress rule), `docs/solutions/runtime-errors/hermes-agent-ingressroute-api-misroute.md` (route ordering, per-path auth comments), `docs/solutions/runtime-errors/certificate-wrong-route53-issuer.md` (issuer↔zone matching), `docs/solutions/best-practices/security-context-audit-pattern.md` (audit gate), `docs/solutions/runtime-errors/rabbitmq-fsgroup-erlang-cookie.md` (fsGroup boundary check).
- Runbooks: `docs/postgres-runbooks.md` (phased workflow), `docs/postgres-backups.md` (new-app backup steps, slot discipline), `docs/sealed-secrets.md` (namespace-before-seal).
