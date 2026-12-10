---
paths:
  - "plugins/*/.claude-plugin/**"
  - ".claude-plugin/**"
---

# Plugin manifests

- No `version` in a `plugin.json` or a marketplace entry: installs track commits. `tests/run.sh` fails on one.
- `plugin.json` has `name`, `description`, `author`, `homepage`, `repository`, `license` and `keywords`. The plugin's entry in `.claude-plugin/marketplace.json` has the same `description`, word for word.
- Only the manifest lives in `.claude-plugin/`. Component folders (`agents/`, `hooks/`, `bin/`, `workflows/`, `skills/`) sit at the plugin root.
- Check with `claude plugin validate plugins/<name>` and `claude plugin validate .`. The warning for the missing `version` is by design, so don't use `--strict`.
- A new plugin also gets a row in the README's Plugins table (CLAUDE.md, "Adding a plugin").
