# Claude Code docs review for claude-kit

A review of the mirrored docs in [`claude-code/`](claude-code/INDEX.md) as synced on 2026-12-07 (latest changelog entry v2.1.339), against this repo's files. The mirror has been refreshed since ([`MANIFEST.json`](claude-code/MANIFEST.json) has its `synced_at`); of the later changes, only the one to `bin/` validation (2.1.346) is worked in here. Links are relative to this folder. Section names follow the page's headings. `plugins/batch` is out of scope.

## 1. Cross-session messaging

Source: [`claude-code/cross-session-messaging.md`](claude-code/cross-session-messaging.md) unless noted.

### What it is

Claude can send a plain-text message from one of your Claude Code sessions to another. It is for handing over a finding, coordinating parallel worktrees, getting status from long-running work, or reaching a session on another machine. A message is text Claude writes, never the sender's history or files ("When to use cross-session messaging").

### How it works

- **Tools**: Claude finds targets with `ListAgents` and sends with `SendMessage`. You never call either yourself, and Claude may send without being asked. You can name a target with `@name` from a typeahead (v2.1.232+) ("Message another session").
- **Delivery**: the receiver reads the message between tool calls during a turn. An idle receiver starts a new turn. A delivered message counts toward usage like a typed prompt ("Message delivery").
- **What a message can't do**: it never counts as your consent, so it can't answer a permission prompt. A `/command` in it arrives as plain text, and the receiver's own permission prompts still fire. Claude is told never to ask another session for an action its own session denied ("How a session treats an incoming message").
- **Idle notice**: Claude can subscribe to one notice when a local session next goes idle or exits, through `SendMessage`'s `notify_when_idle`. This needs v2.1.236+ in both sessions, and the subscription is dropped after 12 hours. Only the main conversation can subscribe, and only to sessions on this machine ("Get a notice when another session goes idle").
- **Who is reachable**: `/list-agents` (alias `/peers`) lists subagents, agent-team teammates, other local sessions, and, while connected to Remote Control, cloud sessions and your Remote Control sessions on other machines ("See which sessions Claude can reach").
- **Transport**: on the same machine, messages go over a per-session Unix socket (a named pipe on Windows) and never through Anthropic servers. To other machines and cloud sessions they go through Anthropic servers. A container and its host can't reach each other, and neither can WSL 2 and native Windows ("Message sessions on other machines").
- **Socket for scripts**: Claude Code exports `CLAUDE_CODE_MESSAGING_SOCKET` and `CLAUDE_CODE_MESSAGING_TOKEN` to hooks and Bash commands, before any `SessionStart` hook runs. An optional first line `{"type":"auth","token":"…"}` proves the poster is the session's child; on Windows that line is required. A connection must send a complete line within 30 s. With no `crossSessionInbound` value set, a verified own-child message is delivered ("The session's inbox socket"; [`env-vars.md`](claude-code/env-vars.md)).

### Settings and limits

| Control | Effect | Source |
|---|---|---|
| `crossSessionInbound`: `accept` / `hold` / `refuse` | What this session does with inbound messages. Managed settings, then `--settings`, then user settings: the first value found applies. A project or local value applies only if it is stricter | [`settings-reference.md`](claude-code/settings-reference.md), `crossSessionInbound` |
| No value set | Decided per message by permission-mode class: a prompting receiver holds messages only from bypassing senders, and a bypassing receiver holds everything except messages from bypassing senders | "Control inbound messages" |
| `dialogExpiry` | A held message's approval dialog closes after 5 min by default; `"never"` keeps default-held messages in `-p` | "Non-interactive sessions" |
| `isolatePeerMachines: true` | Asks before any message leaves the machine, even in `bypassPermissions`. Any scope can turn it on; none can turn it off | "Require approval for cross-machine messages" |
| Deny `SendMessage`, `ListAgents` | Stops sending and listing. This also removes messaging to subagents and teammates | "Turn off cross-session messaging" |

Limits ("Limitations", "Availability"):
- Plain text only. Same-machine messages are capped at about 1M serialized characters.
- Bursts are refused at the sender. At most 50 accepted messages are queued and 100 held, and the oldest held message is dropped past that.
- Slow loops between two sessions can run for thousands of messages, and every one costs usage.
- Version requirements: v2.1.224 (macOS, Linux, WSL 2), v2.1.234 (native Windows), and v2.1.248 for same-machine messaging on Bedrock, Vertex, Foundry or with flag fetching off. Cross-machine messaging needs a claude.ai login plus Remote Control.
- `--bare` sessions bind no socket. `claude -p` sessions bind one.

