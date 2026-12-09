#!/bin/sh
# tests/test-mariadb-backup-verify.sh -- behavior tests for the shared
# MariaDB backup verify script
# (apps/mariadb/configmap-mariadb-backup-verify-script.yaml).
#
# WHY THIS EXISTS: the verify script is the dead-man's-switch layer for the
# MariaDB backup fleet (plan 2026-12-07-001, U2 / KTD4) -- a green verify
# job must always mean "a fresh, structurally valid dump exists on the
# share". Its guarantees -- numeric guard matrix (leading-zero/octal class
# rejection with the bare-0 floor-disabled carve-out), mtime-based
# newest-file selection, gzip integrity, opt-in size floor, freshness
# window, and an absolute read-only posture -- previously had no
# re-runnable proof. This harness is that proof. It is wired into
# .githooks/pre-commit by U4 and runs whenever the ConfigMap or this file
# is staged.
#
# DESIGN (mirrors tests/test-db-backup.sh):
#   - Self-contained POSIX sh (runs under dash and bash): no cluster, no
#     database, no docker. Harness conventions: die() aborts on setup
#     errors, begin_case/end_case bracket each case, assertion helpers
#     record failures and print detail only when they fail, mktemp -d
#     working dir with a cleanup trap, one result line per case, final
#     PASS/FAIL summary, non-zero exit on any failure.
#   - The script under test is EXTRACTED from the ConfigMap YAML block
#     scalar at run time -- never a copy-pasted duplicate, which could
#     drift from what the cluster actually runs. Extraction strips the
#     4-space indent with awk; a sanity check dies loudly if extraction
#     ever breaks.
#   - NO PATH STUBS, unlike the pg_dump harness: every scenario here is
#     reachable by manipulating real file state (byte-truncate a real
#     gzip, touch an old mtime, chmod 555 a directory), so the real
#     ls/gzip/stat/wc/date run in every case. Stubbing them would only
#     re-test the stubs, and real-file fixtures keep the gzip -t cases
#     honest -- a genuinely truncated stream fails a genuinely real
#     integrity check. The stale fixture uses a 30h-old mtime against the
#     25h default window: the harness-to-script delay can only ADD to the
#     age, and 30h + seconds is far inside the 30h->31h hour boundary, so
#     the asserted "age 30h" is deterministic.
#   - Every case runs the extracted script via `sh`, mirroring production
#     (`sh /scripts/mariadb-backup-verify.sh` -- ConfigMap volumes mount
#     files 0644, non-executable).
#   - TZ=America/New_York on every invocation mirrors the CronJob env; age
#     math is epoch-based and TZ-independent, so no case depends on the
#     host timezone or the wall clock.
#
# Usage: ./tests/test-mariadb-backup-verify.sh   (the pre-commit hook
#        invokes it as `bash tests/test-mariadb-backup-verify.sh`; the
#        script is POSIX and runs the same under both)
# Case total: 10 (one begin_case per PASS line -- keep this in step when
# adding or removing cases).
# Runtime budget: well under 10 seconds on one core.

set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC="$REPO_ROOT/apps/mariadb/configmap-mariadb-backup-verify-script.yaml"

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

# Inverse needle: the message must NOT say this (e.g. a guard rejection
# must never be accompanied by a later-stage message).
a_no_grep() {
    if grep -qF -- "$1" "$2"; then
        a_fail "$3: output unexpectedly contains '$1'"
    fi
}

# Full folder state: path, size, mtime of every entry, plus content hashes.
# Used by the read-only case: any creation, deletion, truncation, touch, or
# in-place rewrite shows up as a diff. GNU find/md5sum, like the repo's
# other GNU-tool harness helpers (stat -c).
snapshot() {
    find "$BDIR" -mindepth 1 -printf '%p|%s|%T@\n' 2>/dev/null | sort
    find "$BDIR" -mindepth 1 -type f -print0 2>/dev/null | sort -z | xargs -0 -r md5sum
}

# --- Setup: working dir, extraction -------------------------------------------

