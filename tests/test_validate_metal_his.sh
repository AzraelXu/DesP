#!/bin/bash
# Metal/His QA tool: pure detection logic, exit codes, and empty-input handling.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

if ! command -v python3 >/dev/null 2>&1; then
    echo "SKIP: python3 not found" >&2
    exit 0
fi

out="$(python3 - "$REPO_ROOT" <<'PY' 2>&1
import importlib.util
import os
import subprocess
import sys
import tempfile

repo = sys.argv[1]
tool = os.path.join(repo, "tools", "validate_metal_his.py")
spec = importlib.util.spec_from_file_location("validate_metal_his", tool)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
Atom = mod.Atom


def atom(index, element, z, x, y, zc, resname="HIS", resnum=1,
         chain="A", inscode="", name=""):
    return Atom(index, element, z, x, y, zc, chain, resname, resnum,
                inscode, name)


def make_model(title, atoms, bonds, index=1):
    by_index = dict((a.index, a) for a in atoms)
    neighbors = dict((a.index, []) for a in atoms)
    for left, right, order in bonds:
        if order > 0:
            neighbors[left].append((right, order))
            neighbors[right].append((left, order))
    return {
        "index": index,
        "title": title,
        "atoms": atoms,
        "by_index": by_index,
        "neighbors": neighbors,
    }


def his_with_h(resname="HIP", n_x=2.44, h_distance_mode="bonded"):
    zn = atom(1, "ZN", 30, 0.0, 0.0, 0.0, resname="ZN", resnum=802)
    n = atom(2, "N", 7, n_x, 0.0, 0.0, resname=resname, resnum=377)
    c1 = atom(3, "C", 6, n_x - 1.2, 1.0, 0.0, resname=resname, resnum=377)
    c2 = atom(4, "C", 6, n_x + 1.2, 1.0, 0.0, resname=resname, resnum=377)
    atoms = [zn, n, c1, c2]
    bonds = [(n.index, c1.index, 1), (n.index, c2.index, 1)]
    if h_distance_mode == "bonded":
        h = atom(5, "H", 1, n_x, 1.01, 0.0, resname=resname, resnum=377)
        atoms.append(h)
        bonds.append((n.index, h.index, 1))
    return make_model("his", atoms, bonds)


# 1. pdc2-like HIP ring N with H coordinating Zn.
viol, stats = mod.analyze_model(
    his_with_h(), ["ZN"], 3.0, 2.0)
assert len(viol) == 1, viol
assert viol[0].type == "HIS_PROTONATED_COORDINATION", viol[0]
assert viol[0].source == "his", viol[0]
assert viol[0].metal == "ZN A:802", viol[0].metal
assert stats["metals"] == 1 and stats["his_coordinations"] == 0, stats

# 2. Neutral His coordinating through an N with no H is clean.
viol, stats = mod.analyze_model(
    his_with_h(resname="HIS", h_distance_mode="none"), ["ZN"], 3.0, 2.0)
assert viol == [], viol
assert stats["his_coordinations"] == 1, stats

# 3. Residue label alone does not decide protonation: HIP name, no H = clean.
viol, stats = mod.analyze_model(
    his_with_h(resname="HIP", h_distance_mode="none"), ["ZN"], 3.0, 2.0)
assert viol == [], viol
assert stats["his_coordinations"] == 1, stats

# 4. N-Zn cutoff boundary is inclusive at 3.00 A.
viol, _ = mod.analyze_model(
    his_with_h(n_x=3.00), ["ZN"], 3.0, 2.0)
assert len(viol) == 1, viol
viol, _ = mod.analyze_model(
    his_with_h(n_x=3.01), ["ZN"], 3.0, 2.0)
assert viol == [], viol

# 5. Zero-order bonds do not define a His ring nitrogen.
zn = atom(1, "ZN", 30, 0.0, 0.0, 0.0, resname="ZN", resnum=802)
n = atom(2, "N", 7, 2.0, 0.0, 0.0, resname="HIP", resnum=377)
c1 = atom(3, "C", 6, 2.0, 1.3, 0.0, resname="HIP", resnum=377)
c2 = atom(4, "C", 6, 3.2, 0.7, 0.0, resname="HIP", resnum=377)
h = atom(5, "H", 1, 2.0, 1.0, 0.0, resname="HIP", resnum=377)
m = make_model("zero", [zn, n, c1, c2, h],
               [(2, 3, 1), (2, 4, 0), (2, 5, 1)])
viol, _ = mod.analyze_model(m, ["ZN"], 3.0, 2.0)
assert viol == [], viol

# 6. Polar H-metal clash boundary 2.00 A (ligand) and 2.01 clean.
def ligand_h(h_x, resname="UNL"):
    zn = atom(1, "ZN", 30, 0.0, 0.0, 0.0, resname="ZN", resnum=802)
    o = atom(2, "O", 8, 2.8, 0.0, 0.0, resname=resname, resnum=0,
             chain="B")
    h = atom(3, "H", 1, h_x, 0.0, 0.0, resname=resname, resnum=0, chain="B")
    return make_model("lig", [zn, o, h], [(2, 3, 1)])

