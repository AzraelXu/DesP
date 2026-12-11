#!/bin/bash
# Collect per-project RMSD plots and MM-GBSA summaries into a top-level
# results/ directory with Markdown indexes. Also copy each project's ligand
# RMSD plot into results/rmsd/ and build results/pse/<P>.pse sessions from
# the aligned trajectories.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
export PIPELINE_ROOT
source "${PIPELINE_ROOT}/scripts/lib/common.sh"
source "${PIPELINE_ROOT}/config.sh"
source "${PIPELINE_ROOT}/scripts/lib/project_resolve.sh"
source "${PIPELINE_ROOT}/scripts/lib/pse.sh"

usage() {
    cat <<'EOF'
Usage: collect_results.sh [--color MODE] [--no-pse | --force-pse]
                          [--] [SYSTEM_NAME | PROJECT_DIR]

Collect per-project ligand RMSD plots and MM-GBSA summaries into the
top-level results/ directory. By default, also build a PyMOL session per
project from the aligned trajectory.

Without an argument, all projects are collected; with a system name or
project directory, only that project is collected.

Options:
  --color MODE      auto (default), always, or never.
  --no-pse          Do not build PyMOL .pse sessions.
  --force-pse       Rebuild .pse sessions even when up to date.
  --                End option parsing (next argument is a project).
  -h, --help        Show this help.

Outputs:
  results/mmgbsa_summary.md
  results/ligand_rmsd_index.md
  results/rmsd/<P>-out_Ligand_RMSD.png    (P = SYSTEM_NAME)
  results/pse/<P>.pse                     (default; disabled by --no-pse)

PSE generation needs PyMOL. Set PYMOL_BIN, or put "pymol" on PATH. If PyMOL
is unavailable, PSE generation is skipped with a warning and the exit status
stays 0. If one project's build fails, other projects continue and the final
exit status is 1.

Exit status: 0 success; 1 project not found or one or more PSE builds
failed; 2 invalid arguments.
EOF
}

ui_parse_color_args "$@" || exit $?
set -- "${UI_ARGS[@]+"${UI_ARGS[@]}"}"

TARGET=""
PSE_ENABLED=yes
FORCE_PSE=no
END_OPTS=no
while (( $# > 0 )); do
    if [[ "$END_OPTS" == yes ]]; then
        if [[ -n "$TARGET" ]]; then
            printf 'Only one project argument is allowed.\n' >&2
            exit 2
        fi
        TARGET="$1"
        shift
        continue
    fi
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --)
            END_OPTS=yes
            shift
            ;;
        --no-pse)
            PSE_ENABLED=no
            shift
            ;;
        --force-pse)
            FORCE_PSE=yes
            shift
            ;;
        -*)
            printf 'Unknown option: %s\n' "$1" >&2
            usage >&2
            exit 2
            ;;
        *)
            if [[ -n "$TARGET" ]]; then
                printf 'Only one project argument is allowed.\n' >&2
                exit 2
            fi
            TARGET="$1"
            shift
            ;;
    esac
done
if [[ "$PSE_ENABLED" == no && "$FORCE_PSE" == yes ]]; then
    printf 'Options --no-pse and --force-pse are mutually exclusive.\n' >&2
    exit 2
fi

FILTER=""
if [[ -n "$TARGET" ]]; then
    if ! FILTER="$(resolve_project_arg "$TARGET")"; then
        printf 'Project not found: %s\n' "$TARGET" >&2
        printf 'Work root: %s\n' "$SCH_WORK_ROOT" >&2
        exit 1
    fi
fi

setup_schrodinger_env

mkdir -p "${SCH_WORK_ROOT}/results"

"${SCHRODINGER}/run" python3 - "${SCH_WORK_ROOT}" "$FILTER" <<'PY'
import glob
import json
import os
import shlex
import shutil
import sys
from urllib.parse import quote

root = sys.argv[1]
target = sys.argv[2] if len(sys.argv) > 2 else ""
results_dir = os.path.join(root, "results")
rmsd_dir = os.path.join(results_dir, "rmsd")
os.makedirs(rmsd_dir, exist_ok=True)

if target:
    projects = [target]
else:
    projects = sorted(glob.glob(os.path.join(root, "projects", "*")))

rows = []
ligand_plots = []
copied = {}


def read_system_name(pdir):
    """Read the last SYSTEM_NAME assignment without executing the file."""
    path = os.path.join(pdir, "project.resolved.conf")
    name = ""
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                line = line.strip()
                if line.startswith("export "):
                    line = line[len("export "):].strip()
                if not line.startswith("SYSTEM_NAME="):
                    continue
                value = line.split("=", 1)[1]
                try:
                    parts = shlex.split(value, comments=True)
                except ValueError:
                    parts = []
                if parts:
                    name = parts[0]
    except OSError:
        pass
    return name or os.path.basename(pdir.rstrip(os.sep))


