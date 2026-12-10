#!/usr/bin/env bash
# Tests batch-id, the batch workflow's id claims, against a throwaway repository with its origin and a fake gh.
set -uo pipefail
unset BASH_ENV ENV # so no child script sources a file that puts the real tools back first
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1 (exit $rc, out '$(cat "$tmp/out")', err '$(cat "$tmp/err")')"; fi; }
day=2031-02-03
mkdir "$tmp/bin"
cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
[[ -n ${GH_FAILS:-} ]] && exit 1
cat "$FIX/prs"
GH
cat >"$tmp/bin/date" <<'DATE'
#!/usr/bin/env bash
[[ $1 == +%F ]] && echo 2031-02-03
DATE
chmod +x "$tmp/bin/gh" "$tmp/bin/date"
git init -q --bare "$tmp/origin.git"
git init -q "$tmp/repo"
git -C "$tmp/repo" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false -c core.hooksPath=/dev/null commit -q --allow-empty -m x
git -C "$tmp/repo" remote add origin "$tmp/origin.git"
export FIX=$tmp PATH=$tmp/bin:$PATH BATCH_APP_ENV=$tmp/no-app.env BATCH_STATE=$tmp/state
: >"$tmp/prs"
fresh() { export BATCH_IDS_DIR=$tmp/ids.$1; }
id() { (cd "$tmp/repo" && "$root/batch-id" "$@") >"$tmp/out" 2>"$tmp/err"; rc=$?; }
gives() { [[ $rc == 0 && $(cat "$tmp/out") == "$1" ]]; }
fails() { [[ $rc == "$1" && ! -s $tmp/out ]] && grep -q -- "$2" "$tmp/err"; }

fresh a
id; check "the day's first id" gives "$day-1"
id; check "a claim with no branch is not given twice" gives "$day-2"
id --claim "$day-7"; check "a given id is claimed" gives "$day-7"
id --claim "$day-7"; check "claiming it again is fine (a rerun)" gives "$day-7"
id; check "the next id passes a given one" gives "$day-8"
id --claim 2031-02-02-40; check "another day's claim" gives 2031-02-02-40
id; check "another day's claim doesn't count" gives "$day-9"

git -C "$tmp/repo" push -q origin "HEAD:refs/heads/5-batch-$day-3"
git -C "$tmp/repo" update-ref -d "refs/remotes/origin/5-batch-$day-3"
fresh b; id; check "past origin's branches, unfetched" gives "$day-4"
git -C "$tmp/repo" branch "batch-$day-10/leaf-12"
fresh c; id; check "past local leaf branches, counted as numbers" gives "$day-11"
printf '9-batch-%s-12\n9-batch-fix\n1-batch-%s-99x\n' "$day" "$day" >"$tmp/prs"
fresh d; id; check "past a merged PR's head, and only a whole id counts" gives "$day-13"

fresh e
for i in 1 2 3 4 5 6; do (cd "$tmp/repo" && "$root/batch-id"; echo "exit $?" >"$tmp/many.$i.rc") >"$tmp/many.$i" 2>"$tmp/many.$i.err" & done
wait
manyok() { [[ $(cat "$tmp"/many.? | sort -u | wc -l | tr -d " ") == 6 ]] || { head "$tmp"/many.* >&2; return 1; }; }
check "six runs at once get six ids" manyok

fresh f
GH_FAILS=1 id; check "an unreadable PR list fails" fails 1 "PR heads"
git -C "$tmp/repo" remote set-url origin "$tmp/none.git"
id; check "an unreadable origin fails" fails 1 "origin"
git -C "$tmp/repo" remote set-url origin "$tmp/origin.git"
: >"$tmp/file"
BATCH_IDS_DIR=$tmp/file/x id; check "an unwritable claims folder fails" fails 1 "claim"
id --claim 'x;y'; check "a malformed id is refused" fails 2 usage
id --claim; check "no id is refused" fails 2 usage
id --help; check "anything else is refused" fails 2 usage
echo "test id: $checks checks, $failures failures"
[[ $failures == 0 ]]
