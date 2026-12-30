#!/usr/bin/env python3
"""Run Schrodinger's analyze_simulation.py with large-ligand support.

Schrodinger 2021-2 refuses ligands with more than 350 atoms when the
protein-ligand interaction analyzer fragments the ligand
(analysis.get_ligand_fragments -> FragmentCreator(maxatoms=350)).  It then
replaces ProtLigInter with a null analyzer, so the EAF has no contact results
and event_analysis cannot draw the LP-Contacts diagrams.  Keep the original
behavior for ligands the installed Schrodinger accepts and retry the
fragmentation with a ligand-sized limit when that specific guard fires.
"""
from __future__ import print_function

import os
import runpy
import sys

DEFAULT_MAX_LIGAND_ATOMS = 350
MAX_LIGAND_ATOMS = 1000


def _fragment_ligand(lig_ct, maxatoms):
    """Return ligand fragment atom indices (body of the 2021-2 helper)."""
    from schrodinger.application.desmond import constants
    from schrodinger.structutils import createfragments

    creator = createfragments.FragmentCreator(
        atoms=2,
        bonds=100,
        carbon_hetero=True,
        maxatoms=maxatoms,
        removedup=False,
        murcko=False,
        recap=True,
        complete=False,
        add_h=False,
        verbose=False)
    fragments = creator.fragmentStructureForEA(lig_ct) or [lig_ct]
    return [[a.property[constants.ORIGINAL_INDEX] for a in frag.atom]
            for frag in fragments]


def _patched_get_ligand_fragments(original):
    def get_ligand_fragments(lig_ct):
        try:
            return original(lig_ct)
        except RuntimeError as exc:
            text = str(exc)
            if "Skipping ligand" not in text or "more than" not in text:
                raise
            count = len(lig_ct.atom)
            if count > MAX_LIGAND_ATOMS:
                raise RuntimeError(
                    "ligand has {} atoms, above the pipeline limit of {}; "
                    "check LIGAND_ASL".format(count, MAX_LIGAND_ATOMS))
            limit = max(DEFAULT_MAX_LIGAND_ATOMS, count)
            print("run_analysis_simulation: ligand has {} atoms; retrying "
                  "fragmentation with maxatoms={}".format(count, limit),
                  file=sys.stderr)
            return _fragment_ligand(lig_ct, limit)
    get_ligand_fragments.__wrapped__ = original
    return get_ligand_fragments


def _patch_analysis(analysis):
    original = analysis.get_ligand_fragments
    if getattr(original, "_pipeline_large_ligand", False):
        return
    patched = _patched_get_ligand_fragments(original)
    patched._pipeline_large_ligand = True
    analysis.get_ligand_fragments = patched


def main(argv=None):
    args = list(sys.argv[1:] if argv is None else argv)
    root = os.environ.get("SCHRODINGER", "")
    if not root:
        print("run_analysis_simulation.py: SCHRODINGER is not set",
              file=sys.stderr)
        return 2
    script = os.path.join(root, "internal", "bin", "analyze_simulation.py")
    if not os.path.isfile(script):
        print("run_analysis_simulation.py: cannot find Schrodinger "
              "analyze_simulation.py: {}".format(script), file=sys.stderr)
        return 2

    from schrodinger.application.desmond.packages import analysis

    _patch_analysis(analysis)
    sys.argv = [script] + args
    runpy.run_path(script, run_name="__main__")
    return 0


if __name__ == "__main__":
    sys.exit(main())
