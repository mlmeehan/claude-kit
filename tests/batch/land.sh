#!/usr/bin/env bash
# Tests batch-land (the Land step) against a fake gh whose PR the test scripts, and batch-gh (the App shim).
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1 (exit $rc; $(tail -3 "$tmp/out" | tr '\n' ' '))"; fi; }
sha=0123456789012345678901234567890123456789
other=${sha/0/f}
# The fake gh, modeled on gh 2.x for the calls batch-land makes. A full read (one asking for statusCheckRollup) serves
# the next line of $FIX/views (one JSON a line, the last repeating; FAIL fails it); every read serves the last line
# served (once a hold has begun, $FIX/final when there is one), with what the calls changed over it ($FIX/ov), cut to
# the fields asked. pr ready and --undo refuse a PR that isn't open; pr merge compares --match-head-commit and merges
# a mergeable PR for real (later reads say MERGED); --disable-auto turns auto-merge off. gh api prints the files,
# $FIX/files, as gh --paginate does: one JSON array a page of 30. pr edit keeps the PR's labels in $FIX/labels, one a
# line. Flag files make a call fail or change the PR.
cat >"$tmp/gh" <<'GH'
#!/usr/bin/env bash
echo "$*" >>"$FIX/calls"
[[ -e $FIX/hangall ]] && exec sleep 30
# slow FLAG: a call that takes 15 s, or until FLAG is gone; one waited out to its end says so in $FIX/waited_out.
slow() { local i; for ((i = 0; i < 150; i++)); do [[ -e $FIX/$1 ]] || return 0; sleep 0.1; done; touch "$FIX/waited_out"; }
ov() { cat "$FIX/ov" 2>/dev/null || echo '{}'; }
setov() { jq -c "$1" <<<"$(ov)" >"$FIX/ov.t" && mv "$FIX/ov.t" "$FIX/ov"; }
cur() {
    local line
    if [[ -e $FIX/held && -e $FIX/final ]]; then line=$(cat "$FIX/final"); else line=$(cat "$FIX/last" 2>/dev/null || head -1 "$FIX/views"); fi
    [[ -n $line && $line != FAIL ]] || return 1
    jq -c --argjson o "$(ov)" '. + $o' <<<"$line"
}
case "$1 $2" in
"pr view")
    f='' q=''; shift 3
    while (($#)); do case $1 in --json) f=$2; shift 2 ;; --jq) q=$2; shift 2 ;; *) shift ;; esac; done
    if [[ $f == *statusCheckRollup* ]]; then
        n=$(cat "$FIX/n" 2>/dev/null || echo 1)
        line=$(sed -n "${n}p" "$FIX/views"); [[ -n $line ]] || line=$(tail -1 "$FIX/views")
        echo $((n + 1)) >"$FIX/n"
        [[ $line == FAIL ]] && exit 1
        echo "$line" >"$FIX/last"
    fi
    pr=$(cur) || exit 1
    out=$(jq -c --arg f "$f" '. as $p | reduce ($f | split(","))[] as $k ({}; .[$k] = $p[$k])' <<<"$pr")
    if [[ -n $q ]]; then jq -r "$q" <<<"$out"; else echo "$out"; fi ;;
"pr ready")
    if [[ ${4:-} == --undo ]]; then
        touch "$FIX/held"
        pr=$(cur) || exit 1
        [[ $(jq -r .state <<<"$pr") == OPEN ]] || { echo "X Pull request #$3 is closed" >&2; exit 1; }
        [[ -e $FIX/stuck ]] && exit 1
        setov '.isDraft = true'
    else
        pr=$(cur) || exit 1
        [[ $(jq -r .state <<<"$pr") == OPEN ]] || { echo "X Pull request #$3 is closed. Only draft pull requests can be marked as ready" >&2; exit 1; }
        [[ -e $FIX/noready ]] && { echo "X GraphQL: not allowed" >&2; exit 1; }
        setov '.isDraft = false'
        [[ -e $FIX/on_ready ]] && setov "$(cat "$FIX/on_ready")"
        [[ -e $FIX/hang_after_ready ]] && touch "$FIX/hangall"
    fi ;;
"pr merge")
    pr=$(cur) || exit 1
    [[ $(jq -r .state <<<"$pr") == OPEN ]] || { echo "X Pull request #$3 is not open" >&2; exit 1; }
    if [[ ${4:-} == --disable-auto ]]; then
        [[ -e $FIX/noauto_off ]] && exit 1
        [[ -e $FIX/rearm ]] || setov '.autoMergeRequest = null'
        exit 0
    fi
    [[ -e $FIX/slowmerge ]] && slow slowmerge
    [[ -e $FIX/merge_moves ]] && { setov ".headRefOid = \"$(cat "$FIX/merge_moves")\""; pr=$(cur); }
    want=$(sed -n 's/.*--match-head-commit \([0-9a-f]*\).*/\1/p' <<<"$*")
    [[ -z $want || $want == "$(jq -r .headRefOid <<<"$pr")" ]] || { echo "GraphQL: Head branch was modified. Review and try the merge again." >&2; exit 1; }
    [[ -e $FIX/nomerge ]] && { echo "GraphQL: Merge method squash is not allowed" >&2; exit 1; }
    [[ $(jq -r .isDraft <<<"$pr") == true ]] && { echo "X Pull request #$3 is a draft" >&2; exit 1; }
    case $(jq -r .mergeStateStatus <<<"$pr") in
    CLEAN | HAS_HOOKS | UNSTABLE) [[ -e $FIX/queue ]] || setov '.state = "MERGED"' ;;
    *) [[ " $* " == *" --auto "* ]] || { echo "X Pull request #$3 is not mergeable" >&2; exit 1; }
       setov '.autoMergeRequest = {mergeMethod: "SQUASH"}' ;;
    esac ;;
"pr edit")
    [[ -e $FIX/noedit ]] && exit 1; [[ -e $FIX/nolabel && $* == *"--add-label batch-landing"* ]] && exit 1
    touch "$FIX/labels"
    if [[ $4 == --add-label ]]; then
        echo "$5" >>"$FIX/labels"
        [[ -e $FIX/dies_labeled ]] && kill -KILL $PPID
    elif grep -qxF -- "$5" "$FIX/label_stays" 2>/dev/null; then echo "failed to update 1 pull request: '$5' not found" >&2; exit 1
    else grep -vxF -- "$5" "$FIX/labels" >"$FIX/labels.t"; mv "$FIX/labels.t" "$FIX/labels"; fi ;;
"repo view") [[ -e $FIX/norepo ]] && exit 1; cat "$FIX/default" 2>/dev/null || echo main ;;
"api --paginate")
    [[ -e $FIX/slowapi ]] && slow slowapi
    [[ -e $FIX/noapi ]] && { echo "batch-gh: no token" >&2; exit 4; }
    [[ -e $FIX/movehead ]] && echo "$(jq -c --arg h "$(cat "$FIX/movehead")" '.headRefOid = $h' "$FIX/last")" >"$FIX/last"
    if jq -e . "$FIX/files" >/dev/null 2>&1; then
        pages=$(jq -c 'if length == 0 then . else . as $a | range(0; length; 30) as $i | $a[$i:$i+30] end' "$FIX/files")
        if [[ -e $FIX/apicut ]]; then head -1 <<<"$pages"; exit 1; fi
        echo "$pages"
    else cat "$FIX/files"; fi ;;
esac
exit 0
GH
chmod +x "$tmp/gh"
# batch-land's wait counts its gate: on a loaded machine the gate can use a short wait up, and pending ("the gate took
# most of the wait") is then the right answer, given before the scene's point. So the wait and the call limit here only
# stop a land that hangs, and a scene ends by what it scripts. One that ends with the wait runs through waits, below.
export FIX=$tmp BATCH_GH=$tmp/gh BATCH_STATE=$tmp/state BATCH_LAND_POLL_S=1 BATCH_LAND_WAIT_S=60 BATCH_LAND_SETTLE_S=1 \
    BATCH_LAND_AUTO_S=200 BATCH_LAND_CALL_S=30 BATCH_LAND=gh
