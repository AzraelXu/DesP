#!/bin/bash
# Deploy this checkout to cluster1 (192.168.10.10, reached through `ssh cluster1`).
# Targets:
#   /home/user12/src/desmond_md_pipeline  user12:user12  (keeps .git/.claude)
#   /opt/desmond_md_pipeline              root:root     (keeps .claude)
#
# Safe for in-flight projects: only the two code directories are replaced,
# via staging + rename(2). Running PBS jobs keep the inodes they already
# opened, work roots are never touched, and no job is stopped or modified.
# The previous tree is kept as <target>-<timestamp> for rollback; after a
# successful swap, older backups for the same target are removed.
#
# Usage: ./deploy_cluster1.sh [--no-src] [--no-opt]
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST="${CLUSTER1_HOST:-cluster1}"
TS="$(date +%Y%m%d-%H%M%S)"
DO_SRC=1
DO_OPT=1

usage() {
    sed -n '2,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --no-src) DO_SRC=0 ;;
        --no-opt) DO_OPT=0 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

SSH=(ssh -o BatchMode=yes -o ConnectTimeout=10)
RSYNC=(rsync -a --delete
    --exclude .git
    --exclude .claude
    --exclude projects
    --exclude results
    --exclude .gpu_locks
    --exclude __pycache__
    --exclude '*.bak.*'
    --exclude '*.pyc')

STAGE_TO_CLEAN=""
cleanup() {
    if [[ -n "${STAGE_TO_CLEAN}" ]]; then
        "${SSH[@]}" "${HOST}" "rm -rf '${STAGE_TO_CLEAN}'" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT

if ! "${SSH[@]}" "${HOST}" true; then
    echo "ERROR: cannot reach ${HOST} with key authentication" >&2
    echo "       check 'ssh ${HOST}' (key must be installed for root)." >&2
    exit 1
fi

echo "cluster1 queue (informational only; jobs are never interrupted):"
"${SSH[@]}" "${HOST}" \
    "qstat -a 2>/dev/null | awk 'NR>2 && \$1 ~ /^[0-9]+\$/ {n++} END {print \"  active jobs: \" n+0}'" \
    || echo "  (qstat unavailable or empty)"

sync_target() {
    local target="$1"
    local owner="$2"
    local keep_git="$3"
    local base dir stage backup

    base="$(basename "${target}")"
    dir="$(dirname "${target}")"
    stage="${dir}/.${base}.new.${TS}"
    backup="${target}-${TS}"

    echo "Syncing -> ${HOST}:${target} (owner ${owner}, backup ${backup})"
    STAGE_TO_CLEAN="${stage}"
    "${SSH[@]}" "${HOST}" \
        "set -e; test ! -e '${stage}'; test ! -e '${backup}'; mkdir -p '${stage}'"
    "${RSYNC[@]}" "${SRC}/" "${HOST}:${stage}/"

    # Preserve remote-only metadata across the directory swap.
    "${SSH[@]}" "${HOST}" "set -e
        if [ -d '${target}/.claude' ]; then
            cp -a '${target}/.claude' '${stage}/.claude'
        fi
        if [ '${keep_git}' = 1 ] && [ -d '${target}/.git' ]; then
            cp -a '${target}/.git' '${stage}/.git'
        fi
        chown -R '${owner}:${owner}' '${stage}'
        test -f '${stage}/config.sh'
        test -f '${stage}/scripts/submit_system.sh'
        test -x '${stage}/deploy.sh'
    "

    # Atomic-ish swap: old path goes to timestamped backup, staging takes its
    # place. Open file descriptors in running jobs stay valid on the old inode.
    "${SSH[@]}" "${HOST}" "set -e
        if [ -e '${target}' ]; then
            mv '${target}' '${backup}'
        fi
        mv '${stage}' '${target}'
        test -f '${target}/config.sh'
    "
    STAGE_TO_CLEAN=""
    "${SSH[@]}" "${HOST}" "stat -c '  owner: %U:%G  %n' '${target}'"

    # Keep only the new rollback copy: remove earlier timestamped backups for
    # this target now that the new backup exists.
    "${SSH[@]}" "${HOST}" bash -s -- "${dir}" "${base}" "${backup}" <<'REMOTE'
set -e
dir="$1"
base="$2"
keep="$3"
[ -d "$keep" ] || exit 0
for old in "$dir/$base"-[0-9]*; do
    [ -d "$old" ] || continue
    if [ "$old" = "$keep" ]; then
        continue
    fi
    rm -rf -- "$old"
    printf '  removed previous backup: %s\n' "$old"
done
REMOTE
    echo "  OK: ${target} updated; rollback copy: ${backup}"
}

if [[ "${DO_SRC}" -eq 1 ]]; then
    sync_target "/home/user12/src/desmond_md_pipeline" "user12" 1
fi
if [[ "${DO_OPT}" -eq 1 ]]; then
    sync_target "/opt/desmond_md_pipeline" "root" 0
fi

echo "Rollback example:"
echo "  ssh ${HOST} \"mv /opt/desmond_md_pipeline /opt/desmond_md_pipeline-failed && mv /opt/desmond_md_pipeline-${TS} /opt/desmond_md_pipeline\""
echo "Done."
