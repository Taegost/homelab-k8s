#!/usr/bin/env bash
# Verify no CronJob (or scheduled Backup CR) is scheduled inside the DST
# spring-forward dead hour.
#
# WHY HOUR 2 ET IS A DEAD HOUR:
# On the spring-forward night (second Sunday in March in the US), local
# clock time jumps 02:00:00 -> 03:00:00, so 02:00–02:59 America/New_York
# DOES NOT EXIST once a year. Kubernetes cron evaluation with spec.timeZone
# silently skips a fire whose local time never occurs — no error, no Event,
# no failed job anywhere. A nightly job pinned to hour 2 ET therefore loses
# one night every year with zero surfacing (PR 92 review, finding T15).
# Fix for any flagged job: move the schedule out of hour 2 entirely (e.g.
# 1:40, 3:00) — minute offsets within hour 2 do not help, the whole
# 02:00–02:59 range vanishes.
#
# WHY Backup CRs ARE COVERED:
# A scheduled mariadb-operator Backup (k8s.mariadb.com/v1alpha1) is
# reconciled by the operator into a Kubernetes CronJob, with spec.timeZone
# plumbed through — so a Backup scheduled 02:00–02:59 ET is skipped
# silently once a year exactly like a hand-written CronJob. The Backup
# schedule lives at the NESTED path spec.schedule.cron (spec.schedule is a
# dict there, not a string); both shapes are read below and get identical
# FAIL/WARN rules.
#
# SCOPING DECISIONS:
#   - Enforcement targets America/New_York only (US/Eastern, its IANA
#     link, is accepted as an alias). The repo fleet convention is ET;
#     other timezones' own DST dead hours are out of scope for this check.
#   - A full-coverage hour field (`*`, `*/1`, `0-23`) is a true hourly
#     job: losing the nonexistent 2 AM fire changes nothing material, so
#     that case is a WARN, not a FAIL.
#   - An absent spec.timeZone is a WARN when the hour field includes 2:
#     the job fires at 02:xx UTC, which is harmless for DST but almost
#     never what an operator writing "2 AM" meant — flagged for intent.
#   - The fleet scan covers apps/ (every deployed CronJob and Backup CR
#     lives there). archived/ holds removed reference configs and docs/
#     holds embedded YAML examples — neither is deployed, so neither is
#     scanned.
#
# INPUT HANDLING (mirrors smb-iocharset-check.sh):
#   Fires when a STAGED .yaml/.yml contains `kind: CronJob` or
#   `kind: Backup` (bare or quoted, with any whitespace after the
#   colon — see the prefilter below) — selection is by index content
#   (`git show ":<path>"`), so file naming cannot bypass it. Once
#   triggered, it scans the ENTIRE CronJob/Backup fleet in
#   apps/ from the working tree (not just staged files — the dead-hour
#   rule is a fleet invariant), plus the staged files themselves via the
#   index.
# Usage: ./cronjob-schedule-check.sh
set -euo pipefail

echo "=== CronJob Schedule Check ==="

REPO_ROOT=$(git rev-parse --show-toplevel)

# The schedule/hour-set logic lives in ONE python program written to a
# temp file, shared by the staged-content branch and the fleet branch
# below. A copy-pasted second copy would drift; this cannot.
CHECKER=$(mktemp /tmp/cronjob-schedule-check.XXXXXX.py)
trap 'rm -f "$CHECKER"' EXIT
cat > "$CHECKER" <<'PYEOF'
import sys, yaml

ET_ALIASES = {'America/New_York', 'US/Eastern'}
ALL_HOURS = set(range(24))

def expand_hours(field):
    # Expand a cron HOUR field into a concrete hour set. Supported: '*',
    # '*/n', 'a', 'a/n', 'a-b' (with cron-style wrap-around), 'a-b/n', and
    # any comma list of those. 'a/n' is an OPEN range, not the single hour
    # 'a': robfig/cron v3 (Kubernetes' parser) reads N/step as N-max/step,
    # so '0/2' fires at 0,2,...,22. Hour values — bare/stepped single
    # numbers AND both range endpoints — must be within 0-23 (robfig
    # rejects anything else): without this check "24" silently collapsed
    # to hour 0 via the h % 24 below, "24/1" expanded to the empty set
    # (range(24, 24, 1)), and "0-24" wrapped 24 back into hour 0 — all
    # then PASSED "no hour-2 exposure" instead of being flagged (PR 92
    # review, finding R1). Raises ValueError on anything unparseable
    # (step 0, out-of-range hour, name token, empty list element) so the
    # caller can WARN instead of silently passing an unknown field.
    hours = set()
    for tok in field.split(','):
        tok = tok.strip()
        if not tok:
            raise ValueError('empty list element')
        step = 1
        stepped = False
        if '/' in tok:
            tok, _, s = tok.partition('/')
            step = int(s)
            stepped = True
            if step <= 0:
                raise ValueError('step must be positive')
        if tok == '*':
            rng = range(0, 24, step)
        elif '-' in tok:
            a, b = tok.split('-', 1)
            a, b = int(a), int(b)
            if not (0 <= a <= 23 and 0 <= b <= 23):
                raise ValueError('range endpoint outside 0-23')
            if a <= b:
                rng = list(range(a, b + 1))[::step]
            else:
                # Cron ranges may wrap: 22-2 means 22,23,0,1,2
                rng = (list(range(a, 24)) + list(range(0, b + 1)))[::step]
        else:
            n = int(tok)
            if not (0 <= n <= 23):
                raise ValueError('hour outside 0-23')
            # Single number. A step makes it open-ended: robfig/cron v3
            # (which Kubernetes uses) parses "N/step" as the range
            # N-max/step, so "0/2" fires at 0,2,4,...,22 and CAN hit the
            # dead hour — only a bare "5" is exactly {5}.
            rng = range(n, 24, step) if stepped else [n]
        for h in rng:
            hours.add(h % 24)
    return hours

