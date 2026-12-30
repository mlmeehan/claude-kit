#!/usr/bin/env bash
# PreToolUse (Bash, WebFetch) for the batch workflow's role agents (the runbook): it refuses the commands a role's steps
# never need, so a step can't drift into another's work. It reads the command's text, not its shell parse: it catches an
# honest mistake or a steered step's plain attempt, not a determined agent (a script it writes, a variable expanded
# where it can't see it). The real barrier against a wrong merge is GitHub's: a ruleset on the default branch and
# agent credentials that can't merge or push to it (the plugin's README, Safety). The plugin runs it for every Bash
# call, for every Agent call so it can mark a running step, and for every WebFetch call, whose url it reads, and nothing
# else, to refuse the panel's two addresses. It acts only inside the batch plugin's own agents, whose agent_type is
# batch:batch-<role>, and in any other subagent of a session one of them is running in (role agent: lib/guard.sh), and
# passes everything else at once: the owner's own thread always.
#
#   batch-guard.sh < hook input JSON          PreToolUse
#   batch-guard.sh stop < hook input JSON     SubagentStop of a batch agent: its step no longer runs (lib/guard.sh)
#
#   builder  no gate (the Gate step's), nothing BATCH_BUILDER_DENY matches (such as a whole-workspace test run); no
#            push of a leaf branch; no PR or merge
#   gater    no push of a leaf branch; no PR or merge
#   reader   no commit, push, merge, rebase, reset, worktree or branch change; no PR create, merge, edit or close
#   runner   no build, test or package command (cargo, npm, npx, pnpm, yarn, docker, make)
#   command  an allow-list: exactly one plain command, one of the plugin's that the workflow's command steps run
#            (batch-id, batch-settings, batch-jev, batch-panel, batch-scope, batch-leaf, batch-split, batch-branch,
#            batch-capacity, batch-merge, batch-ledger, batch-main, batch-ci, batch-pr, batch-land, batch-parents, batch-runbook,
#            batch-slices) or batch-gate --into (the Gate step's run in the branch's worktree; a bare batch-gate would gate
#            the folder the step runs in); never batch-gh (GitHub is the scripts' to read: batch-land --hold reads the PR
#            after a hold); no newline, ;, &, |, $, backquote or redirection. The rules below hold for it too
#   agent    another subagent in a session running a batch step (one a builder started): the rules below, but for the
#            bare gh
#   scripts  that change a branch, a worktree or the issues, only by the roles whose steps run them: batch-branch,
#            batch-ledger and batch-split the command role's; batch-merge (it pushes the integration branch) the
#            command role's and the builder's; batch-main (it pushes the integration branch) the command role's and the
#            gater's
#   all      never a forced worktree removal, or a leaf or unfinished branch deleted by hand (batch-leaf does both
#            without losing work); never the panel's server (its port on this computer, the host BATCH_PANEL_URL names in
#            any letter case and on any port, or that setting expanded or read in code) or state, which take the
#            owner's answers, or a gate record (batch-gate --into writes them; its log is fine to read) (batch-panel's
#            up, ask, decided, answered and round are fine); never gh pr merge or gh pr ready (gh pr -R <repo> merge
#            too), and never batch-land outside the command role (the Land steps: only batch-land marks a PR ready and
#            merges it); never gh pr edit --base (-B), which retargets a PR; never a push to the default branch
#            (main, master, or what origin/HEAD names: as a refspec's target, HEAD:main, :refs/heads/main, --all,
#            --mirror, or a bare git push from it); never a bare gh: batch-gh runs as the batch App when one is set up;
#            never a batch setting set inline where a command starts (BATCH_X=…, env … BATCH_X=…, export BATCH_X,
#            BATCH_SETTINGS=…), so no step overrides the owner's settings; never a write into a .claude folder or
#            batch.env by redirection, tee, cp, mv, ln, rm, touch, install, rsync, truncate, chmod, mkdir, sed -i or
#            perl -i (the settings, and Claude Code's own; batch-files.sh guards the Edit and Write tools); never the
#            merge, the ready, auto-merge, a retarget or a ref write through gh api (pulls/<n>/merge, a PUT on pulls,
#            a base= field, merges, git/refs written, mergePullRequest, markPullRequestReadyForReview,
#            enablePullRequestAutoMerge, enqueuePullRequest, mergeBranch, updateRef, updateRefs,
#            createCommitOnBranch); never the App's token (batch-app but --check, app_token, its cache app-token.json);
#            never the round records' bucket (batch-bucket, BATCH_S3_KEY_CMD) nor the retro that reads it (batch-retro);
#            and but for the command role (which takes no $ at all): never a command name built from an expansion
#            ($b, ${b}nd, a$b; $HOME/bin/x is fine), eval, or a pipe into a shell
#
# Every rule matches the command as written and as normalised: quotes and backslashes taken out (a backslash-newline
# joined first) and runs of spaces and tabs made one, so batch-gh "pr" merge, pr 'ready' or b\atch-land read as what
# the shell runs. The normalised text only adds refusals; the command role's allow-list reads the text as written.
# "As written" leaves out what is only text, never run (lib/guard_views.py): a heredoc's body, unless an interpreter
# (bash, python, …) reads it, and the quoted text after -m, --title, --body and the like, unless it holds a command
# substitution. A PR body or a merge subject that names .claude, batch-land or cargo is no command.
#
# The workflow passes issue text by reference or as one base64 argument (batch-panel --b64, batch-jev --state-b64).
# A reader's own decision JSON stays subject to the ordinary checks. Standard base64
# has no space, hyphen, dot, colon, underscore or $, which every pattern here needs. The guard never decodes it. The
# --sum <bytes>:<crc32> after it is digits, a colon and hex: no word a pattern here matches.
#
# Exits 2 with the reason on stderr to refuse, 0 otherwise. Input it can't read, and any other agent, pass.
set -uo pipefail
input=$(cat)
here=$(cd "$(dirname "$(realpath "${BASH_SOURCE[0]}")")" && pwd)
# shellcheck source=../lib/guard.sh
. "$here/../lib/guard.sh" 2>/dev/null || exit 0
if [[ ${1:-} == stop ]]; then
    IFS=$'\t' read -r sid aid < <(jq -r '[.session_id // "", .agent_id // ""] | @tsv' <<<"$input" 2>/dev/null)
    batch_unmark "${sid:-}" "${aid:-}"
    exit 0