# view STATE HEAD MERGESTATE AUTO [CHECKS] [DRAFT] [BASE] [MERGEABLE]: a full read of the PR. CHECKS is the conclusion
# of its one check run, build (RUNNING: in progress; NONE: no check at all), or a statusCheckRollup's JSON.
view() {
    local c=${5:-SUCCESS}
    case $c in
    NONE) c='[]' ;;
    RUNNING) c='[{"__typename": "CheckRun", "name": "build", "workflowName": "ci", "status": "IN_PROGRESS", "conclusion": "", "startedAt": "2026-01-01T00:00:00Z"}]' ;;
    \[*) ;;
    *) c="[{\"__typename\": \"CheckRun\", \"name\": \"build\", \"workflowName\": \"ci\", \"status\": \"COMPLETED\", \"conclusion\": \"$c\", \"startedAt\": \"2026-01-01T00:00:00Z\"}]" ;;
    esac
    jq -nc --arg s "$1" --arg h "$2" --arg m "$3" --argjson a "$4" --argjson c "$c" --argjson d "${6:-true}" --arg b "${7:-main}" --arg g "${8:-MERGEABLE}" --arg br "${9:-9-batch-2026-01-02-1}" \
        '{state: $s, headRefOid: $h, headRefName: $br, baseRefName: $b, isDraft: $d, mergeable: $g, mergeStateStatus: $m,
          autoMergeRequest: (if $a then {mergeMethod: "SQUASH"} else null end), statusCheckRollup: $c}'
}
# The gate's read: a draft at the reviewed head, its checks passed, which GitHub calls BLOCKED, as it calls a draft.
gate=$(view OPEN $sha BLOCKED false)
files() { jq -nc '[$ARGS.positional[] | {filename: .}]' --args "$@" >"$tmp/files"; }
flags=(landexit landhold landmerge landenv n ov labels label_stays dies_labeled last held final stuck noready noauto_off rearm slowmerge merge_moves nomerge queue noedit nolabel norepo default noapi apicut movehead on_ready hang_after_ready hangall slowapi waited_out)
scene() { : >"$tmp/calls"; for f in "${flags[@]}"; do rm -f "${tmp:?}/$f"; done; files src/core/x.rs; printf '%s\n' "$@" >"$tmp/views"; }
# land ARGS: runs batch-land, killed after 150 s so a wait that never ends fails its check instead of hanging the test.
land() {
    "$root/batch-land" "$@" >"$tmp/out" 2>&1 &
    local pid=$! dog
    (sleep 150; kill "$pid" 2>/dev/null) >/dev/null 2>&1 &
    dog=$!
    wait "$pid"; rc=$?
    kill "$dog" 2>/dev/null; wait "$dog" 2>/dev/null
}
# labels: the PR's labels as they are now, joined by commas.
labels() { sort "$tmp/labels" 2>/dev/null | paste -sd, -; }
called() { grep -q -- "$1" "$tmp/calls"; }
# nowrite: nothing was written to the PR: no ready, merge, label or edit.
nowrite() { ! grep -qE '^(pr (ready|merge|edit)|label) ' "$tmp/calls"; }
# before A B: the first call matching A came before the first matching B.
before() { local a b; a=$(grep -n -m1 -- "$1" "$tmp/calls" | cut -d: -f1); b=$(grep -n -m1 -- "$2" "$tmp/calls" | cut -d: -f1); [[ -n $a && -n $b ]] && ((a < b)); }
# after A B: the last call matching A came after the last matching B.
after() { local a b; a=$(grep -n -- "$1" "$tmp/calls" | tail -1 | cut -d: -f1); b=$(grep -n -- "$2" "$tmp/calls" | tail -1 | cut -d: -f1); [[ -n $a && -n $b ]] && ((a > b)); }
# until_called PATTERN, until_there FILE: wait until batch-land made a call matching PATTERN, or FILE is there, however
# long the gate before it takes (60 s at most).
until_called() { local t=$SECONDS; until called "$1" || ((SECONDS - t >= 60)); do sleep 0.05; done; }
until_there() { local t=$SECONDS; until [[ -e $1 ]] || ((SECONDS - t >= 60)); do sleep 0.05; done; }
# waits CMD ARGS: CMD (land or cland), for a scene that ends when the wait does, so has a real one, of 5 s. When the
# gate used it up, the scene is run again with twice the wait, up to 80 s. That answer is taken only when it is true:
# the call took that long, and wrote nothing. Any other is the scene's, and one that still blames the gate fails here.
# Sets wait_s and took, the wait and the seconds of the run that counts.
waits() {
    local t
    wait_s=5
    while :; do
        t=$SECONDS
        BATCH_LAND_WAIT_S=$wait_s "$@"
        took=$((SECONDS - t))
        # The settle, the poll and the clock's whole seconds are 3 s of the wait.
        if ! { gate_ate && nowrite && ((took >= wait_s - 3 && wait_s < 80)); }; then break; fi
        wait_s=$((wait_s * 2))
        : >"$tmp/calls"; rm -f "$tmp/n" "$tmp/last"
    done
    fits() { ! gate_ate; }
    check "the next scene's gate fits in its wait ($wait_s s, took $took)" fits
}
gate_ate() { grep -q 'the gate took most of the wait' "$tmp/out"; }
held_now() { cur=$(cat "$tmp/ov" 2>/dev/null || echo '{}'); jq -e '.isDraft == true and (.autoMergeRequest == null)' <<<"$cur" >/dev/null; }
# says MERGED NEXT CAUSE HELD: the JSON line batch-land printed last holds these, echoes PR 9 and the reviewed sha,
# says done exactly when merged, and its exit is the script's.
says() {
    tail -1 "$tmp/out" | jq -e --argjson m "$1" --arg n "$2" --arg c "$3" --argjson h "$4" --argjson e "$rc" --arg s "$sha" \
        '.merged == $m and .next == $n and .cause == $c and .held == $h and .exit == $e and (.reason | length > 0)
         and .pr == 9 and .reviewed == $s and has("head") and has("base") and ((.next == "done") == (.merged == true))' >/dev/null
}
unlabeled() { called '^pr edit 9 --remove-label batch-landing' && after '^pr edit 9 --remove-label batch-landing' '^pr ready 9'; }

# Settings batch-land refuses before it reads anything.
for bad in "BATCH_LAND=GH" "BATCH_LAND_WAIT_S=8m" "BATCH_LAND_POLL_S=0" "BATCH_LAND_SETTLE_S=abc" "BATCH_LAND_AUTO_S=-1" \
    "BATCH_LAND_WAIT_S=540" "BATCH_LAND_SETTLE_S=60" "BATCH_LAND_CALL_S=0"; do
    scene "$gate"
    env "$bad" "$root/batch-land" 9 $sha >"$tmp/out" 2>&1; rc=$?
    check "$bad: usage, before any call" bash -c "[[ $rc == 2 && ! -s '$tmp/calls' ]] && grep -q '${bad%%=*}' '$tmp/out'"
    check "$bad: and the JSON line" says null stop usage false
done

# Landing, gh mode: merged by its own pinned merge, once the checks settle and GitHub calls it mergeable.
scene "$gate" "$(view OPEN $sha UNKNOWN false SUCCESS false)" "$(view OPEN $sha CLEAN false SUCCESS false)"
land 9 $sha
check "gh: a clean PR at the reviewed head merges" test $rc = 0
check "and says so: merged, done, echoing the PR, both heads and the base" bash -c "tail -1 '$tmp/out' | jq -e '.merged and .next == \"done\" and .cause == \"merged\" and .pr == 9 and .reviewed == \"$sha\" and .head == \"$sha\" and .base == \"main\"' >/dev/null"
check "by its own merge, pinned to the reviewed head, never --auto" bash -c "grep -qx 'pr merge 9 --squash --match-head-commit $sha' '$tmp/calls' && ! grep -q -- '--auto' '$tmp/calls'"
check "only after GitHub called it CLEAN (not UNKNOWN)" test "$(grep -c '^pr merge 9 --squash' "$tmp/calls")" = 1
check "labeled batch-landing just before it was marked ready" before '^pr edit 9 --add-label batch-landing' '^pr ready 9$'
check "and the label off once it merged" unlabeled
check "it read the default branch" called '^repo view'
scene "$(view OPEN $sha BLOCKED false SUCCESS true trunk)" "$(view OPEN $sha CLEAN false SUCCESS false trunk)"
echo trunk >"$tmp/default"
land 9 $sha
check "gh: a PR on a default branch that isn't main lands" bash -c "[[ $rc == 0 ]] && tail -1 '$tmp/out' | jq -e '.base == \"trunk\"' >/dev/null"
# Ready mode: the repository's own auto-merge merges it; batch-land never does.
scene "$gate" "$(view OPEN $sha CLEAN true SUCCESS false)" "$(view MERGED $sha CLEAN true SUCCESS false)"
BATCH_LAND=ready land 9 $sha
check "ready: a clean PR the repository merges is done" test $rc = 0
check "and says: merged, done" says true "done" merged false
check "marked ready, with no merge of its own" bash -c "grep -q '^pr ready 9$' '$tmp/calls' && ! grep -q '^pr merge 9 --squash' '$tmp/calls'"
check "and the label off" unlabeled

