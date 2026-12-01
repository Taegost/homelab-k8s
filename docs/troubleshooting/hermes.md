# Hermes Agent Troubleshooting

## Terminal Tool SSH Configuration Error (2026-08-10)

### Issue
After upgrading to Hermes 0.19.0, the terminal tool failed with:
```
ValueError: SSH environment requires ssh_host and ssh_user to be configured
```

### Root Cause
Hermes 0.19.0 changed the configuration parameter names for the SSH terminal backend. The old parameter names (without the `ssh_` prefix) were no longer recognized.

**Old config.yaml (broken):**
```yaml
terminal:
  backend: ssh
  host: hermes-sandbox.hermes-agent.svc.cluster.local
  user: hermes
  key: /opt/data/.ssh/id_ed25519
  port: 22
```

**New config.yaml (fixed):**
```yaml
terminal:
  backend: ssh
  ssh_host: hermes-sandbox.hermes-agent.svc.cluster.local
  ssh_user: hermes
  ssh_key: /opt/data/.ssh/id_ed25519
  ssh_port: 22
```

### Fix Applied
Updated `/opt/data/config.yaml` on the PVC to use the new parameter names with the `ssh_` prefix.

### Verification
```bash
# Test SSH connection directly
kubectl exec -n hermes-agent deployment/hermes-agent -- \
  ssh -o StrictHostKeyChecking=no -i /opt/data/.ssh/id_ed25519 -p 22 \
  hermes@hermes-sandbox.hermes-agent.svc.cluster.local echo "SSH OK"

# Test terminal tool via Python
kubectl exec -n hermes-agent deployment/hermes-agent -- bash -c '
  cd /opt/hermes && python3 -c "
  import yaml
  from tools.environments.ssh import SSHEnvironment
  with open(\"/opt/data/config.yaml\") as f:
      config = yaml.safe_load(f)
  term = config.get(\"terminal\", {})
  env = SSHEnvironment(
      host=term.get(\"ssh_host\", \"\"),
      user=term.get(\"ssh_user\", \"\"),
      port=term.get(\"ssh_port\", 22),
      key_path=term.get(\"ssh_key\", \"\"),
  )
  result = env.execute(\"echo SSH_OK\")
  print(f\"Result: {result}\")
  env.cleanup()
"'
```

### Notes
- The Service `hermes-sandbox` maps port 22 → targetPort 2222
- The sandbox container runs sshd on port 2222
- The SSH client and config.yaml should use port 22 (the Service port)
- No changes needed to the ConfigMap or deployment manifests

### Related
- Hermes 0.19.0 release notes (if available)
- SSH backend documentation: https://hermes-agent.nousresearch.com/docs/user-guide/configuration/

---

## Honcho peer routing: Desktop sessions bound to a ghost `uid-10000` peer (2026-11-30)

### Issue

Each Hermes gateway surface (Telegram, Desktop) resolves the "user" peer
for a session at session creation. Desktop sessions kept binding to a
peer named `uid-10000` even after `userPeerAliases` in the agent
container's `honcho.json` contained `"uid-10000": "taegost"`. Symptoms:

- New Desktop chats inject the ghost peer's memory context, not the
  canonical peer's — re-homed conclusions absent from Desktop sessions
  while Telegram sessions see them.
- `user`-scope `honcho_context`/`honcho_search` from a Desktop session
  return the ghost peer's data; `user` ≠ canonical peer.
- Raw Desktop messages index server-side under `uid-10000` only
  (≈15 min after the turn completes — message writes are async).

### Root Cause

Read from the hermes-plugin-honcho source
([`session_peers.py`](https://github.com/plastic-labs/honcho/blob/main/hermes-plugin-honcho/session_peers.py),
verified against upstream `main` on 2026-11-30):

1. **Alias lookup happens on the RAW runtime identity, before
   sanitization:** `aliases.get(runtime_id)` — a direct dict get.
2. **Peer IDs are sanitized after resolution:**
   `sanitize_peer_id` is `re.sub(r'[^a-zA-Z0-9_-]', '-', id_str)` —
   `:` becomes `-`.
3. **Desktop/web/phone surfaces identify the machine owner as
   `uid:<n>`:** `machine_owner_id()` returns `f"uid:{os.getuid()}"`
   (agent container UID 10000 → `uid:10000`).

So the runtime identity string is `uid:10000` **with a colon**; the peer
name `uid-10000` that appears in Honcho is the *sanitized ghost* of that
string. An alias keyed `"uid-10000"` (hyphen) is checked against the raw
`uid:10000`, never matches, and the resolver falls through to
`sanitize(runtime_id)` → ghost peer. Telegram worked immediately because
its runtime ID (the numeric chat ID) contains no sanitizable characters —
raw and sanitized forms are the same string.

Resolution order in the plugin's own docstring, for reference:

```
pinned peerName -> alias of a runtime identity -> peerName for the
machine owner -> (prefixed) runtime identity -> configured peerName
```

(The machine-owner→peerName branch exists in current upstream source but
did not fire in this deployment — either the deployed image predates it
or the loaded `peerName` was empty. `hermes honcho status` inside the
agent container shows which honcho.json was loaded.)

### Fix

1. Key the alias by the **raw** runtime identity, colon and all
   (a hyphen key alongside is harmless — it just never matches):

   ```json
   "userPeerAliases": {
     "uid:10000": "taegost",
     "uid-10000": "taegost"
   }
   ```

2. **Restart the agent** — `honcho.json` is loaded at startup.
3. **Open a NEW chat** to test — peer binding is fixed at session
   creation; pre-existing sessions keep their old binding regardless of
   config.

### Verification

Send a distinctive marker phrase in a genuinely new chat on the affected
surface, then from any session check which peer the memory tools resolve
to:

- Turn-start memory context injection should carry the canonical peer's
  representation (the ghost peer's divergent content disappears).
- `user`-scope context/search should match the canonical peer's content.
- Raw message indexing lands ≈15 min after the turn; searchable
  server-side under the expected peer.

Confirmed 2026-11-30: two Desktop test chats bound to `uid-10000` with
the hyphen key (config reload proven live — the Telegram alias from the
same edit took effect immediately), and the first Desktop chat after the
colon-key edit + agent restart bound to the canonical peer.

### Notes

- Explicit-peer tools (`honcho_conclude`/`honcho_search` with
  `peer=<name>`) were never affected — only the *default* session
  binding was.
- No stray-peer cleanup was needed: the ghost `uid-10000` peer keeps its
  history; it is simply no longer written to.
- Related: [`apps/honcho/README.md`](../../apps/honcho/README.md) —
  "Gateway Identity Mapping" / raw-runtime-ID key pitfall, and
  [`docs/solutions/integration-issues/honcho-userpeeraliases-raw-id-keys.md`](../solutions/integration-issues/honcho-userpeeraliases-raw-id-keys.md).
