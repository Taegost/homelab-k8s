---
title: "feat: Upgrade fastCRW 0.20.0 → 0.55.0 with MCP enablement"
type: feat
date: 2026-12-10
origin: Issue #101 (gh issue view 101 — acceptance criteria are issue-authoritative; fetch at execution time)
status: completed
completed_note: U1–U4 implemented and verified (ts-verify-implementation PASS, round 2); U5 is post-merge by design — run its checklist against the cluster after the PR merges
---

# Plan: Upgrade fastCRW 0.20.0 → 0.55.0 with MCP enablement

## Summary

Bump fastCRW from 0.20.0 to 0.55.0 on the canonical `ghcr.io/fastcrw/crw` registry path, upgrade LightPanda to 1.0.4 (required by the new engine), adopt the four validated config knobs, set explicit Traefik response timeouts for long scrapes, and register fastCRW's MCP endpoint in Hermes with the setup documented in this repo.

## Problem Frame

The fastCRW deployment (`apps/fastcrw/`) has run 0.20.0 since 2026-07-01. Sixty-seven releases have shipped since (the issue counted 35 — it missed 32 patch releases), carrying the extraction-quality and anti-CAPTCHA work (Turnstile interstitial detection, impersonated-HTTP tier, EasyPrivacy tracker blocking) that every Hermes `web_extract`/`web_search` call depends on.

The pinned image path `ghcr.io/us/crw:0.20.0` no longer resolves: the upstream org renamed `us` → `fastcrw` between v0.36.0 (2026-09-19) and v0.37.0 (2026-09-29), and the old namespace survives only as a best-effort, `continue-on-error` mirror in their release workflow. The running pod survives on node image cache + `IfNotPresent` — any node drain or eviction lands in ImagePullBackOff. This was the issue's "verify before bumping" concern; verification is done (see KTD1).

The MCP endpoint (`POST /mcp`) has existed since before 0.20.0 — the current deployment already serves it — but 0.20.0 has no output bounding (unbounded page dumps into model context) and the endpoint is undocumented in this repo. The upgrade brings `maxLength`/`startIndex` bounding, `hide_credits`, and extract-tool gating, and this plan registers it in Hermes to unlock `crw_scrape` with the full format surface (`rawHtml`, screenshots, links) that Hermes's built-in tools deliberately don't expose.

Origin: Issue #101. Motivation: Hermes routing quality + MCP-based site layout work (diceninjagaming.com, taegost.com).

#### Problem Frame.D1. Corrected missed-patch-release count
**Decision:** The missed-release count is 32 patch releases, not 23.
**Why:** 67 total − 35 counted = 32; upstream's tag list confirms 67 releases in v0.21.0–v0.55.0 (35 minor-line + 32 patch). The old figure failed to reconcile with the 67-release total used by KTD2 and Sources.
**Source:** review agent Coherence, 2026-12-10 headless doc-review (Adversarial independently flagged the same arithmetic)

## Requirements

**Upgrade and registry**
- R1. The fastcrw Deployment runs `ghcr.io/fastcrw/crw:0.55.0` on the canonical registry path.
- R2. Nothing in the repo references the legacy `ghcr.io/us/crw` path after this work (deployment, comments, docs) — exempting `docs/plans/` historical records and troubleshooting docs, which stay as-is.

**Configuration**
- R3. The ConfigMap is validated against the 0.55.0 config surface — no removed or renamed keys — and carries the four adopted knobs with rationale comments (KTD4).

**Renderer tier**
- R4. LightPanda runs 1.0.4 with the 1.x runtime contract (serve args, `--advertise-host` matching the ws_url host, telemetry disabled), and CDP connectivity from fastCRW is verified.

**MCP enablement**
- R5. A repo doc covers the MCP endpoint: transport, auth, tool surface (including valid-but-unadvertised formats), output bounding and the screenshot caveat, Hermes registration, and verification steps.
- R6. Hermes registers the fastCRW MCP server and an end-to-end `crw_scrape` call with `rawHtml` succeeds.

**Operational**
- R7. Traefik's websecure entrypoint carries explicit `respondingTimeouts` above fastCRW's server-side scrape ceiling (~305 s), so Traefik never cuts off a scrape first.

## Key Technical Decisions

### KTD1. Canonical image path, tag pin, digest verify

