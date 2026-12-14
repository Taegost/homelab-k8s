---
title: "feat: Hermes v1.0.2 webapp cutover, dashboard rehome, sandbox v1.2.0"
type: feat
date: 2026-12-13
status: completed
origin: docs/plans/2026-12-13-001-feat-hermes-v1-0-2-webapp-sandbox-v1-2-0-brief.md
---

# feat: Hermes v1.0.2 webapp cutover, dashboard rehome, sandbox v1.2.0

## Summary

Upgrade the agent Deployment to `taegost/hermes-agent:v3.0.0` (Hermes v1.0.2) and cut the new Webapp — served by the gateway on port 9120 — onto `hermes.taegost.com`'s existing public hostname and Authentik redirect URI. The deprecated dashboard keeps running through a validation window, rehomed to internal-only `hermes-dashboard.taegost.com` behind the existing wildcard cert. The sandbox rolls to the v1.2.0 build (Python 3.14.11 / Node 26.15.0) via its mutable `v1` tag with no Deployment spec change (a comment-only truth-up lands in U5).

#### Summary.D1. Sandbox claim corrected — "no spec change," not "zero manifest change"
**Decision:** The Summary says the sandbox rolls "with no Deployment spec change (a comment-only truth-up lands in U5)."
**Why:** U5 edits `deployment-hermes-sandbox.yaml`; a comment-only diff is still a manifest change, so "zero manifest change" contradicted the unit an implementer would scope the PR from.
**Source:** review agent Coherence, 2026-12-13 doc-review round 1

---

## Problem Frame

The agent runs wrapper image `:v2` (build v2.1.0 = Hermes v0.23.4). Upstream v1.0.2 deprecates the dashboard's serve path and ships the Webapp (Desktop-in-a-browser) on gateway port 9120, driven by `/opt/data/config.yaml` rather than env vars. The wrapper repo published `v3.0.0` (digest `sha256:d6dc370c…`, verified on Docker Hub 2026-12-13); the sandbox's mutable `v1` tag has already moved to the v1.2.0 build (digest `sha256:c096129f…`, identical to the `v1.2.0` tag).

The implementation brief (see origin) verified against the v1.0.2 source: the existing `HERMES_DASHBOARD_OIDC_*` env block registers the Webapp's `self_hosted` sign-in provider automatically (no `hermes webapp password`), `webapp.public_url` and `dashboard.trusted_proxies` are required behind Traefik, and 9120 is absent from this repo's Service, NetworkPolicy, and containerPorts. Open decisions A–D were resolved by Mike in PR #116 and this planning session (see KTD D-entries); this plan implements the cutover.

---

## Requirements

**Cutover and routing**

