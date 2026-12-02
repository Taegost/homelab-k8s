# Honcho — Manual Runbook

Self-hosted Honcho memory server (Plastic Labs) backing Hermes persistent
memory. Image versions and model aliases are deliberately **not** recorded
here — the deployment manifests and `configmap-honcho.yaml` are the source of
truth for anything that changes between upgrades.

> **Troubleshooting** (password reconciliation, tiktoken cache reload,
> extension re-creates, verification snippets):
> [`docs/troubleshooting/honcho.md`](../../docs/troubleshooting/honcho.md)

## Architecture

| Component | Image | Purpose |
|---|---|---|
| honcho-api | `ghcr.io/plastic-labs/honcho` (tag pinned in `deployment-honcho-api.yaml`) | HTTP API on port 8000 |
| honcho-deriver | `ghcr.io/plastic-labs/honcho` (tag pinned in `deployment-honcho-deriver.yaml`) | Background worker (`src.deriver`) |
| honcho-valkey | `valkey/valkey` (tag pinned in `deployment-honcho-valkey.yaml`) | Session cache on port 6379 |

Both Honcho containers run as UID/GID 100/100 (Debian `app` user). Valkey
runs as UID/GID 999. All drop ALL capabilities and deny privilege escalation.

## Initial Setup (one-time)

After ArgoCD syncs the new PVC, ConfigMap, and deployments, complete these
steps before the pods will start successfully.

### 1. Postgres Extensions

Honcho's Alembic migrations create extensions at startup, but the `honcho`
role is not a superuser (by design). Pre-create what migrations need:

- **pgvector** — always required. Fails with
  `permission denied to create extension "vector"` if missing.
- **btree_gin** — required for the message-search indexes introduced in
  Honcho v3.6.0. Missing it degrades gracefully (old indexes stay), but
  pre-creating gets the faster schema.

```bash
kubectl exec -n postgres $(kubectl get pod -n postgres -l role=primary -o jsonpath='{.items[0].metadata.name}') -- psql -U postgres -d honcho -c "CREATE EXTENSION IF NOT EXISTS vector; CREATE EXTENSION IF NOT EXISTS btree_gin;"
```

If the database is recreated, run this again before the honcho pods start.

### 2. tiktoken Tokenizer Cache

Honcho downloads tiktoken BPE merge files on first use, but the honcho
namespace has default-deny egress. A Longhorn RWX PVC
(`honcho-tiktoken-cache`) is mounted into both the API and deriver
deployments at `/home/app/.tiktoken_cache`, with `TIKTOKEN_CACHE_DIR`
pointing tiktoken at it. The one-time load procedure (and the reload
procedure if the PVC is ever recreated) lives in
[`docs/troubleshooting/honcho.md`](../../docs/troubleshooting/honcho.md).

---

## Embedding Dimension Limitation

pgvector's HNSW index has a hard limit of **2000 dimensions** for the `vector`
type. The configured embedding model must stay within that limit — check the
current model and dimensions in `configmap-honcho.yaml`.

If a future model requires more than 2000 dimensions, the options are:

- Use a ≤2000-dimension model (current approach)
- Use a larger model with MRL truncation to 2048 dimensions
- Skip the HNSW index entirely (sequential scan supports up to 16,000
  dimensions — fine for small datasets)
- Use the `halfvec` type (supports up to 4,000 dimensions with HNSW)

