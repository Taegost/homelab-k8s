#!/bin/sh
# tests/test-sealed-secrets-key-export.sh -- behavior tests for the
# Sealed Secrets master-key export script
# (apps/sealed-secrets-key-backup/configmap-sealed-secrets-key-export.yaml).
#
# WHY THIS EXISTS (plan 2026-12-06-001, U1/U1.D2): the export script's
# guarantees -- config guards, zero-match loudness, label
# self-certification, key-first/checksum-second atomic publish order,
# prune-oldest retention, temp cleanup on every failure path, and
# counts-and-paths-only stdout -- previously had no re-runnable proof.
# This harness is that proof (the ConfigMap header names it as the
# pre-commit-suite companion to tests/test-db-backup.sh).
#
# DESIGN:
#   - Self-contained POSIX sh (runs under dash and bash): no cluster, no
#     real kubectl, no python. Harness conventions mirror
#     tests/test-db-backup.sh: die() aborts on setup errors,
#     begin_case/end_case bracket each case, assertion helpers record
#     failures and print detail only when they fail, mktemp -d working dir
#     with a cleanup trap, one result line per case, final PASS/FAIL
#     summary, non-zero exit on any failure.
#   - The script under test is EXTRACTED from the ConfigMap YAML block
#     scalar at run time -- never a copy-pasted duplicate, which could
#     drift from what the cluster actually runs. Extraction prefers the
#     STAGED (index) copy (`git show :path`), matching the hook's
#     staged-content discipline (under partial staging the index can
#     differ from the working tree); untracked fresh-clone state falls
#     back to the working-tree file. awk strips the 4-space indent keyed
#     on the `sealed-secrets-key-export.sh: |` header; a sanity check
#     dies loudly if extraction ever breaks.
#   - kubectl is stubbed via PATH: item count, exit code, one
#     label-missing item, and marker bytes folded into the data values
#     are all env-configurable (KUBECTL_ITEMS / KUBECTL_RC /
#     KUBECTL_MISSING_LABEL / KUBECTL_MARKER). The stub renders the exact
#     v1/List shape the script's two guards grep (item headers at column
#     0, label line at exactly 6-space indent), verified against live
#     kubectl List output.
#   - Case 8 injects its failure at the CHECKSUM PUBLISH RENAME via a
#     case-scoped mv stub that refuses only the unique *.key.sha256
#     destination -- the one injection point that lands between the two
#     atomic renames, which is what the key-first/checksum-second
#     ordering proof needs. Case 8b separately pins the sha256sum-failure
#     path with its own stub (exit 1, delegates nothing). HISTORY: the
#     original script computed HASH as `sha256sum ... | awk ...`, whose
#     POSIX exit status is awk's -- a failing sha256sum was swallowed and
#     the run went GREEN with an empty-hash checksum. Found while building
#     this harness and reported; the script owner fixed it (sha256sum now
#     writes directly to the checksum temp under an `if !` guard, red
#     BEFORE either rename), and case 8b pins the fixed behavior: nothing
#     published, both temps cleaned by the trap.
#   - Case 9 stubs ls (second PATH dir, case-scoped, exits 2) to fail
#     directory enumeration -- exactly the STUBLB pattern in
#     test-db-backup.sh. Case 10 stubs rm the same way to fail ONLY the
#     prune removal of published main-*.key* paths (hidden temp cleanup
#     still delegates, so the trap keeps working). Case 11 seeds stranded
#     hidden temps -- one pair mtime-aged past the sweep's +60min, one
#     fresh -- and pins the startup sweep: stale pair reaped, fresh temp
#     untouched. Case 12 pins the same grace against INCOMPLETE
#     PUBLICATIONS: an aged orphan key (no checksum) is reaped and never
#     consumes a retention slot, a fresh one is left for a later run, and
#     only complete pairs count toward MAX_EXPORTS. Case 13 pins the
#     per-item metadata strip (resourceVersion/uid/creationTimestamp
#     absent from the published export -- an unstripped List cannot be
#     applied on a fresh cluster). Case 14 runs the prune with a SPACE in
#     BACKUP_DIR -- the delete loop must keep full paths intact.
#   - Every case runs the extracted script via `sh`, mirroring production
#     (`sh /scripts/sealed-secrets-key-export.sh` -- ConfigMap volumes
#     mount files 0644, non-executable).
#   - No TZ pinning: the script stamps with `date -u` internally, so the
#     filename shape assertion (main-20??????T??????Z.key) holds in any
#     host timezone.
#
# Usage: ./tests/test-sealed-secrets-key-export.sh   (the pre-commit hook
#        invokes it via bash; the script is POSIX and runs the same under
#        dash and sh)
# Case total: 15 (one begin_case per PASS line -- keep this in step when
# adding or removing cases).
# Runtime budget: ~6 seconds on one core (case 7 sleeps 1.1s between its
# five runs so the second-granularity UTC stamps differ).