Recent changes ([`changelog.md`](claude-code/changelog.md)):
- 2.1.323 raised the number of messages a local session can send without a prompt from about 20 to 100,000.
- 2.1.326 refuses cross-machine sends when an API key sits beside a claude.ai login.
- 2.1.332 added "Always deliver" to the held-message prompt.
- 2.1.333 added a notice when a held message expires.

### Could this repo's plugins use it?

Little to none for the two current plugins:

- **yubikey-otp-guard already sees peer messages.** `UserPromptSubmit` also fires on a message another session sends to your main conversation, on a background subagent reporting back, and on scheduled-task or `/loop` firings ([`hooks.md`](claude-code/hooks.md), "UserPromptSubmit"). So the guard screens those inputs too. The documented hook input has no field that says where a prompt came from ("UserPromptSubmit input").
- **rust-target-sweep could report back, but shouldn't.** It could post "sweep done" to its own session's socket. However, the documentation gives no message format beyond the auth line (cross-session-messaging.md, env-vars.md). A delivered message also starts a turn in an idle session and counts toward usage. A sweep result isn't worth a turn.
- **No documented way for a plugin to set the inbound policy.** The pages read here don't document a way for a plugin to set `crossSessionInbound`: not the `plugin.json` fields table, the standard layout ([`plugins/manifest-reference.md`](claude-code/plugins/manifest-reference.md), "Fields", "Standard layout"), or the setting's own entry. The changelog does mention plugin-carried settings, such as a plugin `agent` setting deprecated in 2.1.323, so treat this as undocumented rather than impossible.
- **The documented programmatic route is a mod.** `$.session.send({ to, text })` makes the same delivery as `SendMessage`, and `session.receive` and `session.send` hooks can observe or consume messages ([`plugins/mods/api.md`](claude-code/plugins/mods/api.md), "Send and receive messages between sessions"). A future orchestration plugin that wants status between sessions should use a mod, not raw socket writes.

## 2. What this repo should do differently

Ranked by impact. Each item names the file, the doc page and section, and the fix.

**1. The OTP guard's "never reaches … the transcript" claim is wrong per the docs (high).** *Done 2026-12-19.*
- Where the claim appears: the root `README.md` (Plugins table), `plugins/yubikey-otp-guard/README.md`, its `plugin.json` description, and the marketplace entry.
- What the docs say: by default the block message ends with `Original prompt:` and the prompt text, unless the hook sets `hookSpecificOutput.suppressOriginalPrompt: true`. Even then, "the prompt can still appear in local files such as the session transcript and your prompt history. A blocking hook isn't a way to keep a secret off disk" ([`hooks.md`](claude-code/hooks.md), "What a blocked prompt leaves behind"; "UserPromptSubmit decision control").
- What the script does: `hooks/block-otp.sh` prints only `decision` and `reason`, so the code is echoed back on screen.
- Fix: add `"hookSpecificOutput": {"hookEventName": "UserPromptSubmit", "suppressOriginalPrompt": true}`, and reword the claim to "never reaches the model". Point users to [`claude-directory.md`](claude-code/claude-directory.md), "Plaintext storage" and "Clear local data". Add a test in `tests/hooks.sh` that checks the field.
- Test the fix on the oldest version you support. The changelog has no entry for this field, so its minimum version is unknown. The docs don't say how an older version treats an unknown `hookSpecificOutput` key, and JSON that fails schema validation is a non-blocking error, which would let the prompt through ([`hooks.md`](claude-code/hooks.md), "Exit code output").

**2. The OTP guard fails open when `jq` is missing, and a security hook is the case where the docs recommend failing closed (medium).** *Done 2026-12-19, as (a).*
- What the script does now: if `jq` is absent it exits 0, so codes pass silently.
- What the docs recommend: for a check such as a secrets scanner, "you'd rather block … than let it through unscanned", using `onFailure: "block"` (v2.1.295+) ([`best-practices.md`](claude-code/best-practices.md), "Enforce steps with hooks"; [`hooks.md`](claude-code/hooks.md), "Block the action when a hook fails").
- Options:
  - (a) Drop the `jq` dependency. Grep the raw stdin JSON for the 44-character modhex run, which JSON escaping never touches, and build the reply with `printf`.
  - (b) Set `onFailure: "block"`, so a failed start, a timeout, or an exit code other than 0 or 2 blocks the prompt. On its own, (b) doesn't cover the missing-`jq` case, because that branch exits 0. It also needs to exit non-zero there.
