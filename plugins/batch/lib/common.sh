# shellcheck shell=bash
# Sourced, never run. Loads the project's batch settings into the environment, and sets:
#   BATCH_ROOT   the project's main checkout, the same from the integration worktree and every build worktree
#   BATCH_STATE  this project's state folder
#   BATCH_GH     the gh to run: batch-gh, which runs as the batch App when one is set up
#   BATCH_LIB    this folder
#   BATCH_CHECKS_JQ  jq definitions that class a PR's checks (its statusCheckRollup), one rule for batch-land and
#                batch-ci. Of the checks that share a name (a check run's workflow and name, a status's context), only
#                the latest counts, by startedAt, so a run superseded on the same head (cancelled, then run again)
#                doesn't; while any of them hasn't finished, that one counts, so it is pending. Then:
#                checks_failed, the names of those that failed, errored, timed out, were cancelled, failed to start
#                or need an action (STARTUP_FAILURE, ACTION_REQUIRED); checks_pending, whether any hasn't finished, or
#                finished as anything but SUCCESS, NEUTRAL, SKIPPED or one of those failures (STALE: never taken for
#                a pass); checks_waiting, those pending checks' names; checks_passed, whether at least one finished as
#                SUCCESS. A pass is checks_passed with none failed or pending: a SKIPPED or NEUTRAL check is no pass
#                on its own, so CI that skips a draft's real checks never passes on what it skipped.
# batch_land_problems prints the land settings' problems, one a line, none when they are sound: BATCH_LAND is gh,
# ready or command, command with BATCH_LAND_CMD set; BATCH_LAND_EXITS is `N=next` words (N 1 to 255, next retry, fix,
# merge-main, review or owner), space-separated, each N once; BATCH_LAND_WAIT_S, _POLL_S, _SETTLE_S and _AUTO_S are whole seconds above 0, _CALL_S 1 to 60; the settle is shorter than the
# wait; and the settle plus the wait leave 60 s of the 600 s Bash call the workflow runs batch-land in, for the hold.
# batch-land refuses to run with any; batch-settings reports them.
# batch_gate_problems likewise for the gate's waits (batch-gate --into): BATCH_GATE_WAIT_S and BATCH_GATE_POLL_S are whole
# seconds above 0, and the wait at most 540, so the call ends inside the 600 s Bash call the workflow runs it in.
# lib/common.py's gate_problems is the same rule.
# The settings file is .claude/batch.env in BATCH_ROOT (BATCH_SETTINGS names another), as plain BATCH_KEY=value lines
# (a line for any other name is skipped; a trailing CR dropped; ~ and $HOME expanded). One rule, as lib/common.py's: a
# setting is the environment variable of its name when set and non-empty, else the file's first line for it when
# non-empty, else its default. The one exception: BATCH_OTLP_URL set and empty in the environment turns telemetry off. See the plugin's README, Settings.
# batch_payload B64 SUM prints the text a base64 argument carries once it matches its --sum (lib/common.py, payload):
# exit 65 when the sum is missing or doesn't match, 2 when B64 isn't base64.
# Nothing here fails a hook that sources it, beyond the return below.
#
# Returns 1, after one line on stderr, when the current folder is in no git repository or the project has no settings
# file: a caller under set -e stops there.
# The owner's paths by default, matched case-insensitively (grep -Ei: on a case-folding filesystem .Claude/ is .claude/):
# a .claude folder at any depth, or a file or symlink of that name; .github at the root, likewise; and at any depth
# .mcp.json, CLAUDE.md, CLAUDE.local.md and AGENTS.md; CODEOWNERS at the root or in docs/ (.github/'s is .github's).
BATCH_OWNER_PATHS_DEFAULT='^((.*/)?\.claude(/|$)|\.github(/|$)|(.*/)?\.mcp\.json$|(.*/)?(CLAUDE|CLAUDE\.local|AGENTS)\.md$|(docs/)?CODEOWNERS$)'
# shellcheck disable=SC2034 # read by the scripts that source this
BATCH_CHECKS_JQ='def check_state: (.conclusion // .state // "") | ascii_upcase;
def check_done: ((.status // "COMPLETED") | ascii_upcase) == "COMPLETED";
def check_name: .name // .context // "";
def check_key: if has("context") then "status:\(.context)" else "run:\(.workflowName // "")/\(.name)" end;
def check_failure: IN("FAILURE", "ERROR", "CANCELLED", "TIMED_OUT", "STARTUP_FAILURE", "ACTION_REQUIRED");
def checks_latest: [.statusCheckRollup[]?] | map(select(check_name == "")) + (map(select(check_name != "")) | group_by(check_key)
    | map(if any(.[]; check_done | not) then map(select(check_done | not))[0] else sort_by(.startedAt // "") | last end));
def checks_failed: [checks_latest[] | select(check_state | check_failure) | (check_name | if . == "" then "a check" else . end)];
def checks_pending: any(checks_latest[]; (check_done | not) or (check_state | (check_failure or IN("SUCCESS", "NEUTRAL", "SKIPPED")) | not));
def checks_waiting: [checks_latest[] | select((check_done | not) or (check_state | (check_failure or IN("SUCCESS", "NEUTRAL", "SKIPPED")) | not)) | (check_name | if . == "" then "a check" else . end)];
def checks_passed: any(checks_latest[]; check_done and check_state == "SUCCESS");
'
batch_land_problems() {
    local k v ok=1
    [[ $BATCH_LAND == gh || $BATCH_LAND == ready || $BATCH_LAND == command ]] || echo "BATCH_LAND ($BATCH_LAND) is none of gh, ready and command"
    [[ $BATCH_LAND != command || -n ${BATCH_LAND_CMD:-} ]] || echo "BATCH_LAND is command, but BATCH_LAND_CMD is unset: set it to the command that merges a PR"
    [[ ${BATCH_PASSED_READY:-0} == [01] ]] || echo "BATCH_PASSED_READY (${BATCH_PASSED_READY}) is neither 0 nor 1"
    [[ ${BATCH_PASSED_READY:-0} != 1 || $BATCH_LAND != ready ]] ||
        echo "BATCH_PASSED_READY is 1 with BATCH_LAND ready: the repository's auto-merge would merge a PR that waits on the owner"
    local w seen=' '
    for w in ${BATCH_LAND_EXITS:-}; do
        if [[ $w =~ ^([1-9][0-9]{0,2})=(retry|fix|merge-main|review|owner)$ ]] && ((BASH_REMATCH[1] <= 255)) && [[ $seen != *" ${BASH_REMATCH[1]} "* ]]; then
            seen+="${BASH_REMATCH[1]} "
        else
            echo "BATCH_LAND_EXITS ($BATCH_LAND_EXITS) isn't N=next words (N 1 to 255, each once; next retry, fix, merge-main, review or owner): $w"
            break
        fi
    done
    for k in BATCH_LAND_WAIT_S BATCH_LAND_POLL_S BATCH_LAND_SETTLE_S BATCH_LAND_AUTO_S; do
        v=${!k}
        [[ $v =~ ^[1-9][0-9]{0,4}$ ]] || { echo "$k ($v) isn't a whole number of seconds above 0"; ok=0; }
    done
    [[ $BATCH_LAND_CALL_S =~ ^[1-9][0-9]?$ ]] && ((BATCH_LAND_CALL_S <= 60)) ||
        echo "BATCH_LAND_CALL_S ($BATCH_LAND_CALL_S) isn't a whole number of seconds from 1 to 60"
    ((ok)) || return 0
    ((BATCH_LAND_SETTLE_S < BATCH_LAND_WAIT_S)) ||
        echo "BATCH_LAND_SETTLE_S ($BATCH_LAND_SETTLE_S) isn't shorter than BATCH_LAND_WAIT_S ($BATCH_LAND_WAIT_S)"
    ((BATCH_LAND_SETTLE_S + BATCH_LAND_WAIT_S <= 540)) ||
        echo "BATCH_LAND_WAIT_S ($BATCH_LAND_WAIT_S) plus BATCH_LAND_SETTLE_S ($BATCH_LAND_SETTLE_S) is over 540: batch-land needs 60 s of its 600 s Bash call to hold the PR"
    return 0
}
batch_gate_problems() {
    local k v
    for k in BATCH_GATE_WAIT_S BATCH_GATE_POLL_S; do
        v=${!k}
        [[ $v =~ ^[1-9][0-9]{0,4}$ ]] || echo "$k ($v) isn't a whole number of seconds above 0"
    done
    [[ $BATCH_GATE_WAIT_S =~ ^[1-9][0-9]{0,4}$ ]] && ((BATCH_GATE_WAIT_S > 540)) &&
        echo "BATCH_GATE_WAIT_S ($BATCH_GATE_WAIT_S) is over 540: one batch-gate call has to end inside the workflow's 600 s Bash call"
    return 0
}
# batch_claim DIR: make DIR, failing when it exists, even when another process makes it at the same moment: the
# mkdir(2) call itself. A claim or a lock never uses the mkdir command for this: uutils' (Ubuntu 26.04's coreutils)
# reports success to more than one of several processes making the same folder at once.
batch_claim() { python3 -I -c 'import os, sys; os.mkdir(sys.argv[1])' "$1" 2>/dev/null; }
batch_payload() { python3 -I "$BATCH_LIB/common.py" payload "$1" "${2-}"; }
BATCH_LIB=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
export BATCH_LIB
_batch_common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || {
    echo "batch: $(pwd) is in no git repository" >&2
    return 1
}
BATCH_ROOT=${BATCH_ROOT:-$(dirname "$_batch_common")}
export BATCH_ROOT
_batch_file=${BATCH_SETTINGS:-$BATCH_ROOT/.claude/batch.env}
[[ -f $_batch_file ]] || {
    echo "batch: no settings file $_batch_file (the batch plugin's README, Settings)" >&2
    unset _batch_common _batch_file
    return 1
}
_batch_seen=' '
while IFS= read -r _batch_line || [[ -n $_batch_line ]]; do
    _batch_line=${_batch_line%$'\r'}
    # Only the plugin's own settings: a line for any other name (PATH, GH_TOKEN, …) is skipped, never exported.
    [[ $_batch_line =~ ^(BATCH_[A-Z0-9_]*)=(.*)$ ]] || continue
    _batch_k=${BASH_REMATCH[1]} _batch_v=${BASH_REMATCH[2]}
    # The first line for a key counts.
    [[ $_batch_seen == *" $_batch_k "* ]] && continue
    _batch_seen+="$_batch_k "
    [[ -n ${!_batch_k:-} || ($_batch_k == BATCH_OTLP_URL && -n ${BATCH_OTLP_URL+x}) || -z $_batch_v ]] && continue
    _batch_v=${_batch_v//\$HOME/$HOME}
    [[ $_batch_v == "~"* ]] && _batch_v=$HOME${_batch_v:1}
    export "$_batch_k=$_batch_v"
done <"$_batch_file"
export BATCH_PROJECT=${BATCH_PROJECT:-$(basename "$BATCH_ROOT")}
export BATCH_STATE=${BATCH_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/batch/$BATCH_PROJECT}
export BATCH_GH=${BATCH_GH:-$BATCH_LIB/../bin/batch-gh}
# The defaults that need one place: the workflow's own guardrails are the owner's, and a clean batch lands through gh.
export BATCH_OWNER_PATHS=${BATCH_OWNER_PATHS:-$BATCH_OWNER_PATHS_DEFAULT}
export BATCH_LAND=${BATCH_LAND:-gh}
export BATCH_LAND_WAIT_S=${BATCH_LAND_WAIT_S:-480} BATCH_LAND_POLL_S=${BATCH_LAND_POLL_S:-15}
export BATCH_LAND_SETTLE_S=${BATCH_LAND_SETTLE_S:-20} BATCH_LAND_AUTO_S=${BATCH_LAND_AUTO_S:-90} BATCH_LAND_CALL_S=${BATCH_LAND_CALL_S:-30}
export BATCH_GATE_WAIT_S=${BATCH_GATE_WAIT_S:-480} BATCH_GATE_POLL_S=${BATCH_GATE_POLL_S:-15}
export BATCH_WORKTREES=${BATCH_WORKTREES:-$(dirname "$BATCH_ROOT")/$BATCH_PROJECT-worktrees}
unset _batch_common _batch_file _batch_line _batch_k _batch_v _batch_seen
