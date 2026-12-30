#!/usr/bin/env bash
# Tests batch-scope, the batch workflow's scope and build order , against a fake gh reading a graph.
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1"; fi; }

# The graph: issue -> title, state, labels, children (sub-issues) and blockers (blocked_by).
#   100 (parent, blocked by 400) -> 101 (blocked by 200), 102 (parent) -> 103 (blocked by 300), 104 (closed)
#   300 (parent) -> 301, 302 (wontfix);  500 unrelated;  700 <-> 701 a cycle;  800 has an open PR
# and, with the milestone an issue is in (ms):
#   milestone 3 holds 2000 (parent) -> 2001 (in none), 2002 (in 4), 2003 (in 3), 2005 (in none) -> 2006 (in 4);
#   2010, blocked by 2020 (parent, in 4) -> 2021 (in 5), 2022 (in none);  2030 (closed), 2040 (needs-info, P1), 2050 (wontfix)
#   milestone 6 holds 2100 (parent) -> 2101 (in 4), and 2110, blocked by 2100
# and, for a blocker partly outside the round:
#   4001, blocked by 4010 (parent) -> 4011, 4012;  4002, blocked by 4020 (parent) -> 4021, 4022 (closed)
#   4003, blocked by 4030 (parent) -> 4031 (parent) -> 4032, 4033
#   4006, blocked by 4005, blocked by 4040 (parent) -> 4004 (blocked by 4001), 4041
cat >"$tmp/graph.json" <<'EOF'
{"100": {"children": [101, 102, 104], "blockers": [400]},
 "101": {"blockers": [200]}, "102": {"children": [103]}, "103": {"blockers": [300]}, "104": {"state": "closed"},
 "200": {}, "300": {"children": [301, 302]}, "301": {}, "302": {"labels": ["wontfix"]}, "400": {}, "500": {}, "600": {}, "601": {},
 "700": {"blockers": [701]}, "701": {"blockers": [700]}, "800": {}, "900": {"blockers": [901]}, "901": {},
 "50": {"children": [51, 52, 53, 54]}, "51": {}, "52": {"blockers": [51]}, "53": {"blockers": [52]}, "54": {},
 "70": {"children": CHILDREN}, "80": {"more": true},
 "2000": {"ms": 3, "children": [2001, 2002, 2003, 2005]}, "2001": {}, "2002": {"ms": 4}, "2003": {"ms": 3, "labels": ["P2"]},
 "2005": {"children": [2006]}, "2006": {"ms": 4},
 "2010": {"ms": 3, "created": "2020", "blockers": [2020]}, "2020": {"ms": 4, "children": [2021, 2022]}, "2021": {"ms": 5}, "2022": {},
 "2030": {"ms": 3, "state": "closed"}, "2040": {"ms": 3, "labels": ["needs-info", "P1"]}, "2050": {"ms": 3, "labels": ["wontfix"]},
 "2100": {"ms": 6, "children": [2101]}, "2101": {"ms": 4}, "2110": {"ms": 6, "blockers": [2100]},
 "2200": {"ms": 7}, "2201": {"ms": 7, "state": "closed"}, "2300": {"ms": 9, "state": "closed"},
 "60": {"children": [104]}, "61": {"blockers": [60]}, "62": {"labels": ["needs-info"]}, "63": {"labels": ["ready-for-human"]},
 "3001": {}, "3002": {}, "3003": {}, "3004": {}, "3005": {}, "3006": {}, "3007": {}, "3008": {}, "3009": {}, "3010": {}, "3011": {},
 "4001": {"blockers": [4010]}, "4010": {"children": [4011, 4012]}, "4002": {"blockers": [4020]}, "4020": {"children": [4021, 4022]}, "4022": {"state": "closed"},
 "4003": {"blockers": [4030]}, "4030": {"children": [4031]}, "4031": {"children": [4032, 4033]},
 "4004": {"blockers": [4001]}, "4005": {"blockers": [4040]}, "4006": {"blockers": [4005]}, "4040": {"children": [4004, 4041]},
 "67": {"labels": ["Held", "ready-for-human"]}, "68": {"blockers": [67]}, "69": {"labels": ["on ice", "needs-triage"]}}
