---
title: "POSIX shell numeric guards must reject leading-zero values"
module: "postgres backup CronJobs (apps/postgres db-backup-script)"
date: 2026-12-04
problem_type: logic_error
component: background_job
severity: high
track: bug
symptoms:
  - "MAX_BACKUPS literal \"0\" was rejected by the guard, but leading-zero forms \"00\", \"010\", \"08\" passed validation"
  - "With \"00\": dump written and verified, then the prune deleted EVERY dump including tonight's — green job, retained=0, zero recovery points, no error anywhere"
  - "With \"010\": silently wrong retention (kept 8 when 10 was set — octal); with \"08\"/\"09\": cryptic dash 'Illegal number' abort that also deleted the finished dump via the EXIT trap"
root_cause: missing_validation
resolution_type: code_fix
related_components:
  - database
  - tooling
tags:
  - posix
  - shell
  - dash
  - arithmetic
  - octal
  - env-validation
  - backup-retention
  - pg-dump
---

# POSIX shell numeric guards must reject leading-zero values

## Problem

The `MAX_BACKUPS` numeric-validation guard in the shared CNPG nightly pg_dump backup script (`apps/postgres/configmap-db-backup-script.yaml`, `db-backup.sh`, used by all 10 backup CronJobs) rejected the literal value `0` but silently accepted leading-zero values (`00`, `010`, `08`). POSIX shell arithmetic reinterprets leading-zero integer literals as octal, so a zero-padded `MAX_BACKUPS` corrupted the prune computation `tail -n +"$((MAX_BACKUPS + 1))"` in one of three silent or cryptic ways — for `00`, degenerating retention into "delete the entire dump list, tonight's dump included, every night", while the job stayed green. The guard's stated purpose (a positive integer, no exceptions) was defeated by values its own pattern waved through.

Verified under dash on this machine:

- `$((00 + 1))` → `1` (so the prune became `tail -n +1`, the whole list)
- `$((010 + 1))` → `9` (octal `10` = decimal 8; operator asked for 10, got 8)
- `$((09 + 1))` → `dash: 1: Illegal number: 09` (invalid octal digit aborts the shell)

## Symptoms

- **With `00`/`000`-style values (the worst class): nothing fails at all.** The dump is written, passes the size check, then the prune (`tail -n +1` → `xargs -0 -r rm -f`) deletes **every** dump in the folder including tonight's, and the job exits green printing `Backup OK: db=... retained=0`. Steady state: a nightly green job, zero recovery points, no error anywhere. For a backup system this is total silent loss of backup history — the retention knob failing in the most destructive direction possible.
- **With valid-octal zero-padded values (`010`): retention is silently wrong.** `$((010 + 1))` is 9, so the prune keeps 8 dumps when the operator set 10. No error, no log; the success line even reports the wrong `retained=8` as if it were correct.
- **With invalid-octal zero-padded values (`08`, `09`): a cryptic red job.** dash aborts at the prune line with `Illegal number: 09`; the `EXIT` trap then deletes the fully written, verified dump. Every night: a complete successful dump, discarded, with an error message pointing at shell arithmetic rather than configuration.
- **`set -eu` does not help.** The corrupted prune pipeline still exits 0 (its status comes from `xargs`), so `set -e` never fires on the `00` and `010` paths.
- **No symptom routes back to the guard.** `pg_dump`, credentials, replica connectivity, and size verification are all healthy; only the last three lines of the script misbehave.

## What Didn't Work

