#!/usr/bin/env bash
# Tests the batch settings: lib/common.sh and lib/common.py read .claude/batch.env alike (one rule: the environment when
# set and non-empty, else the file's first line for the key when non-empty, else the default), and batch-settings
# --check. Run: tests/batch/settings.sh
# shellcheck disable=SC2031 # common.sh, sourced in a subshell, sets BATCH_ROOT there only, as meant
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
unset TYPESAFE_API_KEY
git -C "$BATCH_ROOT" init -q
file=$BATCH_ROOT/.claude/batch.env
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1"; fi; }

# value ENV FILE KEY DEFAULT: what each loader gives KEY, as "shell|python". ENV is "-" for unset; FILE is the file.
value() {
    local env=$1 k=$3 d=$4 sh py
    printf '%b' "$2" >"$file"
    # shellcheck source=../../plugins/batch/lib/common.sh
    sh=$(cd "$BATCH_ROOT" && if [[ $env == - ]]; then unset "$k"; else export "$k=$env"; fi &&
        . "$plugin/lib/common.sh" && eval 'printf %s "${'"$k"':-'"$d"'}"')
    py=$(cd "$BATCH_ROOT" && if [[ $env == - ]]; then unset "$k"; else export "$k=$env"; fi &&
        python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); from common import setting; print(setting(sys.argv[2], sys.argv[3]), end="")' "$plugin/lib" "$k" "$d")
    echo "$sh|$py"
}
same() { # name env file want
    local got
    got=$(value "$2" "$3" BATCH_T def)
    check "$1: both loaders give $4" test "$got" = "$4|$4" || echo "  got $got"
}
for env in e '' -; do
    for f in 'BATCH_T=f\n' 'BATCH_T=\n' ''; do
        if [[ $env != - && -n $env ]]; then want=$env
        elif [[ $f == 'BATCH_T=f\n' ]]; then want=f
        else want=def; fi
        same "environment '${env}', file '${f}'" "$env" "$f" "$want"
    done
done
same "a duplicate key: the first line counts" - 'BATCH_T=one\nBATCH_T=two\n' one
same "a duplicate key whose first line is empty means the default" - 'BATCH_T=\nBATCH_T=two\n' def
same "a CRLF line" - 'BATCH_T=f\r\nX=1\r\n' f
same "an empty CRLF line means the default" - 'BATCH_T=\r\n' def
same "a last line with no newline" - 'X=1\nBATCH_T=f' f
same "~ is the home folder" - 'BATCH_T=~/x\n' "$HOME/x"
# The one exception: an empty BATCH_OTLP_URL in the environment turns telemetry off, whatever the file says.
got=$(value '' 'BATCH_OTLP_URL=http://x\n' BATCH_OTLP_URL def)
check "an empty BATCH_OTLP_URL in the environment wins over the file" test "$got" = "def|"
got=$(value - 'BATCH_OTLP_URL=http://x\n' BATCH_OTLP_URL def)
check "unset, the file's BATCH_OTLP_URL counts" test "$got" = "http://x|http://x"