- Conflict with CLAUDE.md: "Hooks never break a session" (exit 0 on own errors) is right for rust-target-sweep but conflicts with (b). Add an explicit exception to CLAUDE.md for guard hooks, or choose (a).
- Unknown: the docs don't say how versions before 2.1.295 treat an unknown hook field.

**3. Gate CI on validator warnings, apart from the expected `version` one (medium).** *Done 2026-12-19, in `tests/manifests.sh`.*
- Why `--strict` is out: it fails on the missing `version` warning, which is by design here. `publish.md` says to drop `--strict` when you omit `version` ([`plugins/publish.md`](claude-code/plugins/publish.md), "Prepare your plugin for release" step 3).
- The gap: `tests/run.sh` therefore passes any warning, including ones that matter:
  - unknown manifest fields, which are stripped at load ([`plugins/manifest-reference.md`](claude-code/plugins/manifest-reference.md), "Unrecognized fields");
  - an unquoted `${CLAUDE_PLUGIN_ROOT}` ("Quoting and path separators").
- Not in the gap: files in `bin/`. They were a warning from 2.1.336, and have been a note since 2.1.346 ([`changelog.md`](claude-code/changelog.md)).
- Fix: `claude plugin validate --json` (v2.1.259+) gives each warning a `path` ([`plugins/cli-reference.md`](claude-code/plugins/cli-reference.md), "plugin validate", "Output and exit codes"). The version warning's path has a different shape in each run:
  - a plugin run gives `"version"`;
  - the marketplace run gives `"plugins[0] plugin.json → version"`.
- Fail when `[.manifest.warnings[]?, .contents[]?.warnings[]?] | map(select(.path | test("(^|→ )version$") | not)) | length > 0`.
- Leave the directory checks' `ICON_MISSING` finding out of the gate. It sits under `directory.findings` and "does not change the result".

**4. Give rust-target-sweep's `SessionStart` hook a matcher (low to medium).**
- Now: `hooks/hooks.json` has no matcher, so the sweep fires on `startup`, `resume`, `clear`, `compact` and `fork` ([`hooks.md`](claude-code/hooks.md), "SessionStart" and "Matcher patterns").
- Cost: the lock makes repeats cheap, but every compaction or `/clear` still forks a background `find` over `target/`.
- Fix: `"matcher": "startup|resume"`.

**5. Add the `bin/` caveat to the README's Layout block (low to medium).**
- What the docs say: claude.ai and Cowork don't install a plugin with a top-level `bin/` ([`plugins/components.md`](claude-code/plugins/components.md), "Executables"). `claude plugin validate` says so in a note, which `--strict` lets pass (since 2.1.346; a warning from 2.1.336 until then, per the changelog).
- What the README says: it lists `bin/` with no caveat.
- Two more corrections for the same block:
  - plugin agents may sit in subfolders, which become name segments, e.g. `plugin:review:security` (components.md, "Organize agents in subfolders");
  - `bin/` is on the PATH of the Bash tool only, and of unsandboxed PowerShell.

**6. Offer the one-step install line (low).**
- What the docs say: `/plugin install <plugin> --marketplace mlmeehan/claude-kit` adds the marketplace and installs in one command in a session (v2.1.275+). `claude plugin install … --marketplace …` does the same from the shell (v2.1.292+) ([`plugins/publish.md`](claude-code/plugins/publish.md), "Tell users how to install").
- Fix: keep the two-step form for older versions and add the one-step line.
- Already right: the README's auto-update advice. Auto-update is off by default for third-party marketplaces and has no `marketplace.json` field ([`plugins/host-marketplace.md`](claude-code/plugins/host-marketplace.md), "Turn on auto-update").

