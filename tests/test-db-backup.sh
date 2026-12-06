#!/bin/sh
# tests/test-db-backup.sh -- behavior tests for the shared nightly pg_dump
# backup script (apps/postgres/configmap-db-backup-script.yaml).
#
# WHY THIS EXISTS (PR 92 review findings T10/T14/TG1/3/5/6): the backup
# script's guarantees -- config guards, atomic publish, size floor,
# prune-failure-keeps-dump, SIGKILL stranding only the temp, in-flight temp
# uniqueness under overlapping runs, prune-listing-failure surfacing --
# previously had no re-runnable proof. This harness is that proof. It is
# wired into .githooks/pre-commit as item 15 and runs whenever the ConfigMap
# or this file is staged.
#
# DESIGN:
#   - Self-contained POSIX sh (runs under dash and bash): no cluster, no
#     database, no python. Harness conventions: die() aborts on setup
#     errors, begin_case/end_case bracket each case, assertion helpers
#     record failures and print detail only when they fail, mktemp -d
#     working dir with a cleanup trap, one result line per case, final
#     PASS/FAIL summary, non-zero exit on any failure.
#   - The script under test is EXTRACTED from the ConfigMap YAML block
#     scalar at run time -- never a copy-pasted duplicate, which could drift
#     from what the cluster actually runs. Extraction strips the 4-space
#     indent with awk; a sanity check dies loudly if extraction ever breaks.
#   - pg_dump is stubbed via PATH: bytes written, exit code, and a post-write
#     sleep are all env-configurable (PGDUMP_BYTES / PGDUMP_RC /
#     PGDUMP_SLEEP). The prune-failure case additionally stubs rm -- from a
#     second PATH dir so only that case sees it -- refusing exactly the
#     seeded old dumps and delegating everything else to /bin/rm. The
#     orphan-sweep cases use two more case-scoped PATH dirs the same way:
#     a sleep stub that records each probe pause (and can re-touch a file
#     to emulate a live writer) and an ls stub that fails only the sweep's
#     `ls -1a` listing while delegating the prune listings to /bin/ls.
#   - Every case runs the extracted script via `sh`, mirroring production
#     (`sh /scripts/db-backup.sh` -- ConfigMap volumes mount files 0644,
#     non-executable).
#   - TZ=UTC on every invocation pins the filename timestamps, and the rm
#     stub keys on the seeded `2025` prefix, so no case depends on the host
#     timezone or the wall clock.
#
# Usage: ./tests/test-db-backup.sh   (the pre-commit hook invokes it as
#        `bash tests/test-db-backup.sh`; the script is POSIX and runs the
#        same under both)
# Runtime budget: well under 10 seconds on one core.

set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC="$REPO_ROOT/apps/postgres/configmap-db-backup-script.yaml"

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

# Exit-code assertion: the historical subshell-counter-loss bug class is
# invisible in stdout, so every case asserts the exit code first.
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

count_dumps() {
    # ls -1 does not list dotfiles, so the in-flight temp can never inflate
    # this count even before its name is considered.
    ls -1 "$BDIR" 2>/dev/null | grep -c '\.dump$'
}

count_tmp() {
    # The in-flight temp is a hidden mktemp file (.<db>.<random>, no fixed
    # suffix). BDIR holds no other dotfiles, so ANY hidden regular file found
    # here is a stranded temp. -mindepth 1 keeps BDIR itself out of the count.
    find "$BDIR" -mindepth 1 -type f -name '.*' 2>/dev/null | wc -l
}

# --- Setup: working dir, extraction, stubs ----------------------------------

[ -f "$SRC" ] || die "source ConfigMap not found: $SRC"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/db-backup-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
# chmod 0644 on the extracted copy mirrors the production mount mode; it is
# invoked via `sh` for the same reason the CronJobs invoke the mounted copy.
EXTRACTED="$WORK/db-backup.sh"

