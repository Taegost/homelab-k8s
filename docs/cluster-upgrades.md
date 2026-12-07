# Cluster Upgrades (k3s)

This is the runbook for upgrading k3s on the cluster, plus the checklist of git artifacts whose pinned versions are coupled to the cluster version. Read it before starting any upgrade — the coupled pins are easy to forget because nothing enforces them (see [Why the pins are not pre-commit-enforced](#why-the-pins-are-not-pre-commit-enforced)).

---

## Upgrade procedure

Follow the official k3s manual upgrade documentation — **[docs.k3s.io/upgrades/manual](https://docs.k3s.io/upgrades/manual)** — for the mechanics (installing the new version on a node, draining, and so on). That doc is authoritative for the commands; this section only adds the cluster-specific frame.

- **Topology: 3 combined control-plane/worker nodes.** Each node runs both roles, so upgrading a node removes both a control-plane vote and a worker.
- **Upgrade one node at a time.** With three control-plane nodes, etcd keeps quorum (2 of 3) while one node is down — the API server stays available, workloads reschedule and keep serving, and the cluster never loses quorum mid-upgrade. Upgrading two nodes simultaneously is the one way to lose quorum; never do it.
- **Verify before proceeding to the next node:** `kubectl get nodes` must show the upgraded node `Ready` at the new version before the next node starts.
- After the last node: confirm the server version (`kubectl version`) matches the target, and walk the [version-coupled artifacts](#version-coupled-artifacts) checklist below in the same change.

---

## Version-coupled artifacts

Git artifacts whose pinned versions must move **in the same change** as a k3s upgrade. An upgrade that skips a row leaves the cluster silently running a stale pin — usually discovered as a weird failure months later.

| Artifact | File | Coupling |
|---|---|---|
| `docker.io/alpine/kubectl:1.35.3` | [apps/sealed-secrets/cronjob-sealed-secrets-key-export.yaml](../apps/sealed-secrets/cronjob-sealed-secrets-key-export.yaml) | The master-key export job's kubectl must track the cluster version — kubectl's ±1-minor skew tolerance is a safety floor, not a license to drift. Operator doc: [sealed-secrets-key-backup.md](sealed-secrets-key-backup.md) → [Upgrades](sealed-secrets-key-backup.md#upgrades-k3s-coupling). |

Append new rows here as coupled artifacts appear — this table is the reason this runbook exists.

---

## Why the pins are not pre-commit-enforced

The k3s version is **not in git** — it lives only on the nodes — so a pre-commit check has nothing to compare the coupled pins against. The enforced contrast is the Postgres version pin: both sides of that coupling ARE committed manifests (the CNPG cluster's `imageName` and the db-backup CronJobs' `postgres:18.3` images), so `postgres-version-pin-check.sh` can and does block the commit when they drift (see the pre-commit table in [CLAUDE.md](../CLAUDE.md)). Same pattern, different enforceability: the Postgres pin is guarded by the hook; the k3s couplings are guarded by this runbook and the CLAUDE.md "Read Before Acting" bullet that routes upgrade work here.