set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC="$REPO_ROOT/apps/sealed-secrets-key-backup/configmap-sealed-secrets-key-export.yaml"

PASS=0
FAIL=0
CASE_NAME=""
CASE_FAILED=0

# die is for unrecoverable setup errors (bad source, broken extraction):
# abort immediately rather than report a suite that tested nothing.
die() {
    echo "FATAL: $*" >&2
    exit 1
}

# Per-case state: begin_case/end_case bracket a case; assertions record
# into CASE_FAILED and print a detail line only when they fail, so a green
# run prints exactly one line per case.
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

# Exit-code assertion: every case asserts the exit code first -- a green
# job that published nothing, or a red one that published anyway, is the
# bug class this suite exists to catch.
a_rc() {
    [ "$2" -eq "$1" ] || a_fail "$3: expected exit $1, got $2"
}

a_eq() {
    [ "$2" = "$1" ] || a_fail "$3: expected '$1', got '$2'"
}

# Output-needle assertion against the captured combined output of a run.
a_grep() {
    grep -qF -- "$1" "$2" || a_fail "$3: output missing '$1'"
}

# --- Counters and checkers ---------------------------------------------------

# Exports only: the pattern must end in .key so main-*.key.sha256 files
# are never counted, and ls -1 skips dotfiles so an in-flight temp can
# never inflate the count.
count_exports() {
    ls -1 "$BDIR" 2>/dev/null | grep -c 'main-.*\.key$'
}

count_checksums() {
    ls -1 "$BDIR" 2>/dev/null | grep -c '\.key\.sha256$'
}

count_tmp() {
    # Both in-flight temps are hidden mktemp files (.main.XXXX and
    # .main.sha256.XXXX, no fixed suffix). The backup dir holds no other
    # dotfiles, so ANY hidden regular file found here is a stranded temp.
    # -mindepth 1 keeps BDIR itself out of the count.
    find "$BDIR" -mindepth 1 -type f -name '.*' 2>/dev/null | wc -l
}

# Newest export by full path: stamps are fixed-width UTC, so lexical sort
# order IS chronological order -- the same property the script's prune
# relies on.
newest_key() {
    ls -1 "$BDIR"/main-*.key 2>/dev/null | sort | tail -n 1
}

# Pair verification with the REAL sha256sum (assertions run on the harness
# PATH, never a stub): every retained checksum must verify against its
# key, and no checksum may be orphaned (a .key.sha256 whose .key is gone).
# Runs -c from inside the backup dir because the checksum lines name bare
# basenames -- the property that lets a restored pair verify wherever the
# two files are copied together.
verify_pairs() {
    out=$( cd "$BDIR" 2>/dev/null && for f in *.key.sha256; do
               [ -f "$f" ] || continue
               key=${f%.sha256}
               if [ ! -f "$key" ]; then
                   echo "orphaned checksum $f (no $key)"
                   continue
               fi
               sha256sum -c "$f" >/dev/null 2>&1 || echo "sha256sum -c FAILED: $f"
           done )
    if [ ! -d "$BDIR" ]; then
        a_fail "verify_pairs: $BDIR does not exist"
        return
    fi
    [ -z "$out" ] || a_fail "pair verification failed: $out"
}

# --- Setup: working dir, extraction, stubs ------------------------------------

[ -f "$SRC" ] || die "source ConfigMap not found: $SRC"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/sskey-export-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
# The extracted copy is invoked via `sh` for the same reason the CronJob
# invokes the mounted copy: ConfigMap volumes mount files 0644,
# non-executable.
EXTRACTED="$WORK/sealed-secrets-key-export.sh"

# Extract from the STAGED (index) copy when one exists (git show :path),
# matching the suite's staged-content discipline; untracked fresh-clone
# fallback: the working-tree file.
SRC_FILE="$SRC"
if git -C "$REPO_ROOT" show ":apps/sealed-secrets-key-backup/configmap-sealed-secrets-key-export.yaml" > "$WORK/configmap-index.yaml" 2>/dev/null && [ -s "$WORK/configmap-index.yaml" ]; then
    SRC_FILE="$WORK/configmap-index.yaml"
fi

awk '
    inblock && $0 == "" { print ""; next }
    inblock && $0 !~ /^    / { exit }
    inblock { print substr($0, 5); next }
    /^  sealed-secrets-key-export\.sh: \|/ { inblock = 1 }
' "$SRC_FILE" > "$EXTRACTED"

