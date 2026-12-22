#!/bin/bash
# PSE generation: scripts/lib/pse.sh (PyMOL resolution, freshness, builds)
# and tools/build_pse.py (session builder) under a fake PyMOL.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

PIPELINE_ROOT="$REPO_ROOT"
PSE_DIR=""
FORCE_PSE=no
source "$REPO_ROOT/scripts/lib/pse.sh"
source "$REPO_ROOT/scripts/lib/project_resolve.sh"

# Silence informational UI helpers; record warnings and errors for asserts.
WARN_LOG=""
ERR_LOG=""
info() { :; }
debug() { :; }
ok() { :; }
warn() { WARN_LOG+="$*"$'\n'; }
error() { ERR_LOG+="$*"$'\n'; }

# ---------------------------------------------------------------------------
# pse_target_frames: frames = round(MD_TIME_NS / 10), with MD_TIME_PS fallback.
# ---------------------------------------------------------------------------
FR="$SANDBOX/frames"
mkdir -p "$FR"
frames_conf() {
    local ns="${1:-}"
    local ps="${2:-}"
    : > "$FR/project.resolved.conf"
    [[ -n "$ns" ]] && printf 'export MD_TIME_NS=%q\n' "$ns" >> "$FR/project.resolved.conf"
    [[ -n "$ps" ]] && printf 'export MD_TIME_PS=%q\n' "$ps" >> "$FR/project.resolved.conf"
}
frame_count() { pse_target_frames "$FR"; }

frames_conf 300 300000.0
assert_eq 30 "$(frame_count)" "frames for 300 ns"
frames_conf 295 295000.0
assert_eq 30 "$(frame_count)" "frames round half up for 295 ns"
frames_conf 305 305000.0
assert_eq 31 "$(frame_count)" "frames round half up for 305 ns"
frames_conf 15 15000.0
assert_eq 2 "$(frame_count)" "frames for 15 ns"
frames_conf 4 4000.0
assert_eq 1 "$(frame_count)" "minimum one frame"
frames_conf "" 300000.0
assert_eq 30 "$(frame_count)" "frames fall back to MD_TIME_PS"
for bad in abc 300ns NaN Inf -5 0 " 300"; do
    frames_conf "$bad" 300000.0
    assert_eq 30 "$(frame_count)" "PS fallback for invalid MD_TIME_NS [$bad]"
done
frames_conf "" ""
frames_out="$(frame_count 2>/dev/null)"
rc=$?
assert_eq 1 "$rc" "missing duration exit"
assert_eq "" "$frames_out" "missing duration prints nothing"

# Exported caller values must not masquerade as a frozen duration.
export MD_TIME_NS=300 MD_TIME_PS=300000.0
frames_out="$(frame_count 2>/dev/null)"
rc=$?
assert_eq 1 "$rc" "caller MD time does not leak into an empty conf"
assert_eq "" "$frames_out" "caller MD time prints nothing"
unset MD_TIME_NS MD_TIME_PS

PYMOL_LOG="$SANDBOX/pymol.log"
: > "$PYMOL_LOG"
cat > "$SANDBOX/fake-pymol" <<'EOF'
#!/bin/bash
# Fake PyMOL: args after "--" are TOOL CMS TRJ OUT [FRAMES].
printf '%s\n' "$*" >> "${FAKE_PYMOL_LOG:-/dev/null}"
if [[ -n "${FAKE_PYMOL_FAIL_MATCH:-}" && "$*" == *"$FAKE_PYMOL_FAIL_MATCH"* ]]; then
    printf 'fake pymol: forced failure\n' >&2
    exit 1