# Extract from the STAGED (index) copy when one exists, matching the
# suite's staged-content discipline (hook items 12-14 read `git show
# :path`): under partial staging (git add -p) the index can differ from
# the working tree, and the harness must test exactly what is being
# committed. Untracked-fresh-clone fallback: the working-tree file.
SRC_FILE="$SRC"
if git -C "$REPO_ROOT" show ":apps/postgres/configmap-db-backup-script.yaml" > "$WORK/configmap-index.yaml" 2>/dev/null && [ -s "$WORK/configmap-index.yaml" ]; then
    SRC_FILE="$WORK/configmap-index.yaml"
fi

awk '
    inblock && $0 == "" { print ""; next }
    inblock && $0 !~ /^    / { exit }
    inblock { print substr($0, 5); next }
    /^  db-backup\.sh: \|/ { inblock = 1 }
' "$SRC_FILE" > "$EXTRACTED"

# Extraction sanity: an empty or truncated extraction would otherwise test
# nothing and report green. Die instead.
[ -s "$EXTRACTED" ] || die "extraction from $SRC produced no script"
grep -q '^#!/bin/sh' "$EXTRACTED" || die "extracted script lost its shebang"
grep -q 'pg_dump' "$EXTRACTED" || die "extracted script lost its pg_dump call"

# pg_dump stub: behavior set entirely by env (see header).
STUBBIN="$WORK/bin"
mkdir -p "$STUBBIN"
cat > "$STUBBIN/pg_dump" <<'EOF'
#!/bin/sh
# test stub: PGDUMP_BYTES bytes written to the --file= target, then an
# optional PGDUMP_SLEEP-second pause (so the caller can SIGKILL mid-run),
# then exit PGDUMP_RC. A nonzero RC happens AFTER a partial write, which is
# what a real mid-write pg_dump failure looks like.
out=""
for a in "$@"; do
    case "$a" in
        --file=*) out="${a#--file=}" ;;
    esac
done
[ -n "$out" ] || out=/dev/null
head -c "${PGDUMP_BYTES:-65536}" /dev/zero > "$out"
s="${PGDUMP_SLEEP:-0}"
[ "$s" -eq 0 ] 2>/dev/null || sleep "$s"
exit "${PGDUMP_RC:-0}"
EOF
chmod 0755 "$STUBBIN/pg_dump"

# rm stub for the prune-failure case: refuses (no deletion) any seeded old
# dump and exits nonzero; everything else -- including the script's own temp
# cleanup, should the trap ever fire -- is delegated to the real /bin/rm by
# absolute path (a PATH lookup here would recurse into this stub).
STUBRM="$WORK/bin-rmfail"
mkdir -p "$STUBRM"
cat > "$STUBRM/rm" <<'EOF'
#!/bin/sh
for a in "$@"; do
    case "$a" in
        *-2025*-*.dump) exit 1 ;;
    esac
done
exec /bin/rm -f "$@"
EOF
chmod 0755 "$STUBRM/rm"

# ls stub for the prune-listing-failure case: exits 2 without listing,
# simulating an SMB directory-enumeration error. Scoped to that one case via
# PATH, exactly like the rm stub above. No delegation needed: the stub fails
# BOTH of the script's ls call sites -- the orphan sweep's ls -1a first,
# which the sweep fail-safes past with a WARN (housekeeping never blocks a
# backup), and then the prune listing, whose failure is the behavior under
# test: the script exits rc 1 with tonight's dump KEPT.
STUBLB="$WORK/bin-lsfail"
mkdir -p "$STUBLB"
cat > "$STUBLB/ls" <<'EOF'
#!/bin/sh
# test stub: simulate a failed directory enumeration (SMB hiccup) -- the
# exit code a real ls uses for "cannot access".
exit 2
EOF
chmod 0755 "$STUBLB/ls"