EOF
perl -pi -e "s/CHILDREN/[$(seq 1001 1045 | paste -sd, -)]/" "$tmp/graph.json"
echo '[{"number": 42, "closingIssuesReferences": [{"number": 800}]}]' >"$tmp/prs.json"
cat >"$tmp/gh" <<'EOF'
#!/usr/bin/env python3
import json, os, re, sys
g = json.load(open(os.environ["FIX"] + "/graph.json"))
def issue(n):
    d = g.get(str(n), {})
    return {"number": n, "title": f"t{n}", "state": d.get("state", "open"), "labels": [{"name": l} for l in d.get("labels", [])]}
a = " ".join(sys.argv[1:])
if a.startswith("issue view"):
    if os.environ.get("VIEW_FAIL"): sys.exit("gh: HTTP 502")
    i = issue(int(sys.argv[3])); print(json.dumps({"state": i["state"].upper(), "labels": i["labels"]})); sys.exit()
if a.startswith("pr list --state all"):
    print('[{"number": 9}]' if "200-batch-2026-01-02-1" in a else "[]"); sys.exit()
if a.startswith("pr list --state open --label batch-landing"):
    open(os.environ["FIX"] + "/landing-call", "w").write(a)
    if os.environ.get("LANDING_FAIL"): sys.exit("gh: HTTP 502")
    print(os.environ.get("LANDING", "[]")); sys.exit()
if a.startswith("pr list"):
    print(open(os.environ["FIX"] + "/prs.json").read()); sys.exit()
# A branch's activity, newest first: $FIX/activity.json, ref -> its entries.
if sys.argv[1:5] == ["api", "-X", "GET", "repos/{owner}/{repo}/activity"]:
    open(os.environ["FIX"] + "/activity-calls", "a").write(a + "\n")
    if os.environ.get("ACTIVITY_FAIL"): sys.exit("gh: HTTP 403")
    arg = dict(x.split("=", 1) for x in sys.argv[5:] if "=" in x)
    print(json.dumps(json.load(open(os.environ["FIX"] + "/activity.json")).get(arg["ref"], [])[:int(arg["per_page"])])); sys.exit()
if a.startswith("issue list"):
    open(os.environ["FIX"] + "/listed", "w").write(a)
    print(open(os.environ["FIX"] + "/queue.json").read()); sys.exit()
if sys.argv[1:3] != ["api", "graphql"]: sys.exit(f"unexpected: {a}")
open(os.environ["FIX"] + "/calls", "a").write("graphql\n")
def ms(n):
    m = g.get(str(n), {}).get("ms")
    return m and {"number": m}
def node(n):
    i = issue(n)
    return {"number": n, "title": i["title"], "state": i["state"].upper(), "milestone": ms(n)}
# A milestone's issues, 2 a page: 7 is closed, 8 holds nothing, 99 doesn't exist.
if "milestone(number:" in a:
    arg = dict(x.split("=", 1) for x in sys.argv if re.match(r"(number|after)=", x))
    if os.environ.get("MS_FAIL"): sys.exit("gh: HTTP 502")
    m = int(arg["number"])
    held = [int(n) for n, d in g.items() if d.get("ms") == m and ("CLOSED" in a or d.get("state") != "closed")]
    at = int(arg.get("after", 0))
    print(json.dumps({"data": {"repository": {"milestone": None if m == 99 else {"number": m, "title": f"v{m}", "state": "CLOSED" if m == 7 else "OPEN",
        "issues": {"pageInfo": {"hasNextPage": at + 2 < len(held), "endCursor": str(at + 2)}, "nodes": [node(n) for n in held[at:at + 2]]}}}}})); sys.exit()
def full(n):
    d = g.get(str(n), {})
    edge = lambda k: {"pageInfo": {"hasNextPage": d.get("more", False)}, "nodes": [node(x) for x in d.get(k, [])]}
    return dict(node(n), createdAt=d.get("created", "2024"), labels={"nodes": issue(n)["labels"]}, subIssues=edge("children"), blockedBy=edge("blockers"))
