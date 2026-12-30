#!/bin/bash
# Contact result counting and diagnostics from EAF keyword maps.
set -uo pipefail
source "$(dirname "$0")/lib/testlib.sh"
new_sandbox

out="$(python3 - "$REPO_ROOT/scripts/lib" <<'PY' 2>&1
import sys

sys.path.insert(0, sys.argv[1])
import contacts


class Atom(object):
    def __init__(self, value=None):
        self.val = value


failed = {
    "ASL": Atom("chain A"),
    "LigandASL": Atom("chain B"),
    "Panel": Atom("pl_interact_survey"),
    "Result": Atom("?"),
    "Tab": Atom("pl_inter_tab"),
}
assert contacts.contact_result_columns(failed) == []
assert contacts.count_contact_frames(failed) == 0
message = contacts.contact_result_error(failed, 369, 0)
for needle in ("369-atom", "350", "pipeline wrapper",
               "Cannot initialize ProtLigInter"):
    assert needle in message, (needle, message)
message = contacts.contact_result_error(failed, 120, 0)
assert "Cannot initialize ProtLigInter" in message, message
message = contacts.contact_result_error(failed, None, 0)
assert "selected ligand" in message, message

empty = {"HBondResult": [[], [], []]}
assert contacts.contact_result_columns(empty) == ["HBondResult"]
assert contacts.count_contact_frames(empty) == 0
assert contacts.contact_result_error(empty, 100, 0) == (
    "EAF contains no protein-ligand contacts for the recorded selections")

mixed = {
    "HBondResult": [[], [[1, 2]], [], [[3]]],
    "PiPiResult": [[], Atom("?"), [], [[4]]],
    "Result": Atom("?"),
    "DictLigandAtoms": [[1, 2], [3, 4]],
}
assert contacts.count_contact_frames(mixed) == 2
assert contacts.contact_result_error(mixed, 369, 2) == ""
print("ok")
PY
)"
assert_eq 0 "$?" "contact helpers accept failed, empty, and mixed EAF results"
assert_contains "$out" "ok" "contact helpers complete"

finish
