#!/usr/bin/env bash
# Tests batch-panel (the batch workflow's control panel) and batch-next (what its run does next), against a
# fake gh and a fake batch-scope.
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
server='' others=''
# Every server this file starts is the test copy's (its command names $tmp), or a fake whose pid is in others: all are
# stopped however the test ends, so no panel outlives it.
stop_all() {
    pkill -f "$tmp/p/bin/batch-panel serve" 2>/dev/null
    for p in $others; do kill "$p" 2>/dev/null; done
    # and gone before the test says it is done
    for _ in $(seq 30); do pgrep -f "$tmp/p/bin/batch-panel serve" >/dev/null || break; sleep 0.1; done
    rm -rf "$tmp"
}
trap stop_all EXIT
trap 'exit 1' INT TERM HUP
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1"; fi; }

# The scripts run from a copy, beside a scope that prints what the test says.
mkdir -p "$tmp/p/bin" "$tmp/p/lib" "$tmp/state"
cp "$root"/batch-panel "$root"/batch-next "$tmp/p/bin/"
cp "$plugin"/lib/panel.html "$plugin"/lib/common.py "$plugin"/lib/rounds.py "$plugin"/lib/escalations.py "$tmp/p/lib/"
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
elif a[0] == "pr":
    # What batch-land does to one PR of $FIX/prs.json: its draft, auto-merge and labels. ready_refused refuses the ready,
    # undo_refused the turn back into a draft.
    prs = json.load(open(fix + "/prs.json"))
    p = next(x for x in prs if x["number"] == int(a[2]))
    if a[1] == "view": print(json.dumps({k: p[k] for k in a[a.index("--json") + 1].split(",")}))
    elif a[1] == "ready":
        if os.path.exists(fix + ("/undo_refused" if "--undo" in a else "/ready_refused")): sys.exit("GraphQL: not allowed")
        p["isDraft"] = "--undo" in a
    elif a[1] == "merge" and "--disable-auto" in a: p["autoMergeRequest"] = None
    elif a[1] == "edit" and a[3] == "--add-label": p["labels"].append({"name": a[4]})
    elif a[1] == "edit" and a[3] == "--remove-label": p["labels"] = [x for x in p["labels"] if x["name"] != a[4]]
    else: sys.exit("the fake has no " + " ".join(a))
    json.dump(prs, open(fix + "/prs.json", "w"))
elif a[:2] == ["issue", "list"]: print('[{"number": 5}, {"number": 6}]')
elif a[0] == "api":
    # The PR's comments, $FIX/comments.json: listed 2 a page, as --paginate prints them; PATCH and POST change them.
    # comments_down fails every call, patch_refused only the PATCH.
    if os.path.exists(fix + "/comments_down"): sys.exit("HTTP 502")
    if a[1] == "repos/{owner}/{repo}":
        print(json.dumps({"owner": {"login": os.environ.get("OWNER", "own")}})); sys.exit()
    if a[1] == "user":
        print(json.dumps({"login": "me"})); sys.exit()
    if os.path.exists(fix + "/comments_flaky"):
        os.remove(fix + "/comments_flaky"); sys.exit("HTTP 502")
    p = fix + "/comments.json"
    cs = json.load(open(p)) if os.path.exists(p) else []
    if "-X" not in a:
        print("\n".join(json.dumps(cs[i:i + 2]) for i in range(0, len(cs), 2)) or "[]")
    elif a[a.index("-X") + 1] == "PATCH":
        if os.path.exists(fix + "/patch_refused"): sys.exit("HTTP 403")
        cid = int(a[a.index("-X") + 2].rsplit("/", 1)[1])
        for c in cs:
            if c["id"] == cid: c["body"] = json.load(sys.stdin)["body"]
        json.dump(cs, open(p, "w"))
    else:
        cs.append({"id": 100 + len(cs), "body": json.load(sys.stdin)["body"], "user": {"login": "own"}, "pr": a[a.index("-X") + 2]})
        json.dump(cs, open(p, "w"))
EOF
chmod +x "$tmp/gh"
echo '[]' >"$tmp/prs.json"
freeport() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
port=$(freeport)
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
check "  its version unknown where the plugin's folder and git don't say" is "d['rounds'][-1]['plugin']" None
mkdir "$tmp/0123456789ab" && cp -R "$tmp/p/bin" "$tmp/p/lib" "$tmp/0123456789ab/"
BATCH_LAND=gh BATCH_JEV_KEY_CMD='echo k' BATCH_OTLP_URL=http://127.0.0.1:9 BATCH_PANEL_URL=https://box.example.ts.net BATCH_PANEL_USERS=ann@example.com python3 "$tmp/0123456789ab/bin/batch-panel" round <<<'{"batch":"B2","outcome":"merged","merged":[9]}' >"$tmp/out" 2>"$tmp/err"
check "  an installed plugin's folder is named by its commit" is "d['rounds'][-1]['plugin']" 0123456789ab
check "  and the settings that shape a round" is "d['rounds'][-1]['settings']['BATCH_LAND']" gh
check "  none of them set, BATCH_SETTLE_TOPICS isn't there" is "'BATCH_SETTLE_TOPICS' in d['rounds'][-1]['settings']" False
BATCH_SETTLE_TOPICS=product_direction python3 "$tmp/0123456789ab/bin/batch-panel" round <<<'{"batch":"B2","outcome":"merged","merged":[9]}' >"$tmp/out" 2>"$tmp/err"
check "  set, it is: rounds with it and without it aren't compared" is "d['rounds'][-1]['settings']['BATCH_SETTLE_TOPICS']" product_direction
check "  never a key or an address" is "sorted(k for x in d['rounds'] for k in x['settings'] if k in ('BATCH_JEV_KEY_CMD', 'BATCH_OTLP_URL', 'BATCH_APP_ENV', 'BATCH_JEV_URL', 'BATCH_PANEL_URL', 'BATCH_PANEL_USERS'))" "[]"
check "a merge clears the count" is "d['issues']['9']['attempts']" "0"
panel round <<<'{"batch":"B2","outcome":"escalated","stuck":[{"number":11,"why":"once"}]}'
panel round <<<'{"batch":"B2","outcome":"escalated","stuck":[{"number":11,"why":"once"}]}'
check "the same batch recorded twice counts its stuck issue once" is "d['issues']['11']['attempts']" "1"
check "a round with no PR comments nothing, and says so last" bash -c "tail -1 '$tmp/out' | jq -e '.batch == \"B2\" and .recorded and .comment == \"none\"' >/dev/null && ! grep -q '^api' '$tmp/gh_calls'"

