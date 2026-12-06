#!/bin/sh
# tests/test-postgres-version-pin-check.sh -- behavior tests for the Postgres
# version-pin lockstep pre-commit check (.claude/skills/homelab-validate/
# scripts/postgres-version-pin-check.sh).
#
# WHY THIS EXISTS (PR 92 verification round 1): the check script shipped
# without a permanent test harness, so its core guarantees -- exact tag
# equality across the CNPG cluster and every backup job, explicit rejection
# of digest-pinned images, pairwise comparison when the cluster manifest is
# absent -- had no re-runnable proof. This harness is that proof. It is
# wired into .githooks/pre-commit as part of item 15 and runs whenever the
# repo test suite's triggers are staged (the backup ConfigMap, any tests/
# harness, or either content-selecting check script).
#
# ISOLATION (no real-repo mutation):
#   - The check script derives EVERYTHING from `git rev-parse --show-toplevel`
#     and cwd-relative git commands (index reads, staged-mode detection), so
#     each case runs it with cwd = a throwaway fixture repo: a `git init`
#     tree under mktemp -d holding a fixture apps/ fleet. The real repo's
#     index and its 10-job fleet are never read or touched. Leak detection
#     is per-case, not blanket: the skew/digest/empty cases (2, 3, 5, 6,
#     8, 9) set fixture state that differs from the real fleet (a :17.9
#     tag, a digest pin, a missing fleet, a worktree-deleted job at a
#     stale tag, a tagless registry-port image), so a leak flips their
#     result and fails them; the uniform-lockstep cases (1, 4, 7, 10) pin
#     :18.3 exactly like the real fleet and cannot detect a leak on their
#     own.
#   - The script under test is invoked IN PLACE (bash "$CHECK") -- never
#     copied into the fixture, so the tests cannot drift from what production
#     runs.
#   - Both production modes are exercised: cases 1-3 and 8-10 run STAGED
#     mode (fixture files git-added; index content is what the hook
#     validates) and cases 4-7 run WORKING-TREE mode (nothing staged; the
#     documented human-runnable fallback).
#
# DESIGN (harness conventions follow tests/test-db-backup.sh):
#   - Self-contained POSIX sh (runs under dash and bash): no cluster, no
#     database; the check's own python is exercised through the script, as
#     production does.
#   - Each case builds a fresh fixture repo, so staged-mode and working-tree
#     cases can never see each other's trees.
#   - Every FAIL case asserts the offending FILE PATH appears in the output
#     (the check must point at the half-bumped file, not just complain), and
#     every PASS case asserts the lockstep summary names the pin.
#
# Usage: ./tests/test-postgres-version-pin-check.sh   (the pre-commit hook
#        invokes it as `bash tests/test-postgres-version-pin-check.sh`)
# Runtime budget: ~3 seconds on one core (10 fixture repos).

set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHECK="$REPO_ROOT/.claude/skills/homelab-validate/scripts/postgres-version-pin-check.sh"

PASS=0
FAIL=0
CASE_NAME=""
CASE_FAILED=0

# die is for unrecoverable setup errors (missing script, broken git):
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

# Exit-code assertion: every case asserts the exit code first -- FAIL must
# block the commit, PASS must not.
a_rc() {
    [ "$2" -eq "$1" ] || a_fail "$3: expected exit $1, got $2"
}

# Output-needle assertion against the captured combined output of a run.
a_grep() {
    grep -qF -- "$1" "$2" || a_fail "$3: output missing '$1'"
}

# Inverse needle: proves absence (a PASS case must not smuggle a FAIL line).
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

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pg-version-pin-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

# Defensive hygiene: a stray GIT_DIR/GIT_WORK_TREE/GIT_INDEX_FILE in the
# caller's environment would silently re-point the fixtures' git commands
# at some other repository (possibly the real one). Fixture repos are the
# isolation mechanism, so those variables are not negotiable.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE || true

FIX=""          # current fixture repo root
FIXN=0          # fixture counter (unique dir per case)
LOG="$WORK/out.log"
CHECK_RC=0

# Write the fixture CNPG Cluster manifest. $1 = spec.imageName value.
mkcluster() {
    mkdir -p "$FIX/apps/postgres"
    {
        echo "apiVersion: postgresql.cnpg.io/v1"
        echo "kind: Cluster"
        echo "metadata:"
        echo "  name: postgres"
        echo "spec:"
        echo "  imageName: $1"
    } > "$FIX/apps/postgres/cluster-postgres.yaml"
}

# Write one fixture db-backup CronJob. $1 = app name (dir + file + resource
# name), $2 = container image.
mkjob() {
    mkdir -p "$FIX/apps/$1"
    {
        echo "apiVersion: batch/v1"
        echo "kind: CronJob"
        echo "metadata:"
        echo "  name: $1-db-backup"
        echo "spec:"
        echo "  schedule: \"15 1 * * *\""
        echo "  jobTemplate:"
        echo "    spec:"
        echo "      template:"
        echo "        spec:"
        echo "          containers:"
        echo "            - name: backup"
        echo "              image: $2"
    } > "$FIX/apps/$1/cronjob-$1-db-backup.yaml"
}