# The gate: refusals before anything is written.
scene "$(view MERGED $sha CLEAN false)"
land 9 $sha
check "already merged at the reviewed head: done, nothing written" bash -c "[[ $rc == 0 ]] && ! grep -qE '^(pr (ready|merge|edit)|label) ' '$tmp/calls'"
check "and says: done" says true "done" merged false
scene "$(view MERGED "$other" CLEAN false)"
land 9 $sha
check "already merged at another head is 11, named" bash -c "[[ $rc == 11 ]] && grep -q 'merged at $other, not the reviewed $sha' '$tmp/out'"
check "and says: done, merged unreviewed, its head echoed" bash -c "tail -1 '$tmp/out' | jq -e '.cause == \"merged-unreviewed\" and .head == \"$other\"' >/dev/null"
scene "$(view CLOSED $sha CLEAN false)"
land 9 $sha
check "closed at the start: 9 closed, nothing written" bash -c "[[ $rc == 9 ]] && ! grep -qE '^(pr (ready|merge|edit)|label) ' '$tmp/calls'"
check "and says: stop, closed, nothing to hold" says false stop closed false
check "and its files never read" bash -c "! grep -q '^api ' '$tmp/calls'"
scene "$(view OPEN $sha BLOCKED false SUCCESS true release)"
land 9 $sha
check "a base that isn't the default branch: 9 wrong-base, nothing written" bash -c "[[ $rc == 9 ]] && ! grep -qE '^(pr (ready|merge|edit)|label) ' '$tmp/calls' && grep -q release '$tmp/out'"
check "and says: stop, wrong base, held (the read showed a draft)" says false stop wrong-base true
scene "$gate"; touch "$tmp/norepo"
land 9 $sha
check "a default branch GitHub won't say: 3, nothing written" bash -c "[[ $rc == 3 ]] && ! grep -qE '^(pr (ready|merge|edit)|label) ' '$tmp/calls'"
check "and says: retry, merged false" says false retry pending true
scene "$(view OPEN "$other" BLOCKED false)"
land 9 $sha
check "a head that isn't the reviewed one: 4, nothing written" bash -c "[[ $rc == 4 ]] && ! grep -qE '^(pr (ready|merge|edit)|label) ' '$tmp/calls'"
check "and says: review, held" says false review head-moved true
scene "$(view OPEN "$other" CLEAN false SUCCESS false)"
land 9 $sha
check "the same on a PR already ready: held now, back to a draft" bash -c "[[ $rc == 4 ]] && grep -q '^pr ready 9 --undo' '$tmp/calls' && ! grep -q '^pr ready 9$' '$tmp/calls'"
check "and says: review, held" says false review head-moved true
scene "$(view OPEN $sha BLOCKED false SUCCESS true main CONFLICTING)"
land 9 $sha
check "a conflict at the gate: 6, nothing written" bash -c "[[ $rc == 6 ]] && ! grep -qE '^(pr (ready|merge|edit)|label) ' '$tmp/calls'"
check "and says: merge main" says false merge-main conflict true
scene "$(view OPEN $sha DIRTY false)"
land 9 $sha
check "DIRTY at the gate: 6" test $rc = 6
scene "$(view OPEN $sha BEHIND false)"
land 9 $sha
check "behind at the gate: 7, nothing written" bash -c "[[ $rc == 7 ]] && ! grep -qE '^(pr (ready|merge|edit)|label) ' '$tmp/calls'"
check "and says: merge main, behind" says false merge-main behind true
scene "$(view OPEN $sha BLOCKED false FAILURE)"
land 9 $sha
check "a failed check at the gate: 8, naming it, nothing written" bash -c "[[ $rc == 8 ]] && grep -q 'build' '$tmp/out' && ! grep -qE '^(pr (ready|merge|edit)|label) ' '$tmp/calls'"
check "and says: fix" says false fix check-failed true
for c in STARTUP_FAILURE ACTION_REQUIRED TIMED_OUT CANCELLED; do
    scene "$(view OPEN $sha BLOCKED false $c)"
    land 9 $sha
    check "$c at the gate is a failure: 8" test $rc = 8
done
scene "$(view OPEN $sha BLOCKED false RUNNING)"
land 9 $sha
check "a check still running at the gate: 3, nothing written" bash -c "[[ $rc == 3 ]] && ! grep -qE '^(pr (ready|merge|edit)|label) ' '$tmp/calls'"
check "and says: retry, held" says false retry pending true
for c in SKIPPED NONE '[{"__typename": "CheckRun", "name": "a", "status": "COMPLETED", "conclusion": "SKIPPED"}, {"__typename": "StatusContext", "context": "b", "state": "NEUTRAL"}]'; do
    scene "$(view OPEN $sha BLOCKED false "$c")"
    land 9 $sha
    check "no check passed (${c:0:12}): 9 no-checks, nothing written" bash -c "[[ $rc == 9 ]] && ! grep -qE '^(pr (ready|merge|edit)|label) ' '$tmp/calls'"
    check "and says: stop, no checks" says false stop no-checks true
done
superseded='[{"__typename": "CheckRun", "name": "build", "workflowName": "ci", "status": "COMPLETED", "conclusion": "CANCELLED", "startedAt": "2026-01-01T00:00:00Z"}, {"__typename": "CheckRun", "name": "build", "workflowName": "ci", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-01-01T00:05:00Z"}]'
scene "$(view OPEN $sha BLOCKED false "$superseded")" "$(view OPEN $sha CLEAN false "$superseded" false)"
land 9 $sha
check "a run cancelled and run again, passing: lands" test $rc = 0
regressed='[{"__typename": "CheckRun", "name": "build", "workflowName": "ci", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-01-01T00:00:00Z"}, {"__typename": "CheckRun", "name": "build", "workflowName": "ci", "status": "COMPLETED", "conclusion": "FAILURE", "startedAt": "2026-01-01T00:05:00Z"}]'
scene "$(view OPEN $sha BLOCKED false "$regressed")"
land 9 $sha
check "a run that passed, then failed run again: 8" test $rc = 8
scene "$(view OPEN $sha BLOCKED false '[{"conclusion": "SUCCESS"}, {"conclusion": "FAILURE"}]')"
land 9 $sha
check "nameless checks stand alone: one failed is 8" test $rc = 8

# The owner's paths, in both modes: never marked ready, never merged.
for mode in gh ready; do
    scene "$gate" "$(view OPEN $sha CLEAN false SUCCESS false)"
    files src/a.rs .github/workflows/ci.yml
    BATCH_LAND=$mode land 9 $sha
    check "$mode: the owner's paths: 5, nothing written" bash -c "[[ $rc == 5 ]] && ! grep -qE '^(pr (ready|merge|edit)|label) ' '$tmp/calls'"
    check "$mode: and says: the owner's, held" says false owner owner-paths true