fi
batch_guard_role
[[ -n $role ]] || exit 0
# What the rules read: the command, or for WebFetch the url.
reads='command'
[[ $(jq -r '.tool_name // empty' <<<"$input" 2>/dev/null) != WebFetch ]] || reads=url
cmd=$(jq -r --arg k "$reads" '.tool_input[$k] // empty' <<<"$input" 2>/dev/null) || exit 0
[[ -n $cmd ]] || exit 0
cwd=$(jq -r '.cwd // empty' <<<"$input" 2>/dev/null)
[[ -z $cwd ]] || cd "$cwd" 2>/dev/null || true
# The project's settings, for the panel's addresses and the builder's limits; none is no limit beyond the defaults.
# shellcheck source=../lib/common.sh
. "$here/../lib/common.sh" 2>/dev/null

refuse() { echo "batch-guard ($role): $1 (batch-runbook)" >&2; exit 2; }
# The views the rules read (lib/guard_views.py, one linear pass): text, the command with what is only text out (a
# heredoc's body but an interpreter's, a commit's or PR's message); norm, text as the shell reads its words (quotes and
# backslashes out, spaces one); shell, text split as the shell splits commands (quoted ; & | ( ) as text). Without
# python3, every view is the command as written: more refusals, never fewer.
text=$cmd norm=$cmd shell=$cmd
{ IFS= read -r -d '' t1 && IFS= read -r -d '' t2 && IFS= read -r -d '' t3 && text=$t1 norm=$t2 shell=$t3; } < <(
    python3 -I "$here/../lib/guard_views.py" <<<"$cmd" 2>/dev/null)
