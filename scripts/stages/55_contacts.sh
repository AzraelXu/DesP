#!/bin/bash
# Stage 5b: protein-ligand contact diagrams from the existing analysis EAF.
# This stage is deliberately not a dependency of analysis, MM-GBSA, or
# collection. Its failure is recorded and reported as a warning.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_ROOT="${PIPELINE_ROOT:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"
PROJECT_DIR="${1:-${PROJECT_DIR:-}}"
[[ -n "$PROJECT_DIR" ]] || { echo "usage: $0 <project_dir>" >&2; exit 2; }

source "${PIPELINE_ROOT}/scripts/lib/common.sh"
load_project_env "$PROJECT_DIR"

stage_log_start "55_contacts"
P="$SYSTEM_NAME"
EAF="${PROJECT_DIR}/analysis/rmsd/${P}-out.eaf"
WORK_ROOT="${PROJECT_DIR}/analysis/contacts"
HELPER="${PIPELINE_ROOT}/tools/contact_diagrams.py"
INPUT_VALIDATOR="${PIPELINE_ROOT}/tools/validate_contacts_input.py"
PROJECT_ID=""
if [[ -f "${PROJECT_DIR}/state/project_id" ]]; then
    PROJECT_ID="$(cat "${PROJECT_DIR}/state/project_id")"
fi

publish_failed() {
    local reason="$1"
    log WARN "contact-diagram analysis failed: ${reason}"
    "${SCHRODINGER}/run" python3 "$HELPER" fail \
        --project "$PROJECT_DIR" --system "$P" --eaf "$EAF" \
        --reason "$reason" >/dev/null 2>&1 || true
}

if [[ ! -f "$EAF" ]]; then
    publish_failed "analysis EAF not found: ${EAF}"
    exit 1
fi

if ! force_stage contacts \
        && "${SCHRODINGER}/run" python3 "$HELPER" check \
        --project "$PROJECT_DIR" --system "$P" >/dev/null 2>&1; then
    log SKIP "contact diagrams already match the current EAF"
    finish_stage "55_contacts"
    exit 0
fi

mkdir -p "$WORK_ROOT"
INPUT_JSON="${WORK_ROOT}/input.json"
log INFO "validating EAF selections and protein-ligand contacts"
if ! "${SCHRODINGER}/run" python3 "$INPUT_VALIDATOR" \
        --eaf "$EAF" --ligand-asl "$LIGAND_ASL" --receptor-asl "$RECEPTOR_ASL" \
        --json-out "$INPUT_JSON" >"${WORK_ROOT}/input.log" 2>&1; then
    while IFS= read -r line; do
        log WARN "  ${line}"
    done <"${WORK_ROOT}/input.log"
    publish_failed "EAF failed ligand/receptor/contact validation; see ${WORK_ROOT}/input.log"
    exit 1
fi

RUN_DIR="$(mktemp -d "${WORK_ROOT}/run.XXXXXXXX")"
PLOT_DIR="${RUN_DIR}/plots"
REPORT_TMP="${RUN_DIR}/tmp"
mkdir -p "$PLOT_DIR" "$REPORT_TMP"
REPORT_LOG="${RUN_DIR}/report.log"

log INFO "generating contact diagrams from ${EAF}"
rc=0
(
    cd "$RUN_DIR"
    export QT_QPA_PLATFORM="${QT_QPA_PLATFORM:-offscreen}"
    export SCHRODINGER_TMPDIR="$REPORT_TMP"
    export TMPDIR="$REPORT_TMP"
    "${SCHRODINGER}/run" event_analysis.py report \
        -plots -data_dir "$PLOT_DIR" "$EAF"
) >"$REPORT_LOG" 2>&1 || rc=$?

if (( rc != 0 )); then
    tail -n 30 "$REPORT_LOG" 2>/dev/null | while IFS= read -r line; do
        log WARN "  ${line}"
    done
    publish_failed "event_analysis report exited with status ${rc}; see ${REPORT_LOG}"
    exit 1
fi

if ! "${SCHRODINGER}/run" python3 "$HELPER" publish \
        --project "$PROJECT_DIR" --system "$P" --eaf "$EAF" \
        --work-dir "$PLOT_DIR" --project-id "$PROJECT_ID" \
        --validation-json "$INPUT_JSON" \
        >"${RUN_DIR}/publish.log" 2>&1; then
    while IFS= read -r line; do
        log WARN "  ${line}"
    done <"${RUN_DIR}/publish.log"
    publish_failed "generated files failed validation; see ${RUN_DIR}"
    exit 1
fi

log OK "contact diagrams published for ${P}"
finish_stage "55_contacts"