fi
while (( $# > 0 )) && [[ "$1" != "--" ]]; do
    shift
done
(( $# > 0 )) && shift
cms="${2:-}"
trj="${3:-}"
out="${4:-}"
frames="${5:-}"
case "${FAKE_PYMOL_MODE:-ok}" in
    fail) printf 'fake pymol: failure\n' >&2; exit 1 ;;
    nomarker) printf 'fake pse\n' > "$out"; exit 0 ;;
    nofile) printf 'PSE_OK states=3 atoms=10\n'; exit 0 ;;
esac
printf 'fake pse session for %s\n' "$cms" > "$out"
if [[ -n "$frames" ]]; then
    printf 'PSE_OK states=%s atoms=10\n' "${FAKE_PYMOL_OK_STATES:-$frames}"
else
    printf 'PSE_OK states=3 atoms=10\n'
fi
EOF
chmod +x "$SANDBOX/fake-pymol"
export FAKE_PYMOL_LOG="$PYMOL_LOG"

# ---------------------------------------------------------------------------
# pse_resolve_bin: explicit paths never fall through to PATH.
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/pathbin" "$SANDBOX/emptybin"
cp "$SANDBOX/fake-pymol" "$SANDBOX/pathbin/pymol"

PYMOL_BIN="$SANDBOX/fake-pymol"
pse_resolve_bin
assert_eq 0 "$?" "resolve explicit executable exit"
assert_eq "$SANDBOX/fake-pymol" "$PSE_EXE" "resolve explicit executable path"

PYMOL_BIN="$SANDBOX/missing-pymol"
PATH="$SANDBOX/pathbin:/usr/bin:/bin" pse_resolve_bin
assert_eq 1 "$?" "explicit missing path does not use PATH"

PYMOL_BIN=pymol
PATH="$SANDBOX/pathbin:/usr/bin:/bin" pse_resolve_bin
assert_eq 0 "$?" "resolve bare name exit"
assert_eq "$SANDBOX/pathbin/pymol" "$PSE_EXE" "resolve bare name path"

unset PYMOL_BIN
PATH="$SANDBOX/pathbin:/usr/bin:/bin" pse_resolve_bin
assert_eq 0 "$?" "resolve PATH fallback exit"

PATH="$SANDBOX/emptybin" pse_resolve_bin
assert_eq 1 "$?" "missing PyMOL exit"

# ---------------------------------------------------------------------------
# pse_is_current: session must be newer than the CMS and every trj file.
# ---------------------------------------------------------------------------
PSE_DIR="$SANDBOX/pse"
mkdir -p "$PSE_DIR"
P1="$SANDBOX/projects/p1"
P1_CMS="$P1/analysis/align/aligned_p1-out.cms"
P1_TRJ="$P1/analysis/align/aligned_p1_trj"
mkdir -p "$P1_TRJ"
printf 'fake cms\n' > "$P1_CMS"
: > "$P1_TRJ/metadata"
printf 'export SYSTEM_NAME=p1\nexport MD_TIME_NS=300\nexport MD_TIME_PS=300000.0\n' \
    > "$P1/project.resolved.conf"
P1_PSE="$PSE_DIR/p1.pse"

pse_is_current "$P1_PSE" "$P1_CMS" "$P1_TRJ"
assert_eq 1 "$?" "missing session is not current"

: > "$P1_PSE"
touch -t 202001010000 "$P1_CMS" "$P1_TRJ/metadata"
printf 'fake pse\n' > "$P1_PSE"
touch -t 202001020000 "$P1_PSE"
pse_is_current "$P1_PSE" "$P1_CMS" "$P1_TRJ"
assert_eq 0 "$?" "session newer than inputs is current"

touch -t 202001030000 "$P1_CMS"
pse_is_current "$P1_PSE" "$P1_CMS" "$P1_TRJ"
assert_eq 1 "$?" "newer CMS invalidates session"

touch -t 202001010000 "$P1_CMS"
touch -t 202001040000 "$P1_TRJ/metadata"
pse_is_current "$P1_PSE" "$P1_CMS" "$P1_TRJ"
assert_eq 1 "$?" "newer trj file invalidates session"

: > "$P1_PSE"
pse_is_current "$P1_PSE" "$P1_CMS" "$P1_TRJ"
assert_eq 1 "$?" "empty session is not current"

# ---------------------------------------------------------------------------
# pse_build_one: build, skip-current, force, missing inputs, failures.
# ---------------------------------------------------------------------------
PSE_EXE="$SANDBOX/fake-pymol"
rm -f "$P1_PSE"
: > "$PYMOL_LOG"
pse_build_one "$P1" p1 "$PSE_DIR" no
assert_eq 0 "$?" "build exit"
assert_file_exists "$P1_PSE"
assert_contains "$(cat "$P1_PSE")" "aligned_p1-out.cms" "built session content"
assert_eq 1 "$(wc -l < "$PYMOL_LOG")" "one PyMOL invocation"
assert_file_exists "$P1_PSE.meta" "PSE metadata written"
assert_eq "frames=30" "$(head -1 "$P1_PSE.meta")" "PSE metadata frame count"
assert_eq 30 "$(awk 'END{print $NF}' "$PYMOL_LOG")" "frame count forwarded"

pse_is_current "$P1_PSE" "$P1_CMS" "$P1_TRJ" 30
assert_eq 0 "$?" "matching metadata is current"
pse_is_current "$P1_PSE" "$P1_CMS" "$P1_TRJ" 10
assert_eq 1 "$?" "different frame count invalidates session"
rm -f "$P1_PSE.meta"
pse_is_current "$P1_PSE" "$P1_CMS" "$P1_TRJ" 30
assert_eq 1 "$?" "missing metadata invalidates session"
printf 'frames=30\n' > "$P1_PSE.meta"
touch -t 202001010000 "$P1_PSE.meta"
pse_is_current "$P1_PSE" "$P1_CMS" "$P1_TRJ" 30
assert_eq 1 "$?" "metadata older than session invalidates it"
printf 'frames=30\n' > "$P1_PSE.meta"

pse_build_one "$P1" p1 "$PSE_DIR" no
assert_eq 0 "$?" "skip current exit"
assert_eq 1 "$(wc -l < "$PYMOL_LOG")" "current session is not rebuilt"

pse_build_one "$P1" p1 "$PSE_DIR" yes
assert_eq 0 "$?" "force rebuild exit"
assert_eq 2 "$(wc -l < "$PYMOL_LOG")" "force rebuild invokes PyMOL"

export FAKE_PYMOL_OK_STATES=5
WARN_LOG=""
pse_build_one "$P1" p1 "$PSE_DIR" yes
assert_eq 0 "$?" "under-delivered state count still succeeds"
assert_contains "$WARN_LOG" "has 5 states (requested 30)" "too few states warning"
unset FAKE_PYMOL_OK_STATES
assert_eq 3 "$(wc -l < "$PYMOL_LOG")" "under-delivered build invokes PyMOL"

printf 'export SYSTEM_NAME=p1\nexport MD_TIME_NS=100\nexport MD_TIME_PS=100000.0\n' \
    > "$P1/project.resolved.conf"
: > "$PYMOL_LOG"
pse_build_one "$P1" p1 "$PSE_DIR" no
assert_eq 0 "$?" "shorter duration rebuild exit"
assert_eq 1 "$(wc -l < "$PYMOL_LOG")" "shorter duration rebuilds without force"
assert_eq 10 "$(awk 'END{print $NF}' "$PYMOL_LOG")" "shorter duration forwards 10"
assert_eq "frames=10" "$(head -1 "$P1_PSE.meta")" "shorter duration metadata"
printf 'export SYSTEM_NAME=p1\nexport MD_TIME_NS=300\nexport MD_TIME_PS=300000.0\n' \
    > "$P1/project.resolved.conf"

NODUR="$SANDBOX/projects/nodur"
mkdir -p "$NODUR/analysis/align/aligned_nodur_trj"
printf 'fake cms\n' > "$NODUR/analysis/align/aligned_nodur-out.cms"
: > "$NODUR/analysis/align/aligned_nodur_trj/metadata"
printf 'export SYSTEM_NAME=nodur\n' > "$NODUR/project.resolved.conf"
: > "$PYMOL_LOG"
WARN_LOG=""
pse_build_one "$NODUR" nodur "$PSE_DIR" no
assert_eq 2 "$?" "missing duration skip exit"
assert_contains "$WARN_LOG" "MD duration missing" "missing duration warning"
assert_not_exists "$PSE_DIR/nodur.pse"
assert_eq 0 "$(wc -l < "$PYMOL_LOG")" "missing duration does not invoke PyMOL"

P2="$SANDBOX/projects/p2"
mkdir -p "$P2"
pse_build_one "$P2" p2 "$PSE_DIR" no
assert_eq 2 "$?" "missing aligned inputs exit"
assert_not_exists "$PSE_DIR/p2.pse"

FAKE_PYMOL_MODE=fail
export FAKE_PYMOL_MODE
pse_build_one "$P1" p1 "$PSE_DIR" yes
assert_eq 1 "$?" "failed build exit"
assert_contains "$ERR_LOG" "PSE build failed for p1" "failed build message"

FAKE_PYMOL_MODE=nomarker
pse_build_one "$P1" p1 "$PSE_DIR" yes
assert_eq 1 "$?" "missing PSE_OK marker exit"

FAKE_PYMOL_MODE=nofile
pse_build_one "$P1" p1 "$PSE_DIR" yes
assert_eq 1 "$?" "missing output file exit"

unset FAKE_PYMOL_MODE
compgen -G "$PSE_DIR/.p1.pse.tmp.*" >/dev/null
assert_eq 1 "$?" "failed builds leave no temp directories"

# ---------------------------------------------------------------------------
# pse_run_all: skip unready projects, keep going after one real failure.
# ---------------------------------------------------------------------------
RUN_DIR="$SANDBOX/runall"
PSE_DIR="$RUN_DIR"
FORCE_PSE=no
mkdir -p "$PSE_DIR"
P3="$SANDBOX/projects/p3"
mkdir -p "$P3/analysis/align/aligned_three_trj"
printf 'fake cms\n' > "$P3/analysis/align/aligned_three-out.cms"
: > "$P3/analysis/align/aligned_three_trj/metadata"
printf 'export SYSTEM_NAME=three\nexport MD_TIME_NS=300\nexport MD_TIME_PS=300000.0\n' \
    > "$P3/project.resolved.conf"

pse_run_all "$P1" "$P3" "$P2"
assert_eq 0 "$?" "run all with one unready project exit"
assert_file_exists "$PSE_DIR/p1.pse"
assert_file_exists "$PSE_DIR/three.pse"

rm -f "$PSE_DIR/three.pse"
FAKE_PYMOL_FAIL_MATCH=aligned_three
export FAKE_PYMOL_FAIL_MATCH
pse_run_all "$P1" "$P3"
assert_eq 1 "$?" "run all reports a real failure"
assert_contains "$ERR_LOG" "PSE build failed for three" "run all failure message"
assert_file_exists "$PSE_DIR/p1.pse"
unset FAKE_PYMOL_FAIL_MATCH

DUP="$SANDBOX/projects/dup"
mkdir -p "$DUP/analysis/align/aligned_p1_trj"
printf 'fake cms\n' > "$DUP/analysis/align/aligned_p1-out.cms"
: > "$DUP/analysis/align/aligned_p1_trj/metadata"
printf 'export SYSTEM_NAME=p1\nexport MD_TIME_NS=300\nexport MD_TIME_PS=300000.0\n' \
    > "$DUP/project.resolved.conf"
pse_run_all "$P1" "$DUP"
assert_eq 0 "$?" "duplicate system name exit"
assert_file_exists "$PSE_DIR/p1.pse"
dup_pse="$(compgen -G "$PSE_DIR/p1__*.pse" | head -1)"
[[ -n "$dup_pse" ]]
assert_eq 0 "$?" "duplicate project receives a suffixed session"
assert_contains "$(cat "$PSE_DIR/p1.pse.meta")" "owner=" "base-name metadata records an owner"

# ---------------------------------------------------------------------------
# tools/build_pse.py under a stub pymol module.
# ---------------------------------------------------------------------------
mkdir -p "$SANDBOX/pyshim"
cat > "$SANDBOX/pyshim/pymol.py" <<'PY'
import os


class _Cmd:
    def __init__(self):
        self.loaded_states = int(os.environ.get("FAKE_PYMOL_STATES", "3"))
        self.atoms = int(os.environ.get("FAKE_PYMOL_ATOMS", "10"))
        self.objects = {}
        self.create_log = os.environ.get("FAKE_PYMOL_CREATE_LOG")

    def load(self, path, obj):
        self.objects[obj] = 1

    def load_traj(self, trj, obj, format=None):
        self.objects[obj] = self.loaded_states

    def count_states(self, obj):
        return self.objects.get(obj, 0)

    def count_atoms(self, obj):
        return self.atoms

    def create(self, name, selection, source_state=0, target_state=0,
               discrete=0):
        source_total = self.objects.get(selection, 0)
        if not 1 <= source_state <= source_total:
            raise ValueError("source_state out of range")
        if target_state == -1:
            target_state = self.objects.get(name, 0) + 1
        if target_state < 1:
            raise ValueError("target_state out of range")
        self.objects[name] = max(self.objects.get(name, 0), target_state)
        if self.create_log:
            with open(self.create_log, "a") as fh:
                fh.write("{}\n".format(source_state))

    def delete(self, name):
        self.objects.pop(name, None)

    def set_name(self, old_name, new_name):
        self.objects[new_name] = self.objects.pop(old_name)

    def bg_color(self, *args):
        pass

    def set(self, *args):
        pass

    def frame(self, *args):
        pass

    def orient(self, *args):
        pass

    def save(self, out, format=None):
        with open(out, "w") as fh:
            fh.write("fake pse states={}\n".format(
                self.objects.get("complex", 0)))


cmd = _Cmd()
PY

CREATE_LOG="$SANDBOX/create.log"
run_build_pse() {
    env -i PATH="/usr/bin:/bin" HOME="$SANDBOX/home" LC_ALL=C \
        PYTHONPATH="$SANDBOX/pyshim" FAKE_PYMOL_STATES="${FAKE_PYMOL_STATES:-3}" \
        FAKE_PYMOL_ATOMS="${FAKE_PYMOL_ATOMS:-10}" \
        FAKE_PYMOL_CREATE_LOG="$CREATE_LOG" \
        python3 "$REPO_ROOT/tools/build_pse.py" "$@" 2>&1
}

OUT_PSE="$SANDBOX/built.pse"
: > "$CREATE_LOG"
out="$(run_build_pse "$P1_CMS" "$P1_TRJ" "$OUT_PSE")"
rc=$?
assert_eq 0 "$rc" "build_pse success exit"
assert_contains "$out" "PSE_OK states=3 atoms=10" "build_pse success marker"
assert_file_exists "$OUT_PSE"
assert_eq "" "$(cat "$CREATE_LOG")" "no sampling without FRAMES"
assert_contains "$(cat "$OUT_PSE")" "states=3" "unsampled session keeps all states"

: > "$CREATE_LOG"
out="$(FAKE_PYMOL_STATES=11 run_build_pse "$P1_CMS" "$P1_TRJ" "$OUT_PSE" 4)"
rc=$?
assert_eq 0 "$rc" "sampled build exit"
assert_contains "$out" "PSE_OK states=4 atoms=10" "sampled build marker"
assert_eq "$(printf '1\n4\n8\n11')" "$(cat "$CREATE_LOG")" "sampled states are evenly spaced"
assert_contains "$(cat "$OUT_PSE")" "states=4" "sampled session state count"

: > "$CREATE_LOG"
out="$(FAKE_PYMOL_STATES=301 run_build_pse "$P1_CMS" "$P1_TRJ" "$OUT_PSE" 30)"
rc=$?
assert_eq 0 "$rc" "301-state sampling exit"
assert_contains "$out" "PSE_OK states=30 atoms=10" "301-state sampling marker"
assert_eq 30 "$(wc -l < "$CREATE_LOG")" "301-state sampling count"
assert_eq 1 "$(head -1 "$CREATE_LOG")" "301-state sampling first state"
assert_eq 301 "$(tail -1 "$CREATE_LOG")" "301-state sampling last state"
assert_eq 30 "$(sort -n -u "$CREATE_LOG" | wc -l)" "301-state sampling unique states"

: > "$CREATE_LOG"
out="$(FAKE_PYMOL_STATES=301 run_build_pse "$P1_CMS" "$P1_TRJ" "$OUT_PSE" 1)"
rc=$?
assert_eq 0 "$rc" "single-frame sampling exit"
assert_contains "$out" "PSE_OK states=1 atoms=10" "single-frame sampling marker"
assert_eq 1 "$(cat "$CREATE_LOG")" "single frame keeps the first state"

: > "$CREATE_LOG"
out="$(run_build_pse "$P1_CMS" "$P1_TRJ" "$OUT_PSE" 10)"
rc=$?
assert_eq 0 "$rc" "frames above loaded exit"
assert_contains "$out" "PSE_OK states=3 atoms=10" "frames above loaded keeps all states"
assert_eq "" "$(cat "$CREATE_LOG")" "frames above loaded does not sample"

out="$(run_build_pse "$P1_CMS" "$P1_TRJ" "$OUT_PSE" -1)"
rc=$?
assert_eq 2 "$rc" "negative frame count usage exit"
out="$(run_build_pse "$P1_CMS" "$P1_TRJ" "$OUT_PSE" abc)"
rc=$?
assert_eq 2 "$rc" "non-integer frame count usage exit"
out="$(run_build_pse "$P1_CMS" "$P1_TRJ" "$OUT_PSE" 3.5)"
rc=$?
assert_eq 2 "$rc" "fractional frame count usage exit"
out="$(run_build_pse "$P1_CMS" "$P1_TRJ" "$OUT_PSE" 1 2)"
rc=$?
assert_eq 2 "$rc" "too many arguments usage exit"

out="$(run_build_pse "$P1_CMS" "$P1_TRJ")"
rc=$?
assert_eq 2 "$rc" "build_pse usage exit"

out="$(run_build_pse "$SANDBOX/missing.cms" "$P1_TRJ" "$OUT_PSE")"
rc=$?
assert_eq 1 "$rc" "build_pse missing CMS exit"
assert_contains "$out" "PSE_ERROR: CMS not found or empty" "build_pse missing CMS message"

out="$(FAKE_PYMOL_STATES=1 run_build_pse "$P1_CMS" "$P1_TRJ" "$OUT_PSE")"
rc=$?
assert_eq 1 "$rc" "build_pse single-state exit"
assert_contains "$out" "trajectory did not load" "build_pse single-state message"

# ---------------------------------------------------------------------------
# collect_results.sh integration: default PSE build, --no-pse, --force-pse.
# ---------------------------------------------------------------------------
WORK="$SANDBOX/work"
mkdir -p "$WORK" "$SANDBOX/bin"
printf 'SCH_WORK_ROOT=%s\n' "$WORK" > "$WORK/.desmond_work_root"
cp "$SANDBOX/fake-pymol" "$SANDBOX/bin/pymol"
FAKE_SCHRODINGER="$SANDBOX/fake-schrodinger"
mkdir -p "$FAKE_SCHRODINGER"
printf '#!/bin/bash\nexec "$@"\n' > "$FAKE_SCHRODINGER/run"
chmod +x "$FAKE_SCHRODINGER/run"
CP="$WORK/projects/cp1"
mkdir -p "$CP/results" "$CP/analysis/align/aligned_cp1_trj"
printf 'export SYSTEM_NAME=cp1\nexport MD_TIME_NS=300\nexport MD_TIME_PS=300000.0\n' \
    > "$CP/project.resolved.conf"
printf '{"mean": -42.1, "sem": 0.5, "n": 10, "csv": ""}\n' \
    > "$CP/results/mmgbsa_summary.json"
: > "$CP/results/cp1-out_Ligand_RMSD.png"
printf 'fake cms\n' > "$CP/analysis/align/aligned_cp1-out.cms"
: > "$CP/analysis/align/aligned_cp1_trj/metadata"

run_collect() {
    env -i PATH="${COLLECT_PATH:-$SANDBOX/bin:/usr/bin:/bin}" \
        HOME="$SANDBOX/home" USER=testuser \
        LC_ALL=C TZ=UTC SCH_WORK_ROOT="$WORK" SCHRODINGER="$FAKE_SCHRODINGER" \
        SCH_SCRATCH_DIR="$SANDBOX/scratch" FAKE_PYMOL_LOG="$PYMOL_LOG" \
        FAKE_PYMOL_FAIL_MATCH="${FAKE_PYMOL_FAIL_MATCH:-}" \
        bash "$REPO_ROOT/scripts/collect_results.sh" "$@" 2>&1
}

: > "$PYMOL_LOG"
out="$(run_collect --color=never)"
rc=$?
assert_eq 0 "$rc" "collect default PSE exit"
assert_file_exists "$WORK/results/pse/cp1.pse"
assert_contains "$out" "Open $WORK/results/pse/" "collect PSE next step"
assert_eq "frames=30" "$(head -1 "$WORK/results/pse/cp1.pse.meta")" "collect PSE metadata"
assert_eq 30 "$(awk 'END{print $NF}' "$PYMOL_LOG")" "collect forwards frame count"

: > "$PYMOL_LOG"
out="$(run_collect --color=never)"
rc=$?
assert_eq 0 "$rc" "collect current PSE exit"
assert_eq 0 "$(wc -l < "$PYMOL_LOG")" "current PSE is not rebuilt"

printf 'export SYSTEM_NAME=cp1\nexport MD_TIME_NS=100\nexport MD_TIME_PS=100000.0\n' \
    > "$CP/project.resolved.conf"
: > "$PYMOL_LOG"
out="$(run_collect --color=never)"
rc=$?
assert_eq 0 "$rc" "collect changed duration exit"
assert_eq 1 "$(wc -l < "$PYMOL_LOG")" "changed duration rebuilds PSE"
assert_eq 10 "$(awk 'END{print $NF}' "$PYMOL_LOG")" "changed duration forwards 10"
assert_eq "frames=10" "$(head -1 "$WORK/results/pse/cp1.pse.meta")" "changed duration metadata"
printf 'export SYSTEM_NAME=cp1\nexport MD_TIME_NS=300\nexport MD_TIME_PS=300000.0\n' \
    > "$CP/project.resolved.conf"

rm -rf "$WORK/results/pse"
out="$(run_collect --color=never --no-pse)"
rc=$?
assert_eq 0 "$rc" "collect --no-pse exit"
assert_not_exists "$WORK/results/pse/cp1.pse"

rc=0
run_collect --color=never --no-pse --force-pse >/dev/null 2>&1 || rc=$?
assert_eq 2 "$rc" "collect conflicting PSE options exit"

out="$(run_collect --color=never --force-pse -- "$WORK/projects/cp1")"
rc=$?
assert_eq 0 "$rc" "collect --force-pse with -- exit"
assert_file_exists "$WORK/results/pse/cp1.pse"

FAKE_PYMOL_FAIL_MATCH=aligned_cp1
export FAKE_PYMOL_FAIL_MATCH
out="$(run_collect --color=never --force-pse)"
rc=$?
assert_eq 1 "$rc" "collect PSE failure exit"
assert_contains "$out" "PSE build failed for cp1" "collect PSE failure message"
unset FAKE_PYMOL_FAIL_MATCH

# Without PyMOL the run still succeeds and warns.
mkdir -p "$SANDBOX/nopymol"
out="$(COLLECT_PATH="$SANDBOX/nopymol:/usr/bin:/bin" run_collect --color=never --force-pse)"
rc=$?
assert_eq 0 "$rc" "collect without PyMOL exit"
assert_contains "$out" "PyMOL not found" "collect without PyMOL warning"

finish