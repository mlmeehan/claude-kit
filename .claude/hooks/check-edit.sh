#!/usr/bin/env bash
# PostToolUse (Edit|Write|MultiEdit): check the one file Claude just changed in this project, picking the checker by
# extension or, for a file without one (the plugins' bin/ scripts), by its shebang, and hand any problem back to Claude
# as {"decision": "block", "reason": ...} so it sees and fixes it. Silent when clean. A missing checker is skipped, and
# any failure of its own exits 0 with no output, so it never breaks a session.
#   bash          bash -n, then shellcheck -x (the repo's .shellcheckrc applies)
#   python        ruff: syntax errors and undefined names only, as Python 3.9; else the ast module
#   workflow .js  parsed as the Workflow runtime runs it, an async function body, plus the calls the runtime refuses
#   .js .cjs .mjs node --check
#   .json         jq empty
input=$(cat 2>/dev/null) || exit 0
PATH=/opt/homebrew/bin:/usr/local/bin:$PATH
for d in /Library/Frameworks/Python.framework/Versions/*/bin "${HOME:-/nonexistent}/.local/bin"; do
  [[ -d $d ]] && PATH=$PATH:$d
done
have() { command -v "$1" >/dev/null 2>&1; }
have jq || exit 0
f=$(jq -r '.tool_input.file_path // empty' <<<"$input" 2>/dev/null) || exit 0
cwd=$(jq -r '.cwd // empty' <<<"$input" 2>/dev/null) || exit 0
[[ -n $f && -f $f ]] || exit 0
# Only this project's files (worktrees under .claude/worktrees/ included): not a scratch file elsewhere.
inside=0
for root in "${CLAUDE_PROJECT_DIR:-}" "$cwd"; do
  [[ -n $root && $f == "${root%/}"/* ]] && inside=1
done
((inside)) || exit 0
case $f in */.git/* | */node_modules/*) exit 0 ;; esac

b=${f##*/} kind=
case $b in
  *.sh | *.bash) kind=bash ;;
  *.py) kind=py ;;
  *.js) case $f in */workflows/*) kind=workflow ;; *) kind=js ;; esac ;;
  *.cjs | *.mjs) kind=js ;;
  *.json) kind=json ;;
  *.*) ;;
  *)
    line1=$(head -n 1 "$f" 2>/dev/null) || exit 0
    case $line1 in
      '#!'*bash* | '#!'*/sh | '#!'*' sh' | '# shellcheck shell=bash'*) kind=bash ;;
      '#!'*python*) kind=py ;;
    esac ;;
esac

out=
case $kind in
  bash)
    out=$(bash -n "$f" 2>&1)
    # From the script's folder, so the .shellcheckrc's source-path=SCRIPTDIR and `-x` find what it sources.
    [[ -z $out ]] && have shellcheck && out=$(cd "${f%/*}" && shellcheck -x -f gcc "$f" 2>&1) ;;
  py)
    if have ruff; then
      out=$(ruff check --isolated --no-cache --quiet --output-format concise --target-version py39 \
        --select E9,F63,F7,F82 "$f" 2>&1)
    elif have python3; then
      out=$(python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read(), sys.argv[1], feature_version=(3, 9))' "$f" 2>&1)
    fi ;;
  workflow)
    # `node --check` rejects a valid Workflow script (its top-level return), so parse it as the runtime runs it.
    # shellcheck disable=SC2016 # JavaScript, not shell
    have node && out=$(node -e '
      const fs = require("fs"), f = process.argv[1], src = fs.readFileSync(f, "utf8")
      if (!/^(\s*(\/\/[^\n]*|\/\*[\s\S]*?\*\/))*\s*export const meta\s*=/.test(src)) console.log(`${f}:1: export const meta must be the first statement`)
      const AF = Object.getPrototypeOf(async function () {}).constructor
      try { new AF("args", "agent", "parallel", "pipeline", "phase", "log", src.replace(/^export const meta/m, "const meta")) }
      catch (e) { console.log(`${f}: ${e.name}: ${e.message}`) }
      // The runtime makes these throw (a relaunch must replay the same agent() calls) or refuses the script.
      src.split("\n").forEach((l, i) => {
        if (/^\s*(\/\/|\*)/.test(l)) return
        if (/\b(Date\.now|Math\.random)\s*\(|\bnew Date\(\s*\)|\bimport\s*\(|\brequire\s*\(/.test(l))
          console.log(`${f}:${i + 1}: not allowed in a Workflow script (Date.now, Math.random, new Date(), import(), require): ${l.trim()}`)
      })
    ' "$f" 2>&1) ;;
  js) have node && out=$(node --check "$f" 2>&1) ;;
  json) out=$(jq empty "$f" 2>&1) ;;
esac
[[ -z $out ]] && exit 0
out=$(printf '%s\n' "$out" | head -n 40)
jq -n --arg r "$f: the $kind check found problems in the file you just changed; fix them:
$out" '{decision: "block", reason: $r}' 2>/dev/null
exit 0