[ -f "$SRC" ] || die "source ConfigMap not found: $SRC"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/mariadb-verify-test.XXXXXX")
# Case 9's fixtures are chmod 555 (the read-only posture under test); a 555
# directory forbids unlinking its entries, so the plain `rm -rf` cleanup
# would leak them and print a spurious "Permission denied" after the PASS
# summary. Restore write permission harness-wide before removing -- safe:
# everything under $WORK is harness-created temp.
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
# chmod 0644 on the extracted copy mirrors the production mount mode; it is
# invoked via `sh` for the same reason the CronJobs invoke the mounted copy.
EXTRACTED="$WORK/mariadb-backup-verify.sh"

# Extract from the STAGED (index) copy when one exists, matching the
# suite's staged-content discipline (the hook's check scripts read
# `git show :path`): under partial staging (git add -p) the index can
# differ from the working tree, and the harness must test exactly what is
# being committed. Untracked-fresh-clone fallback: the working-tree file.
SRC_FILE="$SRC"
if git -C "$REPO_ROOT" show ":apps/mariadb/configmap-mariadb-backup-verify-script.yaml" > "$WORK/configmap-index.yaml" 2>/dev/null && [ -s "$WORK/configmap-index.yaml" ]; then
    SRC_FILE="$WORK/configmap-index.yaml"
fi

awk '
    inblock && $0 == "" { print ""; next }
    inblock && $0 !~ /^    / { exit }
    inblock { print substr($0, 5); next }
    /^  mariadb-backup-verify\.sh: \|/ { inblock = 1 }
' "$SRC_FILE" > "$EXTRACTED"

# Extraction sanity: an empty or truncated extraction would otherwise test
# nothing and report green. Die instead.
[ -s "$EXTRACTED" ] || die "extraction from $SRC produced no script"
grep -q '^#!/bin/sh' "$EXTRACTED" || die "extracted script lost its shebang"
grep -q 'gzip -t' "$EXTRACTED" || die "extracted script lost its gzip -t integrity check"
grep -q 'Verify OK' "$EXTRACTED" || die "extracted script lost its Verify OK summary line"

# Per-invocation configuration, defaulted for the common (floor-disabled)
# case -- the KTD4.D3 production default; each case overrides only what it
# tests. No PATH stubs (see header).
CFG_MIN=0
CFG_MAXAGE=25
LOG="$WORK/out.log"

# Runs the extracted script exactly the way production does -- `sh`, config
# via environment only. Leaves the exit code as the function's return so the
# caller can assert it: rc=0; invoke || rc=$?
invoke() {
    BACKUP_DIR="$BDIR" \
    TZ=America/New_York \
    MIN_DUMP_BYTES="$CFG_MIN" \
    MAX_DUMP_AGE_HOURS="$CFG_MAXAGE" \
    sh "$EXTRACTED" >"$LOG" 2>&1
}

# make_dump PATH: writes a VALID gzip stream at PATH -- 4KiB of urandom
# (incompressible) plus gzip framing, so the file lands just over 4KiB.
# Every floor fixture uses 1024/2048/999999 -- orders of magnitude away
# from any boundary -- so the exact size never matters.
make_dump() {
    head -c 4096 /dev/urandom | gzip > "$1"
}

echo "=== mariadb-backup-verify script behavior tests ==="
echo ""

# --- Case 1: happy path ---------------------------------------------------------

begin_case "happy path: fresh valid dump above floor exits 0 with Verify OK"
BDIR="$WORK/c1"; mkdir -p "$BDIR"
make_dump "$BDIR/backup.2026-12-08T01:05:00Z.sql.gz"
CFG_MIN=1024 CFG_MAXAGE=25
rc=0; invoke || rc=$?
a_rc 0 "$rc" "happy path"
a_grep "Verify OK:" "$LOG" "success summary"
a_grep "backup.2026-12-08T01:05:00Z.sql.gz" "$LOG" "summary names the dump"
a_grep "age=0h" "$LOG" "summary age (file created moments ago)"
end_case

# --- Case 2: empty folder ---------------------------------------------------------

begin_case "empty folder fails non-zero naming the folder"
BDIR="$WORK/c2"; mkdir -p "$BDIR"
# The operator persists a 0-backup-target.txt bookkeeping file in every
# destination folder (KTD8); it must NOT satisfy the backup.*.sql.gz glob.
: > "$BDIR/0-backup-target.txt"
CFG_MIN=0 CFG_MAXAGE=25
rc=0; invoke || rc=$?
a_rc 1 "$rc" "empty folder"
a_grep "no backup" "$LOG" "no-dump message"
a_grep "$BDIR" "$LOG" "message names the folder"
end_case

