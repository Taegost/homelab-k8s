---
title: "Chromium fails to launch in container — crashpad '--database is required' under readOnlyRootFilesystem"
date: 2026-12-11
category: runtime-errors
module: fastcrw
problem_type: runtime_error
component: chrome-stealth
symptoms:
  - browserless returns HTTP 500 Internal Server Error on CDP WebSocket connect
  - "chrome_crashpad_handler: --database is required" in chrome-stealth logs
  - "socket.cc(120) recvmsg: Connection reset by peer (104)" after the crashpad line
  - "Error: Failed to launch the browser process!" with a pptr.dev troubleshooting link
  - fastCRW engine logs show "CDP connect failed error=HTTP error: 500" on the chrome tier while lower tiers (plain HTTP, impersonated, LightPanda) work
root_cause: environment_error
resolution_type: config_change
severity: high
tags: [fastcrw, chrome-stealth, browserless, chromium, crashpad, readonly-root-filesystem, security-context]
---

# Chromium fails to launch — crashpad `--database is required` under `readOnlyRootFilesystem`

## Problem

The chrome-stealth Deployment (browserless v2, `ghcr.io/browserless/chromium`)
passes its health checks and accepts WebSocket connections, but every attempt
to actually start a browser session fails. fastCRW's renderer ladder escalates
correctly up to the chrome tier, then the CDP handshake to
`ws://chrome-stealth.fastcrw.svc.cluster.local:3000/chromium` returns
HTTP 500. The scrape silently falls back to the previous tier (LightPanda),
so the failure is easy to miss unless you read chrome-stealth logs or force a
JS-heavy URL that only the chrome tier can render.

## Symptoms

From `kubectl logs -n fastcrw deploy/chrome-stealth` (one burst per connect
attempt):

```
chrome_crashpad_handler: --database is required
Try 'chrome_crashpad_handler --help' for more information.
[118:118:ERROR:socket.cc(120)] recvmsg: Connection reset by peer (104)
Error: Failed to launch the browser process!
```

Optionally also:

```
Issue calling error hook: "TypeError: Invalid URL". Did you set a working
ERROR_ALERT_URL env variable?
```

(The ERROR_ALERT_URL line is unrelated noise — browserless failing to notify
an alert webhook that was never configured.)

From the fastCRW side, the engine log shows the escalation reaching chrome
and the connect failing:

```
CDP connect failed error=HTTP error: 500 Internal Server Error
```

## What Didn't Work

- **Upstream issue search** — nothing in browserless/browserless matched
  `crashpad`; the failure is environment-specific (read-only root fs), not a
  browserless bug.
- **`DEFAULT_LAUNCH_ARGS` env var** — browserless v1 had it; v2 removed it.
  Chrome flags now arrive only per-request via the `launch` JSON object on
  the WebSocket connect URL, which the fastCRW engine builds itself
  (`launch={"stealth":true}`) with no config knob to extend
  (`crw-core` `ChromeConfig` has no launch-args field). So
  `--disable-crashpad` cannot be injected from the manifest.
- **Checking ownership** — `$HOME` (`/home/blessuser`) is already owned by
  uid 999 (`blessuser`), the same user the container runs as. Ownership is
  not the problem; the read-only root filesystem is.
- **Auth/token angle** — an earlier failure layer (browserless 401s from a
  malformed token) produces a *different* signature: HTTP 401 and
  "Unauthorized" in logs, no crashpad lines. Fix the token first if present;
  this doc covers the layer *after* auth passes.

## Solution

Add `HOME=/tmp` to the chrome-stealth container env
(`apps/fastcrw/deployment-chrome-stealth.yaml`), pointing Chromium at the
writable `/tmp` emptyDir the Deployment already mounts:

