#!/usr/bin/env bash
# Tests batch-tally, a finished batch's telemetry records: workflow journals and agent transcripts written here, the
# round record in the panel's state, and a collector that refuses every post, so the records stay in the spool.
set -uo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
export BATCH_JOURNALS_DIR=$tmp/projects BATCH_OTLP_URL=http://127.0.0.1:9/v1/logs
# No PR can be read here: what became of one is tests/batch/escalations.sh's.
printf '#!/usr/bin/env bash\necho '"'"'{"state":"OPEN"}'"'"'\n' >"$tmp/gh" && chmod +x "$tmp/gh"
export BATCH_GH=$tmp/gh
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
check "  one batch_issue per issue, one batch_usage per role and model, one batch_run" test "$(jq -r .event "$spool" | sort | uniq -c | tr -s ' ' | tr '\n' ',')" = " 2 batch_issue, 1 batch_run, 5 batch_usage,"
check "  with the project and source" test "$(jq -r '"\(.project) \(.source)"' "$spool" | sort -u)" = "testproj batch_workflow"
check "  maps flattened, as the sender does" test "$(jq -r 'select(.event == "batch_run") | ."tokens.output_tokens"' "$spool")" = 115
check "  marked" test -f "$state/tally/$B.sent"
tally --batch "$B" --send
check "sent once: again is refused" q '.sent == "already"' && check "  nothing more spooled" test "$(wc -l <"$spool" | tr -d ' ')" = 8
tally --batch "$B" --send --again
check "--again sends it anyway" q '.sent == true' && check "  eight more" test "$(wc -l <"$spool" | tr -d ' ')" = 16

# A batch run again in another session: both journals count.
d2=$(printf '%s\n' 'gate g2' | run s2 "$B")
agent "$d2" aid claude-haiku 1 1 2031-02-03T11:00:00Z
agent "$d2" g2 claude-haiku 5 5 2031-02-03T11:30:00Z
tally --batch "$B"
check "two runs of a batch: both journals" q '.run.journals == 2 and .run.steps == 9' && check "  the time of both, not the gap between" q '.run.seconds == 3000 and .run.between_runs_s == 2400'

# --unasked: questions the round's own step couldn't put on the panel, word for word from its run file.
BU=2031-02-03-8
du=$(printf '%s\n' 'triage #50 t50' | run s50 "$BU")
agent "$du" t50 claude-opus 1 1 2031-02-03T12:00:00Z
mkdir -p "$BATCH_JOURNALS_DIR/-proj/s50/workflows"
cp "$state/panel.json" "$tmp/panel.before"
asks() { (cd "$BATCH_ROOT" && "$root/batch-next" --unasked "$BU" "$@") >"$tmp/out" 2>"$tmp/err"; rc=$?; }
p() { jq -e "$1" "$state/panel.json" >/dev/null; }
asks
check "--unasked before the run has ended: says to do it by hand, exit 1" test "$rc" = 1 && check "  says so" grep -q "batch-panel ask" "$tmp/err"
jq -n '{result: {unasked: [{issue: 50, title: "T", questions: [
  {id: "D1", kind: "question", question: "Is it \"a\" or `b`,\nand $(why)?", options: ["a – é", "b"], recommendation: "b", recommended: 1, why: "it'"'"'s said"},
  {id: "D2", kind: "task", question: "Buy a key", options: [], recommendation: "", why: "w"}]}]}}' >"$BATCH_JOURNALS_DIR/-proj/s50/workflows/wf_1.json"
