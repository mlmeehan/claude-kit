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

# --- remove --merged: after the PR merged at the local tip, whatever the merge did to main. GitHub is a fake gh that
# serves $tmp/prs/<n>.json, and a clone, $tmp/hub, that merges into origin's main as GitHub would.
echo "BATCH_WORKTREES=$tmp/wt" >"$S"
echo 'BATCH_WT_SETUP=touch .setup-ran' >>"$S"
mkdir -p "$tmp/prs"
cat >"$tmp/gh" <<'GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$FIX/gh.log"
[[ "$1 $2" == "pr view" ]] || exit 9
[[ -f $FIX/prs/$3.json ]] || { echo "GraphQL: Could not resolve to a PullRequest with the number of $3." >&2; exit 1; }
cat "$FIX/prs/$3.json"
GH
chmod +x "$tmp/gh"
export FIX=$tmp BATCH_GH=$tmp/gh
git clone -q "$tmp/origin.git" "$tmp/hub" 2>/dev/null
h() { git -C "$tmp/hub" "$@"; }
# made LEAD [DIR]: a batch branch with one commit, pushed, in its worktree; sets mb (branch), mw (worktree), mh (head).
made() {
    mb=$1-batch-$B
    if [[ -n ${2:-} ]]; then run setup "$1" $B origin/main --worktrees "$2"; else run setup "$1" $B origin/main; fi
    mw=$(q "d['worktree']")
    echo "$1" >"$mw/c$1"; git -C "$mw" add "c$1"; git -C "$mw" commit -qm "GH #$1: c$1"
    git -C "$mw" push -q origin "$mb"; mh=$(git -C "$mw" rev-parse HEAD)
}
# merge BRANCH squash|commit: GitHub merges origin's BRANCH into origin's main.
merge() {
    h fetch -q origin; h checkout -q -B main origin/main
    if [[ $2 == squash ]]; then h merge -q --squash "origin/$1" >/dev/null && h commit -qm "batch ($1)"; else h merge -q --no-ff -m "Merge $1" "origin/$1"; fi
    h push -q origin main
}
pr() { printf '{"state": "%s", "headRefName": "%s", "headRefOid": "%s"}\n' "$2" "$3" "$4" >"$tmp/prs/$1.json"; }
gone() { test ! -e "$1" && lacks "$2" && ! g worktree list --porcelain | grep -q "refs/heads/$2\$"; }
kept() { test -d "$1" && has "$2"; }
on_origin() { git -C "$tmp/origin.git" rev-parse -q --verify "refs/heads/$1" >/dev/null; }
: >"$tmp/gh.log"

made 20; merge "$mb" squash; pr 120 MERGED "$mb" "$mh"; g fetch -q origin
run remove "$mb" --merged 120
check "a squash-merged branch exits 0" test $? = 0
check "and is removed" is "(d['removed'], d['why'])" "(True, '')"
check "its worktree and local branch go" gone "$mw" "$mb"
check "origin's branch stays" on_origin "$mb"
check "the JSON is the last line" bash -c "tail -1 '$tmp/out' | jq -e 'keys == [\"removed\", \"why\"]' >/dev/null"
run remove "$mb" --merged 120
check "a second run exits 0" test $? = 0
check "and says it's already removed" is "(d['removed'], d['why'])" "(True, 'already removed')"

made 21; merge "$mb" commit; pr 121 MERGED "$mb" "$mh"; g fetch -q origin
run remove "$mb" --merged 121
check "a branch merged with a merge commit is removed" is "(d['removed'], d['why'])" "(True, '')"
check "both go" gone "$mw" "$mb"

made 22; merge "$mb" squash; pr 122 MERGED "$mb" "$mh"
run remove "$mb" --merged 122
check "with origin/main stale, a squash-merged branch is still removed" is "(d['removed'], d['why'])" "(True, '')"
check "both go, stale" gone "$mw" "$mb"
check "and nothing fetched: origin/main is still stale" test "$(g rev-parse origin/main)" != "$(h rev-parse main)"

made 23; pr 123 MERGED "$mb" "$mh"; merge "$mb" squash
echo l >"$mw/l"; git -C "$mw" add l; git -C "$mw" commit -qm "GH #23: after the merge"
run remove "$mb" --merged 123
check "a local tip past the merged head is refused, exit 0" test $? = 0
check "saying the tip isn't the merged head" is "(d['removed'], '$(git -C "$mw" rev-parse HEAD), not $mh' in d['why'])" "(False, True)"
check "the worktree and branch stay, with the commit" bash -c "test -e '$mw/l' && [[ \$(git -C '$r' rev-parse refs/heads/$mb) != $mh ]]"
check "kept" kept "$mw" "$mb"