**7. Optionally move rust-target-sweep's tunables to `userConfig` (low, trade-off).**
- What `userConfig` gives: `/config` rows (v2.1.269+), with values exported to hooks as `CLAUDE_PLUGIN_OPTION_<KEY>` and stored under `pluginConfigs`. Users then don't need a `settings.json` `env` block ([`plugins/manifest-reference.md`](claude-code/plugins/manifest-reference.md), "User configuration", "Reference a saved value").
- The costs:
  - the install dialog opens for unset options;
  - `claude plugin install` from a shell never prompts ([`plugins/components.md`](claude-code/plugins/components.md), "When the configuration dialog appears");
  - an option with `options` locks out versions before 2.1.271.
- If you adopt it, keep the `RUST_TARGET_SWEEP_*` fallbacks, give each option a `default`, and update the README's settings table.

**8. Consider exec-form hooks (low).**
- What the docs advise: "Set `args` whenever the hook references a path placeholder" ([`hooks.md`](claude-code/hooks.md), "Exec form and shell form").
- Why this is low: the plugin docs' own examples use the quoted shell form this repo uses, so the current form isn't wrong.
- If adopted: exec form needs a real executable, so a `.sh` script would be `"command": "bash", "args": ["${CLAUDE_PLUGIN_ROOT}/hooks/x.sh"]`. Update CLAUDE.md step 3 to match.

**9. Small CLAUDE.md and README fixes (low).**
- CLAUDE.md step 1 lists the `plugin.json` fields but omits `network`, which both plugins set. `network` lists hosts for `claude plugin validate` and "doesn't allow or block any host" (v2.1.328+) (manifest-reference.md, "Fields"). Either add it to the list or drop it from the manifests. The docs don't say whether pre-2.1.328 versions strip `network` or reject it; "Unrecognized fields" says unknown top-level keys are stripped with a warning.
- CLAUDE.md: add "a `CLAUDE.md` at a plugin root isn't loaded; put instructions in a skill" (manifest-reference.md, "Standard layout"), and "plugin agents ignore `permissionMode`, `hooks`, `mcpServers`, `initialPrompt`" (see section 3).
- The README says "CI runs the same on every push", but `.github/workflows/checks.yml` runs on pushes to `main` and on pull requests.

**Already right; keep these:**
- **No `version` field.** For a relative-path plugin in a Git-hosted marketplace, the version is the commit SHA ([`plugins/loading.md`](claude-code/plugins/loading.md), "How Claude Code computes the version"; publish.md step 2).
- **rust-target-sweep detaches its own process and redirects stdio**, which follows [`hooks.md`](claude-code/hooks.md), "Hooks that start a background process". Don't switch it to `async: true`: async hooks are killed at `claude -p` teardown, and the docs say to detach fully when the work must outlive the session ("Run hooks in the background").
- **Quoted `"${CLAUDE_PLUGIN_ROOT}"`**, components at the plugin root, and descriptions matching between entry and manifest. Users see the entry's display fields over `plugin.json`'s, so keeping them identical avoids drift ([`plugins/marketplace-reference.md`](claude-code/plugins/marketplace-reference.md), "Display fields").
- **Install lines in the plugin READMEs**, so the validator prints no README advice (cli-reference.md, "Advice on the README").
- **Short timeouts.** The guard's 5 s is under the 30 s `UserPromptSubmit` default, and the sweep's 10 s is under the 600 s command default ("Common fields"). A timed-out `UserPromptSubmit` hook's output is discarded and the prompt still goes through ("UserPromptSubmit").

**Not recommended now:** `claude plugin eval` in CI.
- It makes real model calls on your account, three runs per case plus a no-plugin baseline ([`plugin-evals.md`](claude-code/plugin-evals.md), "Requirements", "How a case is scored").
- It needs credentials and `--trust-plugin` in CI ("Run evals in CI").
- It measures how Claude behaves, which suits skills and agents. The current hook-only plugins are better served by the offline `tests/hooks.sh`.

## 3. Plugin authoring facts (easy to get wrong)

