#!/bin/sh
# tests/test-mongodb-backup.sh -- behavior tests for the shared nightly
# mongodump backup script
# (apps/percona-mongodb/configmap-mongodb-backup-script.yaml).
#
# WHY THIS EXISTS (plan docs/plans/2026-12-09-002..., U4): the mongodump
# script's guarantees -- credential/name guards, numeric knob guard matrix,
# atomic publish after gzip integrity + size floor, password redaction of
# the echoed URI, prune-failure-keeps-dump, orphan sweep, in-flight temp
# uniqueness under PID-1 overlap, and the mongodump argv contract --
# previously had no re-runnable proof. This harness is that proof. It is
# wired into .githooks/pre-commit item 15: staging the mongo backup
# ConfigMap, this file, or any sibling harness re-runs the whole suite
# against the staged-index snapshot.
#
# DESIGN (mirrors tests/test-db-backup.sh):
#   - Self-contained POSIX sh (runs under dash and bash): no cluster, no
#     database, no mongodump binary. Harness conventions: die() aborts on
#     setup errors, begin_case/end_case bracket each case, assertion
#     helpers record failures and print detail only when they fail,
#     mktemp -d working dir with a cleanup trap, one result line per case,
#     final PASS/FAIL summary, non-zero exit on any failure.
#   - The script under test is EXTRACTED from the ConfigMap YAML block
#     scalar at run time -- never a copy-pasted duplicate, which could
#     drift from what the cluster actually runs. Extraction reads the
#     STAGED (index) copy when one exists, matching the suite's
#     staged-content discipline (hook items 12-14 read `git show :path`):
#     under partial staging (git add -p) the index can differ from the
#     working tree, and the harness must test exactly what is being
#     committed. Untracked-fresh-clone fallback: the working-tree file.
#     awk strips the 4-space indent; a sanity check dies loudly if
#     extraction ever breaks.
#   - mongodump is stubbed via PATH: payload size, raw-vs-gzip payload,
#     exit code, an optional stderr line, and an argv-capture path are all
#     env-configurable (MONGODUMP_BYTES / MONGODUMP_RAW / MONGODUMP_RC /
#     MONGODUMP_ERRLINE / MONGODUMP_ARGV). The stub parses --archive= (the
#     argv form the script pins) and records its full argv one arg per
#     line. The happy-path payload is gzip of /dev/urandom: INCOMPRESSIBLE
#     source data, so the compressed archive stays at least the requested
#     size and clears the MIN_DUMP_BYTES floor. (/dev/zero gzip-compresses
#     ~20000:1 -- 65536 zero bytes become ~40 archive bytes -- and would
#     fail every floor case; verified while building this harness.) The
#     MONGODUMP_RAW knob is not in the plan's three-knob stub list but is
#     required by the plan's own integrity scenario ("stub writes raw
#     non-gzip bytes"). rm/ls stubs reuse the PG harness's refusal patterns
#     for the prune delete-failure, prune listing-failure, and sweep
#     listing-failure cases.
#   - Every case runs the extracted script via `sh`, mirroring production
#     (`sh /scripts/mongodb-backup.sh` -- ConfigMap volumes mount files
#     0644, non-executable).
#   - TZ=UTC on every invocation pins the filename timestamps; orphan ages
#     come from fixed past timestamps (touch -t 202001010000) or relative
#     ones far inside the asserted window (touch -d '30 minutes ago'), so
#     no case depends on the host timezone or the wall clock, and no case
#     ever sleeps.
#
# Usage: ./tests/test-mongodb-backup.sh   (the pre-commit hook invokes it
#        from the staged-index snapshot as `bash tests/test-mongodb-backup.sh`;
#        the script is POSIX and runs the same under both)
# Case total: 26 (one begin_case per PASS line -- keep this in step when
# adding or removing cases).
# Runtime budget: well under 10 seconds on one core.

set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC="$REPO_ROOT/apps/percona-mongodb/configmap-mongodb-backup-script.yaml"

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

# Exit-code assertion: the script's whole contract is its exit code, so
# every case asserts it first.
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

# Inverse needle: the output must NOT contain this (e.g. no password bytes,
# no message from a guard stage the run must never have reached).
a_no_grep() {
    if grep -qF -- "$1" "$2"; then
        a_fail "$3: output unexpectedly contains '$1'"
    fi
}

count_dumps() {
    # ls -1 does not list dotfiles, so the in-flight temp can never inflate
    # this count even before its name is considered.
    ls -1 "$DD" 2>/dev/null | grep -c '\.archive\.gz$'
}

count_tmp() {
    # The in-flight temp is a hidden mktemp file (.<db>.<random>, no fixed
    # suffix). DD holds no other dotfiles unless a case seeds them, so any
    # unexpected hidden file found here is a stranded temp. -mindepth 1
    # keeps DD itself out of the count.
    find "$DD" -mindepth 1 -type f -name '.*' 2>/dev/null | wc -l
}

count_all_files() {
    # Every regular file ANYWHERE under BDIR, regardless of name or depth.
    # Used by the failure cases to assert the share was left untouched: no
    # archive published, no hidden temp stranded, AND no stderr-capture
    # temp under the share (U1.D3 capture pin -- the capture file is named
    # mongodb-backup-stderr.* and is neither hidden nor dump-shaped, so
    # count_tmp alone would miss it).
    find "$BDIR" -mindepth 1 -type f 2>/dev/null | wc -l
}

# --- Setup: working dir, extraction, stubs ----------------------------------

[ -f "$SRC" ] || die "source ConfigMap not found: $SRC"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/mongodb-backup-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
# chmod 0644 on the extracted copy mirrors the production mount mode; it is
# invoked via `sh` for the same reason the CronJobs invoke the mounted copy.
EXTRACTED="$WORK/mongodb-backup.sh"

# Extract from the STAGED (index) copy when one exists, matching the
# suite's staged-content discipline. Untracked-fresh-clone fallback: the
# working-tree file.
SRC_FILE="$SRC"
if git -C "$REPO_ROOT" show ":apps/percona-mongodb/configmap-mongodb-backup-script.yaml" > "$WORK/configmap-index.yaml" 2>/dev/null && [ -s "$WORK/configmap-index.yaml" ]; then
    SRC_FILE="$WORK/configmap-index.yaml"
fi

awk '
    inblock && $0 == "" { print ""; next }
    inblock && $0 !~ /^    / { exit }
    inblock { print substr($0, 5); next }
    /^  mongodb-backup\.sh: \|/ { inblock = 1 }
' "$SRC_FILE" > "$EXTRACTED"

