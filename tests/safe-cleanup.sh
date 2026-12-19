#!/usr/bin/env bash
# shellcheck disable=SC2016 # the commands handed to the hook are meant literally
# Offline tests for the safe-cleanup plugin's hook, against scratch repositories. Run: tests/safe-cleanup.sh
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(cd "$(mktemp -d)" && pwd -P); trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1"; fi; }
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
hook="$root/plugins/safe-cleanup/hooks/cleanup-guard.sh"
repo=$tmp/repo

run() { out=$(jq -n --arg c "$1" --arg d "${2:-$repo}" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}' | "$hook"); status=$?; why=$(jq -r '.hookSpecificOutput.permissionDecisionReason // empty' <<<"$out" 2>/dev/null); }
passes() { run "$1" "${2:-$repo}"; test $status = 0 -a -z "$out"; }
# asks COMMAND TEXT...: it asks, and the reason holds each TEXT.
asks() {
  run "$1"; shift
  [[ $(jq -r '.hookSpecificOutput | "\(.hookEventName) \(.permissionDecision)"' <<<"$out" 2>/dev/null) == "PreToolUse ask" ]] || return 1
  local t; for t; do grep -qF -- "$t" <<<"$why" || { echo "  no \"$t\" in: $why"; return 1; }; done
}
lacks() { ! grep -qF -- "$1" <<<"$why"; }
commit() { echo "$3" >"$1/$2"; git -C "$1" add "$2"; git -C "$1" commit -qm "$3"; }

# main, with a remote; branches: only-here (one commit nowhere else), pushed (also on origin), squashed (its change is
# in origin/main as another commit), merged (an ancestor of main); worktrees: dirty, clean, detached (a commit on none).
git init -q --bare "$tmp/origin.git"
git init -q -b main "$repo"; commit "$repo" a base; git -C "$repo" remote add origin "$tmp/origin.git"
git -C "$repo" branch merged
for b in only-here pushed squashed; do git -C "$repo" switch -q -c $b main; commit "$repo" $b "work on $b"; done
git -C "$repo" switch -q main; commit "$repo" squashed "work on squashed"; git -C "$repo" commit -q --amend -m "squash merge"
git -C "$repo" push -q origin main pushed
git -C "$repo" worktree add -q -b dirty "$tmp/dirty"; echo x >"$tmp/dirty/unsaved.txt"; echo y >>"$tmp/dirty/a"
git -C "$repo" worktree add -q -b clean "$tmp/clean"
git -C "$repo" worktree add -q --detach "$tmp/detached"; commit "$tmp/detached" d "detached work"
sha=$(git -C "$repo" rev-parse --short only-here)
before=$(git -C "$repo" for-each-ref; git -C "$repo" worktree list)

# --- worktrees
check "a forced removal lists the uncommitted files" asks "git worktree remove --force ../dirty" "$tmp/dirty" "2 uncommitted files" unsaved.txt
check "  -f too" asks "git worktree remove -f $tmp/dirty" unsaved.txt
check "  by the last part of its path" asks "git worktree remove -f dirty" unsaved.txt
check "  through git -C" asks "git -C $tmp/clean worktree remove --force ../dirty" unsaved.txt
check "  after a cd" asks "cd $tmp/clean && git worktree remove --force ../dirty" unsaved.txt
check "  in a loop over plain names" asks 'for w in clean dirty; do git worktree remove --force "../$w" || true; done' "$tmp/dirty: 2 uncommitted" "$tmp/clean: nothing"
check "  in a loop whose variable is the whole word" asks 'for w in ../clean ../dirty; do git worktree remove --force "$w"; done' unsaved.txt "$tmp/clean: nothing uncommitted"
check "a clean one: asks, and says nothing is uncommitted" asks "git worktree remove --force ../clean" "nothing uncommitted"
check "a detached one lists the commits on no branch" asks "git worktree remove --force ../detached" "1 commit on no branch" "detached work"
check "  named by a variable the command sets" asks "W=$tmp; export D=\$W/dirty; git worktree remove --force \"\${D}\"" unsaved.txt
check "one the same command makes passes" passes "W=$tmp/scratch; git worktree add -q --detach \$W main && git worktree remove --force \$W"
check "a path from a variable set elsewhere: couldn't tell which" asks 'git worktree remove --force "$W"' "couldn't tell which"
check "a folder that is no repository: couldn't read it" asks "cd $tmp && git worktree remove --force none" "couldn't read it"
check "without --force git refuses by itself: passes" passes "git worktree remove ../dirty"
check "rm -rf of a linked worktree" asks "rm -rf $tmp/dirty" unsaved.txt
check "  -r -f apart" asks "rm -r -f ../dirty/" unsaved.txt
check "rm -rf of an ordinary folder passes" passes "rm -rf $repo/node_modules build"
check "rm of a file passes" passes "rm -f ../dirty/unsaved.txt"

# --- local branches
check "branch -D lists the commits on no other branch, and the SHA" asks "git branch -D only-here" "1 commit on no other branch" "$sha, which restores it" "work on only-here"
check "  --delete --force" asks "git branch --delete --force only-here" "$sha"
check "  -d -f, and -df" asks "git branch -d -f only-here; git branch -df pushed" "branch only-here" "branch pushed"
check "a pushed one loses nothing" asks "git branch -D pushed" "its commits are all on another branch"
check "a squash-merged one is in the default branch" asks "git branch -D squashed" "already in the default branch"
check "several in one command" asks "git branch -D only-here merged" "branch only-here" "branch merged"
check "a pipe into xargs: couldn't tell which" asks "git branch --merged | grep -v main | xargs git branch -D" "couldn't tell which"
check "  xargs with flags" asks "git branch --merged | xargs -r -n 1 git branch -D" "couldn't tell which"
check "a variable: couldn't tell which" asks 'git branch --format "%(refname:short)" | while read -r b; do git branch -D "$b"; done' "couldn't tell which"
check "a substitution: couldn't tell which" asks 'git branch -D $(git branch --merged)' "couldn't tell which"
check "a redirection isn't a name" asks "git branch -D only-here 2>/dev/null >&2" "branch only-here"
check "  2 isn't one either" lacks "branch 2"
check "one the same command makes passes" passes "git switch -c try && git switch main && git branch -D try"
check "a variable that read sets isn't the one set before" asks 'b=clean; git branch | while read -r b; do git branch -D $b; done' "couldn't tell which"
check "a quoted parenthesis in a substitution doesn't end it" asks "n=\$(grep -c \"f('x'\" a); git branch -D only-here" "branch only-here"
check "branch -d passes" passes "git branch -d merged"
check "branch -dr only drops a copy of a remote branch: passes" passes "git branch -dr -f origin/pushed"
check "listing and making branches pass" passes "git branch -vv --list 'D*' && git branch new-D && git branch -uorigin/Dev"

# --- remote branches
check "push --delete" asks "git push origin --delete pushed" "branch pushed on origin" "its commits are all on another branch"
check "  -d" asks "git push -d origin pushed" "branch pushed on origin"
check "  :name, and a full ref" asks "git push origin :refs/heads/pushed" "branch pushed on origin"
check "one this clone never fetched: unknown" asks "git push origin --delete elsewhere" "what it holds is unknown"
check "deleted here and on the remote in one call: neither holds it" asks "git push origin --delete pushed && git branch -D pushed" \
  "branch pushed: 1 commit on no other branch" "branch pushed on origin: 1 commit on no other branch"
check "an ordinary push passes" passes "git push -u origin HEAD:pushed --force-with-lease"
check "a dry run passes" passes "git push --dry-run origin --delete pushed"

# --- text that isn't a command
check "a commit message that names one passes" passes 'git commit -m "stop using git branch -D x; git worktree remove --force y"'
check "a heredoc that names one passes" passes $'cat >notes <<\'EOF\'\ngit branch -D only-here\nEOF\necho done'
check "  a command after it doesn't" asks $'cat <<-EOF\n\tit\'s text\n\tEOF\ngit branch -D only-here' "branch only-here"
check "a message from a heredoc in a substitution passes" passes $'git commit -m "$(cat <<\'EOF\'\ndon\'t git branch -D only-here (ever\nEOF\n)"'
check "  a command after it doesn't" asks $'git commit -m "$(cat <<\'EOF\'\nit\'s (text\nEOF\n)" && git branch -D only-here' "branch only-here"
check "  nor after a here-string in one" asks $'n=$(cut -d: -f1 <<<"$x")\ngit branch -D only-here' "branch only-here"
check "a comment that names one passes" passes $'# don\'t git branch -D only-here\ngit status -sb'
check "an ordinary command passes" passes "ls -la && cargo build --release"

# --- its own errors never stop a command
out=$(echo 'not json, git branch -D x' | "$hook" 2>&1); status=$?
check "bad input: exit 0, silent" test $status = 0 -a -z "$out"
check "an unclosed quote: silent" passes "git branch -D 'only-here"
check "outside a repository: asks, couldn't read it" asks "cd $tmp && git branch -D x" "couldn't read it"
mkdir "$tmp/nopy"; for c in bash cat dirname; do ln -s "$(command -v $c)" "$tmp/nopy/$c"; done
out=$(jq -n --arg d "$repo" '{tool_name: "Bash", tool_input: {command: "git branch -D only-here"}, cwd: $d}' | PATH=$tmp/nopy "$hook" 2>&1); status=$?
check "no python3: exit 0, silent" test $status = 0 -a -z "$out"
check "the hook changed nothing" test "$before" = "$(git -C "$repo" for-each-ref; git -C "$repo" worktree list)"

echo "safe-cleanup tests: $checks checks, $failures failures"
[[ $failures == 0 ]]
