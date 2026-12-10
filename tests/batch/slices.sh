#!/usr/bin/env bash
# Tests batch-slices, which splits what the integration branch changed into the review's slices, in scratch
# repositories with a bare origin.
set -uo pipefail
tmp=$(cd "$(mktemp -d)" && pwd -P)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1"; fi; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
r=$tmp/r br=5-batch-2031-02-03-1
export BATCH_ROOT=$r BATCH_SETTINGS=$tmp/project/.claude/batch.env BATCH_STATE=$tmp/state
g() { git -C "$r" "$@"; }
ci() { g add -A && g commit -qm "$1"; }
# leaf N TITLE: merges the leaf branch leaf-N into the integration branch as batch-merge does.
leaf() { g checkout -q "$br" && g merge -q --no-ff "leaf-$1" -m "GH #$1: $2"; }
lines() { mkdir -p "$(dirname "$r/$2")" && seq "$1" >"$r/$2"; }
more() { seq "$1" | sed 's/^/+/' >>"$r/$2"; }
run() { (cd "$r" && python3 -I "$root/batch-slices" "$@") >"$tmp/out" 2>"$tmp/err"; }
cat >"$tmp/check.py" <<'PY'
import json, subprocess, sys, zlib
mode, out = sys.argv[1], open(sys.argv[2], "rb").read()
line = out.rstrip(b"\n").split(b"\n")[-1]
d = json.loads(line)
if mode == "slices":  # the slices as [id, paths, issues, lines], against the JSON given
    got = [[s["id"], s["paths"], s["issues"], s["lines"]] for s in d["slices"]]
    want = json.loads(sys.argv[3])
    if got != want:
        sys.exit(f"  got  {json.dumps(got, ensure_ascii=False)}\n  want {json.dumps(want, ensure_ascii=False)}")
elif mode == "cover":  # every changed path (NUL-separated in the file given) in exactly one slice entry; no entry idle
    paths = [p for p in open(sys.argv[3], "rb").read().decode().split("\0") if p]
    entries = [(s["id"], q) for s in d["slices"] for q in s["paths"]]
    hit = lambda p, q: p.startswith(q) if q.endswith("/") else p == q
    bad = [p for p in paths if sum(hit(p, q) for _, q in entries) != 1]
    idle = [q for _, q in entries if not any(hit(p, q) for p in paths)]
    if bad or idle or d["changed"] != len(paths):
        sys.exit(f"  not once: {bad[:5]}; idle: {idle[:5]}; changed {d['changed']}, paths {len(paths)}")
elif mode == "crc":  # crc is <bytes>:<crc32> of {"head","slices"} as printed and as JSON.stringify gives it
    raw = line[:line.index(b',"changed":')] + b"}"
    js = subprocess.run(["node", "-e", "process.stdout.write((({head, slices}) => JSON.stringify({head, slices}))(JSON.parse(require('fs').readFileSync(0,'utf8'))))"],
                        input=line, capture_output=True, check=True).stdout
    want = f"{len(raw)}:{zlib.crc32(raw):08x}"
    if js != raw or d["crc"] != want or list(d) != ["head", "slices", "changed", "crc"] or b", " in line or b": " in line:
        sys.exit(f"  crc {d['crc']}, want {want}; JSON.stringify equal: {js == raw}; keys {list(d)}")
else:
    print(eval(mode, {"d": d}))
PY
q() { python3 "$tmp/check.py" "$1" "$tmp/out" 2>&1; }
want() { [[ $(q "$1") == "$2" ]] || { echo "  $1 = $(q "$1"), want $2; $(cat "$tmp/err")" >&2; return 1; }; }
slices() { python3 "$tmp/check.py" slices "$tmp/out" "$1" || { cat "$tmp/err" >&2; return 1; }; }
covers() { python3 "$tmp/check.py" cover "$tmp/out" "$1"; }
crc() { python3 "$tmp/check.py" crc "$tmp/out"; }
# names A..B [git diff option...]: the paths git diff names, NUL-separated, into $tmp/names.
names() { g diff --name-only -z "$@" >"$tmp/names"; }