# Extraction sanity: an empty or truncated extraction would otherwise test
# nothing and report green. Die instead.
[ -s "$EXTRACTED" ] || die "extraction from $SRC produced no script"
grep -q '^#!/bin/sh' "$EXTRACTED" || die "extracted script lost its shebang"
grep -q 'kubectl' "$EXTRACTED" || die "extracted script lost its kubectl call"

# kubectl stub: behavior set entirely by env (see header). Renders the
# real v1/List document shape -- item headers at column 0 (`-
# apiVersion: v1`), the key label line at exactly 6-space indent -- so the
# script's item-count and self-certification greps anchor exactly as they
# do against live kubectl output.
STUBBIN="$WORK/bin"
mkdir -p "$STUBBIN"
cat > "$STUBBIN/kubectl" <<'EOF'
#!/bin/sh
# test stub: renders `get secret -l <key-label> -o yaml` List output.
#   KUBECTL_RC            exit code (default 0); nonzero prints a
#                         403-shaped error to stderr, nothing to stdout
#   KUBECTL_ITEMS         key Secrets to render (default 2); 0 -> items: []
#   KUBECTL_MISSING_LABEL when non-empty, item 0 renders WITHOUT the key
#                         label line (self-certification failure shape)
#   KUBECTL_MARKER        bytes folded into each data value -- stdout-leak
#                         probe; alnum-only so it can never collide with a
#                         grep anchor (the script's anchors key on spaces,
#                         colons and line position)
rc="${KUBECTL_RC:-0}"
if [ "$rc" -ne 0 ]; then
    echo "Error from server (Forbidden): secrets is forbidden" >&2
    exit "$rc"
fi
items="${KUBECTL_ITEMS:-2}"
marker="${KUBECTL_MARKER:-c3R1YmtleWRhdGE}"
echo "apiVersion: v1"
if [ "$items" -eq 0 ]; then
    echo "items: []"
    echo "kind: List"
    exit 0
fi
echo "items:"
i=0
while [ "$i" -lt "$items" ]; do
    echo "- apiVersion: v1"
    echo "  data:"
    echo "    tls.crt: ${marker}Y3J0$i"
    echo "    tls.key: ${marker}a2V5$i"
    echo "  kind: Secret"
    echo "  metadata:"
    echo '    creationTimestamp: "2026-04-13T00:18:38Z"'
    echo "    labels:"
    if [ "$i" -eq 0 ] && [ -n "${KUBECTL_MISSING_LABEL:-}" ]; then
        echo "      unrelated-label: value"
    else
        echo "      sealedsecrets.bitnami.com/sealed-secrets-key: active"
    fi
    echo "    name: sealed-secrets-key$i"
    echo "    namespace: kube-system"
    echo "    resourceVersion: \"1928$i\""
    echo "    uid: 4f9d2b6e-1111-2222-3333-44445555666$i"
    echo "  type: kubernetes.io/tls"
    i=$((i + 1))
done
echo "kind: List"
exit 0
EOF
chmod 0755 "$STUBBIN/kubectl"

# mv stub for the checksum-failure case: refuses ONLY the checksum publish
# rename (its destination is the unique *.key.sha256 path) and delegates
# everything else -- including the key publish rename -- to the real
# /bin/mv by absolute path. This is the one injection that lands between
# the script's two atomic renames (case 8b covers the pre-rename
# sha256sum failure separately).
STUBMV="$WORK/bin-mvcksumfail"
mkdir -p "$STUBMV"
cat > "$STUBMV/mv" <<'EOF'
#!/bin/sh
# test stub: fail exactly the checksum publish rename.
for a in "$@"; do
    case "$a" in
        *.key.sha256) exit 1 ;;
    esac
done
exec /bin/mv "$@"
EOF
chmod 0755 "$STUBMV/mv"

# sha256sum stub for case 8b: exits 1 with no output and delegates
# nothing. The fixed script runs `if ! sha256sum "$TMPKEY" > "$TMPCKSUM"`,
# so this failure must redden the run BEFORE either atomic rename. Scoped
# to that one case via PATH (a second dir beside the kubectl stub dir, so
# nothing else ever resolves it).
STUBSHA="$WORK/bin-shafail"
mkdir -p "$STUBSHA"
cat > "$STUBSHA/sha256sum" <<'EOF'
#!/bin/sh
# test stub: sha256sum read/compute failure.
exit 1
EOF
chmod 0755 "$STUBSHA/sha256sum"

# ls stub for the prune-listing-failure case: exits 2 without listing,
# simulating an SMB directory-enumeration error. Scoped to that one case
# via PATH. No delegation needed: the script's first ls call IS the prune
# listing (both renames have already published by then), whose failure is
# the behavior under test -- a red job with the new export KEPT.
STUBLB="$WORK/bin-lsfail"
mkdir -p "$STUBLB"
cat > "$STUBLB/ls" <<'EOF'
#!/bin/sh
# test stub: simulate a failed directory enumeration (SMB hiccup) -- the
# exit code a real ls uses for "cannot access".
exit 2
EOF
chmod 0755 "$STUBLB/ls"

