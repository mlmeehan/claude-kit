#!/usr/bin/env bash
# Tests batch-panel (the batch workflow's control panel) and batch-next (what its run does next), against a
# fake gh and a fake batch-scope.
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
server=
trap '[[ -z $server ]] || kill "$server" 2>/dev/null; rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1"; fi; }

# The scripts run from a copy, beside a scope that prints what the test says.
mkdir -p "$tmp/p/bin" "$tmp/p/lib" "$tmp/state"
cp "$root"/batch-panel "$root"/batch-next "$tmp/p/bin/"
cp "$plugin"/lib/panel.html "$plugin"/lib/common.py "$tmp/p/lib/"
cat >"$tmp/p/bin/batch-scope" <<'EOF'
import os, sys
fix, a = os.environ["FIX"], sys.argv[1:]
open(fix + "/scoped", "a").write(" ".join(a) + "\n")
if os.path.exists(fix + "/gh_down"): sys.exit("HTTP 500")
p = fix + ("/on.json" if "--on" in a else "/scope.json")
print(open(p).read() if os.path.exists(p) else '{"order": [], "skipped": [], "finished": [], "done": []}')
EOF
cat >"$tmp/p/bin/batch-leaf" <<'EOF'
import os, sys
open(os.environ["FIX"] + "/leaf", "a").write(" ".join(sys.argv[1:]) + "\n")
print('{"kept": [{"issue": 70, "branch": "batch-x/unfinished-70"}, {"issue": 71, "branch": "batch-x/unfinished-71"}], "stray": [{"issue": 70, "branch": "70-batch-x"}]}')
EOF
cat >"$tmp/p/bin/batch-parents" <<'EOF'
import os, sys
open(os.environ["FIX"] + "/parents", "a").write(" ".join(sys.argv[1:]) + "\n")
p = os.environ["FIX"] + "/after.json"
if os.path.exists(p): os.replace(p, os.environ["FIX"] + "/scope.json")
EOF
cat >"$tmp/gh" <<'EOF'
#!/usr/bin/env python3
import json, os, sys
fix, a = os.environ["FIX"], sys.argv[1:]
if os.path.exists(fix + "/gh_down"): sys.exit("HTTP 500")
open(fix + "/gh_calls", "a").write(" ".join(a) + "\n")
if a[:2] == ["issue", "view"] and a[-1] == "state": print(json.dumps({"state": "CLOSED" if a[2] == "70" else "OPEN"}))
elif a[:2] == ["issue", "view"]: print(json.dumps({"body": open(fix + "/body").read()}))
elif a[:2] == ["issue", "edit"]: open(fix + "/body", "w").write(sys.stdin.read())
elif a[:2] == ["pr", "list"]: print(open(fix + "/prs.json").read())
elif a[:2] == ["issue", "list"]: print('[{"number": 5}, {"number": 6}]')
EOF
chmod +x "$tmp/gh"
echo '[]' >"$tmp/prs.json"
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
export FIX=$tmp BATCH_GH=$tmp/gh BATCH_STATE=$tmp/state BATCH_PANEL_PORT=$port BATCH_PANEL_OPEN=0 BATCH_NEXT_POLL_S=1
panel() { python3 "$tmp/p/bin/batch-panel" "$@" >"$tmp/out" 2>"$tmp/err"; }
st() { python3 -c "import json; d=json.load(open('$tmp/state/panel.json')); print($1)"; }
is() { [[ $(st "$1") == "$2" ]] || { echo "  $1 = $(st "$1"), want $2" >&2; return 1; }; }
q='[{"id":"D1","kind":"question","question":"Which one?","options":["a","b"],"recommendation":"a","why":"w"}]'
# ask N TITLE BATCH QUESTIONS: batch-panel ask, its JSON as one base64 argument, as the workflow sends it.
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
ask() {
    local j
    j=$(jq -nc --arg t "$2" --arg b "$3" --argjson q "$4" '{title: $t, batch: $b, questions: $q}')
    panel ask --issue "$1" --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
}