# sleep stub for the orphan-sweep probe cases: records one line per
# invocation (the requested seconds) to SLEEP_LOG and returns immediately,
# so a probe costs zero real wall time. SLEEP_TOUCH re-stamps a file's
# mtime and SLEEP_APPEND appends a byte -- either one makes the probe's
# re-stat see a moved indicator, which is how the probe-live case emulates
# a writer without waiting for real time to pass (see case 13). SLEEP_LOG
# is hard-required so a case that forgot it fails loudly instead of
# passing silently with no probe record at all.
STUBSL="$WORK/bin-sweepsleep"
mkdir -p "$STUBSL"
cat > "$STUBSL/sleep" <<'EOF'
#!/bin/sh
[ -n "${SLEEP_LOG:-}" ] || { echo "SLEEP_LOG not set" >&2; exit 9; }
printf '%s\n' "$*" >> "$SLEEP_LOG"
[ -z "${SLEEP_TOUCH:-}" ] || touch "$SLEEP_TOUCH"
[ -z "${SLEEP_APPEND:-}" ] || echo x >> "$SLEEP_APPEND"
exit 0
EOF
chmod 0755 "$STUBSL/sleep"

# ls stub for the sweep-listing-failure case: fails ONLY the orphan sweep's
# listing -- the script's sole `ls -1a` call, whose -a flag no prune listing
# carries -- and delegates every other shape to the real /bin/ls, so the
# sweep is skipped while the backup still runs to publication (exactly the
# production fail-safe under test).
STUBLS="$WORK/bin-lssweepfail"
mkdir -p "$STUBLS"
cat > "$STUBLS/ls" <<'EOF'
#!/bin/sh
for a in "$@"; do
    case "$a" in
        -a|-1a) exit 2 ;;
    esac
done
exec /bin/ls "$@"
EOF
chmod 0755 "$STUBLS/ls"

# Temp-name collision probe for the overlap case: evaluates the extracted
# script's TMP assignment TWICE within one shell process. $$ is constant
# across both evaluations -- exactly the production condition, where `sh`
# is PID 1 in every backup pod and a $$-based temp name would make two
# overlapping runs (manual `kubectl create job` beside the nightly Job)
# target the same in-flight file. Prints the two in-flight paths on
# separate lines and removes the files it created.
cat > "$WORK/tmpcollide.sh" <<'EOF'
DB_NAME="$1"; BACKUP_DIR="$2"; SCRIPT="$3"
eval "$(grep '^TMP=' "$SCRIPT")"; one=$TMP
eval "$(grep '^TMP=' "$SCRIPT")"; two=$TMP
rm -f "$one" "$two"
printf '%s\n%s\n' "$one" "$two"
EOF
chmod 0755 "$WORK/tmpcollide.sh"

# Per-invocation configuration, defaulted for the common (happy) case; each
# case overrides only what it tests. CFG_DB has no dots or dashes per the
# repo placeholder rule.
CFG_DB=testdb
CFG_MAX=14
CFG_MIN=8192
CFG_GRACE=7200
CFG_BYTES=65536
CFG_RC=0
CFG_SLEEP=0
STUBPATH="$STUBBIN"
LOG="$WORK/out.log"

# Runs the extracted script exactly the way production does -- `sh`, config
# via environment only. Leaves the exit code as the function's return so the
# caller can assert it: rc=0; invoke "$LOG" || rc=$?
invoke() {
    PATH="$STUBPATH:$PATH" \
    DB_NAME="$CFG_DB" \
    username=testuser password=testpass \
    BACKUP_DIR="$BDIR" \
    TZ=UTC \
    MAX_BACKUPS="$CFG_MAX" MIN_DUMP_BYTES="$CFG_MIN" ORPHAN_GRACE_SECONDS="$CFG_GRACE" \
    PGDUMP_BYTES="$CFG_BYTES" PGDUMP_RC="$CFG_RC" PGDUMP_SLEEP="$CFG_SLEEP" \
    sh "$EXTRACTED" >"$LOG" 2>&1
}

# Seeds n empty fake dumps with 2025-01 timestamps: fixed-width, always
# lexically older than tonight's real (TZ=UTC) stamp.
seed_dumps() {
    n=0
    while [ "$n" -lt "$1" ]; do
        : > "$BDIR/$CFG_DB-202501$(printf '%02d' "$n")-000000.dump"
        n=$((n + 1))
    done
}

echo "=== db-backup script behavior tests ==="
echo ""

# --- Case 1: MAX_BACKUPS guard matrix ----------------------------------------

