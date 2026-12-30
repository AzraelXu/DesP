#!/bin/bash
# Deploy this git checkout to the shared read-only install, and by default also
# to cluster1 (see deploy_cluster1.sh).
# Usage: ./deploy.sh [destination] [--local-only]
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DST=""
DST_SET=0
LOCAL_ONLY=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --local-only) LOCAL_ONLY=1 ;;
        -h|--help)
            sed -n '2,3p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
            exit 0 ;;
        -*) echo "Unknown option: $1" >&2; exit 2 ;;
        *)
            if [[ "${DST_SET}" -eq 1 ]]; then
                echo "Only one destination may be given" >&2
                exit 2
            fi
            DST="$1"
            DST_SET=1 ;;
    esac
    shift
done
DST="${DST:-/opt/desmond_md_pipeline}"

if [[ "$(id -u)" -eq 0 ]]; then
    RSYNC=(rsync)
    CHOWN=(chown)
else
    RSYNC=(sudo rsync)
    CHOWN=(sudo chown)
fi

echo "Deploying ${SRC} -> ${DST}"
"${RSYNC[@]}" -a --delete \
    --exclude .git \
    --exclude projects \
    --exclude results \
    --exclude .gpu_locks \
    "${SRC}/" "${DST}/"
"${CHOWN[@]}" -R root:root "${DST}"

if [[ "${LOCAL_ONLY}" -eq 1 ]]; then
    echo "Skipping cluster1 sync (--local-only)."
elif [[ "${DST}" != "/opt/desmond_md_pipeline" ]]; then
    echo "Skipping cluster1 sync: destination is not /opt/desmond_md_pipeline."
    echo "Run ${SRC}/deploy_cluster1.sh explicitly if you really want it."
elif [[ ! -x "${SRC}/deploy_cluster1.sh" ]]; then
    echo "ERROR: ${SRC}/deploy_cluster1.sh is missing or not executable" >&2
    exit 1
elif [[ "$(id -u)" -eq 0 ]]; then
    # sudo drops HOME; run the SSH part as the checkout owner so the
    # cluster1 key/config in that user's ~/.ssh is used.
    RUN_USER="${SUDO_USER:-$(stat -c %U "${SRC}")}"
    if [[ -n "${RUN_USER}" && "${RUN_USER}" != "root" ]]; then
        sudo -u "${RUN_USER}" -H "${SRC}/deploy_cluster1.sh"
    else
        "${SRC}/deploy_cluster1.sh"
    fi
else
    "${SRC}/deploy_cluster1.sh"
fi

echo "Done. Verify with: ${DST}/scripts/check_env.sh"
