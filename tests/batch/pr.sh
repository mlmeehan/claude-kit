#!/usr/bin/env bash
# Tests batch-pr (the PR step's helpers) against a fake gh whose PR and repository the test writes.
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1 (exit $rc; $(tail -2 "$tmp/out" | tr '\n' ' '))"; fi; }
# The fake gh: pr view prints $FIX/pr.json, repo view $FIX/repo.json, cut to the fields asked; a missing file fails it.
cat >"$tmp/gh" <<'GH'
#!/usr/bin/env bash
echo "$*" >>"$FIX/calls"
f=''
for ((i = 1; i <= $#; i++)); do [[ ${!i} == --json ]] && { j=$((i + 1)); f=${!j}; }; done
case "$1 $2" in
"pr view") src=$FIX/pr.json
    # $FIX/pr.early: what the first reads see (a new PR whose closing issues GitHub hasn't listed yet), one a read.
    n=$(cat "$FIX/early_n" 2>/dev/null || echo 0)
    if ((n > 0)); then echo $((n - 1)) >"$FIX/early_n"; src=$FIX/pr.early; fi ;;
"repo view") src=$FIX/repo.json ;;
*) exit 0 ;;
esac
[[ -e $src ]] || exit 1
jq -c --arg f "$f" '. as $p | reduce ($f | split(","))[] as $k ({}; .[$k] = $p[$k])' "$src"
GH
chmod +x "$tmp/gh"
export FIX=$tmp BATCH_GH=$tmp/gh BATCH_PR_SETTLE_S=0
echo '{"nameWithOwner": "Own/Repo", "defaultBranchRef": {"name": "main"}}' >"$tmp/repo.json"
# pr [DRAFT] [HEAD] [BASE] [STATE] REFS...: the PR, its closing references each a number, or owner/repo#n.
pr() {
    local d=$1 h=$2 b=$3 s=$4
    shift 4
    jq -nc --argjson d "$d" --arg h "$h" --arg b "$b" --arg s "$s" '
        {number: 9, state: $s, isDraft: $d, headRefName: $h, baseRefName: $b, title: "Batch 2031-01-01-1: GH #1, #2",
         closingIssuesReferences: [$ARGS.positional[] | if test("#") then split("#") as [$r, $n] | ($r | split("/")) as [$o, $nm]
             | {number: ($n | tonumber), repository: {name: $nm, owner: {login: $o}}}
           else {number: tonumber, repository: {name: "Repo", owner: {login: "own"}}} end]}' --args "$@" >"$tmp/pr.json"
}
run() { "$root/batch-pr" "$@" >"$tmp/out" 2>&1; rc=$?; }
is() { [[ $rc == 0 ]] && tail -1 "$tmp/out" | jq -e "$1" >/dev/null; }

# closes: the lines the body carries.
run closes 3 1 3 12
check "closes: a line an issue, in order, once each" test "$(cat "$tmp/out")" = "$(printf 'Closes #3\nCloses #1\nCloses #12')"
run closes
check "closes with no issue is usage" test "$rc" = 2
run closes 3 '#4'
check "closes with something not a number is usage" test "$rc" = 2

