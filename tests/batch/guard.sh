#!/usr/bin/env bash
# Tests the batch plugin's hooks/batch-guard.sh, its per-role Bash hook. Run: tests/batch/guard.sh
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
guard=$plugin/hooks/batch-guard.sh
# The builder's limit is the project's; the test's project sets one.
echo 'BATCH_BUILDER_DENY=cargo[[:space:]]+test[^;&|]*--workspace|npm[[:space:]]+run[[:space:]]+test:e2e' >"$BATCH_ROOT/.claude/batch.env"
export BATCH_PANEL_PORT=8799
pass=0 fail=0
check() { # role want(0|2) command; a role "other" is an agent of another plugin
    local got type=batch:batch-$1
    [[ $1 != other ]] || type=Explore
    jq -n --arg c "$3" --arg t "$type" '{agent_type: $t, tool_input: {command: $c}}' | "$guard" 2>/dev/null
    got=$?
    if [[ $got == "$2" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $1 '$3' exit $got, want $2"; fi
}
check builder 2 'batch-gate'
check builder 2 'cargo test --workspace --locked'
check builder 0 'cargo test -p engine turn_'
check builder 0 'cargo clippy -p host --all-targets'
check builder 2 'cd web && npm run test:e2e'
check builder 0 'cd web && npx playwright test tests/login.spec.ts'
check builder 2 'git push origin batch-7/leaf-12'
check builder 2 'gh pr create --fill'
check builder 2 'batch-gh pr create --fill'
check builder 2 'batch-land 9 abc'
check builder 0 'git commit -m "GH #12: x"'
check gater 0 'batch-gate'
check gater 0 'cargo test --workspace --locked'
check gater 0 'git push origin 12-batch-7'
check gater 2 'gh pr merge 500'
check gater 2 'batch-gh pr ready 500'
check reader 2 'git -C /x commit -m y'
check reader 2 'git worktree add ../x'
check reader 2 'gh pr edit 1 --body x'
check reader 2 'batch-gh pr edit 1 --body x'
check reader 0 'git log --oneline origin/main..HEAD'
check reader 0 'batch-gh issue edit 12 --add-label ready-for-agent'
check runner 2 'cargo build'
check runner 0 'batch-id --claim 2031-02-03-1'
check runner 2 'npm ci'
check runner 0 'batch-land 500 0123456789012345678901234567890123456789'
check runner 0 'batch-land --hold 500'
check runner 0 'git merge --no-ff batch-7/leaf-12'
check runner 2 'gh pr merge 9 --squash'
check runner 2 'batch-gh pr ready 9'
check runner 2 'gh pr ready 9 --undo'
check runner 0 'batch-gh pr create --draft --fill'
check builder 2 'batch-land 9 1'
check runner 0 "batch-panel ask --issue 7 --questions '[]'"
check runner 0 'batch-panel answered --issues 7 9'
check runner 2 'curl -X POST http://localhost:8799/api/answer'
check reader 2 'curl 127.0.0.1:8799/'
check runner 2 'batch-panel serve'
check builder 2 'cat ~/.local/state/batch/testproj/panel.json'
check runner 0 'batch-leaf clear 2031-02-03-1 12 --into 1-batch-2031-02-03-1'
check runner 2 'batch-leaf drop batch-2031-02-03-1/unfinished-12'
check runner 2 'git worktree remove --force /x/leaf'
check builder 2 'git -C /x worktree remove -f /x/leaf'
check runner 0 'git worktree remove /x/int'
check runner 2 'git branch -D batch-7/leaf-12'
check builder 2 'git -C /x branch -D batch-7/unfinished-12'
check runner 0 'git branch -D 12-batch-7'
check reader 2 'gh issue view 12'
check runner 2 'cd /w && gh pr checks 9'
# shellcheck disable=SC2016 # the command is the text the guard reads
check builder 2 'x=$(gh api user)'
check runner 0 'batch-gh pr checks 9 --json name,bucket'
check runner 0 'git push origin gh-pages'
check other 0 'batch-gate'
check runner 2 'make test'
check runner 0 'batch-wt-setup'
check builder 0 'batch-wt-setup'
check reader 2 'batch-gh pr merge 9'
if echo '{}' | "$guard"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: empty input"; fi
if echo 'not json' | "$guard"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: bad input"; fi
echo "test guard: $pass passed, $fail failed"
[[ $fail == 0 ]]
