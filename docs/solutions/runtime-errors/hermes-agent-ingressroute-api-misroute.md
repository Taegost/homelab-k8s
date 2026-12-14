---
title: "Hermes Agent IngressRoute misrouted /api/* to API server instead of dashboard"
date: 2026-06-23
category: runtime-errors
module: hermes-agent
problem_type: runtime_error
component: traefik
symptoms:
  - "Dashboard SPA /api/* calls return 401 Unauthorized or 403 Forbidden"
  - "Chat tab shows 403 on /api/auth/ws-ticket then 401 Invalid API key"
  - "Config and Keys tabs never load (spinner forever)"
  - "Gateway logs flooded with 'API server rejected invalid API key'"
  - "Hermes Desktop cannot connect to remote gateway"
root_cause: config_error
resolution_type: config_change
severity: high
tags: [hermes-agent, traefik, ingressroute, path-routing, oidc, dashboard, api-server]
---

# Hermes Agent IngressRoute misrouted /api/* to API server instead of dashboard

> **2026-12-13 update:** The v1.0.2 Webapp cutover changed the public-host
> routing — the catch-all and `/api` on `hermes.taegost.com` now target the
> **Webapp backend (9120)**, `/v1` was added for the API server, and the
> dashboard moved to its own internal-only host
> (`hermes-dashboard.taegost.com`, single catch-all → 9119). See
> ["Current routing (post-cutover)"](#current-routing-post-cutover) below for
> the routing authority. The 2026-06 incident narrative is preserved; the
> frontmatter date is the incident date.

## Problem

The hermes-agent IngressRoute sent all `/api/*` traffic to port 8642 (the
OpenAI-compatible API server), but the dashboard SPA on port 9119 makes its
own `/api/*` calls (sessions, auth/ws-ticket, config, keys) that are
authenticated via OIDC session cookies — not the `API_SERVER_KEY` Bearer
token the API server expects. This broke the entire dashboard UI and prevented
Hermes Desktop from connecting.

## Symptoms

- Chat tab shows HTTP 403 on `/api/auth/ws-ticket`, then HTTP 401
  `{"error": {"message": "Invalid API key", "type": "invalid_request_error", "code": "invalid_api_key"}}`
- Config and Keys tabs never load (spinner forever)
- Gateway logs flooded with:
  `WARNING gateway.platforms.api_server: API server rejected invalid API key: remote='10.42.2.167' method='GET' path='/api/sessions?limit=50&offset=0&order=created'`
- All dashboard logs show `Error: 404: Not Found`
- Hermes Desktop shows "Could not connect to Hermes gateway" (GitHub #39365
  describes a misleading "OpenRouter API key missing" error from the same
  root cause)

## What Didn't Work

- GitHub issues #39365 and #38412 provided context on the two-server
  architecture and the misleading Desktop error message, but neither issue
  contained a specific IngressRoute fix.
- The unofficial Helm chart (ultraworkers/hermes-agent-helm-chart) confirmed
  the two-server architecture with ports 9119 and 8642, but uses a
  single-port model without the dashboard — it couldn't serve as a routing
  reference.
- Official Hermes docs don't document which `/api/*` paths belong to which
  server. Path ownership had to be determined empirically from gateway log
  output and the API server documentation.

## Solution

Split the single `/api` IngressRoute into three routes. More specific paths
are declared first so Traefik matches them before the catch-all `/api` prefix.

**Before:**

```yaml
routes:
  - match: Host(`hermes.taegost.com`) && PathPrefix(`/api`)
    services:
      - name: hermes-agent
        port: 8642        # everything /api/* went here
  - match: Host(`hermes.taegost.com`) && PathPrefix(`/webhooks`)
    services:
      - name: hermes-agent
        port: 8644
  - match: Host(`hermes.taegost.com`)
    services:
      - name: hermes-agent
        port: 9119
```

**After (2026-06 fix — historical):** (`apps/hermes-agent/ingressroute-hermes-agent.yaml`)

```yaml
routes:
  # API Server: OpenAI-compatible endpoints
  - match: Host(`hermes.taegost.com`) && PathPrefix(`/api/v1`)
    services:
      - name: hermes-agent
        port: 8642
  # API Server: Jobs API (programmatic access)
  - match: Host(`hermes.taegost.com`) && PathPrefix(`/api/jobs`)
    services:
      - name: hermes-agent
        port: 8642
  # Dashboard: internal API (sessions, auth, config, keys)
  - match: Host(`hermes.taegost.com`) && PathPrefix(`/api`)
    services:
      - name: hermes-agent
        port: 9119
  - match: Host(`hermes.taegost.com`) && PathPrefix(`/webhooks`)
    services:
      - name: hermes-agent
        port: 8644
  - match: Host(`hermes.taegost.com`)
    services:
      - name: hermes-agent
        port: 9119
```

**After (2026-12-13 Webapp cutover — current):** the public host now serves
the Webapp on the catch-all and `/api`, the `/v1` API-server gap is closed,
and the dashboard has its own host and route
(`apps/hermes-agent/ingressroute-hermes-dashboard.yaml`). Middleware and TLS
details omitted here — see the manifest files:

```yaml
# apps/hermes-agent/ingressroute-hermes-agent.yaml (public host,
# namespace hermes-agent, TLS hermes-taegost-com-tls)
routes:
  # API Server: OpenAI-compatible endpoints
  - match: Host(`hermes.taegost.com`) && PathPrefix(`/api/v1`)
    services: [{ name: hermes-agent, port: 8642 }]
  # API Server: Jobs API (programmatic access)
  - match: Host(`hermes.taegost.com`) && PathPrefix(`/api/jobs`)
    services: [{ name: hermes-agent, port: 8642 }]
  # API Server: OpenAI-compatible surface (added in the cutover —
  # previously /v1/* fell into the catch-all and 404'd)
  - match: Host(`hermes.taegost.com`) && PathPrefix(`/v1`)
    services: [{ name: hermes-agent, port: 8642 }]
  # Webapp: same-origin API surface (after the /api/v1 + /api/jobs carve-outs)
  - match: Host(`hermes.taegost.com`) && PathPrefix(`/api`)
    services: [{ name: hermes-agent, port: 9120 }]
  # Webhook adapter — the only publicly reachable route
  - match: Host(`hermes.taegost.com`) && PathPrefix(`/webhooks`)
    services: [{ name: hermes-agent, port: 8644 }]
  # Webapp: SPA and everything else (sign-in gate: self-hosted OIDC)
  - match: Host(`hermes.taegost.com`)
    services: [{ name: hermes-agent, port: 9120 }]

# apps/hermes-agent/ingressroute-hermes-dashboard.yaml (namespace traefik,
# TLS wildcard-taegost-com-tls) — single route, no path splits needed:
routes:
  - match: Host(`hermes-dashboard.taegost.com`)
    services: [{ name: hermes-agent, namespace: hermes-agent, port: 9119 }]
```

## Why This Works

Hermes runs four separate HTTP servers in the same container (two at the time
of the original incident — the Webapp listener arrived in v1.0.2). This is
the port-ownership table to consult before writing any routing rule:

| Port | Server | Auth method | Endpoints |
|------|--------|-------------|-----------|
| 9120 | Webapp (Desktop-in-a-browser) | Webapp session (self-hosted OIDC sign-in gate) | SPA + same-origin `/api/status`, `/api/auth/me`, `/api/ws` |
| 9119 | Dashboard (DEPRECATED) | OIDC session cookies | `/api/sessions`, `/api/auth/ws-ticket`, `/api/config`, `/api/keys`, SPA — served only on `hermes-dashboard.taegost.com` since the 2026-12-13 cutover; no route on the public host targets 9119 |
| 8642 | API Server | `API_SERVER_KEY` Bearer token | `/v1/*`, `/api/v1/*`, `/api/jobs/*` |
| 8644 | Webhook | HMAC verification | `/webhooks/*` |

The original single `/api` route forwarded everything to port 8642. When the
browser-based dashboard SPA called `/api/sessions` or `/api/auth/ws-ticket`,
it sent OIDC cookies — not a Bearer token. The API server rejected these with
401/403.

By declaring `/api/v1` and `/api/jobs` as separate, more specific routes
first, Traefik matches them before the broader `/api` prefix. The remaining
`/api/*` paths (sessions, auth, config, keys) then reached port 9119 where
the dashboard server handled them with OIDC cookie authentication. (That was
the 2026-06 shape — post-cutover, `/api/*` on the public host belongs to the
Webapp backend on 9120, and the dashboard serves its own `/api` same-origin
on its own host; see Current routing below.)

This also fixed Hermes Desktop connectivity — at the time, Desktop connected
to the dashboard backend (9119) and used the same `/api/sessions` and
`/api/auth/ws-ticket` endpoints that were being misrouted. Post-cutover,
Desktop's remote backend is the **Webapp listener (9120)** per upstream's
remote-backend contract, which the public host's `/api` and catch-all routes
now serve.

## Current routing (post-cutover)

The authoritative route matrix since the 2026-12-13 Webapp cutover (full
detail in `apps/hermes-agent/README.md` → IngressRoute Routing):

| Host | Path rule | Target port | Middleware | Auth |
|---|---|---|---|---|
| `hermes.taegost.com` | `/api/v1`, `/api/jobs`, `/v1` | 8642 API server | `default-whitelist` | Bearer `API_SERVER_KEY` |
| `hermes.taegost.com` | `/api` | 9120 Webapp backend (SPA same-origin calls) | `default-whitelist` | Webapp session |
| `hermes.taegost.com` | `/webhooks` | 8644 webhook adapter | `default-headers` | HMAC (public) |
| `hermes.taegost.com` | catch-all | 9120 Webapp | `default-whitelist` | Webapp sign-in gate |
| `hermes-dashboard.taegost.com` | catch-all (single route) | 9119 dashboard SPA + `/api` | `default-whitelist` | OIDC cookies |

Notes that keep this shape stable:

- Only `/webhooks` is publicly reachable; every other route on both hosts —
  the Webapp included — sits behind `default-whitelist` (internal subnets
  only). "Public host" means public DNS + cert, not public access.
- `hermes-dashboard.taegost.com` is internal-only by design: no aws-ddns
  entry (aws-ddns maintains public Route53 records for public-facing
  hostnames only) and no Certificate (the route rides the wildcard cert in
  the `traefik` namespace). Do not add either.
- Route order still matters: the specific prefixes (`/api/v1`, `/api/jobs`,
  `/v1`) precede `/api`, which precedes the catch-all, on the public host.

## Prevention

- When deploying applications with multiple HTTP servers behind a single
  IngressRoute, document which URL paths belong to which server and which
  authentication mechanism each uses **before** writing routing rules.
- Test dashboard/UI functionality after any IngressRoute change — the browser
  sends different credentials (cookies) than programmatic clients (Bearer
  tokens).
- Add inline comments to IngressRoute files listing which server owns each
  path prefix and how it is authenticated.
- When investigating "Invalid API key" errors on a dashboard, check whether
  the request is being routed to the wrong port/server before assuming the key
  itself is wrong — the misleading error message is a known issue (GitHub
  #39365).
- When a cutover retargets routes, update this postmortem's "current" state
  and the README in the same PR — between 2026-06 and 2026-12 the After-YAML
  above was the stale routing authority, and future troubleshooting following
  it would have "corrected" the live shape back to the old one.

## Related Docs

- [Hermes Agent OIDC authentication failures](../integration-issues/hermes-agent-oidc-configuration.md)
  — same symptom family (401/403 on dashboard) but different root cause
  (OIDC config vs. IngressRoute port routing). Check both when debugging
  dashboard auth errors.
