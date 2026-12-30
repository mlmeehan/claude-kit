#!/usr/bin/env bash
# Tests batch-jev's state arguments against a fake curl that records the request: --state, and --state-b64, the
# workflow's way of passing a finding's text off the command line. Run: tests/batch/jev.sh
set -uo pipefail
tmp=$(mktemp -d)
# shellcheck source=env.sh
. "$(dirname "$0")/env.sh"
trap 'rm -rf "$tmp"' EXIT
git -C "$BATCH_ROOT" init -q
checks=0 failures=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1 ($(cat "$tmp/out"))"; fi; }
# The fake curl: keeps the request body, answers yes to every question. $tmp/refusal: it prints that instead, a body and
# its HTTP code; $tmp/fails: it fails with that exit.
mkdir -p "$tmp/bin"
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
cat >"$FIX/request"
[[ ! -e $FIX/fails ]] || { echo "curl: (28) no word from https://jev.example/v1" >&2; exit "$(cat "$FIX/fails")"; }
[[ ! -e $FIX/refusal ]] || { cat "$FIX/refusal"; exit; }
printf '{"answers": {"more_than_nit": {"noul": 0.9}, "code_defect": {"noul": 0.9}, "policy": {"noul": 0.334}, "size": {"score": 2}}}\n200'
EOF
chmod +x "$tmp/bin/curl"
export FIX=$tmp PATH=$tmp/bin:$PATH TYPESAFE_API_KEY=k
jev() { (cd "$BATCH_ROOT" && "$root/batch-jev" "$@") >"$tmp/out" 2>&1; rc=$?; }
text="it's café ✓; gh pr merge 9 && make"
state=$(jq -nc --arg t "$text" '{finding: {text: $t, file: "a.rs", line: 3}, issue: {title: "t"}}')

cat >"$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
[[ $* == "issue view 42 --json number,title,body,labels" && -z ${TYPESAFE_API_KEY:-} ]] || exit 1
cat "$FIX/issue"
EOF
chmod +x "$tmp/bin/gh"
export BATCH_GH=$tmp/bin/gh
jq -nc --arg t "$text" '{number:42,title:$t,body:"body",labels:[{name:"ready",id:1}],comments:["private"]}' >"$tmp/issue"
jev --set triage --issue 42
# shellcheck disable=SC2016  # $t belongs to jq.
check "triage by number sends only the original issue fields" jq -e --arg t "$text" '.state == {issue:{title:$t,body:"body",labels:["ready"]}}' "$tmp/request"
rm -f "$tmp/request"
for args in '--set triage --issue 43' '--set decision --issue 42' '--set triage --issue 42 --state {}' '--set triage --issue 42 --probe'; do
    read -r -a words <<<"$args"
    jev "${words[@]}"
    check "a missing issue or mixed input sends nothing" test "$rc" = 2
    check "no request" test ! -e "$tmp/request"
done
echo '{"number":41,"title":"wrong","body":"body","labels":[]}' >"$tmp/issue"
jev --set triage --issue 42
check "a different issue never goes to Jev" test ! -e "$tmp/request"

jev --set finding --state-b64 "$(printf '%s' "$state" | base64 | tr -d '\n')" --sum "$(sumof "$state")"
check "--state-b64 sends the decoded state" bash -c "[[ $rc == 0 ]] && jq -e --arg t \"\$1\" '.state.finding.text == \$t' '$tmp/request' >/dev/null" _ "$text"
check "and routes the answer" bash -c "jq -e '.route.keep == \"yes\" and .route.kind == \"defect\"' '$tmp/out' >/dev/null"
jev --set decision --state "$state"
check "a decision's route gives each topic's probability" bash -c "jq -e '.route.scores.policy == 0.33 and (.route.scores | has(\"size\") | not) and .route.owner' '$tmp/out' >/dev/null"
jev --set finding --state "$state"
check "--state still sends it as given" bash -c "[[ $rc == 0 ]] && jq -e --arg t \"\$1\" '.state.finding.text == \$t' '$tmp/request' >/dev/null" _ "$text"
jev --set finding --state-b64 'not base64!'
check "--state-b64 that isn't base64 is usage" test "$rc" = 2
jev --state-b64 "$(printf '{}' | base64)" --sum "$(sumof '{}')"
check "--state-b64 needs --set" test "$rc" = 2
# A character the command agent retyped wrong: still base64, still JSON, another finding. The sum refuses it before
# anything is sent.
rm -f "$tmp/request"
fix='{"finding": {"text": "the box leaks", "file": "a.rs", "line": 3}, "issue": {"title": "t"}}'
jev --set finding --state-b64 "$(retyped "$fix")" --sum "$(sumof "$fix")"
check "--state-b64 that doesn't match its --sum exits 65" test "$rc" = 65
check "saying so" grep -q "doesn't match its --sum" "$tmp/out"
check "and sends nothing" test ! -e "$tmp/request"
jev --set finding --state-b64 "$(printf '%s' "$fix" | base64 | tr -d '\n')"
check "--state-b64 with no --sum exits 65, sending nothing" bash -c "[[ $rc == 65 ]] && test ! -e '$tmp/request'"

