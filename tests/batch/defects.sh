#!/usr/bin/env bash
# Tests what comes back of a round after it merged (lib/defects.py) and the owner's marks on what was settled without
# them, as batch-tally keeps and sends both and batch-retro counts them: round records written here, a fake gh that
# answers with each PR's side of GitHub, a real git for a revert pushed with no PR, and a collector that refuses every
# post, so the records stay in the spool. Words that must never be sent start SECRET.
set -uo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
export BATCH_JOURNALS_DIR=$tmp/none BATCH_OTLP_URL=http://127.0.0.1:9/v1/logs BATCH_GH=$tmp/gh
state=$XDG_STATE_HOME/batch/testproj
spool=$state/telemetry/spool.jsonl
checks=0 failures=0 rc=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1 (exit $rc, err '$(head -c 400 "$tmp/err")', defects $(jq -c '.defects.found' "$state"/history/escalations/*.json 2>&1 | head -c 700))"; fi; }
tally() { "$root/batch-tally" --pending --send >"$tmp/out" 2>"$tmp/err"; rc=$?; }
# f BATCH EXPR: EXPR holds of the batch's file. found BATCH: its defects, `kind target by`, in order.
f() { jq -e "$2" "$state/history/escalations/$1.json" >/dev/null 2>&1; }
found() { jq -r '[.defects.found[] | "\(.kind) \(if .issue then "#\(.issue)" else "PR \(.pr)" end) \(.by)"] | join(", ")' "$state/history/escalations/$1.json" 2>/dev/null; }
sent() { jq -rs "[.[] | select(.event == \"$1\")] | $2" "$spool" 2>/dev/null; }
# Read again whatever the day's read said.
stale() { for x in "$state"/history/escalations/*.json; do jq 'if .defects then .defects.tried_at -= 90000 | .defects.read_at -= 90000 else . end' "$x" >"$tmp/x" && cp "$tmp/x" "$x"; done; }
cat >"$tmp/gh" <<'E'
#!/usr/bin/env bash
d=$(dirname "$0")
printf '%s\n' "$*" | tr '\n' ' ' >>"$d/gh_calls"; echo >>"$d/gh_calls"
[[ "$1 $2" == "api graphql" ]] || { echo "unexpected: $*" >&2; exit 1; }
for a in "$@"; do case $a in pr=*) pr=${a#pr=} ;; esac; done
cat "$d/pr$pr.json" 2>/dev/null || { echo "gh: HTTP 502" >&2; exit 1; }
[[ ! -e $d/partial ]] || { echo "gh: Could not resolve to an Issue" >&2; exit 1; }
E
chmod +x "$tmp/gh"

# The tests' own clock: the rounds merged DAYS ago.
cat >"$tmp/make.py" <<'E'
"""round BATCH PR DAYS ISSUES [by]: a round's record and escalations. github PR DAYS SPEC: what GitHub says of it."""
import json, sys, time
from datetime import datetime, timezone
from pathlib import Path
what, state, tmp, args = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4:]
now, day = int(time.time()), 86400
def iso(days): return datetime.fromtimestamp(now - days * day, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
if what == "round":
    batch, pr, days, issues, by = args[0], int(args[1]), float(args[2]), [int(n) for n in args[3].split(",")], (args[4:] or ["workflow"])[0]
    end = now - days * day
    version = {"plugin": "p", "workflow": "v", "script": "s"}
    rec = {"schema": 1, "batch": batch, "project": "testproj", "version": version, "settings": {}, "runs": ["wf_" + batch], "legs": 1, "untimed_steps": 0, "unread_steps": 0,
           "outcome": "merged" if by == "workflow" else "escalated", "pr": pr, "reasons": [], "started_at": end - 100, "ended_at": end, "seconds": 100, "between_runs_s": 0,
           "waited_on": {"phase": {}, "role": {}, "idle_s": 100, "path": None}, "build_parallelism": {"average": 1, "most": 1},
           "issues": [{"issue": n, "outcome": "merged"} for n in issues] + [{"issue": 99, "outcome": "stuck"}], "left": [], "passes": [], "findings": [], "findings_agree": True, "failures": {}, "steps": []}
    if by == "imported":
        rec["imported"] = True
    def d(n, i, what): return {"issue": n, "id": i, "outcome": what, "topics": [], "scores": {}, "sources_settle": None, "question": "SECRET q", "answer": "SECRET a", "sources": ["SECRET s"]}
    esc = {"schema": 1, "batch": batch, "project": "testproj", "version": version, "imported": by == "imported", "builds": {}, "decisions": [d(issues[0], "SECRET-D1", "settled"), d(issues[0], "SECRET-D2", "settled"), d(issues[0], "D3", "escalated")],
           "escalations": [] if by == "workflow" else [{"uid": f"pr{pr}", "kind": "pr", "pr": pr, "topics": ["land-off"], "asked_at": end - 50, "ended_at": end, "outcome": "open" if by == "open" else "merged", "choice": None, "asked_again": [], "sent": "merged"}]}
    (state / "history/escalations").mkdir(parents=True, exist_ok=True)
    (state / f"history/{batch}.json").write_text(json.dumps(rec))
    (state / f"history/escalations/{batch}.json").write_text(json.dumps(esc))
else:
    pr, days, spec = int(args[0]), float(args[1]), json.loads(args[2])
    def node(x):
        if x["is"] == "reopened":
            return {"createdAt": iso(x["ago"])}
        if x["is"] == "pr":
            return {"isCrossRepository": False, "source": {"__typename": "PullRequest", "number": x["n"], "mergedAt": iso(x["ago"]) if x.get("ago") is not None else None, "baseRefName": x.get("base", "main"), "body": x["body"]}}
        return {"isCrossRepository": x.get("cross", False), "source": {"__typename": "Issue", "number": x["n"], "createdAt": iso(x["ago"]), "body": x["body"],
                "issueType": {"name": x["type"]} if x.get("type") else None, "labels": {"nodes": [{"name": n} for n in x.get("labels", [])]}}}
    repo = {"nameWithOwner": "acme/my_app", "pr": {"mergedAt": iso(days), "baseRefName": "main", "mergeCommit": {"oid": spec.pop("oid", None)}, "timelineItems": {"nodes": [node(x) for x in spec.pop("pr", [])]}}}
    for n, xs in spec.items():
        repo["i" + n] = None if xs is None else {"timelineItems": {"nodes": [node(x) for x in xs]}}
    (tmp / f"pr{pr}.json").write_text(json.dumps({"data": {"repository": repo}}))
E
make() { python3 "$tmp/make.py" "$1" "$state" "$tmp" "${@:2}"; }
afresh() { rm -rf "$state" "$tmp"/pr*.json "$tmp/gh_calls" "$tmp/partial"; mkdir -p "$state"; }

# A reopened issue and a reverted merge, each once.
A=2031-03-01-1 B=2031-03-02-1 C=2031-03-03-1
afresh
make round "$A" 40 5 10,11,12
make round "$B" 41 4 20,21 owner
make round "$C" 42 3 30,31 open
make github 40 5 '{"10": [{"is": "reopened", "ago": 4}, {"is": "reopened", "ago": 3}], "11": [{"is": "reopened", "ago": 6}], "12": []}'
make github 41 4 '{"pr": [{"is": "pr", "n": 60, "ago": 3, "body": "Reverts acme/my_app#41\n\nIt broke."}, {"is": "pr", "n": 61, "ago": 2, "body": "Reverts #41"}], "20": [{"is": "reopened", "ago": 2.9}], "21": []}'
record=$(cat "$state"/history/2031*.json | cksum)
tally
check "an issue reopened twice counts once, one reopened before the merge not at all" test "$(found $A)" = "reopened #10 null"
check "a reverted merge counts once, the issues it reopened with it" test "$(found $B)" = "reverted PR 41 60"
check "  a PR the owner merged is watched as well" f $B '.defects | .read_at != null and .until - .merged_at == 1209600'
check "a round whose PR isn't merged isn't read" f $C '.defects == null'
check "  one call a round, for its PR and its issues" test "$(grep -c graphql "$tmp/gh_calls")" = 2
check "the round's own record is left alone" test "$(cat "$state"/history/2031*.json | cksum)" = "$record"
check "each is sent once, against its round" test "$(sent batch_defect 'map("\(.batch) \(.defect) \(.issue) \(.pr) \(.by) \(.kind)") | sort | join(", ")')" = "$A reopened 10 null null batch, $B reverted null 41 60 batch"
check "  with how long after the merge" test "$(sent batch_defect 'all(.[]; .after_s == 86400)')" = true
: >"$tmp/gh_calls"
tally
check "not read again the same day" test "$(grep -c graphql "$tmp/gh_calls")" = 0
stale; tally
check "the next day it is, and nothing is counted or sent twice" test "$(grep -c graphql "$tmp/gh_calls")/$(found $A)/$(sent batch_defect length)" = "2/reopened #10 null/2"

# A new bug that names its cause, and everything that only looks like one.
afresh
make round "$A" 40 5 10,11,12,13
bug() { jq -nc --argjson n "$1" --arg b "$2" --argjson more "${3:-{\}}" '{is: "issue", n: $n, ago: 2, labels: ["type: bug"], body: $b} + $more'; }
spec() { jq -nc --argjson a "[$1]" --argjson p "[${2:-}]" '{"10": $a, "11": [], "12": null, "13": [], pr: $p}'; }
named() { make github 40 5 "$(spec "$@")"; stale; tally; found $A; }
touch "$tmp/partial" # #12 was deleted: GitHub answers the rest with an error beside it
for said in 'The total is wrong. Caused by #10.' 'Since #10 the total is wrong.' '**Cause:** #10' 'A regression from https://github.com/acme/my_app/issues/10' 'Introduced in #9 and #10' 'It was broken by issue #10' $'Steps\n\nBroke in #10'; do
    check "named as the cause: $(head -1 <<<"$said")" test "$(named "$(bug 70 "$said")")" = "named #10 70"
done
check "  by the issue type as well as a label" test "$(named "$(bug 70 'Caused by #10' '{"labels": [], "type": "Bug"}')")" = "named #10 70"
# shellcheck disable=SC2016 # the backquotes are the issue's own
for said in 'See #10 for how it works.' 'Not caused by #10.' "It isn't a regression from #10" '`Caused by #10`' $'```\nCaused by #10\n```' '> Caused by #10' '<!-- Caused by #10 -->' 'Caused by #100' 'This causes #10 to fail' 'Blocked by #10' 'Caused by a typo, see #10'; do
    check "only mentioned: $(tr '\n' ' ' <<<"$said")" test "$(named "$(bug 70 "$said")")" = ""
done
# shellcheck disable=SC1112 # GitHub's editor and phones write this apostrophe
for said in 'Still happens after #10.' 'The total is still wrong after the fix in #10' 'It persists despite #10' "This wasn't fixed by #10" "#10 didn't fully fix it" '#10 doesn’t solve this'; do
    check "the fix didn't work: $said" test "$(named "$(bug 70 "$said")")" = "unfixed #10 70"
done
for said in 'The export still works after #10, the import does not' 'Fixed by #10 once, see there' 'Still open. After #10 look at the total' 'Still happens after #100'; do
    check "nothing said of the fix: $said" test "$(named "$(bug 70 "$said")")" = ""
done
check "a cause wins over a fix that didn't work" test "$(named "$(bug 70 'Caused by #10, and still there after #10')")" = "named #10 70"
check "an enhancement that still wants more isn't one" test "$(named "$(bug 70 'Still missing after #10' '{"labels": ["enhancement"]}')")" = ""
check "not a bug: an enhancement" test "$(named "$(bug 70 'Since #10 this is possible' '{"labels": ["enhancement", "debugging"]}')")" = ""
check "not new: opened before the merge" test "$(named "$(bug 70 'Caused by #10' '{"ago": 6}')")" = ""
check "another repository's" test "$(named "$(bug 70 'Caused by #10' '{"cross": true}')")" = ""
check "two bugs of one issue count once, the first" test "$(named "$(bug 70 'Caused by #10'),$(bug 71 'Caused by #10' '{"ago": 3}')")" = "named #10 71"
check "one bug naming the issue and its PR counts once, for the issue" test "$(named "$(bug 70 'Since #10 (caused by PR #40)')" "$(bug 70 'Since #10 (caused by PR #40)')")" = "named #10 70"
check "one naming the PR alone counts for the PR" test "$(named '' "$(bug 70 'Caused by PR #40')")" = "named PR 40 70"
check "an issue both reopened and named counts once, as what came first" test "$(named "{\"is\": \"reopened\", \"ago\": 1},$(bug 70 'Caused by #10')")" = "named #10 70"
check "a PR that mentions the round's, one not merged, and one to another branch revert nothing" \
    test "$(named '' '{"is": "pr", "n": 60, "ago": 2, "body": "Follows #40, as it reverts #40"}, {"is": "pr", "n": 61, "body": "Reverts #40"}, {"is": "pr", "n": 62, "ago": 2, "base": "dev", "body": "Reverts #40"}')" = ""
check "no exit but 0, and no warning, for a deleted issue" test "$rc" = 0 -a ! -s "$tmp/err"

# 14 days, by when it happened, and whose round it was.
afresh
make round "$A" 40 20 10,11
make round "$B" 41 8 10
make github 40 20 '{"10": [{"is": "reopened", "ago": 9}, {"is": "reopened", "ago": 7}], "11": [{"is": "reopened", "ago": 5}]}'
make github 41 8 '{"10": [{"is": "reopened", "ago": 9}, {"is": "reopened", "ago": 7}]}'
tally
check "what came before the issue's next merge is the first round's, after 14 days nobody's" test "$(found $A)" = "reopened #10 null"
check "  the rest the next round's, whose one issue is its PR" test "$(found $B)" = "reopened #10 null"
: >"$tmp/gh_calls"
stale; jq '.defects |= (.read_at = .until + 1 | .tried_at = .read_at)' "$state/history/escalations/$A.json" >"$tmp/x" && cp "$tmp/x" "$state/history/escalations/$A.json"
tally
check "once the 14 days were read to their end, never again" test "$(grep -o 'pr=[0-9]*' "$tmp/gh_calls")" = pr=41

# A revert pushed with no PR.
afresh
g() { git -C "$BATCH_ROOT" -c user.name=t -c user.email=t@example.invalid "$@"; }
g init -q; g commit -q --allow-empty -m one; oid=$(g rev-parse HEAD)
g commit -q --allow-empty -m "Revert \"one\"" -m "This reverts commit $oid."; g update-ref refs/remotes/origin/main HEAD
make round "$A" 40 5 10,11
make github 40 5 "{\"oid\": \"$oid\", \"10\": [], \"11\": []}"
tally
check "a revert commit on the branch counts" test "$(found $A)" = "reverted PR 40 null"
g update-ref refs/remotes/origin/main "$oid"
stale; tally
check "  one that isn't on it doesn't" test "$(found $A)" = ""

# GitHub down: a warning, what was known stays, the others wait, and an hour later it is tried again.
afresh
make round "$A" 40 5 10; make round "$B" 41 4 20
make github 40 5 '{"10": [{"is": "reopened", "ago": 4}]}'; make github 41 4 '{"20": []}'
tally
rm "$tmp"/pr4?.json; : >"$tmp/gh_calls"; stale; tally
check "GitHub unread: exit 0, what was known stays" test "$rc/$(found $A)" = "0/reopened #10 null" && check "  says so" grep -q "what came back of it wasn't read: PR #4.: gh: HTTP 502" "$tmp/err"
check "  the rest isn't tried" test "$(wc -l <"$tmp/gh_calls" | tr -d ' ')" = 1
for i in 1 2 3 4 5 6 7; do make round "2031-02-0$i-1" "8$i" 5 "8$i" && make github "8$i" 5 "{\"8$i\": []}"; done
stale; make github 40 5 '{"10": []}'; make github 41 4 '{"20": []}'; : >"$tmp/gh_calls"; tally
check "five rounds a call" test "$(wc -l <"$tmp/gh_calls" | tr -d ' ')" = 5

# The owner's marks on what was settled without them.
afresh
make round "$A" 40 5 10; make round "$B" 41 4 20 imported
make github 40 5 '{"10": []}'; make github 41 4 '{"20": [{"is": "reopened", "ago": 3}]}'
mark() { PYTHONPATH=$plugin/lib python3 -c 'import sys, escalations as e; sys.exit(not e.differs(sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5] == "on"))' "$@"; }
mark "$A" 10 SECRET-D1 "SECRET note" on; mark "$A" 10 D3 "x" on; mark "$B" 20 SECRET-D1 "SECRET" on
tally
check "a mark shows in its round's file, with its note" f $A '[.decisions[] | .differs.note] == ["SECRET note", null, null]'
check "  only what was settled takes one" f $A '.decisions[2].differs == null'
check "  sent in counts" test "$(sent batch_differs 'map("\(.batch) \(.settled) \(.differs) \(.issues)") | join(", ")')" = "$A 2 1 [10]"
check "an imported round's marks and defects are kept, and never sent" f $B '.decisions[0].differs and (.defects.found | length) == 1' && check "  never sent" test "$(sent batch_defect length)" = 0
tally
check "  once" test "$(sent batch_differs length)" = 1
"$root/batch-retro" --offline >"$tmp/out" 2>"$tmp/err"
check "the retro counts it" test "$(jq -c '[.current.owner.settled_differs, .current.all.figures.differs_share]' "$tmp/out")" = '[1,0.5]'
mark "$A" 10 SECRET-D1 "" off; mark "$A" 10 SECRET-D2 "SECRET" on; mark "$A" 10 SECRET-D2 "" off
tally
check "taken back, it is gone" f $A '[.decisions[] | .differs] == [null, null, null]'
check "  and the round's count is sent again" test "$(sent batch_differs 'map(.differs) | join(" ")')" = "1 0"
check "no words, and no id an agent worded, are sent" test "$(grep -c SECRET "$spool")" = 0

echo "test defects: $checks checks, $failures failures"
[[ $failures == 0 ]]
