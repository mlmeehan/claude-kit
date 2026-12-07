# shellcheck shell=bash
# Sourced, never run. Loads the project's batch settings into the environment, and sets:
#   BATCH_ROOT   the project's main checkout, the same from the integration worktree and every build worktree
#   BATCH_STATE  this project's state folder
#   BATCH_GH     the gh to run: batch-gh, which runs as the batch App when one is set up
#   BATCH_LIB    this folder
# The settings file is .claude/batch.env in BATCH_ROOT (BATCH_SETTINGS names another), as plain KEY=value lines;
# ~ and $HOME are expanded, and an environment variable of the same name wins over each line. See the plugin's README,
# Settings.
#
# Returns 1, after one line on stderr, when the current folder is in no git repository or the project has no settings
# file: a caller under set -e stops there.
BATCH_OWNER_PATHS_DEFAULT='^(\.claude/|\.github/|CLAUDE\.md$|AGENTS\.md$)'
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
while IFS= read -r _batch_line || [[ -n $_batch_line ]]; do
    [[ $_batch_line =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
    _batch_k=${BASH_REMATCH[1]} _batch_v=${BASH_REMATCH[2]}
    [[ -n ${!_batch_k+x} ]] && continue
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
export BATCH_WORKTREES=${BATCH_WORKTREES:-$(dirname "$BATCH_ROOT")/$BATCH_PROJECT-worktrees}
unset _batch_common _batch_file _batch_line _batch_k _batch_v