# Extraction sanity: an empty or truncated extraction would otherwise test
# nothing and report green. Die instead.
[ -s "$EXTRACTED" ] || die "extraction from $SRC produced no script"
grep -q '^#!/bin/sh' "$EXTRACTED" || die "extracted script lost its shebang"
grep -q 'mongodump' "$EXTRACTED" || die "extracted script lost its mongodump call"

# mongodump stub: behavior set entirely by env (see header).
STUBBIN="$WORK/bin"
mkdir -p "$STUBBIN"
cat > "$STUBBIN/mongodump" <<'EOF'
#!/bin/sh
# test stub: MONGODUMP_BYTES source bytes compressed into the --archive=
# target, then an optional MONGODUMP_ERRLINE emitted to stderr, then exit
# MONGODUMP_RC. MONGODUMP_RAW=1 writes raw (non-gzip) bytes instead, for
# the integrity-failure case. The full argv is recorded one arg per line to
# MONGODUMP_ARGV when set -- existence of that file therefore proves
# mongodump was actually invoked.
out=""
for a in "$@"; do
    case "$a" in
        --archive=*) out="${a#--archive=}" ;;
    esac
done
if [ -n "${MONGODUMP_ARGV:-}" ]; then
    for a in "$@"; do
        printf '%s\n' "$a"
    done > "$MONGODUMP_ARGV"
fi
[ -n "$out" ] || out=/dev/null
if [ "${MONGODUMP_RAW:-0}" = "1" ]; then
    head -c "${MONGODUMP_BYTES:-65536}" /dev/zero > "$out"
else
    # Incompressible payload: gzip of /dev/urandom stays >= the requested
    # size, so the archive clears the MIN_DUMP_BYTES floor. /dev/zero
    # would compress ~20000:1 and break every floor case.
    head -c "${MONGODUMP_BYTES:-65536}" /dev/urandom | gzip > "$out"
fi
err="${MONGODUMP_ERRLINE:-}"
if [ -n "$err" ]; then
    printf '%s\n' "$err" >&2
fi
exit "${MONGODUMP_RC:-0}"
EOF
chmod 0755 "$STUBBIN/mongodump"

# rm stub for the prune delete-failure case: refuses (no deletion) any
# seeded old archive and exits nonzero; everything else -- including any
# trap cleanup, should it ever fire -- is delegated to the real /bin/rm by
# absolute path (a PATH lookup here would recurse into this stub).
STUBRM="$WORK/bin-rmfail"
mkdir -p "$STUBRM"
cat > "$STUBRM/rm" <<'EOF'
#!/bin/sh
for a in "$@"; do
    case "$a" in
        *-2025*-*.archive.gz) exit 1 ;;
    esac
done
exec /bin/rm -f "$@"
EOF
chmod 0755 "$STUBRM/rm"

# ls stub for the prune-listing-failure case: exits 2 without listing,
# simulating an SMB directory-enumeration error. Scoped to that one case
# via PATH, exactly like the rm stub above. No delegation needed: the stub
# fails BOTH of the script's ls call sites -- the orphan sweep's `ls -1a`
# first, which the sweep fail-safes past with a WARN (housekeeping never
# blocks a backup), and then the prune listing, whose failure is the
# behavior under test: the script exits rc 1 with tonight's archive KEPT.
STUBLB="$WORK/bin-lsfail"
mkdir -p "$STUBLB"
cat > "$STUBLB/ls" <<'EOF'
#!/bin/sh
# test stub: simulate a failed directory enumeration (SMB hiccup) -- the
# exit code a real ls uses for "cannot access".
exit 2
EOF
chmod 0755 "$STUBLB/ls"

# ls stub for the sweep-listing-failure case: fails ONLY the orphan sweep's
# listing -- the script's sole `ls -1a` call, whose flag no prune listing
# carries -- and delegates every other shape to the real /bin/ls, so the
# sweep is skipped while the backup still runs to publication (exactly the
# production fail-safe under test).
STUBLS="$WORK/bin-lssweepfail"
mkdir -p "$STUBLS"
cat > "$STUBLS/ls" <<'EOF'
#!/bin/sh
for a in "$@"; do
    case "$a" in
        -1a) exit 2 ;;
    esac
done
exec /bin/ls "$@"
EOF
chmod 0755 "$STUBLS/ls"

# sort stub for the prune mid-stage-failure case: exits 1 without sorting,
# simulating the failure class the stage-checked prune exists to surface
# (in a bare a|b|c pipeline only xargs's status was observable, so a
# failing sort used to vanish behind "Backup OK"). Scoped to that one case
# via PATH, exactly like the rm and ls stubs above. No delegation needed:
# the backup script's only sort call site is the prune's descending sort.
STUBSF="$WORK/bin-sortfail"
mkdir -p "$STUBSF"
cat > "$STUBSF/sort" <<'EOF'
#!/bin/sh
# test stub: simulate a failed sort (temp-space/OOM I/O error) inside the
# prune pipeline -- the stage whose failure a one-`if`-around-the-whole-
# pipeline prune swallows behind xargs's exit status.
exit 1
EOF
chmod 0755 "$STUBSF/sort"

# tr stub for the prune tr-stage-failure case: exits 1 without
# translating, simulating the failure class the file-capture stage check
# exists to surface (a failing tr feeding xargs empty input used to go
# green behind `xargs -r`'s success). Scoped to that one case via PATH,
# exactly like the sort stub above. No delegation needed: the backup
# script's only tr call site is the prune's newline-to-NUL translation.
STUBTF="$WORK/bin-trfail"
mkdir -p "$STUBTF"
cat > "$STUBTF/tr" <<'EOF'
#!/bin/sh
# test stub: simulate a failed tr inside the prune pipeline -- the stage
# whose failure a shared-pipe handoff to xargs used to swallow (empty
# input, `xargs -r` exits 0, "Backup OK" with an unpruned pool).
exit 1
EOF
chmod 0755 "$STUBTF/tr"

