#!/usr/bin/env bash
# Mirrors the Claude Code docs (https://code.claude.com/docs) as Markdown into docs/claude-code/.
#
#   .claude/skills/claude-code-docs/sync.sh [DEST]
#
# Reads the site's llms.txt index, fetches every English page's .md, removes pages the index no longer lists, and
# writes docs/claude-code/INDEX.md (the index, linked to the local copies) and SYNCED (the date and page count).
# Prints the pages added, changed and removed. Exits 1 when the index can't be fetched, so a failed run never
# empties the mirror.
set -uo pipefail
root=$(git -C "$(dirname "$0")" rev-parse --show-toplevel) || exit 2
dest=${1:-$root/docs/claude-code}
base=https://code.claude.com/docs
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT

curl -fsSL --max-time 30 "$base/llms.txt" -o "$tmp/llms.txt" || { echo "sync: can't fetch $base/llms.txt" >&2; exit 1; }
grep -oE "$base/en/[A-Za-z0-9/_-]+\.md" "$tmp/llms.txt" | sort -u >"$tmp/urls"
count=$(wc -l <"$tmp/urls" | tr -d ' ')
((count > 50)) || { echo "sync: the index lists only $count pages; leaving the mirror alone" >&2; exit 1; }

mkdir -p "$tmp/pages"
fetch() {
    local url=$1 rel=${1#"$base/en/"}
    mkdir -p "$tmp/pages/$(dirname "$rel")"
    curl -fsSL --retry 2 --max-time 60 "$url" -o "$tmp/pages/$rel" || { rm -f "$tmp/pages/$rel"; echo "$rel" >>"$tmp/failed"; }
}
export -f fetch
export base tmp
xargs -P 8 -I{} bash -c 'fetch "$@"' _ {} <"$tmp/urls"

mkdir -p "$dest"
added=0 changed=0 removed=0
while IFS= read -r url; do
    rel=${url#"$base/en/"}
    [[ -f $tmp/pages/$rel ]] || continue
    if [[ ! -f $dest/$rel ]]; then
        echo "added: $rel"; added=$((added + 1))
    elif ! cmp -s "$tmp/pages/$rel" "$dest/$rel"; then
        echo "changed: $rel"; changed=$((changed + 1))
    else
        continue
    fi
    mkdir -p "$dest/$(dirname "$rel")"
    cp "$tmp/pages/$rel" "$dest/$rel"
done <"$tmp/urls"

# A page the index dropped goes; one that failed to fetch this time stays.
while IFS= read -r f; do
    rel=${f#"$dest/"}
    grep -qxF "$base/en/$rel" "$tmp/urls" && continue
    rm -f "$f"; echo "removed: $rel"; removed=$((removed + 1))
done < <(find "$dest" -name '*.md' ! -name INDEX.md)
find "$dest" -type d -empty -delete

sed -E "s#\($base/en/([^)]+\.md)\)#(\1)#g" "$tmp/llms.txt" >"$dest/INDEX.md"
printf 'synced %s from %s/llms.txt: %s pages\n' "$(date -u +%F)" "$base" "$count" >"$dest/SYNCED"
failed=$( [[ -f $tmp/failed ]] && wc -l <"$tmp/failed" | tr -d ' ' || echo 0)
[[ $failed == 0 ]] || { echo "failed to fetch (kept the old copy):"; sed 's/^/  /' "$tmp/failed"; }
echo "sync: $count pages; $added added, $changed changed, $removed removed, $failed failed"