asks
# shellcheck disable=SC2016 # the $( ) is the question's own text, and must arrive as it is
check "  once it has: on the panel" test "$rc" = 0 && check "  word for word" p '.issues["50"] | .title == "T" and [.questions[].id] == ["D1", "D2"] and (.questions[0] | .question == "Is it \"a\" or `b`,\nand $(why)?" and .options == ["a – é", "b"] and .recommended == 1 and .why == "it'"'"'s said" and .batch == "'"$BU"'")'
before=$(cksum "$state/panel.json" "$state/escalations.jsonl")
asks
check "  again: nothing more" test "$rc" = 0 -a "$before" = "$(cksum "$state/panel.json" "$state/escalations.jsonl")"
jq '.issues["50"].questions |= [.[0] | .answer = "b"]' "$state/panel.json" >"$tmp/p" && mv "$tmp/p" "$state/panel.json"
asks
check "  one answered stays, and only the one missing is added" p '[.issues["50"].questions[] | "\(.id) \(.answer)"] == ["D1 b", "D2 "]'
jq 'del(.issues["50"])' "$state/panel.json" >"$tmp/p" && mv "$tmp/p" "$state/panel.json"
asks --args '{}'
check "  with --args, first, and then what is next" p '.issues["50"].questions | length == 2' && check "  says so" grep -q "put 2 questions of #50 on the panel" "$tmp/err"
jq '.result.unasked[0].questions[0].id = "not an id"' "$BATCH_JOURNALS_DIR/-proj/s50/workflows/wf_1.json" >"$tmp/p" && mv "$tmp/p" "$BATCH_JOURNALS_DIR/-proj/s50/workflows/wf_1.json"
jq 'del(.issues["50"])' "$state/panel.json" >"$tmp/p" && mv "$tmp/p" "$state/panel.json"
asks
check "  one the panel refuses is named" test "$rc" = 1 && check "    by its issue" grep -q "#50: " "$tmp/err"
(cd "$BATCH_ROOT" && "$root/batch-next" --unasked 'x;y') >"$tmp/out" 2>"$tmp/err"; rc=$?
check "  a bad id: exit 2" test "$rc" = 2
(cd "$BATCH_ROOT" && "$root/batch-next") >"$tmp/out" 2>"$tmp/err"; rc=$?
check "batch-next with neither: exit 2" test "$rc" = 2
mv "$tmp/panel.before" "$state/panel.json" && rm -rf "$BATCH_JOURNALS_DIR/-proj/s50" "$state/escalations.jsonl" "$state/history/$BU.json" "$state/history/escalations/$BU.json" "$state/tally/$BU.sent"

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

# Telemetry off: nothing sent, nothing marked; the record is kept all the same.
rm -rf "$state/tally" "$spool" "$state/history"
BATCH_OTLP_URL='' tally --batch "$B" --send
check "no collector: sent false" q '.sent == false' && check "  nothing spooled" test ! -e "$spool" && check "  not marked" test ! -e "$state/tally/$B.sent" && check "  kept" test -s "$state/history/$B.json"
BATCH_OTLP_URL='' tally --pending --send
check "  --pending keeps the rest" q '[.[].batch] == ["'"$B2"'", "'"$B4"'"] and all(.[]; .kept and (.sent | not))'
BATCH_OTLP_URL='' tally --pending
check "  then nothing is pending, with no collector" q '. == []'
tally --pending
check "  with one, they wait to be sent" q 'length == 3'

