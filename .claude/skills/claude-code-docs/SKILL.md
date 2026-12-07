---
name: claude-code-docs
description: Refresh and read the local mirror of the Claude Code docs in docs/claude-code/. Use when the user asks to update, sync or refresh the Claude Code docs, or before relying on a Claude Code fact (plugin, hook, skill, subagent, workflow or settings behaviour) when the mirror's SYNCED date is more than a week old.
---

# Claude Code docs mirror

`docs/claude-code/` holds every English page of https://code.claude.com/docs as Markdown, fetched from the site's `llms.txt` index. `docs/claude-code/INDEX.md` is that index, linked to the local copies, and `docs/claude-code/SYNCED` gives the date of the last sync.

## Reading

Find the page in `INDEX.md`, or grep the mirror (`grep -rl "agent_type" docs/claude-code`), and read only the pages you need. `changelog.md` is the place to look for what changed and when.

## Updating

1. Run `.claude/skills/claude-code-docs/sync.sh`. It prints each page it added, changed or removed, then a summary. If it fails to fetch the index, or the index lists too few pages, it exits 1 and leaves the mirror untouched. A page that fails to fetch keeps its old copy.
2. Read `git diff --stat docs/claude-code`. For each changed page that bears on this repo (plugins, marketplaces, hooks, skills, subagents, workflows, settings, `bin/`, `userConfig`), read its diff, and tell the user what changed. Then check whether `CLAUDE.md`, `README.md`, a plugin, or `docs/claude-code-review.md` relies on what changed.
3. Commit the refresh on its own branch, as `Refresh the Claude Code docs mirror (<date>)`, separately from other work.
