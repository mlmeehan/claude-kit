#!/usr/bin/env bash
# Tests batch-ledger, the batch's ledger after every build, in a scratch repository against a fake gh.
set -uo pipefail
tmp=$(cd "$(mktemp -d)" && pwd -P)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1"; fi; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
r=$tmp/r B=2031-02-03-1
git init -q --bare "$tmp/origin.git"
git init -q -b main "$r"
g() { git -C "$r" "$@"; }
work() { echo "$2" >"$1/f$2"; git -C "$1" add -A; git -C "$1" commit -qm "$3"; }
echo a >"$r/a"; g add -A; g commit -qm base
g remote add origin "$tmp/origin.git"
g push -q origin main; g fetch -q

# A stacked base: a batch branch on origin carrying #77 (open) and #78 (closed).
S=7-batch-2031-01-01-1
g checkout -q -b "$S"; work "$r" 77 "GH #77: open one"; work "$r" 78 "GH #78: closed one"
g push -q origin "$S"; g checkout -q main; g branch -q -D "$S"; g fetch -q

# The integration branch: leaves #10 and #12 merged --no-ff, a review fix, and a merge of origin/main whose own commit names #99.
I=1-batch-$B
g worktree add -q -b "$I" "$tmp/int" origin/main
leaf() { g worktree add -q -b "batch-$B/leaf-$1" "$tmp/leaf-$1" "$I"; }
leaf 10; work "$tmp/leaf-10" 10 "GH #10: x"
git -C "$tmp/int" merge -q --no-ff -m "GH #10: x" "batch-$B/leaf-10"
leaf 12; work "$tmp/leaf-12" 12 "GH #12: y"
git -C "$tmp/int" merge -q --no-ff -m "GH #12: y" "batch-$B/leaf-12"
work "$tmp/int" 100 "GH #10: review fixes"
work "$r" 99 "GH #99: on main"; g push -q origin main; g fetch -q
git -C "$tmp/int" merge -q --no-ff -m "Merge origin/main" origin/main
leaf 13; work "$tmp/leaf-13" 13 "GH #13: half done"

