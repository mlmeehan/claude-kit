#!/usr/bin/env bash
# Tests batch-main, which merges origin/main into a batch's integration branch, in a scratch repository.
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1 (exit $rc; $(cat "$tmp/out" "$tmp/err"))"; fi; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
r=$tmp/r I=1-batch-2031-02-03-1 w=$tmp/int
export BATCH_ROOT=$r BATCH_SETTINGS=$tmp/project/.claude/batch.env
# A gh that logs and fails: batch-main needs none.
printf '#!/bin/sh\necho "$*" >>"%s/gh-calls"\nexit 1\n' "$tmp" >"$tmp/gh"
chmod +x "$tmp/gh"
: >"$tmp/gh-calls"
export BATCH_GH=$tmp/gh
git init -q --bare -b main "$tmp/origin.git"
git init -q -b main "$r"
g() { git -C "$r" "$@"; }
gw() { git -C "$w" "$@"; }
echo base >"$r/a"; echo base >"$r/b"
g add -A; g commit -qm base
g remote add origin "$tmp/origin.git"
g push -q origin main
g worktree add -q -b "$I" "$w" main
echo int >"$w/i"; gw add -A; gw commit -qm "GH #1: i"; gw push -q -u origin "$I"
# A second clone, standing in for another step that pushes to origin.
git clone -q "$tmp/origin.git" "$tmp/other"
run() { (cd "$r" && python3 -I "$root/batch-main" "$@") >"$tmp/out" 2>"$tmp/err"; rc=$?; }
says() { tail -1 "$tmp/out" | jq -e --argjson o "$1" --argjson c "$2" '.ok == $o and .conflict == $c' >/dev/null; }
field() { tail -1 "$tmp/out" | jq -r ".$1"; }
on_main() { echo "$2" >"$r/$1"; g add -A; g commit -qm "main: $1"; g push -q origin main; }
origin_tip() { git -C "$tmp/origin.git" rev-parse "refs/heads/$I"; }

tip=$(gw rev-parse HEAD)
run --into "$I"
check "nothing to merge is ok" test $rc = 0
check "and says so" says true false
check "head is the branch tip" test "$(field head)" = "$tip"
check "the branch is unchanged" test "$(gw rev-parse HEAD)" = "$tip"
check "and pushed" test "$(origin_tip)" = "$tip"
check "why is empty" test "$(field why)" = ""
check "the JSON is one line" test "$(wc -l <"$tmp/out")" -eq 1

on_main a main1
run --into "$I"
check "a main that moved merges" test $rc = 0
check "ok, no conflict" says true false
check "the new head is a merge" test "$(gw rev-list --parents -1 HEAD | wc -w)" -eq 3
check "holding origin/main" gw merge-base --is-ancestor origin/main HEAD
check "head is the worktree's HEAD" test "$(field head)" = "$(gw rev-parse HEAD)"
check "pushed: origin's branch is the head" test "$(origin_tip)" = "$(field head)"

git -C "$tmp/other" fetch -q origin
git -C "$tmp/other" checkout -q -b "$I" "origin/$I"
echo other >"$tmp/other/o"; git -C "$tmp/other" add -A; git -C "$tmp/other" commit -qm "GH #2: o"; git -C "$tmp/other" push -q origin "$I"
pushed=$(git -C "$tmp/other" rev-parse HEAD)
on_main a main2
run --into "$I"
check "origin's branch ahead of the worktree is taken first" test $rc = 0
check "the head holds what another step pushed" gw merge-base --is-ancestor "$pushed" HEAD
check "and main" gw merge-base --is-ancestor origin/main HEAD
check "and is pushed" test "$(origin_tip)" = "$(field head)"

echo int >"$w/b"; gw add -A; gw commit -qm "GH #3: b"; gw push -q origin "$I"
on_main b main3
tip=$(gw rev-parse HEAD)
run --into "$I"
check "a conflict exits 3" test $rc = 3
check "and says conflict, not ok" says false true
check "naming the file" test "$(field why)" = "conflicts with origin/main in: b"
check "no merge is left in progress" bash -c "! git -C '$w' rev-parse -q --verify MERGE_HEAD"
check "the worktree is clean" test -z "$(gw status --porcelain)"
check "HEAD is unchanged" test "$(gw rev-parse HEAD)" = "$tip"
check "head is HEAD" test "$(field head)" = "$tip"

# Resolve it by hand, as the gater would; then leave a merge of something else in progress.
gw merge -q --no-edit origin/main >/dev/null 2>&1
echo both >"$w/b"; gw add -A; gw commit -q --no-edit; gw push -q origin "$I"
g checkout -q -b side main
echo side >"$r/i"; g add -A; g commit -qm side; g checkout -q main
gw merge -q --no-edit side >/dev/null 2>&1
check "(a merge is in progress)" bash -c "git -C '$w' rev-parse -q --verify MERGE_HEAD >/dev/null"
on_main a main4
tip=$(gw rev-parse HEAD)
run --into "$I"
check "a leftover merge is aborted first, then main merges" test $rc = 0
check "ok" says true false
check "none is left in progress" bash -c "! git -C '$w' rev-parse -q --verify MERGE_HEAD"
check "the leftover merge's work isn't in it" bash -c "! git -C '$w' merge-base --is-ancestor side HEAD"
check "main's is" gw merge-base --is-ancestor origin/main HEAD
check "the head is new" test "$(field head)" != "$tip"

echo dirty >"$w/a"
on_main a main5
run --into "$I"
check "a merge refused for changes in the way exits 1" test $rc = 1
check "not a conflict" says false false
check "the change is still there" test "$(cat "$w/a")" = dirty
gw checkout -q -- a

run --into nope
check "no worktree for the branch exits 1" test $rc = 1
check "with ok false" says false false
check "saying why" bash -c "[[ \$(tail -1 '$tmp/out' | jq -r .why) == *'no worktree'* ]]"

echo diverged >"$w/d"; gw add -A; gw commit -qm "GH #4: d"
git -C "$tmp/other" fetch -q origin; git -C "$tmp/other" reset -q --hard "origin/$I"
echo theirs >"$tmp/other/t"; git -C "$tmp/other" add -A; git -C "$tmp/other" commit -qm "GH #5: t"; git -C "$tmp/other" push -q origin "$I"
tip=$(gw rev-parse HEAD)
run --into "$I"
check "diverged from origin's branch exits 1" test $rc = 1
check "not a conflict" says false false
check "head is the worktree's HEAD" test "$(field head)" = "$tip"
check "the worktree is untouched" test "$(gw rev-parse HEAD)" = "$tip"

for args in "" "--into" "--into a;b" "--into -x" "--into a b"; do
    # shellcheck disable=SC2086 # the words are the arguments
    run $args
    check "usage exits 2: '$args'" test $rc = 2
done
check "gh was never called" test ! -s "$tmp/gh-calls"

echo "test main: $checks checks, $failures failures"
[[ $failures == 0 ]]
