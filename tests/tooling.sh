#!/usr/bin/env bash
# shellcheck disable=SC2016 # the fixtures and bash -c bodies are meant literally
# Offline tests for the repo's own tooling: Claude Code's hooks in .claude/hooks/, git's in .githooks/, tests/privacy.sh
# and tests/manifests.sh, each run against a scratch repository. Run: tests/tooling.sh
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1"; fi; }
repo=$tmp/repo
git init -q "$repo" && git -C "$repo" -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m init
# Personal-looking values, built at run time so this file holds none.
home_path=/Us"ers/jdoe/proj" temp_path=/private/tmp/clau"de-501/s/1"
blocked() { test "$(jq -r '.decision // empty' <<<"$out" 2>/dev/null)" = block; }
denied() { test "$(jq -r '.hookSpecificOutput.permissionDecision // empty' <<<"$out" 2>/dev/null)" = deny; }

# --- check-edit.sh: lint the file just edited
lint="$root/.claude/hooks/check-edit.sh"
edit() { out=$(jq -n --arg f "$1" --arg c "$repo" '{tool_name: "Edit", tool_input: {file_path: $f}, cwd: $c}' | CLAUDE_PROJECT_DIR=$repo "$lint"); }
mkdir -p "$repo/bin" "$repo/workflows"
printf '#!/usr/bin/env bash\necho "$1"\n' >"$repo/bin/ok"; edit "$repo/bin/ok"
check "a clean bash script without an extension: silent" test -z "$out"
if command -v shellcheck >/dev/null; then
  printf '#!/usr/bin/env bash\necho $1\n' >"$repo/bin/bad"; edit "$repo/bin/bad"
  check "a ShellCheck finding is handed back" blocked
  check "  naming the check" grep -q SC2086 <<<"$out"
fi
printf '#!/usr/bin/env bash\nif then\n' >"$repo/x.sh"; edit "$repo/x.sh"
check "a bash syntax error is handed back" blocked
printf '#!/usr/bin/env python3\nprint(1)\n' >"$repo/bin/py"; edit "$repo/bin/py"
check "clean python: silent" test -z "$out"
printf 'def f(:\n' >"$repo/x.py"; edit "$repo/x.py"
check "a python syntax error is handed back" blocked
cp "$root/plugins/batch/workflows/batch.js" "$repo/workflows/ok.js"; edit "$repo/workflows/ok.js"
check "batch.js, top-level return and all: silent" test -z "$out"
printf 'export const meta = { name: "w", description: "d" }\nconst t = Date.now()\nreturn t\n' >"$repo/workflows/now.js"
edit "$repo/workflows/now.js"
check "Date.now() in a workflow is handed back" bash -c 'grep -q "not allowed in a Workflow script" <<<"$1"' _ "$out"
printf 'export const meta = { name: "w", description: "d" }\nreturn {\n' >"$repo/workflows/broken.js"; edit "$repo/workflows/broken.js"
check "a workflow syntax error is handed back" blocked
echo '{"a":' >"$repo/x.json"; edit "$repo/x.json"
check "bad JSON is handed back" blocked
printf '#!/usr/bin/env bash\necho $1\n' >"$tmp/outside.sh"; edit "$tmp/outside.sh"
check "a file outside the project: silent" test -z "$out"
out=$(echo 'not json' | "$lint"); status=$?
check "bad input: exit 0, silent" test $status = 0 -a -z "$out"

