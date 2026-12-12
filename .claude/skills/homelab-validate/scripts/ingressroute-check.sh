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
#
# Candidate selection is by staged file extension only (.yaml/.yml); the
# IngressRoutes are then selected by the PARSED kind. A string prefilter for
# "kind: IngressRoute" is wrong for the same reason the namespace grep was:
# grep sees bytes, not YAML — a quoted kind: "IngressRoute" file never
# matched and escaped the check entirely.
#
# Fail-closed contract, by python-stage exit code (checked in bash below):
#   0 = no violations   1 = violations found (paths on stdout)
#   2 = PyYAML missing (message on stderr)
# Any other status (python3 unusable, unexpected crash) is treated like 2:
# the check FAILS rather than silently passing an unevaluated fleet. A YAML
# parse error on ONE file is different — it stays a per-file skip, because
# yaml-validity.sh owns syntax errors.
if ! command -v python3 >/dev/null 2>&1; then
  echo "FAIL: python3 not found — IngressRoute check cannot run (failing closed)"
  exit 1
fi
py_rc=0
# One python pass classifies BOTH rules. Output lines are prefixed int:/pub:
# so bash can split the streams. The public rule was moved into the parser
# for the same quoted-kind reason (a grep -l "kind: IngressRoute" prefilter
# let quoted kinds skip it) — and its old whole-file grep -L "namespace:
# traefik" exclusion was an accident that happened to encode one real
# pattern: the hermes-style app-ns route that deliberately subnet-restricts
# a public hostname via the cross-namespace default-whitelist middleware.
# The parser keeps that allowance explicitly: a public route violates only
# when it references a whitelist middleware WITHOUT the traefik namespace
# qualifier (a dangling same-namespace reference to a middleware that lives
# in traefik — the stray-whitelist mistake this rule exists for).
py_out=$(git diff --cached --name-only --diff-filter=ACMR | python3 -c '
import sys
try:
    import yaml
except ImportError:
    sys.stderr.write("FAIL: PyYAML not installed — the IngressRoute check cannot parse manifests\n")
    sys.exit(2)
int_found = []
pub_found = []
for line in sys.stdin:
    path = line.strip()
    if not path.endswith(".yaml") and not path.endswith(".yml"):
        continue
    try:
        docs = [d for d in yaml.safe_load_all(open(path)) if isinstance(d, dict)]
    except Exception:
        continue  # malformed YAML: the yaml-validity check owns syntax errors
    file_text = open(path).read()
    for doc in docs:
        if doc.get("kind") != "IngressRoute":
            continue
        ns = (doc.get("metadata") or {}).get("namespace") or ""
        if ns == "traefik":
            if "default-whitelist" not in file_text and path not in int_found:
                int_found.append(path)
        else:
            for route in (doc.get("spec") or {}).get("routes") or []:
                for mw in route.get("middlewares") or []:
                    if "whitelist" in str(mw.get("name", "")) and mw.get("namespace") != "traefik":
                        if path not in pub_found:
                            pub_found.append(path)
for p in int_found:
    print("int:" + p)
for p in pub_found:
    print("pub:" + p)
') || py_rc=$?
if [ "$py_rc" -ne 0 ] && [ "$py_rc" -ne 1 ]; then
  echo "FAIL: IngressRoute check could not run (python stage exited $py_rc) — failing closed"
  exit 1
fi
internal_missing=$(printf '%s\n' "$py_out" | grep '^int:' | cut -d: -f2- || true)
if [ -n "$internal_missing" ]; then
  echo "FAIL: internal IngressRoute(s) missing default-whitelist middleware:"
  echo "$internal_missing"
  exit 1
fi

# Public routes NOT in traefik namespace — must NOT have whitelist middleware
public_with_whitelist=$(printf '%s\n' "$py_out" | grep '^pub:' | cut -d: -f2- || true)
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
