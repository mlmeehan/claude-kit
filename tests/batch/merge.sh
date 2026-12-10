#!/usr/bin/env bash
# Tests batch-merge, which merges one issue's leaf into the batch's integration branch, in a scratch repository.
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1 (exit $rc; $(cat "$tmp/out" "$tmp/err"))"; fi; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
r=$tmp/r B=2031-02-03-1 w=$tmp/int
I=1-batch-$B
export BATCH_ROOT=$r BATCH_SETTINGS=$tmp/project/.claude/batch.env
printf '#!/bin/sh\necho "$*" >>"%s/gh-calls"\nexit 1\n' "$tmp" >"$tmp/gh"
chmod +x "$tmp/gh"
: >"$tmp/gh-calls"
export BATCH_GH=$tmp/gh
git init -q --bare -b main "$tmp/origin.git"
git init -q -b main "$r"
g() { git -C "$r" "$@"; }
gw() { git -C "$w" "$@"; }
printf 'target/\n' >"$r/.gitignore"; echo base >"$r/c"
g add -A; g commit -qm base
g remote add origin "$tmp/origin.git"
g push -q origin main; g fetch -q
g worktree add -q -b "$I" "$w" main
gw push -q -u origin "$I"
leaf() { g worktree add -q -b "batch-$B/leaf-$1" "$tmp/$B-$1" "$I"; mkdir "$tmp/$B-$1/target"; echo x >"$tmp/$B-$1/target/x"; }
work() { echo "${3:-$2}" >"$1/${4:-f$2}"; git -C "$1" add -A; git -C "$1" commit -qm "w$2"; }
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
run() { (cd "$r" && python3 -I "$root/batch-merge" "$@" </dev/null) >"$tmp/out" 2>"$tmp/err"; rc=$?; }
says() { tail -1 "$tmp/out" | jq -e --argjson m "$1" --argjson c "$2" --argjson k "$3" '.merged == $m and .conflict == $c and .cleaned == $k' >/dev/null; }
field() { tail -1 "$tmp/out" | jq -r ".$1"; }
has() { g rev-parse -q --verify "refs/heads/$1" >/dev/null; }
origin_tip() { git -C "$tmp/origin.git" rev-parse "refs/heads/$I"; }

# shellcheck disable=SC2016 # the title is hostile text, kept as it is
hostile='Fix "quotes" $(touch '$tmp'/pwned); rm -rf x `id` — naïve ünïcode'
leaf 12; work "$tmp/$B-12" 12
run $B 12 --into "$I" --b64 "$(b64 "$(jq -nc --arg t "$hostile"$'\nsecond line' '{title: $t}')")" --sum "$(sumof "$(jq -nc --arg t "$hostile"$'\nsecond line' '{title: $t}')")"
check "a clean merge exits 0" test $rc = 0
check "merged, cleaned" says true false true
check "the subject is GH #12 and the title's first line" test "$(gw log -1 --format=%s)" = "GH #12: $hostile"
check "nothing in the title ran" test ! -e "$tmp/pwned"
check "a merge commit, on the first-parent line" test "$(gw log --first-parent --format=%s origin/main..HEAD)" = "GH #12: $hostile"
check "head is the branch tip" test "$(field head)" = "$(gw rev-parse HEAD)"
check "pushed" test "$(origin_tip)" = "$(field head)"
check "the leaf's worktree is gone" test ! -e "$tmp/$B-12"
check "and its branch" bash -c "! git -C '$r' rev-parse -q --verify 'refs/heads/batch-$B/leaf-12'"
check "why is empty" test "$(field why)" = ""
check "the JSON is one line" test "$(wc -l <"$tmp/out")" -eq 1

tip=$(gw rev-parse HEAD)
run $B 12 --into "$I" --b64 "$(b64 '{"title": "x"}')" --sum "$(sumof '{"title": "x"}')"
check "a rerun after it merged exits 0" test $rc = 0
check "merged, cleaned" says true false true
check "and changes nothing" test "$(gw rev-parse HEAD)" = "$tip"

run $B 13 --into "$I" --b64 "$(b64 '{"title": "x"}')" --sum "$(sumof '{"title": "x"}')"
check "a leaf missing and never merged exits 1" test $rc = 1
check "not merged" says false false false

