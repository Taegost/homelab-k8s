---
title: "Pre-Commit Validation Suite — 15 Automated Checks"
date: 2026-06-21
last_refreshed: 2026-12-10
category: tooling-decisions
module: homelab
problem_type: tooling_decision
component: tooling
severity: high
applies_when:
  - "Committing YAML changes to the homelab-k8s repo"
  - "Adding a new validation check to the pre-commit hook"
  - "Debugging why a commit was blocked by homelab-validate"
tags:
  - pre-commit
  - validation
  - gitops
  - automation
  - homelab-validate
---

# Pre-Commit Validation Suite — 15 Automated Checks

## Context

This is a GitOps repo where ArgoCD reconciles everything from committed YAML. A misconfigured manifest — missing sync-wave annotation, plaintext secret staged, `:latest` image tag, wrong middleware on an IngressRoute — breaks live services or introduces security gaps. The validation suite catches these at commit time.

## Guidance

### The 15 checks

**Always-on (run on every YAML commit):**

| # | Check | What It Catches |
|---|-------|-----------------|
| 1 | Sync Wave | Missing wave annotations, wave ordering violations |
| 2 | YAML Validity | Syntax errors (unclosed quotes, bad indentation) |
| 3 | Plaintext Secret Guard | Staged `secret-*.yaml` files (should be gitignored) |
| 6 | Secret Template Verify | Missing dual annotations, bad placeholder format |
| 7 | :latest Tag Guard | Unpinned image tags |
| 12 | SMB iocharset | SMB StorageClass/PV missing `iocharset=utf8` in mountOptions (selects SMB manifests by staged content — `smb.csi.k8s.io` — so file naming cannot bypass it) |
| 13 | CronJob Dead-Hour | Schedules inside 02:00–02:59 `America/New_York` — silently skipped once a year by the DST spring-forward (selects CronJob **and mariadb-operator Backup** manifests by staged content — Backup schedules are read from the nested `spec.schedule.cron` + `spec.timeZone`, since the operator reconciles them into CronJobs with the timeZone plumbed through — then re-validates the whole `apps/` CronJob/Backup fleet: a fleet invariant covering both kinds) |

**Conditional (run when relevant files are staged):**

| # | Condition | Check | What It Catches |
|---|-----------|-------|-----------------|
| 4 | IngressRoute files | IngressRoute Consistency | Wrong namespace, missing middleware, cert issues |
| 5 | PVC files | Longhorn fsGroup | Missing fsGroup, fsGroup in wrong location |
| 8 | NetworkPolicy files | NetworkPolicy Consistency | Missing namespaceSelector, deny-all policies |
| 9 | Deployment files | Probe Timeout | Default/too-short timeoutSeconds on exec probes (exec probes only — httpGet/tcpSocket probes are not covered) |
| 10 | Deployment files | Capability Check | Missing capabilities for drop-ALL containers |
| 11 | Deployment files | Env Injection | Containers with no envFrom/env (WARN only) |
| 14 | CNPG `cluster-postgres.yaml`, PSMDB `perconaservermongodb-mongodb.yaml`, or any `cronjob-*-db-backup.yaml` staged | DB Version-Pin Lockstep | Backup CronJob image tag not exactly matching its ENGINE's cluster pin — percona-image CronJobs pair against the PSMDB `image` pin, CNPG/postgres-image CronJobs against the CNPG `imageName` pin; a dump client (pg_dump/mongodump) older than the server major silently produces broken dumps, and unrecognized image prefixes fail rather than skip (re-checks the whole fleet whenever any one file is staged) |
| 15 | Any of the four backup-script ConfigMaps, any `tests/` harness, or either covered check script staged | Repo Test Suite | Behavior regressions in the six `tests/` harnesses (pg_dump script, key-export script, MariaDB backup verify script, mongodump script, dead-hour check, version-pin check) — all six re-run together as one suite |

The hook fires on more than YAML: staging anything under `tests/`, any of the four backup-script ConfigMaps, or either content-selecting check script (`cronjob-schedule-check.sh`, `db-version-pin-check.sh`) also triggers it — those change what the suite asserts or how the checks behave. The harnesses test exactly what is being committed: the four script harnesses extract their script from the staged index (`git show :path`, working-tree fallback on a fresh clone), and the two check-script harnesses run against an index snapshot materialized into a temp dir (working-tree fallback only for untracked files) — running them bare from the working tree diverges from the commit under partial staging. The staged-index iteration gotcha is documented in `docs/solutions/best-practices/exit-trap-sigkill-age-grace-startup-sweep.md`.

### Installation

```bash
ln -sf ../../.githooks/pre-commit .git/hooks/pre-commit
```

