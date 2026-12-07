#!/usr/bin/env bash
# Every check: the marketplace and each plugin validated (errors fail; the warning for no `version` is by design), ShellCheck, the offline tests.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 2
fail=0
claude plugin validate . || fail=1
for p in plugins/*/; do claude plugin validate "$p" || fail=1; done
if command -v shellcheck >/dev/null; then
  # Every shell script: the hooks, the plugins' bash commands, sourced libraries and the tests.
  scripts=()
  while IFS= read -r f; do scripts+=("$f"); done < <(grep -lE '^#!/usr/bin/env bash|^# shellcheck shell=bash' plugins/*/hooks/*.sh plugins/*/bin/* plugins/*/lib/*.sh tests/*.sh tests/*/*.sh 2>/dev/null)
  shellcheck -x "${scripts[@]}" || fail=1
else
  echo "shellcheck not installed: skipped"
fi
tests/hooks.sh || fail=1
tests/batch/run.sh || fail=1
[[ $fail == 0 ]] && echo "all checks passed"
exit $fail