print(json.dumps({"data": {"repository": {f"i{n}": full(int(n)) for n in re.findall(r"issue\(number: (\d+)\)", a)}}}))
EOF
chmod +x "$tmp/gh"
export FIX=$tmp BATCH_GH=$tmp/gh BATCH_STATE=$tmp/state
mkdir -p "$tmp/state"
# A checkout whose origin can be read and has no branch: batch-scope stops at one that can't.
git init -q --bare "$tmp/bare.git"
git init -q "$tmp/plain"
git -C "$tmp/plain" remote add origin "$tmp/bare.git"
scope() { (cd "$tmp/plain" && python3 -I "$root/batch-scope" "$@") >"$tmp/out" 2>"$tmp/err"; }
q() { python3 -c "import json,sys; d=json.load(open('$tmp/out')); print($1)"; }
is() { [[ $(q "$1") == "$2" ]] || { echo "  $1 = $(q "$1"), want $2" >&2; return 1; }; }

scope --named 100
check "named: exits 0" test $? = 0
check "named: leaves in build order, blockers first" is "[o['number'] for o in d['order']]" "[200, 301, 400, 101]"
check "named: a leaf waits on its own and its parent's blockers" is "[o['blocked_by'] for o in d['order'] if o['number']==101][0]" "[200, 400]"
check "named: parents are never built" is "d['parents']" "[100, 102, 300]"
check "named: a wontfix leaf is skipped" is "{s['number']: s['why'] for s in d['skipped']}[302]" "labeled wontfix"
check "named: a grandchild waiting on a skipped blocker's leaf is skipped" is "{s['number']: s['why'] for s in d['skipped']}[103]" "waits on #302 (skipped)"
check "named: a closed child is out" is "104 in [o['number'] for o in d['order']] + [s['number'] for s in d['skipped']]" "False"
check "named: an unrelated issue is out of scope" is "500 in [o['number'] for o in d['order']]" "False"
check "named: nothing left past the order" is "d['queue_empty']" "True"
check "named: the JSON has the shape the workflow checks" is "all(type(o['number']) is int and type(o['title']) is str and all(type(b) is int for b in o['blocked_by']) for o in d['order']) and all(type(n) is int for n in d['parents']) and all(type(x['number']) is int and type(x['why']) is str for x in d['skipped']) and type(d['queue_empty']) is bool" "True"

check "named: each skip has a kind and final, beside its why" is "[(s['number'], s['kind'], s['final']) for s in d['skipped']]" "[(103, 'waits-skipped', True), (302, 'label', True)]"

scope --named 100 --max 1
check "named --max 1: a prefix of max+2" is "[o['number'] for o in d['order']]" "[200, 301, 400]"
check "named --max 1: more is left" is "d['queue_empty']" "False"

scope --named 100 --exclude 200
check "named: an excluded blocker skips what waits on it" is "{s['number']: s['why'] for s in d['skipped']}[101]" "waits on #200 (skipped)"

scope --named 700
check "named: a cycle is skipped" is "sorted(s['number'] for s in d['skipped'] if s['why']=='in a dependency cycle')" "[700, 701]"
check "named: a cycle builds nothing" is "d['order']" "[]"
check "named: a cycle's kind is final" is "sorted(set((s['kind'], s['final']) for s in d['skipped']))" "[('cycle', True)]"

scope --named 800
check "named: an issue an open PR closes is skipped" is "d['skipped'][0]['why']" "open PR #42 closes it"
check "named: and waits on the PR, not final" is "(d['skipped'][0]['kind'], d['skipped'][0]['final'])" "('open-pr', False)"

scope --ranked 900 500
check "ranked: an open blocker outside the list skips" is "{s['number']: s['why'] for s in d['skipped']}[900]" "open blocker #901 outside the batch"
check "ranked: the rest keeps its rank" is "[o['number'] for o in d['order']]" "[500]"
check "ranked: an outside blocker's kind is final" is "(d['skipped'][0]['kind'], d['skipped'][0]['final'])" "('blocker-outside', True)"
scope --ranked 901 900 500
check "ranked: a blocker in the list goes first and is waited on" is "[(o['number'], o['blocked_by']) for o in d['order']]" "[(901, []), (900, [901]), (500, [])]"
scope --ranked 100
check "ranked: a parent is skipped" is "d['skipped'][0]['why']" "has open sub-issues"
check "ranked: as a parent, final" is "(d['skipped'][0]['kind'], d['skipped'][0]['final'])" "('parent', True)"