- **Agent frontmatter that plugins ignore**: `permissionMode`, `hooks`, `mcpServers`, `initialPrompt`. Ship hooks in `hooks/hooks.json` and servers in `.mcp.json` instead. Supported fields: `name`, `description`, `model`, `effort`, `maxTurns`, `autoCompactWindow`, `tools`, `disallowedTools`, `skills`, `memory`, `background`, `omitClaudeMd`, `isolation` (`"worktree"` only), `color`, `experimental.cacheTtl` ([`plugins/components.md`](claude-code/plugins/components.md), "Frontmatter fields in plugin agents"). The note in [`sub-agents.md`](claude-code/sub-agents.md) lists only three of the four. Frontmatter that doesn't parse still loads, with every field ignored.
- **Namespacing**: every component is `plugin:name`. Agent `agents/review/security.md` becomes `my-plugin:review:security`, and frontmatter `name` replaces only the last segment. The `@` mention is `@agent-my-plugin:reviewer`, and the CLI flag is `--agent my-plugin:reviewer`. A hook matcher on a scoped name is a regex, so anchor it: `^my-plugin:db-agent$` (components.md, "Agents"; sub-agents.md, "Project-level hooks for subagent events"). Skills are `/plugin:dir`, or `/plugin:<name>` when `name` is set; the bare `/<name>` also works if unclaimed ([`skills.md`](claude-code/skills.md), "How a skill gets its command name"). Workflows are `/plugin:<meta.name>` ([`workflows.md`](claude-code/workflows.md), "Distribute a workflow in a plugin"). An agent's own `name` can't contain `:` (sub-agents.md, "Frontmatter reference").
- **Env vars in hooks vs the Bash tool**:
  - Hook processes receive `CLAUDE_PLUGIN_ROOT`, `CLAUDE_PLUGIN_DATA`, `CLAUDE_PROJECT_DIR` and `CLAUDE_PLUGIN_OPTION_<KEY>`.
  - Commands Claude runs through the Bash tool do not get the plugin variables, in the main session or in subagents. In skill and agent bodies, write `${CLAUDE_PLUGIN_ROOT}` and it is substituted at load ([`plugins/manifest-reference.md`](claude-code/plugins/manifest-reference.md), "Where each variable resolves").
  - Monitors get no exported variables and no option values.
  - To give the Bash tool variables, a `SessionStart` hook appends `export` lines to `$CLAUDE_ENV_FILE` ([`hooks.md`](claude-code/hooks.md), "Persist environment variables").
- **`bin/` on PATH**: files in `bin/` are on the Bash tool's PATH while the plugin is enabled. They come after the user's own entries, so a plugin can't shadow `git`. Sandboxed PowerShell doesn't see them. claude.ai and Cowork refuse a plugin that has `bin/` (components.md, "Executables").
- **`CLAUDE_PLUGIN_DATA`**: `~/.claude/plugins/data/<id>/`, where `<id>` is `plugin@marketplace` with other characters turned into `-`. It is created on first reference, survives updates, and is deleted on the last uninstall unless `--keep-data` is passed. `CLAUDE_PLUGIN_ROOT` changes with every version, and old version directories are removed 14 days after an update, so never write state there (manifest-reference.md, "Environment variables"; [`plugins/loading.md`](claude-code/plugins/loading.md), "Cleanup of previous versions").
- **`userConfig`**:
  - Keys are identifiers. Each option is a strict object: `type`, `title` and `description` are required, and an unknown key fails validation.
  - `sensitive: true` stores the value in the keychain.
  - `${user_config.KEY}` substitutes in MCP and LSP config, exec-form hook `args`, and skill and agent bodies. In skill and agent bodies, a sensitive value becomes a placeholder.
  - Shell-form hooks reject `${user_config.*}`; read `$CLAUDE_PLUGIN_OPTION_KEY` there instead.
  - The dialog opens in `/plugin`; shell installs take `--config KEY=VALUE` (manifest-reference.md, "User configuration"; components.md, "Ask the user for configuration values").
- **Workflow script limits** (workflows.md, "Behavior and limits", "Edit a saved script"):
  - no user input mid-run, and no filesystem, shell or `import()` from the script itself;
  - 16 concurrent agents by default (`CLAUDE_CODE_WORKFLOW_MAX_CONCURRENT_AGENTS`, 1 to 256);
  - at most 4,096 items per `parallel()`/`pipeline()` and 1,000 `agent()` calls per run;
  - `Date.now()`, `Math.random()` and a no-argument `new Date()` throw; pass time in through `args`;
  - `export const meta` must come first and be a plain literal with `name` and `description`;
  - an `agent()` call can resolve to `null`, so filter results.
