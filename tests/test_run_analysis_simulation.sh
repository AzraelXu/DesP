#!/bin/bash
# Large-ligand retry wrapper around Schrodinger's analyze_simulation.py.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

PY="$SANDBOX/py"
FAKE_SCHR="$SANDBOX/fake_schrodinger"
mkdir -p "$PY/schrodinger/application/desmond/packages" \
    "$PY/schrodinger/structutils" "$FAKE_SCHR/internal/bin"

for init in schrodinger/__init__.py schrodinger/application/__init__.py \
        schrodinger/application/desmond/__init__.py \
        schrodinger/application/desmond/packages/__init__.py \
        schrodinger/structutils/__init__.py; do
    : > "$PY/$init"
done

cat > "$PY/schrodinger/application/desmond/constants.py" <<'EOF'
ORIGINAL_INDEX = 0
EOF

cat > "$PY/schrodinger/structutils/createfragments.py" <<'EOF'
CALLS = []


class FragmentCreator(object):
    def __init__(self, atoms=None, bonds=None, carbon_hetero=None, maxatoms=0,
                 removedup=None, murcko=None, recap=None, complete=None,
                 add_h=None, verbose=None):
        self.maxatoms = maxatoms
        CALLS.append(maxatoms)

    def fragmentStructureForEA(self, lig_ct):
        if len(lig_ct.atom) > self.maxatoms:
            raise RuntimeError(
                "Skipping ligand %s because it has more than %d atoms."
                % (lig_ct.title, self.maxatoms))
        return [lig_ct]
EOF

cat > "$PY/schrodinger/application/desmond/packages/analysis.py" <<'EOF'
from schrodinger.structutils import createfragments


class Atom(object):
    def __init__(self, index):
        self.property = {0: index}


class Ligand(object):
    def __init__(self, count, title=""):
        self.title = title
        self.atom = [Atom(i) for i in range(count)]


def get_ligand_fragments(lig_ct):
    if lig_ct.title == "boom":
        raise RuntimeError("boom")
    creator = createfragments.FragmentCreator(
        atoms=2, bonds=100, carbon_hetero=True, maxatoms=350,
        removedup=False, murcko=False, recap=True, complete=False,
        add_h=False, verbose=False)
    fragments = creator.fragmentStructureForEA(lig_ct) or [lig_ct]
    return [[a.property[0] for a in frag.atom] for frag in fragments]
EOF

cat > "$FAKE_SCHR/internal/bin/analyze_simulation.py" <<'EOF'
import os
import sys

from schrodinger.application.desmond.packages import analysis
from schrodinger.structutils import createfragments


def main(argv=None):
    args = list(sys.argv[1:] if argv is None else argv)
    print("ARGV=" + " ".join(args))
    count = int(os.environ.get("STUB_LIGAND_ATOMS", "10"))
    title = os.environ.get("STUB_LIGAND_TITLE", "")
    ligand = analysis.Ligand(count, title)
    try:
        fragments = analysis.get_ligand_fragments(ligand)
    except RuntimeError as exc:
        print("ERROR: %s" % exc)
        return 1
    print("AIDS=%d" % sum(len(frag) for frag in fragments))
    print("MAXATOMS=" + ",".join(str(x) for x in createfragments.CALLS))
    return 0


if __name__ == "__main__":
    sys.exit(main())
EOF

WRAPPER="$REPO_ROOT/tools/run_analysis_simulation.py"
ARGS=(cms trj out.eaf in.eaf -NOJOBID)

out="$(env SCHRODINGER="$FAKE_SCHR" PYTHONPATH="$PY" STUB_LIGAND_ATOMS=10 \
    python3 "$WRAPPER" "${ARGS[@]}" 2>&1)"
assert_eq 0 "$?" "small ligand run succeeds"
assert_contains "$out" "ARGV=cms trj out.eaf in.eaf -NOJOBID" \
    "arguments are forwarded verbatim"
assert_contains "$out" "AIDS=10" "small ligand keeps original fragments"
assert_contains "$out" "MAXATOMS=350" "small ligand uses the original limit"
assert_not_contains "$out" "retrying fragmentation" "small ligand does not retry"

out="$(env SCHRODINGER="$FAKE_SCHR" PYTHONPATH="$PY" STUB_LIGAND_ATOMS=369 \
    python3 "$WRAPPER" "${ARGS[@]}" 2>&1)"
assert_eq 0 "$?" "369-atom ligand run succeeds"
assert_contains "$out" "retrying fragmentation with maxatoms=369" \
    "large ligand retries with a ligand-sized limit"
assert_contains "$out" "AIDS=369" "large ligand keeps all atoms"
assert_contains "$out" "MAXATOMS=350,369" "only the fallback raises the limit"

out="$(env SCHRODINGER="$FAKE_SCHR" PYTHONPATH="$PY" STUB_LIGAND_ATOMS=1001 \
    python3 "$WRAPPER" "${ARGS[@]}" 2>&1)"
assert_eq 1 "$?" "above the safety limit fails"
assert_contains "$out" "above the pipeline limit of 1000" \
    "safety-limit failure names the limit"
assert_contains "$out" "LIGAND_ASL" "safety-limit failure points at the ASL"
assert_not_contains "$out" "MAXATOMS=" "no fragments are produced above the limit"

out="$(env SCHRODINGER="$FAKE_SCHR" PYTHONPATH="$PY" STUB_LIGAND_ATOMS=10 \
    STUB_LIGAND_TITLE=boom python3 "$WRAPPER" "${ARGS[@]}" 2>&1)"
assert_eq 1 "$?" "unrelated RuntimeError is not swallowed"
assert_contains "$out" "ERROR: boom" "unrelated RuntimeError is re-raised"
assert_not_contains "$out" "retrying fragmentation" \
    "unrelated RuntimeError is not retried"

out="$(env -u SCHRODINGER PYTHONPATH="$PY" python3 "$WRAPPER" "${ARGS[@]}" 2>&1)"
assert_eq 2 "$?" "missing SCHRODINGER is reported"
assert_contains "$out" "SCHRODINGER is not set" "missing SCHRODINGER is explained"

mkdir -p "$SANDBOX/empty_schrodinger/internal/bin"
out="$(env SCHRODINGER="$SANDBOX/empty_schrodinger" PYTHONPATH="$PY" \
    python3 "$WRAPPER" "${ARGS[@]}" 2>&1)"
assert_eq 2 "$?" "missing analyze_simulation.py is reported"
assert_contains "$out" "cannot find Schrodinger analyze_simulation.py" \
    "missing analyze_simulation.py is explained"

finish
