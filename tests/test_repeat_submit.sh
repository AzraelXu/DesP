#!/bin/bash
# desmond-repeat submission: r1 job/log naming, seeded MD start, seed
# exclusion, overwrite protection, and chain-level concurrency accounting.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

assert_dir_exists() {
    if [[ -d "$1" ]]; then pass; else fail "expected dir: $1"; fi
}

WORK="$SANDBOX/work"
mkdir -p "$WORK/projects" "$WORK/systems"
printf 'SCH_WORK_ROOT=%s\n' "$WORK" > "$WORK/.desmond_work_root"

FAKE_SCH="$SANDBOX/schrodinger"
mkdir -p "$FAKE_SCH/utilities"
cp "$REPO_ROOT/tests/fixtures/fake_schrodinger/run" "$FAKE_SCH/run"
chmod +x "$FAKE_SCH/run"
printf '#!/bin/bash\necho "DESMOND_MAIN DESMOND_GPGPU PRIMEX_MAIN"\n' \
    > "$FAKE_SCH/utilities/licutil"
chmod +x "$FAKE_SCH/utilities/licutil"
: > "$FAKE_SCH/utilities/multisim"
chmod +x "$FAKE_SCH/utilities/multisim"

REPORTS="$SANDBOX/reports"
mkdir -p "$REPORTS"
python3 "$REPO_ROOT/tests/fixtures/make_structure_report.py" \
    "$REPORTS/in.mae.json" "ligand=B;receptor=A"

QSUB_LOG="$SANDBOX/qsub.log"
QSTAT_LOG="$SANDBOX/qstat.log"
QSTAT_COUNTER="$SANDBOX/qstat.counter"
: > "$QSUB_LOG"
: > "$QSTAT_LOG"
cat > "$SANDBOX/bin/qsub" <<'EOF'
#!/bin/bash
echo "$*" >> "$QSUB_LOG"
id=$((1000 + $(wc -l < "$QSUB_LOG")))
echo "$id"
EOF
chmod +x "$SANDBOX/bin/qsub"
cat > "$SANDBOX/bin/qstat" <<'EOF'
#!/bin/bash
shift || true
[[ "${1:-}" == "-1" ]] && shift
id="${1:-0}"
echo "$*" >> "$QSTAT_LOG"
count=0
[[ -f "$QSTAT_COUNTER" ]] && count="$(cat "$QSTAT_COUNTER")"
count=$((count + 1))
echo "$count" > "$QSTAT_COUNTER"
if (( count <= ${QSTAT_BUSY_CALLS:-0} )); then
    state=R
else
    state=C
fi
echo "Job Id: ${id}.cluster"
echo "    job_state = $state"
echo "    exit_status = 0"
EOF
chmod +x "$SANDBOX/bin/qstat"

write_conf() {
    local name="$1"
    local pdir="$2"
    cat > "$pdir/project.resolved.conf" <<EOF
export SYSTEM_NAME=$name
export PROJECT_DIR=$pdir
export INPUT_STRUCTURE=$pdir/inputs/in.mae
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
EOF
}

make_r0() {
    local work="$1"
    local name="$2"
    local mean="$3"
    local pdir="$work/projects/$name"
    mkdir -p "$pdir/inputs" "$pdir/results" "$pdir/desmond_min_job_$name"
    printf 'structure\n' > "$pdir/inputs/in.mae"
    printf 'cms-for-%s\n' "$name" \
        > "$pdir/desmond_min_job_$name/desmond_min_job_$name-out.cms"
    write_conf "$name" "$pdir"
    printf '{"mean": %s, "sem": 1.0, "n": 10, "std": 3.0, "csv": ""}\n' \
        "$mean" > "$pdir/results/mmgbsa_summary.json"
}

run_repeat() {
    local work="$1"
    shift
    env -i PATH="$SANDBOX/bin:/usr/bin:/bin" HOME="$SANDBOX/home" USER=testuser \
        LC_ALL=C TZ=UTC SCH_WORK_ROOT="$work" PIPELINE_ROOT="$REPO_ROOT" \
        SCHRODINGER="$FAKE_SCH" QSUB="$SANDBOX/bin/qsub" \
        QSTAT="$SANDBOX/bin/qstat" QSUB_LOG="$QSUB_LOG" QSTAT_LOG="$QSTAT_LOG" \
        QSTAT_COUNTER="$QSTAT_COUNTER" FAKE_INSPECT_DIR="$REPORTS" \
        QSTAT_BUSY_CALLS="${QSTAT_BUSY_CALLS:-0}" \
        python3 "$REPO_ROOT/scripts/submit_repeats.py" --color never "$@" 2>&1
}

make_r0 "$WORK" a -120
make_r0 "$WORK" b -110
cat >> "$WORK/projects/a/project.resolved.conf" <<'EOF'
export PREPWIZARD_EPIK_PH=7.5
export PREPWIZARD_FORCE_STATES='A:377=HIE'
export PREPWIZARD_METAL_QA_ACTION=error
EOF

