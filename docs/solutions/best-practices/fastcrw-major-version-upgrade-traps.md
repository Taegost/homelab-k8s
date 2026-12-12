---
title: "fastCRW stack major-version upgrade: LightPanda 1.x traps, fastCRW 0.55 knobs, Traefik 39 timeouts, MCP endpoint bounding"
module: fastcrw
date: 2026-12-11
problem_type: best_practice
component: tooling
severity: high
track: knowledge
applies_when:
  - "Upgrading the LightPanda image to 1.x and pinning Kubernetes args — the image's tini ENTRYPOINT means args replace the image CMD, so args must begin with the binary path /bin/lightpanda or the container fails to start (naive args: [serve, ...] breaks)"
  - "Pointing renderer.lightpanda.ws_url at LightPanda 1.x — CDP answers only when the Host header is an IP literal, localhost:*, or the --advertise-host value, so the flag must equal the ws_url host (lightpanda.fastcrw.svc.cluster.local) or the tier silently degrades to Chrome-Stealth with no error"
  - 'Tuning fastCRW 0.55.0 render-pool knobs under chrome_backend="browserless" — reserved_interactive_renders is a hard Postgres superuser_reserved_connections-style partition (upstream reserved_sem.rs) that only attaches for the vanilla backend; under browserless it is inert (maybe_with_pool() warns and the legacy path runs)'
  - "Setting timeouts in Traefik chart 39.0.8 — the nesting is ports.<name>.transport.respondingTimeouts.{readTimeout,writeTimeout}: readTimeout: 320s is the fastCRW cap plus chart-default-drift insurance (KTD6.D1 false premise caught in plan review), and writeTimeout: 0 — Traefik v3's UNLIMITED default — is the correct state, because a finite writeTimeout severs streaming responses like ntfy SSE at the deadline (write pin removed 2026-12-12, KTD5 of the ntfy/apprise plan)"
  - "Exposing fastCRW 0.55.0's MCP endpoint (POST /mcp, protocol 2025-06-18) — hide inapplicable tools via [mcp] hide_extract_without_llm, expect text fields truncated to ~15000 chars by default, and remember screenshots are never bounded while every text result doubles as structuredContent"
resolution_type: dependency_update
tags:
  - fastcrw
  - lightpanda
  - major-upgrade
  - tini-entrypoint
  - cdp-host-header
  - reserved-connections
  - traefik
  - mcp
---

# fastCRW stack major upgrade 0.20.0 → 0.55.0 — five upgrade traps + the process that caught them