done
# The owner's paths come before the merge state and the checks: such a PR waits on the owner, never merging main first.
scene "$(view OPEN $sha BEHIND false)"
files .github/workflows/ci.yml
land 9 $sha
check "the owner's paths on a PR behind main: 5, not 7" bash -c "[[ $rc == 5 ]] && ! grep -q '^pr ready 9$' '$tmp/calls'"
scene "$(view OPEN $sha BLOCKED false FAILURE)"
files CLAUDE.md
land 9 $sha
check "and on one whose check failed: 5, not 8" test $rc = 5
scene "$(view OPEN "$other" BLOCKED false)"
files CLAUDE.md
land 9 $sha
check "a head that moved is still 4 first: its files aren't the reviewed head's" test $rc = 4
scene "$gate"
# shellcheck disable=SC2046 # one path a word
files $(seq -f 'src/core/f%g.rs' 150) .github/workflows/ci.yml
land 9 $sha
check "the owner's paths past the first hundred files: 5" test $rc = 5
scene "$gate"
# shellcheck disable=SC2046
files $(seq -f 'src/f%g.rs' 39) CLAUDE.md src/z.rs
land 9 $sha
check "an owner file on page 2 of gh's pages: 5, never marked ready" bash -c "[[ $rc == 5 ]] && ! grep -q '^pr ready 9$' '$tmp/calls'"
scene "$gate"
printf '[{"filename": "ci-old.yml", "previous_filename": ".github/workflows/ci.yml"}]' >"$tmp/files"
land 9 $sha
check "a file renamed out of the owner's paths: 5" bash -c "[[ $rc == 5 ]] && ! grep -q '^pr ready 9$' '$tmp/calls'"
scene "$gate"
BATCH_OWNER_PATHS='^(\.github' land 9 $sha
check "an owner pattern grep refuses: 9, naming it, never marked ready" bash -c "[[ $rc == 9 ]] && grep -qF '^(\.github' '$tmp/out' && ! grep -q '^pr ready 9$' '$tmp/calls'"
check "and says: stop, bad pattern" says false stop bad-pattern true
scene "$gate"
jq -nc '[range(3000) | {filename: "src/f\(.).rs"}]' >"$tmp/files"
land 9 $sha
check "3,000 files, where GitHub's list may stop: 9, never marked ready" bash -c "[[ $rc == 9 ]] && grep -q '3000' '$tmp/out' && ! grep -q '^pr ready 9$' '$tmp/calls'"
check "and says: stop, too many files" says false stop too-many-files true
for how in "not json" noapi apicut; do
    scene "$gate"
    # shellcheck disable=SC2046
    files $(seq -f 'src/f%g.rs' 39) CLAUDE.md
    case $how in "not json") echo 'not json' >"$tmp/files" ;; *) touch "$tmp/$how" ;; esac
    land 9 $sha
    check "files that can't be read ($how): 3, nothing written" bash -c "[[ $rc == 3 ]] && ! grep -qE '^(pr (ready|merge|edit)|label) ' '$tmp/calls'"
    check "and says: retry, merged false" says false retry pending true
done
scene FAIL
land 9 $sha
check "a PR that can't be read at all: 3, nothing written" bash -c "[[ $rc == 3 ]] && ! grep -qE '^(pr (ready|merge|edit)|label) ' '$tmp/calls'"
check "and says: retry, merged false, not held" says false retry pending false
scene "$gate"; echo "$other" >"$tmp/movehead"
land 9 $sha
check "a head that moves while the files are read: 4, never marked ready" bash -c "[[ $rc == 4 ]] && ! grep -q '^pr ready 9$' '$tmp/calls'"
check "and says: review" says false review head-moved true
scene "$gate"
BATCH_LAND_WAIT_S=3 BATCH_LAND_SETTLE_S=2 land 9 $sha
check "too little of the wait left to watch it: 3, nothing written" bash -c "[[ $rc == 3 ]] && ! grep -qE '^(pr (ready|merge|edit)|label) ' '$tmp/calls'"
# Auto-merge on before ready: turned off first, or the land stops.
scene "$(view OPEN $sha BLOCKED true)" "$(view OPEN $sha CLEAN false SUCCESS false)"
land 9 $sha
check "gh: auto-merge left on is turned off before ready, then it lands" bash -c "[[ $rc == 0 ]] && grep -q '^pr merge 9 --disable-auto' '$tmp/calls'" &&
    check "the turning off before the ready" before '^pr merge 9 --disable-auto' '^pr ready 9$'
scene "$(view OPEN $sha BLOCKED true)"; touch "$tmp/rearm"
land 9 $sha
check "auto-merge that won't turn off: never marked ready" bash -c "! grep -q '^pr ready 9$' '$tmp/calls'"
check "and says: unheld (auto-merge still on), 10" says false stop unheld false
scene "$gate"; touch "$tmp/nolabel"
land 9 $sha
check "a PR that can't be labeled batch-landing: 9, never marked ready" bash -c "[[ $rc == 9 ]] && ! grep -q '^pr ready 9$' '$tmp/calls'"
check "and says: stop, not ready, held" says false stop not-ready true
scene "$gate"; touch "$tmp/noready"
land 9 $sha
check "a PR that can't be marked ready: 9, held" test $rc = 9
check "and says: stop, not ready" says false stop not-ready true
check "and the label off" called '^pr edit 9 --remove-label batch-landing'

# The wait, in both modes: each way it ends short of a merge holds the PR and takes the label off.
for mode in gh ready; do
    export BATCH_LAND=$mode
    scene "$gate" "$(view OPEN $sha DIRTY true SUCCESS false)"
    land 9 $sha
    check "$mode: a conflict while it waits: 6" test $rc = 6
    check "$mode: and says: merge main, held" says false merge-main conflict true
    check "$mode: back to a draft, auto-merge off, after it was ready" bash -c "grep -q '^pr ready 9 --undo' '$tmp/calls' && grep -q '^pr merge 9 --disable-auto' '$tmp/calls'" && check "$mode: held as the fake sees it" held_now
    check "$mode: and the label off after the hold" unlabeled
    scene "$gate" "$(view OPEN $sha BEHIND true SUCCESS false)"
    land 9 $sha
    check "$mode: behind main: 7" says false merge-main behind true
    scene "$gate" "$(view OPEN $sha UNSTABLE true FAILURE false)"
    land 9 $sha
    check "$mode: a check failed while it waits: 8, never merged" bash -c "[[ $rc == 8 ]] && ! grep -q '^pr merge 9 --squash' '$tmp/calls'"
    check "$mode: and says: fix" says false fix check-failed true
    scene "$gate" "$(view OPEN "$other" CLEAN true SUCCESS false)"
    land 9 $sha
    check "$mode: a head that moves while it waits: 4" says false review head-moved true
    scene "$gate" "$(view OPEN $sha BLOCKED true RUNNING false)"
    waits land 9 $sha
    check "$mode: not merged when the wait ends: 3, held" says false retry pending true
    check "$mode: naming what it waits on" grep -q 'build' "$tmp/out"
    scene "$gate" "$(view OPEN $sha CLEAN true SUCCESS false)" "$(view CLOSED $sha CLEAN false SUCCESS false)"
    [[ $mode == gh ]] && printf '%s\n' "$gate" "$(view CLOSED $sha BLOCKED false SUCCESS false)" >"$tmp/views"
    land 9 $sha
    check "$mode: closed while it waits: 9 closed, not 10" test $rc = 9
    check "$mode: and says: stop, closed, nothing to hold" says false stop closed false
    scene "$gate" "$(view OPEN $sha DIRTY true SUCCESS false)"; touch "$tmp/stuck"
    land 9 $sha
    check "$mode: a PR that can't be held again: 10" says false stop unheld false
    check "$mode: and the batch-landing label stays on" bash -c "! grep -q '^pr edit 9 --remove-label' '$tmp/calls'"
    scene "$gate" "$(view OPEN $sha DIRTY true SUCCESS false)"; touch "$tmp/noauto_off"
    land 9 $sha
    check "$mode: a draft whose auto-merge won't turn off isn't held: 10" says false stop unheld false
    scene "$gate" FAIL
    waits land 9 $sha
    check "$mode: a wait GitHub can't be read in still ends, held" says false retry pending true
    scene "$gate" FAIL; echo FAIL >"$tmp/final"
    waits land 9 $sha
    check "$mode: unreadable to the end, the hold too: 10, merged unknown" says null stop unheld false
    scene "$gate" FAIL "$(view MERGED $sha CLEAN true SUCCESS false)"
    land 9 $sha
    check "$mode: one unreadable poll, then merged: 0" test $rc = 0
    scene "$gate" "$(view MERGED "$other" CLEAN true SUCCESS false)"
    land 9 $sha
    check "$mode: merged while it waits, at another head: 11" says true "done" merged-unreviewed false
    scene "$gate" "$(view OPEN $sha DIRTY true SUCCESS false)"; view MERGED $sha CLEAN true SUCCESS false >"$tmp/final"; touch "$tmp/stuck"
    land 9 $sha
    check "$mode: merged by the time it holds: done, not 10" says true "done" merged false
    scene "$gate" "$(view OPEN $sha DIRTY true SUCCESS false)"; view MERGED "$other" CLEAN true SUCCESS false >"$tmp/final"
    land 9 $sha
    check "$mode: merged at another head by the time it holds: 11" says true "done" merged-unreviewed false
    scene "$gate" "$(view OPEN $sha BLOCKED false SUCCESS false)"
    land 9 $sha
    check "$mode: BLOCKED with its checks passed, twice: 9 blocked" says false stop blocked true
    check "$mode: two reads a poll apart" test "$(grep -c '^pr view 9 --json state,base' "$tmp/calls")" -ge 3
    check "$mode: naming a required review" grep -q 'review' "$tmp/out"