src_a="$WORK/projects/a/desmond_min_job_a/desmond_min_job_a-out.cms"
src_a_sha="$(sha256sum "$src_a" | awk '{print $1}')"
r0_conf_sha="$(sha256sum "$WORK/projects/a/project.resolved.conf" | awk '{print $1}')"

# ---------------------------------------------------------------------------
# First submission: md-only chain, r1 naming, copied start CMS, new seed.
# ---------------------------------------------------------------------------
out="$(run_repeat "$WORK" --gb-cutoff -115)"
rc=$?
assert_eq 0 "$rc" "submit exit"
assert_contains "$out" "submitted a_r1" "a_r1 submitted"
assert_file_exists "$WORK/projects/a_r1/state/repeat.json"
assert_eq "" "$(find "$WORK/projects" -maxdepth 1 -name '.repeat-tmp.*' -print -quit)" "staging cleaned"

dst_a="$WORK/projects/a_r1/desmond_min_job_a_r1/desmond_min_job_a_r1-out.cms"
assert_file_exists "$dst_a"
assert_eq "$src_a_sha" "$(sha256sum "$dst_a" | awk '{print $1}')" \
    "min CMS copy sha256"
assert_eq "$src_a_sha" "$(sha256sum "$src_a" | awk '{print $1}')" \
    "round-0 min CMS unchanged"
assert_eq "$r0_conf_sha" "$(sha256sum "$WORK/projects/a/project.resolved.conf" | awk '{print $1}')" \
    "round-0 frozen config unchanged"

conf="$WORK/systems/repeats/a.r1.conf"
assert_file_exists "$conf"
conf_text="$(cat "$conf")"
assert_contains "$conf_text" 'SYSTEM_NAME="a_r1"' "repeat system name"
assert_contains "$conf_text" 'REPEAT_ID="r1"' "repeat id frozen"
assert_contains "$conf_text" 'REPEAT_OF="a"' "repeat source compound"
assert_contains "$conf_text" 'REPEAT_START_FROM="md"' "repeat start stage"
assert_contains "$conf_text" 'REPEAT_EXCLUDE_SEEDS="12345"' "round-0 seed excluded"
assert_contains "$conf_text" 'MD_SEED=""' "repeat seed left empty"
assert_not_contains "$conf_text" "SYSTEM_CONF=" "no stale SYSTEM_CONF"
assert_not_contains "$conf_text" "PBS_WALLTIME_MD=" "scheduler values not pinned"
assert_contains "$conf_text" 'PREPWIZARD_EPIK_PH="7.5"' "optional EPIK pH copied"
assert_contains "$conf_text" 'PREPWIZARD_FORCE_STATES="A:377=HIE"' "optional force states copied"
assert_contains "$conf_text" 'PREPWIZARD_METAL_QA_ACTION="error"' "optional QA policy copied"

md_pbs="$(ls "$WORK/projects/a_r1/pbs/"md.r1_*.pbs | head -1)"
assert_file_exists "$md_pbs"
assert_contains "$(grep '^#PBS -N' "$md_pbs")" "mpD_a_r1" "r1 PBS job name"
assert_contains "$(grep '^#PBS -o' "$md_pbs")" "/projects/a_r1/logs/pbs/md.r1_" \
    "r1 PBS log path"
assert_not_exists "$WORK/projects/a_r1/pbs/prep."*".pbs" "no prep chain"

jobs_env="$(cat "$WORK/projects/a_r1/state/jobs.env")"
assert_contains "$jobs_env" "RUN_ID=r1_" "r1 RUN_ID prefix"
assert_not_contains "$jobs_env" "REPEAT_" "jobs.env has no repeat audit fields"
run_env="$(cat "$WORK/projects/a_r1/state/run.env")"
assert_contains "$run_env" "REPEAT_ID=r1" "run.env repeat audit"
r1_seed="$(grep -m1 '^export MD_SEED=' "$WORK/projects/a_r1/project.resolved.conf" | cut -d= -f2)"
assert_eq "0" "$([[ "$r1_seed" != "12345" && -n "$r1_seed" ]] && echo 0 || echo 1)" \
    "repeat seed differs from round 0"
assert_contains "$(cat "$WORK/projects/a_r1/state/repeat.json")" '"status": "submitted"' \
    "repeat status submitted"
assert_contains "$(cat "$WORK/projects/a_r1/state/repeat.json")" '"config_sha256": "' \
    "repeat config checksum recorded"
assert_file_exists "$(ls "$WORK/repeats/submitted."*".csv" | head -1)"
assert_eq 4 "$(wc -l < "$QSUB_LOG")" "md/analysis/contacts/mmgbsa only"

# ---------------------------------------------------------------------------
# Rerun with --on-existing skip submits nothing and leaves r1 untouched.
# ---------------------------------------------------------------------------
before_qsub="$(wc -l < "$QSUB_LOG")"
before_meta="$(sha256sum "$WORK/projects/a_r1/state/repeat.json" | awk '{print $1}')"
out="$(run_repeat "$WORK" --gb-cutoff -115 --on-existing skip)"
rc=$?
assert_eq 0 "$rc" "skip rerun exit"
assert_contains "$out" "[SKIP]     a" "skip rerun reports a"
assert_eq "$before_qsub" "$(wc -l < "$QSUB_LOG")" "skip rerun submits nothing"
assert_eq "$before_meta" "$(sha256sum "$WORK/projects/a_r1/state/repeat.json" | awk '{print $1}')" \
    "skip rerun leaves r1 untouched"

