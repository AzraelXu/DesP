#!/usr/bin/env python3
"""Post-PrepWizard QA for metal-His coordination and polar H-metal clashes.

Run inside Schrodinger Python:

    $SCHRODINGER/run python3 tools/validate_metal_his.py \
        --structure prepwizard-out.maegz \
        --metal-elements ZN --n-cutoff 3.0 --h-cutoff 2.0

Detection/geometry helpers are independent of the Schrodinger API so they can
be unit-tested with plain Python objects. Exit codes:
    0  = pass (prints METAL_QA_STATUS=PASS)
    10 = chemistry/geometry violations (prints METAL_QA_STATUS=VIOLATION)
    2  = unreadable/empty input or tool error (prints METAL_QA_STATUS=ERROR)
"""

import argparse
import math
import re
import sys
from collections import namedtuple

Atom = namedtuple(
    "Atom",
    "index element atomic_number x y z chain resname resnum inscode name",
)
Violation = namedtuple(
    "Violation",
    "model metal type residue atom distance source",
)

HIS_NAMES = {"HIS", "HID", "HIE", "HIP"}
WATER_NAMES = {"HOH", "WAT", "H2O", "SPC", "TIP", "TIP3", "TIP4", "T3P", "T4P"}
AA_RESIDUES = {
    "ALA", "ARG", "ASN", "ASP", "CYS", "CYX", "GLN", "GLU", "GLY",
    "HIS", "HID", "HIE", "HIP", "ILE", "LEU", "LYS", "MET", "PHE",
    "PRO", "SER", "THR", "TRP", "TYR", "VAL",
}
POLAR_ELEMENTS = {"N", "O", "S"}


def _element(value):
    return str(value or "").strip().upper()


def _res_key(atom):
    return (atom.chain, atom.resnum, atom.inscode)


def _res_label(atom):
    return "{} {}:{}{}".format(
        atom.resname or "?", atom.chain or "_", atom.resnum, atom.inscode or "")


def _metal_label(atom):
    return "{} {}:{}{}".format(
        _element(atom.element), atom.chain or "_", atom.resnum,
        atom.inscode or "")


def _atom_label(atom):
    name = atom.name or "#{}".format(atom.index)
    return "{}[{}]".format(name, atom.index)


def _is_hydrogen(atom):
    return atom.atomic_number == 1 or _element(atom.element) in ("H", "D", "T")


def _is_carbon(atom):
    return atom.atomic_number == 6 or _element(atom.element) == "C"


def _distance(atom_a, atom_b):
    dx = atom_a.x - atom_b.x
    dy = atom_a.y - atom_b.y
    dz = atom_a.z - atom_b.z
    return math.sqrt(dx * dx + dy * dy + dz * dz)


def _neighbors(model, atom_index):
    by_index = model["by_index"]
    result = []
    for other_index, order in model["neighbors"].get(atom_index, []):
        if order <= 0 or other_index not in by_index:
            continue
        result.append(by_index[other_index])
    return result


def _ring_nitrogens(model):
    """Return [(N atom, [H atoms bonded to N])] for His ring nitrogens."""
    atoms_by_residue = {}
    for atom in model["atoms"]:
        atoms_by_residue.setdefault(_res_key(atom), []).append(atom)

    ring = []
    for key in sorted(atoms_by_residue):
        residue_atoms = atoms_by_residue[key]
        if not residue_atoms:
            continue
        if _element(residue_atoms[0].resname) not in HIS_NAMES:
            continue
        for atom in residue_atoms:
            if atom.atomic_number != 7 and _element(atom.element) != "N":
                continue
            carbon_neighbors = []
            hydrogen_neighbors = []
            for neighbor in _neighbors(model, atom.index):
                if _res_key(neighbor) != key:
                    continue
                if _is_carbon(neighbor):
                    carbon_neighbors.append(neighbor)
                elif _is_hydrogen(neighbor):
                    hydrogen_neighbors.append(neighbor)
            if len(carbon_neighbors) >= 2:
                ring.append((atom, hydrogen_neighbors))
    return ring


def _classify_source(atom):
    resname = _element(atom.resname)
    if resname in HIS_NAMES:
        return "his"
    if resname in WATER_NAMES:
        return "water"
    if resname in AA_RESIDUES:
        return "protein"
    return "ligand"


def analyze_model(model, metal_elements, n_cutoff, h_cutoff):
    """Return (violations, stats) for one converted model."""
    metals = set(_element(symbol) for symbol in metal_elements if _element(symbol))
    metal_atoms = [a for a in model["atoms"] if _element(a.element) in metals]
    ring_nitrogens = _ring_nitrogens(model)

    violations = []
    coordinated_his = 0
    for metal in metal_atoms:
        metal_label = _metal_label(metal)
        for n_atom, h_atoms in ring_nitrogens:
            dist = _distance(metal, n_atom)
            if dist > n_cutoff:
                continue
            if h_atoms:
                violations.append(Violation(
                    model["index"], metal_label, "HIS_PROTONATED_COORDINATION",
                    _res_label(n_atom), _atom_label(n_atom), dist, "his"))
            else:
                coordinated_his += 1

        for atom in model["atoms"]:
            if not _is_hydrogen(atom):
                continue
            dist = _distance(metal, atom)
            if dist > h_cutoff:
                continue
            polar = []
            for neighbor in _neighbors(model, atom.index):
                if _is_hydrogen(neighbor):
                    continue
                if _element(neighbor.element) in POLAR_ELEMENTS:
                    polar.append(neighbor)
            if not polar:
                continue
            source = _classify_source(atom)
            bonded = ",".join(_atom_label(a) for a in polar)
            violations.append(Violation(
                model["index"], metal_label, "H_METAL_CLASH",
                _res_label(atom),
                "{} bonded_to={}".format(_atom_label(atom), bonded),
                dist, source))

    stats = {
        "metals": len(metal_atoms),
        "his_coordinations": coordinated_his,
        "violations": len(violations),
    }
    return violations, stats