# Temp-name collision probe for the overlap case: evaluates the extracted
# script's DUMP_TMP assignment TWICE within one shell process. $$ is
# constant across both evaluations -- exactly the production condition,
# where `sh` is PID 1 in every backup pod and a $$-based temp name would
# make two overlapping runs (a manual `kubectl create job --from` beside
# the nightly Job) target the same in-flight file and interleave two
# mongodump writes into one corrupt archive. mktemp must yield distinct
# names. The same probe runs against the ERR_CAP assignment -- the /tmp
# stderr-capture temp (U1.D3) is the second mktemp derivation with the
# same PID-1 exposure, and its path is asserted to stay under /tmp, never
# under BACKUP_DIR. Prints four paths (dump temps then capture temps) and
# removes the files it created.
cat > "$WORK/tmpcollide.sh" <<'EOF'
DB_NAME="$1"; BACKUP_DIR="$2"; SCRIPT="$3"
DUMP_DIR="$BACKUP_DIR/$DB_NAME"
mkdir -p "$DUMP_DIR"
eval "$(grep '^DUMP_TMP=' "$SCRIPT")"; one=$DUMP_TMP
eval "$(grep '^DUMP_TMP=' "$SCRIPT")"; two=$DUMP_TMP
rm -f "$one" "$two"
eval "$(grep '^ERR_CAP=' "$SCRIPT" | grep mktemp)"; cap1=$ERR_CAP
eval "$(grep '^ERR_CAP=' "$SCRIPT" | grep mktemp)"; cap2=$ERR_CAP
rm -f "$cap1" "$cap2"
printf '%s\n%s\n%s\n%s\n' "$one" "$two" "$cap1" "$cap2"
EOF
chmod 0755 "$WORK/tmpcollide.sh"

# Per-invocation configuration, defaulted for the common (happy) case; each
# case calls reset_cfg first and overrides only the knobs it tests, so no
# value can leak from a previous case.
CFG_DB=LibreChat
CFG_USER=librechat
CFG_PASS=TestPass99
CFG_MIN=4096
CFG_MAX=14
CFG_GRACE=7200
CFG_BYTES=65536
CFG_RC=0
CFG_RAW=0
CFG_ERRLINE=""
STUBPATH="$STUBBIN"
LOG="$WORK/out.log"
CAPTURE="$WORK/mongodump-argv.log"

reset_cfg() {
    CFG_DB=LibreChat
    CFG_USER=librechat
    CFG_PASS=TestPass99
    CFG_MIN=4096
    CFG_MAX=14
    CFG_GRACE=7200
    CFG_BYTES=65536
    CFG_RC=0
    CFG_RAW=0
    CFG_ERRLINE=""
    STUBPATH="$STUBBIN"
}

fresh_dir() {
    BDIR="$WORK/$1"
    mkdir -p "$BDIR"
    DD="$BDIR/$CFG_DB"
    # Pre-create the dump folder for cases that seed fixtures into it
    # before the run (the script mkdir -ps it itself, but seeding happens
    # first). Guard-case DB values are NOT mkdir'd: they are invalid
    # identifiers the script must reject before touching the filesystem --
    # the same class check, so a ../evil style value can never become a
    # path traversal in the harness itself.
    case "$CFG_DB" in
        ""|*[!A-Za-z0-9_-]*) ;;
        *) mkdir -p "$DD" ;;
    esac
}

# Runs the extracted script exactly the way production does -- `sh`, config
# via environment only. Clears the argv capture first so its existence (or
# absence) after the run is a fresh fact about THIS run: present means the
# stub was actually invoked, absent means the script exited before the dump
# stage. Leaves the exit code as the function's return so the caller can
# assert it: rc=0; invoke "$LOG" || rc=$?
invoke() {
    rm -f "$CAPTURE"
    PATH="$STUBPATH:$PATH" \
    DB_NAME="$CFG_DB" \
    DB_USER="$CFG_USER" \
    DB_PASSWORD="$CFG_PASS" \
    BACKUP_DIR="$BDIR" \
    TZ=UTC \
    MIN_DUMP_BYTES="$CFG_MIN" MAX_BACKUPS="$CFG_MAX" ORPHAN_GRACE_SECONDS="$CFG_GRACE" \
    MONGODUMP_BYTES="$CFG_BYTES" MONGODUMP_RC="$CFG_RC" \
    MONGODUMP_RAW="$CFG_RAW" MONGODUMP_ERRLINE="$CFG_ERRLINE" \
    MONGODUMP_ARGV="$CAPTURE" \
    sh "$EXTRACTED" >"$LOG" 2>&1
}

# Seeds n empty fake archives with 2025-01 timestamps: fixed-width, always
# lexically older than tonight's real (TZ=UTC) stamp.
seed_archives() {
    n=0
    while [ "$n" -lt "$1" ]; do
        : > "$DD/$CFG_DB-202501$(printf '%02d' "$n")-000000.archive.gz"
        n=$((n + 1))
    done
}

echo "=== mongodb-backup script behavior tests ==="
echo ""

# --- Case 1: DB_NAME guards (empty + identifier charset) ----------------------

begin_case "DB_NAME guard rejects empty and path/glob characters before any dump work"
for badname in "" "../evil" "Libre.Chat" "Libre*Chat" "Lib[re]Chat"; do
    reset_cfg
    fresh_dir "c1"
    CFG_DB="$badname"
    rc=0; invoke "$LOG" || rc=$?
    if [ -z "$badname" ]; then
        a_rc 1 "$rc" "DB_NAME empty"
        a_grep "DB_NAME is not set" "$LOG" "DB_NAME empty"
    else
        a_rc 1 "$rc" "DB_NAME=$badname"
        a_grep "DB_NAME contains characters outside A-Za-z0-9_-" "$LOG" "DB_NAME=$badname"
    fi
    # The name guards run before the sweep and the dump: no sweep summary in
    # the log, and the mongodump stub never invoked (no argv capture).
    a_no_grep "Orphan sweep" "$LOG" "DB_NAME=$badname fires before the sweep"
    [ ! -e "$CAPTURE" ] || a_fail "DB_NAME=$badname: mongodump was invoked despite the guard"
done
end_case

# --- Case 2: DB_USER guards (empty + identifier charset) ----------------------

begin_case "DB_USER guard rejects empty and URI-userinfo characters before any dump work"
for baduser in "" "librechat:x" "us@er"; do
    reset_cfg
    fresh_dir "c2"
    CFG_USER="$baduser"
    rc=0; invoke "$LOG" || rc=$?
    if [ -z "$baduser" ]; then
        a_rc 1 "$rc" "DB_USER empty"
        a_grep "DB_USER is not set" "$LOG" "DB_USER empty"
    else
        a_rc 1 "$rc" "DB_USER=$baduser"
        a_grep "DB_USER contains characters outside A-Za-z0-9_-" "$LOG" "DB_USER=$baduser"
    fi
    a_no_grep "Orphan sweep" "$LOG" "DB_USER=$baduser fires before the sweep"
    [ ! -e "$CAPTURE" ] || a_fail "DB_USER=$baduser: mongodump was invoked despite the guard"
done
end_case

# --- Case 3: DB_PASSWORD guards (empty + alphanumeric allowlist) --------------

