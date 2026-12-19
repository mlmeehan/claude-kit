#!/usr/bin/env bash
# Tests batch-bucket, the round records' copy in an S3 bucket: two computers (two state folders) and a pretend S3
# service (s3_server.py) that checks every signature. The signer itself is held to AWS's own worked example.
set -uo pipefail
tmp=$(mktemp -d)
pids=()
trap 'kill "${pids[@]}" 2>/dev/null; rm -rf "$tmp"' EXIT
here=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=env.sh
. "$here/env.sh"
checks=0 failures=0 rc=0
check() { checks=$((checks + 1)); if "${@:2}"; then :; else failures=$((failures + 1)); echo "FAIL: $1 (exit $rc, out '$(head -c 400 "$tmp/out")', err '$(head -c 400 "$tmp/err")')"; fi; }
: >"$tmp/out"; : >"$tmp/err"

# "GET Bucket (List Objects)" in AWS's "Authenticating Requests: Using the Authorization Header (Signature Version 4)":
# its date, keys and signature. The keys are AWS's published examples, in two parts so no scanner takes them for real.
PYTHONPATH=$plugin/lib python3 - >"$tmp/out" 2>"$tmp/err" <<'EOF'
import calendar, hashlib, s3
when = calendar.timegm((2013, 5, 24, 0, 0, 0))
keys = ("AKIAIOSFODNN7" + "EXAMPLE", "wJalrXUtnFEMI/K7MDENG/" + "bPxRfiCYEXAMPLEKEY", "")
h = s3.sign("GET", "examplebucket.s3.amazonaws.com", "/", [("prefix", "J"), ("max-keys", "2")], {}, hashlib.sha256(b"").hexdigest(), when, "us-east-1", keys)
assert h["Authorization"].endswith("Signature=34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7"), h
EOF
rc=$?
check "AWS's own example signs the same" test "$rc" = 0

id=TESTKEYID secret=test-secret-value
mkdir "$tmp/s3"
serve() { python3 "$here/s3_server.py" "$tmp/s3" "$id" "$secret" >"$tmp/port" & pids+=($!); for _ in $(seq 50); do [[ -s $tmp/port ]] && break; sleep 0.1; done; port=$(cat "$tmp/port"); }
serve
export BATCH_S3_URL=http://127.0.0.1:$port BATCH_S3_BUCKET=records BATCH_S3_PREFIX=/team/a+b/
export BATCH_S3_KEY_CMD="echo $id; echo $secret"
# on COMPUTER ARGS...: batch-bucket on one of two computers.
on() { XDG_STATE_HOME=$tmp/$1 "$root/batch-bucket" "${@:2}" >"$tmp/out" 2>"$tmp/err"; rc=$?; }
hist() { echo "$tmp/$1/batch/testproj/history"; }
# record COMPUTER BATCH RUN WORD: a round's record and its escalations.
record() {
    local h; h=$(hist "$1"); mkdir -p "$h/escalations" "$h/raw"
    echo "{\"batch\": \"$2\", \"runs\": [\"$3\"], \"reasons\": [\"$4\"]}" >"$h/$2.json"
    echo "{\"batch\": \"$2\", \"schema\": 1, \"escalations\": [{\"answer\": \"$4\"}]}" >"$h/escalations/$2.json"
    echo transcript >"$h/raw/$2.tar.gz"
}
out() { jq -e "$1" "$tmp/out" >/dev/null; }
sent() { (cd "$tmp/s3/objects" && printf '%s\n' *) | sed 's/%2F/\//g; s/%25/%/g'; }
B=2031-02-03-1
record one "$B" wf_aaa first; record one 2031-02-03-2 wf_bbb second

on one --push
check "--push puts up each record and its escalations" out '. == {"pushed": 4, "waiting": 0}' && check "  exit 0, quietly" test "$rc" = 0 -a ! -s "$tmp/err"
check "  by project, batch and run" test "$(sent | head -2 | tr '\n' ' ')" = "team/a+b/testproj/$B/wf_aaa/escalations.json team/a+b/testproj/$B/wf_aaa/round.json "
check "  never the transcripts" test "$(sent | grep -vcE '/(round|escalations)\.json$')" = 0
check "  the newest round first" grep -q 2031-02-03-2 <(head -1 "$tmp/s3/log")
on one --push
check "  once each" out '.pushed == 0'
echo "{\"batch\": \"$B\", \"schema\": 1, \"escalations\": [{\"answer\": \"later\"}]}" >"$(hist one)/escalations/$B.json"
on one --push
check "an answer that came later goes up again" out '. == {"pushed": 1, "waiting": 0}'

