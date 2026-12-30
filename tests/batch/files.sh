#!/usr/bin/env bash
# Tests the batch plugin's hooks/batch-files.sh (the Edit and Write guard), the guards' session marks (lib/guard.sh:
# another subagent of a session running a batch step is guarded too), and the settings file's loading (lib/common.sh:
# only BATCH_ keys). Run: tests/batch/files.sh
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
files=$plugin/hooks/batch-files.sh
guard=$plugin/hooks/batch-guard.sh
pass=0 fail=0
ok() { if "${@:2}"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $1"; fi; }
p=$tmp/project
git init -q -b main "$p"
export BATCH_WORKTREES=$tmp/wt
mkdir -p "$p/src" "$BATCH_WORKTREES/12-batch-7/src" "$tmp/home"
# hook HOOK TYPE SESSION AGENT TOOL KEY PATH|COMMAND [CWD]: the hook's exit for one call (with unset set, the
# project's paths are left for the hook to find, as in a real session).
hook() {
    jq -n --arg t "$2" --arg s "$3" --arg a "$4" --arg n "$5" --arg k "$6" --arg v "$7" --arg d "${8:-$p}" \
        '{session_id: $s, agent_id: $a, tool_name: $n, cwd: $d, tool_input: {($k): $v}}
         + (if $t == "" then {} else {agent_type: $t} end)' | env ${unset:+-u BATCH_ROOT -u BATCH_WORKTREES -u BATCH_PROJECT} "$1" 2>/dev/null
}
# write WANT PATH [TYPE] [CWD] [TOOL] [SESSION]: the files guard's exit for a write of PATH.
write() {
    local got tool=${5:-Write} key=file_path
    [[ $tool == NotebookEdit ]] && key=notebook_path
    hook "$files" "${3-batch:batch-builder}" "${6:-w1}" a1 "$tool" "$key" "$2" "${4:-$p}"
    got=$?
    if [[ $got == "$1" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: write ${3-batch:batch-builder} $2 exit $got, want $1"; fi
}
# The settings file, Claude Code's own and any .claude: refused, however the path is spelled.
write 2 "$p/.claude/batch.env"
write 2 "$p/.claude/settings.json"
write 2 "$p/.Claude/settings.json"
write 2 .claude/settings.local.json
write 2 "$p/src/../.claude/hooks/x.sh"
write 2 "$tmp/home/.claude/settings.json"
write 2 "$p/.claude"
ln -s "$p/.claude" "$p/cfg"
write 2 "$p/cfg/settings.json"
write 2 "$p/.claude/settings.json" batch:batch-gater
write 2 "$p/.claude/x.ipynb" batch:batch-builder "$p" NotebookEdit
write 2 "$p/.claude/batch.env" batch:batch-builder "$p" MultiEdit
write 2 "$p/.claude/batch.env" batch:batch-builder "$p" Edit
# The settings file elsewhere, the App's, the state folder.
cp "$p/.claude/batch.env" "$tmp/elsewhere.env"
BATCH_SETTINGS=$tmp/elsewhere.env write 2 "$tmp/elsewhere.env"
BATCH_APP_ENV=$tmp/app.env write 2 "$tmp/app.env"
write 2 "$tmp/xdg/batch/testproj/panel.json"
write 2 "$tmp/xdg/batch/sessions/w1/a1"
# A build worktree's own .claude is its PR's; the rest of the project is the builder's.
write 0 "$BATCH_WORKTREES/12-batch-7/.claude/skills/x/SKILL.md"
write 0 "$BATCH_WORKTREES/12-batch-7/src/a.rs"
write 0 "$p/src/main.rs"
write 0 src/new.rs
write 2 "$BATCH_WORKTREES/.claude/settings.json"
mkdir -p "$BATCH_WORKTREES/12-batch-8"
ln -s "$p/.claude" "$BATCH_WORKTREES/12-batch-8/.claude"
write 2 "$BATCH_WORKTREES/12-batch-8/.claude/batch.env"
# A real worktree where the plugin puts them by default (<project>-worktrees beside the main checkout), the call's cwd
# inside it: its own .claude is its PR's, the main checkout's isn't.
git -C "$p" commit -q --allow-empty -m x
wt=$tmp/project-worktrees/1-batch-2031-02-03-1
git -C "$p" worktree add -q -b 1-batch-2031-02-03-1 "$wt"
real() { unset=1 write "$@"; }
real 0 "$wt/.claude/skills/x/SKILL.md" batch:batch-builder "$wt"
real 0 .claude/settings.json batch:batch-builder "$wt"
real 2 "$p/.claude/batch.env" batch:batch-builder "$wt"
real 2 ../../project/.claude/settings.json batch:batch-builder "$wt"
# No settings to read (a folder in no repository): every .claude is refused, the rest passes.
mkdir -p "$tmp/norepo"
write 2 "$tmp/norepo/.claude/x" batch:batch-builder "$tmp/norepo"
write 0 "$tmp/norepo/src/x" batch:batch-builder "$tmp/norepo"
# Others pass: the owner's own thread, another plugin's agent in a session running no batch step.
write 0 "$p/.claude/batch.env" '' "$p" Write other
write 0 "$p/.claude/batch.env" Explore "$p" Write other
# Input it can't read passes.
for i in 'not json' '{}' '{"agent_type": "batch:batch-builder"}' '{"agent_type": "batch:batch-builder", "tool_input": {"file_path": 5}}'; do
    printf '%s' "$i" | "$files" 2>/dev/null
    ok "input $i passes" test $? = 0
done
# A path that isn't a string names no file: it passes in any folder, a .claude one too, and hides no path beside it.
# The same name as a string is a file there, refused.
raw() { jq -nc --arg d "$p/.claude" --argjson i "$1" '{agent_type: "batch:batch-builder", cwd: $d, tool_input: $i}' | "$files" 2>/dev/null; }
for i in '{"file_path": 5}' '{"file_path": true}' '{"notebook_path": 5}'; do
    raw "$i"
    ok "input $i passes from inside .claude" test $? = 0
done
raw "$(jq -nc --arg f "$p/.claude/x.ipynb" '{file_path: 5, notebook_path: $f}')"
ok "a notebook in .claude beside a file_path that isn't a string: refused" test $? = 2
write 2 5 batch:batch-builder "$p/.claude"
write 2 settings.json batch:batch-builder "$p/.claude"
write 2 ../.claude/batch.env batch:batch-builder "$p/src"

# The session marks: another subagent is guarded only while a batch step runs in its session.
marks=$tmp/xdg/batch/sessions
bash_as() { hook "$guard" "$1" "$2" "$3" Bash command "$4"; }
bash_as Explore S1 b1 'batch-gh pr merge 9'
ok "another agent, no batch step in its session: passes" test $? = 0
bash_as batch:batch-builder S1 a1 'ls'
ok "a batch step's Bash call marks its session" test -f "$marks/S1/a1"
bash_as Explore S1 b1 'batch-gh pr merge 9'
ok "then another agent of that session: a merge is refused" test $? = 2
bash_as Explore S1 b1 'batch-bucket --pull'
ok "  the round records' bucket too" test $? = 2
bash_as Explore S1 b1 'grep BATCH_S3_KEY_CMD /x/batch.env'
ok "  and what prints its credentials" test $? = 2
bash_as general-purpose S1 b2 'batch-land 12 0123456789012345678901234567890123456789'
ok "and batch-land" test $? = 2
bash_as general-purpose S1 b2 'git push origin HEAD:main'
ok "and a push to main" test $? = 2
bash_as general-purpose S1 b2 'echo x > .claude/batch.env'
ok "and a write into .claude" test $? = 2
bash_as general-purpose S1 b2 'gh pr view 9'
ok "but a bare gh passes (it isn't one of the batch roles)" test $? = 0
bash_as general-purpose S1 b2 'cargo test -p engine'
ok "and an ordinary command passes" test $? = 0
hook "$files" general-purpose S1 b2 Write file_path "$p/.claude/settings.json"
ok "its write into .claude is refused" test $? = 2
hook "$files" general-purpose S1 b2 Write file_path "$p/src/x.rs"
ok "its write elsewhere passes" test $? = 0
bash_as Explore S2 b1 'batch-gh pr merge 9'
ok "another session's agent passes" test $? = 0
bash_as '' S1 '' 'batch-gh pr merge 9'
ok "the owner's own thread passes, even in that session" test $? = 0
bash_as my-agent S1 '' 'batch-gh pr merge 9'
ok "and so does a --agent session's own thread (an agent_type, no agent_id)" test $? = 0
hook "$guard" batch:batch-builder S3 a3 Agent prompt 'look around'
ok "a batch step's Agent call marks its session" test -f "$marks/S3/a3"
bash_as Explore S3 b3 'batch-gh pr ready 9'
ok "and the agent it starts is guarded" test $? = 2
hook "$files" batch:batch-builder S4 a4 Write file_path "$p/src/x.rs"
ok "a batch step's Write marks its session" test -f "$marks/S4/a4"
jq -n '{session_id: "S1", agent_id: "a1", agent_type: "batch:batch-builder"}' | "$guard" stop
ok "its SubagentStop unmarks it" test ! -e "$marks/S1"
bash_as Explore S1 b1 'batch-gh pr merge 9'
ok "after which the session's other agents pass" test $? = 0
touch -t 202001010000 "$marks/S3/a3"
bash_as Explore S3 b3 'batch-gh pr ready 9'
ok "a mark older than 12 hours is a dead session's: passes" test $? = 0
bash_as batch:batch-builder '../x' 'a/b' 'ls'
ok "ids that aren't ids mark nothing" bash -c "[[ ! -e '$tmp/xdg/batch/x' && -z \$(find '$marks' -name b) ]]"
echo '{"session_id": 5}' | "$guard" stop
ok "a stop it can't read passes" test $? = 0

# The settings file: only BATCH_ keys are exported.
printf 'BATCH_GATE=make check\nBATCH_TEST_ONLY=1\nFILES_TEST_KEY=1\nGH_TOKEN=x\nbatch_lower=1\n' >"$p/.claude/batch.env"
# shellcheck source=../../plugins/batch/lib/common.sh
out=$(cd "$p" && unset GH_TOKEN FILES_TEST_KEY && . "$plugin/lib/common.sh" && echo "${BATCH_GATE:-}|${BATCH_TEST_ONLY:-}|${FILES_TEST_KEY-unset}|${GH_TOKEN-unset}|${batch_lower-unset}")
ok "batch.env exports its BATCH_ keys, and no other ($out)" test "$out" = "make check|1|unset|unset|unset"

echo "test files: $pass passed, $fail failed"
[[ $fail == 0 ]]
