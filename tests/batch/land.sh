#!/usr/bin/env bash
# Tests batch-land (the Land step) against a fake gh whose PR the test scripts, and batch-gh (the App shim).
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1 (exit $rc; $(cat "$tmp/out"))"; fi; }
sha=0123456789012345678901234567890123456789
# The fake gh: pr view prints the next state of $FIX/views (one JSON a line, the last repeating); the rest is logged.
cat >"$tmp/gh" <<'GH'
#!/usr/bin/env bash
echo "$*" >>"$FIX/calls"
case "$1 $2" in
"pr view")
    if [[ " $* " == *" isDraft "* || $* == *"--jq .isDraft"* ]]; then cat "$FIX/draft" 2>/dev/null || echo true; exit; fi
    n=$(cat "$FIX/n" 2>/dev/null || echo 1)
    line=$(sed -n "${n}p" "$FIX/views"); [[ -n $line ]] || line=$(tail -1 "$FIX/views")
    echo $((n + 1)) >"$FIX/n"; echo "$line" ;;
"pr ready") [[ -e $FIX/stuck && ${4:-} == --undo ]] && exit 1; [[ ${4:-} == --undo ]] && echo true >"$FIX/draft" || echo false >"$FIX/draft" ;;
"api --paginate") cat "$FIX/files" ;;
esac
exit 0
GH
chmod +x "$tmp/gh"
export FIX=$tmp BATCH_GH=$tmp/gh BATCH_STATE=$tmp/state BATCH_LAND_POLL_S=0 BATCH_LAND_WAIT_S=2 BATCH_LAND=ready
view() { # view STATE HEAD MERGESTATE AUTO [PATH] [CONCLUSION]
    jq -nc --arg s "$1" --arg h "$2" --arg m "$3" --argjson a "$4" --arg p "${5:-crates/engine/src/x.rs}" --arg c "${6:-SUCCESS}" \
        '{state: $s, headRefOid: $h, isDraft: true, mergeStateStatus: $m, autoMergeRequest: (if $a then {mergeMethod: "SQUASH"} else null end), statusCheckRollup: [{conclusion: $c}]}'
}
scene() { : >"$tmp/calls"; rm -f "$tmp/n" "$tmp/draft" "$tmp/stuck"; printf 'crates/engine/src/x.rs\n' >"$tmp/files"; printf '%s\n' "$@" >"$tmp/views"; }
land() { "$root/batch-land" "$@" >"$tmp/out" 2>&1; rc=$?; }
called() { grep -q -- "$1" "$tmp/calls"; }

scene "$(view OPEN $sha CLEAN false)" "$(view OPEN $sha CLEAN true)" "$(view MERGED $sha CLEAN true)"
land 9 $sha
check "a clean PR at the reviewed head merges" test $rc = 0
check "by being marked ready" called '^pr ready 9$'
check "with no merge of its own in ready mode" bash -c "! grep -q '^pr merge 9 --squash' '$tmp/calls'"
scene "$(view OPEN $sha CLEAN false)" "$(view MERGED $sha CLEAN true)"
BATCH_LAND=gh land 9 $sha
check "gh mode turns auto-merge on, pinned to the reviewed head" called "^pr merge 9 --squash --auto --match-head-commit $sha"
scene "$(view OPEN ffff$sha CLEAN false)"
land 9 $sha
check "a head that isn't the reviewed one is held" test $rc = 4
check "and never marked ready" bash -c "! grep -q '^pr ready 9$' '$tmp/calls'"
scene "$(view OPEN $sha CLEAN false)"
{ seq -f 'crates/engine/src/f%g.rs' 150; echo .github/workflows/ci.yml; } >"$tmp/files"
land 9 $sha
check "the owner's paths are held, past the first hundred files" test $rc = 5
scene "$(view OPEN $sha CLEAN false)" "$(view OPEN $sha DIRTY true)"
land 9 $sha
check "a conflict is held" test $rc = 6
check "auto-merge off and back to a draft" bash -c "grep -q '^pr merge 9 --disable-auto' '$tmp/calls' && grep -q '^pr ready 9 --undo' '$tmp/calls'"
scene "$(view OPEN $sha CLEAN false)" "$(view OPEN $sha BEHIND true)"
land 9 $sha
check "behind main is held" test $rc = 7
scene "$(view OPEN $sha CLEAN false)" "$(view OPEN $sha BLOCKED true x FAILURE)"
land 9 $sha
check "a failed check is held" test $rc = 8
scene "$(view OPEN $sha CLEAN false)" "$(view OPEN ${sha/0/f} CLEAN true)"
land 9 $sha
check "a head that moves while it waits is held" test $rc = 4
scene "$(view OPEN $sha CLEAN false)" "$(view OPEN $sha BLOCKED true)"
land 9 $sha
check "not merged when the wait ends is held, to try again" test $rc = 3
scene "$(view OPEN $sha CLEAN false)" "$(view CLOSED $sha CLEAN false)"
land 9 $sha
check "a closed PR stops" test $rc = 9
scene "$(view OPEN $sha CLEAN false)" "$(view OPEN $sha DIRTY true)"
touch "$tmp/stuck"
land 9 $sha
check "a PR that can't be held again says so with its own exit" test $rc = 10
scene "$(view OPEN $sha CLEAN false)"
land --passed 9
check "passed: labeled, a draft" bash -c "[[ $rc == 0 ]] && grep -q '^pr edit 9 --add-label batch-passed' '$tmp/calls' && grep -q '^pr ready 9 --undo' '$tmp/calls'"
land --hold 9
check "hold: a draft with auto-merge off" bash -c "[[ $rc == 0 ]] && grep -q '^pr merge 9 --disable-auto' '$tmp/calls'"
land 9 abc
check "a short sha is usage" test $rc = 2

# batch-gh: no App runs gh as is; an App that can't give a token refuses.
mkdir -p "$tmp/bin"
# shellcheck disable=SC2016 # the fake gh expands these itself
printf '#!/usr/bin/env bash\necho "real ${GH_TOKEN:-none} $*"\n' >"$tmp/bin/gh"; chmod +x "$tmp/bin/gh"
out=$(PATH=$tmp/bin:$PATH BATCH_APP_ENV=$tmp/none BATCH_GH_REAL=$tmp/bin/gh "$root/batch-gh" pr list); rc=$?
check "with no App, gh runs as the owner" test "$out" = "real none pr list"
printf 'BATCH_APP_ID=1\nBATCH_APP_INSTALLATION_ID=2\nBATCH_APP_KEY_FILE=%s/none.pem\n' "$tmp" >"$tmp/app.env"
out=$(BATCH_APP_ENV=$tmp/app.env BATCH_GH_REAL=$tmp/bin/gh "$root/batch-gh" pr list 2>&1); rc=$?
check "an App that can't give a token refuses, not falling back" bash -c "[[ $rc == 4 && '$out' == *'not falling back'* ]]"
mkdir -p "$tmp/state"; printf '{"token": "tok123", "expires": %d}' $(($(date +%s) + 3000)) >"$tmp/state/app-token.json"
out=$(BATCH_APP_ENV=$tmp/app.env BATCH_GH_REAL=$tmp/bin/gh "$root/batch-gh" pr list); rc=$?
check "a cached token is used" test "$out" = "real tok123 pr list"

echo "test land: $checks checks, $failures failures"
[[ $failures == 0 ]]