git init -q --bare "$tmp/origin.git"
git init -q -b main "$r"
g remote add origin "$tmp/origin.git"
printf 'r1\nr2\nr3\n' >"$r/README"
lines 10 api/a.txt; lines 10 api/b.txt; lines 5 api/conf.txt; lines 50 old/name.txt; lines 3 docs/keep.md
mkdir -p "$r/big/one"; echo '{}' >"$r/big/one/package.json"
ci base
g push -q origin main
g checkout -q -b "$br"
g push -q origin "$br"

# --- round 1: three leaves merged as batch-merge merges them, and a review fix.
g checkout -q -b leaf-11
more 30 api/a.txt; more 30 api/b.txt; lines 10 docs/x.md; ci "GH #11: api"
leaf 11 "Api"
g checkout -q -b leaf-12
lines 150 big/huge.txt; lines 40 big/one/src/a.js; lines 40 big/one/test/t.js; lines 90 big/two/c.txt; lines 5 big/z.txt
ci "GH #12: big"
leaf 12 "Big"
g checkout -q -b leaf-13
mkdir -p "$r/new"; g mv old/name.txt new/name.txt
mkdir -p "$r/bin"; printf '\0\1\2\3' >"$r/bin/logo.png"
q1=$(printf 'a"b\\c\td.txt')
lines 3 'ünï/日本.txt'; lines 2 "$q1"; more 2 README
ci "GH #13: misc"
leaf 13 "Misc"
more 1 api/a.txt; ci "GH #14: review fixes"
g push -q origin "$br"
t1=$(g rev-parse HEAD)
g checkout -q main

run "$br" --base origin/main --lines 100
check "round 1 exits 0" test $? = 0
check "head is origin's tip" want "d['head']" "$t1"
check "round 1: a top-level dir that fits is one piece; one over N splits by subdirectory, then file; a file over N is alone; small neighbours merge" \
    slices '[["s1",["README","a\"b\\c\td.txt","api/"],[11,13,14],65],["s2",["big/huge.txt"],[12],150],["s3",["big/one/"],[12],80],
             ["s4",["big/two/","big/z.txt","bin/"],[12,13],96],["s5",["docs/","new/","ünï/"],[11,13],13]]'
names -M origin/main..."$t1"
check "round 1 covers every changed path exactly once" covers "$tmp/names"
check "changed counts them" want "d['changed']" 13
check "a rename is its new path, and the old one isn't named" want "any('old/' in p for s in d['slices'] for p in s['paths'])" False
check "the crc is of the slices as printed, as JSON.stringify gives them" crc
check "the output is one line" test "$(wc -l <"$tmp/out" | tr -d ' ')" = 1
cp "$tmp/out" "$tmp/first"
run "$br" --base origin/main --lines 100
check "the same on a second run" cmp -s "$tmp/out" "$tmp/first"
(cd "$r" && LC_ALL=C LANG=C python3 -I "$root/batch-slices" "$br" --base origin/main --lines 100) >"$tmp/out" 2>"$tmp/err"
check "and under LC_ALL=C" cmp -s "$tmp/out" "$tmp/first"
check "a non-ASCII path, as UTF-8" grep -q '"ünï/"' "$tmp/out"
check "a path with a quote, a backslash and a tab, escaped as JSON escapes them" grep -qF '"a\"b\\c\td.txt"' "$tmp/out"
run "$br" --base origin/main
check "at the default 1500 lines, one slice" slices '[["s1",["README","a\"b\\c\td.txt","api/","big/","bin/","docs/","new/","ünï/"],[11,12,13,14],404]]'
run "$br" --base origin/main --lines 1
check "at 1 line, every changed path is a slice of its own" want "[len(s['paths']) for s in d['slices']] == [1] * 13" True
check "an empty rename one of 0 lines" want "[s['paths'] for s in d['slices'] if s['lines'] == 0]" "[['new/']]"
run "$br" --base origin/main --lines 100 --since "$(g rev-parse main)"
check "--since the base reads the same as round 1, through each commit's own diff (renames, binaries, odd names)" cmp -s "$tmp/out" "$tmp/first"
run "$br" --base origin/main --lines 100 --at "$t1"
check "--at origin's tip exits 0" test $? = 0
check "with the same slices" cmp -s "$tmp/out" "$tmp/first"

