#!/usr/bin/env bash
# Verify IngressRoute consistency rules.
# Usage: ./ingressroute-check.sh
set -euo pipefail

echo "=== IngressRoute Consistency ==="

# Internal routes in traefik namespace — must have default-whitelist middleware.
# Classification uses the IngressRoute's OWN metadata.namespace (YAML-parsed),
# NOT a raw grep for "namespace: traefik" — app-namespace routes reference
# traefik-namespace middlewares (default-headers, authentik) in every public
# app (mealie pattern), and a string grep misclassifies those as internal
# (false FAIL). Introduced when the ntfy plan first staged such a route.
internal_missing=$(git diff --cached --name-only --diff-filter=ACMR | xargs -r grep -l "kind: IngressRoute" 2>/dev/null | python3 -c '
import sys, yaml
for path in sys.stdin:
    path = path.strip()
    if not path:
        continue
    try:
        docs = [d for d in yaml.safe_load_all(open(path)) if isinstance(d, dict)]
    except Exception:
        continue  # malformed YAML is the yaml-validity check"s job
    for doc in docs:
        if doc.get("kind") != "IngressRoute":
            continue
        ns = (doc.get("metadata") or {}).get("namespace") or ""
        if ns == "traefik" and "default-whitelist" not in open(path).read():
            print(path)
        break  # one IngressRoute per file by repo convention
' 2>/dev/null || true)
if [ -n "$internal_missing" ]; then
  echo "FAIL: internal IngressRoute(s) missing default-whitelist middleware:"
  echo "$internal_missing"
  exit 1
fi

# Public routes NOT in traefik namespace — must NOT have whitelist middleware
public_with_whitelist=$(git diff --cached --name-only --diff-filter=ACMR | xargs -r grep -l "kind: IngressRoute" 2>/dev/null | xargs -r grep -L "namespace: traefik" 2>/dev/null | xargs -r grep -l "whitelist" 2>/dev/null || true)
if [ -n "$public_with_whitelist" ]; then
  echo "FAIL: public IngressRoute(s) have whitelist middleware (remove it):"
  echo "$public_with_whitelist"
  exit 1
fi

# Internal routes should NOT have a per-app Certificate
internal_certs=$(git diff --cached --name-only --diff-filter=ACMR | grep "certificate-.*\.yaml" 2>/dev/null || true)
if [ -n "$internal_certs" ]; then
  echo "  WARN: per-app Certificate(s) found — verify matching IngressRoute is NOT in traefik namespace"
  echo "$internal_certs"
fi

echo "PASS: IngressRoute consistency"
