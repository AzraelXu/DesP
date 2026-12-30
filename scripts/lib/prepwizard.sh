#!/bin/bash
# PrepWizard-stage helpers: option parsing/validation, log checks, and QA.
# Sourced by scripts/lib/common.sh; never executed directly.

PREPWIZARD_OPTIONAL_VARS=(
    PREPWIZARD_EPIK_PH
    PREPWIZARD_FORCE_STATES
    PREPWIZARD_PROPKA_FAIL_ACTION
    PREPWIZARD_METAL_QA_ACTION
    PREPWIZARD_METAL_ELEMENTS
    PREPWIZARD_METAL_N_CUTOFF
    PREPWIZARD_METAL_H_CUTOFF
)

PW_DEFAULT_METAL_ELEMENTS="ZN"
PW_DEFAULT_METAL_N_CUTOFF="3.0000"
PW_DEFAULT_METAL_H_CUTOFF="2.0000"

PW_FORCE_STATE_WHITELIST=(
    "HID" "HIE" "HIP"
    "Flip HID" "Flip HIE" "Flip HIP"
    "Flip" "No Flip"
    "Charged" "Neutral 1" "Neutral 2"
)

pw_trim() {
    printf '%s' "${1:-}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

pw_canonical_ph() {
    local raw
    raw="$(pw_trim "${1:-}")"
    [[ "$raw" =~ ^[0-9]+([.][0-9]+)?$ ]] || return 1
    LC_ALL=C awk -v x="$raw" 'BEGIN {
        v = x + 0
        if (v != v || v < 0 || v > 14) exit 1
        printf "%.4f", v
    }'
}

pw_canonical_positive() {
    local raw
    raw="$(pw_trim "${1:-}")"
    [[ "$raw" =~ ^[0-9]+([.][0-9]+)?$ ]] || return 1
    LC_ALL=C awk -v x="$raw" 'BEGIN {
        v = x + 0
        if (v != v || v <= 0) exit 1
        printf "%.4f", v
    }'
}

pw_resolve_epik_ph() {
    local ph_raw="${PREPWIZARD_PH:-}"
    local epik_raw="${PREPWIZARD_EPIK_PH:-}"
    local ph_norm epik_trim epik_lower
    ph_norm="$(pw_canonical_ph "$ph_raw")" || return 1
    epik_trim="$(pw_trim "$epik_raw")"
    if [[ -z "$epik_trim" ]]; then
        printf '%s' "$ph_norm"
        return 0
    fi
    epik_lower="$(printf '%s' "$epik_trim" | tr '[:upper:]' '[:lower:]')"
    if [[ "$epik_lower" == "follow" ]]; then
        printf '%s' "$ph_norm"
        return 0
    fi
    pw_canonical_ph "$epik_trim"
}

pw_normalize_action() {
    local raw lower allowed
    raw="$(pw_trim "${1:-}")"
    allowed="${2:-}"
    lower="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')"
    case ",${allowed}," in
        *",${lower},"*)
            printf '%s' "$lower"
            return 0
            ;;
    esac
    return 1
}

pw_normalize_force_state() {
    local raw collapsed lower candidate cand_lower
    raw="$(pw_trim "${1:-}")"
    collapsed="$(printf '%s' "$raw" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
    lower="$(printf '%s' "$collapsed" | tr '[:upper:]' '[:lower:]')"
    for candidate in "${PW_FORCE_STATE_WHITELIST[@]}"; do
        cand_lower="$(printf '%s' "$candidate" | tr '[:upper:]' '[:lower:]')"
        if [[ "$lower" == "$cand_lower" ]]; then
            printf '%s' "$candidate"
            return 0
        fi
    done
    return 1
}

PW_FORCE_RESIDUES=()
PW_FORCE_STATES=()
PW_FORCE_CANONICAL=()
PW_FORCE_ERROR=""

