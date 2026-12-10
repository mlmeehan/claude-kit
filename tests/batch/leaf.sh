#!/usr/bin/env bash
# Tests batch-leaf, which clears the batch workflow's build worktrees without losing work, in a scratch repository.
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1"; fi; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
r=$tmp/r B=2031-02-03-1 D=2031-02-02-4
git init -q --bare "$tmp/origin.git"
git init -q -b main "$r"
g() { git -C "$r" "$@"; }
printf 'target/\n' >"$r/.gitignore"
g add -A; g commit -qm base
g remote add origin "$tmp/origin.git"
g push -q origin main; g fetch -q
g branch "1-batch-$B"
leaf() { g worktree add -q -b "batch-$1/leaf-$2" "$tmp/$1-$2" main; mkdir "$tmp/$1-$2/target"; echo x >"$tmp/$1-$2/target/x"; }
work() { echo "$2" >"$1/f$2"; git -C "$1" add -A; git -C "$1" commit -qm "w$2"; }
run() { (cd "$r" && python3 -I "$root/batch-leaf" "$@") >"$tmp/out" 2>"$tmp/err"; }
out() { [[ $(cat "$tmp/out") == "$1" ]] || { echo "  got $(cat "$tmp/out" "$tmp/err")" >&2; return 1; }; }
has() { g rev-parse -q --verify "refs/heads/$1" >/dev/null; }
lacks() { ! has "$1"; }

# --- clear
leaf $B 10; work "$tmp/$B-10" 10
g worktree add -q "$tmp/int" "1-batch-$B"
git -C "$tmp/int" merge -q --no-ff -m "GH #10: x" "batch-$B/leaf-10"
run clear $B 10 --into "1-batch-$B"
check "a merged leaf goes, ignored files and all" out "{\"removed\": [\"batch-$B/leaf-10\"], \"kept\": [], \"left\": []}"
check "its worktree too" test ! -e "$tmp/$B-10"
leaf $B 11; work "$tmp/$B-11" 11
git -C "$tmp/int" merge -q --no-ff -m "GH #11: x" "batch-$B/leaf-11"
echo more >"$tmp/$B-11/new"; echo changed >"$tmp/$B-11/f11"
run clear $B 11 --into "1-batch-$B"
check "a merged leaf with uncommitted files is kept" out "{\"removed\": [], \"kept\": [{\"issue\": 11, \"branch\": \"batch-$B/unfinished-11\"}], \"left\": []}"
check "with them committed" test "$(g show "batch-$B/unfinished-11:new") $(g show "batch-$B/unfinished-11:f11")" = "more changed"
check "its worktree goes" test ! -e "$tmp/$B-11"
run clear $B 11 --into "1-batch-$B"
check "clearing nothing is fine" out '{"removed": [], "kept": [], "left": []}'

# --- sweep
leaf $B 12; work "$tmp/$B-12" 12
leaf $B 11; work "$tmp/$B-11" 11b
leaf $B 13
leaf $D 12; work "$tmp/$D-12" 12
run sweep $B --into "1-batch-$B"
check "sweep keeps what isn't merged, under a new name when one is taken" out "{\"removed\": [\"batch-$B/leaf-13\"], \"kept\": [{\"issue\": 11, \"branch\": \"batch-$B/unfinished-11-2\"}, {\"issue\": 12, \"branch\": \"batch-$B/unfinished-12\"}], \"left\": []}"
check "another batch's leaf is untouched" has "batch-$D/leaf-12"
run sweep $B --into nope
check "an unknown branch exits 1" test $? = 1
leaf $B 14; echo x >"$tmp/$B-14/x"
printf '#!/bin/sh\nexit 1\n' >"$r/.git/hooks/pre-commit"; chmod +x "$r/.git/hooks/pre-commit"
run sweep $B --into "1-batch-$B"
check "a commit that fails leaves the worktree" test -e "$tmp/$B-14/x"
check "and says so" grep -q "\"left\": \[\"batch-$B/leaf-14: git commit" "$tmp/out"
rm "$r/.git/hooks/pre-commit"
leaf $B 15; work "$tmp/$B-15" 15
echo a >"$tmp/$B-15/c"; git -C "$tmp/$B-15" add -A; git -C "$tmp/$B-15" commit -qm a
g branch side main; git -C "$tmp/int" checkout -q side; echo b >"$tmp/int/c"; git -C "$tmp/int" add -A; git -C "$tmp/int" commit -qm b; git -C "$tmp/int" checkout -q "1-batch-$B"
git -C "$tmp/$B-15" merge -q side >/dev/null 2>&1
run sweep $B --into "1-batch-$B"
check "a conflicted merge is undone, and the work kept" test "$(g show "batch-$B/unfinished-15:c")" = a

