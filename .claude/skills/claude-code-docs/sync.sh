#!/usr/bin/env bash
# Mirrors the Claude Code docs (https://code.claude.com/docs) as Markdown into docs/claude-code/.
#
#   .claude/skills/claude-code-docs/sync.sh [DEST]            syncs the mirror
#   .claude/skills/claude-code-docs/sync.sh --verify [DEST]   checks every page against MANIFEST.json, fetching nothing
#
# A sync reads the site's llms.txt index, fetches every English page's .md, and removes pages the index no longer lists.
# It writes docs/claude-code/INDEX.md (the index, linked to the local copies) and MANIFEST.json: each page's SHA-256,
# size, created and updated times, and the server's Last-Modified (manifest.py). It prints the pages added, changed and
# removed. Exits 1 when the index can't be fetched, so a failed run never empties the mirror; --verify exits 1 on any
# missing, changed or unlisted file.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(git -C "$here" rev-parse --show-toplevel) || exit 2
if [[ ${1:-} == --verify ]]; then
    exec python3 "$here/manifest.py" verify "${2:-$root/docs/claude-code}"
fi
dest=${1:-$root/docs/claude-code}
base=https://code.claude.com/docs
tmp=$(mktemp -d) || exit 1
trap 'rm -rf "$tmp"' EXIT

curl -fsSL --max-time 30 "$base/llms.txt" -o "$tmp/llms.txt" || { echo "sync: can't fetch $base/llms.txt" >&2; exit 1; }
grep -oE "$base/en/[A-Za-z0-9/_-]+\.md" "$tmp/llms.txt" | sort -u >"$tmp/urls"
count=$(wc -l <"$tmp/urls" | tr -d ' ')
((count > 50)) || { echo "sync: the index lists only $count pages; leaving the mirror alone" >&2; exit 1; }

mkdir -p "$tmp/pages" "$tmp/headers"
fetch() {
    local url=$1 rel=${1#"$base/en/"}
    mkdir -p "$tmp/pages/$(dirname "$rel")" "$tmp/headers/$(dirname "$rel")"
    curl -fsSL --retry 2 --max-time 60 -D "$tmp/headers/$rel.h" "$url" -o "$tmp/pages/$rel" ||
        { rm -f "$tmp/pages/$rel" "$tmp/headers/$rel.h"; echo "$rel" >>"$tmp/failed"; }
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
rm -f "$dest/SYNCED"
python3 "$here/manifest.py" update "$dest" "$tmp/headers" || { echo "sync: the manifest wasn't written" >&2; exit 1; }
failed=$( [[ -f $tmp/failed ]] && wc -l <"$tmp/failed" | tr -d ' ' || echo 0)
[[ $failed == 0 ]] || { echo "failed to fetch (kept the old copy):"; sed 's/^/  /' "$tmp/failed"; }
echo "sync: $count pages; $added added, $changed changed, $removed removed, $failed failed"
