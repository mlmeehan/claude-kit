#!/usr/bin/env bash
# Tests batch-ci (the CI step) against a fake gh whose PR views the test scripts.
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1 (exit $rc; $(cat "$tmp/out"))"; fi; }
sha=0123456789abcdef0123456789abcdef01234567
# The fake gh: pr view prints the next line of $FIX/views (one JSON a line, the last repeating; FAIL fails the read).
cat >"$tmp/gh" <<'GH'
#!/usr/bin/env bash
echo "$*" >>"$FIX/calls"
[[ "$1 $2" == "pr view" ]] || exit 0
n=$(cat "$FIX/n" 2>/dev/null || echo 1)
line=$(sed -n "${n}p" "$FIX/views"); [[ -n $line ]] || line=$(tail -1 "$FIX/views")
echo $((n + 1)) >"$FIX/n"
[[ $line == FAIL ]] && exit 1
echo "$line"
GH
chmod +x "$tmp/gh"
# The wait here only stops a --wait that hangs: a scene whose reads end it must not have its deadline pass first on a
# loaded machine. One that ends at its deadline sets a real one, 2 s; --wait always reads once, however late.
export FIX=$tmp BATCH_GH=$tmp/gh BATCH_CI_POLL_S=0 BATCH_CI_WAIT_S=60
# view MERGEABLE CHECKS [HEAD]: a PR view; CHECKS is the statusCheckRollup's JSON.
view() { jq -nc --arg m "$1" --argjson c "$2" --arg h "${3:-$sha}" '{state: "OPEN", mergeable: $m, headRefOid: $h, statusCheckRollup: $c}'; }
ok='[{"__typename": "CheckRun", "name": "build", "status": "COMPLETED", "conclusion": "SUCCESS"}, {"__typename": "StatusContext", "context": "ci/lint", "state": "SUCCESS"}]'
bad='[{"__typename": "CheckRun", "name": "build", "status": "COMPLETED", "conclusion": "FAILURE"}, {"__typename": "CheckRun", "name": "test", "status": "COMPLETED", "conclusion": "CANCELLED"}, {"__typename": "StatusContext", "context": "ci/lint", "state": "FAILURE"}, {"__typename": "CheckRun", "name": "docs", "status": "COMPLETED", "conclusion": "SUCCESS"}]'
running='[{"__typename": "CheckRun", "name": "build", "status": "IN_PROGRESS", "conclusion": null}, {"__typename": "CheckRun", "name": "docs", "status": "COMPLETED", "conclusion": "SUCCESS"}]'
scene() { : >"$tmp/calls"; rm -f "$tmp/n"; printf '%s\n' "$@" >"$tmp/views"; }
# ci ARGS: runs batch-ci, killed after 90 s so a wait that never ends fails its check instead of hanging the test.
ci() {
    "$root/batch-ci" "$@" >"$tmp/out" 2>"$tmp/err" &
    local pid=$! dog
    (sleep 90; kill "$pid" 2>/dev/null) >/dev/null 2>&1 &
    dog=$!
    wait "$pid"; rc=$?
    kill "$dog" 2>/dev/null; wait "$dog" 2>/dev/null
}
# says STATE FAILED HEAD: the JSON line batch-ci printed last holds these.
says() {
    tail -1 "$tmp/out" | jq -e --arg s "$1" --argjson f "$2" --arg h "$3" '.state == $s and .failed == $f and .head == $h' >/dev/null
}
reads() { [[ $(grep -c '^pr view' "$tmp/calls") == "$1" ]]; }

