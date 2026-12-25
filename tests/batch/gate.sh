#!/usr/bin/env bash
# Tests batch-gate: with no argument (the gater's and the owner's run by hand), BATCH_GATE alone, and BATCH_PR_GATE run
# before it, both logged; and the Gate step's --into BRANCH --at SHA, a detached run per sha in a scratch repository with
# a bare origin and the branch's worktree. Every run it starts is stopped before it ends, and none is left behind.
set -uo pipefail
tmp=$(cd "$(mktemp -d)" && pwd -P)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
# stop_runs: kills every gate run a record names (its process group), and anything else running from $tmp.
stop_runs() {
    local p
    for p in $(cat "$tmp"/state/gate/*/*.json 2>/dev/null | jq -r '.pid // empty' 2>/dev/null); do kill -9 -- "-$p" 2>/dev/null; done
    pkill -9 -f "$tmp/" 2>/dev/null
}
trap 'stop_runs; rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1 (exit $rc; $(cat "$tmp/out"))"; fi; }
git init -q -b main "$tmp/repo" && git -C "$tmp/repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
export BATCH_SETTINGS=$tmp/batch.env BATCH_STATE=$tmp/state
gate() { # gate SETTINGS...: runs batch-gate in the repository with these settings lines
    printf '%s\n' "$@" >"$BATCH_SETTINGS"
    (cd "$tmp/repo" && "$root/batch-gate") >"$tmp/out" 2>&1
    rc=$?
}
log=$tmp/state/gate/main.log
gate 'BATCH_GATE=echo "unit: pass"'
check "a gate that passes: 0, gate: pass" bash -c "[[ $rc == 0 ]] && grep -qx 'gate: pass' '$tmp/out'"
check "its output in the log" grep -qx 'unit: pass' "$log"
gate 'BATCH_GATE=echo "unit: fail"; exit 3'
check "a gate that fails: 1, its exit and its check lines" bash -c "[[ $rc == 1 ]] && grep -qx 'gate: fail (exit 3)' '$tmp/out' && grep -qx 'unit: fail' '$tmp/out'"
gate 'BATCH_JEV=0'
check "no gate set: 2" test $rc = 2
gate 'BATCH_PR_GATE=echo "pr-check: pass"; echo pr >>order' 'BATCH_GATE=echo gate >>order; echo "unit: pass"'
check "BATCH_PR_GATE runs first, then BATCH_GATE: 0" bash -c "[[ $rc == 0 ]] && [[ \$(cat '$tmp/repo/order') == \$'pr\ngate' ]]"
check "both logged, each under its name" bash -c "grep -q '^== BATCH_PR_GATE: ' '$log' && grep -q '^== BATCH_GATE: ' '$log' && grep -qx 'pr-check: pass' '$log' && grep -qx 'unit: pass' '$log'"
rm -f "$tmp/repo/order"
gate 'BATCH_PR_GATE=echo "check_x: fail"; exit 4' 'BATCH_GATE=echo gate >order; echo "unit: pass"'
check "a failed BATCH_PR_GATE fails the gate, named" bash -c "[[ $rc == 1 ]] && grep -qx 'gate: BATCH_PR_GATE fail (exit 4)' '$tmp/out' && grep -qx 'check_x: fail' '$tmp/out' && ! grep -qx 'gate: pass' '$tmp/out'"
check "  and ends it: BATCH_GATE isn't started" test ! -e "$tmp/repo/order"
check "  which the output says, and the log in one line, with why" bash -c "grep -qx 'gate: BATCH_GATE not run' '$tmp/out' && [[ \$(grep -cx '== BATCH_GATE not run: BATCH_PR_GATE failed (exit 4)' '$log') == 1 ]] && ! grep -q '^== BATCH_GATE: ' '$log'"
gate 'BATCH_PR_GATE=' 'BATCH_GATE=true'
check "an empty BATCH_PR_GATE is none" bash -c "[[ $rc == 0 ]] && ! grep -q BATCH_PR_GATE '$log'"

# --into BRANCH --at SHA.
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
r=$tmp/r w=$tmp/wt br=1-batch-2031-02-03-1
export BATCH_ROOT=$r
git init -q --bare -b main "$tmp/origin.git"
git init -q -b main "$r"
g() { git -C "$r" "$@"; }
gw() { git -C "$w" "$@"; }
echo base >"$r/tracked.txt"
g add -A && g commit -qm base && g remote add origin "$tmp/origin.git" && g push -q origin main
g worktree add -q -b "$br" "$w" main && gw push -q -u origin "$br"
# next: a new commit on the branch, pushed; its sha in $sha.
next() { gw commit -q --allow-empty -m "c$RANDOM" && gw push -q origin "$br" && sha=$(gw rev-parse HEAD); }
dir=$tmp/state/gate/$br
# cfg SETTINGS...: the settings file, these lines first, then a 1 s poll and a 20 s wait (the first line for a key counts).
cfg() { printf '%s\n' "$@" 'BATCH_GATE_POLL_S=1' 'BATCH_GATE_WAIT_S=20' >"$BATCH_SETTINGS"; }
# into SHA [ARG...]: batch-gate --into $br --at SHA, read through $(...) as the workflow's Bash call reads it, so a
# run that kept the caller's output open would hang it; the output in $tmp/out, the last line in $tmp/line, the time
# it took in $took.
into() {
    local t0=$SECONDS
    (cd "$r" && "$root/batch-gate" --into "$br" --at "$@") >"$tmp/out" 2>"$tmp/err" <<<"" &
    wait $!
    rc=$?
    took=$((SECONDS - t0))
    tail -n 1 "$tmp/out" >"$tmp/line"
}
# into_sub: the same, through a command substitution; a run that held it open is stopped after 8 s, failing the test
# rather than hanging it.
into_sub() {
    local t0=$SECONDS o dog
    (sleep 8; stop_runs) >/dev/null 2>&1 </dev/null &
    dog=$!
    o=$(cd "$r" && "$root/batch-gate" --into "$br" --at "$@" 2>"$tmp/err")
    rc=$?
    kill "$dog" 2>/dev/null
    wait "$dog" 2>/dev/null
    took=$((SECONDS - t0))
    printf '%s\n' "$o" >"$tmp/out"
    tail -n 1 "$tmp/out" >"$tmp/line"
}
is() { jq -e "$1" "$tmp/line" >/dev/null 2>&1 || { echo "  line: $(cat "$tmp/line"); err: $(cat "$tmp/err")" >&2; return 1; }; }
runs() { [[ -f $tmp/runs ]] && wc -l <"$tmp/runs" | tr -d ' ' || echo 0; }
pid_of() { jq -r .pid "$dir/$1.json"; }
gone() { ! kill -0 "-$1" 2>/dev/null; }
# shape: the last line is compact JSON, keys in order, and its crc is right two ways: <bytes>:<crc32> (zlib's) of the
# {"state","head","failed"} prefix as printed, and of JSON.stringify({state, head, failed}) of the parsed line.
cat >"$tmp/shape.py" <<'PY'
import json, subprocess, sys, zlib
line = open(sys.argv[1], "rb").read().rstrip(b"\n")
d = json.loads(line)
raw = line[:line.index(b',"why":')] + b"}"
js = subprocess.run(["node", "-e", "const d = JSON.parse(require('fs').readFileSync(0, 'utf8')); process.stdout.write(JSON.stringify({state: d.state, head: d.head, failed: d.failed}))"],
                    input=line, capture_output=True, check=True).stdout
want = f"{len(raw)}:{zlib.crc32(raw):08x}"
bad = []
if list(d) != ["state", "head", "failed", "why", "log", "crc"]: bad.append(f"keys {list(d)}")
if b"\n" in line or b'", "' in line or b'": ' in line: bad.append("not compact")
if js != raw: bad.append(f"JSON.stringify gives {js!r}, printed {raw!r}")
if d["crc"] != want: bad.append(f"crc {d['crc']}, want {want}")
if bad: sys.exit("  " + "; ".join(bad))
PY
shape() { python3 "$tmp/shape.py" "$tmp/line"; }
pass_gate="BATCH_GATE=echo run >>$tmp/runs; echo \"unit: pass\""
# A gate that waits while $tmp/slow is there.
slow_gate="BATCH_GATE=echo run >>$tmp/runs; while [ -f $tmp/slow ]; do sleep 0.1; done; echo \"unit: pass\""

cfg "$pass_gate"
next
into "$sha"
check "a gate that passes: pass at this sha, no why, its log" is ".state == \"pass\" and .head == \"$sha\" and .failed == [] and .why == \"\" and .log == \"$dir/$sha.log\""
check "exit 0" test "$rc" = 0
check "the JSON is the last line, compact, its keys in order, its crc right" shape
check "the log has the command and its output" bash -c "grep -q '^== BATCH_GATE: ' '$dir/$sha.log' && grep -qx 'unit: pass' '$dir/$sha.log'"
check "it ran once" test "$(runs)" = 1
into "$sha"
check "asked again for a finished sha: its record at once, not run again" bash -c "[[ $rc == 0 && $took -le 1 && \$(cat '$tmp/runs' | wc -l) -eq 1 ]] && jq -e '.state == \"pass\"' '$tmp/line' >/dev/null"
cfg 'BATCH_GATE=echo run >>'"$tmp"'/runs; echo "unit: fail"; exit 1'
into "$sha"
check "a finished sha answers its record even when the gate changed since" bash -c "[[ \$(cat '$tmp/runs' | wc -l) -eq 1 ]] && jq -e '.state == \"pass\"' '$tmp/line' >/dev/null"
into "$sha" --again
check "--again runs it again" is '.state == "fail" and .failed == ["unit"]'
check "  once more" test "$(runs)" = 2

cfg 'BATCH_GATE=echo "unit: fail"; echo "x: pass"; echo "lint: fail"; echo "unit: fail"; echo " indented: fail"; exit 3'
next
into "$sha"
check "a failure names its <check>: fail lines, in order, each once" is '.state == "fail" and .failed == ["unit", "lint"] and .why == ""'
cfg 'BATCH_GATE=echo nothing named; exit 4'
next
into "$sha"
check "a failure that names no check: exit N" is '.state == "fail" and .failed == ["exit 4"]'
cfg 'BATCH_GATE=echo "unit: fail"; exit 0'
next
into "$sha"
check "a fail line with exit 0 is a pass, as with no argument" is '.state == "pass" and .failed == []'
cfg 'BATCH_PR_GATE=echo "pr-x: fail"; exit 5' "BATCH_GATE=echo gate >>$tmp/order; echo \"unit: pass\""
rm -f "$tmp/order"
next
into "$sha"
check "a failed BATCH_PR_GATE: named, with its checks" is '.state == "fail" and .failed == ["BATCH_PR_GATE", "pr-x"]'
check "  and the run ends there: BATCH_GATE isn't started" test ! -e "$tmp/order"
check "  which the log says in one line, with why" bash -c "grep -q '^== BATCH_PR_GATE: ' '$dir/$sha.log' && [[ \$(grep -cx '== BATCH_GATE not run: BATCH_PR_GATE failed (exit 5)' '$dir/$sha.log') == 1 ]] && ! grep -q '^== BATCH_GATE: ' '$dir/$sha.log'"
cfg 'BATCH_PR_GATE=exit 5' 'BATCH_GATE=exit 6'
next
into "$sha"
check "one that names no check: BATCH_PR_GATE alone, and no exit of a gate that didn't run" is '.failed == ["BATCH_PR_GATE"]'
cfg 'BATCH_PR_GATE=touch untracked.out; exit 5' 'BATCH_GATE=true'
next
into "$sha"
check "the worktree is still checked after a failed BATCH_PR_GATE" is '.failed == ["BATCH_PR_GATE", "the gate changed the worktree"]'
rm -f "$w/untracked.out"
cfg "BATCH_PR_GATE=echo pr >>$tmp/order; echo \"pr-x: pass\"" "BATCH_GATE=echo gate >>$tmp/order; echo \"unit: fail\"; exit 1"
rm -f "$tmp/order"
next
into "$sha"
check "a BATCH_PR_GATE that passes is followed by BATCH_GATE, whose failure alone is named" bash -c "jq -e '.state == \"fail\" and .failed == [\"unit\"]' '$tmp/line' >/dev/null && [[ \$(cat '$tmp/order') == \$'pr\ngate' ]]"
check "  both logged, each under its name" bash -c "grep -q '^== BATCH_PR_GATE: ' '$dir/$sha.log' && grep -q '^== BATCH_GATE: ' '$dir/$sha.log' && ! grep -q 'not run' '$dir/$sha.log'"
cfg 'BATCH_GATE=printf "\033[31mürt ✓\033[0m: fail\r\n"; exit 1'
next
into "$sha"
check "a name keeps its UTF-8, loses colour codes and a CR" is '.failed == ["ürt ✓"]'
check "  and the crc covers its UTF-8 bytes, as JSON.stringify gives them" shape

# A slow gate: pending at the deadline; asked again, the same run is waited on, and its result answered.
cfg "$slow_gate" 'BATCH_GATE_WAIT_S=1'
: >"$tmp/runs"
touch "$tmp/slow"
next
into_sub "$sha"
check "a slow gate: pending when the wait is over, in time" bash -c "[[ $rc == 0 && $took -le 4 ]] && jq -e '.state == \"pending\" and .failed == [] and .head == \"$sha\" and .log != \"\"' '$tmp/line' >/dev/null"
check "  its crc right" shape
check "  the run goes on, detached, in a process group of its own" bash -c "p=\$(jq -r .pid '$dir/$sha.json'); kill -0 -- -\$p && [[ \$(ps -o pgid= -p \$p | tr -d ' ') == \$p ]]"
A=$sha pidA=$(pid_of "$sha")
into "$A"
check "asked again while it runs: pending again, still one run" bash -c "jq -e '.state == \"pending\"' '$tmp/line' >/dev/null && [[ \$(wc -l <'$tmp/runs') -eq 1 && \$(jq -r .pid '$dir/$A.json') == $pidA ]]"
into "$A" --again
check "--again while it runs: refused" is '.state == "refused" and (.why | startswith("running:"))'
cfg "$slow_gate" 'BATCH_GATE_WAIT_S=15'
(sleep 2; rm -f "$tmp/slow") &
into "$A"
check "asked again, it waits on the same run and answers its result" bash -c "jq -e '.state == \"pass\"' '$tmp/line' >/dev/null && [[ \$(wc -l <'$tmp/runs') -eq 1 && $took -ge 1 ]]"
wait

# A new sha supersedes a run still going for another: its process group is killed, its record superseded.
cfg "$slow_gate" 'BATCH_GATE_WAIT_S=1'
touch "$tmp/slow"
next
into "$sha"
A=$sha pidA=$(pid_of "$sha")
cfg "$slow_gate" 'BATCH_GATE_WAIT_S=20'
(cd "$r" && "$root/batch-gate" --into "$br" --at "$A") >"$tmp/waiter" 2>&1 &
waiter=$!
sleep 1
cfg "$slow_gate" 'BATCH_GATE_WAIT_S=1'
next
B=$sha
into "$B"
check "the new sha starts its own run" bash -c "jq -e '.state == \"pending\"' '$tmp/line' >/dev/null && [[ \$(jq -r .state '$dir/$B.json') == running ]]"
check "the old run is stopped, its whole process group" gone "$pidA"
check "  its record superseded" test "$(jq -r .state "$dir/$A.json")" = superseded
wait "$waiter"
check "a call waiting on the old run: refused, superseded" bash -c "tail -n 1 '$tmp/waiter' | jq -e '.state == \"refused\" and (.why | startswith(\"superseded:\"))' >/dev/null"
next
into "$A"
check "the superseded sha asked again: no result to give, so the checks, and HEAD moved" is '.state == "refused" and (.why | startswith("head-moved:"))'
# A run that died: no result, its process gone.
pidB=$(pid_of "$B")
kill -9 -- "-$pidB"
for _ in $(seq 50); do gone "$pidB" && break; sleep 0.1; done
gw reset -q --hard "$B" && gw push -q -f origin "$br"
into "$B"
check "a run whose process died: fail, the gate run died" is '.state == "fail" and .failed == ["the gate run died"]'
into "$B"
check "  recorded so: asked again, the same" is '.failed == ["the gate run died"]'
rm -f "$tmp/slow"
# A run that dies while this call waits on it (its own child): the same, at once.
# shellcheck disable=SC2016 # the gate's own $PPID, its runner
cfg 'BATCH_GATE=kill -9 $PPID; sleep 1'
next
into "$sha"
check "a run that dies while the call waits: fail, the gate run died, at once" bash -c "jq -e '.state == \"fail\" and .failed == [\"the gate run died\"]' '$tmp/line' >/dev/null && [[ $took -le 4 ]]"

# The worktree after the gate: a rewritten tracked file, or a commit, fails it.
cfg 'BATCH_GATE=echo changed >>tracked.txt; echo "unit: pass"'
next
into "$sha"
check "a gate that rewrites a tracked file: fail, the gate changed the worktree" is '.state == "fail" and .failed == ["the gate changed the worktree"]'
check "  what it changed is in the log" grep -q 'tracked.txt' "$dir/$sha.log"
gw checkout -q -- tracked.txt
cfg 'BATCH_GATE=git commit -q --allow-empty -m by-the-gate'
next
into "$sha"
check "a gate that commits: fail, the gate changed the worktree" is '.state == "fail" and .failed == ["the gate changed the worktree"]'
gw reset -q --hard "$sha"
cfg 'BATCH_GATE=touch untracked.out; echo "unit: fail"; exit 2'
next
into "$sha"
check "a failing gate that leaves a file: its names, then the change" is '.failed == ["unit", "the gate changed the worktree"]'
rm -f "$w/untracked.out"
# Someone else's push while it runs, as the repair of a stopped round's refused PR may make: the same, never a pass.
cfg "$slow_gate" 'BATCH_GATE_WAIT_S=1'
touch "$tmp/slow"
next
A=$sha
into "$A"
next
rm -f "$tmp/slow"
cfg "$slow_gate" 'BATCH_GATE_WAIT_S=15'
into "$A"
check "a push while the gate runs: that run fails, the gate changed the worktree" is '.state == "fail" and .failed == ["the gate changed the worktree"]'

# The preconditions: each refused, with no run started and no record.
cfg "$pass_gate"
: >"$tmp/runs"
next
touch "$w/stray"
into "$sha"
check "an untracked file in the worktree: refused, dirty" is '.state == "refused" and (.why | startswith("dirty:")) and .head == "'"$sha"'" and .log == ""'
check "  its crc right" shape
rm "$w/stray"
echo more >>"$w/tracked.txt"
into "$sha"
check "a changed tracked file: refused, dirty" is '.state == "refused" and (.why | startswith("dirty:"))'
gw checkout -q -- tracked.txt
echo ignored >"$w/.git-ignored" && echo '.git-ignored' >"$tmp/excl" && gw config core.excludesFile "$tmp/excl"
into "$sha"
check "an ignored file is fine" is '.state == "pass"'
next
gw commit -q --allow-empty -m local
into "$sha"
check "HEAD isn't the sha: refused, head-moved" is '.state == "refused" and (.why | startswith("head-moved:")) and (.why | contains("HEAD"))'
local_sha=$(gw rev-parse HEAD)
into "$local_sha"
check "origin/BRANCH isn't the sha: refused, head-moved" is '.state == "refused" and (.why | startswith("head-moved:")) and (.why | contains("origin/'"$br"'"))'
gw push -q origin "$br"
(cd "$r" && "$root/batch-gate" --into 9-batch-2031-02-03-1 --at "$local_sha") >"$tmp/out" 2>"$tmp/err"
rc=$?
tail -n 1 "$tmp/out" >"$tmp/line"
check "no worktree for the branch: refused, no-worktree" is '.state == "refused" and (.why | startswith("no-worktree:"))'
check "  none of them ran the gate or left a record" bash -c "[[ \$(wc -l <'$tmp/runs') -eq 1 && ! -e '$dir/$local_sha.json' ]] && ! ls '$tmp/state/gate/9-batch-2031-02-03-1/'*.json >/dev/null 2>&1"

# A fetch that fails is an error, not a refusal: exit 1, {"error"} the last line.
cfg "$pass_gate"
next
g remote set-url origin "$tmp/no-such-origin.git"
into "$sha"
check "a failed fetch: exit 1, with {error}" bash -c "[[ $rc == 1 ]] && jq -e 'keys == [\"error\"] and (.error | contains(\"fetch\"))' '$tmp/line' >/dev/null"
g remote set-url origin "$tmp/origin.git"

# The log rotation: the 5 newest runs of a branch, a record and a log each.
for _ in 1 2 3 4 5 6; do next; into "$sha"; done
check "the 5 newest runs kept, a record and a log each" bash -c "[[ \$(ls '$dir'/*.json | wc -l) -eq 5 && \$(ls '$dir'/*.log | wc -l) -eq 5 && -e '$dir/$sha.json' && -e '$dir/$sha.log' ]]"

# Usage: exit 2.
usage() { (cd "$r" && "$root/batch-gate" "$@") >"$tmp/out" 2>&1; rc=$?; [[ $rc == 2 ]]; }
check "no --at: 2" usage --into "$br"
check "a short sha: 2" usage --into "$br" --at "${sha:0:12}"
check "an upper-case sha: 2" usage --into "$br" --at "$(tr a-f A-F <<<"$sha")"
check "a branch that is an option: 2" usage --into -x --at "$sha"
check "a branch with ..: 2" usage --into "a/../b" --at "$sha"
check "a branch with a space: 2" usage --into "a b" --at "$sha"
check "an unknown argument: 2" usage --into "$br" --at "$sha" --now
cfg 'BATCH_JEV=0'
check "BATCH_GATE unset: 2" usage --into "$br" --at "$sha"
for bad in 'BATCH_GATE_WAIT_S=541' 'BATCH_GATE_WAIT_S=0' 'BATCH_GATE_POLL_S=1.5' 'BATCH_GATE_POLL_S=x'; do
    cfg "$pass_gate" "$bad"
    check "$bad: 2, named" bash -c "$(declare -f usage); r='$r' root='$root' tmp='$tmp'; usage --into '$br' --at '$sha' && grep -q '${bad%%=*}' '$tmp/out'"
done

# Nothing left running.
stop_left=$(pgrep -f "$tmp/" 2>/dev/null | tr '\n' ' ')
check "no process left from the runs" test -z "$stop_left"

echo "test gate: $checks checks, $failures failures"
[[ $failures == 0 ]]