# --- Case 3: truncated gzip --------------------------------------------------------

begin_case "truncated gzip still above floor fails gzip integrity"
BDIR="$WORK/c3"; mkdir -p "$BDIR"
# Byte-truncate a real gzip to 2048 (removes the stream trailer) while
# staying above the 1024 floor, so the failure is integrity, not size --
# the "dump killed mid-write" shape (KTD8.D1: the operator's init
# container writes straight into the final .sql.gz name).
make_dump "$WORK/full3.gz"
head -c 2048 "$WORK/full3.gz" > "$BDIR/backup.2026-12-08T01:20:00Z.sql.gz"
CFG_MIN=1024 CFG_MAXAGE=25
rc=0; invoke || rc=$?
a_rc 1 "$rc" "truncated newest dump"
a_grep "fails gzip integrity" "$LOG" "integrity message"
a_grep "backup.2026-12-08T01:20:00Z.sql.gz" "$LOG" "message names the corrupt file"
end_case

# --- Case 4: undersized dump --------------------------------------------------------

begin_case "undersized dump fails naming both the floor and the actual size"
BDIR="$WORK/c4"; mkdir -p "$BDIR"
printf 'CREATE TABLE t (id INT);\n' | gzip > "$BDIR/backup.2026-12-08T01:35:00Z.sql.gz"
SIZE=$(wc -c < "$BDIR/backup.2026-12-08T01:35:00Z.sql.gz")
CFG_MIN=1024 CFG_MAXAGE=25
rc=0; invoke || rc=$?
a_rc 1 "$rc" "undersized dump"
a_grep "below the MIN_DUMP_BYTES floor" "$LOG" "floor message"
a_grep "1024" "$LOG" "message names the floor"
a_grep "${SIZE} bytes" "$LOG" "message names the actual size"
end_case

# --- Case 5: floor disabled (KTD4.D3 default posture) --------------------------------

begin_case "floor disabled (MIN_DUMP_BYTES=0) keeps a tiny valid dump green"
BDIR="$WORK/c5"; mkdir -p "$BDIR"
printf 'schema only\n' | gzip > "$BDIR/backup.2026-12-08T01:05:00Z.sql.gz"
CFG_MIN=0 CFG_MAXAGE=25
rc=0; invoke || rc=$?
a_rc 0 "$rc" "floor-disabled run"
a_grep "Verify OK:" "$LOG" "success summary"
a_no_grep "below the MIN_DUMP_BYTES floor" "$LOG" "floor check skipped entirely"
end_case

# --- Case 6: stale dump ----------------------------------------------------------------

begin_case "stale dump (30h old mtime vs 25h window) fails naming the age in TZ"
BDIR="$WORK/c6"; mkdir -p "$BDIR"
# The filename reads like a fresh dump ON PURPOSE: selection and staleness
# must key on mtime, never on the operator's UTC filename.
make_dump "$BDIR/backup.2026-12-08T01:05:00Z.sql.gz"
touch -d '30 hours ago' "$BDIR/backup.2026-12-08T01:05:00Z.sql.gz"
CFG_MIN=0 CFG_MAXAGE=25
rc=0; invoke || rc=$?
a_rc 1 "$rc" "stale dump"
a_grep "is stale" "$LOG" "stale message"
a_grep "age 30h" "$LOG" "message names the age"
# The message must render the mtime in the job's timezone, not raw epoch.
MT=$(stat -c '%Y' "$BDIR/backup.2026-12-08T01:05:00Z.sql.gz")
EXPECT_MT=$(TZ=America/New_York date -d "@$MT" '+%Y-%m-%d %H:%M:%S %Z')
a_grep "$EXPECT_MT" "$LOG" "message renders mtime in America/New_York"
end_case

# --- Case 6b: future mtime (clock-skew guard, PR 95 finding 3) ---------------------------