Changing the embedding model or dimensions after data exists requires a
destroy-and-rebuild — Honcho's `configure_embeddings.py` refuses to ALTER
columns that already contain non-null embeddings.
See [Honcho's docs](https://honcho.dev/docs/v3/contributing/changing-embeddings).

---

## Configuration Reference

`configmap-honcho.yaml` is the source of truth for all values below. Model
names are LiteLLM proxy aliases (defined in the LiteLLM database, not in
git) — do not hardcode them anywhere else.

### ConfigMap (`configmap-honcho.yaml`)

Non-sensitive values shared by both API and Deriver via `envFrom`:

| Variable | Purpose |
|---|---|
| `AUTH_USE_AUTH` | JWT authentication required for API access |
| `CACHE_ENABLED` / `CACHE_URL` | Valkey session cache, cluster-internal address |
| `LLM_OPENAI_BASE_URL` | LiteLLM proxy (external HTTPS via Traefik) |
| `DERIVER_MODEL_CONFIG__MODEL` | Deriver extraction (conclusion derivation) — cost tier |
| `SUMMARY_MODEL_CONFIG__MODEL` | Session summaries — cost tier |
| `EMBEDDING_MODEL_CONFIG__*` | Embedding transport/model/base URL — **immutable after first deployment**; changing requires destroy-and-rebuild (see above) |
| `EMBEDDING_VECTOR_DIMENSIONS` | Must match embedding model output |
| `DIALECTIC_LEVELS__*__MODEL_CONFIG__*` | Per-level dialectic model overrides |
| `TELEMETRY_ENABLED` | Disabled — homelab, not SaaS |
| `METRICS_ENABLED` | Prometheus metrics on port 9090 |

**Why every module has an explicit model override:** Honcho's built-in
defaults target OpenAI directly with a model our LiteLLM proxy does not
route, and `LLMSettings` silently ignores unknown `LLM_*` env vars — there
is no global default-model setting. Each module (deriver, summary, dialectic
levels, dream) gets its own override routing through LiteLLM.

**Dialectic tiers:** lower levels (minimal, low) run the cost-effective
alias; higher levels (medium, high, max) run the flagship alias for deeper
reasoning quality. Dream models are configured separately in the Deriver
manifest (`deployment-honcho-deriver.yaml`).

**Retention note (v3.7.0+):** `DREAM_HISTORY_RETENTION_DAYS` now defaults to
unset = indefinite retention. Set it (1–3650) to restore the old pruning
behavior.

### Secrets (SealedSecret `honcho` in `honcho` namespace)

| Secret Key | Env Var | Notes |
|---|---|---|
| `database-url` | `DB_CONNECTION_URI` | Full Postgres connection string |
| `jwt-secret` | `AUTH_JWT_SECRET` | Generate with `openssl rand -hex 32` |
| `llm-api-key` | `LLM_OPENAI_API_KEY` | LiteLLM API key (prefixed `sk-`) |

### Deployment-Specific Variables

| Variable | API Pod | Deriver Pod |
|---|---|---|
| `DERIVER_ENABLED` | `"false"` | `"true"` |
| `TIKTOKEN_CACHE_DIR` | `/home/app/.tiktoken_cache` | `/home/app/.tiktoken_cache` |

### Dream Consolidation Tuning

The deriver runs "dream" consolidation jobs in the background. These settings
control when and how aggressively consolidation runs. Defaults vary by
Honcho version — check the release notes before relying on the numbers:

| Variable | Purpose |
|---|---|
| `DREAM_DOCUMENT_THRESHOLD` | Documents before first dream triggers |
| `DREAM_MIN_HOURS_BETWEEN_DREAMS` | Minimum interval between dreams |
| `DREAM_MAX_TOOL_ITERATIONS` | Max LLM calls per dream session |
| `DERIVER_WORKERS` | Threads within the pod (not replicas) |

---

## Resource Limits

### honcho-api

| Resource | Request | Limit |
|---|---|---|
| CPU | 100m | 1000m |
| Memory | 256Mi | 512Mi |

### honcho-deriver

| Resource | Request | Limit |
|---|---|---|
| CPU | 100m | 500m |
| Memory | 256Mi | 512Mi |

### honcho-valkey

| Resource | Request | Limit |
|---|---|---|
| CPU | 10m | 200m |
| Memory | 48Mi | 192Mi |

Valkey maxmemory is capped at 96mb with `allkeys-lru` eviction. No persistence
(cache-only; Honcho rebuilds state from Postgres on restart).

---

## NetworkPolicy

### honcho-api

| Direction | Source/Destination | Ports |
|---|---|---|
| Ingress | `traefik` namespace (Traefik pod) | TCP/8000 |
| Ingress | `hermes-agent` namespace | TCP/8000 |
| Egress | `kube-system` (DNS) | UDP+TCP/53 |
| Egress | `postgres` namespace | TCP/5432 |
| Egress | `honcho` namespace (Valkey) | TCP/6379 |
| Egress | `traefik` namespace (LiteLLM via Traefik) | TCP/443 |

### honcho-deriver

| Direction | Source/Destination | Ports |
|---|---|---|
| Egress | `kube-system` (DNS) | UDP+TCP/53 |
| Egress | `postgres` namespace | TCP/5432 |
| Egress | `honcho` namespace (Valkey) | TCP/6379 |
| Egress | `traefik` namespace (LiteLLM via Traefik) | TCP/443 |

### honcho-valkey

| Direction | Source/Destination | Ports |
|---|---|---|
| Ingress | `honcho` namespace | TCP/6379 |

Valkey has no authentication — isolation is network-level only.
See `apps/honcho/convention-valkey-no-auth.md`.

---

## Sync-Wave Ordering

| Resource | Wave | Namespace | Rationale |
|---|---|---|---|
| `honcho-db-credentials` SealedSecret | `-3` | `postgres` | CNPG reads password at role creation |
| CNPG Database CRD | `-1` | `postgres` | Creates database + role after secret decrypts |
| `honcho` SealedSecret | `-1` | `honcho` | Must decrypt before Deployments at wave 0 |
| All other resources | `0` | `honcho` | Default wave |

---

## Verification

After the initial setup steps are complete, see the verification snippets in
[`docs/troubleshooting/honcho.md`](../../docs/troubleshooting/honcho.md):
pod status, API health, deriver logs, extension presence, Valkey ping, and
Hermes→honcho-api connectivity.

---

## Hermes Integration

Hermes connects to Honcho for persistent memory and personalization via the
`hermes memory setup honcho` CLI command. The NetworkPolicy already allows
ingress from the `hermes-agent` namespace to `honcho-api` on port 8000.

Hermes-side `honcho.json` is git-managed as a ConfigMap — see
`apps/hermes-agent/configmap-hermes-agent-honcho-config.yaml`.

### Step 1: Add Environment Variable

Add `HONCHO_API_KEY` to the hermes-agent deployment
(`apps/hermes-agent/deployment-hermes-agent.yaml`):

```yaml
# ── Honcho Memory Backend ──────────────────────────────────────
- name: HONCHO_API_KEY
  valueFrom:
    secretKeyRef:
      name: hermes-honcho-api-key
      key: honcho-api-key
```

When Honcho has auth enabled (`AUTH_USE_AUTH: "true"`), the `HONCHO_API_KEY`
value must be a JWT token **signed with** the server's `AUTH_JWT_SECRET` — not
the raw secret itself. If auth is disabled, `HONCHO_API_KEY` can be left blank.

Honcho uses **custom JWT claims** ([`JWTParams`](https://github.com/plastic-labs/honcho/blob/main/src/security.py)),
not standard `sub`/`iat`/`exp` claims:

| Claim | Type | Purpose |
|---|---|---|
| `ad` | bool | Admin flag — bypasses all permission checks |
| `t` | string | Timestamp (ISO 8601) — used for uniqueness, not security |
| `w` | string | Workspace name (optional) |
| `p` | string | Peer name (optional) |
| `s` | string | Session name (optional) |

For Hermes, we need an admin JWT (`ad: true`) which grants full access. Do NOT
include standard `exp`/`iat` claims — PyJWT validates `exp` as a Unix timestamp
before Honcho sees the token, causing "Invalid JWT" errors.

To generate the JWT, use Honcho's built-in `generate_jwt.py` script:

```bash
# 1. Generate an admin JWT using the script inside the running Honcho container
JWT=$(kubectl exec -n honcho deployment/honcho-api -- python /app/scripts/generate_jwt.py --admin --print-only)

# 2. Create the plaintext secret (sync-wave -1 so it decrypts before the
#    Deployment at wave 0)
cat > apps/hermes-agent/secret-hermes-honcho-api-key.yaml <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: hermes-honcho-api-key
  namespace: hermes-agent
  annotations:
    argocd.argoproj.io/sync-wave: "-1"
type: Opaque
stringData:
  honcho-api-key: "$JWT"
EOF

# 3. Seal and clean up
kubeseal --format yaml < apps/hermes-agent/secret-hermes-honcho-api-key.yaml > apps/hermes-agent/sealedsecret-hermes-honcho-api-key.yaml
rm apps/hermes-agent/secret-hermes-honcho-api-key.yaml
```

The script is available in the container at `/app/scripts/generate_jwt.py`. Run
it with `--help` for all options (`--admin`, `--expires`, `--workspace`, etc.).

### Step 2: Run the Memory Setup CLI

After ArgoCD syncs the env var, exec into the Hermes pod and run the setup:

```bash
# Interactive wizard — select "honcho" from the provider list
kubectl exec -it -n hermes-agent deployment/hermes-agent -- hermes memory setup

# Or direct activation
kubectl exec -it -n hermes-agent deployment/hermes-agent -- hermes memory setup honcho
```

For a self-hosted Honcho instance, the wizard will ask for the base URL. Use
the cluster-internal address:

```
http://honcho-api.honcho.svc.cluster.local:8000
```

### Step 2a: Gateway Identity Mapping

The setup wizard detects connected gateway platforms (e.g., Telegram) and asks
"who talks to this gateway?". For a single-user homelab, pick **"just me"** —
this sets `pinUserPeer: true`, collapsing all gateway users to the configured
`peerName`. Picking "me + other people" maps specific runtime IDs via
`userPeerAliases` instead, which is needed for multi-user setups — and for keeping one canonical peer across multiple surfaces (see the pitfall below).

#### Pitfall: `userPeerAliases` keys are raw runtime IDs, not peer names

The plugin resolves a session's user peer by looking up the surface's
**raw runtime identity** in `userPeerAliases` — a direct dict get,
**before any sanitization** — and sanitizes only afterwards. Honcho peer
names are sanitized (`[^a-zA-Z0-9_-]` → `-`), so the peer name you see
is not necessarily the string the resolver matched against.

This bites Desktop/web/phone surfaces: Hermes identifies the machine
owner there as `uid:<agent-container-UID>` — **colon included**
(`machine_owner_id()` in the plugin is `f"uid:{os.getuid()}"`). With
agent container UID 10000 the runtime ID is `uid:10000`, the peer that
appears in Honcho is `uid-10000` (its sanitized ghost), and an alias
keyed `"uid-10000"` **silently never matches** — sessions keep writing
to the ghost peer. Telegram is immune by accident: its runtime ID (the
numeric chat ID) contains no sanitizable characters, so raw and
sanitized forms are the same string.

**Workaround — key the alias by the raw runtime identity:**

```json
"userPeerAliases": {
  "uid:10000": "your-peer-name",
  "uid-10000": "your-peer-name"
}
```

- The hyphen key is dead weight — it can never match. Keep it only as
  documentation of the ghost peer's name.
- `pinUserPeer: true` (the wizard's "just me") sidesteps the lookup
  entirely — the pinned `peerName` wins before aliases are consulted —
  at the cost of collapsing all gateway users into one peer.
- After editing `honcho.json`: **restart the agent** (config loads at
  startup), then verify in a **new chat** — peer binding is decided at
  session creation; existing sessions keep their old binding regardless
  of config.
- Diagnostic if a surface still binds wrong: send a distinctive marker
  phrase in a new chat on that surface, then check where it landed
  (turn-start memory injection and `user`-scope search both reveal the
  bound peer; raw message indexing is async, ≈15 min after the turn).
  Still a ghost peer → the raw key didn't match; re-check the raw ID.

Incident record and full resolver analysis:
[`docs/troubleshooting/hermes.md`](../../docs/troubleshooting/hermes.md)
(2026-11-30). Convention doc:
[`docs/solutions/integration-issues/honcho-userpeeraliases-raw-id-keys.md`](../../docs/solutions/integration-issues/honcho-userpeeraliases-raw-id-keys.md).

### Step 3: Verify

> **Note:** `hermes honcho` subcommands are only available after Honcho is
> activated as the memory provider — Step 2 must complete successfully first.

```bash
# Check connection status and config
kubectl exec -it -n hermes-agent deployment/hermes-agent -- hermes honcho status
```

### Post-Setup Configuration

After setup, these CLI commands tune Honcho's behavior:

| Command | Purpose |
|---|---|
| `hermes honcho mode` | Recall mode: `hybrid`, `context`, or `tools` |
| `hermes honcho strategy` | Session strategy: `per-session`, `per-directory`, `per-repo`, `global` |
| `hermes honcho tokens` | Token budget for context and dialectic |
| `hermes honcho peer` | Show/update peer names and reasoning level |
| `hermes honcho identity` | Seed the AI peer's Honcho identity |
| `hermes honcho sync` | Sync Honcho config to all existing profiles |
| `hermes honcho peers` | Show peer identities across all profiles |
| `hermes honcho sessions` | List known Honcho session mappings |
| `hermes honcho map` | Map current directory to a Honcho session name |
| `hermes honcho enable` | Enable Honcho for the active profile |
| `hermes honcho disable` | Disable Honcho for the active profile |

> **GitOps caveat:** with `honcho.json` mounted read-only from the ConfigMap,
> `hermes honcho enable`/`disable` cannot persist the toggle. Edit
> `configmap-hermes-agent-honcho-config.yaml` and let ArgoCD sync instead.

### References

- [Honcho Memory](https://hermes-agent.nousresearch.com/docs/user-guide/features/honcho) — Hermes docs
- [Memory Providers](https://hermes-agent.nousresearch.com/docs/user-guide/features/memory-providers) — full provider list
