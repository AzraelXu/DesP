#!/bin/bash
# Start a new MD segment from the final frame of a completed project.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
export PIPELINE_ROOT
source "${PIPELINE_ROOT}/config.sh"
export SCH_WORK_ROOT SCHRODINGER SCHRODINGER_TMPDIR SCHRODINGER_LICENSE_FILE
export QSUB QSTAT QDEL
if ! command -v python3 >/dev/null 2>&1; then
    printf 'FATAL: python3 not found; desmond-continue needs Python 3.6+\n' >&2
    exit 1
fi
exec python3 "${SCRIPT_DIR}/continue_run.py" "$@"
