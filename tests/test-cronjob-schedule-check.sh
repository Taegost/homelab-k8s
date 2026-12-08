#!/bin/sh
# tests/test-cronjob-schedule-check.sh -- behavior tests for the CronJob DST
# dead-hour pre-commit check (.claude/skills/homelab-validate/scripts/
# cronjob-schedule-check.sh).
#
# WHY THIS EXISTS (PR 92 verification round 1): the check script shipped
# without a permanent test harness, so its hour-expansion matrix (wraparound
# ranges, steps, comma lists) and its FAIL/WARN/PASS severity
# boundaries had no re-runnable proof. This harness is that proof.
# NOT covered by any case (implemented in the check but untested here):
# @-descriptor expansion, the no-schedule WARN, and non-ET hour-2
# timezones. It is
# wired into .githooks/pre-commit as part of item 15 and runs whenever the
# repo test suite's triggers are staged (the backup script ConfigMaps, any
# tests/ harness, or either content-selecting check script).
#
# BACKUP CR SHAPE (plan 2026-12-07-001, U4 / KTD7): the check also covers
# scheduled mariadb-operator Backup CRs, which the operator reconciles into
# CronJobs with timeZone plumbed through -- same dead-hour skip, same
# rules. Their schedule lives at the NESTED spec.schedule.cron (vs the
# CronJob's flat spec.schedule). Cases 15-18 mirror the core CronJob
# matrix (dead-hour FAIL, healthy pass, hourly WARN, absent-timeZone WARN)
# against that nested shape; case 19 proves the staged-content trigger
# selects `kind: Backup` and ignores unrelated YAML.
#
# ISOLATION (no real-repo mutation):
#   - The check script derives EVERYTHING from `git rev-parse --show-toplevel`
#     and cwd-relative git commands (staged prefilter, fleet scan root), so
#     each case runs it with cwd = a throwaway fixture repo: a `git init`
#     tree under mktemp -d holding exactly one staged CronJob. The real
#     repo's index and apps/ fleet are never read or touched. Isolation is
#     proven ONLY by the fleet-scan case (case 11), whose fixture-apps FAIL
#     path can appear only if the scan resolved to the fixture: the real
#     fleet is clean, so a leak would make cases 1-10 silently pass
#     unchanged rather than fail.
#   - The script under test is invoked IN PLACE (bash "$CHECK") -- never
#     copied into the fixture, so the tests cannot drift from what production
#     runs.
#
# DESIGN (harness conventions follow tests/test-db-backup.sh):
#   - Self-contained POSIX sh (runs under dash and bash): no cluster, no
#     python invoked directly by the harness -- the check's own python is
#     exercised through the script, as production does.
#   - Each case builds a fresh fixture repo, stages one CronJob/Backup
#     manifest, runs the check with cwd = fixture, and asserts the exit
#     code plus output needles. Cases never share fixtures: the staged
#     prefilter and fleet scan make each run see its whole fixture tree,
#     so a shared tree would cross-contaminate results.
#   - Severity mapping under test: FAIL (exit 1) is reserved for hour-2
#     fires in an ET-named timeZone; WARN (exit 0) covers hourly ET jobs,
#     absent timeZone at hour 2, and unparseable schedules (never a silent
#     pass). Assertions pair every expected WARN with a_not_grep FAIL so a
#     severity regression cannot hide behind exit code alone.
#
# Usage: ./tests/test-cronjob-schedule-check.sh   (the pre-commit hook
#        invokes it as `bash tests/test-cronjob-schedule-check.sh`)
# Runtime budget: ~7 seconds on one core (28 fixture repos: 16 one-off
# mkfixture calls + 7 mkbackup calls + 2 unparseable-loop + 3
# out-of-range-loop iterations).

set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
CHECK="$REPO_ROOT/.claude/skills/homelab-validate/scripts/cronjob-schedule-check.sh"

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

# Exit-code assertion: every case asserts the exit code first -- the
# FAIL/WARN severity map is contractual (WARN must never block a commit).
a_rc() {
    [ "$2" -eq "$1" ] || a_fail "$3: expected exit $1, got $2"
}

# Output-needle assertion against the captured combined output of a run.
a_grep() {
    grep -qF -- "$1" "$2" || a_fail "$3: output missing '$1'"
}

# Inverse needle: severity regressions (a WARN demoted to FAIL, a WARN
# turned into a silent pass) are proven by absence, not presence.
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

