---
title: "Verify Docker Hub tag digests via the registry API, not docker manifest inspect"
date: 2026-12-13
category: best-practices
module: image-digest-verification
problem_type: best_practice
component: development_workflow
severity: medium
applies_when:
  - "A pre-merge gate must confirm a mutable Docker Hub tag (e.g. sandbox v1) still points at a pinned build (e.g. v1.2.0) before rolling a Deployment"
  - "Plans mandate re-checking image digests at execution time (recurring gate in this repo, e.g. hermes cutover plans)"
  - "Any tag-identity or digest comparison against Docker Hub (registry-1.docker.io)"
symptoms:
  - "docker manifest inspect --verbose emits a JSON array of per-architecture descriptors, not an object with a Descriptor key, so a python json.load()['Descriptor']['digest'] one-liner dies with TypeError (list indices must be integers or slices, not str)"
  - "Both tag digest extractions fail identically and yield empty strings, so the shell equality check prints DIGEST-MATCH on unverified data — a false positive that passes the merge gate"
root_cause: wrong_api
resolution_type: workflow_improvement
related_components: [tooling]
tags: [docker-hub, registry-api, digest-verification, image-pinning, mutable-tags, false-positive, shell-comparison, pre-merge-gate]
---

# Verify Docker Hub tag digests via the registry API, not docker manifest inspect

## Context

The homelab-k8s repo rolls Deployments pinned to Docker Hub tags, and some of those tags are **mutable** — weekly CI rebuilds move floating tags (e.g. `v1`) so the tag that pointed at build A last week can point at build B today. Plans therefore mandate re-checking tag identity **at execution time**: before rolling, confirm the floating tag still resolves to the same build as the specific version tag (e.g. `v1` == `v1.2.0`) by comparing digests.

The obvious way to get a tag's digest from the shell is `docker manifest inspect`. That command has two properties that make it a poor fit for a verification gate:

- Its JSON output **shape varies by flag and by image**: with `--verbose` it emits a JSON **array** of per-architecture descriptors (each with its own per-arch digest, no single canonical value); without it, the object nests the digest under `Descriptor.digest`. Single-arch and multi-arch images differ too.
- A parse failure inside `$(...)` does not fail the script. The command substitution just yields an **empty string** and execution continues.

