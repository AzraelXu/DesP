#!/bin/bash
# PyMOL .pse generation for collect_results.sh. Sourced, never executed.
#
# Requires PIPELINE_ROOT (scripts/lib/common.sh) and frozen_system_name
# (scripts/lib/project_resolve.sh), plus the UI helpers from ui.sh.

PSE_TOOL="${PIPELINE_ROOT}/tools/build_pse.py"
PSE_REGISTRY="${PIPELINE_ROOT}/scripts/lib/pse_registry.py"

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

# pse_is_current PSE CMS TRJ_DIR [EXPECTED_FRAMES]
# Return 0 when the session exists, is at least as new as every input, and
# (when EXPECTED_FRAMES is given) its metadata records the same frame count.
pse_is_current() {
    local pse="$1"
    local cms="$2"
    local trj="$3"
    local expected="${4:-}"
    local owner="${5:-}"
    local meta="$pse.meta"
    local newer recorded_owner recorded_hash cms_hash
    [[ -f "$pse" && -s "$pse" ]] || return 1
    if [[ -n "$expected" ]]; then
        [[ -f "$meta" && ! "$meta" -ot "$pse" ]] || return 1
        grep -Fqx "frames=${expected}" "$meta" || return 1
        if [[ -n "$owner" ]]; then
            recorded_owner="$(sed -n 's/^owner=//p' "$meta" | head -1 || true)"
            [[ -z "$recorded_owner" || "$recorded_owner" == "$owner" ]] || return 1
        fi
        recorded_hash="$(sed -n 's/^cms_sha256=//p' "$meta" | head -1 || true)"
        if [[ -n "$recorded_hash" ]]; then
            cms_hash="$(sha256sum "$cms" | awk '{print $1}')"
            [[ "$cms_hash" == "$recorded_hash" ]] || return 1
        fi
    fi
    [[ ! "$cms" -nt "$pse" ]] || return 1
    # -L follows a symlinked trajectory directory; -quit stops at the first
    # newer file. If find fails, rebuild rather than trust a stale session.
    newer="$(find -L "$trj" -type f -newer "$pse" -print -quit 2>/dev/null)" || return 1
    [[ -z "$newer" ]]
}

# One exported PSE frame per this many nanoseconds of requested MD time.
PSE_NS_PER_FRAME=10