### Manual invocation

```bash
.claude/skills/homelab-validate/scripts/sync-wave-check.sh
.claude/skills/homelab-validate/scripts/yaml-validity.sh
.claude/skills/homelab-validate/scripts/plaintext-secret-guard.sh
.claude/skills/homelab-validate/scripts/ingressroute-check.sh
.claude/skills/homelab-validate/scripts/longhorn-fsgroup-check.sh
.claude/skills/homelab-validate/scripts/networkpolicy-check.sh
.claude/skills/homelab-validate/scripts/probe-timeout-check.sh
.claude/skills/homelab-validate/scripts/capability-check.sh
.claude/skills/homelab-validate/scripts/env-check.sh
.claude/skills/homelab-validate/scripts/smb-iocharset-check.sh
.claude/skills/homelab-validate/scripts/cronjob-schedule-check.sh
.claude/skills/homelab-validate/scripts/db-version-pin-check.sh
```

The six behavior harnesses live in `tests/` (`test-db-backup.sh`, `test-sealed-secrets-key-export.sh`, `test-mariadb-backup-verify.sh`, `test-mongodb-backup.sh`, `test-cronjob-schedule-check.sh`, `test-db-version-pin-check.sh`) — all six must run through the hook's index-snapshot flow (item 15 in `.githooks/pre-commit`), never bare from the working tree: the snapshot materializes the harnesses, both covered check scripts, AND all four backup-script ConfigMaps from the index, so a harness or ConfigMap staged broken while its working-tree copy is already fixed cannot pass the suite.

### Bypass variables

- `HOMELAB_ALLOW_LATEST=1` — allows `:latest` image tags
- `HOMELAB_ALLOW_MAIN=1` — allows direct pushes to main

**Claude must NEVER set these.** The bypasses exist for the human operator only.

## Why This Matters

- **Sync wave race** (MongoDB): Missing wave annotations caused operator to generate random credentials
- **Probe timeout kills** (RabbitMQ): Default 1s timeout killed healthy pods every ~180s
- **httpGet gap** (Bazarr): an httpGet probe with the default 1s timeout crash-looped a healthy pod for weeks — check #9 never saw it because it pre-filters on `exec:` probes. See `docs/solutions/performance-issues/bazarr-crash-loop-startup-probe-gil-smb.md`
- **Capability failures** (nginx): Missing SETGID/SETUID crashed workers on first request
- **Plaintext secrets**: A single `secret-*.yaml` committed exposes credentials in git history
- **DST dead hour**: a CronJob (or scheduled mariadb-operator Backup CR — the operator reconciles it into a CronJob with the timeZone plumbed through) scheduled inside 02:00–02:59 `America/New_York` is silently skipped once a year — no error, just a missing run (check #13 makes it a fleet invariant for both kinds)
- **Version-pin skew**: a dump-client image older than its server major (pg_dump or mongodump) silently produces broken dumps — every nightly dump for that app fails with no alerting (check #14 enforces the per-engine lockstep: CNPG CronJobs ↔ `cluster-postgres.yaml` `imageName`, percona CronJobs ↔ `perconaservermongodb-mongodb.yaml` `image`)

## When to Apply

- Every commit that touches `.yaml` or `.yml` files (automatic via pre-commit hook)
- When adding a new app or modifying existing manifests
- When debugging why a commit was blocked — check the specific script's output

## Examples

### Capability check catches missing DAC_OVERRIDE

A Deployment with `drop: [ALL]` using a RabbitMQ image but missing `DAC_OVERRIDE`:

```
FAIL: deployment-rabbitmq — container rabbitmq missing required capability DAC_OVERRIDE
(required by docs/solutions/base-images-rabbitmq.md)
```

### Probe timeout check catches default timeout

A Deployment with an exec probe and no `timeoutSeconds`:

```
FAIL: deployment-rabbitmq — exec probe timeoutSeconds not set (default 1s too short for rabbitmq-diagnostics)
```

## Related

- `CLAUDE.md` — Pre-Commit Verification section
- `.githooks/pre-commit` — the hook script
- `.claude/skills/homelab-validate/SKILL.md` — skill definition
- `docs/solutions/best-practices/security-context-audit-pattern.md` — capability audit workflow
- `docs/solutions/performance-issues/bazarr-crash-loop-startup-probe-gil-smb.md` — incident that exposed check #9's exec-only coverage
- `docs/solutions/best-practices/exit-trap-sigkill-age-grace-startup-sweep.md` — the staged-index extraction discipline the script harnesses follow, and its iteration gotcha
- `docs/solutions/conventions/cnpg-nightly-logical-backup-pattern.md` — the version-pin coupling check #14 enforces (gotcha 3)
