#!/usr/bin/env bash
# Tests batch-split, which files an issue's parts as its sub-issues, against a fake gh that keeps GitHub's state in a file.
set -uo pipefail
tmp=$(cd "$(mktemp -d)" && pwd -P)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1"; fi; }

# The fake: issues {number: {id, number, title, body, labels}}, subs {parent: [number]}, blocked {number: [id]}.
# Each call's argv goes to argv.log, one JSON list a line.
cat >"$tmp/gh" <<'EOF'
#!/usr/bin/env python3
import json, os, re, sys
fix = os.environ["FIX"]
a = sys.argv[1:]
open(fix + "/argv.log", "a").write(json.dumps(a) + "\n")
if os.environ.get("GH_REFUSE") and "POST" in a and len([l for l in open(fix + "/argv.log") if "POST" in l]) >= int(os.environ["GH_REFUSE"]):
    sys.exit("gh: HTTP 403 refused")
st = json.load(open(fix + "/state.json"))
iss = st["issues"]
def save():
    json.dump(st, open(fix + "/state.json", "w"))
def by_id(i):
    return next(x for x in iss.values() if x["id"] == i)
path = next((x for x in a if x.startswith("repos/")), "")
if path == "repos/{owner}/{repo}":
    print(json.dumps({"owner": {"login": "own"}})); sys.exit()
if m := re.fullmatch(r"repos/\{owner\}/\{repo\}/issues/(\d+)/comments", path):
    print(json.dumps(st.get("comments", {}).get(m[1], []))); sys.exit()
if a[:2] == ["api", "user"]:
    print(json.dumps({"login": "me"})); sys.exit()
if path.startswith("repos/{owner}/{repo}/issues?"):
    print(json.dumps([dict(x, user={"login": x.get("by", "me")}) for x in iss.values() if "needs-triage" in x["labels"]])); sys.exit()
if a[:2] == ["issue", "view"] and a[3:] == ["--json", "labels,milestone"]:
    m = iss[a[2]].get("milestone")
    print(json.dumps({"labels": [{"name": l} for l in iss[a[2]]["labels"]], "milestone": m and {"number": m, "title": "v1"}}))
elif m := re.fullmatch(r"repos/\{owner\}/\{repo\}/issues/(\d+)/sub_issues", path):
    if "POST" in a:
        st["subs"].setdefault(m[1], []).append(by_id(int(a[a.index("-F") + 1].split("=")[1]))["number"])
        save(); print("{}")
    else:
        print(json.dumps([{k: iss[str(n)][k] for k in ("id", "number", "title")} for n in st["subs"].get(m[1], [])]))
elif m := re.fullmatch(r"repos/\{owner\}/\{repo\}/issues/(\d+)/dependencies/blocked_by", path):
    if "POST" in a:
        st["blocked"].setdefault(m[1], []).append(int(a[a.index("-F") + 1].split("=")[1]))
        save(); print("{}")
    else:
        print(json.dumps([{"id": i, "number": by_id(i)["number"]} for i in st["blocked"].get(m[1], [])]))
elif path == "repos/{owner}/{repo}/issues" and a[a.index("--input") + 1] == "-":
    d = json.loads(sys.stdin.read())
    n = max(int(k) for k in iss) + 1
    iss[str(n)] = {"id": 9000 + n, "number": n, "title": d["title"], "body": d["body"], "labels": d["labels"], **({"milestone": d["milestone"]} if "milestone" in d else {})}
    save(); print(json.dumps(iss[str(n)]))
else:
    sys.exit(f"unexpected: {a}")