# batch-settings --check, and the problems in its JSON.
settings() { (cd "$BATCH_ROOT" && "$root/batch-settings" "$@") >"$tmp/out" 2>&1; rc=$?; }
printf 'BATCH_GATE=make check\n' >"$file"
settings --check
check "--check passes good settings, quietly" bash -c "[[ $rc == 0 && ! -s '$tmp/out' ]]"
settings
check "and the JSON lists no problem" bash -c "[[ $rc == 0 ]] && jq -e '.problems == [] and .gate == \"make check\"' '$tmp/out' >/dev/null"
check "  and with no BATCH_WT_FREE set, its wt_free is empty" bash -c "jq -e '.wt_free == \"\"' '$tmp/out' >/dev/null"
printf '%s\n' 'BATCH_GATE=make check' "BATCH_WT_FREE=rm -rf 'build out' \"dist\"" >"$file"
settings
check "  one set is there as it is written" bash -c "jq -e --arg f \"rm -rf 'build out' \\\"dist\\\"\" '.wt_free == \$f and .problems == [] and .gate == \"make check\"' '$tmp/out' >/dev/null"
printf 'BATCH_GATE=make check\n' >"$file"
settings
check "with no generated paths set, the JSON's generated is empty" bash -c "jq -e '.generated == \"\"' '$tmp/out' >/dev/null"
printf 'BATCH_GATE=make check\nBATCH_GENERATED=^openapi/.*\\.json$\n' >"$file"
settings
check "the JSON carries BATCH_GENERATED as generated" bash -c "[[ $rc == 0 ]] && jq -e '.problems == [] and .generated == \"^openapi/.*\\\\.json$\"' '$tmp/out' >/dev/null"
check "  and, with none set, shared_ok empty" bash -c "jq -e '.shared_ok == \"\"' '$tmp/out' >/dev/null"
# What a round's record (lib/rounds.py) holds of a setting: its value, or None.
shapes() { (cd "$BATCH_ROOT" && python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); from rounds import shaping; print(shaping().get(sys.argv[2]))' "$plugin/lib" "$1"); }
printf 'BATCH_GATE=make check\nBATCH_SHARED_OK=(^|/)[^/]+\\.md$\n' >"$file"
settings
check "the JSON carries BATCH_SHARED_OK as shared_ok, apart from generated" bash -c "[[ $rc == 0 ]] && jq -e '.problems == [] and .generated == \"\" and .shared_ok == \"(^|/)[^/]+\\\\.md$\"' '$tmp/out' >/dev/null"
settings --check
check "  and --check passes it" test "$rc" = 0
check "  and a round's record holds it, so rounds with and without it aren't compared" test "$(shapes BATCH_SHARED_OK)" = '(^|/)[^/]+\.md$'
printf 'BATCH_GATE=make check\nBATCH_SHARED_OK=^(docs\n' >"$file"
settings --check
check "--check refuses a BATCH_SHARED_OK grep -E can't read, naming it" bash -c "[[ $rc == 1 && \$(wc -l <'$tmp/out') -eq 1 ]] && grep -q 'BATCH_SHARED_OK (^(docs)' '$tmp/out'"
# How many issues with a migration a round takes: 1 unless set, and a bad value is 1 too, never no limit.
said() { jq -e "$1" "$tmp/out" >/dev/null; }
printf 'BATCH_GATE=make check\n' >"$file"
settings
check "BATCH_MIGRATIONS unset: the JSON's migrations is 1" said '.migrations == 1 and .problems == []'
check "  and a round's record says nothing of it, as before there was the setting" test "$(shapes BATCH_MIGRATIONS)" = None
printf 'BATCH_GATE=make check\nBATCH_MIGRATIONS=12\n' >"$file"
settings
check "the JSON carries BATCH_MIGRATIONS as migrations, a number" said '.migrations == 12 and .problems == []'
check "  and a round's record holds it, so rounds with another limit aren't compared" test "$(shapes BATCH_MIGRATIONS)" = 12
for bad in 0 -1 1.5 03 three '2 3' 1e3; do
    printf 'BATCH_GATE=make check\nBATCH_MIGRATIONS=%s\n' "$bad" >"$file"
    settings
    check "a BATCH_MIGRATIONS of '$bad' is 1 in the JSON, with the problem" said '.migrations == 1 and (.problems | length == 1)'
done
printf 'BATCH_GATE=make check\n' >"$file"
settings
check "with no topic to settle, the JSON's settle_topics is empty" bash -c "jq -e '.settle_topics == \"\"' '$tmp/out' >/dev/null"
printf 'BATCH_GATE=make check\nBATCH_SETTLE_TOPICS=product_direction\n' >"$file"
settings
check "the JSON carries BATCH_SETTLE_TOPICS as settle_topics" bash -c "[[ $rc == 0 ]] && jq -e '.problems == [] and .settle_topics == \"product_direction\"' '$tmp/out' >/dev/null"
printf 'BATCH_OWNER_PATHS=^(\\.github\nBATCH_PANEL_PORT=web\n' >"$file"
settings --check
check "--check names each problem, a line each, and exits 1" bash -c "[[ $rc == 1 && \$(wc -l <'$tmp/out') -eq 3 ]] && grep -q BATCH_GATE '$tmp/out' && grep -qF '^(\\.github' '$tmp/out' && grep -q BATCH_PANEL_PORT '$tmp/out'"
settings
check "the JSON carries the same problems, and exits 0" bash -c "[[ $rc == 0 ]] && jq -e '.problems | length == 3' '$tmp/out' >/dev/null"
# shellcheck disable=SC2016 # some bad values hold a literal $ or backquote
for bad in 'BATCH_LAND=GH' 'BATCH_LAND=auto' 'BATCH_LAND_WAIT_S=0' 'BATCH_LAND_WAIT_S=08' 'BATCH_LAND_WAIT_S=8m' 'BATCH_LAND_POLL_S=-1' \
    'BATCH_LAND_SETTLE_S=1.5' 'BATCH_LAND_AUTO_S=x' 'BATCH_LAND_WAIT_S=521' 'BATCH_LAND_WAIT_S=20' 'BATCH_LAND_CALL_S=61' \
    'BATCH_BRANCH_FORMAT={lead}-x' 'BATCH_BRANCH_FORMAT={lead}/{batch}/' 'BATCH_BRANCH_FORMAT={lead} {batch}' \
    'BATCH_BRANCH_FORMAT=../{lead}-{batch}' 'BATCH_BRANCH_FORMAT=batch-{batch}-{lead}' 'BATCH_BRANCH_FORMAT={lead}-{batch}-{x}' \
    'BATCH_ISSUE_BRANCH={n}' 'BATCH_ISSUE_BRANCH=x-{m}/' 'BATCH_PR_TITLE=Batch {id}' "BATCH_PR_TITLE=it's {batch}" \
    'BATCH_PR_TITLE=cost $5' 'BATCH_PR_TITLE=a`b`' 'BATCH_PR_TITLE=Batch {batch} & fixes' 'BATCH_PR_TITLE=a;b' 'BATCH_PR_TITLE=a|b' 'BATCH_PR_TITLE=a<b>' 'BATCH_PR_TITLE=say "hi"' 'BATCH_LAND=command' 'BATCH_LAND_EXITS=7=merge' 'BATCH_LAND_EXITS=256=fix' 'BATCH_LAND_ASKS=0' 'BATCH_LAND_ASKS=100' 'BATCH_PASSED_READY=yes' 'BATCH_GENERATED=^(openapi' \
    'BATCH_SETTLE_TOPICS=policy' 'BATCH_SETTLE_TOPICS=adr_change' 'BATCH_SETTLE_TOPICS=product_direction,policy' 'BATCH_SETTLE_TOPICS=product_direction ' 'BATCH_SETTLE_TOPICS=1' \
    'BATCH_MIGRATIONS=0' 'BATCH_MIGRATIONS=-1' 'BATCH_MIGRATIONS=1.5' 'BATCH_MIGRATIONS=03' 'BATCH_MIGRATIONS=three'; do
    printf 'BATCH_GATE=make check\n%s\n' "$bad" >"$file"
    settings --check
    check "--check refuses $bad, naming it" bash -c "[[ $rc == 1 && \$(wc -l <'$tmp/out') -eq 1 ]] && grep -q '${bad%%=*}' '$tmp/out'"
done
printf 'BATCH_GATE=make check\nBATCH_LAND=ready\nBATCH_PASSED_READY=1\n' >"$file"
settings --check
check "--check refuses BATCH_PASSED_READY=1 with BATCH_LAND=ready" bash -c "[[ $rc == 1 ]] && grep -q 'auto-merge would merge' '$tmp/out'"
for good in 'BATCH_LAND=ready' 'BATCH_LAND_WAIT_S=520' 'BATCH_LAND_WAIT_S=21' 'BATCH_LAND_WAIT_S=539\nBATCH_LAND_SETTLE_S=1' 'BATCH_LAND_WAIT_S=' 'BATCH_LAND_CALL_S=60' \
    'BATCH_BRANCH_FORMAT=issue-{lead}/batch-{batch}\nBATCH_ISSUE_BRANCH=issue-{n}/' 'BATCH_BRANCH_FORMAT=' 'BATCH_BRANCH_FORMAT=b{batch}.{lead}' 'BATCH_PR_TITLE=Batch {batch}: GH {issues}' 'BATCH_LAND=command\nBATCH_LAND_CMD=ci/merge.sh' 'BATCH_LAND_EXITS=6=merge-main 8=fix 15=retry' 'BATCH_LAND_ASKS=30' 'BATCH_PASSED_READY=1' 'BATCH_GENERATED=^openapi/.*\\.json$|(^|/)schema\\.d\\.ts$' \
    'BATCH_SETTLE_TOPICS=product_direction' 'BATCH_SETTLE_TOPICS=' 'BATCH_MIGRATIONS=1' 'BATCH_MIGRATIONS=22' 'BATCH_MIGRATIONS='; do
    printf 'BATCH_GATE=make check\n%b\n' "$good" >"$file"
    settings --check
    check "--check passes $good" test "$rc" = 0
done
# The gate's waits (batch-gate --into): whole seconds above 0, the wait at most 540; lib/common.py's rule the same.
pyproblems() { (cd "$BATCH_ROOT" && python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); from common import gate_problems; print(len(gate_problems()))' "$plugin/lib"); }
for bad in 'BATCH_GATE_WAIT_S=541' 'BATCH_GATE_WAIT_S=0' 'BATCH_GATE_WAIT_S=8m' 'BATCH_GATE_POLL_S=0' 'BATCH_GATE_POLL_S=1.5' 'BATCH_GATE_POLL_S=015'; do
    printf 'BATCH_GATE=make check\n%s\n' "$bad" >"$file"
    settings --check
    check "--check refuses $bad, naming it" bash -c "[[ $rc == 1 && \$(wc -l <'$tmp/out') -eq 1 ]] && grep -q '${bad%%=*}' '$tmp/out'"
    check "  and common.py's gate_problems too" test "$(pyproblems)" = 1
done
for good in 'BATCH_GATE_WAIT_S=540' 'BATCH_GATE_WAIT_S=1\nBATCH_GATE_POLL_S=1' 'BATCH_GATE_POLL_S=600' 'BATCH_GATE_WAIT_S='; do
    printf 'BATCH_GATE=make check\n%b\n' "$good" >"$file"
    settings --check
    check "--check passes $good" test "$rc" = 0
    check "  and common.py's gate_problems too" test "$(pyproblems)" = 0
done
# How long an empty branch still takes its issue (batch-scope): whole hours, 1 to 9999.
for bad in 0 1.5 24h -1 10000 024; do
    printf 'BATCH_GATE=make check\nBATCH_EMPTY_BRANCH_H=%s\n' "$bad" >"$file"
    settings --check
    check "--check refuses BATCH_EMPTY_BRANCH_H=$bad, naming it" bash -c "[[ $rc == 1 && \$(wc -l <'$tmp/out') -eq 1 ]] && grep -q 'BATCH_EMPTY_BRANCH_H ($bad)' '$tmp/out'"
done
for good in 1 24 9999 ''; do
    printf 'BATCH_GATE=make check\nBATCH_EMPTY_BRANCH_H=%s\n' "$good" >"$file"
    settings --check
    check "--check passes BATCH_EMPTY_BRANCH_H=$good" test "$rc" = 0
done
# The panel's second address (BATCH_PANEL_URL) and who may use it there (BATCH_PANEL_USERS): both can name private things,
# so no problem says the value, and the JSON the agents read has neither.
unsaid() { ! grep -qi 'secret' "$tmp/out"; }
for bad in 'http://secretbox.example.ts.net:8443' 'secretbox.example.ts.net:8443' 'https://secretbox.example.ts.net:8443/panel' \
    'https://secret@secretbox.example.ts.net' 'https://secretbox.example.ts.net?x=1' 'https://secretbox.example.ts.net/#x' \
    'https://secretbox.example.ts.net:' 'https://secretbox.example.ts.net:0' 'https://secretbox.example.ts.net:65536' \
    'https://secretbox.example.ts.net:web' 'https://secretbox.example.ts.net ' '"https://secretbox.example.ts.net"' \
    'https://secretbox.example.ts.net,https://secretbox2.example.ts.net' 'https://secretbox.example.ts.net//' 'https://' \
    'https://secretbox' 'https://secretbox..ts.net' 'https://.secretbox.ts.net' 'https://secretbox.ts.net.' 'https://-secretbox.ts.net' \
    'https://secretböx.example.ts.net' 'https://localhost:8790' 'https://127.0.0.1:8790' 'https://[::1]:8790' 'https://192.0.2.7:8443'; do
    printf 'BATCH_GATE=make check\nBATCH_PANEL_URL=%s\nBATCH_PANEL_USERS=secret@example.com\n' "$bad" >"$file"
    settings --check
    check "--check refuses BATCH_PANEL_URL=$bad, naming the setting" bash -c "[[ $rc == 1 && \$(wc -l <'$tmp/out') -eq 1 ]] && grep -q '^BATCH_PANEL_URL ' '$tmp/out'"
    check "  and never its value" unsaid
done
for good in 'https://secretbox.example.ts.net:8443' 'https://secretbox.example.ts.net:8443/' 'https://secretbox.example.ts.net' 'HTTPS://SecretBox.Example.TS.net:443/' ''; do
    printf 'BATCH_GATE=make check\nBATCH_PANEL_URL=%s\nBATCH_PANEL_USERS=secret@example.com, secret2@example.com\n' "$good" >"$file"
    settings --check
    check "--check passes BATCH_PANEL_URL=$good" bash -c "[[ $rc == 0 && ! -s '$tmp/out' ]]"
    settings
    check "  and the JSON says neither setting" bash -c "[[ $rc == 0 ]] && jq -e '.problems == []' '$tmp/out' >/dev/null && ! grep -qiE 'secret|PANEL_U' '$tmp/out'"
done
for none in '' ',' ' , '; do
    printf 'BATCH_GATE=make check\nBATCH_PANEL_URL=https://secretbox.example.ts.net\nBATCH_PANEL_USERS=%s\n' "$none" >"$file"
    settings --check
    check "--check says BATCH_PANEL_URL with nobody in BATCH_PANEL_USERS ('$none') is refused" bash -c "[[ $rc == 1 && \$(wc -l <'$tmp/out') -eq 1 ]] && grep -q 'BATCH_PANEL_USERS names nobody' '$tmp/out'"
    check "  and never the address" unsaid
    settings
    check "  a problem that stops a round, too" bash -c "[[ $rc == 0 ]] && jq -e '.problems | length == 1' '$tmp/out' >/dev/null && ! grep -qi secret '$tmp/out'"
done
printf 'BATCH_GATE=make check\nBATCH_PANEL_USERS=secret@example.com\n' >"$file"
settings --check
check "--check says nothing of BATCH_PANEL_USERS alone: no second address, so nothing changes" test "$rc" = 0
BATCH_PANEL_URL=http://secretbox.example.ts.net settings --check
check "--check reads the two from the environment too, where the docs say to put them" bash -c "[[ $rc == 1 ]] && grep -q '^BATCH_PANEL_URL ' '$tmp/out'"
got=$(value - 'BATCH_GATE=x\n' BATCH_GATE_WAIT_S none)
check "the gate's wait defaults to 480 in common.sh" test "${got%%|*}" = 480
printf 'BATCH_GATE=make check\nBATCH_LAND=GH\n' >"$file"
settings
check "the JSON carries a land problem too" bash -c "[[ $rc == 0 ]] && jq -e '.problems | length == 1' '$tmp/out' >/dev/null"
printf 'BATCH_GATE=make check\nBATCH_JEV=1\n' >"$file"
settings --check
check "--check asks Jev when it is on, and says why it doesn't answer" bash -c "[[ $rc == 1 ]] && grep -q '^BATCH_JEV is 1, but Jev doesn.t answer: no key: set TYPESAFE_API_KEY' '$tmp/out'"
settings
check "the JSON doesn't: --start does" bash -c "[[ $rc == 0 ]] && jq -e '.problems == [] and .jev' '$tmp/out' >/dev/null"
printf 'BATCH_GATE=make check\n' >"$file"
BATCH_GATE='' settings --check
check "an empty BATCH_GATE in the environment means the file's" test "$rc" = 0

# --start: the settings, plus a result for each other part of the start, each read whatever the others found. A fake
# curl answers the Jev probe ($tmp/jevcode, 200 by default) and a fake gh lists the PRs labeled batch-landing
# ($tmp/landing, or a failed call when there is none).
mkdir -p "$tmp/bin"
cat >"$tmp/bin/curl" <<'CURL'
#!/usr/bin/env bash
cat >/dev/null
printf '{}\n%s' "$(cat "$FIX/jevcode" 2>/dev/null || echo 200)"
CURL
cat >"$tmp/bin/gh" <<'GH'
#!/usr/bin/env bash
echo "$*" >>"$FIX/ghcalls"
[[ -e $FIX/failonce ]] && { rm "$FIX/failonce"; exit 1; }
[[ $* == *'milestone(number:'* && -e $FIX/milestone ]] && { cat "$FIX/milestone"; exit; }
[[ $1 == pr && -e $FIX/landing ]] || exit 1
cat "$FIX/landing"
GH
chmod +x "$tmp/bin/curl" "$tmp/bin/gh"
start() { (cd "$BATCH_ROOT" && FIX=$tmp PATH=$tmp/bin:$PATH BATCH_GH=$tmp/bin/gh TYPESAFE_API_KEY=k "$root/batch-settings" --start "$@") >"$tmp/out" 2>&1; rc=$?; }
sj() { [[ $rc == 0 ]] && tail -1 "$tmp/out" | jq -e "$1" >/dev/null; }
printf 'BATCH_GATE=make check\n' >"$file"
echo '[{"number": 42}, {"number": 7}]' >"$tmp/landing"
start
check "--start: the settings' JSON, Jev off (null, not asked), the PRs left landing, sorted" sj '.gate == "make check" and .problems == [] and .jev == false and .jev_ok == null and .jev_why == "" and .landing == [7, 42]'
check "  and one line only" test "$(wc -l <"$tmp/out")" -eq 1
printf 'BATCH_GATE=make check\nBATCH_JEV=1\n' >"$file"
start
check "--start with Jev on and answering: jev_ok true" sj '.jev == true and .jev_ok == true and .jev_why == ""'
echo 500 >"$tmp/jevcode"
start
check "--start with Jev on and down: jev_ok false, and the rest still read" sj '.jev_ok == false and .landing == [7, 42] and .problems == []'
check "  and why, in batch-jev's words" sj '.jev_why == "batch-jev: TypeSafe answered HTTP 500: {}"'
# A wrapper that fails says why in words of its own, which may hold what it was given: they are left out.
printf 'BATCH_GATE=make check\nBATCH_JEV=1\nBATCH_JEV_RUN=wrapper\n' >"$file"
printf '#!/usr/bin/env bash\necho "no access to SECRET" >&2\nexit 1\n' >"$tmp/bin/wrapper"
chmod +x "$tmp/bin/wrapper"
(unset TYPESAFE_API_KEY; cd "$BATCH_ROOT" && FIX=$tmp PATH=$tmp/bin:$PATH BATCH_GH=$tmp/bin/gh "$root/batch-settings" --start) >"$tmp/out" 2>&1
rc=$?
check "  but never another program's" sj '.jev_ok == false and .jev_why == "no reason given: run batch-jev --probe"'
check "  which isn't in the output at all" bash -c "! grep -q SECRET '$tmp/out'"
printf 'BATCH_GATE=make check\nBATCH_JEV=1\n' >"$file"
rm "$tmp/landing" "$tmp/jevcode"
start
check "--start that can't list the PRs: landing null, exit 0" sj '.landing == null and .jev_ok == true'
echo '[]' >"$tmp/landing"
start
check "--start with none left landing: an empty list" sj '.landing == []'
: >"$tmp/ghcalls"; touch "$tmp/failonce"
start
check "--start whose listing fails once asks again: listed" bash -c "jq -e '.landing == []' <(tail -1 '$tmp/out') >/dev/null && [[ \$(wc -l <'$tmp/ghcalls') -eq 2 ]]"
echo '[{"number": "x"}]' >"$tmp/landing"
start
check "--start with a listing that isn't PR numbers: null" sj '.landing == null'
check "  no preflight set: preflight_ok null" sj '.preflight == "" and .preflight_ok == null'
check "  BATCH_LAND_ASKS unset: land_asks 12" sj '.land_asks == 12'
# BATCH_PREFLIGHT: run from the project's root, its exit and last line the result.
# shellcheck disable=SC2016 # the preflight itself expands $FIX
printf 'BATCH_GATE=make check\nBATCH_PREFLIGHT=pwd >"$FIX/ran"; exit 0\n' >"$file"
start
check "a preflight that exits 0: ok, run from the project's root" bash -c "jq -e '.preflight_ok == {ok: true, why: \"\"}' <(tail -1 '$tmp/out') >/dev/null && [[ \$(cat '$tmp/ran') == \$(cd '$BATCH_ROOT' && pwd -P) || \$(cat '$tmp/ran') == '$BATCH_ROOT' ]]"
printf 'BATCH_GATE=make check\nBATCH_PREFLIGHT=echo checking; echo the other system is running; exit 3\n' >"$file"
start
check "one that fails: not ok, its exit and last line the why" sj '.preflight_ok == {ok: false, why: "exit 3: the other system is running"}'
printf 'BATCH_GATE=make check\nBATCH_PREFLIGHT=sleep 30\nBATCH_PREFLIGHT_S=1\n' >"$file"
SECONDS=0
start
check "one that hangs is cut off at BATCH_PREFLIGHT_S" bash -c "(( $SECONDS < 10 )) && jq -e '.preflight_ok == {ok: false, why: \"cut off after 1 s\"}' <(tail -1 '$tmp/out') >/dev/null"
printf 'BATCH_GATE=make check\nBATCH_PREFLIGHT_S=0\n' >"$file"
start
check "a BATCH_PREFLIGHT_S out of range is a problem" sj '.problems | any(test("BATCH_PREFLIGHT_S"))'
printf 'BATCH_OWNER_PATHS=^(oops\n' >"$file"
echo '[{"number": 42}]' >"$tmp/landing"
start
check "--start with problems still reads each part: the script decides" sj '(.problems | length) == 2 and .landing == [42]'
# --milestone: the run's milestone, read before anything is claimed.
printf 'BATCH_GATE=make check\n' >"$file"
stone() { jq -nc --argjson m "$1" '{data: {repository: {milestone: $m}}}' >"$tmp/milestone"; }
start
check "--start with no milestone: null" sj '.milestone == null and .problems == []'
stone '{"number": 3, "title": "v \"1\"", "state": "OPEN", "issues": {"pageInfo": {"hasNextPage": false, "endCursor": null}, "nodes": []}}'
start --milestone 3
check "--start --milestone: an open one is named, no problem" sj '.milestone == 3 and .problems == [] and .landing == [42]'
stone '{"number": 3, "title": "v1", "state": "CLOSED", "issues": {"pageInfo": {"hasNextPage": false, "endCursor": null}, "nodes": []}}'
start --milestone 3
check "  a closed one is a problem" sj '.milestone == null and .problems == ["milestone 3 is closed: reopen it on GitHub to run it"]'
stone null
start --milestone 3
check "  one that isn't there is another" sj '.milestone == null and (.problems | length == 1 and (.[0] | startswith("the repository has no milestone 3:")))'
stone '{"number": 3, "title": "v1", "state": "OPEN", "issues": {"pageInfo": {"hasNextPage": false, "endCursor": null}, "nodes": []}}'
touch "$tmp/failonce"
start --milestone 3
check "  a read that fails once is asked again" sj '.milestone == 3 and .problems == []'
rm "$tmp/milestone"
start --milestone 3
check "  one GitHub won't give is a problem, never taken as open" sj ".milestone == null and (.problems | length == 1 and (.[0] | startswith(\"milestone 3 couldn't be read\")))"
for bad in '--start --milestone' '--start --milestone x' '--start --milestone 0' '--milestone 3' '--check --milestone 3' '--start --milestone 3 4'; do
    # shellcheck disable=SC2086 # the words are the arguments
    (cd "$BATCH_ROOT" && "$root/batch-settings" $bad) >"$tmp/out" 2>&1; rc=$?
    check "$bad is usage" test "$rc" = 2
done
(cd "$BATCH_ROOT" && "$root/batch-settings" --start extra) >"$tmp/out" 2>&1; rc=$?
check "--start with an extra argument is usage" test "$rc" = 2

rm "$file"
settings --check
check "no settings file is a problem too" test "$rc" = 2

echo "test settings: $checks checks, $failures failures"
[[ $failures == 0 ]]
