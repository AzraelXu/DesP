#!/bin/bash
# Continuation submits md -> analysis -> contacts and mmgbsa without prep.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

WORK="$SANDBOX/work"
ROOT="$WORK/projects"
FAKE="$SANDBOX/sch"
mkdir -p "$ROOT" "$FAKE/utilities"
printf '#!/bin/bash\necho "DESMOND_MAIN DESMOND_GPGPU PRIMEX_MAIN"\n' \
    > "$FAKE/utilities/licutil"
printf '#!/bin/bash\nexit 0\n' > "$FAKE/utilities/multisim"
chmod +x "$FAKE/utilities/licutil" "$FAKE/utilities/multisim"
cat > "$FAKE/run" <<'RUN'
#!/bin/bash
script="${2:-}"
case "$(basename "$script")" in
    make_continuation_start.py)
        out=""; rep=""
        while (( $# > 0 )); do
            case "$1" in
                --output) out="$2"; shift 2 ;;
                --report) rep="$2"; shift 2 ;;
                *) shift ;;
            esac
        done
        printf 'start-cms\n' > "$out"
        printf '{"atom_count": 10}\n' > "$rep"
        ;;
    validate_cms.py) ;;
    *) exec "$@" ;;
esac
RUN
chmod +x "$FAKE/run"

QSUB_LOG="$SANDBOX/qsub.log"
: > "$QSUB_LOG"
cat > "$SANDBOX/bin/qsub" <<'EOF'
#!/bin/bash
echo "$*" >> "$QSUB_LOG"
id=$((2000 + $(wc -l < "$QSUB_LOG")))
echo "$id"
EOF
chmod +x "$SANDBOX/bin/qsub"
cat > "$SANDBOX/bin/qstat" <<'EOF'
#!/bin/bash
echo "Job Id: 2000"
echo "    job_state = C"
EOF
chmod +x "$SANDBOX/bin/qstat"

P="$ROOT/sub"
mkdir -p "$P/state" "$P/desmond_md_job_sub/desmond_md_job_sub_trj"
cat > "$P/project.resolved.conf" <<CONF
SYSTEM_NAME='sub'
PROJECT_DIR='$P'
INPUT_STRUCTURE='$P/inputs/in.mae'
PREPARED_STRUCTURE=''
RECEPTOR_ASL='chain A'
LIGAND_ASL='chain B'
MD_TIME_NS=300
MD_TIME_PS=300000
MD_TRAJ_INTERVAL_PS=100
MD_SEED=7
SCH_WORK_ROOT='$WORK'
SCHRODINGER='$FAKE'
MMGBSA_START_FRAME=''
MMGBSA_END_FRAME=''
CONF
cat > "$P/system.conf.snapshot" <<CONF
SYSTEM_NAME=sub
INPUT_STRUCTURE=$P/inputs/in.mae
RECEPTOR_ASL="chain A"
LIGAND_ASL="chain B"
MD_TIME_NS=300
MD_TRAJ_INTERVAL_PS=100
MMGBSA_LAST_NS=100
MMGBSA_STEP_SIZE=2
CONF
printf 'STAGE=md\n' > "$P/state/md.done"
: > "$P/state/jobs.env"
printf 'Chemical time: 300000.0 ps, Step: 1, ns/day: 1\n' \
    > "$P/desmond_md_job_sub/desmond_md_job_sub.log"
printf 'template\n' > "$P/desmond_md_job_sub/desmond_md_job_sub-in.cms"

out="$(env -i PATH="$SANDBOX/bin:/usr/bin:/bin" HOME="$SANDBOX/home" \
    LC_ALL=C TZ=UTC PIPELINE_ROOT="$REPO_ROOT" SCH_WORK_ROOT="$WORK" \
    SCHRODINGER="$FAKE" QSUB="$SANDBOX/bin/qsub" QSTAT="$SANDBOX/bin/qstat" \
    QSUB_LOG="$QSUB_LOG" QSTAT_LOG="$SANDBOX/qstat.log" \
    python3 "$REPO_ROOT/scripts/continue_run.py" sub 2>&1)"
rc=$?
assert_eq 0 "$rc" "continuation submission succeeds"
assert_contains "$out" "Submitted continuation sub_c1" "command reports submission"
assert_contains "$(cat "$ROOT/sub_c1/state/continuation.json")" '"status": "submitted"' \
    "submitted state recorded"
compgen -G "$ROOT/sub_c1/pbs/md.*.pbs" >/dev/null
assert_eq 0 "$?" "MD PBS rendered"
! compgen -G "$ROOT/sub_c1/pbs/prep.*.pbs" >/dev/null
assert_eq 0 "$?" "prep PBS is not rendered"
! compgen -G "$ROOT/sub_c1/pbs/min.*.pbs" >/dev/null
assert_eq 0 "$?" "min PBS is not rendered"

assert_eq 4 "$(wc -l < "$QSUB_LOG")" "four downstream jobs submitted"
qlog="$(cat "$QSUB_LOG")"
assert_contains "$qlog" "analysis." "analysis submitted"
assert_contains "$qlog" "contacts." "contacts submitted"
assert_contains "$qlog" "mmgbsa." "mmgbsa submitted"
assert_contains "$qlog" "depend=afterok:2002" \
    "contacts depends on the analysis job, not MM-GBSA"
assert_contains "$qlog" "depend=afterok:2001" \
    "MM-GBSA still depends only on MD"

finish