# check: what the PR closes against what the batch merged.
pr true 1-batch-x main OPEN 1 2
run check 9 --head 1-batch-x --closes 1 2
check "a draft from the branch to main closing exactly the issues: ok" is '.ok and .draft and .closes == [1, 2] and .missing == [] and .extra == [] and .why == ""'
pr true 1-batch-x main OPEN 1
run check 9 --head 1-batch-x --closes 1 2
check "one that misses an issue: not ok, naming it" is '(.ok | not) and .missing == [2] and (.why | test("doesn.t close #2"))'
check "  read four times first" test "$(grep -c '^pr view' "$tmp/calls")" -ge 4
# A new PR: GitHub lists its closing issues a few seconds after it opens.
pr true 1-batch-x main OPEN; mv "$tmp/pr.json" "$tmp/pr.early"; pr true 1-batch-x main OPEN 1 2
echo 2 >"$tmp/early_n"; : >"$tmp/calls"
run check 9 --head 1-batch-x --closes 1 2
check "closing issues GitHub lists only on the third read: ok" is '.ok and .closes == [1, 2]'
check "  read three times" test "$(grep -c '^pr view' "$tmp/calls")" = 3
rm -f "$tmp/early_n"; : >"$tmp/calls"
pr true 1-batch-x main OPEN 1 2
run check 9 --head 1-batch-x --closes 1 2
check "  all listed at once: read once" test "$(grep -c '^pr view' "$tmp/calls")" = 1
pr true 1-batch-x main OPEN 1 2 7
run check 9 --head 1-batch-x --closes 1 2
check "one that closes an issue the batch didn't merge: not ok, naming it" is '(.ok | not) and .extra == ["#7"] and (.why | test("closes #7, which the batch didn.t merge"))'
pr true 1-batch-x main OPEN 1 other/lib#1
run check 9 --head 1-batch-x --closes 1
check "another repository's issue of the same number is extra, never one of ours" is '(.ok | not) and .closes == [1] and .extra == ["other/lib#1"]'
pr true 1-batch-x main OPEN own/repo#1
run check 9 --head 1-batch-x --closes 1
check "this repository named in another case is ours" is '.ok'
pr false 1-batch-x main OPEN 1
run check 9 --head 1-batch-x --closes 1
check "one that isn't a draft: not ok" is '(.ok | not) and (.draft | not) and (.why | test("isn.t a draft"))'
pr true 2-batch-y main OPEN 1
run check 9 --head 1-batch-x --closes 1
check "one from another branch: not ok" is '(.ok | not) and (.why | test("its branch is 2-batch-y, not 1-batch-x"))'
pr true 1-batch-x release OPEN 1
run check 9 --head 1-batch-x --closes 1
check "one to another base: not ok" is '(.ok | not) and (.why | test("its base is release"))'
pr true 1-batch-x main CLOSED 1
run check 9 --head 1-batch-x --closes 1
check "one closed: not ok" is '(.ok | not) and (.why | test("it is CLOSED"))'
pr true 1-batch-x main OPEN
run check 9 --head 1-batch-x
check "nothing merged, nothing closed: ok" is '.ok and .closes == []'
pr true 1-batch-x main OPEN 4
run check 9 --head 1-batch-x
check "nothing merged, yet it closes one: not ok" is '(.ok | not) and .extra == ["#4"]'
pr true 1-batch-x main OPEN 1 2
run check 9 --head 1-batch-x --title 'Batch 2031-01-01-1: GH #1, #2' --closes 1 2
check "a title given and matched: ok, title true" is '.ok and .title == true'
run check 9 --head 1-batch-x --title 'Batch 2031-01-01-1: GH #1' --closes 1 2
check "a title given and not matched: not ok, naming both" is '(.ok | not) and .title == false and (.why | test("its title is \"Batch 2031-01-01-1: GH #1, #2\", not \"Batch 2031-01-01-1: GH #1\""))'
run check 9 --head 1-batch-x --closes 1 2
check "no title given: title null" is '.ok and .title == null'
run check 9 --head 1-batch-x --title
check "--title with nothing after it is usage" test "$rc" = 2
rm "$tmp/pr.json"
run check 9 --head 1-batch-x --closes 1
check "GitHub unreadable: exit 1, not ok, saying why" bash -c "[[ $rc == 1 ]] && tail -1 '$tmp/out' | jq -e '(.ok | not) and .pr == 9 and .why == \"can'\''t read #9\"' >/dev/null"
echo '{"number": 12, "state": "OPEN", "isDraft": true, "headRefName": "1-batch-x", "baseRefName": "main", "closingIssuesReferences": []}' >"$tmp/pr.json"
run check 9 --head 1-batch-x
check "an answer for another PR is unreadable" test "$rc" = 1
run check 9 --closes 1
check "check without --head is usage" test "$rc" = 2
run check 9 --head 'x;y' --closes 1
check "a head that isn't a branch name is usage" test "$rc" = 2
run check 9 --head 1-batch-x --closes 1 x
check "a closes that isn't a number is usage" test "$rc" = 2
run
check "no mode is usage" test "$rc" = 2

echo "test pr: $checks checks, $failures failures"
[[ $failures == 0 ]]