begin_case "MAX_BACKUPS guard rejects 0, 00, 010, 09, abc"
for bad in 0 00 010 09 abc; do
    BDIR="$WORK/c1"; mkdir -p "$BDIR"
    CFG_MAX="$bad"
    rc=0; invoke "$LOG" || rc=$?
    a_rc 1 "$rc" "MAX_BACKUPS=$bad"
    a_grep "MAX_BACKUPS must be a positive integer" "$LOG" "MAX_BACKUPS=$bad"
done
end_case

# --- Case 2: MIN_DUMP_BYTES guard matrix --------------------------------------

begin_case "MIN_DUMP_BYTES guard rejects abc, 00, 0"
for bad in abc 00 0; do
    BDIR="$WORK/c2"; mkdir -p "$BDIR"
    # CFG_MAX reset to a valid 14: the MAX_BACKUPS guard runs first in the
    # script, so a leaked bad value from case 1 would fail this case with
    # the wrong message.
    CFG_MAX=14 CFG_MIN="$bad"
    rc=0; invoke "$LOG" || rc=$?
    a_rc 1 "$rc" "MIN_DUMP_BYTES=$bad"
    a_grep "MIN_DUMP_BYTES must be a positive integer" "$LOG" "MIN_DUMP_BYTES=$bad"
done
end_case

# --- Case 3: pg_dump failure removes the partial temp, publishes nothing ------

begin_case "pg_dump failure exits 1 and leaves no *.dump and no hidden temp"
BDIR="$WORK/c3"; mkdir -p "$BDIR"
CFG_MAX=14 CFG_MIN=8192 CFG_BYTES=100 CFG_RC=1 CFG_SLEEP=0
rc=0; invoke "$LOG" || rc=$?
a_rc 1 "$rc" "pg_dump rc=1 propagates"
a_eq 0 "$(count_dumps)" "*.dump count"
a_eq 0 "$(count_tmp)" "hidden temp count"
a_grep "removed partial dump" "$LOG" "EXIT trap cleanup message"
end_case

# --- Case 4: undersized dump is removed, job fails -----------------------------

begin_case "undersized dump (10B vs floor 8192) is removed and the job fails"
BDIR="$WORK/c4"; mkdir -p "$BDIR"
CFG_MAX=14 CFG_MIN=8192 CFG_BYTES=10 CFG_RC=0 CFG_SLEEP=0
rc=0; invoke "$LOG" || rc=$?
a_rc 1 "$rc" "undersized dump"
a_eq 0 "$(count_dumps)" "*.dump count"
a_eq 0 "$(count_tmp)" "hidden temp count"
a_grep "below the MIN_DUMP_BYTES floor" "$LOG" "size-floor message"
end_case

# --- Case 5: happy path ---------------------------------------------------------

begin_case "happy path publishes exactly one seconds-precision dump"
BDIR="$WORK/c5"; mkdir -p "$BDIR"
CFG_MAX=14 CFG_MIN=8192 CFG_BYTES=65536 CFG_RC=0 CFG_SLEEP=0
rc=0; invoke "$LOG" || rc=$?
a_rc 0 "$rc" "happy path"
a_eq 1 "$(count_dumps)" "*.dump count"
a_eq 0 "$(count_tmp)" "hidden temp count"
a_grep "Backup OK:" "$LOG" "success summary"
name=$(ls -1 "$BDIR" | grep '\.dump$')
case "$name" in
    *-20??????-??????.dump) ;;
    *) a_fail "filename lacks seconds-precision stamp: $name" ;;
esac
end_case

# --- Case 5b: retention keeps exactly MAX_BACKUPS -------------------------------

begin_case "retention: 20 seeded dumps + MAX_BACKUPS=14 keeps exactly 14"
BDIR="$WORK/c5b"; mkdir -p "$BDIR"
seed_dumps 20
CFG_MAX=14 CFG_MIN=8192 CFG_BYTES=65536 CFG_RC=0 CFG_SLEEP=0
rc=0; invoke "$LOG" || rc=$?
a_rc 0 "$rc" "retention run"
a_eq 14 "$(count_dumps)" "retained dump count"
a_grep "retained=14" "$LOG" "summary retained count"
end_case