# --- a later round: only what the branch gained since the last review.
g checkout -q "$br"
more 5 api/b.txt; lines 4 docs/new.md; ci "GH #14: review fixes"
more 1 docs/x.md; ci "tidy"
g push -q origin "$br"
t2=$(g rev-parse HEAD)
run "$br" --base origin/main --since "$t1"
check "--since exits 0" test $? = 0
check "--since: each commit's own diff, its issues only" slices '[["s1",["api/","docs/"],[14],10]]'
names "$t1" "$t2"
check "covering what changed since" covers "$tmp/names"
check "and its crc" crc
run "$br" --base origin/main --since "$t2"
check "nothing since: exits 0" test $? = 0
check "with no slices" want "(d['slices'], d['changed'], d['head'])" "([], 0, '$t2')"
check "and the crc of its head and []" want "d['crc']" "$(printf '{"head":"%s","slices":[]}' "$t2" | python3 -c 'import sys, zlib; b = sys.stdin.buffer.read(); print(f"{len(b)}:{zlib.crc32(b):08x}")')"

# --- a merge of origin/main: only what resolving it changed, never main's own changes.
sed -i.bak 's/^3$/three/' "$r/api/conf.txt" && rm "$r/api/conf.txt.bak"; ci "GH #11: conf"
g push -q origin "$br"
t3=$(g rev-parse HEAD)
g checkout -q main
sed -i.bak 's/^3$/THREE/' "$r/api/conf.txt" && rm "$r/api/conf.txt.bak"; lines 7 api/from-main.txt; lines 2 top/m.txt; ci "GH #90: main's own"
g push -q origin main
g checkout -q "$br"
g merge -q --no-edit origin/main >/dev/null 2>&1
check "the merge of main conflicts" test -n "$(g diff --name-only --diff-filter=U)"
printf '1\n2\n3!\n4\n5\n' >"$r/api/conf.txt"; g add -A; g commit -q --no-edit
g push -q origin "$br"
t4=$(g rev-parse HEAD)
run "$br" --base origin/main --since "$t3"
check "across a merge of main: the resolution only, not main's files, and the file not its dir (main changed others there)" \
    slices '[["s1",["api/conf.txt"],[],6]]'
run "$br" --base origin/main --since "$t2"
check "since before the branch's own conf change: that and the resolution" slices '[["s1",["api/conf.txt"],[11],8]]'
run "$br" --base origin/main
names origin/main..."$t4"
check "round 1 after the merge leaves main's changes out" covers "$tmp/names"
check "with main's own issue nowhere" want "sorted({n for s in d['slices'] for n in s['issues']})" "[11, 12, 13, 14]"
check "nor its files" want "any(p.startswith(('top', 'api/from')) for s in d['slices'] for p in s['paths'])" False

# --- a leaf merged in a later round is read whole: it isn't a merge of main.
g checkout -q -b leaf-15
lines 5 lib/x.txt; ci "GH #15: lib"
leaf 15 "Lib"
g push -q origin "$br"
t5=$(g rev-parse HEAD)
run "$br" --base origin/main --since "$t4"
check "a leaf's merge: all it brought, with its issue" slices '[["s1",["lib/"],[15],5]]'

# --- origin's tip, not HEAD, the local branch or a stale tracking ref.
git clone -q "$tmp/origin.git" "$tmp/c" 2>/dev/null
git -C "$tmp/c" checkout -q "$br"; mkdir -p "$tmp/c/e"; seq 4 >"$tmp/c/e/e.txt"; git -C "$tmp/c" add -A
git -C "$tmp/c" commit -qm "GH #16: elsewhere"; git -C "$tmp/c" push -q origin "$br"
t6=$(git -C "$tmp/c" rev-parse HEAD)
g reset -q --hard "$t3"
check "the local branch is stale, and HEAD on it" test "$(g rev-parse HEAD)" = "$t3"
run "$br" --base origin/main --since "$t5"
check "the fetch brings origin's tip" want "d['head']" "$t6"
check "and reads what it holds" slices '[["s1",["e/"],[16],4]]'
check "the local branch is left as it was" test "$(g rev-parse "refs/heads/$br")" = "$t3"
g checkout -q main
run "$br" --base origin/main --since "$t5" --at "$t6"
check "--at the fetched tip, HEAD on main: the same" slices '[["s1",["e/"],[16],4]]'

