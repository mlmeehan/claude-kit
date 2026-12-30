#!/usr/bin/env bash
# Tests what batch-tally keeps and sends of a round's escalations (lib/escalations.py): a round's journal and the
# panel's log written here, a fake gh for what became of the PR, and a collector that refuses every post, so the records
# stay in the spool. The log's own events are tests/batch/panel.sh's. Words that must never be sent start SECRET.
set -uo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
export BATCH_JOURNALS_DIR=$tmp/projects BATCH_OTLP_URL=http://127.0.0.1:9/v1/logs BATCH_GH=$tmp/gh
state=$XDG_STATE_HOME/batch/testproj
spool=$state/telemetry/spool.jsonl
log=$state/escalations.jsonl
mkdir -p "$state"
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1 (exit $rc, err '$(cat "$tmp/err")', file $(jq -c '.escalations | map(del(.question, .options))' "$file" 2>&1 | head -c 1500))"; fi; }
tally() { "$root/batch-tally" "$@" >"$tmp/out" 2>"$tmp/err"; rc=$?; }
f() { jq -e "$1" "$file" >/dev/null 2>&1; }
sent() { jq -rs '[.[] | select(.event == "batch_escalation")] | '"$1" "$spool" 2>/dev/null; }
cat >"$tmp/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$(dirname "$0")/gh_calls"
cat "$(dirname "$0")/pr.json" 2>/dev/null || { echo "gone" >&2; exit 1; }
EOF
chmod +x "$tmp/gh"

# The round ran for ten minutes from now - 1200: #1 settled, #2 escalated by Jev, #3 its Decider died, #4 left
# unanswered, #5 a task, #6 sent by the Decider alone, #7 nothing to build.
B=2031-02-03-1 now=$(date +%s) start=$(($(date +%s) - 1200))
file=$state/history/escalations/$B.json
d=$BATCH_JOURNALS_DIR/-proj/s1/subagents/workflows/wf_1
mkdir -p "$d"
python3 - "$d" "$B" "$start" <<'EOF'
import json, sys
from datetime import datetime, timezone
d, batch, start = sys.argv[1], sys.argv[2], int(sys.argv[3])
def choice(i): return {"id": i, "kind": "question", "question": f"SECRET question {i}?"}
def route(why, **p): return {"owner": bool(why), "why": why, "sources_settle": False, "scores": p}
def esc(i): return {"id": i, "question": f"SECRET question {i}?", "recommendation": "SECRET rec", "options": ["SECRET a", "SECRET b"], "recommended": 1, "why": "SECRET why"}
steps = [
    ("batch id", {"exit": 0, "out": batch}),
    ("triage #1", {"number": 1, "decisions": [choice("SECRET-one")]}),
    ("decide #1", {"settled": [{"id": "SECRET-one", "answer": "SECRET yes", "sources": ["SECRET quote"]}], "escalate": [], "jev": {"SECRET-one": route([], policy=0.1)}}),
    ("triage #2", {"number": 2, "decisions": [choice("SECRET-two")]}),
    ("decide #2", {"settled": [], "escalate": [esc("SECRET-two")], "jev": {"SECRET-two": route(["policy", "product_direction"], policy=0.33, product_direction=0.9)}}),
    ("triage #3", {"number": 3, "decisions": [choice("D")]}),
    ("decide #3", None),
    ("triage #4", {"number": 4, "decisions": [choice("D"), {"id": "T", "kind": "task", "question": "SECRET buy"}]}),
    ("decide #4", {"settled": [], "escalate": [], "jev": {}}),
    ("triage #6", {"number": 6, "decisions": [choice("D"), choice("E")]}),
    ("decide #6", {"settled": [], "escalate": [esc("D"), esc("E")], "jev": {"D": route([], policy=0.2), "E": {"skipped": "Jev is off", "owner": True}}}),
    ("triage #7", {"number": 7, "decisions": []}),
    ("build #2", {"number": 2, "status": "done"}),
    ("fix r1", {"fixed": [], "not_fixed": [], "undecided": [{"id": "0 r1", "issue": 1, "question": "SECRET keep?", "recommendation": "SECRET r", "sources": []},
                                                            {"id": "1 r1", "issue": 1, "question": "SECRET drop?", "recommendation": "SECRET r", "sources": []}]}),
    ("decide #1 r1", {"settled": [{"id": "review-1-r1", "answer": "SECRET no", "sources": ["SECRET q"]}], "escalate": [esc("review-0-r1")], "jev": {"review-0-r1": route(["product_direction"], product_direction=0.7)}}),
    ("gate", {"passed": True}),
]
with open(f"{d}/journal.jsonl", "w") as j:
    for n, (label, answer) in enumerate(steps):
        at = start + 600 if label == "gate" else start + 300 if label == "build #2" else start + 400 if label.endswith(" r1") else start + n
        j.write(json.dumps({"type": "started", "key": f"k{n}", "agentId": f"a{n}", "label": label, "phase": "x"}) + "\n")
        if answer is not None:
            j.write(json.dumps({"type": "result", "key": f"k{n}", "agentId": f"a{n}", "result": answer}) + "\n")
        with open(f"{d}/agent-a{n}.jsonl", "w") as t:
            stamp = datetime.fromtimestamp(at, timezone.utc).isoformat()
            t.write(json.dumps({"type": "assistant", "timestamp": stamp, "message": {"id": f"m{n}", "model": "m", "usage": {"output_tokens": 1}}}) + "\n")