Pin `ghcr.io/fastcrw/crw:0.55.0` — the canonical path since the org rename; verified anonymously pullable. The old `ghcr.io/us/crw` is a PAT-authenticated best-effort mirror (`continue-on-error` in upstream's release workflow) and must not be trusted for a homelab pull path. Keep the repo convention of a version tag rather than a digest pin — the tag pull at deploy time is the verification, and the registry is the canonical source. The issue's quoted digest `sha256:dc4430a7…` is an arch-specific manifest figure, informational only; nothing in this plan gates on it. Before upgrading, capture the currently-running 0.20.0 digest (`sha256:56ac34c71cb0…`, from the live pod's imageID) as the emergency-rollback pin, recorded in this plan — not in a manifest comment (see U1.D3) — the legacy mirror is not a reliable rollback source.

#### KTD1.D1. No execution-time digest verification step
**Decision:** No separate digest-verification step at execution; the 0.55.0 tag pull at deploy time is the verification.
**Why:** The planned `docker manifest inspect` cross-check against the issue's `dc4430a7…` figure added process without authority — the registry is canonical (this KTD) and the issue's figure is informational. A failed tag pull surfaces loudly at rollout; ArgoCD reports ImagePullBackOff.
**Source:** user, 2026-12-11 doc-review walkthrough (review agents Coherence + Adversarial proposed a rewrite; the user dropped the check entirely as overengineering)

### KTD2. Single-jump upgrade, config surface carried over

Upgrade 0.20.0 → 0.55.0 in one step. The per-version review of all 67 releases found no staged-upgrade or migration requirements; the deployment is stateless (in-memory caches only, no PVC). Every ConfigMap key in use survives the jump with identical semantics — the only behavioral deltas are error-response shape (`error_code` → `errorCode`, v0.21.0), tighter error-code taxonomy (`response_too_large` 422, non-HTTP redirect 422), CORS now default-off (correct for server-to-server), and admin/metrics routes now requiring auth. Hermes consumes content, not error fields, but the shape change is flagged in Risks.

### KTD3. LightPanda 0.3.3 → 1.0.4 with the 1.x runtime contract

Since v0.45.0 the engine targets LightPanda 1.x (upstream pins `lightpanda/browser:1.0.4` as the tested release); 0.3.3 is untested against 0.55.0. The 1.x image changes the runtime contract: explicit `serve --host 0.0.0.0 --port 9222 --block-private-networks` args, `--advertise-host` set to the exact Service name in the ws_url (`lightpanda.fastcrw.svc.cluster.local` — 1.x answers CDP only when the Host header is an IP literal, `localhost:`, or the advertised host), and `LIGHTPANDA_DISABLE_TELEMETRY=true`. The fastcrw-side `lightpanda_timeout_ms` rises 2500 → 4000 to match the upstream 1.x budget. `--block-private-networks` is upstream-recommended hardening and duplicates our existing NetworkPolicy posture. Chrome-Stealth stays at `browserless/chromium:v2.27.0` — upstream still pins exactly that at 0.55.0.

### KTD4. Adopted config knobs

Four new-in-range settings are adopted now, decided in this plan rather than deferred, per user direction:

- `renderer.chrome_challenge_max_retries = 1` — upstream's A/B: p90 latency −15 %, success unchanged; retrying a live Turnstile challenge rarely succeeds.
- `renderer.chrome_pool.reserved_interactive_renders = 3` — reserves 3 of 4 pool slots for interactive scrapes (Hermes `web_extract`); at 0.20.0 the implicit reserve was pool÷4 = 1, so this preserves interactive priority while documenting it. Upstream does not document whether the reserve is a soft priority (idle reserved slots can serve batch) or a hard partition (batch permanently capped at pool − reserve); execution checks upstream docs/source, records the semantics in the ConfigMap comment, and reconsiders the value only if it proves a hard partition and batch tools (`crw_crawl`, `crw_map`) matter in practice.
- `[mcp] hide_credits = true` — `creditCost`/`creditsUsed` are SaaS-only noise in every self-hosted MCP response.
- `[mcp] hide_extract_without_llm = true` — no `[extraction.llm]` is configured, so the extract tools can't run; hiding them shrinks the tool list the model sees to tools that work.

Two settings intentionally ride their defaults and are documented instead of set: `[mcp] default_max_length = 15000` (sensible context guard; `screenshot` is never bounded regardless) and `search.safety_blocklist_url` (phishing screening fetches from `raw.githubusercontent.com`; our egress allows 443 internet).

#### KTD4.D1. Knob posture: adopt now, decide in plan

**Decision:** Adopt the new 0.55.0 settings in this plan with explicit values (KTD4), rather than carrying the ConfigMap over minimal and deferring knob decisions to implementation.
**Why:** The user rejected the minimal-carry-over recommendation — new settings must be decided during planning, not deferred, so the implementer inherits no open configuration choices.
**Source:** user, 2026-12-10 plan scoping ("Don't defer new settings, we need to decide them in this plan")

#### KTD4.D2. Reserve semantics recorded as an open execution check
**Decision:** `reserved_interactive_renders = 3` ships with its soft-vs-hard semantics explicitly unresolved in the KTD4 bullet; execution determines and records them in the ConfigMap comment.
**Why:** If upstream treats the reserve as a hard partition, the batch tools this same plan exposes via MCP registration (`crw_crawl`, `crw_map`) would run single-slot while three slots idle. Shipping the knob with the question attached — instead of an interactive-dominant assumption the plan itself contradicts — keeps the batch impact assessable rather than assumed.
**Source:** user, 2026-12-11 approved review agent Adversarial's proposal

### KTD5. Impersonated-HTTP tier stays enabled

The new in-process impersonated tier (real Chrome TLS fingerprint via wreq/BoringSSL, shipped on in the published image, sits between plain HTTP and the browser tiers, fires only on anti-bot walls) stays at its default ON. It is the anti-CAPTCHA recovery work the upgrade is motivated by, needs no capabilities or egress changes (port 443, same as every tier), and is invisible when untriggered.

### KTD6. Explicit Traefik respondingTimeouts on websecure

Set `respondingTimeouts` (read + write) on the websecure entrypoint to 320 s, above fastCRW's effective server-side ceiling (~305 s with `auto_extend_deadline_for_ladder`; server 504s after that). Traefik v3's default `writeTimeout` is 0 — unlimited — so nothing cuts long scrapes at the proxy today; the explicit 320 s is therefore a cap, not a widening. Public websecure routes tighten from unlimited to 320 s, and the pinned value insures against chart upgrades that could change the default. `respondingTimeouts` is entrypoint-level only in Traefik — no per-route scoping exists — so the setting necessarily covers every websecure route, including the public unauthenticated ones (wordpress-taegost, wordpress-dng, authentik); for them it is a net tightening. Exact Helm values syntax verified against the installed chart version at execution.

#### KTD6.D1. Framing corrected: cap + drift insurance, not widening
**Decision:** Keep U3 (`writeTimeout` 320 s on websecure), reworded: Traefik v3's unlimited default means the change caps every websecure route rather than widening a slow-request window. The Risks bullet and System-Wide Impact entry are reworded to match, and U3 gains the ordering constraint (land with or after U1, never before).
**Why:** The original premise — that implicit defaults might silently kill long scrapes — was false (default `writeTimeout` = unlimited), and the risk rationale wrongly claimed all websecure routes are internal/auth'd (the WordPress sites and authentik are public with `default-headers` only). Corrected facts: entrypoint-level scope is unavoidable, public routes get strictly tighter, fastCRW's own ~305 s server ceiling still governs its scrapes.
**Source:** user, 2026-12-11 doc-review walkthrough, option 1 on review agents Security-lens + Adversarial's finding

### KTD7. MCP enablement is Hermes-side runtime config plus repo docs

The `/mcp` endpoint cannot be disabled server-side — no enable flag exists; it is always mounted and gated by the same Bearer `[auth].api_keys` as REST (`/health` stays public). Enablement therefore means: register the server in Hermes's runtime MCP config (on its PVC, outside git — a manual step this plan documents), and document endpoint/auth/formats in the repo. No fastCRW manifest change and no NetworkPolicy change are needed for MCP: same pod, same port 3000, same renderers, same egress. Hermes already receives `FIRECRAWL_API_URL`/`FIRECRAWL_API_KEY` via SSH `SendEnv`; the MCP registration reuses the same key material. (errata, 2026-12-11: the agent actually loads these keys itself from `/opt/data/.env` on its PVC at runtime; the SSH `SendEnv` lines forward env agent→sandbox only — see `docs/fastcrw-mcp.md`.)

#### KTD.D1. Entire plan lands in a single PR
**Decision:** All units U1–U4 land as one PR — no multi-PR split, no partial merges. Each unit's Dependencies line carries a bound-by pointer to this entry. U5 verifies after merge.
**Why:** The plan was never authorized as multiple PRs; one changeset keeps the engine, renderer, ConfigMap, and timeout set atomic, and makes rollback a single `git revert` (see Risks).
**Source:** user, 2026-12-11 doc-review walkthrough ("One single PR unless I say otherwise")

## Scope Boundaries

**In scope:** fastcrw image + ConfigMap; LightPanda 1.0.4; Traefik websecure timeouts; MCP doc + Hermes registration; stale-reference cleanup.

**Out of scope:**
- Sandbox NetworkPolicy egress rule for Traefik direct curl — the issue directs this stay a separate change; even the MCP server doesn't cover raw header/asset fetches.
- `[extraction.llm]` configuration (would enable `summary` format + extract tools server-side).
- `crw-browse` stdio MCP server (separate binary, not part of crw-server).
- Proxy rotation, cloak budgets, monitoring/change-tracking (non-goals carried from the original deployment plan).
- Chrome-Stealth image bump (upstream still pins v2.27.0).

**Deferred to follow-up:**
- Screenshot-context guardrail for Hermes (prompt-side bounding of unbounded base64 screenshots) — observe usage first.
- `default_max_length` tuning beyond the 15 k default.
- Observing safety-blocklist fetch behavior in logs over the first week.

## Risks & Dependencies

- **LightPanda 1.x Host-header contract** — if `--advertise-host` doesn't exactly match the Host header fastCRW sends from the ws_url, 1.x refuses CDP and the tier silently degrades to Chrome-Stealth. Mitigation: U5 verifies a LightPanda-tier scrape and the escalation logs.
- **`errorCode` shape change (v0.21.0)** — any consumer parsing `error_code` breaks. Hermes surfaces errors to the model rather than parsing fields; verify one error-path response in U5.
- **Traefik timeout set on all websecure routes** — entrypoint-level scope is unavoidable (Traefik has no per-route responding timeouts) and covers the public unauthenticated routes too (wordpress-taegost, wordpress-dng, authentik — `default-headers` only). Net effect is a tightening: those routes move from Traefik v3's unlimited default `writeTimeout` to a 320 s cap. Accepted (KTD6.D1).
- **Rollback image availability** — 0.20.0 must come from node cache or the unreliable legacy mirror. Mitigation: capture the running digest (KTD1) before upgrade; rollback pins that digest.
- **Rollback is whole-PR, not image-flip** — reverting only the fastcrw image strands LightPanda 1.0.4 plus a ConfigMap keyed to 0.55.0 (`[mcp]`, challenge retries, reserve) against a 0.20.0 parser — an untested state. Rollback = `git revert` of the single PR (KTD.D1); ArgoCD `selfHeal` silently reverts any kubectl-level attempt anyway. The KTD1 digest verifies node-cache/mirror resolution only (U5 drill).
- **LightPanda 1.0.4 security-context drift** — 0.3.3's image is root-by-default; it ran non-root only because our Deployment enforces `runAsUser: 1000`. Verify 1.0.4 still runs correctly under an enforced non-root UID (no root-only entrypoint behavior) via the image-audit script before writing the new Deployment spec (repo rule: audit per image, never copy).
- **Upstream dependency:** LightPanda 1.x compatibility claims come from upstream's release notes and pinned compose — first in-cluster verification happens in U5.

#### Risks.D1. Rollback unit defined as the whole PR
**Decision:** The rollback recipe is `git revert` of the entire single PR (U1–U4 together); no partial image-only revert, no kubectl-level rollback.
**Why:** The smallest-revert instinct (image only) creates the forbidden 0.20.0 + LightPanda 1.0.4 + 0.55.0-ConfigMap pairing, and ArgoCD `selfHeal` makes cluster-side flips non-durable. The single-PR decision (KTD.D1) makes one revert the natural unit; the U3/U4 ride-along is runtime-harmless.
**Source:** user, 2026-12-11 approved review agent Feasibility's proposal (adapted to the single-PR directive)

#### Risks.D2. LightPanda 0.3.3 baseline restated
**Decision:** The security-context drift risk now records 0.3.3 as root-by-default with UID 1000 enforced by our manifest, and U2's audit question is reframed to "does 1.0.4 tolerate an enforced non-root UID".
**Why:** "0.3.3 ran as a non-root user" credited the image with what the Deployment's `securityContext` actually did; the drift comparison must reason from the true baseline (manifest-enforced vs image-default) or the audit checks the wrong thing.
**Source:** user, 2026-12-11 approved review agent Adversarial's proposal (round-1 finding, carried)

## Open Questions

None blocking. Execution-time unknowns (exact Helm `respondingTimeouts` syntax for the installed chart version; Hermes MCP client's Content-Type behavior — the server 400s on non-JSON) are recorded in their units.

## Assumptions

- Hermes's runtime MCP config accepts a generic HTTP server entry with custom headers (URL + `Authorization`), matching standard MCP client convention; upstream publishes no HTTP JSON example, so the registration shape is inferred from the documented endpoint + Bearer requirement.
- Interactive scrapes (Hermes `web_extract`) dominate today, but this plan itself adds batch tools (`crw_crawl`, `crw_map`) via MCP registration — `reserved_interactive_renders = 3` is correct for interactive-dominant use, and KTD4 records the soft-vs-hard semantics question so batch impact is assessed, not assumed.
- No `[extraction.llm]` will be configured in this plan's lifetime, so hiding extract tools loses nothing.
- Upstream's A/B results for `chrome_challenge_max_retries = 1` transfer to our workload.

#### Assumptions.D1. Interactive-dominant assumption scoped, not absolute
**Decision:** The interactive-dominant workload assumption now acknowledges the batch tools this plan adds and defers to KTD4's semantics check instead of standing alone.
**Why:** The old wording contradicted the plan's own MCP registration (batch tools exist the moment Hermes registers); pairing the assumption with the recorded semantics question keeps it honest without changing the knob.
**Source:** user, 2026-12-11 approved review agent Adversarial's proposal

## System-Wide Impact

- **Traefik (all websecure routes):** explicit 320 s response timeouts replace Traefik v3's unlimited default — public routes tighten from unlimited to a 320 s cap; fastCRW's ~305 s server ceiling still governs its own scrapes (KTD6.D1).
- **Hermes:** gains ~8 MCP tools (`crw_scrape`, `crw_crawl`, `crw_check_crawl_status`, `crw_map`, `crw_parse_file`, `crw_search`, `crw_enrich`, `crw_cancel_extract` is hidden with extract gating — final list from `tools/list` at registration). Model context surface grows; the 15 k bounding default is the guardrail.
- **ArgoCD:** two apps touched (`fastcrw`, `traefik`); no new applications, namespaces, or CRDs.
- **No state:** no PVCs, no databases, no migrations; caches (fetch cache, cf_clearance, renderer-preference learner) are in-memory and reset on pod restart — same as today.

## Acceptance Examples

- AE1. **Given** an upgraded fastCRW with Bearer auth, **when** Hermes calls `crw_scrape` with `formats: ["rawHtml"]`, **then** the result carries `data.rawHtml` (valid-but-unadvertised format).
- AE2. **Given** the same, **when** a `crw_scrape` runs a renderer ladder exceeding 300 s, **then** it completes without a Traefik 504 (fastCRW's own ~305 s ceiling still applies).
- AE3. **Given** no `Authorization` header, **when** POSTing JSON-RPC to `/mcp`, **then** the server rejects with its documented auth error, not a proxy error.
- AE4. **Given** LightPanda 1.0.4 with `--advertise-host` set, **when** fastCRW scrapes a JS-rendered page, **then** the LightPanda tier serves it (escalation logs show the ladder stopping at the LightPanda tier, not falling through to Chrome-Stealth on every request).

#### AE4.D1. Tier referenced by name, not number
**Decision:** AE4's parenthetical says "the LightPanda tier" instead of "tier 2".
**Why:** The 4-tier ladder's numbering is ambiguous (LightPanda is tier 3 one-indexed, index 2 zero-indexed) and contradicted the plan's own diagram; a verifier counting the wrong way passes on wrong evidence. Everywhere else in the plan already uses the tier name.
**Source:** user, 2026-12-11 approved review agent Coherence's proposal

## Documentation / Operational Notes

- New `docs/fastcrw-mcp.md` (U4) becomes the repo's MCP reference: endpoint, auth, tool surface, format caveats, registration, verification, timeout and blocklist notes.
- `docs/solutions/conventions/fastcrw-multi-service-deployment-pattern.md` image/version references refresh in U4.
- Rollback runbook fragment lives in U1's approach (digest pin from KTD1); promote to `docs/troubleshooting.md` only if exercised.

## High-Level Technical Design

```mermaid
flowchart TB
  H[Hermes agent] -->|REST web_extract / web_search| T
  H -->|MCP: crw_scrape, rawHtml + screenshots| T
  T[Traefik websecure\nrespondingTimeouts 320s] -->|:3000 REST + /mcp| F[fastcrw 0.55.0]
  F -->|tier 1| HTTP[plain HTTP fetch]
  HTTP -->|anti-bot wall| IMP[impersonated HTTP\nChrome TLS fingerprint]
  IMP -->|JS needed| LP[LightPanda 1.0.4\nCDP :9222\nadvertise-host gated]
  LP -->|escalate| CS[Chrome-Stealth\nbrowserless v2.27.0]
  F -->|/v1/search| SX[searxng.diceninjagaming.com]
```

Ladder order: HTTP → impersonated (only on walls) → LightPanda → Chrome-Stealth. MCP rides the same pod, port, auth, renderers, and egress as REST — no new network paths.

## Implementation Units

### U1. fastCRW image bump + ConfigMap update

**Goal:** fastcrw Deployment pins 0.55.0 on the canonical path; ConfigMap carries the validated surface plus adopted knobs.
**Requirements:** R1 (0.55.0 canonical pin), R2 (no legacy refs in manifests), R3 (validated config + knobs).
**Dependencies:** None — first unit. Bound by KTD.D1 (single PR: all units land in one PR).
**Files:**
- `apps/fastcrw/deployment-fastcrw.yaml` (image line + surrounding comments)
- `apps/fastcrw/configmap-fastcrw-config.yaml`
- `apps/fastcrw/deployment-lightpanda.yaml` (header comment only — stale unit pointer)
- `apps/fastcrw/deployment-chrome-stealth.yaml` (header comment only — stale unit pointer)
- `apps/fastcrw/ingressroute-fastcrw.yaml` (header comment only — stale unit pointer)

**Approach:**
1. Run the image audit (`.claude/skills/homelab-image-audit/audit.sh --image ghcr.io/fastcrw/crw:0.55.0 --type <type>`) — research says the Dockerfile is unchanged (no USER, port 3000, no capabilities), but the audit is the repo rule, and it confirms the `runAsUser: 1000` / cap-drop-ALL posture still holds.
2. Capture the running 0.20.0 digest from the live pod (`kubectl get pods -n fastcrw -o jsonpath='{.items[?(@.metadata.labels.app=="fastcrw")].status.containerStatuses[0].imageID}'`) as the emergency-rollback pin — recorded in this plan (KTD1 already carries `sha256:56ac34c71cb0…`); manifest comments stay lean (U1.D3).
3. Update the image line and refresh the stale 2026-06 deployment-plan unit pointers in every fastcrw manifest header: this file's "Dependencies: U2/U3/U4" line (rewrite to point at this plan), `deployment-lightpanda.yaml`'s pointer (this plan's U2), and `deployment-chrome-stealth.yaml` + `ingressroute-fastcrw.yaml` (no unit dependencies in this plan — set "none"). While in the fastcrw Deployment header, rewrite the renderer-ladder description to the 4-tier order (HTTP → impersonated HTTP → LightPanda → Chrome-Stealth — matches KTD5 and CONCEPTS.md).
4. ConfigMap: set `lightpanda_timeout_ms = 4000`, add `chrome_challenge_max_retries = 1`, add `reserved_interactive_renders = 3` under `[renderer.chrome_pool]`, add `[mcp]` section with `hide_credits = true` and `hide_extract_without_llm = true`. Each carries a one-line why comment per KTD4; the two riding defaults (`default_max_length`, `safety_blocklist_url`) get a comment noting they're deliberate, not overlooked.

**Patterns to follow:** existing comment style in `apps/fastcrw/configmap-fastcrw-config.yaml` (the `query_expand` comment is the model — decision + reason + pointer).
**Test expectation:** none — config-only manifests; syntax and policy enforced by the pre-commit suite (`/homelab-validate`), behavior verified in U5 on-cluster.

#### U1.D1. Header-refresh scope extended to all four fastcrw manifests
**Decision:** U1 step 4 refreshes the stale 2026-06-plan unit pointers in all four fastcrw manifests, not just the fastcrw Deployment.
**Why:** Three sibling manifests (`deployment-lightpanda.yaml`, `deployment-chrome-stealth.yaml`, `ingressroute-fastcrw.yaml`) carry the same dead references — their "U1/U2/U5" IDs mean 2026-06 plan units, conflicting with this plan's unit numbering, and no other unit touches those files.
**Source:** review agent Documentation, 2026-12-10 headless doc-review

#### U1.D2. Digest-verification step dropped
**Decision:** The old step 3 (verify 0.55.0 manifest digests and confirm the amd64 match with the issue's `dc4430a7…` before merging) is removed; steps renumbered. R1 loses its "digest-verified at execution time" clause and KTD1 is reworded (KTD1.D1).
**Why:** The check made a non-authoritative figure a merge gate — the registry is canonical per KTD1, and the user judged the cross-check overengineering. A failed tag pull already surfaces loudly at rollout.
**Source:** user, 2026-12-11 doc-review walkthrough (review agents Coherence + Adversarial flagged the gate; the user dropped the check entirely)

#### U1.D3. Rollback digest recorded in the plan, not a manifest comment
**Decision:** Step 2 captures the running 0.20.0 digest but records it in this plan (KTD1), not in the deployment comment.
**Why:** User direction — the rollback pin in a manifest comment is noise; the plan document is the sufficient record. R2's sweep correspondingly exempts `docs/plans/` and troubleshooting docs.
**Source:** user, 2026-12-11 doc-review walkthrough

#### U1.D4. Header refresh covers the renderer-ladder text
**Decision:** Step 3's header refresh also rewrites the fastcrw Deployment header's ladder description to the 4-tier order (U4 makes the matching pattern-doc change — U4.D3).
**Why:** After this upgrade the impersonated tier can answer anti-bot walls before LightPanda is invoked; leaving the header's 3-tier description means anyone debugging escalations reads a renderer model that no longer exists.
**Source:** user, 2026-12-11 approved review agent Documentation's proposal

### U2. LightPanda 1.0.4 upgrade

**Goal:** LightPanda runs the 1.x release the 0.55.0 engine is tested against, with the 1.x runtime contract.
**Requirements:** R4 (LightPanda 1.0.4 + verified CDP).
**Dependencies:** U1 (fastCRW image + timeout bump land together so the engine and renderer versions never straddle). Bound by KTD.D1 (single PR: all units land in one PR).
**Files:**
- `apps/fastcrw/deployment-lightpanda.yaml`

**Approach:**
1. Image-audit `lightpanda/browser:1.0.4` — confirm the image still runs correctly under our enforced `runAsUser: 1000` (0.3.3's image was root-by-default; the non-root posture came from our manifest — watch for root-only entrypoint behavior) and that the entrypoint now expects `serve` subcommand args (0.3.3 ran bare defaults).
2. Set image to `lightpanda/browser:1.0.4`; add args `serve`, `--host 0.0.0.0`, `--port 9222`, `--block-private-networks`, `--advertise-host lightpanda.fastcrw.svc.cluster.local`; add env `LIGHTPANDA_DISABLE_TELEMETRY=true`.
3. Comment the `--advertise-host` line with the 1.x Host-header rule (advertised host must equal the host in fastCRW's `renderer.lightpanda.ws_url` or CDP is refused) — this is the constraint a future rename will trip over.
4. Liveness/readiness stay TCP-9222 probes — unchanged.

**Patterns to follow:** the arg/env comment style in `apps/fastcrw/deployment-chrome-stealth.yaml` (env vars with why-comments).
**Test expectation:** none — manifest changes verified by pre-commit suite and U5 CDP checks.

### U3. Traefik websecure response timeouts

**Goal:** Explicit `respondingTimeouts` on websecure so Traefik outlives fastCRW's ~305 s scrape ceiling.
**Requirements:** R7 (explicit timeouts above scrape ceiling).
**Dependencies:** U1 — land with or after U1, never before (the 320 s cap must never predate the engine whose scrapes approach it); deploys via the `traefik` ArgoCD app in the same PR. Bound by KTD.D1 (single PR: all units land in one PR).
**Files:**
- `apps/traefik/values.yaml`

**Approach:** Set `respondingTimeouts.readTimeout` and `.writeTimeout` to `320s` scoped to the websecure port/entrypoint. Verify the exact nesting against the installed Traefik Helm chart version before writing (entrypoint-level `respondingTimeouts` placement has moved across chart majors) — `grep -A2 "chart:" apps/manifests/traefik.yaml` for the version. Comment cites the 305 s server-side ceiling and the "shortest hop wins" reasoning. Leave `idleTimeout` untouched.

**Patterns to follow:** existing commented values in `apps/traefik/values.yaml`.
**Test expectation:** none — config-only; Helm renders, Traefik restarts, U5 exercises a long scrape.

#### U3.D1. Ordering constraint recorded
**Decision:** U3's dependencies now require landing with or after U1, never before.
**Why:** The 320 s cap is sized against the 0.55.0 engine's ~305 s ceiling; deploying it first would cap an engine whose scrape budget hasn't been verified against the value. Under KTD.D1 (single PR) the two land simultaneously — the constraint records the invariant for any future split.
**Source:** user, 2026-12-11 approved review agent Adversarial's proposal (framing rewrite rode the finding-4 decision, KTD6.D1)

### U4. MCP documentation + stale-reference cleanup

**Goal:** The repo documents the MCP endpoint end-to-end; no file still points at the dead `us/` registry path.
**Requirements:** R5 (MCP doc), R2 (no legacy refs anywhere).
**Dependencies:** U1 (doc describes 0.55.0 behaviors — bounding, hidden extract tools). Bound by KTD.D1 (single PR: all units land in one PR).
**Files:**
- `docs/fastcrw-mcp.md` (new)
- `docs/solutions/conventions/fastcrw-multi-service-deployment-pattern.md` (image/version refs)
- Any remaining `grep -rn "us/crw" apps/ docs/` hits (deployment header comments are handled in U1; this sweeps the rest — `docs/plans/` historical records and troubleshooting docs are exempt per R2)

**Approach:** `docs/fastcrw-mcp.md` covers, in order: endpoint + transport (POST `/mcp`, JSON-RPC 2.0, protocol `2025-06-18`, stateless — no SSE/sessions); auth (`Authorization: Bearer <key>`, same `[auth].api_keys` as REST, `/health` public); tool surface from `tools/list` **plus** the valid-but-unadvertised formats (`rawHtml`, `screenshot`, `screenshot@fullPage`, `changeTracking`, `json`) with the caveat that the model won't spontaneously request them — prompt or tool-description override needed; output bounding (`default_max_length` 15 k per text field, `maxLength: 0` unbounded, `startIndex` resume, **screenshot never bounded** and returned doubled via text + structuredContent — the context-bloat warning); the Hermes registration block (URL + headers JSON, noting the shape follows standard MCP HTTP convention since upstream ships no JSON example); verification curls (initialize handshake, `tools/list`, a `rawHtml` scrape); the Traefik timeout dependency and the safety-blocklist fetch note. Pattern doc: update the two changed image-version rows (fastcrw `v0.19.0` → `0.55.0`, LightPanda `0.3.3` → `1.0.4`; the Chrome-Stealth row stays `v2.27.0`), the `github.com/us/crw` mention to the fastcrw org, the renderer-ladder prose to the 4-tier order (HTTP → impersonated HTTP → LightPanda → Chrome-Stealth — matching U1's Deployment-header rewrite), and — conditionally, per U2's audit outcome — the security-context table's LightPanda row to 1.0.4 facts (the fastcrw row too if the 0.55.0 audit surprises).

**Patterns to follow:** `docs/mariadb-backups.md` structure (purpose → how it works → operational procedures).
**Test expectation:** none — documentation; accuracy of every documented command is checked in U5.

#### U4.D1. Pattern-doc image-row wording disambiguated
**Decision:** U4 names the two changed image-version rows explicitly (fastcrw and LightPanda) and notes Chrome-Stealth stays `v2.27.0`.
**Why:** "The two image-version rows" was ambiguous — a reviewer read it as one row plus Chrome-Stealth and proposed dropping the LightPanda update. Both fastcrw and LightPanda versions change in this plan; naming them prevents the misread.
**Source:** review agent Adversarial, 2026-12-10 headless doc-review (finding applied with corrected fix — the agent's version omitted the LightPanda row)

#### U4.D2. Legacy-path sweep exemptions fixed
**Decision:** R2's sweep exempts `docs/plans/` historical records and troubleshooting docs — nothing else.
**Why:** User direction — plan files are point-in-time records that stay as-is; live docs and manifests must be clean. (A repo grep found zero non-`docs/plans/` hits today, so the exemption documents policy, not workload.)
**Source:** user, 2026-12-11 doc-review walkthrough

#### U4.D3. Pattern-doc ladder prose rewritten to 4 tiers
**Decision:** U4's pattern-doc pass rewrites the renderer-ladder prose to HTTP → impersonated HTTP → LightPanda → Chrome-Stealth, alongside the image-row and org updates.
**Why:** The pattern doc is the repo's canonical renderer record (paired with the Deployment header U1 now fixes — U1.D4); leaving 3-tier prose there contradicts CONCEPTS.md and misdirects escalation debugging after the upgrade.
**Source:** user, 2026-12-11 approved review agent Documentation's proposal

#### U4.D4. Security-context table row refresh added, conditional on U2's audit
**Decision:** U4 updates the pattern doc's security-context table LightPanda row per U2's image-audit outcome for 1.0.4 — and the fastcrw row if the 0.55.0 audit surprises.
**Why:** That table is the KB CLAUDE.md directs manifest authors to check; leaving 0.3.3 facts in it after 1.0.4 lands teaches future authors the wrong security posture.
**Source:** user, 2026-12-11 approved review agent Documentation's proposal

### U5. Deploy verification + Hermes MCP registration

**Goal:** Cluster-verified upgrade and a working Hermes → fastCRW MCP path.
**Requirements:** R1–R7 (the runtime checks behind every manifest change), R6 (Hermes registration end-to-end).
**Dependencies:** U1 (fastcrw 0.55.0), U2 (LightPanda 1.0.4), U3 (Traefik timeouts), U4 (the procedure doc being exercised). Bound by KTD.D1 (verifies the merged single PR).
**Files:** `docs/fastcrw-mcp.md` (executed as the procedure source; fixes discovered during verification land here).

**Approach:** After ArgoCD syncs both apps, work the checklist; register MCP in Hermes last. Registration is Hermes runtime config on its PVC (outside git) — follow the doc's registration block, reusing the existing `FIRECRAWL_API_KEY` value. If Hermes's MCP client mishandles Content-Type or timeouts, document the workaround in the doc — that's a finding, not a plan failure.

**Test scenarios:**
- **Health:** `curl https://fastcrw.taegost.com/health` → 200 (public, no auth).
- **Happy path scrape:** authenticated `POST /v1/scrape` (`formats: ["markdown"]` on a JS-light page) → markdown content; response error fields, if exercised, use `errorCode`. Covers AE-adjacent REST behavior.
- **LightPanda tier (AE4):** scrape a JS-rendered page; pod logs (`RUST_LOG=info`) show the ladder serving from the LightPanda tier, plus `curl http://lightpanda.fastcrw.svc.cluster.local:9222/json/version` answering the Service-name Host header — run from a pod the NetworkPolicy admits (the fastcrw pod itself via `kubectl exec`, or a debug pod labeled `app: fastcrw`; a generic debug pod is blocked).
- **Error shape:** unauthenticated `POST /v1/scrape` → auth error JSON; note `errorCode` field name for the doc.
- **MCP handshake (AE3 + doc commands):** unauthenticated POST to `/mcp` → server auth error; authenticated `initialize` + `tools/list` → tool list without extract tools (hidden per KTD4) and without `creditCost` fields anywhere.
- **MCP rawHtml (AE1):** authenticated `tools/call` of `crw_scrape` with `formats: ["rawHtml"]` → `data.rawHtml` present.
- **Long scrape (AE2):** a scrape that escalates the full ladder (or a deliberately slow page) completes without a 504 from Traefik; if the server's own ~305 s ceiling trips, that's fastCRW's 504 — distinct from a proxy cut.
- **Hermes end-to-end (R6):** after registration, Hermes lists the crw tools and a model-requested `crw_scrape` with `rawHtml` returns content; one `screenshot`-format call demonstrates (and documents) the unbounded base64 behavior.
- **Knob acceptance (R3):** two checks, because 0.55.0's config loader silently permits unknown fields (the only real unknown-key WARN is the `maybe_with_pool` browserless one — Trap 3 of `docs/solutions/best-practices/fastcrw-major-version-upgrade-traps.md`), so absence of unknown-key WARNs in startup logs proves nothing: (a) every key in `apps/fastcrw/configmap-fastcrw-config.yaml` validated against the pinned v0.55.0 config surface (`crates/crw-core/src/config.rs` / official config docs for the tag) — each committed key must exist in that surface; (b) behavioral spot-checks that knobs took effect — e.g. `hide_extract_without_llm` → the extract trio absent from a `tools/list` probe.
- **Traefik static config (R7):** read the Traefik Deployment's container CLI args — `kubectl get deployment -n traefik traefik -o jsonpath='{.spec.template.spec.containers[0].args}'` (read-only, no apply) — and confirm `--entryPoints.websecure.transport.respondingTimeouts.readTimeout=320s` and `--entryPoints.websecure.transport.respondingTimeouts.writeTimeout=320s` are present. Entrypoint `transport.respondingTimeouts` is static config and never appears in `/api/rawdata` (dynamic routing config only); the long-scrape test can't discriminate a dropped Helm key either (fastCRW 504s at ~305 s first).
- **Impersonated tier (KTD5):** scrape a known anti-bot-wall URL; escalation logs show the impersonated tier serving it with no LightPanda/Chrome-Stealth escalation for that request — same log-based tier assertion as the LightPanda check, one rung lower.
- **Rollback drill (paper):** determinate pass = `sudo crictl images --digests` shows the captured 0.20.0 digest (`sha256:56ac34c71cb0…`, KTD1) confirmed on every node the reverted pod could schedule to (or pre-pulled to those nodes — see the caveat). A `docker manifest inspect` 404/auth error against the legacy mirror is the expected answer, not a failure — rollback is node-cache-only, recorded as such. **Pullability caveat:** the implicit default `imagePullPolicy` (`IfNotPresent` for a non-`:latest` tag — no fastcrw manifest sets the field) makes pulls node-cache-local, and the memory-tier affinity is a soft preference (fastcrw prefers `memory-tier=small` — the anti-affinity posture belongs to lightpanda/chrome-stealth), so the reverted pod can land on any node, including one that never cached 0.20.0, then ImagePull-fail against the retiring `ghcr.io/us/crw` mirror. Before/at rollback, confirm the old digest on every node the pod could schedule to (`crictl`/`docker` image check per candidate node) or pre-pull `ghcr.io/us/crw@sha256:56ac34c71cb03d3365c7fcf2f39b84a97a4ac7c72e558eecfed4b39b59d767cf` to the nodes — presence on a single node is not enough.

**Verification:** every checklist item above green; `argocd app get fastcrw` and `traefik` Synced/Healthy; no ImagePullBackOff across a forced pod reschedule (`kubectl rollout restart` on both deployments) — proves the new path pulls clean, not from cache.

#### U5.D1. CDP curl rerouted to a NetworkPolicy-admitted pod
**Decision:** The LightPanda CDP version check runs from the fastcrw pod (`kubectl exec`) or a debug pod labeled `app: fastcrw` — not a generic in-namespace debug pod.
**Why:** The namespace NetworkPolicy only admits pods its selector matches; a plain debug pod gets blocked and the check fails for the wrong reason.
**Source:** user, 2026-12-11 approved review agents Feasibility and Adversarial's proposal

#### U5.D2. Rollback drill gets a determinate pass condition
**Decision:** Pass = node-side `sudo crictl images --digests` shows the captured 0.20.0 digest confirmed on every node the reverted pod could schedule to (or the digest pre-pulled to those nodes); mirror-side 404/auth error is the expected answer, recorded as node-cache-only.
**Why:** `docker manifest inspect` only reaches the PAT-auth'd legacy mirror and can never see node cache — as written the drill ended on an uninterpretable failure; and with the implicit default `imagePullPolicy` (`IfNotPresent` — no fastcrw manifest sets the field) making pulls node-cache-local, a digest present on only one node leaves every other candidate node an ImagePull-fail risk (see the Pullability caveat in the rollback-drill scenario above).
**Source:** user, 2026-12-11 approved review agent Test-doc's proposal

#### U5.D3. Knob-acceptance check added (config-surface validation + behavioral spot-check)
**Decision:** New verification item: every committed ConfigMap key validated against the pinned v0.55.0 config surface (`crates/crw-core/src/config.rs` / official config docs for the tag), plus behavioral spot-checks that knobs took effect (e.g. `hide_extract_without_llm` → extract trio absent from `tools/list`).
**Why:** Only two of four adopted knobs had acceptance evidence; typo'd or silently rejected keys would ship invisibly (R3). Startup-log absence of unknown-key WARNs proves nothing — 0.55.0's config loader silently permits unknown fields (the only real unknown-key WARN is the `maybe_with_pool` browserless one).
**Source:** user, 2026-12-11 approved review agent Test-doc's proposal

#### U5.D4. Traefik static-config check added
**Decision:** New verification item: the Traefik Deployment's container CLI args confirm websecure carries `respondingTimeouts` readTimeout and writeTimeout 320s.
**Why:** AE2's long scrape hits fastCRW's ~305 s ceiling before Traefik's 320 s, so it passes identically if the Helm key silently drops — the static config is the only discriminating evidence. `/api/rawdata` cannot serve that role: it exposes only dynamic routing config, and entrypoint `transport.respondingTimeouts` is static config that never appears there.
**Source:** user, 2026-12-11 approved review agent Test-doc's proposal

#### U5.D5. Impersonated-tier wall-scrape scenario added
**Decision:** New verification item: a known anti-bot-wall scrape asserts the impersonated tier served it with no browser escalation.
**Why:** The impersonated tier is the upgrade's headline motivation (Problem Frame, KTD5) and no AE exercised it — if it misfires, walls silently fall to browser tiers and every other check stays green.
**Source:** user, 2026-12-11 approved review agent Adversarial's proposal

---

## Sources & Research

- Release notes, all 67 versions 0.21.0 → 0.55.0: `https://github.com/fastcrw/crw/releases` (per-version table produced during planning; load-bearing entries cited in KTDs).
- Config surface diff, both tags: `https://raw.githubusercontent.com/fastcrw/crw/v0.55.0/config.docker.toml` vs `.../v0.20.0/config.docker.toml` (KTD2, KTD4).
- LightPanda 1.x contract and pinned digest: `.../v0.55.0/docker-compose.yml` (KTD3).
- Org rename + legacy mirror mechanics: `.../v0.55.0/.github/workflows/release.yml` (KTD1).
- MCP endpoint, auth, bounding, client setup: `https://docs.fastcrw.com/mcp`, `/mcp-clients/`, `/authentication`, `/configuration` (KTD7, U4).
- MCP handler internals (formats pass-through, no-session transport, 15 k bounding, unbounded screenshot): `.../v0.55.0/crates/crw-server/src/routes/mcp.rs`, `.../crates/crw-mcp-proto/src/lib.rs`, `.../crates/crw-core/src/types.rs`.
- Prior plan (original deployment, its non-goals now partially in scope): `docs/plans/2026-06-29-001-feat-fastcrw-stack-deployment-plan.md`.
- Live cluster state (imageID, pod ages, cached-image evidence) inspected 2026-12-10.