- R1. The agent Deployment runs `taegost/hermes-agent:v3.0.0` (Hermes v1.0.2) with a pull policy appropriate to an immutable version tag.
- R2. The Webapp serves `https://hermes.taegost.com`: gateway listener on 9120, host catch-all routed to 9120, sign-in via the `self_hosted` OIDC provider registered by the existing `HERMES_DASHBOARD_OIDC_*` env block. No password provider is configured.
- R3. The deprecated dashboard remains reachable through the validation window at internal-only `https://hermes-dashboard.taegost.com` — wildcard cert `wildcard-taegost-com-tls`, no aws-ddns entry, no new Certificate resource.
- R4. Routing on both hosts matches the documented port-ownership table: `/api/v1`, `/api/jobs`, and `/v1` → 8642 (API server, Bearer token); `/api` → 9120 (Webapp backend — the SPA's same-origin calls); `/webhooks` → 8644 (public, HMAC); catch-all on `hermes.taegost.com` → 9120 (Webapp); catch-all on `hermes-dashboard.taegost.com` → 9119 (dashboard SPA and its `/api`). Port 9119 serves no route on the public host (U4.D1).
- R5. Port 9120 is wired through containerPorts, the Service, and the Traefik-ingress NetworkPolicy rule.

**Runtime enablement**

- R6. After the roll, `/opt/data/config.yaml` carries `webapp.enabled: true`, `webapp.host: 0.0.0.0`, `webapp.port: 9120`, `webapp.public_url: https://hermes.taegost.com`, and `dashboard.trusted_proxies: ["10.42.0.0/16"]`; a gateway restart leaves `hermes webapp --status` reporting `serving` with the self-hosted provider listed.
- R7. The Authentik Hermes provider gains a second redirect URI — `https://hermes-dashboard.taegost.com/auth/callback` — before the cutover merge, so the dashboard fallback logs in the moment the roll completes. The existing URI (`https://hermes.taegost.com/auth/callback`) is kept and serves the Webapp unchanged.

**Sandbox**

- R8. The sandbox runs the v1.2.0 build via the mutable `v1` tag — no Deployment spec change; an explicit rollout restart picks up the moved tag. The subPath-mounted sshd ConfigMap remains the runtime source of truth and SSH from the agent on port 22 keeps working.

**Safety net and docs**

- R9. A pre-swap snapshot exists on the agent PVC before merge (`config.yaml` and `.env` copies, plugin list, version record), bounding the rollback data-loss horizon. Rollback paths are documented: agent tag swap + config and `.env` restore, sandbox pin to `v1.1.1`, Webapp disable via config. Every agent-level rollback path also reverts both public-host routes that target 9120 — the catch-all and `/api` — back to 9119; a rolled-back `v2` image and a config-disabled Webapp both leave nothing listening on 9120 (R9.D1, R9.D2).
- R10. `apps/hermes-agent/README.md` reflects post-cutover reality: ports table (9120), routing matrix (both hosts, `/v1`), env/config table, v2→v3 upgrade notes, and corrected SSH port guidance (Service exposes 22, not 2222).

#### R9.D1. Agent rollback paths also revert the public-host 9120-targeting routes (9120 → 9119)
**Decision:** Rolling the agent image back to `v2` or disabling the Webapp via config is always paired with reverting both public-host routes that target 9120 — the catch-all and `/api` (U4.D1) — back to 9119.
**Why:** Both rollback levers leave any 9120-targeting route pointing at a port nothing serves — `v2` has no Webapp listener, and a config-disabled Webapp refuses its own listener — so an unreverted route 502s: the catch-all breaks the main surface, and `/api` breaks the rolled-back dashboard SPA's same-origin calls. The dashboard fallback on `hermes-dashboard.taegost.com` stays usable throughout; its route and redirect URI are independent of this revert.
**Source:** user, 2026-12-13 approved review agent Adversarial's proposal

#### R9.D2. Rollback revert extended to the /api route — round-2 completion
**Decision:** R9.D1's revert covers both 9120-targeting public-host routes, not the catch-all alone; KTD4's rollback sentence and U6.D3's README rollback paragraph carry the same both-routes instruction.
**Why:** Round 1 wrote the revert before U4.D1 retargeted `/api` to 9120; reverting only the catch-all would leave the rolled-back dashboard SPA 502ing on its same-origin calls — feasibility and adversarial independently flagged the gap.
**Source:** user, 2026-12-13 doc-review round 2 approved review agent Feasibility's proposal (corroborated by Adversarial)

---

## Key Technical Decisions

### KTD1. Webapp inherits the public hostname; the dashboard rehomes to an internal-only host

`hermes.taegost.com` (public, per-app cert, aws-ddns entry, existing Authentik redirect URI) becomes the Webapp host. The deprecated dashboard moves to `hermes-dashboard.taegost.com`, served by a new IngressRoute in the `traefik` namespace using the existing wildcard cert `wildcard-taegost-com-tls` (secrets cannot cross namespaces, so the route must live where the secret lives — the bazarr pattern). The new host is internal-only: no aws-ddns entry applies (aws-ddns maintains public Route53 records for public-facing hostnames only — KTD1.D4), no Certificate; pfSense wildcard DNS resolves it internally (any `*.taegost.com` name → 192.168.5.202).

#### KTD1.D1. Hostname split — webapp takes hermes.taegost.com, dashboard moves to hermes-dashboard.taegost.com
**Decision:** Webapp on `hermes.taegost.com`; dashboard rehomed to `hermes-dashboard.taegost.com`.
**Why:** Inverts the brief's recommended option A(1) (new subdomain for the webapp). Mike chose the webapp as the primary surface on the existing hostname; the deprecated dashboard gets the new name instead.
**Source:** user, 2026-12-13 PR #116 comment ("A. `hermes.taegost.com`. Move the dashboard to `hermes-dashboard.taegost.com`")

#### KTD1.D2. Keep the dashboard running through the validation window
**Decision:** `HERMES_DASHBOARD=1` stays set; the dashboard keeps serving beside the Webapp as the fallback until a post-validation follow-up PR retires it.
**Why:** Brief option B; the feasibility gate wants a live fallback if the Webapp misbehaves.
**Source:** user, 2026-12-13 PR #116 comment ("B. Yes, let's keep the dashboard for now")

#### KTD1.D3. ~~hermes-dashboard.taegost.com is internal-only — no aws-ddns entry, wildcard cert~~
**Status:** superseded by KTD1.D4 (aws-ddns covers public-facing hostnames only — not a deviation)
**Decision:** No aws-ddns `DOMAIN` addition and no Certificate resource for `hermes-dashboard.taegost.com`; the route uses the existing `*.taegost.com` wildcard cert in the `traefik` namespace.
**Why:** The host is internal-only; pfSense wildcard DNS already resolves it internally, so a public Route53 record is unnecessary. This is a deliberate exception to the repo's "every websecure hostname gets an aws-ddns entry" rule — future readers must not "fix" it.
**Source:** user, 2026-12-13 session message ("We don't need any extra entries for aws-ddns. The `hermes-dashboard` is internal only, it can be covered by the standard wildcard cert for the domain")

#### KTD1.D4. hermes-dashboard.taegost.com is internal-only — no aws-ddns entry applies, not a deviation
**Decision:** Unchanged outcome — no aws-ddns `DOMAIN` entry and no Certificate for `hermes-dashboard.taegost.com`; the route uses the existing wildcard cert.
**Why:** aws-ddns exists to update public DNS records for public-facing hostnames; an internal-only host never gets one, so this is the rule working as intended, not an exception. Future readers must not add a Route53 record "for completeness."
**Source:** user, 2026-12-13 session message ("This is NOT a deviation. `aws-ddns` is ONLY for public-facing domains. It's what updates the public DNS records. `hermes-dashboard.taegost.com` is not a public-facing domain.")

### KTD2. Sign-in comes from the existing OIDC env block — no password provider, and the new Authentik URI belongs to the dashboard

The existing `HERMES_DASHBOARD_OIDC_ISSUER` + `_CLIENT_ID` env pair registers the `self_hosted` provider on v1.0.2 (verified in the brief against `plugins/dashboard_auth/self_hosted/__init__.py` L302-310; env wins over config). The Webapp callback is `webapp.public_url + /auth/callback` = `https://hermes.taegost.com/auth/callback` — byte-identical to the existing Authentik redirect URI, so the Webapp needs no Authentik change. The dashboard's callback follows `HERMES_DASHBOARD_PUBLIC_URL`, which moves to the new host; therefore the one Authentik edit in this cutover is adding `https://hermes-dashboard.taegost.com/auth/callback` — done before merge so the fallback is usable immediately. Running `hermes webapp password` would add a second, weaker provider and is explicitly out of scope.

### KTD3. `dashboard.trusted_proxies` = the cluster pod CIDR, not Traefik pod IPs

Traefik currently runs at `10.42.2.8` and `10.42.1.59` — ephemeral. Exact IPs would silently drop `Secure` cookies on any Traefik reschedule. `["10.42.0.0/16"]` covers all pod IPs on every node (podCIDRs `10.42.0.0/24` … `10.42.3.0/24`) and survives rescheduling. The breadth is safe because the NetworkPolicy already gates ingress on 9119/8642/8644/9120 to pods in the `traefik` namespace only — `trusted_proxies` is a second layer behind that gate. Hermes rejects `*` and `0.0.0.0/0`; the bounded cluster CIDR is the largest acceptable value.

#### KTD3.D1. Pod CIDR over exact Traefik IPs
**Decision:** `dashboard.trusted_proxies` = `["10.42.0.0/16"]` (whole cluster pod CIDR).
**Why:** Exact pod IPs break on Traefik reschedule; the NetworkPolicy already namespace-gates ingress, so the broad CIDR only trusts sources that could not reach the ports anyway.
**Source:** user, 2026-12-13 session ("Q1. Use the pod CIDR.")

### KTD4. Agent image pinned to immutable v3.0.0 with IfNotPresent pull policy

The agent moves off the mutable-`v2`-plus-Always convention to an explicit version pin: `taegost/hermes-agent:v3.0.0` with `imagePullPolicy: IfNotPresent`. The wrapper publishes immutable full-semver tags alongside moving tags (`v3`, `v3.0`); `Always` on an immutable tag re-pulls the same digest pointlessly. This changes the upgrade model: future agent upgrades are manifest bumps (visible in git), not silent weekly auto-rolls. Rollback = swap the tag back to `v2` (verified unmoved, still the v2.1.0 build) and revert both public-host 9120-targeting routes — catch-all and `/api` — to 9119; a `v2` image serves no Webapp listener, so leaving either route on 9120 502s the main surface or the dashboard SPA's same-origin calls (R9.D1, R9.D2).

### KTD5. Sandbox stays on the mutable v1 tag — tag-only roll via explicit restart

The sandbox Deployment keeps `taegost/hermes-sandbox:v1` with `imagePullPolicy: Always`. The `v1` tag already points at the v1.2.0 build (digest-verified), so no spec change is needed — but ArgoCD sees no diff and will not restart the pod, so the roll requires an explicit `kubectl rollout restart`. The v1.2.0 image ships no `sshd_config`; the subPath-mounted ConfigMap (Port 2222, `PermitRootLogin no`, `AllowUsers hermes`) stays the runtime source of truth, and probes/Service/agent ssh config stay unchanged. Exact-build rollback requires pinning `v1.1.1` — reverting to `v1` is now a no-op.

#### KTD5.D1. Keep the sandbox on mutable v1
**Decision:** Sandbox stays pinned to `v1` (mutable), not `v1.2.0`.
**Why:** Mike chose the mutable tag; combined with `Always`, weekly CI rebuilds keep the sandbox toolchain (Python/Node for agent-executed code) current without manifest bumps — while the agent (KTD4) stays pinned for stability.
**Source:** user, 2026-12-13 PR #116 comment ("D. Keep it pinned to v1")

### KTD6. Add the missing `/v1` route to the API server

Today no rule matches `/v1/*` on `hermes.taegost.com`; it falls into the catch-all and 404s — a latent gap from the original IngressRoute (the API server owns `/v1/*` per `docs/solutions/runtime-errors/hermes-agent-ingressroute-api-misroute.md`, but only `/api/v1` and `/api/jobs` were ever routed). The cutover changes the catch-all target, making this the natural moment to complete the documented routing. Verified at the pinned v1.0.2 tag (`gateway/platforms/api_server.py`): the API server still serves `/v1/chat/completions`, `/v1/responses`, `/v1/models`, `/v1/capabilities`, `/v1/runs` — unchanged. The dashboard, Desktop, and Webapp all use `/api/*`-shaped paths — on the public host those answer at the Webapp's own 9120 backend (the `/api` route, U4.D1), on the dashboard host at 9119 — so routing `/v1` to 8642 shadows nothing; if the Webapp SPA unexpectedly used relative `/v1` paths, the smoke test catches it and the rule is a one-line revert.

#### KTD6.D1. Add /v1 after confirming the endpoint is unchanged upstream
**Decision:** Add `PathPrefix(`/v1`)` → 8642 in this PR.
**Why:** Mike conditioned approval on confirming v1.0.2 didn't modify the endpoint; source at the pinned tag confirms the `/v1/*` surface is unchanged.
**Source:** user, 2026-12-13 session ("If it doesn't, then go ahead with your suggestion")

---

## Scope Boundaries

**In scope:** the two image rollouts, 9120 plumbing, the IngressRoute split across both hosts plus the new `/v1` route (KTD6), runtime Webapp enablement, the single Authentik redirect-URI addition, pre-swap snapshot, smoke validation, the sandbox Deployment comment truth-up (U5), the README truth-up, and the two `docs/solutions/` file updates (U6 — the OIDC configuration doc and the IngressRoute misroute postmortem).

#### Scope.D1. In-scope list completed to match what the units touch
**Decision:** The In-scope list names the `/v1` route addition, U5's sandbox Deployment comment edit, and U6's two `docs/solutions/` files alongside the previously listed items.
**Why:** Every unit's file list already covers these, but an implementer scoping the PR from Scope Boundaries alone would have missed them — the list is the section that claims to enumerate the diff.
**Source:** user, 2026-12-13 doc-review round 2 approved review agent Scope-guardian's proposal

**Non-goals:**

- No new Certificate resource and no aws-ddns change (KTD1.D4 — aws-ddns covers public-facing hostnames only; the dashboard host rides the wildcard).
- No Authentik provider/client reconfiguration — only a redirect-URI addition (KTD2).
- No removal of `HERMES_DASHBOARD=1` or the 9119 plumbing (KTD1.D2).
- No `hermes webapp password` — no second sign-in provider (KTD2).
- No change to the sandbox's probes, Service, or sshd ConfigMap (KTD5).

### Deferred to Follow-Up Work

- **Dashboard retirement** — remove `HERMES_DASHBOARD=1`, the 9119 port/Service/NetworkPolicy rows, and the dashboard IngressRoute after a full validation window with no returns to 9119. Separate PR. That PR also removes the then-stale second Authentik redirect URI and the `HERMES_DASHBOARD_PUBLIC_URL` env (Deferred.D1).
- **Hermes Mobile keep/disable disposition** — decided during the post-swap plugin audit (auto-enabled default plugin).
- **Wrapper PR-body corrections** — five report-contract fixes to Taegost/hermes-agent#4 (comment or wrapper-repo doc change).
- **Upstream v1.0.3+** — paging fix and the 372-PR rollup, deferred by the wrapper for field exposure; next bump.

#### Deferred.D1. Dashboard-retirement follow-up also removes the second Authentik redirect URI and the dashboard env
**Decision:** The retirement PR removes `https://hermes-dashboard.taegost.com/auth/callback` from the Authentik provider and the `HERMES_DASHBOARD_PUBLIC_URL` env alongside the 9119 plumbing.
**Why:** Both exist solely to serve the relocated dashboard; leaving them behind creates stale auth state after retirement. Recorded here so the follow-up plan doesn't miss them — no work in this PR.
**Source:** user, 2026-12-13 session message ("This just needs to be a note somewhere in the documentation, we don't need to concern ourselves with that PR now")

---

## Risks & Dependencies

- **First-boot config migration mutates `config.yaml`** (timestamped backups written next to it by Hermes). Mitigation: U1 snapshots the file before merge; rollback restores the copy. Data-loss horizon = snapshot timestamp.
- **Sandbox Python 3.13 → 3.14 major bump** — agent-executed scripts or venvs on the sandbox PVC may break. Mitigation: sandbox rollback is independent (pin `v1.1.1`); smoke tests exercise SSH + a command round-trip.
- **Webapp fails closed if the OIDC env is broken** — a non-loopback `webapp.host` without a registered provider refuses the listener (by design; gateway and native clients keep running). Mitigation: dashboard fallback stays live; diagnose `HERMES_DASHBOARD_OIDC_*` first; never reach for `hermes webapp password` (a deliberate downgrade, KTD2).
- **Broad `trusted_proxies` CIDR** — accepted breadth; the NetworkPolicy namespace-gates ingress before Hermes ever sees the header (KTD3).
- **Hermes Desktop remote-gateway URL** — Desktop's remote-machine connection targets the gateway's Webapp listener (9120) per upstream's remote-backend contract, so a Desktop configured against `https://hermes.taegost.com` keeps working post-cutover — the host now serves the Webapp backend it expects, and the Webapp is Desktop-in-a-browser besides. README notes this (U6.D7).
- **Mutable `v1` + weekly CI = future silent sandbox rolls.** Accepted by KTD5.D1; the Deployment comment and README document it so the behavior is expected.
- **Dependencies:** both images published (digests verified 2026-12-13); ArgoCD automated sync + selfHeal on `apps/hermes-agent`; Authentik reachable for OIDC discovery.

---

## Acceptance Examples

- AE1. **Covers R2, R6.** Given the gateway restarted with the Webapp config and the OIDC env block intact, when a browser opens `https://hermes.taegost.com`, then the Webapp loads and Authentik login lands back on the same host (callback matches the existing redirect URI) with `Secure` cookies set (trusted proxy accepted).
- AE2. **Covers R2.** Given the `HERMES_DASHBOARD_OIDC_*` env is missing or broken, when the gateway starts with `webapp.host: 0.0.0.0`, then the Webapp listener fails closed (log: `Webapp unavailable: …`), the gateway keeps serving native clients, and the dashboard at `hermes-dashboard.taegost.com` still logs in.
- AE3. **Covers R3, R7.** Given the second redirect URI was added to the Authentik provider before merge, when the dashboard at `hermes-dashboard.taegost.com` initiates login, then Authentik accepts the callback (no `Invalid redirect_uri`) — without the URI the fallback is unusable, so the step gates the merge.
- AE4. **Covers R4.** Given a client holds `API_SERVER_KEY`, when it calls `https://hermes.taegost.com/v1/models` (or `/v1/chat/completions`), then the API server on 8642 answers — previously the path 404'd into the catch-all.
- AE5. **Covers R8.** Given the sandbox restarted onto the moved `v1` tag, when the agent runs `ssh hermes-sandbox echo ok` (port 22, Service → 2222, mounted ConfigMap), then the command succeeds — the v1.2.0 image's absent `sshd_config` is irrelevant because the mount overrides it.

---

## High-Level Technical Design

Traefik fronts four HTTP servers inside one agent pod across two hostnames:

| Host | Path rule | Target port | Middleware | Auth |
|---|---|---|---|---|
| `hermes.taegost.com` | `/api/v1`, `/api/jobs`, `/v1` | 8642 API server | `default-whitelist` | Bearer `API_SERVER_KEY` |
| `hermes.taegost.com` | `/api` | 9120 Webapp backend (SPA same-origin calls) | `default-whitelist` | Webapp session |
| `hermes.taegost.com` | `/webhooks` | 8644 webhook adapter | `default-headers` | HMAC (public) |
| `hermes.taegost.com` | catch-all | **9120 Webapp** | `default-whitelist` | Webapp sign-in gate |
| `hermes-dashboard.taegost.com` | catch-all (single route) | 9119 dashboard SPA + `/api` | `default-whitelist` | OIDC cookies |

Design constraints that shape the routes:

- Specific paths precede the catch-all (Traefik evaluates in order; the `/api` route must not shadow `/api/v1`, `/api/jobs`).
- The dashboard SPA serves its own `/api/*` calls same-origin, so the dashboard host needs only one catch-all route. On the public host, `/api` targets the Webapp's own backend on 9120 (the SPA's same-origin calls), with `/api/v1` and `/api/jobs` carved out ahead of it for the API server (U4.D1); the specific routes there exist solely because API server and webhooks share the host.
- TLS: public host keeps `hermes-taegost-com-tls` (route stays in the `hermes-agent` namespace); dashboard host uses `wildcard-taegost-com-tls` (route lives in the `traefik` namespace — secrets cannot cross namespaces; cross-namespace service references are already enabled).
- Access posture is unchanged by this cutover: only `/webhooks` is publicly reachable (`default-headers`, HMAC); every other route on both hosts — the Webapp included — sits behind `default-whitelist` (internal subnets only). A "public host" here means public DNS and a public cert, not public access.

