# claude-kit

A public Claude Code plugin marketplace. Everything committed here is published.

## Adding a plugin

1. Create `plugins/<name>/` (kebab-case) with `.claude-plugin/plugin.json` (`name`, `description`, `author`, `homepage`, `repository`, `license`, `keywords`) and a `README.md` that says what it does, what it needs, and its settings.
2. Add its entry to `.claude-plugin/marketplace.json`, with the same description.
3. Put component folders at the plugin root, never inside `.claude-plugin/`. Hook commands call scripts through `"${CLAUDE_PLUGIN_ROOT}"`; a script reads the project from `CLAUDE_PROJECT_DIR`.
4. Add offline tests under `tests/`, and run `tests/run.sh`.
5. Add a row to the README's Plugins table.

## Rules

- **Nothing personal or private:** no hostnames, IPs, home paths, account or App ids, keys, or names of private services. Settings a user must supply come from environment variables or the plugin's `userConfig`, with no defaults that point at one person's setup.
- **Hooks never break a session:** a hook script exits 0 on its own errors and stays inside its `timeout`; slow work runs in the background.
- **No `version`** in `plugin.json` or the marketplace entry: installs track commits.

## Agent skills

### Issue tracker

Issues live in this repo's GitHub Issues, managed with the `gh` CLI. See `docs/agents/issue-tracker.md`.

### Triage labels

The five default labels: `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: one `GLOSSARY.md` and `docs/adr/` at the repo root. See `docs/agents/domain.md`.
