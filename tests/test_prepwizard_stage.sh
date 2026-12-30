#!/bin/bash
# PrepWizard stage: Epik pH linkage, forced states, PROPKA log checks, metal QA.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

FAKE="$SANDBOX/schrodinger"
mkdir -p "$FAKE/utilities"
cat > "$FAKE/utilities/prepwizard" <<'PW'
#!/bin/bash
set -euo pipefail
{
    echo "CALL"
    for a in "$@"; do printf 'ARG=%s\n' "$a"; done
} >> "${FAKE_PW_ARGS_LOG:?}"
printf 'maegz\n' > prepwizard-out.maegz
mode="${FAKE_PW_LOG_MODE:-ok}"
if [[ "$mode" != "none" ]]; then
    {
        echo "Running ProtAssign..."
        case "$mode" in
            propka_fail) echo "Optimize H-bond job completed (ProPKA failed)." ;;
            propka_upper) echo "Optimize H-bond job completed (PROPKA FAILED)." ;;
            ok) echo "Optimize H-bond job completed." ;;
        esac
        if [[ -n "${FAKE_PW_FORCE_LINES:-}" ]]; then
            printf '%s\n' "$FAKE_PW_FORCE_LINES"
        fi
    } > prepwizard.log
fi
exit 0
PW
chmod +x "$FAKE/utilities/prepwizard"

cat > "$FAKE/run" <<'RUN'
#!/bin/bash
set -euo pipefail
{
    printf 'RUN'
    for a in "$@"; do printf ' %s' "$a"; done
    printf '\n'
} >> "${FAKE_RUN_LOG:?}"
[[ "${1:-}" == "python3" ]] || exit 2
script="${2:-}"
shift 2 || true
case "$(basename "$script")" in
    validate_cms.py|inspect_structure.py)
        exit 0
        ;;
    validate_metal_his.py)
        status="${FAKE_METAL_STATUS:-PASS}"
        if [[ "$status" != "none" ]]; then
            printf 'METAL_QA_STATUS=%s\n' "$status"
        fi
        if [[ -n "${FAKE_METAL_DETAIL:-}" ]]; then
            printf '%s\n' "$FAKE_METAL_DETAIL"
        fi
        exit "${FAKE_METAL_RC:-0}"
        ;;
    *)
        echo "fake run: unsupported script: $script" >&2
        exit 2
        ;;
esac
RUN
chmod +x "$FAKE/run"
printf '#!/bin/bash\nexit 0\n' > "$FAKE/run_unused"
chmod +x "$FAKE/run_unused"

CASE_N=0
PROJECT=""
PW_ARGS_LOG=""
RUN_LOG=""
PW_LOG_MODE="ok"
METAL_STATUS="PASS"
METAL_RC="0"
METAL_DETAIL=""
STAGE_RC=0
STAGE_LOG_TEXT=""

new_case() {
    local name="$1"
    CASE_N=$((CASE_N + 1))
    PROJECT="$SANDBOX/work/projects/${name}_${CASE_N}"
    PW_ARGS_LOG="$SANDBOX/pw_args_${CASE_N}.log"
    RUN_LOG="$SANDBOX/run_${CASE_N}.log"
    : > "$PW_ARGS_LOG"
    : > "$RUN_LOG"
    mkdir -p "$PROJECT/state" "$PROJECT/logs"
    printf 'input\n' > "$SANDBOX/input_${CASE_N}.mae"
    cat > "$PROJECT/project.resolved.conf" <<CONF
export PIPELINE_ROOT="$REPO_ROOT"
export SCH_WORK_ROOT="$SANDBOX/work"
export SYSTEM_NAME="case${CASE_N}"
export PROJECT_DIR="$PROJECT"
export SCHRODINGER="$FAKE"
export MD_TIME_PS=300000
export MD_SEED=1
export INPUT_STRUCTURE="$SANDBOX/input_${CASE_N}.mae"
export PREPARED_STRUCTURE=''
export RECEPTOR_ASL='chain A'
export LIGAND_ASL='chain B'
export ALIGN_ASL='chain A and backbone'
export PREPWIZARD_PH=7.0
export PREPWIZARD_DISULFIDES=yes
export PREPWIZARD_FILLSIDECHAINS=yes
export PREPWIZARD_FILLLOOPS=yes
export PREPWIZARD_NOIMPREF=yes
export PREPWIZARD_MINIMIZE_ADJ_H=yes
export PREPWIZARD_LABEL_PKAS=yes
export FORCEFIELD=S-OPLS
export FORCE_STAGES=''
CONF
    PW_LOG_MODE="ok"
    METAL_STATUS="PASS"
    METAL_RC="0"
    METAL_DETAIL=""
}

