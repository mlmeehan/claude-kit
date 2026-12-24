#!/usr/bin/env bash
# Every check: the marketplace and each plugin's manifest (tests/manifests.sh), ShellCheck, Python syntax, the
# personal-data scan, the offline tests.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
fail=0
tests/manifests.sh || fail=1
if command -v shellcheck >/dev/null; then
  # Every shell script: the hooks, the plugins' bash commands, sourced libraries, the tests and this repo's own hooks,
  # Claude Code's and git's.
  scripts=()
  while IFS= read -r f; do scripts+=("$f"); done < <(grep -lE '^#!/usr/bin/env bash|^# shellcheck shell=bash' plugins/*/hooks/*.sh plugins/*/bin/* plugins/*/lib/*.sh tests/*.sh tests/*/*.sh .claude/hooks/*.sh .githooks/* 2>/dev/null)
  shellcheck -x "${scripts[@]}" || fail=1
else
  echo "shellcheck not installed: skipped"
fi
# Python syntax, as the oldest python3 users run (macOS ships 3.9): *.py and extensionless python scripts.
py=()
while IFS= read -r f; do
  case ${f##*/} in *.py) py+=("$f") ;; *.*) ;; *) head -n 1 "$f" | grep -q '^#!.*python' && py+=("$f") ;; esac
done < <(find plugins -type f ! -path '*/__pycache__/*' | sort)
if ((${#py[@]})); then
  python3 -I -c 'import ast, sys
bad = 0
for f in sys.argv[1:]:
    try:
        ast.parse(open(f, encoding="utf-8").read(), f, feature_version=(3, 9))
    except SyntaxError as e:
        print(f"{f}:{e.lineno}: {e.msg}"); bad = 1
sys.exit(bad)' "${py[@]}" || fail=1
  if command -v ruff >/dev/null; then
    ruff check --isolated --no-cache --quiet --output-format concise --target-version py39 --select E9,F63,F7,F82 "${py[@]}" || fail=1
  fi
fi
tests/privacy.sh || fail=1
tests/tooling.sh || fail=1
tests/hooks.sh || fail=1
tests/batch/run.sh || fail=1
[[ $fail == 0 ]] && echo "all checks passed"
exit $fail
