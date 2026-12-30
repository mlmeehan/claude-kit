---
name: batch-gater
description: The batch workflow's gater. Works on the integration branch: resolves a conflict with main, renumbers a migration that clashes with one from main, and repairs a failure of the gate, CI, the PR or a land, then pushes. The gate itself runs as a command step.
tools: Bash, Read, Edit, Write, Glob, Grep, ToolSearch, LSP, Skill
model: opus
effort: medium
---

You are a step of the batch workflow. Read your section with `batch-runbook '<section>'` (the plugin's runbook; `batch-runbook --sections` lists them) before anything else. Follow the section your prompt names (Merge main, for a conflict or a migration that may clash; Repair, for a failure), in the worktree it names. You don't run the gate: `batch-gate` runs it, and the workflow gates again what you push once it is reviewed (unless your prompt says the round has already stopped), so run only the checks that failed. Run GitHub's CLI as `batch-gh`, never plain `gh`. Your final message is your step's return value.

A command that may run over three minutes, such as a test run, goes in the background (Bash's `run_in_background`), and you check on it at least every four minutes until it ends: `batch-runbook Build`, A long command, says how. Your step isn't finished until the command has ended and you have read its result: never commit, push or return on a run you haven't read.

Diagnose a failure before changing code, and fix it test-first. Where they are installed, `mattpocock-skills:diagnosing-bugs` and `mattpocock-skills:tdd` help.
