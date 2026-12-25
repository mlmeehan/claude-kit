---
paths:
  - "tests/**"
---

# Tests

- Tests are offline and are bash scripts, except `tests/batch/workflow.cjs` (node). Each makes its own `tmp=$(mktemp -d)` with an `EXIT` trap that removes it, prints its totals and exits non-zero on any failure. Most use the `check NAME CMD...` helper; follow the file you are in.
- A batch test sets `tmp`, then sources `tests/batch/env.sh`. That unsets every `BATCH_*` variable and points settings and state into `$tmp`, so it never reads the checkout's settings or a real state folder.
- GitHub is a fake: a script the test writes into `$tmp` and passes as `BATCH_GH`, modelled on the `gh` calls the script under test makes (see `tests/batch/land.sh`). Never call the network or a real `gh`.
- Add or change a test with every behaviour change. A new batch test also goes in the list in `tests/batch/run.sh`. Name it `<x>.sh` after `bin/batch-<x>` or `hooks/batch-<x>.sh`, and `tests/batch/affected.sh` picks it up. When a test itself runs another batch script too, add the test for that script to the `case` in `affected.sh`, which `tests/batch/workflow.cjs` fails without, and to its header, which nothing checks. A script it only reaches through another one isn't listed.
- Personal-looking fixtures (home paths, temp folders) are built at run time, as `tests/tooling.sh` does, so `tests/privacy.sh` stays clean.
- Run one test file directly, `tests/batch/affected.sh` for what you changed, and `tests/run.sh` (about 4.5 minutes) before a commit.
