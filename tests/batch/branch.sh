#!/usr/bin/env bash
# Tests batch-branch, which makes, reuses and removes the batch's integration branch, in a scratch repository.
set -uo pipefail
tmp=$(cd "$(mktemp -d)" && pwd -P)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1"; fi; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
r=$tmp/r B=2031-02-03-1 S=$tmp/project/.claude/batch.env
git init -q --bare "$tmp/origin.git"
git init -q -b main "$r"
g() { git -C "$r" "$@"; }
echo a >"$r/a"; echo .setup-ran >"$r/.gitignore"; g add -A; g commit -qm base
g remote add origin "$tmp/origin.git"
g push -q origin main
g checkout -q -b 7-batch-2031-01-01-1; echo s >"$r/s"; g add -A; g commit -qm "GH #77: stacked"
g push -q origin 7-batch-2031-01-01-1; g checkout -q main; g branch -q -D 7-batch-2031-01-01-1
export BATCH_ROOT=$r BATCH_SETTINGS=$S BATCH_STATE=$tmp/state
run() { (cd "$r" && python3 -I "$root/batch-branch" "$@") >"$tmp/out" 2>"$tmp/err"; }
q() { tail -1 "$tmp/out" | python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
is() { [[ $(q "$1") == "$2" ]] || { echo "  $1 = $(q "$1" 2>&1), want $2; $(cat "$tmp/err")" >&2; return 1; }; }
has() { g rev-parse -q --verify "refs/heads/$1" >/dev/null; }
lacks() { ! has "$1"; }

# --- setup
echo "BATCH_WORKTREES=$tmp/wt" >"$S"
echo 'BATCH_WT_SETUP=touch .setup-ran' >>"$S"
br=5-batch-$B
run setup 5 $B origin/main
check "setup exits 0" test $? = 0
check "setup names the branch" is "d['branch']" "$br"
check "in the BATCH_WORKTREES setting" is "d['worktree']" "$tmp/wt/$br"
check "head is the branch's full sha" is "d['head']" "$(g rev-parse origin/main)"
check "the worktree holds the branch" test "$(git -C "$tmp/wt/$br" rev-parse --abbrev-ref HEAD)" = "$br"
check "with no upstream" bash -c "! git -C '$tmp/wt/$br' rev-parse -q --verify '@{u}' >/dev/null 2>&1"
check "not pushed" bash -c "! git -C '$tmp/origin.git' rev-parse -q --verify refs/heads/$br >/dev/null"
check "the setup command ran in the new worktree" test -e "$tmp/wt/$br/.setup-ran"
check "the JSON is the last line" bash -c "[[ \$(wc -l <'$tmp/out') -ge 1 ]] && tail -1 '$tmp/out' | jq -e 'keys == [\"branch\", \"head\", \"worktree\"]' >/dev/null"

rm "$tmp/wt/$br/.setup-ran"
echo work >"$tmp/wt/$br/w"
run setup 5 $B origin/main
check "a second setup reuses both" is "d['worktree']" "$tmp/wt/$br"
check "as it is" test -e "$tmp/wt/$br/w"
check "without running the setup again" test ! -e "$tmp/wt/$br/.setup-ran"

rm -rf "$tmp/wt/$br"
run setup 5 $B origin/main
check "a worktree deleted by hand is made again" is "d['worktree']" "$tmp/wt/$br"
check "holding the branch" test "$(git -C "$tmp/wt/$br" rev-parse --abbrev-ref HEAD)" = "$br"
check "and set up" test -e "$tmp/wt/$br/.setup-ran"

run setup 6 $B origin/main --worktrees "$tmp/other"
check "--worktrees overrides the setting" is "d['worktree']" "$tmp/other/6-batch-$B"

run setup 7 $B origin/7-batch-2031-01-01-1
check "the base can be another origin branch" is "d['head']" "$(g rev-parse origin/7-batch-2031-01-01-1)"

echo 'BATCH_WT_SETUP=exit 3' >"$S"
BATCH_WORKTREES=$tmp/wt run setup 8 $B origin/main
check "a failing setup exits 1" test $? = 1
check "naming the log" grep -q "its log is .*8-batch-$B.log" "$tmp/err"
check "with the JSON last" is "'error' in d" "True"
echo 'BATCH_WT_SETUP=touch .setup-ran' >"$S"
BATCH_WORKTREES=$tmp/wt run setup 8 $B origin/main
check "a resumed run reuses the worktree, and runs the setup that failed there again" test -e "$tmp/wt/8-batch-$B/.setup-ran"

: >"$S"
run setup 9 $B origin/main
check "with no setting, the worktrees go beside the project" is "d['worktree']" "$tmp/testproj-worktrees/9-batch-$B"

# --- remove
echo x >"$tmp/other/6-batch-$B/x"
run remove "6-batch-$B" origin/main
check "a worktree git won't remove is left" is "(d['removed'], d['why'].startswith('git won\\'t remove'))" "(False, True)"
check "with the branch" has "6-batch-$B"
rm "$tmp/other/6-batch-$B/x"
run remove "6-batch-$B" origin/main
check "remove with nothing past the base removes it" is "(d['removed'], d['why'])" "(True, '')"
check "the worktree goes" test ! -e "$tmp/other/6-batch-$B"
check "the branch goes" lacks "6-batch-$B"
echo c >"$tmp/wt/$br/c"; git -C "$tmp/wt/$br" add c; git -C "$tmp/wt/$br" commit -qm "GH #5: c"
run remove "$br" origin/main
check "remove with a commit past the base leaves it" is "(d['removed'], d['why'])" "(False, '$br holds 1 commit past origin/main: left as it is')"
check "the worktree stays" test -d "$tmp/wt/$br"
check "the branch stays" has "$br"
run remove "9-batch-$B" origin/main
check "remove of a clean one exits 0" test $? = 0
check "and removes it" lacks "9-batch-$B"
run remove "9-batch-$B" origin/main
check "remove of a branch that isn't there says so" is "(d['removed'], d['why'])" "(False, \"9-batch-$B doesn't exist\")"
run remove main origin/main
check "remove of a non-batch name is usage" test $? = 2
check "and leaves it" has main
run remove "$br" nope
check "an unknown base exits 1" test $? = 1
run setup 0 $B origin/main
check "a bad lead is usage" test $? = 2
run setup 5 x origin/main
check "a bad id is usage" test $? = 2
run setup 5 $B '--upload-pack=x'
check "a base that is an option is usage" test $? = 2
check "nothing went to origin" test "$(git -C "$tmp/origin.git" for-each-ref --format=x refs/heads | wc -l | tr -d ' ')" = 2

# --- sync: the worktree brought to origin's tip, a fast-forward or nothing.
sb=7-batch-$B sw=$tmp/wt/7-batch-$B
w() { git -C "$sw" "$@"; }
run sync "$sb"
check "sync with no origin branch exits 1" test $? = 1
check "and says so, not ok" is "(d['ok'], d['why'])" "(False, 'origin has no $sb')"
w push -q origin "$sb"
run sync "$sb"
check "sync at origin's tip exits 0" test $? = 0
check "ok, at that tip" is "(d['ok'], d['head'], d['why'])" "(True, '$(w rev-parse HEAD)', '')"
git clone -q "$tmp/origin.git" "$tmp/c" 2>/dev/null
git -C "$tmp/c" checkout -q "$sb"; echo p >"$tmp/c/p"; git -C "$tmp/c" add p; git -C "$tmp/c" commit -qm "pushed elsewhere"; git -C "$tmp/c" push -q origin "$sb"
pushed=$(git -C "$tmp/c" rev-parse HEAD)
run sync "$sb"
check "a head moved on origin is fast-forwarded to" is "(d['ok'], d['head'])" "(True, '$pushed')"
check "the worktree holds it" test "$(w rev-parse HEAD)" = "$pushed" -a -e "$sw/p"
echo l >"$sw/l"; w add l; w commit -qm "local only"
run sync "$sb"
check "a branch with commits origin hasn't is refused, exit 1" test $? = 1
check "saying why, at its own head" is "(d['ok'], d['head'], \"commits origin's hasn't\" in d['why'])" "(False, '$(w rev-parse HEAD)', True)"
echo q >"$tmp/c/q"; git -C "$tmp/c" add q; git -C "$tmp/c" commit -qm "pushed again"; git -C "$tmp/c" push -q origin "$sb"
run sync "$sb"
check "a branch that diverged from origin's is refused" is "(d['ok'], 'diverged' in d['why'])" "(False, True)"
check "and left where it was" test "$(w log -1 --format=%s)" = "local only"
w reset -q --hard "$pushed"
echo dirty >>"$sw/p"
run sync "$sb"
check "uncommitted changes are refused" is "(d['ok'], 'uncommitted' in d['why'])" "(False, True)"
check "and kept" grep -q dirty "$sw/p"
w checkout -q -- p
w checkout -q -b side; echo m >"$sw/p"; w commit -qam side; w checkout -q "$sb"; echo n >"$sw/p"; w commit -qam other
w merge -q side >/dev/null 2>&1
run sync "$sb"
check "a merge in progress is refused" is "(d['ok'], 'merge is in progress' in d['why'])" "(False, True)"
w merge --abort; w reset -q --hard "$pushed"
run sync "$sb"
check "once clean, it fast-forwards" is "(d['ok'], d['head'])" "(True, '$(git -C "$tmp/c" rev-parse HEAD)')"
run sync "9-batch-$B"
check "a branch no worktree holds is refused" is "(d['ok'], d['why'])" "(False, 'no worktree has 9-batch-$B checked out')"
run sync main
check "sync of a non-batch name is usage" test $? = 2

echo "test branch: $checks checks, $failures failures"
[[ $failures == 0 ]]