append_conf() {
    printf '%s\n' "$1" >> "$PROJECT/project.resolved.conf"
}

run_stage() {
    STAGE_RC=0
    STAGE_OUT="$(env -i PATH="/usr/bin:/bin" HOME="$SANDBOX/home" USER=testuser \
        LC_ALL=C TZ=UTC \
        FAKE_PW_ARGS_LOG="$PW_ARGS_LOG" FAKE_RUN_LOG="$RUN_LOG" \
        FAKE_PW_LOG_MODE="$PW_LOG_MODE" \
        FAKE_PW_FORCE_LINES="${FAKE_PW_FORCE_LINES:-}" \
        FAKE_METAL_STATUS="$METAL_STATUS" FAKE_METAL_RC="$METAL_RC" \
        FAKE_METAL_DETAIL="$METAL_DETAIL" \
        bash "$REPO_ROOT/scripts/stages/10_prepwizard.sh" "$PROJECT" 2>&1)" || STAGE_RC=$?
    local log_file
    log_file="$(ls -t "$PROJECT"/logs/10_prepwizard_*.log 2>/dev/null | head -1 || true)"
    STAGE_LOG_TEXT=""
    if [[ -n "$log_file" ]]; then
        STAGE_LOG_TEXT="$(cat "$log_file")"
    fi
}

assert_arg_seq() {
    local label="$1"
    shift
    local want actual
    want="$(printf 'ARG=%s\n' "$@")"
    # The first two args are the input and output paths; compare the options.
    actual="$(grep '^ARG=' "$PW_ARGS_LOG" | tail -n +3 || true)"
    if [[ "$actual" == "$want" ]]; then
        pass
    else
        fail "$label: PrepWizard args mismatch"
        printf 'want:\n%s\nactual:\n%s\n' "$want" "$actual" >&2
    fi
}

assert_no_prepwizard() {
    if [[ ! -s "$PW_ARGS_LOG" ]] || ! grep -Fq 'ARG=' "$PW_ARGS_LOG"; then
        pass
    else
        fail "$1: PrepWizard should not have been launched"
    fi
}

DEFAULT_ARGS=(
    -propka_pH 7.0 -epik_pH 7.0000
    -f S-OPLS -HOST localhost -WAIT -j prepwizard
    -disulfides -minimize_adj_h -label_pkas
    -fillsidechains -fillloops -noimpref
)

# ---------------------------------------------------------------------------
# Default behavior: Epik follows pH=7.0, no force flags, metal QA invoked.
# ---------------------------------------------------------------------------
new_case default
run_stage
assert_eq 0 "$STAGE_RC" "default stage exit"
assert_file_exists "$PROJECT/state/prepwizard.done"
assert_arg_seq "default" "${DEFAULT_ARGS[@]}"
assert_contains "$(cat "$RUN_LOG")" "validate_metal_his.py" "default metal QA called"
assert_contains "$(cat "$RUN_LOG")" "--metal-elements ZN" "default metal elements"
assert_contains "$(cat "$RUN_LOG")" "--n-cutoff 3.0000" "default N cutoff"
assert_contains "$(cat "$RUN_LOG")" "--h-cutoff 2.0000" "default H cutoff"
assert_contains "$STAGE_LOG_TEXT" "METAL_QA_STATUS=PASS" "default QA log"

