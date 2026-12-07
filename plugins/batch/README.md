# batch

A Claude Code workflow that works through a set of GitHub issues in rounds. Each round:

1. triages up to 10 issues, putting the questions only the owner can answer on a local panel;
2. builds each issue test-first in its own worktree, blockers first, and merges it into an integration branch;
3. reviews the whole branch through two lenses, verifies each finding, and fixes what holds;
4. runs the project's gate, opens one draft PR, and fixes CI until it is green;
5. lands a clean batch, or leaves the PR as a draft and reports why.

Issues the owner answers while the round builds join it. An issue too large for one build is split into sub-issues.

```
/plugin install batch@claude-kit
/batch:batch 48 50        # named issues, with their sub-issues and blockers
/batch:batch              # the queue: open issues labeled ready-for-agent or needs-triage
```

The workflow's rules live in its runbook, [`reference/batch-workflow.md`](reference/batch-workflow.md). Its agents read their section with `batch-runbook '<section>'`.

## What it needs

- **A GitHub repository** whose default branch is `main`. GitHub's sub-issues and issue dependencies give the build order. The triage labels are `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human` and `wontfix`.
- **Tools on this computer:** `git`, `gh` (signed in), `jq`, `python3`, `curl`, and whatever the project's gate runs.
- **A settings file,** `.claude/batch.env`, in the project, with at least `BATCH_GATE`: see [Settings](#settings).
- **Disk** for a few worktrees at once, each the size of a built checkout.
- **A long session.** The owner's session runs the rounds and must stay open.

The panel is a page on `127.0.0.1` that only this computer reaches. It takes answers only from its own page.

## What it ships

- **The workflow,** `workflows/batch.js`, run as `/batch:batch`.
- **Four role agents,** `batch:batch-reader`, `batch:batch-builder`, `batch:batch-gater` and `batch:batch-runner`, each limited to the tools its steps need.
- **Two hooks:**
  - `hooks/batch-guard.sh` refuses a role the commands its steps never run, such as a reader's commit or a builder's PR.
  - `hooks/batch-step.sh` feeds the panel's live view, and telemetry when it is on.

  Both act only inside the four agents, and pass every other session's tool calls at once.
- **Commands on the Bash `PATH`:**
  - running the round: `batch-id`, `batch-settings`, `batch-scope`, `batch-leaf`, `batch-capacity`, `batch-wt-setup`, `batch-gate`, `batch-land`, `batch-parents` and `batch-next`;
  - the owner's view: `batch-panel` and `batch-runbook`;
  - GitHub and the optional parts: `batch-gh`, `batch-app`, `batch-jev`, `batch-record` and `batch-telemetry`.

## Settings

Put them in `.claude/batch.env` at the project's root, one `KEY=value` a line; `~` and `$HOME` are expanded. An environment variable of the same name overrides each line. Every script reads the main checkout's file, so the worktrees see the same settings. The file holds no secret, and can be committed.

```
# .claude/batch.env
BATCH_GATE=make check
BATCH_PANEL_PORT=8790
```

| Setting | Default | |
|---|---|---|
| `BATCH_GATE` | none: required | The command the project's CI runs, run from the checkout's root. The Gate step runs it once a round, on the integration branch with `main` merged in. |
| `BATCH_OWNER_PATHS` | `^(\.claude/\|\.github/\|CLAUDE\.md$\|AGENTS\.md$)` | An extended regex over repository paths. A batch touching one passes, stays a draft labeled `batch-passed`, and waits for the owner to merge it. |
| `BATCH_LAND` | `gh` | How a clean batch lands. `gh` marks the PR ready and turns on squash auto-merge, pinned to the reviewed head. `ready` only marks it ready, for a repository whose own workflow turns on auto-merge. |
| `BATCH_PANEL_PORT` | `8790` | The panel's port on `127.0.0.1`. Give each project its own. |
| `BATCH_PANEL_OPEN` | `1` | `0` prints the panel's address instead of opening it in the browser. |
| `BATCH_WORKTREES` | `<checkout>/../<project>-worktrees` | Where the integration and build worktrees go. |
| `BATCH_WT_SETUP` | none | A command `batch-wt-setup` runs in each new worktree, such as `npm ci`. |
| `BATCH_WORKTREE_GB` | `10` | A built worktree's size, for the capacity check. |
| `BATCH_MIN_FREE_GB`, `BATCH_MIN_MEM_GB`, `BATCH_MAX_LOAD` | `20`, `4`, ¾ of the CPUs | Disk kept free past every worktree, memory a build needs, and the load a new build starts under. |
| `BATCH_BUILDER_DENY` | none | An extended regex over Bash commands the builder may not run, such as the whole test suite (`cargo test --workspace`). The full suite is the Gate step's. |
| `BATCH_PROJECT` | the main checkout's folder name | The state folder's name, `~/.local/state/batch/<project>/`, and the telemetry's project tag. |
| `BATCH_PASSED_LABEL` | `batch-passed` | The label on a PR that passed but waits on the owner. |

### Optional parts

All are off until set.

- **A GitHub App for the API calls.** Set `BATCH_APP_ENV` to a file, mode 600, outside the repository, naming the App:
  - `BATCH_APP_ID`, `BATCH_APP_INSTALLATION_ID` and `BATCH_APP_SLUG`;
  - its key, as `BATCH_APP_KEY_FILE`, or as `BATCH_APP_KEY_OP`, a 1Password reference. `BATCH_APP_OP_KEYCHAIN` can name the macOS keychain service holding the `op` service-account token.

  `batch-gh` then runs `gh` as the App, so a run spends the App's API quota and not the owner's. Without it, `batch-gh` runs `gh` as the owner. See the runbook's *The batch App*.
- **Jev.** TypeSafe's Jev is an outside service that answers typed questions with probabilities. Each step has a rule for running without it.
  - `BATCH_JEV=1` turns it on, to add a second opinion to triage, the Decider and review findings.
  - The key comes from `TYPESAFE_API_KEY`, or from what `BATCH_JEV_KEY_CMD` prints, such as a secret manager's read command.
  - `BATCH_JEV_SETS` names a project's own question sets, which replace `lib/jev.json`.
- **Telemetry.** `BATCH_OTLP_URL`, an OTLP/HTTP logs endpoint, turns on one record per step, issue and round: names, ids, counts and timings only.
  - Records spool under the state folder while the collector is unreachable.
  - `lib/dashboard.json` is a Grafana board for them, which reads a Loki data source.

## Tests

`tests/batch/run.sh` runs the offline tests: the workflow with fake agents, which spend no tokens, the guard, the step feed, the panel, and each script against a fake `gh`. The repository's `tests/run.sh` runs them too.
