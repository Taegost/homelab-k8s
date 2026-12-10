#!/usr/bin/env bash
# Verify exact version lockstep between every database engine's cluster
# image pin and the nightly db-backup CronJobs, pairing each job by its
# container image prefix:
#
#   CNPG (PostgreSQL): apps/postgres/cluster-postgres.yaml `spec.imageName`
#     <-> backup CronJobs running CNPG/postgres images
#     (ghcr.io/cloudnative-pg/*, bare `postgres`, or any registry path
#     ending in /postgres) — pg_dump lockstep.
#
#   PSMDB (MongoDB): apps/percona-mongodb/perconaservermongodb-mongodb.yaml
#     `spec.image` <-> backup CronJobs running percona/percona-server-mongodb
#     images — mongodump lockstep.
#
# WHY EXACT LOCKSTEP:
# The backup jobs run the dump client (pg_dump / mongodump) against the
# server. A dump client refuses (or produces dumps of degraded fidelity)
# when its major version is older than the server's, so a half-applied
# bump — cluster image updated, one of the backup CronJob images left
# behind — breaks EVERY nightly dump for that app, and nothing alerts
# until a restore is attempted (PR 92 review, Issue 90). The repo rule is
# therefore EXACT tag equality between each engine's cluster pin and that
# engine's backup job images, not just same-major. Engines are compared
# only within their own pair — a mongo job is never measured against the
# postgres pin or vice versa.
#
# The engine registry is a CLOSED set: an unrecognized image prefix FAILs
# with an "unknown engine" error instead of being skipped, so a new
# engine's backup jobs cannot ship without teaching this check the pairing
# (the check must never be extendable by accident). Adding an engine
# means: a classification branch in the python `classify_engine`, an entry
# in ENGINE_LABELS/ENGINE_REFS, a role in the bash materialization loop,
# and the corresponding field read in the python reference parsing — all
# in this one file.
#
# INPUT HANDLING (adapted from smb-iocharset-check.sh):
#   - Invoked by the pre-commit hook when either cluster reference manifest
#     or any apps/*/cronjob-*-db-backup.yaml is STAGED. In that case the
#     relevant files are read from the INDEX (`git show ":<path>"`) — what
#     will actually be committed — so unstaged drift cannot mask or fake a
#     result. Files that exist only in HEAD are read at their index
#     content, which is identical to what the commit will contain.
#   - Nothing relevant staged (human ran the script by hand): falls back to
#     the WORKING TREE so the script is runnable outside a commit and also
#     catches untracked scratch files. The pre-commit hook's filename
#     gating means unrelated commits never invoke it at all.
#   - The check always evaluates the WHOLE relevant file set (both cluster
#     references + every backup job), because lockstep is a fleet property:
#     staging only one cluster still compares it against all of that
#     engine's backup jobs.
# Usage: ./db-version-pin-check.sh
set -euo pipefail

echo "=== DB Version Pin Check ==="

REPO_ROOT=$(git rev-parse --show-toplevel)
CNPG_REL="apps/postgres/cluster-postgres.yaml"
PSMDB_REL="apps/percona-mongodb/perconaservermongodb-mongodb.yaml"

# The relevant file set: both cluster reference manifests plus every
# db-backup CronJob under apps/ — union of THREE sources:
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
pathset["$CNPG_REL"]=1
pathset["$PSMDB_REL"]=1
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

# Reference manifests that exist NOWHERE (deleted without staging, or a
# fresh tree) are dropped here; jobs always participate. The early exit
# fires only when nothing relevant remains at all.
rel_paths=()
while IFS= read -r -d '' f; do
  case "$f" in
    "$CNPG_REL"|"$PSMDB_REL")
      if [ -e "$REPO_ROOT/$f" ] || git cat-file -e ":$f" 2>/dev/null; then
        rel_paths+=("$f")
      fi
      ;;
    *) rel_paths+=("$f") ;;
  esac
done < <(printf '%s\0' "${!pathset[@]}" | sort -z)