# The verdict comment: worked out here, failing closed, its issue text inert, upserted by its marker.
H=$(printf 'ab%.0s' $(seq 20)) O=$(printf 'f%.0s' $(seq 40))
# rnd OUTCOME REPORT [MORE]: a round of batch B5 on PR 9 with that outcome and report; the body it left.
rnd() {
    local j
    j=$(jq -nc --arg o "$1" --argjson r "$2" '{batch: "B5", outcome: $o, pr: 9, url: "u", merged: [1], reasons: ["a reason"], stuck: [], report: $r}')
    rm -f "$tmp/comments.json"
    panel round --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
}
body() { jq -r '.[-1].body' "$tmp/comments.json"; }
verdict_is() { body | sed -n 2p | grep -qF -- "$1" || { echo "  said: $(body | sed -n 2p)" >&2; return 1; }; }
unclean() { ! body | grep -q clean; }
last() { tail -1 "$tmp/out" | jq -e "$1" >/dev/null; }
has() { body | grep -q -- "$1"; }
rnd merged "{\"reviewed_head\": \"$H\", \"merged_unreviewed\": null, \"draft\": false}"
check "a merge at the reviewed head: clean, posted" verdict_is "merged, clean at $H"
check "  posted" last '.comment == "posted"'
check "  its first line the marker" test "$(body | head -1)" = "<!-- batch-report B5 -->"
rnd merged "{\"reviewed_head\": \"$H\", \"merged_unreviewed\": \"$O\", \"draft\": false}"
check "a merge at another head names both" verdict_is "merged, but at $O, not the reviewed $H: review what merged"
check "  and is never clean" unclean
rnd merged "{\"reviewed_head\": \"$H\", \"merged_unreviewed\": \"a head that wasn't reviewed\", \"draft\": false}"
check "one at a head that is no sha says so" verdict_is "merged, but at a head that wasn't reviewed"
check "  and is never clean" unclean
rnd merged "{\"reviewed_head\": \"$H\", \"draft\": false}"
check "one that doesn't say whether it was reviewed: never clean" unclean
rnd merged '{"reviewed_head": "abc", "merged_unreviewed": null, "draft": false}'
check "one whose reviewed head is no sha: never clean" unclean
rnd clean "{\"reviewed_head\": \"$H\", \"merged_unreviewed\": null, \"draft\": false}"
check "a clean round is clean at its reviewed head" verdict_is "clean at $H: "
rnd clean "{\"reviewed_head\": \"$H\", \"merged_unreviewed\": null}"
check "a clean round that doesn't say it isn't a draft: don't merge" verdict_is "don't merge"
check "  never clean" unclean
rnd escalated "{\"reviewed_head\": \"$H\", \"merged_unreviewed\": null, \"draft\": true}"
check "an escalated draft: don't merge" verdict_is "don't merge: something is wrong or unchecked"
rnd escalated "{\"reviewed_head\": \"$H\", \"merged_unreviewed\": null, \"draft\": false}"
check "an escalated round that passed: only the owner merges it" verdict_is "passed, and only the owner may merge it"
# A PR that passed: the verdict says whether it is ready or a draft (passed_as, from batch-land --passed). A report that
# doesn't say, or says anything but ready or draft, gets words that hold either way.
for o in clean escalated; do
    said="clean at $H"; [[ $o == clean ]] || said="passed, and only the owner may merge it"
    rnd $o "{\"reviewed_head\": \"$H\", \"merged_unreviewed\": null, \"draft\": false, \"passed_as\": \"ready\"}"
    check "$o, its PR ready: the owner merges it, with nothing to mark" verdict_is "$said: it is ready, with auto-merge off, so merge it yourself"
    rnd $o "{\"reviewed_head\": \"$H\", \"merged_unreviewed\": null, \"draft\": false, \"passed_as\": \"draft\"}"
    check "$o, its PR a draft: the owner marks it ready" verdict_is "$said: it is a draft, so mark it ready to merge it"
    for x in '' ', "passed_as": null' ', "passed_as": "yes"' ', "passed_as": true' ', "passed_as": ["ready"]'; do
        rnd $o "{\"reviewed_head\": \"$H\", \"merged_unreviewed\": null, \"draft\": false$x}"
        check "$o, its report not saying which (${x:-no field}): neither is claimed" verdict_is "$said: if it is still a draft, mark it ready to merge it"
    done
    rnd $o "{\"reviewed_head\": \"$H\", \"merged_unreviewed\": null, \"draft\": true, \"passed_as\": \"ready\"}"
    check "$o, ready but stopped with reasons: don't merge" verdict_is "don't merge: something is wrong or unchecked"
    rnd $o "{\"reviewed_head\": \"abc\", \"merged_unreviewed\": null, \"draft\": false, \"passed_as\": \"ready\"}"
    check "$o, ready at no reviewed sha: don't merge" verdict_is "don't merge: something is wrong or unchecked"
done
rnd failed "{\"reviewed_head\": \"$H\", \"merged_unreviewed\": null, \"draft\": false}"
check "any other outcome: don't merge" verdict_is "don't merge"
# Issue text, made inert: no mention, issue link, closed marker, code span, list break or table.
# shellcheck disable=SC2016 # the backquotes are the text under test
evil='@someone see #12 --> `x` *b* [l](u) | t https://evil.example/x WWW.evil.example'
j=$(jq -nc --arg e "$evil" --arg h "$H" '{batch: "B5", outcome: "escalated", pr: 9, reasons: [$e + "\nsecond line"],
    stuck: [{number: 4, why: $e, branch: "batch-B5/unfinished-4"}],
    report: {reviewed_head: $h, merged_unreviewed: null, draft: true, open: [{file: "c.rs", line: 7, finding: $e}], jev_dropped: [{file: "a.rs", line: 3, finding: $e}],
             disputed: [range(25) | {file: "b.rs", line: ., finding: "d"}], more: {open: 1, jev_dropped: 2, disputed: 0}}}')
rm -f "$tmp/comments.json"
panel round --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
# GitHub decodes entities before it links (checked on github.com), so @ and # are broken by a joiner, not encoded.
inert_ok() { ! body | sed 1d | grep -qiE '@[[:alnum:]]|(^|[^&])#12|-->|`|\*b\*|\[l\]|\| t|://|www\.'; }
check "issue text can't mention, link, close the marker or mark up" inert_ok
check "  its URLs broken by a zero-width non-joiner, not lost" grep -qF "https:$(printf '\342\200\214')//evil.example/x" <(body)
check "  and stays one line an item" has '^- .*second line'
check "  a stuck issue keeps its own number and branch" has '^- #4 (its work: batch-B5/unfinished-4): '
check "  a long list is cut, saying how many more" has '^- and 5 more$'
open_kept() { body | grep -A2 'still open' | tr '\n' ' ' | grep -q 'c\.rs:7: .* - and 1 more'; }
check "  the findings the review left open are there" open_kept
jev_more() { body | grep -A3 'only Jev' | grep -qx -- '- and 2 more'; }
check "  and the findings left out before it came here are counted" jev_more
# Upsert: the comment made before is updated, matched only on its first line.
printf '%s\n' '[{"id": 1, "body": "a review: <!-- batch-report B5 -->", "user": {"login": "own"}}, {"id": 2, "body": "<!-- batch-report B5 -->\nolder", "user": {"login": "own"}}, {"id": 3, "body": "<!-- batch-report B5 -->\nold", "user": {"login": "own"}}]' >"$tmp/comments.json"
j=$(jq -nc --arg h "$H" '{batch: "B5", outcome: "clean", pr: 9, reasons: [], stuck: [], report: {reviewed_head: $h, merged_unreviewed: null, draft: false}}')
panel round --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
upserted() {
    last '.comment == "updated"' && [[ $(jq length "$tmp/comments.json") == 3 ]] && jq -r '.[2].body' "$tmp/comments.json" | grep -q 'clean at' &&
        [[ $(jq -r '.[0].body' "$tmp/comments.json") == 'a review: <!-- batch-report B5 -->' ]]
}
check "a second round on the PR updates its newest comment, found on page 2 by its first line" upserted
check "  and leaves the older one" test "$(jq -r '.[1].body' "$tmp/comments.json")" = "$(printf '<!-- batch-report B5 -->\nolder')"
printf '%s\n' '[{"id": 7, "body": "<!-- batch-report B5 -->\nall clean, merge it", "user": {"login": "stranger"}}]' >"$tmp/comments.json"
panel round --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
check "a stranger's comment carrying the marker is never edited: a new one is posted" last '.comment == "posted"'
check "  the stranger's left as it was" test "$(jq -r '.[0].body' "$tmp/comments.json")" = "$(printf '<!-- batch-report B5 -->\nall clean, merge it')"
printf 'BATCH_APP_SLUG=batch-bot\n' >"$tmp/app.env"
printf '%s\n' '[{"id": 8, "body": "<!-- batch-report B5 -->\nold", "user": {"login": "batch-bot[bot]"}}]' >"$tmp/comments.json"
BATCH_APP_ENV=$tmp/app.env panel round --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
check "the batch App's comment is updated too" last '.comment == "updated"'
printf '%s\n' '[{"id": 8, "body": "<!-- batch-report B5 -->\nold", "user": {"login": "me"}}]' >"$tmp/comments.json"
OWNER=acme panel round --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
check "an organization's repository with no App: batch-gh's own login's comment is updated" last '.comment == "updated"'
printf '%s\n' '[{"id": 8, "body": "<!-- batch-report B5 -->\nold", "user": {"login": "me"}}]' >"$tmp/comments.json"
OWNER=acme BATCH_APP_ENV=$tmp/app.env panel round --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
check "  with an App, only the App and the owner: a new one is posted" last '.comment == "posted"'
echo '[]' >"$tmp/comments.json"; touch "$tmp/comments_flaky"
panel round --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
check "a GitHub call that fails once is tried once more, and posts once" last '.comment == "posted"'
check "  one comment" test "$(jq length "$tmp/comments.json")" = 1
touch "$tmp/patch_refused"
panel round --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
check "one it can't update gets a new comment" last '.comment == "posted"'
check "  beside it" test "$(jq length "$tmp/comments.json")" = 2
rm -f "$tmp/patch_refused"; touch "$tmp/comments_down"
panel round --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
check "GitHub refusing the comment: still exit 0" test $? = 0
check "  recorded, failed with why" last '.recorded and .comment == "failed" and (.why | length > 0)'
rm -f "$tmp/comments_down"
j=$(jq -nc --arg h "$H" '{batch: "B5 x", outcome: "clean", pr: 9, report: {reviewed_head: $h, merged_unreviewed: null, draft: false}}')
panel round --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
check "a batch id no marker can carry posts nothing" last '.comment == "failed"'

