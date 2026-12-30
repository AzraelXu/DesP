#!/bin/bash
# Run the lightweight shell regression tests (no PBS/Schrodinger required).
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT" || exit 1

fail=0

echo "== Syntax checks =="
for f in config.sh scripts/lib/common.sh scripts/lib/bashrc.sh \
         scripts/lib/ui.sh scripts/lib/project_resolve.sh \
         scripts/lib/prepwizard.sh \
         scripts/lib/pse.sh \
         scripts/lib/status_state.sh scripts/lib/status_report.sh \
         scripts/lib/status_reported.sh \
         scripts/init_user.sh scripts/check_env.sh scripts/submit_smoke.sh \
         scripts/submit_system.sh scripts/submit_batch.sh scripts/submit_repeats.sh \
         scripts/status.sh scripts/collect_results.sh scripts/generate_systems.sh \
         scripts/stages/50_analysis.sh \
         tests/fixtures/fake_schrodinger/run; do
    if bash -n "$f"; then
        printf '  OK   %s\n' "$f"
    else
        printf '  FAIL %s\n' "$f"
        fail=1
    fi
done
echo

if command -v python3 >/dev/null 2>&1; then
    echo "== Python syntax checks =="
    if python3 -c 'import ast,sys; [ast.parse(open(p, encoding="utf-8").read(), filename=p) for p in sys.argv[1:]]' \
            scripts/sch_ui.py \
            scripts/generate_systems.py scripts/system_generation.py \
            scripts/repeat_selection.py scripts/submit_repeats.py \
            scripts/inspect_structure.py tools/build_pse.py \
            tools/run_analysis_simulation.py tools/validate_contacts_input.py \
            tools/validate_metal_his.py \
            scripts/lib/contacts.py \
            tests/fixtures/make_structure_report.py; then
        printf '  OK   python scripts\n'
    else
        printf '  FAIL python scripts\n'
        fail=1
    fi
    echo
fi

if command -v shellcheck >/dev/null 2>&1; then
    echo "== shellcheck (errors only; informational) =="
    for f in config.sh scripts/lib/common.sh scripts/lib/bashrc.sh \
             scripts/lib/pse.sh \
             scripts/lib/status_state.sh scripts/lib/status_report.sh \
             scripts/lib/status_reported.sh \
             scripts/init_user.sh scripts/status.sh scripts/generate_systems.sh; do
        shellcheck -S error -x "$f" || true
    done
    echo
fi

for t in tests/test_*.sh; do
    printf '== %s ==\n' "$t"
    if ! bash "$t"; then
        fail=1
    fi
    echo
done

if (( fail != 0 )); then
    echo "TESTS FAILED"
    exit 1
fi
echo "ALL TESTS PASSED"
