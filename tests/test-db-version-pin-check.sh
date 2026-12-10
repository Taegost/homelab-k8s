#!/bin/sh
# tests/test-db-version-pin-check.sh -- behavior tests for the per-engine
# database version-pin lockstep pre-commit check (.claude/skills/homelab-validate/
# scripts/db-version-pin-check.sh).
#
# WHY THIS EXISTS (PR 92 verification round 1; extended for U3 of the MongoDB
# nightly-mongodump plan, docs/plans/2026-12-09-002-...-plan.md): the check
# script shipped without a permanent test harness, so its core guarantees --
# exact tag equality between each engine's cluster pin and that engine's
# backup jobs, explicit rejection of digest-pinned and tagless images,
# pairwise comparison when a cluster manifest is absent -- had no re-runnable
# proof. The check has since been generalized from CNPG-only to a CLOSED
# two-engine registry: backup jobs running percona/percona-server-mongodb
# images pair against the PSMDB cluster pin (apps/percona-mongodb/
# perconaservermongodb-mongodb.yaml `spec.image`), postgres/CNPG-image jobs
# against the CNPG cluster pin (apps/postgres/cluster-postgres.yaml
# `spec.imageName`), and an unrecognized image prefix FAILs with an
# "unknown engine" error instead of silently skipping. This harness is the
# proof for all of it, and for the invariant that engines are never compared
# across pairs.
#
# ISOLATION (no real-repo mutation):
#   - The check script derives EVERYTHING from `git rev-parse --show-toplevel`
#     and cwd-relative git commands (index reads, staged-mode detection), so
#     each case runs it with cwd = a throwaway fixture repo: a `git init`
#     tree under mktemp -d holding a fixture apps/ fleet. The real repo's
#     index and its fleet are never read or touched. Leak detection is
#     per-case, not blanket: the skew/digest/unknown/empty cases (3, 4, 6,
#     7, 8, 10, 12, 13, 15, 16) set fixture state that differs from the real
#     fleet (a :17.9 tag, a wrong percona tag, an unknown registry, a digest
#     pin, a missing fleet, a worktree-deleted job at a stale tag, a tagless
#     registry-port image), so a leak flips their result and fails them; the
#     uniform-lockstep cases (1, 2, 5, 9, 11, 14, 17) pin tags exactly like
#     the real fleet (:18.3 postgres, :8.0.19-7 mongodb) and cannot detect a
#     leak on their own.
#   - The script under test is invoked IN PLACE (bash "$CHECK") -- never
#     copied into the fixture, so the tests cannot drift from what production
#     runs. The harness asserts the script's NEW generalized path -- the
#     pre-rename Postgres-only script name must not come back anywhere.
#   - Both production modes are exercised: staged-mode cases git-add their
#     fixture tree (index content is what the hook validates; cases 1-8,
#     15-17) and working-tree cases stage nothing (the documented
#     human-runnable fallback; cases 9-14).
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
# Usage: ./tests/test-db-version-pin-check.sh   (the pre-commit hook
#        invokes it as `bash tests/test-db-version-pin-check.sh`)
# Runtime budget: ~6 seconds on one core (17 fixture repos).

set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHECK="$REPO_ROOT/.claude/skills/homelab-validate/scripts/db-version-pin-check.sh"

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

WORK=$(mktemp -d "${TMPDIR:-/tmp}/db-version-pin-test.XXXXXX")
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

# Write the fixture CNPG Cluster manifest at the path the check pairs CNPG
# jobs against. $1 = spec.imageName value.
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

# Write the fixture PSMDB cluster manifest at the path the check pairs
# percona-image jobs against -- mirrors the real manifest's shape
# (kind: PerconaServerMongoDB, version under spec.image, NOT imageName).
# $1 = spec.image value.
mkpsmdb() {
    mkdir -p "$FIX/apps/percona-mongodb"
    {
        echo "apiVersion: psmdb.percona.com/v1"
        echo "kind: PerconaServerMongoDB"
        echo "metadata:"
        echo "  name: mongodb"
        echo "spec:"
        echo "  image: $1"
    } > "$FIX/apps/percona-mongodb/perconaservermongodb-mongodb.yaml"
}

# Write one fixture db-backup CronJob. $1 = app name (dir + file + resource
# name), $2 = container image. The engine is decided by the IMAGE alone --
# exactly how production classifies jobs.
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

echo "=== db-version-pin-check behavior tests ==="
echo ""

