---
title: "IngressRoute check misclassified public routes as internal via whole-file namespace grep"
date: 2026-12-12
category: docs/solutions/logic-errors
module: homelab-validate ingressroute-check.sh (pre-commit validation script)
problem_type: logic_error
component: tooling
severity: medium
symptoms:
  - 'Pre-commit hook blocked a valid manifest with "FAIL: internal IngressRoute(s) missing default-whitelist middleware: apps/ntfy/ingressroute-ntfy.yaml"'
  - Public app-namespace IngressRoutes referencing cross-namespace traefik middleware were misclassified as internal
  - Already-committed mealie IngressRoute tripped the same false positive, proving a script bug rather than a manifest bug
root_cause: logic_error
resolution_type: code_fix
related_components:
  - development_workflow
  - testing_framework
tags: [ingressroute, pre-commit, false-positive, traefik, middleware, validation-script, k3s, gitops]
---

# IngressRoute internal-route classifier blocked every public route that references a traefik-namespace middleware

## Problem

The homelab-validate pre-commit check `.claude/skills/homelab-validate/scripts/ingressroute-check.sh` classified an IngressRoute as "internal" (traefik-namespace, therefore required to carry the `default-whitelist` middleware) by grepping the **whole staged file** for the string `namespace: traefik`. Cross-namespace middleware references inside `spec.routes[].middlewares[]` (e.g. `- name: default-headers` / `namespace: traefik`) contain that exact string, so every PUBLIC app-namespace route that uses a traefik-namespace middleware was misclassified as internal and its commit was blocked. The bug fired while committing the new ntfy IngressRoute during the ntfy + Apprise notification-hub plan, and applies latently to mealie's already-committed IngressRoute, which has the same shape.

## Symptoms

The git pre-commit hook rejected the manifest commit with:

```
FAIL: internal IngressRoute(s) missing default-whitelist middleware:
apps/ntfy/ingressroute-ntfy.yaml
```

- `apps/ntfy/ingressroute-ntfy.yaml` is a **public** route: its own `metadata.namespace` is `ntfy`; the only `namespace: traefik` lines in the file are middleware references (`default-headers` lives in the traefik namespace).
- `apps/mealie/ingressroute-mealie.yaml` — committed, working in production — has the identical shape (app-ns route, `default-headers` referenced from `namespace: traefik`) and trips the same heuristic on any re-commit.
- The check's FAIL name ("missing default-whitelist") reads like a legitimate rule violation, which initially directed suspicion at the new manifest instead of the checker.

## What Didn't Work