# rm stub for the prune-removal-failure case: fails ONLY removals of
# published export paths (main-*.key / main-*.key.sha256 -- the prune
# targets) and delegates everything else to the real /bin/rm. The EXIT
# trap's cleanup removes HIDDEN temps (.main.* names), which never match
# the case patterns, so trap cleanup keeps working and count_tmp stays 0.
STUBRM="$WORK/bin-rmfail"
mkdir -p "$STUBRM"
cat > "$STUBRM/rm" <<'EOF'
#!/bin/sh
# test stub: fail exactly the prune removals of published exports.
for a in "$@"; do
    case "$a" in
        */main-*.key|*/main-*.key.sha256) exit 1 ;;
    esac
done
exec /bin/rm "$@"
EOF
chmod 0755 "$STUBRM/rm"

# Per-invocation configuration, defaulted for the common (happy) case;
# each case overrides only what it tests.
CFG_MAX=3
CFG_ITEMS=2
CFG_RC=0
CFG_MISSING=""
CFG_MARKER=""
STUBPATH="$STUBBIN"
LOG="$WORK/out.log"

# Runs the extracted script exactly the way production does -- `sh`,
# config via environment only. Leaves the exit code as the function's
# return so the caller can assert it: rc=0; invoke || rc=$?
invoke() {
    PATH="$STUBPATH:$PATH" \
    BACKUP_DIR="$BDIR" \
    MAX_EXPORTS="$CFG_MAX" \
    KUBECTL_ITEMS="$CFG_ITEMS" KUBECTL_RC="$CFG_RC" \
    KUBECTL_MISSING_LABEL="$CFG_MISSING" KUBECTL_MARKER="$CFG_MARKER" \
    sh "$EXTRACTED" >"$LOG" 2>&1
}

echo "=== sealed-secrets-key-export script behavior tests ==="
echo ""

# --- Case 1: MAX_EXPORTS guard matrix -----------------------------------------

begin_case "MAX_EXPORTS guard rejects 0, 00, 010, 09, abc"
for bad in 0 00 010 09 abc; do
    BDIR="$WORK/c1"; mkdir -p "$BDIR"
    CFG_MAX="$bad" CFG_ITEMS=2 CFG_RC=0 CFG_MISSING="" CFG_MARKER=""
    rc=0; invoke || rc=$?
    a_rc 1 "$rc" "MAX_EXPORTS=$bad"
    a_grep "MAX_EXPORTS must be a positive integer" "$LOG" "MAX_EXPORTS=$bad"
done
CFG_MAX=3
# The guard fires before mktemp, so nothing was ever created.
a_eq 0 "$(count_exports)" "published export count"
a_eq 0 "$(count_checksums)" "published checksum count"
a_eq 0 "$(count_tmp)" "hidden temp count"
end_case

# --- Case 2: zero-match selector ------------------------------------------------

begin_case "zero-match selector (KUBECTL_ITEMS=0) exits 1 and publishes nothing"
BDIR="$WORK/c2"; mkdir -p "$BDIR"
CFG_MAX=3 CFG_ITEMS=0 CFG_RC=0 CFG_MISSING="" CFG_MARKER=""
rc=0; invoke || rc=$?
a_rc 1 "$rc" "zero matched secrets"
a_eq 0 "$(count_exports)" "published export count"
a_eq 0 "$(count_tmp)" "hidden temp count (trap removed both)"
a_grep "matched ZERO secrets" "$LOG" "loud zero-match message"
a_grep "removed in-flight temps" "$LOG" "EXIT trap cleanup message"
end_case

# --- Case 3: 403-shaped kubectl failure -----------------------------------------

begin_case "kubectl 403-shaped failure (KUBECTL_RC=1) exits 1 and publishes nothing"
BDIR="$WORK/c3"; mkdir -p "$BDIR"
CFG_MAX=3 CFG_ITEMS=2 CFG_RC=1 CFG_MISSING="" CFG_MARKER=""
rc=0; invoke || rc=$?
a_rc 1 "$rc" "API failure propagates via set -e"
a_eq 0 "$(count_exports)" "published export count"
a_eq 0 "$(count_tmp)" "hidden temp count (trap removed both)"
a_grep "Error from server (Forbidden)" "$LOG" "403 shape reached the job log"
a_grep "removed in-flight temps" "$LOG" "EXIT trap cleanup message"
end_case

# --- Case 4: self-certification failure -----------------------------------------

