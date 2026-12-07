#!/usr/bin/env bash
# Tests batch-parents, which closes the parents a merged batch finished, against a fake gh over a graph file.
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1"; fi; }

cat >"$tmp/gh" <<'EOF'
#!/usr/bin/env python3
import json, os, re, sys
f = os.environ["FIX"] + "/graph.json"
g = json.load(open(f))
def issue(n): return {"number": int(n), "state": g[n].get("state", "open"), "labels": [{"name": l} for l in g[n].get("labels", [])]}
a = sys.argv[1:]
if os.environ.get("GH_FAIL") and os.environ["GH_FAIL"] in " ".join(a): sys.exit("gh: HTTP 500")
if a[:2] == ["issue", "close"]:
    g[a[2]]["state"] = "closed"; json.dump(g, open(f, "w")); open(os.environ["FIX"] + "/closed", "a").write(" ".join(a) + "\n"); sys.exit()
n, kind = re.search(r"issues/(\d+)(/\w+)?$", next(x for x in a if "issues/" in x)).groups()
if kind == "/parent":
    up = [p for p in g if int(n) in g[p].get("kids", [])]
    if not up: sys.exit("gh: Not Found (HTTP 404)")
    print(json.dumps(issue(up[0])))
elif kind == "/sub_issues":
    for k in g[n].get("kids", []): print(json.dumps({"number": k, "state": issue(str(k))["state"]}))
else: print(json.dumps(issue(n)))
EOF
chmod +x "$tmp/gh"
export FIX=$tmp BATCH_GH=$tmp/gh BATCH_CLOSE_WAIT_S=0
run() { printf '%s' "$1" >"$tmp/graph.json"; : >"$tmp/closed"; shift; python3 -I "$root/batch-parents" "$@" >"$tmp/out" 2>"$tmp/err"; }
out() { [[ $(cat "$tmp/out") == "$1" ]] || { echo "  got $(cat "$tmp/out")" >&2; return 1; }; }
none() { [[ ! -s $tmp/closed ]]; }

run '{"1":{"kids":[2,3]},"2":{"state":"closed"},"3":{"state":"closed"}}' 2 3
check "the last sub-issue closes the parent" out '{"closed": [1], "left": []}'
check "once, as completed, with a comment" test "$(grep -c -- '1 --reason completed --comment' "$tmp/closed")" = 1
run '{"1":{"kids":[2,3]},"2":{"state":"closed"},"3":{}}' 2
check "an open sub-issue keeps the parent open" out '{"closed": [], "left": ["#1: open sub-issues #3"]}'
check "and closes nothing" none
run '{"9":{"kids":[1]},"1":{"kids":[2]},"2":{"state":"closed"}}' 2
check "a finished parent closes its own parent" out '{"closed": [1, 9], "left": []}'
run '{"9":{"kids":[1,4]},"1":{"kids":[2]},"2":{"state":"closed"},"4":{"kids":[5]},"5":{"state":"closed"}}' 2 5
check "two finished branches close the parent above both" out '{"closed": [1, 4, 9], "left": []}'
for l in needs-info ready-for-human wontfix; do
    run '{"1":{"kids":[2],"labels":["'$l'"]},"2":{"state":"closed"}}' 2
    check "a parent labeled $l is left" out '{"closed": [], "left": ["#1: labeled '$l'"]}'
    check "a parent labeled $l isn't closed" none
done
run '{"1":{"kids":[2],"state":"closed"},"2":{"state":"closed"}}' 2
check "a closed parent is left alone" out '{"closed": [], "left": []}'
run '{"2":{"state":"closed"}}' 2
check "an issue with no parent" out '{"closed": [], "left": []}'
run '{"1":{"kids":[2]},"2":{}}' 2
check "an issue GitHub hasn't closed closes no parent" out "{\"closed\": [], \"left\": [\"#2: still open, so its parent wasn't looked at\"]}"
GH_FAIL=sub_issues run '{"1":{"kids":[2]},"2":{"state":"closed"}}' 2
check "an unreadable sub-issue list fails" test $? = 1
check "and closes nothing" none
GH_FAIL=parent run '{"1":{"kids":[2]},"2":{"state":"closed"}}' 2
check "an error other than 404 isn't 'no parent'" test $? = 1
run '{}'
check "no issue is a usage error" test $? = 2
run '{}' x
check "a word is a usage error" test $? = 2

echo "test parents: $checks checks, $failures failures"
[[ $failures == 0 ]]
