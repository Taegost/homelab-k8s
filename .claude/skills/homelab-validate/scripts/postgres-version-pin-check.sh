#!/usr/bin/env bash
# Verify exact Postgres version lockstep across the CNPG cluster and every
# nightly db-backup CronJob.
#
# WHY EXACT LOCKSTEP:
# The backup jobs run pg_dump against the CNPG server. pg_dump refuses (or
# produces dumps of degraded fidelity) when its major version is older than
# the server's, so a half-applied bump — cluster image updated, one of the
# backup CronJob images left behind — breaks EVERY nightly dump for that
# app, and nothing alerts until a restore is attempted (PR 92 review,
# Issue 90). The repo rule is therefore EXACT tag equality across the
# cluster `imageName` and all backup job images, not just same-major.
#
# INPUT HANDLING (adapted from smb-iocharset-check.sh):
#   - Invoked by the pre-commit hook when the CNPG cluster manifest or any
#     apps/*/cronjob-*-db-backup.yaml is STAGED. In that case the relevant
#     files are read from the INDEX (`git show ":<path>"`) — what will
#     actually be committed — so unstaged drift cannot mask or fake a
#     result. Files that exist only in HEAD are read at their index
#     content, which is identical to what the commit will contain.
#   - Nothing relevant staged (human ran the script by hand): falls back to
#     the WORKING TREE so the script is runnable outside a commit and also
#     catches untracked scratch files. The pre-commit hook's filename
#     gating means unrelated commits never invoke it at all.
#   - The check always evaluates the WHOLE relevant file set (cluster +
#     every backup job), because lockstep is a fleet property: staging only
#     the cluster still compares it against all backup jobs.
# Usage: ./postgres-version-pin-check.sh
set -euo pipefail

echo "=== Postgres Version Pin Check ==="

REPO_ROOT=$(git rev-parse --show-toplevel)
CLUSTER_REL="apps/postgres/cluster-postgres.yaml"

# The relevant file set: the CNPG cluster manifest plus every db-backup
# CronJob under apps/ — union of THREE sources:
#   1. the working tree (find),
#   2. whatever relevant paths are STAGED: a newly added backup CronJob may
#      exist only in the index (staged before the working tree is written,
#      or created by the hook caller), and omitting it would let a skewed
#      half-applied bump pass,
#   3. every relevant path TRACKED in the index (git ls-files): a tracked
#      job deleted from the working tree WITHOUT staging the deletion
#      appears in neither list above, yet its index copy is exactly what
#      the commit would ship — omitting it would let a stale-tag job be
#      committed unchallenged (PR 92 review).
# Staged mode reads the index copy of each path (identical to the commit);
# manual mode still skips paths absent from the working tree.
# Paths are root-relative to match git's view; sorted for stable output.
declare -A pathset
pathset["$CLUSTER_REL"]=1
while IFS= read -r -d '' f; do
  pathset["${f#"$REPO_ROOT"/}"]=1
done < <(find "$REPO_ROOT/apps" -name 'cronjob-*-db-backup.yaml' -print0 2>/dev/null)
while IFS= read -r -d '' f; do
  case "$f" in
    apps/*/cronjob-*-db-backup.yaml) pathset["$f"]=1 ;;
  esac
done < <(git diff --cached --name-only -z --diff-filter=ACMR || true)
while IFS= read -r -d '' f; do
  case "$f" in
    apps/*/cronjob-*-db-backup.yaml) pathset["$f"]=1 ;;
  esac
done < <(git ls-files -z -- 'apps/*/cronjob-*-db-backup.yaml' 2>/dev/null || true)
rel_paths=()
while IFS= read -r -d '' f; do
  rel_paths+=("$f")
done < <(printf '%s\0' "${!pathset[@]}" | sort -z)

