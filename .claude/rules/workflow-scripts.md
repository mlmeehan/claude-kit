---
paths:
  - "plugins/*/workflows/*.js"
---

# Workflow scripts

A file here is a Claude Code Workflow script (`plugins/batch/workflows/batch.js` runs as `/batch:batch`), not a Node module.

- Before restructuring one, load the `/workflow-authoring` skill.
- `export const meta = { ... }` stays the first statement, a plain object literal with `name` and `description`. Each `meta.phases` title matches the `phase()` title it groups.
- The body runs as an async function body with the globals `args`, `agent`, `parallel`, `pipeline`, `phase` and `log`, so top-level `await` and `return` are fine. `node --check` rejects that `return`; don't use it on these files.
- The runtime has no filesystem, shell or module loading: no `require`, no `import()`. Agents do that work.
- `Date.now()`, `Math.random()` and a bare `new Date()` throw, so a relaunched run replays the same `agent()` calls. Pass a time in through `args`.
- Validate with `node tests/batch/workflow.cjs`, which runs the script with fake agents (about 8 s). It also holds the prompts to `reference/batch-workflow.md` both ways (every section a prompt names exists, and every section is named or is owner-only), reads the agents' frontmatter, and runs the real `batch-land`, `batch-panel`, `batch-jev`, `batch-runbook` and `batch-guard.sh`. Change those together.