# pse_target_frames PROJECT_DIR
# Print frames = max(1, round(MD_TIME_NS / 10)), or return 1 when the project
# has no valid frozen MD duration. MD_TIME_PS is used when MD_TIME_NS is absent
# or invalid.
pse_target_frames() {
    local pdir="$1"
    local conf="$pdir/project.resolved.conf"
    local values ns ps
    [[ -f "$conf" ]] || return 1
    # Unset first so an exported caller value cannot mask a conf that lacks
    # the duration. The ${VAR:-} forms stay safe under set -u.
    values="$(bash -c '
        unset MD_TIME_NS MD_TIME_PS
        source "$1" >/dev/null 2>&1 || exit 1
        printf "%s\n%s\n" "${MD_TIME_NS:-}" "${MD_TIME_PS:-}"
    ' _ "$conf")" || return 1
    ns="${values%%$'\n'*}"
    ps="${values#*$'\n'}"
    # Validate before comparing: awk treats non-numeric strings lexically
    # ("abc" > "0" is true) and "abc" / 10 silently becomes 0.
    awk -v n="$ns" -v p="$ps" -v step="$PSE_NS_PER_FRAME" '
        function valid(v) {
            return v ~ /^[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$/ && v + 0 > 0
        }
        BEGIN {
            if (valid(n)) {
                value = n + 0
            } else if (valid(p)) {
                value = (p + 0) / 1000
            } else {
                exit 1
            }
            f = int(value / step + 0.5)
            if (f < 1) f = 1
            printf "%d", f
        }'
}

# pse_build_one PROJECT_DIR NAME OUT_DIR FORCE OWNER [SYSTEM_NAME]
# Return 0 on build/skip-current, 2 when the aligned inputs or the frozen MD
# duration are missing, and any other non-zero value on a real build failure.
pse_build_one() {
    local pdir="$1"
    local name="$2"
    local outdir="$3"
    local force="$4"
    local owner="${5:-}"
    local system_name="${6:-$name}"
    local cms_hash lockfile
    local cms="$pdir/analysis/align/aligned_${system_name}-out.cms"
    local trj="$pdir/analysis/align/aligned_${system_name}_trj"
    local final="$outdir/${name}.pse"
    local meta="$final.meta"
    local frames tmpdir tmp log rc marker states
    local -a py_args

    if [[ ! -s "$cms" || ! -d "$trj" ]]; then
        info "PSE skipped for ${name}: aligned CMS or trajectory not found"
        return 2
    fi
    # Resolve the duration before the freshness check so a stale session
    # cannot hide a project whose frozen configuration is incomplete.
    frames="$(pse_target_frames "$pdir")" || {
        warn "PSE skipped for ${name}: MD duration missing from ${pdir}/project.resolved.conf"
        return 2
    }
    if [[ "$force" != yes ]] && pse_is_current "$final" "$cms" "$trj" "$frames" "$owner"; then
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
    py_args=("$PSE_TOOL" "$cms" "$trj" "$tmp" "$frames")
    rc=0
    log="$("$PSE_EXE" -cq -d "$PSE_DRIVER" -- "${py_args[@]}" 2>&1)" || rc=$?
    marker="$(printf '%s\n' "$log" | grep -m1 '^PSE_OK ' || true)"
    if (( rc != 0 )) || [[ -z "$marker" || ! -s "$tmp" ]]; then
        rm -rf "$tmpdir"
        error "PSE build failed for ${name}"
        if [[ -n "$log" ]]; then
            printf '%s\n' "$log" | tail -n 20 >&2
        fi
        return 1
    fi
    [[ -n "$system_name" ]] || system_name="$name"
    cms_hash="$(sha256sum "$cms" | awk '{print $1}')"
    if ! printf 'frames=%s\nowner=%s\nsystem=%s\ncms_sha256=%s\n' \
            "$frames" "$owner" "$system_name" "$cms_hash" \
            > "${tmpdir}/${name}.pse.meta"; then
        rm -rf "$tmpdir"
        error "cannot write PSE metadata for ${name}"
        return 1
    fi

    # Serialize publication. Metadata is invalidated first, installed last;
    # a session without valid metadata is always treated as incomplete.
    lockfile="${outdir}/.${name}.pse.lock"
    exec 9>"$lockfile" || { rm -rf "$tmpdir"; return 1; }
    flock -x 9
    if [[ "$force" != yes ]] && pse_is_current "$final" "$cms" "$trj" "$frames" "$owner"; then
        rm -rf "$tmpdir"
        flock -u 9
        exec 9>&-
        info "PSE up to date: ${final}"
        return 0
    fi
    rm -f "$meta"
    if ! mv -f "$tmp" "$final"; then
        rm -rf "$tmpdir"
        flock -u 9
        exec 9>&-
        error "cannot install PSE for ${name}: ${final}"
        return 1
    fi
    if ! mv -f "${tmpdir}/${name}.pse.meta" "$meta"; then
        rm -f "$meta"
        rm -rf "$tmpdir"
        flock -u 9
        exec 9>&-
        error "cannot install PSE metadata for ${name}: ${meta}"
        return 1
    fi
    flock -u 9
    exec 9>&-
    rmdir "$tmpdir" 2>/dev/null || true
    states="$(printf '%s\n' "$marker" | sed -n 's/^PSE_OK states=\([0-9][0-9]*\).*/\1/p')"
    if [[ "$states" =~ ^[0-9]+$ ]] && (( states < frames )); then
        warn "PSE for ${name} has ${states} states (requested ${frames}); trajectory has too few states"
    fi
    ok "Wrote ${final} (${marker})"
    return 0
}

# pse_run_all PROJECT_DIR...
# Build all sessions; return 1 if names cannot be allocated or any real build fails.
pse_run_all() {
    local failures=0 skipped=0 pdir name owner system_name rc mapping
    local projects_dir="${SCH_WORK_ROOT:-}"
    if [[ -n "$projects_dir" ]]; then
        projects_dir="${projects_dir}/projects"
    elif (( $# > 0 )); then
        projects_dir="$(dirname "$(readlink -f "$1")")"
    fi
    local -A names=() owners=()
    if [[ ! -f "$PSE_REGISTRY" ]]; then
        error "PSE name registry tool not found: ${PSE_REGISTRY}"
        return 1
    fi
    if ! mapping="$(python3 "$PSE_REGISTRY" allocate \
            --results-dir "$PSE_DIR" --projects-dir "$projects_dir" 2>&1)"; then
        error "cannot allocate stable PSE names: ${mapping}"
        return 1
    fi
    while IFS=$'\t' read -r pdir name owner; do
        [[ -n "$pdir" ]] || continue
        names["$pdir"]="$name"
        owners["$pdir"]="$owner"
    done <<< "$mapping"

    for pdir in "$@"; do
        [[ -d "$pdir" ]] || continue
        pdir="$(readlink -f "$pdir")"
        name="${names[$pdir]:-}"
        owner="${owners[$pdir]:-}"
        if [[ -z "$name" || -z "$owner" ]]; then
            if [[ ! -s "$pdir/analysis/align/aligned_${name:-$(frozen_system_name "$pdir/project.resolved.conf" || basename "$pdir")}-out.cms" ]]; then
                skipped=$((skipped + 1))
                continue
            fi
            warn "PSE skipped for ${pdir}: no stable name was assigned"
            failures=$((failures + 1))
            continue
        fi
        rc=0
        system_name="$(frozen_system_name "$pdir/project.resolved.conf" || true)"
        [[ -n "$system_name" ]] || system_name="$name"
        pse_build_one "$pdir" "$name" "$PSE_DIR" "$FORCE_PSE" "$owner" "$system_name" || rc=$?
        case "$rc" in
            0) ;;
            2) skipped=$((skipped + 1)) ;;
            *) failures=$((failures + 1)) ;;
        esac
    done

    # Remove metadata that no longer has a session. Take the same lock as
    # publication so a build between installing the PSE and its metadata is
    # never mistaken for an orphan.
    shopt -s nullglob
    local meta base
    for meta in "$PSE_DIR"/*.pse.meta; do
        [[ -e "${meta%.meta}" ]] && continue
        base="$(basename "$meta" .pse.meta)"
        (
            exec 8>"${PSE_DIR}/.${base}.pse.lock" || exit 0
            flock -x 8
            [[ ! -e "${meta%.meta}" ]] && rm -f "$meta"
        ) || true
    done
    shopt -u nullglob

    if (( skipped > 0 )); then
        debug "PSE skipped: ${skipped} project(s) without aligned trajectory or MD duration"
    fi
    (( failures == 0 ))
}
