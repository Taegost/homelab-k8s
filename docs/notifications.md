# Notifications: ntfy (hub) + Apprise (router)

This document covers day-two operations for the notification stack:
[ntfy](https://docs.ntfy.sh/) as the notification hub and the
[Apprise API](https://github.com/caronc/apprise-api) as the notification
router, both ArgoCD-managed from `apps/ntfy/` and `apps/apprise/`.

ntfy's state lives in the shared CNPG Postgres cluster — see
[postgres-runbooks.md](postgres-runbooks.md) for provisioning rules and
[postgres-backups.md](postgres-backups.md) for the nightly dump schedule and
the general restore discipline. The secrets workflow
(`secret-*.yaml` → `kubeseal` → `sealedsecret-*.yaml`) is
[sealed-secrets.md](sealed-secrets.md).

Source tracking and the original design discussion live in
[issue #105](https://github.com/Taegost/homelab-k8s/issues/105).

---

## Architecture overview

```mermaid
flowchart TB
  subgraph future["Future sources (wired in follow-up PRs)"]
    ARR["*arr / WUD / Gatus / Kuma"]
    EXT["Off-cluster game servers"]
  end
  PHONE["Phone + web (authenticated)"]
  subgraph cluster["homelab-k8s"]
    TRAEFIK["Traefik websecure :443"]
    NTFY["ntfy (1 replica, no PVC)"]
    APPRISE["Apprise API (1 replica, /config PVC)"]
    AUTH["Authentik forward-auth"]
    PG[("CNPG Postgres -rw")]
    SMB[("Unraid SMB backups")]
    BACKUP["ntfy db-backup CronJob"]
  end
  ARR -->|"Bearer token, ntfy.taegost.com"| TRAEFIK
  EXT -->|"Basic per-key, apprise.taegost.com/notify/{key}"| TRAEFIK
  PHONE -->|"login + SSE streams"| TRAEFIK
  TRAEFIK --> NTFY
  TRAEFIK -->|"/notify/{key} (rateLimit, no SSO)"| APPRISE
  TRAEFIK -->|"UI routes"| AUTH
  AUTH -.->|"forward-auth"| APPRISE
  APPRISE -->|"ntfy:// in-cluster svc, apprise user"| NTFY
  NTFY -->|"database-url (all state)"| PG
  PG -.->|"pg_dump reads"| BACKUP
  BACKUP -->|"nightly dump 04:30 ET"| SMB
```

### Why a hub and a router

ntfy is the hub: one HTTP pub/sub endpoint every source pushes into, one
place the phone and web clients subscribe. It was chosen because the
broadest set of candidate sources already speak ntfy natively (see the
source table below) and because the Kyllene transport is ntfy-compatible.

Apprise API is the router: sources that speak "Apprise" but not ntfy
deliver through it, and it forwards to the hub in-cluster. It is also the
seam for changing destinations later — if the hub moves or grows a second
destination, sources keep their Apprise key and only the config group's
saved URL changes.

No sources are wired yet — the hub, router, and the `apprise-test` topic
are deployed, and each source connects in its own follow-up PR (tracked in
issue #105).

### What is deployed

| Component | Detail |
| --------- | ------ |
| ntfy | `binwiederhier/ntfy:v2.38.4`, 1 replica (**Recreate** — uncached SSE delivery is pod-local), no PVC, namespace `ntfy` |
| ntfy listen port | `:2586` (unprivileged — the pod runs as UID 1000, non-root) |
| ntfy state | CNPG database `ntfy` via `NTFY_DATABASE_URL` — message cache (12h), users, tokens, ACLs. Direct connection to `postgres-rw`, bypasses PgBouncer (see [postgres-runbooks.md](postgres-runbooks.md)) |
| ntfy auth | `auth-default-access: deny-all`, login required, signup disabled, `behind-proxy: true` |
| ntfy ACLs | `auth-access` entries in `configmap-ntfy-server.yaml` (currently `apprise:apprise-test:wo`) |
| ntfy ingress | `ntfy.taegost.com` → cert `ntfy-taegost-com-tls`, default-headers, **no Authentik ever** — topics are served at arbitrary root paths, so no route split can separate machine traffic from a UI to guard, and non-browser clients cannot complete an SSO redirect |
| Apprise API | `caronc/apprise:2.4.0`, 1 replica, **Recreate** (RWO PVC), namespace `apprise` |
| Apprise state | Longhorn PVC `apprise-config` (1Gi) at `/config` — config groups + per-key credentials, **plaintext, secret material** (below) |
| Apprise ingress | `/notify` prefix route (rate-limited, no SSO) **before** the catch-all route (Authentik forward-auth) — ordering is load-bearing |
| Public DNS | Both hostnames listed in the aws-ddns `DOMAIN` env for `taegost.com` |
| Backups | CronJob `ntfy-db-backup` in namespace `postgres`, 04:30 ET (see [postgres-backups.md](postgres-backups.md)) |

---

## Security model

- **Deny-all by default.** `auth-default-access: deny-all` means an
  anonymous request can neither list, subscribe to, nor publish to any
  topic. A topic name is not a credential. Access exists only where an
  explicit grant says so: the `taegost` admin user (all topics), and the
  `auth-access` ACL entries in the server ConfigMap.
- **Per-source write-only credentials.** Every source gets its own ntfy
  user + bearer token, scoped write-only (`wo`) to its own topic. A leaked
  source credential can only publish to that source's topic — it cannot
  read anything else or publish elsewhere. The `apprise` service user is
  the first example: `apprise:apprise-test:wo`.
- **Headers first; `?auth=` only when forced.** ntfy accepts credentials
  as an `Authorization: Bearer tk_...` header, HTTP Basic, or an
  `?auth=` query parameter. Policy: use headers everywhere a source
  supports them. The query parameter exists only for sources that cannot
  set headers; any source wired that way is called out by name in the
  source table when its PR lands. A URL carrying `?auth=` embeds the
  credential in the URL itself — **never commit one, paste one into a
  ticket, or leave one in shell history.** Share the bare topic URL and
  keep the token in the client's credential store.
- **The Apprise `/config` PVC holds plaintext credentials.** Config
  groups and their per-key password pairs are stored unencrypted on the
  PVC (upstream design). That PVC is secret material: it is deliberately
  **not** backed up (config groups are re-creatable through the UI in
  minutes), and any future backup of it must be treated as a secret
  (encrypted at rest, access-controlled).
- **Message content is not encrypted at rest.** ntfy stores message
  bodies in clear text in Postgres for the 12h cache window. (The Kyllene
  transport encrypts before sending; that is the source's job, not the
  hub's.)

## Source compatibility

From issue #105 — what routes to the hub and how. Status is honest about
what has been verified:

| Source | Path to ntfy | Status |
| ------ | ------------ | ------ |
| Kyllene / Herald | Native — speaks ntfy directly, E2E-encrypted envelopes | Protocol allows user-owned server; whether the Android UI exposes the server URL is **unverified** |
| Sonarr / Radarr / Prowlarr / *arr | Native `Ntfy` connection | Documented by Servarr |
| Uptime Kuma | Native `ntfy` and `Apprise` providers | Documented |
| Gatus | Native ntfy alerting provider | gatus.io/docs/alerting-ntfy |
| WUD (#103) | Native `ntfy` trigger; also `apprise` | Trigger list verified in WUD docs |
| Grafana | Webhook contact point; Grafana 12+ custom payload | grafana-to-ntfy |
| Alertmanager | Generic `webhook_configs` only — **no native ntfy receiver** | Verified |
| Argo CD | Generic webhook notification | Documented |
| Home Assistant | Official `ntfy` integration | home-assistant.io/integrations/ntfy/ |
| Healthchecks | Self-hosted ntfy integration | Documented |
| Unraid | **Unverified** — believed built-in ntfy agent; not confirmed in UI | Check Unraid → Settings → Notification Settings → Agent |
| Immich | Apprise (v4 line) — route via Apprise API | Apprise support in v4 release candidates, not current stable |
| Docker containers | `curl`/webhook to a topic URL | — |

Sources wire up in follow-up PRs — the hub does not grow a source until a
PR adds its credential, its topic, and its ACL entry together.

---

## Provisioning (declarative auth)

### The single source of truth — and its deletion-on-removal semantics

ntfy auth state is **declarative**: every user, token, and ACL lives in
git and is reconciled into the database at pod startup.

- Users: `NTFY_AUTH_USERS` env (SealedSecret `ntfy` in namespace `ntfy`,
  key `auth_users`), format `<username>:<bcrypt-hash>:<role>`. Hashes via
  `ntfy user hash`, tokens via `ntfy token generate`. Neither needs
  ntfy installed locally — the pinned container provides both commands
  one-off (interactive, for password prompts):
  `docker run --rm -it binwiederhier/ntfy:v2.38.4 user hash` and
  `docker run --rm -it binwiederhier/ntfy:v2.38.4 token generate`. The
  image tag must match the deployed version so hash/token formats stay
  in sync with what the pod's ntfy will reconcile.
- Tokens: `NTFY_AUTH_TOKENS` env (same SealedSecret, key `auth_tokens`).
  Hard cap of **60 tokens per user** (ntfy constant, not configurable).
- ACLs: `auth-access` entries in `configmap-ntfy-server.yaml`
  (`<username>:<topic>:<permission>` — `wo` for sources).

The discipline, because the semantics bite:

1. **`NTFY_AUTH_USERS` is the single source of truth.** Never create
   users through the web UI or the API. A hand-created user works until
   someone edits the config — and a user listed in config is created or
   updated at every startup.
2. **Removing an entry deletes the user on the next restart.** Provisioning
   is create-or-update at boot, and config-listed users missing from the
   database are re-created — but database users missing from the config
   are removed when the pod restarts. Deleting a line from the secret is a
   user deletion wearing a small hat.
3. **Rotation is edit-secret + restart, never the UI.** Password changes
   attempted through the UI/API against a provisioned user return **409
   Conflict** by design — the env var owns the password. To rotate:
   update the plaintext secret, re-seal, commit, sync, then
   `kubectl rollout restart deployment ntfy -n ntfy`.
4. **`server.yml` changes need a rollout restart.** The ConfigMap mounts
   at `/etc/ntfy/server.yml` via `subPath`, and subPath mounts do not
   hot-reload. Editing `auth-access` ACLs without restarting the
   deployment changes nothing.
5. **Adding a source = one PR with all three pieces:** user entry,
   token entry, and ACL entry, sealed and committed together. The ACL is
   what keeps the credential write-only on its own topic.

### Declarative self-heal

Because all auth state is re-created from env at startup, ntfy has no
auth state worth backing up. `kubectl rollout restart deployment ntfy -n
ntfy` against a **fresh, empty database** rebuilds identical users,
tokens, and ACLs from git. Only the 12h message cache is genuinely
database state.

### Admin access to Apprise (Authentik — manual, one-time)

The Authentik provider for `apprise.taegost.com` is a **manual step** —
there is no blueprint in-repo. Until it exists, the Apprise
catch-all route fails forward-auth and the admin UI is unreachable; the
`/notify` API route works regardless.

1. Log into the Authentik admin interface.
2. **Applications → Providers → Create → Proxy Provider.** The form has
   two separate choices, and the second is the one that matters:
   - **Mode: `Forward auth (single application)`.** The form **defaults
     to `Proxy`** (reverse-proxy, where the outpost itself connects to
     the app) — leaving that default in place breaks this app: the
     apprise NetworkPolicy admits ingress only from the traefik
     namespace, so a Proxy-mode outpost is rejected with exactly
     `Bad Gateway — Error proxying to upstream server: dial tcp
     …:8000: connect: connection refused`. In forward-auth mode the
     outpost only answers Traefik's auth checks and never dials the app.
   - **Authorization flow**: the same one the other forward-auth apps use.
   - Name: `apprise`. External host: `https://apprise.taegost.com`.
   - Internal host: `http://apprise.apprise.svc.cluster.local:8000` —
     unused in forward-auth mode (Traefik routes the traffic), but set
     the real in-cluster backend anyway.

   If the provider already exists in Proxy mode, edit it
   (Applications → Providers → `apprise`) and switch Mode — no need to
   delete and recreate.
3. **Applications → Applications → Create.** Name: `Apprise`, slug:
   `apprise`, provider: the one just created.
4. Assign the application to the embedded outpost: **Applications →
   Outposts → edit the embedded outpost → select Apprise under
   Applications.** No outpost deployment is needed — the Traefik
   middleware (`apps/traefik/middlewares/middleware-authentik.yaml`)
   points at the embedded outpost on `authentik-server.authentik.svc:9000`.
5. Verify: a fresh browser session hitting
   `https://apprise.taegost.com/` redirects to Authentik, and after SSO
   the Apprise UI prompts for its own admin login (the `APPRISE_USER` /
   `APPRISE_PASSWORD` pair from `sealedsecret-apprise.yaml`).

Authentik SSO guards the route; Apprise's own Basic auth still applies
behind it. Two layers, deliberately — the proxy layer keeps anonymous
traffic off the app, the app layer enforces admin vs per-key access
inside it.

### Creating a config group (per-source, in the Apprise UI)

Each Apprise-routed source gets one config group (`{key}`) with **per-key
credentials in `user` access mode**:

1. Open the Apprise UI (past Authentik + admin login), create a
   configuration with the source's key name.
2. Add the destination URL:
   `ntfy://<apprise-user>:<apprise-password>@ntfy.ntfy.svc.cluster.local:2586/<topic>`
   — plain `ntfy://`, **never `ntfys://`** (in-cluster TLS to the pod
   fails), port `2586`.
3. **Tag the destination URL** — with the topic name as the tag. With
   `APPRISE_CONFIG_LOCK=yes`, every per-key `/notify/<key>` call must
   name a specific tag: a tagless POST returns HTTP 400 ("A specific tag
   other than 'all' is required for this configuration"). The tag is
   attached to the saved config, not the client — in the config editor
   the entry reads:
   ```yaml
   urls:
     - ntfy://<apprise-user>:<apprise-password>@ntfy.ntfy.svc.cluster.local:2586/<topic>:
         tag: <topic>
   ```
   Using the topic name keeps the client payload self-describing
   (`"tag": "apprise-test"` for the apprise-test topic).
4. Open the key's **Authentication** panel and set access mode **`user`**
   with an explicit username + password for the source. With
   `APPRISE_CONFIG_LOCK=yes`, keys created via `POST /auth/{key}` default
   to `locked` when `access` is omitted — always set `user` explicitly.
5. If the destination topic is new, add its `auth-access` ACL entry for
   the `apprise` user (write-only) in
   `configmap-ntfy-server.yaml` **and restart ntfy** first — otherwise
   every notification from the group fails at the hub with 403.
6. Hand the source the key name, the per-key Basic pair, and the tag. It
   posts to `https://apprise.taegost.com/notify/<key>` and nothing else;
   every payload carries the tag and never carries destination URLs
   (`APPRISE_STATELESS_MODE=disabled` rejects them).

The group and its credentials live only on the `/config` PVC — nothing
in git can rebuild it (see the security model). Re-creating a group after
PVC loss is a UI exercise, minutes not hours.

---

## Credential rotation

### ntfy users and tokens

Provisioned users do not rotate through the UI (409). The procedure for a
user password or a token:

1. Edit the plaintext secret (`secret-ntfy.yaml`) — new bcrypt hash
   (`ntfy user hash`) or new token (`ntfy token generate`).
2. Re-seal (single line, placeholders in git are underscores only; run from
   the repo root — kubeseal defaults to the controller's `kube-system`
   namespace):
   `kubeseal --format yaml < apps/ntfy/secret-ntfy.yaml > apps/ntfy/sealedsecret-ntfy.yaml`
3. Commit, push, wait for the ArgoCD sync of the `ntfy` app.
4. `kubectl rollout restart deployment ntfy -n ntfy` — declarative auth
   reconciles at startup, subscribed clients just re-login with the new
   credential.

### The database password (two secrets + CNPG — keep them identical)

The `ntfy` database password lives in **two SealedSecrets** and a CNPG
managed role:

- `sealedsecret-ntfy-db-credentials.yaml` (namespace `postgres`) — what
  CNPG sets as the actual role password, and what the backup CronJob
  reads via `envFrom`.
- `sealedsecret-ntfy.yaml` (namespace `ntfy`) — embedded in the
  `database_url` connection string.

A mismatch between the two = CrashLoop with password-authentication
failures in the pod logs. Rotation procedure:

1. Put the **same new password** in both plaintext secrets. Note the
   password is URL-embedded in `database_url` — URL-encode special
   characters there (`%40` for `@`, etc.) or the connection string
   parses wrong.
2. Seal both, commit, sync.
3. CNPG reconciles the managed role's password from its secret
   automatically; watch it complete (`kubectl get database -n postgres`
   / cluster status) before the next step.
4. `kubectl rollout restart deployment ntfy -n ntfy`.

There will be a brief window where old-password pods fail auth; that is
the restart, not a problem.

### Apprise per-key credentials (`/move/{key}`)

`POST /move/{KEY}` relocates a config group — configuration, credentials,
and access mode — to a fresh Config ID. That is the rotation primitive:

1. `curl -u <admin-user>:<admin-password> -H 'Content-Type: application/json' -d '{"to": "<key>-2"}' https://apprise.taegost.com/move/<key>` — the JSON body is only parsed as JSON with this header; without it the payload reads as a form field that isn't there.
2. Set a new password on the new key (`POST /auth/<key>-2`, admin
   credentials), hand it to the source.
3. Delete the old key (`POST /del/<key>` with admin credentials).

Under `APPRISE_CONFIG_LOCK=yes`, move/delete require the administrator
credentials. `user`-mode callers may move their own key only.

---

## Backup and restore

The database dumps nightly via the fleet CronJob `ntfy-db-backup`
(namespace `postgres`, 04:30 ET) into the shared Unraid SMB backups PVC —
schedule, retention, and the general restore discipline are in
[postgres-backups.md](postgres-backups.md), which includes the `ntfy` row
in its schedule table. The dump is a plain `pg_dump` (custom format) —
ntfy's schema is plain tables, no extensions.

**One thing is auth-free:** users, tokens, and ACLs self-heal from env on
any startup (above), so a restore only needs to recover the message
cache. That also means a restore **must not** be validated by looking at
the `users` table alone — the interesting rows are messages.

### Restore (scratch-first — never restore over the live database)

Same discipline as the honcho worked example in postgres-backups.md,
adapted for ntfy:

1. **Pause ArgoCD auto-sync — two layers, the root app first.** The ntfy
   Application runs `automated: prune + selfHeal`, and the root
   `app-of-apps` Application (resource name `root`) self-heals the
   Application manifests themselves — leave either running and the
   scaled-down replica comes back mid-swap (the parent re-applies the
   child's sync policy within its ~3 min reconciliation interval). `root`
   is a bootstrap artifact, not ArgoCD-managed, so its patch sticks; while
   paused no Application manifests sync from git:
   `kubectl patch application root -n argocd --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'`
   `kubectl patch application ntfy -n argocd --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}'`
   (UI equivalent: Applications → root → App Details → disable
   auto-sync, then the same on ntfy.)
2. **Scale ntfy to zero** so nothing writes or subscribes while the
   database is swapped:
   `kubectl scale deployment ntfy -n ntfy --replicas=0`
3. **Create a scratch database owned by the `ntfy` role**
   (as the postgres superuser, via a `postgres:18.3` pod against
   `postgres-rw` — full commands in postgres-backups.md):
   `CREATE DATABASE ntfy_restore OWNER ntfy;`
4. **`pg_restore` into the scratch** with the `ntfy` role credentials
   (`ntfy-db-credentials` secret, namespace `postgres`). No extension
   pre-creation is needed — ntfy's schema is plain tables, unlike honcho.
5. **Verify the scratch:** compare the table inventory and row counts
   against the *live* `ntfy` database (it still exists — you are
   replacing it because it is corrupt or wrong, so it is the reference).
   Spot-check recent `messages` rows against what clients should have.
   **If anything looks wrong, drop the scratch and stop — the live
   database is untouched.**
6. **Promote:** with ntfy still at 0 replicas, drop the live database and
   rename the scratch into place
   (`DROP DATABASE ntfy;` then
   `ALTER DATABASE ntfy_restore RENAME TO ntfy;` — run both against the
   `postgres` maintenance database, not against `ntfy` itself).
7. **Scale up:** `kubectl scale deployment ntfy -n ntfy --replicas=1`.
   On startup, declarative auth reconciles users/tokens/ACLs from env
   automatically; the cache window holds whatever the dump held (up to
   12h of messages).
8. **Resume ArgoCD auto-sync** once the pod is Ready and serving — same
   two Applications, git values restored (ntfy first, then the root;
   the root's self-heal converges any residual drift after that):
   `kubectl patch application ntfy -n argocd --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`
   `kubectl patch application root -n argocd --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'`

## The 4096-byte message limit

ntfy enforces a **4096-byte default message-size limit**. The deployment
deliberately does **not** raise it: raising it is untested upstream
territory, and ntfy's mobile push path (FCM/APNS) is built around the
4KB ceiling — a bigger limit breaks the phone-push contract, which is
the main consumer.

Apprise's ntfy plugin accepts bodies up to **7800 bytes**. The gap is a
trap: a message of 4097–7800 bytes **passes Apprise** (delivered to the
hub) and **fails at ntfy** with HTTP 400. Symptom: the source sees a
successful Apprise response only if reading carefully — the Apprise
response reports the ntfy delivery failure — and the ntfy pod logs show
the rejected oversized message.

Rules of thumb:

- Keep notification bodies under ~4000 bytes. Truncate at the source.
- Debugging a "sent but never arrived" report: check body size first.

---

## Gotchas

**Readiness is DB-blind.** `/v1/health` and `/v1/ready` do not touch
Postgres (in non-clustering mode), so during a Postgres outage the ntfy
pod stays Ready and looks healthy while every publish fails with 5xx.
The `ntfy_db_up` metric exists and would catch it; wiring a Prometheus
alert on it is deferred (below). When publishes fail mysteriously,
check Postgres before anything else.

**The rate-limit stack is layered — three deep.** A `429` can come from
any of: the Traefik `apprise-notify-ratelimit` middleware (average 1200
per minute, burst 120 — evaluated **per Traefik pod**, and there are 2,
so the effective ceiling before 429 is up to ~2× the numbers), the
in-pod nginx STRICT_MODE limiter (10 req/s, burst 20), and ntfy's own
visitor-request-limit (defaults: 60 burst, replenish 1 per 5s ≈ 12
sustained — keyed on the real client IP via `behind-proxy`). The
middleware was sized above ntfy's visitor limits on purpose: a source
hammering through the proxy should hit ntfy's limiter, not blackhole at
the edge. Raise numbers only with that layering in mind.

**Schema upgrades are one-way.** ntfy runs its Postgres migrations at
startup before serving. A newer binary upgrades the schema; an older
binary then refuses to start on it — downgrades are unsupported. Before
any ntfy image bump, trigger a manual backup
(postgres-backups.md → *Triggering a job manually*) and confirm it is
green. Bump the image pin in `apps/ntfy/deployment-ntfy.yaml` only after.

**The database password is dual-secret.** Two SealedSecrets
(`postgres` namespace for CNPG + backups, `ntfy` namespace for the
connection string) must carry the identical password or the pod
CrashLoops with auth failures. See rotation above. There is no
single-source-of-truth fix without CNPG secret-ref support inside
connection strings — the duplication is known and accepted.

**Declarative auth deletes on removal.** Removing a user or token entry
from the SealedSecret deletes it from the database on the next restart —
including any tokens that user had. Treat secret edits as user
management, not config management. (Full semantics in the provisioning
section above.)

**`ntfys://` inside the cluster fails.** The Apprise → ntfy hop is
in-cluster plain HTTP (`ntfy://...@ntfy.ntfy.svc.cluster.local:2586/...`).
`ntfys://` would attempt TLS against the pod and fail the whole group.
TLS terminates at Traefik for external clients only.

---

## Verification

Run these after first deploy, after rotation, or whenever something looks
wrong. Values come from the SealedSecrets — placeholders below; never
paste real values into this doc, tickets, or persistent shell history.

```bash
NTFY_HOST="https://ntfy.taegost.com"
APPRISE_HOST="https://apprise.taegost.com"
TOPIC="apprise-test"
# Bearer token of the apprise service user (sealedsecret-ntfy.yaml, key auth_tokens)
APPRISE_TOKEN="tk_xxxxxxxxxxxxxxxxxxxxxxxxxxxx"
# Throwaway admin bearer token for the taegost user — generate one for the test
# session, or drive the web UI instead of curl where a browser works.
ADMIN_TOKEN="tk_yyyyyyyyyyyyyyyyyyyyyyyyyyyy"
# An Apprise config group key + its per-key Basic pair (set in the Apprise UI,
# stored on the /config PVC — not in git).
KEY="test"
KEY_USER="test-key-user"
KEY_PASS="test-key-password"
```

First boot — confirm declarative provisioning actually ran (users/tokens
created; a malformed `NTFY_AUTH_USERS`/`NTFY_AUTH_TOKENS` list or a breach
of the 60-tokens-per-user cap surfaces here, at startup, not at login):

```bash
kubectl logs deployment/ntfy -n ntfy | grep -iE 'user|token|provision|error'
# Expect lines naming each provisioned user (taegost, apprise) and the
# auth_tokens entries; no parse errors. If provisioning failed, ntfy
# serves with an empty user manager under deny-all — everything 403s —
# so this log check is the fastest way to tell "auth broken" from
# "auth working and correctly denying you".
```

Anonymous traffic is dead on arrival:

```bash
curl -s -o /dev/null -w '%{http_code}\n' "$NTFY_HOST/v1/topics"
# 403

curl -s -o /dev/null -w '%{http_code}\n' "$NTFY_HOST/$TOPIC/sse"
# 403  (cannot even subscribe anonymously)

curl -s -o /dev/null -w '%{http_code}\n' -d "anonymous hello" "$NTFY_HOST/$TOPIC"
# 403  (cannot publish anonymously)
```

The apprise credential is write-only on its own topic — nothing more:

```bash
curl -s -o /dev/null -w '%{http_code}\n' \
  -H "Authorization: Bearer $APPRISE_TOKEN" "$NTFY_HOST/$TOPIC/json"
# 403  (write-only user cannot read)

curl -s -o /dev/null -w '%{http_code}\n' \
  -H "Authorization: Bearer $APPRISE_TOKEN" \
  -d "wrong topic" "$NTFY_HOST/foreign-topic"
# 403  (write-only on apprise-test does not extend to other topics)
```

Admin login and real delivery:

```bash
# 1. Open https://ntfy.taegost.com in a browser, log in as taegost.
#    Expected: the web UI loads, subscribing to apprise-test works.

# 2. With the web client subscribed to apprise-test, publish with a token:
curl -s -o /dev/null -w '%{http_code}\n' \
  -H "Authorization: Bearer $ADMIN_TOKEN" \
  -d "token publish test" "$NTFY_HOST/$TOPIC"
# 200  (and the subscribed web/phone client receives the message)
```

SSE streams survive past Traefik's old 320s write timeout (writeTimeout
is 0 on websecure since the notification-hub work):

```bash
curl -N -H "Authorization: Bearer $ADMIN_TOKEN" "$NTFY_HOST/$TOPIC/sse"
# Event stream stays open past 320s — keepalive comment lines arrive
# periodically. Before the writeTimeout change the stream died at
# exactly 320s. Ctrl-C when convinced.
```

The 4KB ceiling:

```bash
head -c 5000 /dev/zero | tr '\0' 'a' > /tmp/oversize.txt
curl -s -o - -w '\nHTTP %{http_code}\n' \
  -H "Authorization: Bearer $APPRISE_TOKEN" \
  --data-binary @/tmp/oversize.txt "$NTFY_HOST/$TOPIC"
# HTTP 400 — body is a JSON error object reporting the message-size
# limit. Any message strictly larger than 4096 bytes is rejected; the
# Apprise path accepts up to 7800, so 4097–7800 byte bodies reach ntfy
# and die here (see "The 4096-byte message limit" above).
rm /tmp/oversize.txt
```

The same ceiling through the Apprise route (the end-to-end failure
shape — Apprise's 7800-byte plugin limit waves the body through,
ntfy's 4K ceiling rejects it):

```bash
head -c 5000 /dev/zero | tr '\0' 'a' > /tmp/oversize.txt
curl -s -o - -w '\nHTTP %{http_code}\n' \
  -u "$KEY_USER:$KEY_PASS" \
  -H 'Content-Type: text/plain' \
  --data-binary @/tmp/oversize.txt "$APPRISE_HOST/notify/$KEY?tag=$TOPIC"
# The Content-Type makes the raw file the message body — without it curl
# posts form-encoded data, there is no body field, and the size never
# gets tested. The ?tag= satisfies the config-lock tag requirement (a
# 400 would otherwise mean "missing tag", not "oversize").
# curl reports the Apprise-side response (typically 200-with-failure-body
# or a 4xx/5xx carrying the upstream ntfy error — record whichever shape
# the deployed pair produces here); the notification does NOT arrive on
# the subscribed client. The exact shape is the deliverable: it is what
# a source sending a >4K body through Apprise will see in its logs.
rm /tmp/oversize.txt
```

The Apprise API surface (`/notify/{key}`, per-key Basic):

```bash
curl -s -o /dev/null -w '%{http_code}\n' \
  -u "$KEY_USER:$KEY_PASS" \
  -d "body=e2e test notification" -d "tag=$TOPIC" "$APPRISE_HOST/notify/$KEY"
# 200  (and the notification lands on the apprise-test topic — subscribed
#       client receives it)

curl -s -o /dev/null -w '%{http_code}\n' \
  -u "$KEY_USER:wrong-password" \
  -d "body=should fail" -d "tag=$TOPIC" "$APPRISE_HOST/notify/$KEY"
# 401

# Burst: ~400 in-flight requests. The edge middleware allows 1200/min
# average, burst 120 — evaluated per Traefik pod, and there are 2, so the
# burst has to exceed ~240 concurrent to trip it. The in-pod nginx
# limiter (10 req/s, burst 20) trips first and also 429s:
for i in $(seq 1 400); do
  curl -s -o /dev/null -w '%{http_code}\n' \
    -u "$KEY_USER:$KEY_PASS" \
    -d "body=burst $i" -d "tag=$TOPIC" "$APPRISE_HOST/notify/$KEY" &
done | sort | uniq -c; wait
# Mostly 200, then a block of 429. A 429 alone does not say WHICH limiter
# answered — attribute it by re-running one burst request with -si while
# the 429s are still flowing and reading the response headers:
#   - `Retry-After: 60` + `Cache-Control: no-store` + a JSON/text error
#     body = the in-pod nginx limiter (apprise's own 429 page).
#   - Plain-text body ("Too Many Requests" or "No bursty traffic
#     allowed", `X-Retry-In` when present, no Cache-Control) = the
#     Traefik edge middleware — the one this test exists to observe.

# Stateless publishing is disabled — the payload must never carry URLs:
curl -s -o /dev/null -w '%{http_code}\n' \
  -u "$KEY_USER:$KEY_PASS" \
  -d "urls=ntfy://example@ntfy.ntfy.svc.cluster.local:2586/x" \
  -d "body=stateless attempt" "$APPRISE_HOST/notify"
# 4xx  (403 from upstream: APPRISE_STATELESS_MODE=disabled)
```

Apprise state survives a restart (the `/config` PVC works):

```bash
kubectl rollout restart deployment apprise -n apprise
kubectl wait --for=condition=available --timeout=180s deployment/apprise -n apprise
# deployment.apprise/apprise condition met
# Re-run the /notify/$KEY e2e POST above — 200, notification delivered.
```

Public DNS resolves both hostnames to the cluster edge:

```bash
dig +short ntfy.taegost.com apprise.taegost.com
# <cluster public IP> twice
```

Manual backup round-trip (full suspend-then-trigger procedure in
postgres-backups.md; the one-liner is fine outside the 04:30 window):

```bash
kubectl create job --from=cronjob/ntfy-db-backup -n postgres ntfy-backup-verify
kubectl wait --for=condition=complete --timeout=900s job/ntfy-backup-verify -n postgres
kubectl logs job/ntfy-backup-verify -n postgres | tail -2
# Backup OK: db=ntfy file=/backups/ntfy-YYYYMMDD-HHMMSS.dump size=...B retained=...
kubectl delete job ntfy-backup-verify -n postgres
```

Declarative self-heal: restart ntfy against its **existing**
database — auth state must come out identical:

```bash
kubectl rollout restart deployment ntfy -n ntfy
kubectl wait --for=condition=available --timeout=300s deployment/ntfy -n ntfy
# deployment.ntfy/ntfy condition met
# Log back into the web UI with the same credentials, re-run any of the
# 403/200 checks above — same results, nothing drifted.
```

---

## Boundaries and known gaps

### iOS phone client caveat

Selecting the **iOS app** as a phone client additionally requires
server-side `upstream-base-url: https://ntfy.sh` in `server.yml` (a
ConfigMap + rollout change — iOS instant delivery polls through
ntfy.sh). Android and the web UI do not need it. If/when an iOS client
is adopted, make that change deliberately with the backup-before-image-
bump caution in mind (it is a server.yml edit, not an image bump).

### Cluster-down alert path — deferred

The hub runs **in** the cluster, so it cannot report the cluster being
down. An out-of-cluster watchdog is a separate, unsolved problem —
tracked as open question 1 in
[issue #105](https://github.com/Taegost/homelab-k8s/issues/105) with its
own follow-up issue. Sources wire up in follow-up PRs regardless.