made 24; merge "$mb" squash; pr 124 MERGED "$mb" "$mh"
echo notes >"$mw/notes.txt"
run remove "$mb" --merged 124
check "a worktree with an untracked file is refused" is "(d['removed'], d['why'].startswith('git won\\'t remove'))" "(False, True)"
check "the file stays" test -e "$mw/notes.txt"
check "so do the worktree and branch" kept "$mw" "$mb"
rm "$mw/notes.txt"; echo more >>"$mw/c24"
run remove "$mb" --merged 124
check "one with an uncommitted change is refused" is "(d['removed'], d['why'].startswith('git won\\'t remove'))" "(False, True)"
check "the change stays" grep -q more "$mw/c24"
git -C "$mw" checkout -q -- c24; g worktree lock "$mw"
run remove "$mb" --merged 124
check "a locked worktree is refused, not forced" is "(d['removed'], d['why'].startswith('git won\\'t remove'))" "(False, True)"
check "and kept" kept "$mw" "$mb"
g worktree unlock "$mw"
run remove "$mb" --merged 124
check "once clean and unlocked, it goes" is "(d['removed'], d['why'])" "(True, '')"

made 25; printf 'target/\n' >>"$mw/.gitignore"; git -C "$mw" commit -qam "GH #25: ignore target"
git -C "$mw" push -q origin "$mb"; mh=$(git -C "$mw" rev-parse HEAD)
mkdir -p "$mw/target/debug"; for i in 1 2 3; do echo o >"$mw/target/debug/o$i"; done
merge "$mb" squash; pr 125 MERGED "$mb" "$mh"
run remove "$mb" --merged 125
check "ignored build output doesn't stop it" is "(d['removed'], d['why'])" "(True, '')"
check "it goes with the worktree" gone "$mw" "$mb"

made 26; pr 126 OPEN "$mb" "$mh"
run remove "$mb" --merged 126
check "a PR not merged is refused" is "(d['removed'], d['why'])" "(False, 'PR #126 is OPEN, not merged: left as it is')"
check "and left" kept "$mw" "$mb"
pr 126 CLOSED "$mb" "$mh"
run remove "$mb" --merged 126
check "so is a closed one" is "d['removed']" "False"

made 27; merge "$mb" squash; pr 127 MERGED "7-batch-$B" "$mh"
run remove "$mb" --merged 127
check "a PR for another branch is refused" is "(d['removed'], 'head branch is 7-batch-$B' in d['why'])" "(False, True)"
check "and left, though merged at its tip" kept "$mw" "$mb"
pr 127 MERGED "$mb" "${mh:0:12}"
run remove "$mb" --merged 127
check "a head that isn't a full sha is refused" is "(d['removed'], \"isn't a full sha\" in d['why'])" "(False, True)"
check "and left, short sha" kept "$mw" "$mb"

made 28; merge "$mb" squash
run remove "$mb" --merged 128
check "a failed GitHub read exits 0" test $? = 0
check "and is refused, saying so" is "(d['removed'], d['why'].startswith(\"can't read PR #128: GraphQL\"))" "(False, True)"
check "and leaves it" kept "$mw" "$mb"
printf 'not json\n' >"$tmp/prs/128.json"
run remove "$mb" --merged 128
check "a GitHub answer that isn't the PR is refused" is "(d['removed'], d['why'].startswith(\"can't read PR #128\"))" "(False, True)"
printf '{"state": "MERGED"}\n' >"$tmp/prs/128.json"
run remove "$mb" --merged 128
check "so is one missing a field" is "d['removed']" "False"
BATCH_GH=$tmp/none run remove "$mb" --merged 128
check "and a gh that won't run, exit 0" is "(d['removed'], d['why'].startswith(\"can't read PR #128\"))" "(False, True)"
check "leaving it" kept "$mw" "$mb"

# The worktrees folder is $tmp/wt; $tmp/wt2 starts with the same letters and is outside it.
made 29 "$tmp/wt2"; merge "$mb" squash; pr 129 MERGED "$mb" "$mh"
run remove "$mb" --merged 129
check "a worktree outside the worktrees folder is refused" is "(d['removed'], \"isn't in the worktrees folder\" in d['why'])" "(False, True)"
check "and left, though git would remove it" kept "$mw" "$mb"
BATCH_WORKTREES=$tmp/wt2 run remove "$mb" --merged 129
check "with the folder set to it, it goes" is "(d['removed'], d['why'])" "(True, '')"

made 30; merge "$mb" squash; pr 130 MERGED "$mb" "$mh"
g worktree remove "$mw"; g checkout -q "$mb"
BATCH_WORKTREES=$tmp run remove "$mb" --merged 130
check "the main checkout is refused, in the worktrees folder or not" is "(d['removed'], 'main checkout' in d['why'])" "(False, True)"
check "and left as it is" bash -c "[[ \$(git -C '$r' rev-parse --abbrev-ref HEAD) == $mb ]]"
g checkout -q main
run remove "$mb" --merged 130
check "a merged branch with no worktree left goes" is "(d['removed'], d['why'])" "(True, '')"
check "the branch goes" lacks "$mb"

