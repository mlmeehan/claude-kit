# shellcheck shell=bash
# Sourced, never run: telemetry_emit <kind> <json attrs> records one telemetry
# record. It spools the record to the running user's own file and posts every
# unsent line to the collector as OTLP logs; lib/telemetry.py says how, and
# the runbook (Telemetry) where the spool is. The attributes
# are a JSON object of names, shas, counts, durations and load figures only:
# never a command line, output, log text, environment or secret. `source` in
# them names the record's source (adhoc when left out).
#
# It always returns 0 and prints nothing on stdout, under set -euo pipefail
# too: a failed write or post prints one warning on stderr, once per process
# tree (_BATCH_TELEMETRY_WARNED), and the caller's own status is its own.

_telemetry_lib=${BASH_SOURCE[0]%/*}
[ "$_telemetry_lib" != "${BASH_SOURCE[0]}" ] || _telemetry_lib=.
_telemetry_lib=$(CDPATH='' cd "$_telemetry_lib" && pwd)

# telemetry_py SCRIPT ARGS...: runs a telemetry script (the sender, or one
# built on it) under python3 with no stdout, its stderr shown only until the
# process tree's first warning; a failure marks _BATCH_TELEMETRY_WARNED.
# Returns the script's status: callers add `|| true`.
telemetry_py() {
    local rc=0
    if [ -n "${_BATCH_TELEMETRY_WARNED:-}" ]; then
        python3 "$@" >/dev/null 2>&1 || rc=$?
    else
        python3 "$@" >/dev/null || rc=$?
    fi
    [ "$rc" = 0 ] || export _BATCH_TELEMETRY_WARNED=1
    return "$rc"
}

telemetry_emit() {
    local rc=0 warned=${_BATCH_TELEMETRY_WARNED:-}
    if ! command -v python3 >/dev/null 2>&1; then
        rc=127
    else
        telemetry_py "$_telemetry_lib/telemetry.py" emit "${1:-}" "${2:-}" || rc=$?
    fi
    if [ "$rc" != 0 ] && [ -z "$warned" ]; then
        # 3 is the sender's own warning, already printed; anything else (no python3) isn't.
        [ "$rc" = 3 ] || echo "telemetry: warning: the sender didn't run (exit $rc); nothing recorded" >&2
        export _BATCH_TELEMETRY_WARNED=1
    fi
    return 0
}