begin_case "DB_PASSWORD guard rejects empty and every non-alphanumeric class with the rotation rule"
# Empty first (fail-fast), then one case per URI-reserved class the plan
# names, plus whitespace. All are guard-rejected before the URI is built.
for badpass in "" "Test@Pass99" "Test:Pass99" "Test/Pass99" "Test%Pass99" "Test*Pass99" "Test\\Pass99" "Test Pass99"; do
    reset_cfg
    fresh_dir "c3"
    CFG_PASS="$badpass"
    rc=0; invoke "$LOG" || rc=$?
    a_rc 1 "$rc" "DB_PASSWORD=$badpass"
    if [ -z "$badpass" ]; then
        a_grep "DB_PASSWORD is missing or empty" "$LOG" "DB_PASSWORD empty"
        # Ordering pin from the script's own docs: the orphan sweep runs
        # BEFORE the credential checks, so the sweep summary must already
        # be in the log when the password guard fires.
        a_grep "Orphan sweep (LibreChat)" "$LOG" "sweep precedes the password guard"
    else
        a_grep "DB_PASSWORD contains characters outside A-Za-z0-9" "$LOG" "DB_PASSWORD=$badpass"
        a_grep "rotate the password to alphanumeric-only" "$LOG" "rotation-rule pointer ($badpass)"
    fi
    [ ! -e "$CAPTURE" ] || a_fail "DB_PASSWORD=$badpass: mongodump was invoked despite the guard"
done
end_case

# --- Case 4: MIN_DUMP_BYTES guard matrix ---------------------------------------

begin_case "MIN_DUMP_BYTES accepts only plain positive integers (empty takes the default)"
reset_cfg
for bad in 0 00 010 09 abc " 5" +5; do
    fresh_dir "c4"
    CFG_MIN="$bad"
    rc=0; invoke "$LOG" || rc=$?
    a_rc 1 "$rc" "MIN_DUMP_BYTES=$bad"
    a_grep "MIN_DUMP_BYTES must be a positive integer" "$LOG" "MIN_DUMP_BYTES=$bad"
    a_no_grep "Orphan sweep" "$LOG" "MIN_DUMP_BYTES=$bad fires before the sweep"
done
# Accept side: '' falls back to the fleet default via \${VAR:-default}
# (unset AND empty are the same); plain 5 and 10 are valid floors.
for good in "" 5 10; do
    fresh_dir "c4"
    CFG_MIN="$good"
    rc=0; invoke "$LOG" || rc=$?
    a_rc 0 "$rc" "MIN_DUMP_BYTES='$good' accepted"
    a_no_grep "must be a positive integer" "$LOG" "MIN_DUMP_BYTES='$good' rejected wrongly"
    a_grep "Backup OK:" "$LOG" "MIN_DUMP_BYTES='$good' run completed"
done
end_case

# --- Case 5: MAX_BACKUPS guard matrix ------------------------------------------

begin_case "MAX_BACKUPS accepts only plain positive integers (empty takes the default)"
reset_cfg
for bad in 0 00 010 09 abc " 5" +5; do
    fresh_dir "c5"
    CFG_MAX="$bad"
    rc=0; invoke "$LOG" || rc=$?
    a_rc 1 "$rc" "MAX_BACKUPS=$bad"
    a_grep "MAX_BACKUPS must be a positive integer" "$LOG" "MAX_BACKUPS=$bad"
    a_no_grep "Orphan sweep" "$LOG" "MAX_BACKUPS=$bad fires before the sweep"
done
for good in "" 5 10 999999999; do
    fresh_dir "c5"
    CFG_MAX="$good"
    rc=0; invoke "$LOG" || rc=$?
    a_rc 0 "$rc" "MAX_BACKUPS='$good' accepted"
    a_no_grep "must be a positive integer" "$LOG" "MAX_BACKUPS='$good' rejected wrongly"
    a_grep "Backup OK:" "$LOG" "MAX_BACKUPS='$good' run completed"
done
end_case

# --- Case 6: ORPHAN_GRACE_SECONDS guard matrix ---------------------------------

begin_case "ORPHAN_GRACE_SECONDS accepts only plain positive integers (empty takes the default)"
reset_cfg
for bad in 0 00 010 09 abc " 5" +5; do
    fresh_dir "c6"
    CFG_GRACE="$bad"
    rc=0; invoke "$LOG" || rc=$?
    a_rc 1 "$rc" "ORPHAN_GRACE_SECONDS=$bad"
    a_grep "ORPHAN_GRACE_SECONDS must be a positive integer" "$LOG" "ORPHAN_GRACE_SECONDS=$bad"
    a_no_grep "Orphan sweep" "$LOG" "ORPHAN_GRACE_SECONDS=$bad fires before the sweep"
done
for good in "" 5 10; do
    fresh_dir "c6"
    CFG_GRACE="$good"
    rc=0; invoke "$LOG" || rc=$?
    a_rc 0 "$rc" "ORPHAN_GRACE_SECONDS='$good' accepted"
    a_no_grep "must be a positive integer" "$LOG" "ORPHAN_GRACE_SECONDS='$good' rejected wrongly"
    a_grep "Backup OK:" "$LOG" "ORPHAN_GRACE_SECONDS='$good' run completed"
done
end_case

# --- Case 7: dump failure -- redaction, capture pin, nothing published ---------

begin_case "dump failure redacts the password, never leaves a capture temp on the share, publishes nothing"
reset_cfg
fresh_dir "c7"
# The stub's stderr line embeds the REAL password exactly as mongodump
# echoes the full URI on a connect failure (verified live against the
# pinned image -- the exposure this redaction exists for).
CFG_PASS=SuperSecret99
CFG_RC=1
CFG_ERRLINE="mongodump error: failed to connect mongodb://librechat:SuperSecret99@mongodb-rs0.mongodb.svc.cluster.local:27017/LibreChat"
rc=0; invoke "$LOG" || rc=$?
a_rc 1 "$rc" "mongodump rc=1 propagates"
# Redacted form visible for diagnosis (username and host legible)...
a_grep "mongodb://librechat:***@mongodb-rs0.mongodb.svc.cluster.local:27017/LibreChat" "$LOG" "redacted URI"
a_grep "no archive published" "$LOG" "failure message"
# ...and NO password bytes anywhere in the retained output.
a_no_grep "SuperSecret99" "$LOG" "password leaked to output"
# U1.D3 capture pin: the stderr capture lives under /tmp, never under
# $BACKUP_DIR. A capture temp there is neither hidden nor dump-shaped, so
# the whole-tree file count is the only assertion that catches it -- and it
# must be ZERO: no capture temp, no hidden dump temp, no published archive.
a_eq 0 "$(count_all_files)" "BDIR tree must hold zero files after a failed dump"
a_eq 0 "$(count_dumps)" "*.archive.gz count"
[ -s "$CAPTURE" ] || a_fail "mongodump was never invoked -- case did not reach the dump stage"
end_case