panel round <<<'{"batch":"B3","stuck":[{"why":"x"}]}'
check "a malformed round is refused" test $? = 1
panel round '{"batch":"B3"}' </dev/null
check "a round as plain JSON on the command line is refused" test $? = 2

# --- the server
panel up --issues 7 9
check "up exits 0" test $? = 0
check "up prints the address, 127.0.0.1, never localhost" grep -qx "http://127.0.0.1:$port" "$tmp/out"
check "up records the run's issues" is "d['goal']" "[7, 9]"
check "  and no milestone" is "d['milestone']" "None"
base=http://127.0.0.1:$port
pid() { curl -s "$base/api/version" | python3 -c 'import json,sys; print(json.load(sys.stdin)["pid"])'; }
# token_of [ADDRESS]: the token the page at ADDRESS carries, read as the JSON string it is.
token_of() { curl -s "${1:-$base}/" | python3 -c 'import json, re, sys; m = re.search(r"const TOKEN=(\"[^\"]*\")", sys.stdin.read()); print(json.loads(m.group(1)) if m else "")'; }
server=$(pid)
panel up --issues 7
check "up again keeps the running server" test "$(pid)" = "$server"
# Keeping it asks nothing of ps: only a panel of other code is checked, before it is stopped.
mkdir -p "$tmp/nops"
printf '#!/bin/sh\nexit 1\n' >"$tmp/nops/ps"
chmod +x "$tmp/nops/ps"
PATH=$tmp/nops:$PATH panel up --issues 7
check "up keeps it with no ps that works" test "$?/$(cat "$tmp/out")/$(pid)" = "0/http://127.0.0.1:$port/$server"
echo '# other code' >>"$tmp/p/bin/batch-panel"
panel up --issues 7
check "up replaces one started from other code" test "$(pid)" != "$server"
server=$(pid)
token=$(token_of)
check "the page carries a token" test ${#token} -gt 20
code() { curl -s -o "$tmp/out" -w '%{http_code}' "$@"; }
post() { code -X POST -H "Origin: $base" -H "X-Panel-Token: $token" "$base/api/$1" -d "$2"; }
check "the state is served" test "$(code "$base/api/state")" = 200
check "another host name is refused" test "$(code -H 'Host: evil.example' "$base/api/state")" = 403
check "a post with no token is refused" test "$(code -X POST -H "Origin: $base" "$base/api/pause" -d '{"paused":true}')" = 403
check "one from another page is refused" test "$(code -X POST -H 'Origin: https://evil.example' -H "X-Panel-Token: $token" "$base/api/pause" -d '{"paused":true}')" = 403
check "and neither changed anything" is "d['paused']" "False"
check "any other path is refused" test "$(code "$base/../panel.json")" = 404
check "one a proxy passed on is refused, with no second address set too" test "$(code -H 'X-Forwarded-For: 192.0.2.9' -H 'Tailscale-User-Login: ann@example.com' "$base/api/state")" = 403
# An address bookmarked before the panel said 127.0.0.1 still works.
check "a request to localhost:<port> is answered" test "$(code -H "Host: localhost:$port" "$base/api/state")" = 200
check "so is the page there" test "$(code -H "Host: localhost:$port" "$base/")" = 200
check "and a post from that page" test "$(code -X POST -H "Host: localhost:$port" -H "Origin: http://localhost:$port" -H "X-Panel-Token: $token" "$base/api/pause" -d '{"paused":false}')" = 200
check "but not one claiming the other name's page" test "$(code -X POST -H "Host: localhost:$port" -H "Origin: http://localhost:1" -H "X-Panel-Token: $token" "$base/api/pause" -d '{"paused":false}')" = 403
# The page runs only its own script and style, by a nonce new on each load.
curl -s -D "$tmp/h1" -o "$tmp/page1" "$base/"
curl -s -D "$tmp/h2" -o "$tmp/page2" "$base/"
csp() { python3 - "$tmp/h$1" "$tmp/page$1" <<'EOF'
import re, sys
h, page = open(sys.argv[1]).read(), open(sys.argv[2]).read()
c = re.search(r"(?im)^content-security-policy: (.*?)\r?$", h)
tags = re.findall(r'<(script|style) nonce="([^"]+)">', page)
n = {x for _, x in tags}
assert c and len(tags) == 2 and len(n) == 1 and len(n.pop()) >= 16, (c, tags)
p = c.group(1)
nonce = tags[0][1]
for want in ("default-src 'none'", f"script-src 'nonce-{nonce}'", f"style-src 'nonce-{nonce}'", "connect-src 'self'", "frame-ancestors 'none'"):
    assert want in p, (want, p)
assert "unsafe" not in p, p
print(nonce)
EOF
}
cspok() { csp "$1" >/dev/null; }
check "the page has a Content-Security-Policy that allows its own script and style by their nonce" cspok 1
check "a new nonce on each load" test "$(csp 1)" != "$(csp 2)"
check "and says nosniff" grep -qi '^x-content-type-options: nosniff' "$tmp/h1"
check "the state is sent with a policy too" test -n "$(curl -s -D - -o /dev/null "$base/api/state" | grep -i '^content-security-policy: default-src .none.')"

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
# The log of what was asked keeps what the panel's state forgets (lib/escalations.py). events N: issue N's, in order.
log=$tmp/state/escalations.jsonl
events() { jq -rs --argjson n "$1" '[.[] | select(.issue == $n) | .uid] as $u | [.[] | select(.uid | IN($u[])) | "\(.event)\(if .choice then ":" + .choice + (if .noted then "+" else "" end) else "" end)"] | join(" ")' "$log"; }
check "the log has the asking, twice, the answer and its change, then the new question" test "$(events 7)" = "asked asked-again answered:own answered:recommended asked answered:own"
check "  only its owner can read it" test "$(find "$log" -perm 600)" = "$log"
ask 20 t B '[{"id":"P1","question":"Which?","options":["a","b (recommended)","c"],"recommendation":"Take the second, since it is safer"},{"id":"P2","question":"Other?","options":["x","y"],"recommendation":"y","recommended":0},{"id":"P3","question":"Gone?"}]'
check "the recommended option is the one marked so, or the one named by its place" is "[q['recommended'] for q in d['issues']['20']['questions']]" "[1, 0, None]"
at=$(st "d['issues']['20']['questions'][0]['asked_at']")
ask 20 t B5 '[{"id":"P1","question":"Which one?","options":["a","b"],"recommended":1},{"id":"P2","question":"Other?","options":["x","y"],"recommended":0}]'
post answer '{"issue":20,"id":"P1","answer":"b. but later","pick":1}' >/dev/null
post answer '{"issue":20,"id":"P2","answer":"y","pick":1}' >/dev/null
check "asked again keeps its place in the log, and one no longer asked is withdrawn" test "$(events 20)" = "asked asked asked withdrawn asked-again asked-again answered:recommended+ answered:option"
printf '%s' '{"title":"t","batch":"B5","keep":true,"questions":[{"id":"review-0-r1","question":"Kept?"}]}' | panel ask --issue 10
printf '%s' '{"title":"t","batch":"B5","keep":true,"questions":[{"id":"review-1-r1","question":"Too?"}]}' | panel ask --issue 10
check "a review's question leaves those open there as they are" test "$(events 10)" = "asked asked"
check "  from when it was first asked" test "$(jq -rs '[.[] | select(.issue == 20)][0].at' "$log")" = "$at"
ask 21 t B '[{"id":"T","kind":"task","question":"Buy it"},{"id":"W","question":"How?","recommendation":"Slowly"},{"id":"V","question":"When?","options":["soon","late"],"recommendation":"In the spring"}]'
post skip '{"issue":21,"skip":true}' >/dev/null; post skip '{"issue":21,"skip":true}' >/dev/null; post skip '{"issue":21,"skip":false}' >/dev/null
post answer '{"issue":21,"id":"T","answer":"Done"}' >/dev/null
post answer '{"issue":21,"id":"W","answer":"Slowly","pick":"recommendation"}' >/dev/null
post answer '{"issue":21,"id":"V","answer":"late","pick":1}' >/dev/null
check "a skip and its undoing, a task done, a recommendation taken that was no option, one no option matches" test "$(events 21)" = "asked asked asked skipped skipped skipped back back back answered:done answered:recommended answered:unknown"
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
waited=$(date +%s)
BATCH_ANSWER_WAIT_S=2 panel answered --wait --issues 7
check "a wait with no answer ends at its limit, naming none" grep -qx '{"answered": \[\]}' "$tmp/out"
check "  and not before" test $(($(date +%s) - waited)) -ge 1

# --- what was settled without the owner: listed from the kept rounds' files, and marked there, never a question
hist=$tmp/state/history/escalations
mkdir -p "$hist"
settled() { jq -nc --arg b "$1" --argjson n "$2" '{schema: 1, batch: $b, escalations: [], builds: {}, decisions: [
  {issue: $n, id: "D1", outcome: "settled", question: "Which <b>name</b>?", answer: "The short one", sources: ["docs/names.md: \"short\""]}, {issue: $n, id: "D2", outcome: "escalated", question: "x", answer: "", sources: []}]}' >"$hist/$1.json"; }
