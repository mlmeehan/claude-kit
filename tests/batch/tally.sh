#!/usr/bin/env bash
# Tests batch-tally, a finished batch's telemetry records: workflow journals and agent transcripts written here, the
# round record in the panel's state, and a collector that refuses every post, so the records stay in the spool.
set -uo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
export BATCH_JOURNALS_DIR=$tmp/projects BATCH_OTLP_URL=http://127.0.0.1:9/v1/logs
state=$XDG_STATE_HOME/batch/testproj
spool=$state/telemetry/spool.jsonl
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1 (exit $rc, out '$(head -c 600 "$tmp/out")', err '$(cat "$tmp/err")')"; fi; }
tally() { "$root/batch-tally" "$@" >"$tmp/out" 2>"$tmp/err"; rc=$?; }
q() { jq -e "$1" "$tmp/out" >/dev/null; }

# run DIR BATCH: a workflow journal in DIR whose batch id step answered BATCH, then its steps, `LABEL AGENT` a line.
run() {
    local d=$BATCH_JOURNALS_DIR/-proj/$1/subagents/workflows/wf_1 i=0 line label agent
    mkdir -p "$d"
    printf '%s\n' '{"type":"started","key":"k0","agentId":"aid","label":"batch id","phase":"Select"}' \
        "{\"type\":\"result\",\"key\":\"k0\",\"agentId\":\"aid\",\"result\":{\"exit\":0,\"out\":\"$2\"}}" >"$d/journal.jsonl"
    while read -r line; do
        i=$((i + 1)) label=${line% *} agent=${line##* }
        printf '{"type":"started","key":"k%s","agentId":"%s","label":"%s","phase":"Build"}\n' "$i" "$agent" "$label" >>"$d/journal.jsonl"
    done
    echo "$d"
}
# agent DIR AGENT MODEL IN OUT TIME...: the agent's transcript, one API message per TIME, each written twice (streamed
# chunks share a message id), with IN input and OUT output tokens and 1000 cache reads each.
agent() {
    local d=$1 a=$2 m=$3 in=$4 out=$5 t
    shift 5
    for t in "$@"; do
        local line="{\"type\":\"assistant\",\"timestamp\":\"$t\",\"message\":{\"id\":\"msg-$a-$t\",\"model\":\"$m\",\"usage\":{\"input_tokens\":$in,\"output_tokens\":$out,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":1000}}}"
        printf '%s\n%s\n' "$line" "$line" >>"$d/agent-$a.jsonl"
    done
}
# round BATCH JSON: the round record batch-panel keeps.
round() { mkdir -p "$state"; jq -n --arg b "$1" --argjson r "$2" '{rounds: [$r + {batch: $b}]}' >"$state/panel.json"; }

B=2031-02-03-1
d=$(printf '%s\n' 'triage #12 t12' 'build #12 b12' 'triage #13 t13' 'fix #13 f13' 'gate g1' 'round r1' | run s1 "$B")
agent "$d" aid claude-haiku 1 1 2031-02-03T10:00:00Z
agent "$d" t12 claude-sonnet 10 5 2031-02-03T10:01:00Z
agent "$d" b12 claude-opus 100 50 2031-02-03T10:02:00Z 2031-02-03T10:05:00Z
agent "$d" t13 claude-sonnet 10 5 2031-02-03T10:01:00Z
agent "$d" f13 claude-opus 7 3 2031-02-03T10:06:00Z
agent "$d" g1 claude-haiku 1 1 2031-02-03T10:20:00Z
# r1's transcript is gone: the step still counts, with no tokens.

tally --batch "$B"
check "no round record yet: exit 1" test "$rc" = 1 && check "  says so" grep -q "no round record" "$tmp/err"
round "$B" '{"outcome": "escalated", "pr": 40, "merged": [12], "stuck": [{"number": 13, "why": "x"}], "reasons": ["gate: a"]}'
tally --batch "$B"
check "a batch: exit 0" test "$rc" = 0
check "  one record per issue, outcome from the round" q '[.issues[] | "\(.issue):\(.outcome)"] == ["12:merged", "13:stuck"]'
check "  an issue's agents by role" q '.issues[0].agent_ids == {"triage": ["t12"], "build": ["b12"]}'
check "  its tokens, each API message once" q '.issues[0].tokens == {"input_tokens": 210, "output_tokens": 105, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 3000}'
check "  its models" q '.issues[0].models == ["claude-opus", "claude-sonnet"]'
check "  the run: outcome, PR, counts" q '.run | .outcome == "escalated" and .pr == 40 and .merged == 1 and .stuck == 1 and .escalated and .reasons == 1 and .steps == 7'
check "  the run's tokens are every step's" q '.run.tokens.input_tokens == 229'
check "  the run's seconds, first message to last" q '.run.seconds == 1200'
check "  its agent ids" q '.run.agent_ids == ["aid", "b12", "f13", "g1", "r1", "t12", "t13"]'
check "  printing sends nothing" test ! -e "$spool"
check "  and marks nothing" test ! -e "$state/tally/$B.sent"