leaf 14; work "$tmp/$B-14" 14 mine c
leaf 15; work "$tmp/$B-15" 15 theirs c
run $B 14 --into "$I" --b64 "$(b64 '{"title": ""}')" --sum "$(sumof '{"title": ""}')"
check "an empty title says the issue" test "$(gw log -1 --format=%s)" = "GH #14: issue 14"
tip=$(gw rev-parse HEAD) leaf15=$(g rev-parse "batch-$B/leaf-15")
run $B 15 --into "$I" --b64 "$(b64 '{"title": "Clash"}')" --sum "$(sumof '{"title": "Clash"}')"
check "a conflict exits 3" test $rc = 3
check "conflict, not merged, not cleaned" says false true false
check "naming the file" test "$(field why)" = "conflicts with $I in: c"
check "no merge is left in progress" bash -c "! git -C '$w' rev-parse -q --verify MERGE_HEAD"
check "the branch is unchanged" test "$(gw rev-parse HEAD)" = "$tip"
check "head is its tip" test "$(field head)" = "$tip"
check "the worktree is clean" test -z "$(gw status --porcelain)"
check "the leaf is untouched" test "$(g rev-parse "batch-$B/leaf-15")" = "$leaf15"
check "its worktree too" test -e "$tmp/$B-15/target/x"

gw merge -q --no-ff "batch-$B/leaf-15" -m x >/dev/null 2>&1
run $B 14 --into "$I" --b64 "$(b64 '{"title": "x"}')" --sum "$(sumof '{"title": "x"}')"
check "a merge a dead step left in progress is aborted first" test "$rc $(gw rev-parse HEAD)" = "0 $tip"
check "and nothing of it is left" test -z "$(gw status --porcelain)"
leaf 16; work "$tmp/$B-16" 16
(cd "$r" && printf '{"title": "From stdin"}' | python3 -I "$root/batch-merge" $B 16 --into "$I") >"$tmp/out" 2>"$tmp/err"; rc=$?
check "a title on stdin works" test "$rc $(gw log -1 --format=%s)" = "0 GH #16: From stdin"

leaf 17; work "$tmp/$B-17" 17
tip=$(gw rev-parse HEAD)
run $B 17 --into "$I" --b64 'not base64!' --sum 1:00000000
check "bad base64 exits 2" test $rc = 2
# A character the command agent retyped wrong: still base64, still JSON, another title. The sum refuses it.
fix='{"title": "Fix the box"}'
run $B 17 --into "$I" --b64 "$(retyped "$fix")" --sum "$(sumof "$fix")"
check "base64 that doesn't match its --sum exits 65" test $rc = 65
check "saying so" grep -q "doesn't match its --sum" "$tmp/err"
run $B 17 --into "$I" --b64 "$(b64 "$fix")"
check "base64 with no --sum exits 65" test $rc = 65
run $B 17 --into "$I" --b64 "$(b64 "$fix")" --sum 25
check "a malformed --sum exits 65" test $rc = 65
run $B 17 --into "$I" --b64 "$(b64 'not json')" --sum "$(sumof 'not json')"
check "base64 that isn't JSON exits 2" test $rc = 2
run $B 17 --into "$I" --b64 "$(b64 '["a list"]')" --sum "$(sumof '["a list"]')"
check "JSON that isn't an object exits 2" test $rc = 2
run $B 17 --into "$I"
check "no JSON at all exits 2" test $rc = 2
check "and nothing merged" test "$(gw rev-parse HEAD)" = "$tip"

git -C "$w" merge -q --no-ff -m "GH #17: by hand" "batch-$B/leaf-17"
run $B 17 --into "$I" --b64 "$(b64 '{"title": "x"}')" --sum "$(sumof '{"title": "x"}')"
check "a leaf already in the branch isn't merged again" test "$(gw log -1 --format=%s)" = "GH #17: by hand"
check "but is pushed and cleared" bash -c "[[ $rc == 0 && \$(git -C '$tmp/origin.git' rev-parse 'refs/heads/$I') == \$(git -C '$w' rev-parse HEAD) ]] && ! test -e '$tmp/$B-17'"

run $B 18 --into nope --b64 "$(b64 '{"title": "x"}')" --sum "$(sumof '{"title": "x"}')"
check "no worktree for the branch exits 1" test $rc = 1
check "not merged" says false false false
for args in "" "$B" "$B 0 --into $I" "$B x --into $I" "2031-02-03-0 1 --into $I" "$B 1 --into a;b" "$B 1"; do
    # shellcheck disable=SC2086 # the words are the arguments
    run $args --b64 "$(b64 '{"title": "x"}')" --sum "$(sumof '{"title": "x"}')"
    check "usage exits 2: '$args'" test $rc = 2
done

leaf 19; work "$tmp/$B-19" 19
mv "$tmp/origin.git" "$tmp/gone.git"
run $B 19 --into "$I" --b64 "$(b64 '{"title": "Push"}')" --sum "$(sumof '{"title": "Push"}')"
check "a push that fails exits 1" test $rc = 1
check "merged, not cleaned" says true false false
check "saying the push failed" bash -c "[[ \$(tail -1 '$tmp/out' | jq -r .why) == 'merged, but the push failed'* ]]"
check "the leaf is kept for the retry" has "batch-$B/leaf-19"
check "gh was never called" test ! -s "$tmp/gh-calls"

echo "test merge: $checks checks, $failures failures"
[[ $failures == 0 ]]