# A whole round, its run file beside the journal: what it waited on, each issue's wait, each finding's fate.
B5=2031-02-03-5 s=$BATCH_JOURNALS_DIR/-proj/s6
d5=$s/subagents/workflows/wf_1
mkdir -p "$d5" "$s/workflows"
python3 "$(dirname "$0")/round.py" "$s" "$d5" "$B5" "$BATCH_ROOT"
jq --argjson r "{\"batch\": \"$B5\", \"outcome\": \"escalated\", \"pr\": 43, \"merged\": [1, 2, 3], \"stuck\": [], \"reasons\": [\"SECRET reason\"], \"jev_down\": {\"why\": \"SECRET HTTP 402\", \"back\": true, \"decisions\": 1}, \"plugin\": \"abcdef012345\", \"workflow\": \"aaaa11112222\", \"settings\": {\"BATCH_LAND\": \"gh\", \"BATCH_GATE\": \"SECRET gate\"}}" '.rounds += [$r]' "$state/panel.json" >"$tmp/p" && mv "$tmp/p" "$state/panel.json"
tally --batch "$B5" --send
rec=$state/history/$B5.json
k() { jq -e "$1" "$rec" >/dev/null 2>&1 || { jq -c "${2:-.}" "$rec" >>"$tmp/err"; false; }; }
check "a whole round is kept" test -s "$rec"
check "  its version and settings" k '.version.plugin == "abcdef012345" and (.version.script | length) == 12 and .settings == {"BATCH_LAND": "gh", "BATCH_GATE": "SECRET gate", "max": 10, "parallel": 2, "land": true}' '.version, .settings'
check "  every second is a step's or idle" k '(([.waited_on.phase[]] | add) + .waited_on.idle_s - .seconds) | fabs < 0.5' '.waited_on, .seconds'
check "  a step the round didn't wait on is charged nothing" k '.waited_on.path | all(.[]; .label != "build #2")' .waited_on
check "  the gate it waited on is" k '.waited_on.role.gate == 300' .waited_on
check "  build parallelism" k '.build_parallelism == {"average": 1.25, "most": 2}' .build_parallelism
check "  an issue that shares a file waited for it" k '.issues[2] | .issue == 3 and .after == [1] and .wait_shared_files_s == 301 and .wait_blocker_s == 0 and .wait_slot_s == 1 and .wait_capacity_s == 5' .issues
check "  each finding's fate" k '[.findings[] | "\(.id) \(.fate)"] == ["0 r1 fixed", "1 r1 refuted", "2 r1 jev-dropped", "3 r1 disputed", "0 r2 open"]' .findings
check "  found by both lenses, it is one finding" k '.findings[0].lenses == ["spec", "standards"]' .findings
check "  as many as the script counted" k '.findings_agree' .findings_agree
check "  why an issue was left out" k '.left == [{"number": 4, "kind": "owner-answer", "why": "SECRET answer"}]' .left
check "  why Jev didn't answer" k '.jev_down == {"why": "SECRET HTTP 402", "back": true, "decisions": 1}' .jev_down
check "    and nothing of it for a round whose Jev did" test "$(jq -c 'has("jev_down")' "$state/history/$B.json")" = false
check "  a helper's tokens are its step's" k '.steps[] | select(.label == "build #1") | .helpers == 1 and .tokens_by_model."claude-haiku".output_tokens == 9' .steps
check "  a step that never answered" k '[.steps[] | select(.answered | not) | .label] == ["ci"]' .steps
check "  its words stay here" test "$(grep -c SECRET "$spool")" = 0
check "  its counts don't" q '.run | .fates == {"fixed": 1, "refuted": 1, "jev-dropped": 1, "disputed": 1, "open": 1} and .left == {"owner-answer": 1} and .failures == {"review": 2} and .dead_steps == 1'
check "  from its last review to its end, by what it went to" q '.run.merge_s | keys == ["ci", "gate", "landing", "other"] and .gate == 300'
check "  the first round of a workflow version says so" q '.run.new_workflow == true'
jq '.batch = "2031-02-02-1" | .ended_at -= 60' "$rec" >"$state/history/2031-02-02-1.json"
tally --batch "$B5"
check "    and not the next one" q '.run.new_workflow == false'
jq '.version.workflow = "another"' "$state/history/2031-02-02-1.json" >"$tmp/p" && mv "$tmp/p" "$state/history/2031-02-02-1.json"
tally --batch "$B5"
check "    but one after another version's" q '.run.new_workflow == true'
jq '.imported = true' "$state/history/2031-02-02-1.json" >"$tmp/p" && mv "$tmp/p" "$state/history/2031-02-02-1.json"
jq '.batch = "2031-02-02-2" | .ended_at -= 90' "$rec" >"$state/history/2031-02-02-2.json"
tally --batch "$B5"
check "    an imported round between them doesn't count" q '.run.new_workflow == false'
rm "$state/history/2031-02-02-1.json" "$state/history/2031-02-02-2.json"
# What the trends dashboard reads is what is sent, under the names Loki gives it.
python3 - "$root/../lib/dashboard-trends.json" "$spool" >"$tmp/unsent" 2>&1 <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1]))
sent = {}
for line in open(sys.argv[2]):
    r = json.loads(line)
    sent.setdefault(r["event"], set()).update(re.sub(r"[^a-zA-Z0-9_]", "_", k) for k in r)
kinds = next(v for v in d["templating"]["list"] if v["name"] == "tokens")
for p in d["panels"]:
    for t in p["targets"]:
        for part in re.split(r"(?=\| event=)", t.get("expr", "")):
            event = re.match(r'\| event="(\w+)"', part)
            if not event or event[1] in ("batch_step", "batch_escalation"):  # neither is sent here: escalations.sh, step.sh
                continue
            for name in re.findall(r"unwrap (\$?\w+)", part):
                for n in [o["value"] for o in kinds["options"]] if name == "$tokens" else [name]:
                    if n not in sent[event[1]]:
                        print(p["title"], event[1], n)
    for x in p["transformations"]:
        for c in x["options"].get("conversions", []):
            # A phase the round never waited on has no field.
            if c["targetField"] not in sent["batch_run"] and not c["targetField"].startswith("phase_s_"):
                print(p["title"], c["targetField"])
PY
check "the trends dashboard reads only what is sent" test ! -s "$tmp/unsent" || cat "$tmp/unsent"
check "  and can pass a proxy that refuses a large upload" test "$(jq -c . "$root/../lib/dashboard-trends.json" | wc -c)" -lt 40000
check "  the files it came from" test "$(tar tzf "$state/history/raw/$B5.tar.gz" | sort | tr '\n' ' ' | grep -c 'wf_1/agent-a1.jsonl .*wf_1/helpers/agent-h1.jsonl .*wf_1/journal.jsonl .*wf_1/run.json')" = 1
check "  only its owner can read them" test -z "$(find "$state/history" -perm -040 -o -perm -004)"