Companion doc to [fastcrw-multi-service-deployment-pattern.md](../conventions/fastcrw-multi-service-deployment-pattern.md)
(deployment conventions) and [docs/fastcrw-mcp.md](../../../docs/fastcrw-mcp.md) (MCP endpoint reference).
Tracking issue: [#101](https://github.com/Taegost/homelab-k8s/issues/101).

## Context

The fastCRW deployment (`apps/fastcrw/`) had run `ghcr.io/us/crw:0.20.0` since 2026-07-01. Sixty-seven releases later, the pinned registry path no longer resolves — upstream renamed the org `us` → `fastcrw` between v0.36.0 and v0.37.0, and the old namespace survives only as a best-effort `continue-on-error` mirror in their release workflow. The running pod survived on node image cache plus `IfNotPresent`; any node drain would land in ImagePullBackOff. Alongside the engine bump, LightPanda had to move 0.3.3 → 1.0.4 (the engine targets 1.x since v0.45.0, and 0.3.3 is untested against 0.55.0), Traefik's websecure entrypoint needed explicit `respondingTimeouts`, and the MCP endpoint (`POST /mcp`) — which already existed at 0.20.0 but shipped no output bounding and zero repo documentation — got surfaced and trimmed to the tool list that actually works on self-host.

The upgrade landed as one PR on `feat/fastcrw-upgrade-mcp` (commits `fe0e5ed`, `e00951e`, `a414649`), planned in `docs/plans/2026-12-10-001-feat-fastcrw-upgrade-mcp-plan.md` (Issue #101), and passed a multi-agent verification in round 2.

**The process pattern that carried it (briefly):**

1. **Single-jump upgrade, validated by a config-surface diff.** All 67 release notes were reviewed for staged-upgrade or migration requirements (none found — the deployment is stateless), then the ConfigMap surface was diffed against upstream's `config.docker.toml` at both tags. Every in-use key survived with identical semantics; the only behavioral deltas were error-response shape (`error_code` → `errorCode`, v0.21.0), a tighter error taxonomy, CORS defaulting off, and admin/metrics routes now requiring auth. Plan record: KTD2.
2. **Image Dockerfile audits per repo rules.** `.claude/skills/homelab-image-audit/audit.sh` ran per image before any securityContext was written — never copied from another app. Results recorded in `docs/solutions/conventions/fastcrw-multi-service-deployment-pattern.md`: fastcrw 0.55.0 is `debian:bookworm-slim`, no USER, `EXPOSE 3000`; LightPanda 1.0.4 is `debian:stable-slim`, no USER, binary `/bin/lightpanda`, **tini ENTRYPOINT**. Both keep the manifest-enforced posture (UID 1000, cap drop ALL, read-only rootfs) — unchanged from 0.20.0/0.3.3.
3. **Execution-time source reading to resolve plan unknowns.** KTD4.D2 deliberately shipped `reserved_interactive_renders = 3` with its soft-vs-hard semantics "explicitly unresolved"; execution read the upstream renderer source (`lib.rs`, `reserved_sem.rs`) and settled it — hard partition, Postgres `superuser_reserved_connections` model — and in doing so surfaced a second, bigger unknown (the whole pool is inert under our backend; Trap 3 below). The plan's "we will check" became "we checked, and the check found more than the plan asked".
4. **A verification loop that catches false premises, not just typos.** Round 1 (3 of 4 verifiers) flagged the Traefik timeout comment for carrying a premise the plan itself had overturned in KTD6.D1 → fixed in `e00951e`. Round 2 caught that the Hermes registration snippet interpolated `FASTCRW_API_KEY` when Hermes actually receives `FIRECRAWL_API_KEY` — an unset-variable reference that would have sent an empty Bearer header → fixed in `a414649`.

## Guidance

### Trap 1: tini ENTRYPOINT arg mechanics — Kubernetes `args` replace CMD only

`lightpanda/browser:1.0.4` has ENTRYPOINT `["/usr/bin/tini","--"]` and CMD `["/bin/lightpanda","serve",...]`. Kubernetes `spec.containers[].args` replaces **CMD only** — the args are appended to the image's ENTRYPOINT. A naive port of the CLI invocation (`args: [serve, --host, ...]`) makes tini try to exec a binary literally named `serve` → immediate container start failure.

The Deployment's args must therefore start with the binary path — `apps/fastcrw/deployment-lightpanda.yaml`:

```yaml
          args:
            # ENTRYPOINT is tini (--), so args replace the image CMD and must
            # start with the binary. Keep tini as PID 1: it installs the
            # SIGTERM handler LightPanda lacks, so kubectl rollout restarts
            # don't hang.
            - /bin/lightpanda
            - serve
            - --host
            - 0.0.0.0
            - --port
            - "9222"
            - --advertise-host
            - lightpanda.fastcrw.svc.cluster.local
            - --block-private-networks
```

The 0.3.3 baseline needed none of this — that image ran bare defaults with no `args` block at all, so the upgrade converts "no args" into "args restate the entire CMD". Keep tini as PID 1: LightPanda lacks its own SIGTERM handler, and tini's is what makes `kubectl rollout restart` exit promptly instead of hanging on the grace period. (Also note 1.0.4's header comment in the same file: `debian:stable-slim`, no USER, binary `/bin/lightpanda`, tini ENTRYPOINT — the audit facts a future version bump should re-verify.)

**Cost of getting it wrong:** loud (CrashLoopBackOff / exec failure), but only if you look at the pod — the ArgoCD app will still show a healthy sync.

### Trap 2: LightPanda 1.x Host-header contract — `--advertise-host` must equal the ws_url host

LightPanda 1.x answers CDP only when the request's Host header is an IP literal, `localhost:*`, or the exact `--advertise-host` value. Since fastCRW connects through a Service FQDN, the advertised host must equal the host embedded in the renderer's `ws_url`. The two files are a pair — rename one, break the other:

`apps/fastcrw/deployment-lightpanda.yaml`:

```yaml
            # 1.x answers CDP only when the Host header is an IP literal,
            # localhost:*, or the --advertise-host value. Must equal the host
            # in renderer.lightpanda.ws_url (configmap-fastcrw-config.yaml):
            # lightpanda.fastcrw.svc.cluster.local. A ClusterIP service FQDN
            # Host header would otherwise be rejected as an unknown host.
            - --advertise-host
            - lightpanda.fastcrw.svc.cluster.local
```

`apps/fastcrw/configmap-fastcrw-config.yaml`:

```toml
    [renderer.lightpanda]
    ws_url = "ws://lightpanda.fastcrw.svc.cluster.local:9222/"
```

**Cost of getting it wrong: silent.** There is no hard error — the render ladder simply falls through to Chrome-Stealth (browserless chromium), so every JS-heavy page pays for the heavyweight browser tier and nothing in the logs screams. The verification hook is the plan's U5/AE4 check: scrape a JS-rendered page and confirm the escalation logs stop at the LightPanda tier, plus `curl http://lightpanda.fastcrw.svc.cluster.local:9222/json/version` answering the Service-name Host header — run from the fastcrw pod via `kubectl exec` (the namespace NetworkPolicy blocks a generic debug pod; plan U5.D1).

### Trap 3: config knob inertness — read upstream source before trusting a knob to do anything

`reserved_interactive_renders = 3` was adopted under two upstream facts the plan didn't know until execution read the source:

1. **The reserve is a hard partition** (upstream `reserved_sem.rs`, the Postgres `superuser_reserved_connections` model): batch renderers (`crw_crawl`/`crw_map`) can hold at most `size − reserved` permits, so ≥ 3 of the 4 slots stay reachable by interactive calls. Not a soft priority where idle reserved slots serve batch.
2. **But the whole `chrome_context_pool` only attaches when `chrome_backend = "vanilla"`** — ours is `"browserless"` (Chrome-Stealth via `ws_url`), so upstream's `maybe_with_pool()` logs a WARN and falls back to the legacy path. The knob is **inert today**: it documents intent and auto-activates if the backend ever flips to vanilla.

Both facts are recorded in the knob's comment in `apps/fastcrw/configmap-fastcrw-config.yaml`:

```toml
    [renderer.chrome_pool]
    size = 4
    # Reserve 3 of 4 pool slots for interactive crw_scrape calls. Semantics are
    # a HARD partition (Postgres superuser_reserved_connections model, per
    # upstream reserved_sem.rs): batch renderers (crw_crawl/crw_map) can hold at
    # most size - reserved permits, so >= 3 slots stay reachable by interactive
    # calls. INERT today: chrome_context_pool only attaches when chrome_backend
    # = "vanilla" (ours is "browserless" — chrome-stealth via ws_url), where
    # upstream maybe_with_pool() logs a WARN and falls back to the legacy path.
    # The value documents intent and activates automatically if the backend
    # ever flips to vanilla.
    reserved_interactive_renders = 3
```

The sibling comment on `chrome_context_pool_enabled = true` (same file) pre-empts the alarm the startup WARN will otherwise cause:

```toml
    # Startup logs WARN "chrome_context_pool_enabled = true but chrome_backend =
    # browserless" — EXPECTED and benign. The context pool only attaches for the
    # "vanilla" backend; browserless runs the legacy path.
```

**Lesson:** a knob's mere presence in the config schema says nothing about whether it changes runtime behavior — activation can be gated on a *different* setting. Read the upstream source (here: renderer `lib.rs` / `reserved_sem.rs`) to verify a knob's activation conditions before assuming it does anything. The plan-level check (KTD4.D2) asked one question (soft vs hard) and the source reading answered it *plus* found the inertness the plan hadn't suspected.

### Trap 4: Traefik `respondingTimeouts` — a cap plus drift insurance, not a fix

Two independent facts, both easy to get wrong:

**Nesting.** On chart 39.0.8 (pinned in `apps/manifests/traefik.yaml`), the values path is `ports.websecure.transport.respondingTimeouts` — `apps/traefik/values.yaml`:

```yaml
  websecure:
    # ...
    transport:
      respondingTimeouts:
        readTimeout: 320s
        writeTimeout: 0
```

(The placement has moved across chart majors — the plan's U3 explicitly says to verify the nesting against the installed chart version before writing.)

**Framing.** Traefik v3's **default `writeTimeout` is unlimited** — nothing was killing long scrapes at the proxy before the original change. The 2026-12-11 pin set **both** knobs to 320 s: that was (a) a **cap** on every websecure route (entrypoint-level is the only scope Traefik offers — no per-route `respondingTimeouts`, so public unauthenticated routes like the WordPress sites and authentik tightened from unlimited to 320 s), and (b) **chart-default drift insurance** sized just above fastCRW's ~305 s server-side ceiling (the engine 504s after that, with `auto_extend_deadline_for_ladder`). It was *not* a fix for proxy-killed scrapes, because there were none. On 2026-12-12 the ntfy/apprise work (KTD5 of `docs/plans/2026-12-11-001-feat-ntfy-apprise-notification-hub-plan.md`) reverted the write side to `writeTimeout: 0`: a finite `writeTimeout` severs streaming responses — ntfy's SSE live-streams died at the 320 s deadline — so the write pin traded stream survival for drift insurance the read pin already carries. **`writeTimeout: 0` is the correct state; a future "fix" that re-pins it to 320 s (or any duration) silently re-breaks every ntfy SSE stream.** Long scrapes stay bounded regardless: fastCRW self-terminates at ~305 s and the proxy forwards its 504, so no uncapped hang is created.

A first-draft comment claimed "Traefik default 60 s read timeout kills long MCP/REST scrapes with a gateway timeout" — wrong twice over: the unlimited default belongs to `writeTimeout` (readTimeout's 60 s default only bounds reading the request body, which completes in milliseconds), and nothing cut long scrapes. Verification round 1 (3 of 4 verifiers) caught the comment carrying the premise KTD6.D1 had already overturned, and `e00951e` rewrote it to the comment below (live from `e00951e` until 2026-12-12, when the ntfy/apprise change re-pinned `writeTimeout` to `0` — the current block in `apps/traefik/values.yaml` carries the same rationales plus the streaming one):

```yaml
      respondingTimeouts:
        # fastCRW 0.55.0's server-side render+scrape ceiling is ~305 s (the
        # engine 504s after that); 320 s sits just above it so the proxy
        # never cuts a scrape the server would still finish. NOTE this is a
        # CAP, not a widening: Traefik v3's default writeTimeout is
        # unlimited, so nothing kills long scrapes today — the value pins
        # the window explicitly as insurance against chart-default drift.
        # (readTimeout's 60 s default only bounds reading the request body,
        # which completes in milliseconds — it was never the bottleneck.)
        # Shortest hop wins when debugging 504s: proxy read/write here vs
        # fastCRW's own ~305 s ceiling (see docs/fastcrw-mcp.md).
        # Entrypoint-level only — Traefik has no per-route responding
        # timeouts, so this caps every websecure route; the public
        # unauthenticated ones (wordpress sites, authentik) move from the
        # unlimited writeTimeout default to this 320 s cap.
        readTimeout: 320s
        writeTimeout: 320s
```

Cautionary note: commit `fe0e5ed`'s message still carries the *wrong* framing for U3 ("default 60s proxy timeout killed long scrapes first") — commit messages are historical records and were not rewritten. The authoritative framing lives in the plan (KTD6.D1) and in the two live files (`apps/traefik/values.yaml`, `docs/fastcrw-mcp.md` → "Traefik timeout dependency"). Grep hits in git log are stale by design; don't re-derive timeout facts from a commit message.

**Debugging rule:** the shortest hop wins. Whichever hop (client → Traefik → fastCRW → renderer) has the shortest timeout cuts the request first. A Traefik 504 means the proxy timed out (check `respondingTimeouts`); a fastCRW 504 means the server's own ~305 s ceiling tripped — distinguishable by the response's error source (with `writeTimeout` unlimited since 2026-12-12, the proxy hop no longer cuts long-running responses, so a slow-scrape 504 is almost always fastCRW's ceiling). And because a long-scrape test cannot discriminate a silently-dropped Helm key (the server 504s at ~305 s before the proxy could), the plan's U5.D4 reads the Traefik Deployment's container CLI args (`kubectl get deployment -n traefik traefik -o jsonpath='{.spec.template.spec.containers[0].args}'`) and confirms `--entryPoints.websecure.transport.respondingTimeouts.readTimeout=320s` — the only pinned duration. `writeTimeout=0` there is the correct state: a `writeTimeout=320s` arg is the ntfy-SSE-breaking regression, not a fix. Entrypoint timeouts are static config, which `/api/rawdata` (dynamic routing config only) never shows.

### Trap 5: MCP endpoint surface control — trim to tools that work, know what is never bounded

The `[mcp]` section of `apps/fastcrw/configmap-fastcrw-config.yaml` shapes what the endpoint advertises:

```toml
    [mcp]
    # Hide credits: creditCost/creditsUsed are SaaS billing bookkeeping —
    # meaningless on self-host and pure context-token cost in every response.
    hide_credits = true
    # Hide extract tools: no [extraction.llm] is configured, so crw_extract
    # could only error — keep the advertised tool list to tools that work.
    hide_extract_without_llm = true
    # default_max_length rides the upstream default (15000 chars per text field)
    # — revisit only if we need to override.
```

- **Tool count:** the upstream engine surface is ten tools (the upstream docs page listing nine is abridged/stale — it predates `crw_enrich`); this deployment advertises **seven** — the ten minus the hidden extract trio (`crw_scrape`, `crw_crawl`, `crw_check_crawl_status`, `crw_map`, `crw_parse_file`, `crw_search`, `crw_enrich` — table in `docs/fastcrw-mcp.md`). The extract trio (`crw_extract`, `crw_check_extract_status`, `crw_cancel_extract`) is hidden because no `[extraction.llm]` is configured — those tools could only error, and a model offered a broken tool will eventually call it. If an LLM extraction key is ever configured, drop `hide_extract_without_llm` and the three tools appear on the next pod restart. (`crw_enrich` is also LLM-dependent at call time but stays advertised — a per-request BYOK `llmApiKey` can drive it; see `docs/fastcrw-mcp.md`.)
- **Bounding:** text content fields truncate to ~15000 chars per `default_max_length` (rides the upstream default deliberately — it's the context guardrail, not an oversight). Escape hatches: `maxLength: 0` for unbounded, `startIndex` to resume past a truncation, `limit: 0` for `crw_map` (which is capped at 100 URLs + 100 sitemaps regardless). Truncated responses carry `truncated: true` so the client knows.
- **Screenshots never bounded — and doubled.** `maxLength` does not apply to screenshots, which return as full base64 (~1.3x the raw size), and protocol `2025-06-18` returns every tool result as *both* a text block and a `structuredContent` object carrying the same value — so a screenshot response doubles again. Net: one `screenshot@fullPage` can land megabytes in model context where a bounded text scrape lands ~15 KB. Use screenshots sparingly; prefer text formats.
- **Valid-but-unadvertised formats:** `crw_scrape`'s advertised format list is six — `markdown`, `html`, `plainText`, `links`, `images`, `summary` (`summary` needs a server-side LLM, which this deployment does not configure) — but the server also accepts `rawHtml`, `screenshot`, `screenshot@fullPage`, `changeTracking`, and `json`. The unadvertised set is undiscoverable via `tools/list` — an agent won't request them unprompted; ask for the format explicitly in the prompt or pass it in hand-written `arguments`.
- **Verification hook:** the three curls in `docs/fastcrw-mcp.md` (initialize handshake expecting protocol `2025-06-18`; `tools/list` expecting exactly 7 tools with the extract trio absent; a `rawHtml` scrape), plus one auth negative-check — POSTing JSON-RPC without the Bearer header must fail with fastCRW's own auth error, not a proxy error (a proxy error means the route, not the endpoint, is wrong).

## Why This Matters

Four of the five traps are **silent** in the direction that matters: a Host-header mismatch silently demotes every JS render to the heavy browser tier (Trap 2), an inert config knob silently fails to reserve anything while its startup WARN reads like a misconfiguration (Trap 3), a wrong timeout mental model sends the next 504 investigation to the wrong layer (Trap 4), and a tool list that includes tools which can only run errors at call time — the model just retries them (Trap 5). Only Trap 1 fails loudly, and even that only if someone reads the pod rather than the green ArgoCD sync. The other cost is documentation drift: the wrong Traefik premise survived into a commit message and a first-draft comment, and would have taught every future 504 investigation a false causal story had the verification loop not caught it. The counter-pattern that worked is cheap relative to the failures: a config-surface diff before a 67-release jump, a per-image Dockerfile audit before writing any securityContext, and reading the upstream source for any knob whose activation conditions aren't documented.

## When to Apply

- Bumping `lightpanda/browser` (or any image with a wrapper ENTRYPOINT such as tini): restate the full CMD in the Deployment's `args`, starting with the binary path; keep the wrapper as PID 1 for signal handling.
- Wiring a browser/CDP renderer to a Kubernetes Service FQDN: treat `--advertise-host` (or the image's equivalent) and the client's `ws_url` host as one rename-unit, and verify the tier with a log-based tier assertion, not just "it didn't error".
- Adopting new config knobs in fastCRW (or any software where a subsystem attaches conditionally on a backend selector): read the upstream source for the knob's activation conditions; document both the semantics and the inertness/activation gate in the config comment.
- Sizing proxy timeouts around a server-side ceiling on Traefik v3 (chart 39.x nesting: `ports.<name>.transport.respondingTimeouts`): first establish what the defaults actually are per direction (`writeTimeout` unlimited — keep it that way, or pin it explicitly as `writeTimeout: 0`, because any finite value severs streaming responses like ntfy SSE; `readTimeout` bounds request-body read and is the safe place for a scrape-sized cap), then decide cap-vs-fix; verify via the Traefik Deployment's container CLI args (entrypoint timeouts are static config — `/api/rawdata` exposes only dynamic routing config and never shows them), since a behavioral test cannot discriminate a dropped Helm key.
- Exposing a self-hosted MCP server: hide tools the deployment cannot run, ride a deliberate `default_max_length` bounding, and document the unbounded/doubled screenshot behavior before an agent discovers it the expensive way.

## Examples

**Trap 1 — before (0.3.3, no args; image ran bare defaults):**

```yaml
        - name: lightpanda
          image: lightpanda/browser:0.3.3
```

**after (1.0.4; args restate the full CMD because tini owns ENTRYPOINT):**

```yaml
        - name: lightpanda
          image: lightpanda/browser:1.0.4
          args:
            - /bin/lightpanda
            - serve
            - --host
            - 0.0.0.0
            - --port
            - "9222"
            - --advertise-host
            - lightpanda.fastcrw.svc.cluster.local
            - --block-private-networks
```

(Naive variant that fails to start: `args: [serve, --host, 0.0.0.0, ...]` — tini execs `serve`, which is not a binary.)

**Trap 2 — the paired contract that must stay in sync** (rename one, silently break CDP):

```toml
    [renderer.lightpanda]
    ws_url = "ws://lightpanda.fastcrw.svc.cluster.local:9222/"
```

```yaml
            - --advertise-host
            - lightpanda.fastcrw.svc.cluster.local   # must equal the ws_url host
```

Failure mode if they diverge: no error — the ladder escalates to Chrome-Stealth for every JS page.

**Trap 4 — the Traefik comment before/after (the false premise caught by review):**

before (`e00951e` "-" side):

```yaml
        # fastCRW 0.55.0 server-side render+scrape ceiling is ~305 s; the
        # Traefik default 60 s read timeout kills long MCP/REST scrapes with
        # a gateway timeout before the server answers. Shortest-hop-wins:
        # 320 s here comfortably exceeds the 305 s ceiling.
```

after (`e00951e`, `apps/traefik/values.yaml`): the comment led with "this is a CAP, not a widening" — Traefik v3's default `writeTimeout` is unlimited, `readTimeout`'s 60 s default bounds only the request-body read, and the 320 s value is drift insurance pinned above the ~305 s server ceiling (full text under Trap 4 above). Third state, 2026-12-12: `writeTimeout` re-pinned to `0` (unlimited restored) so ntfy SSE streams survive — see the Framing note in Trap 4; the current comment carries the same rationales plus the streaming one.

**Trap 5 — the tool surface as configured** (from `docs/fastcrw-mcp.md`): 7 visible tools (`crw_scrape`, `crw_crawl`, `crw_check_crawl_status`, `crw_map`, `crw_parse_file`, `crw_search`, `crw_enrich` — the last one advertised but LLM-dependent at call time); the engine surface's ten minus the extract trio hidden by `hide_extract_without_llm = true`; `creditCost`/`creditsUsed` fields suppressed by `hide_credits = true`; text bounded at ~15000 chars (`truncated: true` marks cut responses); screenshots exempt from bounding and doubled via text + `structuredContent`.

**Process — the two review-loop catches** (what "verified" actually bought):

- `e00951e`: round 1 (3 of 4 verifiers) flagged the `respondingTimeouts` comment for carrying the premise KTD6.D1 overturned → comment rewritten in `apps/traefik/values.yaml` and the matching section of `docs/fastcrw-mcp.md`.
- `a414649`: round 2 caught the Hermes registration snippet interpolating `FASTCRW_API_KEY` where Hermes receives `FIRECRAWL_API_KEY` — an unset-variable reference that would have sent an empty Bearer header. (Delivery mechanism, corrected: the agent pod loads API keys at runtime from `/opt/data/.env` on its Longhorn PVC; the SSH `SendEnv` lines forward env vars agent→sandbox only.) Operator-shell curl examples keep `FASTCRW_API_KEY`; the Hermes config interpolates `Bearer ${FIRECRAWL_API_KEY}`.

## References

- Plan: `docs/plans/2026-12-10-001-feat-fastcrw-upgrade-mcp-plan.md` (KTD1–KTD7, esp. KTD3 LightPanda contract, KTD4/D2 knob semantics, KTD6/D1 timeout framing, U5 verification incl. D1/D3/D4/D5)
- MCP reference: `docs/fastcrw-mcp.md` (endpoint, auth, tool surface, bounding, screenshot caveat, Hermes registration, verification curls, Traefik timeout dependency)
- Deployment pattern (security-context table rows for 0.55.0 / 1.0.4, tini note): `docs/solutions/conventions/fastcrw-multi-service-deployment-pattern.md`
- Security-context audit prevention rule: `docs/solutions/best-practices/security-context-audit-pattern.md`
- Consumer-side search debugging: `docs/solutions/runtime-errors/searxng-engine-ip-blocking.md`
- Manifests: `apps/fastcrw/deployment-lightpanda.yaml`, `apps/fastcrw/deployment-fastcrw.yaml`, `apps/fastcrw/configmap-fastcrw-config.yaml`, `apps/traefik/values.yaml` (websecure `respondingTimeouts`), `apps/manifests/traefik.yaml` (chart 39.0.8)
- Issue: [#101](https://github.com/Taegost/homelab-k8s/issues/101) — commits `fe0e5ed` (the upgrade), `e00951e` (Traefik comment fix), `a414649` (Hermes env-var name fix)
