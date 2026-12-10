#!/usr/bin/env bash
# Tests batch-gate (the Gate step's command): BATCH_GATE alone, and BATCH_PR_GATE run before it, both logged.
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1 (exit $rc; $(cat "$tmp/out"))"; fi; }
git init -q -b main "$tmp/repo" && git -C "$tmp/repo" commit -q --allow-empty -m init
export BATCH_SETTINGS=$tmp/batch.env BATCH_STATE=$tmp/state
gate() { # gate SETTINGS...: runs batch-gate in the repository with these settings lines
    printf '%s\n' "$@" >"$BATCH_SETTINGS"
    (cd "$tmp/repo" && "$root/batch-gate") >"$tmp/out" 2>&1
    rc=$?
}
log=$tmp/state/gate/main.log
gate 'BATCH_GATE=echo "unit: pass"'
check "a gate that passes: 0, gate: pass" bash -c "[[ $rc == 0 ]] && grep -qx 'gate: pass' '$tmp/out'"
check "its output in the log" grep -qx 'unit: pass' "$log"
gate 'BATCH_GATE=echo "unit: fail"; exit 3'
check "a gate that fails: 1, its exit and its check lines" bash -c "[[ $rc == 1 ]] && grep -qx 'gate: fail (exit 3)' '$tmp/out' && grep -qx 'unit: fail' '$tmp/out'"
gate 'BATCH_JEV=0'
check "no gate set: 2" test $rc = 2
gate 'BATCH_PR_GATE=echo "pr-check: pass"; echo pr >>order' 'BATCH_GATE=echo gate >>order; echo "unit: pass"'
check "BATCH_PR_GATE runs first, then BATCH_GATE: 0" bash -c "[[ $rc == 0 ]] && [[ \$(cat '$tmp/repo/order') == \$'pr\ngate' ]]"
check "both logged, each under its name" bash -c "grep -q '^== BATCH_PR_GATE: ' '$log' && grep -q '^== BATCH_GATE: ' '$log' && grep -qx 'pr-check: pass' '$log' && grep -qx 'unit: pass' '$log'"
gate 'BATCH_PR_GATE=echo "check_x: fail"; exit 4' 'BATCH_GATE=echo gate >order; echo "unit: pass"'
check "a failed BATCH_PR_GATE fails the gate, named, and BATCH_GATE still runs" bash -c "[[ $rc == 1 ]] && grep -qx 'gate: BATCH_PR_GATE fail (exit 4)' '$tmp/out' && grep -qx 'check_x: fail' '$tmp/out' && ! grep -qx 'gate: pass' '$tmp/out' && grep -qx gate '$tmp/repo/order'"
gate 'BATCH_PR_GATE=' 'BATCH_GATE=true'
check "an empty BATCH_PR_GATE is none" bash -c "[[ $rc == 0 ]] && ! grep -q BATCH_PR_GATE '$log'"

echo "test gate: $checks checks, $failures failures"
[[ $failures == 0 ]]
