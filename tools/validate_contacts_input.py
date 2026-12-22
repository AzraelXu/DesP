#!/usr/bin/env python3
"""Validate that an analysis EAF can render the requested ligand contacts.

This runs with Schrodinger's Python. It checks the selections and contact
records in the EAF, and the CMS/trajectory files that the report command loads.
"""
from __future__ import print_function

import argparse
import json
import os
import sys

from schrodinger import structure
from schrodinger.application.desmond.packages import topo
from schrodinger.structutils import analyze
from schrodinger.utils import sea


def scalar_text(value):
    return str(getattr(value, "val", value))


def normalized_asl(value):
    return " ".join(scalar_text(value).split())


def record_result(path, data):
    with open(path, "w") as handle:
        json.dump(data, handle, sort_keys=True, indent=2)
        handle.write("\n")


def fail(message, report_path=None):
    if report_path:
        record_result(report_path, {"ok": False, "error": message})
    print(message, file=sys.stderr)
    return 1


def count_contact_frames(keyword):
    result_keys = [key for key in keyword.keys() if key.endswith("Result")]
    frames_with_contacts = set()
    for key in result_keys:
        rows = keyword[key]
        for index in range(len(rows)):
            row = rows[index]
            if len(row):
                frames_with_contacts.add(index)
    return len(frames_with_contacts)


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--eaf", required=True)
    parser.add_argument("--ligand-asl", default="")
    parser.add_argument("--receptor-asl", default="")
    parser.add_argument("--json-out", default="")
    args = parser.parse_args(argv)

    eaf = os.path.abspath(args.eaf)
    if not os.path.isfile(eaf) or os.path.getsize(eaf) == 0:
        return fail("analysis EAF is missing or empty: {}".format(eaf), args.json_out)
    try:
        cfg = sea.Map(open(eaf).read())
    except Exception as exc:
        return fail("cannot read analysis EAF: {}".format(exc), args.json_out)

    for key in ("LigandASL", "ProteinASL"):
        if key not in cfg or not normalized_asl(cfg[key]):
            return fail("EAF has no recorded {}; rerun analysis with explicit "
                        "ligand and receptor ASLs".format(key), args.json_out)
    ligand_asl = normalized_asl(cfg["LigandASL"])
    receptor_asl = normalized_asl(cfg["ProteinASL"])
    if args.ligand_asl and normalized_asl(args.ligand_asl) != ligand_asl:
        return fail("EAF ligand selection does not match the project config",
                    args.json_out)
    if args.receptor_asl and normalized_asl(args.receptor_asl) != receptor_asl:
        return fail("EAF receptor selection does not match the project config",
                    args.json_out)

    trajectory = scalar_text(cfg["Trajectory"]) if "Trajectory" in cfg else ""
    if not os.path.isabs(trajectory):
        trajectory = os.path.join(os.path.dirname(eaf), trajectory)
    trajectory = os.path.abspath(trajectory)
    if not os.path.isfile(trajectory):
        return fail("EAF trajectory CMS is missing: {}".format(trajectory),
                    args.json_out)
    try:
        cms_st = structure.StructureReader.read(trajectory)
        traj_path = topo.find_traj_path(cms_st, os.path.dirname(trajectory))
    except Exception as exc:
        return fail("cannot read the trajectory CMS referenced by the EAF: {}".format(exc),
                    args.json_out)
    if not traj_path:
        return fail("the EAF trajectory CMS has no readable trajectory: {}".format(
            trajectory), args.json_out)

    try:
        ligand_atoms = set(analyze.evaluate_asl(cms_st, ligand_asl))
        receptor_atoms = set(analyze.evaluate_asl(cms_st, receptor_asl))
    except Exception as exc:
        return fail("cannot evaluate EAF selections on its trajectory CMS: {}".format(
            exc), args.json_out)
    if not ligand_atoms:
        return fail("EAF ligand selection selects no atoms: {}".format(ligand_asl),
                    args.json_out)
    if not receptor_atoms:
        return fail("EAF receptor selection selects no atoms: {}".format(receptor_asl),
                    args.json_out)
    overlap = ligand_atoms & receptor_atoms
    if overlap:
        return fail("EAF ligand and receptor selections overlap in {} atom(s)".format(
            len(overlap)), args.json_out)

    contacts = None
    keywords = cfg["Keywords"] if "Keywords" in cfg else []
    for keyword in keywords:
        for name in keyword:
            if str(name) == "ProtLigInter":
                contacts = keyword[name]
                break
    if contacts is None:
        return fail("EAF contains no protein-ligand contact analysis; rerun analysis",
                    args.json_out)
    contact_frames = count_contact_frames(contacts)
    if contact_frames == 0:
        return fail("EAF contains no protein-ligand contacts for the recorded "
                    "selections", args.json_out)

    chains = sorted(set(cms_st.atom[index].chain for index in ligand_atoms))
    report = {
        "ok": True,
        "ligand_asl": ligand_asl,
        "receptor_asl": receptor_asl,
        "ligand_atom_count": len(ligand_atoms),
        "receptor_atom_count": len(receptor_atoms),
        "ligand_chains": chains,
        "contact_frames": contact_frames,
        "frame_count": int(scalar_text(cfg["TrajectoryNumFrames"]))
        if "TrajectoryNumFrames" in cfg else None,
        "trajectory_cms": trajectory,
        "trajectory": traj_path,
    }
    if args.json_out:
        record_result(args.json_out, report)
    print(json.dumps(report, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())