# Hermes Agent

Self-improving AI agent by Nous Research with the Webapp (Desktop-in-a-browser UI), a deprecated web dashboard, OpenAI-compatible API server, messaging gateway, and inbound webhook adapter. Runs with an SSH sandbox backend for isolated code execution.

## Architecture

- **Hermes Agent** — main pod running the gateway process (four HTTP servers in one container: Webapp + dashboard + API server + webhook adapter)
- **Hermes Sandbox** — separate pod running sshd for isolated code execution
- **Honcho** — persistent memory backend (`HONCHO_API_KEY` JWT required; see `apps/honcho/README.md`)
- **Authentik** — OIDC authentication for the Webapp and the (deprecated) dashboard
- **LiteLLM** — model inference backend at `litellm.diceninjagaming.com`
- **NetworkPolicy** — enforces sandbox isolation (no cluster or local network access)

## Derived Docker Image

The hermes-agent container uses a **derived Docker image** — a thin wrapper
built on the official Nous Research image. As of Hermes v0.22.x (image tag
`v2`), upstream reworked the image around its package manager ("PM"): the
container starts as **root with an s6-overlay v3 supervisor as PID 1**, the
shipped venv at `/opt/hermes/.venv` is sealed (manual mutations are reverted
by `hermes pm repair`), and third-party tools are no longer baked in — they
install at runtime as plugins into the persistent data volume. The Deployment
currently runs `taegost/hermes-agent:v3` — the mutable major tag, pointing at
the v3.0.0 build (Hermes v1.0.2); the root + s6 runtime model below is
unchanged in v3.

**Custom image repo:** [github.com/Taegost/hermes-agent](https://github.com/Taegost/hermes-agent)

**What the wrapper adds** (and nothing else):

- a `/usr/local/bin/uv` symlink to the PM-pinned uv binary — v0.22.x ships it
  off-PATH at `/opt/hermes/tools/uv-*/uv`
- the `claude` CLI via npm — `--prefix /usr/local` because npm 12 moved the
  default global prefix off-PATH, and `--allow-scripts=@anthropic-ai/claude-code`
  because npm 12 blocks postinstall scripts by default (Claude Code's fetches
  its platform-native binary in postinstall)

**Runtime model:** root + s6 is required. PID 1 runs as root to chown and
repair `/opt/data` (fix-attrs) before starting services, which drop to the
`hermes` user (uid 10000) themselves. The container securityContext grants
only the capabilities that bootstrap needs — empirically verified against
v2.0.0; see the manifest comments. `kubectl exec` into the container drops
to uid 10000 via an exec shim.

**Runtime plugins:** tools like Honcho are NOT in the image. Runtime
lazy-installs are disabled in Docker images, so install once into the
persistent volume (survives pod recreation and image updates — one-time per
deployment):

```bash
kubectl exec -n hermes-agent deployment/hermes-agent -- hermes plugins install honcho
```

Requires `HONCHO_API_KEY` (already in the manifest). Run this after the
first v2 deploy.

**Image pull policy:** both Deployments use the same model — a mutable major
tag with `imagePullPolicy: Always`.

- **Agent:** `taegost/hermes-agent:v3` is a mutable tag (moved from `v2` in
  the 2026-12-13 cutover; points at the v3.0.0 build as of that date).
  `Always` pulls the current build on every (re)start.
- **Sandbox:** `taegost/hermes-sandbox:v1` is a mutable tag that weekly CI
  rebuilds move in-place, so its Deployment keeps `imagePullPolicy: Always` and
  pulls the current build on every (re)start.
- Because both tags are mutable, ArgoCD sees no diff when either moves and
  won't restart the pod — rolling to a newer build behind the same tag requires
  an explicit `kubectl rollout restart deployment/<name> -n hermes-agent`
  (`hermes-agent` or `hermes-agent-sandbox`).

Temporary registry outages don't block startup in either case — containerd
falls back to the cached image.

**Rollback:**

- **Agent:** swap the Deployment's image tag back to `v2` (verified unmoved —
  still the v2.1.0 build) **and revert BOTH public-host routes that target
  9120** — the catch-all **and** `/api` in `ingressroute-hermes-agent.yaml` —
  back to 9119. A `v2` image serves no Webapp listener, so either unreverted
  route 502s: the catch-all breaks the main surface, and `/api` breaks the
  rolled-back dashboard SPA's same-origin calls. If the v1.0.2 first-boot
  migration mutated `config.yaml`/`.env`, also restore the pre-upgrade
  snapshots (see "Upgrade notes (v2 → v3)" below). The dashboard fallback on
  `hermes-dashboard.taegost.com` stays usable throughout — its route and
  redirect URI are independent of this revert.
