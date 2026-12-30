#!/usr/bin/env bash
# PreToolUse (Edit, Write, MultiEdit, NotebookEdit) for the batch workflow's role agents, and any other subagent of a
# session one of them is running in (lib/guard.sh): it refuses a write to what the owner alone sets, which the Bash
# guard (batch-guard.sh) can't see a file tool write:
#   - a .claude folder, or a file or folder named .claude: the project's (the batch settings, Claude Code's settings and
#     hooks), the home folder's (Claude Code's own) or any other. A build worktree's own, under BATCH_WORKTREES, is
#     the PR's, which the owner's paths hold for the owner (batch-land --owner): allowed;
#   - the settings file (BATCH_SETTINGS, else .claude/batch.env in the main checkout) and the App's (BATCH_APP_ENV);
#   - the state folder (BATCH_STATE): the panel's answers, the App's token, the step marks.
# Paths are compared resolved (symlinks, .., a relative path from the call's cwd) and ignoring case, as macOS's
# filesystem folds it. It passes everything else at once: the owner's own thread always.
#
#   batch-files.sh < hook input JSON
#
# Exits 2 with the reason on stderr to refuse, 0 otherwise. Input it can't read (a path that isn't a string too: it
# names no file, and read as text it would be a relative one, refused when the cwd is under a .claude), and its own
# errors, pass: the Bash guard and GitHub's ruleset still stand (the plugin's README, Safety).
set -uo pipefail
input=$(cat)
here=$(cd "$(dirname "$(realpath "${BASH_SOURCE[0]}")")" && pwd)
# shellcheck source=../lib/guard.sh
. "$here/../lib/guard.sh" 2>/dev/null || exit 0
batch_guard_role
[[ -n $role ]] || exit 0
path=$(jq -r '.tool_input | (.file_path | strings) // (.notebook_path | strings) // empty' <<<"$input" 2>/dev/null) || exit 0
[[ -n $path ]] || exit 0
cwd=$(jq -r '.cwd // empty' <<<"$input" 2>/dev/null)
[[ -z $cwd ]] || cd "$cwd" 2>/dev/null || true
# The project's settings, for the main checkout, the settings file and the worktrees. With none, every .claude is
# refused and the rest isn't known.
# shellcheck source=../lib/common.sh
if . "$here/../lib/common.sh" 2>/dev/null; then
    settings=${BATCH_SETTINGS:-$BATCH_ROOT/.claude/batch.env}
else
    settings='' BATCH_WORKTREES='' BATCH_STATE='' BATCH_APP_ENV=''
fi
why=$(python3 -I - "$path" "$PWD" "${BATCH_WORKTREES:-}" "$settings" "${BATCH_APP_ENV:-}" "${BATCH_STATE:-}" "$batch_sessions" <<'PY' 2>/dev/null
import os, sys
path, cwd, worktrees, *owned = sys.argv[1:]
real = lambda p: os.path.normcase(os.path.realpath(os.path.join(cwd, os.path.expanduser(p)))).lower()
p = real(path)
under = lambda d: bool(d) and (p == real(d) or p.startswith(real(d).rstrip("/") + "/"))
for f in owned:
    if under(f):
        print("the batch settings, the App's and the state folder are the owner's: write none")
        sys.exit()
if worktrees and under(worktrees):
    # Inside a worktree (the first part below the folder), its .claude is its PR's.
    parts = p[len(real(worktrees).rstrip("/")):].strip("/").split("/")
    claude = parts[0] == ".claude"
else:
    claude = ".claude" in p.split("/")
if claude:
    print("a .claude folder is the owner's: write none (a build worktree's own is the PR's)")
PY
) || exit 0
[[ -z $why ]] && exit 0
echo "batch-files ($role): $why: $path (batch-runbook)" >&2
exit 2
