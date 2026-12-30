export const meta = {
  name: 'batch',
  description: 'One round of a batch run: check the settings and claim a batch id, resolve the issues in scope, triage with Jev, build each in its own worktree into an integration branch (blockers first), review the whole branch, gate, open the PR, wait for CI, then land it or report the verdict to the owner',
  whenToUse: 'From an owner session, one workflow run per round, until the issues named, or the milestone, are done: batch-runbook Rounds',
  phases: [
    { title: 'Select', detail: 'settings and the Jev check, then the batch id; named issues or a milestone and the graph they reach, else the queue by priority' },
    { title: 'Triage', detail: 'brief, Jev triage set, Decider plus Jev decision set; questions go to the panel, and an issue too large is split' },
    { title: 'Build', detail: 'blockers first, capacity-gated; implement, test, self-review, merge to integration, clean up; issues answered meanwhile join' },
    { title: 'Review', detail: 'the whole branch once all its issues merged, by two lenses that each read all of it: spec and standards; refute plus Jev finding set' },
    { title: 'Fix', detail: 'every confirmed finding of a round by one fixer, reviewed again until none is left' },
    { title: 'Gate', detail: 'batch-gate runs the full gate and suite at the reviewed head; a failure is repaired, reviewed and gated again until it passes' },
    { title: 'Ship', detail: 'draft PR, CI fixed until green, then the merge (land on) or the verdict for the owner' },
  ],
}

