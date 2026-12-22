#!/bin/bash
# Persistent PSE naming across collisions, additions, deletions, and renames.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

PROJECTS="$SANDBOX/projects"
OUT="$SANDBOX/results/pse"
mkdir -p "$PROJECTS" "$OUT"
TOOL="$REPO_ROOT/scripts/lib/pse_registry.py"

make_project() {
    local dir="$1" system="$2"
    mkdir -p "$PROJECTS/$dir"
    printf 'export SYSTEM_NAME=%q\n' "$system" > "$PROJECTS/$dir/project.resolved.conf"
}

allocate() {
    python3 "$TOOL" allocate --results-dir "$OUT" --projects-dir "$PROJECTS" \
        | awk -F '\t' '{n=$1; sub(".*/", "", n); print n "=" $2}'
}

make_project a X
out="$(allocate)"
assert_contains "$out" "a=X" "unique name keeps the plain filename"
name_a="$(printf '%s\n' "$out" | sed -n 's/^a=//p')"

make_project b X
out="$(allocate)"
assert_contains "$out" "a=$name_a" "existing owner keeps its name after a collision appears"
name_b="$(printf '%s\n' "$out" | sed -n 's/^b=//p')"
[[ "$name_b" != "$name_a" ]]
assert_eq 0 "$?" "new colliding project gets a different name"
assert_contains "$name_b" "__" "colliding name has a stable suffix"

rm -rf "$PROJECTS/b"
out="$(allocate)"
assert_contains "$out" "a=$name_a" "deleting the other project does not restore or rename the owner"

make_project upper FOO
make_project lower foo
out="$(allocate)"
up="$(printf '%s\n' "$out" | sed -n 's/^upper=//p')"
low="$(printf '%s\n' "$out" | sed -n 's/^lower=//p')"
[[ "${up,,}" != "${low,,}" ]]
assert_eq 0 "$?" "names differing only by case cannot collide on Windows"

make_project p_custom X
out="$(allocate)"
custom="$(printf '%s\n' "$out" | sed -n 's/^p_custom=//p')"
[[ "$custom" != "$name_a" ]]
assert_eq 0 "$?" "a name shaped like another project's suffix is also disambiguated"

id_before="$(cat "$PROJECTS/p_custom/state/project_id")"
mv "$PROJECTS/p_custom" "$PROJECTS/p_custom_renamed"
out="$(allocate)"
assert_contains "$out" "p_custom_renamed=$custom" "directory rename preserves the recorded name"
assert_eq "$id_before" "$(cat "$PROJECTS/p_custom_renamed/state/project_id")" \
    "project identity is independent of its directory name"

finish