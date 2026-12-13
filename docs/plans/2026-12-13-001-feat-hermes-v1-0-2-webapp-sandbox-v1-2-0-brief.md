---
title: "feat: Upgrade hermes-agent to v1.0.2 (image v3.0.0) + Webapp, sandbox to v1.2.0"
type: feat
date: 2026-12-13
origin: Taegost/hermes-agent#4 (upgrade report, merged) + Taegost/hermes-sandbox#4 (merged) — processed by the Hermes agent 2026-12-13
status: brief
brief_note: |
  Implementation brief only — NO manifest changes on this branch. A separate
  Claude Code session writes the plan and implements. Decisions A–D below are
  open and gate the plan. Everything under "Verified facts" was read at the
  pinned tag or live API on 2026-12-13; re-check the two "at PR open" lines
  before merging.
---

# Brief: Upgrade hermes-agent to v1.0.2 (image v3.0.0) + Webapp, sandbox to v1.2.0

## Summary

Upgrade `apps/hermes-agent` onto the two freshly published images and adopt the Hermes **Webapp** (port 9120) as a second web surface beside the deprecated dashboard.

| Image | Current | Target | Status at brief time (2026-12-13 ~22:00Z) |
|---|---|---|---|
| `taegost/hermes-agent` | `:v2` (mutable; running build `v2.1.0` = Hermes **v0.23.4**) | `:v3.0.0` (= Hermes **v1.0.2**) | **Published.** Wrapper PR Taegost/hermes-agent#4 merged 16:44Z, tag `v3.0.0` → CI success, Docker Hub digest `sha256:d6dc370ce379…`. The `v2` tag was NOT moved (still the v2.1.0 build). |
| `taegost/hermes-sandbox` | `:v1` (mutable; running build `v1.1.1` = Python 3.13.18 / Node 22) | `:v1.2.0` (Python 3.14.11 / Node 26.15.0 / Debian 13 trixie) | **CI in progress** at brief time. Sandbox PR Taegost/hermes-sandbox#4 merged 21:38Z, tag `v1.2.0` pushed, build running. Confirm `docker manifest inspect taegost/hermes-sandbox:v1.2.0` succeeds before merge. The `v1` tag moves when that build lands. |

Base: `main` @ `21fc23f`.

## Inputs

- **Upgrade report** (the HERMES UPGRADE SUMMARY block): Taegost/hermes-agent#4 PR body. Its three Honcho lines read "none in-image" — carry them as UNKNOWN until the post-swap smoke test fills them.
- **Agent processing of that report** — findings 1–10 with file-level citations, below. Scratch copy on the agent PVC: `/opt/data/scratch/pr4-processing-20261213.md`.
- **Upstream v1.0.2 docs/source** were read at the pinned tag. Local copies on the agent PVC under `/opt/data/tmp/pr4-process/` (disposable): `webapp-auth.md`, `web-dashboard.md`, `docker.md`, `desktop.md`, `configuration.mdx`, `cli-commands.md`, `environment-variables.md`, release notes v1.0.0–v1.0.3, `gateway/webapp_listener.py`, `gateway/run_runtime_listener.py`, `plugins/dashboard_auth/self_hosted/__init__.py`, `docker/s6-rc.d/dashboard/{run,finish}`, `docker/main-wrapper.sh`, `hermes_cli/service_manager.py`, both repos' CI workflows.

## Verified facts (read, not inferred)

### Agent image — what v1.0.2 changes for THIS deployment

