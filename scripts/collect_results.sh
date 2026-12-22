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
export QSTAT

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

Each PSE contains one frame per 10 ns of the project's requested MD time
(round(MD_TIME_NS / 10), minimum 1, capped by the trajectory's available
states; two or more frames include the first and last state). The duration
comes from the project's frozen project.resolved.conf. results/pse/<P>.pse.meta
records the frame count used to decide whether a session is up to date.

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
import csv
import filecmp
import glob
import json
import math
import os
import shlex
import shutil
import sys
from urllib.parse import quote

sys.path.insert(0, os.path.join(os.environ.get("PIPELINE_ROOT", ""),
                                "scripts", "lib"))
import contacts as contact_store

root = sys.argv[1]
target = sys.argv[2] if len(sys.argv) > 2 else ""
results_dir = os.path.join(root, "results")
rmsd_dir = os.path.join(results_dir, "rmsd")
os.makedirs(rmsd_dir, exist_ok=True)

if target:
    projects = [target]
else:
    projects = sorted(glob.glob(os.path.join(root, "projects", "*")))

# Contact diagrams are optional: a missing, stale, or unreadable pair must
# never prevent any of the other results below from being collected.
try:
    contact_store.sync_results(root, projects)
except Exception as exc:
    print("WARN: contact diagrams were not collected: {}".format(exc),
          file=sys.stderr)

FROZEN_KEYS = (
    "SYSTEM_NAME", "REPEAT_ID", "REPEAT_OF", "MD_TIME_NS",
    "REPEAT_SELECTION_GB", "REPEAT_SELECTION_CUTOFF",
)
selected_records = []
ligand_plots = []
copied = {}


def read_frozen_vars(pdir, names):
    """Read export VAR=value lines without executing the file."""
    values = {name: "" for name in names}
    path = os.path.join(pdir, "project.resolved.conf")
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            for line in fh:
                text = line.strip()
                if not text or text.startswith("#"):
                    continue
                if text.startswith("export "):
                    text = text[len("export "):].strip()
                if "=" not in text:
                    continue
                key, raw = text.split("=", 1)
                key = key.strip()
                if key not in names:
                    continue
                try:
                    parts = shlex.split(raw, comments=False)
                except ValueError:
                    parts = []
                values[key] = " ".join(parts) if parts else ""
    except OSError:
        pass
    return values


def finite_number(value):
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    return number if math.isfinite(number) else None


def build_record(pdir):
    if not os.path.isdir(pdir):
        return None
    frozen = read_frozen_vars(pdir, FROZEN_KEYS)
    system_name = frozen.get("SYSTEM_NAME", "") or os.path.basename(pdir)
    repeat_id = frozen.get("REPEAT_ID", "")
    repeat_of = frozen.get("REPEAT_OF", "")
    summary = os.path.join(pdir, "results", "mmgbsa_summary.json")
    record = {
        "pdir": pdir,
        "project": os.path.basename(pdir.rstrip(os.sep)),
        "system": system_name,
        "run_id": repeat_id or "r0",
        "compound": repeat_of if repeat_id else system_name,
        "mean": None, "sem": None, "n": None, "std": None,
        "min": None, "max": None, "csv": "", "valid": False,
        "md_time_ns": frozen.get("MD_TIME_NS", ""),
        "selection_gb": frozen.get("REPEAT_SELECTION_GB", ""),
        "selection_cutoff": frozen.get("REPEAT_SELECTION_CUTOFF", ""),
        "source_summary": summary,
    }
    if os.path.isfile(summary):
        try:
            with open(summary) as fh:
                data = json.load(fh)
            record.update({
                "mean": finite_number(data.get("mean")),
                "sem": finite_number(data.get("sem")),
                "std": finite_number(data.get("std")),
                "n": data.get("n"),
                "min": finite_number(data.get("min")),
                "max": finite_number(data.get("max")),
                "csv": data.get("csv") or "",
                "valid": True,
            })
            if record["std"] is None and record["sem"] is not None \
                    and isinstance(record["n"], int) and record["n"] > 0:
                record["std"] = record["sem"] * math.sqrt(record["n"])
        except Exception as exc:
            print("WARN: cannot read {}: {}".format(summary, exc), file=sys.stderr)
    return record


def copy_ligand_plot(record):
    """Copy only <P>-out_Ligand_RMSD.png; the EAF variant is not copied."""
    pdir = record["pdir"]
    sysname = record["system"]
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
        if not (os.path.isfile(dest) and filecmp.cmp(src, dest, shallow=False)):
            shutil.copy2(src, dest)
    copied[dest] = pdir
    return dest