# --- Case 1: CNPG lockstep PASS (staged mode; preserved from the postgres
# --- harness, needles updated to the generalized script's summary line) -------

begin_case "CNPG cluster + 10 backup jobs all at :18.3 PASS in staged mode"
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
a_rc 0 "$CHECK_RC" "full CNPG lockstep"
a_grep "exact per-engine lockstep" "$LOG" "lockstep summary"
a_grep "10 backup job image(s)" "$LOG" "all 10 jobs counted"
a_grep "CNPG/postgres pin 18.3" "$LOG" "CNPG pin named in summary"
a_not_grep "FAIL" "$LOG" "no FAIL in lockstep case"
end_case

# --- Case 2: PSMDB lockstep PASS (staged mode; plan U3 scenario 1, percona
# --- half): the new engine's exact-match pairing must PASS exactly like the
# --- CNPG one, with both the cluster pin and the job pin shown. ---------------

begin_case "PSMDB cluster + mongo backup job at :8.0.19-7 PASS in staged mode"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkpsmdb "percona/percona-server-mongodb:8.0.19-7"
mkjob "mongodapp" "percona/percona-server-mongodb:8.0.19-7"
stage_all
run_check
a_rc 0 "$CHECK_RC" "full PSMDB lockstep"
a_grep 'CLUSTER "percona/percona-server-mongodb:8.0.19-7" -> pin 8.0.19-7' "$LOG" "PSMDB cluster pin read from spec.image"
a_grep 'PSMDB/mongodb container backup "percona/percona-server-mongodb:8.0.19-7" -> pin 8.0.19-7' "$LOG" "mongo job classified and paired"
a_grep "PSMDB/mongodb pin 8.0.19-7" "$LOG" "PSMDB pin named in summary"
a_not_grep "FAIL" "$LOG" "no FAIL in PSMDB lockstep case"
end_case

# --- Case 3: CNPG skew FAILs and names its file (staged mode; preserved) -------

begin_case "one CNPG job at :17.9 among ten FAILs and names the offending file"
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
a_rc 1 "$CHECK_RC" "single CNPG skew"
a_grep "apps/app07/cronjob-app07-db-backup.yaml" "$LOG" "offending file named"
a_grep "does not match" "$LOG" "lockstep violation message"
a_grep "17.9" "$LOG" "skewed tag shown"
a_grep "cluster pin 18.3" "$LOG" "reference pin shown"
end_case

# --- Case 4: PSMDB skew FAILs naming the per-engine reference (staged mode;
# --- plan U3 scenario 2): a wrong percona tag must FAIL with the PSMDB
# --- cluster manifest (not the CNPG one) named as the reference to fix. -------

begin_case "mongo job at a wrong percona tag FAILs and names the PSMDB reference"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkpsmdb "percona/percona-server-mongodb:8.0.19-7"
# A different MAJOR: proves exact-tag equality is enforced for the new
# engine, not just same-major drift.
mkjob "mongodapp" "percona/percona-server-mongodb:7.0.8-5"
stage_all
run_check
a_rc 1 "$CHECK_RC" "single PSMDB skew"
a_grep "apps/mongodapp/cronjob-mongodapp-db-backup.yaml" "$LOG" "offending file named"
a_grep "does not match" "$LOG" "lockstep violation message"
a_grep "PSMDB/mongodb cluster pin 8.0.19-7" "$LOG" "PSMDB pin shown"
a_grep "reference: apps/percona-mongodb/perconaservermongodb-mongodb.yaml (spec.image)" "$LOG" "per-engine reference manifest named"
end_case

# --- Case 5: mixed fleet PASS (staged mode; plan U3 scenario 3): one PG and
# --- one mongo job, each correctly paired against its OWN engine reference.
# --- A cross-engine comparison would surface as a "does not match" line. -----

begin_case "mixed fleet: PG and mongo jobs each pair only against their own engine"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkcluster "ghcr.io/cloudnative-pg/postgresql:18.3"
mkpsmdb "percona/percona-server-mongodb:8.0.19-7"
mkjob "pgapp" "postgres:18.3"
mkjob "mongoapp" "percona/percona-server-mongodb:8.0.19-7"
stage_all
run_check
a_rc 0 "$CHECK_RC" "mixed fleet lockstep"
a_grep "2 backup job image(s)" "$LOG" "both jobs counted"
a_grep 'CNPG/postgres container backup "postgres:18.3" -> pin 18.3' "$LOG" "PG job paired against CNPG pin"
a_grep 'PSMDB/mongodb container backup "percona/percona-server-mongodb:8.0.19-7" -> pin 8.0.19-7' "$LOG" "mongo job paired against PSMDB pin"
a_grep "CNPG/postgres pin 18.3" "$LOG" "both pins in summary (CNPG)"
a_grep "PSMDB/mongodb pin 8.0.19-7" "$LOG" "both pins in summary (PSMDB)"
a_not_grep "does not match" "$LOG" "no cross-engine violation raised"
a_not_grep "FAIL" "$LOG" "no FAIL in mixed-fleet case"
end_case

