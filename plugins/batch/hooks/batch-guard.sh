#!/usr/bin/env bash
# PreToolUse (Bash) for the batch workflow's role agents (the runbook): it refuses the commands a role's steps never
# need, so a step can't drift into another's work. It reads the command's text, not its shell parse: a narrow net, not
# a sandbox. The plugin runs it for every Bash call; it acts only inside the batch plugin's own agents, whose
# agent_type is batch:batch-<role>, and passes everything else at once.
#
#   batch-guard.sh < hook input JSON
#
#   builder  no gate (the Gate step's), nothing BATCH_BUILDER_DENY matches (such as a whole-workspace test run); no
#            push of a leaf branch; no PR or merge
#   gater    no push of a leaf branch; no PR or merge
#   reader   no commit, push, merge, rebase, reset, worktree or branch change; no PR create, merge, edit or close
#   runner   no build, test or package command (cargo, npm, npx, pnpm, yarn, docker, make)
#   all      never a forced worktree removal, or a leaf or unfinished branch deleted by hand (batch-leaf does both
#            without losing work); never the panel's server or state, which take the owner's answers (batch-panel's
#            up, ask, decided, answered and round are fine); never gh pr merge or gh pr ready, and never batch-land
#            outside the runner (the Land step: only it marks a PR ready, which merges it); never a bare gh: batch-gh
#            runs as the batch App when one is set up
#
# Exits 2 with the reason on stderr to refuse, 0 otherwise. Input it can't read, and any other agent, pass.
set -uo pipefail
input=$(cat)
role=$(jq -r '.agent_type // empty' <<<"$input" 2>/dev/null) || exit 0
case $role in
batch:batch-builder | batch:batch-gater | batch:batch-reader | batch:batch-runner) role=${role#batch:batch-} ;;
*) exit 0 ;;
esac
cmd=$(jq -r '.tool_input.command // empty' <<<"$input" 2>/dev/null) || exit 0
[[ -n $cmd ]] || exit 0
cwd=$(jq -r '.cwd // empty' <<<"$input" 2>/dev/null)
[[ -z $cwd ]] || cd "$cwd" 2>/dev/null || true
# The project's settings, for the panel's port and the builder's limits; none is no limit beyond the defaults.
# shellcheck source=../lib/common.sh
. "$(cd "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/../lib" && pwd)/common.sh" 2>/dev/null

refuse() { echo "batch-guard ($role): $1 (batch-runbook)" >&2; exit 2; }
has() { grep -Eq -- "$1" <<<"$cmd"; }

leaf_push='git[[:space:]]+push[^;&|]*leaf-'
pr_or_merge='(gh|batch-gh)[[:space:]]+pr[[:space:]]+(create|merge|ready)'
case $role in
builder)
    has '(^|[;&|[:space:]/])batch-gate([[:space:]]|$)' && refuse "the gate runs once, in the Gate step"
    [[ -n ${BATCH_BUILDER_DENY:-} ]] && has "$BATCH_BUILDER_DENY" && refuse "the Build step runs only new or directly affected tests; the full suite is the Gate step's"
    has "$leaf_push" && refuse "a leaf branch stays local"
    has "$pr_or_merge" && refuse "the PR and the merge are the runner's"
    ;;
gater)
    has "$leaf_push" && refuse "a leaf branch stays local"
    has "$pr_or_merge" && refuse "the PR and the merge are the runner's"
    ;;
reader)
    has 'git[[:space:]]+(-C[[:space:]]+[^[:space:]]+[[:space:]]+)?(commit|push|merge|rebase|reset|cherry-pick|revert|stash|worktree[[:space:]]+(add|remove)|branch[[:space:]]+-[dDmM]|checkout[[:space:]]+-[bB]|switch[[:space:]]+-[cC])' &&
        refuse "read-only steps change no branch or worktree"
    has '(^|[;&|[:space:]/])(batch-)?gh[[:space:]]+pr[[:space:]]+(create|merge|edit|close|ready)' && refuse "read-only steps open, change or merge no PR"
    ;;
runner)
    has '(^|[;&|[:space:]])(cargo|pnpm|npm|npx|yarn|docker|make)[[:space:]]' && refuse "mechanical steps build and test nothing"
    ;;
esac
has '(^|[;&|(`$[:space:]])gh[[:space:]]' && refuse "run GitHub's CLI as batch-gh, which runs as the batch App when one is set up"
has 'git[^;&|]*worktree[[:space:]]+remove[^;&|]*[[:space:]](--force|-f+)([[:space:]]|$)' && refuse "a forced removal loses uncommitted work: batch-leaf clears a leaf"
has 'git[^;&|]*branch[[:space:]][^;&|]*(-[dD]|--delete)[^;&|]*(leaf|unfinished)-' && refuse "batch-leaf clears a leaf; an unfinished branch is the owner's to delete"
has 'batch-leaf[[:space:]]+drop' && refuse "an unfinished branch is the owner's to delete"
has "(127\\.0\\.0\\.1|localhost):${BATCH_PANEL_PORT:-8790}|panel\\.json|batch-panel[[:space:]]+serve" && refuse "the panel takes only the owner's answers"
has '(^|[;&|[:space:]/])(batch-)?gh[[:space:]]+pr[[:space:]]+(merge|ready)' && refuse "a batch PR is marked ready and merged only by batch-land, in the Land step"
[[ $role == runner ]] || { has 'batch-land' && refuse "only the Land step lands"; }
exit 0
