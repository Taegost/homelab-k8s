---
title: "fastCRW MCP client misconfig — firecrawl-mcp serving as 'fastcrw', search dead with 'unknown variant alexandria'"
date: 2026-12-11
category: integration-issues
module: fastcrw
problem_type: integration_issue
component: tooling
symptoms:
  - "MCP tool names are firecrawl_scrape / firecrawl_search instead of crw_scrape / crw_search"
  - "firecrawl_search always fails with \"Invalid request: Invalid search request: unknown variant 'alexandria', expected one of ['web','news','images']\""
  - "firecrawl_scrape works fine, masking the search breakage"
  - "settings.json says the MCP server is crw-mcp, but the running process is firecrawl-mcp"
  - "Edited ~/.claude/settings.json mcpServers but the change never takes effect"
root_cause: config_error
resolution_type: config_change
severity: medium
tags: [fastcrw, crw-mcp, mcp, claude-code, firecrawl-mcp, alexandria, config-collision]
---

# fastCRW MCP client misconfig — firecrawl-mcp serving as "fastcrw"

## Problem

The Claude Code MCP connection named `fastcrw` was served by Firecrawl's
official `firecrawl-mcp` client instead of fastCRW's own `crw-mcp`, because
the only file Claude Code actually reads for MCP (`~/.claude.json`) held the
stale entry — while `~/.claude/settings.json`, which held the correct
`crw-mcp` entry, is not an MCP config source at all. `firecrawl_search`
failed on every call; `firecrawl_scrape` worked, hiding the breakage.
Editing `~/.claude/settings.json` never took effect because that file is
never read for MCP servers.

## Symptoms

- `firecrawl_search` returns, on every call, even with explicit
  `sources: ["web"]`:
  ```
  Invalid request: Invalid search request: unknown variant `alexandria`,
  expected one of `web`, `news`, `images`
  ```
- Tool names in the session are `firecrawl_*`; fastCRW's native surface is
  `crw_*`.
- `~/.claude/settings.json` defines `fastcrw` → `npx -y crw-mcp`, but
  `ps` shows `node .../.bin/firecrawl-mcp` running for the connection.
- Editing the settings.json entry produces no change after restart.

## What Didn't Work

- **Upstream issue search** — nothing relevant; the failure is a client-server
  mismatch, not a bug report either side would have filed alone.
- **Explicit `sources: ["web"]`** — Firecrawl's MCP client appends
  `alexandria` to `sources` for authenticated sessions regardless of what
  the caller sends (its own instructions say so). The merge cannot be
  disabled from the request.
- **Assuming the pasted settings file was live** — the configured file was
  real but not an MCP config source, so it could never take effect.
  Diagnosing from the config text alone goes in circles. The running process
  and `claude mcp get <name>` are the ground truth.

## Solution

One config home per server name, verified with the CLI oracle:

1. **Inventory all definitions** — `claude mcp get fastcrw` prints the
   effective one (Scope + Command). In this case: user-scope
   (`~/.claude.json` top-level `mcpServers`) `fastcrw` → `firecrawl-mcp`,
   beating the `~/.claude/settings.json` `fastcrw` → `crw-mcp` entry.
2. **Remove the stale entry** — `claude mcp remove fastcrw -s user` (and
   any malformed leftovers, e.g. an entry whose `command` is `"-y"`).
3. **Re-add at user scope with the right env vars** — `crw-mcp` 0.55.0 reads
   `CRW_API_URL` / `CRW_API_KEY` (binary `--help` is authoritative), NOT the
   `FASTCRW_API_KEY` / `FASTCRW_BASE_URL` that fastcrw.com's Claude Code
   page documents (page last updated 2026-05-22; stale relative to 0.55.0):

   ```bash
   claude mcp add-json -s user fastcrw '{"type":"stdio","command":"npx","args":["-y","crw-mcp"],"env":{"CRW_API_URL":"https://fastcrw.taegost.com","CRW_API_KEY":"your_crw_api_key_here"}}'
   ```
4. **Restart Claude Code** — MCP servers spawn at session start; a
   long-lived session keeps serving the process it was started with
   (this one had run `firecrawl-mcp` since 2026-12-03).

After the switch, update tool-name allowlists (`.claude/settings.local.json`
entries like `mcp__fastcrw__firecrawl_search` must become
`mcp__fastcrw__crw_search` etc.).

## Why This Works

Two independent defects stacked:

1. **Dead config file, not a collision.** Claude Code loads MCP servers
   from exactly two places: `~/.claude.json` (user and local scope, written
   by `claude mcp add`) and a project `.mcp.json`. It never reads
   `mcpServers` from `~/.claude/settings.json`. Both files had defined
   `fastcrw` for months, but only the `~/.claude.json` entry (pointing at
   `firecrawl-mcp`) ever ran — which is why "every time I put it in
   settings.json, it gets overridden": nothing overrode it; it was never
   read. Confirmed 2026-12-11: after removing the `~/.claude.json` entry,
   a restart with `fastcrw` defined only in settings.json yielded
   `claude mcp get fastcrw` → "No MCP server named fastcrw" and no fastcrw
   in `/mcp` — the settings.json entry contributed nothing.
2. **Client-server incompatibility.** The winning client, `firecrawl-mcp`,
   always merges `alexandria` into search `sources` for authenticated
   sessions. fastCRW's server deserializes `sources` into a strict enum
   (`SearchSource { Web, News, Images }` — `crw-core-types.rs`, mapped to
   SearXNG categories) and rejects unknown variants. `alexandria` appears
   zero times in the crw source: the server has no Alexandria support to
   accept or ignore. Search can never succeed through that client;
   scrape works because scrape requests carry no `sources` field.

`crw-mcp` is the same-repo, version-synced client speaking the native
`crw_*` surface — no Firecrawl client layer, no alexandria merge.

**Embedded-mode trap:** without `CRW_API_URL`, `crw-mcp` runs embedded — a
self-contained local scraper. A wrong env var name (e.g. the documented
`FASTCRW_BASE_URL`) does not error; the client silently scrapes from the
workstation and never touches the cluster. Verify proxy mode by confirming
requests arrive in the server's engine logs.

## Prevention

- **After any MCP config change, run `claude mcp get <name>`** and read the
  Scope and Command lines. That is the effective definition; the file you
  edited may not be the one being read.
- **Keep exactly one definition per server name, in a real config home.**
  The only homes are CLI-managed `~/.claude.json` (user/local scope) and a
  committed project `.mcp.json`. `mcpServers` blocks in
  `~/.claude/settings.json` are dead config — delete them so they stop
  misleading during diagnosis.
- **Verify with the running process, not the config** —
  `ps aux | grep mcp` shows what is actually serving.
- **Test the search tool after wiring an MCP client**, not just scrape —
  scrape working proves nothing about search (different request shape).
- **Docs lag binaries.** For env var names, the package's own `--help` and
  bundled `init` output beat the vendor website. Verify literal env names
  with `strings <binary> | grep <PREFIX>_` when in doubt.

## Related

- `docs/fastcrw-mcp.md` — Claude Code client setup section (this deployment)
- `docs/solutions/runtime-errors/chrome-crashpad-readonly-home.md` — the
  other fastCRW issue surfaced the same day (server-side, unrelated)
- `docs/troubleshooting.md` → fastCRW section (symptom quick-reference)
