# Batch workflow

The batch plugin's workflow, `/batch:batch`. The owner's session runs it in rounds, one at a time, until the issues it was given are done ([Rounds](#rounds)). A round is one batch. It takes up to 10 issues through triage, build, a review of the whole branch, the gate, one PR and its CI, fixing each until it passes. Then it lands a clean batch ([Land](#land)) or reports to the owner.

Questions go to the owner on a [panel](#panel) while the rest builds. Each agent the workflow starts reads its step's section here, with `batch-runbook '<section>'`; the script names the section.

Each step runs as one of the plugin's four role agents, which keep its tools to what the step needs:

- `batch:batch-reader` is read-only: selection, triage, the Decider, review and refuting.
- `batch:batch-builder` edits: build, resolve and fix.
- `batch:batch-gater` merges `main` in, runs the gate and makes repairs.
- `batch:batch-runner` runs commands only: the batch id, the settings, the panel, splits, the Jev check, scope, capacity, merges, the ledger, Jev, the PR, CI, landing and the report.

Each step runs through these parts of the plugin:

- **The guard.** The plugin's `PreToolUse` hook, `hooks/batch-guard.sh`, acts only inside these four agents. It refuses the commands a role's steps never run:
  - the builder: the gate, and what `BATCH_BUILDER_DENY` matches;
  - the reader: any branch, worktree or PR change;
  - the runner: any build or test.

  No agent may run a bare `gh` (only `batch-gh`), `gh pr merge` or `gh pr ready`, and only the runner runs `batch-land`.
- **The feed.** `hooks/batch-step.sh` runs on the same agents' tool calls and on `SubagentStop`, and feeds the panel and the [board](#board).
- **Commands.** The plugin's commands (`batch-id`, `batch-panel`, `batch-scope` and the rest) are on the Bash tool's `PATH` while the plugin is enabled.
- **GitHub.** Every GitHub call, the agents' and the scripts', goes through `batch-gh`. It runs as the [batch App](#the-batch-app) when one is set up, and as the owner's own `gh` login otherwise.

## Contents

- [Setup](#setup)
- [The batch App](#the-batch-app)
- [Starting a run](#starting-a-run)
- [Rounds](#rounds)
- [Panel](#panel)
- [Batch id](#batch-id)
- [Settings](#settings)
- [Jev check](#jev-check)
- [Scope](#scope)
- [Selection](#selection)
- [Leftovers](#leftovers)
- [Triage](#triage)
- [Split](#split)
- [Decider](#decider)
- [Owner questions](#owner-questions)
- [Jev](#jev)
- [Integration branch](#integration-branch)
- [Capacity](#capacity)
- [Build](#build)
- [Merge to integration](#merge-to-integration)
- [Resolve](#resolve)
- [Ledger](#ledger)
- [Nothing merged](#nothing-merged)
- [Review slices](#review-slices)
- [Review](#review)
- [Refute](#refute)
- [Jev finding](#jev-finding)
- [Fix](#fix)
- [Until green](#until-green)
- [Merge main](#merge-main)
- [Gate](#gate)
- [Repair](#repair)
- [PR](#pr)
- [CI](#ci)
- [Land](#land)
- [Report](#report)
- [Parents](#parents)
- [Telemetry](#telemetry)
- [Board](#board)
- [Stopping and resuming](#stopping-and-resuming)
- [After the run](#after-the-run)

## Setup

- **Settings** live in the project's `.claude/batch.env`, as plain `KEY=value` lines; the plugin's README lists them. An environment variable of the same name overrides each. `BATCH_GATE`, the command the project's CI runs, is the one setting a run needs. Every script reads the file from the project's main checkout, so the integration and build worktrees see the same settings.
- **The repository:** a GitHub repository whose default branch is `main`, with GitHub's sub-issues and issue dependencies, and the triage labels `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human` and `wontfix`. The Land step creates `batch-passed` when it first needs it.
- **Room:** a round builds up to `parallel` (3) issues at once, each in its own worktree, beside the integration worktree. `BATCH_WORKTREE_GB` is a built worktree's size. `batch-capacity` says how many more fit, and a build waits until one does.
- **Toolchains:** whatever the project's gate needs, installed on this computer.
- **Tools:** `git`, `gh` (signed in), `jq`, `python3` and `curl`.
- **Jev** is optional and off by default ([Jev](#jev)).
- **Telemetry** is off until `BATCH_OTLP_URL` is set ([Telemetry](#telemetry)).

## The batch App

A batch run makes thousands of GitHub calls: the scope, briefs, the panel's reads every five minutes, the PR and its CI. Made as the owner's login, they spend the owner's hourly quota, which every other `gh`, editor and agent of theirs shares. `batch-gh` can run them as a GitHub App's installation instead, with the App's own quota. Without one, it runs `gh` as the owner.

- **Set it up:** create a GitHub App with read and write access to issues and pull requests, and to actions for reruns. Install it on the repository only, and generate a private key. Then write a file, mode 600, outside the repository:
  - `BATCH_APP_ID` and `BATCH_APP_INSTALLATION_ID`;
  - `BATCH_APP_SLUG`;
  - either `BATCH_APP_KEY_FILE` (the key, mode 600) or `BATCH_APP_KEY_OP`, a 1Password reference read with `op read`. For `op`, `OP_SERVICE_ACCOUNT_TOKEN` is set, or `BATCH_APP_OP_KEYCHAIN` names the macOS keychain service that holds it.

  Name that file in `BATCH_APP_ENV`.
- **How it works:** `lib/app_token.py` mints an installation token from the key and caches it in the state folder (mode 600) until ten minutes before it expires. With an App set up that can't give a token, `batch-gh` refuses (exit 4) rather than spend the owner's quota.
- **Check it:** `batch-app --check` names the App and its calls left this hour.
- **What it can do:** read and write issues and PRs, and rerun failed jobs. It pushes nothing: `git push` still uses the owner's credentials, which spend no API quota. Comments, briefs, sub-issues and the batch PR are the App's (`<slug>[bot]`).

## Starting a run

Run `/batch:batch 48`, or `/batch:batch #48, 50`, to name issues; with no argument it takes the queue. Each uses the defaults below. As soon as the run starts, the owner's session tells the owner the panel's address, `http://localhost:<BATCH_PANEL_PORT>`. For any other setting, give `args` as an object, or as JSON after the command. Words and keys the workflow doesn't know are refused before any agent starts.

The object's keys, all optional:

- `batch`: `<date>-<k>`, by default the next ([Batch id](#batch-id)).
- `issues`: the named issues ([Scope](#scope)).
- `exclude`: issues in a pending batch, or waiting on an owner answer.
- `base`: `origin/main`, or a passed batch PR's branch, which then takes only the issues that need it.
- `max`: 10.
- `parallel`: 3.
- `land`: true ([Land](#land)). False labels a clean batch as passed and stops.

## Rounds

A run goes on, a round at a time, until every issue it was given is closed or waits on the owner. Each round is one workflow run with its own batch id, branch and PR, which keeps a review to ten issues. The owner's session runs the loop; when a round ends:

1. With telemetry on, send the [telemetry](#telemetry) records. Tell the owner the round's verdict in a line or two. After a merge, remove the integration worktree ([After the run](#after-the-run)); for a PR that waits on the owner, delete its worktree's build output. Put each of `unasked` on the panel.
2. A `failed` round starts no other: say why and stop.
3. Run the command in the result's `next`, `batch-next --args '<next_args>'`, and do what it prints:
   - `run`: start `/batch:batch` again with its `args`, unchanged.
   - `wait`: nothing can build until the owner answers, merges or unpauses. Tell the owner, then run the same command with `--wait` as a background command, which costs nothing and wakes the session when it isn't `wait` any more.
   - `done`: tell the owner what was left out, and stop.

How a round starts, and why a run ends:

- **The base.** A round starts from `origin/main`, so a PR that waits on the owner holds up only the issues that need it. When nothing there can build, one starts on the oldest passed batch PR (labeled `batch-passed`) that a waiting issue needs. A PR stacked so waits on the one below: the Ledger names the base's open issues, and the batch waits on the owner.
- **No issue is tried for ever.** An issue that got stuck, or whose triage died, is tried again in the next round; the second time, the panel asks the owner what to do. A batch PR that didn't pass keeps its issues out until it closes or merges.
- **The queue.** A run given no issue goes on until nothing in the queue can build.

## Panel

A page at `http://localhost:<BATCH_PANEL_PORT>` (8790 unless the settings name another; give each project its own), on this computer only, shows the run's issues, what is being worked on, and what waits on the owner. `batch-panel` serves it, its step starts it and opens it in the browser when it wasn't already running (`BATCH_PANEL_OPEN=0` in `.claude/batch.env` only prints its address), and it stays up after the run (its log is `panel.log` in the project's state folder, `~/.local/state/batch/<project>/`). In this step, run the one command the prompt gives, its argument unchanged, and return what it printed.

- **Questions** are a decision that is the owner's, information an issue lacks, a task only the owner can do, an issue with nothing to build, or one stuck twice. They are there as soon as the issue's triage ends.
- **An answer** goes into its issue's `## Decided` section, dated, under the question's id, and can be changed on the page until its issue builds. Once every question on an issue is answered, the issue joins the round if that round hasn't started its review, and otherwise the next round. Either way, its triage reads the answers there ([Owner questions](#owner-questions)).
- **Leftover work** lists each unfinished branch, and any batch's branch holding commits that aren't on GitHub.
- **Skip** leaves an issue out of the run, and **Pause** lets the round finish and starts no other.
- **Only the owner answers.** The role agents' guard refuses them the server and its state file, and the server takes changes only from its own page.
- A PR is merged on GitHub, not here. The session has to stay open: it runs the rounds.

## Batch id

The first step. Run the command the prompt gives, once, and return the id it printed. `batch-id` claims the day's next `<date>-<k>`, past every batch branch, PR and earlier claim, under the state folder's `ids/`, so two runs never share one; `--claim <id>` records the id a run was given. A failure ends the run. The board shows this step under batch `unclaimed` when the run was given no id.

## Settings

Run `batch-settings` and return its JSON as printed. It holds the owner's paths (`BATCH_OWNER_PATHS`), whether Jev is on (`BATCH_JEV`), the worktree folder and setup command, the gate and the land mode. The workflow's script reads no file, so this step reads them for it, and any step that needs a setting runs `batch-settings` itself. A failure ends the run, and so does a project with no gate (`BATCH_GATE`), before any issue is triaged.

## Jev check

Run only when the settings turn Jev on (`BATCH_JEV=1`). Run `batch-jev --probe` and return `ok` true only when it exited 0. When it fails, the run goes on without Jev: each section's Jev step is skipped, and its no-Jev rule says what stands in.

## Scope

When the run names issues, only they and what they reach are in scope: their sub-issues at any depth and their blockers, transitively, and those issues' own sub-issues and blockers. Run `batch-scope --named <issues> [--exclude <issues>] --max 98`, with `--on <base>` for a round on a batch PR's branch, and return its JSON as printed. The script resolves the graph through GitHub so every run reads it alike:

- **Only leaves build.** A parent is listed in `parents` and never built; a blocker that is a parent stands for its open leaves.
- **Build order** is blockers first (a topological sort), ties by the order given, then number. A leaf waits on its own blockers and its ancestors'.
- **Skips**, each with its reason: the labels `wontfix` or `batch`; a question open on the [panel](#panel), or a skip there; `exclude`; an open PR that closes it; a `<n>-<slug>` branch on origin (the issue's work branch), but not a batch's whose PR doesn't close it; a dependency cycle; waiting on a skipped issue.
- **`needs-info` and `ready-for-human`** issues are taken in, and triage asks the owner for what they lack.
- A leaf builds only after each in-batch blocker merged to the integration branch, and stays out when a blocker left the batch; it may touch its blocker's files, since the two never build at once.

## Selection

With no named issues: rank up to `max` + 6 open issues labeled `ready-for-agent` or `needs-triage`: by a `P1` to `P3` label where there is one, then how many issues wait on it, then age.

- Then run `batch-scope --ranked <them, in rank order> [--exclude <issues>] --max <max>`, which skips as Scope does and also skips one labeled `needs-info` or `ready-for-human`, or with open sub-issues or an open blocker outside the list.
- Return its JSON with the issues you passed over added to `skipped`. `queue_empty` is true when nothing eligible is left after these.

## Leftovers

Run `batch-leaf leftovers <batch>` and return its JSON as printed. It clears the builds a dead run left, keeping what they hold as [Ledger](#ledger) does, and leaves alone one used in the last hour, which may be another run's. `kept` is every unfinished branch, old ones included: the build of an issue starts from its own.

## Triage

One agent per candidate, read against the batch's base (`git show <base>:<path>`).

Triage is saved, so a round that doesn't build an issue loses none of it. Start from the latest comment on the issue that opens `## Agent Brief` and was posted by the repository's owner (`batch-gh repo view --json owner --jq .owner.login`) or by the batch App, `<BATCH_APP_SLUG>[bot]` (`BATCH_APP_SLUG` in the file `BATCH_APP_ENV` names, when it exists): if the claim still holds and the code it names hasn't changed since the commit it gives, return it. Otherwise write the brief afresh and post it with `batch-gh issue comment <n> --body-file -`, opening `## Agent Brief`: the base's sha, the brief, the files, and the decisions still open. An issue with nothing to build, or to be split, needs none.

1. **Verify the claim:** the bug still happens, or the feature is still missing, at the base. If not, `ready` is false and `why` says so: the owner is asked whether to close the issue. Nothing else makes it false.
2. **Write the brief:** what changes and where, the tests to add, the issue's acceptance, and what is out of scope. `files` lists every path the build will touch, concretely: the batch builds issues that share a file one after the other ([Build](#build), Shared files). `migration` is true for a change to the shape of data the project already stores (a database, settings or saved files). `area` is the issue's area label, if the repository uses them, or empty.
3. **List the open decisions:** what neither the issue nor the project's own docs settle (`CLAUDE.md` or `AGENTS.md` and the docs they point to, ADRs, a glossary, a product doc, where they exist), each with a recommendation and its sources. An answer in the issue body's `## Decided` section settles its decision: the owner's answer to an escalation goes there, dated, so the next round builds on it.
   - Information the issue lacks and only the owner has is a `question` too: a `needs-info` issue's comments say what it waits for.
   - A step only the owner can do (an account, a key, a device, a signing identity, a hardware test) is a `task`, worded as what to do. A `ready-for-human` issue says why it carries the label; list that, unless `## Decided` shows it done. Never list as a task what an agent can do.
4. **Ask Jev the triage set** ([Jev](#jev)) with the issue's title, body and labels as `issue` (`batch-jev` drops anything else), and combine its route with your reading:
   - Jev's `ready` is `no` and you can't quote the issue's acceptance: ask the owner for it, as a question.
   - `open_choice` `yes` with no decision listed: look again, and list it or say why there is none.
   - Not `batchable` (0.3 or more of its size at level 4: a large feature, a change to stored data, or a cross-cutting refactor): too large, so return `parts` ([Split](#split)). If it can't be divided, return none, and it builds whole.
   - `migration` `yes` against your no: check again.
5. A ready issue with no open decision that is labeled `needs-triage`, `needs-info` or `ready-for-human` is relabeled `ready-for-agent`: the owner put it in the run, and it lacks nothing. Return Jev's route as `jev`. With no Jev, your reading stands alone.

## Split

An issue too large for one build becomes sub-issues, without asking the owner.

- **Triage writes `parts`:** each has a title and a whole issue body (what changes and why, where, its acceptance), which one agent can build and test alone, and `after`, the places in the list (from 0) of the parts it needs first. Together they cover the issue's acceptance, all of it. When an owner's decision shapes the split, return no parts and list that decision: the next round splits. Any other decision goes in the body of the part it belongs to.
- **The Split step files them:** list the issue's sub-issues first, and reuse one with the same title. For each other part, in order: `batch-gh issue create --parent <n>` with `needs-triage` and the issue's own other labels, the body from a file, then mark what its `after` names as blocking it (GitHub's issue dependencies: `batch-gh api --method POST repos/{owner}/{repo}/issues/<part>/dependencies/blocked_by -F issue_id=<blocker's database id>`). Change nothing on the issue itself. Return every part's number.

The parts join the next round, and the issue closes once they are all closed ([Parents](#parents)).

## Decider

For each open decision, find the answer in the repo's sources: `CLAUDE.md` or `AGENTS.md` and the docs they point to, the ADRs (a later one wins over an earlier), a glossary or product doc where there is one, and the issue's `## Decided` section. Quote each source you use. Answer every decision you were given, as settled or escalated, keyed by its id: one left out escalates.

Ask Jev the decision set for each, with `question`, `answer` (your recommendation), `sources` (the quotes) and `issue` (its title). It is **settled** only when all three hold:

- you are confident in it, from the quotes where a source bears on it;
- Jev's route has `owner` false (with no Jev, nothing settles: every decision escalates). Its `owner` reads only the owner topics: a choice no source settles (`sources_settle` false) is yours, recorded in the PR's DECISIONS as "no source settles it; chosen as recommended";
- it is none of the owner's: what the project collects, stores or sends to an AI or another service; a change to data it already stores; an ADR change; spending, an outside account or a provider's terms; what users see or can do that no source settles; the workflow's own guardrails (what `BATCH_OWNER_PATHS` covers: by default `.claude/`, `.github/`, `CLAUDE.md` and `AGENTS.md`).

A settled answer is saved in the issue's `## Decided` section by the step after this one, marked as the Decider's, so a later round doesn't decide it again.

Anything else **escalates**: the question, up to four options, your recommendation, and why (Jev's `why` included). The owner is asked on the [panel](#panel). Return each decision's route as `jev`, keyed by its id.

## Owner questions

An issue with a question for the owner waits; the rest of the round builds. It holds no place and no files meanwhile.

**Answered in time, it joins this round.** The round asks the panel (`batch-panel answered`) which waiting issues have every question answered: once when triage ends, and again each time its builds run out. That stops when a check adds nothing, before the review, which reads every issue the round built together. Each answered issue is triaged again, and its triage reads the answers in `## Decided`. It then joins if it fits beside what the round already holds: room under `max`, its blockers in the round, and no second migration. If it shares files with issues in the round, it builds after them. An issue already building is never moved out for one that joins. A joiner whose triage asks again goes back on the panel. One that doesn't fit, or is answered after the review starts, joins the next round. Nothing is checked while the run is paused, and a skipped issue never joins.

An answer that bears on something built meanwhile is fixed there.

## Jev

Jev, a model of TypeSafe's (an outside service, which needs an API key), answers typed questions about a state with probabilities; it writes no text. It is off unless `BATCH_JEV=1`, and then needs `TYPESAFE_API_KEY` or `BATCH_JEV_KEY_CMD` ([Setup](#setup)). `batch-jev --set <set> --state '<json>'` (or the state on stdin) sends one request with every question of the set (the plugin's `lib/jev.json`, or the file `BATCH_JEV_SETS` names) and prints the answers and a route worked out in code, so every agent routes alike. Pass the state with `--state` in one plain command: a session isolated in a worktree refuses a heredoc or pipe it can't check.

- **The sets.** `triage` (readiness, an open choice, size, a change to stored data), `decision` (is it a decision, and five owner topics plus whether the sources settle it) and `finding` (four review-finding questions, kept as worded where they were tested).
- **Thresholds.** A noul is yes at 0.7 or above, no at 0.3 or below and unsettled between; an unsettled answer is its own outcome, never rounded. The decision route sends a decision to the owner when any owner topic isn't a confident no; whether the sources settle it (0.7) is reported, never routed.
- **Trial questions** (all but `is_decision` and the finding set) only ever make a route stricter: they can send an item to the owner or keep a finding, never settle or drop one alone.
- **What goes:** issue titles, bodies and labels, decision questions, quotes and review findings. Never comments, a user's data or a secret.

## Integration branch

Create `<lead>-batch-<batch>` from the base in its own worktree, `<worktrees>/<lead>-batch-<batch>` (`batch-settings` prints `worktrees`), then run `batch-wt-setup` there, which runs the project's setup command when it has one. Don't push it: the first merge does, so a batch that merges nothing leaves no branch on origin to mark its lead issue as taken. When the branch and worktree exist already (a resumed run), reuse both. Return the branch, the worktree and its head.

## Capacity

Run `batch-capacity --wait --reserve <n>` with the count the prompt gives (builds already running, whose worktrees may not have grown yet) and return its last line, with `ok` true when it exited 0. It waits until the disk holds one more worktree above the floor and the reserved ones, memory and load allow, and gives up after 9 minutes (exit 75); the script asks again, up to seven times. Checks run one at a time. The line's `short` names what leaves no room (disk, memory, load).

## Build

One agent per issue, start to finish in one context.

1. When `batch-<batch>/leaf-<n>` or its worktree exists already (a resumed run), run `batch-leaf clear <batch> <n> --into <integration branch>`, which keeps unmerged work as `batch-<batch>/unfinished-<n>`: the build starts over, with that as an earlier try. Then `git worktree add -b batch-<batch>/leaf-<n> <worktrees>/batch-<batch>-leaf-<n> <integration branch>`, then `batch-wt-setup` there (`batch-settings` prints `worktrees`). The leaf branch stays local and is never pushed.
2. Build test-first from the brief and the settled decisions, to the project's conventions (`CLAUDE.md` or `AGENTS.md`, and the docs they point to).
3. Run only the new tests and those the change directly affects: the named tests of each package or module you touched, and its lint. No `batch-gate`, and no run of the whole suite: that is the Gate step's.
4. Review your own diff against the issue's acceptance and the conventions, fix what you find, and rerun the affected tests.
5. Commit as `GH #<n>: <what changed>`. These subjects stay inside the batch: the PR's squash replaces them on `main`. Return `stuck` with the reason when it can't be finished; leave the worktree for the merge step to remove.

**Shared files:** a round keeps issues that share a file, and builds them one after the other. An issue builds once every issue chosen before it that shares one of its files has merged or got stuck, so it starts from an integration tip that holds their changes. Lockfiles (`Cargo.lock`, `package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`) don't count. The prompt names the issues that merged first: build on their code, and don't redo or undo it. Unlike a blocker, one that got stuck doesn't stop the issue. Built side by side, two issues editing the same hub file often conflict at the merge, and a later round costs its own triage, review, gate and CI.

**An earlier try:** when the prompt names unfinished branches, read what they add (`git diff <base>...<branch>`, and the messages) before writing anything. They are unreviewed, and got stuck or were cut off. Where the work is sound and does what the brief asks, bring it in (`git merge`, or `git cherry-pick` of what holds); otherwise write it afresh. Either way the tests and self-review cover all of it. Say in `summary` what you took, and leave those branches as they are.

## Merge to integration

Merges run one at a time. In the integration worktree:

1. `git merge --no-ff <leaf branch> -m "GH #<n>: <title>"`. On a conflict, `git merge --abort` and return `conflict` true and `merged` false: Resolve takes it.
2. `git push -u origin <integration branch>`.
3. Once `git merge-base --is-ancestor <leaf branch> HEAD` holds: `batch-leaf clear <batch> <n> --into <integration branch>`, which removes the worktree and branch, or keeps what they hold that didn't merge. Return `cleaned`.

## Resolve

A builder takes a merge that conflicted: the same merge, resolving each conflict to keep both issues' intent, then both issues' directly affected tests, the push and the cleanup as in Merge to integration. When it can't be resolved, `git merge --abort` and return `merged` false with why; the issue is reported as not merged.

## Ledger

In the integration worktree, after every build:

- `merged`: the issues named by `GH #<n>:` subjects in `git log --first-parent --format=%s <base>..<integration branch>`, which is what merged, whatever a merge step said.
- `head`: the branch's head.
- `base_open_issues`: the issues behind `GH #<n>:` subjects in `git log --format=%s origin/main..<base>` that are still open (`batch-gh issue view <n> --json state`): a base that hasn't merged.
- `removed`: what `batch-leaf sweep <batch> --into <integration branch>` removed and left. It deletes a leaf whose work all merged. Any other's is kept: uncommitted work is committed, the branch renamed `batch-<batch>/unfinished-<n>` and never pushed, and the worktree removed. One that git won't commit or remove stays. No step removes a leaf any other way, and the guard refuses a forced removal.
- `kept`: each issue and the branch its unfinished work is on.

## Nothing merged

Every build was stuck. When `git rev-list <base>..<integration branch>` is empty, remove the integration worktree and the local branch; if it isn't empty, leave both and return `ok` false, saying so.

## Review slices

Split the integration branch's diff against the base (`git diff --stat <base>...HEAD`) into slices of about 1,500 changed lines, keeping a package or component together. Each slice names its paths (a path ending `/` covers what is under it) and the batch issues whose commits touch them (`git log --format=%s <base>..HEAD -- <path>`).

- `changed_paths` lists every path the diff changes (`git diff --name-only <base>...HEAD`). The script, not you, puts a path no slice covers in a slice of its own, and checks the paths against the owner's list.
- `head` is the full sha of the tip you read: `git rev-parse origin/<integration branch>` after a `git fetch origin`. Where the worktree is behind it, read with `git show`.
- A later round reads only what the branch gained since the sha the prompt names: `git log --first-parent <sha>..HEAD`, each commit's own diff. Of a merge of `origin/main` it reads only what resolving it changed (`git show --remerge-diff`), never main's own changes.

## Review

Two lenses per slice, each a fresh agent reading the slice's diff and the code around it. Every reader reads the integration worktree or `git show <branch>:<path>`, never the session's checkout, which is another branch. Report only something wrong, never style, each with its file, line, the issue whose commit brought it, and why; at most 8, the most severe first (a lens that reports 8 reads its slice again next round).

- **Spec:** each issue in the slice does what its issue, brief and settled decisions ask, every acceptance item, nothing out of scope, with tests for new behavior.
- **Standards:** the project's conventions (`CLAUDE.md` or `AGENTS.md`, the docs they point to, and its ADRs), and how this batch's issues interact: one issue's change breaking another's assumption.

A lens that dies is run again; one that dies twice leaves its slice unreviewed, which stops the batch.

## Refute

Read the code at the finding's line yourself. `refuted` is true when the claim is false, already handled elsewhere, or only taste; default to true when unsure. A second refuter runs only when the first refutes, and a finding is kept when either fails to refute it (a refuter that dies refutes nothing) and Jev doesn't call it a confident nit. Findings only Jev dropped are listed in the report.

## Jev finding

Run the one command the prompt gives, which asks Jev the `finding` set with `finding` (its text, file and line) and `issue` (the issue's title), and return the route and the raw answers.

## Fix

In the integration worktree, fix the confirmed findings for one issue, rerun the directly affected tests, commit as `GH #<n>: review fixes` and push. A finding you judge wrong goes in `not_fixed` under its `id` with why, untouched: a refuter decides whether it is dropped or comes back to be fixed. Return the pushed head.

## Until green

The run keeps fixing until the PR is green:

- **The loop.** The review, the gate, CI and the land each send a failure to be fixed. Whatever a fix pushes is reviewed before anything else, and a tip the gate hasn't passed is gated again.
- **Main.** `origin/main` is merged in before each gate, so the gate's tests run on what would merge, and again if the PR conflicts with it. A merge that moved the branch is reviewed like any other push. After three in a row the gate runs anyway.
- **When it stops.** When one failure (a test, a check, a file with findings, a land exit) comes back after three rounds of fixing it, whatever came between; at once for something no change to the branch can fix; or when a step dies twice or CI never finishes. There is no cap on the rounds while each failure is new.
- **Draft until it lands.** In this repository a PR marked ready merges itself once CI passes, so a batch PR stays a draft until the Land step. One that passed but waits on the owner (the owner's paths, a stacked base, or `land` false) stays a draft labeled `batch-passed`: the owner marks it ready to merge it. One that stopped short stays a plain draft, and the report says why: don't merge it.

## Merge main

In the integration worktree, brought to origin's tip: `git fetch origin`, then `git merge origin/main`.

- **Nothing to merge:** change nothing.
- **A conflict:** keep both sides' intent, and regenerate a lockfile rather than merging it by hand (with the package manager's own command).
- **Tests:** after a conflict, only those of the code you resolved; the gate runs the rest.

Push, and return `ok` true with the pushed branch's full sha as `head`, and as `changed_paths` the branch's own changes, every path of `git diff --name-only origin/main...HEAD`, also when there was nothing to merge. The script checks those, and what later reviews read, against the owner's list, so main's own changes don't count as the batch's. When it can't be resolved, `git merge --abort` and return `ok` false with why.

## Gate

In the integration worktree: `batch-gate`, which runs the project's gate, `BATCH_GATE` (what its CI runs), on this computer, and logs its output under the state folder's `gate/`. When `BATCH_GATE` is unset, return `blocked` saying so. Fix what fails, at most two tries, committing as `GH #<n>: gate fix`, and push.

- `passed` is true only when every line passed on the pushed head; return it, in full, as `head`.
- `failed`: one short, stable name for each failure left, the test's or the check's own, so the script can tell one failure from another.
- `blocked`: why no change to the branch can fix it (a toolchain missing, the disk full), else empty. It ends the loop, so a failure you can't explain yet isn't one.
- Never make a check pass by weakening it: no skipped, deleted or loosened test, no `#[ignore]` or `allow` added, and no raised limit, unless an issue asks for it.

## Repair

Clear the failure the prompt names, in the integration worktree, after bringing it to origin's tip. Commit as `GH #<n>: gate fix`, push, and return `fixed` with the head. The Gate section's last rule holds.

- **CI:** read the failed checks' logs (`batch-gh run view <run> --log-failed`). For a failure the code didn't cause, such as a lost runner, `batch-gh run rerun <run> --failed` and return `rerun`. A check for a platform this computer isn't fails only here: fix the code it names.
- **A held land:** the exit is `batch-land`'s (never 10, which stops the run: a PR it couldn't hold). A conflict or being behind main (6, 7) is cleared as in [Merge main](#merge-main); a failed check (8) by fixing it; a moved head (4) needs nothing, since the new commits are reviewed next.
- **`blocked`:** nothing here can clear it, with why.

## PR

From the integration worktree, open one draft PR (`batch-gh pr create --draft`) to `main` (where the `mattpocock-skills:pr` skill is installed, it writes the body):

- the title is the commit message on `main`: one imperative, specific sentence for the batch, with no prefix (`Add CSV export to the report page and fix two date-parsing errors`);
- a `Closes #<n>` line for each merged issue;
- `## Acceptance` with each issue's items, checked;
- `## DECISIONS` with each settled decision and its sources (a Decider's answer cites its source, never the owner);
- the batch id, and the issues left out of the batch, with why, and the local branch that keeps a stuck one's work.

Never mark it ready: only the Land step does.

## CI

Once a minute for up to 9 minutes, read `batch-gh pr checks <pr> --json name,bucket` and `batch-gh pr view <pr> --json mergeable,headRefOid`. Return the PR's head and:

- `conflict` as soon as `mergeable` is `CONFLICTING`, whatever the checks say: GitHub starts no CI on such a PR.
- `fail`, with the failed checks' names, once any is `fail` or `cancel`.
- `pass` once at least one check exists and none is `pending`.
- `pending` otherwise. The script asks again, up to twelve times.

## Land

On by default (`land` true): a clean batch lands with no hand merge, and one with any reason to wait ends in Report for the owner. Only the `batch-runner` agent runs `batch-land`, and the guard refuses every agent `gh pr ready` and `gh pr merge`.

With `land` true, only for a PR the script found clean, run `batch-land <pr> <reviewed sha>` with the reviewed head the prompt gives, never the live head, and return its exit and last line. It refuses a head that isn't the reviewed one and a PR touching the owner's paths (`BATCH_OWNER_PATHS`), then:

- `BATCH_LAND=gh` (the default): marks it ready and runs `gh pr merge --squash --auto --match-head-commit <sha>` itself, as `batch-gh`'s identity;
- `BATCH_LAND=ready`: only marks the PR ready, for a repository whose own workflow turns on auto-merge for a ready PR;

and waits up to 9 minutes for GitHub to merge it. Anything short of a merge turns auto-merge off and the PR back into a draft before it exits, so nothing pushed later merges unreviewed. Its exits are in its header; the script fixes, retries or stops on each.

**The merge check:** after any exit but 0 the script asks GitHub whether the PR merged: a merged PR is reported as merged.

`batch-land --passed <pr>` labels a batch that passed but waits on the owner, and `--hold <pr>` makes sure one that didn't land is a draft with auto-merge off.

## Report

Comment on the PR the batch's verdict for the owner, on a merged PR too: merged or clean at its reviewed head, passed and waiting for the owner to mark it ready, or a draft not to merge, and each reason, one line a reason. Then the findings only Jev dropped, those dropped after a fixer disputed them, and the issues not merged with the branch that keeps each one's work; leave out an empty list. The owner's session tells the owner.

## Parents

Run `batch-parents <merged issues>` and return its JSON. After a merge it closes each parent whose sub-issues are all closed, and then that parent's own; one labeled `needs-info`, `ready-for-human` or `wontfix`, or with a sub-issue still open, is left.

## Telemetry

After each run the owner's session sends, through `batch-record`, one `batch` record per issue (event `batch_issue`: batch, issue, outcome, the agent ids of its triage and build, tokens and cost from the run's journal) and one per batch (event `batch_run`: issues, PR, outcome, escalations, tokens, cost, seconds). Never issue text, a finding or a decision's words: only numbers, ids and outcomes.

- **The project tag.** Every record carries `project` (`BATCH_PROJECT`, by default the main checkout's folder name), as a resource label and an attribute, so one board shows every project's batches apart. The service is `batch-telemetry`.
- **`batch_step`** and **`batch_capacity`** come from the role agents' hooks ([Board](#board)): a step's card (batch, phase, label, issue, column, card, status, model, effort, turns, tokens, elapsed time, agent id and type) and the host's room for builds.
- **The spool.** Each record is appended to the state folder's `telemetry/spool.jsonl` first, then every unsent line is posted to `BATCH_OTLP_URL` with a 3-second timeout; a failed post leaves it for the next, so an unreachable collector breaks nothing: records wait. With no `BATCH_OTLP_URL`, nothing is recorded or spooled. `batch-telemetry flush` sends the backlog.
- **Joining Claude Code's own events:** sessions that export OpenTelemetry put `agent_id` on each `api_request` event, so a Loki query over `agent_ids` gives an issue's, a batch's or a PR's cost.

## Board

With telemetry on, the Grafana dashboard `lib/dashboard.json` (uid `batch-board`) shows a running batch as a task board, refreshed every 10 s: a column per phase (Select, Triage, Build, Merge, Review, Fix, Gate, Ship), and a card per issue, or per batch-wide step (`refute`, `spec`, `gate`, `pr`), in the column of its latest step. Pick the project in the **Project** box (a regex: one project's name, or `.+` for all) and one batch in the **Batch** box. Cards of different projects or batches never merge.

- A card reads `● opus·med · t41 · 412k · 12m` while its step runs and `✓` once it stops: the model and effort, turns (API messages), tokens other than cache reads, and time since its first tool call. `runs` counts the agents behind it.
- The feed is the role agents' hooks, never Claude: the plugin's `hooks/batch-step.sh` reads the `[batch-step ...]` tag the workflow puts on each prompt, and the agent's own transcript, and sends a `batch_step` record at the step's first tool call, every 30 s after (`BATCH_TICK_S`) and when it stops.
- **Room for builds**, the row above the columns: how many builds may run at once now, those running, whether another may start, what holds it (`parallel`, disk, memory or load), and each figure beside its floor or cap. The same hook sends it (`batch_capacity`), one at most every 30 s across all agents.
- A step queued behind the capacity limit has no card until it starts: `/workflows` shows the queue. A card left at `●` past a few minutes with no newer record is a step that stalled or died.
- **Applying it:** import `lib/dashboard.json` into a Grafana whose `loki` data source holds the collector's logs (Dashboards, New, Import).

## Stopping and resuming

To stop after the round, use the panel's Pause. To stop at once, stop it from `/workflows`. Relaunch the same script with `resumeFromRunId` and the same `args` in the same session: finished agents return their saved results, so merged issues aren't built again. A step that reruns finds its state on disk: the integration branch is reused, a leftover leaf branch is removed and rebuilt, and the Ledger reads what merged from the branch. In another session, start the run again with the same issues: the panel keeps its answers.

## After the run

- **A PR the owner merged:** `batch-parents <merged issues>` ([Parents](#parents)), which a run that landed has already done.
- **Any merged PR:** from the main checkout, `git worktree remove <worktrees>/<lead>-batch-<batch>` (`batch-settings` prints `worktrees`) and `git branch -D <lead>-batch-<batch>`; GitHub deleted the branch on origin.
- **A PR the owner closes instead:** remove the worktree and branch the same way, and delete the branch on origin: while it's there, later runs skip the lead issue as taken.
- **Unfinished work:** a `batch-<batch>/unfinished-<n>` branch stays until the owner deletes it. The next build of its issue starts from it; once the issue is closed, the panel offers to delete it.
