#!/bin/bash
# Managed-block helpers: desmond-use / desmond-root related behavior.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

root="$SANDBOX/root"
sub="$root/projects/p1/deep"
plain="$SANDBOX/plain_root"
mkdir -p "$sub" "$plain/projects"
printf 'SCH_WORK_ROOT=%s\n' "$root" > "$root/.desmond_work_root"

render_block() {
    bash -c 'source "$1"; shift; desmond_bashrc_render "$@"' \
        _ "$REPO_ROOT/scripts/lib/bashrc.sh" "$root" \
        "desmond-init=$REPO_ROOT/scripts/init_user.sh"
}
block="$(render_block)"

run_block() {
    env -i PATH="$SANDBOX/bin:/usr/bin:/bin" HOME="$SANDBOX/home" USER=testuser \
        LC_ALL=C TZ=UTC bash -c "$1" _ "$block" "${@:2}"
}

# --help and unknown option.
run_block 'eval "$1"; desmond-use --help >/dev/null' >/dev/null 2>&1
assert_eq 0 "$?" "desmond-use --help exit"
run_block 'eval "$1"; desmond-use --bogus >/dev/null 2>&1' >/dev/null 2>&1
assert_eq 2 "$?" "desmond-use unknown option exit"

# Explicit DIR pins DIR itself.
out="$(run_block 'eval "$1"; desmond-use "$2" >/dev/null; printf "%s" "$SCH_WORK_ROOT"' "$root")"
assert_eq "$root" "$out" "desmond-use pins explicit root"

# A subdirectory pins its containing marker root.
out="$(run_block 'eval "$1"; desmond-use "$2" >/dev/null; printf "%s" "$SCH_WORK_ROOT"' "$sub")"
assert_eq "$root" "$out" "desmond-use subdir uses marker root"

# A directory with projects/ but no marker is pinned directly.
out="$(run_block 'eval "$1"; desmond-use "$2" >/dev/null; printf "%s" "$SCH_WORK_ROOT"' "$plain")"
assert_eq "$plain" "$out" "desmond-use projects-dir without marker"

# No argument: walk up from $PWD to the nearest marker.
out="$(run_block 'eval "$1"; cd "$2"; desmond-use >/dev/null; printf "%s" "$SCH_WORK_ROOT"' "$sub")"
assert_eq "$root" "$out" "desmond-use no-arg marker walk"

# Failure does not change an existing explicit value.
out="$(run_block 'eval "$1"; export SCH_WORK_ROOT=/keep; desmond-use "$2" >/dev/null 2>&1; printf "%s" "$SCH_WORK_ROOT"' "$SANDBOX/missing-dir")"
assert_eq "/keep" "$out" "desmond-use failure keeps SCH"

# Restoring automatic selection is just unset.
out="$(run_block 'eval "$1"; desmond-use "$2" >/dev/null; unset SCH_WORK_ROOT; printf "%s" "${SCH_WORK_ROOT-<unset>}"' "$root")"
assert_eq "<unset>" "$out" "unset restores automatic selection"

finish