# --- Case 6: unknown image prefix FAILs (staged mode; plan U3 scenario 4):
# --- the engine registry is a CLOSED set -- an unrecognized image must FAIL
# --- with the explicit extension instruction, never silently skip. ----------

begin_case "unknown image prefix FAILs with the unknown-engine error"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkcluster "ghcr.io/cloudnative-pg/postgresql:18.3"
mkjob "futureapp" "registry.example.com/futuredb:1.2.3"
stage_all
run_check
a_rc 1 "$CHECK_RC" "unknown engine prefix"
a_grep "unknown engine" "$LOG" "unknown-engine error"
a_grep "Extend the engine registry" "$LOG" "explicit extension instruction"
a_grep "apps/futureapp/cronjob-futureapp-db-backup.yaml" "$LOG" "offending file named"
end_case

# --- Case 7: CNPG digest-pinned cluster imageName FAILs (staged mode;
# --- preserved) -------------------------------------------------------------

begin_case "digest-pinned CNPG cluster imageName FAILs with the plain-tag message"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkcluster "ghcr.io/cloudnative-pg/postgresql@sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
mkjob "app01" "postgres:18.3"
stage_all
run_check
a_rc 1 "$CHECK_RC" "CNPG digest pin"
a_grep "digest-pinned" "$LOG" "digest rejection message"
a_grep "plain tag" "$LOG" "remediation hint"
end_case

# --- Case 8: PSMDB digest-pinned job image FAILs (staged mode; plan U3
# --- scenario 5): the digest rejection must carry over the classification
# --- boundary -- a percona-prefixed digest pin is classified first, then
# --- still rejected because textual lockstep needs a plain tag. -------------

begin_case "digest-pinned mongo job image FAILs (rejection covers both engines)"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkpsmdb "percona/percona-server-mongodb:8.0.19-7"
mkjob "mongoapp" "percona/percona-server-mongodb@sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
stage_all
run_check
a_rc 1 "$CHECK_RC" "PSMDB digest pin"
a_grep "digest-pinned" "$LOG" "digest rejection message"
a_grep "plain tag" "$LOG" "remediation hint"
a_grep "apps/mongoapp/cronjob-mongoapp-db-backup.yaml" "$LOG" "offending file named"
end_case

# --- Case 9: both cluster manifests absent, uniform jobs -> pairwise PASS
# --- (working-tree mode; preserved, NOTE needle added): the missing-reference
# --- NOTE names the engine and the reference path -- the exact signal case 11
# --- asserts for the PSMDB side, so both engines' missing-reference behavior
# --- is provably the same shape. ---------------------------------------------

begin_case "no cluster manifests: three uniform jobs PASS pairwise (working-tree mode)"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkjob "app01" "postgres:18.3"
mkjob "app02" "postgres:18.3"
mkjob "app03" "postgres:18.3"
# Nothing staged: exercises the documented human-runnable working-tree mode.
run_check
a_rc 0 "$CHECK_RC" "pairwise uniform"
a_grep "exact per-engine lockstep" "$LOG" "pairwise lockstep summary"
a_grep "3 backup job image(s)" "$LOG" "all 3 jobs counted"
a_grep "NOTE: no CNPG/postgres cluster reference" "$LOG" "missing-reference NOTE emitted"
a_grep "compared pairwise against each other" "$LOG" "pairwise mode named in NOTE"
a_not_grep "FAIL" "$LOG" "no FAIL in pairwise uniform case"
end_case

# --- Case 10: cluster manifests absent, skewed jobs -> pairwise FAIL
# --- (working-tree mode; preserved, needle updated): the pairwise violation
# --- message names the engine label and the first job as the reference. -----

begin_case "no cluster manifests: skewed jobs FAIL pairwise (working-tree mode)"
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
a_grep "does not match pairwise CNPG/postgres reference 18.3" "$LOG" "pairwise reference named"
end_case