- **Assuming the new ntfy manifest was wrong.** The error message points at the manifest and the rule it names (internal routes need `default-whitelist`) is real, so the first instinct was to fix the YAML. There was nothing to fix: diffing ntfy's IngressRoute against mealie's committed working IngressRoute showed the same structure, and mealie's file fails the same check. A correct manifest failing the check proves the check is the bug — the diff-against-a-known-good-example step is what flipped the investigation from the manifest to the script.
- **`git commit --amend` during incident recovery.** A failed commit left the ntfy files staged; a later unrelated commit swept them in, producing a mixed commit. Amending to split it is forbidden by repo CLAUDE.md (hash rewrites break the user's local state). The working recovery was:

```bash
git reset --soft HEAD~1
git restore --staged .
# then two clean re-commits with the correct file sets
```

## Solution

Fix commit: `44ee1e6` — `fix(validate): classify IngressRoute internal routes by own namespace`.

**Before** (whole-file grep — classification by any occurrence of the string anywhere in the file):

```bash
internal_missing=$(git diff --cached --name-only --diff-filter=ACMR | xargs -r grep -l "namespace: traefik" 2>/dev/null | xargs -r grep -L "default-whitelist" 2>/dev/null || true)
```

**After** (current script): candidates are ALL staged `.yaml`/`.yml` files — no string prefilter at all — and one python3/PyYAML pass classifies every IngressRoute document in each file. Internal-ness is decided from the route document's OWN `metadata.namespace`; the public rule walks each public route's `middlewares` list:

```bash
py_out=$(git diff --cached --name-only --diff-filter=ACMR | python3 -c '
import sys
try:
    import yaml
except ImportError:
    sys.stderr.write("FAIL: PyYAML not installed\n"); sys.exit(2)
int_found, pub_found = [], []
for line in sys.stdin:
    path = line.strip()
    if not path.endswith(".yaml") and not path.endswith(".yml"):
        continue
    try:
        docs = [d for d in yaml.safe_load_all(open(path)) if isinstance(d, dict)]
    except Exception:
        continue  # malformed YAML is the yaml-validity check'"'"'s job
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
for p in int_found: print("int:" + p)
for p in pub_found: print("pub:" + p)
') || py_rc=$?
```

Four scoping decisions, all deliberate (the first two were the original fix; the last two closed holes a PR review found in it):

1. **Extension-only candidate selection** — the intermediate `grep -l "kind: IngressRoute"` prefilter was itself a bytes-not-YAML match: a quoted `kind: "IngressRoute"` never matched and escaped the check entirely. Selection is now by staged extension only; kind is decided by the parser.
2. **Own-namespace parse** — internal-ness is decided from `metadata.namespace` of the route document itself. The original fix's `break` after the first IngressRoute doc per file ("one per file by convention") let a second, violating route hide behind a clean first one; every document is now evaluated.
3. **Fail-closed interpreter contract** — the original wrapped the python stage in `2>/dev/null || true`, so a missing python3 or PyYAML left the violation list empty and reported PASS. Exit-code contract now: 0 = clean, 1 = violations, 2 = PyYAML missing; anything else fails the check outright. Per-file YAML parse errors remain skips (`yaml-validity.sh` owns syntax).
4. **Public rule in the parser** — the public rule kept the old `grep -l "kind: IngressRoute" | grep -L "namespace: traefik"` pipeline, with the same quoted-kind hole plus an accidental exclusion: any file containing the string `namespace: traefik` (e.g. a middleware reference) silently left the whitelist check. The parser makes the sanctioned exception explicit instead — a public route violates only when it references a whitelist middleware WITHOUT the `namespace: traefik` qualifier (a dangling same-namespace reference to a middleware that lives in traefik). The hermes pattern (app-ns route that deliberately references `default-whitelist namespace: traefik` to restrict a public hostname to internal subnets) remains sanctioned, now on purpose.

**Prevention** commit: `21d6a55` — `test(validate): ingressroute-check harness + verify-round doc fixes`. New POSIX sh harness `tests/test-ingressroute-check.sh` (~2 s, 9 throwaway fixture repos) pinning the check's behavior:

1. traefik-ns IngressRoute without `default-whitelist` → FAIL, rc 1;
2. traefik-ns IngressRoute with `default-whitelist` → PASS;
3. **the regression case** — app-ns IngressRoute referencing a traefik-ns middleware → PASS;
4. app-ns route with `default-whitelist` + traefik-ns ref (hermes pattern) → PASS;
5. app-ns route with bare whitelist and no traefik ref → FAIL via the public rule;
6. Deployment manifest containing the literal string `namespace: traefik` → PASS (kind-scoping);
7. staged Certificate → WARN only, rc 0;
8. quoted `kind: "IngressRoute"` (internal, no whitelist) → FAIL — escapes a bytes-match prefilter, not the parser;
9. two IngressRoute docs in one file, first public-clean, second internal without whitelist → FAIL — the old `break` passed this.

Harness skeleton (helpers + one case), so the next check-script harness copies the pattern:

```sh
mkfixture() {                       # fresh throwaway git repo per case
    FIX="$WORK/$1"; mkdir -p "$FIX"
    cd "$FIX" || die "cannot enter fixture $FIX"
    git init -q .; OUTF="$FIX/out.txt"
}
stage()   { git add "$1" || die "git add failed"; }   # verifies the index
run_check() { bash "$CHECK" >"$OUTF" 2>&1; RC=$?; }   # check invoked IN PLACE

begin_case "app-ns route referencing traefik-ns middleware passes (the ntfy/mealie pattern)"
mkfixture c3
cat > public-route.yaml <<'EOF'
kind: IngressRoute
metadata:
  name: ntfy
  namespace: ntfy            # <- own namespace: PUBLIC
spec:
  routes:
    - match: Host(`ntfy.example.com`)
      kind: Rule
      middlewares:
        - name: default-headers
          namespace: traefik # <- the string that used to misclassify the file
EOF
stage public-route.yaml
run_check
a_rc 0 "$RC" "case 3"
a_not_grep "FAIL: internal IngressRoute(s)" "$OUTF" "case 3"
a_grep "PASS: IngressRoute consistency" "$OUTF" "case 3"
end_case
```

Key isolation properties worth copying: each case runs the check with cwd = the fixture repo (the check derives its file set from `git diff --cached`, so the real repo's index is never read or touched); the script under test is invoked **in place** (`bash "$CHECK"`), never copied into the fixture, so tests cannot drift from what production runs; `GIT_DIR`/`GIT_WORK_TREE`/`GIT_INDEX_FILE` are unset defensively. Assertions are `a_rc` / `a_grep` / `a_not_grep` writing to `$OUTF`, and WARN severities are paired with `a_not_grep FAIL` so a severity regression cannot hide behind the exit code alone.

Hook wiring in `.githooks/pre-commit` (four touch points, all required):

- trigger regex for the `[15/15]` suite extended with `|ingressroute-check\.sh$`;
- suite title updated to include `ingressroute`;
- index-snapshot copy list extended with `tests/test-ingressroute-check.sh` **and** the check script itself (harnesses run against the staged snapshot, so a harness or check staged broken while already fixed in the working tree cannot silently pass);
- invocation added: `bash "$SNAP/tests/test-ingressroute-check.sh" || FAILED=1`.

Verified: all 9 cases green, and green through the live pre-commit hook on the commit that staged a real manifest.

## Why This Works

A YAML manifest is a document tree, not flat text. `grep "namespace: traefik"` matches the string **anywhere** in that tree — in the resource's own identity (`metadata.namespace`) and equally in every cross-namespace *reference* (`spec.routes[].middlewares[].namespace`, `spec.routes[].services[].namespace`). In this repo, all shared Traefik middlewares (`default-headers`, `default-whitelist`, `authentik`) live in the `traefik` namespace and `allowCrossNamespace: true` makes referencing them the standard pattern for every public app route — so "file contains the string `namespace: traefik`" was true for almost exactly the complement of the intended set: it selected public routes and missed nothing, because a genuine internal route also references middlewares. The whitelist requirement is a property of **where the route lives** (the traefik namespace ⇒ internal-subnet-only ⇒ must carry `default-whitelist`), not of what the route *references*. Parsing the document with `yaml.safe_load_all` and reading `metadata.namespace` off the route document itself removes the ambiguity at the source: a reference is not a location. Selecting candidates by staged extension and letting the parser's `kind` comparison reject other resource types closes the second entry point too — and unlike a string prefilter, the parsed comparison cannot be defeated by YAML quoting (`kind: "IngressRoute"` parses to the same value; a grep for the unquoted spelling misses it). The misclassification had two independent entry points (middleware refs, and non-IngressRoute files) and the fix closes both. The fixture harness pins the regression case (case 3) so a future "simplification" back to a grep cannot reintroduce the false FAIL without a visible red test.

## Prevention

1. **Never classify YAML by whole-file grep when the property lives on the resource itself.** Grep-based heuristics on structured files conflate referenced values with the document's own fields. Classify by parsed own-document fields: filter by `kind`, then read `metadata.namespace` (or whichever identity field matters) from the parsed doc. Reserve grep for genuinely flat properties. Any new check script in `.claude/skills/homelab-validate/scripts/` that inspects manifests should follow the ingressroute-check pattern from day one.
2. **Every pre-commit check script ships with a fixture-repo harness, and the regression case is pinned.** A checker change with no harness is unverified by construction — this fix landed in `44ee1e6` without tests and the harness only arrived in the next commit (`21d6a55`) after verification flagged the coverage gap; the harness should have been part of the fix commit. Copy the skeleton above: `mkfixture`/`stage`/`run_check` helpers, `a_rc`/`a_grep`/`a_not_grep` assertions, one throwaway `git init` repo per case, check invoked in place, `GIT_DIR` et al. unset. Wire it into `.githooks/pre-commit` at all four points (trigger regex, suite title, snapshot copy list, invocation) — the snapshot list must include the check script itself, not just the harness.
3. **Diff against a known-good example before trusting a validator's verdict.** When a validator rejects a new file, find the closest committed, working analogue and run it through the same check before editing the new file. A correct example failing the same check converts "fix the manifest" into "fix the checker" in one step and prevents shipping a "fix" that placates a broken heuristic.
4. **Split mixed commits without amend.** If a failed commit leaves files staged and a later commit sweeps them in, recover with `git reset --soft HEAD~1` + `git restore --staged .` + clean re-commits. Never `--amend` — repo CLAUDE.md forbids it (hash rewrites break the operator's local state).
5. **Fail closed when the parser is unavailable (hardened in a later review round).** The classifier's original `python3 -c '...' 2>/dev/null || true` invocation meant a missing `python3` or `PyYAML` module made the check **silently pass** — the failure was swallowed, the violation list stayed empty, and the check reported PASS while enforcing nothing. The shipped contract is now fail-closed: a pre-flight `command -v python3`, an `import yaml` guard that exits with a dedicated code, and a bash-side check that treats any python-stage status outside {0, 1} as a hard FAIL. Keep that contract when touching the script: a check that cannot run must never report PASS.

## Related Issues

- `docs/solutions/tooling-decisions/pre-commit-validation-suite.md` — parent doc for the pre-commit suite (check #4 and the item-15 harness suite); its "six harnesses" wording and check-#4 row predate this fix and are flagged for refresh
- `docs/solutions/best-practices/exit-trap-sigkill-age-grace-startup-sweep.md` — the staged-index harness discipline this 7th harness follows
- `docs/solutions/best-practices/mongodb-backup-fleet-implementation-gotchas.md` — same bug family: a content-classification heuristic inside a pre-commit check misreading its inputs
- `docs/solutions/runtime-errors/hermes-agent-ingressroute-api-misroute.md` — same component (cross-ns middleware refs on IngressRoutes), different failure class
- `docs/solutions/conventions/smb-iocharset-utf8-mount-standard.md` — precedent for content-selected pre-commit checks
- GitHub #77 "Pre-commit check scripts have no automated test suite" (open — this harness is the 7th check covered, continuing that plan's pattern)
- GitHub #108 "Standards review: rules living only in inline comments + public-DNS pre-commit check" (adjacent public-intent-aware check theme)