- **Sandbox:** exact-build rollback means pinning `v1.1.1` in the Deployment
  (reverting to `v1` is a no-op — it already points at the v1.2.0 build). No
  route reverts needed.
- **Webapp disable only** (agent image stays v3): `hermes config set
  webapp.enabled false` + gateway restart. This is still an agent-level
  rollback — a config-disabled Webapp refuses its own listener, so the same
  both-routes revert to 9119 applies.

**Upgrade notes (v1 → v2):**

- The container now starts as root with s6 — securityContext changed from
  uid 10000 / non-root to root + a minimal capability set (empirically
  verified against v2.0.0; see the manifest comments).
- `S6_YES_I_WANT_A_WORLD_WRITABLE_RUN…` and the `/run` emptyDir are gone —
  both were workarounds for running s6 as non-root.
- Probes moved from 9119 (dashboard) to 8642 (gateway API server `/health`) —
  verified returning 200 on v2.0.0, and independent of dashboard/auth health
  so an Authentik outage no longer restarts the gateway.
- Hermes auto-migrates `config.yaml` on the PVC on first boot, writing
  timestamped backups next to it.
- One-time post-deploy: `hermes plugins install honcho` (above).
- **Post-upgrade check:** if OIDC login redirects loop or secure cookies are
  rejected behind Traefik, the dashboard may need its `trusted_proxies` set
  (Traefik's pod IP or a bounded pod-CIDR) in `config.yaml` under
  `dashboard:` — v0.22.x validates `X-Forwarded-*` headers against that list
  and does not trust another container's address by default.

**Upgrade notes (v2 → v3):** Hermes v0.23.4 → v1.0.2, image `v2` → `v3`
(2026-12-13 Webapp cutover; `v3` = v3.0.0 build at cutover time).

- **Tag model unchanged from v2:** `v3` is mutable with
  `imagePullPolicy: Always` — wrapper rebuilds auto-roll on the next (re)start
  with no manifest bump (same model as the sandbox's `v1`; see
  "Image pull policy" above).
- **First-boot config migration mutates the PVC:** v1.0.2 migrates
  `config.yaml` (and `.env`) on first boot, writing timestamped backups next
  to them. A pre-swap snapshot (`config.yaml.pre-v1.0.2`, `.env.pre-v1.0.2`)
  is kept on the PVC — rollback restores those copies.
  `HERMES_SKIP_CONFIG_MIGRATION=1` defers the migration if ever needed.
- **`dashboard.sessions` defaults to `gateway`** in v1.0.2 — `legacy` is the
  soft rollback lever if the new session store misbehaves.
- **Default catalog plugins auto-enable on first boot** — the plugin list was
  snapshotted before the upgrade (`plugins-pre-v1.0.2.txt` on the PVC); diff
  `hermes plugins list` against it and explicitly keep or disable each new
  default (Hermes Mobile is one — it idles until paired with a device).
- **Webapp enablement is config, not env:** the Webapp listener is driven by
  `webapp.*` keys in `/opt/data/config.yaml` (set via `hermes config set`,
  read only at gateway start — see Configuration Reference).

## Deployment Phases

### Phase 1: Generate SSH Keypairs

Generation order matters — the sandbox host keypair must be generated first because the known_hosts content is derived from it.

```bash
# 1. Generate sandbox host keypair (sandbox sshd identity)
ssh-keygen -t ed25519 -f hermes-sandbox-host -C "hermes-sandbox-host" -N ""

# 2. Generate known_hosts content from the host public key
echo "hermes-sandbox.hermes-agent.svc.cluster.local $(cat hermes-sandbox-host.pub)" > known_hosts_content

# 3. Generate agent keypair (hermes-agent authenticates to sandbox)
ssh-keygen -t ed25519 -f hermes-agent-client -C "hermes-agent-client" -N ""
```

All four artifacts (both keypairs, known_hosts content, and the SSH config) must be ready before sealing.

### Phase 2: Create Namespace and Seal Secrets

1. **Create the namespace:**

   ```bash
   kubectl create namespace hermes-agent
   ```

2. **Update the known_hosts ConfigMap:**

   Replace the placeholder in `apps/hermes-agent/configmap-hermes-agent-known-hosts.yaml` with the content of `known_hosts_content` generated in Phase 1.

3. **Create and seal the SSH agent keypair secret:**

   Create `secret-hermes-agent-ssh-agent-keys.yaml` locally (gitignored):

   ```yaml
   apiVersion: v1
   kind: Secret
   metadata:
     name: hermes-agent-ssh-agent-keys
     namespace: hermes-agent
   type: Opaque
   stringData:
     id_ed25519: "<contents of hermes-agent-client>"
     id_ed25519.pub: "<contents of hermes-agent-client.pub>"
   ```

   ```bash
   kubeseal --format yaml < secret-hermes-agent-ssh-agent-keys.yaml > apps/hermes-agent/sealedsecret-hermes-agent-ssh-agent-keys.yaml
   rm secret-hermes-agent-ssh-agent-keys.yaml
   ```

4. **Create and seal the SSH sandbox keypair secret:**

   Create `secret-hermes-agent-ssh-sandbox-keys.yaml` locally (gitignored):

   ```yaml
   apiVersion: v1
   kind: Secret
   metadata:
     name: hermes-agent-ssh-sandbox-keys
     namespace: hermes-agent
   type: Opaque
   stringData:
     ssh_host_ed25519_key: "<contents of hermes-sandbox-host>"
     ssh_host_ed25519_key.pub: "<contents of hermes-sandbox-host.pub>"
   ```

   ```bash
   kubeseal --format yaml < secret-hermes-agent-ssh-sandbox-keys.yaml > apps/hermes-agent/sealedsecret-hermes-agent-ssh-sandbox-keys.yaml
   rm secret-hermes-agent-ssh-sandbox-keys.yaml
   ```

5. **Create and seal the main Hermes config secret:**

   Create `secret-hermes-agent.yaml` locally (gitignored):

   ```yaml
   apiVersion: v1
   kind: Secret
   metadata:
     name: hermes-agent
     namespace: hermes-agent
   type: Opaque
   stringData:
     api-server-key: "<generate with: openssl rand -hex 32>"
     oidc-client-id: "<from Authentik OAuth2/OIDC application>"
     webhook-secret: "<generate with: openssl rand -hex 32>"
     litellm-api-key: "<same LiteLLM API key used by Open WebUI>"
   ```

   ```bash
   kubeseal --format yaml < secret-hermes-agent.yaml > apps/hermes-agent/sealedsecret-hermes-agent.yaml
   rm secret-hermes-agent.yaml
   ```

6. **Commit and push:**

   ```bash
   git add apps/hermes-agent/
   git commit -m "feat(hermes-agent): add manifests and sealed secrets"
   git push
   ```

### Phase 3: Configure Authentik OIDC

1. **Create Authentik Group:**

   In Authentik Admin:
   - Go to **Directory → Groups → Create**
   - Create group: `Hermes Users`
   - Assign users to the group

2. **Create Authentik OAuth2/OIDC Application:**

   In Authentik Admin:
   - Go to **Applications → Applications → Create**
   - **Name:** Hermes
   - **Slug:** `hermes`
   - **Launch URL:** `https://hermes.taegost.com`

3. **Configure Provider:**

   In Authentik Admin:
   - Go to **Applications → Providers → Create**
   - **Name:** Hermes Provider
   - **Type:** OAuth2/OIDC Provider
   - **Client Type:** Public (Hermes uses PKCE — confidential clients require a client secret that Hermes doesn't send)
   - **Client ID:** (auto-generated — copy to the `oidc-client-id` field in your SealedSecret)
   - **Client Secret:** (auto-generated — not used by Hermes, but Authentik may still show it)
   - **Signing Key:** Select default
   - **Redirect URIs:** both of:
     - `https://hermes.taegost.com/auth/callback` — Webapp callback
       (`webapp.public_url` + `/auth/callback`)
     - `https://hermes-dashboard.taegost.com/auth/callback` — dashboard
       callback (follows `HERMES_DASHBOARD_PUBLIC_URL`; added in the
       2026-12-13 Webapp cutover so the rehomed dashboard can log in)
   - **Scopes:** Include `openid`, `profile`, `email`, `offline_access`
     (Authentik 2024.2+ requires `offline_access` to issue refresh tokens —
     without it, the dashboard session expires after 15 minutes)
   - **Advanced protocol settings → Refresh Token validity:** Set to 1 day.
     This controls how long the refresh token is valid. The access token TTL
     is 15 minutes (set by Hermes); the refresh token lets the dashboard
     silently obtain new access tokens without re-authenticating. 1 day
     balances convenience against the risk of a stolen refresh token being
     usable indefinitely. The dashboard is internal-only (`default-whitelist`),
     so this is a reasonable trade-off for a homelab.

4. **Bind Provider to Application:**

   In Authentik Admin:
   - Edit the Hermes application
   - Under **Provider**, select the Hermes Provider

### Phase 4: Deploy and Verify

1. **Sync ArgoCD** and wait for pods to start

2. **Verify the deployment:**

   ```bash
   kubectl get pods -n hermes-agent
   kubectl logs -n hermes-agent deployment/hermes-agent
   kubectl logs -n hermes-agent deployment/hermes-agent-sandbox
   ```

3. **Test SSH connectivity from Hermes to Sandbox:**

   ```bash
   kubectl exec -it -n hermes-agent deployment/hermes-agent -- ssh -o StrictHostKeyChecking=yes hermes-sandbox echo "SSH OK"
   ```

4. **Test the application:**
   - Navigate to `https://hermes.taegost.com`
   - You should be redirected to Authentik for login
   - After login, you should see the Hermes **Webapp** (Desktop-in-a-browser)
     — the deprecated dashboard no longer lives on this host; it is served at
     `https://hermes-dashboard.taegost.com` (internal-only)

### Phase 5: Post-Deployment Configuration

1. **Configure LiteLLM backend:**

   ```bash
   kubectl exec -it -n hermes-agent deployment/hermes-agent -- bash
   hermes model
   # Select OpenAI-compatible → set base URL to https://litellm.diceninjagaming.com/v1 → enter API key
   ```

2. **Multi-profile Management:**

   Profiles are managed inside the container by s6 supervisor:

   ```bash
   kubectl exec -it -n hermes-agent deployment/hermes-agent -- hermes profile create <name>
   ```

   Each profile gets its own config, sessions, and gateway state under `/opt/data/profiles/<name>/`.

3. **Webhook Configuration:**

   Webhooks are configured via `hermes webhook setup` or `config.yaml` under `platforms.webhook`.

   - **Webhook URL:** `https://hermes.taegost.com/webhooks/<route-name>`
   - Reference the [webhook documentation](https://hermes-agent.nousresearch.com/docs/user-guide/messaging/webhooks) for route configuration

## Security Notes

### Credential-at-Risk on PVC

**The hermes-agent process writes API keys to `/opt/data/.env` in plaintext on the Longhorn volume.** Longhorn does not encrypt data at rest. If the physical disk, Longhorn replica, or backup is accessed, all credentials stored by hermes-agent are exposed.

The SSH private key is safe — it is mounted from a Secret via `subPath`, not stored on the PVC. The sandbox pod does NOT have this issue — its sensitive data is mounted read-only from Secrets.

Evaluate whether hermes-agent can read keys from environment variables (SealedSecrets) instead of `.env`. See OQ5 in the deployment plan.

### Sandbox Isolation

The sandbox is isolated via NetworkPolicy:
- **Ingress:** Only port 2222 from the hermes-agent pod
- **Egress:** DNS + open internet only (10.0.0.0/8 and 192.168.0.0/16 blocked)

This prevents the sandbox from reaching cluster-internal services or the local network.

## Configuration Reference

| Environment Variable | Description | Value |
|---------------------|-------------|-------|
| `HERMES_DASHBOARD` | Enable dashboard | `1` |
| `HERMES_DASHBOARD_HOST` | Dashboard listen address | `0.0.0.0` |
| `HERMES_DASHBOARD_PORT` | Dashboard port | `9119` |
| `HERMES_DASHBOARD_PUBLIC_URL` | Public URL for the dashboard's OIDC callback (rehomed internal-only dashboard host) | `https://hermes-dashboard.taegost.com` |
| `HERMES_DASHBOARD_OIDC_ISSUER` | Authentik OIDC issuer URL | `https://authentik.diceninjagaming.com/application/o/hermes-agent/` |
| `HERMES_DASHBOARD_OIDC_CLIENT_ID` | OIDC client ID | from sealed secret |
| `HERMES_DASHBOARD_OIDC_SCOPES` | OIDC scopes (must include `offline_access` for refresh tokens) | `openid profile email offline_access` |
| `API_SERVER_ENABLED` | Enable API server | `true` |
| `API_SERVER_HOST` | API server listen address | `0.0.0.0` |
| `API_SERVER_PORT` | API server port | `8642` |
| `API_SERVER_KEY` | API authentication key | from sealed secret |
| `WEBHOOK_ENABLED` | Enable webhook adapter | `true` |
| `WEBHOOK_PORT` | Webhook port | `8644` |
| `WEBHOOK_SECRET` | HMAC webhook verification secret | from sealed secret |
| `OPENAI_BASE_URL` | LiteLLM endpoint | `https://litellm.diceninjagaming.com/v1` |
| `OPENAI_API_KEY` | LiteLLM API key | from sealed secret |
| `HONCHO_API_KEY` | Honcho memory backend JWT | from sealed secret |

### config.yaml keys (`hermes config set`)

The Webapp listener and proxy trust live in `/opt/data/config.yaml` — not env
vars. Set them with `hermes config set` and restart the gateway afterwards:
Hermes reads this file **only at gateway start** (changes are not hot-reloaded).

| Config key | Description | Value |
|-----------|-------------|-------|
| `webapp.enabled` | Enable the Webapp listener (port 9120) | `true` |
| `webapp.host` | Webapp listen address | `0.0.0.0` |
| `webapp.port` | Webapp listen port | `9120` |
| `webapp.public_url` | Public URL — the Webapp's OIDC callback is `<public_url>/auth/callback` and must match a registered Authentik redirect URI | `https://hermes.taegost.com` |
| `dashboard.trusted_proxies` | Proxies trusted for `X-Forwarded-*`; required behind Traefik or `Secure` cookies are silently dropped | `["10.42.0.0/16"]` |
| `dashboard.sessions` | Session store mode (`gateway` default in v1.0.2; `legacy` is the soft rollback lever) | `gateway` (default) |

`dashboard.trusted_proxies` is the whole cluster pod CIDR rather than exact
Traefik pod IPs on purpose: Traefik pod IPs are ephemeral, and pinning them
would silently drop `Secure` cookies on any Traefik reschedule. The breadth is
safe because the NetworkPolicy already namespace-gates ingress on
9119/8642/8644/9120 to `traefik`-namespace pods only — `trusted_proxies` is a
second layer behind that gate. Hermes rejects `*` and `0.0.0.0/0`; the bounded
cluster CIDR is the largest acceptable value.

## Ports

All four agent ports are exposed by the `hermes-agent` Service (port =
targetPort) and admitted through the NetworkPolicy only from `traefik`-namespace
pods:

| Port | Purpose | Middleware |
|------|---------|------------|
| 9120 | Webapp (Desktop-in-a-browser UI + its same-origin `/api` backend) | `default-whitelist` (internal only) |
| 9119 | Dashboard (SPA + internal API) — DEPRECATED; serves no route on `hermes.taegost.com`, rehomed to `hermes-dashboard.taegost.com` | `default-whitelist` (internal only) |
| 8642 | API server (OpenAI-compatible `/v1/*` and `/api/v1/*` + Jobs `/api/jobs/*`) | `default-whitelist` (internal only) |
| 8644 | Webhook adapter | `default-headers` (public) |

The sandbox is separate: the `hermes-sandbox` Service exposes port **22**,
mapped to containerPort **2222** where sshd listens per the mounted
`hermes-sandbox-sshd-config` ConfigMap.

## IngressRoute Routing

Hermes runs four separate HTTP servers in the same container, fronted by
Traefik across two hostnames. The public-host IngressRoute lives in the
`hermes-agent` namespace (per-app cert `hermes-taegost-com-tls`); the
dashboard route lives in the `traefik` namespace because the wildcard cert
`wildcard-taegost-com-tls` lives there — TLS secrets cannot cross namespaces.

| Host | Path rule | Target port | Middleware | Auth method | Purpose |
|------|-----------|-------------|------------|-------------|---------|
| `hermes.taegost.com` | `/api/v1` | 8642 API server | `default-whitelist` | `API_SERVER_KEY` Bearer token | OpenAI-compatible endpoints (chat, models, capabilities, runs) |
| `hermes.taegost.com` | `/api/jobs` | 8642 API server | `default-whitelist` | `API_SERVER_KEY` Bearer token | Jobs API (scheduled/background work) |
| `hermes.taegost.com` | `/v1` | 8642 API server | `default-whitelist` | `API_SERVER_KEY` Bearer token | OpenAI-compatible surface — closes the old gap where `/v1/*` fell into the catch-all and 404'd |
| `hermes.taegost.com` | `/api` | 9120 Webapp backend | `default-whitelist` | Webapp session | Webapp SPA same-origin calls (`/api/status`, `/api/auth/me`, `/api/ws`) |
| `hermes.taegost.com` | `/webhooks` | 8644 webhook adapter | `default-headers` | HMAC verification | Inbound webhooks — the only publicly reachable route |
| `hermes.taegost.com` | catch-all | 9120 Webapp | `default-whitelist` | Webapp sign-in gate (self-hosted OIDC) | Webapp SPA (Desktop-in-a-browser) |
| `hermes-dashboard.taegost.com` | catch-all (single route) | 9119 dashboard | `default-whitelist` | OIDC session cookies | Deprecated dashboard SPA + its own same-origin `/api` |

Route order still matters — Traefik evaluates in declaration order, so the
specific prefixes (`/api/v1`, `/api/jobs`, `/v1`) must precede the broader
`/api` route, and every specific route must precede the catch-all. Without
the carve-outs, `/api/v1` and `/api/jobs` would land on the Webapp backend
(9120), which does not answer them; and the same failure class in reverse put
dashboard API calls on the API server (8642), which rejected OIDC cookies with
401/403 — see
`docs/solutions/runtime-errors/hermes-agent-ingressroute-api-misroute.md`.

Two deliberate choices on the dashboard host — do not "fix" either:

- **No aws-ddns entry and no Certificate.** `hermes-dashboard.taegost.com` is
  internal-only. aws-ddns exists solely to maintain public Route53 records for
  public-facing hostnames, so an internal-only host never gets a `DOMAIN`
  entry — that is the rule working as intended, not a deviation. pfSense
  wildcard DNS already resolves any `*.taegost.com` name internally to the
  cluster, and the route rides the existing `wildcard-taegost-com-tls` cert.
- **Single catch-all, no path-specific routes.** The dashboard SPA serves its
  own `/api/*` calls same-origin on 9119; nothing else shares that hostname.

Access posture is unchanged by the Webapp cutover: only `/webhooks` is
publicly reachable (`default-headers`, HMAC); every other route on both hosts
— the Webapp included — sits behind `default-whitelist` (internal subnets
only). "Public host" here means public DNS and a public cert, not public
access.

## Hermes Desktop (remote gateway)

Desktop's remote-machine URL stays `https://hermes.taegost.com` — no
reconfiguration was needed across the v1.0.2 cutover. Upstream's
remote-backend contract: Desktop's remote connection attaches to the gateway's
**Webapp listener (port 9120)**, and post-cutover the public host's catch-all
and `/api` routes serve exactly that backend. The legacy `hermes serve` path
(9119) is deprecated. `hermes-dashboard.taegost.com` serves only the
deprecated dashboard surface — do not point Desktop at it.

## Troubleshooting

### Pod not starting

```bash
kubectl describe pod -n hermes-agent -l app=hermes-agent
kubectl logs -n hermes-agent -l app=hermes-agent
```

### Certificate stuck pending

If the Hermes certificate shows `Ready: False` and the challenge is stuck
pending, the most common cause is a ClusterIssuer mismatch — the issuer's
Route53 zone doesn't match the domain.

```bash
# Check certificate status
kubectl get certificate -n hermes-agent

# Check challenge status
kubectl get challenge -n hermes-agent

# Inspect the challenge for errors
kubectl describe challenge -n hermes-agent
```

Look for `reason: Waiting for authorization` or Route53 access denied errors.
Verify the ClusterIssuer matches your domain's Route53 hosted zone. If a
challenge is stuck with a finalizer, force-remove it:

```bash
kubectl patch challenge <name> -n hermes-agent --type=json -p='[{"op":"remove","path":"/metadata/finalizers"}]'
```

See `docs/solutions/runtime-errors/certificate-wrong-route53-issuer.md` for the
full diagnosis walkthrough.

### Dashboard shows 401

1. Verify the OIDC client ID in the SealedSecret matches Authentik
2. Check the Authentik provider redirect URIs — both must be registered:
   `https://hermes.taegost.com/auth/callback` (Webapp callback from
   `webapp.public_url`) and `https://hermes-dashboard.taegost.com/auth/callback`
   (dashboard callback from `HERMES_DASHBOARD_PUBLIC_URL`)
3. Verify the Authentik provider has the correct scopes: `openid`, `profile`, `email`, `offline_access`

### Dashboard returns 503 or won't come up

The dashboard fails closed when no auth provider is registered (binding a
non-loopback host without one is refused at startup), and it reports 503 on
its `/health` while its provider is unhealthy — e.g. Authentik unreachable
during OIDC discovery. This deployment registers the self-hosted OIDC
provider via `HERMES_DASHBOARD_OIDC_ISSUER` + `HERMES_DASHBOARD_OIDC_CLIENT_ID`;
the same env block registers the Webapp's sign-in provider too — verify the
secret resolves and Authentik is up. The Webapp listener fails closed the
same way: a non-loopback `webapp.host` without a registered provider refuses
to start (log: `Webapp unavailable: …`), while the gateway and native clients
keep running. Liveness/readiness probes target 8642 (gateway API server), so
an Authentik outage degrades the dashboard without restarting the gateway. If
OIDC login itself loops or secure cookies are rejected behind Traefik, see
`dashboard.trusted_proxies` in the Configuration Reference.

### Webapp/Dashboard tabs don't load / "Invalid API key" errors in logs

**Symptoms:**
- Chat tab shows 403 on `/api/auth/ws-ticket` and 401 "Invalid API key"
- Config and Keys tabs never load (spinner forever)
- Gateway logs show repeated `WARNING gateway.platforms.api_server: API server rejected invalid API key`
- All dashboard logs show "Error: 404: Not Found"

**Root cause:** Same-origin `/api/*` calls are reaching the wrong backend.
On the public host the API server (8642) owns only `/api/v1`, `/api/jobs`,
and `/v1`; everything else under `/api` belongs to the **Webapp backend on
9120**. The dashboard SPA's `/api/*` calls live on
`hermes-dashboard.taegost.com`, whose single catch-all targets 9119. If
Traefik sends browser calls (OIDC cookies / Webapp session) to 8642, the API
server rejects them with 401/403 because they carry no `API_SERVER_KEY`
Bearer token.

**Fix:** Ensure the public-host IngressRoute declares `/api/v1`, `/api/jobs`,
and `/v1` (port 8642) **before** the broader `/api` prefix (port 9120) and
the catch-all (port 9120), and that the dashboard host's single catch-all
targets 9119. See the "IngressRoute Routing" section above. The key is that
Traefik evaluates routes in declaration order — more specific paths must come
first.

**How to verify:**

```bash
# Check current routing on both hosts
kubectl get ingressroute -n hermes-agent hermes-agent -o yaml
kubectl get ingressroute -n traefik hermes-dashboard -o yaml

# Dashboard API endpoint (dashboard host — should return JSON, not 401)
curl -s https://hermes-dashboard.taegost.com/api/sessions?limit=1

# Webapp same-origin API (public host — session-gated; expect the Webapp's
# auth JSON, e.g. {"auth_required":true,...}, not a 401 from the API server)
curl -s https://hermes.taegost.com/api/status

# Check gateway logs for auth rejections (should be quiet after fix)
kubectl logs -n hermes-agent deployment/hermes-agent --tail=50 | grep "rejected invalid API key"
```

### Hermes Desktop can't connect to remote gateway

**Symptoms:**
- Hermes Desktop shows "Could not connect to Hermes gateway" or similar
- Desktop may misleadingly report "OpenRouter API key missing" (GitHub #39365)
- Gateway logs show `API server rejected invalid API key` for Desktop's requests

**Root cause:** Same failure class as above. Desktop's remote connection
attaches to the gateway's **Webapp backend (9120)** (upstream's
remote-backend contract) and speaks `/api/sessions`, `/api/auth/ws-ticket`,
and `/api/config` on the public host. If the IngressRoute sends those to
port 8642 instead of 9120, Desktop's session-authenticated requests hit the
API server's Bearer-token check and are rejected. (Before the v1.0.2 cutover
the same misroute sent them to 8642 instead of the then-dashboard backend on
9119.)

**Fix:** Same as above — the public host's `/api` and catch-all routes must
target 9120, with the `/api/v1` / `/api/jobs` / `/v1` carve-outs ahead of
them. Desktop's remote-machine URL stays `https://hermes.taegost.com` — do
not re-point it at `hermes-dashboard.taegost.com`, which serves only the
deprecated dashboard surface (see "Hermes Desktop" above).

### Dashboard logs out after 15 minutes

**Symptoms:**
- Dashboard redirects to login page after ~15 minutes of inactivity
- No refresh occurs — user must re-authenticate through Authentik each time

**Root cause:** The Hermes dashboard's self-hosted OIDC provider supports
refresh tokens, but Authentik 2024.2+ requires the `offline_access` scope
to issue them. Without it, only the access token is issued (15-minute TTL)
and when it expires the SPA does a full-page redirect to `/login`.

**Fix:**

1. Add `offline_access` to the OIDC scopes in the Deployment:
   ```yaml
   - name: HERMES_DASHBOARD_OIDC_SCOPES
     value: "openid profile email offline_access"
   ```

2. Verify `offline_access` is in the Authentik provider's allowed scopes:
   Authentik Admin → Providers → Hermes Provider → Scopes

3. Set the refresh token lifetime:
   Authentik Admin → Providers → Hermes Provider → Advanced protocol settings
   → Refresh Token validity → 1 day

**How it works:** With `offline_access`, Authentik issues a refresh token
alongside the access token. The Hermes dashboard stores the refresh token
and uses it to silently obtain a new access token before the 15-minute TTL
expires — no user interaction needed. The session persists as long as the
refresh token is valid (controlled by Authentik's provider settings).

### New model added to LiteLLM not showing in Hermes

**Symptoms:**
- A new model was added to the LiteLLM instance but doesn't appear in the
  Hermes model picker or is not available for chat

**Root cause:** Hermes caches the model list from LiteLLM's `/v1/models`
endpoint. Adding a new model to LiteLLM doesn't automatically refresh the
cache in the running Hermes instance.

**Fix:**

1. **Run `hermes model` in the pod** — this queries `/v1/models` and should
   refresh the cache:
   ```bash
   kubectl exec -it -n hermes-agent deployment/hermes-agent -- hermes model
   ```

2. **If that doesn't work, force a cache refresh directly:**
   ```bash
   kubectl exec -n hermes-agent deployment/hermes-agent -- /opt/hermes/.venv/bin/python -c "from hermes_cli.model_switch import list_authenticated_providers; list_authenticated_providers()"
   ```
   This calls the same function `hermes model` uses internally but bypasses
   the interactive picker. No need to select anything — it just refreshes
   the model list from LiteLLM.

3. **If neither works, restart the gateway:**
   ```bash
   kubectl rollout restart deployment/hermes-agent -n hermes-agent
   ```

### SSH to sandbox fails

**Symptoms:** Connection refused, connection timeout, or "Host key verification
failed" when the agent connects to the sandbox over SSH.

**Common causes:**

1. **Wrong host or port** — SSH to the sandbox is pod-to-pod inside the
   cluster: the agent connects to `hermes-sandbox.hermes-agent.svc.cluster.local`
   (alias `hermes-sandbox`) on port **22** — the `hermes-sandbox` Service maps
   22 to containerPort **2222**, where sshd listens per the mounted
   `hermes-sandbox-sshd-config` ConfigMap. There is no SSH route to the
   sandbox from outside the cluster at all — nothing listens on the public
   host. The client config (`configmap-hermes-agent-ssh-config.yaml`) already
   encodes host, port, user, and key:
   ```bash
   kubectl exec -it -n hermes-agent deployment/hermes-agent -- ssh hermes-sandbox echo "SSH OK"
   ```

2. **Host key mismatch** — if the sandbox pod was rebuilt, its host key
   changed. The known_hosts entry is keyed by the service hostname (default
   port, so no `[host]:port` suffix). The agent's known_hosts is a read-only
   ConfigMap mount, so `ssh-keygen -R` inside the pod can't rewrite it — the
   durable fix is regenerating the entry in
   `configmap-hermes-agent-known-hosts.yaml` and restarting the agent
   Deployment (subPath ConfigMap mounts don't auto-update):
   ```bash
   ssh-keygen -R hermes-sandbox.hermes-agent.svc.cluster.local
   ```

3. **NetworkPolicy blocking SSH** — verify the sandbox NetworkPolicy allows
   ingress on port 2222 (from the agent pod only):
   ```bash
   kubectl get networkpolicy -n hermes-agent
   kubectl describe networkpolicy -n hermes-agent
   ```

4. **Key permissions** — verify the SSH key has correct permissions:
   ```bash
   kubectl exec -n hermes-agent deployment/hermes-agent -- ls -la /opt/data/.ssh/
   ```

5. **sshd not running** — check the sandbox container logs:
   ```bash
   kubectl logs -n hermes-agent deployment/hermes-agent-sandbox
   ```

### Sandbox can't reach internet

```bash
# Check NetworkPolicy egress rules
kubectl describe networkpolicy hermes-sandbox -n hermes-agent

# Test DNS resolution
kubectl exec -n hermes-agent deployment/hermes-agent-sandbox -- nslookup google.com

# Test external connectivity
kubectl exec -n hermes-agent deployment/hermes-agent-sandbox -- curl -s https://httpbin.org/ip
```

### seccomp blocking sshd sessions

If sshd sessions fail immediately after connection (chroot error in container logs), the sandbox pod may need `seccompProfile.type: Unconfined`. Test SSH connectivity first — the startup probe (TCP socket on 2222) may pass even if sessions fail.