# --- privacy.sh: personal data in what git would publish
priv="$root/tests/privacy.sh"
echo clean >"$repo/clean.txt"; git -C "$repo" add clean.txt
printf 'see %s/x and %s\n' "$home_path" "$temp_path" >"$repo/leak.txt"
CI=1 "$priv" -C "$repo" >/dev/null; status=$?
check "an untracked file isn't scanned" test $status = 0
out=$(CI=1 "$priv" -C "$repo" --untracked); status=$?
check "--untracked scans it" test $status = 1
check "  file:line and the kind of each hit" grep -q '^leak.txt:1: Claude session temp folder' <<<"$out"
check "  never the text itself" bash -c '! grep -q jdoe <<<"$1"' _ "$out"
git -C "$repo" add leak.txt
CI=1 "$priv" -C "$repo" --staged >/dev/null; status=$?
check "a staged file is scanned" test $status = 1
git -C "$repo" rm -q --cached leak.txt
# A temp folder naming a placeholder project is the docs' example; built at run time so this file holds none.
ex=/private/tmp/claude"-501/-Users-you-my-project/tasks"
printf '/home/runner/work\n/Users/you/repo\n"$tmp/home/.claude"\n%s\n' "$ex" >"$repo/fine.txt"; git -C "$repo" add fine.txt
CI=1 "$priv" -C "$repo" --staged >/dev/null; status=$?
check "placeholders and \$tmp/home pass" test $status = 0
mkdir -p "$repo/docs/claude-code"
printf 'see %s/x\n' "$home_path" >"$repo/docs/claude-code/page.md"; cp "$repo/docs/claude-code/page.md" "$repo/docs/review.md"
git -C "$repo" add docs/claude-code/page.md
CI=1 "$priv" -C "$repo" --staged >/dev/null; status=$?
check "the Claude Code docs mirror isn't scanned" test $status = 0
git -C "$repo" add docs/review.md
out=$(CI=1 "$priv" -C "$repo" --staged); status=$?
check "  the rest of docs/ is" test "$status:$(grep -c docs/ <<<"$out")" = "1:1"
git -C "$repo" rm -rq --cached docs; rm -r "$repo/docs"
"$priv" -C "$tmp/none" >/dev/null 2>&1; status=$?
check "not a repository: 2" test $status = 2
win='C:\Us''ers\jdoe\proj' linux=/ho"me/jdoe/proj" encoded=.claude/proj"ects/-Users-jdoe-proj"
printf '%s\n%s\n%s\n' "$win" "$linux" "$encoded" >"$repo/kinds.txt"
out=$(CI=1 "$priv" -C "$repo" --untracked -- kinds.txt)
check "a Windows home path is caught" grep -q '^kinds.txt:1: Windows home directory path' <<<"$out"
check "a /home path is caught" grep -q '^kinds.txt:2: home directory path' <<<"$out"
check "an encoded ~/.claude/projects name is caught" grep -q '^kinds.txt:3: encoded' <<<"$out"
if command -v gitleaks >/dev/null; then
  # privacy.sh reports these lines itself; gitleaks' own copies of the rules are for running it alone.
  mkdir "$tmp/gl" && cp "$repo/kinds.txt" "$repo/leak.txt" "$tmp/gl/"
  gitleaks dir --no-banner --log-level error -c "$root/.gitleaks.toml" -f json -r "$tmp/gl.json" "$tmp/gl" >/dev/null 2>&1
  rules=$(jq -r '[.[].RuleID] | unique | join(" ")' "$tmp/gl.json" 2>/dev/null)
  check "gitleaks alone: the three path rules fire ($rules)" test "$rules" = "claude-encoded-project-path claude-session-temp-path home-directory-path"
  cp "$repo/fine.txt" "$tmp/gl/kinds.txt"; rm "$tmp/gl/leak.txt"
  gitleaks dir --no-banner --log-level error -c "$root/.gitleaks.toml" "$tmp/gl" >/dev/null 2>&1; status=$?
  check "gitleaks alone: placeholders pass" test $status = 0
fi
# A scan that didn't happen isn't a clean one: gitleaks failing anywhere, and missing on GitHub Actions.
# shellcheck disable=SC2329 # privacy.sh runs it
err=$(gitleaks() { return 1; }; export -f gitleaks; CI=1 "$priv" -C "$repo" -- clean.txt 2>&1); status=$?
check "gitleaks failing: 2, and says so" test "$status:$err" = "2:privacy: gitleaks failed: no secret scan"
# shellcheck disable=SC2329
out=$(gitleaks() { return 1; }; export -f gitleaks; CI=1 "$priv" -C "$repo" --untracked -- kinds.txt 2>/dev/null); status=$?
check "  what the path scan found still counts" test "$status:$(grep -c '^kinds.txt' <<<"$out")" = "1:3"
sed '/^PATH=/d' "$priv" >"$tmp/privacy-path.sh"
bare() { env -i HOME="$HOME" PATH=/usr/bin:/bin CI=1 "$@" bash "$tmp/privacy-path.sh" -C "$repo" -- clean.txt 2>&1; }
if ! PATH=/usr/bin:/bin command -v gitleaks >/dev/null; then
  out=$(bare GITHUB_ACTIONS=true); status=$?
  check "no gitleaks on GitHub Actions: 2" test "$status:$out" = "2:privacy: gitleaks not installed: no secret scan"
  out=$(bare X=1); status=$?
  check "  elsewhere: skipped, and says so" test "$status:$out" = "0:privacy: gitleaks not installed: secret scan skipped"