pw_parse_force_states() {
    local raw="${1:-}"
    local trimmed part res state norm key
    PW_FORCE_RESIDUES=()
    PW_FORCE_STATES=()
    PW_FORCE_CANONICAL=()
    PW_FORCE_ERROR=""
    trimmed="$(pw_trim "$raw")"
    [[ -z "$trimmed" ]] && return 0

    if [[ "$trimmed" == *$'\n'* || "$trimmed" == *$'\r'* ]]; then
        PW_FORCE_ERROR="newlines are not allowed"
        return 1
    fi
    if [[ "$trimmed" == ,* || "$trimmed" == *, || "$trimmed" == *,,* ]]; then
        PW_FORCE_ERROR="empty entry (leading, trailing, or doubled comma)"
        return 1
    fi

    local -a parts=()
    local -A seen=()
    IFS=',' read -r -a parts <<< "$trimmed"
    for part in "${parts[@]}"; do
        part="$(pw_trim "$part")"
        if [[ -z "$part" ]]; then
            PW_FORCE_ERROR="empty entry"
            return 1
        fi
        if [[ "$part" != *=* || "$part" == *=*=* ]]; then
            PW_FORCE_ERROR="entry must be <chain>:<resnum>[ins]=<state>: $part"
            return 1
        fi
        res="$(pw_trim "${part%%=*}")"
        state="$(pw_trim "${part#*=}")"
        if [[ ! "$res" =~ ^[^[:space:]:=,]+:-?[0-9]+[A-Za-z]?$ ]]; then
            PW_FORCE_ERROR="invalid residue selector (expected <chain>:<resnum>[ins]): $res"
            return 1
        fi
        if ! norm="$(pw_normalize_force_state "$state")"; then
            PW_FORCE_ERROR="unknown state for $res: $state"
            return 1
        fi
        if [[ -n "${seen[$res]:-}" ]]; then
            PW_FORCE_ERROR="duplicate residue selector: $res"
            return 1
        fi
        seen["$res"]=1
        PW_FORCE_RESIDUES+=("$res")
        PW_FORCE_STATES+=("$norm")
        PW_FORCE_CANONICAL+=("${res}=${norm}")
    done
    return 0
}

pw_canonical_force_states_string() {
    local raw="${1:-}"
    if ! pw_parse_force_states "$raw"; then
        return 1
    fi
    if (( ${#PW_FORCE_CANONICAL[@]} == 0 )); then
        return 0
    fi
    printf '%s\n' "${PW_FORCE_CANONICAL[@]}" | LC_ALL=C sort | paste -sd, -
}

pw_parse_metal_elements() {
    local raw="${1:-}"
    local trimmed part upper joined
    local -a parts=()
    local -a out=()
    local -A seen=()
    trimmed="$(pw_trim "$raw")"
    if [[ -z "$trimmed" ]]; then
        PW_METAL_ELEMENTS_NORMALIZED="$PW_DEFAULT_METAL_ELEMENTS"
        return 0
    fi
    if [[ "$trimmed" == ,* || "$trimmed" == *, || "$trimmed" == *,,* ]]; then
        return 1
    fi
    IFS=',' read -r -a parts <<< "$trimmed"
    for part in "${parts[@]}"; do
        part="$(pw_trim "$part")"
        [[ "$part" =~ ^[A-Za-z]{1,2}$ ]] || return 1
        upper="$(printf '%s' "$part" | tr '[:lower:]' '[:upper:]')"
        if [[ -z "${seen[$upper]:-}" ]]; then
            seen["$upper"]=1
            out+=("$upper")
        fi
    done
    (( ${#out[@]} > 0 )) || return 1
    joined="$(IFS=,; printf '%s' "${out[*]}")"
    PW_METAL_ELEMENTS_NORMALIZED="$joined"
}

PW_EPIK_PH=""
PW_PROPKA_ACTION=""
PW_METAL_ACTION=""
PW_METAL_ELEMENTS=""
PW_METAL_N_CUTOFF=""
PW_METAL_H_CUTOFF=""
PW_METAL_ELEMENTS_NORMALIZED=""

pw_load_settings() {
    local raw
    if ! PW_EPIK_PH="$(pw_resolve_epik_ph)"; then
        die "PREPWIZARD_PH/PREPWIZARD_EPIK_PH invalid (want pH 0-14 or follow): PH=${PREPWIZARD_PH:-} EPIK=${PREPWIZARD_EPIK_PH:-}"
    fi

    if ! pw_parse_force_states "${PREPWIZARD_FORCE_STATES:-}"; then
        die "invalid PREPWIZARD_FORCE_STATES: ${PW_FORCE_ERROR}"
    fi

    raw="$(pw_trim "${PREPWIZARD_PROPKA_FAIL_ACTION:-}")"
    if [[ -z "$raw" ]]; then
        PW_PROPKA_ACTION="warn"
    elif ! PW_PROPKA_ACTION="$(pw_normalize_action "$raw" "warn,error")"; then
        die "PREPWIZARD_PROPKA_FAIL_ACTION must be warn or error (got: ${raw})"
    fi

    raw="$(pw_trim "${PREPWIZARD_METAL_QA_ACTION:-}")"
    if [[ -z "$raw" ]]; then
        PW_METAL_ACTION="warn"
    elif ! PW_METAL_ACTION="$(pw_normalize_action "$raw" "warn,error,off")"; then
        die "PREPWIZARD_METAL_QA_ACTION must be warn, error, or off (got: ${raw})"
    fi

    if ! pw_parse_metal_elements "${PREPWIZARD_METAL_ELEMENTS:-}"; then
        die "PREPWIZARD_METAL_ELEMENTS must be comma-separated element symbols (got: ${PREPWIZARD_METAL_ELEMENTS:-})"
    fi
    PW_METAL_ELEMENTS="$PW_METAL_ELEMENTS_NORMALIZED"

    raw="$(pw_trim "${PREPWIZARD_METAL_N_CUTOFF:-}")"
    if [[ -z "$raw" ]]; then
        PW_METAL_N_CUTOFF="$PW_DEFAULT_METAL_N_CUTOFF"
    elif ! PW_METAL_N_CUTOFF="$(pw_canonical_positive "$raw")"; then
        die "PREPWIZARD_METAL_N_CUTOFF must be a positive number (got: ${raw})"
    fi

    raw="$(pw_trim "${PREPWIZARD_METAL_H_CUTOFF:-}")"
    if [[ -z "$raw" ]]; then
        PW_METAL_H_CUTOFF="$PW_DEFAULT_METAL_H_CUTOFF"
    elif ! PW_METAL_H_CUTOFF="$(pw_canonical_positive "$raw")"; then
        die "PREPWIZARD_METAL_H_CUTOFF must be a positive number (got: ${raw})"
    fi
}

pw_check_propka_log() {
    local log="$1"
    local match
    if [[ ! -f "$log" ]]; then
        if [[ "$PW_PROPKA_ACTION" == "error" ]]; then
            die "PrepWizard log not found: ${log} (cannot verify PROPKA status)"
        fi
        warn "PrepWizard log not found: ${log}; skipping PROPKA failure check"
        return 0
    fi
    match="$(grep -iE 'propka failed' "$log" | head -1 || true)"
    if [[ -z "$match" ]]; then
        log INFO "PROPKA completed without a reported failure (${log})"
        return 0
    fi
    if [[ "$PW_PROPKA_ACTION" == "error" ]]; then
        die "PROPKA failed during ProtAssign (see ${log}): ${match}"
    fi
    warn "PROPKA failed during ProtAssign; protonation fell back to simplified rules (see ${log}): ${match}"
}

pw_check_forced_log() {
    local log="$1"
    local i
    (( ${#PW_FORCE_RESIDUES[@]} == 0 )) && return 0
    [[ -f "$log" ]] || return 0
    for (( i=0; i<${#PW_FORCE_RESIDUES[@]}; i++ )); do
        if ! grep -Fq -- "Forcing residue state: ${PW_FORCE_RESIDUES[$i]} ${PW_FORCE_STATES[$i]}" "$log"; then
            warn "PrepWizard log does not show forced state ${PW_FORCE_RESIDUES[$i]} ${PW_FORCE_STATES[$i]}; check the residue selector and state"
        fi
    done
}

pw_run_metal_qa() {
    local struct="$1"
    local out rc=0
    if [[ "$PW_METAL_ACTION" == "off" ]]; then
        log SKIP "metal/His QA disabled (PREPWIZARD_METAL_QA_ACTION=off)"
        return 0
    fi
    out="$(SCH_COLOR=never "${SCHRODINGER}/run" python3 \
        "${PIPELINE_ROOT}/tools/validate_metal_his.py" \
        --structure "$struct" \
        --metal-elements "$PW_METAL_ELEMENTS" \
        --n-cutoff "$PW_METAL_N_CUTOFF" \
        --h-cutoff "$PW_METAL_H_CUTOFF" 2>&1)" || rc=$?
    printf '%s\n' "$out"

    if (( rc == 0 )); then
        if ! printf '%s\n' "$out" | grep -Fq 'METAL_QA_STATUS=PASS'; then
            die "metal/His QA finished without a PASS status marker for ${struct}"
        fi
        return 0
    fi

    if (( rc == 10 )) && printf '%s\n' "$out" | grep -Fq 'METAL_QA_STATUS=VIOLATION'; then
        if [[ "$PW_METAL_ACTION" == "error" ]]; then
            die "metal/His QA reported violations for ${struct} (PREPWIZARD_METAL_QA_ACTION=error)"
        fi
        warn "metal/His QA reported violations for ${struct}; continuing because PREPWIZARD_METAL_QA_ACTION=warn"
        return 0
    fi

    die "metal/His QA execution failed (rc=${rc}) for ${struct}; treating as an execution error"
}
