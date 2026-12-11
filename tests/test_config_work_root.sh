#!/bin/bash
# config.sh work-root precedence: explicit > marker upward search > fallback.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

config_root() {
    local cwd="$1"
    local home="$2"
    shift 2
    ( cd "$cwd" && env -i PATH=/usr/bin:/bin HOME="$home" "$@" \
        bash -c 'source "$1" 2>/dev/null; printf "%s" "$SCH_WORK_ROOT"' \
        _ "$REPO_ROOT/config.sh" )
}

mkdir -p "$SANDBOX/other" "$SANDBOX/work/projects/x/deep"
printf 'SCH_WORK_ROOT=%s\n' "$SANDBOX/work" > "$SANDBOX/work/.desmond_work_root"

out="$(config_root "$SANDBOX/other" "$SANDBOX/home" "SCH_WORK_ROOT=$SANDBOX/custom")"
assert_eq "$SANDBOX/custom" "$out" "explicit SCH_WORK_ROOT wins"

out="$(config_root "$SANDBOX/work/projects/x/deep" "$SANDBOX/home")"
assert_eq "$SANDBOX/work" "$out" "marker found upward from a subdirectory"

out="$(config_root "$SANDBOX/other" "$SANDBOX/home")"
assert_eq "$SANDBOX/home/desmond_md_work" "$out" "fallback is HOME/desmond_md_work"

out="$(config_root "$SANDBOX/other" "$SANDBOX/home" "PIPELINE_WORK_ROOT=$SANDBOX/legacy")"
assert_eq "$SANDBOX/legacy" "$out" "deprecated PIPELINE_WORK_ROOT is honored"

out="$(config_root "$SANDBOX/work/projects/x/deep" "$SANDBOX/home" "SCH_WORK_ROOT=$SANDBOX/custom")"
assert_eq "$SANDBOX/custom" "$out" "explicit value beats the marker"

ln -s "$SANDBOX/work" "$SANDBOX/work_link"
out="$(config_root "$SANDBOX/work_link/projects/x" "$SANDBOX/home")"
assert_eq "$SANDBOX/work" "$out" "marker search follows the physical path"

# DESMOND_DEFAULT_WORK_ROOT is the fallback when no marker is found.
out="$(config_root "$SANDBOX/other" "$SANDBOX/home" \
    "DESMOND_DEFAULT_WORK_ROOT=$SANDBOX/default")"
assert_eq "$SANDBOX/default" "$out" "default root used without a marker"

# The nearest marker beats the inherited default.
out="$(config_root "$SANDBOX/work/projects/x/deep" "$SANDBOX/home" \
    "DESMOND_DEFAULT_WORK_ROOT=$SANDBOX/default")"
assert_eq "$SANDBOX/work" "$out" "marker beats default root"

# An explicit SCH_WORK_ROOT still beats marker and default.
out="$(config_root "$SANDBOX/work/projects/x/deep" "$SANDBOX/home" \
    "SCH_WORK_ROOT=$SANDBOX/custom" "DESMOND_DEFAULT_WORK_ROOT=$SANDBOX/default")"
assert_eq "$SANDBOX/custom" "$out" "explicit SCH beats marker and default"

# The deprecated explicit variable beats marker and default as well.
out="$(config_root "$SANDBOX/work/projects/x/deep" "$SANDBOX/home" \
    "PIPELINE_WORK_ROOT=$SANDBOX/legacy" "DESMOND_DEFAULT_WORK_ROOT=$SANDBOX/default")"
assert_eq "$SANDBOX/legacy" "$out" "PIPELINE_WORK_ROOT beats marker and default"

# A relative default is anchored at $HOME.
out="$(config_root "$SANDBOX/other" "$SANDBOX/home" \
    "DESMOND_DEFAULT_WORK_ROOT=relative_default")"
assert_eq "$SANDBOX/home/relative_default" "$out" "relative default anchored at HOME"

# An empty default is ignored.
out="$(config_root "$SANDBOX/other" "$SANDBOX/home" \
    "DESMOND_DEFAULT_WORK_ROOT=")"
assert_eq "$SANDBOX/home/desmond_md_work" "$out" "empty default falls back to HOME"

# Legacy behavior: explicit SCH with no default is unchanged.
out="$(config_root "$SANDBOX/other" "$SANDBOX/home" \
    "SCH_WORK_ROOT=$SANDBOX/custom")"
assert_eq "$SANDBOX/custom" "$out" "legacy explicit SCH unchanged"

finish
