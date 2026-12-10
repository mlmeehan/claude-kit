# shellcheck shell=bash
# Sourced by each batch test: the plugin's paths, and settings and state of the test's own, so no test reads the
# settings of the checkout it runs in or writes to a real state folder. The caller sets tmp first.
# shellcheck disable=SC2034,SC2154 # sets plugin and root for the caller, and reads the caller's tmp
plugin=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../plugins/batch" && pwd)
root=$plugin/bin
for v in $(compgen -e | grep '^BATCH_'); do unset "$v"; done
mkdir -p "$tmp/project/.claude"
: >"$tmp/project/.claude/batch.env"
export BATCH_ROOT=$tmp/project BATCH_PROJECT=testproj XDG_STATE_HOME=$tmp/xdg
# sumof [TEXT]: the --sum of TEXT (else of stdin) that a base64 argument carries, <UTF-8 bytes>:<crc32>, as
# workflows/batch.js computes it; zlib's CRC-32, not the plugin's, so a test holds the plugin to the standard one.
sumof() { if (($#)); then printf '%s' "$1"; else cat; fi | python3 -c 'import sys, zlib; b = sys.stdin.buffer.read(); print(f"{len(b)}:{zlib.crc32(b):08x}")'; }
# retyped TEXT: TEXT's base64 as a command agent might retype it: one character wrong, still base64, and still decoding
# to TEXT with its last x a y, so JSON that parses. A script handed it with TEXT's sum must refuse it.
retyped() {
    python3 -c 'import base64, sys
t = sys.argv[1]; i = t.rindex("x"); a = base64.b64encode(t.encode()).decode()
b = base64.b64encode((t[:i] + "y" + t[i + 1:]).encode()).decode()
assert len(a) == len(b) and sum(p != q for p, q in zip(a, b)) == 1, (a, b)
print(b)' "$1"
}
