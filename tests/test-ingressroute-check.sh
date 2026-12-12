#!/bin/sh
# tests/test-ingressroute-check.sh -- behavior tests for the IngressRoute
# consistency pre-commit check (.claude/skills/homelab-validate/scripts/
# ingressroute-check.sh).
#
# WHY THIS EXISTS (ntfy/apprise plan, verify round 1): the check's
# internal-route classifier was a raw grep for the string
# "namespace: traefik" anywhere in a staged file, which misclassifies every
# PUBLIC app-namespace IngressRoute that references a traefik-namespace
# middleware (default-headers, authentik — the mealie pattern the repo
# documents) as internal and FAILs the commit. The classifier was fixed to
# parse the IngressRoute's own metadata.namespace; this harness pins that
# behavior so a future "simplification" cannot reintroduce the false FAIL
# (ntfy's route, mealie's own committed file, and any Deployment mentioning
# the traefik namespace all trip the old heuristic). It also pins the two
# rules the check has always enforced: traefik-namespace routes require
# default-whitelist, and public routes must not carry whitelist without a
# traefik-namespace middleware reference (the escape hatch that lets
# hermes-style internal-restricted public hostnames pass).
#
# ALSO PINNED: candidate selection is by staged extension only (.yaml/.yml),
# with IngressRoutes chosen by the PARSED kind. The old grep prefilter for
# "kind: IngressRoute" let a quoted kind: "IngressRoute" file escape the
# check entirely (case 8), and the old break after the first IngressRoute
# document in a file skipped every later one (case 9: first doc public-clean,
# second doc internal without whitelist — the file must FAIL).
#
# NOT covered by any case: malformed YAML (yaml-validity.sh's job — the
# check deliberately skips files that fail to parse) and the fail-closed
# interpreter contract (missing python3/PyYAML must hard-FAIL the check,
# not skip it — not simulable here without hiding python3/git from the
# script under test, which would fail for the wrong reason).
#
# ISOLATION (no real-repo mutation):
#   - The check derives its file set from `git diff --cached` against cwd,
#     so each case runs it with cwd = a throwaway fixture repo: a `git
#     init` tree under mktemp -d holding exactly one staged manifest. The
#     real repo's index is never read or touched.
#   - The script under test is invoked IN PLACE (bash "$CHECK") — never
#     copied into the fixture, so the tests cannot drift from what
#     production runs.
#
# DESIGN (harness conventions follow tests/test-cronjob-schedule-check.sh):
#   - Self-contained POSIX sh (runs under dash and bash). Each case builds
#     a fresh fixture repo, stages one manifest, runs the check with
#     cwd = fixture, and asserts exit code plus output needles.
#   - Severity mapping under test: the missing-whitelist and
#     public-with-whitelist violations are FAIL (exit 1); the per-app
#     Certificate note is WARN (exit 0). Assertions pair expected WARNs
#     with a_not_grep FAIL so a severity regression cannot hide behind
#     exit code alone.
#
# Usage: ./tests/test-ingressroute-check.sh   (the pre-commit hook
#        invokes it as `bash tests/test-ingressroute-check.sh`)
# Runtime budget: ~2 seconds on one core (9 fixture repos).

set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHECK="$REPO_ROOT/.claude/skills/homelab-validate/scripts/ingressroute-check.sh"

PASS=0
FAIL=0
CASE_NAME=""
CASE_FAILED=0

die() {
    echo "FATAL: $*" >&2
    exit 1
}

begin_case() {
    CASE_NAME="$1"
    CASE_FAILED=0
}

end_case() {
    if [ "$CASE_FAILED" -eq 0 ]; then
        PASS=$((PASS + 1))
        echo "PASS: $CASE_NAME"
    else
        FAIL=$((FAIL + 1))
        echo "FAIL: $CASE_NAME ($CASE_FAILED failed assertion(s), see detail above)"
    fi
}

a_fail() {
    CASE_FAILED=$((CASE_FAILED + 1))
    echo "  ! $1"
}

a_rc() {
    [ "$2" -eq "$1" ] || a_fail "$3: expected exit $1, got $2"
}

a_grep() {
    grep -qF -- "$1" "$2" || a_fail "$3: output missing '$1'"
}

a_not_grep() {
    if grep -qF -- "$1" "$2"; then
        a_fail "$3: output unexpectedly contains '$1'"
    fi
}