# ---------------------------------------------------------------------------
# Epik pH linkage and normalization.
# ---------------------------------------------------------------------------
new_case ph_link
append_conf "export PREPWIZARD_PH=8.0"
run_stage
assert_eq 0 "$STAGE_RC" "ph link exit"
assert_arg_seq "ph link" \
    -propka_pH 8.0 -epik_pH 8.0000 \
    -f S-OPLS -HOST localhost -WAIT -j prepwizard \
    -disulfides -minimize_adj_h -label_pkas -fillsidechains -fillloops -noimpref

new_case ph_explicit
append_conf "export PREPWIZARD_PH=8.0"
append_conf "export PREPWIZARD_EPIK_PH=6.5"
run_stage
assert_eq 0 "$STAGE_RC" "ph explicit exit"
assert_arg_seq "ph explicit" \
    -propka_pH 8.0 -epik_pH 6.5000 \
    -f S-OPLS -HOST localhost -WAIT -j prepwizard \
    -disulfides -minimize_adj_h -label_pkas -fillsidechains -fillloops -noimpref

new_case ph_norm
append_conf "export PREPWIZARD_PH=7.00"
append_conf "export PREPWIZARD_EPIK_PH=7"
run_stage
assert_eq 0 "$STAGE_RC" "ph normalization exit"
assert_arg_seq "ph norm" \
    -propka_pH 7.00 -epik_pH 7.0000 \
    -f S-OPLS -HOST localhost -WAIT -j prepwizard \
    -disulfides -minimize_adj_h -label_pkas -fillsidechains -fillloops -noimpref

new_case ph_follow
append_conf "export PREPWIZARD_PH=8.0"
append_conf "export PREPWIZARD_EPIK_PH=follow"
run_stage
assert_eq 0 "$STAGE_RC" "ph follow exit"
assert_arg_seq "ph follow" \
    -propka_pH 8.0 -epik_pH 8.0000 \
    -f S-OPLS -HOST localhost -WAIT -j prepwizard \
    -disulfides -minimize_adj_h -label_pkas -fillsidechains -fillloops -noimpref

for bad in abc -1 15 NaN Inf; do
    new_case "bad_epik_${bad}"
    append_conf "export PREPWIZARD_EPIK_PH=${bad}"
    run_stage
    if (( STAGE_RC != 0 )); then pass; else fail "bad EPIK pH ${bad} should fail"; fi
    assert_not_exists "$PROJECT/state/prepwizard.done"
    assert_no_prepwizard "bad EPIK pH ${bad}"
    assert_contains "$STAGE_LOG_TEXT" "invalid" "bad EPIK pH ${bad} message"
done

# ---------------------------------------------------------------------------
# PREPWIZARD_PROPKA_FAIL_ACTION accepts only warn/error.
# ---------------------------------------------------------------------------
new_case bad_propka_action
append_conf "export PREPWIZARD_PROPKA_FAIL_ACTION=off"
run_stage
if (( STAGE_RC != 0 )); then pass; else fail "PROPKA action off should be rejected"; fi
assert_not_exists "$PROJECT/state/prepwizard.done"
assert_no_prepwizard "PROPKA action off"

# ---------------------------------------------------------------------------
# Forced states: spaced states, insertion code, normalization, validation.
# ---------------------------------------------------------------------------
new_case force_valid
append_conf "export PREPWIZARD_FORCE_STATES='A:377=hie, A:553=Flip   HID, B:10A=HIP'"
run_stage
assert_eq 0 "$STAGE_RC" "force valid exit"
assert_arg_seq "force valid" "${DEFAULT_ARGS[@]}" \
    -force A:377 HIE -force A:553 "Flip HID" -force B:10A HIP

new_case force_blank
append_conf "export PREPWIZARD_FORCE_STATES='   '"
run_stage
assert_eq 0 "$STAGE_RC" "blank force states exit"
assert_arg_seq "blank force states" "${DEFAULT_ARGS[@]}"