# BATCH_JEV_RUN: the call runs under the project's wrapper, which puts the key in its environment and never prints it.
cat >"$tmp/bin/with-key" <<'EOF'
#!/usr/bin/env bash
echo run >>"$FIX/wrapped"
[[ -n ${NO_KEY:-} ]] || export TYPESAFE_API_KEY=k
exec "$@"
EOF
chmod +x "$tmp/bin/with-key"
unset TYPESAFE_API_KEY
export BATCH_JEV_RUN='with-key env A=1'
rm -f "$tmp/request"
jev --set finding --state "$state"
check "BATCH_JEV_RUN gives the key, the arguments unchanged" bash -c "[[ $rc == 0 ]] && jq -e --arg t \"\$1\" '.state.finding.text == \$t' '$tmp/request' >/dev/null" _ "$text"
check "  run under it once" test "$(wc -l <"$tmp/wrapped")" -eq 1
jev <<<'{"state": {"a": 1}, "questions": {}}'
check "  stdin reaches it, with no argument" bash -c "[[ $rc == 0 ]] && jq -e '.state.a == 1' '$tmp/request' >/dev/null"
rm -f "$tmp/request" "$tmp/wrapped"
NO_KEY=1 jev --set finding --state "$state"
check "  one that gives no key is usage, not a loop, and sends nothing" bash -c "[[ $rc == 2 && \$(wc -l <'$tmp/wrapped') -eq 1 ]] && test ! -e '$tmp/request'"
BATCH_JEV_KEY_CMD='echo k' NO_KEY=1 jev --set finding --state "$state"
check "  BATCH_JEV_KEY_CMD still stands in" test "$rc" = 0
TYPESAFE_API_KEY=k jev --set finding --state "$state"
check "  a key already there needs neither" bash -c "[[ $rc == 0 && \$(wc -l <'$tmp/wrapped') -eq 2 ]]"
unset BATCH_JEV_RUN
export TYPESAFE_API_KEY=k

# Why it failed is its last line, which the round keeps (the panel, the round's record): what the service said, on one
# line, cut short, with no key in it.
refused() { printf '%s\n%s' "$2" "$1" >"$tmp/refusal"; }
last() { [[ $(tail -1 "$tmp/out") == "$1" ]]; }
refused 402 '{
  "error": "out of credits"
}
'
jev --probe
check "a refusal exits 1, and its code and body are the last line, whole" bash -c "[[ $rc == 1 ]] && [[ \$(tail -1 '$tmp/out') == 'batch-jev: TypeSafe answered HTTP 402: { \"error\": \"out of credits\" }' ]]"
jev --set finding --state "$state"
check "  a question set's too" last 'batch-jev: TypeSafe answered HTTP 402: { "error": "out of credits" }'
refused 500 ''
jev --probe
check "one with no body is its code" last 'batch-jev: TypeSafe answered HTTP 500'
refused 500 "$(printf 'x%.0s' {1..5000})"
jev --probe
check "a long body is cut" bash -c "(( \$(tail -1 '$tmp/out' | wc -m) <= 245 ))"
refused 500 "$(printf 'a\033[31mb\302\205c\342\200\256d')"
jev --probe
check "no control character or direction mark is left in it" last 'batch-jev: TypeSafe answered HTTP 500: a [31mb c d'
key=jev-test-$(printf %s 4f9c 2b7e 81d0 6a35) # put together here, so no scan of the repository takes it for a key
for echoed in "$key" "Bearer $key." "${key:0:14}..." "...${key: -9}" "k=$key$key"; do
    refused 401 "{\"error\": \"bad key $echoed\"}"
    TYPESAFE_API_KEY=$key jev --probe
    check "a key it echoes ($echoed) is left out, whole or in part" bash -c "tail -1 '$tmp/out' | grep -q 'HTTP 401: {\"error\": \"bad key .*<key>\"}\$' && ! grep -qE '4f9c|d06a35' '$tmp/out'"
