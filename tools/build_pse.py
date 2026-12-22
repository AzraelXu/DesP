#!/usr/bin/env python3
"""Build a PyMOL session from an aligned Desmond CMS and DTR trajectory.

This script is executed by PyMOL itself, not by the pipeline Python:

    pymol -cq -d '<driver>' -- tools/build_pse.py CMS TRJ_DIR OUT_PSE [FRAMES]

The driver in scripts/lib/pse.sh forwards the paths through sys.argv. FRAMES
is optional: when positive and smaller than the number of loaded trajectory
states, the session keeps exactly FRAMES states sampled evenly across the
trajectory (both endpoints included when FRAMES >= 2). Zero or omitted keeps
every state. PyMOL exits 0 even when Python raises, so the caller only trusts
the final "PSE_OK states=N atoms=M" line together with a non-empty output
file.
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


def sampled_state_indices(loaded: int, frames: int) -> List[int]:
    """Return the 1-based states to keep, or an empty list to keep all.

    The selection is evenly spaced and includes both endpoints when at least
    two frames are requested. Integer arithmetic keeps the result independent
    of floating-point rounding.
    """
    if frames <= 0 or frames >= loaded:
        return []
    if frames == 1:
        return [1]
    last = loaded - 1
    denominator = frames - 1
    indices = [
        1 + (2 * i * last + denominator) // (2 * denominator)
        for i in range(frames)
    ]
    if (len(indices) != frames or indices[0] != 1 or indices[-1] != loaded
            or any(a >= b for a, b in zip(indices, indices[1:]))):
        raise ValueError("invalid state sampling: {}".format(indices))
    return indices


def resample_object(obj: str, indices: List[int]) -> int:
    """Replace obj with a new object holding only the requested states."""
    sampled = "{}_sampled".format(obj)
    for position, source_state in enumerate(indices):
        target_state = 1 if position == 0 else -1
        cmd.create(sampled, obj, source_state=source_state,
                   target_state=target_state)
    cmd.delete(obj)
    cmd.set_name(sampled, obj)
    return int(cmd.count_states(obj))


def build_session(cms: str, trj_dir: str, out_pse: str,
                  frames: int = 0) -> None:
    """Load the aligned structure and trajectory and save a PSE session."""
    validate_inputs(cms, trj_dir, out_pse)
    obj = "complex"
    atoms = 0
    try:
        cmd.load(cms, obj)
        # PyMOL does not auto-detect a DTR directory; the format is required.
        cmd.load_traj(trj_dir, obj, format="dtr")
        loaded_states = int(cmd.count_states(obj))
        atoms = int(cmd.count_atoms(obj))
        if atoms <= 0 or loaded_states < 2:
            fail("trajectory did not load (states={}, atoms={})".format(
                loaded_states, atoms))

        indices = sampled_state_indices(loaded_states, frames)
        if indices:
            states = resample_object(obj, indices)
        else:
            states = loaded_states
        expected = min(frames, loaded_states) if frames > 0 else loaded_states
        if states != expected:
            fail("state sampling failed (states={}, expected={})".format(
                states, expected))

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


def parse_frames(argv: List[str]) -> int:
    """Parse the optional FRAMES argument; 0 or omitted means no sampling."""
    if len(argv) not in (3, 4):
        fail("usage: build_pse.py CMS TRJ_DIR OUT_PSE [FRAMES]", 2)
    if len(argv) == 3:
        return 0
    try:
        frames = int(argv[3])
    except ValueError:
        fail("invalid frame count: {!r}".format(argv[3]), 2)
    if frames < 0:
        fail("frame count must not be negative: {}".format(frames), 2)
    return frames


def main(argv: List[str]) -> None:
    frames = parse_frames(argv)
    build_session(argv[0], argv[1], argv[2], frames)


if __name__ == "__main__":
    main(sys.argv[1:])
