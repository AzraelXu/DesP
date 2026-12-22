#!/bin/bash
# Select round-0 compounds by MM-GBSA and submit independent repeat MD runs.
# The implementation lives in submit_repeats.py; this wrapper only resolves
# the work root and the pipeline environment.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
export PIPELINE_ROOT

# shellcheck source=/dev/null
source "${PIPELINE_ROOT}/config.sh"
export SCH_WORK_ROOT

if ! command -v python3 >/dev/null 2>&1; then
    printf 'FATAL: python3 not found; desmond-repeat needs Python 3.6+\n' >&2
    exit 1
fi

exec python3 "${SCRIPT_DIR}/submit_repeats.py" "$@"