- **`claude plugin validate` vs `eval`**: `validate` is an offline, free schema and path check. Exit 1 means errors, or warnings under `--strict`. `--json` gives each warning a path. Validating the marketplace root doesn't open other plugins' component files, so validate each plugin directory ([`plugins/cli-reference.md`](claude-code/plugins/cli-reference.md), "plugin validate"). `eval` runs real sessions against cases in `evals/`, scores graders against a no-plugin baseline, and costs model calls (v2.1.269+) ([`plugin-evals.md`](claude-code/plugin-evals.md)).
- **Manifest key merging**: `commands`, `agents`, `workflows` and `outputStyles` *replace* their default folder; `skills` *adds* to it; `hooks`, `mcpServers` and `lspServers` *merge*. Every path must start with `./` and stay inside the root (manifest-reference.md, "Path rules").
- **Hooks fire whenever the plugin is enabled**, not only when one of its skills runs. Use the matcher to narrow them (components.md, "When plugin hooks fire").
- **Hook exit codes**: exit 2 blocks. Any other non-zero code is a non-blocking error unless `onFailure: "block"` is set. Valid JSON on stdout can still decide the outcome on exit 2 or exit 1, so exit 0 with JSON to return a decision. A plugin's `UserPromptSubmit` hook that exits 2 with `No such file` on stderr counts as a missing script, not a block ([`hooks.md`](claude-code/hooks.md), "Exit code output").
- **`engines`** (`{"claude-code": ">=…"}`, v2.1.323+) keeps a plugin off unsupported versions. Versions v2.0.15 to v2.1.75 reject a manifest that has it (manifest-reference.md, "Fields").
- **Duplicate names**: when two enabled plugins share a name, only one registers its `hooks/hooks.json` (components.md, "Hooks").
- **Plugin-root `CLAUDE.md`** is never loaded, and the validator warns (manifest-reference.md, "Standard layout").
- **Reserved names**: a plugin name that starts with `claude-`, `anthropic-` or `cc-plugin-` fails validation. A name with `claude` as a whole word elsewhere draws a warning (manifest-reference.md, "`name`"). Watch for this in a repo called claude-kit.

## 4. Other notable features and best practices

**Practices** (from [`claude-code/best-practices.md`](claude-code/best-practices.md) and [`claude-code/memory.md`](claude-code/memory.md)):
- **Rules that must always hold go in hooks, deny rules or managed settings.** `CLAUDE.md` is for guidelines Claude may judge inapplicable. Delete hooks that only encode preferences ("Deterministic and non-deterministic instructions", "Enforce the rules that can't have exceptions").
- **Keep CLAUDE.md short.** Hold only what Claude can't read from the code, keep it under 200 lines, and move procedures into skills (`disable-model-invocation: true` for side effects) ("Keep CLAUDE.md short", "Put team procedures in skills"; memory.md, "Write effective instructions"). `/doctor prompt-audit` (v2.1.283+) finds stale or conflicting instructions (memory.md, "Audit your instruction files").
- **Give Claude a check to run**, such as tests or a `Stop` hook ("Give Claude a check to run").

**Skills** ([`claude-code/skills.md`](claude-code/skills.md)):
- `description` plus `when_to_use` is cut at 1,536 characters in the listing, and the listing budget is 1% of the context window ("Frontmatter reference", "Skill descriptions are cut short").
- After compaction, each invoked skill keeps its first 5,000 tokens, within a 25,000-token total ("Skill content lifecycle").
- `context: fork` runs a skill in a subagent ("Run skills in a subagent").

**Hooks** ([`claude-code/hooks.md`](claude-code/hooks.md)):
- Five handler types: `command`, `http`, `mcp_tool`, `prompt`, `agent`.
- `if` filters by permission-rule syntax. It is best-effort, so use permission rules for hard denies ("Common fields", "How `if` patterns match Bash commands").
- `asyncRewake` wakes Claude on exit 2 ("Command hook fields").
- Newer events: `PreSkillShellCommand` (changelog 2.1.332) and `Interrupt` (changelog 2.1.335).
- `PreToolUse` "allow" never overrides deny or ask rules ([`claude-code/permissions.md`](claude-code/permissions.md), "Precedence among rules, hooks, and mods").

**Trust**: settings-file hooks and `env` run in `-p` and SDK sessions in folders never trusted. `extraKnownMarketplaces` from a repo is ignored until the folder is trusted ([`claude-code/permissions.md`](claude-code/permissions.md), "What runs before you trust a folder").

