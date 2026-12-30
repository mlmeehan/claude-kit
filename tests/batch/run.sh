#!/usr/bin/env bash
# Runs every offline test of the batch plugin: tests/batch/run.sh. Needs bash, jq, python3, node and git.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
failed=()
node "$here/workflow.cjs" || failed+=(workflow.cjs)
python3 "$here/ask_step.py" || failed+=(ask_step.py)
for t in guard files step capacity id leaf panel parents scope land gate settings jev branch merge ledger main ci split slices pr tally escalations defects bucket retro; do
    "$here/$t.sh" || failed+=("$t.sh")
done
((${#failed[@]} == 0)) || { echo "batch tests: failed: ${failed[*]}"; exit 1; }
echo "batch tests: all passed"