# --- Case 8: redaction robustness -- '@'-containing userinfo -------------------

begin_case "redaction survives guard-violating '@'-containing userinfo without a sed crash"
reset_cfg
fresh_dir "c8"
# The DB_PASSWORD stays valid (it passed the guard); the stderr line is
# arbitrary mongodump output shaped as a URI with an '@' INSIDE the
# password segment -- the class the plan says must mask best-effort, not
# crash the sed under set -eu.
CFG_RC=1
CFG_ERRLINE="mongodb://backupuser:pa@ss@host/LibreChat"
rc=0; invoke "$LOG" || rc=$?
a_rc 1 "$rc" "dump failure with '@' in userinfo"
# First userinfo segment masked, mask truncated at the first '@'
# (best-effort per the constant structural pattern)...
a_grep "mongodb://backupuser:***@ss@host/LibreChat" "$LOG" "best-effort masked line"
# ...the raw password segment never printed...
a_no_grep "://backupuser:pa@" "$LOG" "unmasked '@' userinfo leaked"
# ...and sed completing is exactly the redacted line being present (a sed
# crash under set -eu would abort before emitting it).
a_grep "no archive published" "$LOG" "run reached the rc handling"
end_case

# --- Case 9: redaction robustness -- empty password segment --------------------

begin_case "redaction masks an empty password segment and the job still fails red"
reset_cfg
fresh_dir "c9"
# Plan-vs-script note: the plan's literal scenario ("empty-password env
# with rc=1 -> redaction still fires") is unreachable -- an empty
# DB_PASSWORD is guard-rejected before mongodump ever runs (covered in
# case 3). The reachable shape of "empty password in the echoed URI" is an
# ERRLINE with an empty password segment and a valid DB_PASSWORD, which is
# what this case runs. (Plan discrepancy -- reported, not papered over.)
CFG_RC=1
CFG_ERRLINE="mongodb://backupuser:@host/LibreChat"
rc=0; invoke "$LOG" || rc=$?
a_rc 1 "$rc" "dump failure with empty pass segment"
a_grep "mongodb://backupuser:***@host/LibreChat" "$LOG" "empty pass segment masked"
a_grep "no archive published" "$LOG" "run reached the rc handling"
end_case

# --- Case 10: mongodump argv contract -------------------------------------------

begin_case "argv contract: --gzip, hidden --archive inside the dump dir, pinned URI"
reset_cfg
fresh_dir "c10"
rc=0; invoke "$LOG" || rc=$?
a_rc 0 "$rc" "run for argv capture"
[ -s "$CAPTURE" ] || a_fail "mongodump argv capture missing/empty"
a_eq 1 "$(grep -c '^--uri=' "$CAPTURE")" "exactly one --uri arg"
a_grep "--gzip" "$CAPTURE" "--gzip flag"
# The dump target is the hidden mktemp INSIDE this database's dump folder
# (atomic-publish precondition: same-directory rename later).
arch=$(grep '^--archive=' "$CAPTURE" | sed 's/^--archive=//')
case "$arch" in
    "$DD"/."$CFG_DB".*) ;;
    *) a_fail "--archive is not a hidden temp inside $DD: $arch" ;;
esac
# U1.D1: the /$DB_NAME PATH SEGMENT is the dump target (authSource alone
# only selects the authentication database); the default MONGO_HOST (unset
# in this harness) must appear verbatim; authSource and readPreference pin
# the query string.
a_grep "mongodb://$CFG_USER:$CFG_PASS@mongodb-rs0.mongodb.svc.cluster.local:27017/$CFG_DB?" "$CAPTURE" "URI userinfo+host+dump-target segment"
a_grep "authSource=$CFG_DB&readPreference=secondaryPreferred" "$CAPTURE" "URI query string"
end_case

# --- Case 11: gzip integrity failure --------------------------------------------

begin_case "raw non-gzip payload fails gzip -t, temp deleted, nothing published"
reset_cfg
fresh_dir "c11"
# Raw bytes well ABOVE the floor: proves the failure is the integrity
# check, not the size floor (gzip -t runs first).
CFG_RAW=1
CFG_BYTES=65536
rc=0; invoke "$LOG" || rc=$?
a_rc 1 "$rc" "gzip integrity failure"
a_grep "gzip integrity check failed" "$LOG" "integrity message"
a_eq 0 "$(count_all_files)" "nothing left on the share"
a_eq 0 "$(count_dumps)" "*.archive.gz count"
a_eq 0 "$(count_tmp)" "hidden temp count"
end_case

# --- Case 12: undersized archive -------------------------------------------------

begin_case "valid gzip below the size floor is deleted and the job fails"
reset_cfg
fresh_dir "c12"
# 100 urandom bytes compress to ~123 bytes -- a VALID gzip stream far
# below the 4096 floor (default, unset here).
CFG_BYTES=100
rc=0; invoke "$LOG" || rc=$?
a_rc 1 "$rc" "undersized dump"
a_grep "below the MIN_DUMP_BYTES floor" "$LOG" "size-floor message"
a_eq 0 "$(count_all_files)" "nothing left on the share"
a_eq 0 "$(count_dumps)" "*.archive.gz count"
a_eq 0 "$(count_tmp)" "hidden temp count"
end_case

# --- Case 13: happy path ----------------------------------------------------------

begin_case "happy path publishes exactly one seconds-stamped 0644 gzip archive"
reset_cfg
fresh_dir "c13"
rc=0; invoke "$LOG" || rc=$?
a_rc 0 "$rc" "happy path"
a_eq 1 "$(count_dumps)" "*.archive.gz count"
a_eq 0 "$(count_tmp)" "hidden temp count"
a_grep "Backup OK:" "$LOG" "success summary"
name=$(ls -1 "$DD" | grep '\.archive\.gz$')
case "$name" in
    "$CFG_DB"-20??????-??????.archive.gz) ;;
    *) a_fail "filename lacks seconds-precision stamp: $name" ;;
esac
# mktemp creates 0600; the publish step must restore the browse mode 0644.
a_eq 644 "$(stat -c '%a' "$DD/$name")" "published archive mode"
# The published bytes must be a REAL gzip stream, not just size-plausible.
gzip -t "$DD/$name" || a_fail "published archive is not a valid gzip stream"
# Summary line shape: db, file, size (varies with the urandom payload --
# asserted numerically, never exactly), retained count.
grep -Eq '^Backup OK: db=LibreChat file=.+ size=[0-9]+B retained=1$' "$LOG" \
    || a_fail "summary line does not match 'db=... file=... size=NB retained=1'"