check "  nothing about it is missing but what has no answer" k '.legs == 1 and .untimed_steps == 0 and .unread_steps == 0'

# The same round stopped in its gate and resumed an hour on: the run file gives what it replayed the resume's time.
# It was kept and sent as it stopped, with no PR.
cp -R "$d5" "$tmp/whole" && cp "$s/workflows/wf_1.json" "$tmp/whole.json" && cp "$state/panel.json" "$tmp/panel.before"
rm "$rec" "$state/history/escalations/$B5.json" "$state/tally/$B5.sent"
jq '(.rounds[] | select(.batch == "'"$B5"'")) |= (.outcome = "failed" | .pr = null)' "$tmp/panel.before" >"$state/panel.json"
tally --batch "$B5" --send
esc=$state/history/escalations/$B5.json
check "a round that failed: kept and sent so" k '.outcome == "failed" and .legs == 1' && check "  its stop, put to the owner" test "$(jq -c '[.escalations[] | "\(.uid) \(.outcome) \(.sent)"]' "$esc")" = '["round stopped stopped"]'
jq '.defects = {"merged_at": 1, "tried_at": 9999999999, "read_at": null, "until": 9999999999, "found": []}' "$esc" >"$tmp/p" && mv "$tmp/p" "$esc"
python3 "$(dirname "$0")/round.py" "$s" "$d5" "$B5" "$BATCH_ROOT" resumed
touch -t 202001010000 "$s/workflows/wf_1.json"
touch "$d5/journal.jsonl"
: >"$spool"
tally --pending --send
check "  while it goes on, resumed, its record stays" k '.outcome == "failed" and .legs == 1'
cp "$tmp/panel.before" "$state/panel.json"
touch "$s/workflows/wf_1.json"
tally --pending --send
check "  ended, it is kept again, whole" k '.outcome == "escalated" and .pr == 43 and .legs == 2 and (.steps | length) == 28' '.outcome, .pr, .legs'
check "  and sent again, once" test "$(jq -r 'select(.event == "batch_run" and .batch == "'"$B5"'") | "\(.outcome) \(.pr)"' "$spool")" = "escalated 43"
check "  its stop stays, as sent, beside the PR" test "$(jq -c '[.escalations[] | "\(.uid) \(.outcome) \(.sent)"]' "$esc")" = '["round stopped stopped","pr43 open null"]'
check "  and what else its file had" jq -e '.defects.tried_at == 9999999999' "$esc" >/dev/null
tally --pending --send
check "  then it is done" q 'all(.[]; .batch != "'"$B5"'")'
tally --batch "$B5"
check "a resumed round: its time without the gap" q '.run.legs == 2 and .run.seconds == 1450 and .run.between_runs_s == 3870 and .run.role_s.gate == 350'
check "  its builds keep their own times" q '.run.builds == {"average": 1.25, "most": 2}'
check "  the gate that was stopped never answered" q '.run.dead_steps == 2 and .run.steps == 28'
rm -r "$d5" && mv "$tmp/whole" "$d5" && cp "$tmp/whole.json" "$s/workflows/wf_1.json"

# A wait for a migration's turn is told from one for a shared file, and a migration over the round's limit is one left
# out for that, in the words of either limit when the run gave no kind.
f=$s/workflows/wf_1.json
jq '(.result.measured.built[] | select(.number == 3)) |= (.after = [1, 2] | .after_migration = [1]) | .result.dropped += [{"number": 5, "why": "second migration"}, {"number": 6, "why": "more migrations than BATCH_MIGRATIONS takes (3)"}]' "$tmp/whole.json" >"$f"
tally --batch "$B5"
check "a build that shares a file, then waits its migration's turn: each wait apart" q '.issues[] | select(.issue == 3) | .wait_shared_files_s == 206 and .wait_migration_s == 95 and .wait_blocker_s == 0 and .wait_slot_s == 1'
check "  one whose version said nothing of a migration has none" q '.issues[] | select(.issue == 2) | .wait_migration_s == 0'
check "  what the limit left out counts as migration, whatever the limit" q '.run.left == {"owner-answer": 1, "migration": 2}'
cp "$tmp/whole.json" "$f"

