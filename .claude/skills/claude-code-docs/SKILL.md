---
name: claude-code-docs
description: Refresh, verify and read the local mirror of the Claude Code docs in docs/claude-code/. Use when the user asks to update, sync, refresh or check the Claude Code docs, or before relying on a Claude Code fact (plugin, hook, skill, subagent, workflow or settings behaviour) when the manifest's synced_at is more than a week old.
---

# Claude Code docs mirror

`docs/claude-code/` holds every English page of https://code.claude.com/docs as Markdown, fetched from the site's `llms.txt` index. `docs/claude-code/INDEX.md` is that index, linked to the local copies.

`docs/claude-code/MANIFEST.json` records the last sync (`synced_at`) and, for each page:

- `sha256` and `bytes`;
- `created`: when the mirror first had the page;
- `updated`: when its content last changed, judged by hash;
- `source_last_modified`: the server's `Last-Modified` header at the last fetch. It may mark the site's deploy rather than the page's own edit.

Git doesn't keep file times, so the manifest is the record of them.

## Reading

Find the page in `INDEX.md`, or grep the mirror (`grep -rl "agent_type" docs/claude-code`), and read only the pages you need. `changelog.md` is the place to look for what changed and when.

## Verifying

`.claude/skills/claude-code-docs/sync.sh --verify` fetches nothing. It checks every page against the manifest and names each file that is missing, changed or unlisted, exiting 1 if there is any.

## Updating

1. Run `.claude/skills/claude-code-docs/sync.sh`. It prints each page it added, changed or removed, then a summary, and rewrites `MANIFEST.json`. If it fails to fetch the index, or the index lists too few pages, it exits 1 and leaves the mirror untouched. A page that fails to fetch keeps its old copy.
2. Run `sync.sh --verify`, then read `git diff --stat docs/claude-code`. For each changed page that bears on this repo (plugins, marketplaces, hooks, skills, subagents, workflows, settings, `bin/`, `userConfig`), read its diff, and tell the user what changed. Then check whether `CLAUDE.md`, `README.md`, a plugin, or `docs/claude-code-review.md` relies on what changed.
3. Commit the refresh on its own branch, as `Refresh the Claude Code docs mirror (<date>)`, separately from other work.