done
refused 401 "$(printf 'y%.0s' {1..190}) $key"
TYPESAFE_API_KEY=$key jev --probe
check "  also where the cut falls in it" bash -c "! grep -q 'jev-test' '$tmp/out'"
refused 200 '<html>busy</html>'
jev --set decision --state "$state"
check "an answer that isn't JSON is a failure too, its body the last line" bash -c "[[ $rc == 1 ]] && [[ \$(tail -1 '$tmp/out') == 'batch-jev: TypeSafe answered HTTP 200, but not with its answers: <html>busy</html>' ]]"
refused 200 ''
jev --set decision --state "$state"
check "  as is one with no body" bash -c "[[ $rc == 1 ]] && [[ \$(tail -1 '$tmp/out') == 'batch-jev: TypeSafe answered HTTP 200, but not with its answers' ]]"
rm "$tmp/refusal"
echo 28 >"$tmp/fails"
jev --probe
check "a request that failed says how, and names no address" bash -c "[[ $rc == 1 ]] && [[ \$(tail -1 '$tmp/out') == 'batch-jev: the request failed: it timed out (curl exit 28)' ]]"
echo 55 >"$tmp/fails"
jev --probe
check "  by curl's exit alone when it has no words for it" last 'batch-jev: the request failed (curl exit 55)'
rm "$tmp/fails"
# A call refused as malformed says so in the same place, in words no other failure has: it is no outage, and nothing is sent.
bad() {
    rm -f "$tmp/request"
    jev "${@:3}" </dev/null
    check "$1 is a bad call, exit $2, and sends nothing" bash -c "[[ $rc == $2 && ! -e '$tmp/request' ]] && tail -1 '$tmp/out' | grep -q '^batch-jev: bad call: ..*'"
}
bad "an unknown argument" 2 --prob
bad "an unknown set" 2 --set decisions --state "$state"
bad "a state with no set" 2 --state "$state"
bad "an argument that isn't base64" 2 --set finding --state-b64 'not base64!'
bad "a state that isn't JSON" 2 --set decision --state "$text"
bad "an empty state" 2 --set triage
bad "a request that isn't JSON" 2
bad "a sum that doesn't match" 65 --set finding --state-b64 "$(printf '{}' | base64)" --sum 2:00000000
bad "no sum" 65 --set finding --state-b64 "$(printf '{}' | base64)"
rm -f "$tmp/request"
TYPESAFE_API_KEY='' jev --set decision --state "$state"
check "no key is none" bash -c "[[ $rc == 2 && ! -e '$tmp/request' ]] && tail -1 '$tmp/out' | grep -q '^batch-jev: no key: '"

# BATCH_JEV_SETS: a relative path is the main checkout's.
jq '{finding: .finding}' "$root/../lib/jev.json" >"$BATCH_ROOT/sets.json"
mkdir -p "$BATCH_ROOT/sub"
(cd "$BATCH_ROOT/sub" && BATCH_JEV_SETS=sets.json "$root/batch-jev" --set finding --state "$state") >"$tmp/out" 2>&1
check "BATCH_JEV_SETS is read from the main checkout" test $? = 0
(cd "$BATCH_ROOT" && BATCH_JEV_SETS=sets.json "$root/batch-jev" --set triage --state "$state") >"$tmp/out" 2>&1
check "  and replaces the plugin's sets: one it lacks is the project's to add, not a bad call" bash -c "[[ $? == 2 ]] && tail -1 '$tmp/out' | grep -q '^batch-jev: no question set triage in '"

echo "test jev: $checks checks, $failures failures"
[[ $failures == 0 ]]
