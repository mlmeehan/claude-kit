#!/usr/bin/env bash
# tests/batch/affected.sh [--list] [FILE...]: run only the tests that cover FILEs (default: what `git diff HEAD` names,
# plus new files under plugins/ and tests/), instead of all of tests/run.sh. --list prints the choice without running it.
#   workflows/*.js, agents/*, reference/*, tests/batch/workflow.cjs    node tests/batch/workflow.cjs, which also holds this file to
#     and tests/batch/affected.sh                                      the scripts it and the other batch tests run
#   plugins/batch/README.md                                            workflow.cjs and capacity.sh, which read it
#   bin/batch-<x>, hooks/batch-<x>.sh                                  tests/batch/<x>.sh, else every batch test;
#                                                                      plus workflow.cjs for the scripts it runs, and
#                                                                      each other test that runs the script itself (one that
#                                                                      reaches it through another script isn't picked):
#     bin/batch-land                                                     panel.sh
#     bin/batch-settings                                                 branch.sh
#     bin/batch-tally                                                    bucket.sh, defects.sh and escalations.sh
#     bin/batch-retro                                                    defects.sh
#     hooks/batch-guard.sh                                               files.sh
#   tests/batch/<x>.sh                                                 that test, and workflow.cjs, which reads what it runs
#   tests/batch/round.py                                               tally.sh, which writes its whole round with it
#   lib/*, hooks/hooks.json, env.sh, run.sh, any other batch file       every batch test (tests/batch/run.sh)
#   plugins/<p>/.claude-plugin/*, .claude-plugin/*, README.md,
#     tests/manifests.sh                                               tests/manifests.sh
#   the other plugins, tests/hooks.sh                                  tests/hooks.sh
#   .claude/hooks/*, .githooks/*, tests/privacy.sh, .gitleaks.toml     tests/tooling.sh
# A batch script with no test of its own runs them all, since other tests call it. Finish a round with tests/run.sh.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
top=$(cd "$here/../.." && pwd)
list=0
if [[ ${1:-} == --list ]]; then list=1; shift; fi
if (($# == 0)); then
  while IFS= read -r f; do set -- "$@" "$f"; done < <(cd "$top" && {
    git diff --name-only HEAD
    git ls-files --others --exclude-standard -- plugins tests
  } 2>/dev/null)
fi
picks=()
add() {
  local p
  for p in ${picks[@]+"${picks[@]}"}; do [[ $p == "$1" ]] && return; done
  picks+=("$1")
}
for f in "$@"; do
  f=${f#"$top"/} f=${f#./}
  case $f in
    plugins/batch/workflows/*.js | plugins/batch/agents/* | plugins/batch/reference/* | tests/batch/workflow.cjs | tests/batch/affected.sh) add workflow.cjs ;;
    plugins/batch/README.md) add workflow.cjs; add capacity.sh ;;
    plugins/batch/bin/batch-* | plugins/batch/hooks/batch-*.sh)
      b=${f##*/} t=${f##*/batch-} t=${t%.sh}.sh
      if [[ $t != env.sh && $t != run.sh && -f $here/$t ]]; then add "$t"; else add ALL; fi
      case $b in
        batch-land) add panel.sh ;;
        batch-settings) add branch.sh ;;
        batch-tally) add bucket.sh; add defects.sh; add escalations.sh ;;
        batch-retro) add defects.sh ;;
        batch-guard.sh) add files.sh ;;
      esac
      case $b in batch-land | batch-runbook | batch-jev | batch-panel | batch-guard.sh) add workflow.cjs ;; esac ;;
    plugins/*/.claude-plugin/* | .claude-plugin/* | README.md | tests/manifests.sh) add manifests.sh ;;
    tests/batch/round.py) add tally.sh ;;
    tests/batch/env.sh | tests/batch/run.sh | plugins/batch/*) add ALL ;;
    tests/batch/*.sh) [[ -f $here/${f##*/} ]] && add "${f##*/}"; add workflow.cjs ;;
    plugins/* | tests/hooks.sh | tests/safe-cleanup.sh) add hooks.sh ;;
    .claude/hooks/* | .githooks/* | tests/privacy.sh | tests/tooling.sh | .gitleaks.toml) add tooling.sh ;;
  esac
done
if ((${#picks[@]} == 0)); then echo "affected: no test covers: ${*:-nothing changed}"; exit 0; fi
# Every batch test covers the single ones.
if [[ " ${picks[*]} " == *" ALL "* ]]; then
  keep=(ALL)
  for p in "${picks[@]}"; do case $p in manifests.sh | hooks.sh | tooling.sh) keep+=("$p") ;; esac; done
  picks=("${keep[@]}")
fi
if ((list)); then printf '%s\n' "${picks[@]}" | sed 's|^ALL$|tests/batch/run.sh|'; exit 0; fi
fail=0
for p in "${picks[@]}"; do
  echo "== $p"
  case $p in
    ALL) "$here/run.sh" || fail=1 ;;
    manifests.sh | hooks.sh | tooling.sh) "$top/tests/$p" || fail=1 ;;
    *.cjs) node "$here/$p" || fail=1 ;;
    *) "$here/$p" || fail=1 ;;
  esac
done
exit $fail