# --- leftovers
run leftovers $B
check "a leaf used in the last hour is left alone" has "batch-$D/leaf-12"
check "and named" grep -q "batch-$D/leaf-12: used in the last hour" "$tmp/out"
leaf $D 16
leaf $D 17; work "$tmp/$D-17" 17
g push -q origin "batch-$D/leaf-17:refs/heads/16-batch-$D"; g fetch -q
leaf $B 18; work "$tmp/$B-18" 18
BATCH_IDLE_S=0 run leftovers $B
check "a dead run's leaf is kept" has "batch-$D/unfinished-12"
check "one with nothing in it goes" lacks "batch-$D/leaf-16"
check "so does one its batch's branch holds" lacks "batch-$D/leaf-17"
check "this batch's own is untouched" has "batch-$B/leaf-18"
check "the JSON has the shape the workflow checks: one line, issues as numbers" bash -c "[[ \$(wc -l <'$tmp/out') -eq 1 ]] && jq -e '(.removed | all(type == \"string\")) and (.left | all(type == \"string\")) and (.kept | all((.issue | type) == \"number\" and (.branch | type) == \"string\"))' '$tmp/out' >/dev/null"
check "every kept branch is listed" test "$(python3 -c "import json; print(sorted(x['issue'] for x in json.load(open('$tmp/out'))['kept']))")" = "[11, 11, 12, 12, 14, 15]"

# --- list and drop
run list
check "list names a batch's branch that is nowhere on origin" grep -q "\"stray\": \[{\"issue\": 1, \"branch\": \"1-batch-$B\"}\]" "$tmp/out"
run drop "batch-$B/unfinished-12"
check "drop deletes a kept branch" lacks "batch-$B/unfinished-12"
for b in main "1-batch-$B" "batch-$B/leaf-18" "batch-$B/unfinished-99"; do
    run drop "$b"
    check "drop refuses $b" test $? = 1
done
run leftovers x
check "a bad id exits 2" test $? = 2

# --- a project's own branch name (BATCH_BRANCH_FORMAT): its batch's branch is found the same way
printf 'BATCH_BRANCH_FORMAT=issue-{lead}/batch-{batch}\n' >"$BATCH_ROOT/.claude/batch.env"
g worktree add -q -b "issue-3/batch-$B" "$tmp/i3" main; work "$tmp/i3" 3
run list
check "list names a stray batch branch by the project's format, and only those" bash -c "jq -e '.stray == [{\"issue\": 3, \"branch\": \"issue-3/batch-$B\"}]' '$tmp/out' >/dev/null"
leaf $D 19; work "$tmp/$D-19" 19
g push -q origin "batch-$D/leaf-19:refs/heads/issue-19/batch-$D"; g fetch -q
BATCH_IDLE_S=0 run leftovers $B
check "a leaf its batch's branch holds, by the project's format, goes" lacks "batch-$D/leaf-19"
: >"$BATCH_ROOT/.claude/batch.env"

echo "test leaf: $checks checks, $failures failures"
[[ $failures == 0 ]]