if [ ${#rel_paths[@]} -eq 0 ]; then
  echo "PASS: no database cluster manifests or db-backup CronJobs in the repo"
  exit 0
fi

# Mode selection: staged mode iff any relevant path is staged (added,
# copied, modified, renamed — deletions are excluded so a staged-deleted
# file is simply absent from the index below, degrading gracefully).
staged=0
while IFS= read -r -d '' f; do
  case "$f" in
    "$CNPG_REL"|"$PSMDB_REL"|apps/*/cronjob-*-db-backup.yaml)
      staged=1
      break
      ;;
  esac
done < <(git diff --cached --name-only -z --diff-filter=ACMR || true)

# The version-extraction, engine classification and comparison logic lives
# in ONE python program written to a temp file; a copy-pasted second copy
# would drift.
CHECKER=$(mktemp /tmp/db-version-pin-check.XXXXXX.py)
trap 'rm -f "$CHECKER"' EXIT
cat > "$CHECKER" <<'PYEOF'
import sys
import yaml

failures = []
jobs = []      # (display_path, [(img, tag, container_name, engine)])
refs = {}      # engine -> (display_path, [(img, tag)])

ENGINE_LABELS = {
    'cnpg': 'CNPG/postgres',
    'psmdb': 'PSMDB/mongodb',
}
# Where each engine's reference pin lives — named in every mismatch so a
# failure tells the operator exactly which manifest to fix.
ENGINE_REFS = {
    'cnpg': 'apps/postgres/cluster-postgres.yaml (spec.imageName)',
    'psmdb': 'apps/percona-mongodb/perconaservermongodb-mongodb.yaml (spec.image)',
}

def classify_engine(img):
    # CLOSED engine registry, keyed by image prefix. Anything unrecognized
    # returns None and the caller FAILS with an "unknown engine" error — a
    # new engine's backup jobs must never silently skip the pin check
    # (extendable-by-accident is exactly the failure mode this guard
    # exists to prevent).
    if not img or not isinstance(img, str):
        return None
    if img.startswith('percona/percona-server-mongodb'):
        return 'psmdb'
    if img.startswith('ghcr.io/cloudnative-pg/'):
        return 'cnpg'
    # Bare and registry-prefixed postgres images: recognition goes by the
    # LAST path segment, mirroring extract_tag — a registry host or port
    # ("registry:5000/postgres") must not defeat classification.
    repo = img.rsplit('/', 1)[-1]
    if repo == 'postgres' or repo.startswith(('postgres:', 'postgres@')):
        return 'cnpg'
    return None

def extract_tag(img):
    # Version = the tag after the colon in the LAST path segment:
    # ghcr.io/cloudnative-pg/postgresql:18.3 -> 18.3,
    # postgres:18.3 -> 18.3, registry:5000/postgres:18.3 -> 18.3,
    # percona/percona-server-mongodb:8.0.19-7 -> 8.0.19-7.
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

# argv: path role display_path, repeated. Roles: 'cnpg' and 'psmdb' are
# the two cluster reference manifests, 'job' is a backup CronJob. Paths
# are pre-materialized by the bash wrapper (staged files were dumped to
# temp blobs, working-tree files read in place), so python never touches
# git.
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

    if role in ('cnpg', 'psmdb'):
        field = 'imageName' if role == 'cnpg' else 'image'
        found = []
        for doc in docs:
            spec = doc.get('spec') or {}
            img = spec.get(field)
            if img:
                found.append(img)
        if not found:
            failures.append(f'{display}: no spec.{field} found — cannot establish the {ENGINE_LABELS[role]} lockstep reference version')
            continue
        imgs = []
        for img in found:
            tag, err = extract_tag(img)
            if err:
                failures.append(f'{display}: {err}')
                continue
            imgs.append((img, tag))
        if imgs:
            refs[role] = (display, imgs)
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
                cname = c.get('name', 'unknown')
                engine = classify_engine(img)
                if engine is None:
                    failures.append(
                        f'{display}: CronJob/{name} container {cname}: unknown engine for image "{img}" — '
                        f'this check pairs every backup job with its engine\'s cluster pin '
                        f'({ENGINE_REFS["psmdb"]} for percona/percona-server-mongodb images; '
                        f'{ENGINE_REFS["cnpg"]} for postgres/CNPG images) and has no pairing for '
                        f'this one. Extend the engine registry in db-version-pin-check.sh '
                        f'explicitly — never leave a backup job unpinned.')
                    continue
                tag, err = extract_tag(img)
                if err:
                    failures.append(f'{display}: CronJob/{name} {err}')
                    continue
                imgs.append((img, tag, cname, engine))
        # Generic catch-all only when nothing else explained the gap —
        # avoids a redundant second failure beside the specific error.
        if names and not imgs and len(failures) == errs_before:
            failures.append(f'{display}: CronJob found but no container images extracted')
        if imgs:
            jobs.append((display, imgs))

if not refs and not jobs:
    for f in failures:
        print(f'    FAIL: {f}')
    print('FAIL: no version tags extracted')
    sys.exit(1)

# Per-engine reference: the cluster manifest's tag; without a cluster
# reference (deleted, or a fresh tree) that engine's jobs are compared
# PAIRWISE among themselves — never against another engine's pin — so a
# half-bumped fleet still fails instead of silently passing.
engines = sorted(set(refs) | {e for _, imgs in jobs for (_, _, _, e) in imgs})
engine_ref = {}  # engine -> (reference_tag, ref_source_display)
for engine in engines:
    if engine in refs:
        ref_display, ref_imgs = refs[engine]
        engine_ref[engine] = (ref_imgs[0][1], ref_display)
    else:
        engine_jobs = [(d, i, t, c) for d, imgs in jobs for (i, t, c, e) in imgs if e == engine]
        engine_ref[engine] = (engine_jobs[0][2], engine_jobs[0][0])
        print(f'  NOTE: no {ENGINE_LABELS[engine]} cluster reference ({ENGINE_REFS[engine]}) — '
              f'{len(engine_jobs)} backup job image(s) of that engine compared pairwise against each other')

for engine in engines:
    if engine not in refs:
        continue
    display, imgs = refs[engine]
    reference, ref_source = engine_ref[engine]
    print(f'  {display}')
    for img, tag in imgs:
        if tag != reference:
            failures.append(f'{display}: {ENGINE_LABELS[engine]} cluster image "{img}" -> tag {tag} differs from reference {reference} (set in {ref_source})')
        else:
            print(f'    CLUSTER "{img}" -> pin {tag}')

for display, imgs in jobs:
    print(f'  {display}')
    for img, tag, cname, engine in imgs:
        reference, ref_source = engine_ref[engine]
        label = ENGINE_LABELS[engine]
        if tag != reference:
            if engine in refs:
                failures.append(
                    f'{display}: container {cname} image "{img}" -> tag {tag} does not match '
                    f'{label} cluster pin {reference} (repo rule: exact lockstep — a dump client '
                    f'older than the server major breaks every nightly dump with no alerting; '
                    f'reference: {ENGINE_REFS[engine]})')
            else:
                failures.append(
                    f'{display}: container {cname} image "{img}" -> tag {tag} does not match '
                    f'pairwise {label} reference {reference} (set in {ref_source})')
        else:
            print(f'    {label} container {cname} "{img}" -> pin {tag}')

for f in failures:
    print(f'    FAIL: {f}')

if failures:
    pins = ', '.join(f'{ENGINE_LABELS[e]} reference pin {engine_ref[e][0]} (from {engine_ref[e][1]})' for e in engines)
    print(f'FAIL: {len(failures)} version-pin problem(s); {pins}')
    sys.exit(1)

total_jobs = sum(len(imgs) for _, imgs in jobs)
pins = ', '.join(f'{ENGINE_LABELS[e]} pin {engine_ref[e][0]}' for e in engines)
print(f'PASS: database backup fleet at exact per-engine lockstep — {total_jobs} backup job image(s), {pins}')
PYEOF

# Materialize each relevant file per mode, then run ONE checker invocation.
# argv triples: <materialized-path> <role> <display-path>.
args=()
blobs=()
for rel in "${rel_paths[@]}"; do
  case "$rel" in
    "$CNPG_REL") role=cnpg ;;
    "$PSMDB_REL") role=psmdb ;;
    *) role=job ;;
  esac
  if [ "$staged" -eq 1 ]; then
    # Only files present in the index participate in staged mode; a staged
    # deletion (or untracked scratch file) is excluded — the commit simply
    # will not contain it.
    if git cat-file -e ":$rel" 2>/dev/null; then
      BLOB=$(mktemp /tmp/db-version-pin-check.XXXXXX.yaml)
      git show ":$rel" > "$BLOB" 2>/dev/null
      args+=("$BLOB" "$role" "$rel")
      blobs+=("$BLOB")
    fi
  else
    [ -e "$REPO_ROOT/$rel" ] || continue
    args+=("$REPO_ROOT/$rel" "$role" "$rel")
  fi
done

rc=0
result=$(python3 "$CHECKER" "${args[@]}" 2>&1) || rc=$?
echo "$result"

rm -f "${blobs[@]}" 2>/dev/null || true

exit "$rc"