EOF
# asked UID ISSUE ID KIND; done_ UID AT CHOICE: lines of the panel's log.
asked() { jq -nc --arg u "$1" --argjson i "$2" --arg q "$3" --arg k "$4" --arg b "$B" --argjson at "$((start + 100))" '{event: "asked", uid: $u, issue: $i, id: $q, kind: $k, batch: $b, at: $at, question: "SECRET q", options: ["SECRET a", "SECRET b"], recommendation: "SECRET b", recommended: 1, why: "SECRET"}' >>"$log"; }
done_() { jq -nc --arg u "$1" --argjson at "$2" --arg c "$3" '{event: "answered", uid: $u, at: $at, answer: "SECRET answer", choice: $c, noted: false}' >>"$log"; }
asked 2.1 2 SECRET-two question
asked 3.2 3 D question
asked 4.3 4 D-2 question
asked 4.4 4 T task
asked 6.5 6 D question
asked 6.6 6 E question
asked 7.7 7 not-ready notready
done_ 2.1 $((start + 200)) recommended
echo '{"event": "asked", "uid": "9.9", "issue": 9, "id": "D", "kind": "question", "batch": "2031-02-03-2", "at": 1}' >>"$log"
echo 'half a li' >>"$log"
jq -n --arg b "$B" '{rounds: [{batch: $b, outcome: "escalated", pr: 40, merged: [2], stuck: [], reasons: ["touches the owner'"'"'s list: SECRET/path"], plugin: "abcdef012345"}]}' >"$state/panel.json"