end_case

# --- Case 14: retention keeps exactly MAX_BACKUPS --------------------------------

begin_case "retention: 20 seeded archives + MAX_BACKUPS=14 keeps exactly 14, newest kept"
reset_cfg
fresh_dir "c14"
seed_archives 20
rc=0; invoke "$LOG" || rc=$?
a_rc 0 "$rc" "retention run"
a_eq 14 "$(count_dumps)" "retained archive count"
a_grep "retained=14" "$LOG" "summary retained count"
# The prune cuts the OLDEST lexical stamps: 20250100..20250106 go (21
# files, keep 14), 20250107.. stay, tonight's archive stays.
[ ! -e "$DD/$CFG_DB-20250100-000000.archive.gz" ] || a_fail "oldest seeded archive survived the prune"
[ ! -e "$DD/$CFG_DB-20250106-000000.archive.gz" ] || a_fail "7th-oldest seeded archive survived the prune"
[ -e "$DD/$CFG_DB-20250107-000000.archive.gz" ] || a_fail "8th-oldest seeded archive was wrongly pruned"
[ -e "$DD/$CFG_DB-20250119-000000.archive.gz" ] || a_fail "newest seeded archive was wrongly pruned"
today=$(TZ=UTC date +%Y%m%d)
newest=$(ls -1 "$DD" | grep '\.archive\.gz$' | sort | tail -n 1)
case "$newest" in
    # Quoting only the variable part: inside double quotes a `?` is a
    # literal question mark, not a glob, so the seconds field must stay
    # outside the quotes to match.
    "$CFG_DB-$today-"??????.archive.gz) ;;
    *) a_fail "tonight's archive missing or misnamed; newest is: $newest" ;;
esac
end_case

# --- Case 15: prune delete failure keeps everything, fails the job ---------------

begin_case "prune delete failure exits 1 but keeps tonight's dump and the whole backlog"
reset_cfg
fresh_dir "c15"
seed_archives 20
STUBPATH="$STUBBIN:$STUBRM"
rc=0; invoke "$LOG" || rc=$?
STUBPATH="$STUBBIN"
a_rc 1 "$rc" "prune failure surfaces"
a_eq 21 "$(count_dumps)" "tonight's dump + all 20 seeded archives still present"
a_eq 0 "$(count_tmp)" "hidden temp count"
a_grep "retention prune failed" "$LOG" "prune-failure message"
a_grep "KEPT" "$LOG" "kept-dump notice"
today=$(TZ=UTC date +%Y%m%d)
newest=$(ls -1 "$DD" | grep '\.archive\.gz$' | sort | tail -n 1)
case "$newest" in
    "$CFG_DB-$today-"??????.archive.gz) ;;
    *) a_fail "tonight's archive missing or misnamed; newest is: $newest" ;;
esac
end_case

# --- Case 16: prune listing failure keeps tonight's dump, fails the job ----------

begin_case "prune listing failure exits 1 and keeps tonight's published archive"
reset_cfg
fresh_dir "c16"
STUBPATH="$STUBBIN:$STUBLB"
rc=0; invoke "$LOG" || rc=$?
STUBPATH="$STUBBIN"
# The historical masking bug: a swallowed ls failure left the pipeline
# empty, xargs -r exited 0, and the job printed "Backup OK" with retention
# never having run. The listing must now fail the job loudly, and the
# already published archive must survive it.
a_rc 1 "$rc" "listing failure surfaces"
a_grep "cannot list" "$LOG" "listing-failure message"
a_grep "KEPT" "$LOG" "kept-dump notice"
a_eq 1 "$(count_dumps)" "tonight's published archive still present"
a_eq 0 "$(count_tmp)" "no stranded temp (publish happened, trap no-ops)"
# The fail-all ls stub also failed the sweep's listing first -- the WARN
# proves that call site fail-safes instead of blocking the backup.
a_grep "orphan sweep skipped" "$LOG" "sweep listing failure warn"
end_case

# --- Case 17: the grace gate culls an old orphan, backup still publishes ---------

begin_case "orphan temp aged past grace is culled and the backup still publishes"
reset_cfg
fresh_dir "c17"
# Stranded-orphan fixture: a hidden temp in this DB's namespace with a
# fixed 2020 mtime -- years past the 7200s grace, so the grace gate fires
# deterministically regardless of the host clock.
ORPH="$DD/.$CFG_DB.deadtemp01"
: > "$ORPH"
touch -t 202001010000 "$ORPH"
rc=0; invoke "$LOG" || rc=$?
a_rc 0 "$rc" "run with stranded old temp"
a_eq 1 "$(count_dumps)" "archive published despite sweep"
[ ! -e "$ORPH" ] || a_fail "old orphan temp was NOT culled"
a_eq 0 "$(count_tmp)" "no temps remain"
a_eq 1 "$(count_all_files)" "only tonight's archive on the share"
a_grep "culled stranded temp" "$LOG" "grace-gate cull message"
a_grep "culled=1" "$LOG" "sweep summary culled count"
a_grep "kept=0" "$LOG" "sweep summary kept count"
end_case

# --- Case 18: fresh and sub-grace temps are kept, never culled early -------------

begin_case "fresh and sub-grace temps are both kept and the backup still publishes"
reset_cfg
fresh_dir "c18"
# Fresh fixture: mtime = now. Sub-grace fixture: mtime 30 minutes back --
# past any short write-activity threshold an early-cull scheme might use,
# but well short of the 7200s grace. Culling must be gated ONLY on the
# full grace period, exactly like the PG harness's regression pin.
ORPH_FRESH="$DD/.$CFG_DB.freshtemp01"
: > "$ORPH_FRESH"
ORPH_SUB="$DD/.$CFG_DB.subgracetemp01"
: > "$ORPH_SUB"
touch -d '30 minutes ago' "$ORPH_SUB"
rc=0; invoke "$LOG" || rc=$?
a_rc 0 "$rc" "run with sub-grace temps"
a_eq 1 "$(count_dumps)" "archive published"
[ -e "$ORPH_FRESH" ] || a_fail "fresh temp was culled -- nothing at age ~0 may be removed"
[ -e "$ORPH_SUB" ] || a_fail "sub-grace temp was culled -- nothing under grace may be removed"
a_eq 2 "$(count_tmp)" "both seeded temps are the only temps left (own temp published)"
a_grep "kept=2" "$LOG" "sweep summary kept count"
a_grep "culled=0" "$LOG" "sweep summary culled count"
end_case

