#!/usr/bin/env python3
"""Build a PyMOL session from an aligned Desmond CMS and DTR trajectory.

This script is executed by PyMOL itself, not by the pipeline Python:

    pymol -cq -d '<driver>' -- tools/build_pse.py CMS TRJ_DIR OUT_PSE

The driver in scripts/lib/pse.sh forwards the three paths through sys.argv.
PyMOL exits 0 even when Python raises, so the caller only trusts the final
"PSE_OK states=N atoms=M" line together with a non-empty output file.
"""

import os
import sys
from typing import List

try:
    from pymol import cmd
except ImportError as exc:  # only when accidentally run outside PyMOL
    print("PSE_ERROR: cannot import pymol: {}".format(exc),
          file=sys.stderr, flush=True)
    sys.stdout.flush()
    os._exit(2)


def fail(message: str, code: int = 1) -> None:
    """Report an error and terminate without PyMOL swallowing the status."""
    print("PSE_ERROR: {}".format(message), file=sys.stderr, flush=True)
    sys.stdout.flush()
    sys.stderr.flush()
    os._exit(code)


def validate_inputs(cms: str, trj_dir: str, out_pse: str) -> None:
    """Validate the aligned CMS, DTR directory, and output directory."""
    if not os.path.isfile(cms) or os.path.getsize(cms) == 0:
        fail("CMS not found or empty: {}".format(cms))
    if not os.path.isdir(trj_dir):
        fail("trajectory directory not found: {}".format(trj_dir))
    if not os.path.isfile(os.path.join(trj_dir, "metadata")):
        fail("not a Desmond DTR directory (metadata missing): {}".format(trj_dir))
    out_dir = os.path.dirname(os.path.abspath(out_pse))
    if not os.path.isdir(out_dir):
        fail("output directory not found: {}".format(out_dir))


def build_session(cms: str, trj_dir: str, out_pse: str) -> None:
    """Load the aligned structure and trajectory and save a PSE session."""
    validate_inputs(cms, trj_dir, out_pse)
    obj = "complex"
    states = 0
    atoms = 0
    try:
        cmd.load(cms, obj)
        # PyMOL does not auto-detect a DTR directory; the format is required.
        cmd.load_traj(trj_dir, obj, format="dtr")
        states = int(cmd.count_states(obj))
        atoms = int(cmd.count_atoms(obj))
        if atoms <= 0 or states < 2:
            fail("trajectory did not load (states={}, atoms={})".format(
                states, atoms))

        # Cosmetic settings are best effort; never fail a valid session for them.
        try:
            cmd.bg_color("white")
            cmd.set("ray_opaque_background", 0)
            cmd.set("movie_loop", 1)
            cmd.frame(1)
            cmd.orient(obj)
        except Exception:
            pass

        cmd.save(out_pse, format="pse")
    except SystemExit:
        raise
    except Exception as exc:
        fail("failed to build session: {}".format(exc))

    if not os.path.isfile(out_pse) or os.path.getsize(out_pse) == 0:
        fail("PyMOL did not write a non-empty session: {}".format(out_pse))

    print("PSE_OK states={} atoms={}".format(states, atoms), flush=True)


def main(argv: List[str]) -> None:
    if len(argv) != 3:
        fail("usage: build_pse.py CMS TRJ_DIR OUT_PSE", 2)
    build_session(argv[0], argv[1], argv[2])


if __name__ == "__main__":
    main(sys.argv[1:])
