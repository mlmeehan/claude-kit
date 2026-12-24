# claude-kit

Plugins for [Claude Code](https://code.claude.com): workflows, skills, agents and hooks, offered as one plugin marketplace.

## Install

```
/plugin marketplace add mlmeehan/claude-kit
/plugin install <plugin>@claude-kit
```

Plugins carry no `version`, so you get each plugin as of the latest commit. Run `/plugin marketplace update claude-kit` to update, or turn on auto-update for the marketplace in `/plugin`.

## Plugins

| Plugin | What it does |
|---|---|
| [yubikey-otp-guard](plugins/yubikey-otp-guard) | Refuses a prompt holding a YubiKey one-time code, so a stray key touch never reaches the model. |
| [rust-target-sweep](plugins/rust-target-sweep) | Keeps a Rust project's `target/` in check at session start. |
| [batch](plugins/batch) | Works through a set of GitHub issues in rounds: triage, test-first builds in worktrees, a whole-branch review, the gate and CI, then one PR per round. |
| [safe-cleanup](plugins/safe-cleanup) | Asks before a git cleanup that can lose work, and lists what would go. Its skill tidies up after a merged PR. |

## Layout

Each plugin is a folder under `plugins/`, listed in [`.claude-plugin/marketplace.json`](.claude-plugin/marketplace.json):

```
plugins/<name>/
├── .claude-plugin/plugin.json
├── README.md
├── skills/<skill>/SKILL.md     skills, run as /<name>:<skill>
├── agents/*.md                 subagents
├── hooks/hooks.json            hooks; scripts beside it, called as "${CLAUDE_PLUGIN_ROOT}"/hooks/...
├── workflows/*.js              Workflow scripts, run as /<name>:<meta.name>
└── bin/                        executables put on the Bash PATH
```

A plugin holds only the folders it uses. See [CLAUDE.md](CLAUDE.md) for adding one.

## Checks

`tests/run.sh` checks the marketplace and every plugin's manifest (`tests/manifests.sh`: `claude plugin validate`, and that the marketplace and this README agree with each plugin), ShellCheck on the scripts, a Python syntax check, a scan for personal data in what git would publish (`tests/privacy.sh`), and the offline tests. CI runs the same on every pull request and every push to `main`.

CI sees a commit only once it is pushed, and this repo is public. So `.githooks/pre-commit` runs the personal-data scan on each commit before it is made, in every worktree of a clone where it is on.

A Claude Code session in this repo turns it on as it starts. Without one, run `.githooks/setup` once in each clone; `.githooks/setup --check` says whether it is on. Both leave git hooks of your own alone and say so. In a session, `.claude/hooks/commit-guard.sh` refuses a commit while the hook is off, and one that would skip it.

## License

[MIT](LICENSE)