# The other computer gave a round of its own the same id.
record two "$B" wf_ccc other
on two --push
check "a second computer's round of the same id replaces nothing" test "$(sent | grep -c "/$B/")" = 4
on two --pull
check "--pull brings down what this computer lacks, page by page" out '. == {"pulled": 4, "kept": 0}'
got=$(hist two)/bucket/$B/wf_aaa
check "  as it was made" cmp -s "$got/round.json" "$(hist one)/$B.json" && check "  its later answer too" grep -q later "$got/escalations.json"
check "  apart from its own" grep -q other "$(hist two)/$B.json" && check "  which it doesn't bring down" test ! -e "$(hist two)/bucket/$B/wf_ccc"
check "  readable by its owner alone" test "$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$got/round.json")" = 0o600
on two --pull
check "  once" out '. == {"pulled": 0, "kept": 4}'
on two --push
check "  and never puts another computer's up" out '.pushed == 0'
echo "{\"batch\": \"$B\", \"schema\": 1, \"escalations\": []}" >"$(hist one)/escalations/$B.json"
on one --push; on two --pull
check "  one changed since comes down again" out '. == {"pulled": 1, "kept": 3}'
XDG_STATE_HOME=$tmp/two BATCH_OTLP_URL=http://127.0.0.1:9/v1/logs BATCH_JOURNALS_DIR=$tmp/none "$root/batch-tally" --pending --send >"$tmp/out" 2>"$tmp/err"
check "another computer's escalations are never sent from here" test ! -e "$tmp/two/batch/testproj/telemetry/spool.jsonl"