# --- the commands
ask 7 "It's a café ✓" B1 "$q"
check "ask exits 0" test $? = 0
check "a UTF-8 title survives" is "d['issues']['7']['title']" "It's a café ✓"
check "ask keeps the question, open" is "[(x['id'], x['answer']) for x in d['issues']['7']['questions']]" "[('D1', '')]"
ask 7 t B2 "${q/Which one/Which two}"
check "asking again rewords it" is "[x['question'] for x in d['issues']['7']['questions']]" "['Which two?']"
for bad in 'x' '[]' '{}' '[{"id":"D1"}]' '[{"id":"a b","question":"q"}]' '[{"id":"D1","question":"q","kind":"z"}]'; do
    j="{\"title\": \"t\", \"questions\": $bad}"
    panel ask --issue 8 --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
    check "questions $bad are refused" test $? = 1
done
panel ask --issue 8 --b64 "$(b64 "$q")" --sum "$(sumof "$q")"
check "questions not in an object are refused" test $? = 1
panel ask --issue 8 --b64 'not base64!' --sum 1:00000000
check "an argument that isn't base64 is refused" test $? = 1
# A character the command agent retyped wrong: still base64, still JSON, another question. The sum refuses it, for
# each command that takes one, before anything changes.
fix='{"title": "t", "batch": "B1", "questions": [{"id": "D1", "question": "Which box?"}]}'
panel ask --issue 8 --b64 "$(retyped "$fix")" --sum "$(sumof "$fix")"
check "ask: base64 that doesn't match its --sum exits 65" test $? = 65
check "saying so" grep -q "doesn't match its --sum" "$tmp/err"
panel ask --issue 8 --b64 "$(b64 "$fix")"
check "ask: base64 with no --sum exits 65" test $? = 65
check "and neither asks anything" is "'8' in d['issues']" "False"
fix='{"answers": [{"id": "D1", "question": "Which box?", "answer": "This", "sources": []}]}'
touch "$tmp/gh_calls"; cp "$tmp/gh_calls" "$tmp/gh_calls.was"
panel decided --issue 8 --b64 "$(retyped "$fix")" --sum "$(sumof "$fix")"
check "decided: base64 that doesn't match its --sum exits 65" test $? = 65
check "and calls GitHub for nothing" cmp -s "$tmp/gh_calls" "$tmp/gh_calls.was"
fix='{"batch": "Bx", "outcome": "merged", "stuck": []}'
panel round --b64 "$(retyped "$fix")" --sum "$(sumof "$fix")"
check "round: base64 that doesn't match its --sum exits 65" test $? = 65
check "and records nothing" is "any(x['batch'] == 'Bx' for x in d.get('rounds', []))" "False"
panel ask --issue 8 </dev/null
check "no JSON on stdin is refused" test $? = 1
panel ask --issue 8 --title t --questions "$q" </dev/null
check "questions on the command line are refused: issue text goes as base64" test $? = 2
check "a refused question changes nothing" is "'8' in d['issues']" "False"
r='{"batch":"B1","outcome":"escalated","stuck":[{"number":9,"why":"too hard"}]}'
panel round --b64 "$(b64 "$r")" --sum "$(sumof "$r")"
check "stuck once asks nothing" is "d['issues']['9']['questions']" "[]"
panel round <<<'{"batch":"B2","outcome":"escalated","stuck":[{"number":9,"why":"too hard"}]}'
check "stuck twice asks the owner" is "[x['kind'] for x in d['issues']['9']['questions']]" "['stuck']"
panel round <<<'{"batch":"B2","outcome":"merged","merged":[9]}'
check "a round is listed once" is "[x['batch'] for x in d['rounds']]" "['B1', 'B2']"
check "a merge clears the count" is "d['issues']['9']['attempts']" "0"
panel round <<<'{"batch":"B3","stuck":[{"why":"x"}]}'
check "a malformed round is refused" test $? = 1
panel round '{"batch":"B3"}' </dev/null
check "a round as plain JSON on the command line is refused" test $? = 2