# A far-future mtime used to be dismissed as "the safe side" (a negative age
# never exceeds the window), but it is the opposite: AGE_S stays negative
# FOREVER, so every later night's freshness test passes without a new dump
# ever being written -- missed nights stay green indefinitely, the exact
# silent-green failure class this dead-man's-switch exists to catch (KTD4).
# Beyond the 1h NTP-skew allowance the script must fail naming the file, the
# mtime, and the skew; within the allowance it must stay green.
begin_case "future mtime: 2h ahead fails naming the skew; 30min ahead stays green"
# Far side: a valid gzip whose mtime is 2h in the future -- past the 1h
# allowance, so freshness-skew failure, not integrity or staleness.
BDIR="$WORK/c6b-far"; mkdir -p "$BDIR"
make_dump "$BDIR/backup.2026-12-08T03:05:00Z.sql.gz"
touch -d '2 hours' "$BDIR/backup.2026-12-08T03:05:00Z.sql.gz"
CFG_MIN=0 CFG_MAXAGE=25
rc=0; invoke || rc=$?
a_rc 1 "$rc" "future mtime 2h ahead"
a_grep "future mtime" "$LOG" "clock-skew message"
a_grep "clock skew" "$LOG" "message names the skew"
a_grep "backup.2026-12-08T03:05:00Z.sql.gz" "$LOG" "message names the file"
a_no_grep "Verify OK" "$LOG" "no green line"
a_no_grep "is stale" "$LOG" "not misreported as stale"
# Near side: mtime 30min in the future -- ordinary NTP-skew territory, which
# must stay green exactly like a just-written dump.
BDIR="$WORK/c6b-near"; mkdir -p "$BDIR"
make_dump "$BDIR/backup.2026-12-08T01:35:00Z.sql.gz"
touch -d '30 minutes' "$BDIR/backup.2026-12-08T01:35:00Z.sql.gz"
CFG_MIN=0 CFG_MAXAGE=25
rc=0; invoke || rc=$?
a_rc 0 "$rc" "future mtime 30min ahead (within the allowance)"
a_grep "Verify OK:" "$LOG" "success summary"
a_no_grep "ERROR" "$LOG" "no error within the allowance"
end_case

# --- Case 7: newest-file selection ------------------------------------------------------

begin_case "newest-file selection: corrupt newest fails, older valid dumps ignored"
BDIR="$WORK/c7"; mkdir -p "$BDIR"
# The corrupt file (12-01) has the NEWEST mtime (written last, moments ago).
# Its name is bracketed on BOTH sides by valid dumps: 11-28 sorts lexically
# BEFORE it, 12-06 AFTER it -- so name-order selection in either direction
# judges a VALID file (ascending picks the 1h-old 11-28 and goes fully
# green; descending picks 12-06), failing this case's rc=1 and needle
# assertions. Only mtime selection (ls -t) judges the corrupt file. The
# 11-28 fixture is the PR 95 finding 11 fix: with valid dumps only on the
# lexical LATER side, an ascending-name verifier (a lost `-t`) still picked
# the corrupt 12-01 file and the regression passed invisibly.
make_dump "$BDIR/backup.2026-11-28T06:05:00Z.sql.gz"
touch -d '1 hour ago' "$BDIR/backup.2026-11-28T06:05:00Z.sql.gz"
make_dump "$BDIR/backup.2026-12-06T01:05:00Z.sql.gz"
touch -d '2 days ago' "$BDIR/backup.2026-12-06T01:05:00Z.sql.gz"
make_dump "$WORK/full7.gz"
head -c 2048 "$WORK/full7.gz" > "$BDIR/backup.2026-12-01T01:05:00Z.sql.gz"
CFG_MIN=1024 CFG_MAXAGE=25
rc=0; invoke || rc=$?
a_rc 1 "$rc" "corrupt newest dump"
a_grep "fails gzip integrity" "$LOG" "integrity message"
a_grep "backup.2026-12-01T01:05:00Z.sql.gz" "$LOG" "message names the corrupt NEWEST file (mtime selection)"
a_no_grep "Verify OK" "$LOG" "no green line"
end_case

# --- Case 8: numeric guard matrix --------------------------------------------------------