begin_case "label self-certification failure (one item unlabeled) exits 1, publishes nothing"
BDIR="$WORK/c4"; mkdir -p "$BDIR"
CFG_MAX=3 CFG_ITEMS=2 CFG_RC=0 CFG_MISSING=1 CFG_MARKER=""
rc=0; invoke || rc=$?
a_rc 1 "$rc" "item/label count mismatch"
a_eq 0 "$(count_exports)" "published export count"
a_eq 0 "$(count_tmp)" "hidden temp count (trap removed both)"
a_grep "self-certification failed" "$LOG" "self-certification error message"
end_case

# --- Case 5: happy path -----------------------------------------------------------

begin_case "happy path publishes exactly one key + one verified checksum"
BDIR="$WORK/c5"; mkdir -p "$BDIR"
CFG_MAX=3 CFG_ITEMS=2 CFG_RC=0 CFG_MISSING="" CFG_MARKER=""
rc=0; invoke || rc=$?
a_rc 0 "$rc" "happy path"
a_eq 1 "$(count_exports)" "published export count"
a_eq 1 "$(count_checksums)" "published checksum count"
a_eq 0 "$(count_tmp)" "hidden temp count"
a_grep "Backup OK:" "$LOG" "success summary"
a_grep "generations=2" "$LOG" "summary carries the item count"
a_grep "retained=1" "$LOG" "summary retained count"
verify_pairs
name=$(ls -1 "$BDIR" | grep 'main-.*\.key$')
case "$name" in
    main-20??????T??????Z.key) ;;
    *) a_fail "filename lacks UTC stamp shape main-20??????T??????Z.key: $name" ;;
esac
end_case

# --- Case 6: no key material on stdout --------------------------------------------

begin_case "no key material reaches the job output (marker probe)"
BDIR="$WORK/c6"; mkdir -p "$BDIR"
CFG_MAX=3 CFG_ITEMS=2 CFG_RC=0 CFG_MISSING="" CFG_MARKER=X5eCr3tMark3rX
rc=0; invoke || rc=$?
a_rc 0 "$rc" "marker run"
a_eq 1 "$(count_exports)" "published export count"
a_eq 0 "$(count_tmp)" "hidden temp count"
keyfile="$BDIR/$(ls -1 "$BDIR" | grep 'main-.*\.key$')"
grep -qF 'X5eCr3tMark3rX' "$keyfile" \
    || a_fail "marker missing from the published key file (fixture broken)"
if grep -qF 'X5eCr3tMark3rX' "$LOG"; then
    a_fail "key material (marker) leaked to the job's captured output"
fi
end_case

# --- Case 7: prune matrix, five runs at retention 3 --------------------------------

begin_case "prune matrix: five runs at retention 3 hold the count and prune the oldest pair"
BDIR="$WORK/c7"; mkdir -p "$BDIR"
CFG_MAX=3 CFG_ITEMS=2 CFG_RC=0 CFG_MISSING="" CFG_MARKER=""
# Five sequential runs, 1.1s apart: the UTC stamp has second granularity,
# so the spacing guarantees five distinct (and strictly increasing) stamps.
r=1
while [ "$r" -le 5 ]; do
    [ "$r" -eq 1 ] || sleep 1.1
    LOG="$WORK/c7-run$r.log"
    rc=0; invoke || rc=$?
    a_rc 0 "$rc" "matrix run $r"
    eval "K$r=\$(newest_key)"
    case "$r" in
        1)
            # First run against an empty directory: publishes, prunes nothing.
            a_eq 1 "$(count_exports)" "post-run-1 export count"
            a_grep "retained=1" "$LOG" "run 1 summary retained count"
            if grep -q 'Prune:' "$LOG"; then
                a_fail "run 1 pruned something on an empty directory"
            fi
            ;;
        3)
            a_eq 3 "$(count_exports)" "post-run-3 export count"
            a_eq 3 "$(count_checksums)" "post-run-3 checksum count"
            ;;
        4)
            a_eq 3 "$(count_exports)" "post-run-4 export count (retention holds)"
            a_eq 3 "$(count_checksums)" "post-run-4 checksum count"
            a_grep "Prune: removed 1" "$LOG" "run 4 prune notice"
            [ -e "$K1" ] && a_fail "run 1 key (lexicographically oldest) not pruned: $K1"
            [ -e "$K1.sha256" ] && a_fail "run 1 checksum sibling not pruned: $K1.sha256"
            ;;
        5)
            a_eq 3 "$(count_exports)" "post-run-5 export count (retention holds)"
            a_eq 3 "$(count_checksums)" "post-run-5 checksum count"
            a_grep "retained=3" "$LOG" "run 5 summary retained count"
            a_eq "$K5" "$(newest_key)" "newest retained export is run 5's"
            [ -e "$K2" ] && a_fail "run 2 key not pruned: $K2"
            [ -e "$K2.sha256" ] && a_fail "run 2 checksum sibling not pruned: $K2.sha256"
            [ -f "$K3" ] || a_fail "run 3 key missing from retention: $K3"
            [ -f "$K4" ] || a_fail "run 4 key missing from retention: $K4"
            ;;
    esac
    r=$((r + 1))