echo '{"state": "OPEN", "mergedAt": null, "closedAt": null}' >"$tmp/pr.json"
tally --pending --send
check "a round's escalations are kept beside its record" test "$rc" = 0 -a -s "$file"
check "  every one it asked, and the PR it left, no other round's" f '[.escalations[].uid] == ["pr40", "2.1", "3.2", "4.3", "4.4", "6.5", "6.6", "7.7"]'
check "  why each went to the owner" f '[.escalations[].topics | join("+")] == ["owner-paths", "policy+product_direction", "decider-died", "decider-unanswered", "task", "decider", "no-jev", "nothing-to-build"]'
check "  Jev's probabilities" f '.escalations[1].scores == {"policy": 0.33, "product_direction": 0.9}'
check "  an answer in time for the round" f '.escalations[1] | .joined and .outcome == "answered" and .choice == "recommended"'
check "  the rest open" f '[.escalations[] | select(.outcome == "open")] | length == 7'
check "  what was settled without the owner, its words and scores" f '.decisions[0] | .outcome == "settled" and .answer == "SECRET yes" and .sources == ["SECRET quote"] and .scores.policy == 0.1'
check "  with BATCH_SETTLE_TOPICS empty, nothing but that" f '.decisions[0] | keys == ["answer", "id", "issue", "outcome", "question", "scores", "sources", "sources_settle", "topics"] and .topics == []'
check "  readable by its owner alone" test -z "$(find "$state/history" -perm -040 -o -perm -004)"
check "the round's telemetry counts them" test "$(jq -rs '.[] | select(.event == "batch_run") | [."asked.question", ."asked.task", ."asked.pr", ."decisions.settled", ."decisions.escalated", ."decisions.died", ."decisions.unanswered"] | join(" ")' "$spool")" = "5 1 1 2 4 1 1"
check "one that ended is sent" test "$(sent 'map(.escalation) | join(" ")')" = 2.1
check "  with its kind, which the record's own doesn't hide" test "$(sent '.[0] | "\(.asked_kind) \(.kind)"')" = "question batch"
check "  with its wait, topics and choice" test "$(sent '.[0] | [.wait_s, .topics, .choice, .joined, ."scores.policy", .issue] | join(" ")')" = "100 policy,product_direction recommended true 0.33 2"

before=$(cksum "$file")
tally --pending --send
check "nothing new: the file stays as it is, and nothing is sent again" test "$(cksum "$file")" = "$before" -a "$(sent length)" = 1

# The owner answers later, changes one, skips another, and merges the PR.
done_ 3.2 $((now - 60)) own
done_ 3.2 $((now - 30)) option
jq -nc --argjson at "$((now - 50))" '{event: "skipped", uid: "4.3", at: $at}' >>"$log"
jq -nc '{event: "asked-again", uid: "6.5", at: 5, batch: "2031-02-03-2", question: "SECRET reworded"}' >>"$log"
jq -nc --arg t "$(python3 -c 'import datetime,sys; print(datetime.datetime.fromtimestamp(int(sys.argv[1]), datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))' $((now - 10)))" '{state: "MERGED", mergedAt: $t, closedAt: $t}' >"$tmp/pr.json"
record=$(cksum "$state/history/$B.json")
tally --pending --send
check "a PR merged later: when GitHub says" f ".escalations[0] | .outcome == \"merged\" and .ended_at == $((now - 10))"
check "  an answer changed keeps the time of the first" f ".escalations[2] | .changed and .choice == \"option\" and .ended_at == $((now - 60)) and (.joined | not)"
check "  one asked again is the same one, from when it was first asked" f ".escalations[5] | .asked_again == [\"2031-02-03-2\"] and .asked_at == $((start + 100)) and .outcome == \"open\""
check "  each sent once, as it ended" test "$(sent 'map(.escalation) | sort | join(" ")')" = "2.1 3.2 4.3 pr40"
check "  the round's own record is left alone" test "$(cksum "$state/history/$B.json")" = "$record"
: >"$tmp/gh_calls"
tally --pending --send
check "a PR that ended isn't read again" test ! -s "$tmp/gh_calls"
check "no words are sent" test "$(grep -c SECRET "$spool")" = 0

# Skipped, then taken back and answered: sent again, as it ended.
jq -nc --argjson at "$((now - 5))" '{event: "back", uid: "4.3", at: $at}' >>"$log"
tally --pending --send
check "a skip taken back is open again, and nothing is sent" f '.escalations[3].outcome == "open"' && check "  nothing sent" test "$(sent length)" = 4
done_ 4.3 $((now - 4)) recommended
tally --pending --send
tally --pending --send
check "  answered, it is sent once more" test "$(sent 'map(select(.escalation == "4.3") | .outcome) | join(" ")')" = "skipped answered"

