# ntfy Security Context

## Image patterns

- `binwiederhier/ntfy` — official ntfy image, any tag

## Privilege model

The official image is `FROM alpine` (with tzdata added), the static Go binary
copied to `/usr/bin`, and `ENTRYPOINT ["ntfy"]`. There is **no USER
directive**, so the container runs as root by default — but nothing in the
image requires root:

- No entrypoint wrapper, so no gosu/su-exec/su drop and no SETUID/SETGID.
- No directory initialization or chown at startup.
- The binary runs fine under any unprivileged UID/GID (the image's
  `/etc/passwd` does not need to contain the UID; the cluster convention of
  1000:1000 works).

## Writable paths

None required when ntfy state lives in Postgres (`database-url` set, and
`cache-file` / `auth-file` / `web-push-file` unset — pairing any of those
three with `database-url` is a fatal startup error). With that configuration
the message cache, users, tokens, and usage counters all live in Postgres and
the binary writes nothing to disk, so `readOnlyRootFilesystem: true` is safe
and no PVC or fsGroup is needed. Mount a defensive `/tmp` emptyDir anyway
(fastCRW pattern) — Go temp-file paths under a read-only rootfs are a known
2am surprise.

File-based backends DO need writable paths: `cache-file` (default
`/var/cache/ntfy/cache.db`), `auth-file`, `attachment-cache-dir`. Those
setups would need a volume + fsGroup — not how this cluster deploys ntfy
(see KTD1 in the ntfy plan).

## Port

- `EXPOSE 80/tcp`; the default `listen-http` is ":80" — a **privileged**
  port a non-root process cannot bind.
- Running non-root requires an explicit unprivileged `listen-http` in
  server.yml (upstream docs use ":2586" in their own examples). Match
  containerPort, Service targetPort, probe ports, NetworkPolicy, and the
  IngressRoute backend to the audited port — a mismatch surfaces as a 502
  with no obvious cause.

## Recommended securityContext (PG-backed, non-root)

```yaml
runAsNonRoot: true
runAsUser: 1000
runAsGroup: 1000
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop:
    - ALL
```

Pod-level `seccompProfile: RuntimeDefault`; no fsGroup (no volumes), no
memory-tier affinity needed (Go binary, modest memory footprint).

## Source

- Dockerfile at tag v2.38.4 — github.com/binwiederhier/ntfy: `FROM alpine`,
  `apk add tzdata`, `COPY ntfy /usr/bin`, `EXPOSE 80/tcp`,
  `ENTRYPOINT ["ntfy"]`, no USER
- https://docs.ntfy.sh/config/ — database-url semantics, fatal config
  pairing, listen-http, health endpoints (/v1/health, /v1/ready)
- `docs/plans/2026-12-11-001-feat-ntfy-apprise-notification-hub-plan.md` —
  KTD1 (PG-backed state, no PVC), KTD2 (declarative auth), KTD3 (single
  replica)
- `apps/ntfy/deployment-ntfy.yaml` — the working context
