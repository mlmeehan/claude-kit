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
# The fake curl: keeps the request body, answers yes to every question.
mkdir -p "$tmp/bin"
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
cat >"$FIX/request"
printf '{"answers": {"more_than_nit": {"noul": 0.9}, "code_defect": {"noul": 0.9}, "policy": {"noul": 0.334}, "size": {"score": 2}}}\n200'
EOF
chmod +x "$tmp/bin/curl"
export FIX=$tmp PATH=$tmp/bin:$PATH TYPESAFE_API_KEY=k
jev() { (cd "$BATCH_ROOT" && "$root/batch-jev" "$@") >"$tmp/out" 2>&1; rc=$?; }
text="it's café ✓; gh pr merge 9 && make"
state=$(jq -nc --arg t "$text" '{finding: {text: $t, file: "a.rs", line: 3}, issue: {title: "t"}}')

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

echo "test jev: $checks checks, $failures failures"
[[ $failures == 0 ]]
