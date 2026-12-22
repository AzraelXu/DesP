#!/usr/bin/env python3
"""Build a parameterized Desmond start CMS from a production trajectory end."""
from __future__ import print_function

import argparse
import json
import os
import sys

from schrodinger.application.desmond import constants
from schrodinger.application.desmond.packages import topo
from schrodinger.application.desmond.packages import traj


VELOCITY_NAMES = set(constants.VELOCITY_PROPERTIES)
VELOCITY_NAMES.update(("r_desmond_vx", "r_desmond_vy", "r_desmond_vz"))


class FinalFrame(object):
    """Expose only the final coordinates and box to the CMS updater.

    The source trajectory may contain optional velocities. A coordinate
    continuation must not pass those old velocities into the new segment.
    """

    def __init__(self, frame):
        self._pos = frame.pos()
        self._box = frame.box
        self._nactive = frame.nactive
        self._natoms = frame.natoms

    def pos(self):
        return self._pos

    @property
    def box(self):
        return self._box

    @property
    def nactive(self):
        return self._nactive

    @property
    def natoms(self):
        return self._natoms

    def vel(self):
        return None


def clear_velocities(cms_model):
    structures = [cms_model, cms_model._raw_fsys_ct] + list(cms_model.comp_ct)
    removed = 0
    for structure in structures:
        for atom in structure.atom:
            for name in list(atom.property.keys()):
                if name in VELOCITY_NAMES or (name.startswith("r_desmond_")
                                               and name.endswith(("vx", "vy", "vz"))):
                    try:
                        del atom.property[name]
                        removed += 1
                    except (KeyError, TypeError):
                        pass
    return removed


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--template", required=True)
    parser.add_argument("--trjdir", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--report", required=True)
    args = parser.parse_args(argv)

    source_msys, cms_model = topo.read_cms(args.template)
    restraints = cms_model.get_restrain()
    used_restraints = [index for index, group in enumerate(restraints) if len(group)]
    if used_restraints:
        print("template carries position restraints (groups {}); cannot map "
              "their reference coordinates safely".format(used_restraints),
              file=sys.stderr)
        return 1

    frames = traj.read_traj(args.trjdir)
    if len(frames) == 0:
        print("production trajectory has no frames: {}".format(args.trjdir),
              file=sys.stderr)
        return 1
    last_index = len(frames) - 1
    frame = frames[last_index]
    inconsistent = topo.check_consistency(cms_model, frame)
    if inconsistent:
        print("trajectory and input CMS do not match: {}".format(inconsistent),
              file=sys.stderr)
        return 1

    source = FinalFrame(frame)
    # Updating a zero-velocity frame first prevents any old FFIO pseudo-atom
    # velocity from surviving; atom velocity properties are removed below.
    zero = frame.pos() * 0.0

    class ZeroVelocityFinal(FinalFrame):
        def vel(self):
            return zero

    topo.update_cms(cms_model, ZeroVelocityFinal(frame), update_pseudoatoms=True)
    removed = clear_velocities(cms_model)

    output = os.path.abspath(args.output)
    parent = os.path.dirname(output)
    if not os.path.isdir(parent):
        os.makedirs(parent)
    tmp = "{}.tmp.{}".format(output, os.getpid())
    try:
        cms_model.write(tmp)
        check_msys, check_cms = topo.read_cms(tmp)
        if (check_msys.natoms != source_msys.natoms
                or check_cms.atom_total != cms_model.atom_total):
            raise RuntimeError("written CMS changed the atom count")
        os.replace(tmp, output)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)

    report = {
        "template": os.path.abspath(args.template),
        "trajectory": os.path.abspath(args.trjdir),
        "atom_count": cms_model.atom_total,
        "frame_index": last_index,
        "frame_time_ps": float(frame.time),
        "box": [float(value) for value in list(frame.box.flatten())],
        "velocity_properties_removed": removed,
        "restraints": 0,
    }
    report_path = os.path.abspath(args.report)
    report_tmp = "{}.tmp.{}".format(report_path, os.getpid())
    with open(report_tmp, "w") as handle:
        json.dump(report, handle, sort_keys=True, indent=2)
        handle.write("\n")
    os.replace(report_tmp, report_path)
    print(json.dumps(report, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())