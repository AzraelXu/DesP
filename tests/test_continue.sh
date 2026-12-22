#!/bin/bash
# Continuation source checks, naming, provenance, and preparation retry.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

WORK="$SANDBOX/work"
ROOT="$WORK/projects"
FAKE="$SANDBOX/fake-schrodinger"
mkdir -p "$ROOT" "$FAKE"

mae_report() {
    local output="$1" report="$2"
    printf 'fake-cms\n' > "$output"
    printf '{"atom_count": 10, "frame_time_ps": 300000.0, "box": [1,0,0,0,1,0,0,0,1]}\n' > "$report"
}

cat > "$FAKE/run" <<'EOF'
#!/bin/bash
if [[ "$*" == *make_continuation_start.py* ]]; then
    out=""; rep=""
    while (( $# > 0 )); do
        case "$1" in
            --output) out="$2"; shift 2 ;;
            --report) rep="$2"; shift 2 ;;
            *) shift ;;
        esac
    done
    if [[ -f "$(dirname "$rep")/fail_once" ]]; then
        exit 1
    fi
    printf 'fake-cms\n' > "$out"
    printf '{"atom_count": 10, "frame_time_ps": 300000.0}\n' > "$rep"
    exit 0
fi
exec "$@"
EOF
chmod +x "$FAKE/run"

make_source() {
    local p="$1" sys="$2" target="${3:-300}" reached="${4:-300000}"
    mkdir -p "$p/state" "$p/desmond_md_job_$sys/desmond_md_job_${sys}_trj"
    cat > "$p/project.resolved.conf" <<CONF
SYSTEM_NAME='$sys'
MD_TIME_NS=$target
MD_TIME_PS=$((target * 1000))
MD_TRAJ_INTERVAL_PS=100
MD_SEED=7
SCH_WORK_ROOT='$WORK'
SCHRODINGER='$FAKE'
PROJECT_DIR='$p'
MMGBSA_START_FRAME='120'
MMGBSA_END_FRAME='180'
CONF
    printf 'export SYSTEM_NAME=%q\nexport MD_TIME_NS=%q\nexport MMGBSA_START_FRAME="120"\n' \
        "$sys" "$target" > "$p/system.conf.snapshot"
    printf 'STAGE=md\n' > "$p/state/md.done"
    : > "$p/state/jobs.env"
    printf 'Chemical time: %.1f ps, Step: 1, ns/day: 1\n' "$reached" \
        > "$p/desmond_md_job_$sys/desmond_md_job_$sys.log"
    printf 'template\n' > "$p/desmond_md_job_$sys/desmond_md_job_${sys}-in.cms"
}

run_continue() {
    env -i PATH="$SANDBOX/bin:/usr/bin:/bin" HOME="$SANDBOX/home" \
        LC_ALL=C TZ=UTC PIPELINE_ROOT="$REPO_ROOT" SCH_WORK_ROOT="$WORK" \
        SCHRODINGER="$FAKE" QSTAT="$SANDBOX/bin/qstat" \
        python3 "$REPO_ROOT/scripts/continue_run.py" "$@" 2>&1
}

# ---------------------------------------------------------------------------
# Completed source -> independent c1, final-frame tool called without touching source.
# ---------------------------------------------------------------------------
make_source "$ROOT/p1" p1
before="$(sha256sum "$ROOT/p1/project.resolved.conf" "$ROOT/p1/desmond_md_job_p1/desmond_md_job_p1-in.cms")"
out="$(run_continue p1 --dry-run)"
assert_eq 0 "$?" "prepare c1 from completed source"
assert_contains "$out" "p1_c1" "new system name"
[[ -f "$ROOT/p1_c1/inputs/continuation/start.cms" ]]
assert_eq 0 "$?" "start CMS created"
assert_contains "$(cat "$ROOT/p1_c1/system.conf")" "MD_INPUT_CMS=$ROOT/p1_c1" \
    "continuation points at its own start structure"
assert_contains "$(cat "$ROOT/p1_c1/system.conf")" "MD_TIME_NS=300.0" \
    "new segment length is set"
assert_contains "$(cat "$ROOT/p1_c1/system.conf")" "MMGBSA_START_FRAME=''" \
    "absolute analysis frame range is not inherited"
assert_contains "$(cat "$ROOT/p1_c1/system.conf")" "MMGBSA_END_FRAME=''" \
    "absolute analysis end frame is not inherited"
meta="$(cat "$ROOT/p1_c1/state/continuation.json")"
assert_contains "$meta" '"continuation_index": 1' "continuation index recorded"
assert_contains "$meta" '"cumulative_ns": 600.0' "cumulative provenance recorded"
assert_eq "$before" "$(sha256sum "$ROOT/p1/project.resolved.conf" "$ROOT/p1/desmond_md_job_p1/desmond_md_job_p1-in.cms")" \
    "source files are unchanged"

# An already-submitted child prevents another default segment from the parent.
printf 'MD_JOB=1\n' > "$ROOT/p1_c1/state/jobs.env"
out="$(run_continue p1 --dry-run)"
assert_eq 1 "$?" "second child is refused"
assert_contains "$out" "already has continuation" "branch refusal explains why"

# Explicit branch creates the next index in metadata, not from name parsing.
out="$(run_continue p1 --dry-run --allow-branch)"
assert_eq 0 "$?" "explicit branch allowed"
assert_contains "$out" "p1_c2" "branch gets next lineage index"

# ---------------------------------------------------------------------------
# Incomplete source and active jobs are refused.
# ---------------------------------------------------------------------------
make_source "$ROOT/short" short 500 350000
out="$(run_continue short --dry-run)"
assert_eq 1 "$?" "project below its own target is refused"
assert_contains "$out" "own target" "duration check uses source target"

make_source "$ROOT/running" running
printf 'MD_JOB=1234\n' > "$ROOT/running/state/jobs.env"
cat > "$SANDBOX/bin/qstat" <<'QSTAT'
#!/bin/bash
printf 'Job Id: 1234\n    job_state = R\n'
QSTAT
chmod +x "$SANDBOX/bin/qstat"
run_continue running --dry-run >/tmp/cont_running.out 2>&1
assert_eq 1 "$?" "active source job is refused"

# ---------------------------------------------------------------------------
# Names containing _c1 are not stripped. Preparation failure can be retried.
# ---------------------------------------------------------------------------
make_source "$ROOT/foo_c1" foo_c1
out="$(run_continue foo_c1 --dry-run)"
assert_eq 0 "$?" "base name with _c1 is accepted"
assert_contains "$out" "foo_c1_c1" "suffix is computed from metadata"

make_source "$ROOT/retry" retry
out="$(run_continue retry --dry-run)"
assert_eq 0 "$?" "initial preparation succeeds"
rm -f "$ROOT/retry_c1/system.conf" \
    "$ROOT/retry_c1/inputs/continuation/start.cms" \
    "$ROOT/retry_c1/state/continuation_start.json"
sed -i 's/"status": "prepared"/"status": "preparing"/' \
    "$ROOT/retry_c1/state/continuation.json"
out="$(run_continue retry --dry-run)"
assert_eq 0 "$?" "the same prepared project can finish and retry"
assert_contains "$out" "retry_c1" "retry does not rename or branch"
assert_contains "$(cat "$ROOT/retry_c1/state/continuation.json")" '"status": "prepared"' \
    "retry restores the prepared state"

finish