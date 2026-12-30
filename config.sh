#!/bin/bash
# =============================================================================
# Global defaults for the Desmond protein-ligand MD pipeline.
#
# Schrodinger is installed at /opt/schrodinger2021-2 on this host.
# Override SCHRODINGER in the shell if your installation is elsewhere:
#   export SCHRODINGER=/opt/schrodinger2021-2
#
# Values here can be overridden by:
#   1. environment variables (because of ${VAR:-default})
#   2. systems/<name>.conf
# SCH_WORK_ROOT resolves from, in order: an explicit environment value, the
# deprecated PIPELINE_WORK_ROOT, the nearest .desmond_work_root marker at or
# above the current directory, DESMOND_DEFAULT_WORK_ROOT (an optional
# bashrc/site fallback), and finally $HOME/desmond_md_work. init_user.sh
# creates the marker in the directory where it is run.
# DESMOND_DEFAULT_WORK_ROOT is a *default*, not a switch: the managed
# ~/.bashrc block exports it instead of SCH_WORK_ROOT so that a marker in the
# current directory always wins over the last initialized project.
# WORK_ROOT is intentionally NOT read from the environment: it commonly
# collides with unrelated software. Old project.resolved.conf files that set
# WORK_ROOT are migrated by load_project_env() in scripts/lib/common.sh.
# Command-line flags select stages (--from/--force/--dry-run) but do not
# override scientific parameters.
# =============================================================================

# ---------------- Work root (multi-user) ----------------
# Precedence:
#   1. explicit SCH_WORK_ROOT;
#   2. deprecated explicit PIPELINE_WORK_ROOT;
#   3. nearest .desmond_work_root marker at or above the current directory;
#   4. DESMOND_DEFAULT_WORK_ROOT (managed ~/.bashrc or site default);
#   5. $HOME/desmond_md_work.
# init_user.sh writes the marker in the directory where it is run, so commands
# started from inside a work root resolve the same root from any subdirectory.
# The managed block exports only DESMOND_DEFAULT_WORK_ROOT, never
# SCH_WORK_ROOT, so `cd` into a work root switches automatically.
_sch_find_work_root() {
    local d marker_root
    d="$(pwd -P 2>/dev/null || true)"
    [[ -n "$d" ]] || d="${PWD:-}"
    [[ -n "$d" && -d "$d" ]] || return 1
    while :; do
        if [[ -f "$d/.desmond_work_root" ]]; then
            marker_root="$(sed -n 's/^SCH_WORK_ROOT=//p' "$d/.desmond_work_root" 2>/dev/null | head -1)"
            if [[ -n "$marker_root" && "$marker_root" != "$d" ]]; then
                echo "WARNING: $d/.desmond_work_root names $marker_root; using $d" >&2
            fi
            printf '%s' "$d"
            return 0
        fi
        [[ "$d" == "/" ]] && break
        d="$(dirname "$d")"
    done
    return 1
}

if [[ -n "${SCH_WORK_ROOT:-}" && -n "${PIPELINE_WORK_ROOT:-}" \
      && "$SCH_WORK_ROOT" != "$PIPELINE_WORK_ROOT" ]]; then
    echo "WARNING: SCH_WORK_ROOT and PIPELINE_WORK_ROOT differ; using SCH_WORK_ROOT" >&2
fi
if [[ -z "${SCH_WORK_ROOT:-}" && -n "${PIPELINE_WORK_ROOT:-}" ]]; then
    SCH_WORK_ROOT="$PIPELINE_WORK_ROOT"
    echo "WARNING: PIPELINE_WORK_ROOT is deprecated; use SCH_WORK_ROOT" >&2
fi
if [[ -n "${WORK_ROOT:-}" && -z "${SCH_WORK_ROOT:-}" ]]; then
    echo "WARNING: WORK_ROOT is ignored for new submissions; use SCH_WORK_ROOT" >&2