has() { grep -Eq -- "$1" <<<"$text" || grep -Eq -- "$1" <<<"$norm"; }
hasi() { grep -Eqi -- "$1" <<<"$text" || grep -Eqi -- "$1" <<<"$norm"; }
# Whether it names the panel's address: its port on this computer, or the host BATCH_PANEL_URL names, on any port. The
# host is taken from the value here, not by lib/common.py's panel_address: one the panel can't use still keeps its host
# refused, and it needs no settings file. A value with no dotted name in it, or an IP address, adds no rule.
names_panel() {
    hasi "(127\\.0\\.0\\.1|localhost):${BATCH_PANEL_PORT:-8790}" && return 0
    local far=${BATCH_PANEL_URL:-}
    far=${far#*://} far=${far%%[/?#]*} far=${far##*@} far=${far%%:*}
    [[ $far =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z0-9-]*[A-Za-z][A-Za-z0-9-]*$ ]] &&
        hasi "(^|[^[:alnum:]_-])${far//./\\.}([^[:alnum:]_-]|\$)"
}
panel_refusal="the panel takes only the owner's answers"
names_panel && refuse "$panel_refusal"
[[ $reads == command ]] || exit 0

leaf_push='git[[:space:]]+push[^;&|]*leaf-'
# gh pr <sub>, with -R/--repo before the subcommand too.
ghpr='(^|[^[:alnum:]_-])(batch-)?gh[[:space:]]+pr([[:space:]]+(-R|--repo)([[:space:]]+|=)?[^[:space:]]+)*[[:space:]]+'
pr_or_merge="${ghpr}(create|merge|ready)([[:space:]]|\$)"
case $role in
builder)
    has '(^|[;&|[:space:]/])batch-gate([[:space:]]|$)' && refuse "the gate runs once, in the Gate step"
    [[ -n ${BATCH_BUILDER_DENY:-} ]] && has "$BATCH_BUILDER_DENY" && refuse "the Build step runs only new or directly affected tests; the full suite is the Gate step's"
    has "$leaf_push" && refuse "a leaf branch stays local"
    has "$pr_or_merge" && refuse "the PR is the runner's, and the merge batch-land's"
    ;;
gater)
    has "$leaf_push" && refuse "a leaf branch stays local"
    has "$pr_or_merge" && refuse "the PR is the runner's, and the merge batch-land's"
    ;;
reader)
    has 'git[[:space:]]+(-C[[:space:]]+[^[:space:]]+[[:space:]]+)?(commit|push|merge|rebase|reset|cherry-pick|revert|stash|worktree[[:space:]]+(add|remove)|branch[[:space:]]+-[dDmM]|checkout[[:space:]]+-[bB]|switch[[:space:]]+-[cC])' &&
        refuse "read-only steps change no branch or worktree"
    has "${ghpr}(create|merge|edit|close|ready)([[:space:]]|\$)" && refuse "read-only steps open, change or merge no PR"
    ;;
runner)
    has '(^|[;&|[:space:]])(cargo|pnpm|npm|npx|yarn|docker|make)[[:space:]]' && refuse "the PR step builds and tests nothing"
    ;;
