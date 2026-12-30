#!/bin/bash
# Contact-diagram validation, publication, and collection isolation.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

make_pair() {
    local dir="$1" prefix="${2:-P-}"
    mkdir -p "$dir"
    python3 - "$dir/${prefix}LP-Contacts_2d-Summary.png" <<'PY'
import struct, sys, zlib
w = h = 120
raw = bytearray()
for y in range(h):
    raw.append(0)
    for x in range(w):
        raw.extend((220, 30, 30) if (x == 2 and y == 2) else (255, 255, 255))
raw = bytes(raw)
def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xffffffff)
data = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
open(sys.argv[1], "wb").write(data)
PY
    cat > "$dir/${prefix}LP-Contacts_2d-Summary.svg" <<'SVG'
<svg xmlns="http://www.w3.org/2000/svg"><text>Ligand contacts</text>
<path d="M0 0L10 10"/><path d="M1 1L9 9"/><path d="M2 2L8 8"/>
<path d="M3 3L7 7"/><path d="M4 4L6 6"/></svg>
SVG
}

PROJECT="$SANDBOX/root/projects/P"
mkdir -p "$PROJECT/analysis/rmsd"
printf 'eaf-v1\n' > "$PROJECT/analysis/rmsd/P-out.eaf"
make_pair "$SANDBOX/outputs" "job-P-"

out="$(python3 "$REPO_ROOT/tools/contact_diagrams.py" publish \
    --project "$PROJECT" --system P \
    --eaf "$PROJECT/analysis/rmsd/P-out.eaf" \
    --work-dir "$SANDBOX/outputs" 2>&1)"
assert_eq 0 "$?" "publish valid pair"
assert_contains "$out" "published" "publish reports success"
assert_eq "job-P-LP-Contacts_2d-Summary.png" \
    "$(readlink -f "$PROJECT/results/contacts/job-P-LP-Contacts_2d-Summary.png" | xargs basename)" \
    "original file name is preserved"
python3 "$REPO_ROOT/tools/contact_diagrams.py" check \
    --project "$PROJECT" --system P >/dev/null 2>&1
assert_eq 0 "$?" "check accepts published pair"

# An EAF change invalidates the pair without touching the old version.
printf 'eaf-v2\n' > "$PROJECT/analysis/rmsd/P-out.eaf"
python3 "$REPO_ROOT/tools/contact_diagrams.py" check \
    --project "$PROJECT" --system P >/dev/null 2>&1
assert_eq 1 "$?" "check rejects stale EAF"

make_pair "$SANDBOX/multiple" P-
cp "$SANDBOX/multiple/P-LP-Contacts_2d-Summary.png" \
   "$SANDBOX/multiple/P-copy-LP-Contacts_2d-Summary.png"
python3 "$REPO_ROOT/tools/contact_diagrams.py" publish \
    --project "$PROJECT" --system P \
    --eaf "$PROJECT/analysis/rmsd/P-out.eaf" \
    --work-dir "$SANDBOX/multiple" >/dev/null 2>&1
assert_eq 1 "$?" "ambiguous suffix matches are rejected"

