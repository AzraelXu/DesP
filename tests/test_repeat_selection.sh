#!/bin/bash
# desmond-repeat selection: cutoff semantics, GB fallbacks, path remapping,
# dry-run zero writes, and existing-target policies.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

WORK="$SANDBOX/work"
mkdir -p "$WORK/projects" "$WORK/systems"
printf 'SCH_WORK_ROOT=%s\n' "$WORK" > "$WORK/.desmond_work_root"

write_conf() {
    local name="$1"
    local project_dir="$2"
    local input="$3"
    local extra="${4:-}"
    cat > "$project_dir/project.resolved.conf" <<EOF
export SYSTEM_NAME=$name
export PROJECT_DIR=$project_dir
export INPUT_STRUCTURE=$input
export PREPARED_STRUCTURE=''
export RECEPTOR_ASL='chain A'
export LIGAND_ASL='chain B'
export ALIGN_ASL='(chain A) and backbone and not (atom.ele H)'
export FORCEFIELD=S-OPLS
export SOLVENT=SPC
export BUFFER_SIZE=10.0
export SALT_CONC=0.15
export MD_TIME_NS=300
export MD_TEMPERATURE=300.0
export MD_TRAJ_INTERVAL_PS=1000.0
export MD_CUTOFF=9.0
export MMGBSA_LAST_NS=100
export MMGBSA_STEP_SIZE=2
export MMGBSA_START_FRAME=''
export MMGBSA_END_FRAME=''
export PREPWIZARD_PH=7.0
export PREPWIZARD_DISULFIDES=yes
export PREPWIZARD_FILLSIDECHAINS=yes
export PREPWIZARD_FILLLOOPS=yes
export PREPWIZARD_NOIMPREF=yes
export PREPWIZARD_MINIMIZE_ADJ_H=yes
export PREPWIZARD_LABEL_PKAS=yes
export RUN_ANALYSIS=yes
export RUN_MMGBSA=yes
export MD_SEED=12345
export SIGNATURE=deadbeef
$extra
EOF
}

make_project_fixture() {
    local name="$1"
    local mean="$2"
    local mode="${3:-ok}"
    local pdir="$WORK/projects/$name"
    mkdir -p "$pdir/inputs" "$pdir/results" "$pdir/analysis/mmgbsa" \
             "$pdir/desmond_min_job_$name"
    printf 'structure\n' > "$pdir/inputs/in.mae"
    printf 'cms-%s\n' "$name" > "$pdir/desmond_min_job_$name/desmond_min_job_$name-out.cms"
    write_conf "$name" "$pdir" "$pdir/inputs/in.mae"
    case "$mode" in
        ok)
            printf '{"mean": %s, "sem": 1.0, "n": 10, "std": 3.0, "min": -200.0, "max": -10.0, "csv": ""}\n' \
                "$mean" > "$pdir/results/mmgbsa_summary.json"
            ;;
        nan)
            printf '{"mean": NaN, "sem": 1.0, "n": 10}\n' \
                > "$pdir/results/mmgbsa_summary.json"
            ;;
        missing)
            ;;
        csv)
            cat > "$pdir/analysis/mmgbsa/mmgbsa_${name}-prime-out.csv" <<'CSV'
title,r_psp_MMGBSA_dG_Bind
x,-100.0
x,NaN
x,-200.0
x,
CSV
            ;;
    esac
}

run_repeat() {
    env -i PATH="$SANDBOX/bin:/usr/bin:/bin" HOME="$SANDBOX/home" USER=testuser \
        LC_ALL=C TZ=UTC SCH_WORK_ROOT="$WORK" PIPELINE_ROOT="$REPO_ROOT" \
        python3 "$REPO_ROOT/scripts/submit_repeats.py" --color never "$@" 2>&1
}

make_project_fixture strong -120
make_project_fixture weak -80
make_project_fixture badnan 0 nan
make_project_fixture missing 0 missing
make_project_fixture csvonly -150 csv

# ---------------------------------------------------------------------------
# Dry run: selection, skips, target paths, and zero writes.
# ---------------------------------------------------------------------------
out="$(run_repeat --gb-cutoff -100 --dry-run)"
rc=$?
assert_eq 0 "$rc" "dry-run exit"
assert_contains "$out" "strong  mean=-120.00" "strong selected"
assert_contains "$out" "csvonly  mean=-150.00" "csv fallback mean"
assert_contains "$out" "projects/strong_r1" "r1 target shown"
assert_contains "$out" "systems/repeats/strong.r1.conf" "repeat config shown"
assert_contains "$out" "desmond_min_job_strong-out.cms (round-0, read-only)" "start CMS shown"
assert_contains "$out" "--from md" "submit command shown"
assert_contains "$out" "[EXCLUDED] weak" "weak excluded"
assert_contains "$out" "[SKIP]     badnan" "NaN summary skipped"
assert_contains "$out" "[SKIP]     missing" "missing summary skipped"
assert_contains "$out" "selected: 2" "dry-run selection count"
assert_not_exists "$WORK/projects/strong_r1" "dry-run creates no target"
assert_not_exists "$WORK/systems/repeats" "dry-run creates no config dir"
assert_not_exists "$WORK/repeats" "dry-run creates no manifest dir"

# Strict cutoff is <=: -130 keeps only csvonly (-150).
out="$(run_repeat --gb-cutoff -130 --dry-run)"
assert_contains "$out" "selected: 1" "cutoff excludes less negative"
assert_contains "$out" "[EXCLUDED] strong" "strong excluded at -130"

