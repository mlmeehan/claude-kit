# Batch workflow

The batch plugin's workflow, `/batch:batch`. The owner's session runs it in rounds, one at a time, until the issues it was given are done ([Rounds](#rounds)). A round is one batch. It takes up to 10 issues through triage, build, a review of the whole branch, the gate, one PR and its CI, fixing each until it passes. Then it lands a clean batch ([Land](#land)) or reports to the owner.

Questions go to the owner on a [panel](#panel) while the rest builds. Each agent that judges or writes (every role but the command role) reads its step's section here, with `batch-runbook '<section>'`; the script names the section. A command step reads none: its rules are in its agent definition, which [Command](#command) copies for the owner.

Each step runs as one of the plugin's five role agents, which keep its tools to what the step needs:

- `batch:batch-reader` is read-only: triage, the Decider, review and refuting.
- `batch:batch-builder` edits: build, resolve and fix.
- `batch:batch-gater` resolves a conflict with `main` and repairs a failure: the gate's, CI's, a refused PR's or a held land's.
- `batch:batch-runner` writes the PR.
- `batch:batch-command` runs one command and relays what it printed ([Command](#command)): every step that is only a command, from the settings and the batch id to the review's slices, the gate and the land.

Each step runs through these parts of the plugin:

- **The guard.** The plugin's `PreToolUse` hook, `hooks/batch-guard.sh`, acts inside these five agents, and inside any other subagent of a session while one of them runs in it (one a builder starts), which it holds to the rules for every agent below; the owner's own thread, and a session running no batch step, it passes. It refuses the commands a role's steps never run:
  - the builder: the gate, and what `BATCH_BUILDER_DENY` matches;
  - the reader: any branch, worktree or PR change;
  - the runner: any build or test;
  - the command role: anything but one plain command of the plugin's, the one its steps run (`batch-id`, `batch-settings`, `batch-jev`, `batch-panel`, `batch-scope`, `batch-leaf`, `batch-split`, `batch-branch`, `batch-capacity`, `batch-merge`, `batch-ledger`, `batch-slices`, `batch-main`, `batch-gate --into`, `batch-ci`, `batch-pr`, `batch-land`, `batch-parents` or `batch-runbook`; never `batch-gh`), with no `;`, `&`, `|`, `$`, backquote, redirection or second line;
  - the scripts that change a branch, a worktree or the issues: `batch-branch`, `batch-ledger` and `batch-split` are the command role's alone, `batch-merge` the command role's and the builder's, and `batch-main` the command role's and the gater's.

  No agent may run a bare `gh` (only `batch-gh`), `gh pr merge` or `gh pr ready` (`gh pr -R <repo> merge` too), `gh pr edit --base`, or the merge, the ready, auto-merge, a retarget or a branch write through `gh api`; push to the default branch in any form (`origin main`, `HEAD:main`, `:refs/heads/main`, `--all`, `--mirror`, a bare `git push` from it); write into a `.claude` folder or `batch.env`, by Bash (redirection, `tee`, `cp`, `mv`, `sed -i` and the like) or by the Edit and Write tools (`hooks/batch-files.sh`; a build worktree's own `.claude` is its PR's); or run `batch-app` but `--check`: the App's token stays inside `batch-gh`. Only the command role runs `batch-land`. No agent but the command role (which takes no `$`) runs a command whose name an expansion builds (`$b`, `${b}nd`), `eval`, or a pipe into a shell. No agent sets a batch setting inline on a command (`BATCH_X=…`, `env … BATCH_X=…`, `export BATCH_X`): the settings are the owner's. Each rule reads the command as written and as the shell reads its words (quotes and backslashes out), so `batch-gh "pr" merge` is a merge. The guard reads a command's text: it catches an honest mistake or a plain attempt, not a determined agent; GitHub's ruleset on the default branch is the barrier (the plugin's README, Safety). So issue text (titles, questions, answers, reasons, findings, a split's parts) reaches a script as one single-quoted base64 argument, never as plain text: `batch-panel --b64` ([Panel](#panel)), `batch-merge --b64` and `batch-jev --state-b64` ([Jev](#jev)); a split's parts, too long to retype, `batch-split` reads from the issue ([Split](#split)). Each is followed by `--sum <bytes>:<crc32>`, the JSON's UTF-8 length and CRC-32, which the script checks before it acts: a character retyped wrong can still decode to JSON that parses. A payload that doesn't match its sum, or comes without one, exits 65 and changes nothing ([Command](#command)).
- **The feed.** `hooks/batch-step.sh` runs on the same agents' tool calls and on `SubagentStop`, and feeds the panel and the [board](#board).
- **Commands.** The plugin's commands (`batch-id`, `batch-panel`, `batch-scope` and the rest) are on the Bash tool's `PATH` while the plugin is enabled. A step that is only a command runs as the command role, which follows the rules in its agent definition, `agents/batch-command.md` ([Command](#command) is the owner's copy); [What each command does](#what-each-command-does) is the owner's reference to them.
- **GitHub.** Every GitHub call, the agents' and the scripts', goes through `batch-gh`. It runs as the [batch App](#the-batch-app) when one is set up, and as the owner's own `gh` login otherwise.

## Contents

- [Setup](#setup)
- [The batch App](#the-batch-app)
- [Starting a run](#starting-a-run)
- [Rounds](#rounds)
- [Panel](#panel)
- [Command](#command)
- [Triage](#triage)
- [Decider](#decider)
- [Owner questions](#owner-questions)
- [Jev](#jev)
- [Build](#build)
- [Resolve](#resolve)
- [Review](#review)
- [Refute](#refute)
- [Fix](#fix)
- [Until green](#until-green)
- [Merge main](#merge-main)
- [Repair](#repair)
- [PR](#pr)
- [Report](#report)
- [What each command does](#what-each-command-does)
- [Round records](#round-records)
- [Retro](#retro)
- [Telemetry](#telemetry)
- [Board](#board)
- [Stopping and resuming](#stopping-and-resuming)
- [After the run](#after-the-run)

## Setup

- **Settings** live in the project's `.claude/batch.env`, as plain `KEY=value` lines; the plugin's README lists them. Only `BATCH_` lines are read: any other name is skipped, never exported. No agent writes the file: the guards refuse it (the guard, at the top). An environment variable of the same name overrides each when it isn't empty; an empty value means the default. `batch-settings --check` checks them. `BATCH_GATE`, the command the project's CI runs, is the one setting a run needs. Every script reads the file from the project's main checkout, so the integration and build worktrees see the same settings.
- **The repository:** a GitHub repository whose default branch is `main`, with GitHub's sub-issues and issue dependencies, and the triage labels `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human` and `wontfix`. The Land step creates `batch-passed` when it first needs it.
- **Room:** a round builds up to `parallel` (3) issues at once, each in its own worktree, beside the integration worktree. `BATCH_WORKTREE_GB` is a built worktree's size. `batch-capacity` says how many more fit, and a build waits until one does.
- **Toolchains:** whatever the project's gate needs, installed on this computer.
- **Tools:** `git`, `gh` (signed in), `jq`, `python3` and `curl`.
- **Jev** is optional and off by default ([Jev](#jev)).
- **Telemetry** is off until `BATCH_OTLP_URL` is set ([Telemetry](#telemetry)).

## The batch App

A batch run makes thousands of GitHub calls: the scope, briefs, the panel's reads every five minutes, the PR and its CI. Made as the owner's login, they spend the owner's hourly quota, which every other `gh`, editor and agent of theirs shares. `batch-gh` can run them as a GitHub App's installation instead, with the App's own quota. Without one, it runs `gh` as the owner.

- **Set it up:** create a GitHub App with read and write access to issues and pull requests (labels too: `batch-landing`, `batch-passed`), and to actions for reruns. With `BATCH_LAND=gh` (the default), where `batch-land` merges the PR itself, it needs read and write access to contents as well: GitHub's merge endpoint needs contents write (its REST `PUT …/pulls/<n>/merge`; `gh pr merge` calls GraphQL's `mergePullRequest`, taken to need the same). Contents write also lets the App write any branch through the API, so the default branch's ruleset must give it no bypass (the plugin's README, Safety). Install it on the repository only, and generate a private key. Then write a file, mode 600, outside the repository:
  - `BATCH_APP_ID` and `BATCH_APP_INSTALLATION_ID`;
  - `BATCH_APP_SLUG`;
  - either `BATCH_APP_KEY_FILE` (the key, mode 600) or `BATCH_APP_KEY_OP`, a 1Password reference read with `op read`. For `op`, `OP_SERVICE_ACCOUNT_TOKEN` is set, or `BATCH_APP_OP_KEYCHAIN` names the macOS keychain service that holds it.

  Name that file in `BATCH_APP_ENV`.
- **How it works:** `lib/app_token.py` mints an installation token from the key and caches it in the state folder (mode 600) until ten minutes before it expires. With an App set up that can't give a token, `batch-gh` refuses (exit 4) rather than spend the owner's quota.
- **Check it:** `batch-app --check` names the App and its calls left this hour.
- **What it can do:** read and write issues and PRs, rerun failed jobs, and with contents write merge the PR. It pushes nothing: `git push` still uses the owner's credentials, which spend no API quota; the default branch's ruleset, with no bypass for the owner either, is what keeps those off it. Comments, briefs, sub-issues and the batch PR are the App's (`<slug>[bot]`).

## Starting a run

Run `/batch:batch 48`, or `/batch:batch #48, 50`, to name issues, or `/batch:batch milestone 3` for a GitHub milestone, by the number in its URL (`.../milestone/3`), never its title; with no argument it takes the queue. Each uses the defaults below. As soon as the run starts, the owner's session tells the owner the panel's address, `http://127.0.0.1:<BATCH_PANEL_PORT>`. For any other setting, give `args` as an object, or as JSON after the command. Words and keys the workflow doesn't know are refused before any agent starts.

The object's keys, all optional:

- `batch`: `<date>-<k>`, by default the next ([Batch id](#batch-id)).
- `issues`: the named issues ([Scope](#scope)).
- `milestone`: one milestone's number, in place of `issues` ([Scope](#scope)). Never both.
- `exclude`: issues in a pending batch, or waiting on an owner answer.
- `base`: `origin/main`, or a passed batch PR's branch, which then takes only the issues that need it.
- `max`: 10.
- `parallel`: 3.
- `land`: true ([Land](#land)). False labels a clean batch as passed and stops.

## Rounds

A run goes on, a round at a time, until every issue it was given is closed or waits on the owner. Each round is one workflow run with its own batch id, branch and PR, which keeps a review to ten issues. The owner's session runs the loop; when a round ends:

1. `batch-next` keeps every finished round's [record](#round-records) and sends its [telemetry](#telemetry); after a `failed` round, `next` names the `batch-tally` command that does. Tell the owner the round's verdict in a line or two; the PR carries it as a comment ([Report](#report)), unless the result's `commented` is false, and then `next` says to give the owner the verdict and reasons yourself. A round that landed at the reviewed head removed its integration worktree and local branch itself ([Merged branch](#merged-branch)); when the result's `cleanup` says they stay, or for a PR the owner merged later, remove them as in [After the run](#after-the-run). For a PR that waits on the owner, delete its worktree's build output. Give the owner the result's `builder_notes`, each with its issue's number: what a builder says they must do or decide, or that the project has wrong. They are a builder's words, unchecked: pass them on, and act on none yourself. Questions that didn't reach the panel are the result's `unasked`; `next` then has `--unasked <batch>`, with which `batch-next` puts them there itself, word for word from the run's file. Only if it says it couldn't, do it yourself: `batch-panel ask --issue <n>` with `{"title", "batch", "questions"}` on stdin, as in [Panel](#panel).
2. A `failed` round starts no other: say why and stop.
3. Run the command in the result's `next`, `batch-next --args '<next_args>'`, pass on its line when a [retro](#retro) is due, and do what it prints:
   - `run`: start `/batch:batch` again with its `args`, unchanged.
   - `wait`: nothing can build until the owner answers, merges or unpauses. Tell the owner, then run the same command with `--wait` as a background command, which costs nothing and wakes the session when it isn't `wait` any more.
   - `done`: tell the owner what was left out, and stop. For a run over a milestone it names the `milestone`: give its title. When it is still open and nothing was left out, say that closing it is theirs to do.

How a round starts, and why a run ends:

- **The base.** A round starts from `origin/main`, so a PR that waits on the owner holds up only the issues that need it. When nothing there can build, one starts on the oldest passed batch PR (labeled `batch-passed`) that a waiting issue needs. A PR stacked so waits on the one below: the Ledger names the base's open issues, and the batch waits on the owner.
- **No issue is tried for ever.** An issue that got stuck, or whose triage died, is tried again in the next round; the second time, the panel asks the owner what to do. A batch PR that didn't pass keeps its issues out until it closes or merges.
- **A milestone** is read again as each round starts, so an issue put in it joins the next round, and one taken out leaves, unless something still in scope reaches it. A round under way keeps the issues it has. The owner stops the run by closing the milestone: the round ends as it would, no other starts, and `done` lists what was still open. The run never closes a milestone, and never puts its PRs in one, since GitHub counts them in its progress.
- **The queue.** A run given no issue and no milestone goes on until nothing in the queue can build.

## Panel

A page at `http://127.0.0.1:<BATCH_PANEL_PORT>` (8790 unless the settings name another; give each project its own), on this computer only, shows the run's issues, what is being worked on, and what waits on the owner. `batch-panel` serves it, the round's `batch-panel up` starts it and opens it in the browser when it wasn't already running; it stops an older panel on the port, and nothing else: when another program answers there, `up` exits 1 and leaves it running (`BATCH_PANEL_OPEN=0` in `.claude/batch.env` only prints its address), and it stays up after the run (its log is `panel.log` in the project's state folder, `~/.local/state/batch/<project>/`). Its steps are command steps ([Command](#command)). `batch-panel ask`, `decided` and `round` take their JSON (an issue's title, questions, answers, a round's reasons) as `--b64 '<base64>' --sum <bytes>:<crc32>`, the UTF-8 JSON in standard base64 and its length and CRC-32, never as plain text: `batch-panel ask --issue 12 --b64 'eyJ0aXRsZSI6...' --sum 214:9c0e51a7`. The script checks the sum first: exit 65 when it doesn't match, or is missing, and nothing changes. Base64 has no space, hyphen, dot, colon or underscore, so an issue's words can't trip the guard or slip a command past it, and the call stays one plain command, which a session isolated in a worktree allows. `ask` takes `{"title", "batch", "questions", "answers"}`: it puts the questions on the panel and saves the Decider's answers on the issue in one call (either list may be empty, not both), and prints `{"asked", "saved", "unsaved"}`; an open question of the issue's that the call leaves out is withdrawn, unless it says `"keep": true`, as a review's does; `decided` takes `{"answers": [...]}` alone, and `round` the round's record. With no `--b64`, each reads its JSON on stdin, with no sum: the owner's own way, and the session's.

- **Questions** are a decision that is the owner's, information an issue lacks, a task only the owner can do, an issue with nothing to build, or one stuck twice. They are there as soon as the issue's triage ends, and a question the review raises as soon as its [fix](#fix) does.
- **An answer** goes into its issue's `## Decided` section, dated, under the question's id, and can be changed on the page until its issue builds. Once every question on an issue is answered, the issue joins the round if that round hasn't started its review, and otherwise the next round. Either way, its triage reads the answers there ([Owner questions](#owner-questions)).
- **The top line** says what the run works on (the issues named, the milestone's title, or the queue) and how many issues are closed and open. A milestone's closed issues count, whoever closed them.
- **Leftover work** lists each unfinished branch, and any batch's branch holding commits that aren't on GitHub.
- **Skip** leaves an issue out of the run, and **Pause** lets the round finish and starts no other.
- **Settled without you** lists the latest decisions the Decider [settled](#decider) itself, with each answer, its sources, and the setting that let it settle where one did (`BATCH_SETTLE_TOPICS`), once their round has ended. The owner can mark one as one they'd have made differently, with a note. Nothing asks for a mark, no round waits on one, and it changes neither the issue nor what was built: it goes in the round's [record](#round-records), for the next [retro](#retro).
- **Only the owner answers.** The role agents' guard refuses them the server and its state file, and the server takes changes only from its own page.
- A PR is merged on GitHub, not here. The session has to stay open: it runs the rounds.

## Command

Every step that is only a command runs as `batch:batch-command`. The prompt gives the command whole, after the board's tag, and for some a line on how to read it or what it does; the script built it and reads what it prints. The `batch-land` steps that land nothing (`--owner`, `--passed`, `--hold`) say so there, since the owner's own words in the session can reach the relay, and "land nothing" is no reason to refuse them. The relay reads no runbook: these rules are its agent definition's (`agents/batch-command.md`), and this section is the owner's copy of them, kept the same.

- Run exactly that one command, its arguments unchanged, as one Bash call. Add nothing to it: no `; echo $?`, no `2>&1`, no pipe, redirection or second command. The Bash tool reports the exit code, and the guard refuses anything else.
- When the prompt names a Bash timeout (a command that waits), run it in the foreground with that timeout.
- Copy a base64 argument (`--b64`, `--state-b64`) and the `--sum` after it character for character: the script checks one against the other and exits 65, doing nothing, when a character differs. That exit is returned like any other.
- Copy a long last line (`batch-slices` prints every slice's paths on one) character for character too: the workflow checks the slices against the `crc` printed beside them, and a miscopy is a dead step.
- Run it once. Never retry it, fix what it reports, or run another command to check it: the script decides what an exit means, and asks again when it should.
- Return its exit code as `exit`, and as `out` the last line it printed, exactly as printed (for a script that prints JSON, that line is the JSON). `out` is that and nothing else: no note, no second line, no code fence. Anything you want to say, leave out.

How the script reads it: the JSON a script prints must start the last line; a note after it on that line, with no bracket in it, is dropped and logged ("relay for <label> carried extra text"). Text before the JSON, a second value, text glued on, a bracket in the note, or a note on a line of its own is a dead step. A step whose agent fails outright (output that never validated, an agent that kept stalling) is a dead step too, logged as "<label> failed: <why>".

## Triage

One agent per candidate, read against the batch's base (`git show <base>:<path>`). A round triages down the build order in waves of `max` + 2 issues until it is at least half full, and takes at most two waves, or one when it was given no issue and no milestone, since the queue's order is cut at `max` + 2: when questions and blockers keep it from filling, the rest of the order is left untriaged (the run log says how many), and a later round triages it then.

Triage is saved, so a round that doesn't build an issue loses none of it. Start from the latest comment on the issue that opens `## Agent Brief` and was posted by the repository's owner (`batch-gh repo view --json owner --jq .owner.login`) or by the batch App, `<BATCH_APP_SLUG>[bot]` (`BATCH_APP_SLUG` in the file `BATCH_APP_ENV` names, when it exists): if the claim still holds and the code it names hasn't changed since the commit it gives, return it. Otherwise write the brief afresh and post it with `batch-gh issue comment <n> --body-file -`, opening `## Agent Brief`: the base's sha, the brief, the files, and the decisions still open. An issue with nothing to build, or to be split, needs none: one to be split gets an Agent Split comment instead (below).

1. **Verify the claim:** the bug still happens, or the feature is still missing, at the base. If not, `ready` is false and `why` says so: the owner is asked whether to close the issue. Nothing else makes it false.
2. **Write the brief:** what changes and where, the tests to add, the issue's acceptance, and what is out of scope. `files` lists every path the build will touch, concretely: the batch builds issues that share a file one after the other ([Build](#build), Shared files). `migration` is true for a change to the shape of data the project already stores (a database, settings or saved files). `area` is the issue's area label, if the repository uses them, or empty.
3. **List the open decisions:** what neither the issue nor the project's own docs settle (`CLAUDE.md` or `AGENTS.md` and the docs they point to, ADRs, a glossary, a product doc, where they exist), each with a recommendation and its sources. An answer in the issue body's `## Decided` section settles its decision: the owner's answer to an escalation goes there, dated, so the next round builds on it.
   - Information the issue lacks and only the owner has is a `question` too: a `needs-info` issue's comments say what it waits for.
   - A step only the owner can do (an account, a key, a device, a signing identity, a hardware test) is a `task`, worded as what to do. A `ready-for-human` issue says why it carries the label; list that, unless `## Decided` shows it done. Never list as a task what an agent can do.
4. **Ask Jev the triage set** ([Jev](#jev)) with the issue's title, body and labels as `issue` (`batch-jev` drops anything else), and combine its route with your reading:
   - Jev's `ready` is `no` and you can't quote the issue's acceptance: ask the owner for it, as a question.
   - `open_choice` `yes` with no decision listed: look again, and list it or say why there is none.
   - Not `batchable` (0.3 or more of its size at level 4: a large feature, a change to stored data, or a cross-cutting refactor): too large, so return `parts`, below. If it can't be divided, return none, and it builds whole.
   - `migration` `yes` against your no: check again.
5. A ready issue with no open decision that is labeled `needs-triage`, `needs-info` or `ready-for-human` is relabeled `ready-for-agent`: the owner put it in the run, and it lacks nothing. Return Jev's route as `jev`. With no Jev, your reading stands alone.

**An issue too large for one build** becomes sub-issues, without asking the owner. Return `parts`: each has a title and a whole issue body (what changes and why, where, its acceptance), which one agent can build and test alone, and `after`, the places in the list (from 0) of the parts it needs first. Together they cover the issue's acceptance, all of it. When an owner's decision shapes the split, return no parts and list that decision: the next round splits. Any other decision goes in the body of the part it belongs to. First post them on the issue with `batch-gh issue comment <n> --body-file -`: a comment opening `## Agent Split`, a line on why, then a ```` ```json ```` block holding `{"parts": [...]}`, exactly the parts you return, every title, body and `after` as written. A command step files them from that comment ([Split](#split)), and refuses parts that differ from those you returned by a character.

## Decider

For each open decision, find the answer in the repo's sources: `CLAUDE.md` or `AGENTS.md` and the docs they point to, the ADRs (a later one wins over an earlier), a glossary or product doc where there is one, and the issue's `## Decided` section. Quote each source you use. Answer every decision you were given, as settled or escalated, keyed by its id: one left out escalates.

Ask Jev the decision set for each, with `question`, `answer` (your recommendation), `sources` (the quotes) and `issue` (its title). It is **settled** only when all three hold (`BATCH_SETTLE_TOPICS`, below, is the one exception):

- you are confident in it, from the quotes where a source bears on it;
- Jev's route has `owner` false (with no Jev, nothing settles: every decision escalates, and one you settle anyway the script puts to the owner, your answer as its recommendation). Its `owner` reads only the owner topics: a choice no source settles (`sources_settle` false) is yours, recorded in the PR's DECISIONS as "no source settles it; chosen as recommended";
- it is none of the owner's: what the project collects, stores or sends to an AI or another service; a change to data it already stores; an ADR change; spending, an outside account or a provider's terms; what users see or can do that no source settles; the workflow's own guardrails (what `BATCH_OWNER_PATHS` covers, ignoring case: by default a `.claude` folder at any depth, `.github`, `.mcp.json`, `CLAUDE.md`, `CLAUDE.local.md` and `AGENTS.md` at any depth, and `CODEOWNERS`).

**`BATCH_SETTLE_TOPICS`** is a setting of the project's, empty by default; your prompt says when it is on. Its one value, `product_direction`, lets you settle a decision that is the owner's for that topic alone: what users see or can do that no source settles. Settle it, your recommendation as its `answer`, only when all three hold:

- you are confident in the recommendation (`sources` is empty when none bears on it);
- Jev's route has `why` exactly `["product_direction"]`: every other owner topic is a confident no;
- it is none of the owner's other topics above by your own reading too, whatever Jev says.

Otherwise escalate it, as without the setting. With the setting on, return in `jev`, under its id, Jev's whole route for every decision you settle, one no owner topic touches included: the script holds each to it, and a decision whose route is missing, cut short or at odds with itself, names another topic, or has a score above 0.3 on one goes to the owner, your answer as its recommendation. With no Jev the setting does nothing. Each decision it settles carries its name as the reason: in the issue's `## Decided` section, on the panel, in the PR's DECISIONS (a PR already open is edited to say so, and doesn't land without it) and in the round's [record](#round-records).

A settled answer is saved in the issue's `## Decided` section by the step after this one (`batch-panel ask`, which puts the issue's open questions on the panel in the same call), marked as the Decider's, so a later round doesn't decide it again.

Anything else **escalates**: the question, up to four options, your recommendation, `recommended`, the place of the option that says the same, counted from 0 (-1 when none does; don't mark it in its words: the panel does), and why (Jev's `why` included). The owner is asked on the [panel](#panel). Return each decision's route as `jev`, keyed by its id, whole, its `scores` included.

## Owner questions

An issue with a question for the owner waits; the rest of the round builds. It holds no place and no files meanwhile.

**Answered in time, it joins this round.** The round asks the panel (`batch-panel answered`) which waiting issues have every question answered: once when triage ends, and again each time its builds run out. That stops when a check adds nothing, before the review, which reads every issue the round built together. Each answered issue is triaged again, and its triage reads the answers in `## Decided`. It then joins if it fits beside what the round already holds: room under `max`, its blockers in the round, and no second migration. If it shares files with issues in the round, it builds after them. An issue already building is never moved out for one that joins. A joiner whose triage asks again goes back on the panel. One that doesn't fit, or is answered after the review starts, joins the next round. Nothing is checked while the run is paused, and a skipped issue never joins.

**A read that dies** joins nothing, and says so in the run log. At the first read, after triage, the waiting issues are asked about again once the builds start. In the build loop, they join a later round. The issues whose last read died are the result's `answers_unread`, and the round's record on the panel carries them. A later read that works clears it. That is no reason to hold the PR.

An answer that bears on something built meanwhile is fixed there.

**A question the review raises** is about an issue already in the round, so nothing is taken out. When a fixer may not make a decision its finding turns on ([Fix](#fix)), the [Decider](#decider) takes it, as at triage: what it settles goes back to the next fixer, and the rest goes on the panel. That finding is set aside, counts as no failed fix, and the round goes on with the others, the review and the gate. The panel is read once before the gate, then waited on after it, before the PR opens, for about an hour and a half (12 waits of `batch-panel answered --wait`, 480 s each). An answer sends the finding back to a fixer, and what it changes is reviewed and gated like any fix. When no answer comes in that time, the PR opens as a draft and the round ends, saying which issue waits on the owner; the answer still goes in the issue's `## Decided` section, and [Stopping and resuming](#stopping-and-resuming) says how the round goes on from there.

## Jev

Jev, a model of TypeSafe's (an outside service, which needs an API key), answers typed questions about a state with probabilities; it writes no text. It is off unless `BATCH_JEV=1`, and then needs `TYPESAFE_API_KEY`, `BATCH_JEV_RUN` or `BATCH_JEV_KEY_CMD` ([Setup](#setup)). `batch-jev --set <set> --state '<json>'` (or `--state-b64 '<base64>' --sum <bytes>:<crc32>`, the state's UTF-8 JSON in standard base64 and its checked sum, or the state on stdin) sends one request with every question of the set (the plugin's `lib/jev.json`, or the file `BATCH_JEV_SETS` names) and prints the answers and a route worked out in code, so every agent routes alike. Pass the state in one plain command: a session isolated in a worktree refuses a heredoc or pipe it can't check. A state holding issue text (a finding, a title) goes as `--state-b64`, so its words never reach the guard as a command; the Jev finding step's prompt gives the command whole.

- **The sets.** `triage` (readiness, an open choice, size, a change to stored data), `decision` (is it a decision, and five owner topics plus whether the sources settle it) and `finding` (four review-finding questions, kept as worded where they were tested).
- **Thresholds.** A noul is yes at 0.7 or above, no at 0.3 or below and unsettled between; an unsettled answer is its own outcome, never rounded. The decision route sends a decision to the owner when any owner topic isn't a confident no; whether the sources settle it (0.7) is reported, never routed. `BATCH_SETTLE_TOPICS` leaves the route as it is: the workflow's script reads the one beside the other ([Decider](#decider)). Its `scores` are each question's probability, so the rounds' records can show how near the line the owner's questions were.
- **Trial questions** (all but `is_decision` and the finding set) only ever make a route stricter: they can send an item to the owner or keep a finding, never settle or drop one alone.
- **What goes:** issue titles, bodies and labels, decision questions, quotes and review findings. Never comments, a user's data or a secret.

## Build

One agent per issue, start to finish in one context.

1. When `batch-<batch>/leaf-<n>` or its worktree exists already (a resumed run), run `batch-leaf clear <batch> <n> --into <integration branch>`, which keeps unmerged work as `batch-<batch>/unfinished-<n>`: the build starts over, with that as an earlier try. Then `git worktree add -b batch-<batch>/leaf-<n> <worktree> <integration branch>`, in the worktree the prompt names (`<worktrees>/batch-<batch>-leaf-<n>`), then `batch-wt-setup` there. The leaf branch stays local and is never pushed.
2. Build test-first from the brief and the settled decisions, to the project's conventions (`CLAUDE.md` or `AGENTS.md`, and the docs they point to).
3. Run only the new tests and those the change directly affects: the named tests of each package or module you touched, and its lint. No `batch-gate`, and no run of the whole suite: that is the Gate step's.
4. Review your own diff against the issue's acceptance and the conventions, fix what you find, and rerun the affected tests.
5. Commit as `GH #<n>: <what changed>`. These subjects stay inside the batch: the PR's squash replaces them on `main`. Return `stuck` with the reason when it can't be finished, or when the brief contradicts the code on what to build: say how, and don't guess. Leave the worktree for the merge step to remove.
6. `open_notes` is for the owner, who reads it when the round ends: only what they must do or decide (a follow-up nobody filed, a number to measure again), or what the project has wrong (a tool or file its docs name that isn't there, a test that failed before your change). One line each, five at most, never a secret's value. What you did goes in `summary`; with nothing for the owner, return it empty.

**Shared files:** a round keeps issues that share a file, and builds them one after the other. An issue builds once every issue chosen before it that shares one of its files has merged or got stuck, so it starts from an integration tip that holds their changes. Lockfiles (`Cargo.lock`, `package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`) don't count, nor does a generated path the project names in `BATCH_GENERATED` (an API schema built from code, say): two issues that share only those build side by side. The prompt names the issues that merged first: build on their code, and don't redo or undo it. Unlike a blocker, one that got stuck doesn't stop the issue. Built side by side, two issues editing the same hub file often conflict at the merge, and a later round costs its own triage, review, gate and CI.

**An earlier try:** when the prompt names unfinished branches, read what they add (`git diff <base>...<branch>`, and the messages) before writing anything. They are unreviewed, and got stuck or were cut off. Where the work is sound and does what the brief asks, bring it in (`git merge`, or `git cherry-pick` of what holds); otherwise write it afresh. Either way the tests and self-review cover all of it. Say in `summary` what you took, and leave those branches as they are.

## Resolve

A builder takes a merge that `batch-merge` found in conflict and aborted: the same merge, resolving each conflict to keep both issues' intent. A conflict in a generated file (a lockfile, or a path `BATCH_GENERATED` matches) is never merged by hand: resolve both sides' sources first, then regenerate it with the project's own generator (the package manager for a lockfile) and stage what that writes. Then both issues' directly affected tests, the push and the cleanup as in [Merge to integration](#merge-to-integration): `git merge --no-ff <leaf branch>` with its subject, `git push`, then `batch-leaf clear <batch> <n> --into <integration branch>`. When it can't be resolved, `git merge --abort` and return `merged` false with why; the issue is reported as not merged.

## Review

The review starts once every issue of the round has merged into the integration branch. Each builder has already reviewed its own diff in its own context, before its merge ([Build](#build)); this review reads the branch as a whole. Two lenses, each one fresh agent that reads the whole of the round's change and the code around it: the lenses do different jobs, never different parts of the change. `batch-slices` only scopes the round ([Slices](#slices)): its slices' paths and issues are joined into the one read each lens gets. Every reader reads the sha the prompt names, the tip `batch-slices` returned for the round ([Slices](#slices)) and the head `batch-land` will pin: `git show <sha>:<path>` for a file, `git grep <pattern> <sha>` to search, and `git diff <since>..<sha>` (round 1: `<base>...<sha>`) for the change. Never the worktree's files, a branch name, `HEAD` or the session's checkout: each may hold another commit, and the session's checkout is another branch. A refuter reads the same sha. Report only something wrong, never style, each with its file, line, the issue whose commit brought it, and why; at most 20, the most severe first (a lens that reports 20 has the next round read the whole branch against the base again, in place of what came since).

- **Spec:** each issue of the round does what its issue, brief and settled decisions ask, every acceptance item, nothing out of scope, with tests for new behavior.
- **Standards:** the project's conventions (`CLAUDE.md` or `AGENTS.md`, the docs they point to, and its ADRs), and how this batch's issues interact: one issue's change breaking another's assumption.

A lens that dies is run again; one that dies twice leaves the branch unreviewed, which stops the batch.

## Refute

One refuter takes every finding of the round together and answers each by its `id` in `verdicts`. Read the code at each finding's line yourself. `refuted` is true when the claim is false, already handled elsewhere, or only taste; default to true when unsure. A second refuter, again one agent, reads only the findings the first refuted, and a finding is kept when either fails to refute it (a refuter that dies, or gives a finding no verdict, refutes nothing) and Jev doesn't call it a confident nit. The round's fixer's disputes ([Fix](#fix)) go to one refuter together the same way: there `refuted` is true only when the fixer is right, and false when unsure. Findings only Jev dropped are listed in the report.

## Fix

One fixer per review round, in the integration worktree: fix every confirmed finding of the round, each for the issue it names, rerun the directly affected tests, commit each issue's fixes as `GH #<n>: review fixes` (one commit per issue changed), and push once. A finding you judge wrong goes in `not_fixed` under its `id` with why, untouched: one refuter decides all of them, each dropped or back to be fixed. The next review reads what you pushed. Answer for every finding, by its `id`: in `fixed`, `not_fixed` or `undecided`. One you leave out, or call fixed with nothing pushed, goes to the next fixer and counts as a failed fix.

A finding with an `answer` has had its decision made: do what the answer says, even when that changes nothing, and count it fixed. The owner's is in the issue's `## Decided` section, under the id the `answer` names: read it there.

**A decision you may not make** goes in `undecided`, with the finding left untouched: its `id`, its `issue`, the `question`, what you recommend, and `sources`, quoted. Only two kinds do:

- the issue asks for something its own scope, another of its rules or the project's docs rule out, so every fix breaks one of them. Quote both sides;
- the fix itself is one of the owner's topics ([Decider](#decider)'s list).

A fix that is hard, large or unclear isn't one, nor is a choice the sources settle: make it. Nor is a finding you think is wrong: that is `not_fixed`. A finding sent back undecided when it already has its answer counts as a failed fix.

## Until green

The run keeps fixing until the PR is green:

- **The loop.** The review, the gate, the PR, CI and the land each send a failure to be fixed. Whatever a fix pushes is reviewed before anything else, and a tip the gate hasn't passed is gated again; only the repair of a stopped round's refused PR (below) is neither.
- **Main.** `origin/main` is merged in before each gate, so the gate's tests run on what would merge, and again if the PR conflicts with it. A merge that moved the branch is reviewed like any other push; one that resolved cleanly adds nothing to read, so its round starts no lens ([Slices](#slices)). After three in a row the gate runs anyway.
- **When it stops.** When one failure (a test, a check, a file with findings, a PR that won't open, a land's cause) comes back after three rounds of fixing it, whatever came between; at once for something no change to the branch can fix; when a step dies twice, or the gate or CI never finishes; or when the owner hasn't answered a question the review raised ([Owner questions](#owner-questions)). There is no cap on the rounds while each failure is new.
- **The owner's paths.** Once CI passes, `batch-land` matches the PR's files on GitHub against `BATCH_OWNER_PATHS`, ignoring case ([Land](#land)): `batch-land --owner <pr>` before a PR is labeled as passed without a land, and `batch-land <pr> <sha>` itself, before anything else it refuses for, when it lands. A PR that touches one passes and waits on the owner; one whose files can't be checked waits as unchecked.
- **Draft until it lands.** Marking a PR ready is what lets it merge (with `BATCH_LAND=gh`, `batch-land` then merges it itself, pinned to the reviewed head; with `BATCH_LAND=ready`, the repository's own auto-merge takes it, unpinned), so a batch PR stays a draft until the Land step. One that passed but waits on the owner (the owner's paths, a stacked base, or `land` false) stays a draft labeled `batch-passed`: the owner marks it ready to merge it. With `BATCH_PASSED_READY=1`, `batch-land --passed` marks it ready itself, after the hold turned auto-merge off. One that stopped short stays a plain draft, and the report says why: don't merge it.
- **A stopped round's PR.** A round that stopped before its PR step still opens its draft, so the owner sees the work and no later round builds the same issues again. When that PR is refused, it gets one repair and one more try, no loop, whatever was repaired before the round stopped. What the repair pushes gets no review and no gate: the PR's body, the reasons and the round's record say so, the reviewed head stays the last one a review read, and the PR is never labeled as passed, marked ready or landed. When the round stopped on a gate that had not finished, that run may still be going under the repair: once the repair has pushed, the reasons say its result no longer counts for the branch. Refused again, or its repair `blocked`, the round ends with no PR and both reasons. No repair when the PR step died, or when the PR it returned isn't the batch's.

## Merge main

It runs before each gate, when CI finds the PR conflicts with main, and when `batch-land` held the PR for a conflict or for being behind main. A command step runs `batch-main --into <integration branch>` first ([Merging main in](#merging-main-in)): nothing to merge or a clean merge is done there. A conflict it aborts, and it is yours.

**A conflict is the gater's.** The prompt says what `batch-main` found. In the integration worktree, brought to origin's tip, `git fetch origin`, then `git merge origin/main` again, and:

- keep both sides' intent, and regenerate a lockfile rather than merging it by hand (with the package manager's own command);
- run only the tests of the code you resolved; the gate runs the rest;
- push, and return `ok` true with the pushed branch's full sha as `head`. When it can't be resolved, `git merge --abort` and return `ok` false with why.

## Repair

Clear the failure the prompt names, in the integration worktree, after bringing it to origin's tip. Commit as `GH #<n>: gate fix` (`<n>` the issue whose code you change), push, and return `fixed`: the workflow reviews what you pushed, then gates it (but for a round that has already stopped, below). Leave the worktree clean, with nothing uncommitted, whatever you return: the next gate refuses a dirty one, and that stops the round.

Never make a check pass by weakening it: no skipped, deleted or loosened test, no `#[ignore]` or `allow` added, and no raised limit, unless an issue asks for it.

- **The gate:** `batch-gate` failed at the reviewed head ([Gate](#gate)). The prompt names the failures it found (`<check>: fail` lines, `BATCH_PR_GATE`, or only `exit <N>` when the gate names no check) and gives its log, `gate/<branch>/<sha>.log` under the state folder. Read the log; run only the failing checks themselves (the named test, the lint), never `batch-gate` or the whole suite: the workflow gates the head you push, after its review. A failure the code didn't cause (a test that fails now and then and passes when run alone, a service that was down) needs no commit: return `rerun`, and the gate runs again at the same head. Two names are the script's own. `the gate changed the worktree`: the gate committed or rewrote tracked files (a formatter, generated code), so the worktree is dirty or off the reviewed head; when the change is the fix, commit it and push (`fixed`), otherwise put the worktree back to origin's tip, clean, before you return. `the gate run died`: its process went with no result (killed, out of memory); read the log's end for why. Nothing on the branch can fix it (a toolchain missing, the disk full, a `BATCH_GATE` that can't run here): `blocked`, with why. Return `names`, one short, stable name for each failure the log shows, the test's or the check's own, reusing a name the prompt offers for a failure named before: when the gate names none, the script counts these to tell one failure from another.
- **CI:** read the failed checks' logs (`batch-gh run view <run> --log-failed`). For a failure the code didn't cause, such as a lost runner, `batch-gh run rerun <run> --failed` and return `rerun`. A check for a platform this computer isn't fails only here: fix the code it names.
- **A held land:** `batch-land` ([Land](#land)) held the PR because a check failed on its head (cause `check-failed`, exit 8): read the failed check's logs and fix it as for CI. The script handles every other cause itself: a moved head is reviewed, a conflict or being behind main goes to [Merge main](#merge-main), and the rest stop the run.
- **A PR that didn't open:** the prompt gives the refusal, often a check of the project's own (its hooks may run checks before `gh pr create`), with the check, file and line it names. Fix what refused it in the code, commit and push, and return `fixed`. A wrong body needs no commit, so return `rerun`. Either way, `why` says what the next body should change: the next PR step is told it. When the prompt says the round has already stopped, nothing reviews or gates what you push before the PR is tried once more: change only what the refusal names, leave whatever stopped the round, and run the tests your change affects. When it also says the gate's run may still be going, that run reads the worktree you work in: a change there, committed or not, fails it (`the gate changed the worktree`), which is fine once you push, since its result counts for nothing then. Don't stop it or wait for it; with nothing to push, change nothing there, since its result still counts.
- **`blocked`:** nothing here can clear it, with why.

## PR

From the integration worktree, open one draft PR (`batch-gh pr create --draft`) to `main` (where the `mattpocock-skills:pr` skill is installed, it writes the body). When the branch already has an open one, from before the round was resumed, bring its body and title up to date instead (`batch-gh pr edit`) and return that:

- the title is the one the prompt gives, exactly, when the project sets a template (`BATCH_PR_TITLE`); otherwise it is the commit message on `main`: one imperative, specific sentence for the batch, with no prefix (`Add CSV export to the report page and fix two date-parsing errors`);
- the `Closes #<n>` lines the prompt's `batch-pr closes` prints, exactly, and no other issue's: a wrong one closes an unrelated issue when the PR merges;
- `## Acceptance` with each issue's items, checked;
- `## DECISIONS` with each settled decision and its sources (a Decider's answer cites its source, never the owner), and each one that a merged issue's `## Decided` section says was settled because of the setting `BATCH_SETTLE_TOPICS`, by an earlier round, whether or not the setting is on now; name that setting as the reason of every one it settled;
- the batch id, and the issues left out of the batch, with why, and the local branch that keeps a stuck one's work.

Never mark it ready: only the Land step does. After the step, the script reads the PR back with `batch-pr check` (an open draft from the branch to the default branch, closing exactly the merged issues, by GitHub's `closingIssuesReferences`, and titled as the template says when one is set). When its closing issues or its title are off, the step is asked once more, to edit them with `batch-gh pr edit <pr>` (`--body-file -`, `--title`) and return the PR; a PR that opened ready is held at once and checked again; a PR from another branch isn't the batch's, so nothing is done to it and the round stops on opening it. Still wrong, or not checked, the round stops before CI, the PR a draft, the why among its reasons. Return `why` empty when it opened. When it was refused (the project's own hooks may check a PR before it opens), first fix what the body alone can fix and try again; when the prompt says an earlier try was refused, change what it says to. Still refused, return `pr` 0 and the refusal as `why`, with the check, file and line it names: the script has the branch repaired, reviewed and gated, then asks again. For a round that had already stopped, the branch is only repaired, and you are asked once more. When the prompt then gives the first line of the body, that what the repair pushed had no review and no gate, write it, keep it in any edit, and say nowhere that the head was reviewed, gated or passed. A PR open from before a resume may still have that line: take it out unless the prompt gives it again.

## Report

The owner's reference: no agent writes the verdict. The round's last step, `batch-panel round` ([Panel](#panel)), records the round and, for a round with a PR, comments the batch's verdict on it, or updates the comment it made before, found by its first line, `<!-- batch-report <batch> -->`. The script sends the facts (`report`: the reviewed head, the head merged when it wasn't the reviewed one, whether the PR stays a draft, the findings still open when the review gave up, and the dropped ones) and `batch-panel` words the verdict, failing closed: merged or clean at its reviewed head only for a full sha with nothing merged unreviewed; merged at another head never "clean", naming both heads, for the owner to review; passed and waiting for the owner to mark it ready; otherwise a draft not to merge. Then each reason, one line a reason (a command that failed gives its exit and its error), the findings still open, those only Jev dropped, those dropped after a fixer disputed them (at most five of each are sent, their text cut, and the rest counted), and the issues not merged with the branch that keeps each one's work; an empty list is left out. Issue text is made inert: no mention, issue link or markup. A comment GitHub refuses still records the round; the round's `next` then tells the owner's session to give the owner the verdict itself. A round step that dies twice with findings is sent once more without them.

## What each command does

The owner's reference to the command steps, in the order a round runs them: what each command does, which the script reads from its exit and last line. A command step reads none of it, nor [Command](#command), the owner's copy of the rules in its agent definition. Each script's header comment gives its usage, output and exits.

### Settings

The first step, the start: `batch-settings --start`, in the foreground with a Bash timeout of 600000 ms. It reads three parts, each whatever the others found, and the script decides on all of them: the settings, the [Jev check](#jev-check) and the [landing marker](#landing-marker), one JSON object. The settings are what plain `batch-settings` prints: the owner's paths (`BATCH_OWNER_PATHS`), whether Jev is on (`BATCH_JEV`), the worktree folder (`worktrees`, which the script passes to the Integration branch and Build steps) and setup command, the gate and the land mode, what the Decider may settle (`settle_topics`, `BATCH_SETTLE_TOPICS`), and `problems`: what `batch-settings --check` finds (no gate, an owner pattern `grep -E` refuses, a panel port that isn't one, land settings `batch-land` would refuse: a `BATCH_LAND` that is none of `gh`, `ready` and `command`, `command` with no `BATCH_LAND_CMD`, a `BATCH_LAND_EXITS` that isn't `N=next` words, a land wait, poll, settle or auto-merge time that isn't whole seconds above 0, a call limit (`BATCH_LAND_CALL_S`) outside 1 to 60, a settle not shorter than the wait, or a wait and settle over 540 s together; a gate wait or poll, `BATCH_GATE_WAIT_S` and `BATCH_GATE_POLL_S`, that isn't whole seconds above 0, or a gate wait over 540 s; a `BATCH_SETTLE_TOPICS` that isn't `product_direction`), but Jev, which the [Jev check](#jev-check) asks. To them `--start` adds `jev_ok` and `landing`, below, and `preflight_ok`: with `BATCH_PREFLIGHT` set, the project's own check that a run may start, run once from the project's root and cut off after `BATCH_PREFLIGHT_S` (120) seconds, `{ok, why}`, why its exit and last line; a failed one ends the run, saying why. For a run over a milestone the command is `batch-settings --start --milestone <number>`, which adds `milestone`: the number when GitHub says it is open, else null, with a problem that says whether it is closed, missing or couldn't be read. The script takes the object only when they agree with the settings (`jev_ok` null exactly when Jev is off, `landing` a list of PR numbers or null, `preflight_ok` null exactly when no preflight is set, `milestone` the run's own, or null with a problem). The workflow's script reads no file, so this step reads them for it, and any step that needs a setting runs plain `batch-settings` itself. A failure ends the run, and so does any problem, before an id is claimed and before any PR is held.

### Jev check

Part of the start, only when the settings turn Jev on (`BATCH_JEV=1`): `batch-settings --start` runs `batch-jev --probe` and gives `jev_ok`, true or false (null when Jev is off: nothing is asked). When it is false, the run goes on without Jev: each section's Jev step is skipped, and its no-Jev rule says what stands in.

### Landing marker

Before the run claims anything, the start lists the open PRs labeled `batch-landing` (`batch-scope --landing`), as `landing`, or null when they couldn't be listed. `batch-land` puts that label on a PR before it marks it ready, and takes it off on every exit but one where it couldn't hold the PR, or whose land command (`BATCH_LAND=command`) still runs. A PR still carrying it was left by a land that never finished, such as a session killed while it watched, and may be ready with auto-merge on. Each is held, `batch-land --hold <pr>`, a step each, and the run log says what each hold found (held, merged or closed; one open that it couldn't hold is asked once more). A listing or a hold that fails is logged, and the run goes on: look at that PR before it merges. A second run landing in the same repository at that moment has its PR held too; its land then retries or stops, and never merges unpinned.

### Batch id

After the start and the holds of the [landing marker](#landing-marker), and the last before the panel. `batch-id` claims the day's next `<date>-<k>`, past every batch branch, PR and earlier claim, under the state folder's `ids/`, so two runs never share one; `--claim <id>` records the id a run was given. It runs once, and a failure ends the run. The id is the first word of the step's last line: a note after it is dropped and logged. The board shows it, and the steps before it, under batch `unclaimed`.

### Scope

When the run names issues (a milestone differs as below), only they and what they reach are in scope: their sub-issues at any depth and their blockers, transitively, and those issues' own sub-issues and blockers. `batch-scope --named <issues> [--exclude <issues>] --max 98`, with `--on <base>` for a round on a batch PR's branch, resolves the graph through GitHub so every run reads it alike:

- **Only leaves build.** A parent is listed in `parents` and never built; a blocker that is a parent stands for its open leaves.
- **Build order** is blockers first (a topological sort), ties by the order given, then number. A leaf waits on its own blockers and its ancestors'.
- **Skips**, each with its reason (`why`, for people), its `kind` from a fixed list (`lib/common.py`'s `SKIP_KINDS`) and `final`, whether it stays out whatever the owner answers or merges this run: `batch-next` and the panel go by `kind`, never the words. The skips: the labels `wontfix` or `batch`, or one of the project's own (`BATCH_SKIP_LABELS`), named in the run or not; a question open on the [panel](#panel), or a skip there; `exclude`; an open PR that closes it; a `<n>-<slug>` branch on origin (the issue's work branch), but not a batch's whose PR doesn't close it; a dependency cycle; waiting on a skipped issue.
- **`needs-info` and `ready-for-human`** issues are taken in, and triage asks the owner for what they lack.
- **A milestone's** scope is `batch-scope --milestone <number> [--exclude <issues>] --max 98`, with `--on <base>` as above: the open issues it holds at that moment, whatever their triage labels, and what they reach. It goes by the rules above, but for these:
  - A sub-issue in another milestone is left out with all under it (kind `other-milestone`), unless an issue in scope waits on it or on a parent above it. One in no milestone is taken.
  - A blocker is taken whole, whatever milestone it or its sub-issues are in.
  - Ties in the build order go by [Selection](#selection)'s ranking, over the whole scope.
  - A milestone that is closed, or gone, builds nothing. Each issue still open in a closed one is skipped (kind `milestone-closed`), which ends the run.
- A leaf builds only after each in-batch blocker merged to the integration branch, and stays out when a blocker left the batch; it may touch its blocker's files, since the two never build at once.

### Selection

With no named issues and no milestone, `batch-scope --queue [--exclude <issues>] --max <max>` (with `--on <base>` for a round on a batch PR's branch) ranks the queue in code: the open issues labeled `ready-for-agent` or `needs-triage`, by a `P1` to `P3` label where there is one (none comes after `P3`), then how many of those issues wait on it, then age. It then skips as Scope does, and also skips one labeled `needs-info` or `ready-for-human`, or with open sub-issues or an open blocker outside the queue. `queue_empty` is true when nothing eligible is left past the order.

### Leftovers

`batch-leaf leftovers <batch>` clears the builds a dead run left, keeping what they hold as [Ledger](#ledger) does, and leaves alone one used in the last hour, which may be another run's. `kept` is every unfinished branch, old ones included: the build of an issue starts from its own.

### Split

`batch-split <n> --from-issue --sum <bytes>:<crc32>` files the parts triage returned ([Triage](#triage)). Whole issue bodies run to several KB, too long for a command agent to retype as base64, so triage posts them on the issue in an Agent Split comment, and the script reads the latest one posted by the repository's owner, or the batch App when one is set up, else the login `batch-gh` runs as (on an organization's repository the owner is the organization). Each part's body ends with `<!-- batch-split of #<n> -->`, so a rerun after a part was filed but not made a sub-issue links that one instead of filing it again. `--sum` is the UTF-8 length and CRC-32 of the parts triage returned, as compact JSON: parts on the issue that differ from them exit 65, and nothing is filed. (`--b64 '<base64>' --sum ...`, `--parts-file <file>` or stdin, for the owner's use.) It lists the issue's sub-issues first and reuses one with the same title. Each other part, in order, it files as a sub-issue of `<n>` with `needs-triage` and the issue's own other labels, in the issue's milestone when it has one, its body on stdin, never on a command line; then it marks what each part's `after` names as blocking it (GitHub's issue dependencies), adding none twice. It changes nothing on the issue itself, and prints `{"created": [...]}`, every part's number.

The parts join the next round, and the issue closes once they are all closed ([Parents](#parents)).

### Integration branch

`batch-branch setup <lead> <batch> <base> --worktrees <worktrees>` does it all. It creates the integration branch, named by `BATCH_BRANCH_FORMAT` (`<lead>-batch-<batch>` by default), from the base in its own worktree, `<worktrees>/<branch>` with each `/` a `-` (the settings' `worktrees`, which the script passes), and runs `batch-wt-setup` there, which runs the project's setup command when it has one. It never pushes: the first merge does, so a batch that merges nothing leaves no branch on origin to mark its lead issue as taken. When the branch and worktree exist already (a resumed run), it reuses both. It prints `{"branch", "worktree", "head"}`.

### Capacity

`batch-capacity --wait --reserve <n> --issue <n>`, with the count of builds already running (whose worktrees may not have grown yet), waits until the disk holds one more worktree above the floor and the reserved ones, memory and load allow, and gives up after 8 minutes (exit 75, `BATCH_WAIT_S`, 480 s); the script asks again, up to seven times. Checks run one at a time. Its last line's `short` names what leaves no room (disk, memory, load). Once there is room it reads the issue again (`batch-scope --check`): one closed, or given a label that keeps it out, since the round chose it exits 3 and isn't built. When GitHub can't be read for the whole wait, it exits 1 and the issue isn't built either; the next round tries it again.

### Merge to integration

Merges run one at a time, each one command: `batch-merge <batch> <n> --into <integration branch> --b64 '<base64>' --sum <bytes>:<crc32>`, the issue's title as base64, and its sum. In the integration worktree it:

1. runs `git merge --no-ff <leaf branch> -m "GH #<n>: <title>"`. On a conflict it runs `git merge --abort` and exits 3, `conflict` true and `merged` false: [Resolve](#resolve) takes it.
2. pushes, `git push -u origin <integration branch>`.
3. once `git merge-base --is-ancestor <leaf branch> HEAD` holds, runs `batch-leaf clear <batch> <n> --into <integration branch>`, which removes the worktree and branch, or keeps what they hold that didn't merge: `cleaned`.

It prints `{"merged", "conflict", "cleaned", "why", "head"}`; a rerun after a merge (a resumed run) finds it merged.

### Ledger

After every build, one command, `batch-ledger <batch> --base <base> --into <integration branch>`. It reads the subjects as `batch-scope` does (one parser, `lib/common.py`), and prints:

- `merged`: the issues named by `GH #<n>:` subjects in `git log --first-parent --format=%s <base>..<integration branch>`, which is what merged, whatever a merge step said.
- `head`: the branch's head.
- `base_open_issues`: the issues behind `GH #<n>:` subjects in `git log --format=%s origin/main..<base>` that are still open (`batch-gh issue view <n> --json state`): a base that hasn't merged.
- `base_merged`: whether the base is already in `origin/main` (`git merge-base --is-ancestor <base> origin/main`). Only then does a round stacked on it land by itself: otherwise its PR passes and waits on the owner, whatever `base_open_issues` says, since merging it would merge the base's commits too. A base that was squash-merged never counts as in `origin/main` (main holds other commits for it), so a round stacked on one waits on the owner as well.
- `removed`: what `batch-leaf sweep <batch> --into <integration branch>` removed and left (a sweep that failed, as `sweep: <why>`). It deletes a leaf whose work all merged. Any other's is kept: uncommitted work is committed, the branch renamed `batch-<batch>/unfinished-<n>` and never pushed, and the worktree removed. One that git won't commit or remove stays. No step removes a leaf any other way, and the guard refuses a forced removal.
- `kept`: each issue and the branch its unfinished work is on.

### Nothing merged

Every build was stuck. `batch-branch remove <integration branch> <base>`: when `git rev-list <base>..<integration branch>` is empty, it removes the integration worktree (never forced) and the local branch; if it isn't, it leaves both. It prints `{"removed", "why"}`. After a merge it can't apply, because a squash leaves every commit past the base: see [Merged branch](#merged-branch).

### Jev finding

With Jev on, each finding a refuter reads is also put to Jev: `batch-jev --set finding --state-b64 '<base64>' --sum <bytes>:<crc32>`, the `finding` set with `finding` (its text, file and line) and `issue` (the issue's title). The script reads the route from its JSON ([Refute](#refute)).

### Merging main in

`batch-main --into <integration branch>`, in the integration worktree, brought to origin's tip, runs `git fetch origin`, then `git merge origin/main`, and pushes: nothing to merge or a clean merge is exit 0, `{"ok": true, "head": <the pushed sha>}`. A conflict it aborts, exit 3, naming the files, and the gater resolves it ([Merge main](#merge-main)); anything else that fails (a branch that has diverged from origin's, a push refused) is exit 1 with why, and the round stops with it.

### Sync

When origin's head moved past the reviewed one by a push no step of the run made (`batch-land` held the PR for `head-moved`, or CI ran at another head), the next review round starts with `batch-branch sync <integration branch>`. In the integration worktree it runs `git fetch origin` and fast-forwards the branch to `origin/<integration branch>`, then prints `{"ok", "head", "why"}`, `head` the full sha it is now at. It refuses anything that isn't a fast-forward, changing nothing (exit 1, `ok` false, with why): a merge in progress, uncommitted changes, a branch that diverged from origin's or has commits origin hasn't, or no worktree or origin branch. A refusal stops the round with its reason; a dead step is asked once more. The round's `batch-slices` then runs with `--at` that sha and must return exactly it as `head` ([Slices](#slices)), and every reader reads it.

### Slices

Each review round starts with `batch-slices <integration branch> --base <base>`, then ` --since <reviewed head>` in every round after the first, and ` --at <sha>` after a [Sync](#sync). It reads git in the repository the step starts in (every worktree shares its refs and objects), never a worktree's files, and changes nothing but `origin/<integration branch>`, which it fetches first (`git fetch origin +refs/heads/<branch>:refs/remotes/origin/<branch>`; a failed fetch is an error). Its relay is Sonnet's, not Haiku's: its last line names every path no directory prefix covers, tens of KB on a large branch.

- **The tip.** With `--at`, that sha, which must be `origin/<integration branch>` after the fetch; otherwise origin's tip. Every diff and log names that full sha, never `HEAD` or a branch name, so the local branch, `HEAD` and the worktrees' files don't matter. It prints it as `head`: the sha every reader of the round reads, and the reviewed head `batch-land` pins.
- **What it reads.** Round 1, the branch against the base (`git diff --numstat -M <base>...<tip>`). A later round, only what the branch gained since the head the last round reviewed, which must be an ancestor of the tip: `git log --first-parent <since>..<tip>`, each commit's own diff. A merge whose other parent is already in the base or `origin/main` (a merge of main) counts only what resolving it changed (`--remerge-diff`: a resolved conflict counts its markers' lines too), never main's own changes; any other merge (a leaf's) counts its whole diff against its first parent. A path changed by several commits counts once, its lines summed. A rename is its new path, a binary file 1 line.
- **Slicing.** Deterministic, in path order: a folder whose changes come to `--lines` (1,500) or fewer is never split, so a package or component stays together; a bigger one is split by subfolder, then by file; neighbouring pieces are merged while they stay within the limit; a single file over it is a slice of its own. Ids `s1` to `sK`. A path ending `/` names a folder when every changed path under it is in that slice and, in a later round, when `git diff <since>..<tip>` changes nothing else under it (so a reader's diff of it brings in none of main's files); otherwise the slice names files. Every changed path is in exactly one slice. A slice's `issues` are those the `GH #<n>:` subjects name, of the commits that touch its paths, from the tip back to `--since` (round 1: the base), leaving out the base and `origin/main` (main's own commits); a merge touches what its first-parent diff does.
- **Output.** Its last line, compact: `{"head", "slices": [{"id", "paths", "issues", "lines"}], "changed", "crc"}`, `changed` the number of changed paths and `crc` the `<bytes>:<crc32>` of `{"head", "slices"}` exactly as printed (the bytes `JSON.stringify` gives for them), in the form `--sum` gives a payload's, so a miscopied character of the head or of a path is caught. The workflow takes it only when `head` is a full sha (the synced one after a sync), the head and slices match `crc` as relayed, and there are no slices exactly when `changed` is 0. Anything else, exit 1 (with `{"error"}`: a failed fetch or git command, an unknown `--since` or one that isn't an ancestor of the tip, `--at` not origin's tip, a path that isn't UTF-8) or exit 2 (usage: bad arguments, a branch that isn't a batch's, a sha that isn't full) is a dead step, asked once more; a second stops the round, a draft that "could not slice the diff".
- **One read.** The workflow joins the slices' paths and issues into the one read each lens gets ([Review](#review)); the slicing itself starts no reader.
- **Nothing to read.** No slices (nothing changed: a merge of main that resolved cleanly adds nothing) starts no lens. The round is clean at `head`, which becomes the reviewed head, unless a lens reported its limit last round: then both lenses read the whole branch again ([Review](#review)).

### Gate

Once the reviewed head holds `origin/main` ([Merging main in](#merging-main-in)), `batch-gate --into <integration branch> --at <reviewed head>` gates it. The command step only relays; no agent runs the gate, and the gater starts only to repair a failure. With no arguments, `batch-gate` runs the gate in the checkout it is run in, as before: for the owner by hand.

- **The run.** It finds the branch's worktree from `git worktree list` (as `batch-main` does). Runs are keyed by branch and sha, their record and log in the state folder's `gate/<branch>/` (`/` as `_`), `<sha>.json` and `<sha>.log`, the 5 newest kept. The first call for a sha checks, or refuses, `why` naming the cause: the worktree exists (else `no-worktree`), `git status --porcelain` there is empty, ignored files allowed (else `dirty`), its HEAD is the sha, and, after a fetch, so is `origin/<branch>` (else `head-moved`). It then stops any run still going for another sha of the branch, and starts the gate detached in the worktree, in a process group of its own that outlives the call: `BATCH_PR_GATE` first when set (a failure there fails the gate, as `BATCH_PR_GATE`), then `BATCH_GATE`, both into the one log. It never pushes, commits or edits. Before a pass is recorded, the worktree's HEAD must still be the sha and its tree clean: a gate that committed or rewrote a tracked file fails, as `the gate changed the worktree`. A run whose process is gone with no result fails, as `the gate run died`.
- **The wait.** Each call waits on the run, reading its record every `BATCH_GATE_POLL_S` (15 s) for up to `BATCH_GATE_WAIT_S` (480 s, at most 540), and prints where it stands: `pending` while it runs. It runs in the foreground with a Bash timeout of 600000 ms. A call for a sha whose run finished prints the recorded result at once, and never runs it again; `--again` discards it first and runs the gate again (refused while a run goes on).
- **Output.** Its last line, compact: `{"state", "head", "failed", "why", "log", "crc"}`. `state` is `pass`, `fail`, `pending` or `refused`; `head` the sha it was given; `failed` lists, in order and each once, `BATCH_PR_GATE` when that failed, the names of the log's `<check>: fail` lines (a project's gate script can print one `<check>: pass|fail` line per check; control characters out, at most 120 characters and 20 names), and `exit <N>` when `BATCH_GATE` failed naming no check, then `the gate changed the worktree` or `the gate run died` when so; `why` is empty unless refused; `log` the run's log, empty for a refusal with no run; `crc` the `<bytes>:<crc32>` of `{"state", "head", "failed"}` exactly as printed, as [Slices](#slices) gives its own. The workflow takes it only when `head` is the reviewed head and the relayed state, head and failed match `crc`: a relay can't compute a CRC-32, so a pass it made up, a character it miscopied, or another head's line is a dead step, asked again. Exit 1 (`{"error"}`: git or the state folder unreadable, a run that couldn't start) or 2 (usage: bad arguments, a branch that isn't a branch name, a sha that isn't full, `BATCH_GATE` unset, or a gate wait or poll the settings check refuses) is a dead step too.

What the workflow does with it, asking up to eight times while it is pending (each ask waits on the same run):

- `pass`: the gate passed at the reviewed head, and the PR and CI come next. A land is pinned to that head.
- `fail`: a [Repair](#repair) by the gater, told the names and the log. `fixed`: the pushed head is reviewed, then gated, with no gate run between the push and the review. `rerun`: the same head is gated again with `--again`, and nothing is reviewed. `blocked`: the round stops with why. One failure that comes back after three rounds stops the round, counted by the gate's names, or, when the gate named none (only `exit <N>`), by the names the repair read in the log; a rerun counts as well, under one name, so a flake that keeps failing stops too.
- `pending` after eight asks: the round stops; the gate had not finished. Its run goes on, writing its log, and its result is still the branch's unless a repair of the round's refused PR pushes ([Until green](#until-green)).
- `refused`: `why` starts with its cause. `head-moved` (the worktree's HEAD or `origin/<branch>` isn't the sha) is handled like CI at another head: [Sync](#sync), then the review, then the gate at the new head; refused so a fourth time, the round stops. Any other (`no-worktree`, `dirty`, `running`: `--again` while the run goes on, `superseded`: a run for another sha replaced it) stops the round with its `why`.
- No answer the workflow takes in eight asks: the round stops; the gate step died.

### CI

`batch-ci <pr> --wait` waits on the PR's checks. It reads `batch-gh pr view <pr> --json mergeable,headRefOid,statusCheckRollup` once a minute for up to 8 minutes, classing the checks by the rule `batch-land` uses (`lib/common.sh`), and prints `{"state", "failed", "head"}`, the head as a full sha:

- `conflict` as soon as `mergeable` is `CONFLICTING`, whatever the checks say: GitHub starts no CI on such a PR.
- `fail`, with the failed checks' names, once any failed, errored, timed out, was cancelled, failed to start or needs an action (`STARTUP_FAILURE`, `ACTION_REQUIRED`).
- `pass` once at least one check passed (`SUCCESS`) and none is pending. A skipped or neutral check is no pass on its own: CI that skips a draft's real checks stays `pending`.
- `no-checks` when the wait ends with the checks settled, none passed and none failed: each one skipped or neutral, as on a draft PR whose CI skips drafts. Waiting again changes nothing, so the round stops at once and says so (a single read without `--wait` calls it `pending`).
- `pending` otherwise. The script asks again, up to twelve times. A head that isn't the reviewed one sends the branch back through [Sync](#sync) and the review, whatever the state.

Of checks that share a name (a check run's workflow and name, a status's context), only the latest counts, so a run cancelled and run again on the same head counts as its rerun; one still running makes them pending.

### Land

On by default (`land` true): a clean batch lands with no hand merge, and one with any reason to wait ends in Report for the owner. Only the command role runs `batch-land`, and the guard refuses every agent `gh pr ready` and `gh pr merge`.

**The owner check** comes first when the PR passes without a land (`land` false, or something already waits on the owner): `batch-land --owner <pr>`. It changes nothing: it reads the PR's files from GitHub and prints those `BATCH_OWNER_PATHS` matches (with `grep -Ei`, ignoring case, against each file's name and a renamed file's old name) as one JSON line: `paths`, the first 50, and `count`, all of them. Exit 0 is none, 5 some: the PR passes and waits on the owner. An answer whose paths and count disagree was cut short by its relay, and is no answer. That, exit 1 (GitHub unreadable) or 9 (a pattern `grep -E` refuses, or 3,000 files or more, the most GitHub lists) is asked again once, then leaves the PR a draft, unchecked.

With `land` true, only for a PR the script found clean, `batch-land <pr> <reviewed sha>` lands it, pinned to the reviewed head, never the live one; it runs in the foreground with a Bash timeout of 600000 ms. A PR already merged is done (exit 0 at the reviewed head). First, the gate, which reads and writes nothing: it refuses a PR that is closed, whose base isn't the repository's default branch, whose head isn't the reviewed one, or touching the owner's paths, with a pattern `grep -E` refuses, or listing 3,000 files or more (checked in that order, before the rest, so a PR on the owner's paths waits on the owner without a round of merging main or retrying first; then it reads the head once more, so the file list belongs to the reviewed sha), and one that conflicts with main or is behind it, whose checks failed or are still running, or on which no check passed (a skipped check is never a pass). A refused PR that the gate's read showed a draft with auto-merge off is left as it is, nothing written; one that wasn't is held. A read GitHub can't answer before anything is written is `pending` (retry), not a stop. With `BATCH_LAND=gh`, auto-merge already on is turned off before the ready (or the land stops). Then it labels the PR `batch-landing` (it creates the label when the repository hasn't one), marks it ready, waits `BATCH_LAND_SETTLE_S` (20 s) for checks that start only on a ready PR, and watches it every `BATCH_LAND_POLL_S`:

- `BATCH_LAND=gh` (the default): once its checks at the reviewed head are settled (none pending, none failed, at least one passed, those that started on the ready too) and GitHub calls it mergeable (`CLEAN` or `HAS_HOOKS`), it merges it itself: `gh pr merge --squash --match-head-commit <sha>`, no `--auto`, as `batch-gh`'s identity. The pin holds at the merge: GitHub refuses any other head. A refused merge is read again: a moved head is `head-moved`, a merge `merged`; a second refusal with nothing to show why stops with gh's error. It counts as merged only once GitHub says `MERGED`, so on a merge-queue branch, where the call only queues it, it waits like any other. Auto-merge the repository turns on is turned off, and coming on again stops the land: that merge wouldn't be pinned.
- `BATCH_LAND=command`: marks the PR ready and starts the project's own merge, `BATCH_LAND_CMD`, in the background (`bash -c` from the project's root, with `BATCH_LAND_PR`, `BATCH_LAND_SHA`, the reviewed head, and `BATCH_LAND_BRANCH` in its environment), for a project whose merges go through a script of its own. It watches the run until it finishes or the wait ends; GitHub's word after it says what merged: at the reviewed head, `merged`; at another (the project's merge may push a merge of main first), `merged-unreviewed`. A run still going when the wait ends is `running` (exit 12, next `wait`): not held, its label left on, and the script asks again, which skips the gate and watches the same run, up to 12 asks; still running then, the PR is held, so it can't merge. A run that finished unmerged is exit 13, held, its `next` what `BATCH_LAND_EXITS` maps its exit to (`retry`, `fix`, `merge-main`, `review` or `owner`), else `stop` (`command-failed`); its record is set aside, so the next land runs the command again. A `batch-land` stopped while it watches holds the PR and leaves the run going: the draft keeps it from merging.
- `BATCH_LAND=ready`: only marks the PR ready, for a repository whose own workflow turns on auto-merge for a ready PR. **Not pinned:** that workflow merges whatever head the PR has then; `batch-land` only watches, holds the PR when its head moves, and reports a merge at another head as `merged-unreviewed`. Auto-merge not on `BATCH_LAND_AUTO_S` (90 s) after the ready is `pending`.

It waits up to 8 minutes (`BATCH_LAND_WAIT_S`, 480 s, counted from its start), counting time GitHub can't be read; each GitHub call is cut off after `BATCH_LAND_CALL_S` (30 s). Anything short of a merge holds the PR: back into a draft, auto-merge off, read back from GitHub (auto-merge turned off once more if it is still on), so nothing pushed later merges unreviewed; so does `batch-land` being stopped (TERM, INT or HUP) once it has written anything. The hold has 50 s of its own past the wait. It reads the PR's state: one that merged meanwhile is a merge, one that was closed is `closed`. The `batch-landing` label comes off on every exit but `unheld` (exit 10): a PR still carrying it was left by a land that never finished, or that couldn't hold it.

Its last line, after anything it says (its stderr goes to stdout), is `{"merged", "next", "cause", "exit", "held", "reason", "pr", "reviewed", "head", "base"}`: `pr` and `reviewed` echo the PR and sha it was given, `head` is the last head it read, `base` the PR's base branch (each null when there is none). `merged` is true only when GitHub said `MERGED`, and null only when the PR may have been made ready and GitHub couldn't be read after. Its header lists each exit with its cause. The script takes it only when `pr` is the PR it asked about and `reviewed` the sha it gave (a relay that mistyped either, or handed back a stale line, is a dead step, never a merge), its `exit` is the exit the step relayed, and it agrees with itself: `merged` is exit 0 at the reviewed head, `merged-unreviewed` exit 11 at another full sha, both `done` with `merged` true, and any other cause neither. A verdict that disagrees (exit 8 claiming a merge) is no answer. Then it acts on `next`:

- `done`: merged. A PR merged at a head that isn't the reviewed one (cause `merged-unreviewed`, exit 11, "merged at <sha>, not the reviewed <sha>") counts as merged, but never as clean: the report's verdict names the head that merged and tells the owner to review it, and the round's record carries the warning.
- `retry`: not merged yet, or GitHub unreadable at the gate (nothing changed); asked again.
- `review`: the head moved; the worktree is brought to origin's tip ([Sync](#sync)), and what it gained is reviewed at that sha, gated and through CI before the next land.
- `merge-main`: a conflict with main, or behind it: [Merge main](#merge-main), then on.
- `fix`: a check failed (the reason names it): a [Repair](#repair), told the cause and the exit.
- `owner`: the owner's paths: the PR passes and waits on the owner.
- `wait`: `BATCH_LAND=command` only: the project's land command is still running (exit 12): asked again, which watches the same run, up to `BATCH_LAND_ASKS` (12) times; a land step that dies between two of these is asked once more before the PR is held, since a hold stops the merge under way.
- `stop`: the round stops with the reason, exit 9 unless said: closed (nothing to hold), a base that isn't the default branch (`wrong-base`), a branch that isn't a batch's integration branch (`not-batch`: `batch-land` lands only a batch's own PR, whichever PR it is named), no check that passed (`no-checks`), `blocked` (its checks passed, but GitHub calls it `BLOCKED` on two reads after the settle: likely a required review, a ruleset, or a required check that never reported), not marked ready or auto-merge that won't stay off (`not-ready`), a merge GitHub refused (`merge-refused`), a bad pattern, too many files, stopped (`killed`), a land setting it refuses (`usage`, exit 2), or a PR it couldn't hold (exit 10: don't push to it). For `wrong-base`, `no-checks`, `blocked` and `merge-refused` the reason also says what the owner can do: retarget it; have CI run on it; give GitHub what it requires (an approving review, resolved conversations, signed commits, a required check) and mark it ready; or look at the merge settings.

Each cause counts its own rounds: one that comes back after three stops the round. `merged` null (GitHub couldn't be read to say) stops it, through the merge check below.

**The merge check:** when the Land step gives no verdict the script takes (it died, or its answer isn't batch-land's line for this PR and sha), or one with `merged` null, the PR is held, `batch-land --hold <pr> <reviewed sha>`, and the hold's last line is GitHub's word on it, read after the hold: `{"pr", "held", "state", "head", "base", "reviewed"}` (a read before the hold could find it open moments before it merges). The script takes it only for this PR and sha, at the exit relayed, and agreeing with itself: held is an open draft at exit 0; `MERGED` or `CLOSED`, nothing to hold, exit 0; anything else exit 1, not held, open or unread (`state` null); a head a full sha. An answer that holds nothing, open or unread, is asked once more. A merge at the reviewed head is reported as merged, with the dead step among the reasons; a merge at any other head as merged but not at the reviewed head, never clean, and one into a base that isn't `main` says so. Open or closed, it did not land; open and not held, don't merge it. With no word the script takes, or `state` null, it is unknown and unheld: look at the PR before merging.

`batch-land --passed <pr>` labels a batch that passed but waits on the owner, and `--hold <pr> [<reviewed sha>]` makes sure one that didn't land is a draft with auto-merge off, and takes the `batch-landing` label off: it runs, given the reviewed sha, once after every land that didn't merge, whatever the land said. A PR that is no longer open has nothing to hold: `--hold` says it is merged or closed and exits 0, and given the reviewed sha, says when it merged at another head. `--hold`'s last line is the merge check's JSON, with or without the sha; of `--passed`, the script takes the PR number in the last line as the one it asked about, or the step is dead. A hold that finds the PR merged goes through the merge check's read, and a merge after a stop counts as one.

### Parents

After a merge, `batch-parents <merged issues>` closes each parent whose sub-issues are all closed, and then that parent's own; one labeled `needs-info`, `ready-for-human` or `wontfix`, or with a sub-issue still open, is left.

### Merged branch

After a merge at the reviewed head (never one at a head that wasn't reviewed), `batch-branch remove <integration branch> --merged <pr>` runs once, in the foreground with a Bash timeout of 600000 ms, since removing a large build can take minutes. It reads the PR through `batch-gh` and removes the integration worktree and the local branch only when the PR is `MERGED`, its head branch is the integration branch, and its head sha is the local branch's tip: a squash puts none of the branch's commits on main, so that is the check, and it reads nothing from origin. It never touches the branch on origin, and refuses a worktree outside the settings' `worktrees` folder or the main checkout. `git worktree remove` is never forced: ignored files (build output, an `.env` the setup copied in) go with the worktree; untracked files that aren't ignored, uncommitted changes, or a lock keep it, and that is a refusal. It prints `{"removed", "why"}` and exits 0 either way, a failed GitHub read included; a branch and worktree already gone print `{"removed": true, "why": "already removed"}`, so it is safe to run again. A refusal, or a dead step, goes into the result's `cleanup` and the round's record.

## Round records

Each finished round leaves one permanent record, `history/<batch>.json` in the state folder, whether or not telemetry is on. `batch-tally` works it out from what Claude Code keeps of the round's workflow runs, so it costs no step and no tokens; `batch-next` runs it for every finished round not kept yet. A round that went on after that, resumed or run again, is kept again once it ends, whole, and its telemetry sent again. It is what to read to see whether a change to the workflow helped. It holds words too (findings, reasons), so it is readable by its owner alone, and only its numbers go to [telemetry](#telemetry).

- **`version` and `settings`:** the plugin's commit, a digest of its files that shape a round (`workflow`: a commit that changes only what measures rounds leaves it the same) and the settings that shape one, stamped by `batch-panel round` as the round ends; a digest of the workflow script; and the run's `max`, `parallel` and `land`. Compare rounds only where `workflow`, the script's digest and the settings are alike.
- **`seconds` and `waited_on`:** the round's time, and each second of it charged to the step the round was waiting on, by `phase` and by `role`; `path` lists those steps in order. Steps overlap, so their own times don't add up to the round's; these, with `idle_s` (no step running), do. A round stopped and resumed, or run again in a later session, went in several `legs`: it counts their time, `between_runs_s` is the gap, and there is no `path`.
- **`issues`:** each one's outcome, when it was triaged, built and merged, what it was built after, and what its build waited for, in turn: a blocker, an issue it shares files with, a build slot, room on the computer. **`left`:** the issues left out, each with its reason's `kind`. **`build_parallelism`:** how many builds ran at once, on average while any did, and at most.
- **`passes` and `findings`:** each review pass, and each finding with the lenses that found it, whether the first refuter doubted it, Jev's word, and its `fate`: `refuted`, `jev-dropped`, `fixed`, `disputed` (its fixer disputed it and a refuter agreed) or `open`. They are rebuilt from the steps' answers; `findings_agree` is false when the script counted otherwise.
- **`failures`:** how often each failure came back, as the [limit](#until-green) counts them.
- **`steps`:** every step, with its role, agent id, times, effort, whether it answered, and its tokens by model, the helper agents it started included. Never a price. With any `untimed_steps` (no times) or `unread_steps` (no transcript), the round's times or tokens are short: don't compare it.
- **The files it came from:** the run file, the journal and every transcript, in `history/raw/<batch>.tar.gz`, since Claude Code deletes its own after 30 days (`cleanupPeriodDays`). They hold code and command output: they are never sent anywhere. They take up to about 30 MB a round, and nothing deletes them: remove old ones by hand.

The run file is Claude Code's own and undocumented. Without it, or with one of another shape, times come from the transcripts, and what only the workflow's result says is left out.

**Escalations.** What a round put to the owner outlives it: they answer, and merge the PR it left them, hours or days later. So each round has a second file, `history/escalations/<batch>.json`, which `batch-next` brings up to date, through `batch-tally`, until all of it has ended.

- **`escalations`:** each question, task, issue with nothing to build or stuck twice, each PR left to the owner, and each round that stopped with none. `topics` says why it went to them, in fixed words: the owner topics Jev's route gave, `decider` (Jev saw none, the Decider sent it), `no-jev`, `decider-died`, `decider-unanswered`, `task`, `nothing-to-build`, `stuck`, and a PR's `owner-paths`, `stacked`, `question` (one the review raised had no answer yet), `land-off` or `problem`. With them: Jev's `scores`, the `choice` (`recommended`, `option` for another one, `own` for the owner's own words, `done` for a task, `unknown` when no option could be matched to the recommendation), whether they added a note or changed it later, when it was asked and when it ended, and whether the answer came in time for its round (`joined`). A PR ends when GitHub says it merged or closed.
- **`decisions`:** each open choice triage found, and what the Decider did with it. The `settled` ones are those made without the owner, with the answer, its sources and the scores; `setting` on one that a setting let settle, as the project sets it (`BATCH_SETTLE_TOPICS=product_direction`), its `topics` then the one it settled on; and `differs` (when, and the note) on one the owner marked on the panel as one they'd have made differently.
- **`defects`:** what came back of the round within 14 days of its merge, whoever merged it, read from GitHub: one call a round, once a day at most, five rounds at a time. `found` has each merged issue once, whatever came back of it, and the round's PR once, with its `kind`: `reopened`, even if closed again since; `reverted`, by a merged PR that says `Reverts #<PR>` or a commit on the branch that says `This reverts commit <its merge>`; `named`, when a new bug issue (`by`) gives it as its cause; or `unfixed`, when one says the fault is still there after it. A bug issue has a label with the word bug or regression in it, or the type Bug, and gives a cause in so many words: `caused by #12`, `since #12`, `regression from #12`, `introduced in #12`, `broken by #12`, `cause: #12`. It says a fix didn't work likewise: `still happens after #12`, `persists after #12`, `not fixed by #12`, `#12 didn't fix`. An issue that only mentions it isn't counted, and either put any other way is missed. What happens after a later round merged the issue again is that round's. Once `read_at` has reached `until`, nothing is added.
- **Where it comes from:** the panel logs each asking, answer, skip, withdrawal and mark in the state folder's `escalations.jsonl`, since its own state keeps only the latest; why, and Jev's word, come from the steps' answers. Questions asked before there was a log are read from the panel's state.

**Past rounds.** `batch-tally --import`, run once from the project's checkout, keeps every past round whose files still exist, marked `imported`, those of earlier versions of the workflow included. It sends nothing and changes no record already kept. A run that may still be going is left: run it again later. `--panel <file>` reads the questions in another `panel.json` too, such as the one an earlier copy of the workflow kept in its own state folder.

**The bucket.** With `BATCH_S3_URL` and `BATCH_S3_BUCKET` set, `batch-next` copies both files of each round to the project's S3 bucket (`batch-bucket --push`) when they are new or have changed, under `<prefix>/<project>/<batch>/<run>/`, where `<run>` is the round's first workflow run: two computers can give two rounds one batch id. The transcripts never go. A copy that fails is a warning, and waits for the next round. `batch-bucket --pull` brings down the rounds other computers ran, to `history/bucket/<batch>/<run>/`, apart from this computer's own: `batch-tally` neither updates them nor sends their telemetry. Both are the owner's session's, never a step's.

## Retro

The owner starts one with `/batch:retro`; `batch-next` says in a line when five rounds have ended on this computer since the last. `batch-retro` works out every figure from the [round records](#round-records), those of the project's bucket included, with or without a collector; the agent judges them and proposes. It applies nothing the owner hasn't approved.

- **What is compared.** Only rounds of one workflow version and the same settings, the newest round's (`current`); the others are listed apart (`others`), with what they spent by role and model, never averaged in. A model isn't part of the version: `models` says which each role ran on, and `models_differ` names the roles whose changed between the baseline and the later rounds. Imported rounds are left out, and any whose record is short (`untimed_steps`, `unread_steps`) or whose findings were counted two ways; `left_out` says how many of each.
- **What counts as merged.** A round whose PR reached the default branch, whether the workflow landed it or the owner merged it. An issue's tokens are the round's, with those of rounds that merged nothing, shared by the issues that did: the review, the gate and a failed round are part of the cost. A round whose PR still waits is left out of that figure until it merges or closes.
- **The baseline** is the rounds up to the fifth that merged something. Before that there is nothing to conclude, and nothing is proposed: `batch-retro --done` refuses it. The rounds after it are compared with it, and five of those have to merge something before the difference means much.
- **Proposals:** three at most, each with its evidence, the exact change, the gain expected, and the figure that would show it worked. `batch-retro --done` keeps them in the state folder's `retros.json`, with the owner's word on each and the figure as it was, so the next retro can say whether an approved one worked, by the rounds that ended since, and doesn't repeat a declined one.
- **Where an approved one goes:** a project setting in that project's `.claude/batch.env`; `max`, `parallel` or `land` in the arguments the owner starts the next run with; a change to the plugin in an issue on its repository, which is public, with figures only, naming no project and quoting no question, finding or answer.
- **What may be settled without the owner.** A retro may propose it for product behavior (`product_direction`) or a change to a recorded architecture decision (`adr_change`), one topic at a time, when at least ten questions went to the owner for that topic alone and nine in ten were answered as recommended, with no note and no change of mind. Never for a policy on data or privacy, a change to stored data, spending or terms, or the workflow's own guardrails; nor does a retro propose to change those (`BATCH_OWNER_PATHS`, `BATCH_GATE`, `BATCH_PR_GATE`, `BATCH_PREFLIGHT`, `BATCH_BUILDER_DENY`, `BATCH_SKIP_LABELS`). An approved `product_direction` goes in the project's settings, as `BATCH_SETTLE_TOPICS=product_direction` ([Decider](#decider)), and does nothing without Jev; where it is set already, it isn't proposed again. Propose turning the setting on as `settle`, which `batch-retro --done` refuses without that evidence; turning it off again is an ordinary `setting`. `batch-retro` doesn't catch a proposal that turns it on put as another kind: there, only the owner's approval stands between it and the setting. No setting does this for `adr_change` yet, so an approved one becomes an issue on the plugin.
- **Quality beside speed.** `escaped_defects` counts what came back of the merged rounds, by kind, and says how many of them are still inside their 14 days (`still_watched_rounds`) or were never read (`unread_rounds`). The figure, `escaped_per_issue`, is of the rounds whose 14 days are over alone, since a new round always looks clean. With none yet, a faster round isn't shown to be a better one.
- **Asked too little.** `settled_differs` and `differs_share` say how many of the decisions settled without the owner they marked as ones they'd have made differently. Marking is optional, so it is at least that many. `settled_by` counts apart those `BATCH_SETTLE_TOPICS` let settle (`setting`) and the rest (`decider`). The setting shapes a round, so rounds with it and without it are two groups: whether it asks the owner too little shows in `differs_share`, and what it saves them in `escalations_per_issue`, each beside the same figure in `others`.

## Telemetry

After each round `batch-tally` sends three kinds of `batch` record, and others as each escalation ends, the owner marks a settled decision or a defect comes back, worked out from the [round's record](#round-records), once each. Cost isn't in them: Claude Code's own telemetry has each request's cost under its agent id. Never issue text, a finding, a reason or a decision's words, nor a file's name: only numbers, ids, kinds and outcomes. A round that ended over a week ago, or that was imported, isn't sent.

- **`batch_issue`**, one per issue: batch, issue, outcome (`merged`, `stuck` or `left`, with `left_kind`), the agent ids of each of its steps by role, steps, tokens by kind, models, when it was triaged, built and merged, and how long its build waited for what (`wait_blocker_s`, `wait_shared_files_s`, `wait_slot_s`, `wait_capacity_s`).
- **`batch_usage`**, one per role and model: steps, their seconds added up (`step_s`), and the four token counts.
- **`batch_run`**, one per batch: issues, PR, outcome, merged and stuck counts, whether it escalated, reasons, steps and dead steps, tokens, seconds, the seconds charged to each phase and role (`phase_s`, `role_s`, `idle_s`), build parallelism, issues left out by kind, what it asked of the owner by kind, what the Decider did with its open choices, review passes, findings by fate, failures by kind, the seconds from the last review to the merge, or to the round's end when the owner is left to merge, by what they went to (`merge_s`: gate, CI, landing, other), whether this computer's round before it ran another workflow version (`new_workflow`), the settings that shape a round, agent ids.

- **`batch_escalation`**, one per [escalation](#round-records), when it has ended (a skipped one that is answered after all, again, so the latest counts): its number in the log, kind (`asked_kind`), topics, issue or PR, outcome, choice, `wait_s`, the times, and Jev's scores. A change of mind after that isn't sent.
- **`batch_differs`**, one per round each time the owner's marks on its settled decisions change, so the latest counts: how many were `settled`, how many they'd have made differently (`differs`), and those issues' numbers. Never the note.
- **`batch_defect`**, one per escaped defect: its kind (`defect`), the issue or the PR, the bug issue or PR that says so (`by`), when the round merged, and how long after (`after_s`).

All carry `ended_at`, the round's or the escalation's end (the record's own time is when it was sent), and `plugin`, `workflow` and `script`, the version that ran.

- **The project tag.** Every record carries `project` (`BATCH_PROJECT`, by default the main checkout's folder name), as a resource label and an attribute, so one board shows every project's batches apart. The service is `batch-telemetry`.
- **`batch_step`** and **`batch_capacity`** come from the role agents' hooks ([Board](#board)): a step's card (batch, phase, label, issue, column, card, status, model, effort, turns, tokens, elapsed time, agent id and type) and the host's room for builds.
- **The spool.** Each record is appended to the state folder's `telemetry/spool.jsonl` first, then every unsent line is posted to `BATCH_OTLP_URL` with a 3-second timeout; a failed post leaves it for the next, so an unreachable collector breaks nothing: records wait. With no `BATCH_OTLP_URL`, nothing is recorded or spooled. `batch-telemetry flush` sends the backlog.
- **Trends:** `lib/dashboard-trends.json` is a Grafana dashboard of these records across rounds: round time by what it waited on, merge time, issues, build parallelism, tokens, cost, review passes, findings, escalations, and averages by workflow version. It reads `batch_run`, `batch_usage` and `batch_escalation`, and `batch_step` for cost. It shows what the collector holds; the [round records](#round-records) are the truth, and a [retro](#retro) reads those.
- **Joining Claude Code's own events:** sessions that export OpenTelemetry put `agent_id` on each `api_request` event, so a Loki query over `agent_ids` gives an issue's, a batch's or a PR's cost.

## Board

With telemetry on, the Grafana dashboard `lib/dashboard.json` (uid `batch-board`) shows a running batch as a task board, refreshed every 10 s: a column per phase (Select, Triage, Build, Merge, Review, Fix, Gate, Ship), and a card per issue, or per batch-wide step (`refute`, `spec`, `gate`, `pr`), in the column of its latest step. Pick the project in the **Project** box (a regex: one project's name, or `.+` for all) and one batch in the **Batch** box. Cards of different projects or batches never merge.

- A card reads `● opus·med · t41 · 412k · 12m` while its step runs and `✓` once it stops: the model and effort, turns (API messages), tokens other than cache reads, and time since its first tool call. `runs` counts the agents behind it.
- The feed is the role agents' hooks, never Claude: the plugin's `hooks/batch-step.sh` reads the `[batch-step ...]` tag the workflow puts on each prompt, and the agent's own transcript, and sends a `batch_step` record at the step's first tool call, every 30 s after (`BATCH_TICK_S`) and when it stops.
- **Room for builds**, the row above the columns: how many builds may run at once now, those running, whether another may start, what holds it (`parallel`, disk, memory or load), and each figure beside its floor or cap. The same hook sends it (`batch_capacity`), one at most every 30 s across all agents.
- A step queued behind the capacity limit has no card until it starts: `/workflows` shows the queue. A card left at `●` past a few minutes with no newer record is a step that stalled or died.
- **Applying it:** import `lib/dashboard.json` into a Grafana whose `loki` data source holds the collector's logs (Dashboards, New, Import).

## Stopping and resuming

To stop after the round, use the panel's Pause. To stop at once, stop it from `/workflows`. To resume a stopped or failed run in the same session, open it in `/workflows` and press `p` (Claude Code 2.1.345 or later), or, when `p` isn't offered, relaunch the same script with `resumeFromRunId` and the same `args`. Either way, finished agents return their saved results, so merged issues aren't built again. A step that reruns finds its state on disk: the integration branch is reused, a leftover leaf branch is removed and rebuilt, and the Ledger reads what merged from the branch. In another session, start the run again with the same issues: the panel keeps its answers.

**A round that ended before the owner answered** its review's question goes on once they have: its saved steps would give the same silence again, so they must be read again. In the session that ran it (`claude --resume <session>` brings it back), copy the run's script, which the Workflow tool's answer names, raise `ANSWERS_AGAIN` by one in the copy, and start the Workflow tool with the copy's `scriptPath`, `resumeFromRunId` and the same `args`. Every step up to the panel's read replays, and the rest runs: the fix, its review, the gate, the PR and CI.

A run begun before a plugin update that changes prompts can't be resumed: its steps no longer replay. Finish or close its PR and start again. Whether a fresh run given the old round's id (`{"batch": "<id>"}`) carries on a round that already opened its PR is untested.

## After the run

- **A PR the owner merged:** `batch-parents <merged issues>` ([Parents](#parents)), which a run that landed has already done.
- **Any merged PR:** a run that landed it at the reviewed head removed the integration worktree and local branch already ([Merged branch](#merged-branch)). When the round's `cleanup` says they stay, or the owner merged the PR, run `batch-branch remove <integration branch> --merged <pr>` from the main checkout. If it refuses, deal with what it names (untracked files, a lock), or remove them by hand: `git worktree remove <worktrees>/<its worktree>` (`batch-settings` prints `worktrees`) and `git branch -D <integration branch>`. GitHub deletes the branch on origin only when the repository has *Automatically delete head branches* on (off by default); otherwise it stays, which is harmless (a batch branch with a PR doesn't mark its lead issue as taken), and the owner may delete it.
- **A PR the owner closes instead:** remove the worktree and branch the same way, and delete the branch on origin: while it's there, later runs skip the lead issue as taken.
- **Unfinished work:** a `batch-<batch>/unfinished-<n>` branch stays until the owner deletes it. The next build of its issue starts from it; once the issue is closed, the panel offers to delete it.