---

## Implementation Units

### U1. Pre-merge operations — snapshot, Authentik URI, image confirmation

**Goal:** Bound the rollback horizon and make the dashboard fallback usable the instant the roll lands.

**Requirements:** R7, R9.

**Files:** no repo files — cluster and Authentik state only.

**Approach:**
1. Snapshot on the agent PVC (before any roll; Longhorn snapshot of `hermes-agent-data` is a stronger optional extra):
   ```bash
   kubectl exec -n hermes-agent deployment/hermes-agent -- sh -c 'mkdir -p /opt/data/scratch'
   kubectl exec -n hermes-agent deployment/hermes-agent -- cp /opt/data/config.yaml /opt/data/config.yaml.pre-v1.0.2
   kubectl exec -n hermes-agent deployment/hermes-agent -- cp /opt/data/.env /opt/data/.env.pre-v1.0.2
   kubectl exec -n hermes-agent deployment/hermes-agent -- sh -c 'hermes plugins list > /opt/data/scratch/plugins-pre-v1.0.2.txt'
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes --version   # expect v0.23.4
   ```
2. Authentik (Mike, ~2 min): on the existing Hermes provider add redirect URI `https://hermes-dashboard.taegost.com/auth/callback` alongside the existing one. Client type (Public + PKCE), scopes, and refresh-token settings are untouched. This gates the merge — without it the relocated dashboard cannot log in (AE3).
3. Confirm the images pull: `docker manifest inspect taegost/hermes-agent:v3.0.0` and `taegost/hermes-sandbox:v1.2.0` (both digest-verified 2026-12-13; re-check at execution time). Also `docker manifest inspect taegost/hermes-sandbox:v1` — the tag the Deployment actually pulls — and require its digest to still equal the v1.2.0 digest (`sha256:c096129f…`); if weekly CI moved it, update U5's comment, the U7 log line, and U7.D1's expected Python/Node versions to the actual build, or pin `v1.2.0` in the Deployment instead (U1.D2, U1.D3).