Both traps fired at once during the 2026-12-13 hermes sandbox/agent cutover check: `--verbose` output was piped to a dict-expecting one-liner, both tag parses raised `TypeError: list indices must be integers or slices, not str`, both variables came back empty, and the shell comparison `[ "$V1" = "$V120" ]` compared empty to empty — then echoed `DIGEST-MATCH: v1 == v1.2.0`. The gate **passed on unverified data**. (The cutover itself was fine — the digests were re-verified with the registry-API method below and matched the plan's recorded values byte-for-byte.)

## Guidance

Two practices, applied together:

### 1. Get the digest from the Docker Hub registry API, not from `docker manifest inspect`

The registry API returns the tag's canonical digest in the `Docker-Content-Digest` **response header** — a stable contract regardless of image architecture, and it works anonymously for public repos. Two requests per tag:

```bash
# 1. Anonymous pull token for the repo (public repos need no credentials)
T=$(curl -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:taegost/hermes-sandbox:pull" | python3 -c "import json,sys;print(json.load(sys.stdin)['token'])")

# 2. HEAD the manifest with Accept headers for ALL manifest media types;
#    the Docker-Content-Digest response header is the tag's canonical digest
curl -sI -H "Authorization: Bearer $T" \
  -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
  "https://registry-1.docker.io/v2/taegost/hermes-sandbox/manifests/v1" | grep -i '^docker-content-digest'
```

Details that matter:

- **The `Accept` header must list the multi-arch types** (`oci.image.index` and `docker.distribution.manifest.list.v2`) alongside the single-manifest types. Omitting them makes the registry fall back to a single-architecture manifest served **under a different digest**, and two tags pointing at the same build will appear to disagree.
- Multi-arch images return the **index digest** — the same value Docker Hub displays on the tag page, which makes it easy to sanity-check manually.
- Strip the trailing `\r` if you capture the header into a variable (HTTP headers are CRLF-terminated).
- Other registries follow the same pattern with different endpoints and token flows (GHCR: `ghcr.io/token`, per-host registry endpoint), so the technique generalizes; the exact auth URL is registry-specific.

### 2. Make the verification gate fail closed

Any script whose pass/fail depends on **extracted values** must abort when extraction fails, instead of letting an empty sentinel flow into the comparison:

- Run with `set -euo pipefail`.
- After each extraction, explicitly check the value is non-empty and exit non-zero if not.
- Treat a digest comparison as pass only on an explicit match; mismatch or missing data both exit non-zero.

A gate whose failure mode yields a sentinel value that compares equal to another sentinel is worse than no gate — it manufactures confidence.

## Why This Matters

- **The failure class is symmetric parse failure**: two independent parses fail the same way, produce the same empty sentinel, and the comparison `"" = ""` is true. Nothing in the output hints anything was skipped — the script prints the success line. A human reviewer reading the transcript sees "DIGEST-MATCH" and moves on.
- **Mutable tags make the cost real**: if `v1` had been rebuilt by CI between planning and execution, the false-positive gate would have rolled a Deployment to a build nobody reviewed — in a repo where `main` is the live cluster state.
- **Header-carried values beat CLI-parsed values** for gates: a response header like `Docker-Content-Digest` has one format, one location, and no flag-dependent nesting. `docker manifest inspect` output shape changes with `--verbose`, with `--insecure`, and between single-arch and multi-arch images, so every parse written against it is a bet on a combination of flags and image type.
- **Fail-closed is cheap**: two `[[ -n ... ]]` checks turn a silent false pass into a loud script exit, which is exactly what a pre-merge gate is for.

## When to Apply

- **Before rolling any Deployment whose image tag is mutable** — floating major tags (`v1`, `v3`), `stable`, or any tag weekly CI republishes — re-check tag identity at execution time, as plan steps already mandate.
- **Any shell script that compares two extracted values as a pass/fail gate** (digests, checksums, version strings, IDs): add non-empty guards on every extracted value before the comparison.
- **Pre-merge verification in the GitOps flow generally**: prefer commands whose answer arrives in a header, a fixed field, or an exit code over commands whose output shape depends on flags or on the shape of the data (manifest type, architecture count).
- **Any registry with a token auth flow** (Docker Hub, GHCR, Quay) when you need a tag's canonical digest without `docker pull`-ing it.

## Examples

### Before — the broken gate (false positive)

```bash
# Both parses hit: TypeError: list indices must be integers or slices, not str
# (--verbose output is a JSON ARRAY of per-arch descriptors, not an object)
V1=$(docker manifest inspect --verbose taegost/hermes-sandbox:v1 \
      | python3 -c "import json,sys;print(json.load(sys.stdin)['Descriptor']['digest'])")   # → ""
V120=$(docker manifest inspect --verbose taegost/hermes-sandbox:v1.2.0 \
      | python3 -c "import json,sys;print(json.load(sys.stdin)['Descriptor']['digest'])")   # → ""

# Empty == empty → true → prints success on unverified data
[ "$V1" = "$V120" ] && echo "DIGEST-MATCH: v1 == v1.2.0"
# DIGEST-MATCH: v1 == v1.2.0        ← false-positive merge-gate pass
```

Three defects compound: wrong shape assumption (`['Descriptor']` on an array), no `set -e` (the TypeError in command substitution does not stop the script), and no non-empty check before the comparison.

### After — registry API + fail-closed gate

```bash
#!/usr/bin/env bash
# Pre-roll image verification: floating tag must equal the pinned tag's digest.
set -euo pipefail

repo="taegost/hermes-sandbox"

digest_for_tag() {
  local tag="$1" token
  token=$(curl -fsSL "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" \
          | python3 -c "import json,sys;print(json.load(sys.stdin)['token'])")
  # Accept ALL manifest media types — omitting the index/list types makes the
  # registry return a single-arch manifest under a DIFFERENT digest.
  curl -fsSI -H "Authorization: Bearer ${token}" \
    -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
    "https://registry-1.docker.io/v2/${repo}/manifests/${tag}" \
    | grep -i '^docker-content-digest' | awk '{print $2}' | tr -d '\r'
}

V1=$(digest_for_tag v1)
V120=$(digest_for_tag v1.2.0)

# Fail closed: an empty extraction aborts instead of comparing sentinels.
[[ -n "$V1" && -n "$V120" ]] || { echo "FATAL: digest extraction failed (v1='${V1:-}' v1.2.0='${V120:-}')" >&2; exit 1; }

if [ "$V1" = "$V120" ]; then
  echo "DIGEST-MATCH: v1 == v1.2.0 == ${V1}"
else
  echo "FATAL: tag drift — v1=${V1} v1.2.0=${V120}" >&2
  exit 1
fi
```

### Verified live (2026-12-13)

| Image:tag | Digest (index digest for multi-arch) |
|---|---|
| `taegost/hermes-sandbox:v1` | `sha256:c096129fcd909fd179129449701b80d36e8315830d03c60011e283505d974823` |
| `taegost/hermes-sandbox:v1.2.0` | `sha256:c096129fcd909fd179129449701b80d36e8315830d03c60011e283505d974823` — byte-identical to `v1`, same build |
| `taegost/hermes-agent:v3.0.0` | `sha256:d6dc370ce3799029fb339afcf0c845283e3b372524641bfb39234cfc4dedc234` |

The `hermes-sandbox` result is the same value Docker Hub shows on the tag page, confirming the index-digest semantics.

## Related

- `apps/hermes-agent/README.md` → "Image pull policy" — explains why the mutable tags (`v3` agent, `v1` sandbox) need `Always` but not how to verify what a mutable tag currently points to; this doc is the how.
- `docs/solutions/conventions/hermes-agent-ssh-sandbox-deployment-pattern.md` — the sandbox pattern behind the mutable-tag model.
- `docs/solutions/best-practices/fastcrw-major-version-upgrade-traps.md` — related image-verification friction under a major upgrade.
- `docs/plans/2026-12-13-002-feat-hermes-v1-0-2-webapp-cutover-plan.md` and its origin brief prescribe `docker manifest inspect` for their digest-check steps — when executing such steps, use the registry-API method above (the plans' recorded digests were confirmed byte-identical via this method on 2026-12-13).
- Homelab-k8s issues #101 (image path verification) and #103 (WUD container-update dashboard — would consume digest-comparison logic).