- **Visual code review passed.** The guard existed, rejected empty strings, non-numerics, and literal `0` — it looked airtight. The hole was only visible under adversarial review with degenerate inputs (`00`, `010`) plus the knowledge that POSIX arithmetic treats leading zeros as octal. "Is there a guard?" is the wrong review question; "what does the guard do with `00`?" is the right one.
- **Rejecting literal `0` was structurally insufficient.** Zero is reachable through infinitely many spellings (`00`, `000`, `00...0`). Any guard that enumerates bad values instead of rejecting the whole bad *class* can be bypassed by one unenumerated spelling.
- **The bash remedy is unavailable here.** bash's `$((10#$v))` base-forcing fix does not exist in POSIX sh/dash — and this script must run under `sh` (ConfigMap volumes mount at mode 0644, so the CronJobs invoke `sh /scripts/db-backup.sh`). The familiar Stack Overflow fix for this exact octal problem simply cannot be applied, which is why the fix had to land in the validation guard instead of the arithmetic.
- **Relying on downstream failure detection was impossible by construction.** The whole failure mode is silent: nothing errors, nothing logs, `set -e` is satisfied. Only an end-to-end retention assertion (see Prevention) would have surfaced it.

## Solution

One pattern token in the `case` guard: `0)` → `0*`. The guard now rejects the entire leading-zero class outright, before any arithmetic ever sees the value (commit `1372856` on `pg_backups`; bug introduced in `f3f33af`; the guard's inline comment was corrected to state the true failure direction — total deletion, not infinite retention — in the same branch).

Before:

```sh
case "$MAX_BACKUPS" in
    ''|*[!0-9]*|0)
        echo "ERROR: MAX_BACKUPS must be a positive integer (got: '$MAX_BACKUPS')." >&2
        exit 1
        ;;
esac
```

After (as committed at `apps/postgres/configmap-db-backup-script.yaml`):

```sh
# Retention must be a positive integer with no leading zeros. Zero in
# any spelling (0, 00, 010...) corrupts the prune arithmetic below:
# dash reads leading-zero literals as octal, so $((00 + 1)) is 1 and
# the prune's `tail -n +1` feeds EVERY dump -- tonight's included -- to
# rm: a green job that silently deletes the entire backup history
# (retained=0). Fail the config loudly instead.
case "$MAX_BACKUPS" in
    ''|*[!0-9]*|0*)
        echo "ERROR: MAX_BACKUPS must be a positive integer (got: '$MAX_BACKUPS')." >&2
        exit 1
        ;;
esac
```

Placement details that make the fix complete:

- The default `${MAX_BACKUPS:-14}` runs **before** the guard, and `${VAR:-default}` treats unset and empty identically — so a CronJob setting `MAX_BACKUPS: ""` gets 14 and never reaches the guard. The `''` alternative remains as defense-in-depth.
- The guard sits before the only arithmetic consumer, the prune line `tail -n +"$((MAX_BACKUPS + 1))"`.
- No canonicalization is attempted (`sed 's/^0*//'` was considered and rejected — see Why This Works).

The same guard pattern now also validates `MIN_DUMP_BYTES` — the script's other operator-supplied number — in the same file, with the identical `''|*[!0-9]*|0*` rejection. Same class-based reasoning, different failure mode behind it: a non-numeric or zero/leading-zero floor makes the `[ "$FILE_SIZE" -lt "$MIN_DUMP_BYTES" ]` size test error *inside an `if`-condition*, where `set -e` does not fire — the floor would silently pass every dump and the job stays green. Fail the config loudly instead (verified under dash; see the script's inline comment).