made 31; merge "$mb" squash; pr 131 MERGED "$mb" "$mh"
rm -rf "$mw"
run remove "$mb" --merged 131
check "a worktree deleted by hand is pruned, and the branch goes" is "(d['removed'], d['why'])" "(True, '')"
check "both gone" gone "$mw" "$mb"

made 32; merge "$mb" squash; pr 132 MERGED "$mb" "$mh"
g worktree lock "$mw"; rm -rf "$mw"
run remove "$mb" --merged 132
check "a locked worktree deleted by hand isn't pruned: refused, exit 0" is "(d['removed'], d['why'] != '')" "(False, True)"
check "and the branch stays" has "$mb"
g worktree unlock "$mw"; g worktree prune

# The folder the workflow passes to setup, batch-settings' worktrees, is the one remove checks, with no setting.
: >"$S"
wts=$(cd "$r" && "$root/batch-settings" | jq -r .worktrees)
made 33 "$wts"; merge "$mb" squash; pr 133 MERGED "$mb" "$mh"
run remove "$mb" --merged 133
check "with no setting, a worktree in batch-settings' folder is removed" is "(d['removed'], d['why'])" "(True, '')"
check "from that folder" bash -c "[[ -n '$wts' && '$mw' == '$wts/$mb' ]] && test ! -e '$mw'"
echo "BATCH_WORKTREES=$tmp/wt" >"$S"

check "GitHub was asked" test -s "$tmp/gh.log"
check "every GitHub call was a pr view of the three fields" bash -c "! grep -v '^pr view [0-9]* --json state,headRefName,headRefOid\$' '$tmp/gh.log'"
check "every removed branch is still on origin" bash -c "for n in 20 21 22 24 25 29 30 31; do git -C '$tmp/origin.git' rev-parse -q --verify refs/heads/\$n-batch-$B >/dev/null || exit 1; done"
: >"$tmp/gh.log"
mb=26-batch-$B
for bad in "$mb --merged 0" "$mb --merged x" "$mb --merged -3" "$mb --merged +5" "$mb --merged 1_0" "$mb --merged" \
    "$mb origin/main --merged 126" "$mb --merged 126 --force" "--merged 126" "main --merged 126" "$mb"; do
    # shellcheck disable=SC2086 # the words are the arguments
    run remove $bad
    check "remove $bad is usage" test $? = 2
done
check "usage reads nothing from GitHub" test ! -s "$tmp/gh.log"
check "and removes nothing" kept "$tmp/wt/$mb" "$mb"