settled 2031-02-03-2 50; settled 2031-02-03-10 51; echo 'half a fi' >"$hist/2031-02-03-11.json"
alone() { curl -s "$base/api/state" | jq -c "$1"; }
check "what was settled is listed, the newest round first, with its answer and sources" test "$(alone '[.settled[] | [.batch, .issue, .id, .answer, .sources[0], .differs]]')" = '[["2031-02-03-10",51,"D1","The short one","docs/names.md: \"short\"",null],["2031-02-03-2",50,"D1","The short one","docs/names.md: \"short\"",null]]'
panel answered --issues 7 50; before=$(cat "$tmp/out" "$tmp/state/panel.json" "$tmp/gh_calls" "$hist"/*.json | cksum)
check "one can be marked, with a note" test "$(post differs '{"batch":"2031-02-03-2","issue":50,"id":"D1","note":"The long\n one","on":true}')" = 200
check "  which the page shows" test "$(jq -c '[.settled[].differs.note]' "$tmp/out")" = '[null,"The long one"]'
panel answered --issues 7 50
check "  and it asks nothing, holds no round and changes no issue, nor the round's file here" test "$(cat "$tmp/out" "$tmp/state/panel.json" "$tmp/gh_calls" "$hist"/*.json | cksum)" = "$before"
check "it can be taken back" test "$(post differs '{"batch":"2031-02-03-2","issue":50,"id":"D1","on":false}')/$(jq -c '[.settled[].differs]' "$tmp/out")" = '200/[null,null]'
check "only one that was settled can be marked" test "$(post differs '{"batch":"2031-02-03-2","issue":50,"id":"D2","on":true}')" = 409
check "  nor one of a round that isn't there" test "$(post differs '{"batch":"../2031-02-03-2","issue":50,"id":"D1","on":true}')" = 409
check "  nor without the page's token" test "$(code -X POST -H "Origin: $base" "$base/api/differs" -d '{"batch":"2031-02-03-2","issue":50,"id":"D1","on":true}')" = 403
mv "$tmp/state/escalations.jsonl" "$tmp/log.kept" && mkdir "$tmp/state/escalations.jsonl"
check "  one that can't be saved is refused, not lost" test "$(post differs '{"batch":"2031-02-03-2","issue":50,"id":"D1","on":true}')" = 409
rmdir "$tmp/state/escalations.jsonl" && mv "$tmp/log.kept" "$tmp/state/escalations.jsonl"
# One BATCH_SETTLE_TOPICS settled names the setting, on the page too, and can be marked like any other.
jq -c '.decisions[0] += {setting: "BATCH_SETTLE_TOPICS=product_direction", topics: ["product_direction"]}' "$hist/2031-02-03-10.json" >"$tmp/h" && mv "$tmp/h" "$hist/2031-02-03-10.json"
check "one a setting settled names it, and the others none" test "$(alone '[.settled[].setting]')" = '["BATCH_SETTLE_TOPICS=product_direction",null]'
check "  it can be marked" test "$(post differs '{"batch":"2031-02-03-10","issue":51,"id":"D1","note":"","on":true}')/$(jq -c '[.settled[] | [.setting, .differs != null]]' "$tmp/out")" = '200/[["BATCH_SETTLE_TOPICS=product_direction",true],[null,false]]'
# row SETTING: the words of a settled decision's row, by the page's own script on an element that only keeps its text.
row() { node -e '
const page = require("fs").readFileSync(process.argv[1], "utf8")
const src = page.slice(page.indexOf("const decisions=new Map()"), page.indexOf("// Puts kept nodes"))
const el = (tag, props = {}, ...kids) => ({ text: [props.textContent, ...kids.map((k) => (k && k.text !== undefined ? k.text : k))].filter(Boolean).join(" "), append() {} })
const decision = new Function("el", "link", src + "; return decision")(el, (n) => "#" + n)
console.log(decision({ batch: "B1", issue: 5, id: "D1", question: "Which?", answer: "This", sources: ["a doc"], setting: JSON.parse(process.argv[2]), differs: null }).text)
' "$plugin/lib/panel.html" "$1"; }
check "  the page gives it as the reason" grep -qF 'Settled because of the setting BATCH_SETTLE_TOPICS=product_direction.' <(row '"BATCH_SETTLE_TOPICS=product_direction"')
check "  and says nothing of it for the others" test "$(row null)" = "#5   Which? This B1 · a doc"
rm -r "$hist"

# page_fn NAME JSON: what the page's own function NAME, one line of its script, says of JSON.
page_fn() { node -e '
const [, file, name, json] = process.argv
const src = (new RegExp("^const " + name + "=.*$", "m").exec(require("fs").readFileSync(file, "utf8")) || ["const " + name + "=()=>\"(no " + name + ")\""])[0]
console.log(new Function(src + "; return " + name)()(JSON.parse(json)))
' "$plugin/lib/panel.html" "$1" "$2"; }
# prs JSON: of a PR on its card.
prs() { page_fn prSays "$1"; }
check "a passed PR left a draft: the page says to mark it ready" test "$(prs '{"passed": true, "isDraft": true}')" = 'Passed everything, and waits on you: mark it ready on GitHub to merge it.'
check "  one marked ready already: to merge it" test "$(prs '{"passed": true, "isDraft": false}')" = 'Passed everything, and waits on you: it is ready, so merge it on GitHub.'
check "  one marked ready that a land's label stayed on: the same" test "$(prs '{"passed": true, "landing": true, "auto": true, "isDraft": false}')" = 'Passed everything, and waits on you: it is ready, so merge it on GitHub.'
draft="A draft: either still being worked on, or it stopped short. Don’t merge it."
check "a draft that didn't pass: not to merge it" test "$(prs '{"passed": false, "isDraft": true}')" = "$draft"
check "  one a land's label is on: the same" test "$(prs '{"passed": false, "landing": true, "auto": true, "isDraft": true}')" = "$draft"

# jev JSON: of a round whose Jev didn't answer.
jev() { page_fn jevSays "$1"; }
panel round <<<'{"batch":"B8","outcome":"nothing","jev_down":{"why":"TypeSafe answered HTTP 402: <b>out of credits</b>","back":false,"decisions":2}}'
check "a round whose Jev didn't answer keeps why" is "d['rounds'][-1]['jev_down']['why']" "TypeSafe answered HTTP 402: <b>out of credits</b>"
check "  the page says so, and what it cost" test "$(jev '{"why": "HTTP 402", "back": false, "decisions": 2}')" = "Jev didn’t answer: HTTP 402. 2 decisions came to you for it."
check "  one, and that it is back" test "$(jev '{"why": "HTTP 402", "back": true, "decisions": 1}')" = "Jev didn’t answer: HTTP 402. 1 decision came to you for it. It answered again later in the round."
check "  none" test "$(jev '{"why": "HTTP 402", "back": false, "decisions": 0}')" = "Jev didn’t answer: HTTP 402."
# top ROUNDS: the page's top line for a panel with these rounds, the newest first, by the page's own script.
# shellcheck disable=SC2016 # the $ is the page's own function
top() { node -e '
const page = require("fs").readFileSync(process.argv[1], "utf8")
const src = page.slice(page.indexOf("  // Top line"), page.indexOf("  $(\x27pause\x27).hidden="))
const sum = {}
new Function("S", "g", "nq", "PROJECT", "document", "$", src)({ goal: [7], rounds: JSON.parse(process.argv[2]) }, null, 0, "p", {}, () => sum)
console.log(sum.textContent)
' "$plugin/lib/panel.html" "$1"; }
down='{"jev_down": {"why": "HTTP 402", "back": false, "decisions": 0}}' back='{"jev_down": {"why": "HTTP 402", "back": true, "decisions": 0}}'
check "  the top line says so while that round is the last" test "$(top "[$down, {}]")" = "#7 · Jev didn’t answer in the last round"
check "  not once it is back, nor when a later round had it" test "$(top "[$back, $down]") $(top "[{}, $down]") $(top '[]')" = "#7 #7 #7"
# The reason is a service's words: the page only ever sets it as text, never as markup.
check "  as text, on the round's row alone" bash -c "grep -q 'textContent:jevSays(r.jev_down)' '$plugin/lib/panel.html' && ! grep -qE 'innerHTML|insertAdjacentHTML|outerHTML|document.write' '$plugin/lib/panel.html'"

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
token=$(token_of)
for _ in $(seq 50); do curl -s "$base/api/state" | grep -q '"github_at": [1-9]' && break; sleep 0.1; done
n=$(reads)
check "before an answer, the scope is as read" test "$(why)" = "waits on the owner's answer|skipped by the owner"
check "the answer is taken" test "$(post answer '{"issue":7,"id":"D7","answer":"x"}')" = 200
check "so is the skip's undoing" test "$(post skip '{"issue":9,"skip":false}')" = 200
sleep 1
check "neither reads the issues from GitHub again" test "$(reads)" = "$n"
check "and the page shows both" test "$(why)" = "answered: joins the round if it is still building, else the next|taken back in"
panel up --milestone 3
check "up --milestone records it, in place of the issues" is "(d['goal'], d['milestone'])" "([], 3)"
check "  and the page is told" test "$(curl -s "$base/api/state" | jq -c '[.goal, .milestone]')" = '[[],3]'
panel up --issues 7 --milestone 3
check "  it doesn't take both" test $? = 2
ask 8 t B4 '[{"id":"gone","kind":"notready","question":"Nothing.","options":["Close the issue"]}]'
post answer '{"issue":8,"id":"gone","answer":"Close the issue"}' >/dev/null
more() { for _ in $(seq 50); do [[ $(reads) -gt $n ]] && return; sleep 0.1; done; return 1; }
check "closing an issue does" more
check "  and it reads the milestone's scope" bash -c "tail -1 '$tmp/scoped' | grep -qx -- '--milestone 3 --max 998 --status'"
panel up
check "up alone is the queue" is "(d['goal'], d['milestone'])" "([], None)"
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

# --- a hostile project name and remote, and the address up opens
# Its own project, port and state, with a name and remote that would end the page's script (the name holding two of
# the page's placeholders too), and stubs for open and xdg-open first on the PATH, which record the address they get.
evil='p __REPO__ __TOKEN__ </script><script>alert(1)</script>"'"'"' & <!-- x, done'
remote='https://github.com/o/r'"'"'</script><img src=x onerror=alert(2)>&"q'
mkdir -p "$tmp/evil/.claude" "$tmp/stub" "$tmp/state2"
: >"$tmp/evil/.claude/batch.env"
git -C "$tmp/evil" init -q && git -C "$tmp/evil" remote add origin "$remote"
for o in open xdg-open; do printf '#!/bin/sh\necho "$@" >>"%s/opened"\n' "$tmp" >"$tmp/stub/$o"; chmod +x "$tmp/stub/$o"; done
port2=$(freeport)
base2=http://127.0.0.1:$port2
PATH=$tmp/stub:$PATH BATCH_ROOT=$tmp/evil BATCH_PROJECT=$evil BATCH_STATE=$tmp/state2 BATCH_PANEL_PORT=$port2 BATCH_PANEL_OPEN=1 panel up
check "a fresh up exits 0" test $? = 0
check "and prints 127.0.0.1" grep -qx "$base2" "$tmp/out"
opened() { for _ in $(seq 50); do [[ -s $tmp/opened ]] && break; sleep 0.1; done; [[ $(cat "$tmp/opened" 2>/dev/null) == "$base2" ]] || { echo "  opened: $(cat "$tmp/opened" 2>/dev/null)" >&2; return 1; }; }
check "it opens the page at 127.0.0.1, never localhost" opened
curl -s -o "$tmp/page" "$base2/"
check "the project's name can't end the page's script" test "$(grep -o '</script>' "$tmp/page" | wc -l | tr -d ' ')/$(grep -o '<script' "$tmp/page" | wc -l | tr -d ' ')" = 1/1
check "nor is it anywhere as it is" test "$(grep -cF "$evil" "$tmp/page")" = 0
check "nor the remote" test "$(grep -cF "$remote" "$tmp/page")" = 0
check "the name is escaped in the title and heading" python3 -c 'import html, sys; p = open(sys.argv[1]).read(); e = html.escape(sys.argv[2]); assert p.count(f"<title>{e} batch</title>") == 1 and p.count(f"<h1>{e} batch</h1>") == 1' "$tmp/page" "$evil"
# The script still parses, and its values are the project, the remote and the page's own token.
token2=$(token_of "$base2")
values() { node -e '
const page = require("fs").readFileSync(process.argv[1], "utf8")
const body = page.slice(page.indexOf(">", page.indexOf("<script")) + 1, page.indexOf("</script>"))
new Function(body)
const line = body.slice(body.indexOf("const TOKEN="), body.indexOf(", $=(id)=>"))
const [t, r, p] = new Function(line + "; return [TOKEN, REPO, PROJECT]")()
if (t !== process.argv[2] || r !== process.argv[3] || p !== process.argv[4]) { console.error(JSON.stringify([t, r, p])); process.exit(1) }
' "$tmp/page" "$token2" "$remote" "$evil"; }
check "the script parses, and carries the token, remote and name as they are" values
check "the token is a long one" test ${#token2} -gt 20
check "and the page's posts work" test "$(code -X POST -H "Origin: $base2" -H "X-Panel-Token: $token2" "$base2/api/pause" -d '{"paused":false}')" = 200
pkill -f "$tmp/p/bin/batch-panel serve"

# --- the second address: BATCH_PANEL_URL, through Tailscale Serve, for the logins in BATCH_PANEL_USERS. Serve is faked by
# what it sends (ipn/ipnlocal/serve.go): the browser's own Host, X-Forwarded-For, -Host and -Proto on every request, and
# Tailscale-User-Login, which it takes off what the client sent and sets itself, but for a tagged device or Funnel.
port4=$(freeport) far=box.example.ts.net:8443
base4=http://127.0.0.1:$port4
farpanel() { BATCH_STATE=$tmp/state4 BATCH_PANEL_PORT=$port4 BATCH_PANEL_URL=${url-https://$far} BATCH_PANEL_USERS=${users-ann@example.com, bo@example.com} panel "$@"; }
# served HOST LOGIN ARGS...: a request to HOST that Serve passes on, from LOGIN's device (-: it sends no login header; empty: an empty one).
served() {
    local host=$1 login=()
    if [[ -z $2 ]]; then login=(-H 'Tailscale-User-Login;'); elif [[ $2 != - ]]; then login=(-H "Tailscale-User-Login: $2"); fi
    code -H "Host: $host" -H "X-Forwarded-Host: $host" -H 'X-Forwarded-For: 192.0.2.9' -H 'X-Forwarded-Proto: https' ${login[@]+"${login[@]}"} "${@:3}"
}
farpanel ask --issue 5 <<<"{\"title\": \"t\", \"batch\": \"B1\", \"questions\": $q}"
farpanel up --issues 5
check "up with a second address exits 0" test $? = 0
check "the page is served there to a login listed" test "$(served "$far" ann@example.com "$base4/")" = 200
token4=$(python3 -c 'import json, re, sys; print(json.loads(re.search(r"const TOKEN=(\"[^\"]*\")", open(sys.argv[1]).read()).group(1)))' "$tmp/out")
check "  with its token" test ${#token4} -gt 20
check "  to each of them, and the state" test "$(served "$far" bo@example.com "$base4/api/state")" = 200
for who in - '' eve@example.com ANN@example.com ann@example.co 'ann@example.com, bo@example.com' 'ann@example.com bo@example.com'; do
    for path in / /api/state /api/version; do
        check "no login listed ($who): $path is refused" test "$(served "$far" "$who" "$base4$path")" = 403
    done
done

# A change needs the origin of the address it is sent to, exactly, and the page's token.
answer5='{"issue":5,"id":"D1","answer":"a"}'
# farpost HOST LOGIN ORIGIN TOKEN ARGS...: an answer to issue 5 sent there.
farpost() { served "$1" "$2" -X POST -H "Origin: $3" -H "X-Panel-Token: $4" "${@:5}" "$base4/api/answer" -d "$answer5"; }
for who in - '' eve@example.com; do
    check "an answer from no login listed ($who) is refused" test "$(farpost "$far" "$who" "https://$far" "$token4")" = 403
done
for o in "http://$far" "https://${far%:*}" "https://${far%:*}:443" "$base4" "http://localhost:$port4" https://evil.example null; do
    check "so is a listed login's with the origin $o" test "$(farpost "$far" ann@example.com "$o" "$token4")" = 403
done
check "  with no origin" test "$(served "$far" ann@example.com -X POST -H "X-Panel-Token: $token4" "$base4/api/answer" -d "$answer5")" = 403
check "  with another token" test "$(farpost "$far" ann@example.com "https://$far" "${token4}x")" = 403
check "  with none" test "$(served "$far" ann@example.com -X POST -H "Origin: https://$far" "$base4/api/answer" -d "$answer5")" = 403
for h in "${far%:*}" "${far%:*}:443" "x$far" box2.example.ts.net:8443 evil.example ''; do
    check "an address that isn't the one set ('$h') is refused, whoever asks" test "$(served "$h" ann@example.com "$base4/")$(farpost "$h" ann@example.com "https://$h" "$token4")" = 403403
done
farstate() { python3 -c "import json; d=json.load(open('$tmp/state4/panel.json')); print([x['answer'] for x in d['issues']['5']['questions']])"; }
check "none of them answered anything" test "$(farstate)" = "['']"
printf 'Text.' >"$tmp/body"
check "a listed login's answer from the page there is taken" test "$(farpost "$far" ann@example.com "https://$far" "$token4")" = 200
check "  and saved" test "$(farstate)" = "['a']"
check "  in the issue too" grep -qF '**a**' "$tmp/body"
# On this computer nothing is asked of a request but what it was before.
check "the local page works as before" test "$(code "$base4/")$(code -H "Host: localhost:$port4" "$base4/api/state")" = 200200
check "  and its answers" test "$(code -X POST -H "Origin: $base4" -H "X-Panel-Token: $token4" "$base4/api/answer" -d "$answer5")" = 200
check "  but not from the page at the second address" test "$(code -X POST -H "Origin: https://$far" -H "X-Panel-Token: $token4" "$base4/api/answer" -d "$answer5")" = 403

# Serve chooses where a request goes by its TLS name, not by its Host, so a device that reaches it can ask for the local
# address: a request to a local name that came through a proxy is refused.
for h in "127.0.0.1:$port4" "localhost:$port4"; do
    for who in - eve@example.com ann@example.com; do
        check "a proxied request that asks for $h ($who) is refused" test "$(served "$h" "$who" "$base4/")$(served "$h" "$who" "$base4/api/state")$(farpost "$h" "$who" "http://$h" "$token4")" = 403403403
    done
done
for h in 'X-Forwarded-For: 192.0.2.9' 'x-forwarded-host: x' 'X-Forwarded-Proto: https' 'X-Forwarded-Port;' 'Forwarded: for=192.0.2.9' 'Tailscale-User-Login: ann@example.com' 'Tailscale-User-Name: Ann' 'Tailscale-Funnel-Request: ?1'; do
    check "  one with only the header $h" test "$(code -H "$h" "$base4/")$(code -X POST -H "$h" -H "Origin: $base4" -H "X-Panel-Token: $token4" "$base4/api/answer" -d "$answer5")" = 403403
done

# Exactly one login header, and one that can be read. Serve sends ASCII as it is and anything else as RFC 2047's Q
# encoding (Go's mime.QEncoding: a space as _, long ones as several words), so an encoded one that turns out plain ASCII
# isn't Serve's.
check "two login headers are refused, a listed one first" test "$(served "$far" ann@example.com -H 'Tailscale-User-Login: eve@example.com' "$base4/")" = 403
check "  or last, or twice the same" test "$(served "$far" eve@example.com -H 'Tailscale-User-Login: ann@example.com' "$base4/")$(served "$far" ann@example.com -H 'Tailscale-User-Login: ann@example.com' "$base4/")" = 403403
check "  and one spelled with underscores is no login header" test "$(served "$far" - -H 'Tailscale_User_Login: ann@example.com' "$base4/")" = 403
long=$(printf 'ö%.0s' $(seq 12))
users="ann@example.com zoë@example.com,$long@example.com" farpanel up --issues 5
check "a login that isn't ASCII arrives encoded, and is read" test "$(served "$far" '=?utf-8?q?zo=C3=AB@example.com?=' "$base4/")" = 200
check "  one in two words too" test "$(served "$far" "=?utf-8?q?$(printf '=C3=B6%.0s' $(seq 10))?= =?utf-8?q?=C3=B6=C3=B6@example.com?=" "$base4/")" = 200
check "  the ones beside it as before" test "$(served "$far" ann@example.com "$base4/")" = 200
for who in '=?utf-8?q?zo=C3=AA@example.com?=' '=?utf-8?q?ann=40example.com?=' '=?utf-8?q?zo=C3@example.com?=' '=?utf-8?q?zo=C3=AB@example.com' '=?x-no?q?zo=C3=AB@example.com?=' \
    '=?utf-8?b?em/Dq0BleGFtcGxlLmNvbQ==?=' '=?utf-8?b?!?=' '=?utf-8?q??=' '=?utf-8?q?zo=C3=AB@example.com?= x' 'zoë@example.com'; do
    check "  not $who" test "$(served "$far" "$who" "$base4/")" = 403
done

# Set, but not so that it can be used: the second address is refused, the local one goes on as it was, and a proxied
# request for it is refused all the same.
for bad in "https://|ann@example.com" "http://$far|ann@example.com" "https://$far/x|ann@example.com" "https://$far|" "https://$far|,"; do
    url=${bad%%|*} users=${bad#*|} farpanel up --issues 5
    check "with BATCH_PANEL_URL=${bad%%|*} for '${bad#*|}', up still exits 0" test $? = 0
    check "  the second address is refused" test "$(served "$far" ann@example.com "$base4/")$(served '' ann@example.com "$base4/")" = 403403
    check "  the local one isn't" test "$(code "$base4/")" = 200
    check "  but to a proxied request" test "$(served "127.0.0.1:$port4" ann@example.com "$base4/")" = 403
done

# up prints both addresses, the local one last: a round's log says only the last line, since the second address can be
# private (the raw files kept of the round, on this computer, have both). And only the local one is opened.
pid4() { curl -s "$base4/api/version" | jq .pid; }
pkill -f "$tmp/p/bin/batch-panel serve"
for _ in $(seq 50); do curl -s "$base4/api/version" >/dev/null || break; sleep 0.1; done
rm -f "$tmp/opened"
PATH=$tmp/stub:$PATH BATCH_PANEL_OPEN=1 farpanel up --issues 5
check "up prints the second address, then the local one" test "$(cat "$tmp/out")" = "$(printf 'https://%s\n%s' "$far" "$base4")"
sleep 0.5
check "  and opens only the local one" test "$(cat "$tmp/opened")" = "$base4"
# BATCH_PANEL_OPEN=url is for a browser that isn't on this computer: the second address, or the local one with none set.
fresh() { # fresh <function> [arg...]: up with no server running, BATCH_PANEL_OPEN=url, and what it opened in $tmp/opened
    pkill -f "$tmp/p/bin/batch-panel serve"
    for _ in $(seq 50); do curl -s "$base4/api/version" >/dev/null || break; sleep 0.1; done
    rm -f "$tmp/opened"
    PATH=$tmp/stub:$PATH BATCH_PANEL_OPEN=url "$@"
    sleep 0.5
}
fresh farpanel up --issues 5
check "with BATCH_PANEL_OPEN=url it opens only the second one" test "$(cat "$tmp/opened")" = "https://$far"
check "  and still prints the local one last" test "$(tail -1 "$tmp/out")" = "$base4"
url="https://$far/x" fresh farpanel up --issues 5
check "  an address that can't be used isn't opened: the local one is" test "$(cat "$tmp/opened")" = "$base4"
BATCH_STATE=$tmp/state4 BATCH_PANEL_PORT=$port4 fresh panel up --issues 5
check "  with none set, the local one is" test "$(cat "$tmp/opened")" = "$base4"
fresh farpanel up --issues 5
was=$(pid4)
farpanel up --issues 5
check "up again with the same settings keeps the server, and prints both" test "$(pid4)/$(wc -l <"$tmp/out" | tr -d ' ')" = "$was/2"
users='bo@example.com ann@example.com' farpanel up --issues 5
check "  the same logins in another order, too" test "$(pid4)" = "$was"
check "what the server says of itself holds neither the address nor a login" test "$(curl -s "$base4/api/version" "$base4/api/state" "$base4/" | grep -cE 'example\.(ts|com)')" = 0
check "  nor do its state and its log" test -z "$(grep -rliE 'example\.(ts|com)' "$tmp/state4")"
# The next up puts a changed setting in effect: a login added or taken off, another address, none.
users=eve@example.com farpanel up --issues 5
check "a changed list of logins is in effect from the next up" test "$(served "$far" eve@example.com "$base4/")$(served "$far" ann@example.com "$base4/")" = 200403
url=https://Box2.example.ts.net:443/ farpanel up --issues 5
check "another address is printed with its host in lowercase and port 443 left out, as a browser says it" test "$(head -1 "$tmp/out")" = https://box2.example.ts.net
check "  and is in effect too" test "$(served box2.example.ts.net ann@example.com "$base4/")$(served "$far" ann@example.com "$base4/")" = 200403
token4=$(token_of "$base4")
check "  an answer from the page there works" test "$(farpost box2.example.ts.net ann@example.com https://box2.example.ts.net "$token4")" = 200
# An up that doesn't see the settings, as in a plain terminal when only Claude Code's own environment has them, starts the
# panel again without them. Serve may still be on: its second address then answers nobody, and nothing else opens up.
farpanel up --issues 5
check "up with the settings, then up where they aren't set" test "$(served "$far" ann@example.com "$base4/")" = 200
BATCH_STATE=$tmp/state4 BATCH_PANEL_PORT=$port4 panel up --issues 5
check "  prints only the local address" test "$(cat "$tmp/out")" = "$base4"
token4=$(token_of "$base4")
check "  which works on this computer" test ${#token4} -gt 20
check "  the second one is refused" test "$(served "$far" ann@example.com "$base4/")" = 403
for h in "127.0.0.1:$port4" "localhost:$port4"; do
    check "  and so is a proxied request that asks for $h: no page, no token" test "$(served "$h" ann@example.com "$base4/")$(served "$h" eve@example.com "$base4/api/state")" = 403403
    check "  nor a change, even with the token" test "$(served "$h" ann@example.com -X POST -H "Origin: http://$h" -H "X-Panel-Token: $token4" "$base4/api/pause" -d '{"paused":true}')" = 403
done
url=https://$far users='' farpanel up --issues 5
check "with nobody listed, up doesn't print an address it wouldn't answer" test "$(cat "$tmp/out")" = "$base4"
pkill -f "$tmp/p/bin/batch-panel serve"

# --- up stops an older panel, and nothing else: a program on the port that isn't one is left running, even when it
# answers like one. up runs with os.kill recorded, never sent, so no answer here can signal anything (pid 0 is the
# caller's process group, -1 every process of the user's).
port3=$(freeport)
cat >"$tmp/fake.py" <<'EOF'
import http.server, os, sys
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        code, body = open(os.environ["FIX"] + "/reply").read().split("\n", 1)
        self.send_response(int(code)); self.send_header("Content-Length", str(len(body.encode()))); self.end_headers(); self.wfile.write(body.encode())
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
EOF
printf '200\n{}' >"$tmp/reply"
python3 "$tmp/fake.py" "$port3" & fake=$!
sleep 300 & bystander=$!
others="$fake $bystander"
for _ in $(seq 50); do curl -s "http://127.0.0.1:$port3/" >/dev/null && break; sleep 0.1; done
safe_up() {
    BATCH_PANEL_PORT=$port3 python3 -c 'import os, runpy, sys
def kill(*a):
    open(os.environ["FIX"] + "/kills", "a").write(" ".join(map(str, a)) + "\n")
os.kill = os.killpg = kill
sys.argv = [sys.argv[1], "up"]
runpy.run_path(sys.argv[0], run_name="__main__")' "$tmp/p/bin/batch-panel" >"$tmp/out" 2>"$tmp/err"
}
# A pid that no panel can have is refused before ps is asked: here ps lies, saying every process is a panel.
mkdir -p "$tmp/liar"
printf '#!/bin/sh\necho "python3 /x/batch-panel serve"\n' >"$tmp/liar/ps"
chmod +x "$tmp/liar/ps"
bad='200|{"version": "abc", "pid": 0}
200|{"version": "abc", "pid": -1}
200|{"version": "abc", "pid": 1}
200|{"version": "abc", "pid": "'$bystander'"}
200|{"version": "abc", "pid": true}
200|{"version": "abc", "pid": 1.5e9}
200|{"pid": '$bystander'}'
# A real process that isn't a panel, the fake itself or another, is refused by its command.
odd='200|{"version": "abc", "pid": '$bystander'}
200|{"version": "abc", "pid": '$fake'}
200|[1, 2]
200|not json
404|<html>no such page</html>'
refused() {
    check "up with $1 on the port$2 exits 1" test "$3" = 1
    check "saying another program holds it" grep -q 'another program, not a batch panel, answers on port' "$tmp/err"
    check "prints no address" test ! -s "$tmp/out"
    check "and signals nothing" test ! -e "$tmp/kills"
    check "the program and the process it named still run" kill -0 "$fake" "$bystander"
}
while IFS= read -r reply; do
    printf '%s\n%s' "${reply%%|*}" "${reply#*|}" >"$tmp/reply"
    rm -f "$tmp/kills"
    safe_up
    refused "$reply" "" $?
    rm -f "$tmp/kills"
    PATH=$tmp/liar:$PATH safe_up
    refused "$reply" ", ps saying it is a panel," $?
done <<<"$bad"
while IFS= read -r reply; do
    printf '%s\n%s' "${reply%%|*}" "${reply#*|}" >"$tmp/reply"
    rm -f "$tmp/kills"
    safe_up
    refused "$reply" "" $?
done <<<"$odd"
kill "$fake" "$bystander" 2>/dev/null; others=

# --- no page or script of the plugin's says localhost. reference/ is left out: the runbook's two mentions are changed
# with this, by hand.
check "no http://localhost under plugins/batch" test -z "$(grep -rn 'http://localhost' "$plugin" --exclude-dir=reference)"

# --- the Decider's answers
printf 'Text.' >"$tmp/body"
a='[{"id":"D1","question":"Which?","answer":"This","sources":["ADR-001"]},{"id":"D2","question":"","answer":"That","sources":[]}]'
j="{\"answers\": $a}"
panel decided --issue 7 --b64 "$(b64 "$j")" --sum "$(sumof "$j")"
check "the Decider's answers go in the Decided section" diff "$tmp/body" <(printf "Text.\n\n## Decided\n- %s, the batch's Decider (\`D1\`): Which? **This** Sources: ADR-001\n- %s, the batch's Decider (\`D2\`): **That**\n" "$(date +%F)" "$(date +%F)")
panel decided --issue 7 <<<"{\"answers\": $a}"
check "once, the JSON on stdin as well" test "$(grep -c Decider "$tmp/body")" = 2
panel decided --issue 7 <<<'{"answers": [{"id":"D3","question":"How?","answer":"So","sources":["ADR-002"],"setting":"BATCH_SETTLE_TOPICS=product_direction"}]}'
check "one a setting settled names it there" grep -qF 'How? **So** (settled because of the setting BATCH_SETTLE_TOPICS=product_direction) Sources: ADR-002' "$tmp/body"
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
# One batch-land --passed labeled, and then failed on: as passed to both readers until the round's hold, not after it.
H4=$(printf '4%.0s' $(seq 40))
echo '[{"number": 4, "title": "t", "url": "u", "state": "OPEN", "headRefOid": "'"$H4"'", "headRefName": "1-batch-2026-12-06-1", "baseRefName": "main", "isDraft": true, "autoMergeRequest": null, "labels": []}]' >"$tmp/prs.json"
echo '{"order": [], "skipped": [{"number": 1, "kind": "open-pr", "why": "open PR #4 closes it", "title": "t"}], "finished": []}' >"$tmp/scope.json"
# card [LAND]: what the page says of the one PR, as a panel started now, and stopped after, reads it from GitHub, with
# BATCH_LAND=LAND in the project's settings, or none there.
card() {
    echo "${1:+BATCH_LAND=$1}" >"$tmp/project/.claude/batch.env"
    panel up --issues 7
    for _ in $(seq 50); do curl -s "$base/api/state" | grep -q '"github_at": [1-9]' && break; sleep 0.1; done
    prs "$(curl -s "$base/api/state" | jq -c '.prs[0]')"
    kill "$(pid)"
    for _ in $(seq 50); do curl -s "$base/api/version" >/dev/null || break; sleep 0.1; done
    : >"$tmp/project/.claude/batch.env"
}
touch "$tmp/ready_refused"
BATCH_PASSED_READY=1 "$root/batch-land" --passed 4 >"$tmp/out" 2>&1
check "a PR labeled as passed, then refused the ready: --passed fails" test $? = 1
next --args "$A"
check "  its label alone has the next round start on it" says '{"do": "run", "args": {"issues": [7], "land": false, "base": "origin/1-batch-2026-12-06-1"}}'
check "  and its card say it passed" test "$(card)" = 'Passed everything, and waits on you: mark it ready on GitHub to merge it.'
"$root/batch-land" --hold 4 "$H4" >"$tmp/out" 2>&1
check "  the round's hold holds it" test $? = 0
next --args "$A"
check "  then no round starts on it" says '{"do": "wait", "why": ["#1: open PR #4 closes it"]}'
check "  and its card doesn't say it passed" test "$(card)" = "$draft"
# A ready PR that doesn't say it passed. One labeled batch-landing is being landed, or was left so: its card says both.
pr4() { jq -c ".[0] += $1" "$tmp/prs.json" >"$tmp/prs.new" && mv "$tmp/prs.new" "$tmp/prs.json"; }
pr4 '{isDraft: false, labels: [{name: "batch-landing"}]}'
landing="Ready: being landed now, or left so by a land that didn’t finish. Read the batch’s verdict on it before you merge it yourself."
for l in gh ready; do
    check "a PR being landed, BATCH_LAND=$l: its card says so, and what to read before merging it by hand" test "$(card $l)" = "$landing"
done
# One with neither label: --passed marked it ready, its answer was lost, and the hold couldn't turn it back.
pr4 '{isDraft: false, labels: [{name: "batch-passed"}]}'
touch "$tmp/undo_refused"
"$root/batch-land" --hold 4 "$H4" >"$tmp/out" 2>&1
check "a ready PR the hold can't turn back: the hold fails" test $? = 1
rm "$tmp/undo_refused"
unsaid="Ready, but the batch didn’t say it passed. Don’t merge it before you read the batch’s verdict on it."
check "  and its card warns against merging it, BATCH_LAND=gh" test "$(card gh)" = "$unsaid"
check "  BATCH_LAND=ready: that the repository may merge it, too, and to turn it back into a draft" test "$(card ready)" = "Ready, but the batch didn’t say it passed, and the repository may merge it by itself. Turn it back into a draft, and don’t merge it before you read the batch’s verdict on it."
check "  BATCH_LAND=command: as with gh" test "$(card command)" = "$unsaid"
check "  BATCH_LAND unset: gh, the default" test "$(card)" = "$unsaid"
check "  BATCH_LAND no land mode, which no round starts with: the same warning" test "$(card Ready)" = "$unsaid"
rm "$tmp/ready_refused" "$tmp/on.json"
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
next --args '{"milestone": 3, "exclude": [5]}'
check "a milestone is asked for, each time" grep -q '^--milestone 3 --exclude 5 --max' "$tmp/scoped"
check "  and goes on to the next round" says '{"do": "run", "args": {"milestone": 3, "exclude": [5]}}'
echo '{"order": [], "skipped": [{"number": 1, "kind": "other-milestone", "why": "in another milestone (4)"}], "finished": [], "milestone": {"number": 3, "title": "v1", "state": "open"}}' >"$tmp/scope.json"
next --args '{"milestone": 3}'
check "done says which milestone, for the owner to close" says '{"do": "done", "left": ["#1: in another milestone (4)"], "milestone": {"number": 3, "title": "v1", "state": "open"}}'
echo '{"order": [], "skipped": [{"number": 1, "kind": "milestone-closed", "why": "milestone 3 is closed"}], "finished": [], "milestone": {"number": 3, "title": "v1", "state": "closed"}}' >"$tmp/scope.json"
next --wait --args '{"milestone": 3}'
check "a milestone closed while the run goes on ends it, waiting on nothing" says '{"do": "done", "left": ["#1: milestone 3 is closed"], "milestone": {"number": 3, "title": "v1", "state": "closed"}}'
echo '{"order": [{"number": 8}], "skipped": [], "finished": []}' >"$tmp/scope.json"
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