```yaml
          env:
            # Chromium's crashpad handler writes its database under $HOME/.config.
            # The image defaults HOME to /home/blessuser, which sits on the
            # read-only root filesystem — every browser launch dies with
            # "chrome_crashpad_handler: --database is required" and browserless
            # returns HTTP 500 on CDP connect. Redirect HOME to the writable
            # /tmp emptyDir. browserless v2 removed DEFAULT_LAUNCH_ARGS, so
            # Chrome flags (--disable-crashpad) can't be injected via env —
            # the HOME redirect is the only container-side fix.
            - name: HOME
              value: /tmp
```

The `/tmp` emptyDir (alongside the `/dev/shm` one) was already in the
manifest — no volume changes needed.

## Why This Works

Chromium spawns a `chrome_crashpad_handler` child process at startup and
tells it where to keep its crash database, defaulting to a path derived from
`$HOME` (`$HOME/.config/...`). Under `readOnlyRootFilesystem: true` that
path is on the immutable container layer, so:

1. crashpad can't create/open its database,
2. the handler is spawned without a valid `--database` argument and exits
   instantly with `--database is required`,
3. Chrome's control socket to the dead handler resets
   (`socket.cc recvmsg: Connection reset by peer`),
4. the browser process aborts, and browserless surfaces it as
   `Failed to launch the browser process!` / HTTP 500 on the connect
   endpoint.

Redirecting `HOME` to the writable emptyDir gives crashpad a creatable
database path, so the handler survives and Chrome starts normally. The
redirect is safe for the browserless Node app itself: runtime artifacts
under `$HOME` are caches and per-session scratch, all fine on ephemeral
pod-local storage.

Verified by experiment in the live container — repro and fix, same binary
browserless launches (`/usr/local/bin/playwright-browsers/chromium-1161/...`):

```
# default HOME → exact production failure signature
$ chromium --headless --no-sandbox --disable-gpu --dump-dom about:blank
chrome_crashpad_handler: --database is required
[118:118:ERROR:socket.cc(120)] recvmsg: Connection reset by peer (104)

# HOME=/tmp → clean launch, DOM returned
$ HOME=/tmp chromium --headless --no-sandbox --disable-gpu --dump-dom about:blank
<html><head></head><body></body></html>
```

(Dbus "Failed to connect to the bus" lines with `HOME=/tmp` are normal
container noise, not errors.)

## Prevention

- **Any container that launches Chromium with `readOnlyRootFilesystem: true`
  needs a writable `HOME`.** Make this part of the security-context audit
  checklist for browser images: writable `/tmp` (emptyDir), writable
  `/dev/shm` (Memory emptyDir, sized for tabs), and `HOME` pointed at the
  writable path.
- **Don't trust health checks to prove a browser service works.** browserless
  health is HTTP-level; the browser only launches per-session. After
  deploying or re-sealing chrome-stealth credentials, force the top tier
  once and watch its logs:
  scrape a JS-only page (e.g. `https://quotes.toscrape.com/js/`) and confirm
  the engine log shows the chrome renderer succeeding rather than escalating
  or falling back.
- **Failure layers stack.** This tier failed 401 (malformed token in
  `CHROME_WS_URL`) for months before the launch failure was reachable. When
  a tier has *never* worked, expect to fix one layer, re-test, and find the
  next. Verify each layer individually instead of assuming a single root
  cause.
- **Confirm writability, not ownership.** `ls -ld $HOME` showing the
  container's own uid means nothing under a read-only root fs. Test with
  `touch $HOME/x && echo ok` (via `kubectl exec`) — "Read-only file system"
  is the answer that matters.

## Related

- `apps/fastcrw/deployment-chrome-stealth.yaml` — the fix
- `docs/solutions/best-practices/fastcrw-major-version-upgrade-traps.md` —
  upgrade traps for the fastCRW stack (browserless v1→v2 token format,
  `DEFAULT_LAUNCH_ARGS` removal context)
- `docs/solutions/conventions/fastcrw-multi-service-deployment-pattern.md` —
  the fastcrw/lightpanda/chrome-stealth three-Deployment layout
- `docs/fastcrw-mcp.md` — renderer ladder and tier behavior
