#!/bin/bash
# Contacts backfill: one stage only, old job history preserved, active job refused.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

WORK="$SANDBOX/work"
PROJECT="$WORK/projects/pdc1"
FAKE="$SANDBOX/schrodinger"
mkdir -p "$PROJECT/state" "$PROJECT/analysis/rmsd" "$PROJECT/inputs" \
    "$FAKE/utilities" "$SANDBOX/reports"
printf 'SCH_WORK_ROOT=%s\n' "$WORK" > "$WORK/.desmond_work_root"
printf 'structure\n' > "$PROJECT/inputs/in.mae"
printf 'SYSTEM_NAME="pdc1"\n' > "$PROJECT/project.resolved.conf"
printf 'eaf\n' > "$PROJECT/analysis/rmsd/pdc1-out.eaf"
cat > "$PROJECT/state/jobs.env" <<'EOF'
RUN_ID=old_run
PREP_JOB=101
MIN_JOB=102
MD_JOB=103
ANALYSIS_JOB=104
MMGBSA_JOB=105
SUBMITTED_AT=old
EOF

cp "$REPO_ROOT/tests/fixtures/fake_schrodinger/run" "$FAKE/run"
chmod +x "$FAKE/run"
printf '#!/bin/bash\necho "DESMOND_MAIN DESMOND_GPGPU PRIMEX_MAIN"\n' \
    > "$FAKE/utilities/licutil"
printf '#!/bin/bash\nexit 0\n' > "$FAKE/utilities/multisim"
chmod +x "$FAKE/utilities/licutil" "$FAKE/utilities/multisim"
python3 "$REPO_ROOT/tests/fixtures/make_structure_report.py" \
    "$SANDBOX/reports/in.mae.json" "ligand=chain B;receptor=chain A"

QSUB_LOG="$SANDBOX/qsub.log"
: > "$QSUB_LOG"
cat > "$SANDBOX/bin/qsub" <<'EOF'
#!/bin/bash
echo "$*" >> "$QSUB_LOG"
echo 5001
EOF
cat > "$SANDBOX/bin/qstat" <<'EOF'
#!/bin/bash
echo "Job Id: ${2:-0}"
echo "    job_state = ${FAKE_JOB_STATE:-C}"
EOF
chmod +x "$SANDBOX/bin/qsub" "$SANDBOX/bin/qstat"

cat > "$WORK/systems.conf" <<CONF
SYSTEM_NAME="pdc1"
PROJECT_DIR="$PROJECT"
INPUT_STRUCTURE="$PROJECT/inputs/in.mae"
PREPARED_STRUCTURE=""
RECEPTOR_ASL="chain A"
LIGAND_ASL="chain B"
ALIGN_ASL="(chain A) and backbone and not (atom.ele H)"
MD_TIME_NS=300
MD_TIME_PS=300000
MD_TRAJECTORY_INTERVAL=100
MD_TRAJ_INTERVAL_PS=100
MD_SEED=7
MD_TEMPERATURE=300.0
MD_CUTOFF=9.0
RUN_ANALYSIS=no
RUN_MMGBSA=yes
CONF

run_submit() {
    env -i PATH="$SANDBOX/bin:/usr/bin:/bin" HOME="$SANDBOX/home" USER=testuser \
        LC_ALL=C TZ=UTC SCH_WORK_ROOT="$WORK" PIPELINE_ROOT="$REPO_ROOT" \
        SCHRODINGER="$FAKE" QSUB="$SANDBOX/bin/qsub" \
        QSTAT="$SANDBOX/bin/qstat" QSUB_LOG="$QSUB_LOG" \
        FAKE_INSPECT_DIR="$SANDBOX/reports" FAKE_JOB_STATE="${FAKE_JOB_STATE:-C}" \
        bash "$REPO_ROOT/scripts/submit_system.sh" "$WORK/systems.conf" \
        --from contacts "$@" 2>&1
}

before_conf="$(sha256sum "$PROJECT/project.resolved.conf" | awk '{print $1}')"
out="$(run_submit)"
assert_eq 0 "$?" "contacts-only submission succeeds even with RUN_ANALYSIS=no"
assert_eq "$before_conf" "$(sha256sum "$PROJECT/project.resolved.conf" | awk '{print $1}')" \
    "contacts backfill does not rewrite the frozen configuration"
assert_eq 1 "$(wc -l < "$QSUB_LOG")" "only one job is submitted"
assert_contains "$(cat "$QSUB_LOG")" "contacts." "submitted job is contacts"
assert_not_contains "$(cat "$QSUB_LOG")" "mmgbsa." "MM-GBSA is not submitted"
jobs="$(cat "$PROJECT/state/jobs.env")"
assert_contains "$jobs" "PREP_JOB=101" "old prep job preserved"
assert_contains "$jobs" "MD_JOB=103" "old MD job preserved"
assert_contains "$jobs" "ANALYSIS_JOB=104" "old analysis job preserved"
assert_contains "$jobs" "MMGBSA_JOB=105" "old MM-GBSA job preserved"
assert_contains "$jobs" "RUN_ID=old_run" "main run id preserved"
assert_contains "$jobs" "CONTACTS_JOB=5001" "contacts job recorded"
assert_contains "$jobs" "CONTACTS_RUN_ID=" "contacts run id recorded separately"

FAKE_JOB_STATE=R run_submit >/tmp/contacts_active.out 2>&1
assert_eq 1 "$?" "active contacts job prevents duplicate submission"
assert_eq 1 "$(wc -l < "$QSUB_LOG")" "no second qsub for an active job"

finish