fi
rm "$repo/kinds.txt"

# --- .githooks/pre-commit: git scans each commit in the folder it is made in. kit is a clone with the hook on, and the
# session's folder; old is a worktree of it, on a branch from before there was a hook.
kit=$tmp/kit old=$tmp/old commit="git com""mit"
export GIT_CONFIG_GLOBAL=/dev/null # this machine's own core.hooksPath, if any, stays out of it
git init -q "$kit" && git -C "$kit" config user.email t@example.com && git -C "$kit" config user.name t
git -C "$kit" config commit.gpgsign false
git -C "$kit" commit -q --allow-empty -m init && git -C "$kit" worktree add -q -b old "$old"
mkdir -p "$kit/.githooks" "$kit/.claude/hooks" "$kit/tests"
cp "$root/.githooks/"* "$kit/.githooks/"; cp "$root/.claude/hooks/commit-guard.sh" "$kit/.claude/hooks/"
cp "$root/tests/privacy.sh" "$kit/tests/"; cp "$root/.gitleaks.toml" "$kit/"
git -C "$kit" add . && git -C "$kit" commit -q -m kit && git -C "$kit" worktree add -q -b new "$tmp/new"
git -C "$kit" config core.hooksPath "$kit/.githooks"
echo clean >"$old/clean.txt"; echo clean >"$old/kept.txt"
printf 'see %s/x\n' "$home_path" | tee "$old/leak.txt" >"$kit/draft.txt"
# from_kit COMMAND: run it in kit, as a session there does. made: old got a commit from it.
from_kit() { at=$(git -C "$old" rev-parse HEAD); out=$(cd "$kit" && CI=1 bash -c "$1" 2>&1); status=$?; }
made() { test $status = 0 && test "$(git -C "$old" rev-parse HEAD)" != "$at"; }
stopped() { test $status != 0 && test "$(git -C "$old" rev-parse HEAD)" = "$at"; }
from_kit "cd '$old' && git add clean.txt kept.txt && $commit -q -m x"
check "a clean commit in another worktree passes, a leak lying in the session's folder ($out)" made
from_kit "cd '$old' && git add leak.txt && $commit -q -m x"
check "cd to another worktree, then a commit with a leak: refused" stopped
check "  naming the file and line" grep -q '^leak.txt:1: home directory path' <<<"$out"
check "  never the text itself" bash -c '! grep -q jdoe <<<"$1"' _ "$out"
from_kit "git -C '$old' com""mit -q -m x"
check "git -C another worktree, with a staged leak: refused" stopped
check "  naming the file and line" grep -q '^leak.txt:1: home directory path' <<<"$out"
git -C "$old" rm -q --cached leak.txt; cp "$old/leak.txt" "$old/kept.txt"
from_kit "cd '$old' && $commit -q -a -m x"
check "a leak that commit -a stages: refused" stopped
from_kit "cd '$old' && $commit -q -m x kept.txt"
check "a leak in the file a commit names: refused" stopped
echo more >>"$old/clean.txt"
from_kit "cd '$old' && $commit -q -m x clean.txt"
check "  a clean file named beside it passes ($out)" made
git -C "$old" checkout -q kept.txt; echo more >>"$old/clean.txt"
if command -v gitleaks >/dev/null; then
  # A made-up GitHub token, built at run time so this file holds none.
  printf 'token = "%s"\n' "ghp""_x7Kq2mVb9TzR4wLpN8sYc3HdJ6fGa1UeX5oQ" >"$old/kept.txt"
  from_kit "cd '$old' && git add kept.txt && $commit -q -m x"
  check "a staged secret in another worktree: refused" stopped
  check "  named by gitleaks' rule" grep -q '^kept.txt:1: gitleaks github-pat' <<<"$out"
  git -C "$old" reset -q kept.txt
  from_kit "cd '$old' && $commit -q -m x kept.txt"
  check "  one in a file a commit names: refused" stopped
  git -C "$old" checkout -q kept.txt