# --- Case 19: another database's temp is never touched ---------------------------

begin_case "other database's old temp is left untouched by this DB's sweep"
reset_cfg
fresh_dir "c19"
# Cross-DB fixture: an old orphan in ANOTHER database's namespace. The name
# gate (.otherdb.* vs .LibreChat.*) must keep this run's sweep away from it
# -- each sweep owns only its own DB's temps, even inside the same folder.
OTHER="$DD/.otherdb.deadtemp01"
: > "$OTHER"
touch -t 202001010000 "$OTHER"
rc=0; invoke "$LOG" || rc=$?
a_rc 0 "$rc" "run beside another DB's orphan"
a_eq 1 "$(count_dumps)" "archive published"
[ -e "$OTHER" ] || a_fail "other DB's temp was culled -- sweep leaked its scope"
a_grep "culled=0" "$LOG" "sweep summary culled count"
a_grep "kept=0" "$LOG" "sweep summary kept count"
end_case

# --- Case 20: sweep listing failure skips the sweep, backup still publishes ------
# (Addition beyond the plan's U4 scenario list -- flagged in the header and
# the report: it is the PG harness's case-14 analog and the script's
# documented "housekeeping must never block a backup" fail-safe.)

begin_case "sweep listing failure skips the sweep and the backup still publishes"
reset_cfg
fresh_dir "c20"
# Seeded old orphan (well past grace): if the sweep RAN, it would be
# culled. The stubbed ls fails only the sweep's `ls -1a`, so the only
# green outcome that also keeps this temp is the skip path.
ORPH="$DD/.$CFG_DB.deadtemp02"
: > "$ORPH"
touch -t 202001010000 "$ORPH"
STUBPATH="$STUBBIN:$STUBLS"
rc=0; invoke "$LOG" || rc=$?
STUBPATH="$STUBBIN"
a_rc 0 "$rc" "backup succeeds despite sweep listing failure"
a_eq 1 "$(count_dumps)" "archive published past the skipped sweep"
[ -e "$ORPH" ] || a_fail "orphan was culled even though the sweep listing failed"
a_grep "orphan sweep skipped" "$LOG" "skip warning"
end_case

# --- Case 21: grace guard fires BEFORE the sweep ----------------------------------

begin_case "non-numeric ORPHAN_GRACE_SECONDS is rejected before the sweep runs"
reset_cfg
fresh_dir "c21"
CFG_GRACE=abc
rc=0; invoke "$LOG" || rc=$?
a_rc 1 "$rc" "grace guard"
a_grep "ORPHAN_GRACE_SECONDS must be a positive integer" "$LOG" "grace guard message"
# The sweep must never have run: no summary line anywhere in the log, and
# mongodump was never invoked.
a_no_grep "Orphan sweep" "$LOG" "sweep ran despite the grace guard"
[ ! -e "$CAPTURE" ] || a_fail "mongodump was invoked despite the grace guard"
end_case

# --- Case 22: temp uniqueness under PID-1 (dump temp + /tmp capture) --------------

begin_case "both mktemp derivations are unique in one process and the capture stays under /tmp"
reset_cfg
fresh_dir "c22"
# Runs the tmpcollide helper: evaluates the script's DUMP_TMP assignment
# twice -- and the ERR_CAP assignment twice -- in ONE shell, replicating
# the production collision condition (sh is PID 1 in the pod, so every run
# shares one $$). A $$-based name yields the SAME path twice; mktemp must
# differ. Two sequential FULL runs cannot prove this: outside a PID-1
# container two child processes get different $$ values, and two runs in
# the same wall-clock second can legitimately share a published stamp.
"$WORK/tmpcollide.sh" "$CFG_DB" "$BDIR" "$EXTRACTED" > "$WORK/collide.out"
t1=$(sed -n '1p' "$WORK/collide.out")
t2=$(sed -n '2p' "$WORK/collide.out")
cap1=$(sed -n '3p' "$WORK/collide.out")
cap2=$(sed -n '4p' "$WORK/collide.out")
[ -n "$t1" ] && [ -n "$t2" ] || a_fail "dump-temp probe produced empty paths"
[ -n "$cap1" ] && [ -n "$cap2" ] || a_fail "capture-temp probe produced empty paths"
if [ "$t1" = "$t2" ]; then
    a_fail "two in-process runs produced the SAME dump temp path: $t1"
fi
for t in "$t1" "$t2"; do
    case "$t" in
        "$DD"/."$CFG_DB".*) ;;
        *) a_fail "dump temp not a hidden $CFG_DB-prefixed path in $DD: $t" ;;
    esac
done
if [ "$cap1" = "$cap2" ]; then
    a_fail "two in-process runs produced the SAME stderr-capture path: $cap1"
fi
for c in "$cap1" "$cap2"; do
    # U1.D3, structurally: the capture temp's own mktemp pattern must live
    # under /tmp -- never under $BACKUP_DIR.
    case "$c" in
        /tmp/mongodb-backup-stderr.*) ;;
        *) a_fail "stderr capture temp not pinned to /tmp: $c" ;;
    esac
done
end_case

# --- Case 23: numeric length cap on MIN/GRACE (PR 100 finding 1) ----------------
# (Remediation cases 23-25: the 9-digit cap and the stage-checked prune.)

begin_case "numeric cap rejects 10-digit and 19-digit MIN_DUMP_BYTES / ORPHAN_GRACE_SECONDS before any dump work"
# The cap pattern (`??????????*`) rejects anything 10+ digits long.
# 1000000000 pins the exact reject boundary; the 19-digit value is the
# shape reported for the overflow class -- dash silently wraps it in $(( ))
# arithmetic (9999999999999999999 + 1 -> -9223372036854775808) and a
# `[ -ge ]` comparison aborts with "Illegal number" inside a condition,
# silently skipping the check. MAX_BACKUPS has its own dedicated case
# (24) because its overflow is the one that can delete the whole pool.
for badlen in 1000000000 9999999999999999999; do
    reset_cfg
    fresh_dir "c23min"
    CFG_MIN="$badlen"
    rc=0; invoke "$LOG" || rc=$?
    a_rc 1 "$rc" "MIN_DUMP_BYTES=$badlen"
    a_grep "MIN_DUMP_BYTES must be a positive integer" "$LOG" "MIN_DUMP_BYTES=$badlen"
    a_grep "9 digits" "$LOG" "MIN_DUMP_BYTES=$badlen names the cap"
    a_no_grep "Orphan sweep" "$LOG" "MIN_DUMP_BYTES=$badlen fires before the sweep"
    [ ! -e "$CAPTURE" ] || a_fail "MIN_DUMP_BYTES=$badlen: mongodump was invoked despite the guard"

    reset_cfg
    fresh_dir "c23grace"
    CFG_GRACE="$badlen"
    rc=0; invoke "$LOG" || rc=$?
    a_rc 1 "$rc" "ORPHAN_GRACE_SECONDS=$badlen"
    a_grep "ORPHAN_GRACE_SECONDS must be a positive integer" "$LOG" "ORPHAN_GRACE_SECONDS=$badlen"
    a_grep "9 digits" "$LOG" "ORPHAN_GRACE_SECONDS=$badlen names the cap"
    a_no_grep "Orphan sweep" "$LOG" "ORPHAN_GRACE_SECONDS=$badlen fires before the sweep"
    [ ! -e "$CAPTURE" ] || a_fail "ORPHAN_GRACE_SECONDS=$badlen: mongodump was invoked despite the guard"