- **Webapp** = Hermes Desktop in a browser, served by the gateway on **9120** when `config.yaml` has `webapp.enabled: true`. Config lives in `/opt/data/config.yaml` on the PVC, read **only at gateway start** (not hot-reloaded). `hermes webapp --status` reports state (`off` / `starting` / `serving` / `unavailable` + reason).
- **Sign-in gate**: a non-loopback `webapp.host` requires a registered provider or the listener **fails closed** — the gateway logs `Webapp unavailable: …`, falls back to its private listener, and keeps serving native clients (Telegram/Desktop). The Webapp being off does NOT take the gateway down (`gateway/run_runtime_listener.py` L179-203).
- **The existing OIDC env vars already satisfy the gate.** `plugins/dashboard_auth/self_hosted/__init__.py` L302-310: the `self_hosted` provider registers whenever `HERMES_DASHBOARD_OIDC_ISSUER` + `_CLIENT_ID` are set (env wins over config; no `dashboard.oauth.provider` switch). The Deployment already injects both plus `_SCOPES`. Username/password and OIDC settings are **shared** between the deprecated dashboard and the Webapp (`docker.md` "Next to the legacy dashboard").
- **`webapp.public_url` is required behind Traefik.** The Webapp reads **neither** `HERMES_DASHBOARD_PUBLIC_URL` nor `dashboard.public_url` (`environment-variables.md` row for `HERMES_DASHBOARD_PUBLIC_URL`; `docker.md` "Moving a dashboard backend to the gateway"). Unset → callback built from the container's own view → `redirect_uri` mismatch with Authentik. This reproduces `docs/solutions/integration-issues/hermes-agent-oidc-configuration.md` exactly.
- **`dashboard.trusted_proxies` is required behind Traefik.** The Webapp accepts `X-Forwarded-Proto`/`X-Forwarded-For` only from loopback + this list; without it `Secure` cookies drop. Hermes rejects `*`, `0.0.0.0/0`, `::/0`. "Already applies to the Webapp" per `docker.md`.
- **`HERMES_DASHBOARD=1` still launches the deprecated dashboard on v1.0.2.** `docker/s6-rc.d/dashboard/run` L24-32 gate on that flag, then `hermes dashboard --host 0.0.0.0 --port 9119 --no-open --external-supervisor` as user `hermes`. `finish` parks the slot (exit 125) only on exit 78 (auth-gate refusal) or when the flag is unset. So this deployment gets **two** HTTP surfaces on v1.0.2 — the intended fallback.
- **`dashboard.sessions` defaults to `gateway`** on v1.0.0+. Dashboard chats run in the gateway and survive a dashboard restart. Rollback lever: `dashboard.sessions: legacy`.
- **Config-schema migration runs on first boot** against `/opt/data/config.yaml` and `.env`, writing timestamped backups next to them. `HERMES_SKIP_CONFIG_MIGRATION=1` defers it (`docker.md` "Upgrading").
- **Default catalog plugins auto-enable** on install / `hermes update` / profile create; a removed plugin stays removed (v1.0.0 #154858, #161310, #165323). Hermes Mobile installs on every profile, idle until a phone is paired.
- **`hermes gateway migrate --backends`** exits **6** in a container by design and prints hand steps (`docker.md`; `web-dashboard.md` exit-code table). Not a planning oracle.
- **s6 layout unchanged** from v2.1.0: `/init` as PID 1, `main-hermes` (sleep), `dashboard`, `profile-gateways` (nested s6-svscan as `hermes` over `/run/hermes-service`). Root bootstrap + capability set in the current Deployment remains valid.
- **Honcho**: v1.0.0 #157478/#157837 fixed the memory-plugin import-move load failure (OpenViking, Honcho, Holographic). Deployment-side effect only; still verify post-swap.

### Sandbox image — what v1.2.0 changes for THIS deployment

- Base `nikolaik/python-nodejs:python3.14-nodejs26@sha256:5674f96c…`; measured in the built image: **Python 3.14.11, Node v26.15.0, npm 11.21.3, Debian 13**, Claude Code 2.1.346 (unpinned, latest at build). Entrypoint unchanged.
- **The image ships no `sshd_config`; sshd runs package defaults on port 22.** `EXPOSE 22`. The PR deliberately moved all sshd configuration to "deployment-managed".
- **This repo already does exactly that.** `configmap-hermes-sandbox-sshd-config.yaml` is subPath-mounted over `/etc/ssh/sshd_config` (sync-wave -1) with `Port 2222`, `PermitRootLogin no`, `AllowUsers hermes`, `PubkeyAuthentication yes`, `AcceptEnv *`. It is the runtime source of truth and overrides whatever the image does.
- **Therefore the only sandbox manifest change is the image tag.** Container port 2222, Service `22 → 2222`, agent ssh config `Port 22`, probes on 2222 — all stay.
- **One doc bug to fix while there:** `apps/hermes-agent/README.md` "SSH to sandbox fails" says *"the Hermes sandbox SSH runs on port 2222 … Always specify `-p 2222`"* and `ssh -p 2222 user@hermes.taegost.com`. Wrong today — the Service exposes **22**, the agent connects on 22, and 2222 is the container-internal port only.

### Image-tag mechanics

- Both repos' CI (shared `Taegost/shared-workflows/docker-build-push.yml@v2.0.0`) publishes on **git tag push** (semver, v-prefixed and unprefixed forms + major/minor moving tags), weekly schedule, and PR builds. A PR merge alone publishes nothing.
- Both Deployments use `imagePullPolicy: Always` on a mutable tag, so **the image-field change in this PR is the cutover** — ArgoCD (automated sync, selfHeal, prune) rolls it on merge. Strategy `Recreate` on both.

## Findings → consequences

| # | Finding | Severity | Bites at |
|---|---|---|---|
| 1 | Mutable tag + `Always`: cutover = this PR's merge via ArgoCD. `v2` did not move, so nothing rolls early. | HIGH (planned) | Merge |
| 2 | **Do NOT run `hermes webapp password`.** OIDC env already registers `self_hosted`. A password adds a second, weaker provider. | HIGH | Post-roll enablement |
| 3 | `webapp.public_url` + `dashboard.trusted_proxies` missing from the report; both required behind Traefik. | HIGH | Post-roll enablement |
| 4 | 9120 absent from Service / NetworkPolicy / containerPorts. | HIGH | This PR's manifests |
| 5 | `HERMES_DASHBOARD=1` → dashboard keeps running beside the Webapp (fallback, intended). | MEDIUM | Expectation |
| 6 | `dashboard.sessions` → `gateway`; `legacy` is the rollback lever. | LOW | Rollback |
| 7 | Default plugins auto-enable; snapshot before, disposition after. | MEDIUM | Post-swap audit |
| 8 | `gateway migrate --backends` exits 6 in-container by design. | LOW | Feasibility gate |
| 9 | First-boot config migration mutates `config.yaml`; copy it first. | MEDIUM | Rollback horizon |
| 10 | Sandbox v1.2.0 needs only the tag change; verify sshd honours the mounted ConfigMap after roll. | INFO | Sandbox roll |

## Open decisions (owner: Mike — gate the plan)

- **A. Webapp hostname.**
  (1) New subdomain (e.g. `hermes-web.taegost.com`): clean fallback window; needs a `Certificate` + a second Authentik Redirect URI `https://<host>/auth/callback`. **Recommended** — the report's own feasibility gate wants a live fallback.
  (2) Take over `hermes.taegost.com`: no new cert, existing Authentik URI already matches; the dashboard URL changes meaning and the fallback needs a different host/path.
- **B. Dashboard slot.** Keep `HERMES_DASHBOARD=1` through the feasibility window (**recommended**) or drop it on this roll.
- **C. `dashboard.trusted_proxies` value.** The Traefik pods' IPs/CIDR as seen by the hermes-agent pod. Not readable from the agent sandbox — supply `kubectl get pods -n traefik -o wide` or the node pod-cidr. Exact IPs or a small subnet only.
- **D. Sandbox pin form.** `v1.2.0` (**recommended** — matches the wrapper's explicit-pin convention) or keep mutable `v1`. If immutable, the `imagePullPolicy` comment ("v1 tag is mutable") must change; same for the agent Deployment's `v2` comment.

## Suggested implementation order (for the implementing session)

1. **Pre-swap snapshot (before merge; needs kubectl; ~1 min)**
   ```bash
   kubectl exec -n hermes-agent deployment/hermes-agent -- cp /opt/data/config.yaml /opt/data/config.yaml.pre-v1.0.2
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes plugins list > /opt/data/scratch/plugins-pre-v1.0.2.txt
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes --version    # expect v0.23.4
   ```
   A Longhorn snapshot of `hermes-agent-data` is stronger if available.
2. **Confirm both images pull**: `docker manifest inspect taegost/hermes-agent:v3.0.0` and `…hermes-sandbox:v1.2.0`.
3. **Manifests (`apps/hermes-agent/`)**
   - `deployment-hermes-agent.yaml` — `image: taegost/hermes-agent:v3.0.0`; fix the stale `imagePullPolicy` comment; add `containerPort: 9120` (`name: webapp`). **Keep `HERMES_DASHBOARD=1` and the entire OIDC env block as-is** (they power the Webapp's sign-in).
   - `deployment-hermes-sandbox.yaml` — `image: taegost/hermes-sandbox:v1.2.0` (per D); fix its comment.
   - `service-hermes-agent.yaml` — add `webapp` 9120 → 9120.
   - `networkpolicy-hermes-agent.yaml` — add TCP 9120 to the existing Traefik ingress rule.
   - `ingressroute-hermes-agent.yaml` + `certificate-hermes-agent.yaml` — per A. Traefik evaluates rules in order; a new `Host()` rule is independent of the existing path rules. If A(2), the `/api/v1`, `/api/jobs` → 8642 and `/api` → 9119 rules must keep precedence over any Webapp path rule.
   - `README.md` — ports table (9120 row), routing table, env/config table (`webapp.enabled/host/port/public_url`, `dashboard.trusted_proxies`), v2→v3 upgrade notes, fix the `-p 2222` doc bug.
4. **Merge → ArgoCD rolls both Deployments.** No `rollout restart` needed. `kubectl rollout status deployment/hermes-agent -n hermes-agent` and `…/hermes-agent-sandbox`.
5. **Webapp enablement — runtime only, in the agent container, after the roll is healthy**
   ```bash
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes config set webapp.enabled true
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes config set webapp.host 0.0.0.0
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes config set webapp.port 9120
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes config set webapp.public_url https://<webapp-host>          # decision A
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes config set dashboard.trusted_proxies '["<traefik-cidr>"]'   # decision C — verify the exact list form with `hermes config get dashboard.trusted_proxies` first
   kubectl exec -n hermes-agent deployment/hermes-agent -- hermes gateway restart
   sleep 5; kubectl exec -n hermes-agent deployment/hermes-agent -- hermes webapp --status
   ```
   Expected: `state: serving`, self-hosted OIDC provider listed. "Gateway is not running" right after restart is normal — wait 5 s, retry. **No `hermes webapp password`.** If the OIDC provider does not appear, diagnose the `HERMES_DASHBOARD_OIDC_*` env first; a password is a deliberate downgrade, not a default.
6. **Authentik (Mike, ~2 min)** — A(1): add `https://<webapp-host>/auth/callback` as a second Redirect URI on the existing `hermes-agent` provider (Public client + PKCE unchanged). A(2): nothing.
7. **Smoke (Hermes agent, `devops/post-update-smoke-test`, ~15 min)** — paste the wrapper's summary block + decisions A–D. Phase −1 appends the LOG LINE to `/opt/data/UPGRADE-LOG.md`:
   `2026-12-13 | taegost/hermes-agent:v3.0.0 | UNKNOWN | v0.23.4→v1.0.2 Olympus: dashboard/serve deprecated, sessions→gateway; Webapp on 9120; sandbox v1.2.0 py3.14/node26`
   Regression watchlist: (a) 9119 dashboard still serves; (b) `webapp --status` = serving with `self_hosted`; (c) plugin-list diff vs step 1, every new default gets keep/disable; (d) sandbox SSH from the agent on port 22 with the mounted config honoured; (e) Honcho still primary (three Honcho lines were UNKNOWN in the report).
8. **Feasibility gate → retire the dashboard fallback** only after a full validation window with no returns to 9119. Follow-up PR: remove `HERMES_DASHBOARD=1` + the 9119 port/netpol/route rows.

## Rollback

- **Agent**: revert the image line to `taegost/hermes-agent:v2` (verified still the v2.1.0 build at brief time) and restore `/opt/data/config.yaml` from the step-1 copy. Data-loss horizon = step-1 timestamp. `dashboard.sessions: legacy` is a softer lever for chat-behaviour regressions only.
- **Sandbox**: revert to `taegost/hermes-sandbox:v1` (verified still the v1.1.1 build at brief time; it moves when the v1.2.0 build lands — pin `v1.1.1` if the rollback must be exact). Independent of the agent rollback.
- **Webapp only**: `hermes config set webapp.enabled false && hermes gateway restart`. The 9120 plumbing can stay in the manifests harmlessly.

## Out of scope (tracked)

- Five report-contract corrections to the wrapper's PR #4 body (DEPLOYMENT field says "Docker, not k8s"; password-first order; missing `public_url`/`trusted_proxies`; missing 9120-manifests line; missing `dashboard.sessions: legacy` lever). Separate comment on that PR or a wrapper-repo doc change. Not a blocker.
- Upstream v1.0.3+ (paging fix, 372-PR rollup) — deferred by the wrapper for field exposure; next bump.
- Hermes Mobile keep/disable — post-swap, step 7(c).