# A failed generation records failure and withdraws the project publication.
printf 'eaf-failed\n' > "$PROJECT/analysis/rmsd/P-out.eaf"
FAIL_SCHR="$SANDBOX/fail-schrodinger"
mkdir -p "$FAIL_SCHR"
cat > "$FAIL_SCHR/run" <<'RUN'
#!/bin/bash
if [[ "$2" == *validate_contacts_input.py ]]; then
    while (( $# )); do
        if [[ "$1" == "--json-out" ]]; then
            printf '{"ok": true, "contact_frames": 1}\n' > "$2"
            exit 0
        fi
        shift
    done
    exit 0
fi
if [[ "$1" == "event_analysis.py" ]]; then
    printf '%s\n' "${SCHRODINGER_TMPDIR:-}" > "$REPORT_TMP_LOG"
    exit 7
fi
exec "$@"
RUN
chmod +x "$FAIL_SCHR/run"
cat > "$PROJECT/project.resolved.conf" <<CONF
SYSTEM_NAME="P"
SCH_WORK_ROOT="$SANDBOX/root"
SCHRODINGER="$FAIL_SCHR"
MD_TIME_PS=300000
MD_SEED=1
PROJECT_DIR="$PROJECT"
LIGAND_ASL="chain B"
RECEPTOR_ASL="chain A"
CONF
REPORT_TMP_LOG="$SANDBOX/report_tmpdir.log"
REPORT_TMP_LOG="$REPORT_TMP_LOG" \
    bash "$REPO_ROOT/scripts/stages/55_contacts.sh" "$PROJECT" >/dev/null 2>&1
assert_eq 1 "$?" "generation failure is reported by the stage"
grep -Eq "/analysis/contacts/run\.[A-Za-z0-9]+/tmp$" "$REPORT_TMP_LOG"
assert_eq 0 "$?" "event_analysis uses a per-run SCHRODINGER_TMPDIR"
assert_contains "$(cat "$PROJECT/analysis/contacts/state.json")" '"status": "failed"' \
    "failed state is recorded"
[[ ! -e "$PROJECT/results/contacts" ]]
assert_eq 0 "$?" "failed generation withdraws the old project pair"

# Collection is independent of MM-GBSA and withdraws a stale pair.
printf 'eaf-v1\n' > "$PROJECT/analysis/rmsd/P-out.eaf"
rm -rf "$PROJECT/results/contacts"
python3 "$REPO_ROOT/tools/contact_diagrams.py" publish \
    --project "$PROJECT" --system P \
    --eaf "$PROJECT/analysis/rmsd/P-out.eaf" \
    --work-dir "$SANDBOX/outputs" >/dev/null 2>&1
assert_eq 0 "$?" "republish for the restored EAF"
python3 "$REPO_ROOT/tools/contact_diagrams.py" check \
    --project "$PROJECT" --system P >/dev/null 2>&1
assert_eq 0 "$?" "restored EAF has a current pair"
mkdir -p "$PROJECT/results"
printf '{"mean": -42.0, "sem": 0.5, "n": 10, "csv": ""}\n' \
    > "$PROJECT/results/mmgbsa_summary.json"
printf 'SYSTEM_NAME="P"\n' > "$PROJECT/project.resolved.conf"
printf 'SCH_WORK_ROOT="%s"\n' "$SANDBOX/root" > "$SANDBOX/root/.desmond_work_root"
FAKE="$SANDBOX/fake-schrodinger"
mkdir -p "$FAKE"
printf '#!/bin/bash\nexec "$@"\n' > "$FAKE/run"
chmod +x "$FAKE/run"

run_collect() {
    env -i PATH="$SANDBOX/bin:/usr/bin:/bin" HOME="$SANDBOX/home" USER=testuser \
        LC_ALL=C TZ=UTC SCH_WORK_ROOT="$SANDBOX/root" SCHRODINGER="$FAKE" \
        SCH_SCRATCH_DIR="$SANDBOX/scratch" \
        bash "$REPO_ROOT/scripts/collect_results.sh" --no-pse --color=never 2>&1
}

out="$(run_collect)"
assert_eq 0 "$?" "collect with contacts exits cleanly"
[[ -f "$SANDBOX/root/results/contacts/P/job-P-LP-Contacts_2d-Summary.png" ]]
assert_eq 0 "$?" "contact pair collected"
assert_contains "$(cat "$SANDBOX/root/results/mmgbsa_summary.md")" "| P |" \
    "MM-GBSA still collected"

printf 'eaf-v3\n' > "$PROJECT/analysis/rmsd/P-out.eaf"
out="$(run_collect)"
assert_eq 0 "$?" "collect with stale contacts exits cleanly"
assert_contains "$out" "WARN: contacts P: analysis EAF changed" \
    "stale contact pair is reported"
[[ ! -e "$SANDBOX/root/results/contacts/P" ]]
assert_eq 0 "$?" "stale contact result is withdrawn"
assert_contains "$(cat "$SANDBOX/root/results/mmgbsa_summary.md")" "| P |" \
    "other results survive stale contacts"

summary_text="$(cat "$SANDBOX/root/results/mmgbsa_summary.md")"
run_collect >/dev/null
assert_eq "$summary_text" "$(cat "$SANDBOX/root/results/mmgbsa_summary.md")" \
    "collection without contacts remains idempotent"

finish