# A run file of another shape, or none: less is known, and nothing fails.
for odd in '{"workflowProgress":{"a":1},"result":["x"],"startTime":"noon","logs":7,"args":"1"}' '[]' 'not json' ''; do
    if [[ -n $odd ]]; then printf '%s' "$odd" >"$s/workflows/wf_1.json"; else rm "$s/workflows/wf_1.json"; fi
    tally --batch "$B5"
    check "run file '${odd:0:12}': times come from the transcripts" test "$rc" = 0 && check "  " q '.run.seconds > 0 and .run.findings == 5 and .run.steps == 27'
done

# Another project's round of the same id isn't this one's.
d6=$(printf '%s\n' 'build #99 b99' | run other "$B2")
printf '{"cwd":"/somewhere/else"}\n' >"$d6/agent-aid.jsonl"
tally --batch "$B2"
check "another project's batch of the same id is left out" q '.run.journals == 1 and [.issues[].issue] == [20]'

# --import: every batch with files, the panel's or not, in the shapes earlier versions wrote; once, and never sent.
B7=2031-02-03-7
d7=$(printf '%s\n' 'spec core r1 o1' 'refute core.0 r1 o2' 'fix #7 o3' | run s7 "$B7")
sed -i.bak 's/"exit":0,"out":"'"$B7"'"/"ok":true,"line":"'"$B7"'"/' "$d7/journal.jsonl" && rm "$d7/journal.jsonl.bak"
printf '%s\n' '{"type":"result","key":"k1","result":{"findings":[{"file":"a","line":1,"finding":"x"}]}}' '{"type":"result","key":"k2","result":{"refuted":false,"why":"y"}}' '{"type":"result","key":"k3","result":{"fixed":["core.0 r1"],"not_fixed":[]}}' >>"$d7/journal.jsonl"
agent "$d7" o1 claude-opus 1 1 2031-02-03T10:00:00Z 2031-02-03T10:10:00Z
touch -t 203001010000 "$d7/journal.jsonl"
mkdir -p "$BATCH_JOURNALS_DIR/-proj/s7/workflows"
jq -n --arg b "$B7" '{result: {batch: $b, jev_down: {why: "HTTP 402", back: false, decisions: 2}}}' >"$BATCH_JOURNALS_DIR/-proj/s7/workflows/wf_1.json"
rm -rf "$state/history" "$state/tally" "$spool"
find "$BATCH_JOURNALS_DIR" -name journal.jsonl -exec touch -t 202001010000 {} +
touch "$d4/journal.jsonl"
tally --import
check "--import: every batch whose files are there" q '(.imported | length) == 5 and .failed == []' && check "  but one that may still run" q '.running == ["'"$B4"'"]'
check "  an earlier version's answers are read" test "$(jq -c '[.imported, .outcome, (.findings | map(.id, .fate))]' "$state/history/$B7.json")" = '[true,"unfinished",["core.0 r1","fixed"]]'
check "  why Jev didn't answer, from the run's own result, for a round the panel doesn't hold" test "$(jq '.jev_down == {"why": "HTTP 402", "back": false, "decisions": 2}' "$state/history/$B7.json")" = true
check "  nothing is sent" test ! -e "$spool"
before=$(find "$state/history" -type f -exec cksum {} + | sort)
tally --import
check "again: nothing new" q '.imported == [] and (.kept | length) == 5' && check "  nothing changed" test "$before" = "$(find "$state/history" -type f -exec cksum {} + | sort)"
tally --pending --send
check "an imported round is never sent" q 'all(.[]; .batch == "'"$B4"'" or (.run.plugin == "abcdef012345"))'
tally --import --send
check "--import with --send: exit 2" test "$rc" = 2

# A round that ended over a week ago is kept, not sent.
B8=2020-02-03-1
d8=$(printf '%s\n' 'build #8 b8' | run s8 "$B8")
agent "$d8" b8 claude-opus 1 1 2020-02-03T10:00:00Z
jq --argjson r "{\"batch\": \"$B8\", \"outcome\": \"clean\", \"merged\": [8], \"stuck\": []}" '.rounds += [$r]' "$state/panel.json" >"$tmp/p" && mv "$tmp/p" "$state/panel.json"
tally --batch "$B8" --send
check "an old round is kept and not sent" q '.kept and .sent == false'

tally --batch 2031-02-03-9
check "a batch with no journal: exit 1" test "$rc" = 1 && check "  says so" grep -q "no workflow journal" "$tmp/err"
tally --batch 'x;y'
check "a bad id: exit 2" test "$rc" = 2
tally
check "no --batch, --pending or --import: exit 2" test "$rc" = 2

echo "test tally: $checks checks, $failures failures"
[[ $failures == 0 ]]