# --- Setup: working dir, script-under-test sanity -----------------------------

[ -f "$CHECK" ] || die "check script not found: $CHECK"
[ -s "$CHECK" ] || die "check script is empty: $CHECK"
command -v git >/dev/null || die "git not on PATH"
command -v bash >/dev/null || die "bash not on PATH"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ingressroute-check-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

# Defensive hygiene: a stray GIT_DIR/GIT_WORK_TREE/GIT_INDEX_FILE in the
# environment would redirect the fixture's git commands at the real repo.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE 2>/dev/null || true

# mkfixture <case-dir> — create+cd a fresh git repo under $WORK.
mkfixture() {
    FIX="$WORK/$1"
    mkdir -p "$FIX"
    cd "$FIX" || die "cannot enter fixture $FIX"
    git init -q .
    OUTF="$FIX/out.txt"
}

# stage <filename> — stages the manifest the case just wrote with a
# redirect, and verifies it landed in the index.
stage() {
    git add "$1" || die "git add failed for $1 in $FIX"
    git cat-file -e ":$1" 2>/dev/null || die "$1 not staged in $FIX"
}

# run_check — execute the check IN PLACE against the fixture cwd,
# capture combined output to $OUTF, keep the exit code.
run_check() {
    bash "$CHECK" >"$OUTF" 2>&1
    RC=$?
}

# --- Case 1: traefik-ns IngressRoute without whitelist -> FAIL ----------------

begin_case "traefik-ns route without default-whitelist fails"
mkfixture c1
cat > internal-route.yaml <<'EOF'
apiVersion: traefik.io/v1alpha1
kind: IngressRoute
metadata:
  name: internal-thing
  namespace: traefik
spec:
  routes:
    - match: Host(`internal.example.com`)
      kind: Rule
      middlewares:
        - name: default-headers
      services:
        - name: thing
          port: 80
EOF
stage internal-route.yaml
run_check
a_rc 1 "$RC" "case 1"
a_grep "FAIL: internal IngressRoute(s) missing default-whitelist middleware" "$OUTF" "case 1"
a_grep "internal-route.yaml" "$OUTF" "case 1"
end_case

# --- Case 2: traefik-ns IngressRoute with whitelist -> PASS -------------------

begin_case "traefik-ns route with default-whitelist passes"
mkfixture c2
cat > internal-route-ok.yaml <<'EOF'
apiVersion: traefik.io/v1alpha1
kind: IngressRoute
metadata:
  name: internal-thing
  namespace: traefik
spec:
  routes:
    - match: Host(`internal.example.com`)
      kind: Rule
      middlewares:
        - name: default-whitelist
      services:
        - name: thing
          port: 80
EOF
stage internal-route-ok.yaml
run_check
a_rc 0 "$RC" "case 2"
a_grep "PASS: IngressRoute consistency" "$OUTF" "case 2"
end_case

# --- Case 3: THE REGRESSION — app-ns route, traefik-ns middleware ref ---------

begin_case "app-ns route referencing traefik-ns middleware passes (the ntfy/mealie pattern)"
mkfixture c3
cat > public-route.yaml <<'EOF'
apiVersion: traefik.io/v1alpha1
kind: IngressRoute
metadata:
  name: ntfy
  namespace: ntfy
spec:
  routes:
    - match: Host(`ntfy.taegost.com`)
      kind: Rule
      middlewares:
        - name: default-headers
          namespace: traefik
      services:
        - name: ntfy
          namespace: ntfy
          port: 2586
EOF
stage public-route.yaml
run_check
a_rc 0 "$RC" "case 3"
a_not_grep "FAIL: internal IngressRoute(s)" "$OUTF" "case 3"
a_grep "PASS: IngressRoute consistency" "$OUTF" "case 3"
end_case

# --- Case 4: app-ns route, whitelist, WITH traefik-ns middleware ref ---------

begin_case "app-ns route with whitelist + traefik-ns middleware ref passes (hermes pattern)"
mkfixture c4
cat > restricted-route.yaml <<'EOF'
apiVersion: traefik.io/v1alpha1
kind: IngressRoute
metadata:
  name: hermes-agent
  namespace: hermes-agent
spec:
  routes:
    - match: Host(`hermes.taegost.com`)
      kind: Rule
      middlewares:
        - name: default-whitelist
          namespace: traefik
      services:
        - name: hermes-agent
          namespace: hermes-agent
          port: 8642