# --- Case 6: prune failure keeps tonight's dump and fails the job ----------------

begin_case "prune failure exits 1 but keeps tonight's published dump"
BDIR="$WORK/c6"; mkdir -p "$BDIR"
seed_dumps 20
CFG_MAX=14 CFG_MIN=8192 CFG_BYTES=65536 CFG_RC=0 CFG_SLEEP=0
STUBPATH="$STUBBIN:$STUBRM"
rc=0; invoke "$LOG" || rc=$?
STUBPATH="$STUBBIN"
a_rc 1 "$rc" "prune failure surfaces"
a_eq 21 "$(count_dumps)" "tonight's dump + all 20 seeded dumps still present"
a_eq 0 "$(count_tmp)" "hidden temp count"
a_grep "retention prune failed" "$LOG" "prune-failure message"
today=$(TZ=UTC date +%Y%m%d)
newest=$(ls -1 "$BDIR" | grep '\.dump$' | sort | tail -n 1)
case "$newest" in
    # Quoting only the variable part: inside double quotes a `?` is a
    # literal question mark, not a glob, so the seconds field must stay
    # outside the quotes to match.
    "$CFG_DB-$today-"??????.dump) ;;
    *) a_fail "tonight's dump missing or misnamed; newest is: $newest" ;;
esac
end_case

# --- Case 7: SIGKILL mid-dump strands only the temp -------------------------------

begin_case "SIGKILL mid-dump leaves zero *.dump (only the stranded temp)"
BDIR="$WORK/c7"; mkdir -p "$BDIR"
CFG_MAX=14 CFG_MIN=8192 CFG_BYTES=100 CFG_RC=0 CFG_SLEEP=3
LOG7="$WORK/out7.log"
# Direct background command (not via invoke) so $! is exactly the `sh` PID
# the kill below targets; env prefix is duplicated from invoke for that.
PATH="$STUBBIN:$PATH" \
DB_NAME="$CFG_DB" \
username=testuser password=testpass \
BACKUP_DIR="$BDIR" \
TZ=UTC \
MAX_BACKUPS="$CFG_MAX" MIN_DUMP_BYTES="$CFG_MIN" \
PGDUMP_BYTES="$CFG_BYTES" PGDUMP_RC="$CFG_RC" PGDUMP_SLEEP="$CFG_SLEEP" \
sh "$EXTRACTED" >"$LOG7" 2>&1 &
RUN_PID=$!
# Sync point: wait until the stub has created the in-flight temp (proving
# the kill lands mid-dump, not after publish). Bounded at ~4s.
i=0
while [ "$i" -lt 40 ]; do
    [ "$(count_tmp)" -ge 1 ] && break
    sleep 0.1
    i=$((i + 1))
done
[ "$(count_tmp)" -ge 1 ] \
    || a_fail "stub never created the in-flight temp -- kill was not mid-dump"
kill -9 "$RUN_PID" 2>/dev/null
wait "$RUN_PID" 2>/dev/null
a_eq 0 "$(count_dumps)" "*.dump count after SIGKILL"
a_eq 1 "$(count_tmp)" "stranded temp count (SIGKILL cannot run the trap)"
end_case

# --- Case 8: two in-process runs get distinct in-flight temp paths -------------

begin_case "temp name is unique across two runs in one process (PID-1 overlap guard)"
BDIR="$WORK/c8"; mkdir -p "$BDIR"
# Runs the tmpcollide helper: evaluates the script's TMP assignment twice in
# ONE shell, replicating the production collision condition (sh is PID 1 in
# the pod, so every run shares one $$). A $$-based name yields the SAME path
# twice -- the bug where two overlapping runs interleave pg_dump writes into
# one file -- while a mktemp name must differ. This is why the case probes
# the assignment in one process instead of two child invocations: outside a
# PID-1 container, two child processes get different $$ values and the old
# buggy naming would pass undetected.
"$WORK/tmpcollide.sh" "$CFG_DB" "$BDIR" "$EXTRACTED" > "$WORK/collide.out"
t1=$(sed -n '1p' "$WORK/collide.out")
t2=$(sed -n '2p' "$WORK/collide.out")
[ -n "$t1" ] || a_fail "first evaluation produced no temp path"
[ -n "$t2" ] || a_fail "second evaluation produced no temp path"
if [ "$t1" = "$t2" ]; then
    a_fail "two in-process runs produced the SAME temp path: $t1"