# Stage the whole fixture tree (switches the check into staged mode, the
# path the pre-commit hook actually drives).
stage_all() {
    git -C "$FIX" add -A
}

# Run the check script with cwd = the current fixture. Combined output
# lands in $LOG; exit code in $CHECK_RC.
run_check() {
    CHECK_RC=0
    ( cd "$FIX" && bash "$CHECK" ) > "$LOG" 2>&1 || CHECK_RC=$?
}

echo "=== postgres-version-pin-check behavior tests ==="
echo ""

# --- Case 1: cluster + 10 jobs in exact lockstep PASS (staged mode) ------------

begin_case "cluster + 10 backup jobs all at :18.3 PASS in staged mode"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkcluster "ghcr.io/cloudnative-pg/postgresql:18.3"
n=1
while [ "$n" -le 10 ]; do
    mkjob "$(printf 'app%02d' "$n")" "postgres:18.3"
    n=$((n + 1))
done
stage_all
run_check
a_rc 0 "$CHECK_RC" "full lockstep"
a_grep "exact lockstep 18.3" "$LOG" "lockstep summary"
a_grep "10 backup job image(s)" "$LOG" "all 10 jobs counted"
a_not_grep "FAIL" "$LOG" "no FAIL in lockstep case"
end_case

# --- Case 2: one skewed job FAILs and names its file (staged mode) --------------

begin_case "one job at :17.9 among ten FAILs and names the offending file"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkcluster "ghcr.io/cloudnative-pg/postgresql:18.3"
n=1
while [ "$n" -le 10 ]; do
    if [ "$n" -eq 7 ]; then
        mkjob "app07" "postgres:17.9"
    else
        mkjob "$(printf 'app%02d' "$n")" "postgres:18.3"
    fi
    n=$((n + 1))
done
stage_all
run_check
a_rc 1 "$CHECK_RC" "single skew"
a_grep "apps/app07/cronjob-app07-db-backup.yaml" "$LOG" "offending file named"
a_grep "does not match" "$LOG" "lockstep violation message"
a_grep "17.9" "$LOG" "skewed tag shown"
a_grep "cluster pin 18.3" "$LOG" "reference pin shown"
end_case

# --- Case 3: digest-pinned image FAILs explicitly (staged mode) -----------------

begin_case "digest-pinned cluster imageName FAILs with the plain-tag message"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkcluster "ghcr.io/cloudnative-pg/postgresql@sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
mkjob "app01" "postgres:18.3"
stage_all
run_check
a_rc 1 "$CHECK_RC" "digest pin"
a_grep "digest-pinned" "$LOG" "digest rejection message"
a_grep "plain tag" "$LOG" "remediation hint"
end_case

# --- Case 4: cluster absent, uniform jobs -> pairwise PASS (working-tree mode) --

begin_case "no cluster manifest: three uniform jobs PASS pairwise (working-tree mode)"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkjob "app01" "postgres:18.3"
mkjob "app02" "postgres:18.3"
mkjob "app03" "postgres:18.3"
# Nothing staged: exercises the documented human-runnable working-tree mode.
run_check
a_rc 0 "$CHECK_RC" "pairwise uniform"
a_grep "exact lockstep 18.3" "$LOG" "pairwise lockstep summary"
a_grep "3 backup job image(s)" "$LOG" "all 3 jobs counted"
a_not_grep "FAIL" "$LOG" "no FAIL in pairwise uniform case"
end_case

# --- Case 5: cluster absent, skewed jobs -> pairwise FAIL -----------------------

begin_case "no cluster manifest: skewed jobs FAIL pairwise (working-tree mode)"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkjob "app01" "postgres:18.3"
mkjob "app02" "postgres:18.3"
mkjob "app03" "postgres:17.9"
run_check
a_rc 1 "$CHECK_RC" "pairwise skew"
a_grep "apps/app03/cronjob-app03-db-backup.yaml" "$LOG" "offending file named"
a_grep "17.9" "$LOG" "skewed tag shown"
a_grep "reference pin 18.3" "$LOG" "pairwise reference named"
end_case

# --- Case 6: no relevant files at all -> early-exit PASS ------------------------

# Locked-in guard semantics: the path set ALWAYS contains the cluster
# manifest path (added unconditionally), so the early exit fires exactly
# when no backup job exists anywhere and the cluster manifest itself is
# absent from tree and index (rel_paths==1). A tree erased down to zero
# relevant files must pass rather than error.
begin_case "no jobs and no cluster manifest anywhere early-exits PASS"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
# Fixture intentionally left empty.
run_check
a_rc 0 "$CHECK_RC" "empty-tree early exit"
a_grep "no CNPG cluster manifest or db-backup CronJobs in the repo" "$LOG" "early-exit message"
end_case