Verified guard matrix under dash (literal patterns, this repo's script logic):

| Input | Old guard `''|*[!0-9]*|0)` | New guard `''|*[!0-9]*|0*)` | Old-guard consequence |
|---|---|---|---|
| `5`, `10` | accept | accept | correct |
| `0` | REJECT | REJECT | correct (the only case the old guard caught) |
| `00` | accept | REJECT | prune became `tail -n +1` → deleted **all** dumps incl. tonight's, green job, `retained=0` |
| `010` | accept | REJECT | octal 10 = 8 → silently kept 8, not 10 |
| `08`/`09` | accept | REJECT | dash `Illegal number` → abort, trap deleted the finished dump |
| `abc`, `''` | REJECT | REJECT | correct (`''` unreachable in practice — defaulted to 14 upstream) |

## Why This Works

The guard validates the *string*, and the string has two consumers with different semantics: the `case` glob (where `00` is just digits) and `$((...))` (where `00` is octal). The old guard only constrained the glob's view; the fix rejects exactly the class of strings whose glob reading and arithmetic reading diverge.

Key property: **no leading-zero value can be valid.** A leading-zero digit string is either a valid octal literal (its arithmetic value differs from its decimal reading — `010` is 8, never the 10 the operator typed) or an invalid octal literal (`08`, `09` — a hard shell error). There is no input in the class that means what the operator intended, so rejecting the whole class loses zero legitimate configuration. That is what makes the one-token pattern `0*` a complete fix rather than another enumeration.

Fail-loud beats silent coercion. The alternative — strip zeros with `sed 's/^0*//'` before the arithmetic — still needs the zero-rejection afterward (stripped `00` is `0`, which must then be refused), adds a second code path that must itself be correct under `set -eu`, and would silently accept `010` as 10 despite the operator's typo. A single glob pattern that refuses the class is shorter, total, and turns a config typo into an immediate, named error instead of a quiet behavioral change weeks later.

## Prevention

1. **Treat `$((VAR ...))` on operator-supplied input as a leading-zero hazard.** In POSIX sh/dash, any validation guard for a variable that later feeds shell arithmetic must include the `0*` alternative (or the variable must be normalized first — and normalization still requires the zero-reject). The guard must validate for *every* consumer of the string, not just the pattern match.
2. **Add degenerate forms to every numeric-guard test matrix.** Minimum set: `''`, `0`, `00`, `010`, `09`, `5`, `10`, `abc`, ` 5`, `+5`. The two cases that catch this bug class are `00` (accepted by a glob-checking guard, reinterpreted by arithmetic) and `09` (accepted by the guard, crashes arithmetic). Reusable dash test:
   ```sh
   run() {
       val="$1"
       case "$val" in
           ''|*[!0-9]*|0*) echo "'$val' -> REJECT (good)" ;;
           *)              echo "'$val' -> accept" ;;
       esac
   }
   for v in 5 10 0 00 010 09 abc ""; do run "$v"; done
   ```
   Expected for a retention knob: only `5` and `10` accept.
3. **Guard tests alone are not enough — assert the downstream arithmetic.** The old guard passed every rejection test it was designed for; the bug lived in what acceptance *meant*. A functional retention test (seed N dump files, run the prune with `MAX_BACKUPS=<value>`, assert exactly `<value>` files remain) would have caught `00` immediately as `retained=0`. Pair every validation guard with one behavioral assertion over the value it admits.
4. **Know the dialect before reaching for the known fix.** The canonical fix for shell octal surprises is bash's `$((10#$v))`; it does not exist in dash, and scripts invoked as `sh script.sh` (the standard pattern for ConfigMap-mounted scripts, which are always mode 0644) run under dash on Debian-based images. POSIX-constrained scripts must fix numeric input at the validation layer, as done here.
5. **Document the actual degenerate behavior, not the plausible one.** The first version of the guard's comment claimed `00` meant "infinite retention"; the verified behavior is total silent deletion (`retained=0` on a green job). The stakes of a misdocumented guard are miscalibrated response — "disk fills slowly" versus "all backups vanish." When documenting failure modes, run the degenerate input and write down what actually happened.

## Related

- `docs/solutions/conventions/cnpg-nightly-logical-backup-pattern.md` — the backup pattern this script serves; its failure-loud gotcha list is where this input-validation gotcha belongs
- `docs/postgres-backups.md` — operator doc for the backup fleet; the MAX_BACKUPS contract ("must be a positive integer") this guard enforces
- `apps/postgres/configmap-db-backup-script.yaml` — the fixed guard, with the corrected inline comment
