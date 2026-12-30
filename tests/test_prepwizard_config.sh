#!/bin/bash
# PrepWizard config: optional frozen-config lines and signature normalization.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

WORK="$SANDBOX/work"
INPUT="$SANDBOX/input.mae"
printf 'input\n' > "$INPUT"
mkdir -p "$WORK/projects/P"

CONF="$WORK/projects/P/project.resolved.conf"

run_sig() {
    rm -rf "$WORK/projects/P"
    mkdir -p "$WORK/projects/P"
    env -i PATH="/usr/bin:/bin" HOME="$SANDBOX/home" USER=testuser \
        LC_ALL=C TZ=UTC SCH_WORK_ROOT="$WORK" SCHRODINGER="$SANDBOX/no-schrodinger" \
        "$@" \
        bash -c '
            set -euo pipefail
            source "$1/config.sh"
            source "$1/scripts/lib/common.sh"
            SYSTEM_NAME="P"
            PROJECT_DIR="$2/projects/P"
            INPUT_STRUCTURE="$3"
            PREPARED_STRUCTURE=""
            RECEPTOR_ASL="chain A"
            LIGAND_ASL="chain B"
            ALIGN_ASL="chain A and backbone"
            compute_signature
            freeze_config >/dev/null 2>&1
        ' _ "$REPO_ROOT" "$WORK" "$INPUT"
}

sig0="$(run_sig)"
conf0="$(cat "$CONF")"
assert_not_contains "$conf0" "PREPWIZARD_EPIK_PH" "default conf omits optional vars"
assert_not_contains "$conf0" "PREPWIZARD_FORCE_STATES" "default conf omits force states"
assert_not_contains "$conf0" "PREPWIZARD_METAL_QA_ACTION" "default conf omits QA vars"

sig_ph8="$(run_sig PREPWIZARD_PH=8.0)"
if [[ "$sig_ph8" != "$sig0" ]]; then pass; else fail "PH=8 should change signature via epik_pH"; fi
assert_not_contains "$(cat "$CONF")" "PREPWIZARD_EPIK_PH" "PH=8 unset EPIK not frozen"

sig_ph8_epik7="$(run_sig PREPWIZARD_PH=8.0 PREPWIZARD_EPIK_PH=7.0)"
if [[ "$sig_ph8_epik7" != "$sig_ph8" ]]; then pass; else fail "explicit EPIK=7 at PH=8 should differ from follow"; fi
assert_contains "$(cat "$CONF")" "PREPWIZARD_EPIK_PH=" "explicit EPIK frozen"

sig_ph8_follow="$(run_sig PREPWIZARD_PH=8.0 PREPWIZARD_EPIK_PH=follow)"
assert_eq "$sig_ph8" "$sig_ph8_follow" "follow matches linked PH signature"

sig_epik_norm_a="$(run_sig PREPWIZARD_EPIK_PH=7.00)"
sig_epik_norm_b="$(run_sig PREPWIZARD_EPIK_PH=7)"
assert_eq "$sig_epik_norm_a" "$sig_epik_norm_b" "EPIK 7.00 and 7 normalize equally"

sig_force_a="$(run_sig PREPWIZARD_FORCE_STATES='A:553=Flip HID,A:377=hie')"
conf_force="$(cat "$CONF")"
assert_contains "$conf_force" "PREPWIZARD_FORCE_STATES=" "force states frozen"
sig_force_b="$(run_sig PREPWIZARD_FORCE_STATES='A:377=HIE, A:553=flip   hid')"
assert_eq "$sig_force_a" "$sig_force_b" "force states signature is canonical and sorted"
if [[ "$sig_force_a" != "$sig0" ]]; then pass; else fail "force states should change signature"; fi

sig_qa="$(run_sig PREPWIZARD_METAL_QA_ACTION=error PREPWIZARD_METAL_ELEMENTS=zn PREPWIZARD_METAL_N_CUTOFF=3.5)"
assert_eq "$sig0" "$sig_qa" "QA policy does not affect scientific signature"
conf_qa="$(cat "$CONF")"
assert_contains "$conf_qa" "PREPWIZARD_METAL_QA_ACTION=error" "QA action frozen"
assert_contains "$conf_qa" "PREPWIZARD_METAL_ELEMENTS=zn" "metal elements frozen"
assert_contains "$conf_qa" "PREPWIZARD_METAL_N_CUTOFF=3.5" "N cutoff frozen"

finish