# What the bucket holds is checked before it becomes a file.
objects=$tmp/s3/objects
put() { printf '%s' "$2" >"$objects/${1//\//%2F}"; }
put "team/a+b/testproj/../../x/round.json" '{"batch": "x"}'
put "team/a+b/testproj/$B/../round.json" "{\"batch\": \"$B\"}"
put "team/a+b/testproj/$B/wf_x/other.json" "{\"batch\": \"$B\"}"
on two --pull
check "a key of another shape is passed over" test "$rc" = 0 && check "  no file" test ! -e "$(hist two)/bucket/round.json" -a ! -e "$(hist two)/bucket/$B/wf_x"
put "team/a+b/testproj/$B/wf_bad/round.json" '{"batch": "2031-01-01-1"}'
on two --pull
check "one that isn't its round's record is left, and named" grep -q "$B/wf_bad/round.json isn't that round's record" "$tmp/err" && check "  exit 1, no file" test "$rc" = 1 -a ! -e "$(hist two)/bucket/$B/wf_bad"
rm "$objects"/*wf_bad*

# Nothing that goes wrong shows a credential or S3's own text, or loses a record.
quiet() { ! grep -qE "$secret|$id|Traceback" "$tmp/out" "$tmp/err"; }
record one 2031-02-04-1 wf_ddd third
for s in 403 503 302; do
    echo "$s" >"$tmp/s3/answer"; : >"$tmp/s3/log"
    on one --push
    check "S3 answers $s: exit 1, one line" test "$rc" = 1 -a "$(wc -l <"$tmp/err" | tr -d ' ')" = 1 && check "  the status and code alone" grep -q "HTTP $s SlowDown" "$tmp/err" && check "  no credential" quiet
    check "  asked once, the rest wait" test "$(wc -l <"$tmp/s3/log" | tr -d ' ')" = 1 && check "  counted" out '. == {"pushed": 0, "waiting": 2}'
done
echo 413 >"$tmp/s3/answer"; : >"$tmp/s3/log"
on one --push
check "one file refused as too large doesn't stop the next" test "$(wc -l <"$tmp/s3/log" | tr -d ' ')" = 2
rm "$tmp/s3/answer"
BATCH_S3_KEY_CMD="echo $id; echo wrong" on one --push
check "a wrong secret: refused" grep -q "HTTP 403 SignatureDoesNotMatch" "$tmp/err" && check "  no credential" quiet
for c in "echo $id $secret >&2; exit 3" "echo $id" "printf '$id\n$secret\x01x\n'" ":"; do
    BATCH_S3_KEY_CMD=$c on one --push
    check "credentials from '${c:0:12}…' can't be used: exit 1" test "$rc" = 1 && check "  no credential" quiet
done
BATCH_S3_KEY_CMD='' on one --push
check "no credentials: says which" grep -q "AWS_ACCESS_KEY_ID" "$tmp/err"
printf 'AWS_ACCESS_KEY_ID=%s\nAWS_SECRET_ACCESS_KEY=%s\n' "$id" "$secret" >"$BATCH_ROOT/.claude/batch.env"
BATCH_S3_KEY_CMD='' on one --push
check "  never from the settings file" test "$rc" = 1
: >"$BATCH_ROOT/.claude/batch.env"

# A round ends as it always did with the bucket unreachable, and its record goes up later.
printf '#!/usr/bin/env bash\nexit 1\n' >"$tmp/nogh" && chmod +x "$tmp/nogh"
next() { (cd "$BATCH_ROOT" && XDG_STATE_HOME=$tmp/one BATCH_JOURNALS_DIR=$tmp/none BATCH_GH=$tmp/nogh "$root/batch-next" --args '{}') >"$tmp/out" 2>"$tmp/err"; rc=$?; }
BATCH_S3_URL='' BATCH_S3_BUCKET='' next
was=$rc; cp "$tmp/out" "$tmp/out0"; cp "$tmp/err" "$tmp/err0"
BATCH_S3_URL=http://127.0.0.1:9 next
check "bucket unreachable: batch-next ends the same" test "$rc" = "$was" && check "  prints the same" cmp -s "$tmp/out" "$tmp/out0" && check "  one warning more" grep -q "next: batch-bucket: the records wait for the next round" "$tmp/err"
next
check "  next time it goes up" test "$(sent | grep -c 2031-02-04-1)" = 2 && check "  with no warning" cmp -s "$tmp/err" "$tmp/err0"
AWS_ACCESS_KEY_ID=$id AWS_SECRET_ACCESS_KEY=$secret BATCH_S3_KEY_CMD='' BATCH_S3_PREFIX='' on one --push
check "credentials from the environment; a new address gets everything" out '. == {"pushed": 6, "waiting": 0}'

# A slow bucket: a push stops at its time, between records and inside one, and what went up stays up.
for i in 1 2 3 4; do record one "2031-03-0$i-1" "wf_s$i" slow; done
echo 0.3 >"$tmp/s3/slow"
t=$SECONDS; on one --push --within 2
check "a slow bucket: stops in time" test $((SECONDS - t)) -le 8 && check "  some went up, the rest wait" out '.pushed > 0 and .waiting > 0 and .pushed + .waiting == 14' && check "  says why" grep -q "out of time" "$tmp/err"
n=$(jq .waiting "$tmp/out")
echo 20 >"$tmp/s3/slow"
t=$SECONDS; on one --push --within 1
check "one that doesn't answer: stops in time" test $((SECONDS - t)) -le 8 && check "  none went up" out '.pushed == 0' && check "  one line" test "$(wc -l <"$tmp/err" | tr -d ' ')" = 1
rm "$tmp/s3/slow"
on one --push
check "  only those left go up after" out ".pushed == $n and .waiting == 0"

# Settings.
BATCH_S3_URL='' BATCH_S3_BUCKET='' on one --push
check "no bucket set: nothing to do" test "$rc" = 0 -a ! -s "$tmp/err"
BATCH_S3_URL='' BATCH_S3_BUCKET='' on one --pull
check "  --pull says so: exit 2" test "$rc" = 2
BATCH_S3_BUCKET='' on one --push
check "an address without a bucket: exit 2" test "$rc" = 2
for u in "ftp://h" "http://$id:$secret@h" "h:9000" "https://h/?x=1"; do
    BATCH_S3_URL=$u on one --push
    check "a bad address: exit 2" test "$rc" = 2 && check "  not repeated" quiet
done

echo "test bucket: $checks checks, $failures failures"
((failures == 0))