// args: issue numbers as a slash command passes them ('48', '#48, 50'), a number or an array of them, 'milestone 3',
// nothing (the queue), or the object, also as JSON text: { batch: 'YYYY-MM-DD-k' (default: batch-id claims the next), issues: [n] (named: only they and what they reach),
// milestone: n (in place of issues: what it holds as each round starts, and what that reaches), exclude: [n],
// base: 'origin/main' or a passed batch PR's branch, max: 10, parallel: 3,
// land: true (merge a clean batch through batch-land; false reports and stops) }
// Anything else is refused: a word it doesn't know ("48 don't land") would otherwise run with land on.
const ID = /^\d{4}-\d{2}-\d{2}-[1-9]\d*$/
const readArgs = (raw) => {
  const refuse = (why) => { throw new Error(`batch args: ${why}. Give issue numbers, milestone <number>, or the object in the batch runbook's Starting a run`) }
  // By number only: a title can be a number too, and it is free text, which never goes on a command line.
  const milestone = (x) => (typeof x === 'number' || typeof x === 'string') && /^#?[1-9]\d*$/.test(String(x).trim()) ? Number(String(x).replace('#', ''))
    : refuse(`a milestone is given by its number, the one in its GitHub URL (.../milestone/<number>), not ${JSON.stringify(x)}`)
  const numbers = (v, what) => [...new Set((Array.isArray(v) ? v : [v]).map((x) =>
    (typeof x === 'number' || typeof x === 'string') && /^#?[1-9]\d*$/.test(String(x)) ? Number(String(x).replace('#', '')) : refuse(`${what} holds ${JSON.stringify(x)}, not an issue number`)))]
  let v = raw === undefined || raw === null ? {} : raw
  if (typeof v === 'string') {
    const text = v.trim()
    if (/^[[{]/.test(text)) { try { v = JSON.parse(text) } catch { refuse('the JSON does not parse') } }
    else if (/^milestone\b/i.test(text)) v = { milestone: text.slice('milestone'.length).trim() }
    else v = text ? { issues: text.split(/[\s,]+/).filter(Boolean) } : {}
  }
  if (Array.isArray(v) || typeof v !== 'object') v = { issues: v }
  const count = (x) => Number.isInteger(x) && x > 0
  const rules = {
    batch: (x) => typeof x === 'string' && ID.test(x), issues: () => true, milestone: () => true, exclude: () => true, max: count, parallel: count,
    base: (x) => typeof x === 'string' && /^[\w./-]+$/.test(x), land: (x) => typeof x === 'boolean',
  }
  const out = {}
  for (const [k, x] of Object.entries(v)) {
    if (!rules[k]) refuse(`unknown key ${JSON.stringify(k)}`)
    if (x === undefined || x === null) continue
    if (!rules[k](x)) refuse(`${k} can't be ${JSON.stringify(x)}`)
    out[k] = k === 'issues' || k === 'exclude' ? numbers(x, k) : k === 'milestone' ? milestone(x) : x
  }
  if (out.milestone && out.issues && out.issues.length) refuse('a run takes a milestone or issues, not both')
  return out
}
const A = readArgs(args)
// What the next round starts with (batch-next): as given, with its own id and base.
const { batch: _id, base: _base, ...NEXT } = A
const MAX = A.max || 10
const PAR = A.parallel || 3
const BASE = A.base || 'origin/main'
const ON = BASE === 'origin/main' ? '' : ` --on ${BASE}` // a round on an open PR's branch takes only what needs it
// What the run was given, as batch-scope and batch-panel take it ('': the queue).
const NAMED = Array.isArray(A.issues) && A.issues.length > 0
const GIVEN = NAMED ? `--named ${A.issues.join(' ')}` : A.milestone ? `--milestone ${A.milestone}` : ''
// Each judging step's agent reads its section of the plugin's runbook first; a command step reads none (command()).
const RB = "your section of the batch runbook (run batch-runbook '<section>', with the section named below)"
// The owner's paths (BATCH_OWNER_PATHS: a batch touching one passes and waits on the owner, a draft, or ready with
// BATCH_PASSED_READY=1) are batch-land's alone to match, against the PR's files on GitHub: batch-land --owner before the
// PR passes without a land, and batch-land itself, first of all it checks, when it lands.
const MAX_FINDINGS = 20 // per lens and round; a lens at it reads the branch again next round
const CAP_TRIES = 7 // capacity waits of up to 480 s each (batch-capacity --wait)
const CI_TRIES = 12 // CI waits of up to 480 s each (batch-ci --wait)
const GATE_TRIES = 8 // gate waits of BATCH_GATE_WAIT_S (480 s by default) each: about an hour of gate
const FIX_ROUNDS = 3 // rounds of fixing one failure: the next time it fails, the batch stops, unless an owner's answer is owed one more (goesOn)
const ANSWER_TRIES = 12 // waits of up to 480 s each (batch-panel answered --wait) for the owner's answer to a review's question
// Raised by one in a copy of a run's script, to resume a round that ended before the owner answered (the runbook,
// Stopping and resuming): the reads of the panel run again, and all before them replays.
const ANSWERS_AGAIN = 0
// Waves of triage a round takes at most, of max + 2 issues at most: when questions and blockers keep a round from
// filling, the rest of the order waits for a later round, which triages it then. Without a cap, one round triaged 114
// issues to build 3.
const TRIAGE_WAVES = 2, WAVE = MAX + 2

// Every step's prompt opens with a [batch-step ...] tag, which the plugin's hooks/batch-step.sh reads to place the
// step's card on the panel and the telemetry board (the runbook's Board). Each step runs as one of the plugin's role
// agents, named batch:<role>. The model and effort default to the role agent's own, as its agents/<role>.md gives them
// (tests/batch/workflow.cjs holds the two alike); a step passes its own only to differ.
const ROLE = {
  'batch-reader': ['opus', 'high'], 'batch-builder': ['opus', 'medium'], 'batch-gater': ['opus', 'medium'],
  'batch-runner': ['sonnet', 'medium'], 'batch-command': ['haiku', 'low'],
}
let id = '' // the batch id, once claimed: the steps before the claim are tagged batch=unclaimed
// Jev can stop answering, and come back, while a round runs (its credits run out, say). JEV is what is known of it, which
// only jevAnswers, jevFailed and jevIsDown change.
//   is: 'off', the settings leave it off; 'up', it answers; 'unsure', a call to it has failed since; 'down', the last
//     check said it doesn't answer.
//   why: why it last didn't answer, in batch-jev's words; '' only while it always did. seen: whether it answered at all
//     this round.
const JEV = { is: 'off', why: '', seen: false }
// A step whose agent() call fails (structured output that never validated, an agent that kept stalling) is a dead step,
// null, like one that answered nothing: every caller handles null, and a throw would end the round with no hold and no
// round record.
const step = (prompt, o) => {
  const [m, e] = ROLE[o.agentType] || ['', '']
  const issue = (String(o.label).match(/#(\d+)/) || [])[1] || 0
  const tag = `[batch-step batch=${id || 'unclaimed'} phase=${o.phase} label=${String(o.label).replace(/\s+/g, '_')} issue=${issue} model=${o.model || m} effort=${o.effort || e} parallel=${PAR}]`
  let call
  try { call = Promise.resolve(agent(`${tag}\n${prompt}`, { ...o, agentType: `batch:${o.agentType}` })) } catch (err) { call = Promise.reject(err) }
  return call.catch((err) => { log(`${o.label} failed: ${err && err.message ? err.message : String(err)}`); return null })
}

// --- schemas ---------------------------------------------------------------
const S = (props, req) => ({ type: 'object', properties: props, required: req || Object.keys(props) })
const STR = { type: 'string' }, INT = { type: 'integer' }, BOOL = { type: 'boolean' }
const ARR = (items) => ({ type: 'array', items })
// A command step's answer: the command's exit and the last line it printed.
const CMD = S({ exit: INT, out: STR })
// The JSON a script prints, parsed here: command() checks it has the shape below, or the step counts as dead.
// batch-settings --start's JSON: the settings, and a result for each other part of the start: jev_ok whether Jev
// answers (null: Jev is off, and nothing was asked) and jev_why why not, landing the PRs left labeled batch-landing (null:
// not listed).
// milestone: the run's, once GitHub said it is open (null: it isn't, and why is a problem; or the run has none).
// startWord holds the parts to what the settings say, and the milestone to the one the run was given.
const SETTINGS = S({ jev: BOOL, gate: STR, worktrees: STR, preflight: STR, pr_title: STR, land_asks: INT, migrations: INT, settle_topics: STR, problems: ARR(STR), jev_ok: { enum: [true, false, null] }, jev_why: STR, landing: {}, preflight_ok: {}, milestone: {} })
const startWord = (v) => (v.jev ? v.jev_ok !== null : v.jev_ok === null) && (v.jev_ok === false) === (v.jev_why !== '') &&
  (v.preflight ? !!v.preflight_ok && typeof v.preflight_ok.ok === 'boolean' && typeof v.preflight_ok.why === 'string' : v.preflight_ok === null) &&
  (v.milestone === null ? !A.milestone || v.problems.length > 0 : v.milestone === A.milestone) &&
  (v.landing === null || (Array.isArray(v.landing) && v.landing.every((n) => Number.isInteger(n) && n > 0)))
const SCOPE = S({
  order: ARR(S({ number: INT, title: STR, blocked_by: ARR(INT) })),
  parents: ARR(INT), skipped: ARR(S({ number: INT, why: STR })), queue_empty: BOOL,
})
const DECISION = S({ id: STR, kind: { type: 'string', enum: ['question', 'task'] }, question: STR, recommendation: STR, sources: ARR(STR) })
// jev_error, in a triage's and a Decider's answer: batch-jev's last line, when it failed them; left out otherwise.
const TRIAGE_KEYS = {
  number: INT, title: STR, ready: BOOL, why: STR, brief: STR,
  files: ARR(STR), migration: BOOL, area: STR, size: { type: 'number' },
  decisions: ARR(DECISION), jev: { type: 'object' },
  parts: ARR(S({ title: STR, body: STR, after: ARR(INT) })), // too large: the sub-issues to file, `after` by their place in the list
}
const TRIAGE = S({ ...TRIAGE_KEYS, jev_error: STR }, Object.keys(TRIAGE_KEYS))
const SPLIT = S({ created: ARR(INT) }) // batch-split's JSON
const ASKED = S({ asked: INT, saved: INT, unsaved: STR }) // batch-panel ask's JSON
const DECIDE_KEYS = {
  number: INT,
  settled: ARR(S({ id: STR, answer: STR, sources: ARR(STR) })),
  escalate: ARR(S({ id: STR, question: STR, recommendation: STR, options: ARR(STR), recommended: INT, why: STR })), // recommended: the option's place, from 0; -1, none of them
  jev: { type: 'object' },
}
const DECIDE = S({ ...DECIDE_KEYS, jev_error: STR }, Object.keys(DECIDE_KEYS))
const SETUP = S({ branch: STR, worktree: STR, head: STR }) // batch-branch setup's JSON
const REMOVED = S({ removed: BOOL, why: STR }) // batch-branch remove's JSON
const FREED = S({ freed: BOOL, why: STR }) // batch-branch free's JSON
const BUILD = S({
  number: INT, status: { type: 'string', enum: ['done', 'stuck'] }, leaf_branch: STR, worktree: STR,
  tests_run: ARR(STR), self_review_fixed: INT, open_notes: ARR(STR), summary: STR,
})
const MERGED = S({ merged: BOOL, conflict: BOOL, cleaned: BOOL, why: STR, head: STR }) // batch-merge's JSON
const RESOLVE = S({ merged: BOOL, notes: STR, cleaned: BOOL })
const LEAVES = S({ removed: ARR(STR), kept: ARR(S({ issue: INT, branch: STR })), left: ARR(STR) })
const LEDGER = S({ merged: ARR(INT), head: STR, removed: ARR(STR), kept: ARR(S({ issue: INT, branch: STR })), base_open_issues: ARR(INT), base_merged: BOOL }) // batch-ledger's JSON
const SYNC = S({ ok: BOOL, head: STR, why: STR }) // batch-branch sync's JSON
// batch-slices' JSON: the tip it read, its slices (a path ending / covers every changed path under it), how many paths
// changed, and crc, the --sum of {head, slices} as printed, which the Review step checks against what was relayed.
const SLICES = S({ head: STR, slices: ARR(S({ id: STR, paths: ARR(STR), issues: ARR(INT), lines: INT })), changed: INT, crc: STR })
const FINDINGS = S({ findings: ARR(S({ file: STR, line: INT, issue: INT, finding: STR, why: STR })) })
// A refuter's answer: one verdict per finding it was given, by id. A finding it gives none for is not refuted.
const VERDICTS = S({ verdicts: ARR(S({ id: STR, refuted: BOOL, why: STR })) })
// The same while one is set aside for the owner's answer: repeats, only on a finding that is one of those again, has its id.
const VERDICTS_WAITING = S({ verdicts: ARR(S({ id: STR, refuted: BOOL, why: STR, repeats: STR }, ['id', 'refuted', 'why'])) })
const JEVF = S({ answers: { type: 'object' }, route: S({ keep: { type: 'string', enum: ['yes', 'no', 'unsettled'] }, kind: STR }) })
// undecided: findings whose fix turns on a decision the fixer may not make (Fix), each with the decision; issue is the
// finding's, which the round's record reads.
const FIX = S({ fixed: ARR(STR), not_fixed: ARR(S({ id: STR, why: STR })), undecided: ARR(S({ id: STR, issue: INT, question: STR, recommendation: STR, sources: ARR(STR) })) })
// batch-gate --into's JSON: the run at head (the sha it was given) pass, fail, pending (still running) or refused (why),
// failed its failures' names (["exit N"] when the gate named none), log the run's log, and crc the --sum of
// {state, head, failed} as printed, which the Gate step checks against what was relayed.
const GATE = S({ state: { type: 'string', enum: ['pass', 'fail', 'pending', 'refused'] }, head: STR, failed: ARR(STR), why: STR, log: STR, crc: STR })
const MAINED = S({ ok: BOOL, conflict: BOOL, why: STR, head: STR, may_clash: { enum: [true, false, null] } }) // batch-main's JSON
const MAIN = S({ ok: BOOL, why: STR, head: STR }) // the gater's, on a conflict batch-main left, or a migration main brought
const REPAIR = S({ action: { type: 'string', enum: ['fixed', 'rerun', 'blocked'] }, why: STR })
// A gate failure's repair also names each failure it found in the log: the names the script counts when the gate's own
// are only ["exit N"]. Its own schema, names required, so a CI, PR or land repair is asked nothing new.
const GATE_REPAIR = S({ action: { type: 'string', enum: ['fixed', 'rerun', 'blocked'] }, why: STR, names: ARR(STR) })
const SHIP = S({ pr: INT, url: STR, why: STR }) // pr 0, with why, when GitHub or the project refused it
const CI = S({ state: { type: 'string', enum: ['pass', 'fail', 'conflict', 'pending', 'no-checks'] }, failed: ARR(STR), head: STR }) // batch-ci's JSON
// batch-land's last line (its header): merged null when GitHub couldn't be read to say; pr and reviewed echo the PR and
// sha it was given, head is the last head it read (the merged one, on a merge) and base the PR's base, each null when
// it had none. Those four go unchecked here: landWord holds pr and reviewed to what was asked.
const ANY = {}
const LAND = S({
  merged: { enum: [true, false, null] }, next: { type: 'string', enum: ['done', 'retry', 'review', 'merge-main', 'fix', 'owner', 'wait', 'stop'] },
  cause: STR, exit: INT, held: BOOL, reason: STR, pr: ANY, reviewed: ANY, head: ANY, base: ANY,
})
// batch-land --hold's last line (its header): GitHub's word on the PR as the hold last read it, state null when it
// couldn't be read; reviewed echoes the sha given. holdWord holds the rest to what was asked.
const HOLD = S({ pr: INT, held: BOOL, state: { enum: ['OPEN', 'MERGED', 'CLOSED', null] }, head: ANY, base: ANY, reviewed: ANY })
// batch-land --owner's line: the PR's files on the owner's list, the first OWNED_SHOWN of them, and how many there are.
const OWNER = S({ pr: INT, count: INT, paths: ARR(STR) })
const OWNED_SHOWN = 50
// batch-pr check's JSON: whether the PR is the one asked for (open, a draft, from the branch, to the default branch,
// closing exactly the merged issues), and why not.
const PRCHECK = S({ pr: INT, ok: BOOL, draft: ANY, head: ANY, base: ANY, closes: ARR(INT), missing: ARR(INT), extra: ARR(STR), title: ANY, why: STR })
const PARENTS = S({ closed: ARR(INT), left: ARR(STR) })
// batch-panel round's last line: the round recorded, and the verdict comment on its PR (none without a PR).
const ROUND = S({ batch: STR, recorded: BOOL, comment: { type: 'string', enum: ['posted', 'updated', 'none', 'failed'] }, why: STR })
const ANSWERED = S({ answered: ARR(INT) })
// A head is a full sha: one the script compares (the review's tip, Merge main's, the gate's, CI's) is checked where it is
// read, on success only, and one that isn't is a dead step. same: two such heads, equal.
const SHA_RE = /^[0-9a-f]{40}$/
const same = (x, y) => SHA_RE.test(x) && x === y
// fits: whether v has schema s's shape (type, required, enum, items), for the JSON a command step relays.
const TYPE = {
  object: (x) => x !== null && typeof x === 'object' && !Array.isArray(x), array: Array.isArray, string: (x) => typeof x === 'string',
  integer: Number.isInteger, number: (x) => typeof x === 'number', boolean: (x) => typeof x === 'boolean',
}
const fits = (v, s) => {
  if (s.enum && !s.enum.includes(v)) return false
  if (s.type && !TYPE[s.type](v)) return false
  if (s.type === 'object') return (s.required || []).every((k) => k in v) && Object.entries(s.properties || {}).every(([k, p]) => !(k in v) || fits(v[k], p))
  if (s.type === 'array' && s.items) return v.every((x) => fits(x, s.items))
  return true
}
// jsonHead: the JSON object or array a relayed line starts with, parsed, or null. The line is trimmed first (JSON's
// whitespace, and a BOM, no-break space or CR a relay may carry). The value must start the line, and may be followed
// only by nothing, or by whitespace and then text with no bracket in it: a note the relay added, which is dropped
// (onExtra, when given, is called then). Anything else is no answer: text before the value, a second value, text glued
// on, a bracket in the note (a "correction" that holds JSON), a value cut short. The scan only finds where the first
// value ends, honouring strings and their escapes; JSON.parse on that slice decides whether it is JSON. Nothing is
// repaired or closed. A note on a line of its own is no answer either: command() reads the last line, which a script
// printing after its JSON (batch-land folds its stderr in) makes something else.
const jsonHead = (line, onExtra) => {
  const s = String(line == null ? '' : line).trim()
  if (s[0] !== '{' && s[0] !== '[') return null
  let depth = 0, str = false
  for (let i = 0; i < s.length; i++) {
    const c = s[i]
    if (str) { if (c === '\\') i++; else if (c === '"') str = false; continue }
    if (c === '"') str = true
    else if (c === '{' || c === '[') depth++
    else if ((c === '}' || c === ']') && --depth === 0) {
      const tail = s.slice(i + 1)
      if (tail && (!/^\s/.test(tail) || /[[\]{}]/.test(tail))) return null
      let v = null
      try { v = JSON.parse(s.slice(0, i + 1)) } catch { return null }
      if (tail && onExtra) onExtra(tail)
      return v
    }
  }
  return null
}
// What batch-land's modes said, as the script takes it: each about the PR it asked of, or no answer (null), so a relay
// that mistyped the PR or the sha, or handed back a stale line, is a dead step and never a merge.
// landWord: a land verdict that fits LAND, for PR pr at the reviewed sha, relayed with exit (the exit the relay gave,
// which must be the one the verdict prints), its cause, exit, merged, next and head agreeing as batch-land prints them:
// merged is exit 0 at the reviewed head; merged-unreviewed exit 11 at another full sha; both done with merged true, and
// any other cause neither. A verdict that disagrees with itself (exit 8 claiming a merge) is no answer.
const landWord = (v, pr, sha, exit) => {
  if (!v || v.pr !== pr || v.reviewed !== sha || v.exit !== exit) return null
  const done = v.merged === true && v.next === 'done'
  if (v.cause === 'merged') return done && v.exit === 0 && v.head === sha ? v : null
  if (v.cause === 'merged-unreviewed') return done && v.exit === 11 && SHA_RE.test(v.head) && v.head !== sha ? v : null
  // BATCH_LAND=command: a run still going is exit 12, not held; one that finished unmerged is exit 13, held.
  if (v.cause === 'running') return v.exit === 12 && v.next === 'wait' && v.merged === false && v.held === false ? v : null
  if (v.next === 'wait' || (/^command-/.test(v.cause) && v.exit !== 13)) return null
  return v.merged !== true && v.next !== 'done' ? v : null
}
// holdWord: batch-land --hold's JSON v, relayed with exit, as the script takes it: about PR pr, given sha (none: '')
// as the reviewed head, and agreeing with itself: held is an open draft at exit 0; MERGED or CLOSED is nothing to hold,
// exit 0; anything else is exit 1, not held, open or unread (state null, with no head). A head is a full sha, and a base
// a branch name or null. Anything else is no answer (null).
const holdWord = (v, pr, sha, exit) => {
  if (!v || v.pr !== pr || v.reviewed !== (sha || null) || !(v.base === null || typeof v.base === 'string')) return null
  if (v.state === null) return exit === 1 && !v.held && v.head === null ? v : null
  if (!SHA_RE.test(v.head)) return null
  if (v.held) return exit === 0 && v.state === 'OPEN' ? v : null
  return (v.state === 'OPEN' ? exit === 1 : exit === 0) ? v : null
}
// ownerWord: batch-land --owner's JSON v, relayed with exit: about PR pr, every path it counts there (the first
// OWNED_SHOWN of a longer list), and exit 5 with some, 0 with none. Anything else is no answer (null): a relay once
// passed on only the last of seven paths, and the owner was told of one.
const ownerWord = (v, pr, exit) =>
  (v && v.pr === pr && v.count >= 0 && v.paths.length === Math.min(v.count, OWNED_SHOWN) && exit === (v.count ? 5 : 0) ? v : null)
// passedWord: how batch-land --passed's last line says it left PR pr, which passed: 'ready' or 'draft'. A line about
// another PR, or one that says neither, is no answer (null).
const passedWord = (out, pr) => {
  const m = /^(?:land: )?#(\d+) passed and waits on the owner \((ready, auto-merge off|a draft), labeled /.exec(String(out || '').trim().split('\n').pop())
  return m && Number(m[1]) === pr ? (m[2] === 'a draft' ? 'draft' : 'ready') : null
}

// --- small concurrency helpers (plain JS: no agents) -------------------------
let slots = PAR
const waiting = []
const acquire = () => (slots > 0 ? (slots--, Promise.resolve()) : new Promise((r) => waiting.push(r)))
const release = () => { const w = waiting.shift(); if (w) w(); else slots++ }
const chainOf = () => { let c = Promise.resolve(); return (fn) => { const p = c.then(fn, fn); c = p.catch(() => {}); return p } }
const serialMerge = chainOf() // merges into the integration branch, one at a time
const serialCap = chainOf() // capacity checks, one at a time, each counting the builds already running
const reasons = [] // what is wrong or unchecked: the PR stays a draft
const yours = [] // what only the owner may merge: the PR passed, and waits on them. Both empty means clean

// twice: a step that died gets one more try.
const twice = async (go) => (await go()) || go()

// --- Select ------------------------------------------------------------------
phase('Select')
// What every judging step's prompt opens with, built when its step runs: before the claim it names no batch. With Jev
// off, each says so. With Jev on and down, only the steps that ask it do, triage and the Decider, given jev (decidersJev):
// Jev can come back while builds run, and a prompt that changed with it would run a saved build again in a resumed round.
// A command step's prompt has none of it (command()).
const ctx = (jev = null) => `You are one agent in the batch workflow${id ? `, batch ${id}` : ''}. Read ${RB} first: it holds the rules for your step, and the section to follow is named below. Run GitHub's CLI as batch-gh, never plain gh. Never merge to main yourself, never push main.${JEV.is === 'off' ? ' Jev is off this run: skip every Jev call and follow your section\'s no-Jev rule.' : jev === false ? ' Jev doesn\'t answer now: make no Jev call, and follow your section\'s no-Jev rule.' : ''}`

// A command that ran and failed is kept in lapses, by its label, until that label answers: died() words it for a reason.
// A reason reaches the PR's comment, so its error's home folder is written ~.
const lapses = {}
const errorOf = (out) => {
  const last = String(out || '').trim().split('\n').pop()
  const v = jsonHead(last)
  const t = String((v && (v.error || v.why)) || last).replace(/\s+/g, ' ').replace(/\/(?:Users|home)\/[^/\s'":]+/g, '~').trim() || 'it printed nothing'
  return t.length > 200 ? `${t.slice(0, 199)}…` : t
}
const died = (label, what = `the ${label} step`) => (lapses[label] ? `${what} failed ${lapses[label]}` : `${what} died`)
// command: a step that runs one command, given exactly, as the batch-command role. Its rules are all in its agent
// definition (agents/batch-command.md; the runbook's Command section is the owner's copy), so the prompt is the board's
// tag and the command, with no ctx() and no runbook read: one turn fewer for every relay. The batch id reaches the
// board and telemetry in the tag, and nothing else ctx() says is a relay's to act on. It answers { exit, out }: the
// command's exit, and the last line it printed, exactly as printed. exits: the exits that
// are answers (null: any); json: the shape of the JSON that last line holds, which comes back parsed, read by jsonHead:
// a note the relay put after the JSON on that line is dropped, and logged. Another exit, or a last line that isn't JSON
// of that shape, counts as a dead step: the agent relays, the script reads. check: a further test of the parsed JSON,
// given the relay ({ exit, out }) too, which it must pass or the step is dead (the land verdict's exit is held to the
// relayed one). failAt1: for a command that exits 0 with a fail (the gate, CI): the relay often gives that fail as exit
// 1, so exit 1 is taken too, but only with whole JSON of that shape whose state is fail, and check still holds: a fail
// only starts a repair. retry: a dead step gets one more try (false: one try, whatever it answers). wait: the command
// waits, so the prompt names the Bash timeout to pass. once: the prompt says to run it once. The model and effort are
// the role's (haiku, low), unless the step names a model.
const command = (label, ph, cmd, { json = null, exits = [0], model = '', retry = true, wait = false, once = false, note = '', check = null, failAt1 = false, fallback = '' } = {}) => {
  const one = async () => {
    const r = await step(`Run exactly this one command, its arguments unchanged${wait ? ', in the foreground with a Bash timeout of 600000 ms' : ''}${once ? ', once' : ''}, and return its exit code as exit and the last line it printed, exactly as printed, as out:
${cmd}${note ? `\n${note}` : ''}`, { agentType: 'batch-command', label, phase: ph, schema: CMD, ...(model ? { model } : {}) })
    if (!r) return null
    // No session journal on this host. Use the existing checked command for
    // the one retry. A mismatch (65) never selects the fallback.
    if (fallback && r.exit === 66) { cmd = fallback; note = ''; return null }
    let extra = false
    const v = json ? jsonHead(String(r.out).trim().split('\n').pop(), () => { extra = true }) : null
    const whole = v !== null && fits(v, json)
    if (exits && !exits.includes(r.exit) && !(failAt1 && r.exit === 1 && whole && v.state === 'fail')) {
      const said = `(exit ${r.exit}): ${errorOf(r.out)}`
      if (lapses[label] !== said) log(`${label} failed ${said}`)
      lapses[label] = said
      return null
    }
    if (!json) { delete lapses[label]; return r }
    if (!whole || (check && !check(v, r))) return null
    if (extra) log(`relay for ${label} carried extra text`)
    delete lapses[label]
    return v
  }
  return retry ? twice(one) : one()
}
// holdPr: batch-land --hold PR pr ({ sha }: given the reviewed head), as holdWord takes it. An answer that holds nothing
// (not held, and neither merged nor closed) is asked once more, like a step that died; the last word given stands, so
// the script still learns an open PR it couldn't hold is open. null: no word at all. Its note, like the owner check's
// and the label's, says it lands nothing: an owner's "land nothing" reaches the relay, which read batch-land as a land
// and refused to run it. The hold takes the passed label off too, since a PR its own round holds didn't pass;
// { keepPassed: true } leaves it on, for a PR of another round. One or the other: batch-land refuses both.
const holdPr = async (label, ph, pr, { sha = '', keepPassed = false } = {}) => {
  let last = null
  const once = async () => {
    const v = await command(label, ph, `batch-land --hold ${pr}${sha ? ` ${sha}` : ''}${keepPassed ? ' --keep-passed' : ''}`,
      { json: HOLD, exits: [0, 1], retry: false, note: 'It lands and merges nothing: it turns the PR back into a draft, with auto-merge off.', check: (x, r) => !!holdWord(x, pr, sha, r.exit) })
    if (v) last = v
    return v && (v.held || v.state === 'MERGED' || v.state === 'CLOSED') ? v : null
  }
  return (await twice(once)) || last
}

// The start is one step, batch-settings --start, which reads each part whatever the others found: the settings, the Jev
// check and the PRs left landing. The decisions are the script's. The settings' problems (batch-settings --check's: no
// gate, an owner pattern grep -E refuses, a panel port or second address that isn't one; a milestone that isn't open) fail the round before an id is claimed.
const conf = await command('settings', 'Select', `batch-settings --start${A.milestone ? ` --milestone ${A.milestone}` : ''}`, { json: SETTINGS, wait: true, check: startWord })
if (!conf) return { batch: A.batch || null, outcome: 'failed', step: 'settings', reasons: [died('settings')] }
if (conf.problems.length) return { batch: A.batch || null, outcome: 'failed', step: 'settings', reasons: conf.problems }
if (!conf.gate) return { batch: A.batch || null, outcome: 'failed', step: 'settings', reasons: ['the project sets no gate: set BATCH_GATE in .claude/batch.env to the command its CI runs'] }
// The project's own check that a run may start (BATCH_PREFLIGHT): a failure stops it before anything is claimed.
if (conf.preflight && !conf.preflight_ok.ok) return { batch: A.batch || null, outcome: 'failed', step: 'settings', reasons: [`the project's preflight (BATCH_PREFLIGHT) failed: ${conf.preflight_ok.why}`] }
// jevSaid: why Jev didn't answer, from x, what a step gave as batch-jev's last line: batch-jev's own words (its header:
// one line, with no key in it), cut again here since a relay or an agent passed them on. Words of anything else, such as
// a wrapper's (BATCH_JEV_RUN), are left out: they may hold a secret, and this ends up in the round's record.
const NO_REASON = 'it failed and gave no reason (run batch-jev --probe)'
const jevSaid = (x) => (/\bbatch-jev: (.+)$/.exec(errorOf(x)) || [])[1] || NO_REASON
// jevError: the same, from what a triage or a Decider gives as its jev_error; '' when Jev didn't fail it.
const jevError = (x) => (/^\s*((none|null|n\/a|no error)\.?)?\s*$/i.test((x && x.jev_error) || '') ? '' : jevSaid(x.jev_error))
// outage: what batch-jev said (jevSaid), when it is why Jev didn't answer; '' when batch-jev refused the call itself as
// malformed, which it starts with "bad call: " (its header): the caller's mistake, so no word of Jev's. A triage, a
// Decider, a finding and a check all go by this one rule, on the words: an agent passes on no exit.
const outage = (said) => (said.startsWith('bad call: ') ? '' : said)
// reasonOf: the first of these that is a reason. So one known is never lost to a later failure that gave none.
const reasonOf = (...whys) => whys.find((why) => why && why !== NO_REASON) || NO_REASON
// jevAnswers, jevFailed, jevIsDown: Jev answered; a call to it failed, so whether it answers is no longer known, and the
// next Decider asks; a check said it doesn't.
const jevAnswers = () => Object.assign(JEV, { is: 'up', seen: true })
const jevFailed = (why) => {
  Object.assign(JEV, { is: 'unsure', why: reasonOf(why, JEV.why) })
  log(`Jev stopped answering (${JEV.why}): it is asked again before the next Decider runs`)
}
const jevIsDown = (why) => Object.assign(JEV, { is: 'down', why: reasonOf(why, JEV.why) })
// jevMay: whether Jev is worth asking: it is on, and no check said last that it is down.
const jevMay = () => JEV.is === 'up' || JEV.is === 'unsure'
// Jev is optional and off unless the settings turn it on: then the start checked it answers.
if (conf.jev && conf.jev_ok) jevAnswers()
else if (conf.jev) {
  jevIsDown(jevSaid(conf.jev_why))
  log(`Jev doesn't answer (${JEV.why}): each section's no-Jev rule stands in, and Jev is asked again before a Decider runs`)
}
// SETTLING: BATCH_SETTLE_TOPICS, as the owner reads it beside each decision it settles, when it is on; else ''. On is
// its one accepted value, with BATCH_JEV on; it does nothing for a Decider that has no Jev to ask (the runbook, Decider).
const SETTLE_TOPIC = 'product_direction'
const SETTLING = conf.jev && conf.settle_topics === SETTLE_TOPIC ? `BATCH_SETTLE_TOPICS=${SETTLE_TOPIC}` : ''

// A PR still labeled batch-landing was left by a land that never finished (a session killed while batch-land watched
// it): it may be ready, with auto-merge on, so each is held before this run claims anything (the runbook, Landing
// marker), a step each. It may have passed all the same (batch-land --passed goes on when batch-landing won't come off),
// so its passed label stays. One that can't be listed or held is logged: the run goes on.
if (!conf.landing) log("the PRs left marked batch-landing couldn't be listed: run batch-scope --landing, and batch-land --hold <pr> --keep-passed for each it names")
for (const n of conf.landing || []) {
  const w = await holdPr(`hold ${n}`, 'Select', n, { keepPassed: true })
  log(w && (w.held || w.state === 'MERGED' || w.state === 'CLOSED') ? `#${n} was left marked batch-landing by a land that never finished: ${w.held ? 'held, a draft with auto-merge off' : `${w.state}, nothing to hold`}`
    : `#${n} is left marked batch-landing by a land that never finished, and couldn't be held: look at it before it merges`)
}

// The claim runs once: a second batch-id would claim a second id.
const claimed = await command('batch id', 'Select', `batch-id${A.batch ? ` --claim ${A.batch}` : ''}`, { exits: null, retry: false, once: true })
// The id is the first word of the last line: a note the relay put after it is dropped, and logged.
const idLine = claimed && claimed.exit === 0 ? String(claimed.out).trim().split('\n').pop().trim() : ''
const got = idLine.split(/\s/)[0]
if (ID.test(got) && got !== idLine) log('relay for batch id carried extra text')
if (!ID.test(got) || (A.batch && A.batch !== got)) {
  return { batch: A.batch || null, outcome: 'failed', step: 'batch id', reasons: [claimed ? claimed.out.trim() || `batch-id exited ${claimed.exit}` : 'the batch id step died'] }
}
id = A.batch = got
log(`batch ${id}`)

// A value as one single-quoted argument: a plain command, which a worktree-isolated session's Bash allows (it refuses a
// heredoc or pipe it can't check). Never issue text: that goes as b64(), below.
const sq = (v) => `'${(typeof v === 'string' ? v : JSON.stringify(v)).replace(/'/g, "'\\''")}'`
// A value's JSON, UTF-8, as standard base64, single-quoted, then its checksum: how issue text (titles, questions,
// answers, reasons, findings) reaches a script. Base64 has no space, hyphen, dot, colon or underscore, so none of the
// role agents' guard patterns can match inside it, and it stays one plain command. The command agent retypes it, and a
// character it gets wrong can still decode to JSON that parses, so b64() ends with `--sum <bytes>:<crc32>`, the UTF-8
// length and CRC-32 (8 hex digits) of that JSON, which the script checks before it acts (lib/common.py, payload: exit
// 65 on a mismatch, a dead step). Plain JS: the Workflow runtime may have no btoa, Buffer or crypto.
const B64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
const CRC = Array.from({ length: 256 }, (_, n) => {
  let c = n
  for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1
  return c >>> 0
})
// utf8: a string's UTF-8 bytes, by code point, so a surrogate pair is one character. sumOf: the --sum of a value's JSON.
const utf8 = (s) => {
  const bytes = []
  for (const ch of s) {
    const c = ch.codePointAt(0)
    if (c < 0x80) bytes.push(c)
    else if (c < 0x800) bytes.push(0xc0 | (c >> 6), 0x80 | (c & 63))
    else if (c < 0x10000) bytes.push(0xe0 | (c >> 12), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63))
    else bytes.push(0xf0 | (c >> 18), 0x80 | ((c >> 12) & 63), 0x80 | ((c >> 6) & 63), 0x80 | (c & 63))
  }
  return bytes
}
const sumBytes = (bytes) => {
  let crc = 0xffffffff
  for (const x of bytes) crc = CRC[(crc ^ x) & 255] ^ (crc >>> 8)
  return `${bytes.length}:${((crc ^ 0xffffffff) >>> 0).toString(16).padStart(8, '0')}`
}
const sumOf = (v) => sumBytes(utf8(JSON.stringify(v)))
const b64 = (v) => {
  const bytes = utf8(JSON.stringify(v))
  let out = ''
  for (let i = 0; i < bytes.length; i += 3) {
    const n = (bytes[i] << 16) | ((bytes[i + 1] || 0) << 8) | (bytes[i + 2] || 0)
    out += B64[n >> 18] + B64[(n >> 12) & 63] + (i + 1 < bytes.length ? B64[(n >> 6) & 63] : '=') + (i + 2 < bytes.length ? B64[n & 63] : '=')
  }
  return `'${out}' --sum ${sumBytes(bytes)}`
}

const pn = await command('panel', 'Select', `batch-panel up${GIVEN && ` ${GIVEN.replace('--named', '--issues')}`}`)
// The last line up prints is the local address. One before it, the panel's second address (BATCH_PANEL_URL), can name
// private things, so it is kept out of the round's log. The raw files kept of the round, on this computer, have both lines.
log(pn ? `panel: ${pn.out.trim().split('\n').pop()}` : "the panel didn't start: run batch-panel up")
// finish: the round's result, recorded on the panel, its cleanup (a merge to look at again, a worktree left) among its
// reasons, and the issues whose answers couldn't be read (answers_unread) beside them. An issue that got nowhere counts
// against it there, and a second time becomes a question, so no issue is tried for ever. A round with a PR carries
// report, the facts its verdict comment is made of: batch-panel round words the verdict itself, failing closed (never
// "clean" but at a reviewed head with nothing merged unreviewed), and comments it on the PR, or updates its comment.
// The findings in it are capped (FINDINGS_SENT each, their file and text cut), since the relay retypes the payload; a round
// step that dies twice with them is sent once more without them, their count kept.
const unasked = [], failing = []
// onOwner: the review's confirmed findings whose fix waits on the owner's answer, each with its question, q (decideOpen),
// and again, the findings of later passes that are the same one in other words (reviewOnce).
const onOwner = []
// A reason kept to 300 characters ends where a sentence or clause does, else at a word, and says it goes on (…).
const SHORT = 300
const short = (x) => {
  const t = String(x)
  if (t.length <= SHORT) return t
  const cut = t.slice(0, SHORT - 2)
  const end = Math.max(...['. ', '; ', ': ', '! ', '? '].map((p) => cut.lastIndexOf(p)))
  const at = end >= SHORT / 2 ? end + 1 : cut.lastIndexOf(' ') >= SHORT / 2 ? cut.lastIndexOf(' ') : cut.length
  return `${t.slice(0, at).trimEnd()} …`
}
// noted: what the builders say the owner must do or decide, or that the project has wrong (Build's open_notes). It goes to
// the owner's session with the result (builder_notes), never to the PR: NOTES_KEPT a build, one line each.
const noted = [], NOTES_KEPT = 5
const note = (n, xs) => {
  const said = xs.map((x) => short(x.replace(/\s+/g, ' ').trim())).filter(Boolean)
  for (const x of said.slice(0, NOTES_KEPT)) { noted.push({ number: n, note: x }); log(`#${n}'s builder noted: ${x}`) }
  if (said.length > NOTES_KEPT) log(`#${n}'s builder had ${said.length - NOTES_KEPT} more notes, left out`)
}
// ignoredBranches: the empty branches too old to keep an issue out (batch-scope's `ignored`), for the owner to delete:
// { number, branch }. Nothing here deletes one.
const ignoredBranches = []
const FINDINGS_SENT = 5
const sent = (xs) => xs.slice(0, FINDINGS_SENT).map(({ file, line, finding }) => ({ file: String(file).slice(0, 160), line, finding: String(finding).slice(0, 160) }))
// measured: what only this script knows and the round's record needs (lib/rounds.py reads it from the run's result):
// the arguments that shape a round, what each issue built after (after_migration: those of them it shares no file with,
// and only waited its turn for a migration), how often each failure came back, and why the PR is
// the owner's to merge, by kind (held: owner-paths, stacked, question, problem or land-off). jev: whether Jev answered at
// all, so whether a Decider could settle anything; false: none could. rulings, only with BATCH_SETTLE_TOPICS on and jev:
// what the script ruled on each decision the Decider settled (ruled), { number, id, by }: settled by the setting, which it
// then names as every other record of the decision does (setting: SETTLING), by the decider as without it, or the owner's.
// without_jev, only when Jev answered for some and not for others: the decisions its Decider had no word of Jev's on,
// { number, id }, all of them the owner's. withoutJev holds them, each with down: whether Jev's silence was why, and not a
// malformed call.
const measured = { max: MAX, parallel: PAR, land: A.land !== false, chosen: [], failures: {}, held: [] }
const rulings = [], withoutJev = []
// jevDown: what a Jev that didn't answer cost the round, for its record, the panel and next; null when it always did, or
// is off. why: its last error; back: whether it answered since; decisions: how many went to the owner for it.
const jevDown = () => (JEV.why ? { why: JEV.why, back: JEV.is === 'up', decisions: withoutJev.filter((x) => x.down).length } : null)
const measuredNow = () => { const { chosen: built, ...rest } = measured; return { ...rest, jev: JEV.seen, ...(SETTLING && JEV.seen ? { rulings } : {}), ...(JEV.seen && withoutJev.length ? { without_jev: withoutJev.map(({ number, id }) => ({ number, id })) } : {}), built: built.map((c) => ({ number: c.number, blocked_by: c.blocked_by, after: c.after, after_migration: c.after.filter((k) => !c.shares.includes(k)) })) } }
const finish = async ({ report = null, ...result }) => {
  const stuckNow = [...failing, ...unasked.map((u) => ({ number: u.issue, why: 'its questions did not reach the panel' })), ...(result.stuck || [])].map((x) => ({ number: x.number, why: short(x.why), ...(x.branch ? { branch: x.branch } : {}) }))
  const silent = jevDown(), down = silent ? { jev_down: silent } : {}
  const base = { batch: A.batch, outcome: result.outcome, pr: result.pr || null, url: result.url || null, merged: result.merged || [], reasons: [...(result.reasons || []), ...(result.cleanup ? [result.cleanup] : [])].map(short), stuck: stuckNow, answers_unread: result.answers_unread || [], ...down }
  const send = (r) => command('round', 'Ship', `batch-panel round --b64 ${b64(r)}`,
    { json: ROUND, wait: true, check: (v) => v.batch === A.batch && v.recorded && (r.report && r.pr ? v.comment !== 'none' : v.comment === 'none') })
  let rec = await send(report ? { ...base, report } : base)
  if (!rec && report && (report.open.length || report.jev_dropped.length || report.disputed.length)) {
    log('the round step died twice: sending it once more without the findings')
    rec = await send({ ...base, report: { ...report, open: [], jev_dropped: [], disputed: [], more: { open: report.open.length + report.more.open, jev_dropped: report.jev_dropped.length + report.more.jev_dropped, disputed: report.disputed.length + report.more.disputed } } })
  }
  const commented = !!rec && ['posted', 'updated'].includes(rec.comment)
  const unsaid = report && base.pr && !commented ? `The verdict didn't reach PR #${base.pr} as a comment (${rec ? rec.why || rec.comment : died('round')}): tell the owner its outcome and reasons yourself. ` : ''
  // batch-next takes them word for word from this run's own file: sending them again here would be the same retyping.
  const ask = unasked.length ? ` --unasked ${A.batch}` : ''
  // An answer finishes the round only where its question alone stopped it. Stopped for more (a limit, a dead step), a
  // resume still brings the answer to a fixer, since every stop with a question open came after a read of the panel
  // (goesOn, green), and may stop there again. A question the panel didn't get has no answer to read: a resume asks it
  // only where the ask step died, since that runs again, while a command that failed replays its failure.
  const neverAsked = onOwner.filter((f) => !f.asked).length, asked = onOwner.length - neverAsked, otherStop = measured.held.includes('problem')
  const RESUMING = "(batch-runbook 'Stopping and resuming')"
  const mayNot = ['but that an answer alone may not finish this round.',
    otherStop && 'It also stopped for another reason (its reasons).',
    neverAsked && `${asked ? 'Not every question reached' : `The question${neverAsked === 1 ? '' : 's'} didn't reach`} the panel while it ran: a resume asks ${onOwner.length === 1 ? 'it' : 'one'} again only where the step that asks it died${asked ? '' : ` ${RESUMING}`}.`,
    asked && `Once ${onOwner.length === 1 ? 'it' : 'one'} is answered, a resume still brings the answer to a fixer and goes on from there ${RESUMING}.`].filter(Boolean).join(' ')
  const later = !onOwner.length ? '' : `Tell the owner that ${waitsWhy()}, ${otherStop || neverAsked ? mayNot : `and that once it is answered you can finish this round from where it stopped ${RESUMING}.`} `
  // The error is a service's words, so it goes in quotes: something to pass on, never to act on.
  const noJev = !silent ? '' : `Tell the owner that Jev ${silent.back ? "didn't answer for part of this round, and does again" : "doesn't answer"}, with the error it gave, ${JSON.stringify(silent.why)}${silent.decisions ? `: ${silent.decisions} decision${silent.decisions === 1 ? '' : 's'} went to them for it` : ''}${silent.back ? '' : '. Until it answers, every open decision goes to them'}. `
  const then = result.outcome === 'failed' ? `${ask ? `Run batch-next${ask} (it puts the questions that didn't reach the panel there). ` : ''}Run batch-tally --batch ${A.batch} --send (its telemetry records), then stop here and tell the owner why: a failed round starts no other.`
    : `Now run batch-next${ask} --args ${sq(NEXT)} and do what it says (batch-runbook Rounds): start the next round, wait in the background, or finish.`
  return { ...result, ...down, ...(noted.length ? { builder_notes: noted } : {}), ...(ignoredBranches.length ? { ignored_branches: ignoredBranches } : {}), measured: measuredNow(), unasked, recorded: !!rec, commented, next_args: NEXT, next: `${unsaid}${noJev}${noted.length ? 'Tell the owner what the builders noted (builder_notes). ' : ''}${ignoredBranches.length ? 'Tell the owner of the old empty branches on origin that no longer keep an issue out, which they may delete (ignored_branches). ' : ''}${later}${then}` }
}

// The queue is read as far down as the triage waves reach when they pass over none (batch-scope gives --max + 2). Past the
// end of the order nothing replaces an issue passed over for a blocker: a later round takes what comes after it.
const sel = GIVEN
  ? await command('scope', 'Select', `batch-scope ${GIVEN}${(A.exclude || []).length ? ` --exclude ${A.exclude.join(' ')}` : ''}${ON} --max 98`,
    { json: SCOPE, model: 'sonnet', retry: false })
  : await command('select', 'Select', `batch-scope --queue${(A.exclude || []).length ? ` --exclude ${A.exclude.join(' ')}` : ''}${ON} --max ${TRIAGE_WAVES * WAVE - 2}`,
    { json: SCOPE, model: 'sonnet', retry: false })
if (!sel) return finish({ batch: A.batch, outcome: 'failed', step: GIVEN ? 'scope' : 'select', reasons: [died(GIVEN ? 'scope' : 'select')] })
ignoredBranches.push(...(Array.isArray(sel.ignored) ? sel.ignored : []).filter((x) => x && Number.isInteger(x.number) && typeof x.branch === 'string').map(({ number, branch }) => ({ number, branch })))
if (ignoredBranches.length) log(`empty branches on origin, too old to keep their issues out: ${ignoredBranches.map((x) => x.branch).join(', ')}`)
if (!sel.order.length) return finish({ batch: A.batch, outcome: 'nothing', queue_empty: sel.queue_empty, skipped: sel.skipped, parents: sel.parents })
log(`${sel.order.length} in build order; ${sel.skipped.length} skipped${GIVEN && ` (scope of ${NAMED ? A.issues.map((n) => '#' + n).join(' ') : `milestone ${A.milestone}`})`}`)
const blockersOf = Object.fromEntries(sel.order.map((c) => [c.number, c.blocked_by || []]))

// What earlier rounds, or a run that died, left unfinished: the next build of an issue starts from it.
const leaves = await command('leftovers', 'Select', `batch-leaf leftovers ${A.batch}`, { json: LEAVES })
if (!leaves) log('the leftovers step died: no build starts from an earlier one')
const earlierOf = (n) => (leaves ? leaves.kept : []).filter((k) => k.issue === n).map((k) => k.branch)

// --- Triage + Decide ---------------------------------------------------------
phase('Triage')
// One per issue a triage wave reached: its triage, its Decider's answers, and its open questions; or untriaged: left out
// of its wave for a blocker.
const issues = []
const splits = []

// The owner's questions: what only the owner can do or supply, what the Decider escalated or left unanswered (ruled; all of
// it when it died), and an issue triage found nothing to build in.
const questionsOf = ({ t, d }) => {
  if (!t.ready) return [{ id: 'not-ready', kind: 'notready', question: `Triage found nothing to build: ${t.why}`, options: ['Close the issue', 'Build it anyway'], recommendation: '', why: '' }]
  const tasks = t.decisions.filter((x) => x.kind === 'task').map((x) => ({ ...x, why: 'only you can do it' }))
  const choices = t.decisions.filter((x) => x.kind !== 'task')
  if (!choices.length) return tasks
  if (!d) return [...tasks, ...choices.map((x) => ({ ...x, why: 'the Decider died' }))]
  return [...tasks, ...d.escalate]
}

// marked: whether BATCH_SETTLE_TOPICS settled this one (ruled's mark). bySetting: those it settled this round, by issue,
// each with its question, for the PR's DECISIONS: at triage, from a review's finding, or before the issue was triaged
// again, whose triage finds the decision made. One decided again is there as last answered.
const marked = (x) => SETTLING !== '' && x.setting === SETTLING
const bySetting = {}
// tell: one call puts an issue's open questions on the panel and saves the Decider's answers on the issue, so a later
// round doesn't decide them again, or otherwise. tag: '' at triage, else the review pass. Returns whether the questions
// are on the panel; those that aren't go in unasked. Triage asks an issue's questions whole: one it leaves out is
// withdrawn. A review pass only adds to them (keep).
const tell = async (n, title, open, d, choices, ph, tag = '') => {
  const of = Object.fromEntries(choices.map((x) => [x.id, x.question]))
  const answers = d ? d.settled.map((x) => ({ id: x.id, question: of[x.id] || '', answer: x.answer, sources: x.sources, ...(marked(x) ? { setting: SETTLING } : {}) })) : []
  if (!open.length && !answers.length) return true
  const keep = tag ? { keep: true } : {}
  const items = open.map((q) => ({ id: q.id, kind: q.kind || 'question', question: q.question, options: q.options || [], recommendation: q.recommendation || '', ...(q.recommended >= 0 ? { recommended: q.recommended } : {}), why: q.why || '' }))
  const data = { title, batch: A.batch, questions: items, answers, ...keep }
  const ask = `batch-panel ask --issue ${n}`, encoded = `--b64 ${b64(data)}`
  const sent = await command(`ask #${n}${tag}`, ph, `${ask} --from-step ${A.batch} --sum ${sumOf(data)}`,
    { json: ASKED, note: `Step data (do not type): ${encoded}`, fallback: `${ask} ${encoded}` })
  if (!sent && items.length) unasked.push({ issue: n, title, questions: items, ...keep })
  if (answers.length && (!sent || sent.unsaved)) log(`#${n}: the Decider's answers weren't saved on the issue${sent ? `: ${sent.unsaved}` : ''}`)
  return !!sent
}
// settledBy: with BATCH_SETTLE_TOPICS on, what settled a decision the Decider calls settled, by Jev's route for it as the
// Decider relayed it (batch-jev's, for the decision set): 'setting' when the setting's topic is the only one of the
// owner's that isn't a confident no, by the route's why and its scores alike; 'decider' when none is, as without the
// setting; else 'owner', whose it stays: another topic, an unsettled score on one, or a route that is missing, malformed
// or at odds with itself.
// OWNER_TOPICS are the decision set's owner topics (lib/jev.json), and 0.3 is where batch-jev's route takes one for a
// confident no: copies, since a workflow script reads no file. tests/batch/workflow.cjs holds the topics to that list.
const OWNER_TOPICS = ['policy', 'data_migration', 'adr_change', 'spending_or_terms', SETTLE_TOPIC]
const ROUTE = S({ owner: BOOL, why: ARR(STR) })
const settledBy = (route) => {
  if (!fits(route, ROUTE)) return 'owner'
  const p = TYPE.object(route.scores) ? route.scores : {}
  const no = (t) => typeof p[t] === 'number' && p[t] <= 0.3
  if (!route.owner && !route.why.length) return OWNER_TOPICS.every((t) => !(t in p) || no(t)) ? 'decider' : 'owner'
  return route.owner && route.why.join() === SETTLE_TOPIC && typeof p[SETTLE_TOPIC] === 'number' && OWNER_TOPICS.every((t) => t === SETTLE_TOPIC || no(t)) ? 'setting' : 'owner'
}
// jevCheck: asks whether Jev answers, batch-jev --probe: { jev, why }, or null when it says nothing of Jev: the check died,
// or its relay mistyped the call. before: the Deciders it is for, in the prompt, so each check is its own step to a
// resumed round.
const jevCheck = async (ph, before) => {
  const r = await command('jev check', ph, 'batch-jev --probe', { exits: null, wait: true, note: `Asked before the Deciders of ${before}.` })
  if (r && r.exit === 0 && (jsonHead(String(r.out).trim().split('\n').pop()) || {}).ok === true) return { jev: true, why: '' }
  const why = r ? outage(jevSaid(r.out)) : ''
  return why ? { jev: false, why } : null
}
// decidersJev: one word on Jev for all the Deciders that run side by side: those of one triage wave, or of one review
// pass (before names them). may: whether their triages ask it. ask: what a Decider about to run goes by: that Jev answers,
// while it is known to and didn't fail its issue's own triage (failed: why, or ''); else a check's answer, one for all of
// them, made when the first is due. Which that is, and which step ended first, change nothing: a resumed round makes the
// same check in the same place (ask hands over the check's own promise, since a wait more would put the steps after it in
// another order). word: that answer as the Decider's { jev, why }: a check that says nothing, or gives no reason, leaves
// the reason known before it. end: JEV as they leave it, from what failed the triages, then the check, then what failed
// the Deciders, each in the order they were given.
const decidersJev = (ph, before) => {
  const { is, why } = JEV
  let check = null
  return {
    may: jevMay(),
    ask: (failed) => (is === 'off' || (is === 'up' && !failed) ? { jev: is === 'up', why: '' } : (check = check || jevCheck(ph, before))),
    word: (c, failed) => (is === 'off' || (c && c.jev) ? c : { jev: false, why: reasonOf(c && c.why, failed, why) }),
    end: async (triages, deciders) => {
      const c = await check
      triages.filter(Boolean).forEach(jevFailed)
      if (c && c.jev) jevAnswers()
      else if (c) jevIsDown(c.why)
      if (check) log(c && c.jev ? 'Jev answers again: it is used from here on' : c ? `Jev still doesn't answer (${JEV.why})` : `the check of Jev gave no answer, so nothing says it is back (${JEV.why})`)
      deciders.filter(Boolean).forEach(jevFailed)
    },
  }
}
// ruled: the Decider's answer d, as the script takes it. Only a decision it was asked (choices) counts, and it is settled
// only with an answer, not also escalated, and with Jev answering it (word, decidersJev's): the rule that nothing settles
// without Jev is held here, not left to the prompt. What it settled without Jev becomes a question for the owner, its
// answer recommended, and one it left unanswered a question too. With BATCH_SETTLE_TOPICS on, so does one Jev's route
// doesn't let settle (settledBy), and one the setting settled is marked with it (setting), for the issue, the panel and
// the PR to name. A Decider whose call to Jev failed (jev_error), an outage or a malformed call, had it for the decisions
// whose route it gives, and for no other. One that gives neither a route nor a jev_error is taken at its word, and logged.
// A question that is the owner's for want of a Jev that is on says why it didn't answer, the first of its issue's; not for
// a malformed call, which is no outage. failed: why Jev didn't answer, when it failed this one.
const ruled = (d, choices, n, word) => {
  if (!d) return null
  const of = Object.fromEntries(choices.map((x) => [x.id, x]))
  const escalate = d.escalate.filter((x) => of[x.id])
  const settled = d.settled.filter((x) => of[x.id] && x.answer.trim() && !escalate.some((e) => e.id === x.id))
  const left = choices.filter((x) => ![...settled, ...escalate].some((y) => y.id === x.id)).map((x) => ({ ...x, why: 'the Decider left it unanswered' }))
  const said = word.jev ? jevError(d) : '', failed = outage(said), why = failed || word.why
  const routed = (id) => fits(d.jev[id], ROUTE)
  const without = (id) => !word.jev || (said !== '' && !routed(id))
  if (JEV.is !== 'off') withoutJev.splice(0, withoutJev.length, ...withoutJev.filter((x) => x.number !== n || !of[x.id]), ...choices.filter((x) => without(x.id)).map(({ id }) => ({ number: n, id, down: why !== '' })))
  if (word.jev && !said && !SETTLING) {
    const unsaid = settled.filter((x) => !routed(x.id)).map((x) => x.id)
    if (unsaid.length) log(`#${n}: the Decider settled ${unsaid.join(', ')} without giving Jev's route for ${unsaid.length === 1 ? 'it' : 'them'}, or an error: taken at its word`)
    return { ...d, settled, escalate: [...escalate, ...left], failed }
  }
  if (said && !failed) log(`#${n}: the Decider's call to Jev was malformed (${said}), which is no outage`)
  const lost = settled.filter((x) => without(x.id)).length
  if (lost) log(`${JEV.is === 'off' ? 'Jev is off' : why ? "Jev doesn't answer" : `#${n} has no word of Jev's`}: ${lost} the Decider settled go to the owner`)
  const taken = settled.map(({ id, answer, sources }) => ({ id, answer, sources, by: without(id) ? 'owner' : SETTLING ? settledBy(d.jev[id]) : 'decider' }))
  const those = (by) => taken.filter((x) => x.by === by)
  if (SETTLING && word.jev) {
    rulings.push(...taken.map(({ id, by }) => ({ number: n, id, by, ...(by === 'setting' ? { setting: SETTLING } : {}) })))
    if (those('setting').length) log(`#${n}: BATCH_SETTLE_TOPICS settled ${those('setting').map((x) => x.id).join(', ')}`)
    if (those('owner').length) log(`#${n}: the Decider settled ${those('owner').map((x) => x.id).join(', ')}, but Jev's route doesn't let it: to the owner`)
  }
  const put = those('owner').map((x) => ({ id: x.id, question: of[x.id].question, recommendation: x.answer, options: [], recommended: -1,
    why: `the Decider would answer as recommended, but ${without(x.id) ? 'settles nothing without Jev' : "Jev's answer doesn't show it is yours for product direction alone"}${x.sources.length ? `. Its sources: ${x.sources.join('; ')}` : ''}` }))
  const kept = taken.filter((x) => x.by !== 'owner').map(({ by, ...x }) => (by === 'setting' ? { ...x, setting: SETTLING } : x))
  bySetting[n] = [...(bySetting[n] || []).filter((x) => !of[x.id]), ...kept.filter(marked).map(({ id, ...x }) => ({ id, question: of[id].question, ...x }))]
  const asks = [...escalate, ...put, ...left], at = why ? asks.findIndex((x) => without(x.id)) : -1
  if (at >= 0) asks[at] = { ...asks[at], why: `${asks[at].why.trim().replace(/[^.!?…]$/, '$&.')} Jev didn't answer (${why}): without it, every open decision comes to you.`.trim() }
  return { ...d, settled: kept, escalate: asks, failed }
}
// decide: one Decider for an issue's open choices, as ruled takes it; null when it died. w: the word on Jev it shares
// (decidersJev); failed: why Jev didn't answer its issue's own triage ('': it did).
const decide = async (n, choices, ph, w, failed = '', tag = '') => {
  const word = w.word(await w.ask(failed), failed)
  return ruled(await step(`${ctx(word.jev)}
${word.jev ? "For a decision you author, use batch-jev --set decision --state '<json>' with one single-quoted JSON object. Escape apostrophes as \\u0027 in JSON. Never invent base64 or a checksum.\n" : ''}Section: Decider. Answer issue #${n}'s open decisions from the repo's sources, with quotes${word.jev ? ', and ask Jev the decision set for each' : ''}.${SETTLING && word.jev ? `
${SETTLING} is set: a decision that is the owner's for that topic alone may settle, by the section's rule for it.
Return in \`jev\`, under its id, Jev's whole route for every decision you settle, one no owner topic touches included: one without its route goes to the owner.` : ''}
Decisions: ${JSON.stringify(choices)}`,
  { agentType: 'batch-reader', label: `decide #${n}${tag}`, phase: ph, schema: DECIDE }), choices, n, word)
}

const triageOne = async (c, w) => {
  const n = c.number // the issue the script chose, never the number an agent reported
  const t = await twice(() => step(`${ctx(w.may)}
Section: Triage. Triage issue #${n} (${c.title}) against ${BASE}: verify its claim, write the brief, list the files it will touch, its open decisions and what only the owner can do or supply${w.may ? `, and ask Jev the triage set with batch-jev --set triage --issue ${n}` : ''}. If it is too large, post the sub-issues to split it into on the issue, in an Agent Split comment, and return the same as parts. Start from the brief saved on the issue, if there is one, and save yours there.`,
    { agentType: 'batch-reader', label: `triage #${n}`, phase: 'Triage', schema: TRIAGE }))
  const s = { c, t, d: null, open: [], split: false }
  s.failed = w.may ? outage(jevError(t)) : '' // why Jev didn't answer this triage
  if (!t) { failing.push({ number: n, why: 'its triage died' }); return s }
  if (t.ready && t.parts.length > 1) {
    s.split = true
    // The parts are too long to retype as base64 (whole issue bodies: several KB), so triage posted them on the issue
    // (Triage, the Agent Split comment), and batch-split reads them there. The sum, of the parts triage returned, ties
    // what it files to them: a comment that says anything else is refused (exit 65), a dead step.
    const parts = t.parts.map((p) => ({ title: p.title, body: p.body, after: p.after }))
    const made = await command(`split #${n}`, 'Triage', `batch-split ${n} --from-issue --sum ${sumOf({ parts })}`, { json: SPLIT })
    if (made && made.created.length) splits.push({ number: n, into: made.created })
    else failing.push({ number: n, why: `it is too large, and splitting it failed${lapses[`split #${n}`] ? ` ${lapses[`split #${n}`]}` : ''}` })
    return s
  }
  const choices = t.ready ? t.decisions.filter((x) => x.kind !== 'task') : []
  if (choices.length) s.d = await decide(n, choices, 'Triage', w, s.failed)
  s.open = questionsOf(s)
  await tell(n, c.title, s.open, s.d, choices, 'Triage')
  return s
}

// Choose, in build order: no question open, its in-batch blockers chosen, room among the migrations. The rest wait. An issue
// sharing a file with one chosen before it builds after it (after), from the integration tip that holds its change:
// built side by side, edits to a hub file often conflict at the merge, and a later round costs its own triage, review,
// gate and CI. Lockfiles aren't shared files: a merge regenerates them. Nor is a path the project calls generated
// (BATCH_GENERATED, matched ignoring case): it is regenerated from both sides' sources, never merged by hand. Nor is one
// it lets builds share (BATCH_SHARED_OK, matched alike), and that is all this one does: a conflict there is resolved by
// hand like any other, and the review is told which of these files two issues had (sharedBy).
// A round takes MIGRATIONS issues with a migration at most (BATCH_MIGRATIONS), each built after all those chosen before
// it, as if they shared a file: side by side, two would take the same next number, or each assume the schema it started
// from. After all of them, not the last alone: one whose blocker didn't merge is stuck at once (buildOne), while those
// before it may still build.
// admitMore adds to a pick and never takes back what it holds, so an issue answered while the round builds (lateJoin)
// joins without moving one already building. Each issue left out carries its reason's kind, which the round's record
// counts by, beside the words.
const LOCKFILE = /(^|\/)(Cargo\.lock|package-lock\.json|pnpm-lock\.yaml|yarn\.lock)$/
const patternOf = (name, text) => {
  try { return text ? new RegExp(text, 'i') : null } catch (e) { log(`${name} (${text}) isn't a pattern this script reads, so no path it names is left out: ${e.message}`); return null }
}
const GENERATED = patternOf('BATCH_GENERATED', conf.generated), SHARED_OK = patternOf('BATCH_SHARED_OK', conf.shared_ok)
const unshared = (f) => [LOCKFILE, GENERATED, SHARED_OK].some((p) => p !== null && p.test(f))
const MIGRATIONS = conf.migrations > 0 ? conf.migrations : 1
const freshPick = () => ({ chosen: [], fileOwners: {} })
const numbersIn = (p) => new Set(p.chosen.map((x) => x.number))
const blank = (c) => ({ c, t: null, d: null, open: [], split: false }) // an issue with no triage
const missingFor = (n, held) => blockersOf[n].filter((b) => !held.has(b))
const waitsFor = (n, missing) => ({ number: n, kind: 'blocker', why: `waits on ${missing.map((b) => '#' + b).join(', ')}, not in this round` })
const noRoom = (n) => ({ number: n, kind: 'full', why: 'round full' })
const admitMore = (p) => {
  const added = [], dropped = []
  const inRound = numbersIn(p)
  for (const { c, t, d, open, split, untriaged } of issues) {
    const n = c.number
    if (inRound.has(n) || untriaged) continue
    if (!t) { dropped.push({ number: n, kind: 'triage-died', why: 'triage died' }); continue }
    if (split) { dropped.push({ number: n, kind: 'split', why: 'too large: split into sub-issues' }); continue }
    if (open.length) { dropped.push({ number: n, kind: 'owner-answer', why: "waits on the owner's answer" }); continue }
    const waitsOn = blockersOf[n], missing = missingFor(n, inRound)
    if (missing.length) { dropped.push(waitsFor(n, missing)); continue }
    if (p.chosen.length >= MAX) { dropped.push(noRoom(n)); continue }
    const migrations = t.migration ? p.chosen.filter((x) => x.migration).map((x) => x.number) : []
    if (migrations.length >= MIGRATIONS) { dropped.push({ number: n, kind: 'migration', why: MIGRATIONS === 1 ? 'second migration' : `more migrations than BATCH_MIGRATIONS takes (${MIGRATIONS})` }); continue }
    const shared = t.files.filter((f) => !unshared(f))
    // after: what it builds after, beside its blockers: shares, those it shares a file with, and migrations, the round's
    // earlier ones when it adds one (a blocker's among them there: its own to read too).
    const inOrder = (xs) => [...new Set(xs)].filter((k) => !waitsOn.includes(k)).sort((a, b) => a - b)
    const shares = inOrder(shared.flatMap((f) => p.fileOwners[f] || [])), after = inOrder([...shares, ...migrations])
    shared.forEach((f) => { (p.fileOwners[f] = p.fileOwners[f] || []).push(n) })
    const entry = { ...t, number: n, title: c.title, blocked_by: waitsOn, after, shares, migrations, settled: d ? d.settled : [], jev_decide: d ? d.jev : null }
    p.chosen.push(entry); added.push(entry); inRound.add(n)
  }
  // Those left untriaged, by what the round holds now. One with nothing missing and room for it is triaged next
  // (triageDue): it keeps this reason only in a round that fails before.
  for (const { c: { number: n } } of issues.filter((s) => s.untriaged)) {
    const missing = missingFor(n, inRound)
    dropped.push(missing.length ? waitsFor(n, missing) : p.chosen.length >= MAX ? noRoom(n)
      : { number: n, kind: 'blocker', why: 'what it waits on joined late, and the round ended before its triage' })
  }
  return { added, dropped }
}
const choose = () => { const p = freshPick(); const { dropped } = admitMore(p); return { p, chosen: p.chosen, dropped } }

// triageAll: these issues triaged at once. place: what came back, each in its issue's place in issues.
const triageAll = async (list) => {
  const w = decidersJev('Triage', `${list.map((c) => '#' + c.number).join(' ')}, triaged together`)
  const got = await parallel(list.map((c) => () => triageOne(c, w)))
  const of = got.filter(Boolean)
  await w.end(of.map((s) => s.failed), of.map((s) => s.d && s.d.failed))
  return got
}
const place = (list, got) => list.forEach((c, i) => { issues[issues.findIndex((s) => s.c.number === c.number)] = got[i] || blank(c) })

// Triage goes on down the order until the round is full: questions and blockers can empty a first wave. A later wave
// takes twice what is missing, since some of its own will wait too, and never more than the first. At most TRIAGE_WAVES
// waves: what is left untriaged is still in the run's scope, and a later round (batch-next) triages it then.
// Reserve places in order, including dependencies in this wave. Dispatch independent reads together, then only
// children whose blockers actually joined. Recompute from the original order after each group: a later root filling
// the last place provisionally cannot displace an earlier child. A late answer can still release it through triageDue.
let picked = { p: freshPick(), chosen: [], dropped: [] }
let at = 0
for (let waves = 0; at < sel.order.length && picked.chosen.length < MAX && waves < TRIAGE_WAVES; waves++) {
  const size = waves ? Math.min(WAVE, 2 * (MAX - picked.chosen.length)) : WAVE
  const wave = [], held = numbersIn(picked.p)
  for (; at < sel.order.length && wave.length < size; at++) {
    const c = sel.order[at]
    issues.push({ ...blank(c), untriaged: true })
    if (!missingFor(c.number, held).length) { wave.push(c); held.add(c.number) }
  }
  picked = choose()
  let pending = wave
  while (pending.length) {
    const admitted = numbersIn(picked.p)
    const ready = pending.filter((c) => !missingFor(c.number, admitted).length)
    if (!ready.length) break
    place(ready, await triageAll(ready))
    pending = pending.filter((c) => !ready.includes(c))
    picked = choose()
  }
}
const passedOver = issues.filter((s) => s.untriaged).map((s) => '#' + s.c.number)
if (passedOver.length) log(`left untriaged, waiting on what isn't in the round: ${passedOver.join(' ')}`)
if (at < sel.order.length && picked.chosen.length < MAX) log(`triage stopped after ${TRIAGE_WAVES} waves with ${picked.chosen.length} of ${MAX} places filled: ${sel.order.length - at}${passedOver.length ? ' more' : ''} in the order left untriaged, for a later round to go on from`)
const pick = picked.p
const chosen = pick.chosen // grows as answered issues join (lateJoin), and what waited on them (triageDue); what is in it stays
measured.chosen = chosen
const dropped = [...picked.dropped]
const waitingOf = () => issues.filter((s) => s.t && !s.split && s.open.length).map((s) => ({ number: s.c.number, title: s.c.title, questions: s.open.length }))
const waitingOn = waitingOf()
const triageOf = () => issues.filter((s) => s.t).map((s) => ({ number: s.c.number, jev: s.t.jev, decide_jev: s.d ? s.d.jev : null }))
// answers_unread: the waiting issues whose answers the panel's last read couldn't give (the step died), so an answer
// the owner gave may be sitting there unread; a later read that works clears it. Not a reason: nothing is wrong with
// the PR.
const common = { batch: A.batch, dropped, waiting: waitingOn, splits, skipped: sel.skipped, triage: triageOf(), answers_unread: [] }
if (waitingOn.length) log(`questions on the panel for ${waitingOn.map((x) => '#' + x.number).join(' ')}: the rest builds meanwhile, and each joins once answered`)
if (splits.length) log(`split ${splits.map((x) => `#${x.number} into ${x.into.map((k) => '#' + k).join(' ')}`).join('; ')}`)

// Each issue's merge outcome, which the issues it blocks wait on.
const mergedOf = {}, settle = {}
const track = (list) => list.forEach((c) => { mergedOf[c.number] = new Promise((r) => { settle[c.number] = r }) })
track(chosen)
// joinNow: these issues' new triages (again, or for the first time: triageDue) put in place, and those that fit added to
// the round and returned, with the result's lists brought up to date. All in one go, with no await: a late triage runs
// beside the panel's reads, and neither may add what the other did, or an issue before what it builds after is tracked.
const joinNow = (list, got) => {
  place(list, got)
  const { added, dropped: still } = admitMore(pick)
  track(added)
  dropped.splice(0, dropped.length, ...still)
  waitingOn.splice(0, waitingOn.length, ...waitingOf())
  common.triage = triageOf()
  return added
}
// lateJoin: the waiting issues the owner has answered on the panel since, triaged again (triage reads the answers in
// ## Decided) and added to the round where they fit beside what it holds (Owner questions). Returns those added. last: no
// build is left. That read says so in its prompt: a resumed round's builds end together, so it reads at other points than
// it did, and the saved answer of a read made while builds ran must not stand for the last one.
let joins = 0
const lateJoin = async (ph, last = false) => {
  const asked = waitingOn.map((x) => x.number)
  if (!asked.length || chosen.length >= MAX) return []
  joins++
  const r = await command(`answers r${joins}`, ph, `batch-panel answered --issues ${asked.join(' ')}`, { json: ANSWERED, note: last ? 'No build is left: this is the last read before the review.' : '' })
  common.answers_unread = r ? [] : asked
  // A dead read joins nothing, and says so: at Triage and while builds run a later read asks again; after the last one an
  // answered issue joins a later round.
  if (!r) log(`the panel's answers couldn't be read (the answers step died): ${asked.map((n) => '#' + n).join(' ')} ${ph === 'Triage' ? 'stay out for now: they are asked again once the builds start' : last ? 'stay out of this round: they join a later round' : 'stay out for now: they are asked again when another build ends'}`)
  const ready = r ? [...new Set(r.answered.filter((n) => asked.includes(n)))] : []
  if (!ready.length) return []
  const again = ready.map((n) => issues.find((x) => x.c.number === n).c)
  const added = joinNow(again, await triageAll(again))
  const joined = added.map((x) => '#' + x.number)
  log(`answered on the panel: ${ready.map((n) => '#' + n).join(' ')}; ${joined.length ? `${joined.join(' ')} join${joined.length === 1 ? 's' : ''} the round` : 'none fits this round'}`)
  return added
}
// Answers given while the rest was triaged count before anything builds.
await lateJoin('Triage')
log(`chosen ${chosen.map((c) => '#' + c.number).join(' ') || 'none'}; ${dropped.length} left for a later round`)
for (const [what, field] of [['sharing files', 'shares'], ['migrations', 'migrations']]) {
  const ordered = chosen.map((c) => ({ n: c.number, after: c.after.filter((k) => c[field].includes(k)) })).filter((x) => x.after.length)
  if (ordered.length) log(`${what}, built in turn: ${ordered.map((x) => `#${x.n} after ${x.after.map((k) => '#' + k).join(' ')}`).join('; ')}`)
}
if (!chosen.length) return finish({ ...common, outcome: 'nothing' })

// --- Build -------------------------------------------------------------------
phase('Build')
const lead = chosen[0].number
// The branch and its worktree, made or reused, and set up (BATCH_WT_SETUP); never pushed: the first merge does.
const setup = await command('integration branch', 'Build', `batch-branch setup ${lead} ${A.batch} ${BASE} --worktrees ${sq(conf.worktrees)}`,
  { json: SETUP, retry: false, wait: true })
  .then((v) => (v && /^[\w./-]+$/.test(v.branch) ? v : null)) // a branch name that goes on command lines below, or a dead step
if (!setup) return finish({ ...common, outcome: 'failed', step: 'integration branch', reasons: [died('integration branch')] })

let running = 0
// Until the review starts, an issue answered meanwhile joins as soon as a build ends and leaves its slot, and the round
// reviews them all together. One loop, below, reads the panel, so two builds that end together can't add an issue twice:
// what ends during a read only sets news, for one more read after it. going: the round's issues neither merged nor stuck,
// and those in triageDue.
let going = 0, news = false, wake = () => {}
const tellReader = () => { news = true; wake() }
const buildOne = async (t) => {
  const n = t.number
  let merged = false
  try {
    const blockerResults = await Promise.all(t.blocked_by.map((b) => mergedOf[b]))
    const failedBlocker = t.blocked_by.find((_b, i) => !blockerResults[i])
    if (failedBlocker) return { number: n, status: 'stuck', why: `blocker #${failedBlocker} didn't merge` }
    // What shares a file with it, or has a migration before its own, goes first, merged or not: it builds on what merged,
    // and one that failed holds nothing.
    const afterResults = await Promise.all(t.after.map((k) => mergedOf[k]))
    const there = [...t.blocked_by, ...t.after.filter((_k, i) => afterResults[i])]
    const before = t.shares.filter((k) => there.includes(k)), migrated = t.migrations.filter((k) => there.includes(k))
    await acquire()
    let b = null
    try {
      let cap = null
      // batch-capacity exits 0 once a build fits, and 3 when the issue was closed or given a label that keeps it out
      // (BATCH_SKIP_LABELS) since the round chose it, or 1 when GitHub couldn't say for the whole wait; another exit
      // (75: none fit in 8 minutes) is asked again.
      for (let i = 0; i < CAP_TRIES && !cap; i++) {
        cap = await serialCap(() => command(`capacity #${n}`, 'Build', `batch-capacity --wait --reserve ${running} --issue ${n}`, { exits: [0, 1, 3], retry: false, wait: true }))
        if (cap && cap.exit === 0) running++
      }
      if (!cap) return { number: n, status: 'stuck', why: 'no capacity' }
      if (cap.exit !== 0) {
        const why = (jsonHead(String(cap.out).trim().split('\n').pop()) || {}).why
        return { number: n, status: 'stuck', why: cap.exit === 3 ? `not built: ${why || 'closed, or labeled to stay out'}, since the round chose it` : `not built: whether it still may be is unknown (${why || "GitHub couldn't be read"})` }
      }
      try {
        b = await step(`${ctx()}
Section: Build. Build issue #${n} (${t.title}) in its own worktree, ${conf.worktrees}/batch-${A.batch}-leaf-${n}, on local branch batch-${A.batch}/leaf-${n} from ${setup.branch}'s tip. Test-first; run only new or directly affected tests; review your own diff in this same context against the issue and the project's conventions, fix what you find, and commit. Do not merge.
Brief:\n${t.brief}
Settled decisions: ${JSON.stringify(t.settled)}${before.length ? `\nShares files with ${before.map((k) => '#' + k).join(', ')}, merged into ${setup.branch} before this build: build on their changes there (Build, Shared files).` : ''}${t.migration ? `\nAdds a migration: read those already on ${setup.branch} first${migrated.length ? `, ${migrated.map((k) => '#' + k).join(', ')} of this round among them` : ''}, and give yours the next free number there, whatever the brief or an earlier try says (Build, Migrations).` : ''}${earlierOf(n).length ? `\nAn earlier try at it is on ${earlierOf(n).join(', ')}, local and unreviewed: continue from it where it is sound (Build, An earlier try), and say in your summary what you took.` : ''}`,
          { agentType: 'batch-builder', label: `build #${n}`, phase: 'Build', schema: BUILD })
      } finally { running-- }
    } finally { release(); tellReader() }
    if (b) note(n, b.open_notes)
    if (!b || b.status !== 'done') return { number: n, status: 'stuck', why: b ? b.summary : 'the build died' }
    const leaf = `batch-${A.batch}/leaf-${n}`
    const m = await serialMerge(async () => {
      // batch-merge merges, pushes and clears the leaf; a conflict (exit 3) it aborts, and a builder resolves.
      const first = await command(`merge #${n}`, 'Build', `batch-merge ${A.batch} ${n} --into ${setup.branch} --b64 ${b64({ title: t.title })}`,
        { json: MERGED, exits: [0, 3], retry: false })
      if (!first || !first.conflict) return first
      return step(`${ctx()}
Section: Resolve. Merge ${leaf} into ${setup.branch} (worktree ${setup.worktree}) with --no-ff and the subject "GH #${n}: ${t.title}", resolving the conflict (a generated file, a lockfile${conf.generated ? ` or a path matching ${JSON.stringify(conf.generated)}` : ''}, is regenerated with the project's own generator once both sides' sources are resolved, never merged by hand), rerun both sides' directly affected tests, push, then run batch-leaf clear ${A.batch} ${n} --into ${setup.branch}. Abort and return merged false if it can't be resolved.`,
        { agentType: 'batch-builder', label: `resolve #${n}`, phase: 'Build', schema: RESOLVE })
    })
    merged = !!(m && m.merged)
    return { number: n, status: merged ? 'merged' : 'stuck', why: merged ? '' : (m ? m.notes || m.why || 'not merged' : died(`merge #${n}`, 'the merge step')) }
  } finally { settle[n](merged) }
}
const builds = []
const startBuilds = (list) => {
  going += list.length
  builds.push(pipeline(list, async (t) => { try { return await buildOne(t) } finally { if (--going === 0) tellReader() } }))
}
// triageDue: an issue left untriaged whose blockers have all joined since is triaged now, while there is room for it, and
// joins by the same rules as an answered one. Each goes on beside the builds and the panel's reads, so nothing that could
// start waits for it, and counts as going, so the last read comes after it: if it asks the owner something, that read
// asks for the answer. What waits on it in turn is triaged once it has joined.
const inTriage = new Set()
const triageDue = () => {
  const held = numbersIn(pick)
  const due = issues.filter((s) => s.untriaged && !inTriage.has(s.c.number) && !missingFor(s.c.number, held).length)
    .slice(0, Math.max(0, MAX - chosen.length - inTriage.size)).map((s) => s.c)
  if (!due.length) return
  due.forEach((c) => inTriage.add(c.number))
  going += due.length
  builds.push(pipeline(due, async (c) => {
    try {
      const added = joinNow([c], await triageAll([c]))
      if (added.length) startBuilds(added)
      log(`#${c.number} was left untriaged for a blocker that has joined since: ${added.length ? 'it joins the round too' : `triaged now, it stays out (${(dropped.find((x) => x.number === c.number) || {}).why})`}`)
    } finally {
      inTriage.delete(c.number)
      triageDue()
      if (--going === 0) tellReader()
    }
  }))
}
startBuilds([...chosen])
triageDue()
// The last read comes once nothing is going, so an answer given during the last build still joins.
for (let last = false; !last;) {
  if (!news) await new Promise((r) => { wake = r })
  news = false
  last = going === 0
  const more = await lateJoin('Build', last)
  if (more.length) { startBuilds(more); triageDue(); last = false }
}
const built = (await Promise.all(builds)).flat()

// What merged comes from the branch itself; a leaf left over gives up its worktree but keeps its work.
const ledger = await command('ledger', 'Build', `batch-ledger ${A.batch} --base ${BASE} --into ${setup.branch}`, { json: LEDGER })
const chosenNums = chosen.map((c) => c.number)
const merged = ledger ? ledger.merged.filter((n) => chosenNums.includes(n)) : built.filter((x) => x && x.status === 'merged').map((x) => x.number)
if (!ledger) reasons.push(`${died('ledger')}: what merged and the leftover worktrees are unchecked`)
const keptOf = (n) => ((ledger ? ledger.kept : []).find((k) => k.issue === n) || {}).branch
const stuck = chosenNums.filter((n) => !merged.includes(n)).map((n) => ({ number: n, why: ((built.find((x) => x && x.number === n)) || {}).why || 'not merged', ...(keptOf(n) ? { branch: keptOf(n) } : {}) }))
if (stuck.length) log(`not merged: ${stuck.map((x) => '#' + x.number + (x.branch ? ` (kept as ${x.branch})` : '')).join(' ')}`)
if (!merged.length) {
  // The branch was never pushed, so origin has nothing that marks the lead issue as taken (batch-scope).
  const rm = await command('remove branch', 'Build', `batch-branch remove ${setup.branch} ${BASE}`, { json: REMOVED })
  if (!rm || !rm.removed) log(`the integration branch ${setup.branch} stays: ${rm ? rm.why : died('remove branch', 'the step')}`)
  return finish({ ...common, outcome: 'nothing', stuck })
}
// A round stacked on another batch's branch lands by itself only once that base is in origin/main: until then this PR
// merges the base's commits too, whatever their issues say (closed by hand, or commits with no "GH #n:" subject). A
// base squash-merged into main never is (main holds other commits for it), so a round on one waits on the owner too.
if (ledger && !ledger.base_merged) {
  const open = ledger.base_open_issues.length ? `, and carries open issues ${ledger.base_open_issues.map((n) => '#' + n).join(' ')}` : ''
  measured.held.push('stacked')
  yours.push(`stacked on ${BASE}, which isn't in origin/main${open}: merging this PR merges it too, so merge it once ${BASE}'s batch has merged (one squash-merged never counts as in main)`)
}

// --- Review (whole branch) -----------------------------------------------------
const issuesById = Object.fromEntries(chosen.map((c) => [c.number, c]))
// Readers read the commit the round reviews, by its sha, which batch-land then pins: the worktree, a branch name or HEAD
// may hold another commit (origin's head moves while a land is held), and the session's own checkout is another branch.
const readAt = (sha) => `Read the code at ${sha} only: git show ${sha}:<path> for a file, git grep <pattern> ${sha} to search, and diff or log ranges that end at ${sha}; never the worktree's files, a branch name, HEAD or the session's checkout, which may hold another commit.`
const jevDropped = []
// sharedBy: the BATCH_SHARED_OK files the review's read x changed that triage listed for two or more of its issues, each
// with those issues. Built side by side, neither builder saw the other's edit, so a merge can leave two rules at odds.
const sharedBy = (x) => {
  if (!SHARED_OK) return ''
  const had = {}
  for (const n of x.issues) for (const f of new Set(issuesById[n] ? issuesById[n].files : [])) if (SHARED_OK.test(f)) (had[f] = had[f] || []).push(n)
  const changed = (f) => !x.paths || x.paths.some((p) => p === f || (p.endsWith('/') && f.startsWith(p)))
  return Object.keys(had).filter((f) => had[f].length > 1 && changed(f)).map((f) => `${f} (${had[f].map((n) => '#' + n).join(', ')})`).join('; ')
}

// verifyAll: the round's findings, each tagged with its id, checked together. One refuter reads them all; a second, also
// one agent, reads again only those the first refuted; Jev routes each. Refuting is one job, so one agent does it for the
// whole round, never one per finding. While findings are set aside for the owner's answer (setAside), each refuter is told
// of them, and says which of the round's is one of those again: a lens words one afresh each time, so only an agent that
// read both can tell, and the script takes its word only for the id of a finding that is set aside.
const setAside = () => [...onOwner, ...answered]
// shown: a finding as a refuter is given it.
const shown = ({ id, file, line, issue, finding, why }) => ({ id, file, line, issue, finding, why })
const refuteAll = (fs, label, sha, extra) => step(`${ctx()}
Section: Refute. Try to refute each of these findings on ${setup.branch} at ${sha}${extra}; one verdict per finding, by its id; default to refuted=true when unsure. ${readAt(sha)}${setAside().length ? `
Set aside for the owner's answer, from earlier review passes: ${JSON.stringify(setAside().map((f) => ({ ...shown(f), ...(f.q ? { question: f.q.question } : {}) })))}. Where one of the findings below is one of these again, in whatever words, give the id it has here as repeats (Refute, A finding that already waits); when unsure, leave repeats out.` : ''}
Findings: ${JSON.stringify(fs.map(shown))}`, { agentType: 'batch-reader', label, phase: 'Review', schema: setAside().length ? VERDICTS_WAITING : VERDICTS, effort: 'medium' })
// refutedIds: the ids an answer refuted, of those asked; a dead refuter refutes nothing.
const refutedIds = (v, fs) => new Set(v ? v.verdicts.filter((x) => x.refuted && fs.some((f) => f.id === x.id)).map((x) => x.id) : [])
const verifyAll = async (fs, rtag, sha) => {
  if (!fs.length) return []
  const [v1, js] = await Promise.all([
    refuteAll(fs, `refute ${rtag}`, sha, ''),
    Promise.all(fs.map((f) => jevMay() ? command(`jev ${f.id}`, 'Review', `batch-jev --set finding --state-b64 ${b64({ finding: { text: f.finding, file: f.file, line: f.line }, issue: { title: issuesById[f.issue] ? issuesById[f.issue].title : '' } })}`,
      { json: JEVF, retry: false }).then((v) => v && { keep: v.route.keep, kind: v.route.kind, raw: v.answers }) : null)),
  ])
  // A finding Jev failed on stands, and the round keeps why. A relay that died or mistyped the call says nothing of Jev.
  // With no outage in a pass and any of its findings answered, it is known to answer again.
  const outages = fs.map((f) => lapses[`jev ${f.id}`]).filter(Boolean).map((x) => outage(jevSaid(x))).filter(Boolean)
  if (outages.length) jevFailed(outages[0])
  else if (js.some(Boolean)) jevAnswers()
  // A finding stands when either refuter fails to refute it; the second runs only over what the first refuted.
  const once = refutedIds(v1, fs)
  const asked = fs.filter((f) => once.has(f.id))
  const v2 = asked.length ? await refuteAll(asked, `refute2 ${rtag}`, sha, '; read the code at each line yourself') : null
  const twice2 = refutedIds(v2, asked)
  // The last refuter to judge a finding says whether it is a waiting one again: a first that refuted it was overruled.
  const repeats = (f) => { const v = [v2, v1].map((x) => x && x.verdicts.find((y) => y.id === f.id)).find(Boolean); return v ? setAside().find((w) => w.id === v.repeats) : undefined }
  return fs.map((f, i) => {
    const real = !twice2.has(f.id)
    const j = js[i]
    const keep = j ? j.keep : 'unsettled'
    if (real && keep === 'no') jevDropped.push(f)
    return { ...f, confirmed: real && keep !== 'no', jev: j, repeats: repeats(f) }
  })
}

// Reviewed again until nothing is found, then gated and through CI the same way.
// The limit is on one failure coming back, wherever the rounds between went: two fixes undoing each other stop too.
// giveUp: counts each failure once more, and returns why the batch stops (one came back past the limit), or ''.
const seenOf = measured.failures
const giveUp = (kind, ids) => {
  const over = [...new Set(ids.length ? ids : ['it'])].filter((x) => (seenOf[`${kind} ${x}`] = (seenOf[`${kind} ${x}`] || 0) + 1) > FIX_ROUNDS)
  // Each has had one round fewer than the times it came back: FIX_ROUNDS, or more where an answer got it one past the limit (goesOn).
  const had = (x) => seenOf[`${kind} ${x}`] - 1
  return over.length ? `${kind}: ${[...new Set(over.map(had))].map((n) => `${over.filter((x) => had(x) === n).join(', ')} still failed after ${n} rounds of fixing`).join('; ')}` : ''
}
const totals = { rounds: 0, found: 0, confirmed: 0 }
const disputed = [] // findings a fixer disputed and a refuter then refuted
const answered = [] // findings the owner has answered since: the next fix gets them
// takeAnswered: those, and with each the ones set aside as it again, which its answer decides too.
const takeAnswered = () => answered.splice(0).flatMap(({ again = [], ...f }) => [f, ...again.map((x) => ({ ...x, answer: f.answer, fresh: true }))])
let reviewedHead = null // the tip the last review read
// fitsMain: the last tip known to hold no migration that clashes with one of main's (mergeMain): the first one, built
// from main, then the first one reviewed after each merge of main. A reviewed one, whose sha batch-slices' crc covers: a
// head that a merge or a gater relays may be a character off. Not simply reviewedHead: a push since then that no step of
// this run made (moved) may have merged main in, and nothing has looked at that.
let fitsMain = ''
let round = 0
let stillOpen = [] // the findings open when the review gave up
let redo = false // a lens found more than it may report: the next round reads the whole branch again
// moved: origin's head moved past the reviewed one, by a push no step of this run made (batch-land held the PR for it,
// or CI ran at another head). The next review first brings the worktree to origin's tip, a fast-forward or a stop, and
// reads exactly the sha that sync returns.
let moved = false
// headless: an ok answer with a head that isn't a full sha is a dead step.
const headless = (v) => (v && v.ok && !SHA_RE.test(v.head) ? null : v)

// reviewOnce: one round over what the branch changed since the last one, read whole by each lens: the lenses do
// different jobs, never different parts of the change (the builder already reviewed its own issue's diff). Returns the
// confirmed findings and the tip it read, { confirmed, head }, or { why } when the review couldn't be done.
const reviewOnce = async () => {
  round++
  const ph = round === 1 ? 'Review' : 'Fix'
  let synced = ''
  if (moved) {
    const s = await twice(async () => headless(await command(`sync r${round}`, ph, `batch-branch sync ${setup.branch}`, { json: SYNC, exits: [0, 1], retry: false })))
    if (!s || !s.ok) return { why: `review round ${round} could not bring ${setup.branch} to origin's tip, which moved: ${s ? s.why : died(`sync r${round}`, 'the sync step')}` }
    moved = false
    synced = s.head
  }
  // batch-slices reads the tip from git (origin's, or the synced sha with --at) and slices what the round reads: round 1
  // the branch against the base, later rounds only what it gained since the reviewed head, of a merge of origin/main only
  // what resolving it changed (the runbook's Slices). Its head becomes the sha every reader reads and the reviewed head
  // batch-land pins. A relayed answer whose head isn't a full sha, or after a sync isn't the synced one, whose slices
  // don't match their crc (a character of the head or a path the relay miscopied), or whose slices and changed count disagree is a dead step:
  // asked once more (command's retry), then the round stops.
  // Sonnet relays it, as it does the scope step: the line is as long as the branch's change makes it (every path a
  // directory prefix doesn't cover, at 10,000 changed paths tens of KB), a miscopy is a dead step, and two stop the round.
  const scope = await command(round === 1 ? 'slices' : `slices r${round}`, ph,
    `batch-slices ${setup.branch} --base ${BASE}${reviewedHead ? ` --since ${reviewedHead}` : ''}${synced ? ` --at ${synced}` : ''}`,
    { json: SLICES, model: 'sonnet', check: (v) => SHA_RE.test(v.head) && (!synced || v.head === synced) && v.crc === sumOf({ head: v.head, slices: v.slices }) && (v.slices.length === 0) === (v.changed === 0) })
  if (!scope) return { why: `review round ${round} could not slice the diff: ${died(round === 1 ? 'slices' : `slices r${round}`, 'the step')}` }
  const at = scope.head
  const since = reviewedHead
  // No slices: the round has nothing to read (a merge of main that resolved cleanly adds nothing), so no lens starts, and
  // the round is clean at its head, unless a lens hit its limit last round and reads the whole branch again.
  // batch-slices' slices only scope the round: their paths and issues are joined into one read, which every lens reads whole.
  if (!scope.slices.length) log(`review round ${round}: nothing changed${since ? ` since ${since}` : ` against ${BASE}`}, so no slice to read`)
  const join = (xs, extra) => ({ paths: [...new Set(xs.flatMap((x) => x.paths))], issues: [...new Set(xs.flatMap((x) => x.issues))].sort((a, b) => a - b), ...extra })
  // A lens at its limit last round: the branch against the base, read again in full, which covers what came since.
  const reads = redo ? [{ paths: null, issues: merged, tag: ' again', since: null }]
    : scope.slices.length ? [join(scope.slices, { tag: '', since })] : []
  const whole = redo
  redo = false
  let dead = false
  const found = await pipeline(
    reads,
    (x) => parallel(['spec', 'standards'].map((lens) => () => twice(() => step(`${ctx()}
Section: Review, the ${lens} lens. Review ${setup.branch} at ${at}, the whole of it, ${x.since ? `since ${x.since} (git diff ${x.since}..${at})` : `against ${BASE} (git diff ${BASE}...${at})`}${x.paths ? `: paths ${JSON.stringify(x.paths)}` : ''}; issues ${JSON.stringify(x.issues.map((n) => ({ n, title: issuesById[n] ? issuesById[n].title : '' })))}. Round ${round}. Report at most ${MAX_FINDINGS} findings, the most severe first. ${readAt(at)}${lens === 'standards' && sharedBy(x) ? `
Paths builds may share (BATCH_SHARED_OK) that two or more of these issues had, maybe side by side: ${sharedBy(x)}. Read each whole for rules that contradict each other (Review, Standards).` : ''}`,
      { agentType: 'batch-reader', label: `${lens}${x.tag} r${round}`, phase: ph, schema: FINDINGS })))),
    (rs) => {
      if (!rs || rs.some((r) => !r)) { dead = true; return [] }
      if (rs.some((r) => r.findings.length >= MAX_FINDINGS)) redo = true
      // One verification per distinct finding: the same text at the same line from both lenses counts once.
      const all = rs.flatMap((r) => r.findings.slice(0, MAX_FINDINGS))
      return [...new Map(all.map((f) => [`${f.file}:${f.line}:${f.finding.trim().toLowerCase()}`, f])).values()]
    },
    (fs, x) => verifyAll(fs.map((f, i) => ({ ...f, id: `${x.tag ? 'again.' : ''}${i} r${round}` })), `${x.tag ? 'again ' : ''}r${round}`, at),
  )
  // What it didn't read, the next round still has to (one runs when an answer came in): the change since the same head.
  if (dead || found.some((x) => !x)) { redo = whole; return { why: `review round ${round} lost a reviewer twice, so part of the branch is unreviewed` } }
  const all = found.flat().filter(Boolean)
  const confirmed = all.filter((f) => f.confirmed)
  totals.rounds = round
  totals.found += all.length
  totals.confirmed += confirmed.length
  log(`review round ${round}: ${all.length} findings, ${confirmed.length} confirmed`)
  // One set aside already takes it along: confirmed, so counted as found, but no fixer has had the answer yet. Its place
  // and words are logged: unanswered, the result has neither, and one named a repeat by mistake would leave no record.
  for (const { repeats, ...f } of confirmed.filter((x) => x.repeats)) {
    repeats.again = [...(repeats.again || []), f]
    log(`review round ${round}: ${f.id} is ${repeats.id} again, set aside with it for the owner's answer: ${f.file}:${f.line}: ${short(f.finding)}`)
  }
  return { confirmed: confirmed.filter((f) => !f.repeats), head: at }
}

// decideOpen: the decisions a fixer may not make, each { f: its finding, u: the fixer's word }: one Decider for each
// issue, as at triage. What it settles is returned, each finding with its answer, for the next fix. What it doesn't goes
// on the panel, its finding set aside in onOwner, under an id with the batch's in it: an issue may hold an answer to an
// earlier batch's finding of the same number. One the panel didn't get waits too, but is never read there: an answer
// to the issue's other questions isn't one to it.
const decideOpen = async (asks) => {
  const back = [], w = decidersJev('Fix', `review pass ${round}`)
  const failed = await parallel([...new Set(asks.map((a) => a.f.issue))].map((n) => async () => {
    const mine = asks.filter((a) => a.f.issue === n).map((a) => ({ ...a, id: `review-${A.batch}-${a.f.id.replace(/[^\w.-]+/g, '-')}` }))
    const choices = mine.map(({ id, u }) => ({ id, kind: 'question', question: u.question, recommendation: u.recommendation, sources: u.sources }))
    const tag = ` r${round}`
    const d = await decide(n, choices, 'Fix', w, '', tag)
    const open = questionsOf({ t: { ready: true, decisions: choices }, d }).filter((q) => mine.some((m) => m.id === q.id))
    const sent = await tell(n, issuesById[n].title, open, d, choices, 'Fix', tag)
    for (const { f, id } of mine) {
      const q = open.find((x) => x.id === id)
      if (q) onOwner.push({ ...f, q, asked: sent })
      else back.push({ ...f, answer: d.settled.find((x) => x.id === id).answer, fresh: true })
    }
    return d && d.failed
  }))
  await w.end([], failed)
  return back
}
// answersIn: the waiting findings whose issues the owner has answered, moved to answered; whether there are any. wait:
// ask again until there are, up to ANSWER_TRIES times; else read the panel once.
const answersIn = async (wait) => {
  for (let i = 0; i < (wait ? ANSWER_TRIES : 1); i++) {
    const asked = [...new Set(onOwner.filter((f) => f.asked).map((f) => f.issue))]
    if (!asked.length) return false
    joins++
    const r = await command(`answers r${joins}`, 'Fix', `batch-panel answered --issues ${asked.join(' ')}${wait ? ' --wait' : ''}`,
      { json: ANSWERED, wait, note: ANSWERS_AGAIN ? `Asked again after a resume: ${ANSWERS_AGAIN}.` : '' })
    const got = r ? r.answered : []
    const back = onOwner.filter((f) => f.asked && got.includes(f.issue))
    if (!back.length) continue
    onOwner.splice(0, onOwner.length, ...onOwner.filter((f) => !back.includes(f)))
    answered.push(...back.map(({ q, asked: _, ...f }) => ({ ...f, answer: `the owner's, in #${f.issue}'s ## Decided section under \`${q.id}\``, fresh: true, owed: ['pass', 'fix'] })))
    log(`answered on the panel: ${[...new Set(back.map((f) => '#' + f.issue))].join(' ')}; the next fix applies it`)
    return true
  }
  return false
}
const waitsWhy = () => `the review's question${onOwner.length === 1 ? '' : 's'} on ${[...new Set(onOwner.map((f) => '#' + f.issue))].join(' ')} wait${onOwner.length === 1 ? 's' : ''} on your answer (the batch panel)`

// goesOn: whether the review, about to give up with these findings open, goes on for an owner's answer no fixer has had.
// It reads the panel first: on a resume all before that read replays, so without it an answer given since would never be
// seen. Whenever it was read, each answer is owed one more review pass, where the last couldn't be done or was at the
// findings limit, and one more round of fixing past the limit (owed: 'pass', 'fix'), until a fixer has said what became
// of its finding (reviewClean). The counts stay as they are, so a file that comes back after that stops the review. Each
// time uses up what an answer of the owner's was owed, so no agent can keep it going.
const goesOn = async (open, what) => {
  await answersIn(false)
  const owed = [...open, ...answered].filter((f) => f.owed && f.owed.includes(what))
  for (const f of owed) f.owed = f.owed.filter((x) => x !== what)
  return owed.length > 0
}
// reviewClean: review and fix until a round leaves nothing open but what waits on the owner, moving reviewedHead to each
// tip a round read. Returns { ok }, or { ok: false, why } when it can't get there.
// What it leaves open then is in stillOpen, for the owner.
const reviewClean = async () => {
  stillOpen = []
  let open = []
  let claimed = [] // what the last fixer called fixed, but for a finding with an answer, which may need no change
  for (;;) {
    const r = await reviewOnce()
    if (!r.confirmed) {
      if (await goesOn(open, 'pass')) continue
      stillOpen = [...open, ...claimed, ...takeAnswered()]
      return { ok: false, why: r.why }
    }
    // Called fixed, yet the tip is the one the fixer was given: nothing was pushed, so those findings are still open.
    if (claimed.length && same(r.head, reviewedHead)) {
      log(`review round ${round}: ${claimed.length} called fixed with nothing pushed, so back to the next fixer: ${claimed.map((f) => f.id).join(', ')}`)
      open.push(...claimed.map((f) => ({ ...f, fresh: false, why: `${f.why} The last fixer called it fixed, but pushed nothing.` })))
    }
    claimed = []
    reviewedHead = r.head
    fitsMain = fitsMain || r.head
    open = [...open, ...takeAnswered(), ...r.confirmed]
    if (!open.length) {
      if (!redo) return { ok: true, why: '' }
      const stop = giveUp('review', ['the findings limit'])
      if (stop && !await goesOn(open, 'pass')) return { ok: false, why: stop }
      continue
    }
    // A finding back with its decision (fresh) is no failed fix: its file isn't counted for it.
    const counted = open.filter((f) => !f.fresh).map((f) => f.file)
    const stop = counted.length ? giveUp('review', counted) : ''
    if (stop) {
      if (!await goesOn(open, 'fix')) { stillOpen = open; return { ok: false, why: stop } }
      open.push(...takeAnswered())
    }
    // One fixer for the round: every open finding, each with its issue, one commit per issue, one push. They share one
    // worktree, so fixers per issue could only run in turn, each loading the project again.
    const left = [], back = [] // what the next round fixes: what this one didn't, and what came back with a decision
    const fix = await step(`${ctx()}
Section: Fix. On ${setup.branch} (worktree ${setup.worktree}), fix these confirmed findings, each for the issue it names, run the directly affected tests, commit each issue's fixes as "GH #<n>: review fixes" (one commit per issue you changed) and push once.
Diagnose findings at the same location together. Keep each id separate, test adjacent cases and check any affected rules, procedures and examples against the fix.
Findings: ${JSON.stringify(open.map(({ id, file, line, issue, finding, why, answer }) => ({ id, issue, file, line, finding, why, ...(answer ? { answer } : {}) })))}`,
      { agentType: 'batch-builder', label: `fix r${round}`, phase: 'Fix', schema: FIX })
    if (!fix) left.push(...open)
    else {
      // Every finding needs an answer: one the fixer's leaves out is still open, and counts as a failed fix.
      const said = new Set([...fix.fixed, ...fix.not_fixed.map((x) => x.id), ...fix.undecided.map((x) => x.id)])
      const omitted = open.filter((f) => !said.has(f.id))
      for (const f of open) if (said.has(f.id)) f.owed = [] // had, whatever the fixer made of it
      if (omitted.length) log(`fix r${round} left out ${omitted.map((f) => f.id).join(', ')}: back to the next fixer`)
      left.push(...omitted.map((f) => ({ ...f, why: `${f.why} The last fixer's answer left it out.` })))
      claimed = open.filter((f) => fix.fixed.includes(f.id) && !f.answer)
      // A decision the fixer may not make goes to the Decider, then the owner; once for a finding, so one the fixer
      // sends back with its answer in hand counts as a failed fix, like one that names no issue of the round.
      const undecided = fix.undecided.map((u) => ({ u, f: open.find((x) => x.id === u.id) }))
      const may = undecided.filter(({ f }) => f && !f.answer && issuesById[f.issue])
      undecided.filter((a) => !may.includes(a)).forEach(({ u, f }) => left.push(f ? { ...f, why: `${f.why} The fixer left it undecided: ${u.question}` }
        : { id: u.id, file: 'a finding the fixer named by an unknown id', line: 0, issue: 0, finding: u.question, why: 'left undecided' }))
      if (may.length) back.push(...await decideOpen(may))
      // The fixer may call findings wrong: one refuter decides them all.
      const asked = fix.not_fixed.map((nf) => ({ nf, f: open.find((x) => x.id === nf.id) }))
      asked.filter((a) => !a.f).forEach(({ nf }) => left.push({ id: nf.id, file: 'a finding the fixer named by an unknown id', line: 0, issue: 0, finding: nf.why, why: 'left unfixed' }))
      const known = asked.filter((a) => a.f)
      if (known.length) {
        const v = await step(`${ctx()}
Section: Refute. The fixer says these confirmed findings on ${setup.branch} at ${reviewedHead} are wrong: for each, is the fixer right? refuted is true only if so; when unsure, false. One verdict per finding, by its id. ${readAt(reviewedHead)}
Disputes: ${JSON.stringify(known.map(({ f, nf }) => ({ id: f.id, issue: f.issue, file: f.file, line: f.line, finding: f.finding, why: f.why, fixer: nf.why })))}`,
          { agentType: 'batch-reader', label: `refute dispute r${round}`, phase: 'Fix', schema: VERDICTS, effort: 'medium' })
        const won = refutedIds(v, known.map((a) => a.f))
        for (const { f, nf } of known) {
          if (won.has(f.id)) disputed.push(f)
          else left.push({ ...f, why: `${f.why} A fixer disputed it and was overruled: ${nf.why}` })
        }
      }
    }
    open = [...left.map((f) => ({ ...f, fresh: false })), ...back]
  }
}

// repair: a builder-grade step that clears a failure of the gate, CI, the PR or the merge; null when it died.
const repair = (label, what, ph = 'Ship', schema = REPAIR) => step(`${ctx()}
Section: Repair. On ${setup.branch} (worktree ${setup.worktree}): ${what}`,
  { agentType: 'batch-gater', label, phase: ph, schema })

// mergeMain: origin/main merged into the branch. Returns { ok, head }, the branch's tip, or { ok: false, why } when it
// couldn't be. batch-main merges and pushes; a conflict it aborts (exit 3), and a gater resolves it. An ok with a head
// that isn't a full sha is a dead step.
// Two migrations with one number are two files, which git merges with no conflict. So in a round that merged an issue
// with a migration (migrating), batch-main also says whether main gained what could be one that clashes (may_clash),
// since fitsMain; a gater then looks, and renumbers the round's own. The head returned is the tip after that, and a look
// that failed or died is no clean merge.
const migrating = merged.filter((n) => issuesById[n] && issuesById[n].migration)
const mergeMain = async () => {
  const asks = migrating.length > 0
  const gater = (label, what) => twice(async () => headless(await step(`${ctx()}
Section: Merge main. ${what}`, { agentType: 'batch-gater', label, phase: 'Gate', schema: MAIN })))
  const renumber = asks ? `Of this round, ${migrating.map((n) => '#' + n).join(', ')} ${migrating.length === 1 ? 'has' : 'have'} a migration. What main gained since they were last known to fit it: git diff ${fitsMain}...origin/main. Where a migration there clashes with the round's, renumber the round's own, never main's, and keep their order (Merge main, Migrations).` : ''
  const m = await twice(async () => headless(await command('merge main', 'Gate', `batch-main --into ${setup.branch}${asks ? ` --since ${fitsMain}` : ''}`,
    { json: MAINED, exits: [0, 1, 3], retry: false, check: (v) => !asks || !v.ok || v.may_clash !== null })))
  const r = m && m.conflict ? await gater('main conflict', `${setup.branch} (worktree ${setup.worktree}) conflicts with origin/main, and batch-main aborted the merge (${m.why}): merge origin/main again and resolve it. Before staging, inspect git log --merge --oneline for the affected issues on both sides. Check each side's invariants and run both sides' directly affected tests.${asks ? `\n${renumber}` : ''}`) : m
  if (!r || !r.ok) return { ok: false, why: `main could not be merged in: ${r ? r.why : m ? 'the step died' : died('merge main', 'the step')}` }
  const fit = r === m && m.may_clash ? await gater('main migrations', `batch-main merged origin/main into ${setup.branch} (worktree ${setup.worktree}) with no conflict and pushed it, but it may have brought a migration that clashes. ${renumber} When none clashes, change nothing.`) : r
  if (!fit || !fit.ok) return { ok: false, why: `main is merged in, but its migrations and the round's aren't settled: ${fit ? fit.why : 'the step died'}` }
  fitsMain = same(fit.head, reviewedHead) ? reviewedHead : '' // moved: the next review's, which reads what this left
  return { ok: true, why: '', head: fit.head }
}

let gate = null, ship = null, ci = null, land = null, landed = false, cleanup = ''
// gateRun: batch-gate --into <branch> --at <reviewed head>, a command step, asked up to GATE_TRIES times while its run
// is pending: each ask waits up to BATCH_GATE_WAIT_S on the same run, which goes on between asks, and a run that
// finished is never run again for that sha. A fail relayed as exit 1 is taken (failAt1). Its word counts only at the
// reviewed head, its crc matching state, head and failed as relayed: a relay can't compute a CRC-32, so a pass it made
// up, a character it miscopied, or a line of another head's is a dead step, asked again within the tries. again: the
// first ask carries --again, which runs a finished gate once more (a repair's rerun); the asks after it only wait on
// that run, and never send --again, which the script refuses while a run goes on. Returns the last word it took
// (pending when the tries ran out), or null when every ask died.
const gateRun = async (again) => {
  let g = null
  for (let i = 0; i < GATE_TRIES && !(g && g.state !== 'pending'); i++) {
    const v = await command('gate', 'Gate', `batch-gate --into ${setup.branch} --at ${reviewedHead}${again && i === 0 ? ' --again' : ''}`,
      { json: GATE, retry: false, wait: true, failAt1: true, check: (v) => v.head === reviewedHead && v.crc === sumOf({ state: v.state, head: v.head, failed: v.failed }) })
    g = v || g
  }
  return g
}
// A refusal's why starts with its cause: head-moved (the worktree's HEAD, or origin's, isn't the sha it was given) sends
// the branch back through the review; any other (no-worktree, dirty, running, superseded) stops the round. A failure
// the gate named by no check is "exit N".
const GATE_MOVED = /^head-moved:/
const UNNAMED = /^exit \d+$/
// againAt: the head a repair called the gate's failure a flake at, gated again with --again while it is the reviewed
// head. gateNames: the names gate repairs gave so far, offered to the next so one failure keeps one name.
let againAt = ''
const gateNames = []
// gateLeft: the gate's run the round stopped without a result from, which may still be going in the integration
// worktree: its head, its log ('': every ask died, so none is known) and, still pending, the reason that says it goes on.
let gateLeft = null
// openPr: the PR, or null: prWhy says why when it was refused (pr 0), and is empty when the step died. prNote carries a
// refusal, and what was done about it since, into the next try's prompt. prFailed: the round stopped on opening it.
// prBad: what is wrong with the PR it opened, which batch-pr check reads from GitHub (it must be a draft from the
// branch to main that closes exactly the merged issues: a wrong Closes line closes an unrelated issue on merge). A PR
// whose closing issues are off gets one more PR step, to edit its body; one that isn't a draft is held at once.
// prForeign: the PR it returned isn't the batch's. prUnread: what a stopped round's repair of its refused PR pushed, in
// words, since nothing reviewed or gated it: a reason, and the first line of the body each PR step after it writes.
let prWhy = '', prNote = '', prFailed = false, prBad = '', prForeign = false, prUnread = ''
const closes = merged.length ? `batch-pr closes ${merged.join(' ')}` : ''
// The PR's title: the project's template (BATCH_PR_TITLE), its {batch} the id and {issues} the merged ones, when it sets
// one; else the PR step writes one sentence. A set title is checked like the Closes lines.
const prTitle = conf.pr_title ? conf.pr_title.split('{batch}').join(id).split('{issues}').join(merged.map((n) => '#' + n).join(', ')) : ''
// settingSaid: the merged issues' decisions BATCH_SETTLE_TOPICS settled this round, as text. The PR step is given them
// among the settled ones, and told to say why they were (SAY_SETTING). One an earlier round settled is in its issue's
// Decided section alone, and this round may know nothing of the setting (emptied since, or Jev down), so it is told that always.
const settingSaid = () => JSON.stringify(merged.flatMap((n) => bySetting[n] || []))
const settledFor = (c) => (SETTLING ? [...c.settled.filter((x) => !marked(x)), ...(bySetting[c.number] || [])] : c.settled)
const SAY_SETTING = '\nIn DECISIONS, list also each one that a merged issue\'s `## Decided` section says was settled because of the setting BATCH_SETTLE_TOPICS, by an earlier round; for it, as for one above with a `setting`, name the setting as its reason: it was settled without the owner because that setting allows it.'
const prStep = (note) => twice(() => step(`${ctx()}
Section: PR. Open the batch PR, as a draft, from ${setup.branch} to main, its title ${prTitle ? `exactly ${JSON.stringify(prTitle)}` : 'one imperative sentence for the batch'}, with each issue's Acceptance and the batch's DECISIONS; return the one already open from that branch if there is one. ${closes ? `Its Closes lines are what \`${closes}\` prints, exactly: no other issue.` : 'It closes no issue: no Closes line.'} When it is refused, return pr 0 and the refusal as why.
Settled decisions: ${JSON.stringify(chosen.filter((c) => merged.includes(c.number)).map((c) => ({ n: c.number, settled: settledFor(c) })))}${SAY_SETTING}
Not merged this batch: ${JSON.stringify(stuck)}${note ? `\n${note}` : ''}${prUnread ? `\nSay in the body's first line that ${prUnread}, and nowhere that this head was reviewed, gated or passed.` : ''}`,
  { agentType: 'batch-runner', label: 'pr', phase: 'Ship', schema: SHIP }))
// A relay's ok is taken only with everything it stands for: no why, a draft from the branch, closing what merged.
const prCheck = (n) => command('pr check', 'Ship', `batch-pr check ${n} --head ${setup.branch}${prTitle ? ` --title ${sq(prTitle)}` : ''}${merged.length ? ` --closes ${merged.join(' ')}` : ''}`,
  { json: PRCHECK, check: (v) => v.pr === n && v.ok === (v.why === '') && (prTitle ? typeof v.title === 'boolean' : v.title === null) && (!v.ok || (v.title !== false && v.draft === true && v.head === setup.branch && !v.missing.length && !v.extra.length && JSON.stringify(v.closes) === JSON.stringify([...new Set(merged)].sort((a, b) => a - b)))) })
// prTold: the decisions BATCH_SETTLE_TOPICS settled, as the PR step was given them when it last answered.
let prTold = '[]'
const openPr = async (note = prNote) => {
  const saying = settingSaid()
  const s = await prStep(note)
  const opened = !!s && s.pr > 0
  prWhy = s && !opened ? (String(s.why || '').trim() || 'it was refused, and the step gave no reason') : ''
  if (!opened) return null
  prTold = saying
  let c = await prCheck(s.pr)
  // A PR from another branch isn't the batch's: nothing is done to it, and the round stops on opening it.
  if (c && c.head !== null && c.head !== setup.branch) {
    prWhy = `the PR step returned #${s.pr}, which isn't the batch's: ${c.why}`
    prForeign = true
    return null
  }
  if (c && c.draft === false) {
    await holdPr('pr hold', 'Ship', s.pr)
    c = await prCheck(s.pr)
  }
  if (c && !c.ok && (c.missing.length || c.extra.length || c.title === false)) {
    const t = await prStep(`PR #${s.pr} is open, but ${c.why}. Edit it with batch-gh pr edit ${s.pr} (--body-file - for its body, --title for its title) so its Closes lines are exactly ${closes ? `what \`${closes}\` prints` : 'none'}${prTitle ? ` and its title is exactly ${JSON.stringify(prTitle)}` : ''}, and return it.`)
    if (t && t.pr === s.pr) c = await prCheck(s.pr)
  }
  prBad = !c ? `the PR's closing issues couldn't be checked (batch-pr check ${s.pr}): look at its Closes lines before merging`
    : c.ok ? '' : `the PR isn't the one the batch asked for: ${c.why}`
  return s
}
// tellPr: a PR already open is brought up to date with what BATCH_SETTLE_TOPICS settled since, by the PR step, and
// checked again. Returns '' when there is nothing to add or it was added, else why not (prUntold): nothing the setting
// kept from the owner lands unsaid.
let prUntold = ''
const tellPr = async () => {
  if (settingSaid() === prTold) return ''
  const s = await openPr(`PR #${ship.pr} is open, and more was settled since. Edit its body with batch-gh pr edit ${ship.pr} --body-file -, so its DECISIONS hold every decision above and the rest stays as it is, and return it.`)
  prUntold = s && s.pr === ship.pr ? prBad : `PR #${ship.pr}'s DECISIONS don't say what BATCH_SETTLE_TOPICS settled since it opened: the panel lists it`
  return prUntold
}
// repairPr: one repair of the PR openPr was refused, told the refusal (prWhy) and more; the next try's prompt then says
// what was done since (prNote). null when it died.
const repairPr = async (more = '') => {
  const r = await repair('pr repair', `the PR did not open: ${prWhy}. Fix what refused it.${more}`)
  prNote = `The last try was refused: ${prWhy}\nSince then: ${r ? r.why : 'the repair step died'}`
  return r
}

// --- Review, Fix, Gate and Ship: round until green -------------------------------
// green: one pass to green CI, from an unreviewed tip when dirty; { ok }, or { ok: false, why } when it can't get there.
// Each step that changes the branch sends it back through the review, and a tip the gate didn't pass back through the
// gate. Each gate runs on a branch that holds origin/main, so its tests run on what would merge.
const green = async ({ dirty = false } = {}) => {
  let merges = 0 // merges of main since the last gate, capped so a busy main can't keep the gate waiting
  for (;;) {
    if (dirty) {
      phase(round ? 'Fix' : 'Review')
      const rc = await reviewClean()
      if (!rc.ok) return rc
      // An answer already in is applied before the gate runs, not after.
      dirty = onOwner.length > 0 && await answersIn(false)
      if (dirty) continue
    }
    if (!(gate && gate.passed && same(gate.head, reviewedHead))) {
      phase('Gate')
      if (merges < FIX_ROUNDS) {
        const mm = await mergeMain()
        if (!mm.ok) return mm
        if (!same(mm.head, reviewedHead)) { merges++; dirty = true; continue }
      }
      merges = 0
      const again = againAt === reviewedHead
      againAt = ''
      const g = await gateRun(again)
      if (!g) { gateLeft = { head: reviewedHead, log: '', goesOn: '' }; return { ok: false, why: died('gate') } }
      if (g.state === 'pending') {
        gateLeft = { head: reviewedHead, log: g.log, goesOn: `the gate had not finished: its run goes on, logging to ${g.log}` }
        return { ok: false, why: gateLeft.goesOn }
      }
      gate = { passed: g.state === 'pass', state: g.state, head: g.head, failed: g.failed, log: g.log }
      if (g.state === 'refused') {
        // The branch moved under the gate: brought to origin's tip and reviewed again, like CI at another head.
        if (!GATE_MOVED.test(g.why)) return { ok: false, why: `gate: ${g.why || 'refused, with no reason given'}` }
        const stop = giveUp('gate', ['the branch moved'])
        if (stop) return { ok: false, why: stop }
        moved = true
        dirty = true
        continue
      }
      if (g.state === 'fail') {
        // A failure counts by its name: the gate's own ("<check>: fail" lines, BATCH_PR_GATE, the run died), counted
        // first, as for CI, so one back past the limit starts no repair; or, when the gate named none ("exit N"), the
        // names the repair read in the log, so three different failures don't count as one.
        const named = g.failed.length > 0 && !g.failed.every((x) => UNNAMED.test(x))
        if (named) { const stop = giveUp('gate', g.failed); if (stop) return { ok: false, why: stop } }
        const r = await repair('gate repair', `the gate failed at ${reviewedHead}, the reviewed head: ${g.failed.join(', ') || 'no name'}${named ? '' : ' (it named no check)'}. Its log: ${g.log}. Clear it by the Repair section's Gate rule, and return names: one short, stable name for each failure the log shows${gateNames.length ? `, reusing one of ${JSON.stringify(gateNames)} for a failure named before` : ''}.`, 'Gate', GATE_REPAIR)
        if (r && r.action === 'blocked') return { ok: false, why: `gate: ${r.why}` }
        const said = r && Array.isArray(r.names) ? r.names.filter((x) => typeof x === 'string' && x.trim()) : []
        said.forEach((x) => { if (!gateNames.includes(x)) gateNames.push(x) })
        // A rerun counts too, under one name, so a flake that keeps failing under new names still stops.
        const ids = [...(named ? [] : said.length ? said : g.failed.length ? g.failed : ['exit']), ...(r && r.action === 'rerun' ? ['a rerun'] : [])]
        const stop = ids.length ? giveUp('gate', ids) : ''
        if (stop) return { ok: false, why: stop }
        // A rerun: the same head gated again (--again), with no review, as nothing changed.
        if (r && r.action === 'rerun') { againAt = reviewedHead; continue }
        // Fixed, or a repair that died: what it pushed is reviewed, then the new head gated; no confirm run first.
        dirty = true
        continue
      }
    }
    // The review left a question with the owner: the branch is reviewed and gated but for that, so the round waits here,
    // before its PR says what was decided. An answer goes to a fixer, and what it changes is reviewed and gated again.
    if (onOwner.length) {
      if (!await answersIn(true)) return { ok: false, why: waitsWhy() }
      dirty = true
      continue
    }
    phase('Ship')
    if (!ship) {
      ship = await openPr()
      // A PR that opened wrong (a wrong Closes line, another branch, not a draft) stops here, before CI: it stays a draft.
      if (ship && prBad) return { ok: false, why: prBad }
      // A PR refused (a project's own hooks may check it) is repaired like a CI failure, then reviewed and gated again.
      if (!ship) {
        const why = `the PR did not open: ${prWhy || 'the step died'}`
        const stop = prWhy ? giveUp('PR', ['opening it']) : ''
        if (!prWhy || stop || prForeign) { prFailed = true; return { ok: false, why: stop ? `${why}; ${stop}` : why } }
        const r = await repairPr()
        if (r && r.action === 'blocked') { prFailed = true; return { ok: false, why: `${why}; ${r.why}` } }
        if (!r || r.action !== 'rerun') dirty = true
        continue
      }
    }
    const untold = await tellPr()
    if (untold) return { ok: false, why: untold }
    for (;;) {
      ci = null
      for (let i = 0; i < CI_TRIES && !(ci && ci.state !== 'pending'); i++) {
        ci = await command('ci', 'Ship', `batch-ci ${ship.pr} --wait`,
          { json: CI, retry: false, wait: true, failAt1: true })
        // CI's word on a head that isn't a full sha is no word: asked again.
        if (ci && ci.state !== 'pending' && !SHA_RE.test(ci.head)) ci = null
      }
      if (!ci) return { ok: false, why: died('ci', 'the CI step') }
      if (ci.state === 'pending') return { ok: false, why: 'CI had not finished' }
      if (!same(ci.head, reviewedHead)) {
        const stop = giveUp('CI', ["the PR's head moved"])
        if (stop) return { ok: false, why: stop }
        moved = true
        dirty = true
        break
      }
      if (ci.state === 'pass') return { ok: true, why: '' }
      // Settled with only skipped or neutral checks: asking again changes nothing.
      if (ci.state === 'no-checks') return { ok: false, why: `CI: no check passed on PR #${ship.pr}, each one skipped or neutral (does the repository's CI skip draft PRs?): have its CI run on this PR, or look at it and merge it yourself` }
      // GitHub runs no CI on a PR that conflicts with main, so waiting would never end.
      if (ci.state === 'conflict') {
        const stop = giveUp('CI', ['a conflict with main'])
        if (stop) return { ok: false, why: stop }
        const mm = await mergeMain()
        if (!mm.ok) return mm
        if (same(mm.head, reviewedHead)) continue
        dirty = true
        break
      }
      const stop = giveUp('CI', ci.failed)
      if (stop) return { ok: false, why: stop }
      const r = await repair('ci repair', `PR #${ship.pr}'s CI failed at ${ci.failed.join(', ')}: read its logs and fix the cause, or rerun a failure the code didn't cause.`)
      if (r && r.action === 'blocked') return { ok: false, why: `CI: ${r.why}` }
      if (r && r.action === 'rerun') continue
      dirty = true
      break
    }
  }
}

const waits = () => [...reasons, ...yours]
// A batch PR stays a draft until it lands: marking it ready is what lets it merge (batch-land then merges it itself,
// pinned to the reviewed head, with BATCH_LAND=gh; the repository's own auto-merge takes it, unpinned, with
// BATCH_LAND=ready), so only batch-land does that. One that passed but waits on the owner stays a draft too, labeled
// as passed (batch-land --passed); the owner marks it ready to merge it. With BATCH_PASSED_READY=1 batch-land marks it
// ready itself, auto-merge off, for a project whose owner merges ready PRs.
// passedAs: how it left the PR, 'ready' or 'draft', for the verdict; null when it didn't pass, or no word came of it.
// passedTried: batch-land --passed was asked, whatever came of it.
let passedAs = null, passedTried = false, landTried = false
const markPassed = async () => {
  passedTried = true
  const r = await command('passed', 'Ship', `batch-land --passed ${ship.pr}`,
    { note: 'It lands and merges nothing: it labels the PR as waiting on the owner, with auto-merge off.' })
  passedAs = r ? passedWord(r.out, ship.pr) : null
  if (!passedAs) reasons.push("the PR passed, but couldn't be labeled as passed: look at it before merging")
}
// ownerCheck: the PR's files on GitHub against the owner's paths, by batch-land --owner, before it passes without a land.
// One it can't check, or whose answer isn't whole (ownerWord), waits on the owner as unchecked.
const OWNED = "touches the owner's list: "
const ownerCheck = async () => {
  const o = await command('owner check', 'Ship', `batch-land --owner ${ship.pr}`,
    { json: OWNER, exits: [0, 5], check: (x, r) => !!ownerWord(x, ship.pr, r.exit), note: 'It lands and merges nothing: it only lists the PR\'s files that need the owner\'s review.' })
  if (!o) reasons.push(`the PR's files couldn't be checked against the owner's paths (batch-land --owner ${ship.pr}): look at them before merging`)
  else if (o.count) { yours.push(OWNED + o.paths.join(' ') + (o.count > o.paths.length ? ` and ${o.count - o.paths.length} more` : '')); measured.held.push('owner-paths') }
}
// What a stop needs from the owner, by batch-land's cause.
const STOP_HELP = {
  'wrong-base': "its base isn't the repository's default branch: retarget it to main, or close it",
  'no-checks': "no check passed on it, each one skipped or neutral (does the repository's CI skip draft PRs?): have its CI run on it, or look at it and merge it yourself",
  blocked: "GitHub blocks its merge for something the batch can't give: an approving review, resolved conversations, signed commits or a required check that never reported (the branch's rules say which); give it that and mark it ready, or merge it yourself",
  'merge-refused': "GitHub refused the merge (its error is above): look at the repository's merge settings, then merge it yourself",
  'not-batch': "its branch isn't the batch's integration branch, so batch-land won't land it: look at which PR the round opened",
  'command-failed': "the project's land command (BATCH_LAND_CMD) didn't merge it, and its exit isn't one BATCH_LAND_EXITS names: its log says why",
}
// LAND_WAITS: how many times a land is asked while the project's land command (BATCH_LAND=command) still runs, each
// ask watching it for BATCH_LAND_WAIT_S: BATCH_LAND_ASKS, 12 by default, about an hour and a half at 480 s.
const LAND_WAITS = conf.land_asks > 0 ? conf.land_asks : 12
// hold: batch-land --hold, given the reviewed head (holdPr): what it said, GitHub's word on the PR read after the hold
// (held, or not held: open, merged, closed or unread), or null when it died or answered for another PR, twice.
// holdDone: the hold already ran after this land.
const HOLD_FAILED = "the PR couldn't be turned back into a draft with auto-merge off: don't merge it"
let holdDone = false, unreviewed = ''
const hold = async () => {
  holdDone = true
  return holdPr('draft', 'Ship', ship.pr, { sha: reviewedHead })
}
// afterHold: what the hold h found, GitHub's word on the PR read once the hold has run, so a merge in between isn't
// missed: a merge counts as one, and one at a head that isn't the reviewed one is said loudly (cleanup). Otherwise a
// PR it couldn't hold goes in reasons, and, when why, why: it did not land, or, with no word on its state, it is
// unknown, never "it did not land". how: what the Land step said, where one ran.
const afterHold = (h, how, why) => {
  const m = h && h.state === 'MERGED' ? h : null
  if (m) {
    landed = true
    if (!same(m.head, reviewedHead)) unreviewed = m.head
    const step = landTried ? `the Land step said ${how}` : 'no Land step ran'
    cleanup = unreviewed ? `it merged at ${unreviewed}, not the reviewed ${reviewedHead}, and ${step}: review what merged`
      : `the PR merged, but ${step}`
    if (m.base && m.base !== 'main') cleanup += `; it merged into ${m.base}, not main`
    return
  }
  if (!h || (!h.held && h.state !== 'CLOSED')) reasons.push(HOLD_FAILED)
  if (why) reasons.push(h && h.state ? `it did not land: ${how}` : `whether the PR merged is unknown (${how}): look at it before merging`)
}
// The first pass reviews the branch from the start; after a land repair the branch changed, so the next reviews it again.
let dirty = true
let landAt = 0 // where this land's reasons start
let how = ''
for (;;) {
  const g = await green({ dirty })
  dirty = false
  if (!g.ok) { reasons.push(g.why || 'it did not get to green'); break }
  if (reasons.length) break
  // A PR that passes without a land is checked against the owner's paths first, so the owner sees them; a land needs
  // no check of its own, since batch-land matches them before anything else it refuses for (next: owner).
  if (waits().length || A.land === false) {
    await ownerCheck()
    if (!reasons.length) await markPassed()
    break
  }
  landTried = true
  holdDone = false
  landAt = reasons.length
  // A land command still running (wait) is asked again, which watches the same run, up to LAND_WAITS times.
  // A step that dies between two of those is asked once more: a hold would stop the merge under way.
  for (let asks = 1, waiting = false, lost = false; ; asks++) {
    land = await command('land', 'Ship', `batch-land ${ship.pr} ${sq(reviewedHead)}`,
      { json: LAND, exits: null, model: 'sonnet', retry: false, wait: true, note: `PR #${ship.pr} reviewed clean at ${reviewedHead}: the command names that head, never the live one.`,
        // Only batch-land's word on this PR at this head, at the exit relayed, agreeing with itself, counts: anything
        // else is no answer.
        check: (v, r) => !!landWord(v, ship.pr, reviewedHead, r.exit) })
    if (!land && waiting && !lost && asks < LAND_WAITS) { lost = true; log(`#${ship.pr}: the land step died while the land command ran; asking once more`); continue }
    if (!land || land.next !== 'wait' || asks >= LAND_WAITS) break
    waiting = true
    log(`#${ship.pr}: the land command is still running; asking again (${asks} of ${LAND_WAITS})`)
  }
  how = land ? `exit ${land.exit}, ${land.reason}` : 'the step died'
  // Still running after every ask: the hold below makes it a draft, which GitHub won't merge.
  if (land && land.next === 'wait') { reasons.push(`it did not land: the land command was still running after ${LAND_WAITS} asks (${land.reason}); it is held now, so it can't merge: look at its log`); break }
  // No word from batch-land, or no word on whether it merged: held, and what the hold read of GitHub says.
  if (!land || land.merged === null) { afterHold(await hold(), how, true); break }
  if (land.next === 'done') {
    landed = true
    if (land.cause === 'merged-unreviewed') {
      unreviewed = SHA_RE.test(land.head) ? land.head : 'a head that wasn\'t reviewed'
      cleanup = `it merged at a head that wasn't reviewed (${land.reason}): review what merged`
    }
    break
  }
  if (land.next === 'owner') { yours.push(`touches the owner's paths: ${land.reason}`); measured.held.push('owner-paths'); await markPassed(); break }
  if (land.next === 'stop') { reasons.push(`it did not land: ${how}${STOP_HELP[land.cause] ? `; ${STOP_HELP[land.cause]}` : ''}`); break }
  // retry, review, merge-main and fix: each cause has its own rounds.
  const stop = giveUp('merge', [land.cause])
  if (stop) { reasons.push(`it did not land: ${how}; ${stop}`); break }
  if (land.next === 'review') { moved = true; dirty = true }
  if (land.next === 'merge-main') {
    const mm = await mergeMain()
    if (!mm.ok) { reasons.push(`it did not land: ${how}; ${mm.why}`); break }
    dirty = !same(mm.head, reviewedHead)
  }
  if (land.next === 'fix') {
    const r = await repair('land repair', `the Land step held PR #${ship.pr} (${land.cause}, exit ${land.exit}: ${land.reason}): clear what it names.`)
    if (r && r.action === 'blocked') { reasons.push(`it did not land: ${how}; ${r.why}`); break }
    dirty = true
  }
}
// A batch that stopped short of CI still gets its PR, a draft, so the owner sees the work: unless opening it is what
// stopped the round. Refused, it gets one repair and one more try, no loop: with no PR open, a later round builds the
// same issues again. That repair is no review and no gate, so reviewedHead and gate stay what they were, and the reasons
// say what it pushed had neither (prUnread; a rerun pushed nothing). A gate's run left going (gateLeft) reads the
// worktree it works in: batch-gate keys each result by its head and fails a run that ends on a changed worktree, so a push
// never passes by it. A change undone before it ends is one it can't see, so the repair is told to make none it won't
// push. Once the repair pushed, that run is no longer the branch's, and the reason that named it says so. A PR step that
// died, or a PR that isn't the batch's, is nothing a change to the branch can fix.
if (!ship && !prFailed) {
  ship = await openPr()
  if (!ship && prForeign) reasons.push(`the PR did not open: ${prWhy}`)
  else if (!ship && prWhy) {
    const refused = `the PR did not open: ${prWhy}`
    const going = gateLeft ? ` The gate's run at ${gateLeft.head} may still be going in that worktree${gateLeft.log ? `, logging to ${gateLeft.log}` : ''}. A change there, committed or not, fails it, which is fine once you push: its result counts for nothing then. Don't stop it or wait for it; with nothing to push, change nothing there, since its result still counts.` : ''
    const r = await repairPr(` The round has already stopped: nothing reviews or gates what you push, so change only what the refusal names.${going}`)
    const blocked = !!r && r.action === 'blocked'
    if (!blocked) {
      if (!r) prUnread = 'the repair of what refused the PR died, and anything it pushed had no review and no gate'
      else if (r.action !== 'rerun') prUnread = "the branch's last push, a repair of what refused the PR, had no review and no gate"
      ship = await openPr()
    }
    const at = prUnread && gateLeft ? reasons.indexOf(gateLeft.goesOn) : -1
    if (at >= 0) reasons[at] = `the gate had not finished, and its run no longer counts for the branch: the PR's repair ${r ? 'pushed' : 'died, and may have pushed,'} after it started`
    if (!ship) reasons.push(refused, blocked ? `its repair was blocked: ${r.why}` : `it still did not open after its repair: ${prWhy || 'the step died'}`)
    if (prUnread) reasons.push(prUnread)
  }
  if (ship && prBad) reasons.push(prBad)
}
// A round that stopped with its PR open still says there what the setting settled since.
if (ship && !landed && !prUntold && await tellPr()) reasons.push(prUntold)
// batch-land holds what it doesn't merge; the hold runs again after every land that didn't merge, whatever it said,
// pinned to the reviewed head. With no land it runs only after a batch-land --passed that gave no word that the PR
// passed: with BATCH_PASSED_READY=1 it may have marked the PR ready before it failed or died. One it couldn't hold, or
// that it found merged, goes by what it read: a merge after all takes the place of the land's reasons, or, with no
// land, of all the round waited on. Not after a PR that passed: batch-land --passed held it itself, and read that back,
// before it labeled it, and a hold now would undo the ready of BATCH_PASSED_READY=1.
if (ship && (landTried || passedTried) && !landed && !holdDone && !passedAs) {
  const h = await hold()
  if (!h || h.state === 'MERGED' || (!h.held && h.state !== 'CLOSED')) {
    const said = reasons.splice(landAt)
    afterHold(h, how, false)
    if (landed && !landTried) said.push(...yours.splice(0))
    if (!landed) reasons.splice(landAt, 0, ...said)
    else if (said.length) cleanup += `; before it merged: ${said.join('; ')}`
  }
}

const outcome = landed ? 'merged' : !ship ? 'failed' : waits().length ? 'escalated' : 'clean'
// What stopped the round may have come before its questions were answered: they are said either way.
if (onOwner.length && !reasons.includes(waitsWhy())) reasons.push(waitsWhy())
if (onOwner.length) measured.held.push('question')
if (reasons.some((x) => !onOwner.length || x !== waitsWhy())) measured.held.push('problem')
if (outcome === 'clean') measured.held.push('land-off')
let parents = null
if (landed) {
  parents = await command('parents', 'Ship', `batch-parents ${merged.join(' ')}`, { json: PARENTS, retry: false })
  if (!parents) cleanup = [cleanup, `the parent issues weren't checked: run batch-parents ${merged.join(' ')}`].filter(Boolean).join('; ')
  // Merged at the reviewed head, the integration worktree and local branch go: batch-branch removes them only when
  // GitHub says the PR merged from that branch at its local tip, never forced, and says why when it won't. A merge at a
  // head that wasn't reviewed keeps them, for the owner to look at. A refusal, or a dead step, is cleanup's.
  if (!unreviewed) {
    const rm = await command('remove merged', 'Ship', `batch-branch remove ${setup.branch} --merged ${ship.pr}`, { json: REMOVED, retry: false, wait: true })
    if (!rm || !rm.removed) cleanup = [cleanup, `the integration worktree and branch ${setup.branch} stay: ${rm ? rm.why || 'batch-branch gave no reason' : died('remove merged')}; remove them by hand (the runbook's After the run)`].filter(Boolean).join('; ')
  }
} else if (ship && conf.wt_free) {
  // A PR that waits keeps its worktree, and with BATCH_WT_FREE set not its build output: here, after the last step that
  // could need a build. The settings say what it runs, so no command line holds it. A failure, or a dead step, is
  // cleanup's: outcome is said already.
  const f = await command('free worktree', 'Ship', `batch-branch free ${setup.branch}`, { json: FREED, retry: false, wait: true })
  if (!f || !f.freed) cleanup = [cleanup, `the build output of ${setup.branch}'s worktree stays: ${f ? f.why || 'batch-branch gave no reason' : died('free worktree')}; free it by hand (batch-branch free ${setup.branch}, from the main checkout)`].filter(Boolean).join('; ')
}

return finish({
  ...common, outcome, reasons: waits(), draft: !!ship && !landed && reasons.length > 0, passed: !!passedAs, cleanup, pr: ship ? ship.pr : null, url: ship ? ship.url : null, reviewed_head: reviewedHead,
  merged_unreviewed: unreviewed || null,
  branch: setup.branch, lead, merged, stuck, queue_empty: sel.queue_empty,
  review: { ...totals, jev_dropped: jevDropped.length, disputed: disputed.length },
  parents, gate, ci,
  open_findings: sent(stillOpen),
  report: ship ? {
    reviewed_head: reviewedHead || null, merged_unreviewed: unreviewed || null, draft: !!ship && !landed && reasons.length > 0,
    passed_as: passedAs,
    open: sent(stillOpen), jev_dropped: sent(jevDropped), disputed: sent(disputed),
    more: { open: Math.max(0, stillOpen.length - FINDINGS_SENT), jev_dropped: Math.max(0, jevDropped.length - FINDINGS_SENT), disputed: Math.max(0, disputed.length - FINDINGS_SENT) },
  } : null,
})
