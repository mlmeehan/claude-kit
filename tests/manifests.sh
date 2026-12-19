#!/usr/bin/env bash
# The marketplace and every plugin's manifest, from CLAUDE.md's "Adding a plugin" and Rules:
#   - claude plugin validate passes, with no warning but the one for a missing `version`, which is by design. (--strict
#     would fail on that one.) Its notes pass;
#   - no `version`, in a plugin.json or a marketplace entry: installs track commits;
#   - each folder under plugins/ has its marketplace entry, with the same description word for word, and its row in the
#     README's Plugins table; each entry has its folder.
# Run: tests/manifests.sh [ROOT] (default: this repository). Without `claude`, it fails: a check that didn't run isn't
# a pass.
set -uo pipefail
root=${1:-$(cd "$(dirname "$0")/.." && pwd)}
cd "$root" || exit 2
market=.claude-plugin/marketplace.json
fail=0
bad() { printf 'manifests: %s\n' "$*"; fail=1; }
jq empty "$market" 2>/dev/null || { bad "$market is missing or isn't JSON"; exit 1; }

# Every error, and every warning but `version`'s: its path is "version" for a plugin, "plugins[0] plugin.json → version"
# for the marketplace.
validate() {
  local out found
  out=$(claude plugin validate --json "$1" 2>/dev/null)
  found=$(jq -r '[.manifest, .contents[]?] | map(select(. != null))
    | (map(.errors[]? | "error: \(.path // "-"): \(.message // .)")
       + map(.warnings[]? | select((.path // "") | test("(^|→ )version$") | not) | "warning: \(.path // "-"): \(.message // .)"))[]' <<<"$out" 2>/dev/null)
  [[ -z $found ]] || { bad "claude plugin validate $1:"; printf '%s\n' "$found" | sed 's/^/  /'; }
  # Whatever it printed, or didn't: only a success is one.
  [[ $(jq -r '.success' <<<"$out" 2>/dev/null) == true ]] || bad "claude plugin validate $1 didn't succeed"
}
validate .
while IFS= read -r n; do
  [[ -z $n ]] || bad "$market: $n has a \"version\" (installs track commits)"
done < <(jq -r '.plugins[] | select(has("version")) | .name' "$market")

names=()
for p in plugins/*/; do
  p=${p%/} n=${p##*/} m=$p/.claude-plugin/plugin.json
  names+=("$n")
  validate "$p"
  jq empty "$m" 2>/dev/null || { bad "$m is missing or isn't JSON"; continue; }
  [[ $(jq -r .name "$m") == "$n" ]] || bad "$m: its name isn't its folder's, $n"
  jq -e 'has("version") | not' "$m" >/dev/null || bad "$m has a \"version\" (installs track commits)"
  if jq -e --arg s "./$p" 'any(.plugins[]; .source == $s)' "$market" >/dev/null; then
    jq -e --arg s "./$p" --slurpfile m "$m" '.plugins[] | select(.source == $s) | .description == $m[0].description and .name == $m[0].name' "$market" >/dev/null \
      || bad "$n: the name or description in $market and $m differ"
  else
    bad "$n has no entry in $market"
  fi
  grep -qF "| [$n]($p) |" README.md 2>/dev/null || bad "$n has no row in the README's Plugins table"
done
while IFS= read -r s; do
  [[ -z $s || -d $s ]] || bad "$market: $s is no folder"
done < <(jq -r '.plugins[].source | strings' "$market")

[[ $fail == 0 ]] && echo "manifests: ${#names[@]} plugins, no problems"
exit $fail
