#!/usr/bin/env bash
# PreToolUse (Bash): before a `git commit` that Claude runs, alone or inside a compound command, check what the commit
# would publish with tests/privacy.sh and deny the call on a hit; deny --no-verify (or -n) on a commit outright. When
# the same command also stages (git add, commit -a), nothing is staged yet when this runs, so it checks the files that
# command would stage as well. Reads the repository from the hook's cwd, so it follows Claude into a worktree. Stdout
# carries only the deny reply; any failure of its own exits 0 with no output, so it never breaks a session.
input=$(cat 2>/dev/null) || exit 0
command -v jq >/dev/null 2>&1 || exit 0
cmd=$(jq -r '.tool_input.command // empty' <<<"$input" 2>/dev/null) || exit 0
cwd=$(jq -r '.cwd // empty' <<<"$input" 2>/dev/null) || exit 0
# git, any global options (-C dir, -c k=v, --flag), then commit.
commit='(^|[^[:alnum:]_./-])git([[:space:]]+(-[Cc][[:space:]]+[^[:space:]]+|--?[[:alnum:]-]+(=[^[:space:]]*)?))*[[:space:]]+commit([[:space:]]|$)'
[[ $cmd =~ $commit ]] || exit 0

deny() {
  jq -n --arg r "$1" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
  exit 0
}
# A commit's own options: the words after `commit` on its line, up to the end of that command, read from the command
# with its quoted text dropped, so a message that mentions --no-verify, or a later line's `-n`, doesn't count.
opt='commit([[:blank:]]+[^[:space:];&|]+)*[[:blank:]]+'
nv=$opt'(--no-verify|-n)([[:blank:]]|$)' all=$opt'(-a|--all|-[[:alpha:]]*a[[:alpha:]]*)([[:blank:]]|$)'
bare=$(perl -0777 -pe 's/\x27[^\x27]*\x27|"(?:[^"\\]|\\.)*"//gs' <<<"$cmd" 2>/dev/null) || bare=$cmd
if [[ $bare =~ $nv ]]; then
  deny "This project's commit guard refuses --no-verify (-n) on a commit: the checks it skips keep personal data out of a public repo. Commit without it."
fi

dir=${cwd:-$PWD}
git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 || exit 0
priv=$(cd "$(dirname "$0")/../.." 2>/dev/null && pwd)/tests/privacy.sh
[[ -x $priv ]] || exit 0

report=$("$priv" -C "$dir" --staged 2>/dev/null)
[[ $? == 1 ]] || report=

# What the same command stages: `git add` pathspecs (the whole tree, untracked files too, for -A, --all, . or :/), or
# every tracked change for `git add -u` and `commit -a`. Paths come from the command text, split as the shell would
# (quotes stripped, no expansion).
whole=0 untracked=0 paths=()
rest=$cmd
add='(^|[^[:alnum:]_./-])git([[:space:]]+-[Cc][[:space:]]+[^[:space:]]+)*[[:space:]]+add([[:space:]]+[^;&|'$'\n'']*)?'
while [[ $rest =~ $add ]]; do
  read -r -a words <<<"${BASH_REMATCH[3]//[\"\']/}"
  for w in ${words[@]+"${words[@]}"}; do
    case $w in
      -A | --all | . | :/ | ./) whole=1 untracked=1 ;;
      -u | --update) whole=1 ;;
      -*) ;;
      *) paths+=("$w") untracked=1 ;;
    esac
  done
  rest=${rest#*"${BASH_REMATCH[0]}"}
done
[[ $bare =~ $all ]] && whole=1
if ((whole)) || ((${#paths[@]})); then
  opts=(); ((untracked)) && opts=(--untracked)
  ((whole)) && paths=()
  more=$("$priv" -C "$dir" ${opts[@]+"${opts[@]}"} -- ${paths[@]+"${paths[@]}"} 2>/dev/null)
  [[ $? == 1 ]] && report=$(printf '%s\n%s' "$report" "$more" | grep -v '^Personal data' | sed '/^$/d' | sort -u)
  [[ -n $report ]] && report="Personal data in files that would be published (CLAUDE.md: nothing personal or private):
$report"
fi
[[ -n $report ]] || exit 0
deny "This project's commit guard (tests/privacy.sh) refused the commit. Remove or rewrite each of these (use a placeholder such as /Users/you/ or a repo-relative path), stage the fix, and commit again; to check first, run tests/privacy.sh --staged.
$report"
