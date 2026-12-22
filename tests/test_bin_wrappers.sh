#!/bin/bash
# bin/desmond-* wrappers: existence, permissions, and desmond-root behavior.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

wrappers="desmond-init desmond-check desmond-smoke desmond-submit desmond-batch desmond-repeat desmond-status desmond-results desmond-systems desmond-root"
for name in $wrappers; do
    path="$REPO_ROOT/bin/$name"
    if [[ -f "$path" ]]; then pass; else fail "missing wrapper: $path"; fi
    if [[ -x "$path" ]]; then pass; else fail "wrapper not executable: $path"; fi
done

run_root() {
    local cwd="$1"
    shift
    ( cd "$cwd" && env -i PATH="$SANDBOX/bin:/usr/bin:/bin" HOME="$SANDBOX/home" \
        USER=testuser LC_ALL=C TZ=UTC "$@" \
        bash "$REPO_ROOT/bin/desmond-root" 2>/dev/null )
}

root="$SANDBOX/root"
mkdir -p "$root/projects/p1" "$root/sub"
printf 'SCH_WORK_ROOT=%s\n' "$root" > "$root/.desmond_work_root"

out="$(run_root "$root/sub")"
assert_eq "$root" "$out" "bin/desmond-root marker resolution"

out="$(run_root "$SANDBOX" env SCH_WORK_ROOT="$SANDBOX/explicit")"
assert_eq "$SANDBOX/explicit" "$out" "bin/desmond-root explicit SCH"

out="$(run_root "$SANDBOX" env DESMOND_DEFAULT_WORK_ROOT="$SANDBOX/default")"
assert_eq "$SANDBOX/default" "$out" "bin/desmond-root default fallback"

env -i PATH="$SANDBOX/bin:/usr/bin:/bin" HOME="$SANDBOX/home" USER=testuser \
    LC_ALL=C TZ=UTC bash "$REPO_ROOT/bin/desmond-status" --help >/dev/null 2>&1
assert_eq 0 "$?" "bin/desmond-status --help"

env -i PATH="$SANDBOX/bin:/usr/bin:/bin" HOME="$SANDBOX/home" USER=testuser \
    LC_ALL=C TZ=UTC bash "$REPO_ROOT/bin/desmond-init" --help >/dev/null 2>&1
assert_eq 0 "$?" "bin/desmond-init --help"

env -i PATH="$SANDBOX/bin:/usr/bin:/bin" HOME="$SANDBOX/home" USER=testuser \
    LC_ALL=C TZ=UTC bash "$REPO_ROOT/bin/desmond-repeat" --help >/dev/null 2>&1
assert_eq 0 "$?" "bin/desmond-repeat --help"

finish