scope --ranked 62 63
check "ranked: needs-info and ready-for-human are skipped" is "d['order']" "[]"
scope --named 62 63
check "named: both are taken in" is "[o['number'] for o in d['order']]" "[62, 63]"
echo '{"issues": {"62": {"skipped": true, "questions": []}, "63": {"skipped": false, "questions": [{"answer": "x"}, {"answer": ""}]}, "500": {"questions": [{"answer": "x"}]}}}' >"$tmp/state/panel.json"
scope --named 62 63 500
check "the panel: a skipped issue and one with an open question stay out" is "[(s['number'], s['why']) for s in d['skipped']]" "[(62, 'skipped by the owner'), (63, \"waits on the owner's answer\")]"
check "the panel: an answered one builds" is "[o['number'] for o in d['order']]" "[500]"
check "the panel: the owner's skip is final, a question isn't" is "[(s['kind'], s['final']) for s in d['skipped']]" "[('owner-skipped', True), ('owner-question', False)]"
rm "$tmp/state/panel.json"
scope --named 60 61 --status
check "a parent whose sub-issues are all closed isn't built, and is finished" is "(d['finished'], [o['number'] for o in d['order']])" "([{'number': 60, 'child': 104}], [61])"
check "--status lists the closed sub-issues" is "d['done']" "[{'number': 104, 'title': 't104'}]"
check "a finished parent's kind is final" is "[(s['number'], s['kind'], s['final']) for s in d['skipped']]" "[(60, 'finished', True)]"

# The queue, ranked in code: a P1-P3 label, then how many queued issues wait on it, then age.
cat >"$tmp/queue.json" <<'EOF'
[{"number": 500, "labels": [], "createdAt": "2020-01-01T00:00:00Z"},
 {"number": 200, "labels": [{"name": "P2"}], "createdAt": "2022-01-01T00:00:00Z"},
 {"number": 900, "labels": [{"name": "P2"}, {"name": "area"}], "createdAt": "2020-01-01T00:00:00Z"},
 {"number": 901, "labels": [{"name": "P2"}], "createdAt": "2023-01-01T00:00:00Z"},
 {"number": 400, "labels": [{"name": "P1"}], "createdAt": "2024-01-01T00:00:00Z"}]
EOF
scope --queue --max 10
check "queue: P1 first, then the P2 another waits on, then by age, unlabeled last" is "[(o['number'], o['blocked_by']) for o in d['order']]" "[(400, []), (901, []), (900, [901]), (200, []), (500, [])]"
check "queue: it lists the open issues labeled for the queue" grep -q 'issue list --state open .*label:ready-for-agent,needs-triage' "$tmp/listed"
check "queue: nothing left past the order" is "d['queue_empty']" "True"
scope --queue --exclude 400 --max 1
check "queue: --exclude and --max as with --ranked" is "([o['number'] for o in d['order']], d['skipped'][0]['kind'], d['queue_empty'])" "([901, 900, 200], 'excluded', False)"
echo '[]' >"$tmp/queue.json"
scope --queue
check "queue: an empty queue is empty" is "(d['order'], d['queue_empty'])" "([], True)"

why() { echo "{s['number']: (s['kind'], s['final'], s['why']) for s in d['skipped']}[$1]"; }
orders() { echo "[o['number'] for o in d['order']]"; }

