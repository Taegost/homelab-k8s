# Apprise API (caronc/apprise) Security Context

## Image patterns

- `caronc/apprise` — official Apprise API image, any tag

## Privilege model

The official image is `FROM python:3.14-slim` (Debian), installs nginx via apt
and gunicorn + supervisor via pip, and has **no USER directive** — the
container starts as root by default. The entrypoint is
`/opt/apprise/webapp/supervisord-startup`, which runs supervisord as PID 1
over four programs: nginx, gunicorn (gevent, bound to a **unix socket**, not
TCP), the reminder scheduler, and the daily pruner.

There are two supported runtime paths:

- **Root branch** (default): creates a PUID/PGID user (default 1000:1000),
  `chown`s `/config`, `/attach`, `/plugin`, `/opt/apprise`, then `sed -i`
  rewrites `user=`/`group=` into the image's own
  `/opt/apprise/webapp/etc/supervisord.conf` so supervisord drops each program
  to that user. GOTCHA: under `readOnlyRootFilesystem` the `sed -i` on the
  image-owned file fails silently (no `set -e` in the script), the `user=`
  lines stay commented, and every program then runs as **root**. Do not
  combine the root branch with a read-only rootfs.
- **Non-root branch** (blessed by upstream's own "Hardened Kubernetes
  Deployment (Rootless and Read Only)" README example): starts directly as
  UID/GID 1000, skips all chmod/chown as best-effort (`|| true`), and all
  programs inherit the container's UID. This is the branch this cluster uses —
  no privilege drop, no SETUID/SETGID, no capabilities at all.

nginx is configured by the image's own `/opt/apprise/webapp/etc/nginx.conf`
(or `nginx-strict.conf` when `STRICT_MODE` is truthy): nginx runs with no
`user` directive, so master and workers run as the container user — the
official-image SETGID/SETUID drop pattern does NOT apply here.

## Writable paths

- `/config` — PVC. Apprise config groups (stateful `simple` mode), per-key
  credentials, and persistent storage live here
  (`APPRISE_CONFIG_DIR=/config`). Needs `fsGroup: 1000` on Longhorn (fresh
  volumes are root-owned; the pod GID must be able to write).
- `/tmp` — **required**. The image's own nginx config deliberately relocates
  every writable path here ("so docker containers can easily make use of
  tmpfs mounted to /tmp"): supervisord pidfile and the runtime-rendered
  supervisord.conf, the nginx pidfile, the gunicorn unix socket and its
  `$HOME/.gunicorn` control socket, and all nginx temp dirs
  (`client_body_temp_path /tmp/nginx_*`). Mount a `tmp` emptyDir at `/tmp`.
  (`/dev/shm` is gunicorn's `--worker-tmp-dir` and is mounted by k8s anyway.)
- `/attach`, `/plugin` — NOT needed when attachments are disabled
  (`APPRISE_ATTACH_SIZE=0`) and no custom plugins are used; the empty
  build-time dirs on the read-only rootfs are never written.

The plan-stage guess that `/run`, `/var/log/nginx`, and `/var/lib/nginx`
tmp mounts would be needed was wrong for this image — logs go to
`/dev/stdout`, the pid to `/tmp/apprise`, temps to `/tmp`. Only `/tmp` is
required.

## Port

- `EXPOSE 8000` — nginx listens on 8000 (override with `HTTP_PORT`),
  non-privileged, so **no NET_BIND_SERVICE**. Gunicorn is not TCP-exposed at
  all (unix socket). Match containerPort, Service targetPort, probe ports,
  NetworkPolicy, and the IngressRoute backend to 8000.

## Recommended securityContext (non-root, read-only rootfs)

Mirrors upstream's hardened rootless README example:

```yaml
# pod securityContext
runAsNonRoot: true
runAsUser: 1000
runAsGroup: 1000
fsGroup: 1000
seccompProfile:
  type: RuntimeDefault
# container securityContext
allowPrivilegeEscalation: false
readOnlyRootFilesystem: true
capabilities:
  drop:
    - ALL
```

Volumes: `/config` PVC (fsGroup 1000), `/tmp` emptyDir. No capabilities
required of any kind.

## Gotchas

- **`/status` is auth-gated** under `APPRISE_AUTH_REQUIRED=yes`: Django's
  `GlobalAuthMiddleware` (apprise_api/core/middleware/auth.py) returns 401 for
  any non-keyed, non-web route without Basic credentials — the plain
  `health` route (`^status/?$`) is not exempted anywhere, and HealthCheckView
  is never reached. kubelet httpGet probes cannot send credentials, so the
  pod would never go Ready. Fix without weakening auth: the image touches
  `/etc/nginx/server-override.conf` (and `/etc/nginx/location-override.conf`)
  at build time and `include`s them — the upstream-documented override
  mechanism — so a ConfigMap subPath-mounted at `/etc/nginx/server-override.conf`
  can add an exact-match `location = /status` that answers 200 from nginx.
  Trade-off: the probe then proves nginx + the listen port, not gunicorn
  (supervisord autorestarts gunicorn; the e2e notification path is the real
  check). See `apps/apprise/deployment-apprise.yaml`.
- **Root branch + readOnlyRootFilesystem = silent root processes** — the
  `sed -i` privilege-drop rewrite fails and supervisord leaves the commented
  `user=` lines, so nginx/gunicorn run as root. Run the container non-root
  (UID 1000) directly instead.
- `worker_processes auto` and gunicorn `workers = (2*CPU)+1` scale with the
  node, not the pod — set `APPRISE_WORKER_COUNT` explicitly on shared nodes
  (upstream's README suggests `1` for lightweight home usage).
- The nginx-strict config ships its own in-pod rate limiters
  (`limit_req` on `/notify` at 10r/s burst 20) that sit under any Traefik
  rate-limit middleware — layer Traefik limits above them.

## Source

- Dockerfile at tag v2.4.0 — github.com/caronc/apprise-api: `FROM
  python:3.14-slim`, apt nginx, pip gunicorn+supervisor, `touch
  /etc/nginx/server-override.conf /etc/nginx/location-override.conf`,
  `chmod 1777 /tmp/apprise`, `EXPOSE 8000`,
  `CMD ["/opt/apprise/webapp/supervisord-startup"]`
- `apprise_api/etc/nginx-strict.conf` + `supervisord.conf` +
  `supervisord-startup` at v2.4.0 — /tmp relocation, unix socket, strict-mode
  selection, root vs non-root branches
- `apprise_api/core/middleware/auth.py` + `core/settings/__init__.py` at
  v2.4.0 — APPRISE_USER/APPRISE_PASSWORD/APPRISE_WEB_AUTH_SECRET env names,
  GlobalAuthMiddleware 401 behavior
- README.md at v2.4.0 — "Hardened Kubernetes Deployment (Rootless and Read
  Only)" example, reverse-proxy nginx override docs, APPRISE_WORKER_COUNT
  guidance
- `apps/apprise/deployment-apprise.yaml` — the working context