# --- Case 7: cluster absent + exactly one job -> trivially PASSes ---------------

# Adjacent edge: with a single job and no cluster the job IS the reference,
# so pairwise has no partner to skew against and passes trivially. Locked
# in deliberately: if the fleet ever shrinks to one backup job, THIS case
# documents that lockstep is unenforced for it, and why the cluster
# manifest (a second reference) matters.
begin_case "no cluster manifest + exactly one job PASSes (job is its own reference)"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkjob "app01" "postgres:18.3"
run_check
a_rc 0 "$CHECK_RC" "single-job pairwise"
a_grep "exact lockstep 18.3" "$LOG" "single-job lockstep summary"
a_not_grep "FAIL" "$LOG" "no FAIL in single-job case"
end_case

# --- Case 8: tracked job deleted from worktree only -> index copy compared ------

# The inventory's third source: a TRACKED backup-job file deleted from the
# working tree WITHOUT staging the deletion is invisible to both the find
# scan and the staged ACMR diff, yet its index copy is exactly what the
# commit would ship. Staging a cluster tag bump must compare against that
# index copy and FAIL the stale tag (PR 92 review: the old inventory let
# the stale-tag job be committed unchallenged).
begin_case "tracked job deleted from worktree only still FAILs via its index copy"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkcluster "ghcr.io/cloudnative-pg/postgresql:18.3"
mkjob "app01" "postgres:18.3"
# A tracked baseline is required -- the deletion must be of a COMMITTED file
# to be invisible to the staged diff while still present in the index.
# commit.gpgsign=false and an empty core.hooksPath stop an inherited global
# git config (signed commits, a repo hook runner) from failing this commit;
# without them the failure is silent -- the harness runs under set -u, NOT
# set -e -- and the job file stays a STAGED ADDITION, so the checker finds
# it through the staged diff and case 8 passes even with the git ls-files
# inventory removed, leaving the regression this case pins unpinned
# (PR 92 review, finding R6). `|| die` is the backstop for any config we
# did not anticipate: fail loudly rather than test nothing.
stage_all
git -C "$FIX" -c user.email=harness@example.invalid -c user.name=harness -c commit.gpgsign=false -c core.hooksPath= commit -qm base || die "baseline commit failed in $FIX"
# Half-applied bump: cluster tag staged; job deleted from the working tree,
# deletion NOT staged (index still holds the old-tag copy).
sed -i 's/:18.3/:18.4/' "$FIX/apps/postgres/cluster-postgres.yaml"
rm "$FIX/apps/app01/cronjob-app01-db-backup.yaml"
git -C "$FIX" add apps/postgres/cluster-postgres.yaml
run_check
a_rc 1 "$CHECK_RC" "worktree-deleted job compared at index content"
a_grep "apps/app01/cronjob-app01-db-backup.yaml" "$LOG" "index-copy job file named"
a_grep "does not match" "$LOG" "lockstep violation message"
a_grep "18.3" "$LOG" "stale tag shown"
end_case

# --- Case 9: tagless registry-port image FAILs (port is not a tag) --------------

# "registry:5000/postgres" is TAGLESS, but the old extractor split on the
# final colon anywhere and read the port back as version "5000/postgres" --
# two such images then "matched" and PASSED (PR 92 review). The colon is
# only recognized inside the last path segment, so this must FAIL.
begin_case "tagless registry-port image FAILs instead of reading the port as a tag"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkcluster "registry:5000/postgres"
mkjob "app01" "registry:5000/postgres"
stage_all
run_check
a_rc 1 "$CHECK_RC" "tagless registry-port image"
a_grep "no version tag" "$LOG" "tagless rejection message"
a_not_grep "exact lockstep" "$LOG" "no bogus lockstep PASS"
end_case

# --- Case 10: registry-port image WITH a tag extracts and locksteps -------------

# The port must not break extraction when a real tag follows:
# registry:5000/postgres:18.3 -> 18.3, and equal tags still lockstep.
begin_case "registry-port image with a real tag extracts 18.3 and locksteps"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkcluster "registry:5000/postgres:18.3"
mkjob "app01" "registry:5000/postgres:18.3"
stage_all
run_check
a_rc 0 "$CHECK_RC" "registry-port tag extraction"
a_grep "exact lockstep 18.3" "$LOG" "lockstep summary"
a_grep "registry:5000/postgres:18.3" "$LOG" "full image with port named"
a_not_grep "FAIL" "$LOG" "no FAIL in registry-port lockstep case"
end_case

# --- Summary ------------------------------------------------------------------

echo ""
if [ "$FAIL" -eq 0 ]; then
    echo "=== PASS: all $PASS cases passed ==="
    exit 0
fi
echo "=== FAIL: $FAIL of $((PASS + FAIL)) cases failed ==="
exit 1