# --- the server
panel up --issues 7 9
check "up exits 0" test $? = 0
check "up prints the address" grep -qx "http://localhost:$port" "$tmp/out"
check "up records the run's issues" is "d['goal']" "[7, 9]"
base=http://127.0.0.1:$port
pid() { curl -s "$base/api/version" | python3 -c 'import json,sys; print(json.load(sys.stdin)["pid"])'; }
server=$(pid)
panel up --issues 7
check "up again keeps the running server" test "$(pid)" = "$server"
echo '# other code' >>"$tmp/p/bin/batch-panel"
panel up --issues 7
check "up replaces one started from other code" test "$(pid)" != "$server"
server=$(pid)
token=$(curl -s "$base/" | sed -n "s/.*TOKEN='\([^']*\)'.*/\1/p")
check "the page carries a token" test ${#token} -gt 20
code() { curl -s -o "$tmp/out" -w '%{http_code}' "$@"; }
post() { code -X POST -H "Origin: $base" -H "X-Panel-Token: $token" "$base/api/$1" -d "$2"; }
check "the state is served" test "$(code "$base/api/state")" = 200
check "another host name is refused" test "$(code -H 'Host: evil.example' "$base/api/state")" = 403
check "a post with no token is refused" test "$(code -X POST -H "Origin: $base" "$base/api/pause" -d '{"paused":true}')" = 403
check "one from another page is refused" test "$(code -X POST -H 'Origin: https://evil.example' -H "X-Panel-Token: $token" "$base/api/pause" -d '{"paused":true}')" = 403
check "and neither changed anything" is "d['paused']" "False"
check "any other path is refused" test "$(code "$base/../panel.json")" = 404

# --- answers
printf 'Text.\r\n\r\n## Decided\r\n- old\r\n\r\n## Where\r\nhere' >"$tmp/body"
check "an answer is taken" test "$(post answer '{"issue":7,"id":"D1","answer":"b\n and more"}')" = 200
line="- $(date +%F), the owner (\`D1\`): Which two? **b and more**"
check "it is in the issue's Decided section, on one line" diff "$tmp/body" <(printf 'Text.\n\n## Decided\n- old\n%s\n\n## Where\nhere\n' "$line")
check "it is no longer open" is "d['issues']['7']['questions'][0]['answer']" "b and more"
check "it can be changed" test "$(post answer '{"issue":7,"id":"D1","answer":"a"}')" = 200
check "in place" test "$(grep -c '(.D1.)' "$tmp/body")$(grep -c '\*\*a\*\*' "$tmp/body")" = 11
mkdir -p "$tmp/state/live"
echo "{\"issue\":7,\"label\":\"build_#7\",\"started_at\":$(($(date +%s) + 5)),\"status\":\"running\"}" >"$tmp/state/live/x.json"
check "not once its issue builds" test "$(post answer '{"issue":7,"id":"D1","answer":"c"}')" = 409
ask 7 t B3 "$q"
check "an answered question asked again is a new one" is "[(x['id'], bool(x['answer'])) for x in d['issues']['7']['questions']]" "[('D1', True), ('D1-2', False)]"
check "an empty answer is refused" test "$(post answer '{"issue":7,"id":"D1-2","answer":"  "}')" = 409
check "so is one to no question" test "$(post answer '{"issue":7,"id":"D9","answer":"x"}')" = 409
touch "$tmp/gh_down"
check "GitHub down refuses the answer" test "$(post answer '{"issue":7,"id":"D1-2","answer":"x"}')" = 409
check "and keeps the question open" is "d['issues']['7']['questions'][1]['answer']" ""
rm "$tmp/gh_down"
: >"$tmp/body"
post answer '{"issue":7,"id":"D1-2","answer":"x"}' >/dev/null
check "a body with no Decided section gets one" grep -qx '## Decided' "$tmp/body"
ask 8 t B '[{"id":"not-ready","kind":"notready","question":"Nothing.","options":["Close the issue"]}]'
post answer '{"issue":8,"id":"not-ready","answer":"Close the issue"}' >/dev/null
check "an issue with nothing to build can be closed" grep -q '^issue close 8 --reason not planned' "$tmp/gh_calls"
ask 10 t B "$q"
panel answered --issues 7 8 10 11
check "answered: an issue whose every question is answered, not one closed, still open or never asked" grep -qx '{"answered": \[7\]}' "$tmp/out"
post skip '{"issue":7,"skip":true}' >/dev/null
check "an issue can be skipped" is "d['issues']['7']['skipped']" "True"
panel answered --issues 7
check "a skipped issue isn't answered" grep -qx '{"answered": \[\]}' "$tmp/out"
post skip '{"issue":7,"skip":false}' >/dev/null
post pause '{"paused":true}' >/dev/null
check "a run can be paused" is "d['paused']" "True"
panel answered --issues 7
check "nor is any while the run is paused" grep -qx '{"answered": \[\]}' "$tmp/out"

# --- what an action costs: the server reads the scope (with --status) when it starts, and not after an answer
reads() { grep -c -- --status "$tmp/scoped"; }
why() { curl -s "$base/api/state" | python3 -c 'import json,sys; print(*[x["why"] for x in json.load(sys.stdin)["scope"]["skipped"]], sep="|")'; }
ask 7 t B4 "${q/D1/D7}"
post skip '{"issue":9,"skip":true}' >/dev/null
echo '{"order": [], "skipped": [{"number": 7, "kind": "owner-question", "final": false, "why": "waits on the owner'"'"'s answer", "title": "t"}, {"number": 9, "kind": "owner-skipped", "final": true, "why": "skipped by the owner", "title": "t"}], "finished": [], "done": []}' >"$tmp/scope.json"
kill "$server"
sleep 0.5
panel up --issues 7
server=$(pid)
token=$(curl -s "$base/" | sed -n "s/.*TOKEN='\([^']*\)'.*/\1/p")
for _ in $(seq 50); do curl -s "$base/api/state" | grep -q '"github_at": [1-9]' && break; sleep 0.1; done
n=$(reads)
check "before an answer, the scope is as read" test "$(why)" = "waits on the owner's answer|skipped by the owner"
check "the answer is taken" test "$(post answer '{"issue":7,"id":"D7","answer":"x"}')" = 200
check "so is the skip's undoing" test "$(post skip '{"issue":9,"skip":false}')" = 200
sleep 1
check "neither reads the issues from GitHub again" test "$(reads)" = "$n"
check "and the page shows both" test "$(why)" = "answered: joins the round if it is still building, else the next|taken back in"
ask 8 t B4 '[{"id":"gone","kind":"notready","question":"Nothing.","options":["Close the issue"]}]'
post answer '{"issue":8,"id":"gone","answer":"Close the issue"}' >/dev/null
more() { for _ in $(seq 50); do [[ $(reads) -gt $n ]] && return; sleep 0.1; done; return 1; }
check "closing an issue does" more
rm "$tmp/scope.json"

# --- leftover work
seen() { for _ in $(seq 50); do curl -s "$base/api/state" | grep -q '"kept": \[{' && return; sleep 0.1; done; return 1; }
check "leftover work is shown" seen
check "a closed issue's can be deleted" test "$(post drop '{"branch":"batch-x/unfinished-70"}')" = 200
check "by the script" grep -qx 'drop batch-x/unfinished-70' "$tmp/leaf"
for b in batch-x/unfinished-71 70-batch-x main; do
    check "$b can't" test "$(post drop "{\"branch\":\"$b\"}")" = 409
done
kill "$server"; server=

# --- the Decider's answers
printf 'Text.' >"$tmp/body"
a='[{"id":"D1","question":"Which?","answer":"This","sources":["ADR-001"]},{"id":"D2","question":"","answer":"That","sources":[]}]'
j="{\"answers\": $a}"
panel decided --issue 7 --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
check "the Decider's answers go in the Decided section" diff "$tmp/body" <(printf "Text.\n\n## Decided\n- %s, the batch's Decider (\`D1\`): Which? **This** Sources: ADR-001\n- %s, the batch's Decider (\`D2\`): **That**\n" "$(date +%F)" "$(date +%F)")
panel decided --issue 7 <<<"{\"answers\": $a}"
check "once, the JSON on stdin as well" test "$(grep -c Decider "$tmp/body")" = 2
panel decided --issue 7 <<<"$a"
check "answers not in an object are refused" test $? = 1
for bad in x '{}' '[{"id":"D1"}]' '[1]'; do
    panel decided --issue 7 <<<"{\"answers\": $bad}"
    check "answers $bad are refused" test $? = 1
done

# --- ask takes the Decider's answers too: one call saves them and puts the questions to the owner
printf 'Text.' >"$tmp/body"
both=$(jq -nc --argjson q "${q/D1/D9}" '{title: "t", batch: "B5", questions: $q, answers: [{id: "D8", question: "Where?", answer: "Here", sources: []}]}')
panel ask --issue 11 --b64 "$(b64 "$both")" --sum "$(sumof "$both")"
check "ask with answers exits 0" test $? = 0
check "and says what it did, last" test "$(tail -1 "$tmp/out")" = '{"asked": 1, "saved": 1, "unsaved": ""}'
check "the answers are saved in the Decided section" grep -q "the batch's Decider (\`D8\`): Where? \*\*Here\*\*" "$tmp/body"
check "the questions are asked" is "[x['id'] for x in d['issues']['11']['questions']]" "['D9']"
j='{"title": "t", "batch": "B5", "questions": [], "answers": [{"id": "D8", "question": "Where?", "answer": "Here"}]}'
panel ask --issue 11 --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
check "answers alone are saved, once" test "$(tail -1 "$tmp/out")" = '{"asked": 0, "saved": 1, "unsaved": ""}'
check "once in the body" test "$(grep -c 'D8' "$tmp/body")" = 1
check "and leave the open questions as they are" is "[(x['id'], x['answer']) for x in d['issues']['11']['questions']]" "[('D9', '')]"
j=$(jq -c '.answers = [{id: "D8"}]' <<<"$both")
panel ask --issue 12 --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
check "an answer with no text is refused, and nothing is asked" test $? = 1
check "nothing" is "'12' in d['issues']" "False"
touch "$tmp/gh_down"
panel ask --issue 12 --b64 "$(b64 "$both")" --sum "$(sumof "$both")"
check "answers GitHub refuses are unsaved, and the questions still asked" test "$?/$(tail -1 "$tmp/out" | jq -c '[.asked, .saved, (.unsaved | length > 0)]')" = '0/[1,0,true]'
rm "$tmp/gh_down"

# --- what comes next
next() { (cd "$tmp" && timeout 20 python3 "$tmp/p/bin/batch-next" "$@") >"$tmp/out" 2>"$tmp/err"; }
says() { [[ $(cat "$tmp/out") == "$1" ]] || { echo "  got $(cat "$tmp/out" "$tmp/err")" >&2; return 1; }; }
A='{"issues": [7], "land": false, "batch": "2026-12-07-1", "base": "x"}'
next --args "$A"
check "paused waits" says '{"do": "wait", "why": ["paused on the panel"]}'
(sleep 1; python3 -c "import json; p='$tmp/state/panel.json'; d=json.load(open(p)); d['paused']=False; json.dump(d, open(p,'w'))") &
echo '{"order": [{"number": 1}], "skipped": [], "finished": []}' >"$tmp/scope.json"
next --wait --args "$A"
check "--wait goes on once the panel changes, with the run's own settings" says '{"do": "run", "args": {"issues": [7], "land": false}}'
echo '{"order": [], "skipped": [{"number": 1, "kind": "owner-question", "why": "waits on the owner'"'"'s answer"}, {"number": 2, "kind": "waits-skipped", "why": "waits on #1 (skipped)"}], "finished": []}' >"$tmp/scope.json"
next --args "$A"
check "an unanswered question waits" says "{\"do\": \"wait\", \"why\": [\"#1: waits on the owner's answer\"]}"
echo '{"order": [], "skipped": [{"number": 1, "kind": "open-pr", "why": "open PR #4 closes it"}], "finished": []}' >"$tmp/scope.json"
echo '{"order": [{"number": 2}], "skipped": [], "finished": []}' >"$tmp/on.json"
echo '[{"number": 3, "headRefName": "9-other", "labels": [{"name": "batch-passed"}]}, {"number": 4, "headRefName": "1-batch-2026-12-06-1", "labels": []}]' >"$tmp/prs.json"
next --args "$A"
check "nothing builds on a batch PR that didn't pass, or a PR that isn't a batch's" says '{"do": "wait", "why": ["#1: open PR #4 closes it"]}'
echo '[{"number": 6, "headRefName": "2-batch-2026-12-06-2", "labels": [{"name": "batch-passed"}]}, {"number": 4, "headRefName": "1-batch-2026-12-06-1", "labels": [{"name": "batch-passed"}]}]' >"$tmp/prs.json"
next --args "$A"
check "what needs a passed PR builds on it, the oldest first" says '{"do": "run", "args": {"issues": [7], "land": false, "base": "origin/1-batch-2026-12-06-1"}}'
rm "$tmp/on.json"
echo '{"order": [], "skipped": [{"number": 1, "kind": "owner-skipped", "why": "skipped by the owner"}, {"number": 2, "kind": "waits-skipped", "why": "waits on #1 (skipped)"}], "finished": []}' >"$tmp/scope.json"
next --args "$A"
check "only what the owner skipped is done" says '{"do": "done", "left": ["#1: skipped by the owner", "#2: waits on #1 (skipped)"]}'
echo '{"order": [], "skipped": [{"number": 1, "kind": "excluded", "why": "waits on the owner'"'"'s answer"}, {"number": 2, "kind": "branch", "why": "excluded"}], "finished": []}' >"$tmp/scope.json"
next --args "$A"
check "wait or done goes by the kind, never the words" says "{\"do\": \"wait\", \"why\": [\"#2: excluded\"]}"
echo '{"order": [], "skipped": [{"number": 1, "kind": "moon-phase", "why": "skipped by the owner"}], "finished": []}' >"$tmp/scope.json"
next --args "$A"
check "a kind batch-next doesn't know exits 1, never a guess" test $? = 1
echo '{"order": [], "skipped": [], "finished": [{"number": 7, "child": 71}]}' >"$tmp/scope.json"
echo '{"order": [{"number": 8}], "skipped": [], "finished": []}' >"$tmp/after.json"
next --args "$A"
check "a finished parent is closed" grep -qx 71 "$tmp/parents"
check "and the scope read again" says '{"do": "run", "args": {"issues": [7], "land": false}}'
next --args '{}'
check "with no issue named, the queue is asked, as the Selection step ranks it" grep -q '^--queue --max' "$tmp/scoped"
touch "$tmp/gh_down"
next --args '{}'
check "GitHub unreadable exits 1" test $? = 1
(sleep 1; rm "$tmp/gh_down") &
next --wait --args '{}'
check "--wait tries again" says '{"do": "run", "args": {}}'
next --args x
check "bad args exit 2" test $? = 2

echo "test panel: $checks checks, $failures failures"
[[ $failures == 0 ]]