# Ten PRs left open for good never keep a newer round's from being read.
for i in $(seq 1 11); do
    jq --arg b "2031-01-0$((i % 9 + 1))-$i" '.batch = $b | .escalations = [.escalations[0] | .batch = $b | .pr = 900 | .outcome = "open" | .ended_at = null]' "$file" >"$state/history/escalations/2031-01-0$((i % 9 + 1))-$i.json"
    echo '{}' >"$state/history/2031-01-0$((i % 9 + 1))-$i.json"
done
jq '.escalations[0] |= (.outcome = "open" | .ended_at = null | del(.sent))' "$file" >"$tmp/p" && mv "$tmp/p" "$file"
tally --pending --send
check "the newest round's PR is read first, ten a call" test "$(head -1 "$tmp/gh_calls" | cut -d' ' -f3)" = 40 -a "$(wc -l <"$tmp/gh_calls" | tr -d ' ')" = 10
rm "$state"/history/2031-01-* "$state"/history/escalations/2031-01-*

# Which option a recommendation means, and what an answer read from its text alone is.
PYTHONPATH=$plugin/lib python3 - >"$tmp/out" 2>"$tmp/err" <<'EOF'
from escalations import choice, recommended as r
long = "Ask twice: the first tap arms it, the second ends"
assert r([long, "Hold"], long + ". It can't be hit by accident") == 0
assert r(["As recommended: one name", "Both"], "Show one name, since it is shorter") == 0
assert r(["Both", "Neither"], "Both names are wrong") is None
assert r(["Yes", "Yes, all"], "Yes, all. It is simpler") is None
assert r(["(a) x", "(b) y"], "(b) since z") == 1
q = {"options": ["Ask", "Hold"], "recommendation": "Ask. Then wait", "recommended": None}
assert choice(q, "Ask. Then wait") == ("recommended", False)
assert choice(q, "Ask. Then wait. today") == ("recommended", True)
assert choice(q, "Hold") == ("unknown", False)
assert choice({**q, "recommended": 0}, "Hold. please") == ("option", True)
EOF
rc=$?
check "which option is the recommended one, and the kinds of answer" test "$rc" = 0

# GitHub down is a warning, and the rest is still kept.
rm -rf "$state/history" "$state/tally" "$spool" "$tmp/pr.json"
tally --pending --send
check "GitHub unread: a warning, exit 0" test "$rc" = 0 && check "  says so" grep -q "whether the owner merged wasn't read: PR #40" "$tmp/err"
check "  the PR stays open, the rest is kept" f '.escalations[0].outcome == "open" and (.escalations | length) == 8'

# Before the log: questions in the panel's state alone, and reasons with no kind. Imported, and never sent.
rm -rf "$state/history" "$state/tally" "$spool" "$log"
jq --arg b "$B" --argjson at "$((start + 100))" '.rounds[0] |= (del(.plugin) | .reasons += ["gate: SECRET"]) | .issues = {"2": {questions: [
  {id: "SECRET-two", kind: "question", options: ["(a) SECRET x", "(b) SECRET y"], recommendation: "(b) since SECRET", batch: $b, asked_at: $at, answer: "(b) SECRET y. and more", answered_at: ($at + 50)},
  {id: "Z", kind: "question", options: ["SECRET x"], recommendation: "", batch: $b, asked_at: $at, answer: "SECRET mine", answered_at: ($at + 60)}]},
  "3": {skipped: true, questions: [{id: "D", kind: "question", options: [], recommendation: "r", batch: $b, asked_at: $at, answer: ""}]}}' "$state/panel.json" >"$tmp/p" && mv "$tmp/p" "$state/panel.json"