def check_schedule(doc):
    # Two resource shapes share the identical rule set below:
    #   kind: CronJob -> spec.schedule (string) + spec.timeZone
    #   kind: Backup  -> spec.schedule.cron (nested; mariadb-operator
    #                    reconciles it into a CronJob with the timeZone
    #                    plumbed through, so the dead-hour skip applies
    #                    identically)
    kind = doc.get('kind', 'unknown')
    name = doc.get('metadata', {}).get('name', 'unknown')
    label = f'{kind}/{name}'
    spec = doc.get('spec') or {}
    if kind == 'Backup':
        sched_spec = spec.get('schedule')
        schedule = sched_spec.get('cron') if isinstance(sched_spec, dict) else None
    else:
        schedule = spec.get('schedule')
    tz = spec.get('timeZone')
    tz = tz.strip() if isinstance(tz, str) and tz.strip() else None

    if not schedule or not isinstance(schedule, str):
        return 'WARN', f'{label}: no schedule set — nothing to check'

    if schedule.startswith('@'):
        # Kubernetes @-descriptors, expanded to their equivalent hour set:
        # @hourly == bare '*' hour; the rest all fire at hour 0.
        if schedule == '@hourly':
            hours = set(ALL_HOURS)
        elif schedule in ('@daily', '@midnight', '@weekly', '@monthly',
                          '@yearly', '@annually'):
            hours = {0}
        else:
            return 'WARN', f'{label}: unparseable schedule "{schedule}" — not checked'
    else:
        fields = schedule.split()
        if len(fields) != 5:
            return 'WARN', f'{label}: schedule "{schedule}" is not 5-field crontab — not checked'
        try:
            hours = expand_hours(fields[1])
        except ValueError:
            return 'WARN', f'{label}: unparseable hour field in "{schedule}" — not checked'

    if tz is None:
        if 2 in hours:
            return 'WARN', (f'{label}: "{schedule}" fires at 02:xx UTC '
                            f'(no spec.timeZone — schedule is UTC, not ET; confirm that is intended)')
        return 'PASS', f'{label}: "{schedule}" no hour-2 exposure'

    if hours == ALL_HOURS:
        # True hourly job: the skipped nonexistent-2AM fire costs nothing.
        if tz in ET_ALIASES:
            return 'WARN', (f'{label}: "{schedule}" runs every hour {tz} — the '
                            f'02:00–02:59 spring-forward fire is skipped once a year (accepted for hourly jobs)')
        return 'PASS', f'{label}: "{schedule}" hourly in {tz} — no ET dead-hour exposure'

    if 2 in hours:
        if tz in ET_ALIASES:
            return 'FAIL', (f'{label}: schedule "{schedule}" fires at 02:xx {tz} — '
                            f'02:00–02:59 does not exist on the spring-forward night and Kubernetes '
                            f'silently skips the job (no error anywhere). Move out of hour 2 entirely '
                            f'(minute offsets inside hour 2 do not help)')
        return 'PASS', f'{label}: "{schedule}" hour-2 fires in {tz} — outside the ET dead hour'

    return 'PASS', f'{label}: "{schedule}" no hour-2 exposure'

with open(sys.argv[1]) as fh:
    raw = list(yaml.safe_load_all(fh))

# Flatten kind: List bundles first — same reason smb-iocharset-check.sh
# flattens. Empty docs (blank YAML segments) are dropped.
docs = []
for doc in raw:
    if not doc:
        continue
    if doc.get('kind') == 'List':
        docs.extend(item for item in (doc.get('items') or []) if item)
    else:
        docs.append(doc)

statuses = [check_schedule(doc) for doc in docs
            if doc.get('kind') in ('CronJob', 'Backup')]

if not statuses:
    print('    PASS: no CronJob/Backup resources in this file')
    sys.exit(0)