# ---------------------------------------------------------------------------
# Default policy bumps existing repeat-owned targets to r2, excluding both
# the round-0 and the r1 seeds.
# ---------------------------------------------------------------------------
out="$(run_repeat "$WORK" --gb-cutoff -115)"
rc=$?
assert_eq 0 "$rc" "bump rerun exit"
assert_dir_exists "$WORK/projects/a_r2"
assert_eq 8 "$(wc -l < "$QSUB_LOG")" "r2 chain submitted"
r2_conf="$(cat "$WORK/systems/repeats/a.r2.conf")"
assert_contains "$r2_conf" 'REPEAT_ID="r2"' "r2 config id"
assert_contains "$r2_conf" "12345" "r2 excludes round-0 seed"
assert_contains "$r2_conf" "$r1_seed" "r2 excludes r1 seed"
r2_seed="$(grep -m1 '^export MD_SEED=' "$WORK/projects/a_r2/project.resolved.conf" | cut -d= -f2)"
assert_eq "0" "$([[ "$r2_seed" != "12345" && "$r2_seed" != "$r1_seed" && -n "$r2_seed" ]] && echo 0 || echo 1)" \
    "r2 seed differs from r0 and r1"

# ---------------------------------------------------------------------------
# Foreign directory: default error; explicit next bumps; never overwritten.
# ---------------------------------------------------------------------------
mkdir -p "$WORK/projects/a_r3"
printf 'foreign\n' > "$WORK/projects/a_r3/do-not-touch"
rc=0
out="$(run_repeat "$WORK" --gb-cutoff -115 --dry-run)" || rc=$?
assert_eq 2 "$rc" "foreign default error"
assert_contains "$out" "[CONFLICT] a" "foreign conflict reported"
assert_file_exists "$WORK/projects/a_r3/do-not-touch"
out="$(run_repeat "$WORK" --gb-cutoff -115 --dry-run --on-existing next)"
assert_contains "$out" "projects/a_r4" "explicit next bumps past foreign"

# ---------------------------------------------------------------------------
# --max-parallel counts chains, not jobs; a busy qstat delays the next chain.
# ---------------------------------------------------------------------------
MP="$SANDBOX/work_mp"
mkdir -p "$MP/projects" "$MP/systems"
printf 'SCH_WORK_ROOT=%s\n' "$MP" > "$MP/.desmond_work_root"
make_r0 "$MP" c -130
make_r0 "$MP" d -120
: > "$QSUB_LOG"
: > "$QSTAT_LOG"
: > "$QSTAT_COUNTER"
QSTAT_BUSY_CALLS=3 out="$(QSTAT_BUSY_CALLS=3 run_repeat "$MP" --gb-cutoff -100 --max-parallel 1 --poll-sec 1)"
rc=$?
assert_eq 0 "$rc" "max-parallel exit"
assert_dir_exists "$MP/projects/c_r1"
assert_dir_exists "$MP/projects/d_r1"
assert_eq 8 "$(wc -l < "$QSUB_LOG")" "max-parallel submits both chains"
assert_eq "6" "$(cat "$QSTAT_COUNTER")" "one chain counted as three job queries"

# ---------------------------------------------------------------------------
# Without --gb-cutoff every round-0 compound is repeated, even without
# an MM-GBSA result.
# ---------------------------------------------------------------------------
ALL="$SANDBOX/work_all"
mkdir -p "$ALL/projects" "$ALL/systems"
printf 'SCH_WORK_ROOT=%s\n' "$ALL" > "$ALL/.desmond_work_root"
make_r0 "$ALL" g -120
make_r0 "$ALL" h -120
rm -f "$ALL/projects/h/results/mmgbsa_summary.json"
out="$(run_repeat "$ALL")"
rc=$?
assert_eq 0 "$rc" "all-mode submit exit"
assert_contains "$out" "submitted g_r1" "all-mode submits g_r1"
assert_contains "$out" "submitted h_r1" "all-mode submits h_r1 without MM-GBSA"
assert_dir_exists "$ALL/projects/g_r1"
assert_dir_exists "$ALL/projects/h_r1"
conf_h="$(cat "$ALL/systems/repeats/h.r1.conf")"
assert_contains "$conf_h" 'REPEAT_SELECTION_GB=""' "all-mode leaves selection GB empty"
assert_contains "$conf_h" 'REPEAT_SELECTION_CUTOFF=""' "all-mode leaves cutoff empty"
assert_not_contains "$conf_h" "PREPWIZARD_EPIK_PH" "absent optional vars not rendered"
assert_not_contains "$conf_h" "PREPWIZARD_FORCE_STATES" "absent force states not rendered"

finish