# batch

A Claude Code workflow that works through a set of GitHub issues in rounds. Each round:

1. triages issues until it has 10 to build, 24 at most, putting the questions only the owner can answer on a local panel;
2. builds each issue test-first in its own worktree, blockers first, and merges it into an integration branch;
3. once every issue has merged, reviews the whole branch through two lenses (spec and standards), each reading all of it, verifies each finding, and fixes what holds;
4. runs the project's gate, opens one draft PR, and fixes CI until it is green;
5. lands a clean batch, or leaves the PR as a draft and reports why.

Issues the owner answers while the round builds join it, and what waits on them can follow. An issue too large for one build is split into sub-issues.

```
/plugin install batch@claude-kit
/batch:batch 48 50        # named issues, with their sub-issues and blockers
/batch:batch milestone 3  # a GitHub milestone's open issues, with theirs: the number in its URL
/batch:batch              # the queue: open issues labeled ready-for-agent or needs-triage
```

A milestone is read again before each round, so you can add or take out issues while the run goes on, and close it to stop the run after the round under way. A sub-issue you put in another milestone is left for that one, unless something in this run waits on it. The run never closes the milestone itself.

The workflow's rules live in its runbook, [`reference/batch-workflow.md`](reference/batch-workflow.md). The agents that judge or write read their section with `batch-runbook '<section>'`; the command role reads none, its rules being in its own definition.

## What it needs

