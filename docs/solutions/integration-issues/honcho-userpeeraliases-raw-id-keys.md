---
title: "Honcho userPeerAliases Keys Are Raw Runtime IDs, Not Sanitized Peer Names"
date: "2026-11-30"
category: integration-issues
module: honcho
problem_type: integration_issue
component: hermes-plugin-honcho
severity: medium
symptoms:
  - "Desktop sessions write memory to a ghost peer (uid-10000) instead of the configured peer"
  - "Turn-start memory injection in Desktop chats shows a divergent representation; re-homed conclusions absent"
  - "user-scope honcho_context/honcho_search from Desktop returns the ghost peer's content"
  - "A userPeerAliases edit appears to do nothing (suspects: config not reloaded, gateway bypassing aliases via JWT)"
root_cause: config_error
resolution_type: config_change
applies_when:
  - "Mapping gateway runtime IDs to a canonical Honcho peer via userPeerAliases"
  - "Desktop/web sessions binding to unexpected uid-* peers"
tags:
  - honcho
  - hermes-agent
  - peer-identity
  - userpeeraliases
  - desktop-gateway
---

# Honcho `userPeerAliases` keys are raw runtime IDs, not sanitized peer names

## Problem

`userPeerAliases` maps gateway runtime identities to a canonical Honcho
peer. Mapping a Desktop surface with the key `"uid-10000"` — the peer
name visible in Honcho — has no effect: new Desktop sessions keep
writing to the `uid-10000` peer, memory injection diverges from other
surfaces, and the natural suspects (config not reloaded, gateway
bypassing aliases via JWT claims) are all wrong.

## Root Cause

hermes-plugin-honcho `session_peers.py` resolves the user peer in this
order (verified against upstream `main`, 2026-11-30):

1. pinned `peerName` (`pinUserPeer`)
2. `aliases.get(runtime_id)` — a **direct dict get on the raw runtime
   identity string, before sanitization**
3. `peerName`, if the machine owner is among the runtime IDs
4. the (prefixed) runtime identity, **sanitized**
5. configured `peerName`

Peer IDs are sanitized on the way out (`re.sub(r'[^a-zA-Z0-9_-]', '-')`),
and Desktop/web/phone surfaces identify the machine owner as
`uid:<container-UID>` — `machine_owner_id()` is
`f"uid:{os.getuid()}"`. The resolver therefore matches against
`uid:10000` (colon) while the peer that shows up in Honcho is
`uid-10000`, the sanitized ghost. A hyphenated alias key is compared to
the raw colon string, never matches, and resolution falls through to
branch 4: the sanitized raw ID — the ghost peer again.

Telegram's runtime ID (the numeric chat ID) contains no sanitizable
characters, so raw and sanitized coincide and either key form works
there — which is why the Telegram alias appeared to work while the
Desktop one "didn't".

## Solution

Key `userPeerAliases` by the **raw** runtime identity. For Desktop, that
is `uid:<UID of the agent container>` — colon included:

```json
"userPeerAliases": {
  "uid:10000": "your-peer-name",
  "uid-10000": "your-peer-name"
}
```

Then restart the agent (`honcho.json` loads at startup) and verify in a
**new chat** — peer binding is fixed at session creation, so existing
sessions keep their old binding no matter what the config says.

## Verification

Send a unique marker phrase in a new chat on the affected surface, then
check the binding from any session:

- Turn-start memory injection carries the canonical peer's
  representation (the ghost peer's divergent content disappears).
- `user`-scope context/search returns the canonical peer's content —
  identical to explicit `peer=<canonical>` queries.
- Raw messages index under the canonical peer ≈15 min after the turn
  (message writes are async; check on a later turn).

Confirmed 2026-11-30: two Desktop test chats bound to the ghost peer
with the hyphen key (config reload proven live — the Telegram alias from
the same edit took effect immediately); the first new Desktop chat after
adding the colon key + agent restart bound to the canonical peer.

## References

- [`session_peers.py`](https://github.com/plastic-labs/honcho/blob/main/hermes-plugin-honcho/session_peers.py) — `_resolve_user_peer_id`, `sanitize_peer_id`, `machine_owner_id`
- [`docs/troubleshooting/hermes.md`](../../troubleshooting/hermes.md) — incident write-up (2026-11-30)
- [`apps/honcho/README.md`](../../../apps/honcho/README.md) — Gateway Identity Mapping / raw-ID key pitfall