tally --batch "$B" --send
check "--send: sent" q '.sent == true'
check "  one batch_issue per issue and one batch_run" test "$(jq -r .event "$spool" | sort | uniq -c | tr -s ' ' | tr '\n' ',')" = " 2 batch_issue, 1 batch_run,"
check "  with the project and source" test "$(jq -r '"\(.project) \(.source)"' "$spool" | sort -u)" = "testproj batch_workflow"
check "  maps flattened, as the sender does" test "$(jq -r 'select(.event == "batch_run") | ."tokens.output_tokens"' "$spool")" = 115
check "  marked" test -f "$state/tally/$B.sent"
tally --batch "$B" --send
check "sent once: again is refused" q '.sent == "already"' && check "  nothing more spooled" test "$(wc -l <"$spool" | tr -d ' ')" = 3
tally --batch "$B" --send --again
check "--again sends it anyway" q '.sent == true' && check "  three more" test "$(wc -l <"$spool" | tr -d ' ')" = 6

# A batch run again in another session: both journals count.
d2=$(printf '%s\n' 'gate g2' | run s2 "$B")
agent "$d2" aid claude-haiku 1 1 2031-02-03T11:00:00Z
agent "$d2" g2 claude-haiku 5 5 2031-02-03T11:30:00Z
tally --batch "$B"
check "two runs of a batch: both journals" q '.run.journals == 2 and .run.steps == 9' && check "  seconds span both" q '.run.seconds == 5400'

# --pending: rounds with a journal and no mark.
B2=2031-02-03-2
d3=$(printf '%s\n' 'build #20 b20' | run s3 "$B2")
agent "$d3" b20 claude-opus 1 1 2031-02-03T12:00:00Z
jq --argjson r "{\"batch\": \"$B2\", \"outcome\": \"clean\", \"pr\": 41, \"merged\": [20], \"stuck\": []}" '.rounds += [$r]' "$state/panel.json" >"$tmp/p" && mv "$tmp/p" "$state/panel.json"
printf '%s\n' 'build #30 b30' | run s4 2031-02-03-3 >/dev/null # a journal with no round record: not pending
tally --pending
check "--pending lists the round not sent" q '[.[].batch] == ["'"$B2"'"]' && check "  and sends nothing without --send" test ! -e "$state/tally/$B2.sent"
tally --pending --send
check "--pending --send sends it" q '.[0].sent == true' && check "  marked" test -f "$state/tally/$B2.sent"
tally --pending
check "  then nothing is pending" q '. == []'

# batch-next sends what is pending before anything else, even when it then can't read GitHub.
B4=2031-02-03-4
d4=$(printf '%s\n' 'build #44 b44' | run s5 "$B4")
agent "$d4" b44 claude-opus 1 1 2031-02-03T13:00:00Z
jq --argjson r "{\"batch\": \"$B4\", \"outcome\": \"clean\", \"pr\": 42, \"merged\": [44], \"stuck\": []}" '.rounds += [$r]' "$state/panel.json" >"$tmp/p" && mv "$tmp/p" "$state/panel.json"
printf '#!/usr/bin/env bash\nexit 1\n' >"$tmp/nogh" && chmod +x "$tmp/nogh"
(cd "$BATCH_ROOT" && BATCH_GH=$tmp/nogh "$root/batch-next" --args '{}') >"$tmp/out" 2>"$tmp/err"; rc=$?
check "batch-next sends a finished round's records first" test -f "$state/tally/$B4.sent" && check "  and says so" grep -q "sent the telemetry records of $B4" "$tmp/err"

# Telemetry off: nothing sent, nothing marked.
rm -rf "$state/tally" "$spool"
BATCH_OTLP_URL='' tally --batch "$B" --send
check "no collector: sent false" q '.sent == false' && check "  nothing spooled" test ! -e "$spool" && check "  not marked" test ! -e "$state/tally/$B.sent"

tally --batch 2031-02-03-9
check "a batch with no journal: exit 1" test "$rc" = 1 && check "  says so" grep -q "no workflow journal" "$tmp/err"
tally --batch 'x;y'
check "a bad id: exit 2" test "$rc" = 2
tally
check "neither --batch nor --pending: exit 2" test "$rc" = 2

echo "test tally: $checks checks, $failures failures"
[[ $failures == 0 ]]