for bad_force in \
    'A:377=HIE,' \
    'A:377=HIE,,A:553=HID' \
    'A:377=HIE,A:377=HID' \
    'A:377=XYZ' \
    'A:377:Q=HIE' \
    'A:377HIE' \
    ',A:377=HIE'; do
    new_case "bad_force_${CASE_N}"
    append_conf "export PREPWIZARD_FORCE_STATES='${bad_force}'"
    run_stage
    if (( STAGE_RC != 0 )); then pass; else fail "bad force states should fail: ${bad_force}"; fi
    assert_not_exists "$PROJECT/state/prepwizard.done"
    assert_no_prepwizard "bad force states ${bad_force}"
    assert_contains "$STAGE_LOG_TEXT" "PREPWIZARD_FORCE_STATES" "bad force message ${bad_force}"
done

# ---------------------------------------------------------------------------
# PROPKA failed detection: warn vs error, case-insensitive, missing log.
# ---------------------------------------------------------------------------
new_case propka_warn
PW_LOG_MODE="propka_fail"
run_stage
assert_eq 0 "$STAGE_RC" "propka warn exit"
assert_file_exists "$PROJECT/state/prepwizard.done"
assert_contains "$STAGE_LOG_TEXT" "PROPKA failed" "propka warn text"

new_case propka_upper
PW_LOG_MODE="propka_upper"
run_stage
assert_eq 0 "$STAGE_RC" "propka upper warn exit"
assert_file_exists "$PROJECT/state/prepwizard.done"
assert_contains "$STAGE_LOG_TEXT" "PROPKA failed" "propka upper detection"

new_case propka_error
PW_LOG_MODE="propka_fail"
append_conf "export PREPWIZARD_PROPKA_FAIL_ACTION=error"
run_stage
if (( STAGE_RC != 0 )); then pass; else fail "propka error should fail"; fi
assert_not_exists "$PROJECT/state/prepwizard.done"
assert_contains "$STAGE_LOG_TEXT" "PROPKA failed" "propka error text"

new_case propka_missing_warn
PW_LOG_MODE="none"
run_stage
assert_eq 0 "$STAGE_RC" "missing log warn exit"
assert_file_exists "$PROJECT/state/prepwizard.done"
assert_contains "$STAGE_LOG_TEXT" "log not found" "missing log warn"

new_case propka_missing_error
PW_LOG_MODE="none"
append_conf "export PREPWIZARD_PROPKA_FAIL_ACTION=error"
run_stage
if (( STAGE_RC != 0 )); then pass; else fail "missing log error should fail"; fi
assert_not_exists "$PROJECT/state/prepwizard.done"

# ---------------------------------------------------------------------------
# Metal QA action: warn / error / off, and execution-error handling.
# ---------------------------------------------------------------------------
new_case metal_warn
METAL_RC="10"
METAL_STATUS="VIOLATION"
METAL_DETAIL="VIOLATION model=1 metal=ZN A:802 type=HIS_PROTONATED_COORDINATION residue=HIP A:377 atom=N distance=2.44 source=his"
run_stage
assert_eq 0 "$STAGE_RC" "metal warn exit"
assert_file_exists "$PROJECT/state/prepwizard.done"
assert_contains "$STAGE_LOG_TEXT" "metal/His QA reported violations" "metal warn text"

new_case metal_error
METAL_RC="10"
METAL_STATUS="VIOLATION"
append_conf "export PREPWIZARD_METAL_QA_ACTION=error"
run_stage
if (( STAGE_RC != 0 )); then pass; else fail "metal error should fail"; fi
assert_not_exists "$PROJECT/state/prepwizard.done"

new_case metal_off
METAL_RC="10"
METAL_STATUS="VIOLATION"
append_conf "export PREPWIZARD_METAL_QA_ACTION=off"
run_stage
assert_eq 0 "$STAGE_RC" "metal off exit"
assert_file_exists "$PROJECT/state/prepwizard.done"
assert_not_contains "$(cat "$RUN_LOG")" "validate_metal_his.py" "metal off skips tool"