cat >"$tmp/gh" <<'EOF'
#!/usr/bin/env python3
import json, os, sys
open(os.environ["FIX"] + "/calls", "a").write(" ".join(sys.argv[1:]) + "\n")
if os.environ.get("GH_FAIL"): sys.exit("gh: refused")
if sys.argv[1:3] != ["issue", "view"] or sys.argv[4:] != ["--json", "state"]: sys.exit(f"unexpected: {sys.argv[1:]}")
states = json.load(open(os.environ["FIX"] + "/states.json"))
print(json.dumps({"state": states[sys.argv[3]]}))
EOF
chmod +x "$tmp/gh"
echo '{"77": "OPEN", "78": "CLOSED"}' >"$tmp/states.json"
export FIX=$tmp BATCH_GH=$tmp/gh BATCH_ROOT=$r BATCH_SETTINGS=$tmp/project/.claude/batch.env BATCH_STATE=$tmp/state
run() { (cd "$r" && python3 -I "$root/batch-ledger" "$@") >"$tmp/out" 2>"$tmp/err"; }
q() { tail -1 "$tmp/out" | python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
is() { [[ $(q "$1") == "$2" ]] || { echo "  $1 = $(q "$1" 2>&1), want $2; $(cat "$tmp/err")" >&2; return 1; }; }
has() { g rev-parse -q --verify "refs/heads/$1" >/dev/null; }

GH_FAIL=1 run $B --base "origin/$S" --into "$I"
check "gh failing exits 1" test $? = 1
check "before the sweep" has "batch-$B/leaf-12"
rm -f "$tmp/calls"

run $B --base origin/main --into "$I"
check "exits 0" test $? = 0
check "merged: first-parent only, each once" is "d['merged']" "[10, 12]"
check "head is the branch's full sha" is "d['head']" "$(g rev-parse "$I")"
check "a base of origin/main has no open issues" is "d['base_open_issues']" "[]"
check "and is in origin/main" is "d['base_merged']" "True"
check "and asks GitHub nothing" test ! -e "$tmp/calls"
check "the sweep removes the merged leaves" is "sorted(d['removed'])" "['batch-$B/leaf-10', 'batch-$B/leaf-12']"
check "and keeps the unmerged one" is "d['kept']" "[{'issue': 13, 'branch': 'batch-$B/unfinished-13'}]"
check "its worktree gone" test ! -e "$tmp/leaf-13"
check "the JSON has the shape the workflow checks" bash -c "tail -1 '$tmp/out' | jq -e '(keys == [\"base_merged\", \"base_open_issues\", \"head\", \"kept\", \"merged\", \"removed\"]) and (.base_merged | type == \"boolean\") and (.merged | all(type == \"number\")) and (.removed | all(type == \"string\"))' >/dev/null"

run $B --base "origin/$S" --into "$I"
check "a stacked base names its open issues" is "d['base_open_issues']" "[77]"
check "merged: a merge's second parent doesn't count, whatever the base" is "d['merged']" "[10, 12]"
check "having asked about each" test "$(grep -c 'issue view' "$tmp/calls")" = 2
check "a stacked base not in origin/main is no merged base" is "d['base_merged']" "False"
echo '{"77": "CLOSED", "78": "CLOSED"}' >"$tmp/states.json"
run $B --base "origin/$S" --into "$I"
check "its issues closed by hand, it is still no merged base" is "(d['base_open_issues'], d['base_merged'])" "([], False)"
g push -q origin "$(g rev-parse origin/main~1):refs/heads/8-batch-2031-01-01-1"; g fetch -q
run $B --base origin/8-batch-2031-01-01-1 --into "$I"
check "a base already in origin/main is merged" is "(d['base_open_issues'], d['base_merged'])" "([], True)"
echo '{"77": "OPEN", "78": "CLOSED"}' >"$tmp/states.json"

leaf 14; echo x >"$tmp/leaf-14/x"
printf '#!/bin/sh\nexit 1\n' >"$r/.git/hooks/pre-commit"; chmod +x "$r/.git/hooks/pre-commit"
run $B --base origin/main --into "$I"
check "a second run still names every unfinished branch of the batch" is "d['kept']" "[{'issue': 13, 'branch': 'batch-$B/unfinished-13'}]"
check "a leaf git won't commit is named in removed, with why" is "[x.split(':')[0] for x in d['removed']]" "['batch-$B/leaf-14']"
check "and stays" test -e "$tmp/leaf-14/x"
rm "$r/.git/hooks/pre-commit"

# A sweep that fails isn't fatal: a copy of the plugin whose batch-leaf exits 1.
mkdir -p "$tmp/p/bin" "$tmp/p/lib"
cp "$root/batch-ledger" "$tmp/p/bin/"; cp "$root/../lib/common.py" "$tmp/p/lib/"
printf '#!/usr/bin/env python3\nimport sys\nsys.exit("leaf: boom")\n' >"$tmp/p/bin/batch-leaf"
(cd "$r" && python3 -I "$tmp/p/bin/batch-ledger" $B --base origin/main --into "$I") >"$tmp/out" 2>"$tmp/err"
check "a failed sweep still exits 0" test $? = 0
check "its error is in removed" is "(d['removed'], d['merged'])" "(['sweep: leaf: boom'], [10, 12])"

git -C "$tmp/int" checkout -q --detach; g branch -q -D "$I"
run $B --base origin/main --into "$I"
check "a branch that isn't there exits 1" test $? = 1
check "with the JSON last" is "'error' in d" "True"
run x --base origin/main --into "$I"
check "a bad id is usage" test $? = 2
run $B --base -x --into "$I"
check "a base that is an option is usage" test $? = 2

echo "test ledger: $checks checks, $failures failures"
[[ $failures == 0 ]]