**Plugins in organizations**:
- `enabledPlugins` in project settings enables a plugin but doesn't install it.
- `allowManagedHooksOnly` and `strictPluginOnlyCustomization` let organizations allow only force-enabled plugin hooks ([`claude-code/settings-reference.md`](claude-code/settings-reference.md), `enabledPlugins`, `allowManagedHooksOnly`, `strictPluginOnlyCustomization`).

**Mods**: TypeScript hook modules that draw UI, rewrite events and call `$` APIs, tested offline with `claude plugin test` ([`claude-code/plugins/mods/overview.md`](claude-code/plugins/mods/overview.md), [`claude-code/plugins/cli-reference.md`](claude-code/plugins/cli-reference.md), "plugin test").

**Plugin features**:
- Monitors are background commands whose output reaches Claude as notifications. They don't start under `-p` ([`claude-code/plugins/components.md`](claude-code/plugins/components.md), "Monitors").
- Dependencies: `dependencies` with semver ranges (resolved against git tags), and `optionalDependencies` (changelog 2.1.331) ([`claude-code/plugins/dependencies.md`](claude-code/plugins/dependencies.md)).
- Marketplace upkeep: `renames` and `forceRemoveDeletedPlugins` in `marketplace.json` ([`claude-code/plugins/marketplace-reference.md`](claude-code/plugins/marketplace-reference.md), "Top-level fields").
- Cost and usage: always-on context cost, unused skills, and `/usage` share ([`claude-code/plugins/measure.md`](claude-code/plugins/measure.md)).

**Context**: [`claude-code/context-window.md`](claude-code/context-window.md) is an interactive simulation of what loads automatically, what each file read costs, and when rules and hooks fire (INDEX.md). Every request re-sends the whole conversation, so `/clear` between unrelated tasks is free and keeps the next task from paying for the last one. `/usage` breaks usage down by skill, subagent, plugin and MCP server ([`claude-code/best-practices.md`](claude-code/best-practices.md), "Keep cost and context down").

**Running agents in parallel**: subagents, agent view (background sessions), agent teams, dynamic workflows and Projects are compared in [`claude-code/agents.md`](claude-code/agents.md). Workflows cache a shared prefix across a fan-out, with `subagentPromptCacheTtl` for a 1-hour cache ([`claude-code/workflows.md`](claude-code/workflows.md), "Prompt caching in a fan-out").

**Other features**:
- [`claude-code/goal.md`](claude-code/goal.md): `/goal` keeps Claude working until a condition is met. It can't run under `allowManagedHooksOnly` (settings-reference.md).
- [`claude-code/channels.md`](claude-code/channels.md): push CI results or chat into a session from an MCP server. A plugin can declare a channel ([`claude-code/plugins/manifest-reference.md`](claude-code/plugins/manifest-reference.md), "Channels").
- [`claude-code/debug-your-config.md`](claude-code/debug-your-config.md): `/status` lists broken agent and skill files and hook matchers that never match (changelog 2.1.327). `/hooks` shows the hooks that loaded.
- [`claude-code/advisor.md`](claude-code/advisor.md), [`claude-code/code-mode.md`](claude-code/code-mode.md), [`claude-code/artifacts.md`](claude-code/artifacts.md): a stronger advisor model, JavaScript that batches tool calls, and shareable pages, per INDEX.md.

**Recent plugin changes worth knowing** ([`claude-code/changelog.md`](claude-code/changelog.md), October to December 2026):
- 2.1.299: `UserPromptSubmit` hooks run before a skill expands, and a plugin hook that can't hand back its answer now blocks the action instead of letting it through.
- 2.1.346: the validate warning for `bin/` became a note, so `--strict` no longer fails on it.
- 2.1.339: open sessions load newly installed plugins without `/reload-plugins`, and `/plugin install name@mkt` installs at once.
- 2.1.337: `/plugin install <git address>`.
- 2.1.336: a validate warning for `bin/`.
- 2.1.335: `Interrupt` hook event; cloud sessions load plugins from a repo's `.claude/skills`, where a hook that reaches outside its plugin with `../` fails.
- 2.1.333: a `Runs` list in validate output.
- 2.1.326: a hook's `"decision": "block"` holds in more cases.
- 2.1.323: `engines`, and the plugin `agent` setting deprecated.
- 2.1.295: `onFailure: "block"`, and README install-line advice.