fi
case "$t1" in
    "$BDIR"/."$CFG_DB".*) ;;
    *) a_fail "temp 1 not a hidden $CFG_DB-prefixed path in BACKUP_DIR: $t1" ;;
esac
case "$t2" in
    "$BDIR"/."$CFG_DB".*) ;;
    *) a_fail "temp 2 not a hidden $CFG_DB-prefixed path in BACKUP_DIR: $t2" ;;
esac
end_case

# --- Case 9: backup-dir listing failure fails the job, dump stays --------------

begin_case "prune listing failure exits 1 and keeps tonight's published dump"
BDIR="$WORK/c9"; mkdir -p "$BDIR"
CFG_MAX=14 CFG_MIN=8192 CFG_BYTES=65536 CFG_RC=0 CFG_SLEEP=0
STUBPATH="$STUBBIN:$STUBLB"
rc=0; invoke "$LOG" || rc=$?
STUBPATH="$STUBBIN"
# The historical masking bug: a swallowed ls failure left the pipeline empty,
# xargs -r exited 0, and the job printed "Backup OK" with retention never
# having run. The listing must now fail the job loudly, and the already
# published dump must survive it.
a_rc 1 "$rc" "listing failure surfaces"
a_grep "cannot list" "$LOG" "listing-failure message"
a_grep "KEPT" "$LOG" "kept-dump notice"
a_eq 1 "$(count_dumps)" "tonight's published dump still present"
a_eq 0 "$(count_tmp)" "no stranded temp (publish happened, trap no-ops)"
end_case

# --- Case 10: gate-1 grace culls an old orphan, backup still publishes --------

begin_case "orphan temp aged past grace is culled and the backup still publishes"
BDIR="$WORK/c10"; mkdir -p "$BDIR"
# Stranded-orphan fixture: a hidden temp in this DB's namespace with an
# mtime three days back -- far past the default 7200s grace, so gate 1
# fires with no probe (this is the SIGKILL-stranded shape from case 7).
ORPH="$BDIR/.${CFG_DB}.deadtemp01"
: > "$ORPH"
touch -d '3 days ago' "$ORPH"
CFG_MAX=14 CFG_MIN=8192 CFG_GRACE=7200 CFG_BYTES=65536 CFG_RC=0 CFG_SLEEP=0
rc=0; invoke "$LOG" || rc=$?
a_rc 0 "$rc" "run with stranded old temp"
a_eq 1 "$(count_dumps)" "dump published despite sweep"
[ ! -e "$ORPH" ] || a_fail "old orphan temp was NOT culled"
a_eq 0 "$(count_tmp)" "no temps remain"
a_grep "culled stranded temp" "$LOG" "gate-1 cull message"
a_grep "culled=1" "$LOG" "sweep summary culled count"
end_case

# --- Case 11: a fresh temp is kept and never probed -----------------------------

begin_case "fresh temp (age < 300s) is kept and never probed"
BDIR="$WORK/c11"; mkdir -p "$BDIR"
# Fresh-orphan fixture: mtime is NOW, younger than the 300s probe floor --
# presumptively a live run's metadata phase, so the sweep must keep it AND
# must not spend a probe on it.
ORPH="$BDIR/.${CFG_DB}.freshtemp01"
: > "$ORPH"
SLEEP_LOG="$WORK/sleep11.log"; rm -f "$SLEEP_LOG"; export SLEEP_LOG
CFG_MAX=14 CFG_MIN=8192 CFG_GRACE=7200 CFG_BYTES=65536 CFG_RC=0 CFG_SLEEP=0
STUBPATH="$STUBBIN:$STUBSL"
rc=0; invoke "$LOG" || rc=$?
STUBPATH="$STUBBIN"
a_rc 0 "$rc" "run with fresh temp"
a_eq 1 "$(count_dumps)" "dump published"
[ -e "$ORPH" ] || a_fail "fresh temp was culled -- must be kept without probing"
# Asserted via the literal path because the exported stub var is unset
# below (bash set -u would abort on the bare reference after unset).
[ ! -e "$WORK/sleep11.log" ] || a_fail "probe ran on a fresh temp (sleep stub was invoked)"
a_grep "kept=1" "$LOG" "sweep summary kept count"
a_grep "culled=0" "$LOG" "sweep summary culled count"
unset SLEEP_LOG
end_case