done
export BATCH_LAND=gh
scene "$gate" "$(view OPEN $sha BLOCKED false SUCCESS false)" "$(view OPEN $sha CLEAN false SUCCESS false)"
land 9 $sha
check "gh: BLOCKED once, then CLEAN, lands" test $rc = 0
# Ready mode: auto-merge must come on within BATCH_LAND_AUTO_S.
scene "$gate" "$(view OPEN $sha CLEAN false SUCCESS false)"
BATCH_LAND=ready BATCH_LAND_AUTO_S=1 land 9 $sha
check "ready: auto-merge not on after BATCH_LAND_AUTO_S: 3, naming it" bash -c "[[ $rc == 3 ]] && grep -q 'auto-merge hasn.t come on' '$tmp/out'"
scene "$gate" "$(view OPEN $sha CLEAN true SUCCESS false)" "$(view OPEN $sha CLEAN true SUCCESS false)" "$(view MERGED $sha CLEAN true SUCCESS false)"
BATCH_LAND=ready BATCH_LAND_AUTO_S=1 land 9 $sha
check "ready: auto-merge on, then merged, past BATCH_LAND_AUTO_S: 0" test $rc = 0
scene "$gate" "$(view OPEN $sha CLEAN false RUNNING false)"
BATCH_LAND=ready waits land 9 $sha
check "ready: within BATCH_LAND_AUTO_S, the wait runs out instead: 3, naming the check" bash -c "[[ $rc == 3 ]] && grep -q 'build' '$tmp/out' && ! grep -q 'auto-merge hasn.t' '$tmp/out'"
# gh mode: the merge call.
scene "$gate" "$(view OPEN $sha CLEAN false SUCCESS false)"; touch "$tmp/queue"
waits land 9 $sha
check "gh: a merge GitHub takes but doesn't make (a queue): never reported merged" bash -c "[[ $rc == 3 ]] && tail -1 '$tmp/out' | jq -e '.merged == false' >/dev/null"
check "and asked once" test "$(grep -c '^pr merge 9 --squash' "$tmp/calls")" = 1
scene "$gate" "$(view OPEN $sha CLEAN false RUNNING false)"
waits land 9 $sha
check "gh: CLEAN with a check still running: never merged, 3 when the wait ends" bash -c "[[ $rc == 3 ]] && ! grep -q '^pr merge 9 --squash' '$tmp/calls'"
scene "$gate" "$(view OPEN $sha CLEAN false SUCCESS false)"; touch "$tmp/nomerge"
land 9 $sha
check "gh: a merge GitHub refuses twice: 9 merge-refused, held, with gh's error" bash -c "[[ $rc == 9 ]] && grep -q 'squash is not allowed' '$tmp/out' && [[ \$(grep -c '^pr merge 9 --squash' '$tmp/calls') == 2 ]]"
check "and says: stop, merge refused" says false stop merge-refused true
scene "$gate" "$(view OPEN $sha CLEAN false SUCCESS false)"; echo "$other" >"$tmp/merge_moves"
land 9 $sha
check "gh: a push just before the merge: GitHub refuses it, then 4 head-moved" says false review head-moved true
scene "$gate" "$(view OPEN $sha CLEAN false SUCCESS false)"; echo ".headRefOid = \"$other\"" >"$tmp/on_ready"
land 9 $sha
check "gh: a push just after the ready: 4, never merged" bash -c "[[ $rc == 4 ]] && ! grep -q '^pr merge 9 --squash' '$tmp/calls'"
scene "$gate" "$(view OPEN $sha CLEAN true SUCCESS false)" "$(view OPEN $sha CLEAN false SUCCESS false)"
land 9 $sha
check "gh: auto-merge the repository turns on is turned off, then it lands pinned" bash -c "[[ $rc == 0 ]] && grep -q '^pr merge 9 --disable-auto' '$tmp/calls'"
scene "$gate" "$(view OPEN $sha CLEAN true SUCCESS false)"; touch "$tmp/rearm"
land 9 $sha
check "gh: auto-merge that keeps coming on: never merged by it, and unheld while it stays on" bash -c "[[ $rc == 10 ]] && ! grep -q '^pr merge 9 --squash' '$tmp/calls' && grep -q 'keeps coming on' '$tmp/out'"

# Stopped: before anything is written nothing changes; after, it holds. At once: the call or the poll it was in isn't
# waited out (the fake's slow calls say when one was). How long the hold's own calls take is the machine's affair.
scene "$gate"; touch "$tmp/slowapi"
BATCH_LAND_WAIT_S=30 "$root/batch-land" 9 $sha >"$tmp/out" 2>&1 &
pid=$!
until_called '^api '
kill -TERM $pid; wait $pid; rc=$?
check "killed at the gate: 9 killed at once, nothing written" bash -c "[[ $rc == 9 && ! -e '$tmp/waited_out' ]] && ! grep -qE '^(pr (ready|merge|edit)|label) ' '$tmp/calls'"
check "and says: stop, killed, held (a draft), JSON last" says false stop killed true
for sig in TERM INT HUP; do
    scene "$gate" "$(view OPEN $sha BLOCKED true RUNNING false)"
    # A script's & starts a job with INT ignored, which no trap can undo: start it with INT at its default.
    BATCH_LAND_WAIT_S=30 python3 -c 'import os, signal, sys; signal.signal(signal.SIGINT, signal.SIG_DFL); os.execv(sys.argv[1], sys.argv[1:])' "$root/batch-land" 9 $sha >"$tmp/out" 2>&1 &
    pid=$!
    until_called '^pr ready 9$'
    sleep 0.3; kill -$sig $pid; wait $pid; rc=$?
    check "$sig after the ready: held, 9 killed" bash -c "[[ $rc == 9 ]] && grep -q '^pr ready 9 --undo' '$tmp/calls' && grep -q '^pr merge 9 --disable-auto' '$tmp/calls'"
    check "$sig: and says: stop, killed, held, JSON last" says false stop killed true
done
scene "$gate" "$(view OPEN $sha BLOCKED true RUNNING false)"
BATCH_LAND_WAIT_S=150 BATCH_LAND_POLL_S=100 "$root/batch-land" 9 $sha >"$tmp/out" 2>&1 &
pid=$!
until_called '^pr ready 9$'
sleep 1.5; t0=$SECONDS; kill -TERM $pid; wait $pid; rc=$?; dt=$((SECONDS - t0))
# batch-land gives the hold 50 s: 60 is past that, and short of the poll's 100.
check "TERM during a 100 s poll ends at once" bash -c "[[ $rc == 9 && $dt -le 60 ]]"
scene "$gate" "$(view OPEN $sha CLEAN false SUCCESS false)"; touch "$tmp/slowmerge"
BATCH_LAND_WAIT_S=30 "$root/batch-land" 9 $sha >"$tmp/out" 2>&1 &
pid=$!
until_called '^pr merge 9 --squash'
kill -TERM $pid; wait $pid; rc=$?
check "TERM during the merge call: held at once, 9" bash -c "[[ $rc == 9 && ! -e '$tmp/waited_out' ]] && grep -q '^pr ready 9 --undo' '$tmp/calls'"
# GitHub hangs after the ready: every call is cut off, the hold has its own budget, and it says it couldn't hold.
scene "$gate" "$(view OPEN $sha CLEAN false SUCCESS false)"; touch "$tmp/hang_after_ready"
BATCH_LAND_CALL_S=2 waits land 9 $sha
check "GitHub hanging after the ready: 10, merged unknown, JSON last, in time" test "$took" -le $((wait_s + 40)) && check "and says: stop, unheld" says null stop unheld false