scene "$(view MERGEABLE "$ok")"
ci 7
check "passing checks pass" test $rc = 0
check "and say so, with the head" says pass '[]' $sha
check "it reads the PR's state, mergeable, head and checks" grep -q '^pr view 7 --json state,mergeable,headRefOid,statusCheckRollup$' "$tmp/calls"
check "the JSON is one line" test "$(wc -l <"$tmp/out")" -eq 1
scene "$(view MERGEABLE "$bad")"
ci 7
check "failed and cancelled checks fail, named by name or context" says fail '["build", "test", "ci/lint"]' $sha
check "a fail exits 0" test $rc = 0
scene "$(view CONFLICTING "$bad")"
ci 7
check "a conflict wins over failed checks" says conflict '[]' $sha
scene "$(view MERGEABLE '[]')"
ci 7
check "no checks at all is pending" says pending '[]' $sha
for c in STALE SOMETHING_NEW; do
    scene "$(view MERGEABLE "[{\"name\": \"build\", \"status\": \"COMPLETED\", \"conclusion\": \"$c\"}, {\"name\": \"docs\", \"status\": \"COMPLETED\", \"conclusion\": \"SUCCESS\"}]")"
    ci 7
    check "a check that finished $c is never taken for a pass" says pending '[]' $sha
done
for c in ACTION_REQUIRED STARTUP_FAILURE TIMED_OUT; do
    scene "$(view MERGEABLE "[{\"name\": \"build\", \"status\": \"COMPLETED\", \"conclusion\": \"$c\"}, {\"name\": \"docs\", \"status\": \"COMPLETED\", \"conclusion\": \"SUCCESS\"}]")"
    ci 7
    check "a check that finished $c fails" says fail '["build"]' $sha
done
scene "$(view MERGEABLE '[{"name": "a", "status": "COMPLETED", "conclusion": "SKIPPED"}, {"context": "b", "state": "NEUTRAL"}]')"
ci 7
check "only skipped and neutral checks: no pass, pending" says pending '[]' $sha
skipped='[{"name": "a", "status": "COMPLETED", "conclusion": "SKIPPED"}, {"context": "b", "state": "NEUTRAL"}]'
scene "$(view MERGEABLE "$skipped")"
BATCH_CI_WAIT_S=2 ci 7 --wait
check "--wait: only skipped and neutral checks until the deadline is no-checks" says no-checks '[]' $sha
check "and exits 0" test $rc = 0
check "the JSON keeps its three keys" bash -c "tail -1 '$tmp/out' | jq -e 'keys == [\"failed\", \"head\", \"state\"]' >/dev/null"
scene "$(view MERGEABLE "$skipped")" "$(view MERGEABLE "$skipped")" "$(view MERGEABLE "$ok")"
ci 7 --wait
check "--wait: skipped checks then a pass is a pass" says pass '[]' $sha
# Two reads have to fit before this deadline. When the first used it up, no-checks is the right answer: again, with
# twice the wait. One read that ended sooner than that is batch-ci's fault, and fails below.
for w in 2 4 8 16 32; do
    scene "$(view MERGEABLE "$skipped")" "$(view MERGEABLE "$running")"
    t=$SECONDS
    BATCH_CI_WAIT_S=$w ci 7 --wait
    if ! reads 1 || ((SECONDS - t < w - 1)); then break; fi
done
check "--wait: skipped, then one running at the deadline, is pending" says pending '[]' $sha
scene "$(view MERGEABLE '[]')"
BATCH_CI_WAIT_S=2 ci 7 --wait
check "--wait: no checks at all at the deadline is pending (CI may not have started)" says pending '[]' $sha
run() { printf '{"__typename": "CheckRun", "name": "build", "workflowName": "ci", "status": "%s", "conclusion": "%s", "startedAt": "%s"}' "$@"; }
scene "$(view MERGEABLE "[$(run COMPLETED CANCELLED 2026-01-01T00:00:00Z), $(run COMPLETED SUCCESS 2026-01-01T00:05:00Z)]")"
ci 7
check "a run cancelled, then run again and passed: pass" says pass '[]' $sha
scene "$(view MERGEABLE "[$(run COMPLETED SUCCESS 2026-01-01T00:00:00Z), $(run COMPLETED FAILURE 2026-01-01T00:05:00Z)]")"
ci 7
check "a run that passed, then failed run again: fail" says fail '["build"]' $sha
scene "$(view MERGEABLE "[$(run COMPLETED FAILURE 2026-01-01T00:05:00Z), $(run QUEUED '' 0001-01-01T00:00:00Z)]")"
ci 7
check "a failed run, run again and still queued: pending" says pending '[]' $sha
scene "$(view MERGEABLE "[$(run COMPLETED SUCCESS 2026-01-01T00:00:00Z), {\"__typename\": \"CheckRun\", \"name\": \"build\", \"workflowName\": \"other\", \"status\": \"COMPLETED\", \"conclusion\": \"FAILURE\", \"startedAt\": \"2026-01-01T00:00:00Z\"}]")"
ci 7
check "the same name in another workflow is another check: fail" says fail '["build"]' $sha
scene "$(view MERGEABLE '[{"name": "a", "status": "COMPLETED", "conclusion": "NEUTRAL"}, {"name": "b", "status": "COMPLETED", "conclusion": "SKIPPED"}, {"context": "c", "state": "SUCCESS"}]')"
ci 7
check "neutral, skipped and success pass" says pass '[]' $sha
check "pending exits 0" test $rc = 0
scene "$(view MERGEABLE "$running")"
ci 7
check "a check in progress is pending" says pending '[]' $sha
scene "$(view MERGEABLE "$running")" "$(view MERGEABLE "$ok")"
ci 7
check "without --wait it reads once" reads 1
check "and prints what it read" says pending '[]' $sha
scene "$(view MERGEABLE "$running")" "$(view MERGEABLE "$running")" "$(view MERGEABLE "$ok")"
ci 7 --wait
check "--wait reads until it isn't pending" says pass '[]' $sha
check "three reads" reads 3
check "and exits 0" test $rc = 0
scene "$(view MERGEABLE "$running")"
SECONDS=0
BATCH_CI_WAIT_S=2 ci 7 --wait
took=$SECONDS
check "pending at the deadline prints pending" says pending '[]' $sha
check "and exits 0" test $rc = 0
check "within the wait and a poll, and what a loaded machine adds" test "$took" -le 20
scene FAIL FAIL "$(view MERGEABLE "$ok")"
ci 7 --wait
check "unreadable reads, then a pass, pass" says pass '[]' $sha
check "after three reads" reads 3
scene FAIL
BATCH_CI_WAIT_S=2 ci 7 --wait
check "never readable exits 1" test $rc = 1
check "with the reason on stderr" grep -q "couldn't read #7" "$tmp/err"
check "and JSON last" says unreadable '[]' ''
scene FAIL
ci 7
check "an unreadable read without --wait exits 1" test $rc = 1
check "after one read" reads 1
scene "$(view MERGEABLE "$ok" 0123)"
ci 7
check "a head that isn't a full sha is unreadable" test $rc = 1
scene "$(view MERGEABLE "$ok" "${sha^^}")"
ci 7
check "an upper-case head is unreadable" test $rc = 1
scene "$(view MERGEABLE "$running")" "$(view MERGEABLE "$ok" null)" "$(view MERGEABLE "$bad")"
ci 7 --wait
check "a bad head while waiting is skipped" says fail '["build", "test", "ci/lint"]' $sha
for args in "" "x" "7 --now" "7 --wait more" "-1"; do
    # shellcheck disable=SC2086 # the words are the arguments
    ci $args
    check "usage exits 2: '$args'" test $rc = 2
done

echo "test ci: $checks checks, $failures failures"
[[ $failures == 0 ]]
