---
title: "Pair shell EXIT-trap temp cleanup with an age-grace startup sweep"
date: 2026-12-07
category: best-practices
module: sealed-secrets
problem_type: best_practice
component: background_job
severity: high
applies_when:
  - "Writing or reviewing any pod-run shell script that creates temp files and cleans them up via an EXIT trap"
  - "Failure artifacts land on shared or sensitive storage (SMB backup share, PVC) where no other process will reap the orphans"
  - "Choosing the age grace for a startup sweep so it can never reap a live concurrent run's in-flight temp"
  - "Running or extending repo test harnesses that extract the script under test from the staged git index"
tags:
  - sealed-secrets
  - key-backup
  - cronjob
  - posix-shell
  - exit-trap
  - sigkill
  - mktemp
  - git-index
---

# Pair shell EXIT-trap temp cleanup with an age-grace startup sweep

## Context

The monthly SealedSecrets master-key export CronJob (`apps/sealed-secrets-key-backup/`: PVC, narrow RBAC, script ConfigMap, CronJob) cleaned its in-flight plaintext key temps with a POSIX sh `trap on_exit EXIT` only — and shell traps do not fire when a pod is killed mid-run. Any killed run (`activeDeadlineSeconds: 3600` firing on a wedged SMB write, node reboot, OOM kill) stranded both hidden `mktemp` temps on the 0777-mode SMB backup share indefinitely, one of them containing the plaintext master-key export, and nothing else in the system ever removed them:

- **No error, no log line.** The failure mode is silent post-mortem share state, visible only by listing the backup share — hidden dotfiles `.main.XXXXXXXXXX` and `.main.sha256.XXXXXXXXXX` left by killed runs.
- **Retention never reaps them, by construction.** The prune globs `main-*.key` (which cannot match a leading-dot name) and `ls -1` skips dotfiles anyway. Cleanup of hidden temps must always be explicit.
- **Docs were actively misleading.** The script header and `docs/sealed-secrets-key-backup.md` claimed "every failure path deletes the in-flight hidden temps" — true for failure exits (trap cleans), false for pod kills — so the documented share layout (published pairs only) could not explain the extra files.

The tier-2 code review's adversarial reader found this by reasoning about trap semantics, not by a failing test: the harness structurally could not see kill paths (simulating SIGKILL mid-script *and* observing post-mortem share state in one assertion flow is impractical), so all ten existing cases passed while the hole existed.

One spurious failure surfaced while pinning the fix: the harness extracts the script under test from the **staged git index** (`git show :path`, falling back to the working tree only when untracked), so the new test case initially exercised the OLD committed script without the sweep and failed as if the fix were broken. Staging the ConfigMap (`git add`) made it pass.

## Guidance

In any pod-run script that creates temp files, pair the EXIT trap with an idempotent **startup sweep** keyed on age:

```sh
find "$BACKUP_DIR" -maxdepth 1 -type f -name '.main.*' -mmin +60 -exec rm -f {} + 2>/dev/null || :
```

Placed after config guards and **before** the new `mktemp` pair, so a temp stranded by a previous killed run is removed at the start of the next run — provided that run begins after the grace window: a retry ten minutes after the kill starts *inside* the grace and leaves the stranded temp for a later run. State that timing condition in operator docs, or an operator will assume the retry already cleaned the plaintext temp. Design points, each deliberate:

- **The age threshold tracks the job's maximum runtime** (`-mmin +60` = the CronJob's `activeDeadlineSeconds: 3600`). Treat it as a heuristic, not a proof: a writer wedged in uninterruptible SMB I/O can outlive its own deadline — SIGKILL is not delivered until the syscall returns — so in the worst case a later invocation can still reap a live temp. This is why the pg_dump script's grace is 2× its deadline (`ORPHAN_GRACE_SECONDS` 7200 vs 3600); the practical guard is avoiding concurrent runs of a job this short.
- **Best-effort by design:** `2>/dev/null || :` swallows errors, because housekeeping must never redden a backup run.
- **Name-match both temp shapes** (`.main.XXXX` and `.main.sha256.XXXX`); `-maxdepth 1 -type f` keeps it to the share's top level. It also recovers the pre-trap window (a second-`mktemp`/`chmod` failure strands the first temp before the trap exists) on the next run.

This matches the repo's established pattern: the nightly pg_dump script (`ORPHAN_GRACE_SECONDS`, default 7200 = twice its 3600s deadline) pioneered the same sweep. The key-export script initially omitted it; this learning generalizes the convention and raises the stakes — the pg_dump temp is disposable, the key-export temp holds the **plaintext master key**.