# --- Case 12: gate-2 probe culls a write-silent temp after exactly one probe ----

begin_case "probe-frozen temp (300s <= age < grace, no writes) is culled after one probe"
BDIR="$WORK/c12"; mkdir -p "$BDIR"
# Probe-frozen fixture: mtime ten minutes back -- past the 300s probe floor,
# short of grace -- so gate 2 fires. The sleep stub only LOGS (no touch), so
# the file is byte-identical at re-stat: the frozen-writer shape.
ORPH="$BDIR/.${CFG_DB}.frozentemp01"
: > "$ORPH"
touch -d '10 minutes ago' "$ORPH"
SLEEP_LOG="$WORK/sleep12.log"; rm -f "$SLEEP_LOG"; export SLEEP_LOG
CFG_MAX=14 CFG_MIN=8192 CFG_GRACE=7200 CFG_BYTES=65536 CFG_RC=0 CFG_SLEEP=0
STUBPATH="$STUBBIN:$STUBSL"
rc=0; invoke "$LOG" || rc=$?
STUBPATH="$STUBBIN"
a_rc 0 "$rc" "run with probe-frozen temp"
a_eq 1 "$(count_dumps)" "dump published"
[ ! -e "$ORPH" ] || a_fail "probe-frozen temp was NOT culled"
# Exactly ONE probe pause: the sleep must run per-candidate (here: once),
# never unconditionally, or a normal zero-candidate night would pay for it.
sleeps=$(wc -l < "$WORK/sleep12.log")
a_eq 1 "$sleeps" "sleep stub invocations (exactly one probe)"
a_grep "probe: no writes in 60s" "$LOG" "gate-2 cull message"
a_grep "culled=1" "$LOG" "sweep summary culled count"
unset SLEEP_LOG
end_case

# --- Case 13: gate-2 probe KEEPS a temp whose indicator moves -------------------

begin_case "probe-live temp (indicator moves during probe) is kept"
BDIR="$WORK/c13"; mkdir -p "$BDIR"
# Probe-live fixture: same age band as case 12, but the sleep stub is given
# SLEEP_TOUCH=$ORPH, so on the stub invocation (between the probe's two
# stats) it re-touches the temp. The re-stat then sees a moved mtime -- the
# live-writer shape -- without waiting for real time to advance, which real
# clocks cannot do on demand. Mechanism: the stub IS the "writer" and the
# probe's keep branch is exercised exactly as production would see it.
ORPH="$BDIR/.${CFG_DB}.livetemp001"
: > "$ORPH"
touch -d '10 minutes ago' "$ORPH"
SLEEP_LOG="$WORK/sleep13.log"; rm -f "$SLEEP_LOG"; export SLEEP_LOG
SLEEP_TOUCH="$ORPH"; export SLEEP_TOUCH
CFG_MAX=14 CFG_MIN=8192 CFG_GRACE=7200 CFG_BYTES=65536 CFG_RC=0 CFG_SLEEP=0
STUBPATH="$STUBBIN:$STUBSL"
rc=0; invoke "$LOG" || rc=$?
STUBPATH="$STUBBIN"
a_rc 0 "$rc" "run with probe-live temp"
a_eq 1 "$(count_dumps)" "dump published"
[ -e "$ORPH" ] || a_fail "probe-live temp was culled -- a moving indicator must keep it"
a_eq 1 "$(count_tmp)" "kept orphan is the only temp left (own temp published)"
sleeps=$(wc -l < "$WORK/sleep13.log")
a_eq 1 "$sleeps" "sleep stub invocations (exactly one probe)"
a_grep "kept=1" "$LOG" "sweep summary kept count"
a_grep "culled=0" "$LOG" "sweep summary culled count"
unset SLEEP_LOG SLEEP_TOUCH
end_case

