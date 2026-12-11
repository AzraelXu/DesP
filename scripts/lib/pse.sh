#!/bin/bash
# PyMOL .pse generation for collect_results.sh. Sourced, never executed.
#
# Requires PIPELINE_ROOT (scripts/lib/common.sh) and frozen_system_name
# (scripts/lib/project_resolve.sh), plus the UI helpers from ui.sh.

PSE_TOOL="${PIPELINE_ROOT}/tools/build_pse.py"

# PyMOL runs -d as a single line; keep this a one-liner. Some PyMOL builds
# leave the "--" separator in sys.argv and some strip it, so accept both.
PSE_DRIVER='import runpy,sys; a = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else sys.argv[1:]; sys.argv = a; runpy.run_path(a[0], run_name="__main__")'

# Resolve the PyMOL executable into PSE_EXE.
# An explicit PYMOL_BIN never falls through to PATH: a typo must be visible.
pse_resolve_bin() {
    PSE_EXE=""
    if [[ -n "${PYMOL_BIN:-}" ]]; then
        if [[ "$PYMOL_BIN" == */* ]]; then
            if [[ -f "$PYMOL_BIN" && -x "$PYMOL_BIN" && ! -d "$PYMOL_BIN" ]]; then
                PSE_EXE="$PYMOL_BIN"
            else
                return 1
            fi
        else
            PSE_EXE="$(command -v -- "$PYMOL_BIN" 2>/dev/null || true)"
            [[ -n "$PSE_EXE" ]] || return 1
        fi
        return 0
    fi
    PSE_EXE="$(command -v pymol 2>/dev/null || true)"
    [[ -n "$PSE_EXE" ]]
}

# pse_is_current PSE CMS TRJ_DIR
# Return 0 when the session exists and is at least as new as every input.
pse_is_current() {
    local pse="$1"
    local cms="$2"
    local trj="$3"
    local newer
    [[ -f "$pse" && -s "$pse" ]] || return 1
    [[ ! "$cms" -nt "$pse" ]] || return 1
    # -L follows a symlinked trajectory directory; -quit stops at the first
    # newer file. If find fails, rebuild rather than trust a stale session.
    newer="$(find -L "$trj" -type f -newer "$pse" -print -quit 2>/dev/null)" || return 1
    [[ -z "$newer" ]]
}

# pse_build_one PROJECT_DIR NAME OUT_DIR FORCE
# Return 0 on build/skip-current, 2 when the aligned inputs are not ready,
# and any other non-zero value on a real build failure.
pse_build_one() {
    local pdir="$1"
    local name="$2"
    local outdir="$3"
    local force="$4"
    local cms="$pdir/analysis/align/aligned_${name}-out.cms"
    local trj="$pdir/analysis/align/aligned_${name}_trj"
    local final="$outdir/${name}.pse"
    local tmpdir tmp log rc marker

    if [[ ! -s "$cms" || ! -d "$trj" ]]; then
        info "PSE skipped for ${name}: aligned CMS or trajectory not found"
        return 2
    fi
    if [[ "$force" != yes ]] && pse_is_current "$final" "$cms" "$trj"; then
        info "PSE up to date: ${final}"
        return 0
    fi
    if [[ ! -f "$PSE_TOOL" ]]; then
        error "PSE tool not found: ${PSE_TOOL}"
        return 1
    fi

    # PyMOL chooses the output format from the extension, so the temporary
    # file must still end in .pse. Build in a temp dir and install atomically.
    tmpdir="$(mktemp -d "${outdir}/.${name}.pse.tmp.XXXXXX")" || {
        error "cannot create temporary PSE directory for ${name} in ${outdir}"
        return 1
    }
    tmp="${tmpdir}/${name}.pse"
    rc=0
    log="$("$PSE_EXE" -cq -d "$PSE_DRIVER" -- "$PSE_TOOL" "$cms" "$trj" "$tmp" 2>&1)" || rc=$?
    marker="$(printf '%s\n' "$log" | grep -m1 '^PSE_OK ' || true)"
    if (( rc != 0 )) || [[ -z "$marker" || ! -s "$tmp" ]]; then
        rm -rf "$tmpdir"
        error "PSE build failed for ${name}"
        if [[ -n "$log" ]]; then
            printf '%s\n' "$log" | tail -n 20 >&2
        fi
        return 1
    fi
    if ! mv -f "$tmp" "$final"; then
        rm -rf "$tmpdir"
        error "cannot install PSE for ${name}: ${final}"
        return 1
    fi
    rmdir "$tmpdir" 2>/dev/null || true
    ok "Wrote ${final} (${marker})"
    return 0
}

# pse_run_all PROJECT_DIR...
# Build all sessions; return 1 if any real build failed. Projects without
# aligned inputs (rc=2) are skipped and do not count as failures.
pse_run_all() {
    local failures=0 skipped=0 pdir name rc
    local -A seen=()
    for pdir in "$@"; do
        [[ -d "$pdir" ]] || continue
        name="$(frozen_system_name "${pdir}/project.resolved.conf")"
        [[ -n "$name" ]] || name="$(basename "$pdir")"
        if [[ -n "${seen[$name]:-}" ]]; then
            warn "duplicate SYSTEM_NAME '${name}' (${seen[$name]} and ${pdir}); PSE filename collision"
        else
            seen[$name]="$pdir"
        fi
        rc=0
        pse_build_one "$pdir" "$name" "$PSE_DIR" "$FORCE_PSE" || rc=$?
        case "$rc" in
            0) ;;
            2) skipped=$((skipped + 1)) ;;
            *) failures=$((failures + 1)) ;;
        esac
    done
    if (( skipped > 0 )); then
        debug "PSE skipped: ${skipped} project(s) without aligned trajectory"
    fi
    (( failures == 0 ))
}
