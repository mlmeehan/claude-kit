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
