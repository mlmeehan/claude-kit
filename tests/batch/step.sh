#!/usr/bin/env bash
# Tests the batch plugin's hooks/batch-step.sh, the board's feed: with a collector that refuses every post, the sender
# keeps the records in a temporary XDG_STATE_HOME's spool, read back here.
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
hook=$plugin/hooks/batch-step.sh
trap 'rm -rf "$tmp"' EXIT
unset BATCH_BUILD_MIN BATCH_STATE BATCH_STEPS_DIR
export XDG_STATE_HOME=$tmp/state BATCH_OTLP_URL=http://127.0.0.1:9/v1/logs BATCH_TICK_S=30 BATCH_PROJECT=testproj
export BATCH_MIN_FREE_GB=50 BATCH_WORKTREE_GB=17 BATCH_MIN_MEM_GB=12
spool=$XDG_STATE_HOME/batch/testproj/telemetry/spool.jsonl
pass=0 fail=0
check() { if "${@:2}"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $1"; fi; }
records() { [[ -f $spool ]] && wc -l <"$spool" | tr -d ' ' || echo 0; }
last() { tail -1 "$spool" | python3 -c "import json,sys; r=json.load(sys.stdin); print(json.dumps(r.get('attributes', r)))"; }
attr() { last | jq -r ".$1"; }
first() { { echo "$1"; tail -n +2 "$2"; } >"$2.new" && mv "$2.new" "$2"; } # first LINE FILE: LINE in place of FILE's first
settle() { for _ in $(seq 50); do [[ $(records) -ge $1 ]] && return; sleep 0.1; done; }

# As on disk: a workflow agent's transcript sits under the session's, and the harness wraps its prompt in a header
# and indents it.
sub=$tmp/sess/subagents/workflows/wf_1
mkdir -p "$sub"
cat >"$sub/agent-a1.jsonl" <<'EOF'
{"type":"user","message":{"content":"[Workflow harness \u2014 computed task] The task text below was computed at runtime.\n\n    [batch-step batch=2026-12-06-1 phase=Build label=build_#3501 issue=3501 model=opus effort=medium]\n    You are one agent"}}
{"type":"assistant","message":{"id":"m1","model":"claude-opus-5-5","usage":{"input_tokens":1000,"output_tokens":500,"cache_read_input_tokens":90000,"cache_creation_input_tokens":2000}}}
{"type":"assistant","message":{"id":"m1","model":"claude-opus-5-5","usage":{"input_tokens":1000,"output_tokens":500,"cache_read_input_tokens":90000,"cache_creation_input_tokens":2000}}}
{"type":"assistant","message":{"id":"m2","model":"claude-opus-5-5","usage":{"input_tokens":10,"output_tokens":20}}}
EOF
# A tool call's input names only the session's transcript; Stop's names the agent's own too.
input() { jq -nc --arg id "$1" --arg s "$tmp/sess.jsonl" '{agent_id:$id,agent_type:"batch:batch-builder",transcript_path:$s}'; }
stop_input() { jq -nc --arg id "$1" --arg s "$tmp/sess.jsonl" --arg p "$2" '{agent_id:$id,agent_type:"batch:batch-builder",transcript_path:$s,agent_transcript_path:$p}'; }
echo '{"type":"user","message":{"content":"the owner'"'"'s own prompt, no tag"}}' >"$tmp/sess.jsonl"

input a1 | "$hook" tick
settle 1
check "the first tick sends a record" test "$(records)" = 1
check "the record is a batch_step" test "$(attr event)" = batch_step
check "it carries the project" test "$(attr project)" = testproj
check "its card is the issue" test "$(attr card)" = '#3501'
check "its column is the phase" test "$(attr column)" = Build
check "it is running" test "$(attr status)" = running
check "turns count each API message once" test "$(attr turns)" = 2
check "work tokens leave out cache reads" test "$(attr work_tokens)" = 3530
check "the line reads model, effort, turns, tokens" bash -c "[[ '$(attr line)' == '● opus·med · t2 · 3k · 0m' ]]"
input a1 | "$hook" tick
sleep 0.5
check "a tick inside the interval sends nothing" test "$(records)" = 1
stop_input a1 "$sub/agent-a1.jsonl" | "$hook" stop
check "stop sends at once" test "$(records)" = 2
check "the stopped step is done" test "$(attr status)" = "done"
check "the panel has its last record" test "$(jq -r .status "$XDG_STATE_HOME/batch/testproj/live/a1.json")" = "done"
check "stop clears the step's state" test ! -e "$XDG_STATE_HOME/batch/testproj/steps/a1"

first '{"type":"user","message":{"content":"[batch-step batch=x phase=Build label=merge_#3501 issue=3501 model=sonnet effort=medium]"}}' "$sub/agent-a1.jsonl"
stop_input a2 "$sub/agent-a1.jsonl" | "$hook" stop
check "a merge step sits in the Merge column" test "$(attr column)" = Merge
first '{"type":"user","message":{"content":"[batch-step batch=x phase=Review label=refute_f1:9 issue=0 model=opus effort=medium]"}}' "$sub/agent-a1.jsonl"
stop_input a3 "$sub/agent-a1.jsonl" | "$hook" stop
check "a batch-wide step's card is its step" test "$(attr card)" = refute

first '{"type":"user","message":{"content":"no tag here"}}' "$sub/agent-a1.jsonl"
n=$(records)
stop_input a4 "$sub/agent-a1.jsonl" | "$hook" stop
check "a step with no tag sends nothing" test "$(records)" = "$n"
input zz | "$hook" tick
sleep 0.3
check "a tick whose agent has no transcript sends nothing" test "$(records)" = "$n"
echo '{"agent_id":"../x"}' | "$hook" tick
check "an odd agent id is ignored" test ! -e "$XDG_STATE_HOME/batch/testproj/x"

# The capacity record.
host() { # host FREE_GB MEM_GB LOAD
    export BATCH_DF_KB=$(($1 * 1048576)) BATCH_MEM_KB=$(($2 * 1048576)) BATCH_LOAD=$3
}
export BATCH_MAX_LOAD=24
caps() { grep -c '"batch_capacity"' "$spool"; }
cap() { grep '"batch_capacity"' "$spool" | tail -1 | python3 -c "import json,sys; r=json.load(sys.stdin); print(json.dumps(r.get('attributes', r)))" | jq -r ".$1"; }
agent() { # agent ID LABEL: its transcript
    echo '{"type":"user","message":{"content":"[batch-step batch=b-1 phase=Build label='"$2"' issue=1 model=opus effort=medium parallel=3]"}}' >"$sub/agent-$1.jsonl"
}
steps=$XDG_STATE_HOME/batch/testproj
r=0
# reading FREE MEM LOAD: a fresh reading, from a new agent that isn't a build.
reading() {
    local n
    n=$(($(caps) + 1)) r=$((r + 1))
    host "$@"
    : >"$steps/capacity"
    agent "r$r" triage_#1
    input "r$r" | "$hook" tick
    for _ in $(seq 50); do [[ $(caps) -ge $n ]] && return; sleep 0.1; done
    echo "FAIL: no capacity record for $*"
    fail=$((fail + 1))
}
check "a tag with no parallel sends no capacity" test "$(caps)" = 0
reading 123 56 4.5
check "an idle host may run parallel builds" test "$(cap limit) $(cap running) $(cap next) $(cap held_by)" = "3 0 yes parallel (3)"
check "it carries the batch and the floors" test "$(cap batch) $(cap parallel) $(cap min_free_gb) $(cap min_mem_gb) $(cap max_load)" = "b-1 3 50 12 24"
check "its lines read as the board shows them" test "$(cap disk_line)|$(cap memory_line)|$(cap load_line)" = "4 more fit (123 GB free, keeps 50)|56 GB free, needs 12|4.5, stays under 24"
agent c1 build_#1
n=$(records)
input c1 | "$hook" tick
settle $((n + 1))
sleep 0.5
check "another agent inside the interval sends no second reading" test "$(caps)" = 1
check "a build's tick marks it running" test -s "$steps/builds/c1"
reading 90 56 4.5
check "a running build's worktree is reserved, so disk holds the limit down" test "$(cap limit) $(cap running) $(cap worktrees_fit) $(cap held_by)" = "2 1 1 disk"
reading 123 8 30
check "no memory and too much load: what runs is the limit" test "$(cap limit) $(cap next) $(cap held_by)" = "1 no memory, load"
echo running | tee "$steps/builds/c2" >"$steps/builds/c3"
reading 400 56 4.5
check "at parallel, no more may start" test "$(cap limit) $(cap running) $(cap next) $(cap held_by)" = "3 3 no parallel (3)"
touch -t "$(date -v-20M +%Y%m%d%H%M.%S 2>/dev/null || date -d '20 minutes ago' +%Y%m%d%H%M.%S)" "$steps/builds/c2" "$steps/builds/c3"
reading 400 56 4.5
check "a build that went silent isn't running" test "$(cap running)" = 1
n=$(caps)
: >"$steps/capacity"
stop_input c1 "$sub/agent-c1.jsonl" | "$hook" stop
check "stop sends no reading" test "$(caps)" = "$n"
reading 400 56 4.5
check "a stopped build isn't running" test "$(cap running)" = 0

# The plugin runs the hook for every agent: only its own act.
n=$(records)
jq -nc --arg s "$tmp/sess.jsonl" '{agent_id:"o1",agent_type:"Explore",transcript_path:$s}' | "$hook" tick
jq -nc --arg s "$tmp/sess.jsonl" '{transcript_path:$s}' | "$hook" tick
sleep 0.5
check "another agent's tool call sends nothing" test "$(records)" = "$n"
check "another agent's tool call leaves no step file" test ! -e "$steps/steps/o1"
# With no collector set, telemetry is off: nothing is spooled.
cp "$sub/agent-a1.jsonl" "$sub/agent-q1.jsonl"
BATCH_OTLP_URL='' stop_input q1 "$sub/agent-q1.jsonl" | BATCH_OTLP_URL='' "$hook" stop
check "with no collector nothing is spooled" test "$(records)" = "$n"
echo "test step: $pass passed, $fail failed"
[[ $fail == 0 ]]
