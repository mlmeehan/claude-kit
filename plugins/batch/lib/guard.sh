# shellcheck shell=bash
# Sourced by the guards, hooks/batch-guard.sh (Bash, WebFetch) and hooks/batch-files.sh (Edit, Write, MultiEdit,
# NotebookEdit), never run. batch_guard_role reads the hook input in $input and sets:
#   role   builder, gater, reader, runner or command: one of the plugin's five agents (agent_type batch:batch-<role>);
#          agent: any other subagent (an agent_type that isn't one of the five) in a session where one of the five is
#          running, such as one a builder started with its Agent tool, which the guards hold to the rules every batch
#          role keeps. Empty for everything else, which the guards pass at once: the owner's own thread (no
#          agent_id, even with --agent's agent_type) always, and every subagent of a session running no batch step.
# A batch step is running in a session from its first guarded tool call (the guards mark it, by session and agent id)
# until its SubagentStop (batch-guard.sh stop unmarks it); a mark older than 12 hours is a
# dead session's and counts for nothing. The marks are files under $XDG_STATE_HOME/batch/sessions (no project
# settings needed): the ids come from the hook input, which Claude Code gives a subagent's calls with its parent
# session's session_id.
# Nothing here fails: input it can't read leaves role empty.
# shellcheck disable=SC2034,SC2154 # sets role for the caller, and reads the caller's input
batch_sessions=${XDG_STATE_HOME:-$HOME/.local/state}/batch/sessions
batch_guard_role() {
    local t sid aid
    role=''
    # A separator that isn't whitespace, so an empty field stays one.
    IFS=$'\x1f' read -r t sid aid < <(jq -r '[.agent_type // "", .session_id // "", .agent_id // ""] | map(tostring) | join("\u001f")' <<<"$input" 2>/dev/null)
    case ${t:-} in
    '') return 0 ;;
    batch:batch-builder | batch:batch-gater | batch:batch-reader | batch:batch-runner | batch:batch-command)
        role=${t#batch:batch-}
        batch_mark "${sid:-}" "${aid:-}"
        ;;
    # A subagent (it has an agent_id; a --agent session's own thread has an agent_type but none).
    *) [[ -z ${aid:-} ]] || ! batch_active "${sid:-}" || role=agent ;;
    esac
    return 0
}
# batch_mark SESSION AGENT: a batch agent is running in SESSION.
batch_mark() {
    [[ $1 =~ ^[A-Za-z0-9_-]+$ && $2 =~ ^[A-Za-z0-9_-]+$ ]] || return 0
    mkdir -p "$batch_sessions/$1" 2>/dev/null && touch "$batch_sessions/$1/$2" 2>/dev/null
    return 0
}
# batch_unmark SESSION AGENT: it stopped.
batch_unmark() {
    [[ $1 =~ ^[A-Za-z0-9_-]+$ && $2 =~ ^[A-Za-z0-9_-]+$ ]] || return 0
    rm -f "$batch_sessions/$1/$2" 2>/dev/null
    rmdir "$batch_sessions/$1" 2>/dev/null
    return 0
}
# batch_active SESSION: a batch agent is running in it.
batch_active() {
    [[ $1 =~ ^[A-Za-z0-9_-]+$ && -d $batch_sessions/$1 ]] || return 1
    [[ -n $(find "$batch_sessions/$1" -type f -mmin -720 2>/dev/null | head -1) ]]
}