done
LOG="$WORK/out.log"
verify_pairs
a_eq 0 "$(count_tmp)" "hidden temp count"
end_case

# --- Case 8: checksum publish failure proves key-first ordering ---------------------

begin_case "checksum publish failure: red job, key already published, no checksum, no temps"
BDIR="$WORK/c8"; mkdir -p "$BDIR"
CFG_MAX=3 CFG_ITEMS=2 CFG_RC=0 CFG_MISSING="" CFG_MARKER=""
STUBPATH="$STUBBIN:$STUBMV"
rc=0; invoke || rc=$?
STUBPATH="$STUBBIN"
# The ordering pin: the key rename (first) succeeded before the checksum
# rename (second) failed, so the failure leaves a PUBLISHED key with NO
# checksum beside it -- the designed crash-between-renames shape the
# restore procedure treats as untrusted rather than silently trusting.
a_rc 1 "$rc" "checksum publish failure surfaces"
a_eq 1 "$(count_exports)" "key WAS published (renamed first)"
a_eq 0 "$(count_checksums)" "no checksum exists for it"
a_eq 0 "$(count_tmp)" "hidden temp count (trap removed the stranded checksum temp)"
keyfile="$BDIR/$(ls -1 "$BDIR" | grep 'main-.*\.key$')"
[ -s "$keyfile" ] || a_fail "published key file is empty: $keyfile"
a_grep "removed in-flight temps" "$LOG" "EXIT trap cleanup message"
if grep -q 'Backup OK:' "$LOG"; then
    a_fail "red run printed a success summary"
fi
end_case

# --- Case 8b: sha256sum failure is red before either rename ------------------------

begin_case "sha256sum failure exits 1, publishes nothing, cleans both temps"
BDIR="$WORK/c8b"; mkdir -p "$BDIR"
CFG_MAX=3 CFG_ITEMS=2 CFG_RC=0 CFG_MISSING="" CFG_MARKER=""
STUBPATH="$STUBBIN:$STUBSHA"
rc=0; invoke || rc=$?
STUBPATH="$STUBBIN"
# The fixed shape: sha256sum writes directly to the checksum temp under
# an `if !` guard, so its failure reddens the run BEFORE either atomic
# rename -- no key, no checksum, and the trap removes both temps. (The
# pre-fix shape this case guards against, found during harness review:
# the old `sha256sum | awk` pipeline swallowed the failure -- a pipeline's
# POSIX exit status is the LAST command's -- and published an empty-hash
# checksum on a GREEN job.)
a_rc 1 "$rc" "sha256sum failure surfaces"
a_eq 0 "$(count_exports)" "published export count"
a_eq 0 "$(count_checksums)" "published checksum count"
a_eq 0 "$(count_tmp)" "hidden temp count (trap removed both)"
a_grep "sha256sum failed" "$LOG" "sha256sum-failure message"
a_grep "removed in-flight temps" "$LOG" "EXIT trap cleanup message"
if grep -q 'Backup OK:' "$LOG"; then
    a_fail "red run printed a success summary"
fi
end_case

# --- Case 9: prune listing failure keeps the new export -----------------------------

begin_case "prune listing failure exits 1 and keeps the new export pair"
BDIR="$WORK/c9"; mkdir -p "$BDIR"
CFG_MAX=3 CFG_ITEMS=2 CFG_RC=0 CFG_MISSING="" CFG_MARKER=""
STUBPATH="$STUBBIN:$STUBLB"
rc=0; invoke || rc=$?
STUBPATH="$STUBBIN"
# A failed enumeration must never masquerade as an empty history: the job
# goes red, the just-published pair survives, and the message says so.
a_rc 1 "$rc" "listing failure surfaces"
a_eq 1 "$(count_exports)" "new export kept"
a_eq 1 "$(count_checksums)" "new checksum kept"
a_eq 0 "$(count_tmp)" "hidden temp count (publish happened, trap no-ops)"
a_grep "cannot list" "$LOG" "listing-failure message"
a_grep "KEPT" "$LOG" "kept-export notice"
if grep -q 'Backup OK:' "$LOG"; then
    a_fail "red run printed a success summary"
fi
verify_pairs
end_case

# --- Case 10: prune REMOVAL failure keeps the new export -----------------------------