# --- Case 14: another database's temp is never touched --------------------------

begin_case "other database's old temp is left untouched by this DB's sweep"
BDIR="$WORK/c14"; mkdir -p "$BDIR"
# Cross-DB fixture: an old orphan in ANOTHER database's namespace. The name
# gate (.otherdb.* vs .testdb.*) must keep this run's sweep away from it --
# each sweep owns only its own DB's temps, even inside the same folder.
OTHER="$BDIR/.otherdb.deadtemp01"
: > "$OTHER"
touch -d '3 days ago' "$OTHER"
CFG_MAX=14 CFG_MIN=8192 CFG_GRACE=7200 CFG_BYTES=65536 CFG_RC=0 CFG_SLEEP=0
rc=0; invoke "$LOG" || rc=$?
a_rc 0 "$rc" "run beside another DB's orphan"
a_eq 1 "$(count_dumps)" "dump published"
[ -e "$OTHER" ] || a_fail "other DB's temp was culled -- sweep leaked its scope"
a_grep "culled=0" "$LOG" "sweep summary culled count"
a_grep "kept=0" "$LOG" "sweep summary kept count"
end_case

# --- Case 15: ORPHAN_GRACE_SECONDS guard matrix ---------------------------------

begin_case "ORPHAN_GRACE_SECONDS guard rejects 0, 00, 010, abc"
for bad in 0 00 010 abc; do
    BDIR="$WORK/c15"; mkdir -p "$BDIR"
    # Valid MAX/MIN so the new guard is the one that fires: the knob is
    # validated in the config section, after the other two.
    CFG_MAX=14 CFG_MIN=8192 CFG_GRACE="$bad"
    rc=0; invoke "$LOG" || rc=$?
    a_rc 1 "$rc" "ORPHAN_GRACE_SECONDS=$bad"
    a_grep "ORPHAN_GRACE_SECONDS must be a positive integer" "$LOG" "ORPHAN_GRACE_SECONDS=$bad"
done
CFG_GRACE=7200
end_case

# --- Case 16: sweep listing failure skips the sweep, backup still publishes -----

begin_case "sweep listing failure skips the sweep and the backup still publishes"
BDIR="$WORK/c16"; mkdir -p "$BDIR"
# Seeded old orphan (gate-1 eligible): if the sweep RAN, it would be culled.
# The stubbed ls fails only the sweep's `ls -1a`, so the only green outcome
# that also keeps this temp is the skip path -- which is the production
# fail-safe: housekeeping never blocks a backup, nothing is culled on a
# failed enumeration.
ORPH="$BDIR/.${CFG_DB}.deadtemp02"
: > "$ORPH"
touch -d '3 days ago' "$ORPH"
CFG_MAX=14 CFG_MIN=8192 CFG_GRACE=7200 CFG_BYTES=65536 CFG_RC=0 CFG_SLEEP=0
STUBPATH="$STUBBIN:$STUBLS"
rc=0; invoke "$LOG" || rc=$?
STUBPATH="$STUBBIN"
a_rc 0 "$rc" "backup succeeds despite sweep listing failure"
a_eq 1 "$(count_dumps)" "dump published past the skipped sweep"
[ -e "$ORPH" ] || a_fail "orphan was culled even though the sweep listing failed"
a_grep "orphan sweep skipped" "$LOG" "skip warning"
end_case

# --- Summary ------------------------------------------------------------------

echo ""
if [ "$FAIL" -eq 0 ]; then
    echo "=== PASS: all $PASS cases passed ==="
    exit 0
fi
echo "=== FAIL: $FAIL of $((PASS + FAIL)) cases failed ==="
exit 1