WORK=$(mktemp -d "${TMPDIR:-/tmp}/cronjob-schedule-test.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

# Defensive hygiene: a stray GIT_DIR/GIT_WORK_TREE/GIT_INDEX_FILE in the
# caller's environment would silently re-point the fixtures' git commands
# at some other repository (possibly the real one). Fixture repos are the
# isolation mechanism, so those variables are not negotiable.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE || true

FIX=""          # current fixture repo root
FIXN=0          # fixture counter (unique dir per case)
FIXFILE=""      # staged manifest filename in the current fixture (the
                # shared assert helpers grep it as the "staged file named"
                # needle, so Backup cases need no duplicate helpers)
LOG="$WORK/out.log"
CHECK_RC=0

# Build a fresh fixture repo holding ONE CronJob manifest, staged.
#   $1 = spec.schedule   $2 = spec.timeZone ('' = omit the field entirely)
#   $3 = metadata.name
#   $4 = kind value (optional; default CronJob) -- lets a case stage the
#        quoted YAML form `kind: "CronJob"` that both content filters must
#        still catch (PR 92 review: quoted kinds escaped prefilter and
#        fleet scan alike).
mkfixture() {
    FIXN=$((FIXN + 1))
    FIX="$WORK/fx$FIXN"
    FIXFILE=cronjob-test.yaml
    mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
    git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
    {
        echo "apiVersion: batch/v1"
        echo "kind: ${4:-CronJob}"
        echo "metadata:"
        echo "  name: $3"
        echo "spec:"
        echo "  schedule: \"$1\""
        if [ -n "$2" ]; then
            echo "  timeZone: \"$2\""
        fi
        echo "  jobTemplate:"
        echo "    spec:"
        echo "      template:"
        echo "        spec:"
        echo "          containers:"
        echo "            - name: backup"
        echo "              image: postgres:18.3"
    } > "$FIX/$FIXFILE"
    git -C "$FIX" add "$FIXFILE"
}

# Build a fresh fixture repo holding ONE mariadb-operator Backup CR,
# staged -- same contract as mkfixture but the Backup CRD shape: the
# schedule nests at spec.schedule.cron (KTD7). Mirrors the real U1 CRs
# (apiVersion k8s.mariadb.com/v1alpha1). Note the file is deliberately
# NOT named like a CronJob manifest: selection is by staged content, and
# the assert helpers prove the check names whatever file it flagged.
#   $4 = full `kind:` line override (optional; default "kind: Backup") --
#        lets a case stage YAML spelling variants of the kind line, e.g.
#        `kind:  Backup` with two spaces after the colon (valid YAML,
#        same mapping), that both content filters must still catch
#        (PR 95 review, finding 1).
mkbackup() {
    FIXN=$((FIXN + 1))
    FIX="$WORK/fx$FIXN"
    FIXFILE=backup-test.yaml
    mkdir -p "$FIX" || die "cannot create fixture dir $FIX"
    git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
    {
        echo "apiVersion: k8s.mariadb.com/v1alpha1"
        echo "${4:-kind: Backup}"
        echo "metadata:"
        echo "  name: $3"
        echo "spec:"
        echo "  mariaDbRef:"
        echo "    name: mariadb"
        echo "  schedule:"
        echo "    cron: \"$1\""
        if [ -n "$2" ]; then
            echo "  timeZone: \"$2\""
        fi
    } > "$FIX/$FIXFILE"
    git -C "$FIX" add "$FIXFILE"
}

# Run the check script with cwd = the current fixture. Combined output
# lands in $LOG; exit code in $CHECK_RC.
run_check() {
    CHECK_RC=0
    ( cd "$FIX" && bash "$CHECK" ) > "$LOG" 2>&1 || CHECK_RC=$?
}

# Shared assertions for a FAIL case: exit 1, severity named, staged file
# identified. $1 = extra needle required in the output (the rule that
# fired). The staged-file needle is $FIXFILE, set by mkfixture/mkbackup,
# so CronJob and Backup cases share this helper unchanged.
assert_fail_case() {
    a_rc 1 "$CHECK_RC" "check exits 1 on FAIL"
    a_grep "FAIL" "$LOG" "FAIL severity line"
    a_grep "$FIXFILE" "$LOG" "staged file named"
    a_grep "$1" "$LOG" "fired-rule message"
}

# Shared assertions for a WARN case: exit 0 (non-blocking), WARN severity
# named, and no FAIL anywhere (a WARN that leaked severity would exit 1
# anyway, but the needle proves it against future output-format drift).
assert_warn_case() {
    a_rc 0 "$CHECK_RC" "check exits 0 on WARN"
    a_grep "WARN" "$LOG" "WARN severity line"
    a_not_grep "FAIL" "$LOG" "no FAIL severity in WARN case"
}

# Shared assertions for a PASS case: exit 0, per-file pass message, no
# WARN and no FAIL (a silent pass -- no output at all -- fails the needle).
assert_pass_case() {
    a_rc 0 "$CHECK_RC" "check exits 0 on PASS"
    a_grep "no hour-2 exposure" "$LOG" "per-file PASS message"
    a_not_grep "WARN" "$LOG" "no WARN in PASS case"
    a_not_grep "FAIL" "$LOG" "no FAIL in PASS case"
}

echo "=== cronjob-schedule-check behavior tests ==="
echo ""

# --- Case 1: canonical ET dead-hour schedule FAILs ------------------------------

begin_case "ET '0 2 * * *' FAILs with the spring-forward message"
mkfixture "0 2 * * *" "America/New_York" "test-backup"
run_check
assert_fail_case "02:xx America/New_York"
a_grep "Move out of hour 2" "$LOG" "remediation hint"
end_case

# --- Case 2: ET schedule outside hour 2 PASSes ----------------------------------

begin_case "ET '15 1 * * *' PASSes (hour 1 is outside the dead hour)"
mkfixture "15 1 * * *" "America/New_York" "test-backup"
run_check
assert_pass_case
end_case

# --- Case 3: full-coverage hourly ET schedule WARNs only ------------------------

begin_case "ET '0 * * * *' hourly WARNs but exits 0 (skipped fire is immaterial)"
mkfixture "0 * * * *" "America/New_York" "test-hourly"
run_check
assert_warn_case "accepted for hourly jobs"
end_case

# --- Case 4: absent timeZone at hour 2 WARNs only -------------------------------

begin_case "'30 2 * * *' with no timeZone WARNs (02:xx UTC intent flag), exits 0"
mkfixture "30 2 * * *" "" "test-utc"
run_check
assert_warn_case "no spec.timeZone"
end_case

# --- Case 5: step hours that skip 2 PASS ---------------------------------------

begin_case "ET '0 */12 * * *' PASSes (hours 0,12 -- no hour-2 exposure)"
mkfixture "0 */12 * * *" "America/New_York" "test-step"
run_check
assert_pass_case
end_case

# --- Case 5b: stepped single-number token covering hour 2 FAILs -----------------

# robfig/cron v3 (Kubernetes' parser) reads N/step as the OPEN range
# N-max/step, not the single hour N: "0/2" fires at 0,2,...,22 and must
# trip the dead-hour FAIL. This used to expand to {0} and silently pass
# (PR 92 review).
begin_case "ET '0 0/2 * * *' FAILs (stepped token 0/2 = range 0-22/2 covers hour 2)"
mkfixture "0 0/2 * * *" "America/New_York" "test-stepped-includes"
run_check
assert_fail_case "02:xx America/New_York"
end_case

# --- Case 5c: stepped single-number token skipping hour 2 PASSes ---------------

begin_case "ET '0 1/2 * * *' PASSes (stepped token 1/2 = hours 1,3,...,23 skips 2)"
mkfixture "0 1/2 * * *" "America/New_York" "test-stepped-skips"
run_check
assert_pass_case
end_case

# --- Case 6: comma list including 2 FAILs --------------------------------------

begin_case "ET '0 1,2,3 * * *' FAILs (comma list covers hour 2)"
mkfixture "0 1,2,3 * * *" "America/New_York" "test-comma"
run_check
assert_fail_case "02:xx America/New_York"
end_case

# --- Case 7: forward range including 2 FAILs -----------------------------------

begin_case "ET '0 1-5 * * *' FAILs (range covers hour 2)"
mkfixture "0 1-5 * * *" "America/New_York" "test-range"
run_check
assert_fail_case "02:xx America/New_York"
end_case

# --- Case 8: wraparound range including 2 FAILs ---------------------------------

begin_case "ET '0 22-2 * * *' FAILs (cron wraparound 22,23,0,1,2 covers hour 2)"
mkfixture "0 22-2 * * *" "America/New_York" "test-wrap"
run_check
assert_fail_case "02:xx America/New_York"
end_case

# --- Case 9: US/Eastern IANA link treated as an ET alias ------------------------

begin_case "'US/Eastern' alias at hour 2 FAILs exactly like America/New_York"
mkfixture "0 2 * * *" "US/Eastern" "test-alias"
run_check
assert_fail_case "US/Eastern"
end_case

# --- Case 10: unparseable schedules WARN, never silently pass -------------------

begin_case "unparseable schedules (bad hour token, wrong field count) WARN with 'not checked'"
for bad in "0 foo * * *" "0 2 * *"; do
    mkfixture "$bad" "America/New_York" "test-unparseable"
    run_check
    a_rc 0 "$CHECK_RC" "schedule '$bad' is non-blocking"
    a_grep "WARN" "$LOG" "schedule '$bad'"
    a_grep "not checked" "$LOG" "schedule '$bad'"
    a_not_grep "FAIL" "$LOG" "schedule '$bad'"
done
end_case

# --- Case 10b: out-of-range hour values WARN, never silently pass --------------

# Hour values above 23 are invalid cron and robfig/cron v3 (Kubernetes'
# parser) rejects them, but expand_hours used to accept them silently:
# bare "24" collapsed to hour 0 via the final `h % 24`, stepped "24/1"
# expanded to the EMPTY set (range(24, 24, 1)), and range "0-24" wrapped
# 24 back into hour 0 — all three then PASSED "no hour-2 exposure"
# without ever being flagged (PR 92 review, finding R1). Each must take
# the documented unparseable path: exit 0 (non-blocking) with the
# "not checked" WARN, and NEVER a silent pass. The "no hour-2 exposure"
# inverse needle is the regression pin — it is exactly what the old bug
# printed.
begin_case "out-of-range hours (24, 24/1, 0-24) WARN 'not checked', never silently pass"
for bad in "0 24 * * *" "0 24/1 * * *" "0 0-24 * * *"; do
    mkfixture "$bad" "America/New_York" "test-out-of-range"
    run_check
    a_rc 0 "$CHECK_RC" "schedule '$bad' is non-blocking"
    a_grep "WARN" "$LOG" "schedule '$bad'"
    a_grep "not checked" "$LOG" "schedule '$bad'"
    a_not_grep "FAIL" "$LOG" "schedule '$bad'"
    a_not_grep "no hour-2 exposure" "$LOG" "schedule '$bad' (silent pass)"
done
end_case

# --- Case 11: fleet scan is scoped to the fixture's apps/ tree -------------------

# Isolation proof: a BAD untracked CronJob under <fixture>/apps/bad/ (never
# git-added) must fail the check through the fleet-scan branch (working
# tree, not index), with the FAIL naming the fixture-relative apps path. If
# the script ever resolved REPO_ROOT to the real repo, this path could not
# appear and the case would fail. The staged trigger file itself is clean
# (hour 3).
begin_case "fleet scan FAILs on an untracked apps/ CronJob beside a clean staged file"
mkfixture "0 3 * * *" "America/New_York" "test-clean-trigger"
mkdir -p "$FIX/apps/bad"
{
    echo "apiVersion: batch/v1"
    echo "kind: CronJob"
    echo "metadata:"
    echo "  name: fleet-dead-hour"
    echo "spec:"
    echo "  schedule: \"0 2 * * *\""
    echo "  timeZone: \"America/New_York\""
    echo "  jobTemplate:"
    echo "    spec:"
    echo "      template:"
    echo "        spec:"
    echo "          containers:"
    echo "            - name: backup"
    echo "              image: postgres:18.3"
} > "$FIX/apps/bad/cronjob-bad.yaml"
run_check
a_rc 1 "$CHECK_RC" "fleet-scan branch"
a_grep "FAIL" "$LOG" "fleet-scan branch"
a_grep "apps/bad/cronjob-bad.yaml" "$LOG" "fixture fleet file named"
a_grep "fleet-dead-hour" "$LOG" "fixture CronJob name named"
end_case

# --- Case 12: clean fleet + clean staged file PASSes end to end ------------------

begin_case "clean staged CronJob plus clean fixture fleet PASSes with zero findings"
mkfixture "15 1 * * *" "America/New_York" "test-clean"
mkdir -p "$FIX/apps/ok"
{
    echo "apiVersion: batch/v1"
    echo "kind: CronJob"
    echo "metadata:"
    echo "  name: fleet-clean"
    echo "spec:"
    echo "  schedule: \"40 1 * * *\""
    echo "  timeZone: \"America/New_York\""
    echo "  jobTemplate:"
    echo "    spec:"
    echo "      template:"
    echo "        spec:"
    echo "          containers:"
    echo "            - name: backup"
    echo "              image: postgres:18.3"
} > "$FIX/apps/ok/cronjob-ok.yaml"
run_check
a_rc 0 "$CHECK_RC" "clean fleet run"
a_grep "PASS: no CronJob/Backup fires inside" "$LOG" "final PASS summary"
a_not_grep "WARN" "$LOG" "no WARN in clean run"
a_not_grep "FAIL" "$LOG" "no FAIL in clean run"
end_case

# --- Case 13: quoted kind form caught by the staged prefilter -------------------

# `kind: "CronJob"` is valid YAML; the prefilter used to grep the bare
# literal only, so a quoted manifest was never checked at all (PR 92
# review). Both filters now match quoted and bare forms.
begin_case "quoted kind (kind: \"CronJob\") at ET hour 2 FAILs via the staged prefilter"
mkfixture "0 2 * * *" "America/New_York" "test-quoted-kind" '"CronJob"'
run_check
assert_fail_case "02:xx America/New_York"
end_case

# --- Case 14: quoted kind form caught by the fleet scan -------------------------

# Same gap on the fleet side: the scan used the same bare literal, so a
# quoted-kind apps/ CronJob escaped the fleet invariant too (PR 92 review).
begin_case "quoted kind in an untracked apps/ CronJob FAILs via the fleet scan"
mkfixture "0 3 * * *" "America/New_York" "test-clean-trigger-quoted"
mkdir -p "$FIX/apps/bad"
{
    echo "apiVersion: batch/v1"
    echo "kind: \"CronJob\""
    echo "metadata:"
    echo "  name: fleet-quoted-dead-hour"
    echo "spec:"
    echo "  schedule: \"0 2 * * *\""
    echo "  timeZone: \"America/New_York\""
    echo "  jobTemplate:"
    echo "    spec:"
    echo "      template:"
    echo "        spec:"
    echo "          containers:"
    echo "            - name: backup"
    echo "              image: postgres:18.3"
} > "$FIX/apps/bad/cronjob-bad.yaml"
run_check
a_rc 1 "$CHECK_RC" "fleet-scan branch (quoted kind)"
a_grep "FAIL" "$LOG" "fleet-scan branch (quoted kind)"
a_grep "apps/bad/cronjob-bad.yaml" "$LOG" "fixture fleet file named"
a_grep "fleet-quoted-dead-hour" "$LOG" "fixture CronJob name named"
end_case

# --- Cases 15-18: Backup CR shape (nested spec.schedule.cron) --------------------

# A scheduled mariadb-operator Backup reconciles into a CronJob with
# timeZone plumbed through (KTD7), so the identical FAIL/WARN/PASS matrix
# must hold when the schedule is read from the NESTED spec.schedule.cron
# path. Cases 15-18 replay the core CronJob matrix (cases 1-4) against
# that shape via mkbackup; the message templates are shared, so the fired
# -rule needles are identical too.

begin_case "Backup '0 2 * * *' ET FAILs via the nested spec.schedule.cron read"
mkbackup "0 2 * * *" "America/New_York" "backup-dead-hour"
run_check
assert_fail_case "02:xx America/New_York"
a_grep "Move out of hour 2" "$LOG" "remediation hint"
a_grep "Backup/backup-dead-hour" "$LOG" "Backup kind named in message"
end_case

begin_case "Backup '15 1 * * *' ET PASSes (hour 1, nested cron path)"
mkbackup "15 1 * * *" "America/New_York" "backup-healthy"
run_check
assert_pass_case
end_case

begin_case "Backup '0 * * * *' hourly ET WARNs but exits 0"
mkbackup "0 * * * *" "America/New_York" "backup-hourly"
run_check
assert_warn_case "accepted for hourly jobs"
end_case

begin_case "Backup '30 2 * * *' with no timeZone WARNs (nested shape, absent tz)"
mkbackup "30 2 * * *" "" "backup-utc"
run_check
assert_warn_case "no spec.timeZone"
end_case

# --- Case 19: staged-content trigger selects Backup, ignores other YAML --------

# Two fixtures, two directions. (a) A staged dead-hour Backup must FAIL --
# proof the staged prefilter now selects `kind: Backup` and the nested
# cron read path catches it. (b) A staged YAML file of an unrelated kind
# (ConfigMap) must NOT trigger the check at all: the run exits early with
# the no-manifests PASS, and an untracked dead-hour Backup planted under
# apps/bad/ stays unscanned -- if the early exit ever regressed into a
# fleet scan, that planted CR would FAIL the run.
begin_case "staged Backup triggers the check; staged unrelated YAML does not"
mkbackup "0 2 * * *" "America/New_York" "backup-trigger"
run_check
assert_fail_case "02:xx America/New_York"

FIXN=$((FIXN + 1))
FIX="$WORK/fx$FIXN"
FIXFILE=configmap-unrelated.yaml
mkdir -p "$FIX/apps/bad" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
{
    echo "apiVersion: v1"
    echo "kind: ConfigMap"
    echo "metadata:"
    echo "  name: unrelated-config"
    echo "data:"
    echo "  key: value"
} > "$FIX/$FIXFILE"
{
    echo "apiVersion: k8s.mariadb.com/v1alpha1"
    echo "kind: Backup"
    echo "metadata:"
    echo "  name: fleet-backup-dead-hour"
    echo "spec:"
    echo "  schedule:"
    echo "    cron: \"0 2 * * *\""
    echo "  timeZone: \"America/New_York\""
} > "$FIX/apps/bad/backup-bad.yaml"
git -C "$FIX" add "$FIXFILE"
run_check
a_rc 0 "$CHECK_RC" "unrelated staged YAML is non-blocking"
a_grep "PASS: no CronJob/Backup manifests in this change" "$LOG" "early-exit PASS"
a_not_grep "FAIL" "$LOG" "untracked apps/ Backup not fleet-scanned"
end_case

# --- Case 20: extra whitespace after `kind:` caught (PR 95 finding 1) -------------

# YAML allows ANY amount of whitespace after a mapping colon: `kind:  Backup`
# with two spaces is valid and semantically identical to one space. Both
# selector regexes (staged prefilter and fleet scan) used to match exactly ONE
# literal space, so a two-space manifest bypassed the prefilter AND the fleet
# scan -- the check printed its no-manifests PASS without validating anything
# (PR 95 review, finding 1). Two fixture directions, mirroring cases 13/14:
# (a) a staged two-space Backup exercises the STAGED prefilter regex; (b) an
# untracked apps/ two-space Backup beside a clean staged CronJob exercises the
# FLEET-scan regex -- each regex is proven independently, so a future fix to
# one line cannot hide a regression in the other.
begin_case "two-space kind (kind:  Backup) caught by BOTH filters (staged + fleet)"
mkbackup "0 2 * * *" "America/New_York" "backup-two-space-kind" 'kind:  Backup'
run_check
assert_fail_case "02:xx America/New_York"
a_grep "Backup/backup-two-space-kind" "$LOG" "Backup kind named in message"

FIXN=$((FIXN + 1))
FIX="$WORK/fx$FIXN"
FIXFILE=cronjob-clean-trigger.yaml
mkdir -p "$FIX/apps/bad" || die "cannot create fixture dir $FIX"
git -C "$FIX" init -q 2>/dev/null || die "git init failed in $FIX"
{
    echo "apiVersion: batch/v1"
    echo "kind: CronJob"
    echo "metadata:"
    echo "  name: fleet-clean-trigger"
    echo "spec:"
    echo "  schedule: \"0 3 * * *\""
    echo "  timeZone: \"America/New_York\""
    echo "  jobTemplate:"
    echo "    spec:"
    echo "      template:"
    echo "        spec:"
    echo "          containers:"
    echo "            - name: backup"
    echo "              image: postgres:18.3"
} > "$FIX/$FIXFILE"
{
    echo "apiVersion: k8s.mariadb.com/v1alpha1"
    echo "kind:  Backup"
    echo "metadata:"
    echo "  name: fleet-two-space-dead-hour"
    echo "spec:"
    echo "  schedule:"
    echo "    cron: \"0 2 * * *\""
    echo "  timeZone: \"America/New_York\""
} > "$FIX/apps/bad/backup-bad.yaml"
git -C "$FIX" add "$FIXFILE"
run_check
a_rc 1 "$CHECK_RC" "fleet-scan branch (two-space kind)"
a_grep "FAIL" "$LOG" "fleet-scan branch (two-space kind)"
a_grep "apps/bad/backup-bad.yaml" "$LOG" "fixture fleet file named"
a_grep "fleet-two-space-dead-hour" "$LOG" "fixture Backup name named"
end_case

# --- Summary ------------------------------------------------------------------

echo ""
if [ "$FAIL" -eq 0 ]; then
    echo "=== PASS: all $PASS cases passed ==="
    exit 0
fi
echo "=== FAIL: $FAIL of $((PASS + FAIL)) cases failed ==="
exit 1