if [ ${#rel_paths[@]} -eq 0 ] || { [ ${#rel_paths[@]} -eq 1 ] && [ ! -e "$REPO_ROOT/$CLUSTER_REL" ] && ! git cat-file -e ":$CLUSTER_REL" 2>/dev/null; }; then
  echo "PASS: no CNPG cluster manifest or db-backup CronJobs in the repo"
  exit 0
fi

# Mode selection: staged mode iff any relevant path is staged (added,
# copied, modified, renamed — deletions are excluded so a staged-deleted
# file is simply absent from the index below, degrading gracefully).
staged=0
while IFS= read -r -d '' f; do
  case "$f" in
    "$CLUSTER_REL"|apps/*/cronjob-*-db-backup.yaml)
      staged=1
      break
      ;;
  esac
done < <(git diff --cached --name-only -z --diff-filter=ACMR || true)

# The version-extraction and comparison logic lives in ONE python program
# written to a temp file; a copy-pasted second copy would drift.
CHECKER=$(mktemp /tmp/postgres-version-pin-check.XXXXXX.py)
trap 'rm -f "$CHECKER"' EXIT
cat > "$CHECKER" <<'PYEOF'
import sys
import yaml

failures = []
entries = []  # (display_path, role, [(image, tag)])

def extract_tag(img):
    # Version = the tag after the colon in the LAST path segment:
    # ghcr.io/cloudnative-pg/postgresql:18.3 -> 18.3,
    # postgres:18.3 -> 18.3, registry:5000/postgres:18.3 -> 18.3.
    # The colon is recognized only inside the final segment because a
    # registry PORT is not a tag: splitting on the final colon anywhere
    # read the port of a tagless "registry:5000/postgres" back as version
    # "5000/postgres", and two such images then "matched" instead of
    # failing (PR 92 review). Digest-pinned or tagless images cannot
    # participate in textual lockstep and are rejected explicitly rather
    # than letting the hex digest fail the equality test with a baffling
    # message.
    if not img or not isinstance(img, str):
        return None, 'missing image'
    if '@' in img:
        return None, f'digest-pinned image "{img}" — version lockstep needs a plain tag'
    repo = img.rsplit('/', 1)[-1]
    if ':' not in repo:
        return None, f'image "{img}" has no version tag'
    tag = repo.rsplit(':', 1)[1]
    if not tag:
        return None, f'image "{img}" has an empty tag'
    return tag, None

# argv: path role display_path, repeated. Paths are pre-materialized by the
# bash wrapper (staged files were dumped to temp blobs, working-tree files
# read in place), so python never touches git.
args = sys.argv[1:]
for i in range(0, len(args), 3):
    path, role, display = args[i], args[i + 1], args[i + 2]
    try:
        with open(path) as fh:
            text = fh.read()
    except OSError as e:
        failures.append(f'{display}: unreadable ({e})')
        continue

    try:
        raw = list(yaml.safe_load_all(text))
    except yaml.YAMLError as e:
        failures.append(f'{display}: invalid YAML ({e})')
        continue

    docs = []
    for doc in raw:
        if not doc:
            continue
        if doc.get('kind') == 'List':
            docs.extend(item for item in (doc.get('items') or []) if item)
        else:
            docs.append(doc)

    if role == 'cluster':
        found = []
        for doc in docs:
            spec = doc.get('spec') or {}
            img = spec.get('imageName')
            if img:
                found.append(img)
        if not found:
            failures.append(f'{display}: no spec.imageName found — cannot establish the lockstep reference version')
            continue
        imgs = []
        for img in found:
            tag, err = extract_tag(img)
            if err:
                failures.append(f'{display}: {err}')
                continue
            imgs.append((img, tag))
        if imgs:
            entries.append((display, 'cluster', imgs))
    else:  # job
        imgs = []
        names = []
        errs_before = len(failures)
        for doc in docs:
            if doc.get('kind') != 'CronJob':
                continue
            name = doc.get('metadata', {}).get('name', 'unknown')
            names.append(name)
            try:
                containers = (doc['spec']['jobTemplate']['spec']['template']['spec']['containers'])
            except (KeyError, TypeError):
                failures.append(f'{display}: CronJob/{name} has no jobTemplate pod containers — cannot check its image')
                continue
            for c in containers:
                img = c.get('image')
                tag, err = extract_tag(img)
                if err:
                    failures.append(f'{display}: CronJob/{name} {err}')
                    continue
                cname = c.get('name', 'unknown')
                imgs.append((img, tag, cname))
        # Generic catch-all only when nothing else explained the gap —
        # avoids a redundant second failure beside the specific error.
        if names and not imgs and len(failures) == errs_before:
            failures.append(f'{display}: CronJob found but no container images extracted')
        if imgs:
            entries.append((display, 'job', imgs))

if not entries:
    for f in failures:
        print(f'    FAIL: {f}')
    print('FAIL: no version tags extracted')
    sys.exit(1)

clusters = [(d, imgs) for d, role, imgs in entries if role == 'cluster']
jobs = [(d, imgs) for d, role, imgs in entries if role == 'job']

# Reference = the cluster's tag; without a cluster manifest (deleted, or a
# fresh tree), jobs are compared pairwise so a half-bumped fleet still
# fails instead of silently passing.
if clusters:
    reference = clusters[0][1][0][1]
    ref_source = clusters[0][0]
else:
    reference = jobs[0][1][0][1]
    ref_source = jobs[0][0]

for display, imgs in clusters:
    print(f'  {display}')
    for img, tag in imgs:
        if tag != reference:
            failures.append(f'{display}: cluster imageName "{img}" -> tag {tag} differs from reference {reference} (set in {ref_source})')
        else:
            print(f'    CLUSTER "{img}" -> pin {tag}')

for display, imgs in jobs:
    print(f'  {display}')
    for img, tag, cname in imgs:
        if tag != reference:
            failures.append(
                f'{display}: container {cname} image "{img}" -> tag {tag} does not match '
                f'cluster pin {reference} (repo rule: exact lockstep — pg_dump older than the '
                f'server major breaks every nightly dump with no alerting)')
        else:
            print(f'    pg_dump container {cname} "{img}" -> pin {tag}')

for f in failures:
    print(f'    FAIL: {f}')

if failures:
    print(f'FAIL: {len(failures)} version-pin problem(s); reference pin {reference} (from {ref_source})')
    sys.exit(1)

total_jobs = sum(len(imgs) for _, imgs in jobs)
print(f'PASS: CNPG cluster + {total_jobs} backup job image(s) at exact lockstep {reference}')
PYEOF

# Materialize each relevant file per mode, then run ONE checker invocation.
# argv triples: <materialized-path> <role> <display-path>.
args=()
blobs=()
missing_index=0
for rel in "${rel_paths[@]}"; do
  role=cluster
  [ "$rel" = "$CLUSTER_REL" ] || role=job
  if [ "$staged" -eq 1 ]; then
    # Only files present in the index participate in staged mode; a staged
    # deletion (or untracked scratch file) is excluded — the commit simply
    # will not contain it.
    if git cat-file -e ":$rel" 2>/dev/null; then
      BLOB=$(mktemp /tmp/postgres-version-pin-check.XXXXXX.yaml)
      git show ":$rel" > "$BLOB" 2>/dev/null
      args+=("$BLOB" "$role" "$rel")
      blobs+=("$BLOB")
    elif [ "$role" = "cluster" ]; then
      missing_index=1
    fi
  else
    [ -e "$REPO_ROOT/$rel" ] || continue
    args+=("$REPO_ROOT/$rel" "$role" "$rel")
  fi
done

if [ "$staged" -eq 1 ] && [ "$missing_index" -eq 1 ]; then
  echo "  NOTE: $CLUSTER_REL is not in the index (staged for deletion?) — comparing backup jobs against each other"
fi

rc=0
result=$(python3 "$CHECKER" "${args[@]}" 2>&1) || rc=$?
echo "$result"

rm -f "${blobs[@]}" 2>/dev/null || true

exit "$rc"