def source_ref(path, results_dir, root):
    """Return a portable link target; use basename for paths outside the pipeline."""
    if not path:
        return ""
    abs_path = os.path.abspath(path)
    root_abs = os.path.abspath(root)
    try:
        inside = os.path.commonpath([root_abs, abs_path]) == root_abs
    except ValueError:
        inside = False
    if inside:
        return os.path.relpath(abs_path, results_dir)
    return os.path.basename(path)


def write_if_changed(path, text):
    """Write atomically only when the content differs (keeps mtime stable)."""
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            if fh.read() == text:
                return False
    except OSError:
        pass
    tmp = "{}.tmp.{}".format(path, os.getpid())
    with open(tmp, "w", encoding="utf-8", newline="\n") as fh:
        fh.write(text)
    os.replace(tmp, path)
    return True


def fmt(value, spec="{:.2f}", missing="?"):
    return spec.format(value) if value is not None else missing


def csv_num(value):
    return "" if value is None else "{:.6f}".format(value)


def run_order(record):
    run_id = record["run_id"]
    if run_id == "r0":
        return (0, 0)
    try:
        return (1, int(run_id[1:]))
    except ValueError:
        return (2, 0)


def r0_summary_text(rows):
    lines = ["# MM-GBSA summary", ""]
    if rows:
        lines.append("| Rank | System | Mean dG (kcal/mol) | SEM | Frames | Source |")
        lines.append("|------|--------|--------------------|-----|--------|--------|")
        for index, row in enumerate(rows, 1):
            rel = source_ref(row["csv"], results_dir, root)
            lines.append("| {} | {} | **{}** | {} | {} | `{}` |".format(
                index, row["project"], fmt(row["mean"]), fmt(row["sem"]),
                row["n"] if row["n"] is not None else "?", rel))
    else:
        lines.append("No MM-GBSA summaries found.")
    return "\n".join(lines) + "\n"


def r0_index_text(plots):
    lines = ["# Ligand RMSD plots", ""]
    if plots:
        lines.append("| System | Plot |")
        lines.append("|--------|------|")
        for name, dest in plots:
            rel = os.path.relpath(dest, results_dir)
            link = quote(rel, safe="/._-")
            lines.append("| {} | [{}]({}) |".format(
                name, os.path.basename(dest), link))
    else:
        lines.append("No ligand RMSD plots found.")
    return "\n".join(lines) + "\n"


# Build a record for every project once. The selected set controls the
# aggregates; the extra records are only used to look up round-0 counterparts
# when the user filters to a repeat project.
all_records = {}
for pdir in sorted(glob.glob(os.path.join(root, "projects", "*"))):
    record = build_record(pdir)
    if record is not None:
        all_records[os.path.abspath(pdir)] = record

for pdir in projects:
    if not os.path.isdir(pdir):
        continue
    record = all_records.get(os.path.abspath(pdir))
    if record is None:
        record = build_record(pdir)
    if record is not None:
        selected_records.append(record)

target_is_repeat = False
if target:
    target_is_repeat = bool(read_frozen_vars(target, ("REPEAT_ID",)).get("REPEAT_ID"))

for record in selected_records:
    dest = copy_ligand_plot(record)
    if dest and record["run_id"] == "r0":
        ligand_plots.append((record["project"], dest))

valid_records = [r for r in selected_records if r["valid"]]
r0_rows = [r for r in valid_records if r["run_id"] == "r0"]
r0_rows.sort(key=lambda r: (r["mean"] if r["mean"] is not None else float("inf")))

mm_path = os.path.join(results_dir, "mmgbsa_summary.md")
lig_path = os.path.join(results_dir, "ligand_rmsd_index.md")
if target_is_repeat:
    # A repeat filter must not rewrite the round-0 aggregate files.
    print("Kept {} and {} (repeat filter)".format(mm_path, lig_path))
elif target and not r0_rows:
    print("WARN: no round-0 MM-GBSA row for {}; kept {} and {}".format(
        target, mm_path, lig_path), file=sys.stderr)
else:
    mm_changed = write_if_changed(mm_path, r0_summary_text(r0_rows))
    print("{} {}".format("Wrote" if mm_changed else "Unchanged", mm_path))
    if target and not ligand_plots:
        print("Kept {} (no ligand plot for {})".format(lig_path, target))
    else:
        lig_changed = write_if_changed(lig_path, r0_index_text(ligand_plots))
        print("{} {}".format("Wrote" if lig_changed else "Unchanged", lig_path))

