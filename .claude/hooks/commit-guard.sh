#!/usr/bin/env bash
# PreToolUse (Bash): keep git's pre-commit hook (.githooks/pre-commit) on for the commits Claude makes. That hook scans
# each commit for personal data, in the folder it is made in; this can only guess that folder from the command, so it
# scans nothing. It denies a `git commit`, alone or inside a compound command, when the hook isn't on in this clone,
# with the command that turns it on, and when the command would skip it: --no-verify (-n), or core.hooksPath set for
# that commit or changed beside it. It stops honest mistakes, not every way around. Stdout carries only the deny reply;
# any failure of its own exits 0 with no output, so it never breaks a session.
input=$(cat 2>/dev/null) || exit 0
command -v jq >/dev/null 2>&1 || exit 0
cmd=$(jq -r '.tool_input.command // empty' <<<"$input" 2>/dev/null) || exit 0
# The command without the text it only carries: a heredoc's body goes, and a quoted string is its own words when it is
# one word, else "_", so a message that mentions --no-verify or core.hooksPath doesn't count.
words=$(perl -0777 -pe '
  s/(?<!<)<<(?!<)-?\s*(["\x27]?)(\w+)\1[^\n]*\n.*?\n[ \t]*\2(?!\w)//gs;
  s/\x27([^\x27]*)\x27|"((?:[^"\\]|\\.)*)"/my $q = $1 \/\/ $2; $q =~ m{^\S+$} ? $q : "_"/ges' <<<"$cmd" 2>/dev/null) || words=$cmd
# git, any global options (-C dir, -c k=v, --flag), then commit.
git='(^|[^[:alnum:]_./-])git' opts='([[:space:]]+(-[Cc][[:space:]]+[^[:space:]]+|--?[[:alnum:]-]+(=[^[:space:]]*)?))*'
commit=$git$opts'[[:space:]]+commit([[:space:]]|$)'
[[ $cmd =~ $commit || $words =~ $commit ]] || exit 0

deny() {
  jq -n --arg r "This project's commit guard refused this: $1" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
  exit 0
}
# A commit's own options: the words after `commit` on its line, up to the end of that command. -n may follow other short
# options that take no value (-an, -nm).
arg='([[:blank:]]+[^[:space:];&|]+)*[[:blank:]]+'
skip='commit'$arg'(--no-verify([[:blank:]]|$)|-[aeiopqsvz]*n)'
over=$git$opts'[[:space:]]+(-c[[:space:]]+|--config-env[=[:space:]])core\.hookspath[^[:space:]]*'$opts'[[:space:]]+commit([[:space:]]|$)'
change=$git$opts'[[:space:]]+config'$arg'(core\.hookspath[[:blank:]]+[^[:space:];&|<>#0-9]|(--)?unset(-all)?'$arg'core\.hookspath)'
if [[ $words =~ $skip ]]; then
  deny "--no-verify (-n) skips the pre-commit hook, which keeps personal data out of a public repo. Commit without it."
fi
shopt -s nocasematch
if [[ $words =~ $over || $words =~ $change ]]; then
  deny "it sets core.hooksPath, which would skip the pre-commit hook that keeps personal data out of a public repo. Commit without that; another repository doesn't have this clone's setting, so it needs no override. To turn the hook on, run its command on its own first."
fi
shopt -u nocasematch

# On: core.hooksPath is the main checkout's .githooks, by its absolute path. Git looks a relative one up in each
# worktree, and one in a linked worktree goes when that worktree does; either way it then runs no hook, and says nothing.
main=$(git -C "$(dirname "$0")" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
[[ -n $main ]] || exit 0
hooks=$main/.githooks
if [[ ! -x $hooks/pre-commit ]]; then
  deny "the main checkout, $main, has no .githooks/pre-commit, so nothing scans this commit for personal data. Bring that checkout up to date with main first."
fi
now=$(git -C "$main" config --type=path --get core.hooksPath 2>/dev/null)
[[ $now == /* && $now -ef $hooks ]] ||
  deny "the pre-commit hook that keeps personal data out of a public repo isn't on in this clone. Turn it on, once, with a command of its own, then commit: git config core.hooksPath $(printf %q "$hooks")"
exit 0
