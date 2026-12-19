#!/usr/bin/env bash
# shellcheck disable=SC2016 # the fixtures and bash -c bodies are meant literally
# Offline tests for the repo's own Claude Code tooling: the hooks in .claude/hooks/, tests/privacy.sh and
# tests/manifests.sh, each run against a scratch repository. Run: tests/tooling.sh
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

# --- commit-guard.sh: deny a commit that would publish personal data
guard="$root/.claude/hooks/commit-guard.sh"
commit="git com""mit"
bash_call() { out=$(jq -n --arg c "$1" --arg d "$repo" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}' | CI=1 "$guard"); }
bash_call "$commit -m x"
check "a clean commit passes" test -z "$out"
bash_call "ls -la"
check "an ordinary command passes" test -z "$out"
bash_call "$commit --no-verify -m x"
check "--no-verify is denied" denied
bash_call "$commit -n -m x"
check "-n is denied" denied
bash_call "$commit -m x"$'\n'"git log --oneline -n 5"
check "a later line's -n doesn't count" test -z "$out"
bash_call "$commit -m \"\$(cat <<'EOF'"$'\n'"Refuse a commit with --no-verify, and don't allow -n"$'\n'"EOF"$'\n'")\""
check "a message that mentions --no-verify passes" test -z "$out"
bash_call "git add -A && $commit -m x"
check "add -A && commit, with an untracked leak: denied" denied
check "  naming the file" grep -q 'leak.txt:1' <<<"$out"
bash_call "git add clean.txt && $commit -m x"
check "add of a clean file && commit: passes" test -z "$out"
git -C "$repo" add leak.txt
bash_call "cd . && $commit -m x"
check "a staged leak inside a compound command: denied" denied
out=$(echo 'not json' | "$guard"); status=$?
check "bad input: exit 0, silent" test $status = 0 -a -z "$out"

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