begin_case "prune rm failure exits 1, keeps everything, no temps stranded"
BDIR="$WORK/c10"; mkdir -p "$BDIR"
# Seed three export pairs so the new run's prune has real surplus to
# remove; checksums computed for real so verify_pairs stays honest.
for stamp in 20260101T000000Z 20260201T000000Z 20260301T000000Z; do
    echo "seed-$stamp" > "$BDIR/main-$stamp.key"
    ( cd "$BDIR" && sha256sum "main-$stamp.key" > "main-$stamp.key.sha256" )
done
CFG_MAX=2 CFG_ITEMS=2 CFG_RC=0 CFG_MISSING="" CFG_MARKER=""
STUBPATH="$STUBBIN:$STUBRM"
rc=0; invoke || rc=$?
STUBPATH="$STUBBIN"
# The rm stub refuses the first prune removal: red job, the just-published
# pair KEPT (and the older seeds too -- rm fails before removing any), no
# hidden temps stranded (the trap's rm delegates to the real one).
a_rc 1 "$rc" "prune removal failure surfaces"
a_grep "retention prune failed" "$LOG" "prune-failure message"
a_grep "KEPT" "$LOG" "kept-export notice"
if grep -q 'Backup OK:' "$LOG"; then
    a_fail "red run printed a success summary"
fi
a_eq 4 "$(count_exports)" "export count (3 seeds + 1 new, prune refused)"
a_eq 4 "$(count_checksums)" "checksum count (3 seeds + 1 new)"
a_eq 0 "$(count_tmp)" "hidden temp count (trap rm delegated to real rm)"
verify_pairs
end_case

# --- Case 11: stale-temp sweep -------------------------------------------------------

begin_case "stale-temp sweep removes killed-run temps, keeps fresh ones"
BDIR="$WORK/c11"; mkdir -p "$BDIR"
# Seed the shape a killed pod leaves behind: one OLD hidden pair (stranded
# by a kill weeks ago -- mtime aged far past the sweep's +60min via a fixed
# touch -t date) and one FRESH temp (< 60 min old, the shape a live
# concurrent run would own, which the sweep must NOT touch).
echo oldkey > "$BDIR/.main.STRANDEDOLD"
echo oldsum > "$BDIR/.main.sha256.STRANDEDOLD"
touch -t 202001010000 "$BDIR/.main.STRANDEDOLD" "$BDIR/.main.sha256.STRANDEDOLD"
echo fresh > "$BDIR/.main.FRESHTEMP"
CFG_MAX=3 CFG_ITEMS=2 CFG_RC=0 CFG_MISSING="" CFG_MARKER=""
rc=0; invoke || rc=$?
a_rc 0 "$rc" "sweep run stays green"
a_grep "Backup OK:" "$LOG" "success summary"
[ -e "$BDIR/.main.STRANDEDOLD" ] && a_fail "stale key temp survived the sweep"
[ -e "$BDIR/.main.sha256.STRANDEDOLD" ] && a_fail "stale checksum temp survived the sweep"
[ -e "$BDIR/.main.FRESHTEMP" ] || a_fail "fresh temp was reaped (sweep must only touch +60min files)"
a_eq 1 "$(count_exports)" "published export count"
end_case

# --- Case 12: incomplete publications never consume retention ------------------------

begin_case "orphan keys skip retention, aged orphan reaped, fresh orphan kept"
BDIR="$WORK/c12"; mkdir -p "$BDIR"
# Three complete seeded pairs, then two INCOMPLETE publications -- keys with
# no checksum, the crash-between-renames shape. The aged one (fixed touch -t
# date, far past the +60min grace) must be reaped; the fresh one must be
# left alone (a concurrent run could own it). Neither may count toward
# MAX_EXPORTS: with 3 pairs + new run at retention 3, exactly ONE pair (the
# lexicographically oldest) goes -- if orphans consumed slots, two pairs
# would go and the reviewer's A,B,C,D,E,F scenario would evict every
# verifiable fallback.
for stamp in 20260101T000000Z 20260201T000000Z 20260301T000000Z; do
    echo "seed-$stamp" > "$BDIR/main-$stamp.key"
    ( cd "$BDIR" && sha256sum "main-$stamp.key" > "main-$stamp.key.sha256" )