# A blocker that is a parent with an open sub-issue outside the round isn't done when the ones in it are.
echo '[{"number": 4001}, {"number": 4010}, {"number": 4011}]' >"$tmp/queue.json"
scope --queue
check "queue: an open sub-issue of its blocker outside the queue skips an issue, for good" is "$(why 4001)" "('blocker-outside', True, 'blocker #4010 has an open sub-issue outside the batch, #4012')"
check "  the blocker's sub-issue in the queue still builds" is "$(orders)" "[4011]"
scope --ranked 4001 4010 4011 4012
check "ranked: with every open sub-issue of its blocker in the list, an issue comes after them" is "[(o['number'], o['blocked_by']) for o in d['order']]" "[(4011, []), (4012, []), (4001, [4011, 4012])]"
scope --ranked 4002 4020 4021
check "  a closed one outside it holds nothing up" is "[(o['number'], o['blocked_by']) for o in d['order']]" "[(4021, []), (4002, [4021])]"
scope --ranked 4003 4030 4031 4032
check "ranked: an open one outside the list two levels down skips an issue too" is "($(why 4003), $(orders))" "(('blocker-outside', True, 'blocker #4030 has an open sub-issue outside the batch, #4033'), [4032])"
scope --ranked 4006 4005 4040 4041 4004 4001 4010 4011
check "ranked: what waits on an issue skipped so is skipped, down the chain and through a parent" is "({s['number']: s['why'] for s in d['skipped'] if s['kind'] != 'parent'}, $(orders))" "({4001: 'blocker #4010 has an open sub-issue outside the batch, #4012', 4004: 'waits on #4001 (skipped)', 4005: 'waits on #4004 (skipped)', 4006: 'waits on #4005 (skipped)'}, [4041, 4011])"
scope --ranked 500 4001 4010 4011 4012 --max 0
check "ranked: --max cuts an issue with the sub-issue of its blocker it waits on" is "($(orders), [s['number'] for s in d['skipped']], d['queue_empty'])" "([500, 4011], [4010], False)"

# A milestone: its open issues and what they reach, read again each time, in the queue's order.
scope --milestone 3
check "milestone: exits 0" test $? = 0
check "milestone: its issues and what they reach, P1 first, then P2, then what others wait on, then age" is "$(orders)" "[2040, 2003, 2021, 2022, 2010, 2001]"
check "milestone: a blocker outside it is built, all of it, and waited on" is "[o['blocked_by'] for o in d['order'] if o['number'] == 2010]" "[[2021, 2022]]"
check "milestone: a sub-issue in another milestone is left out, for good" is "$(why 2002)" "('other-milestone', True, 'in another milestone (4)')"
check "milestone: at any depth" is "$(why 2006)" "('other-milestone', True, 'in another milestone (4)')"
check "milestone: wontfix is skipped, needs-info taken in" is "$(why 2050)" "('label', True, 'labeled wontfix')"
check "milestone: nothing else is skipped" is "sorted(s['number'] for s in d['skipped'])" "[2002, 2006, 2050]"
check "milestone: it says which" is "d['milestone']" "{'number': 3, 'title': 'v3', 'state': 'open'}"
scope --named 2000
check "named: a sub-issue in another milestone is still taken" is "sorted($(orders))" "[2001, 2002, 2003, 2006]"
check "named: and no milestone is given" is "'milestone' in d" "False"
scope --milestone 6
check "milestone: a sub-issue in another one is built when an issue in scope waits on its parent" is "([(o['number'], o['blocked_by']) for o in d['order']], d['skipped'])" "([(2101, []), (2110, [2101])], [])"
scope --milestone 3 --exclude 2040 2021 --max 1
check "milestone: --exclude and --max as with --named" is "($(orders), $(why 2010)[0], d['queue_empty'])" "([2003, 2022, 2001], 'waits-skipped', True)"
scope --milestone 3 --status
check "milestone --status: its closed issues are done" is "d['done']" "[{'number': 2030, 'title': 't2030'}]"
scope --milestone 8
check "milestone: one holding nothing is empty" is "(d['order'], d['skipped'], d['queue_empty'])" "([], [], True)"
scope --milestone 7 --status
check "milestone: a closed one builds nothing, and its open issues are left" is "($(orders), $(why 2200), d['milestone']['state'])" "([], ('milestone-closed', True, 'milestone 7 is closed'), 'closed')"
check "milestone: its closed issues are still done" is "d['done']" "[{'number': 2201, 'title': 't2201'}]"
scope --milestone 99
check "milestone: one that isn't there builds nothing, exit 0" is "($?, d['order'], d['skipped'], d['milestone'])" "(0, [], [], {'number': 99, 'title': '', 'state': 'missing'})"
MS_FAIL=1 scope --milestone 3
check "milestone: GitHub unreadable exits 1" test $? = 1
scope --milestone 3 --named 100
check "milestone: not with named issues" test $? = 2
scope --milestone 0
check "milestone: 0 is no number" test $? = 2
rm -f "$tmp/calls"
scope --milestone 3 --probe
check "--probe: only whether it can be run" is "d" "{'milestone': {'number': 3, 'title': 'v3', 'state': 'open'}}"
check "--probe: in one call, reading no issue's graph" test "$(wc -l <"$tmp/calls")" -eq 1
scope --queue --probe
check "--probe is --milestone's" test $? = 2
echo x >"$tmp/calls"