touch -t 202001010000 "$d/journal.jsonl" # not still running
tally --import
check "--import: the panel's old questions" f '[.escalations[1:][] | "\(.outcome) \(.choice) \(.noted)"] == ["answered recommended true", "answered own false", "skipped null false"]'
check "  a round that gave no kinds: its reasons'" f '.escalations[0].topics == ["owner-paths", "problem"]'
jq --arg b "$B" '{issues: {"6": {questions: [{id: "E", kind: "question", options: [], recommendation: "r", batch: $b, asked_at: 7, answer: "r", answered_at: 9}]}}}' <<<null >"$tmp/old.json"
tally --import --panel "$tmp/old.json"
check "--panel: an earlier copy's questions join them" f '[.escalations[] | select(.issue == 6) | "\(.topics[0]) \(.choice)"] == ["no-jev recommended"] and (.escalations | length) == 5'
tally --import
check "  and stay when it isn't named" f '.escalations | length == 5'
tally --pending --panel "$tmp/old.json"
check "  it goes with --import alone: exit 2" test "$rc" = 2
tally --pending --send
check "  never sent" test "$(sent length)" = 0

# A question the review raised, answered before the round ended: in time for it, though its issue was built long before.
rm -rf "$state/history" "$state/tally" "$spool" "$log"
asked 1.8 1 review-0-r1 question
done_ 1.8 $((start + 450)) recommended
asked 1.9 1 review-2-r1 question
done_ 1.9 $((now - 5)) own
jq -n --arg b "$B" '{rounds: [{batch: $b, outcome: "escalated", pr: 40, merged: [1], stuck: [], reasons: ["x"], plugin: "abcdef012345"}]}' >"$state/panel.json"
tally --pending --send
check "a review's question says why it went to the owner, and that it was answered in time" f '.escalations[] | select(.uid == "1.8") | .topics == ["product_direction"] and .joined'
check "  one answered after the round ended wasn't" f '.escalations[] | select(.uid == "1.9") | .outcome == "answered" and (.joined | not)'
check "  what the review's Decider settled is kept, with the fixer's question" f '.decisions[] | select(.id == "review-1-r1") | .outcome == "settled" and .question == "SECRET drop?"'
check "  and triage's settled choice on the same issue stays settled" f '.decisions[] | select(.id == "SECRET-one") | .outcome == "settled"'
check "  no words are sent" test "$(grep -c SECRET "$spool")" = 0

# The ids carry the batch's, and a round with Jev off: what its Decider settled went to the owner.
rm -rf "$state/history" "$state/tally" "$spool" "$log"
python3 - "$d/journal.jsonl" "$B" <<'EOF'
import sys
p, batch = sys.argv[1:]
s = open(p).read()
for k in ("0", "1"):
    s = s.replace(f'"review-{k}-r1"', f'"review-{batch}-{k}-r1"')
open(p, "w").write(s)
EOF
asked 1.8 1 "review-$B-0-r1" question
done_ 1.8 $((start + 450)) recommended
jq -n --arg b "$B" '{rounds: [{batch: $b, outcome: "escalated", pr: 40, merged: [1], stuck: [], reasons: ["x"], plugin: "abcdef012345"}]}' >"$state/panel.json"
tally --pending --send
check "an id with its batch's in it is the same question" f '(.escalations[] | select(.uid == "1.8") | .topics == ["product_direction"] and .joined) and (.decisions[] | select(.id == "review-'"$B"'-1-r1") | .outcome == "settled" and .question == "SECRET drop?")'
check "  found once" f '[.decisions[] | select(.issue == 1)] | length == 3'
rm -rf "$state/history" "$state/tally" "$spool"
mkdir -p "$BATCH_JOURNALS_DIR/-proj/s1/workflows"
jq -n --arg b "$B" '{result: {batch: $b, outcome: "escalated", measured: {jev: false}}}' >"$BATCH_JOURNALS_DIR/-proj/s1/workflows/wf_1.json"
tally --pending --send
check "with Jev off, what the Decider settled went to the owner" f '[.decisions[] | select(.outcome == "settled")] == [] and ([.decisions[] | select(.id == "SECRET-one")][0] | .outcome == "escalated" and .topics == ["no-jev"] and .answer == "")'