# ---------------------------------------------------------------------------
# Omitting --gb-cutoff selects every round-0 compound with start files,
# including projects without MM-GBSA results.
# ---------------------------------------------------------------------------
out="$(run_repeat --dry-run)"
rc=$?
assert_eq 0 "$rc" "all-mode dry-run exit"
assert_contains "$out" "all round-0 compounds (no GB cutoff)" "all-mode label"
assert_contains "$out" "strong  mean=-120.00" "all-mode keeps strong"
assert_contains "$out" "weak  mean=-80.00" "all-mode ignores the old cutoff"
assert_contains "$out" "badnan  no MM-GBSA result" "all-mode includes NaN summary"
assert_contains "$out" "missing  no MM-GBSA result" "all-mode includes missing summary"
assert_contains "$out" "csvonly  mean=-150.00" "all-mode keeps csv fallback"
assert_contains "$out" "selected: 5" "all-mode selects all eligible compounds"

# ---------------------------------------------------------------------------
# Repeat id selection and existing-target policies.
# ---------------------------------------------------------------------------
out="$(run_repeat --gb-cutoff -100 --repeat-id r3 --dry-run)"
assert_contains "$out" "projects/strong_r3" "--repeat-id r3 target"

mkdir -p "$WORK/projects/strong_r1/state"
cat > "$WORK/projects/strong_r1/state/repeat.json" <<'EOF'
{"schema": 1, "tool": "desmond-repeat", "status": "submitted",
 "repeat_id": "r1", "system_name": "strong_r1", "repeat_of": "strong",
 "request_fingerprint": "different"}
EOF
out="$(run_repeat --gb-cutoff -100 --dry-run)"
rc=$?
assert_eq 0 "$rc" "repeat-owned target dry-run exit"
assert_contains "$out" "projects/strong_r2" "repeat-owned target bumps to r2"

mkdir -p "$WORK/projects/strong_r2"
rc=0
out="$(run_repeat --gb-cutoff -100 --dry-run)" || rc=$?
assert_eq 2 "$rc" "foreign target default error exit"
assert_contains "$out" "[CONFLICT] strong" "foreign target conflict"
assert_contains "$out" "projects/strong_r2" "conflict names the foreign path"

rc=0
out="$(run_repeat --gb-cutoff -100 --dry-run --on-existing next)" || rc=$?
assert_eq 0 "$rc" "explicit next exit"
assert_contains "$out" "projects/strong_r3" "explicit next bumps past foreign"

rc=0
out="$(run_repeat --gb-cutoff -100 --dry-run --on-existing skip)" || rc=$?
assert_eq 0 "$rc" "skip policy exit"
assert_contains "$out" "[SKIP]     strong" "skip policy skips compound"
assert_not_contains "$out" "target    : $WORK/projects/strong_r1" \
    "skip policy shows no target"

rc=0
out="$(run_repeat --gb-cutoff -100 --dry-run --on-existing error)" || rc=$?
assert_eq 2 "$rc" "error policy exit"

# ---------------------------------------------------------------------------
# Input path remapping (pilot copy of a round-0 project).
# ---------------------------------------------------------------------------
pilot="$WORK/projects/pilot"
mkdir -p "$pilot/inputs" "$pilot/results" "$pilot/desmond_min_job_pilot"
printf 'structure\n' > "$pilot/inputs/in.mae"
printf 'cms\n' > "$pilot/desmond_min_job_pilot/desmond_min_job_pilot-out.cms"
printf '{"mean": -120.0, "sem": 1.0, "n": 10}\n' > "$pilot/results/mmgbsa_summary.json"
write_conf pilot "$pilot" "/stale/prod/projects/pilot/inputs/in.mae" \
    "export PROJECT_DIR=/stale/prod/projects/pilot"
out="$(run_repeat --gb-cutoff -100 --dry-run)"
assert_contains "$out" "$pilot/inputs/in.mae (round-0, read-only)" \
    "stale PROJECT_DIR prefix remapped"

# ---------------------------------------------------------------------------
# Missing start CMS and invalid arguments.
# ---------------------------------------------------------------------------
rm -f "$WORK/projects/weak/desmond_min_job_weak/desmond_min_job_weak-out.cms"
out="$(run_repeat --gb-cutoff -50 --dry-run)"
assert_contains "$out" "[SKIP]     weak" "missing min CMS skipped"
assert_contains "$out" "round-0 minimized CMS not found" "missing min CMS reason"

out="$(run_repeat --dry-run)"
assert_contains "$out" "[SKIP]     weak" "all-mode skips missing min CMS"
assert_contains "$out" "round-0 minimized CMS not found" "all-mode min CMS reason"
assert_contains "$out" "selected: 4" "all-mode excludes missing-start compound"

rc=0
run_repeat --gb-cutoff NaN --dry-run >/dev/null 2>&1 || rc=$?
assert_eq 2 "$rc" "non-finite cutoff rejected"
rc=0
run_repeat --gb-cutoff -100 --repeat-id r0 --dry-run >/dev/null 2>&1 || rc=$?
assert_eq 2 "$rc" "r0 repeat id rejected"
rc=0
run_repeat --gb-cutoff -100 --on-existing bogus --dry-run >/dev/null 2>&1 || rc=$?
assert_eq 2 "$rc" "invalid existing policy rejected"

finish