def copy_ligand_plot(pdir):
    """Copy only <P>-out_Ligand_RMSD.png; the EAF variant is not copied."""
    sysname = read_system_name(pdir)
    fname = "{}-out_Ligand_RMSD.png".format(sysname)
    src = os.path.join(pdir, "analysis", "rmsd", fname)
    if not os.path.isfile(src):
        src = os.path.join(pdir, "results", fname)
    if not os.path.isfile(src):
        eaf = os.path.join(pdir, "analysis", "rmsd",
                           "{}-out_Ligand_EAF_RMSD.png".format(sysname))
        if os.path.isfile(eaf):
            print("WARN: no {}; EAF variant is not copied".format(fname),
                  file=sys.stderr)
        return None
    dest = os.path.join(rmsd_dir, fname)
    if dest in copied and copied[dest] != pdir:
        print("WARN: duplicate ligand RMSD name {}: {} and {}".format(
            fname, copied[dest], pdir), file=sys.stderr)
    if os.path.realpath(src) != os.path.realpath(dest):
        shutil.copy2(src, dest)
    copied[dest] = pdir
    return dest


for pdir in projects:
    if not os.path.isdir(pdir):
        continue
    name = os.path.basename(pdir)
    summary = os.path.join(pdir, "results", "mmgbsa_summary.json")
    if os.path.isfile(summary):
        try:
            with open(summary) as fh:
                data = json.load(fh)
            rows.append({
                "name": name,
                "mean": data.get("mean"),
                "sem": data.get("sem"),
                "n": data.get("n"),
                "csv": data.get("csv"),
            })
        except Exception as exc:
            print("WARN: cannot read {}: {}".format(summary, exc), file=sys.stderr)

    dest = copy_ligand_plot(pdir)
    if dest:
        ligand_plots.append((name, dest))


def source_ref(csv_path, results_dir, root):
    """Return a portable link target; use basename for paths outside the pipeline."""
    if not csv_path:
        return ""
    abs_csv = os.path.abspath(csv_path)
    root_abs = os.path.abspath(root)
    try:
        inside = os.path.commonpath([root_abs, abs_csv]) == root_abs
    except ValueError:
        inside = False
    if inside:
        return os.path.relpath(abs_csv, results_dir)
    return os.path.basename(csv_path)


rows.sort(key=lambda r: (r["mean"] if r["mean"] is not None else float("inf")))

mm_path = os.path.join(results_dir, "mmgbsa_summary.md")
with open(mm_path, "w") as fh:
    fh.write("# MM-GBSA summary\n\n")
    if rows:
        fh.write("| Rank | System | Mean dG (kcal/mol) | SEM | Frames | Source |\n")
        fh.write("|------|--------|--------------------|-----|--------|--------|\n")
        for i, r in enumerate(rows, 1):
            mean = "{:.2f}".format(r["mean"]) if r["mean"] is not None else "?"
            sem = "{:.2f}".format(r["sem"]) if r["sem"] is not None else "?"
            rel = source_ref(r["csv"], results_dir, root)
            fh.write("| {} | {} | **{}** | {} | {} | `{}` |\n".format(
                i, r["name"], mean, sem, r["n"] if r["n"] is not None else "?", rel))
    else:
        fh.write("No MM-GBSA summaries found.\n")

lig_path = os.path.join(results_dir, "ligand_rmsd_index.md")
with open(lig_path, "w") as fh:
    fh.write("# Ligand RMSD plots\n\n")
    if ligand_plots:
        fh.write("| System | Plot |\n")
        fh.write("|--------|------|\n")
        for name, dest in ligand_plots:
            rel = os.path.relpath(dest, results_dir)
            link = quote(rel, safe="/._-")
            fh.write("| {} | [{}]({}) |\n".format(
                name, os.path.basename(dest), link))
    else:
        fh.write("No ligand RMSD plots found.\n")

print("Wrote {}".format(mm_path))
print("Wrote {}".format(lig_path))
print("MM-GBSA systems: {}  ligand plots: {}  copied: {}".format(
    len(rows), len(ligand_plots), len(ligand_plots)))
PY

PSE_RC=0
PSE_STATUS=disabled
if [[ "$PSE_ENABLED" == yes ]]; then
    if pse_resolve_bin; then
        PSE_DIR="${SCH_WORK_ROOT}/results/pse"
        mkdir -p "$PSE_DIR"
        PROJECT_DIRS=()
        if [[ -n "$FILTER" ]]; then
            PROJECT_DIRS=("$FILTER")
        else
            shopt -s nullglob
            for _pdir in "${SCH_WORK_ROOT}/projects"/*; do
                [[ -d "$_pdir" ]] && PROJECT_DIRS+=("$_pdir")
            done
            shopt -u nullglob
        fi
        PSE_STATUS=ok
        if ! pse_run_all "${PROJECT_DIRS[@]+"${PROJECT_DIRS[@]}"}"; then
            PSE_RC=1
            PSE_STATUS=failed
        fi
    else
        PSE_STATUS=missing
        warn "PyMOL not found (PYMOL_BIN=${PYMOL_BIN:-<unset>}); skipping PSE generation"
    fi
fi

STEPS=(
    "Review ${SCH_WORK_ROOT}/results/mmgbsa_summary.md"
    "Review ${SCH_WORK_ROOT}/results/ligand_rmsd_index.md"
    "Review ${SCH_WORK_ROOT}/results/rmsd/"
)
if [[ "$PSE_STATUS" == ok || "$PSE_STATUS" == failed ]]; then
    STEPS+=("Open ${SCH_WORK_ROOT}/results/pse/")
fi

echo
if (( PSE_RC == 0 )); then
    next_steps ok "${STEPS[@]}"
else
    next_steps failed "${STEPS[@]}"
fi
exit "$PSE_RC"