EOF
chmod +x "$tmp/gh"
fresh() {
    cat >"$tmp/state.json" <<'EOF'
{"issues": {"5": {"id": 9005, "number": 5, "title": "big", "body": "b", "labels": ["area:ui", "needs-triage", "ready-for-agent", "needs-info", "batch"]},
            "6": {"id": 9006, "number": 6, "title": "old", "body": "", "labels": []}},
 "subs": {}, "blocked": {}}
EOF
    rm -f "$tmp/argv.log"
}
export FIX=$tmp BATCH_GH=$tmp/gh BATCH_STATE=$tmp/state
run() { (cd "$tmp" && python3 -I "$root/batch-split" "$@") >"$tmp/out" 2>"$tmp/err"; }
q() { tail -1 "$tmp/out" | python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
is() { [[ $(q "$1") == "$2" ]] || { echo "  $1 = $(q "$1" 2>&1), want $2; $(cat "$tmp/err")" >&2; return 1; }; }
st() { python3 -c "import json; s=json.load(open('$tmp/state.json')); print($1)"; }
sis() { [[ $(st "$1") == "$2" ]] || { echo "  $1 = $(st "$1" 2>&1), want $2" >&2; return 1; }; }
b64() { python3 -c 'import base64,sys; print(base64.b64encode(sys.stdin.buffer.read()).decode())'; }

# A hostile title and body: quotes, a command substitution, a semicolon, UTF-8.
evil_t="Fix \"it\"; \$(rm -rf /) 'now' — ünïcode ✓"
evil_b=$'Body `id` $(rm -rf /); echo "x"\n\nλ → ok'
EVIL_T=$evil_t EVIL_B=$evil_b python3 -c '
import json, os
print(json.dumps({"parts": [{"title": os.environ["EVIL_T"], "body": os.environ["EVIL_B"], "after": []},
                            {"title": "second", "body": "two", "after": [0]},
                            {"title": "third", "body": "three", "after": [0, 1]}]}))' >"$tmp/parts.json"

fresh
run 5 --b64 "$(b64 <"$tmp/parts.json")" --sum "$(sumof <"$tmp/parts.json")"
check "exits 0" test $? = 0
check "creates each part, in order" is "d['created']" "[7, 8, 9]"
same() { F="$1" V="$2" python3 -c 'import json,os; s=json.load(open(os.environ["FIX"] + "/state.json")); exit(s["issues"]["7"][os.environ["F"]] != os.environ["V"])'; }
check "the hostile title reaches GitHub intact" same title "$evil_t"
check "the hostile body too, its last line the split's mark" same body "$evil_b"$'\n\n<!-- batch-split of #5 -->'
check "no title or body is on any command line" bash -c "! grep -qE 'rm -rf|second|three|nïcode' '$tmp/argv.log'"
check "labels: needs-triage and the issue's own, not its triage ones" sis "[s['issues'][n]['labels'] for n in ('7', '8', '9')]" "[['needs-triage', 'area:ui'], ['needs-triage', 'area:ui'], ['needs-triage', 'area:ui']]"
check "with no milestone on the issue, none on its parts" sis "['milestone' in s['issues'][n] for n in ('7', '8', '9')]" "[False, False, False]"
check "each is a sub-issue of the issue" sis "s['subs']" "{'5': [7, 8, 9]}"
check "dependencies follow after" sis "s['blocked']" "{'8': [9007], '9': [9007, 9008]}"
check "nothing on the issue changes" sis "s['issues']['5']['labels']" "['area:ui', 'needs-triage', 'ready-for-agent', 'needs-info', 'batch']"
check "the JSON is the last line" bash -c "tail -1 '$tmp/out' | jq -e 'keys == [\"created\"] and (.created | all(type == \"number\"))' >/dev/null"

: >"$tmp/argv.log"
run 5 --b64 "$(b64 <"$tmp/parts.json")" --sum "$(sumof <"$tmp/parts.json")"
check "a rerun returns the same numbers" is "d['created']" "[7, 8, 9]"
check "creates nothing" sis "sorted(s['issues'])" "['5', '6', '7', '8', '9']"
check "and adds no dependency twice" sis "s['blocked']" "{'8': [9007], '9': [9007, 9008]}"
check "posting nothing" bash -c "! grep -q POST '$tmp/argv.log'"

fresh
python3 -c 'import json; s=json.load(open("'"$tmp"'/state.json")); s["issues"]["5"]["milestone"]=3; s["subs"]["5"]=[6]; s["issues"]["6"].update(title="second", milestone=4); json.dump(s, open("'"$tmp"'/state.json","w"))'
run 5 --parts-file "$tmp/parts.json"
check "each new part is in the issue's milestone; one reused keeps its own" sis "[s['issues'][n]['milestone'] for n in ('6', '7', '8')]" "[4, 3, 3]"

fresh
python3 -c 'import json; s=json.load(open("'"$tmp"'/state.json")); s["subs"]["5"]=[6]; s["issues"]["6"]["title"]="second"; json.dump(s, open("'"$tmp"'/state.json","w"))'
run 5 --parts-file "$tmp/parts.json"
check "--parts-file works, reusing a sub-issue with a part's title" is "d['created']" "[7, 6, 8]"
check "which isn't created again" sis "sorted(s['issues'])" "['5', '6', '7', '8']"
check "and gets the dependencies it lacks" sis "s['blocked']" "{'6': [9007], '8': [9007, 9006]}"

fresh
echo '[{"title": "only", "body": ""}]' | run 5
check "stdin works, and a bare list" is "d['created']" "[7]"
check "after may be left out" sis "s['blocked']" "{}"

bad() {
    fresh
    run 5 --b64 "$(printf '%s' "$2" | b64)" --sum "$(sumof "$2")"
    check "bad parts: $1 exits 2" test $? = 2
    check "bad parts: $1 creates nothing" test ! -e "$tmp/argv.log"
}
bad "an empty list" '{"parts": []}'
bad "a missing title" '[{"body": "x", "after": []}]'
bad "a blank title" '[{"title": "  ", "body": "x"}]'
bad "a body that isn't a string" '[{"title": "a", "body": 3}]'
bad "after out of range" '[{"title": "a", "body": "", "after": [1]}]'
bad "after naming itself" '[{"title": "a", "body": "", "after": []}, {"title": "b", "body": "", "after": [1]}]'
bad "a title twice" '[{"title": "a", "body": ""}, {"title": "a", "body": ""}]'
bad "not JSON" 'nope'
fresh
run 5 --b64 'not base64!' --sum 1:00000000
check "bad base64 exits 2" test $? = 2
# A character the command agent retyped wrong: still base64, still JSON, another body. The sum refuses it.
fix='{"parts": [{"title": "one", "body": "fix the box", "after": []}]}'
run 5 --b64 "$(retyped "$fix")" --sum "$(sumof "$fix")"
check "base64 that doesn't match its --sum exits 65" test $? = 65
check "saying so" grep -q "doesn't match its --sum" "$tmp/err"
check "and files nothing" test ! -e "$tmp/argv.log"
run 5 --b64 "$(b64 <<<"$fix")"
check "base64 with no --sum exits 65" test $? = 65
check "still filing nothing" test ! -e "$tmp/argv.log"
run x --b64 e30=
check "a bad issue number is usage" test $? = 2

# --- --from-issue: the parts triage posted on the issue, checked against the sum of the parts it returned
# comment WHO JSON: adds a comment on #5 by WHO, opening "## Agent Split", the JSON pretty-printed in a json block.
comment() {
    # shellcheck disable=SC2016 # Python, not shell
    WHO=$1 J=$2 python3 -c '
import json, os
p = os.environ["FIX"] + "/state.json"; s = json.load(open(p))
body = "## Agent Split\r\n\r\nThree parts.\r\n\r\n```json\r\n" + json.dumps(json.loads(os.environ["J"]), indent=2, ensure_ascii=False).replace("\n", "\r\n") + "\r\n```\r\n"
s.setdefault("comments", {}).setdefault("5", []).append({"user": {"login": os.environ["WHO"]}, "body": body})
json.dump(s, open(p, "w"))'
}
# The workflow's sum: of {"parts": [{title, body, after}]}, compact, as JSON.stringify writes it (jq's here).
wsum() { sumof "$(jq -c '{parts: [(.parts // .)[] | {title, body, after: (.after // [])}]}' <<<"$1")"; }
posted=$(cat "$tmp/parts.json")
other='{"parts": [{"title": "stale", "body": "an earlier split", "after": []}]}'
posts() { grep -c POST "$tmp/argv.log" 2>/dev/null; }

fresh
comment own "$other"; comment own "$posted"; comment someone "$other"
run 5 --from-issue --sum "$(wsum "$posted")"
check "--from-issue files the owner's latest Agent Split, past a stranger's" is "d['created']" "[7, 8, 9]"
check "its hostile title intact" same title "$evil_t"
check "and body" same body "$evil_b"$'\n\n<!-- batch-split of #5 -->'

fresh
comment someone "$posted"
run 5 --from-issue --sum "$(wsum "$posted")"
check "only a stranger's comment: exits 2" test $? = 2
check "filing nothing" test "$(posts)" = 0

fresh
printf 'BATCH_APP_ID=1\nBATCH_APP_INSTALLATION_ID=2\nBATCH_APP_SLUG=batchy\n' >"$tmp/app.env"
comment 'batchy[bot]' "$posted"
BATCH_APP_ENV=$tmp/app.env run 5 --from-issue --sum "$(wsum "$posted")"
check "the batch App's comment counts" is "d['created']" "[7, 8, 9]"

# Parts on the issue that aren't the ones triage returned (one character differs): refused, nothing filed.
fresh
comment own "${posted/three/thref}"
run 5 --from-issue --sum "$(wsum "$posted")"
check "parts that don't match the sum exit 65" test $? = 65
check "saying so" grep -q "don't match --sum" "$tmp/err"
check "and file nothing" test "$(posts)" = 0
run 5 --from-issue
check "--from-issue with no --sum exits 65" test $? = 65
fresh
comment own '{"parts": "x"}'
run 5 --from-issue --sum 1:00000000
check "a comment with no list of parts exits 2" test $? = 2

fresh
GH_REFUSE=4 run 5 --b64 "$(b64 <"$tmp/parts.json")" --sum "$(sumof <"$tmp/parts.json")"
check "a refusing gh exits 1" test $? = 1
check "naming the parts made so far" grep -q "made so far: #7, #8" "$tmp/err"
check "in the JSON too" is "d['created']" "[7, 8]"

# A part filed whose sub-issue link failed: a rerun links it, creating nothing again.
fresh
GH_REFUSE=2 run 5 --b64 "$(b64 <"$tmp/parts.json")" --sum "$(sumof <"$tmp/parts.json")"
check "a link refused after the first part is filed: exit 1" test $? = 1
check "  #7 filed, not a sub-issue" sis "(sorted(s['issues']), s['subs'])" "(['5', '6', '7'], {})"
run 5 --b64 "$(b64 <"$tmp/parts.json")" --sum "$(sumof <"$tmp/parts.json")"
check "the rerun takes #7 as the first part, links it, and files the rest" is "d['created']" "[7, 8, 9]"
check "  no duplicate" sis "sorted(s['issues'])" "['5', '6', '7', '8', '9']"
check "  every part a sub-issue" sis "s['subs']" "{'5': [7, 8, 9]}"
fresh
python3 -c 'import json; s=json.load(open("'"$tmp"'/state.json")); s["issues"]["7"]={"id": 9007, "number": 7, "title": "second", "body": "x\n\n<!-- batch-split of #5 -->", "labels": ["needs-triage"], "by": "stranger"}; json.dump(s, open("'"$tmp"'/state.json","w"))'
run 5 --parts-file "$tmp/parts.json"
check "a stranger's issue carrying the mark is never taken: the part is filed anew" is "d['created']" "[8, 9, 10]"

# An organization's repository with no App: the Agent Split comment by batch-gh's own login counts.
fresh
comment me "$posted"
run 5 --from-issue --sum "$(wsum "$posted")"
check "the split by batch-gh's login (no App) is filed" is "d['created']" "[7, 8, 9]"

echo "test split: $checks checks, $failures failures"
[[ $failures == 0 ]]
