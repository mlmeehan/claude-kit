---
paths:
  - "plugins/*/.claude-plugin/**"
  - ".claude-plugin/**"
---

# Plugin manifests

- No `version` in a `plugin.json` or a marketplace entry: installs track commits.
- `plugin.json` has `name`, `description`, `author`, `homepage`, `repository`, `license` and `keywords`. The plugin's entry in `.claude-plugin/marketplace.json` has the same `description`, word for word.
- Only the manifest lives in `.claude-plugin/`. Component folders (`agents/`, `hooks/`, `bin/`, `workflows/`, `skills/`) sit at the plugin root.
- Check with `tests/manifests.sh` (about 2 s). It fails on a `version`, on any `claude plugin validate` error or warning but the one for the missing `version`, which is by design (so don't use `--strict`), and on a plugin whose marketplace entry, description or README row is missing or differs.
- A new plugin also gets a row in the README's Plugins table (CLAUDE.md, "Adding a plugin").