fi
from_kit "gitleaks() { return 1; }; export -f gitleaks; cd '$old' && $commit -q -a -m x"
check "a scan that failed refuses the commit" stopped
check "  and says so" grep -q "the scan failed" <<<"$out"

# --- commit-guard.sh: keep that scan on
guard="$kit/.claude/hooks/commit-guard.sh"
bash_call() { out=$(jq -n --arg c "$1" --arg d "$kit" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}' | "$guard"); }
# says WORDS: it is denied, and the reason holds them.
says() { denied && jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$out" | grep -qF -- "$1"; }
bash_call "$commit -m x"
check "a commit passes, the hook on" test -z "$out"
bash_call "cd '$old' && git add -A && $commit -m x"
check "  so does one in another worktree, a leak lying in the session's folder" test -z "$out"
bash_call "ls -la"
check "an ordinary command passes" test -z "$out"
bash_call "$commit --no-verify -m x"
check "--no-verify is denied" denied
bash_call "$commit -n -m x"
check "-n is denied" denied
for n in "-nm x" "-anm x" "-q '--no-verify' -m x"; do bash_call "$commit $n"; check "$n is denied" denied; done
for ok in "--amend --no-edit" "-mnew" "-s -m nice" "-m x -- notes.txt"; do bash_call "$commit $ok"; check "$ok passes" test -z "$out"; done
bash_call "$commit -m x"$'\n'"git log --oneline -n 5"
check "a later line's -n doesn't count" test -z "$out"
bash_call "$commit -m \"\$(cat <<'EOF'"$'\n'"Refuse a commit with --no-verify, and don't allow -n"$'\n'"EOF"$'\n'")\""
check "a message that mentions --no-verify passes" test -z "$out"
bash_call "cat >notes.md <<'EOF'"$'\n'"Never run $commit --no-verify."$'\n'"EOF"
check "  so does a file written about it" test -z "$out"
for over in "-c core.hooksPath=/dev/null" "-c 'core.hooksPath=/dev/null'" "-c CORE.HOOKSPATH=" "-C '$old' -c core.hookspath=x" "--config-env=core.hooksPath=X"; do
  bash_call "git $over com""mit -m x"
  check "git ${over//"$tmp"/}: denied, naming core.hooksPath" says core.hooksPath
done
for change in "git config core.hooksPath x" "git config core.hooksPath ''" "git config --local set core.hooksPath '$old/.githooks'" "git config --unset core.hooksPath" "git -C '$old' config unset core.hooksPath"; do
  bash_call "$change && $commit -m x"
  check "${change//"$tmp"/}, then a commit: denied, naming core.hooksPath" says core.hooksPath
done
bash_call "git config --get core.hooksPath && git config core.hooksPath 2>/dev/null; $commit -m x"
check "reading core.hooksPath passes" test -z "$out"
bash_call "$commit -m 'say why git -c core.hooksPath=x is refused'"
check "a message that mentions it passes" test -z "$out"
bash_call "$commit -F - <<'EOF'"$'\n'"git -c core.hooksPath=x com""mit isn't allowed"$'\n'"nor is git config --unset core.hooksPath"$'\n'"EOF"
check "  a heredoc's too" test -z "$out"
hooks=$(git -C "$kit" rev-parse --show-toplevel)/.githooks turn_on=$hooks/setup
for off in "" .githooks "$tmp/new/.githooks" "$old/.githooks"; do
  if [[ -n $off ]]; then git -C "$kit" config core.hooksPath "$off"; else git -C "$kit" config --unset core.hooksPath; fi
  bash_call "$commit -m x"
  check "core.hooksPath '${off#"$tmp"/}': denied, with the command that turns the scan on" says "$turn_on"
done
bash_call "git -C '$tmp/a folder' com""mit -m x"
check "  in a folder with a space in its name too" says "$turn_on"
bash_call "ls -la"
check "  an ordinary command passes still" test -z "$out"
git -C "$kit" config core.hooksPath "$kit/.githooks"
guard="$tmp/new/.claude/hooks/commit-guard.sh"; bash_call "$commit -m x"
check "a session in a worktree of the clone: passes" test -z "$out"
guard="$kit/.claude/hooks/commit-guard.sh"
mv "$kit/.githooks" "$tmp/away"; bash_call "$commit -m x"
check "a checkout without .githooks: denied, saying so" says "has no .githooks/setup"
guard="$tmp/new/.claude/hooks/commit-guard.sh"; bash_call "$commit -m x"
check "a worktree whose main checkout has none: denied, saying so" says "has no .githooks/pre-commit"
guard="$kit/.claude/hooks/commit-guard.sh"
mv "$tmp/away" "$kit/.githooks"
out=$(echo 'not json' | "$guard"); status=$?
check "bad input: exit 0, silent" test $status = 0 -a -z "$out"
mkdir -p "$tmp/norepo/.claude/hooks" && cp "$guard" "$tmp/norepo/.claude/hooks/" && cp -R "$kit/.githooks" "$tmp/norepo/"
guard="$tmp/norepo/.claude/hooks/commit-guard.sh"; bash_call "$commit -m x"; status=$?
check "a guard in no repository: exit 0, silent" test $status = 0 -a -z "$out"

# --- .githooks/setup: turn the hook on in this clone, and leave hooks that aren't this repo's alone
# setup DIR ARG...: DIR's own copy, run from elsewhere. path_is WANT: what the clone's core.hooksPath is now.
setup() { out=$(cd / && "$1/.githooks/setup" "${@:2}" 2>&1); status=$?; }
path_is() { test "$(git -C "$kit" config --local core.hooksPath)" = "$1"; }
off() { git -C "$kit" config --unset core.hooksPath; }
off; setup "$kit" --check
check "--check, off: 1, with the command that turns it on" test "$status:$(grep -cF "$hooks/setup" <<<"$out")" = 1:1
check "  and changes nothing" path_is ""
setup "$kit"
check "setup turns it on, and says so ($out)" test "$status:$(grep -c 'is on now' <<<"$out")" = 0:1
check "  by the main checkout's absolute path" path_is "$hooks"
setup "$kit"
check "  run again: on already" test "$status:$(grep -c 'is on already' <<<"$out")" = 0:1
setup "$kit" --check
check "--check, on: 0" test $status = 0
off; setup "$tmp/new"
check "from a linked worktree: the main checkout's path still" path_is "$hooks"
for wrong in .githooks ./.githooks "$tmp/new/.githooks" "$tmp/moved/.githooks"; do
  git -C "$kit" config core.hooksPath "$wrong"; setup "$kit"
  check "'${wrong#"$tmp"/}', a path that git would lose: put right" path_is "$hooks"
done
mkdir -p "$tmp/mine" "$tmp/other/.githooks" && git init -q "$tmp/other"
for mine in "$tmp/mine" "$tmp/other/.githooks" /dev/null; do
  git -C "$kit" config core.hooksPath "$mine"; setup "$kit"
  check "'${mine#"$tmp"/}', not this repo's: left, and named" test "$status:$(grep -cF "$mine" <<<"$out")" = 1:1
  check "  unchanged" path_is "$mine"
done
off; printf '[core]\n\thooksPath = /mine/for/all\n' >"$tmp/global"
GIT_CONFIG_GLOBAL=$tmp/global setup "$kit"
check "hooks set for every repository: left, and named" test "$status:$(grep -c /mine/for/all <<<"$out")" = 1:1
check "  unchanged" path_is ""
printf '#!/bin/sh\n' >"$kit/.git/hooks/pre-push"; chmod +x "$kit/.git/hooks/pre-push"; setup "$kit"
check "the clone's own hook, which would stop running: left off, and named" test "$status:$(grep -c pre-push <<<"$out")" = 1:1
check "  unchanged" path_is ""
rm "$kit/.git/hooks/pre-push"
# As a session starts: the command in .claude/settings.json, silent but for what changed or needs the owner.
start=$(jq -r '.hooks.SessionStart[].hooks[].command' "$root/.claude/settings.json" 2>/dev/null)
session() { out=$(cd "$tmp" && CLAUDE_PROJECT_DIR=$1 bash -c "${start:-false}" 2>&1); status=$?; }
told() { test $status = 0 && jq -r .systemMessage <<<"$out" 2>/dev/null | grep -qF -- "$1"; }
session "$kit"
check "a session starting turns it on, and tells the owner" told "is on now"
check "  on" path_is "$hooks"
session "$kit"
check "  the next one is silent" test $status = 0 -a -z "$out"
git -C "$kit" config core.hooksPath "$tmp/mine"; session "$kit"
check "  one that can't tells the owner why, and starts" told "$tmp/mine"
bash_call_kit() { guard="$kit/.claude/hooks/commit-guard.sh"; bash_call "$commit -m x"; }
bash_call_kit
check "  and a commit there is denied, naming what is set" says "$tmp/mine"
session "$tmp/norepo"
check "a session in no repository: exit 0, silent" test $status = 0 -a -z "$out"
setup "$kit" --wrong
check "a wrong argument: 2" test $status = 2

# --- manifests.sh: the marketplace, the README and each plugin's manifest agree
mk="$tmp/market" pj=plugins/one/.claude-plugin/plugin.json mj=.claude-plugin/marketplace.json
market() {
  rm -rf "$mk"; mkdir -p "$mk/.claude-plugin" "$mk/plugins/one/.claude-plugin" "$mk/plugins/one/hooks"
  echo '{"name": "kit", "owner": {"name": "t"}, "description": "d", "plugins": [{"name": "one", "source": "./plugins/one", "description": "Does one."}]}' >"$mk/$mj"
  echo '{"name": "one", "description": "Does one.", "author": {"name": "t"}}' >"$mk/$pj"
  printf '| Plugin | What it does |\n|---|---|\n| [one](plugins/one) | Does one. |\n' >"$mk/README.md"
  echo '# one' >"$mk/plugins/one/README.md"
}
edit_json() { jq "$2" "$mk/$1" >"$tmp/j" && mv "$tmp/j" "$mk/$1"; }
manifests() { out=$("$root/tests/manifests.sh" "$mk" 2>&1); status=$?; }
refused() { test "$status" = 1 && grep -qF -- "$1" <<<"$out"; }
if command -v claude >/dev/null; then
  market; manifests
  check "manifests that agree pass, the missing version's warning and all ($out)" test $status = 0
  market; edit_json $pj '.version = "1.0.0"'; manifests
  check "a version in a plugin.json" refused 'has a "version"'
  market; edit_json $mj '.plugins[0].version = "1.0.0"'; manifests
  check "a version in a marketplace entry" refused 'one has a "version"'
  market; edit_json $pj '.description = "Does one!"'; manifests
  check "a description that differs" refused "one: the name or description"
  market; edit_json $pj '.no_such_field = 1'; manifests
  check "a validator warning other than version's" refused no_such_field
  market; edit_json $pj '.hooks = 3'; manifests
  check "a validator error" refused "error: "
  market; : >"$mk/README.md"; manifests
  check "no README row" refused "one has no row"
  market; cp -R "$mk/plugins/one" "$mk/plugins/two"; edit_json plugins/two/.claude-plugin/plugin.json '.name = "two"'; manifests
  check "a plugin with no marketplace entry" refused "two has no entry"
  market; rm -r "$mk/plugins/one"; manifests
  check "an entry with no plugin folder" refused "./plugins/one is no folder"
  market; echo '{' >"$mk/$pj"; manifests
  check "a manifest that isn't JSON" refused "isn't JSON"
fi
mkdir "$tmp/noclaude"; market
for c in bash dirname jq sed grep; do ln -s "$(command -v $c)" "$tmp/noclaude/$c"; done
out=$(PATH=$tmp/noclaude "$root/tests/manifests.sh" "$mk" 2>&1); status=$?
check "without claude it fails: nothing was validated" refused "validate . didn't succeed"

echo "tooling tests: $checks checks, $failures failures"
[[ $failures == 0 ]]