# --- Case 11: mongo job present but PSMDB manifest absent -> pairwise NOTE +
# --- trivial PASS (working-tree mode; plan U3 scenario 6): consistent with
# --- the existing missing-reference path -- rc 0, the NOTE names the PSMDB
# --- cluster manifest and the pairwise mode, the summary names the PSMDB pin.

begin_case "mongo job with the PSMDB manifest absent PASSes pairwise with the NOTE"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
# Only the mongo CronJob: the PSMDB reference manifest is deliberately absent.
mkjob "mongoapp" "percona/percona-server-mongodb:8.0.19-7"
run_check
a_rc 0 "$CHECK_RC" "missing PSMDB reference falls back to pairwise"
a_grep "NOTE: no PSMDB/mongodb cluster reference" "$LOG" "PSMDB missing-reference NOTE emitted"
a_grep "apps/percona-mongodb/perconaservermongodb-mongodb.yaml (spec.image)" "$LOG" "NOTE names the PSMDB reference path"
a_grep "compared pairwise against each other" "$LOG" "pairwise mode named in NOTE"
a_grep "PSMDB/mongodb pin 8.0.19-7" "$LOG" "PSMDB pin named in summary"
a_not_grep "FAIL" "$LOG" "no FAIL in missing-reference case"
end_case

# --- Case 12: skewed mongo jobs with the PSMDB manifest absent FAIL pairwise
# --- (working-tree mode; plan U3 scenario 6, skewed variant): the pairwise
# --- fallback must still FAIL a half-bumped mongo fleet, with the pairwise
# --- reference naming the engine label and the first job. (Addition beyond
# --- the plan's numbered scenarios: extends scenario 6 to the skew branch so
# --- the fallback is proven on both PASS and FAIL paths.)

begin_case "skewed mongo jobs with the PSMDB manifest absent FAIL pairwise"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
mkjob "mongoapp01" "percona/percona-server-mongodb:8.0.19-7"
mkjob "mongoapp02" "percona/percona-server-mongodb:8.0.18-6"
run_check
a_rc 1 "$CHECK_RC" "pairwise PSMDB skew"
a_grep "apps/mongoapp02/cronjob-mongoapp02-db-backup.yaml" "$LOG" "offending file named"
a_grep "does not match pairwise PSMDB/mongodb reference 8.0.19-7" "$LOG" "pairwise PSMDB reference named"
a_grep "set in apps/mongoapp01/cronjob-mongoapp01-db-backup.yaml" "$LOG" "pairwise reference source named"
end_case

# --- Case 13: no relevant files at all -> early-exit PASS ----------------------
# --- (preserved; needle updated -- the generalized script's early-exit line
# --- is engine-neutral: "no database cluster manifests", not "no CNPG
# --- cluster manifest").

# Locked-in guard semantics: the path set ALWAYS contains both cluster
# manifest paths (added unconditionally), so the early exit fires exactly
# when no backup job exists anywhere and both cluster manifests are absent
# from tree and index (rel_paths==0). A tree erased down to zero relevant
# files must pass rather than error.
begin_case "no jobs and no cluster manifests anywhere early-exits PASS"
FIXN=$((FIXN + 1)); FIX="$WORK/fx$FIXN"
mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
# Fixture intentionally left empty.
run_check
a_rc 0 "$CHECK_RC" "empty-tree early exit"
a_grep "no database cluster manifests or db-backup CronJobs in the repo" "$LOG" "early-exit message"
end_case

# --- Case 14: cluster manifests absent + exactly one job -> trivially PASSes
# --- (working-tree mode; preserved, needles updated) -------------------------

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
a_grep "exact per-engine lockstep" "$LOG" "single-job lockstep summary"
a_not_grep "FAIL" "$LOG" "no FAIL in single-job case"
end_case

# --- Case 15: tracked job deleted from worktree only -> index copy compared
# --- (staged mode; preserved) -------------------------------------------------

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
# it through the staged diff and case 15 passes even with the git ls-files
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

# --- Case 16: tagless registry-port image FAILs (port is not a tag)
# --- (staged mode; preserved) --------------------------------------------------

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
a_not_grep "exact per-engine lockstep" "$LOG" "no bogus lockstep PASS"
end_case

# --- Case 17: registry-port image WITH a tag extracts and locksteps
# --- (staged mode; preserved, needles updated) --------------------------------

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
a_grep "exact per-engine lockstep" "$LOG" "lockstep summary"
a_grep "registry:5000/postgres:18.3" "$LOG" "full image with port named"
a_grep "CNPG/postgres pin 18.3" "$LOG" "CNPG pin named in summary"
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
