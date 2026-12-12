# fastCRW MCP Server

crw-server ships a built-in MCP (Model Context Protocol) endpoint at `POST /mcp`, so MCP-compatible agents (Claude Code, Hermes, Cursor, Codex CLI) get direct access to fastCRW's scrape/crawl/map/search tools over the standard protocol — no custom glue code between the agent and the REST API. The MCP endpoint rides the same pod, port (3000), renderers, and auth as the REST API: no new network paths, no separate credential.

This document covers the endpoint and transport, auth, the tool surface this deployment exposes (including formats the tool schema does not advertise), output bounding and the screenshot caveat, the Hermes registration, and verification commands. Written as part of the 0.20.0 → 0.55.0 upgrade — see [the upgrade plan](plans/2026-12-10-001-feat-fastcrw-upgrade-mcp-plan.md) for the underlying decisions and its U5 verification checklist, which executes this document against the cluster. For the deployment pattern under the stack (NetworkPolicies, renderer ladder, security contexts), see [the fastCRW multi-service deployment pattern](solutions/conventions/fastcrw-multi-service-deployment-pattern.md).

---

## Overview

| Property | Value |
|---|---|
| Transport | HTTP — stateless streamable-HTTP: no SSE session, no session IDs, every POST stands alone |
| Protocol | JSON-RPC 2.0, MCP protocol version `2025-06-18` |
| Auth | `Authorization: Bearer <key>` on every request — same API key as the REST API |
| Public routes | `/health` only (no auth); the MCP endpoint always requires the Bearer key |
| Tools | 7 visible in this deployment (upstream engine surface is 10 — see [Tool surface](#tool-surface)) |
| Output bounding | Content fields truncated to ~15000 chars by default — see [Output bounding](#output-bounding) |

---

## Endpoint and auth

- **URL:** `https://fastcrw.taegost.com/mcp`. The host comes from `apps/fastcrw/ingressroute-fastcrw.yaml` (`Host(\`fastcrw.taegost.com\`)`, `*.taegost.com` wildcard cert in the `traefik` namespace). That route carries the `default-whitelist` middleware, so it is **internal-only** — MCP clients must run on the local subnets; there is no public MCP path.
- **Auth:** send `Authorization: Bearer <API key>` on every request. It is the same key the REST API uses — `[auth].api_keys`, delivered to the pod via the `CRW_AUTH__API_KEYS` env var sourced from `apps/fastcrw/sealedsecret-fastcrw.yaml` (secret key `API_KEYS`). There is no separate MCP credential to mint, rotate, or leak.
- `/health` stays public (no auth) — probes and smoke checks never need the key.

Examples below use `$FASTCRW_API_KEY`; never put a real key into a committed file.

---

## Claude Code client setup (crw-mcp)

The supported MCP client is the `crw-mcp` npm package (official, repo
`fastcrw/crw`, version-synced to the server). Register it at **user scope**
(`~/.claude.json` — one of the only two config homes Claude Code reads for
MCP servers), pointing at this deployment in **proxy mode**:

```bash
claude mcp add-json -s user fastcrw '{"type":"stdio","command":"npx","args":["-y","crw-mcp"],"env":{"CRW_API_URL":"https://fastcrw.taegost.com","CRW_API_KEY":"your_crw_api_key_here"}}'
```

The entry that command writes, for reference:

```json
{
  "mcpServers": {
    "fastcrw": {
      "command": "npx",
      "args": ["-y", "crw-mcp"],
      "env": {
        "CRW_API_URL": "https://fastcrw.taegost.com",
        "CRW_API_KEY": "<API key from the fastcrw secret>"
      }
    }
  }
}
```

Gotchas verified against `crw-mcp` 0.55.0 (2026-12-11):

- **Env vars are `CRW_API_URL` / `CRW_API_KEY`** — confirmed by the binary's
  own `--help` (`[env: CRW_API_URL=]`, `[env: CRW_API_KEY=]`) and its
  bundled `init` command. The fastcrw website's Claude Code page
  (<https://fastcrw.com/integrations/claude-code>, last updated 2026-05-22)
  documents `FASTCRW_API_KEY` / `FASTCRW_BASE_URL` — those are read by
  nothing in 0.55.0. Docs are stale; the binary is ground truth.
- **Without `CRW_API_URL`, crw-mcp runs embedded mode** — a self-contained
  local scraper. A wrong env var name does not fail loudly: the client
  starts, works, and never touches this cluster. Always verify proxy mode
  with a request that must have gone through the server (e.g. check the
  engine logs for the request).
- **Do not use Firecrawl's official `firecrawl-mcp` client against this
  server.** For authenticated sessions it unconditionally appends
  `alexandria` to every search's `sources`; the server's strict
  `SearchSource` enum (`web|news|images`, `crw-core-types.rs`) rejects it,
  so `firecrawl_search` fails with
  `unknown variant 'alexandria'` on every call. Scrape works (no
  `sources` field), which hides the breakage. Full write-up:
  `docs/solutions/integration-issues/fastcrw-mcp-client-config-mismatch.md`.
- **Only two MCP config homes — settings.json is not one.** Claude Code
  loads MCP servers from `~/.claude.json` (user/local scope, written by
  `claude mcp add`) and project `.mcp.json`; `mcpServers` in
  `~/.claude/settings.json` is never read (verified 2026-12-11: fastcrw
  defined only there → `claude mcp get fastcrw` reported no such server).
  The oracle is `claude mcp get <name>` — it prints the effective Scope and
  Command. After any MCP config change, check it before assuming the file
  you edited is the one being read. MCP servers spawn at session start;
  restart Claude Code (or reconnect via `/mcp`) for config changes to take
  effect.

---

## Tool surface

Seven tools are visible in this deployment:

| Tool | What it does |
|---|---|
| `crw_scrape` | Scrape a single URL through the renderer ladder; returns content in the requested formats |
| `crw_crawl` | Start an async crawl of a site (follows links from a start URL); returns a job to poll |
| `crw_check_crawl_status` | Check a crawl job's progress and collect its results |
| `crw_map` | Discover a site's URLs without scraping their content (capped at 100 URLs + 100 sitemaps) |
| `crw_parse_file` | Extract content from a file rather than a URL |
| `crw_search` | Web search, routed through the configured SearXNG instance |
| `crw_enrich` | Fill blank cells of up to 3 rows from the web: reads each row's website, searches for the rest; every cell carries a source URL, excerpt, and status (trust `supported`; `notFound` = no page stated it). Needs an LLM — see the caveat below |

Upstream's full engine surface is ten tools — the five base tools plus search, the three-tool extract trio, and `crw_enrich`. The **extract trio** (`crw_extract`, `crw_check_extract_status`, `crw_cancel_extract`) is hidden by `hide_extract_without_llm = true` in the `[mcp]` section of `apps/fastcrw/configmap-fastcrw-config.yaml` — no `[extraction.llm]` key is configured, so those tools could never run, and hiding them keeps the model's tool list to tools that actually work. The same section sets `hide_credits = true` (SaaS credit fields are pure noise in self-hosted responses). If an LLM extraction key is ever configured, drop the flag from the ConfigMap and the three tools appear on the next pod restart.

The `tools/list` filter hides only the extract trio and — without a SearXNG backend — `crw_search`; `crw_enrich` is gated by neither hide flag, so it is always advertised. This deployment configures SearXNG (`[search] searxng_url`), so `crw_search` is visible too — that is why seven tools are visible rather than six. Upstream's own docs page lists nine tools, but that page is abridged/stale and predates `crw_enrich` — the full v0.55.0 engine surface is ten, and seven of them are visible here once the hidden trio is subtracted.

**`crw_enrich` needs an LLM at call time.** The server accepts either the `[extraction.llm]` config route or per-request BYOK (`llmApiKey` in the request body); with neither, the call errors with `enrich requires an LLM` (`crates/crw-server/src/routes/enrich.rs`). This deployment configures no `[extraction.llm]`, so out of the box the tool errors — a caller can still make it work by passing its own `llmApiKey` per request. It is advertised-but-LLM-dependent, unlike the extract trio, which is hidden outright for the same underlying reason.

---

## Valid-but-unadvertised formats

`crw_scrape`'s input schema — what `tools/list` advertises — lists six formats: `markdown`, `html`, `plainText`, `links`, `images`, and `summary`. Of those six, `summary` requires a server-side LLM (`[extraction.llm]`), which this deployment does not configure — requesters should not pass it. The server **also accepts**:

- `rawHtml`
- `screenshot`
- `screenshot@fullPage`
- `changeTracking`
- `json`

> **Accepted but not discoverable.** These five formats never appear in `tools/list`, so an MCP client does not know they exist — an agent will not offer or request them unprompted. To use them with an agent: ask for the format explicitly in the prompt (the agent can pass the argument even though the schema omits it) or override the tool description in the client config. Hand-written clients can pass the format in `arguments` directly. The `screenshot` variants additionally carry a hard context warning — see [Screenshot warning](#screenshot-warning).

---

## Output bounding

- **Text content fields are truncated to ~15000 characters** by default. That is the upstream `[mcp] default_max_length` default; this deployment rides it deliberately (the ConfigMap comment notes the choice — it is the context guardrail, not an oversight). Override it via the `[mcp]` section of `apps/fastcrw/configmap-fastcrw-config.yaml`.
- **`crw_map` is capped at 100 URLs + 100 sitemaps** regardless of length settings.
- **Truncated responses say so:** the result carries `truncated: true`; map results additionally carry `totalDiscovered` and `totalSitemaps`, so the client knows how much it did not receive.
- **Opting out:** pass `maxLength: 0` to `crw_scrape`, `crw_check_crawl_status`, or `crw_parse_file` for unbounded content; pass `limit: 0` to `crw_map`. Unbounded output lands straight in model context — use deliberately, not by default.
- **Resuming truncated content:** pass `startIndex` to fetch content beyond the truncation point instead of going unbounded.
- `crw_search` honors a `maxLength` argument if passed but does not advertise it in its schema — same discoverability caveat as the unadvertised formats above.

---

## Screenshot warning

Screenshots compound two multiplying effects and are the easiest way to blow up an agent's context:

1. **Screenshot results are never bounded.** `maxLength` does not apply — a screenshot comes back as a full base64 image, roughly 1.3x the raw content size.
2. **Every tool result is doubled at the protocol level.** Protocol `2025-06-18` returns each tool result as BOTH a text block and a `structuredContent` object carrying the same value — a screenshot response therefore doubles again.

Net effect: one `screenshot@fullPage` call can land megabytes in context where a bounded text scrape lands ~15 KB. Use screenshots sparingly with agents on tight context budgets; prefer text formats for routine scraping.

---

## Hermes registration

Registering fastCRW as an MCP server in Hermes is a **post-merge, operational step** (unit U5 of the upgrade plan). Registration is runtime config on the Hermes agent pod — the application config `/opt/data/config.yaml` on its PVC — **not** anything in this git repo.

The entry is an MCP HTTP client registration shaped like:

- **URL:** `https://fastcrw.taegost.com/mcp`
- **Header:** `Authorization: Bearer <key>`

Illustrative YAML for Hermes's `config.yaml` (convention-inferred — see caveat below):

```yaml
mcp_servers:
  fastcrw:
    url: https://fastcrw.taegost.com/mcp
    headers:
      # Hermes loads the key into its own environment as FIRECRAWL_API_KEY (from
      # /opt/data/.env on its PVC) — interpolate that name here, not FASTCRW_API_KEY.
      Authorization: Bearer ${FIRECRAWL_API_KEY}
```

The key is the same one Hermes already loads into its environment as `FIRECRAWL_API_KEY`: the agent pod reads API keys at runtime from `/opt/data/.env` on its Longhorn PVC (documented in the hermes-agent README; plaintext at rest is a known caveat of that file). Do not confuse that source with the SSH `SendEnv FIRECRAWL_API_URL FIRECRAWL_API_KEY` lines in `apps/hermes-agent/configmap-hermes-agent-ssh-config.yaml` (lines 35-36): those live in the agent's SSH *client* config and forward the variables over the agent → sandbox SSH leg only — they fire when the agent SSHes into a sandbox host, and have no role in delivering the key to the agent itself. The full passthrough picture (client-side `SendEnv` whitelist paired with the sandbox's `AcceptEnv`; one `SendEnv` line per variable) is in [the Hermes SSH-sandbox deployment pattern](solutions/conventions/hermes-agent-ssh-sandbox-deployment-pattern.md). Upstream publishes no HTTP JSON example for MCP client configuration, so the entry shape above follows standard MCP HTTP-client convention (URL + custom headers). If Hermes's client needs a different spelling, that is a registration-time finding — record the working shape back into this section.

---

## Verification

Three curls, in order, prove the endpoint end-to-end. Set `FASTCRW_API_KEY` in the shell first, and run from a host inside the whitelisted subnets (the route is internal-only). These are the upgrade plan's U5 checklist commands; if one of them disagrees with the running server, fix this document — it is the procedure source.

```bash
# 1. MCP initialize handshake — expect "protocolVersion":"2025-06-18" in the result.
curl -s -X POST https://fastcrw.taegost.com/mcp -H "Authorization: Bearer $FASTCRW_API_KEY" -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke-test","version":"0.0.0"}}}'
```

```bash
# 2. tools/list (after initialize) — expect exactly 7 tools: the five base tools,
#    crw_search, and crw_enrich. The extract trio
#    (crw_extract, crw_check_extract_status, crw_cancel_extract) must be absent.
curl -s -X POST https://fastcrw.taegost.com/mcp -H "Authorization: Bearer $FASTCRW_API_KEY" -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" -d '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
```

```bash
# 3. rawHtml scrape — a valid-but-unadvertised format. Expect rawHtml content in
#    the result (truncated to the default ~15000 chars if the page is long).
curl -s -X POST https://fastcrw.taegost.com/mcp -H "Authorization: Bearer $FASTCRW_API_KEY" -H "Content-Type: application/json" -H "Accept: application/json, text/event-stream" -d '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"crw_scrape","arguments":{"url":"https://example.com","formats":["rawHtml"]}}}'
```

One extra check each for auth and transport: POSTing JSON-RPC to `/mcp` **without** the Authorization header must fail with fastCRW's own auth error — not a Traefik/proxy error. A proxy error there means the route, not the endpoint, is wrong.

---

## Traefik timeout dependency

fastCRW sits behind Traefik (`apps/fastcrw/ingressroute-fastcrw.yaml`), and a scrape that escalates the full render ladder — anti-bot challenge handling, then LightPanda, then Chrome-Stealth — can legitimately run up to **~305 seconds server-side** (the engine's own ceiling with `auto_extend_deadline_for_ladder`; fastCRW 504s after that). Traefik's websecure entrypoint carries explicit `respondingTimeouts` in `apps/traefik/values.yaml`: `readTimeout: 320s`, pinned just above that ceiling so the proxy never cuts a scrape the server would still finish, and `writeTimeout: 0` — Traefik v3's unlimited-write default, pinned explicitly so a chart-default change cannot re-introduce a finite write cap. The read pin is **cap plus drift insurance, not a fix for broken scrapes**: nothing cuts long scrapes at the proxy today, and the explicit value guarantees the proxy stays the longer hop even if the chart's defaults ever change. The write side is deliberately unlimited because a finite `writeTimeout` severs streaming responses at the deadline — the earlier 320 s write pin killed ntfy's SSE live-streams at 320 s (KTD5 of `docs/plans/2026-12-11-001-feat-ntfy-apprise-notification-hub-plan.md`). A future "fix" that re-pins `writeTimeout` to a duration re-breaks every stream; long scrapes stay bounded regardless because fastCRW self-terminates at ~305 s and the proxy forwards its 504.

The rule that matters when debugging long-scrape failures: **the shortest hop wins** — whichever hop (client → Traefik → fastCRW → renderer) has the shortest timeout cuts the request first. With `writeTimeout` unlimited, the proxy hop no longer cuts long-running responses, so a 504 on a slow scrape is almost certainly fastCRW's own ~305 s ceiling; a 504 from Traefik points at `respondingTimeouts` — now only `readTimeout` can fire, and only for a request whose body takes >320 s to arrive — or at a silently-dropped Helm key. The two are distinguishable by the response's error source.

---

## Safety blocklist

`crw_search` screens against the upstream default `safety_blocklist_url` blocklist — no override is configured in the ConfigMap (deliberate: the screening fetch goes to raw.githubusercontent.com over 443, which the fastcrw NetworkPolicy egress already allows).

---

## Related

- `docs/plans/2026-12-10-001-feat-fastcrw-upgrade-mcp-plan.md` — upgrade decisions, single-PR scope, U5 verification checklist
- `docs/solutions/conventions/fastcrw-multi-service-deployment-pattern.md` — deployment pattern: NetworkPolicies, renderer ladder, security contexts
- `docs/solutions/conventions/hermes-agent-ssh-sandbox-deployment-pattern.md` — Hermes SSH env passthrough (SendEnv): forwards API keys from the agent to its sandbox hosts; the agent itself loads keys from `/opt/data/.env` on its PVC
- `apps/fastcrw/configmap-fastcrw-config.yaml` — `[mcp]` section: tool hiding flags, the bounding override point
- `apps/fastcrw/ingressroute-fastcrw.yaml` — the MCP route: host, wildcard cert, `default-whitelist`
- `apps/traefik/values.yaml` — websecure `respondingTimeouts` (`readTimeout: 320s`, `writeTimeout: 0` — streaming responses survive past 320 s; do not re-pin the write side)