done
end_case

# --- Case 24: MAX_BACKUPS overflow + 9-digit boundary ----------------------------

begin_case "19-digit MAX_BACKUPS is guard-rejected deleting nothing; 9-digit boundary is accepted"
reset_cfg
fresh_dir "c24a"
# Seeded backlog proves the guard fires before ANY deletion: the wrapped
# arithmetic this guard exists to prevent would hand the prune a tail N
# that selects the ENTIRE pool -- here nothing may disappear.
seed_archives 3
CFG_MAX=9999999999999999999
rc=0; invoke "$LOG" || rc=$?
a_rc 1 "$rc" "MAX_BACKUPS 19-digit rejected"
a_grep "MAX_BACKUPS must be a positive integer" "$LOG" "19-digit guard message"
a_grep "9 digits" "$LOG" "19-digit message names the cap"
a_eq 3 "$(count_dumps)" "no archive deleted by the guard rejection"
a_no_grep "Orphan sweep" "$LOG" "19-digit guard fires before the sweep"
[ ! -e "$CAPTURE" ] || a_fail "mongodump was invoked despite the MAX_BACKUPS guard"
# Boundary accept: 9 digits is the widest accepted value. Driving the
# guard branch AND the prune arithmetic ($((999999999 + 1)) = 1000000000
# into tail -n +N, on a pool well under the limit) in one full green run.
reset_cfg
fresh_dir "c24b"
CFG_MAX=999999999
rc=0; invoke "$LOG" || rc=$?
a_rc 0 "$rc" "MAX_BACKUPS=999999999 boundary accepted"
a_no_grep "must be a positive integer" "$LOG" "9-digit boundary rejected wrongly"
a_grep "Backup OK:" "$LOG" "9-digit boundary run completed"
end_case

# --- Case 25: prune mid-stage (sort) failure surfaces and deletes nothing --------

begin_case "prune sort-stage failure exits 1 and keeps tonight's dump and the whole backlog"
reset_cfg
fresh_dir "c25"
# Same fixture shape as case 15 (20 seeded + tonight's = 21). The stubbed
# sort fails the prune's FIRST checked stage; before the stage-check this
# failure was invisible (a bare pipeline reports only xargs's status) and
# the job printed "Backup OK" with an unpruned pool.
seed_archives 20
STUBPATH="$STUBBIN:$STUBSF"
rc=0; invoke "$LOG" || rc=$?
STUBPATH="$STUBBIN"
a_rc 1 "$rc" "sort-stage failure surfaces"
a_grep "retention prune failed (sort stage)" "$LOG" "sort-stage prune-failure message"
a_grep "KEPT" "$LOG" "kept-dump notice"
a_no_grep "Backup OK" "$LOG" "unpruned pool must not report success"
a_eq 21 "$(count_dumps)" "tonight's dump + all 20 seeded archives still present"
a_eq 0 "$(count_tmp)" "hidden temp count"
today=$(TZ=UTC date +%Y%m%d)
newest=$(ls -1 "$DD" | grep '\.archive\.gz$' | sort | tail -n 1)
case "$newest" in
    "$CFG_DB-$today-"??????.archive.gz) ;;
    *) a_fail "tonight's archive missing or misnamed; newest is: $newest" ;;
esac
end_case

# --- Case 26: prune tr-stage failure surfaces and deletes nothing --------------

begin_case "prune tr-stage failure exits 1 and keeps tonight's dump and the whole backlog"
reset_cfg
fresh_dir "c26"
# Same fixture shape as case 25 (20 seeded + tonight's = 21). The stubbed
# tr fails the prune's LAST stage before xargs: before the file-capture
# stage check, a failing tr fed xargs empty input, `xargs -r` exited 0,
# and the job printed "Backup OK" with an unpruned pool -- the exact
# masking the sort/tail file captures above already close off for their
# stages.
seed_archives 20
# The script's mktemp template is literal /tmp/prune.XXXXXXXXXX (no TMPDIR
# redirect), so capture-file stranding is observable in the real /tmp. Diff
# the before/after sets rather than asserting emptiness -- unrelated runs
# (or a previously interrupted case) may have left legitimate files.
c26_prune_before=$(ls -1 /tmp/prune.* 2>/dev/null | sort)
STUBPATH="$STUBBIN:$STUBTF"
rc=0; invoke "$LOG" || rc=$?
STUBPATH="$STUBBIN"
a_rc 1 "$rc" "tr-stage failure surfaces"
a_grep "retention prune failed (tr stage)" "$LOG" "tr-stage prune-failure message"
a_grep "KEPT" "$LOG" "kept-dump notice"
a_no_grep "Backup OK" "$LOG" "unpruned pool must not report success"
a_eq 21 "$(count_dumps)" "tonight's dump + all 20 seeded archives still present"
a_eq 0 "$(count_tmp)" "hidden temp count"
a_eq "$c26_prune_before" "$(ls -1 /tmp/prune.* 2>/dev/null | sort)" "no /tmp/prune.* capture file stranded by the tr-failure exit"
today=$(TZ=UTC date +%Y%m%d)
newest=$(ls -1 "$DD" | grep '\.archive\.gz$' | sort | tail -n 1)
case "$newest" in
    "$CFG_DB-$today-"??????.archive.gz) ;;
    *) a_fail "tonight's archive missing or misnamed; newest is: $newest" ;;
esac
end_case

# --- Summary ------------------------------------------------------------------

echo ""
if [ "$FAIL" -eq 0 ]; then
    echo "=== PASS: all $PASS cases passed ==="
    exit 0
fi
echo "=== FAIL: $FAIL of $((PASS + FAIL)) cases failed ==="
exit 1