# Branches on origin, and a round on an open PR's branch.
repo=$tmp/repo
git init -q --bare "$tmp/origin.git"
git init -q "$repo"
g() { git -C "$repo" -c user.name=t -c user.email=t@t -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"; }
g commit -q --allow-empty -m "GH #500: on main"
g remote add origin "$tmp/origin.git"
g push -q origin HEAD:refs/heads/main HEAD:refs/heads/500-mine HEAD:refs/heads/200-batch-2026-01-02-1 HEAD:refs/heads/301-batch-2026-01-02-2
g commit -q --allow-empty -m "GH #51: carried"
g push -q origin HEAD:refs/heads/51-batch-x
g fetch -q origin
rscope() { (cd "$repo" && python3 -I "$root/batch-scope" "$@") >"$tmp/out" 2>"$tmp/err"; }
rscope --named 500 200 301
check "a branch on origin takes its issue, but a batch's whose PR doesn't close it" is "[o['number'] for o in d['order']]" "[200]"
# A project's own names (BATCH_BRANCH_FORMAT, BATCH_ISSUE_BRANCH): issue-<n>/ takes an issue, and its batch branches
# are read the same way.
g push -q origin HEAD:refs/heads/issue-600/fix HEAD:refs/heads/issue-200/batch-2026-01-02-3 HEAD:refs/heads/601-plain
printf 'BATCH_BRANCH_FORMAT=issue-{lead}/batch-{batch}\nBATCH_ISSUE_BRANCH=issue-{n}/\n' >"$BATCH_ROOT/.claude/batch.env"
rscope --named 600 601 200
check "with its own names: issue-<n>/ takes it, an issue-<n>/batch- branch with no PR too, a plain <n>- branch never" is "[o['number'] for o in d['order']]" "[601]"
: >"$BATCH_ROOT/.claude/batch.env"
rscope --named 50 --on origin/51-batch-x
check "--on: only what waits on the branch's issues, and what waits on that" is "[(o['number'], o['blocked_by']) for o in d['order']]" "[(52, []), (53, [52])]"
check "--on: the rest builds from main" is "{s['number']: s['why'] for s in d['skipped']}" "{54: 'builds from main'}"
check "--on: which isn't final" is "[(s['kind'], s['final']) for s in d['skipped']]" "[('builds-from-main', False)]"
rscope --named 50 --on origin/none
check "--on: an unreadable branch exits 1" test $? = 1
g remote set-url origin "$tmp/none.git"
rscope --named 500 200 301
check "origin unreadable: exits 1, rather than take each issue for free" test $? = 1
check "  prints no order" test ! -s "$tmp/out"
check "  and says so in one line, since a relay passes on the last" bash -c "[[ \$(wc -l <'$tmp/err') -eq 1 ]] && grep -q \"^scope: can't read origin's branches: .*none.git\" '$tmp/err'"
g remote set-url origin "$tmp/origin.git"

rscope --milestone 3 --on origin/51-batch-x
check "--on: a milestone's round takes only what needs the branch" is "$(orders)" "[]"

# A branch with no commit of its own takes its issue only while an open PR comes from it, or while it is recent: by
# GitHub's word on the last push to it, never by its tip's age, since main here hasn't moved for a week. The tip each
# is at is on main; main has moved on since.
old=$(g rev-parse origin/main) now=$(date +%s)
g checkout -q --detach "$old"
g commit -q --allow-empty -m "main, a week ago" --date "$((now - 604800)) +0000"
week=$(g rev-parse HEAD)
g push -q origin HEAD:refs/heads/main "$old:refs/heads/3001-old" "$week:refs/heads/3002-claimed" "$old:refs/heads/3004-pr" \
    "$old:refs/heads/3005-unlisted" "$old:refs/heads/3006-moved" "$old:refs/heads/3007-a" "$old:refs/heads/3008-batch-2026-01-02-4" \
    "$old:refs/heads/3010-a&b" "$old:refs/heads/3011-odd"
g fetch -q origin
g commit -q --allow-empty -m "work of its own"
g push -q origin HEAD:refs/heads/3003-work HEAD:refs/heads/3007-b
git clone -q "$tmp/origin.git" "$tmp/away" 2>/dev/null
git -C "$tmp/away" -c user.name=t -c user.email=t@t -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -q --allow-empty -m "never fetched"
git -C "$tmp/away" push -q origin HEAD:refs/heads/3009-elsewhere
cat >"$tmp/activity.py" <<PY
import json, time
at = lambda h: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime($now - h * 3600))
one = lambda name, tip, h, **k: {f"refs/heads/{name}": [dict({"ref": f"refs/heads/{name}", "before": "0" * 40, "after": tip, "timestamp": at(h), "activity_type": "branch_creation"}, **k)]}
old, week = "$old", "$week"
d = {**one("3001-old", old, 25), **one("3002-claimed", week, 2), **one("3003-work", old, 99), **one("3004-pr", old, 99), **one("3006-moved", week, 99),
     **one("3007-a", old, 99), **one("3008-batch-2026-01-02-4", old, 99), **one("3009-elsewhere", old, 99), **one("3010-a&b", old, 99), **one("3011-odd", old, 99, timestamp="a while ago")}