done
echo aged-orphan > "$BDIR/main-20260401T000000Z.key"
touch -t 202001010000 "$BDIR/main-20260401T000000Z.key"
echo fresh-orphan > "$BDIR/main-20260501T000000Z.key"
CFG_MAX=3 CFG_ITEMS=2 CFG_RC=0 CFG_MISSING="" CFG_MARKER=""
rc=0; invoke || rc=$?
a_rc 0 "$rc" "orphan run stays green"
a_grep "Backup OK:" "$LOG" "success summary"
a_grep "Prune: removed 1 old complete pair" "$LOG" "one pair pruned (orphans excluded from the count)"
a_grep "Orphan sweep: removed 1 incomplete publication" "$LOG" "aged-orphan reap notice"
a_grep "retained=3" "$LOG" "retained counts complete pairs only"
[ -e "$BDIR/main-20260101T000000Z.key" ] && a_fail "oldest complete pair not pruned"
[ -e "$BDIR/main-20260101T000000Z.key.sha256" ] && a_fail "pruned pair's checksum sibling not removed"
[ -f "$BDIR/main-20260201T000000Z.key" ] || a_fail "middle seeded pair wrongly pruned"
[ -f "$BDIR/main-20260301T000000Z.key" ] || a_fail "newest seeded pair wrongly pruned"
[ -e "$BDIR/main-20260401T000000Z.key" ] && a_fail "aged orphan key survived the orphan reap"
[ -f "$BDIR/main-20260501T000000Z.key" ] || a_fail "fresh orphan reaped inside the grace window"
verify_pairs
end_case

# --- Case 13: per-item metadata strip --------------------------------------------------

begin_case "published export carries no resourceVersion/uid/creationTimestamp"
BDIR="$WORK/c13"; mkdir -p "$BDIR"
CFG_MAX=3 CFG_ITEMS=2 CFG_RC=0 CFG_MISSING="" CFG_MARKER=""
rc=0; invoke || rc=$?
a_rc 0 "$rc" "strip run stays green"
keyfile="$BDIR/$(ls -1 "$BDIR" | grep 'main-.*\.key$')"
# Fixture honesty first: if the stub ever stops emitting the metadata lines,
# the absences below would pass vacuously.
grep -q 'resourceVersion' "$STUBBIN/kubectl" || a_fail "kubectl stub fixture lost its resourceVersion line (test vacuous)"
grep -q '    uid: ' "$STUBBIN/kubectl" || a_fail "kubectl stub fixture lost its uid line (test vacuous)"
# The strip: server-set metadata must be gone from every item -- an apply on
# a fresh cluster is a CREATE, and the API server rejects a create carrying
# resourceVersion ("resourceVersion should not be set on objects to be
# created").
grep -q '^    creationTimestamp:' "$keyfile" && a_fail "creationTimestamp survived the strip"
grep -q '^    resourceVersion:' "$keyfile" && a_fail "resourceVersion survived the strip"
grep -q '^    uid:' "$keyfile" && a_fail "uid survived the strip"
# ...and the payload itself must be intact: both items, with their data.
a_eq 2 "$(grep -c '^- apiVersion: v1$' "$keyfile" || :)" "item count after the strip"
grep -q '^    tls.key: ' "$keyfile" || a_fail "item data lost by the strip"
grep -q '^    name: sealed-secrets-key0' "$keyfile" || a_fail "item name lost by the strip"
verify_pairs
end_case

# --- Case 14: prune with a space in BACKUP_DIR --------------------------------------

begin_case "BACKUP_DIR with a space prunes complete paths, not fragments"
BDIR="$WORK/c14/backup share"; mkdir -p "$BDIR"
# Three complete seeded pairs at retention 3: the new run makes four pairs,
# forcing a real prune through a path containing a space. The pre-fix
# for-in word-splitting would rm nonexistent path fragments (rm -f succeeds
# silently) and report a green prune that never happened.
for stamp in 20260101T000000Z 20260201T000000Z 20260301T000000Z; do
    echo "seed-$stamp" > "$BDIR/main-$stamp.key"
    ( cd "$BDIR" && sha256sum "main-$stamp.key" > "main-$stamp.key.sha256" )
done
CFG_MAX=3 CFG_ITEMS=2 CFG_RC=0 CFG_MISSING="" CFG_MARKER=""
rc=0; invoke || rc=$?
a_rc 0 "$rc" "spaced-path run stays green"
a_grep "Prune: removed 1 old complete pair" "$LOG" "prune happened through the spaced path"
[ -e "$BDIR/main-20260101T000000Z.key" ] && a_fail "oldest pair survived (path was split into fragments)"
[ -e "$BDIR/main-20260101T000000Z.key.sha256" ] && a_fail "oldest checksum survived (path was split into fragments)"
[ -f "$BDIR/main-20260201T000000Z.key" ] || a_fail "kept pair missing"
[ -f "$BDIR/main-20260301T000000Z.key" ] || a_fail "kept pair missing"
a_eq 3 "$(count_exports)" "export count after prune (2 seeds + new)"
a_grep "retained=3" "$LOG" "summary retained count"
verify_pairs
end_case

# --- Summary ------------------------------------------------------------------------

echo ""
if [ "$FAIL" -eq 0 ]; then
    echo "=== PASS: all $PASS cases passed ==="
    exit 0
fi
echo "=== FAIL: $FAIL of $((PASS + FAIL)) cases failed ==="
exit 1