# --hold, --passed.
scene "$(view OPEN $sha CLEAN false SUCCESS false)"
land --hold 9
check "hold: a draft with auto-merge off, the label off" bash -c "[[ $rc == 0 ]] && grep -q '^pr merge 9 --disable-auto' '$tmp/calls' && grep -q '^pr ready 9 --undo' '$tmp/calls' && grep -q '^pr edit 9 --remove-label batch-landing' '$tmp/calls'"
# hj FILTER: the hold's last line is one JSON object FILTER holds true for.
hj() { tail -1 "$tmp/out" | jq -e "$1" >/dev/null; }
check "hold: its last line is JSON: held, open, at the head, on main, no sha given" hj ".pr == 9 and .held == true and .state == \"OPEN\" and .head == \"$sha\" and .base == \"main\" and .reviewed == null"
scene "$(view OPEN $sha CLEAN false SUCCESS false)"; touch "$tmp/stuck"
land --hold 9
check "hold that leaves it ready: 1, don't merge it" bash -c "[[ $rc == 1 ]] && grep -q \"don't merge it\" '$tmp/out'"
check "  and its JSON says not held, though open" hj '.held == false and .state == "OPEN"'
scene "$(view OPEN $sha CLEAN true SUCCESS true)"; touch "$tmp/noauto_off"
land --hold 9
check "hold of a draft whose auto-merge stays on: 1" test $rc = 1
scene "$(view MERGED $sha CLEAN false)"
land --hold 9
check "hold of a merged PR: 0, nothing to hold" bash -c "[[ $rc == 0 ]] && grep -q 'nothing to hold' '$tmp/out'"
check "  and its JSON says merged, at its head" hj ".held == false and .state == \"MERGED\" and .head == \"$sha\""
scene "$(view MERGED "$other" CLEAN false)"
land --hold 9 $sha
check "hold of a PR merged at another head than the reviewed one says so" bash -c "[[ $rc == 0 ]] && grep -q 'not the reviewed $sha' '$tmp/out'"
check "  and its JSON names the merged head and echoes the reviewed one" hj ".state == \"MERGED\" and .head == \"$other\" and .reviewed == \"$sha\""
scene "$(view MERGED "$other" CLEAN false SUCCESS false release)"
land --hold 9 $sha
check "  and the base it merged into" hj '.base == "release"'
scene "$(view CLOSED $sha CLEAN false)"
land --hold 9
check "hold of a closed PR: 0, nothing to hold" bash -c "[[ $rc == 0 ]] && grep -q 'CLOSED: nothing to hold' '$tmp/out'"
check "  and its JSON says closed, not held" hj '.held == false and .state == "CLOSED"'
scene FAIL
land --hold 9
check "hold GitHub can't read: 1" test $rc = 1
check "  and its JSON says nothing of the PR's state" hj '.pr == 9 and .held == false and .state == null and .head == null and .base == null'
scene "$(view OPEN $sha CLEAN false SUCCESS false)"
land --passed 9
check "passed: labeled, a draft" bash -c "[[ $rc == 0 ]] && grep -q '^pr edit 9 --add-label batch-passed' '$tmp/calls' && grep -q '^pr ready 9 --undo' '$tmp/calls'"
scene "$(view OPEN $sha CLEAN false SUCCESS false)"; touch "$tmp/stuck"
land --passed 9
check "passed that can't hold: 1, no label" bash -c "[[ $rc == 1 ]] && ! grep -q '^pr edit 9 --add' '$tmp/calls'"
scene "$(view OPEN $sha CLEAN false SUCCESS false)"; touch "$tmp/noedit"
land --passed 9
check "passed that can't label: 1" test $rc = 1
scene "$(view MERGED $sha CLEAN false)"
land --passed 9
check "passed of a merged PR: 1" test $rc = 1
# BATCH_PASSED_READY=1: labeled, then marked ready, auto-merge off; never with BATCH_LAND=ready.
scene "$(view OPEN $sha CLEAN true SUCCESS false)"
BATCH_PASSED_READY=1 land --passed 9
check "passed, ready too: 0, labeled, then ready" bash -c "[[ $rc == 0 ]] && grep -q 'ready, auto-merge off' '$tmp/out'"
check "  held first (auto-merge off), labeled, then ready" bash -c "jq -e '.isDraft == false and .autoMergeRequest == null' '$tmp/ov' >/dev/null"
check "  the ready after the label" after '^pr ready 9$' '^pr edit 9 --add-label batch-passed'
scene "$(view OPEN $sha CLEAN false SUCCESS false)"; touch "$tmp/noready"
BATCH_PASSED_READY=1 land --passed 9
check "passed, ready too, refused the ready: 1" test $rc = 1
scene "$(view OPEN $sha CLEAN false SUCCESS false)"
BATCH_PASSED_READY=1 BATCH_LAND=ready land --passed 9
check "passed, ready too, with BATCH_LAND=ready: 1, the PR left alone" bash -c "[[ $rc == 1 ]] && ! grep -qE '^pr (ready|edit)' '$tmp/calls'"

# A land that stopped on the owner's paths, then --passed, as the workflow runs them: the PR ends as the setting says.
for ready in 0 1; do
    scene "$(view OPEN $sha CLEAN true SUCCESS false)"; files .github/workflows/ci.yml
    export BATCH_PASSED_READY=$ready
    land 9 $sha; stopped=$rc
    land --passed 9
    unset BATCH_PASSED_READY
    ends() { jq -e --argjson d "$1" '.isDraft == $d and .autoMergeRequest == null' "$tmp/ov" >/dev/null; }
    check "the owner's paths, then passed, BATCH_PASSED_READY=$ready: labeled" bash -c "[[ $stopped == 5 && $rc == 0 ]] && grep -q '^pr edit 9 --add-label batch-passed' '$tmp/calls'"
    check "  ends $( ((ready)) && echo ready || echo a draft), auto-merge off" ends "$( ((ready)) && echo false || echo true)"
    check "  the label still on" test "$(labels)" = batch-passed
done
check "the passed label's description holds for a ready PR and a draft" bash -c "grep '^label create batch-passed ' '$tmp/calls' | grep -q 'only the owner merges it' && ! grep '^label create batch-passed ' '$tmp/calls' | grep -qi 'mark it ready'"

# holds LABELS: --hold exited 0 and left the PR held, with just LABELS on it.
holds() { [[ $rc == 0 && $(labels) == "$1" ]] && held_now; }
# Passed, but the round has no word of it, so it holds the PR: the label comes off, and nothing says it passed.
scene "$(view OPEN $sha CLEAN false SUCCESS false)"; touch "$tmp/noready"
BATCH_PASSED_READY=1 land --passed 9
check "passed, labeled, then refused the ready: 1, the label on" test "$rc/$(labels)" = 1/batch-passed
land --hold 9 $sha
check "  the round's hold leaves it a draft with no batch-passed" holds ""
# Killed so, batch-land leaves its temporary folder behind: made in $tmp, which goes when this test ends (macOS's
# mktemp -d takes no TMPDIR).
# shellcheck disable=SC2329 # batch-land calls it
mktemp() { command mktemp -d "$FIX/left.XXXXXX"; }
export -f mktemp
for ready in 0 1; do
    scene "$(view OPEN $sha CLEAN false SUCCESS false)"; touch "$tmp/dies_labeled"
    BATCH_PASSED_READY=$ready land --passed 9 2>/dev/null
    check "--passed killed once the label is on, BATCH_PASSED_READY=$ready: the label is left" test "$rc/$(labels)" = 137/batch-passed
    land --hold 9 $sha
    check "  the hold after it: a draft with no batch-passed" holds ""