# With BATCH_SETTLE_TOPICS on, the workflow's result says what it ruled on each decision its Decider settled: one the
# setting settled is told apart from the others, and one Jev's route didn't let settle went to the owner.
rm -rf "$state/history" "$state/tally" "$spool"
python3 - "$d/journal.jsonl" <<'EOF'
import json, sys
rows = [json.loads(x) for x in open(sys.argv[1])]
for e in rows:
    jev = e["result"].get("jev", {}) if e["type"] == "result" else {}
    if "SECRET-one" in jev:
        jev["SECRET-one"] = {"owner": True, "why": ["product_direction"], "sources_settle": False, "scores": {"policy": 0.1, "product_direction": 0.9}}
        e["result"]["settled"].append({"id": "plain", "answer": "SECRET as the doc says", "sources": []})
        jev["plain"] = {"owner": False, "why": [], "sources_settle": True, "scores": {"policy": 0.1, "product_direction": 0.2}}
open(sys.argv[1], "w").write("".join(json.dumps(e) + "\n" for e in rows))
EOF
jq -n --arg b "$B" '{result: {batch: $b, outcome: "escalated", measured: {jev: true, rulings: [{number: 1, id: "SECRET-one", by: "setting", setting: "BATCH_SETTLE_TOPICS=product_direction"}, {number: 1, id: "plain", by: "decider"},
  {number: 1, id: "review-\($b)-1-r1", by: "owner"}]}}}' >"$BATCH_JOURNALS_DIR/-proj/s1/workflows/wf_1.json"
tally --pending --send
kept=$state/history/escalations/$B.json
asked_before=$(jq '.escalations | length' "$kept")
check "a decision BATCH_SETTLE_TOPICS settled says so, with its topic" f '.decisions[] | select(.id == "SECRET-one") | .outcome == "settled" and .setting == "BATCH_SETTLE_TOPICS=product_direction" and .topics == ["product_direction"] and .answer == "SECRET yes" and .scores.product_direction == 0.9'
check "  one settled as without it doesn't" f '.decisions[] | select(.id == "plain") | .outcome == "settled" and (has("setting") | not) and .topics == []'
check "  one the workflow sent to the owner all the same was escalated" f '.decisions[] | select(.id == "review-'"$B"'-1-r1") | .outcome == "escalated" and .answer == "" and .topics == ["no-jev"] and (has("setting") | not)'
# Jev answered for some Deciders of the round and not for others: what one without it settled went to the owner, and any
# route it gives is no word of Jev's. What the others settled stands, and how many went to the owner is the log's alone.
cp "$BATCH_JOURNALS_DIR/-proj/s1/workflows/wf_1.json" "$tmp/wf.kept"
rm -rf "$state/history" "$state/tally" "$spool"
jq '.result.measured += {rulings: [], without_jev: [{number: 1, id: "SECRET-one"}]}' "$tmp/wf.kept" >"$BATCH_JOURNALS_DIR/-proj/s1/workflows/wf_1.json"
tally --pending --send
check "with Jev down for one Decider, what it settled went to the owner" f '.decisions[] | select(.id == "SECRET-one") | .outcome == "escalated" and .topics == ["no-jev"] and .answer == "" and .scores == {}'
check "  what another settled stands" f '.decisions[] | select(.id == "plain") | .outcome == "settled"'
check "  and as many are counted as before" test "$(jq '.escalations | length' "$kept")" = "$asked_before"
rm -rf "$state/history" "$state/tally" "$spool"
cp "$tmp/wf.kept" "$BATCH_JOURNALS_DIR/-proj/s1/workflows/wf_1.json"
jq -nc --arg b "$B" '{event: "differs", uid: null, batch: $b, issue: 1, id: "SECRET-one", note: "SECRET other", on: true, at: 9}' >>"$log"
tally --pending --send
check "  the owner's mark on it is kept beside that" f '.decisions[] | select(.id == "SECRET-one") | .setting == "BATCH_SETTLE_TOPICS=product_direction" and .differs.note == "SECRET other"'
check "  no words are sent" test "$(grep -c SECRET "$spool")" = 0

echo "test escalations: $checks checks, $failures failures"
[[ $failures == 0 ]]