# --- errors
run "$br" --base origin/main --since "$t5" --at "$t5"
check "--at that isn't origin's tip exits 1" test $? = 1
check "with the error last" want "'origin/' in d['error'] and '$t6' in d['error']" True
side=$(g commit-tree -m side "$(g rev-parse "$t1^{tree}")")
run "$br" --base origin/main --since "$side"
check "--since not an ancestor of the tip exits 1" test $? = 1
check "saying so" want "'ancestor' in d['error']" True
run "$br" --base origin/main --since 0000000000000000000000000000000000000000
check "--since unknown exits 1" test $? = 1
run "$br" --base nope
check "an unknown base exits 1" test $? = 1
run 6-batch-2031-02-03-1 --base origin/main
check "a branch origin hasn't exits 1" test $? = 1
check "with an error" want "'error' in d" True
for a in "main --base origin/main" "$br" "$br --base --upload-pack=x" "$br --base origin/main --since abc" \
    "$br --base origin/main --at $(tr a-f A-F <<<"$t6")" "$br --base origin/main --at ${t6:0:12}" "$br --base origin/main --lines 0" \
    "$br --base origin/main --lines x" "$br --base origin/main --bogus"; do
    # shellcheck disable=SC2086 # the arguments are the words of $a
    run $a
    check "usage: $a exits 2" test $? = 2
done
check "nothing was pushed: origin's branch is still at its tip" test "$(git -C "$tmp/origin.git" rev-parse "$br")" = "$t6"

# --- 10k changed files, timed.
big=$tmp/big
git init -q --bare "$tmp/bigorigin.git"
git init -q -b main "$big"
python3 - "$big" <<'PY'
import subprocess, sys
at = sys.argv[1]
out = ["commit refs/heads/main", "committer t <t@t> 0 +0000", "data 4", "base", "M 644 inline README", "data 2", "r", ""]
out += ["commit refs/heads/5-batch-2031-02-03-1", "committer t <t@t> 1 +0000", "data 11", "GH #7: many", "from refs/heads/main"]
for i in range(10000):
    body = f"{i}\n" * (1 + i % 3)
    name = f"flat/f{i:05d}.txt" if i < 5000 else f"d{i // 100:03d}/s{i // 10 % 10}/f{i:05d}.txt"  # one dir split by file
    out += [f"M 644 inline {name}", f"data {len(body.encode())}", body]
subprocess.run(["git", "-C", at, "fast-import", "--quiet"], input="\n".join(out).encode() + b"\n", check=True)
PY
git -C "$big" remote add origin "$tmp/bigorigin.git"
git -C "$big" push -q origin main "$br"
s=$(python3 -c 'import time; print(time.time())')
(cd "$big" && BATCH_ROOT=$big python3 -I "$root/batch-slices" "$br" --base origin/main) >"$tmp/out" 2>"$tmp/err"
e=$(python3 -c "import time; print(f'{time.time() - $s:.2f}')")
echo "  10k changed files: ${e}s"
check "10k changed files exit 0" test -s "$tmp/out"
git -C "$big" diff --name-only -z origin/main...origin/"$br" >"$tmp/names"
check "covering all 10k once" covers "$tmp/names"
check "in about 1500-line slices" want "max(s['lines'] for s in d['slices']) <= 1500 and len(d['slices']) >= 14" True
check "in under 5 seconds" python3 -c "import sys; sys.exit(not $e < 5)"
cp "$tmp/out" "$tmp/first"
s=$(python3 -c 'import time; print(time.time())')
(cd "$big" && BATCH_ROOT=$big python3 -I "$root/batch-slices" "$br" --base origin/main --since "$(git -C "$big" rev-parse main)") >"$tmp/out" 2>"$tmp/err"
e=$(python3 -c "import time; print(f'{time.time() - $s:.2f}')")
echo "  10k changed files, --since: ${e}s"
check "--since the base, 10k files: the same as round 1" cmp -s "$tmp/out" "$tmp/first"
check "in under 5 seconds too" python3 -c "import sys; sys.exit(not $e < 5)"

echo "test slices: $((checks - failures)) passed, $failures failed"
((failures == 0))