command)
    # One plain command: the Bash tool reports its exit, so nothing is appended to it.
    one="a command step runs the one batch command its prompt gives, as given, with nothing added (the Bash tool reports the exit)"
    [[ $cmd != *$'\n'* && $cmd != *[\;\&\|\$\`\<\>]* ]] || refuse "$one"
    [[ $cmd =~ ^[[:space:]]*(batch-(id|settings|jev|panel|scope|leaf|split|branch|capacity|merge|ledger|main|ci|pr|land|parents|runbook|slices)|batch-gate[[:space:]]+--into)([[:space:]]|$) ]] || refuse "$one"
    ;;
esac
# The plugin's scripts that change a branch, a worktree or the issues, run as a command (not mentioned in an argument).
runs() { has "(^|[;&|(\`[:space:]/])($1)([[:space:]]|\$)"; }
if [[ $role != command ]]; then
    runs 'batch-branch|batch-ledger|batch-split' && refuse "the integration branch, the ledger and splits are the command steps'"
    [[ $role == builder ]] || { runs batch-merge && refuse "a merge into the integration branch is a command step's"; }
    [[ $role == gater ]] || { runs batch-main && refuse "merging main in is a command step's, and a conflict the gater's"; }
fi
# Where a command starts: the line's start, after ; & or |, or inside $( or a subshell's (. A ( or backquote inside an
# argument, as in a quoted mention, isn't one.
start='(^|[;&|]|\$\()[[:space:]]*(\([[:space:]]*)?'
has "${start}(([^[:space:]]*/)?env([[:space:]]+-[^[:space:]]+)*[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*BATCH_[A-Z0-9_]*=" &&
    refuse "the batch settings are the owner's, in .claude/batch.env: set none inline"
has "${start}(export|declare|typeset|readonly)[[:space:]]+(-[^[:space:]]+[[:space:]]+)*BATCH_" && refuse "the batch settings are the owner's, in .claude/batch.env: set none inline"
# A command name built from an expansion, eval, or a pipe into a shell: what would hide a command from the rules here.
# These read the command as the shell splits it into commands: a single-quoted span is text and goes; a double-quoted
# one keeps its words ("$x" is $x) but its ; & | ( and ) are text too, so grep -E '(a|b)$' or jq '$v | .a' is no
# command start.
if [[ $role != command ]]; then
    sh_has() { grep -Eq -- "$1" <<<"$shell"; }
    sh_has "${start}"'([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*([^[:space:]=]*/)?[^[:space:]/=]*\$[{(A-Za-z_][^[:space:]/]*([[:space:]]|$)' &&
        refuse "run a command by its name, not one built from a variable"
    sh_has "${start}eval[[:space:]]" && refuse "run a command as written, not through eval"
    sh_has '\|[[:space:]]*(/[^[:space:]]*/)?(ba|z|da|k)?sh([[:space:]]|$)' && refuse "run a command as written, not piped into a shell"
fi
# The merge, the ready, a retarget or a ref write through the API.
api='(^|[^[:alnum:]_-])(batch-)?gh[[:space:]]+api([[:space:]]|$)'
if has "$api"; then
    has 'pulls/[^/[:space:]]+/merge([^[:alnum:]_]|$)|/merges([^[:alnum:]_]|$)|mergePullRequest|markPullRequestReadyForReview|enablePullRequestAutoMerge|enqueuePullRequest|mergeBranch|updateRefs?([^[:alnum:]_]|$)|createCommitOnBranch' &&
        refuse "a batch PR is marked ready and merged only by batch-land, in the Land step"
    hasi '(-X|--method)([[:space:]]+|=)?put' && has 'pulls' && refuse "a batch PR is marked ready and merged only by batch-land, in the Land step"
    has '(-f|-F|--field|--raw-field)([[:space:]]+|=)base=' && refuse "a PR's base is the default branch: retarget none"
    has 'git/refs' && hasi '(-X|--method)([[:space:]]+|=)?(post|patch|put|delete)|(-f|-F|--field|--raw-field|--input)([[:space:]]|=)' &&
        refuse "branches move by git push, never the default branch"
fi
has '(^|[;&|(`$[:space:]])gh[[:space:]]' && [[ $role != agent ]] && refuse "run GitHub's CLI as batch-gh, which runs as the batch App when one is set up"
has "${ghpr}edit[^;&|]*[[:space:]](--base|-B)" && refuse "a PR's base is the default branch: retarget none"
# A push to the default branch, in any form: git where a command starts (after a keyword, wrapper or assignment), its options (-C <dir>, -c <k=v>), push, then a target that is the
# default branch, or --all or --mirror; or a bare git push (at most a remote) from the default branch.
def=$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null)
def=${def#origin/}
[[ $def =~ ^[A-Za-z0-9_-]+$ ]] || def=main
# What may come before git in the same command: a keyword (then, do, {, !), a wrapper (env, time, …), an assignment.
pre='((if|then|do|else|elif|while|until|!|\{|time|nohup|command|exec|sudo|env)[[:space:]]+|[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+|-[^[:space:]]+[[:space:]]+)*'
gitpush="${start}${pre}([^[:space:]]*/)?git"'([[:space:]]+(-C|-c|--git-dir|--work-tree|--namespace)([[:space:]]+|=)[^[:space:]]+|[[:space:]]+-[^[:space:]]+)*[[:space:]]+push'
has "${gitpush}([[:space:]][^;&|]*)?[[:space:]](\\+?(refs/heads/)?(main|master|$def)|[^[:space:]]*:(refs/heads/)?(main|master|$def)|--all|--mirror)([[:space:];&|)]|\$)" &&
    refuse "the default branch takes a change only through a PR that batch-land merges: push none to it"
if has "${gitpush}([[:space:]]+-[^[:space:]]+)*([[:space:]]+[^-[:space:];&|][^[:space:];&|]*)?[[:space:]]*(\$|[;&|])"; then
    cur=$(git symbolic-ref --short HEAD 2>/dev/null)
    [[ -n $cur && ($cur == main || $cur == master || $cur == "$def") ]] &&
        refuse "the default branch takes a change only through a PR that batch-land merges: push none to it"
fi
# A write into a .claude folder or the settings file: the owner's settings, and Claude Code's own.
claude='(\.claude(/|[[:space:]]|$)|batch\.env([[:space:]]|$))'
hasi ">[|>]?[[:space:]]*[^[:space:];&|<>]*${claude}" && refuse "a .claude folder and the batch settings are the owner's: write none"
hasi "(^|[;&|(/[:space:]])(tee|cp|mv|ln|rm|unlink|install|rsync|touch|truncate|chmod|mkdir|dd)[[:space:]][^;&|]*${claude}" &&
    refuse "a .claude folder and the batch settings are the owner's: write none"
hasi "(^|[;&|(/[:space:]])(sed|perl)[[:space:]]([^;&|]*[[:space:]])?(-[a-z]*i|--in-place)[^;&|]*${claude}" &&
    refuse "a .claude folder and the batch settings are the owner's: write none"
# The App's token: batch-gh uses it without showing it.
has '(^|[^[:alnum:]_-])batch-app([[:space:]]|$)' && ! has '(^|[^[:alnum:]_-])batch-app[[:space:]]+--check([[:space:]]|$)' &&
    refuse "the App's token stays inside batch-gh"
has 'app_token|app-token\.json' && refuse "the App's token stays inside batch-gh"
has 'git[^;&|]*worktree[[:space:]]+remove[^;&|]*[[:space:]](--force|-f+)([[:space:]]|$)' && refuse "a forced removal loses uncommitted work: batch-leaf clears a leaf"
has 'git[^;&|]*branch[[:space:]][^;&|]*(-[dD]|--delete)[^;&|]*(leaf|unfinished)-' && refuse "batch-leaf clears a leaf; an unfinished branch is the owner's to delete"
has 'batch-leaf[[:space:]]+drop' && refuse "an unfinished branch is the owner's to delete"
has '(^|[/[:space:]"'"'"'=])gate/[^[:space:];&|]*\.json' && refuse "the gate's records are batch-gate's: read its log, never write a result"
has '(^|[^[:alnum:]_-])batch-(bucket|retro)|BATCH_S3_KEY_CMD' && refuse "the records' bucket, its credentials and the retro are the owner's session's"
# The panel's server and state, besides its address (names_panel, above), and a command that expands BATCH_PANEL_URL or
# reads it in code (os.environ["…"], os.getenv("…"), process.env.…, ENV{…}). A plain mention, as in a grep, passes.
has 'panel\.json|batch-panel[[:space:]]+serve' && refuse "$panel_refusal"
has '\$\{?[!#]?BATCH_PANEL_URL([^[:alnum:]_]|$)|printenv[^;&|]*[[:space:]]BATCH_PANEL_URL([^[:alnum:]_]|$)' && refuse "$panel_refusal"
hasi '(^|[^[:alnum:]_])(get)?env(iron)?([.:]+[a-z]+)*[[:space:]]*\??[[({.][^[:alnum:]_;&|]*BATCH_PANEL_URL([^[:alnum:]_]|$)' && refuse "$panel_refusal"
has "${ghpr}(merge|ready)([[:space:]]|\$)" && refuse "a batch PR is marked ready and merged only by batch-land, in the Land step"
[[ $role == command ]] || { has 'batch-land' && refuse "only the Land steps run batch-land"; }
exit 0