# --- free: the project's BATCH_WT_FREE, run once in the worktree of a round whose PR waits, which stays with all in it
# but what the command deletes. build/ is ignored here in every worktree.
echo '/build/' >>"$r/.git/info/exclude"
frees() { printf 'BATCH_WORKTREES=%s\nBATCH_WT_FREE=%s\n' "$tmp/wt" "$1" >"$S"; }
built() { mkdir -p "$1/build"; echo o >"$1/build/o"; }
echo "BATCH_WORKTREES=$tmp/wt" >"$S"
made 41; other=$mw; built "$other"
made 40; built "$mw"; built "$r"
echo note >"$mw/untracked"; echo edit >>"$mw/c40"
: >"$tmp/gh.log"
run free "$mb"
check "with no BATCH_WT_FREE, free runs nothing and says so, exit 0" bash -c "[[ $? == 0 && -e '$mw/build/o' && ! -e '$tmp/state/wt-free' ]]"
check "  not freed" is "(d['freed'], \"BATCH_WT_FREE isn't set\" in d['why'])" "(False, True)"
frees "pwd >>$tmp/ran; rm -rf build; cat; echo gone"
run free "$mb"
check "free exits 0" test $? = 0
check "  and says it is freed, one JSON line" bash -c "[[ \$(cat '$tmp/out') == '{\"freed\": true, \"why\": \"\"}' ]]"
check "  the command ran once, in the branch's own worktree" test "$(cat "$tmp/ran")" = "$mw"
check "  the build output is gone from there" test ! -e "$mw/build"
check "  and from no other worktree, the main checkout's included" test -e "$other/build/o" -a -e "$r/build/o"
check "  the worktree and branch stay, at their head" bash -c "test -d '$mw' && [[ \$(git -C '$r' rev-parse 'refs/heads/$mb') == $mh ]]"
check "  with the uncommitted change and the untracked file" bash -c "grep -q edit '$mw/c40' && grep -q note '$mw/untracked'"
check "  its output is logged" grep -qx gone "$tmp/state/wt-free/$mb.log"
check "  and GitHub isn't asked" test ! -s "$tmp/gh.log"
frees 'echo boom; exit 4'
HOME=$tmp run free "$mb"
check "a command that fails exits 0 all the same" test $? = 0
check "  not freed, with its exit and its log, the home folder as ~ and none of its output" is "(d['freed'], d['why'])" "(False, 'BATCH_WT_FREE failed (exit 4): its log is ~/state/wt-free/$mb.log')"
check "  which holds its output" grep -qx boom "$tmp/state/wt-free/$mb.log"
frees 'rm untracked'
run free "$mb"
check "one that deletes a file git doesn't ignore is a failure" is "(d['freed'], \"git doesn't ignore\" in d['why'])" "(False, True)"
frees "sleep 300 & echo \$! >$tmp/slow; wait"
(cd "$r" && python3 -I -B -c '
import importlib.util, sys
from importlib.machinery import SourceFileLoader
loader = SourceFileLoader("batch_branch", sys.argv[1])
m = importlib.util.module_from_spec(importlib.util.spec_from_loader("batch_branch", loader))
loader.exec_module(m)
assert 300 < m.FREE_S <= 560, m.FREE_S
m.FREE_S = 1
sys.argv[1:] = ["free", sys.argv[2]]
m.main()' "$root/batch-branch" "$mb") >"$tmp/out" 2>"$tmp/err"
check "one that outlasts its limit, under the command role's 600 s, is cut off, exit 0" test $? = 0
check "  not freed, and says so" is "(d['freed'], 'cut off after 1 s' in d['why'])" "(False, True)"
check "  with what it started" bash -c "[[ -s '$tmp/slow' ]] && ! kill -0 \"\$(cat '$tmp/slow')\" 2>/dev/null"
: >"$tmp/ran"
frees "pwd >>$tmp/ran"
gates=$tmp/state/gate/$mb
mkdir -p "$gates"
python3 -c 'import time; time.sleep(300)' tok40 & slow=$!
printf '{"state": "running", "pid": %s, "run": "tok40"}\n' "$slow" >"$gates/$mh.json"
run free "$mb"
check "while the gate still runs in the worktree, it isn't freed" is "(d['freed'], 'the gate' in d['why'])" "(False, True)"
kill "$slow"; wait "$slow" 2>/dev/null
check "  and the command didn't run" test ! -s "$tmp/ran"
run free "$mb"
check "  a run that died is no reason" is "(d['freed'], d['why'])" "(True, '')"
: >"$tmp/ran"
run free "9-batch-$B"
check "a branch no worktree holds is refused, exit 0" test $? = 0
check "  saying so" is "(d['freed'], d['why'])" "(False, 'no worktree has 9-batch-$B checked out')"
made 42 "$tmp/wt2"
run free "$mb"
check "a worktree outside the worktrees folder is refused" is "(d['freed'], \"isn't in the worktrees folder\" in d['why'])" "(False, True)"
made 43; rm "$mw/.git"
run free "$mb"
check "a folder that is no worktree of the branch any more is refused" is "d['freed']" "False"
made 44; g worktree remove "$mw"
g checkout -q "$mb"
BATCH_WORKTREES=$tmp run free "$mb"
check "the main checkout is refused, in the worktrees folder or not" is "(d['freed'], 'main checkout' in d['why'])" "(False, True)"
g checkout -q main
check "  none of them ran the command" test ! -s "$tmp/ran"
for bad in '' main "$mb origin/main" "$mb --force" "$mb --worktrees $tmp/wt"; do
    # shellcheck disable=SC2086 # the words are the arguments
    run free $bad
    check "free $bad is usage" test $? = 2
done
check "  and runs nothing" test ! -s "$tmp/ran"

# --- a project's own branch name (BATCH_BRANCH_FORMAT): a '/' in it, the worktree's folder one level all the same
printf 'BATCH_WORKTREES=%s\nBATCH_BRANCH_FORMAT=issue-{lead}/batch-{batch}\n' "$tmp/wt" >"$S"
run setup 8 $B origin/main
check "setup names the branch as BATCH_BRANCH_FORMAT says" is "d['branch']" "issue-8/batch-$B"
check "  its worktree one folder, the '/' a '-'" is "d['worktree']" "$tmp/wt/issue-8-batch-$B"
check "  holding the branch" test "$(git -C "$tmp/wt/issue-8-batch-$B" rev-parse --abbrev-ref HEAD)" = "issue-8/batch-$B"
printf 'BATCH_BRANCH_FORMAT=batch-{batch}\n' >"$S"
run setup 8 $B origin/main
check "a format with no {lead} isn't used: the default stands" is "d['branch']" "8-batch-$B"

echo "test branch: $checks checks, $failures failures"
[[ $failures == 0 ]]
