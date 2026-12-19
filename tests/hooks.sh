#!/usr/bin/env bash
# Offline tests for the plugins' hook scripts; safe-cleanup's are in tests/safe-cleanup.sh, which this runs too.
# Run: tests/hooks.sh
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1"; fi; }

# --- yubikey-otp-guard
otp="$root/plugins/yubikey-otp-guard/hooks/block-otp.sh"
out=$(jq -n '{prompt: "fix the build"}' | "$otp")
check "an ordinary prompt passes" test -z "$out"
code=$(printf 'c%.0s' {1..44})
out=$(jq -n --arg p "here: $code" '{prompt: $p}' | "$otp")
check "a prompt holding a key touch is blocked" test "$(jq -r .decision <<<"$out")" = block
check "  and the block message leaves the prompt out" test "$(jq -r '.hookSpecificOutput | "\(.hookEventName) \(.suppressOriginalPrompt)"' <<<"$out")" = "UserPromptSubmit true"
check "  nor does the hook's own output hold the code" test "${out/$code/}" = "$out"
out=$(jq -n --arg p "${code:0:43}" '{prompt: $p}' | "$otp")
check "43 modhex characters are not a key touch" test -z "$out"
out=$(jq -n --arg p $'x\n'"${code:0:43}"$'\t'"${code:0:43}" '{prompt: $p}' | "$otp")
check "  nor with the letter of a JSON escape before them" test -z "$out"
out=$(jq -n --arg p $'a \\ b\n'"$code"$'\nc' '{prompt: $p}' | "$otp")
check "a key touch on a line of its own is blocked" test "$(jq -r .decision <<<"$out")" = block
mkdir "$tmp/nojq"; for c in bash sed grep; do ln -s "$(command -v $c)" "$tmp/nojq/$c"; done
out=$(jq -n --arg p "$code" '{prompt: $p}' | PATH=$tmp/nojq "$(command -v bash)" "$otp")
check "a key touch is blocked without jq" test "$(jq -r .decision <<<"$out")" = block
out=$(echo 'not json' | "$otp"); status=$?
check "bad input lets the prompt through" test $status = 0 -a -z "$out"

# --- rust-target-sweep
sweep="$root/plugins/rust-target-sweep/hooks/rust-target-sweep.sh"
p="$tmp/proj"; inc="$p/target/debug/incremental"
mkdir -p "$inc/old_crate/s-old" "$inc/live/s-new" "$inc/live/s-old"
touch "$p/Cargo.toml"
touch -t 202001010000 "$inc/old_crate/s-old" "$inc/old_crate" "$inc/live/s-old"
CLAUDE_PROJECT_DIR=$p PATH="/usr/bin:/bin" "$sweep" --sync
check "a stale incremental session is deleted" test ! -e "$inc/live/s-old"
check "a fresh one is kept" test -d "$inc/live/s-new"
check "a stale crate folder left empty goes" test ! -e "$inc/old_crate"
check "the lock is released" test ! -e "$p/target/.rust-target-sweep.lock"
lk=$p/target/.rust-target-sweep.lock
mkdir -p "$inc/live/s-old3"; touch -t 202001010000 "$inc/live/s-old3"; : >"$lk"
CLAUDE_PROJECT_DIR=$p PATH="/usr/bin:/bin" "$sweep" --sync
check "a held lock skips the sweep, and stays" test -d "$inc/live/s-old3" -a -f "$lk"
touch -t 202001010000 "$lk"
CLAUDE_PROJECT_DIR=$p PATH="/usr/bin:/bin" "$sweep" --sync
check "a stale lock is taken over" test ! -e "$inc/live/s-old3" -a ! -e "$lk"
mkdir "$lk"; mkdir -p "$inc/live/s-old4"; touch -t 202001010000 "$inc/live/s-old4"
CLAUDE_PROJECT_DIR=$p PATH="/usr/bin:/bin" "$sweep" --sync
check "an older version's fresh folder lock is respected" test -d "$inc/live/s-old4" -a -d "$lk"
touch -t 202001010000 "$lk"
CLAUDE_PROJECT_DIR=$p PATH="/usr/bin:/bin" "$sweep" --sync
check "  and a stale one cleared" test ! -e "$inc/live/s-old4" -a ! -e "$lk"
mkdir -p "$inc/live/s-old2" "$p/.claude/hooks" && touch -t 202001010000 "$inc/live/s-old2" && touch "$p/.claude/hooks/target-sweep.sh"
CLAUDE_PROJECT_DIR=$p "$sweep" --sync
check "a project with its own sweep is skipped" test -d "$inc/live/s-old2"
CLAUDE_PROJECT_DIR="$tmp/none" "$sweep" --sync; status=$?
check "a project with no target/ is left alone" test $status = 0

# --- safe-cleanup
check "tests/safe-cleanup.sh" "$root/tests/safe-cleanup.sh"

echo "test hooks: $checks checks, $failures failures"
[[ $failures == 0 ]]