**Test scenarios:**
- Snapshot files exist on the PVC; `config.yaml.pre-v1.0.2` and `.env.pre-v1.0.2` are non-empty and readable.
- `hermes --version` output recorded (v0.23.4) for the upgrade log.
- Authentik provider lists both redirect URIs before the merge commit lands.

**Verification:** snapshot files present; all three `docker manifest inspect` calls succeed (the `v1` digest still matches v1.2.0); Authentik shows two URIs.

#### U1.D1. Plugin-list snapshot redirect runs inside the pod
**Decision:** The plugins-list snapshot command is wrapped in `sh -c '…'` so the redirect executes in the container, not on the operator's workstation.
**Why:** A bare `>` after `kubectl exec … --` is parsed by the local shell; the snapshot would write to a workstation path (or fail outright — `/opt/data/scratch` exists only in the pod), leaving the U7 plugin audit without its baseline.
**Source:** review agent Feasibility, 2026-12-13 doc-review round 1 (corroborated by Adversarial)

#### U1.D2. Re-check the sandbox v1 digest at execution time
**Decision:** U1 step 3 also inspects `taegost/hermes-sandbox:v1` and gates the merge on its digest still matching the v1.2.0 digest.
**Why:** The Deployment pulls `v1`, not `v1.2.0`, and weekly CI keeps moving the mutable tag, so the 2026-12-13 identity check decays; a moved tag would roll the sandbox onto an unvalidated build while U5's comment and the U7 log line still claim v1.2.0.
**Source:** user, 2026-12-13 approved review agent Adversarial's proposal