new_case metal_exec_rc1
METAL_RC="1"
METAL_STATUS="VIOLATION"
run_stage
if (( STAGE_RC != 0 )); then pass; else fail "unexpected rc=1 must abort even under warn"; fi
assert_not_exists "$PROJECT/state/prepwizard.done"
assert_contains "$STAGE_LOG_TEXT" "execution failed" "rc1 execution error"

new_case metal_missing_marker
METAL_RC="0"
METAL_STATUS="none"
run_stage
if (( STAGE_RC != 0 )); then pass; else fail "missing PASS marker must abort"; fi
assert_not_exists "$PROJECT/state/prepwizard.done"

new_case metal_bad_elements
append_conf "export PREPWIZARD_METAL_ELEMENTS='ZN,'"
run_stage
if (( STAGE_RC != 0 )); then pass; else fail "invalid metal elements should fail"; fi
assert_not_exists "$PROJECT/state/prepwizard.done"
assert_no_prepwizard "invalid metal elements"

new_case metal_elements_case
append_conf "export PREPWIZARD_METAL_ELEMENTS='zn, fe'"
run_stage
assert_eq 0 "$STAGE_RC" "metal elements case exit"
assert_contains "$(cat "$RUN_LOG")" "--metal-elements ZN,FE" "metal elements normalized"

new_case metal_bad_cutoff
append_conf "export PREPWIZARD_METAL_N_CUTOFF=0"
run_stage
if (( STAGE_RC != 0 )); then pass; else fail "zero cutoff should fail"; fi
assert_not_exists "$PROJECT/state/prepwizard.done"
assert_no_prepwizard "zero cutoff"

# ---------------------------------------------------------------------------
# PREPARED_STRUCTURE: skips PrepWizard but still runs QA.
# ---------------------------------------------------------------------------
new_case prepared
prep="$SANDBOX/prepared_${CASE_N}.mae"
printf 'prepared\n' > "$prep"
append_conf "export PREPARED_STRUCTURE=\"$prep\""
run_stage
assert_eq 0 "$STAGE_RC" "prepared exit"
assert_file_exists "$PROJECT/state/prepwizard.done"
assert_no_prepwizard "prepared skips PrepWizard"
assert_contains "$(cat "$RUN_LOG")" "validate_metal_his.py" "prepared runs metal QA"
assert_eq "$(cat "$prep")" "$(cat "$PROJECT/prepwizard/prepwizard-out.maegz")" "prepared copied"

# ---------------------------------------------------------------------------
# Already-complete branch reruns QA and keeps existing done on error.
# ---------------------------------------------------------------------------
new_case done_warn
mkdir -p "$PROJECT/prepwizard"
printf 'old-output\n' > "$PROJECT/prepwizard/prepwizard-out.maegz"
printf 'STAGE=prepwizard\n' > "$PROJECT/state/prepwizard.done"
METAL_RC="10"
METAL_STATUS="VIOLATION"
run_stage
assert_eq 0 "$STAGE_RC" "done warn exit"
assert_file_exists "$PROJECT/state/prepwizard.done"
assert_no_prepwizard "done branch skips PrepWizard"
assert_contains "$(cat "$RUN_LOG")" "validate_metal_his.py" "done branch reruns QA"

new_case done_error
mkdir -p "$PROJECT/prepwizard"
printf 'old-output\n' > "$PROJECT/prepwizard/prepwizard-out.maegz"
printf 'STAGE=prepwizard\n' > "$PROJECT/state/prepwizard.done"
METAL_RC="10"
METAL_STATUS="VIOLATION"
append_conf "export PREPWIZARD_METAL_QA_ACTION=error"
run_stage
if (( STAGE_RC != 0 )); then pass; else fail "done branch QA error should fail"; fi
assert_file_exists "$PROJECT/state/prepwizard.done"

finish
