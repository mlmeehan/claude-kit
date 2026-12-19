#!/usr/bin/env bash
# PreToolUse (Bash): ask before a command that can lose git work, listing what would go. cleanup_guard.py, beside this,
# reads the command and looks at the repository; this only spares every other command the start of a python3.
# Any error of its own, or no python3, exits 0 with no output: the command goes through the usual permissions.
input=$(cat 2>/dev/null) || exit 0
case $input in
  *worktree*remove* | *branch*-* | *push*-* | *push*:* | *"rm "*-*) ;;
  *) exit 0 ;;
esac
command -v python3 >/dev/null 2>&1 || exit 0
python3 -I "$(dirname "$0")/cleanup_guard.py" <<<"$input" 2>/dev/null
exit 0