def analyze_models(models, metal_elements, n_cutoff, h_cutoff):
    all_violations = []
    summaries = []
    for model in models:
        violations, stats = analyze_model(
            model, metal_elements, n_cutoff, h_cutoff)
        stats["index"] = model["index"]
        stats["title"] = model.get("title", "")
        summaries.append(stats)
        all_violations.extend(violations)
    return all_violations, summaries


def _model_from_structure(st, index):
    atoms = []
    by_index = {}
    for atom in st.atom:
        try:
            atomic_number = int(atom.atomic_number)
        except (TypeError, ValueError):
            atomic_number = 0
        if atomic_number <= 0:
            continue
        residue = atom.getResidue()
        element = _element(atom.element)
        converted = Atom(
            atom.index,
            element,
            atomic_number,
            float(atom.x),
            float(atom.y),
            float(atom.z),
            str(residue.chain or "").strip(),
            _element(residue.pdbres),
            int(residue.resnum),
            str(getattr(residue, "inscode", "") or "").strip(),
            str(getattr(atom, "name", "") or "").strip(),
        )
        atoms.append(converted)
        by_index[converted.index] = converted

    neighbors = {idx: [] for idx in by_index}
    for atom in st.atom:
        if atom.index not in by_index:
            continue
        seen = set()
        for bond in getattr(atom, "bond", []):
            try:
                atom1 = bond.atom1.index
                atom2 = bond.atom2.index
            except AttributeError:
                continue
            other = atom2 if atom1 == atom.index else atom1
            if other == atom.index or other not in by_index:
                continue
            try:
                order = float(getattr(bond, "order", 1))
            except (TypeError, ValueError):
                order = 1.0
            if order <= 0:
                continue
            key = (other, order)
            if key in seen:
                continue
            seen.add(key)
            neighbors[atom.index].append((other, order))

    return {
        "index": index,
        "title": str(getattr(st, "title", "") or ""),
        "atoms": atoms,
        "by_index": by_index,
        "neighbors": neighbors,
    }


def load_models(path):
    from schrodinger import structure

    reader = structure.StructureReader(path)
    models = []
    try:
        for st in reader:
            models.append(_model_from_structure(st, len(models) + 1))
    finally:
        close = getattr(reader, "close", None)
        if close is not None:
            try:
                close()
            except Exception:
                pass
    if not models:
        raise RuntimeError("no structures/CTs found in {}".format(path))
    return models


def parse_elements(raw):
    text = str(raw or "").strip()
    if not text:
        return ["ZN"]
    if text.startswith(",") or text.endswith(",") or ",," in text:
        raise ValueError("empty metal element entry in {!r}".format(raw))
    result = []
    seen = set()
    for part in text.split(","):
        part = part.strip()
        if not part or not re.match(r"^[A-Za-z]{1,2}$", part):
            raise ValueError("invalid metal element symbol: {!r}".format(part))
        upper = part.upper()
        if upper not in seen:
            seen.add(upper)
            result.append(upper)
    if not result:
        raise ValueError("no metal elements given")
    return result


def _ascii_safe(value):
    return "".join(
        char if 32 <= ord(char) < 127 else "?" for char in str(value))


def _format_violation(violation):
    return (
        "VIOLATION model={} metal={} type={} residue={} atom={} "
        "distance={:.2f} source={}"
    ).format(
        violation.model,
        _ascii_safe(violation.metal),
        violation.type,
        _ascii_safe(violation.residue),
        _ascii_safe(violation.atom),
        violation.distance,
        violation.source,
    )


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Check metal-His coordination and polar H-metal clashes.")
    parser.add_argument("--structure", required=True,
                        help="Prepared structure (mae/maegz/cms)")
    parser.add_argument("--metal-elements", default="ZN",
                        help="Comma-separated metal element symbols (default ZN)")
    parser.add_argument("--n-cutoff", type=float, default=3.0,
                        help="Metal-His ring N distance cutoff in Angstrom")
    parser.add_argument("--h-cutoff", type=float, default=2.0,
                        help="Polar H-metal clash distance cutoff in Angstrom")
    args = parser.parse_args(argv)

    try:
        metals = parse_elements(args.metal_elements)
        n_cutoff = float(args.n_cutoff)
        h_cutoff = float(args.h_cutoff)
        if not math.isfinite(n_cutoff) or n_cutoff <= 0:
            raise ValueError("--n-cutoff must be a positive finite number")
        if not math.isfinite(h_cutoff) or h_cutoff <= 0:
            raise ValueError("--h-cutoff must be a positive finite number")
        models = load_models(args.structure)
        violations, summaries = analyze_models(
            models, metals, n_cutoff, h_cutoff)
    except Exception as exc:
        print("METAL_QA_STATUS=ERROR")
        print("ERROR: {}".format(exc), file=sys.stderr)
        return 2

    if violations:
        print("METAL_QA_STATUS=VIOLATION")
    else:
        print("METAL_QA_STATUS=PASS")

    for summary in summaries:
        print(
            "MODEL {} title={} metals={} coordinated_his_n={} violations={}".format(
                summary["index"],
                _ascii_safe(summary.get("title", "")) or "-",
                summary["metals"],
                summary["his_coordinations"],
                summary["violations"],
            ))
    for violation in violations:
        print(_format_violation(violation))

    return 10 if violations else 0


if __name__ == "__main__":
    sys.exit(main())
