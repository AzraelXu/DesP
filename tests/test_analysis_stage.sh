#!/bin/bash
# Analysis stage runs Schrodinger's analysis through the large-ligand wrapper.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

FAKE="$SANDBOX/schrodinger"
PROJECT="$SANDBOX/work/projects/P"
CALL_LOG="$SANDBOX/calls.log"
mkdir -p "$FAKE" "$PROJECT/state" \
    "$PROJECT/desmond_md_job_P/desmond_md_job_P_trj"
: > "$CALL_LOG"
printf 'cms\n' > "$PROJECT/desmond_md_job_P/desmond_md_job_P-out.cms"

cat > "$FAKE/run" <<'RUN'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "$FAKE_CALL_LOG"

if [[ "$1" == "python3" ]]; then
    script="$2"
    shift 2
    case "$(basename "$script")" in
        validate_cms.py)
            exit 0
            ;;
        run_analysis_simulation.py)
            printf 'eaf\n' > "$3"
            exit 0
            ;;
        compute_ligand_rmsd.py)
            outdir="."
            prefix=""
            while (( $# )); do
                case "$1" in
                    --output-dir) outdir="$2"; shift 2 ;;
                    --prefix) prefix="$2"; shift 2 ;;
                    *) shift ;;
                esac
            done
            printf 'rmsd\n' > "$outdir/${prefix}-out_Ligand_RMSD.csv"
            printf 'png\n' > "$outdir/${prefix}-out_Ligand_RMSD.png"
            exit 0
            ;;
        generate_rmsd_plots.py)
            exit 0
            ;;
    esac
    exit 0
fi

if [[ "$1" == "trj_align.py" ]]; then
    prefix="$4"
    printf 'cms\n' > "${prefix}-out.cms"
    mkdir -p "${prefix}_trj"
    exit 0
fi

if [[ "$1" == "event_analysis.py" ]]; then
    shift
    out=""
    while (( $# )); do
        case "$1" in
            -out) out="$2"; shift 2 ;;
            *) shift ;;
        esac
    done
    printf 'eaf\n' > "${out}-in.eaf"
    exit 0
fi
RUN
chmod +x "$FAKE/run"

cat > "$PROJECT/project.resolved.conf" <<CONF
export SCH_WORK_ROOT="$SANDBOX/work"
export SYSTEM_NAME="P"
export SCHRODINGER="$FAKE"
export MD_TIME_PS=300000
export MD_SEED=1
export MD_TRAJ_INTERVAL_PS=1000
export LIGAND_ASL="chain B"
export RECEPTOR_ASL="chain A"
export ALIGN_ASL="chain A and backbone"
export PIPELINE_ROOT="$REPO_ROOT"
CONF

env -i PATH="/usr/bin:/bin" HOME="$SANDBOX/home" USER=testuser LC_ALL=C TZ=UTC \
    FAKE_CALL_LOG="$CALL_LOG" \
    bash "$REPO_ROOT/scripts/stages/50_analysis.sh" "$PROJECT" >/dev/null 2>&1
assert_eq 0 "$?" "50_analysis stage succeeds with the fake scheduler"
[[ -f "$PROJECT/state/analysis.done" ]]
assert_eq 0 "$?" "analysis marker is written"

calls="$(cat "$CALL_LOG")"
assert_contains "$calls" "tools/run_analysis_simulation.py" \
    "analysis stage runs the wrapper"
assert_contains "$calls" \
    "tools/run_analysis_simulation.py ${PROJECT}/analysis/align/aligned_P-out.cms ${PROJECT}/analysis/align/aligned_P_trj P-out.eaf P-in.eaf -NOJOBID" \
    "wrapper receives the original analyze_simulation arguments"
assert_not_contains "$calls" "analyze_simulation.py" \
    "analysis stage no longer calls analyze_simulation.py directly"

finish