#### U1.D3. Moved-tag contingency also updates the U7.D1 version expectations
**Decision:** If the `v1` digest check finds the tag moved past v1.2.0, U7.D1's expected Python and Node versions update to the actual build alongside U5's comment and the U7 log line.
**Why:** U7.D1 hard-codes Python 3.14.11 / Node 26.15.0 / `(3, 14)`; a moved tag would make smoke expect versions the pulled image does not carry — a false failure with no instruction to fix it.
**Source:** user, 2026-12-13 doc-review round 2 approved review agent Test-documentation's proposal

#### U1.D4. Snapshot also copies /opt/data/.env
**Decision:** U1 step 1 adds `cp /opt/data/.env /opt/data/.env.pre-v1.0.2`, and R9's restore path restores `.env` alongside `config.yaml`.
**Why:** The gateway reads `.env` as live sign-in config and the v1.0.2 first-boot migration rewrites it; restoring only `config.yaml` would leave half the config surface forward-mutated after a rollback, defeating the snapshot's horizon-bounding purpose.
**Source:** user, 2026-12-13 doc-review round 2 approved review agent Adversarial's proposal

### U2. Agent Deployment — v3.0.0 pin, 9120 port, dashboard env rehome

**Goal:** The agent pod spec carries the new image, exposes the Webapp port, and points the dashboard's public URL at its new host.

**Requirements:** R1, R2, R3, R5.

**Dependencies:** U1 (pre-merge snapshot and Authentik URI) — this unit's merge is the cutover trigger.

**Files:** `apps/hermes-agent/deployment-hermes-agent.yaml`.

