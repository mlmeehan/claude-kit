---
name: retro
description: Reads the batch workflow's past rounds, says what they cost and what waited on the owner, and proposes at most three changes
disable-model-invocation: true
allowed-tools: Bash(batch-retro) Bash(batch-retro *) Bash(batch-runbook *)
---

A retro of the batch workflow, for its owner. `batch-retro` does every sum; you read its report, judge, and propose. Run nothing else that counts, and give no figure the report doesn't hold.

1. Read the rules: `batch-runbook Retro`. Then run `batch-retro` and read its JSON (it can take a minute: it first brings the records up to date). Say any line of `notes`.

2. Tell the owner, briefly and in plain words:
   - **What was read:** rounds compared, rounds that merged something, rounds left out and why, the version and the settings that matter.
   - **The figures** of `current`: the baseline, and beside it the later rounds with `change_pct`. Minutes and hours, not seconds. When `later_enough` is false, say the later rounds are too few to conclude from. Name each figure in `rose_from_zero`, which has no percentage. When `models_differ` names a role, say the model it ran on changed between the two (`models`, its helpers' included), so the difference may be the model's. Give escaped defects beside any gain in speed, by kind, with how many rounds are still inside their 14 days: those can still get one, so never call them clean. Name each from `each` (`escaped`), so the owner can check it.
   - **What became of `past` proposals:** for each approved one, its figure `before`, and `now` over the rounds since (`since`). With no round since, or not `enough`, say it is too early to tell. A plugin change works only once the plugin was updated: with `same_version_and_settings`, it isn't in these rounds.

3. When `may_propose` is false, say why (`why_not`), propose nothing, not even as a hint, and go to step 6 with an empty list.

4. Answer three questions first, from the report:
   - **Why do rounds wait on the owner?** `owner.topics`: which topics hold the PR or the issues, how long, and how often the answer was the recommendation. With `jev` false, every open choice goes to the owner as `no-jev`, whatever it is about: say so, since turning Jev on is then the first thing to weigh. It sends issue text to an outside service, so say that with it. With `jev` true, `no-jev` is a decision with no word of Jev's: a round whose `<batch>.json`, under the folder `records` names, has `jev_down` had a Jev that didn't answer, and it says why.
   - **Was the owner asked too little?** `owner.settled_differs`, of `owner.decisions.settled`: what they'd have decided differently. Marking is optional, so none marked isn't none wrong: say so. `owner.settled_by` has those `BATCH_SETTLE_TOPICS` let settle (`setting`) apart from the rest: with any, give both, and `differs_share` and `escalations_per_issue` beside those of the group in `others` without the setting. The marks and their notes are in `escalations/` (`decisions`, `differs`), under the folder `records` names.
   - **Is refuting worth what it costs?** `refuting`: what it removed, what each removal cost, beside what each fix costs; and what it let through (`disputed`: findings only the fixer caught). For the second refuter, `doubted`: of what the first would have removed, only what ended `fixed` is a real find it saved.

5. Put at most three proposals to the owner, the largest gain first; fewer is fine, and none is an answer. For each: the evidence (figures, with how many rounds or questions they rest on), the exact change, the gain you expect, and the one figure of `figures` that would show it worked. Don't repeat a declined one unless the figures changed. Ask for a yes or no on each, and wait. Change nothing before that.
   - To understand a topic, you may read its questions in `escalations/` under the folder `records` names; to see what failed, a round's `failures` in its `<batch>.json` there. Their words stay in this session.
   - What there is to change: the settings are in the plugin's README, `${CLAUDE_PLUGIN_ROOT}/README.md`; `max`, `parallel` and `land` aren't settings but arguments of `/batch:batch` (`batch-runbook Starting a run`). The guardrails are never proposed: `BATCH_OWNER_PATHS`, the gates, the preflight, `BATCH_BUILDER_DENY`, `BATCH_SKIP_LABELS`. Say what they cost, no more.
   - The limits on what may be settled without the owner are the runbook's: `owner.settle` is all there is to choose from, one topic, only where `enough` is true, and not one `BATCH_SETTLE_TOPICS` names already in `current.settings`. Propose turning that setting on as `settle`, which is refused without that evidence, and not as another kind, which isn't checked for it; turning it off again is an ordinary `setting`.

6. Do what was approved, and only that:
   - **A project setting** (`setting`): its line in the project's `.claude/batch.env`, then `batch-settings --check`. Tell the owner the file changed, and leave the commit to them.
   - **An argument of a run** (`run`): nothing to write. Give the owner the command that has it, such as `/batch:batch {"max": 6}`; every round of that run keeps it.
   - **A topic to settle without the owner** (`settle`): for `product_direction`, the line `BATCH_SETTLE_TOPICS=product_direction`, as a project setting. With `jev` false it does nothing: say so. `adr_change` has no setting: it is a change to the plugin.
   - **A change to the plugin** (`plugin`, and `settle` for `adr_change`): an issue on the plugin's repository, never the project's: `gh issue create --repo <owner/name>`, from `repository` in `${CLAUDE_PLUGIN_ROOT}/.claude-plugin/plugin.json`. It is public. Figures only: no project, no repository, no path, no setting's value, no question, finding or answer, not even reworded. Show the owner the whole text and file it only on their yes.

   Then end the retro, with every proposal and the owner's word on it, `[]` for none:

   ```
   batch-retro --done <<'JSON'
   [{"what": "...", "change": "...", "kind": "setting", "figure": "merge_owner_s", "approved": true}]
   JSON
   ```

   `kind` is `setting`, `run`, `plugin` or `settle` (with its `topic`), and `issue` is the number once there is one. If it refuses, nothing was kept: fix what it names and run it again.
