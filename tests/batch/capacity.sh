#!/usr/bin/env bash
# Offline tests for batch-capacity: the room check reads disk, memory and load, and --wait gives up.
set -euo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
failures=0 checks=0
check() {
    local desc=$1
    shift
    checks=$((checks + 1))
    "$@" >/dev/null 2>&1 || { echo "test capacity: FAIL $desc" >&2; failures=$((failures + 1)); }
}
gb() { echo $(($1 * 1048576)); }
host() { # host FREE_GB MEM_GB LOAD
    BATCH_DF_KB=$(gb "$1") BATCH_MEM_KB=$(gb "$2") BATCH_LOAD=$3
    export BATCH_DF_KB BATCH_MEM_KB BATCH_LOAD
}
export PATH=$root:$PATH BATCH_MAX_LOAD=24 BATCH_POLL_S=1 BATCH_WORKTREE_GB=17 BATCH_MIN_FREE_GB=50 BATCH_MIN_MEM_GB=12 BATCH_STATE=$tmp/state
run() { "$root/batch-capacity" "$@" >"$tmp/out" 2>&1; }
says() { grep -qF -- "$1" "$tmp/out"; }

host 123 56 4.5
check "room: exits 0" run
check "room: four worktrees fit above the floor" says '"worktrees_fit":4'
check "room: ok" says '"ok":true'
check "room: nothing is short" says '"short":""'
check "the floors it holds to" says '"min_free_gb":50,"worktree_gb":17,"min_mem_gb":12'
check "the line is JSON" jq -e .ok "$tmp/out"
host 60 56 4.5
check "disk under floor plus a worktree: exits 1" bash -c '! batch-capacity'
host 123 8 4.5
check "too little memory: exits 1" bash -c '! batch-capacity'
host 123 56 30.2
check "load over the cap: exits 1" bash -c '! batch-capacity'
host 40 8 30
check "each thing short is named" bash -c 'batch-capacity | grep -qF "\"short\":\"disk memory load\""'
host 40 56 1
check "under the floor: none fit, not negative" bash -c 'batch-capacity | grep -qF "\"worktrees_fit\":0"'
check "--wait gives up with 75" bash -c 'BATCH_WAIT_S=1 batch-capacity --wait; [ $? = 75 ]'
host 123 56 1
check "--wait returns at once when there is room" bash -c 'BATCH_WAIT_S=1 batch-capacity --wait'
check "a bad argument is usage (2)" bash -c 'batch-capacity --nope; [ $? = 2 ]'
check "--reserve needs a count" bash -c 'batch-capacity --reserve x; [ $? = 2 ]'
check "--reserve 3 leaves one of four" bash -c 'batch-capacity --reserve 3 | grep -qF "\"worktrees_fit\":1"'
check "--reserve 4 leaves no room: exits 1" bash -c '! batch-capacity --reserve 4'
check "--reserve 5 isn't negative" bash -c 'batch-capacity --reserve 5 | grep -qF "\"worktrees_fit\":0"'
check "--wait --reserve together" bash -c 'BATCH_WAIT_S=1 batch-capacity --wait --reserve 1'
# --issue: once there is room, the issue is read again, and one that may not build any more is exit 3.
# shellcheck disable=SC2016 # the fake's text, as written
printf '#!/bin/sh\n[ "$*" = "issue view $N --json state,labels" ] || exit 1\necho "$VIEW"\n' >"$tmp/gh"
chmod +x "$tmp/gh"
export BATCH_GH=$tmp/gh BATCH_SKIP_LABELS=held BATCH_WAIT_S=1 N=7
export VIEW='{"state":"OPEN","labels":[{"name":"bug"}]}'
check "--issue: one that may build gets the room's line" bash -c 'batch-capacity --wait --reserve 1 --issue 7 | jq -e ".ok and .worktrees_fit == 3"'
VIEW='{"state":"OPEN","labels":[{"name":"held"}]}'
check "--issue: one labeled to stay out since is exit 3" bash -c 'batch-capacity --wait --issue 7; [ $? = 3 ]'
check "  and its last line says why" bash -c 'batch-capacity --wait --issue 7 | tail -1 | jq -e ".why == \"labeled held\""'
VIEW='{"state":"CLOSED","labels":[]}'
check "--issue: so is one closed since" bash -c 'batch-capacity --wait --issue 7; [ $? = 3 ]'
N=8
check "--issue: GitHub unreadable for the whole wait is 1" bash -c 'batch-capacity --wait --issue 7; [ $? = 1 ]'
check "  saying so" bash -c 'batch-capacity --wait --issue 7 | tail -1 | jq -e ".ok == false and (.why | test(\"GitHub\"))"'
printf '%s\n' '#!/bin/sh' "echo '{\"state\":\"OPEN\",\"labels\":[]}'" >"$tmp/gh2"
chmod +x "$tmp/gh2"
(sleep 1; mv "$tmp/gh2" "$tmp/gh") &
check "  and one that answers again within it goes on" env BATCH_WAIT_S=20 BATCH_POLL_S=1 batch-capacity --wait --issue 7
wait
host 40 56 1
N=7
check "--issue with no room still gives up with 75" bash -c 'batch-capacity --wait --issue 7; [ $? = 75 ]'
check "--issue goes with --wait" bash -c 'batch-capacity --issue 7; [ $? = 2 ]'
check "--issue needs a number" bash -c 'batch-capacity --wait --issue x; [ $? = 2 ]'
# The default wait and one poll finish well inside the Bash tool's 600 s: 480 s, as batch-ci's and batch-land's, and the
# README's table says so.
# shellcheck disable=SC2016 # the script's text, as written
check "the default wait is 480 s" grep -qF 'wait_s=${BATCH_WAIT_S:-480}' "$root/batch-capacity"
# shellcheck disable=SC2016 # the script's text, as written
check "and its poll 30 s" grep -qF 'poll=${BATCH_POLL_S:-30}' "$root/batch-capacity"
# shellcheck disable=SC2016 # the README's text, as written
check "as the README says" grep -qF '| `480`, `480`, `480` |' "$plugin/README.md"

echo "test capacity: $checks checks, $failures failures"
[[ $failures -eq 0 ]]