EOF
stage restricted-route.yaml
run_check
a_rc 0 "$RC" "case 4"
a_not_grep "FAIL: public IngressRoute(s)" "$OUTF" "case 4"
end_case

# --- Case 5: app-ns route, whitelist, NO traefik string anywhere --------------

begin_case "app-ns route with bare whitelist middleware fails the public rule"
mkfixture c5
cat > stray-whitelist.yaml <<'EOF'
apiVersion: traefik.io/v1alpha1
kind: IngressRoute
metadata:
  name: stray
  namespace: stray-app
spec:
  routes:
    - match: Host(`stray.example.com`)
      kind: Rule
      middlewares:
        - name: default-whitelist
      services:
        - name: stray
          port: 80
EOF
stage stray-whitelist.yaml
run_check
a_rc 1 "$RC" "case 5"
a_grep "FAIL: public IngressRoute(s) have whitelist middleware" "$OUTF" "case 5"
end_case

# --- Case 6: non-IngressRoute file containing the traefik-ns string ----------

begin_case "Deployment mentioning namespace traefik is not classified internal"
mkfixture c6
cat > deployment-observer.yaml <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: observer
  namespace: monitoring
spec:
  template:
    spec:
      containers:
        - name: observer
          image: example/observer:1.0.0
          env:
            - name: WATCH_NS
              value: "namespace: traefik"
EOF
stage deployment-observer.yaml
run_check
a_rc 0 "$RC" "case 6"
a_not_grep "FAIL: internal IngressRoute(s)" "$OUTF" "case 6"
end_case

# --- Case 7: staged Certificate -> WARN, not FAIL -----------------------------

begin_case "per-app Certificate produces WARN only"
mkfixture c7
cat > certificate-app.yaml <<'EOF'
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: app-tls
  namespace: app
spec:
  dnsNames:
    - app.example.com
  issuerRef:
    name: letsencrypt-prod
  secretName: app-tls
EOF
stage certificate-app.yaml
run_check
a_rc 0 "$RC" "case 7"
a_grep "WARN: per-app Certificate(s) found" "$OUTF" "case 7"
end_case

# --- Case 8: QUOTED kind — selected by the parser, not by string match --------

begin_case "quoted kind IngressRoute (internal, no whitelist) fails"
mkfixture c8
cat > quoted-kind-route.yaml <<'EOF'
apiVersion: traefik.io/v1alpha1
kind: "IngressRoute"
metadata:
  name: quoted-internal
  namespace: traefik
spec:
  routes:
    - match: Host(`quoted.example.com`)
      kind: Rule
      middlewares:
        - name: default-headers
      services:
        - name: quoted
          port: 80
EOF
stage quoted-kind-route.yaml
run_check
a_rc 1 "$RC" "case 8"
a_grep "FAIL: internal IngressRoute(s) missing default-whitelist middleware" "$OUTF" "case 8"
a_grep "quoted-kind-route.yaml" "$OUTF" "case 8"
end_case

# --- Case 9: TWO IngressRoute documents in one file — every doc checked -------

begin_case "second IngressRoute doc in a file is checked (first doc public-clean)"
mkfixture c9
cat > multi-route.yaml <<'EOF'
apiVersion: traefik.io/v1alpha1
kind: IngressRoute
metadata:
  name: public-doc
  namespace: public-app
spec:
  routes:
    - match: Host(`public.example.com`)
      kind: Rule
      middlewares:
        - name: default-headers
          namespace: traefik
      services:
        - name: public-app
          port: 80
---
apiVersion: traefik.io/v1alpha1
kind: IngressRoute
metadata:
  name: internal-doc
  namespace: traefik
spec:
  routes:
    - match: Host(`internal-doc.example.com`)
      kind: Rule
      services:
        - name: internal-thing
          port: 80
EOF
stage multi-route.yaml
run_check
a_rc 1 "$RC" "case 9"
a_grep "FAIL: internal IngressRoute(s) missing default-whitelist middleware" "$OUTF" "case 9"
a_grep "multi-route.yaml" "$OUTF" "case 9"
end_case

# --- Summary ------------------------------------------------------------------

echo ""
echo "ingressroute-check harness: $PASS passed, $FAIL failed (of $((PASS + FAIL)))"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