done
unset -f mktemp
scene "$(view OPEN $sha CLEAN false SUCCESS false)"
BATCH_PASSED_READY=1 land --passed 9
land --hold 9 $sha
check "one whose answer was lost, ready: the hold after it, the same" holds ""
scene "$(view OPEN $sha CLEAN false SUCCESS false)"
export BATCH_PASSED_LABEL='passed: owner'
land --passed 9; on=$(labels)
land --hold 9 $sha
unset BATCH_PASSED_LABEL
check "the project's own passed label comes off as well" test "$on/$rc/$(labels)" = 'passed: owner/0/'
# A label the hold can't take off is said, and changes neither its exit nor its JSON, nor what becomes of the other.
scene "$(view OPEN $sha CLEAN false SUCCESS false)"
land --hold 9 $sha; json=$(tail -1 "$tmp/out")
for l in batch-landing batch-passed; do
    scene "$(view OPEN $sha CLEAN false SUCCESS false)"; printf '%s\n' batch-landing batch-passed >"$tmp/labels"; echo $l >"$tmp/label_stays"
    land --hold 9 $sha
    check "hold that can't take $l off: 0, its JSON as ever, the other label off" test "$rc/$(tail -1 "$tmp/out")/$(labels)" = "0/$json/$l"
    check "  and says so" grep -q "^land: #9: the $l label couldn't be taken off" "$tmp/out"
done
# One that passed with a batch-landing label that wouldn't come off: a later round lists it as left landing, and holds it
# with --keep-passed, since it knows nothing against the pass.
scene "$(view OPEN $sha CLEAN false SUCCESS false)"; echo batch-landing >"$tmp/labels"; echo batch-landing >"$tmp/label_stays"
land --passed 9
check "passed, its batch-landing label stuck: 0, both labels on" test "$rc/$(labels)" = 0/batch-landing,batch-passed
rm "$tmp/label_stays"
land --hold 9 --keep-passed
check "  hold --keep-passed: a draft, batch-landing off, batch-passed kept" holds batch-passed
check "  and its JSON is as with no sha" hj ".pr == 9 and .held == true and .state == \"OPEN\" and .head == \"$sha\" and .reviewed == null"
# One it can't turn back into a draft: batch-passed comes off all the same, since the round says not to merge it, and
# batch-landing stays on, since the next round finds a PR still labeled so, and holds it.
# unheld ARG [LABEL]: holds such a PR, both labels on it, with ARG after its number; LABEL can't be taken off.
unheld() {
    scene "$(view OPEN $sha CLEAN false SUCCESS false)"; printf '%s\n' batch-landing batch-passed >"$tmp/labels"
    touch "$tmp/stuck"; echo "${2:-}" >"$tmp/label_stays"
    land --hold 9 "$1"
}
not_held="{\"pr\":9,\"held\":false,\"state\":\"OPEN\",\"head\":\"$sha\",\"base\":\"main\",\"reviewed\":\"$sha\"}"
unheld $sha
check "hold that can't hold it: 1, batch-passed off, batch-landing on" test "$rc/$(labels)" = 1/batch-landing
check "  its last line the JSON, not held" test "$(tail -1 "$tmp/out")" = "$not_held"
unheld $sha batch-passed
check "  a batch-passed that won't come off: 1, the same last line" test "$rc/$(labels)/$(tail -1 "$tmp/out")" = "1/batch-landing,batch-passed/$not_held"
check "  and says so" grep -q "^land: #9: the batch-passed label couldn't be taken off" "$tmp/out"
unheld --keep-passed
check "  --keep-passed: 1, both labels on" test "$rc/$(labels)" = 1/batch-landing,batch-passed
check "  and its JSON is as with no sha" hj ".pr == 9 and .held == false and .state == \"OPEN\" and .head == \"$sha\" and .reviewed == null"

# Usage.
land 9 abc
check "a short sha is usage" test $rc = 2
check "and says: stop, usage, merged unknown, no reviewed sha" bash -c "tail -1 '$tmp/out' | jq -e '.cause == \"usage\" and .merged == null and .reviewed == null and .pr == 9' >/dev/null"
land
check "no arguments are usage, with the JSON line too" bash -c "[[ $rc == 2 ]] && tail -1 '$tmp/out' | jq -e '.cause == \"usage\" and .pr == null' >/dev/null"
land 9 $sha extra
check "an extra argument is usage" test $rc = 2
land --hold x
check "a bad --hold is usage, with no JSON line" bash -c "[[ $rc == 2 ]] && ! grep -q '{' '$tmp/out'"
land --hold 9 abc
check "--hold with a short sha is usage" test $rc = 2
land --hold 9 $sha --keep-passed
check "--hold with a sha and --keep-passed is usage" test $rc = 2
(cd "$tmp" && BATCH_SETTINGS=$tmp/none.env "$root/batch-land" 9 $sha >"$tmp/out" 2>&1); rc=$?
check "no settings to read: 2, and the JSON line" bash -c "[[ $rc == 2 ]] && tail -1 '$tmp/out' | jq -e '.merged == null and .next == \"stop\" and .exit == 2' >/dev/null"

# --owner: read-only, the owner's files and how many, as one JSON line.
scene "$(view OPEN $sha CLEAN false)"
files src/a.rs .github/workflows/ci.yml CLAUDE.md
land --owner 9
check "--owner lists the owner's files on one JSON line, exit 5" bash -c "[[ $rc == 5 ]] && [[ \$(cat '$tmp/out') == '{\"pr\":9,\"count\":2,\"paths\":[\".github/workflows/ci.yml\",\"CLAUDE.md\"]}' ]]"
check "and changes nothing" nowrite
files src/a.rs
land --owner 9
check "--owner with none: exit 0, and says none" bash -c "[[ $rc == 0 && \$(cat '$tmp/out') == '{\"pr\":9,\"count\":0,\"paths\":[]}' ]]"
# shellcheck disable=SC2046
files $(seq -f 'docs/f%g/CLAUDE.md' 53)
land --owner 9
check "--owner past 50 files: the first 50, and the count of all" bash -c "[[ $rc == 5 ]] && jq -e '.count == 53 and (.paths | length) == 50 and .paths[49] == \"docs/f50/CLAUDE.md\"' '$tmp/out' >/dev/null"
printf '[{"filename": "ci-old.yml", "previous_filename": ".github/workflows/ci.yml"}]' >"$tmp/files"
land --owner 9
check "--owner names a renamed file's old name" bash -c "[[ $rc == 5 ]] && jq -e '.paths == [\".github/workflows/ci.yml\"]' '$tmp/out' >/dev/null"
BATCH_OWNER_PATHS='^(\.github' land --owner 9
check "--owner with a pattern grep refuses: 9" test $rc = 9
jq -nc '[range(3000) | {filename: "src/f\(.).rs"}]' >"$tmp/files"
land --owner 9
check "--owner at 3,000 files: 9, not clean" test $rc = 9
echo 'not json' >"$tmp/files"
land --owner 9
check "--owner that can't read the files: 1" test $rc = 1
# shellcheck disable=SC2046
files $(seq -f 'src/f%g.rs' 39) CLAUDE.md src/z.rs
land --owner 9
check "--owner finds an owner file on page 2" bash -c "[[ $rc == 5 ]] && jq -e '.paths == [\"CLAUDE.md\"]' '$tmp/out' >/dev/null"
touch "$tmp/noapi"
land --owner 9
check "--owner whose gh call fails: 1" test $rc = 1
rm -f "$tmp/noapi"; touch "$tmp/apicut"
land --owner 9
check "--owner, page 1 then a failure: 1" test $rc = 1
land --owner x
check "--owner with no PR is usage" test $rc = 2
# The default owner's paths, matched ignoring case: a .claude or .github file or symlink as well as folder, a .claude
# folder at any depth, CLAUDE.md, CLAUDE.local.md and AGENTS.md at any depth, .mcp.json, CODEOWNERS.
scene "$(view OPEN $sha CLEAN false)"
for f in .claude .github .claude/settings.json .Claude/settings.json .CLAUDE/batch.env .GitHub/workflows/x.yml \
    CLAUDE.md claude.md sub/CLAUDE.md a/b/AGENTS.md agents.md CLAUDE.local.md sub/Claude.Local.md .mcp.json sub/.mcp.json \
    CODEOWNERS docs/CODEOWNERS .github/CODEOWNERS pkg/.claude/skills/x/SKILL.md; do
    files src/a.rs "$f"
    land --owner 9
    check "--owner: $f is the owner's" bash -c "[[ $rc == 5 ]] && jq -e --arg f '$f' '.paths == [\$f]' '$tmp/out' >/dev/null"
done
for f in src/claude.rs docs/claude-notes.md .githubx/y my.claude/x src/.github/x.yml AGENTS.md.bak src/CODEOWNERS.rs .mcp.json.example; do
    files src/a.rs "$f"
    land --owner 9
    check "--owner: $f isn't the owner's" test $rc = 0