fi
if [[ -z "${SCH_WORK_ROOT:-}" ]]; then
    if SCH_WORK_ROOT="$(_sch_find_work_root)"; then
        :
    elif [[ -n "${DESMOND_DEFAULT_WORK_ROOT:-}" ]]; then
        SCH_WORK_ROOT="${DESMOND_DEFAULT_WORK_ROOT}"
    else
        SCH_WORK_ROOT="${HOME}/desmond_md_work"
    fi
fi
if [[ "$SCH_WORK_ROOT" != /* ]]; then
    SCH_WORK_ROOT="${HOME}/${SCH_WORK_ROOT}"
fi
SCH_WORK_ROOT="${SCH_WORK_ROOT%/}"
export SCH_WORK_ROOT

# Optional shared GPU lock directory (used only by the nvidia-smi fallback).
GPU_LOCK_DIR="${GPU_LOCK_DIR:-${SCH_WORK_ROOT}/.gpu_locks}"
if [[ "$GPU_LOCK_DIR" != /* ]]; then
    GPU_LOCK_DIR="${SCH_WORK_ROOT}/${GPU_LOCK_DIR}"
fi
GPU_LOCK_DIR="${GPU_LOCK_DIR%/}"
export GPU_LOCK_DIR

# Shared scratch root used to find live Desmond engine logs while MD runs.
# The directory must be shared and writable from the login and compute nodes.
# An explicit SCHRODINGER_TMPDIR (set by the site) always wins where the job
# actually writes; this variable only widens the status lookup and supplies a
# default when SCHRODINGER_TMPDIR is unset.
SCH_SCRATCH_DIR="${SCH_SCRATCH_DIR:-/home/sch/tmp/${USER:-$(id -un 2>/dev/null || printf user)}}"
SCH_SCRATCH_DIR="${SCH_SCRATCH_DIR%/}"
export SCH_SCRATCH_DIR

# ---------------- Machine / scheduler ----------------
SCHRODINGER="${SCHRODINGER:-/opt/schrodinger2021-2}"
SCHRODINGER_LICENSE_FILE="${SCHRODINGER_LICENSE_FILE:-}"
LM_LICENSE_FILE="${LM_LICENSE_FILE:-}"
# Optional custom hosts file. Leave empty to use $SCHRODINGER/schrodinger.hosts.
SCHRODINGER_HOSTS="${SCHRODINGER_HOSTS:-}"

QSUB="${QSUB:-qsub}"
QSTAT="${QSTAT:-qstat}"
QDEL="${QDEL:-qdel}"
PBSNODES="${PBSNODES:-pbsnodes}"

PBS_QUEUE="${PBS_QUEUE:-batch}"

PBS_PPN_PREP="${PBS_PPN_PREP:-4}"
PBS_PPN_ANALYSIS="${PBS_PPN_ANALYSIS:-1}"
PBS_PPN_CONTACTS="${PBS_PPN_CONTACTS:-1}"
PBS_PPN_MMGBSA="${PBS_PPN_MMGBSA:-8}"

PBS_WALLTIME_PREP="${PBS_WALLTIME_PREP:-24:00:00}"
PBS_WALLTIME_MIN="${PBS_WALLTIME_MIN:-06:00:00}"
PBS_WALLTIME_MD="${PBS_WALLTIME_MD:-96:00:00}"
PBS_WALLTIME_ANALYSIS="${PBS_WALLTIME_ANALYSIS:-12:00:00}"
PBS_WALLTIME_CONTACTS="${PBS_WALLTIME_CONTACTS:-01:00:00}"
PBS_WALLTIME_MMGBSA="${PBS_WALLTIME_MMGBSA:-48:00:00}"

# GPGPU license tokens requested by one one-GPU job.
# Use :1 for counted license packs; the local uncounted license accepts any value.
GPU_LICENSE="${GPU_LICENSE:-DESMOND_GPGPU:1}"

# 0 = disabled (recommended): make PBS_WALLTIME_MD longer than the expected MD.
# auto = PBS_WALLTIME_MD minus 30 minutes, passed as multisim -max-walltime.
# NOTE: the graceful-stop + multisim -RESTART path is EXPERIMENTAL. On
# Schrodinger 2021-2 it fails for an interrupted production stage with
# "desmond_md_job_<P>-in.cfg is not accessible". Do not rely on it in production.
MD_MAX_WALLTIME_SEC="${MD_MAX_WALLTIME_SEC:-0}"

# ---------------- PrepWizard ----------------
PREPWIZARD_PH="${PREPWIZARD_PH:-7.0}"
# Build disulfides from free cysteines. Set to "no" to disable.
PREPWIZARD_DISULFIDES="${PREPWIZARD_DISULFIDES:-yes}"
PREPWIZARD_FILLSIDECHAINS="${PREPWIZARD_FILLSIDECHAINS:-yes}"
PREPWIZARD_FILLLOOPS="${PREPWIZARD_FILLLOOPS:-yes}"
PREPWIZARD_NOIMPREF="${PREPWIZARD_NOIMPREF:-yes}"
PREPWIZARD_MINIMIZE_ADJ_H="${PREPWIZARD_MINIMIZE_ADJ_H:-yes}"
PREPWIZARD_LABEL_PKAS="${PREPWIZARD_LABEL_PKAS:-yes}"
# Leave empty to follow PREPWIZARD_PH (or set explicitly to "follow").
# A numeric value (0-14) overrides the Epik target pH.
PREPWIZARD_EPIK_PH="${PREPWIZARD_EPIK_PH:-}"
# Comma-separated <chain>:<resnum>[ins]=<state> entries passed as -force.
# Example: A:377=HIE,A:553=Flip HID
PREPWIZARD_FORCE_STATES="${PREPWIZARD_FORCE_STATES:-}"
# warn (default) or error when the PrepWizard log reports "ProPKA failed".
PREPWIZARD_PROPKA_FAIL_ACTION="${PREPWIZARD_PROPKA_FAIL_ACTION:-}"
# warn (default), error, or off for the post-PrepWizard Zn/His QA check.
PREPWIZARD_METAL_QA_ACTION="${PREPWIZARD_METAL_QA_ACTION:-}"
# Comma-separated metal element symbols checked by the QA tool (default ZN).
PREPWIZARD_METAL_ELEMENTS="${PREPWIZARD_METAL_ELEMENTS:-}"
# Defaults: 3.0 A for metal-His ring N coordination, 2.0 A for polar H clash.
PREPWIZARD_METAL_N_CUTOFF="${PREPWIZARD_METAL_N_CUTOFF:-}"
PREPWIZARD_METAL_H_CUTOFF="${PREPWIZARD_METAL_H_CUTOFF:-}"

# ---------------- Desmond system build ----------------
FORCEFIELD="${FORCEFIELD:-S-OPLS}"
SOLVENT="${SOLVENT:-SPC}"
BUFFER_SIZE="${BUFFER_SIZE:-10.0}"
SALT_CONC="${SALT_CONC:-0.15}"

# ---------------- Desmond MD ----------------
MD_TIME_NS="${MD_TIME_NS:-300}"
MD_TEMPERATURE="${MD_TEMPERATURE:-300.0}"
MD_TRAJ_INTERVAL_PS="${MD_TRAJ_INTERVAL_PS:-1000.0}"
MD_CUTOFF="${MD_CUTOFF:-9.0}"
# Empty = generate once at submission and freeze in project.resolved.conf.
MD_SEED="${MD_SEED:-}"

# ---------------- MM-GBSA ----------------
MMGBSA_LAST_NS="${MMGBSA_LAST_NS:-100}"
MMGBSA_STEP_SIZE="${MMGBSA_STEP_SIZE:-2}"
MMGBSA_START_FRAME="${MMGBSA_START_FRAME:-}"
MMGBSA_END_FRAME="${MMGBSA_END_FRAME:-}"

# ---------------- Stage switches ----------------
RUN_ANALYSIS="${RUN_ANALYSIS:-yes}"
RUN_MMGBSA="${RUN_MMGBSA:-yes}"