- **A GitHub repository** whose default branch is `main`. GitHub's sub-issues and issue dependencies give the build order. The triage labels are `needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human` and `wontfix`.
- **Tools on this computer:** `git`, `gh` (signed in), `jq`, `python3`, `curl`, and whatever the project's gate runs.
- **A settings file,** `.claude/batch.env`, in the project, with at least `BATCH_GATE`: see [Settings](#settings).
- **Disk** for a few worktrees at once, each the size of a built checkout.
- **Claude Code 2.1.305 or later.** Before that, a resumed run could run finished steps again. Resuming with `p` in `/workflows` needs 2.1.345.
- **A long session.** The owner's session runs the rounds and must stay open.

The panel is a page on `127.0.0.1` that only this computer reaches, unless you [open it to your other devices](#optional-parts). It takes answers only from its own page. It also lists what the batch settled without you, where you can mark a decision you'd have made differently; you never have to.

## What it ships

- **The workflow,** `workflows/batch.js`, run as `/batch:batch`.
- **The retro,** `skills/retro/`, run as `/batch:retro`: it reads the past rounds and proposes changes ([Retro](#retro)). Only you can start it.
- **Five role agents,** each limited to the tools its steps need:
  - `batch:batch-reader` reads and judges: triage, the Decider, review and refuting;
  - `batch:batch-builder` edits: builds, resolves merge conflicts and fixes findings;
  - `batch:batch-gater` resolves a conflict with `main`, and repairs a failure of the gate, CI, the PR or a land;
  - `batch:batch-runner` writes the PR (the verdict on it is `batch-panel round`'s, worded by the script);
  - `batch:batch-command` (haiku, Bash only) runs each step that is only a command, such as `batch-slices`, which reads what the review covers, or `batch-gate`, which runs the gate, and relays what it printed.
- **Three hooks:**
  - `hooks/batch-guard.sh` refuses a role the commands its steps never run, such as a reader's commit or a builder's PR, and lets the command role run nothing but one plain `batch-*` command. Every role is refused a merge or a ready, a push to the default branch, a PR's base changed, a write into a `.claude` folder or the settings, the App's token, and the panel's server, by Bash or WebFetch.
  - `hooks/batch-files.sh` refuses the Edit and Write tools a `.claude` folder (but a build worktree's own), the settings file and the state folder.
  - `hooks/batch-step.sh` feeds the panel's live view, and telemetry when it is on.

  They act only inside the five agents, and inside any other subagent of a session while one of the five is running in it (such as one a builder starts), which the two guards hold to the rules every role keeps. The owner's own thread, and every session running no batch step, pass at once. See [Safety](#safety) for what the guards can and can't stop.
- **Commands on the Bash `PATH`:**
  - running the round: `batch-id`, `batch-settings`, `batch-scope`, `batch-split`, `batch-leaf`, `batch-branch`, `batch-capacity`, `batch-wt-setup`, `batch-merge`, `batch-ledger`, `batch-slices`, `batch-main`, `batch-gate`, `batch-ci`, `batch-pr`, `batch-land`, `batch-parents` and `batch-next`;
  - the owner's view: `batch-panel`, `batch-retro` and `batch-runbook`;
  - GitHub and the optional parts: `batch-gh`, `batch-app`, `batch-bucket`, `batch-jev`, `batch-record`, `batch-tally` and `batch-telemetry`.

## Safety

The real protection against a wrong merge is GitHub's, and the owner sets it up:

- **A ruleset or branch protection on the default branch:** a PR required, the project's CI checks required, and no bypass for any identity the agents use: the batch App, and the owner's own login, whose `gh` and `git push` credentials the agents run with. An owner who can bypass the rules lets every agent bypass them too.
- **Agent credentials that can't merge or push to the default branch** without that PR: with the ruleset above and no bypass, neither the App nor the owner's `git push` credentials can.

The plugin's own checks are a second line behind that:

- **`batch-land`** merges only a PR it has checked: at the reviewed head, on the default branch, its checks passed, none of the owner's paths. With `BATCH_LAND=gh` it merges at the reviewed head or not at all. `BATCH_LAND=ready` is **not pinned**: the repository's own auto-merge merges whatever head the PR has, and `batch-land` only watches.
- **The guards** (`batch-guard.sh`, `batch-files.sh`) read a command's text, a fetch's URL and a file's path. They catch an honest mistake, or a steered step's plain attempt: `gh pr merge`, a push to `main`, an edit of `.claude/batch.env`. They don't stop a determined agent, which can write a script and run it, or build a command they can't read.
- **What neither stops.** A ruleset stops a merge with no PR or with CI not green; it doesn't stop an agent merging a batch's own PR early, once CI is green and before its review is done. Require a review the agents can't give if that matters to you. With no App set, every agent has your own `gh` login and all it may do. With one, `batch-guard.sh` refuses a command that names the App's cached token, but a search over the state folder that doesn't name it (`grep -r`) prints it. The token lasts an hour at most.
- **The `batch-landing` label** is on a PR while `batch-land` may have made it ready. A PR still carrying it was left by a land that never finished. A run lists those at its start; look at each before anything else.
- **Merge queues aren't supported.** On a default branch that requires one, the merge call only queues the PR, and `batch-land` can't take a queued PR back out.

To keep the App's secrets from Claude's file tools, add deny rules of your own to `~/.claude/settings.json`, with your paths in place of these:

```json
{
  "permissions": {
    "deny": [
      "Read(~/.local/state/batch/**/app-token.json)",
      "Read(~/<the file BATCH_APP_ENV names>)",
      "Read(~/<the file BATCH_APP_KEY_FILE names>)"
    ]
  }
}
```

A path that isn't under your home folder starts with two slashes: `Read(//<path>)`. The rules hold in your own sessions too. They cover Read, Edit and Write, Grep, and the Bash commands Claude Code recognizes, such as `cat`; not `grep -r` from a folder above, or a script that opens the file. `batch-gh` still reads the files itself, unless you run Claude Code's sandbox: it applies `Read` rules to every sandboxed command, `batch-gh` included.

## Settings

Put them in `.claude/batch.env` at the project's root, one `KEY=value` a line; `~` and `$HOME` are expanded. Only `BATCH_` keys are read: a line for any other name (`PATH`, `GH_TOKEN`, …) is skipped, never exported. One rule holds for each, in the shell and in Python alike: an environment variable of the same name wins when it is set and not empty; otherwise the file's first line for it, when not empty; otherwise its default. An empty value means the default, never "off", with one exception: `BATCH_OTLP_URL` set and empty in the environment turns telemetry off. Every script reads the main checkout's file, so the worktrees see the same settings. The file holds no secret, and can be committed. The role agents may not set a batch setting inline on a command (`BATCH_X=… cmd`, `env`, `export`), nor write the file: the guards refuse both.

`batch-settings --check` checks them without changing anything: the gate is set, `BATCH_OWNER_PATHS` is a pattern `grep -E` accepts, the panel's port is a port, its second address, when set, is one and has somebody who may use it, and, with `BATCH_JEV=1`, Jev answers. It prints one line a problem and exits 1 when there is any. Run it after changing the file.

```
# .claude/batch.env
BATCH_GATE=make check
BATCH_PANEL_PORT=8790
```

| Setting | Default | |
|---|---|---|
| `BATCH_GATE` | none: required | The command the project's CI runs, run from the checkout's root. `batch-gate` runs it in the integration worktree, at the reviewed head with `main` merged in, once for each head (again only when a repair calls a failure a flake). It can print one `<check>: pass\|fail` line per check, which name its failures. |
| `BATCH_PR_GATE` | none | For a project whose own hooks check a PR before `gh pr create` lets it open: a command that runs those checks. `batch-gate` runs it before `BATCH_GATE`, both logged, and either failing fails the gate, so a refusal is fixed before the PR step. A failure of this one ends the run, `BATCH_GATE` not started: what that would have found shows at the next gate. A PR still refused is repaired, reviewed and gated again, and the round stops when one comes back after three repairs. In a round that had already stopped, a refused PR gets one repair and one more try, with no review or gate, and the draft says so. |
| `BATCH_PREFLIGHT` | none | A command that must succeed before a run starts, such as a check that another system working the same issues is stopped. Run once by the first step, from the checkout's root, as `bash -c`; a failure (its exit and last line) ends the run before it claims anything. |
| `BATCH_PREFLIGHT_S` | `120` | How long, in seconds, the preflight may run before it is cut off and counted as failed: 1 to 300. |
| `BATCH_PR_TITLE` | none: one imperative sentence the PR step writes | The batch PR's title, from a template: `{batch}` the batch id, `{issues}` the merged issues as `#1, #2`, such as `Batch {batch}: GH {issues}`. At most 120 printable characters, with no quote, backquote, `$`, `\`, `;`, `&`, `|`, `<` or `>`. The PR step is given it exactly, and `batch-pr check` reads it back. |
| `BATCH_OWNER_PATHS` | `^((.*/)?\.claude(/\|$)\|\.github(/\|$)\|(.*/)?\.mcp\.json$\|(.*/)?(CLAUDE\|CLAUDE\.local\|AGENTS)\.md$\|(docs/)?CODEOWNERS$)`: a `.claude` folder at any depth, `.github`, `.mcp.json`, `CLAUDE.md`, `CLAUDE.local.md` and `AGENTS.md` at any depth, and `CODEOWNERS` | An extended regex in `grep -E`'s dialect (POSIX ERE: no `\d`, `(?:…)` or lookaround), matched by `grep -Ei`, **ignoring case** (a case-folding filesystem checks `.Claude/` out as `.claude/`), against repository paths, one a line: each changed file's name, and a renamed file's old name. A folder's pattern should match its bare name too (`\.claude(/\|$)`, not `\.claude/`): a PR can add a symlink named `.claude`, which lists as that one path. `batch-land` alone applies it, to the PR's files on GitHub: `batch-land --owner <pr>` before a PR passes without a land, and `batch-land` itself, first of all it checks, when it lands. A batch touching one passes, is labeled `batch-passed`, and waits for the owner to merge it: a draft, or ready with `BATCH_PASSED_READY=1`. A pattern `grep -E` refuses stops a round at its settings, and holds every PR. |
| `BATCH_LAND` | `gh` | How a clean batch lands; anything but `gh`, `ready` or `command` stops a round at its settings. `command` marks the PR ready and runs `BATCH_LAND_CMD`, the project's own merge, in the background, watching it across as many Land calls as it takes (up to 12), then reads GitHub to say what merged. `gh` marks the PR ready, waits for its checks at the reviewed head to settle and pass and for GitHub to call it mergeable, then squash-merges it itself with `gh pr merge --match-head-commit <sha>`: pinned at the merge, so GitHub refuses any other head. `ready` only marks it ready, for a repository whose own workflow turns on auto-merge for a ready PR; that merge is not pinned to the reviewed head (batch-land only watches it, and holds the PR when its head moves). Either way, from just before the ready until it exits, the PR carries the label `batch-landing`, which `batch-land` creates if the repository hasn't one: a PR still carrying it was left by a land that never finished. |
| `BATCH_LAND_CMD` | none: required with `BATCH_LAND=command` | The project's own merge of a batch PR, run as `bash -c` from the checkout's root, with `BATCH_LAND_PR`, `BATCH_LAND_SHA` (the reviewed head) and `BATCH_LAND_BRANCH` in its environment. It must merge only through GitHub, and only at a head the project checked: `batch-land` reads GitHub after it, and a merge at a head that wasn't reviewed is reported as such. Its output goes to a log under the state folder. |
| `BATCH_LAND_EXITS` | none | With `BATCH_LAND=command`: what the workflow does after the command exits N without a merge, as `N=next` words, such as `6=merge-main 8=fix 15=retry`: `retry`, `fix` (a repair), `merge-main`, `review` or `owner`. An exit it doesn't name stops the round. |
| `BATCH_LAND_ASKS` | `12` | With `BATCH_LAND=command`: how many Land calls watch a land command still running (each up to `BATCH_LAND_WAIT_S`) before the PR is held, from 1 to 99. Raise it for a project whose merge waits on its CI longer than about an hour and a half. |
| `BATCH_LAND_SETTLE_S` | `20` | How long, in seconds, `batch-land` waits after marking a PR ready before it looks, so checks that start only on a ready PR show up before it merges. Shorter than `BATCH_LAND_WAIT_S`. |
| `BATCH_LAND_AUTO_S` | `90` | With `BATCH_LAND=ready`: how long, in seconds, after the ready the repository has to turn auto-merge on before `batch-land` holds the PR and the workflow asks again. |
| `BATCH_LAND_CALL_S` | `30` | The longest, in seconds, one GitHub call of `batch-land`'s may take before it is cut off (the PR's file list, three times that): 1 to 60. |
| `BATCH_PANEL_PORT` | `8790` | The panel's port on `127.0.0.1`. Give each project its own. |
| `BATCH_PANEL_OPEN` | `1` | `0` prints the panel's address instead of opening it in the browser. `url` opens `BATCH_PANEL_URL` instead of the local address, for a browser on another computer, such as when you work over SSH. It opens the local one while `BATCH_PANEL_URL` isn't set or can't be used. |
| `BATCH_PANEL_URL` | none | A second address for the panel, for your other devices: `https://<machine>.<tailnet>.ts.net:<port>`, a full host name with no path, the port left out for 443. It works only with `BATCH_PANEL_USERS`, and only once Tailscale Serve is on: see [Optional parts](#optional-parts). It can name something private, so never in a `batch.env` you commit: the same part says where it goes. |
| `BATCH_PANEL_USERS` | none | Your own Tailscale logins, the ones that may use the panel at `BATCH_PANEL_URL`, such as `you@example.com`, apart by commas, each as Tailscale shows it. With the address set and nobody here, the panel refuses that address, and a round stops at its settings. It goes where `BATCH_PANEL_URL` does. |
| `BATCH_BRANCH_FORMAT` | `{lead}-batch-{batch}` | The integration branch's name: `{lead}` the lead issue's number, `{batch}` the batch id, once each; letters, digits, `.`, `_`, `-` and `/`. For a repository whose ruleset lets agents push only some names, such as `issue-{lead}/batch-{batch}`. Never `batch-…`: the build branches are `batch-<id>/leaf-<n>`. |
| `BATCH_ISSUE_BRANCH` | `{n}-` | How an issue's own branch name starts, `{n}` its number: a branch on origin that starts so marks the issue taken, and a run skips it, unless it is empty and old (`BATCH_EMPTY_BRANCH_H`). A batch's branch with no PR marks its lead issue so too. |
| `BATCH_EMPTY_BRANCH_H` | `24` | How many hours after the last push to it a branch with no commit of its own, and no open PR from it, still marks its issue taken (1 to 9999). An older one is ignored, and the round's result names it (`ignored_branches`) for you to delete. The time comes from GitHub's list of the repository's activity, which takes read access to contents; when it can't be read, the branch counts. |
| `BATCH_GENERATED` | none | Generated paths, such as `^openapi/.*\.json$`: an extended regex in `grep -E`'s dialect, matched ignoring case, against repository paths. Issues that share only such a path (or a lockfile) build side by side rather than one after the other, and a merge conflict in one is resolved by regenerating it from both sides' sources. A pattern `grep -E` refuses stops a round at its settings. |
| `BATCH_SHARED_OK` | none | Paths that don't make one build wait for another, such as `\.md$`: a pattern like `BATCH_GENERATED`'s, for documents many issues touch, not for code. Issues that share only such a path build side by side too, but a merge conflict in one is resolved by hand, as any other file's is. Two builders can then change the same rule without seeing each other's edit, so the whole-branch review reads those files for rules that contradict each other. |
| `BATCH_MIGRATIONS` | `1` | The most issues with a migration (a change to the shape of data the project already stores) one round takes, a whole number above 0; any other value stops a round at its settings. Raise it for a project whose issues mostly add tables. They build one after the other, each from a branch that holds the ones before and numbered from what is there, so they add to the round's time; issues with none build beside them. When `main` gains a migration that clashes with one of the round's, the round renumbers its own before it gates. One that `main` gains later, between that and the merge, goes unseen unless the default branch requires a PR to be up to date with it. |
| `BATCH_WORKTREES` | `<checkout>/../<project>-worktrees` | Where the integration and build worktrees go. |
| `BATCH_WT_SETUP` | none | A command `batch-wt-setup` runs in each new worktree, such as `npm ci`. |
| `BATCH_WT_FREE` | none | A command that deletes a worktree's build output, such as `make clean`. A round that ends with its PR open runs it once, as `bash -c` from the root of its own integration worktree, after its last step; a merged round removes the whole worktree instead. It must delete only what git ignores and a build makes again: `BATCH_WT_SETUP` isn't run there a second time. A later repair on that branch starts with a cold build. It is cut off after 540 s; a failure is a note in the round's `cleanup`, and changes nothing else. |
| `BATCH_WORKTREE_GB` | `10` | A built worktree's size, for the capacity check. |
| `BATCH_MIN_FREE_GB`, `BATCH_MIN_MEM_GB`, `BATCH_MAX_LOAD` | `20`, `4`, ¾ of the CPUs | Disk kept free past every worktree, memory a build needs, and the load a new build starts under. |
| `BATCH_BUILDER_DENY` | none | An extended regex over Bash commands the builder may not run, such as the whole test suite (`cargo test --workspace`). The full suite is the Gate step's. |
| `BATCH_PROJECT` | the main checkout's folder name | The state folder's name, `~/.local/state/batch/<project>/`, and the telemetry's project tag. |
| `BATCH_SKIP_LABELS` | none | More labels that keep an issue out of every run, comma-separated, beside `wontfix` and `batch`: for one, a label that holds work until the owner releases it. An issue that has one is never built, named in the run or not, and what waits on it waits. Read when a round chooses its issues, and again just before each build. Case is ignored. |
| `BATCH_SETTLE_TOPICS` | none | What the Decider may settle without you although the topic is yours. Its one value is `product_direction`: what users see or can do that no doc or ADR settles. With it, the Decider settles such a decision with its recommendation when it is confident of it and nothing else in it is yours, by Jev's answer and by its own reading; a second topic, or any doubt about one, still goes to you. It needs `BATCH_JEV=1`: without Jev nothing settles. Each decision it settles is on the panel, where you can mark one you'd have made differently, and in the PR's DECISIONS, both naming the setting as the reason. Any other value stops a round at its settings. |
| `BATCH_PASSED_LABEL` | `batch-passed` | The label on a PR that passed but waits on the owner. |
| `BATCH_PASSED_READY` | `0` | `1`: a PR that passed but waits on the owner is marked ready too, with auto-merge off, for a project whose owner reviews ready PRs; it still carries `BATCH_PASSED_LABEL`, and nothing merges it but the owner. Not with `BATCH_LAND=ready`, whose auto-merge would take it: that stops a round at its settings. |
| `BATCH_CI_WAIT_S`, `BATCH_LAND_WAIT_S`, `BATCH_WAIT_S` | `480`, `480`, `480` | How long one `batch-ci --wait`, `batch-land` and `batch-capacity --wait` wait, in seconds, before the workflow asks again. Each runs inside one Bash call, which the workflow ends at 600 s: the wait plus one poll must stay well under that. The defaults leave at least 30 s. `batch-land`'s wait counts from its start, and `BATCH_LAND_WAIT_S` plus `BATCH_LAND_SETTLE_S` may be at most 540, leaving 60 s for the hold: more stops a round at its settings. |
| `BATCH_CI_POLL_S`, `BATCH_LAND_POLL_S`, `BATCH_POLL_S` | `60`, `15`, `30` | How often, in seconds, those three look again. `batch-land`'s waits are whole seconds above 0. |
| `BATCH_ANSWER_WAIT_S` | `480` | How long one `batch-panel answered --wait` call waits for the owner's answer to a question the review raised, in seconds, before the workflow asks again (12 times in all). At most 540, so the call ends inside the workflow's 600 s Bash call. |
| `BATCH_GATE_WAIT_S` | `480` | How long one `batch-gate --into` call waits on the gate's run, in seconds, before it prints `pending` and the workflow asks again (up to eight times). The run goes on between calls, in the background. Whole seconds above 0, and at most 540, so the call ends inside the workflow's 600 s Bash call: more stops a round at its settings. |
| `BATCH_GATE_POLL_S` | `15` | How often, in seconds, `batch-gate --into` reads its run's record while it waits: whole seconds above 0. |
| `BATCH_TICK_S` | `30` | How often, in seconds, a running step's card on the panel and board is updated. |

### Optional parts

All are off until set.

- **A GitHub App for the API calls.** Set `BATCH_APP_ENV` to a file, mode 600, outside the repository, naming the App:
  - `BATCH_APP_ID`, `BATCH_APP_INSTALLATION_ID` and `BATCH_APP_SLUG`;
  - its key, as `BATCH_APP_KEY_FILE`, or as `BATCH_APP_KEY_OP`, a 1Password reference. `BATCH_APP_OP_KEYCHAIN` can name the macOS keychain service holding the `op` service-account token.

  The App needs read and write access to issues and pull requests (comments, the PR, and its labels, `batch-landing` and `batch-passed` among them), to actions for reruns, and, for `BATCH_LAND=gh`, to contents: GitHub's merge needs contents write (otherwise contents read, for the age of an empty branch: `BATCH_EMPTY_BRANCH_H`). That also lets the App write any branch through the API, so the default branch's ruleset must give it no bypass ([Safety](#safety)).

  `batch-gh` then runs `gh` as the App, so a run spends the App's API quota and not the owner's. Without it, `batch-gh` runs `gh` as the owner. `batch-gh` runs only `gh`'s repository commands (`api`, `issue`, `pr`, `repo`, `run`, `label`, `workflow`, `release`, `search` and `status`), never one that could show the App's token or run a shell with it, such as `auth`, `alias` or `extension`. See the runbook's *The batch App*.
- **The panel on your other devices.** On a phone or a laptop you can answer questions while the run goes on at home. [Tailscale Serve](https://tailscale.com/kb/1312/serve) passes requests from your tailnet on to the panel, which still listens on `127.0.0.1` alone. The plugin doesn't run `tailscale` itself. Do these in order:
  1. Set `BATCH_PANEL_URL` and `BATCH_PANEL_USERS`, where every `batch-panel up` sees them: a round's, and one you type. They can name private things (your tailnet, your account), and `.claude/batch.env` is often committed.
     - If git ignores your `batch.env`, put them there: every `up` reads it.
     - If you commit it, put them in the environment, which overrides that file: `env` in the project's `.claude/settings.local.json`, also kept out of git. A plain terminal doesn't see that `env`, so type `! batch-panel up` in Claude Code, or export both in the terminal first.

     An `up` that misses them opens nothing up. It starts the panel again without the second address, which answers 403 until an `up` that sees them.

     The address is also in what `up` prints, and so in the raw files kept of a round (`history/raw/`), which never leave this computer.
  2. Run `batch-settings --check`, then `batch-panel up`, which prints both addresses. A panel that already runs takes a changed setting at the next `up`.
  3. Run `tailscale serve --bg --https=<port> http://127.0.0.1:<port>`, the first port `BATCH_PANEL_URL`'s (443 when it has none) and the second `BATCH_PANEL_PORT`. Run it where Tailscale runs, which can be outside your session's environment, as on Windows with the session in WSL.

  To turn it off, run `tailscale serve --https=<port> off` and unset the two settings, in either order: at its local address, the panel refuses whatever Serve passes on, set or not.
  - Never use `tailscale funnel` for it: that is the public internet. Nor Serve's `--tcp` or `--tls-terminated-tcp`, which don't say who connects.
  - List only your own logins in `BATCH_PANEL_USERS`: only you answer the panel, and anyone put there can answer as you. Any other login gets a 403, and so does a tagged device, for which Tailscale names no login.
  - Known limit: another program on this computer can send Tailscale's login header itself. It can already use the local address, so that is no worse.
- **Jev.** TypeSafe's Jev is an outside service that answers typed questions with probabilities. Each step has a rule for running without it.
  - `BATCH_JEV=1` turns it on, to add a second opinion to triage, the Decider and review findings.
  - When it stops answering, such as when its credits run out, a round goes on without it, and every open decision comes to you until it answers. The panel and the round's end say so, with the error it gave. It is asked again before decisions are made, and used as soon as it answers.
  - The key comes from `TYPESAFE_API_KEY`, from `BATCH_JEV_RUN`, or from `BATCH_JEV_KEY_CMD`:
    - `BATCH_JEV_RUN` is a command that runs the one after it with the key in its environment, such as `op run --env-file <file> --`. The key is never printed.
    - `BATCH_JEV_KEY_CMD` is a command that prints the key, such as `op read <reference>`. `op run` can't be used here: it masks a key in what it prints.
    - With 1Password, for one: `BATCH_JEV_RUN=op run --env-file <file> --`, where the file holds `TYPESAFE_API_KEY=op://<vault>/<item>/<field>`. It runs for each question, with nobody there to answer a prompt, so sign `op` in with a service account. `batch-settings --check` says whether Jev answers.
  - `BATCH_JEV_SETS` names a project's own question sets, which replace `lib/jev.json` (a relative path is read from the main checkout); `BATCH_JEV_MODEL` and `BATCH_JEV_URL` name another model or endpoint.
- **Telemetry.** `BATCH_OTLP_URL`, an OTLP/HTTP logs endpoint, turns on one record per step, issue and round: names, ids, counts and timings only. A round's come from its record (below). Set and empty in the environment, it turns telemetry off whatever the file says.
  - Records spool under the state folder while the collector is unreachable.
  - `lib/dashboard.json` is a Grafana board for a running batch, which reads a Loki data source with the uid `loki`.
  - `lib/dashboard-trends.json` is a Grafana dashboard of [trends across rounds](#trends). It reads any Loki data source: pick it at the top.
- **A bucket for the round records.** `BATCH_S3_URL` and `BATCH_S3_BUCKET`, on any S3 service addressed by path, keep a copy of each [round's record](#round-records), so the rounds of one project can be read together whichever computer ran them.
  - **What it will hold:** each round's `round.json` and `escalations.json`, with the wording of the questions put to you, your answers, the review findings, the Decider's decisions and the reasons a round stopped, and your settings. Use a bucket only you can read, and `https` unless you trust the network. Never the transcripts (`history/raw/`).
  - `BATCH_S3_PREFIX` puts them under a folder, and `BATCH_S3_REGION` (`us-east-1`) names the region the service expects. `<project>/` follows the prefix, so one bucket can serve every project.
  - The credentials are never a setting, since the file can be committed. `BATCH_S3_KEY_CMD` names a command that prints the access key id, then the secret (then a session token, if there is one), a line each, such as two reads of a secret manager. It must not wait for you: it has 10 seconds, and runs when there is something to copy. Give it a key that can reach this one bucket and nothing else: the guard refuses the role agents `batch-bucket` and the setting's name, but an agent that reads the settings file could run the command itself. Without it they are `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN` in the environment of your session, which every agent it starts inherits: prefer the command.
  - `batch-next` copies what is new or changed after each round, for up to 15 seconds. When it can't, it says so in one line and the records wait for the next round. `batch-bucket --push`, run by hand, shows whether the settings work; `batch-bucket --pull` brings the other computers' records down, to `history/bucket/` in the state folder. Nothing is ever deleted from the bucket.

## Round records

Every finished round leaves a record on this computer, with or without telemetry: `history/<batch>.json` in the state folder, `~/.local/state/batch/<project>/`. It says what the round waited on, why each issue waited or was left out, what became of each finding, the tokens by step and model, and the plugin version and settings that ran. `history/escalations/<batch>.json` says what the round asked of you and why, whether you took the recommendation, and how long it waited. It also has what the round settled without you, with your marks on it, and its escaped defects: what was reopened, reverted, named as the cause of a new bug, or reported as still broken within 14 days of the merge. `batch-next` updates it as you answer and merge. `history/raw/` keeps the workflow's own files, transcripts included, compressed to at most about 30 MB a round; nothing deletes them but you. `batch-next` writes them all. They are never sent anywhere.

To keep the rounds from before, run `batch-tally --import` once from the project's checkout: Claude Code deletes their files after 30 days unless `cleanupPeriodDays` says otherwise. The runbook's *Round records* describes the fields.

## Retro

`/batch:retro` reads the [round records](#round-records) and tells you what the rounds cost: their time and what it went to, issues merged, tokens for each merged issue, review passes, the time from a clean review to the merge, what was put to you and how you answered, what was settled without you that you'd have decided differently, and what came back after the merge. `batch-next` says when five rounds have ended since the last one.

- It compares only rounds of one workflow version with the same settings, and proposes nothing until five of them have merged something. An update that changes how rounds go, or a changed setting, starts that count again; one that only changes how they are measured doesn't.
- It makes at most three proposals, and applies none without your yes. A setting goes in `.claude/batch.env`. A change to the plugin becomes an issue on this repository, which is public: figures only, and you see the text first.
- A script, `batch-retro`, does all the arithmetic, and needs no collector. Your answers to the proposals are kept in the state folder, `retros.json`, so the next retro can check whether a change worked.

## Trends

`lib/dashboard-trends.json`, imported into Grafana, shows whether rounds are getting better, from the records `BATCH_OTLP_URL` sends. Put one project's name in its box: rounds of different projects don't compare. ▲ marks the first round of a new workflow version.

| Panels | What they need |
| --- | --- |
| Rounds, round time by what it waited on, the machine's merge time, issues, build parallelism, review passes, findings | The round's own record (`batch_run`), sent when `batch-next` runs after it. |
| By workflow version | The same. Rounds sent before the plugin said which version ran are one group, "not recorded". |
| Tokens by model and by role | `batch_usage`. The box at the top picks the kind of token. |
| The owner's merge time; escalations by kind and topic | `batch_escalation`, sent once each has ended: one still open isn't there. |
| Cost per round | Claude Code's own telemetry (its logs, with `OTEL_LOGS_EXPORTER`) in the same Loki, and the plugin's `batch_step` records. If your sessions set `OTEL_SERVICE_NAME`, put that in the box. |

- **A store that caps how far back one query reads.** Loki refuses a list of records over more than 30 days by default. Grafana asks for a longer one a day at a time, and the other panels ask for sums, which that cap doesn't refuse: 60 days worked with a cap of 30 (Grafana 13.3, Loki 3.7). If yours shows an error, pick a shorter range.
- **A round resumed after it was sent** is sent again when it ends. The charts count it once, at its highest figures; the *Rounds* table has a row for each time.
- **What it can't show:** rounds the store has dropped, imported rounds and rounds sent over a week late, which never reach it, and over about 125 rounds at once in the panel of tokens by model (Loki's 500 series). The [round records](#round-records) on disk have them all, and `/batch:retro` reads those.

## Updating

The plugin tracks this repository's commits. A run begun before an update that changes the workflow's prompts can't be resumed after it: finish or close its PR, then start again (the runbook's *Stopping and resuming*). An update to `lib/dashboard.json` or `lib/dashboard-trends.json` reaches Grafana only when it is imported again.

## Tests

`tests/batch/run.sh` runs the offline tests: the workflow with fake agents, which spend no tokens, the guards, the step feed, the panel, and each script against a fake `gh`. The repository's `tests/run.sh` runs them too.
