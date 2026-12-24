---
paths:
  - "plugins/*/bin/**"
  - "plugins/*/hooks/**"
  - "plugins/*/lib/**"
---

# Plugin scripts and hooks

- The bash scripts start `#!/usr/bin/env bash` (sourced libraries carry `# shellcheck shell=bash`) and pass `shellcheck -x` under the repo's `.shellcheckrc`.
- The repo states no minimum bash. The scripts here run under macOS's `/bin/bash` 3.2 today (the gate, guard, files, settings, id, capacity and step tests pass with it) and use no associative arrays, `mapfile` or `${x^^}`. Keep it that way, or say in the plugin README that it needs a newer bash.
- The python3 scripts import only the standard library, plus `lib/common.py` through `sys.path`. They keep Python 3.9 syntax: `tests/run.sh` parses them as 3.9.
- In the batch plugin, settings and paths come from `lib/common.sh` and `lib/common.py`; keep the two in step. GitHub goes through `$BATCH_GH`, never a bare `gh`.
- A hook never breaks a session. On its own errors (bad input, a missing tool, a failed source) it exits 0 with no output. It stays inside its `timeout` in `hooks.json`, and slow work goes to the background (`batch-step.sh` sends with `( ... ) & disown`). Exit 2 with a reason on stderr is only for a deliberate refusal, as `batch-guard.sh` and `batch-files.sh` do.
- Hook commands call scripts as `"${CLAUDE_PLUGIN_ROOT}"/hooks/...`; a script reads the project from `CLAUDE_PROJECT_DIR`, or the hook input's `cwd`.
- A new or renamed command in `bin/` goes in the README's "Commands on the Bash `PATH`" list: `tests/batch/workflow.cjs` checks it both ways.
- Run the tests for what you changed: `tests/batch/affected.sh <files>` (for `bin/batch-<x>` or `hooks/batch-<x>.sh`, that is `tests/batch/<x>.sh` and the other tests that run it themselves; one that reaches it only through another script isn't picked, so `tests/run.sh` still comes before a commit). The other plugins' hooks are tested by `tests/hooks.sh`.