viol, _ = mod.analyze_model(ligand_h(2.00), ["ZN"], 3.0, 2.0)
assert len(viol) == 1 and viol[0].type == "H_METAL_CLASH", viol
assert viol[0].source == "ligand", viol[0]
viol, _ = mod.analyze_model(ligand_h(2.01), ["ZN"], 3.0, 2.0)
assert viol == [], viol
viol, _ = mod.analyze_model(ligand_h(1.90, resname="HOH"), ["ZN"], 3.0, 2.0)
assert len(viol) == 1 and viol[0].source == "water", viol

# 7. C-bound H near Zn (Pro C-H) is not a polar clash.
zn = atom(1, "ZN", 30, 0.0, 0.0, 0.0, resname="ZN", resnum=802)
pro_c = atom(2, "C", 6, 2.0, 0.0, 0.0, resname="PRO", resnum=388)
pro_h = atom(3, "H", 1, 2.59, 0.0, 0.0, resname="PRO", resnum=388)
m = make_model("pro", [zn, pro_c, pro_h], [(2, 3, 1)])
viol, _ = mod.analyze_model(m, ["ZN"], 3.0, 2.0)
assert viol == [], viol

# 8. Multi-model analysis reports the offending model and passes clean ones.
good = his_with_h(h_distance_mode="none")
bad = his_with_h(resname="HIP")
bad["index"] = 2
viol, summaries = mod.analyze_models([good, bad], ["ZN"], 3.0, 2.0)
assert len(viol) == 1 and viol[0].model == 2, viol
assert [s["index"] for s in summaries] == [1, 2], summaries

# 9. No Zn in structure = clean pass.
viol, stats = mod.analyze_model(good, ["FE"], 3.0, 2.0)
assert viol == [] and stats["metals"] == 0, (viol, stats)

# 10. CLI with a fake schrodinger package: pass, violation, and empty input.
tmp = tempfile.mkdtemp(prefix="metal_qa_")
pkg = os.path.join(tmp, "schrodinger")
os.makedirs(pkg)
with open(os.path.join(pkg, "__init__.py"), "w") as handle:
    handle.write("")
with open(os.path.join(pkg, "structure.py"), "w") as handle:
    handle.write('''
import os

class _Residue(object):
    def __init__(self, resname, chain="A", resnum=1):
        self.pdbres = resname
        self.chain = chain
        self.resnum = resnum
        self.inscode = ""

class _Atom(object):
    def __init__(self, index, element, atomic_number, xyz, residue):
        self.index = index
        self.element = element
        self.atomic_number = atomic_number
        self.x, self.y, self.z = xyz
        self.name = ""
        self.bond = []
        self._residue = residue
    def getResidue(self):
        return self._residue

class _Bond(object):
    def __init__(self, a, b):
        self.atom1 = a
        self.atom2 = b
        self.order = 1

class _Structure(object):
    def __init__(self, title, atoms):
        self.title = title
        self.atom = atoms
    def set_edges(self, edges):
        for left, right in edges:
            bond = _Bond(left, right)
            left.bond.append(bond)
            right.bond.append(bond)

class StructureReader(object):
    def __init__(self, path):
        self.path = path
        self.items = self._build(path)
    def __iter__(self):
        return iter(self.items)
    def close(self):
        pass
    def _build(self, path):
        mode = os.environ.get("FAKE_METAL_MODEL", "good")
        if mode == "empty":
            return []
        zn = _Atom(1, "Zn", 30, (0.0, 0.0, 0.0),
                   _Residue("ZN", "A", 802))
        n = _Atom(2, "N", 7, (2.44, 0.0, 0.0),
                  _Residue("HIP", "A", 377))
        c1 = _Atom(3, "C", 6, (1.2, 1.0, 0.0),
                   _Residue("HIP", "A", 377))
        c2 = _Atom(4, "C", 6, (3.6, 1.0, 0.0),
                   _Residue("HIP", "A", 377))
        atoms = [zn, n, c1, c2]
        edges = [(n, c1), (n, c2)]
        if mode == "bad":
            h = _Atom(5, "H", 1, (2.44, 1.01, 0.0),
                      _Residue("HIP", "A", 377))
            atoms.append(h)
            edges.append((n, h))
        st = _Structure(mode, atoms)
        st.set_edges(edges)
        return [st]
''')
env = dict(os.environ)
env["PYTHONPATH"] = tmp + os.pathsep + env.get("PYTHONPATH", "")


def run_cli(mode):
    env["FAKE_METAL_MODEL"] = mode
    proc = subprocess.Popen(
        [sys.executable, tool, "--structure", "fake.mae",
         "--metal-elements", "ZN", "--n-cutoff", "3.0", "--h-cutoff", "2.0"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
    stdout, stderr = proc.communicate()
    return proc.returncode, stdout.decode("utf-8", "replace"), stderr.decode("utf-8", "replace")


rc, stdout, _ = run_cli("good")
assert rc == 0 and "METAL_QA_STATUS=PASS" in stdout, (rc, stdout)
rc, stdout, _ = run_cli("bad")
assert rc == 10 and "METAL_QA_STATUS=VIOLATION" in stdout, (rc, stdout)
assert "HIS_PROTONATED_COORDINATION" in stdout, stdout
rc, stdout, _ = run_cli("empty")
assert rc == 2 and "METAL_QA_STATUS=ERROR" in stdout, (rc, stdout)

print("ok")
PY
)"
assert_eq 0 "$?" "metal/His validator unit cases"
assert_contains "$out" "ok" "metal/His validator completed"

finish