done
files src/a.rs Migrations/001.sql
BATCH_OWNER_PATHS='^migrations/' land --owner 9
check "--owner: the owner's own pattern ignores case too" test $rc = 5
scene "$gate" "$(view OPEN $sha CLEAN false SUCCESS false)"
files src/a.rs .Claude/settings.json
land 9 $sha
check "a land: a case variant of the owner's paths is 5, never marked ready" bash -c "[[ $rc == 5 ]] && ! grep -q '^pr ready 9$' '$tmp/calls'"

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

# Only a batch's own PR: one from another branch (another's, a fork's) is refused at the gate, held, never readied.
for br in feature/x 9-batch-x 9-batch-2026-01-02-1-extra; do
    scene "$(view OPEN $sha BLOCKED false SUCCESS true main MERGEABLE "$br")"
    land 9 $sha
    check "a PR from $br: not-batch, stop" says false stop not-batch true
    check "  never marked ready" bash -c "! grep -q '^pr ready 9$' '$tmp/calls'"
done
b=12-batch-2026-01-02-1
scene "$(view OPEN $sha BLOCKED false SUCCESS true main MERGEABLE $b)" "$(view OPEN $sha CLEAN false SUCCESS false main MERGEABLE $b)"
land 9 $sha
check "one from another batch's branch is a batch's: it lands" says true "done" merged false
b=9/batch-2026-01-02-1
scene "$(view OPEN $sha BLOCKED false SUCCESS true main MERGEABLE $b)" "$(view OPEN $sha CLEAN false SUCCESS false main MERGEABLE $b)"
BATCH_BRANCH_FORMAT='{lead}/batch-{batch}' land 9 $sha
check "a branch BATCH_BRANCH_FORMAT names lands" says true "done" merged false

# batch-gh runs only gh's repository commands: never one that can show the App's token or run a shell with it.
for c in "auth token" "auth status --show-token" "alias set x !env" "extension exec x" "config get x" "x"; do
    # shellcheck disable=SC2086
    out=$(BATCH_APP_ENV=$tmp/app.env BATCH_GH_REAL=$tmp/bin/gh "$root/batch-gh" $c 2>&1); rc=$?
    check "batch-gh $c: refused, gh never run" test "$rc:${out%%(*}" = "2:batch-gh: gh ${c%% *} isn't one batch-gh runs "
done

# --- BATCH_LAND=command: the project's own merge, run in the background and watched. The stub records its
# environment, runs while $FIX/landhold is there (5 minutes at most), merges the PR when $FIX/landmerge is there, and
# exits $FIX/landexit (0).
cat >"$tmp/landcmd" <<'CMD'
#!/usr/bin/env bash
env | grep -E '^BATCH_LAND_(PR|SHA|BRANCH)=' | sort >"$FIX/landenv"
echo "checking"
for ((i = 0; i < 3000; i++)); do [[ -e $FIX/landhold ]] || break; sleep 0.1; done
if [[ -e $FIX/landmerge ]]; then
    jq -c '.state = "MERGED"' <<<"$(cat "$FIX/ov" 2>/dev/null || echo '{}')" >"$FIX/ov.t" && mv "$FIX/ov.t" "$FIX/ov"
fi
echo "the last line here"
exit "$(cat "$FIX/landexit" 2>/dev/null || echo 0)"
CMD
chmod +x "$tmp/landcmd"
cland() { BATCH_LAND=command BATCH_LAND_CMD=$tmp/landcmd BATCH_LAND_EXITS='7=merge-main 8=fix' land "$@"; }
recorded() { python3 -I "$plugin/lib/landrun.py" state 9 "${1:-$sha}" | jq -r .state; }
# let_end SHA: lets the held command for SHA end, and waits until it has, so it changes nothing in the next scene.
let_end() { local t=$SECONDS; rm -f "$tmp/landhold"; while [[ $(recorded "$1") == running ]] && ((SECONDS - t < 60)); do sleep 0.1; done; }
cscene() { scene "$@"; rm -rf "$tmp/state/land"; }

cscene "$gate"; touch "$tmp/landmerge"
cland 9 $sha
check "command: the gate, ready, then the land command, which merges it: merged" says true "done" merged false
check "  marked ready before the command ran, the label off after" bash -c "grep -q '^pr ready 9$' '$tmp/calls'" && check "  label off" unlabeled
check "  the command saw the PR, the reviewed head and the branch" test "$(cat "$tmp/landenv")" = "$(printf 'BATCH_LAND_BRANCH=9-batch-2026-01-02-1\nBATCH_LAND_PR=9\nBATCH_LAND_SHA=%s' $sha)"
check "  its record set aside" test "$(recorded)" = none

cscene "$gate"; echo 7 >"$tmp/landexit"
cland 9 $sha
check "an exit BATCH_LAND_EXITS names: held, its next the workflow's" says false merge-main command-merge-main true
check "  the reason holds its exit, last line and log" grep -q 'the land command exited 7: the last line here (its log: ' "$tmp/out"
check "  held now" held_now
check "  and set aside, so the next land runs it again" test "$(recorded)" = none
cscene "$gate"; echo 9 >"$tmp/landexit"
cland 9 $sha
check "an exit it doesn't name: command-failed, stop" says false stop command-failed true
cscene "$gate"
cland 9 $sha
check "exit 0 with the PR not merged: command-failed, stop" says false stop command-failed true

# One call that starts the command and answers running: only here (workflow.cjs starts its run before the call).
cscene "$gate"; touch "$tmp/landhold" "$tmp/landmerge"
waits cland 9 $sha
check "a command still running when the wait ends: 12, wait, not held" says false wait running false
check "  its exit 12" test $rc = 12
check "  the label left on" bash -c "! grep -q 'remove-label batch-landing' '$tmp/calls'"
check "  the PR left ready" bash -c "jq -e '.isDraft == false' '$tmp/ov' >/dev/null"
check "  the run recorded, still going" test "$(recorded)" = running
printf '%s\n' "$(view OPEN "$other" BLOCKED false)" >"$tmp/views"; rm -f "$tmp/n"
# Let go while the call watches it, or before on a slow machine: the same answer.
(sleep 2; rm -f "$tmp/landhold") &
letgo=$!
cland 9 $sha
wait $letgo
check "asked again, it skips the gate (the head moved) and watches the same run to its merge" says true "done" merged false
check "  no second ready, no second run" test "$(grep -c '^pr ready 9$' "$tmp/calls")" = 1

cscene "$gate"; touch "$tmp/landhold"
BATCH_LAND=command BATCH_LAND_CMD=$tmp/landcmd "$root/batch-land" 9 $sha >"$tmp/out" 2>&1 &
lp=$!
until_there "$tmp/landenv"; sleep 1; kill -TERM $lp; wait $lp; rc=$?
check "batch-land stopped while the command runs: held, so the command can't merge it" says false stop killed true
check "  the command left running" test "$(recorded)" = running
let_end $sha

# A run for another head still going: busy, nothing started, held.
cscene "$gate"; touch "$tmp/landhold"
mkdir -p "$tmp/state/land/9"
BATCH_LAND=command BATCH_LAND_CMD=$tmp/landcmd BATCH_LAND_PR=9 python3 -I "$plugin/lib/landrun.py" start 9 "$other" x >/dev/null
until_there "$tmp/landenv"
rm -f "$tmp/landenv"
cland 9 $sha
check "a land command still running at another head: pending, held, none started" says false retry pending true
check "  the reason says so" grep -q 'still runs for #9 at another head' "$tmp/out"
check "  no second run" test ! -e "$tmp/landenv"
let_end "$other"

for bad in "BATCH_LAND_CMD=" "BATCH_LAND_EXITS=7=merge" "BATCH_LAND_EXITS=0=fix" "BATCH_LAND_EXITS=7=fix 7=retry"; do
    scene "$gate"
    env BATCH_LAND=command BATCH_LAND_CMD="$tmp/landcmd" "$bad" "$root/batch-land" 9 $sha >"$tmp/out" 2>&1; rc=$?
    check "command with $bad: usage, before any call" bash -c "[[ $rc == 2 && ! -s '$tmp/calls' ]]"
done

echo "test land: $checks checks, $failures failures"
[[ $failures == 0 ]]