**Approach:**
- `image: taegost/hermes-agent:v3.0.0`; change `imagePullPolicy: Always` → `IfNotPresent` and rewrite the comment (immutable version tag; upgrades are manifest bumps; rollback = tag `v2`, verified still the v2.1.0 build) — KTD4.
- Add `containerPort: 9120` named `webapp` beside the existing ports.
- `HERMES_DASHBOARD_PUBLIC_URL` → `https://hermes-dashboard.taegost.com` (the dashboard's OIDC callback follows this env; KTD2). Comment the env block to say it now serves the relocated dashboard and that the same `HERMES_DASHBOARD_OIDC_*` trio registers the Webapp's `self_hosted` provider (v1.0.2 reads them for both surfaces).
- Keep `HERMES_DASHBOARD=1`, `HERMES_DASHBOARD_HOST/PORT`, and the entire OIDC env block unchanged (KTD1.D2, KTD2).
- Probes stay on 8642 `/health` (present and first in the v1.0.2 route table; independent of dashboard/Webapp auth state).

**Patterns to follow:** existing env-block comment style in the same file (PKCE note, offline_access note).

**Test scenarios:**
- Stage the file → `/homelab-validate` fires and passes (YAML validity, :latest guard n/a — tag pinned, sync waves unchanged).
- After apply: `kubectl get deployment hermes-agent -n hermes-agent -o jsonpath='{.spec.template.spec.containers[0].image}'` → `taegost/hermes-agent:v3.0.0`.
- After roll: `kubectl exec … hermes --version` → v1.0.2; `config.yaml` gained Hermes-written timestamped migration backups.

**Verification:** Deployment spec matches the above; pre-commit suite green.

### U3. Service and NetworkPolicy — expose 9120 to Traefik

**Goal:** The Webapp port is reachable through the Service and permitted through the ingress firewall.

**Requirements:** R5.

**Dependencies:** U2 (the containerPort the Service targets).

**Files:** `apps/hermes-agent/service-hermes-agent.yaml`, `apps/hermes-agent/networkpolicy-hermes-agent.yaml`.

**Approach:**
- Service: add `name: webapp`, `port: 9120`, `targetPort: 9120`.
- NetworkPolicy: add `protocol: TCP, port: 9120` to the existing Traefik ingress rule (namespaceSelector + podSelector untouched — already compliant).

**Test scenarios:**
- `/homelab-validate` passes; `networkpolicy-check.sh` still sees the namespaceSelector.
- Post-roll: `kubectl run` a curl pod in a non-traefik namespace → connection to 9120 refused/filtered; from a traefik pod → TCP connect succeeds.

**Verification:** `kubectl get svc hermes-agent -n hermes-agent` shows four ports; netpol lists 9119/8642/8644/9120.

### U4. IngressRoute split — Webapp catch-all on the public host, dashboard route on the wildcard host

**Goal:** Both hosts route per the port-ownership matrix; the routing gap on `/v1` closes.

**Requirements:** R2, R3, R4.

**Dependencies:** U2, U3 (ports exist and are reachable).

**Files:** `apps/hermes-agent/ingressroute-hermes-agent.yaml` (rework), `apps/hermes-agent/ingressroute-hermes-dashboard.yaml` (new).

**Approach:**
- Rework `ingressroute-hermes-agent.yaml` (stays in `hermes-agent` namespace, TLS `hermes-taegost-com-tls`): keep `/api/v1` and `/api/jobs` → 8642; add `PathPrefix(`/v1`)` → 8642 (KTD6); retarget `/api` from 9119 to **9120** — the Webapp SPA's same-origin API surface — and keep `/webhooks` → 8644; retarget the host catch-all from 9119 to **9120** (Webapp). Port 9119 leaves the public host entirely; the dashboard serves its own `/api` same-origin on its own host (U4.D1). Update the header comment to describe the Webapp surface and the sign-in gate.
- New `ingressroute-hermes-dashboard.yaml` in the **`traefik` namespace** (bazarr pattern: wildcard secret lives there; cross-namespace service reference to `hermes-agent:9119` is already enabled): single catch-all `Host(`hermes-dashboard.taegost.com`)` → 9119 with `default-whitelist`; TLS `wildcard-taegost-com-tls`. Header comment states the KTD1.D4 rationale: internal-only host — aws-ddns maintains public records for public-facing hostnames only, so no DOMAIN entry and no Certificate; do not add either.
- Route order: specific paths first, catch-alls last, per the existing file's convention and the misroute postmortem.

**Patterns to follow:** `apps/arr-stack/bazarr/ingressroute-bazarr.yaml` (traefik-namespace route referencing an app-namespace service); the existing hermes-agent IngressRoute's ordered-routes comment style.

**Test scenarios:**
- `/homelab-validate` passes; `ingressroute-check.sh` accepts the app-namespace routes referencing `traefik`-namespace middlewares (mealie/ntfy pattern) and requires `default-whitelist` on the traefik-namespace route (present).
- Post-roll, from an internal subnet client: `https://hermes.taegost.com` loads the Webapp (not the dashboard SPA); `https://hermes-dashboard.taegost.com` loads the dashboard login; `/v1/models` with Bearer key returns 200 from the API server (AE4); `/api/v1/*` and `/webhooks/*` behave exactly as before the cutover.
- External (non-whitelisted) client: public host `/webhooks` still answers; every other route 403s at the whitelist.

**Verification:** both IngressRoutes accepted by Traefik (`kubectl get ingressroute -A | grep hermes`); the four-surface smoke in U7 confirms behavior.

#### U4.D1. Public-host /api targets the Webapp backend (9120) — 9119 leaves the public host
**Decision:** On `hermes.taegost.com`, `/api` routes to 9120 (with `/api/v1` and `/api/jobs` still carved out to 8642 ahead of it); no route targets 9119 on the public host.
**Why:** The Webapp SPA issues same-origin `/api/*` calls (`/api/status`, `/api/auth/me`, `/api/ws` — upstream webapp-auth docs) that its own 9120 listener answers; routing them to the 9119 dashboard backend (a different server with a different session store) breaks the UI one click past login while page-load smoke still passes. Access posture is unchanged — the `/api` route keeps `default-whitelist`, internal-only like every route except `/webhooks`. Confirm the `/api` namespace against v1.0.2's `webapp_listener.py` at execution time (upstream docs are the current-version source, not the pinned tag).
**Source:** user, 2026-12-13 approved review agent Adversarial's proposal ("As to changing the port, yes I agree that needs to be done"; internal-only posture confirmed)

### U5. Sandbox Deployment — comment truth-up only

**Goal:** The manifest's comments match the moved `v1` tag reality; spec unchanged.

**Requirements:** R8.

**Files:** `apps/hermes-agent/deployment-hermes-sandbox.yaml`.

**Approach:** keep `image: taegost/hermes-sandbox:v1` and `imagePullPolicy: Always` (KTD5.D1). Rewrite the image comment: the `v1` tag moved to the v1.2.0 build (Python 3.14.11 / Node 26.15.0 / Debian 13) on 2026-12-13; weekly CI rebuilds keep moving it; exact-build rollback = pin `v1.1.1` (reverting to `v1` is a no-op now). Note the v1.2.0 image ships no `sshd_config` — the subPath-mounted ConfigMap (Port 2222) is the runtime source of truth, so probes/Service/ssh config stay untouched.

**Test scenarios:**
- `/homelab-validate` passes (comment-only diff; no check fires on unchanged spec).
- `git diff` shows zero spec changes — comments only.

**Verification:** diff is comment-only; Deployment applies as a no-op.

### U6. README — post-cutover documentation

**Goal:** Future-2am-Mike reads the current truth, not the v2-era truth.

**Requirements:** R9, R10.

**Dependencies:** U2, U3, U4, U5 (documents their outcomes).

**Files:** `apps/hermes-agent/README.md`, `docs/solutions/integration-issues/hermes-agent-oidc-configuration.md`, `docs/solutions/runtime-errors/hermes-agent-ingressroute-api-misroute.md`.

**Approach:**
- Ports table: add 9120 (Webapp) row.
- Authentik records: README Phase 3 and `docs/solutions/integration-issues/hermes-agent-oidc-configuration.md` both list the two redirect URIs — `https://hermes.taegost.com/auth/callback` (Webapp) and `https://hermes-dashboard.taegost.com/auth/callback` (dashboard) (U6.D1).
- Routing section: update the matrix to both hosts and the `/v1` row per the HTD table; note route order still matters.
- Update `docs/solutions/runtime-errors/hermes-agent-ingressroute-api-misroute.md` to the post-cutover routing: catch-all → 9120 on the public host, the `/api` → 9120 and `/v1` → 8642 rules, the dashboard host catch-all, and 9120 in the port-ownership table (U6.D2).
- Env/config table: `HERMES_DASHBOARD_PUBLIC_URL` new value; add a `webapp.*` config-keys row (`enabled`, `host`, `port`, `public_url` — set via `hermes config set`, read only at gateway start) and `dashboard.trusted_proxies` with the chosen CIDR and why (KTD3).
- Upgrade notes (v2 → v3): image pin semantics change (manifest bump, not weekly auto-roll); first-boot config migration writes timestamped backups; `dashboard.sessions` defaults to `gateway` (`legacy` is the soft rollback lever); default catalog plugins auto-enable — snapshot + audit (Hermes Mobile idle until paired); `HERMES_SKIP_CONFIG_MIGRATION=1` defers migration if ever needed.
- Rewrite the "Image pull policy" and "Rollback" prose paragraphs for the split tag model — agent: pinned `v3.0.0` + `IfNotPresent` (upgrades are manifest bumps; rollback = tag swap to `v2` + revert of both 9120-targeting public-host routes per R9.D1/R9.D2); sandbox: mutable `v1` + `Always` (weekly CI auto-rolls; exact rollback = pin `v1.1.1`) (U6.D3).
- Fix the "SSH to sandbox fails" section: the Service exposes **22** (→ 2222 internal); drop the `-p 2222` guidance and the `ssh -p 2222 user@hermes.taegost.com` example; correct the stale-host-key command accordingly.
- Add a note for Hermes Desktop users: the remote-machine URL stays `hermes.taegost.com` — post-cutover it serves the Webapp backend (9120) that Desktop's remote connection targets; `hermes-dashboard.taegost.com` serves only the deprecated dashboard surface (U6.D7).
- Phase 4 verify step: the README's "Test the application" step still ends with "you should see the Hermes dashboard" on the public host — update it to expect the Webapp at `hermes.taegost.com` after Authentik login, and name `hermes-dashboard.taegost.com` as where the dashboard now lives (U6.D4).
- Troubleshooting rewrite: the OIDC redirect-URI check, the "All dashboard logs show Error: 404" misroute fix, and the `/api/sessions` curl probe encode pre-cutover routing (`/api` → 9119 on the public host) — rewrite each against the post-cutover HTD table. The Hermes Desktop workaround keeps its host (post-cutover the public host serves the Webapp backend that Desktop's remote connection expects, U6.D7); only its backend-mechanism prose updates (U6.D5).
- Remove the README's Phase 5 "API Server Integration (Open WebUI)" step entirely — the recipe has no live wiring behind it and no reason to exist (U6.D6).
- Document the rollback trio from R9 and the dashboard host's internal-only DNS reality (KTD1.D4 — aws-ddns covers public-facing hostnames only).

**Test scenarios:**
- `/homelab-validate` passes (markdown not checked, but the suite runs with the staged YAML set).
- Every table row, command, and prose paragraph in the README matches the manifests in this PR (manual cross-check — the pull-policy and rollback paragraphs included; no `-p 2222` remains).

**Verification:** README grep finds no `2222` SSH guidance outside the sshd ConfigMap description; tables match manifests.

#### U6.D1. U6 updates both Authentik redirect-URI records
**Decision:** README Phase 3 and the OIDC solutions doc list both redirect URIs (`https://hermes.taegost.com/auth/callback` and `https://hermes-dashboard.taegost.com/auth/callback`).
**Why:** U1 changes Authentik state; the two doc-corpus records of the provider's URIs still list only the public-host callback, so a future redeploy would register one URI and break the dashboard login — the exact failure AE3 gates on.
**Source:** user, 2026-12-13 approved review agent Documentation's proposal

#### U6.D2. U6 refreshes the IngressRoute misroute postmortem to post-cutover routing
**Decision:** `docs/solutions/runtime-errors/hermes-agent-ingressroute-api-misroute.md` is updated to the post-cutover port-ownership table and route shapes.
**Why:** The plan cites that doc as the routing authority; once U4 lands, its After-YAML and port table contradict live config, and future troubleshooting "corrects" routing back to the stale shape.
**Source:** user, 2026-12-13 approved review agent Documentation's proposal

#### U6.D3. U6 rewrites the README pull-policy and rollback paragraphs
**Decision:** Both prose paragraphs are rewritten for the split tag model (agent pinned/`IfNotPresent`, sandbox mutable/`Always`), and the verification cross-check covers prose, not just tables and commands.
**Why:** KTD4 flips the agent to an immutable pin; the README still documents `Always`-on-mutable-`v2` semantics and v2-era rollback prose, which would pass a table-only check while teaching future readers wrong upgrade and rollback mechanics.
**Source:** user, 2026-12-13 approved review agent Documentation's proposal

#### U6.D4. U6 updates the README Phase 4 verify step to post-cutover surfaces
**Decision:** The README's "Test the application" step (Phase 4: Deploy and Verify) is updated to expect the Webapp at `hermes.taegost.com` after Authentik login, with the dashboard named at `hermes-dashboard.taegost.com`.
**Why:** The step currently says "you should see the Hermes dashboard" on the public host — post-cutover that surface is the Webapp, so following the step as written reads as a failed deployment during the smoke pass.
**Source:** review agent Documentation, 2026-12-13 doc-review round 2

#### U6.D5. U6 rewrites the README Troubleshooting sections to post-cutover routing
**Decision:** The troubleshooting entries that encode pre-cutover routing — the OIDC redirect-URI check, the "All dashboard logs show Error: 404" misroute fix, and the `/api/sessions` curl probe on the public host — are rewritten against the post-cutover HTD table; the Hermes Desktop workaround keeps its host and gets only its backend-mechanism prose updated (direction corrected per U6.D7).
**Why:** Those instructions currently point at the pre-cutover host/port layout (`/api` → 9119 on the public host); a future troubleshooter following them would "correct" routing back to the broken shape — the exact regression the misroute postmortem exists to prevent.
**Source:** review agent Documentation, 2026-12-13 doc-review round 2

#### U6.D6. U6 removes the README's Phase 5 Open WebUI integration step
**Decision:** The README's "API Server Integration (Open WebUI)" step (Phase 5) is removed entirely.
**Why:** Mike: no reason exists to point Open WebUI or LibreChat at Hermes — the recipe has no live wiring behind it. Leaving it invites exactly the false consumer assumption the review caught.
**Source:** user, 2026-12-13 doc-review round 2 ("I have no idea where that came from or why, but there's no reason at all for me to be pointing Librechat or OpenWebUI to Hermes at all")

#### U6.D7. Desktop remote-backend guidance corrected — Desktop stays on the public host
**Decision:** The README note for Hermes Desktop users says the remote-machine URL stays `hermes.taegost.com` (post-cutover it serves the Webapp backend, port 9120, that Desktop's remote connection targets); `hermes-dashboard.taegost.com` serves only the deprecated dashboard surface. The plan's risk line and U6.D5 are amended to match.
**Why:** Upstream's remote-backend contract is explicit: Desktop's remote-machine connection attaches to the gateway's Webapp listener (9120); the 9119 `hermes serve` path is the deprecated migration fallback. The round-2 staged direction (re-point Desktop at the dashboard host) inverted this.
**Source:** user, 2026-12-13 doc-review round 2 — user challenged the staged direction; upstream Desktop docs verified the contract before approval

### U7. Runtime cutover — rollout, Webapp enablement, sandbox restart, smoke

**Goal:** The upgraded stack serves all four surfaces and the upgrade log records the swap.

**Requirements:** R2, R6, R8, R9.

**Dependencies:** U1–U6 merged to `main` (ArgoCD auto-sync rolls the agent on the image diff).

**Files:** no repo files — runtime state on the PVC plus `/opt/data/UPGRADE-LOG.md`.

**Approach:**
1. Watch the agent roll: `kubectl rollout status deployment/hermes-agent -n hermes-agent`. Recreate strategy; expect one pod replacement.
2. Restart the sandbox explicitly — ArgoCD sees no diff for it (KTD5): `kubectl rollout restart deployment/hermes-agent-sandbox -n hermes-agent`, then `rollout status`. `Always` + moved `v1` tag → pulls the v1.2.0 build.
3. Enable the Webapp (config is read only at gateway start). Between the agent roll and this step the public host's catch-all returns 502 — nothing listens on 9120 yet; the dashboard fallback is already live at `hermes-dashboard.taegost.com`, so the window is expected and minutes-long:
   ```bash
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes config set webapp.enabled true
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes config set webapp.host 0.0.0.0
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes config set webapp.port 9120
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes config set webapp.public_url https://hermes.taegost.com
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes config get dashboard.trusted_proxies   # confirm list form first
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes config set dashboard.trusted_proxies '["10.42.0.0/16"]'
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes gateway restart
   ```
   Never `hermes webapp password` (KTD2). "Gateway is not running" right after restart is normal — wait ~5 s, retry.
4. Verify: `hermes webapp --status` → `state: serving` with the self-hosted provider listed.
5. Smoke (regression watchlist, ~15 min):
   - `https://hermes.taegost.com` → Webapp loads; Authentik login round-trips; cookies carry `Secure` (AE1).
   - Signed-in `GET https://hermes.taegost.com/api/status` returns the Webapp gateway's JSON (`auth_required: true`, `auth_providers: ["self-hosted"]`), and one chat round-trip inside the Webapp UI succeeds — not just the login redirect (U7.D2).
   - `https://hermes-dashboard.taegost.com` → dashboard loads and logs in via the second redirect URI (AE3).
   - `https://hermes.taegost.com/v1/models` with Bearer key → 200 (AE4).
   - `https://hermes.taegost.com/webhooks/*` answers with HMAC verification unchanged — the only publicly reachable surface (U7.D3).
   - `https://hermes.taegost.com/api/v1/*` answers with the API key as before the cutover — routing unchanged, must stay that way; no in-repo consumer exists, so probe directly (U7.D4).
   - `hermes plugins list` diff vs the U1 snapshot — every newly auto-enabled default gets an explicit keep/disable (Hermes Mobile disposition included).
   - `kubectl exec … ssh hermes-sandbox echo SSH-OK` from the agent (port 22, mounted config) → succeeds (AE5).
   - `kubectl exec … ssh hermes-sandbox 'python3 --version && node --version'` → Python 3.14.11 / Node 26.15.0, plus `ssh hermes-sandbox 'python3 -c "import sys; print(sys.version_info[:2])"'` → `(3, 14)` — the Python 3.13→3.14 bump is the sandbox's real regression surface (U7.D1).
   - Honcho still primary memory backend — run Hermes's existing Honcho test skill and require a pass; its output supplies the `<honcho-primary>` value for the log line (U7.D5).
   - Append the log line to `/opt/data/UPGRADE-LOG.md`:
     `2026-12-13 | taegost/hermes-agent:v3.0.0 | <honcho-primary> | v0.23.4→v1.0.2 Olympus: dashboard/serve deprecated, sessions→gateway; Webapp on 9120 at hermes.taegost.com; dashboard fallback at hermes-dashboard.taegost.com; sandbox v1.2.0 py3.14/node26`

**Execution note:** If the Webapp reports `unavailable` with a provider reason, diagnose the `HERMES_DASHBOARD_OIDC_*` env before anything else (AE2) — the password command is a downgrade, not a fallback.

**Test scenarios:** the regression watchlist above, in order — each names input, action, expected outcome.

**Verification:** all watchlist items pass; upgrade log line present; `hermes webapp --status` = `serving`.

#### U7.D1. Smoke exercises the sandbox toolchain, not just SSH
**Decision:** The watchlist probes the sandbox's Python and Node versions and runs one minimal interpreter round-trip, expecting Python 3.14.11, Node 26.15.0, and `(3, 14)`.
**Why:** The plan's own risk row names the Python 3.13→3.14 major bump as the sandbox's breakage vector, but an SSH echo exercises only sshd and a shell — a broken interpreter or venv would ship "validated."
**Source:** user, 2026-12-13 approved review agent Test-documentation's proposal

#### U7.D2. Smoke probes the Webapp's own API surface
**Decision:** The watchlist adds a signed-in `GET /api/status` check and one chat round-trip inside the Webapp UI.
**Why:** Page-load and login checks never exercise a Webapp API or WebSocket call; a wrong-backend `/api` route would pass validation with the SPA broken one click deeper than the smoke reaches — the failure class of the misroute postmortem.
**Source:** user, 2026-12-13 approved review agent Adversarial's proposal

#### U7.D3. Smoke covers all four surfaces — adds the webhook probe
**Decision:** The watchlist adds a `/webhooks/*` HMAC check, so the 8644 surface is exercised like the other three.
**Why:** U7's goal claims all four surfaces are served; without this item an implementer following the list in order never probes 8644 and still declares the cutover verified.
**Source:** user, 2026-12-13 approved review agent Coherence's proposal

#### U7.D4. Open WebUI is not a Hermes API consumer — smoke line removed
**Decision:** The Open WebUI watchlist item is removed; the `/api/v1` routing regression is probed directly with the API key instead.
**Why:** Open WebUI and Hermes are unrelated apps — there is no reason to point Open WebUI or LibreChat at Hermes at all (operator statement, round 2), and the "largest existing API consumer" claim had no source in the brief or the repo. The routing check itself stays; only the false consumer framing dies.
**Source:** user, 2026-12-13 session message ("They're totally unrelated apps, and I don't think they're pointed at each other")

#### U7.D5. Honcho check runs Hermes's existing test skill
**Decision:** The watchlist's Honcho item runs the existing Hermes-side Honcho test skill and requires a pass; the skill's output fills the `<honcho-primary>` slot in the UPGRADE-LOG line.
**Why:** Honcho testing is Hermes's own job — an existing skill already exercises it, so a hand-rolled probe would duplicate a tool that exists; the review's concrete-probe goal is met by invoking it with a required pass result.
**Source:** user, 2026-12-13 doc-review round 2 ("Honcho testing is performed by Hermes, there is already an existing skill to test it")

#### U7.D6. U7.D4 Why wording removed — no repo-wiring claim
**Decision:** U7.D4's Why no longer claims "nothing in the repo wires Open WebUI (or LibreChat) to `hermes.taegost.com`"; it records the operator statement that no reason exists to point those apps at Hermes.
**Why:** The repo-corpus claim was factually wrong (the README documented an Open WebUI connection recipe — itself removed per U6.D6) and invited re-litigation; the operator statement is the actual basis of the decision.
**Source:** user, 2026-12-13 doc-review round 2 ("Remove that wording. I have no idea where that came from or why, but there's no reason at all for me to be pointing Librechat or OpenWebUI to Hermes at all")

---

## Sources & Research

- Implementation brief (origin doc): verified v1.0.2 findings with file-level citations — self_hosted env registration, `public_url`/`trusted_proxies` requirements, s6 layout, migration behavior, sandbox tag-only change.
- Upstream at the pinned tag — `gateway/platforms/api_server.py` (v1.0.2): serves `/v1/chat/completions`, `/v1/responses`, `/v1/models`, `/v1/capabilities`, `/v1/runs`, `/api/jobs`, `/health` — confirms KTD6. https://github.com/NousResearch/hermes-agent
- Upstream docs — Webapp Authentication (sign-in gate, four bundled providers, self-hosted OIDC config shape, trusted-proxies example, callback = `public_url + /auth/callback`): https://hermes-agent.nousresearch.com/docs/user-guide/features/webapp-auth
- Upstream docs — API Server (endpoint surface): https://hermes-agent.nousresearch.com/docs/user-guide/features/api-server
- Upstream docs — Desktop remote-backend contract ("the remote backend is the gateway running with the Webapp listener enabled, default port 9120; legacy `hermes serve` processes (port 9119, deprecated) use the same sign-in settings"): https://hermes-agent.nousresearch.com/docs/user-guide/desktop — grounds U6.D7
- Docker Hub (2026-12-13): `taegost/hermes-agent:v3.0.0` digest `sha256:d6dc370c…`; `taegost/hermes-sandbox:v1` digest identical to `v1.2.0` (`sha256:c096129f…`) — the `v1` tag has moved.
- Cluster state (2026-12-13): Traefik pods `10.42.2.8`, `10.42.1.59`; node podCIDRs `10.42.0.0/24`–`10.42.3.0/24`; `hermes-dashboard.taegost.com` resolves internally (192.168.5.202) but not publicly — wildcard DNS via pfSense, no Route53 record.
- `docs/solutions/runtime-errors/hermes-agent-ingressroute-api-misroute.md` — port-ownership table and route-ordering rule (the `/v1` gap and the `/api` split precedent).
- `docs/solutions/integration-issues/hermes-agent-oidc-configuration.md` — callback path `/auth/callback`, Public+PKCE client, `offline_access` scope (all carried forward unchanged).
- Decisions A–D: PR #116 comment by Mike; session confirmations for `trusted_proxies` (pod CIDR), `/v1` (post-research approval), and the aws-ddns/wildcard clarification.