# Pushed to again since: the newest entry counts, not the branch's creation.
d["refs/heads/3002-claimed"] += one("3002-claimed", old, 99)["refs/heads/3002-claimed"]
json.dump(d, open("$tmp/activity.json", "w"))
PY
python3 "$tmp/activity.py"
echo '[{"number": 42, "headRefName": "x", "closingIssuesReferences": [{"number": 800}]}, {"number": 43, "headRefName": "3004-pr", "closingIssuesReferences": []}]' >"$tmp/prs.json"
ignored() { echo "[(x['number'], x['branch']) for x in d.get('ignored', [])]"; }
taken="('branch', False, \"a branch of #%s's is on origin\")"
# shellcheck disable=SC2059 # the format is the constant above
took() { is "$(why "$1")" "$(printf "$taken" "$1")"; }
rm -f "$tmp/activity-calls"
rscope --named 3001 3002 3003 3004
check "an issue whose only branch is empty and old is in the order" is "$(orders)" "[3001]"
check "  and the branch is named as ignored, no other" is "$(ignored)" "[(3001, '3001-old')]"
check "  one empty but pushed two hours ago, at a commit a week old, is taken" took 3002
check "  one with a commit of its own is taken, whatever its age" took 3003
check "  one empty and old that an open PR comes from is taken" took 3004
check "  GitHub is asked only about the empty ones no PR comes from, a call each" bash -c "[[ \$(sort '$tmp/activity-calls') == \$'api -X GET repos/{owner}/{repo}/activity -f ref=refs/heads/3001-old -f per_page=1\napi -X GET repos/{owner}/{repo}/activity -f ref=refs/heads/3002-claimed -f per_page=1' ]]"
check "  it is still on origin" git -C "$tmp/origin.git" show-ref -q --verify refs/heads/3001-old
ACTIVITY_FAIL=1 rscope --named 3001
check "with GitHub's activity unread, the branch counts as taken, exit 0" bash -c "[[ $? == 0 ]] && grep -q 'branch of #3001' '$tmp/out'"
check "  and none is named as ignored" is "'ignored' in d" "False"
rscope --named 3005 3006 3009 3011
check "so does one GitHub lists nothing for" took 3005
check "  one whose last push left it at another commit" took 3006
check "  one at a commit this checkout hasn't got" took 3009
check "  and one whose time can't be read" took 3011
check "  none of them ignored" is "$(ignored)" "[]"
rscope --named 3007 3008 3010
check "an issue with an empty branch and one that holds work is taken, and neither is named" took 3007
check "  a batch's empty branch with no PR is ignored alike, and a name that needs encoding is asked for whole" is "($(orders), $(ignored))" "([3008, 3010], [(3008, '3008-batch-2026-01-02-4'), (3010, '3010-a&b')])"
BATCH_EMPTY_BRANCH_H=26 rscope --named 3001 3002
check "BATCH_EMPTY_BRANCH_H is the limit, in hours: 26 keeps one 25 hours old" is "$(orders)" "[]"
BATCH_EMPTY_BRANCH_H=1 rscope --named 3001 3002
check "  1 ignores one 2 hours old too" is "$(orders)" "[3001, 3002]"
BATCH_EMPTY_BRANCH_H=soon rscope --named 3001 3002
check "  one that is no number is the default, 24" is "$(orders)" "[3001]"

