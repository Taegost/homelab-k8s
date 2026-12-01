# Honcho Troubleshooting

Operational troubleshooting for the Honcho memory server (`apps/honcho/`).
Setup and configuration reference live in `apps/honcho/README.md`.

---

## pgvector Extension Missing (fresh or recreated database)

### Symptoms

honcho-api / honcho-deriver pods crash-loop on startup. Logs show the Alembic
migration failing:

```
ERROR: permission denied to create extension "vector"
HINT: Must be superuser to create this extension.
```

### Root Cause

Honcho's Alembic migrations run `CREATE EXTENSION IF NOT EXISTS vector` on
startup. The pgvector extension requires PostgreSQL superuser to create, but
the `honcho` role is not a superuser (by design — CNPG managed role).

### Fix

Pre-create the extension as superuser:

```bash
kubectl exec -n postgres $(kubectl get pod -n postgres -l role=primary -o jsonpath='{.items[0].metadata.name}') -- psql -U postgres -d honcho -c "CREATE EXTENSION IF NOT EXISTS vector;"
```

If the database is ever dropped and recreated, run this again before the
honcho pods start.

---

## btree_gin Extension Missing (Honcho ≥ v3.6.0 upgrades)

### Symptoms

After upgrading Honcho to v3.6.0 or later, logs mention the new message-search
indexes not being created, or search falls back to the old indexes.

### Root Cause

v3.6.0's migrations want `btree_gin` for the tenant-leading message search
indexes. Like pgvector, it may need superuser depending on your Postgres
version and role grants. The migration degrades gracefully — "where the
migration role can't create it, the old indexes stay and search works as
before" (v3.6.0 release notes) — but you only get the faster indexes if the
extension exists.

### Fix

Pre-create before syncing the upgrade:

```bash
kubectl exec -n postgres $(kubectl get pod -n postgres -l role=primary -o jsonpath='{.items[0].metadata.name}') -- psql -U postgres -d honcho -c "CREATE EXTENSION IF NOT EXISTS btree_gin;"
```

---

## tiktoken Tokenizer Cache (PVC recreated)

### Background

Honcho imports Python's `tiktoken` at startup. Tiktoken downloads BPE merge
files from `openaipublic.blob.core.windows.net` on first use. The honcho
namespace has default-deny egress, so these downloads are blocked by
NetworkPolicy. A Longhorn RWX PVC (`honcho-tiktoken-cache`) is mounted at
`/home/app/.tiktoken_cache` in both the API and deriver deployments, and
`TIKTOKEN_CACHE_DIR` points tiktoken at it.

Tiktoken caches files by SHA-1 hash of the download URL, not by filename:

| Purpose | File | Cache hash (SHA-1 of URL) |
|---|---|---|
| `text-embedding-3-small` embeddings | `cl100k_base.tiktoken` | `9b5ad71b2ce5302211f9c61530b329a4922fc6a4` |
| General LLM tokenization | `o200k_base.tiktoken` | `fb374d419588a4632f3f557e76b4b70aebbca790` |

### Symptoms

Pods hang or fail at startup with connection errors to
`openaipublic.blob.core.windows.net` — tiktoken cannot fetch encodings and
egress is denied.

### Fix

This only needs repeating if the `honcho-tiktoken-cache` PVC itself is
recreated. Reload both files:

```bash
# 1. Download both tokenizer files locally
curl -fsSL https://openaipublic.blob.core.windows.net/encodings/cl100k_base.tiktoken -o /tmp/cl100k_base.tiktoken
curl -fsSL https://openaipublic.blob.core.windows.net/encodings/o200k_base.tiktoken -o /tmp/o200k_base.tiktoken

# 2. Verify the downloads
ls -lh /tmp/cl100k_base.tiktoken /tmp/o200k_base.tiktoken

# 3. Create a temporary pod that mounts the PVC
kubectl run tiktoken-loader -n honcho --image=busybox --restart=Never --overrides='{"spec":{"containers":[{"name":"tiktoken-loader","image":"busybox","command":["sleep","3600"],"volumeMounts":[{"name":"tiktoken-cache","mountPath":"/cache"}]}],"volumes":[{"name":"tiktoken-cache","persistentVolumeClaim":{"claimName":"honcho-tiktoken-cache"}}]}}' && kubectl wait --for=condition=Ready pod/tiktoken-loader -n honcho --timeout=30s

# 4. Copy both files into the PVC via the temporary pod,
#    using the SHA-1-of-URL cache hashes from the table above
kubectl cp /tmp/cl100k_base.tiktoken honcho/tiktoken-loader:/cache/9b5ad71b2ce5302211f9c61530b329a4922fc6a4
kubectl cp /tmp/o200k_base.tiktoken honcho/tiktoken-loader:/cache/fb374d419588a4632f3f557e76b4b70aebbca790

# 5. Clean up and restart
kubectl delete pod -n honcho tiktoken-loader
kubectl rollout restart deployment -n honcho honcho-api
kubectl rollout restart deployment -n honcho honcho-deriver
kubectl get pods -n honcho
```

---

## Database Password Reconciliation

### Symptoms

Pods fail with:

```
FATAL: password authentication failed for user "honcho"
```

### Root Cause

CNPG manages the `honcho` role password declaratively via the
`honcho-db-credentials` secret in the `postgres` namespace. If the secret is
deleted and recreated (e.g., during re-sealing), CNPG may not automatically
update the role password in PostgreSQL.

### Fix

Manually set the password in PostgreSQL to match the secret:

```bash
kubectl exec -n postgres $(kubectl get pod -n postgres -l role=primary -o jsonpath='{.items[0].metadata.name}') -- psql -U postgres -c "ALTER ROLE honcho PASSWORD '<password>';"
```

The password must match what's in the `honcho-db-credentials` secret.

---

## Verification Snippets

```bash
# API health
kubectl exec -n honcho deployment/honcho-api -- curl -sf http://localhost:8000/health

# Deriver running
kubectl logs -n honcho deployment/honcho-deriver --tail=20

# pgvector present
kubectl exec -n postgres $(kubectl get pod -n postgres -l role=primary -o jsonpath='{.items[0].metadata.name}') -- psql -U postgres -d honcho -c "SELECT * FROM pg_extension WHERE extname = 'vector';"

# Valkey responding
kubectl exec -n honcho deployment/honcho-valkey -- valkey-cli ping

# Hermes can reach honcho-api
kubectl exec -n hermes-agent deployment/hermes-agent -- curl -sf http://honcho-api.honcho.svc.cluster.local:8000/health
```