# rc 1 only on FAIL. WARN exits 0 (non-blocking), as does PASS — but a
# python traceback (invalid YAML, unreadable file) exits nonzero, so the
# check can never report PASS for work it did not run.
if any(s == 'FAIL' for s, _ in statuses):
    for s, msg in statuses:
        print(f'    {msg}')
    sys.exit(1)

for s, msg in statuses:
    print(f'    WARN: {msg}' if s == 'WARN' else f'    {msg}')
sys.exit(0)
PYEOF

# Prefilter: any staged YAML mentioning `kind: CronJob` or `kind: Backup`
# — bare or quoted, with ANY amount of whitespace after the colon. YAML
# allows `kind: "CronJob"` (or single-quoted), and `kind:  Backup` with
# two spaces is the same mapping as one space (PR 95 review: the
# single-space literal let the two-space form bypass BOTH filters — the
# check printed its no-manifests PASS without validating anything).
# Grepping only the bare literal had already let a quoted manifest skip
# the check entirely, and the fleet scan below is no backstop for that
# (it grepped the same literal). Both filters therefore match all of
# these forms, for both kinds. Reads INDEX content via
# `git show ":<path>"`, so selection cannot be bypassed by filename or
# affected by unstaged working-tree edits.
#
# Paths are NUL-delimited (`-z` + `grep -z`) and held in a bash array, for
# the same non-ASCII-filename reason smb-iocharset-check.sh documents.
files=()
while IFS= read -r -d '' f; do
  # grep -E, NOT -q: -q exits on first match and closes the pipe early, so
  # git show takes SIGPIPE on large blobs — under pipefail that reads as a
  # pipeline failure and the matched file is dropped. Over-matching is
  # harmless: this only decides whether to run the python checker, which
  # prints "no CronJob/Backup resources" for a file without any.
  if git show ":$f" 2>/dev/null | grep -E $'kind:[[:space:]]*["\']?(CronJob|Backup)["\']?' >/dev/null; then
    files+=("$f")
  fi
done < <(git diff --cached --name-only -z --diff-filter=ACMR | grep -zE '\.(yaml|yml)$' || true)

if [ ${#files[@]} -eq 0 ]; then
  echo "PASS: no CronJob/Backup manifests in this change"
  exit 0
fi

# Fleet scan candidates: every apps/ file whose working-tree content
# contains `kind: CronJob` or `kind: Backup`, bare or quoted, with any
# whitespace after the colon — same reason as the staged prefilter: a
# quoted or extra-spaced manifest must not escape the fleet invariant
# either, and Backup CRs reconcile into CronJobs (see header) so they sit
# under the identical invariant. (Array keeps the historical `crons` name.)
# -I skips binary; -Z keeps NUL-delimited paths.
# grep prints absolute paths here; normalized to repo-relative so display
# and the dedup key match the staged prefilter list.
# Restricted to apps/ — see SCOPING DECISIONS above.
crons=()
while IFS= read -r -d '' f; do
  crons+=("${f#"$REPO_ROOT"/}")
done < <(grep -rIlZ --include='*.yaml' --include='*.yml' -E $'kind:[[:space:]]*["\']?(CronJob|Backup)["\']?' "$REPO_ROOT/apps" 2>/dev/null || true)

failures=0

# Materialize each staged file's index content once, so both branches run
# the same CHECKER with the same file-path interface.
BLOB=$(mktemp /tmp/cronjob-schedule-check.XXXXXX.yaml)

# Process the staged prefilter files first (index content — validates what
# will actually be committed, wherever the file lives), then the apps/
# fleet (working tree — the deployed state). Deduped by path: a staged
# apps/ CronJob would otherwise be checked twice.
declare -A seen

for f in "${files[@]}"; do
  seen["$f"]=1
  echo "  $f (staged)"
  if ! git show ":$f" > "$BLOB" 2>/dev/null; then
    echo "    FAIL: unreadable staged content for $f"
    failures=$((failures + 1))
    continue
  fi
  rc=0
  result=$(python3 "$CHECKER" "$BLOB" 2>&1) || rc=$?
  echo "$result"
  if [ "$rc" -ne 0 ]; then
    failures=$((failures + 1))
  fi
done

for f in "${crons[@]}"; do
  [ -n "${seen["$f"]:-}" ] && continue
  seen["$f"]=1
  echo "  $f"
  rc=0
  # Paths are repo-relative for display; python gets the absolute path so
  # the script still works when invoked from a subdirectory.
  result=$(python3 "$CHECKER" "$REPO_ROOT/$f" 2>&1) || rc=$?
  echo "$result"
  if [ "$rc" -ne 0 ]; then
    failures=$((failures + 1))
  fi
done

rm -f "$BLOB"

if [ "$failures" -gt 0 ]; then
  echo ""
  echo "FAIL: $failures CronJob/Backup file(s) scheduled inside the 02:00–02:59 ET DST dead hour"
  exit 1
fi

echo ""
echo "PASS: no CronJob/Backup fires inside the 02:00–02:59 ET DST dead hour"