Word cleanup claims to match the mechanism, in the script header and operator docs:

```
# Failure semantics: every failure EXIT deletes the in-flight hidden
# temps before exiting non-zero. Pod KILLS (deadline fire, node reboot,
# OOM) run no trap and strand the temps; the stale-temp sweep at startup
# removes those on the next run.
```

"Every failure exit cleans up" and "the share never holds temps" are different guarantees; document the kill-path behavior explicitly — what strands, what recovers it, and when.

## Why This Matters

Trap-based cleanup assumes the process reaches its own exit. POSIX sh `EXIT` traps fire on graceful exits — including `set -e` aborts and explicit `exit 1` — but Kubernetes kills pods with SIGKILL (deadline enforcement, evictions, OOM) or SIGTERM (node drain/reboot), and no userspace handler runs on SIGKILL. The cleanup therefore had a hole exactly where the CronJob's own guardrail could trigger it: `activeDeadlineSeconds` exists precisely so "a wedged SMB write must not outlive the day," which guarantees killed runs *will* happen.

The fix moves cleanup liveness out of the dying process and into the next process's startup. Safety against concurrency falls out of the threshold choice: a temp younger than the maximum possible runtime of one invocation may still be live and is left alone; anything older provably cannot be.

The docs fix closes the second half of the defect. An over-broad cleanup claim is its own failure mode: the documented share layout could not explain observed share contents, so either the docs or the share had to be wrong and the operator had no way to know which. Precise claims make the system's behavior derivable from the docs.

## When to Apply

- Any CronJob/Job shell script that writes temp files to a PVC or network share and relies on a trap for cleanup
- Reviewing such a script: check what happens when the pod dies mid-run, not just when a command fails
- Sensitive artifacts (plaintext keys, unencrypted dumps) on shared storage — stranding is a security issue, not just litter
- Any test-harness iteration against a script the harness reads from the git index

## Examples

Pinned by `tests/test-sealed-secrets-key-export.sh` case 11 ("stale-temp sweep removes killed-run temps, keeps fresh ones"): seed one aged hidden pair plus one fresh temp, run a green export, assert all three outcomes — aged pair gone, fresh temp alive, export published:

```sh
echo oldkey > "$BDIR/.main.STRANDEDOLD"
echo oldsum > "$BDIR/.main.sha256.STRANDEDOLD"
touch -t 202001010000 "$BDIR/.main.STRANDEDOLD" "$BDIR/.main.sha256.STRANDEDOLD"
echo fresh > "$BDIR/.main.FRESHTEMP"
# ... run the script (green), then:
[ -e "$BDIR/.main.STRANDEDOLD" ] && a_fail "stale key temp survived the sweep"
[ -e "$BDIR/.main.FRESHTEMP" ] || a_fail "fresh temp was reaped (sweep must only touch +60min files)"
```

Age fixtures with a fixed date (`touch -t 202001010000`), not sleeps — deterministic and instant. When iterating on script + harness together, `git add` the script before judging new case results; the harness reads the staged index copy (PR #94 carries the full fix).

## Related

- [CNPG Nightly Logical Backup Pattern](../conventions/cnpg-nightly-logical-backup-pattern.md) — same script family; its pg_dump orphan sweep is the original instance of this pattern, documented in its gotcha 4 (refreshed 2026-12-07, cross-linked both ways).
- [POSIX shell numeric guards must reject leading-zero values](../logic-errors/posix-shell-arithmetic-leading-zero-guard.md) — sibling gotcha in the same POSIX-sh-on-a-CronJob family (the key-export script cites it for its `MAX_EXPORTS` guard).
- [Pre-Commit Validation Suite](../tooling-decisions/pre-commit-validation-suite.md) — owns the staged-content discipline; the harness staged-index extraction extends it (refreshed 2026-12-07 — covers all 15 checks and the four-harness repo test suite).
- [SealedSecrets master-key backup process](../../sealed-secrets-key-backup.md) — the operator doc this learning corrected (failure-exit vs pod-kill wording).
- Issues: [#88](https://github.com/Taegost/homelab-k8s/issues/88) (key backup this implements), [#82](https://github.com/Taegost/homelab-k8s/issues/82) (pg_dump fleet whose sweep pioneered the pattern), [#90](https://github.com/Taegost/homelab-k8s/issues/90) (why the stranding was silent: no CronJob-failure alerting).