begin_case "numeric guards reject bad spellings; bare 0 accepted for MIN only"
# MIN_DUMP_BYTES: non-numeric, negative, and every leading-zero spelling
# rejected. Guards run FIRST, so an empty folder is enough -- the guard
# message must appear and the folder scan must never run.
for bad in abc 00 010 08 -5; do
    BDIR="$WORK/c8min-$bad"; mkdir -p "$BDIR"
    CFG_MIN="$bad" CFG_MAXAGE=25
    rc=0; invoke || rc=$?
    a_rc 1 "$rc" "MIN_DUMP_BYTES=$bad"
    a_grep "MIN_DUMP_BYTES must be" "$LOG" "MIN_DUMP_BYTES=$bad"
    a_no_grep "no backup" "$LOG" "MIN_DUMP_BYTES=$bad rejected before the folder scan"
done
# MAX_DUMP_AGE_HOURS: bare 0 rejected too (a 0h window fails every verify;
# no carve-out on this knob).
for bad in 0 00 010 abc -1; do
    BDIR="$WORK/c8max-$bad"; mkdir -p "$BDIR"
    CFG_MIN=0 CFG_MAXAGE="$bad"
    rc=0; invoke || rc=$?
    a_rc 1 "$rc" "MAX_DUMP_AGE_HOURS=$bad"
    a_grep "MAX_DUMP_AGE_HOURS must be" "$LOG" "MAX_DUMP_AGE_HOURS=$bad"
done
# The carve-out: a bare 0 for MIN_DUMP_BYTES passes the guard (floor
# disabled) -- the run proceeds past the guards to the folder scan and
# fails there with the no-dump message, never the guard message.
BDIR="$WORK/c8zero"; mkdir -p "$BDIR"
CFG_MIN=0 CFG_MAXAGE=25
rc=0; invoke || rc=$?
a_rc 1 "$rc" "MIN_DUMP_BYTES=0 passes the guard (empty folder)"
a_grep "no backup" "$LOG" "bare-0 MIN reached the folder scan"
a_no_grep "MIN_DUMP_BYTES must be" "$LOG" "bare-0 MIN not rejected by the guard"
CFG_MIN=0 CFG_MAXAGE=25
end_case

# --- Case 9: read-only posture -------------------------------------------------------------

begin_case "read-only posture: no file created, modified, or deleted in any scenario"
BDIR="$WORK/c9"; mkdir -p "$BDIR"
make_dump "$BDIR/backup.2026-12-08T01:05:00Z.sql.gz"
# chmod 555 mirrors the production readOnly PVC mount (the structural
# backstop). If the harness ever runs as root the chmod is toothless, but
# the assertions below still hold -- the script must never even ATTEMPT a
# write, and any attempt that succeeded would show in the snapshot diff.
chmod 555 "$BDIR"
BEFORE=$(snapshot)

# Scenario A: the green path.
CFG_MIN=1024 CFG_MAXAGE=25
rc=0; invoke || rc=$?
a_rc 0 "$rc" "read-only happy path"
AFTER=$(snapshot)
a_eq "$BEFORE" "$AFTER" "green run changed nothing in the read-only folder"

# Scenario B: a failing path -- floor far above the dump size. The pg_dump
# script DELETES an undersized dump; this script must only REPORT it.
CFG_MIN=999999
rc=0; invoke || rc=$?
a_rc 1 "$rc" "read-only floor failure"
a_grep "below the MIN_DUMP_BYTES floor" "$LOG" "floor reported"
AFTER=$(snapshot)
a_eq "$BEFORE" "$AFTER" "failing run also changed nothing (undersized dump KEPT)"

# Scenario C: an empty folder that was read-only before the script ever
# saw it -- the no-dump failure must not create anything either.
BDIR="$WORK/c9empty"; mkdir -p "$BDIR"
chmod 555 "$BDIR"
BEFORE=$(snapshot)
CFG_MIN=0
rc=0; invoke || rc=$?
a_rc 1 "$rc" "read-only empty folder"
AFTER=$(snapshot)
a_eq "$BEFORE" "$AFTER" "empty-folder failure created nothing"
CFG_MIN=0 CFG_MAXAGE=25
end_case

# --- Summary ------------------------------------------------------------------

echo ""
if [ "$FAIL" -eq 0 ]; then
    echo "=== PASS: all $PASS cases passed ==="
    exit 0
fi
echo "=== FAIL: $FAIL of $((PASS + FAIL)) cases failed ==="
exit 1