rm "$tmp/calls"
scope --named 70 --max 98
check "a wide tree is all read" is "len(d['order'])" "45"
check "in a call for the top and three for its 45 sub-issues" test "$(wc -l <"$tmp/calls")" -eq 4
scope --named 80
check "more sub-issues than a call returns exits 1" test $? = 1

LANDING='[{"number": 42}, {"number": 9}]' scope --landing
check "--landing: the open PRs labeled batch-landing" is "d" "{'landing': [9, 42]}"
check "--landing: asked of GitHub by label, open only" grep -q '^pr list --state open --label batch-landing --limit 500 --json number$' "$tmp/landing-call"
scope --landing
check "--landing: none" is "d" "{'landing': []}"
LANDING_FAIL=1 scope --landing
check "--landing: GitHub unreadable exits 1" test $? = 1
scope --landing --named 100
check "--landing takes no other mode" test $? = 2

# BATCH_SKIP_LABELS: the project's own labels keep an issue out, named in the run or not, and what waits on it.
scope --named 67 68 69 901
check "no label of the project's: taken in" is "sorted(o['number'] for o in d['order'])" "[67, 68, 69, 901]"
export BATCH_SKIP_LABELS=' held, on ice,'
scope --named 67 68 69 901
check "BATCH_SKIP_LABELS: skipped though named, ignoring case" is "{s['number']: (s['kind'], s['final'], s['why']) for s in d['skipped'] if s['number'] != 68}" "{67: ('label', True, 'labeled held'), 69: ('label', True, 'labeled on ice')}"
check "  what waits on one is skipped" is "{s['number']: s['why'] for s in d['skipped']}[68]" "waits on #67 (skipped)"
check "  the rest still builds" is "[o['number'] for o in d['order']]" "[901]"
scope --named 68
check "  a blocker the run reaches by itself isn't taken in" is "d['order']" "[]"
scope --ranked 69
check "  nor one given with --ranked" is "d['skipped'][0]['why']" "labeled on ice"
scope --named 302
check "  wontfix still skips" is "d['skipped'][0]['why']" "labeled wontfix"
scope --check 67
check "--check: a label put on since stops the build, exit 3" test $? = 3
check "  and says which" is "d" "{'number': 67, 'ok': False, 'why': 'labeled held'}"
scope --check 104
check "--check: so does closing it" test $? = 3
scope --check 500
check "--check: any other may build" test $? = 0
check "  needs-info among them: its triage asked" bash -c "cd '$tmp' && python3 -I '$root/batch-scope' --check 62 >/dev/null"
VIEW_FAIL=1 scope --check 500
check "--check: GitHub unreadable exits 1" test $? = 1
scope --check 0
check "--check takes an issue's number" test $? = 2
unset BATCH_SKIP_LABELS

scope --bogus
check "usage exits 2" test $? = 2

echo "test scope: $checks checks, $failures failures"
[[ $failures -eq 0 ]]