# Cross-round comparison. A repeat filter pulls in its round-0 counterpart
# (read-only) so delta_vs_r0 can still be computed.
rounds_rows = list(valid_records)
if target_is_repeat:
    present = {(r["run_id"], r["compound"]) for r in rounds_rows}
    for record in list(rounds_rows):
        if record["run_id"] == "r0":
            continue
        key = ("r0", record["compound"])
        if key in present:
            continue
        counterpart = None
        for candidate in all_records.values():
            if candidate["valid"] and candidate["run_id"] == "r0" \
                    and candidate["system"] == record["compound"]:
                counterpart = candidate
                break
        if counterpart is None:
            print("WARN: no round-0 summary for {}; delta unavailable".format(
                record["compound"]), file=sys.stderr)
            continue
        rounds_rows.append(counterpart)
        present.add(key)

if any(r["run_id"] != "r0" for r in rounds_rows):
    rounds_rows.sort(key=lambda r: (r["compound"], run_order(r), r["system"]))
    r0_by_compound = {}
    for record in rounds_rows:
        if record["run_id"] == "r0" and record["mean"] is not None:
            r0_by_compound[record["compound"]] = record["mean"]

    def delta_for(record):
        if record["run_id"] == "r0" or record["mean"] is None:
            return None
        base = r0_by_compound.get(record["compound"])
        return None if base is None else record["mean"] - base

    rounds_md = os.path.join(results_dir, "rounds_summary.md")
    lines = ["# MM-GBSA by round", ""]
    lines.append("| Compound | Run | System | Mean dG (kcal/mol) | SEM | Frames | Delta vs r0 | Source |")
    lines.append("|----------|-----|--------|--------------------|-----|--------|-------------|--------|")
    for record in rounds_rows:
        delta = delta_for(record)
        delta_text = "-" if record["run_id"] == "r0" else (
            "?" if delta is None else "{:+.2f}".format(delta))
        rel = source_ref(record["csv"], results_dir, root)
        lines.append("| {} | {} | {} | **{}** | {} | {} | {} | `{}` |".format(
            record["compound"], record["run_id"], record["system"],
            fmt(record["mean"]), fmt(record["sem"]),
            record["n"] if record["n"] is not None else "?", delta_text, rel))
    lines.append("")
    lines.append("Delta = mean(rN) - mean(r0); negative means the repeat binds more "
                 "strongly. Durations may differ; compare MD_TIME_NS before drawing "
                 "scientific conclusions.")
    changed = write_if_changed(rounds_md, "\n".join(lines) + "\n")
    print("{} {}".format("Wrote" if changed else "Unchanged", rounds_md))

    rounds_csv = os.path.join(results_dir, "rounds_summary.csv")
    try:
        with open(rounds_csv + ".tmp.{}".format(os.getpid()), "w",
                  encoding="utf-8", newline="") as fh:
            writer = csv.writer(fh, lineterminator="\n")
            writer.writerow([
                "run_id", "compound", "system", "project", "mean_kcal_mol",
                "sem", "n_frames", "std", "min", "max", "md_time_ns",
                "selection_gb_kcal_mol", "selection_cutoff_kcal_mol",
                "delta_vs_r0", "source_summary", "source_csv",
            ])
            for record in rounds_rows:
                writer.writerow([
                    record["run_id"], record["compound"], record["system"],
                    record["project"], csv_num(record["mean"]),
                    csv_num(record["sem"]),
                    record["n"] if record["n"] is not None else "",
                    csv_num(record["std"]), csv_num(record["min"]),
                    csv_num(record["max"]), record["md_time_ns"],
                    record["selection_gb"], record["selection_cutoff"],
                    csv_num(delta_for(record)),
                    source_ref(record["source_summary"], results_dir, root),
                    source_ref(record["csv"], results_dir, root),
                ])
        os.replace(rounds_csv + ".tmp.{}".format(os.getpid()), rounds_csv)
        print("Wrote {}".format(rounds_csv))
    except OSError as exc:
        print("WARN: cannot write {}: {}".format(rounds_csv, exc), file=sys.stderr)

print("MM-GBSA systems: {}  ligand plots: {}  copied: {}".format(
    len(valid_records), len(ligand_plots), len(ligand_plots)))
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
