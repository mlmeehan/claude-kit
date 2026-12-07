export const meta = {
  name: 'batch',
  description: 'One round of a batch run: resolve the issues in scope, triage with Jev, build each in its own worktree into an integration branch (blockers first), review the whole branch, gate, open the PR, wait for CI, then land it or report the verdict to the owner',
  whenToUse: 'From an owner session, one workflow run per round, until the issues named are done: batch-runbook Rounds',
  phases: [
    { title: 'Select', detail: 'batch id, Jev check; named issues and the graph they reach, else the queue by priority' },
    { title: 'Triage', detail: 'brief, Jev triage set, Decider plus Jev decision set; questions go to the panel, and an issue too large is split' },
    { title: 'Build', detail: 'blockers first, capacity-gated; implement, test, self-review, merge to integration, clean up; issues answered meanwhile join' },
    { title: 'Review', detail: 'whole-branch slices covering every changed path, two lenses, refute plus Jev finding set' },
    { title: 'Fix', detail: 'confirmed findings, one issue at a time, reviewed again until none is left' },
    { title: 'Gate', detail: 'full gate and suite, again until it passes' },
    { title: 'Ship', detail: 'draft PR, CI fixed until green, then the merge (land on) or the verdict for the owner' },
  ],
}

// args: issue numbers as a slash command passes them ('48', '#48, 50'), a number or an array of them, nothing (the
// queue), or the object, also as JSON text: { batch: 'YYYY-MM-DD-k' (default: batch-id claims the next), issues: [n] (named: only they and what they reach), exclude: [n],
// base: 'origin/main' or a passed batch PR's branch, max: 10, parallel: 3,
// land: true (merge a clean batch through batch-land; false reports and stops) }
// Anything else is refused: a word it doesn't know ("48 don't land") would otherwise run with land on.
const ID = /^\d{4}-\d{2}-\d{2}-[1-9]\d*$/
const readArgs = (raw) => {
  const refuse = (why) => { throw new Error(`batch args: ${why}. Give issue numbers, or the object in the batch runbook's Starting a run`) }
  const numbers = (v, what) => [...new Set((Array.isArray(v) ? v : [v]).map((x) =>
    (typeof x === 'number' || typeof x === 'string') && /^#?[1-9]\d*$/.test(String(x)) ? Number(String(x).replace('#', '')) : refuse(`${what} holds ${JSON.stringify(x)}, not an issue number`)))]
  let v = raw === undefined || raw === null ? {} : raw
  if (typeof v === 'string') {
    const text = v.trim()
    if (/^[[{]/.test(text)) { try { v = JSON.parse(text) } catch { refuse('the JSON does not parse') } }
    else v = text ? { issues: text.split(/[\s,]+/).filter(Boolean) } : {}
  }
  if (Array.isArray(v) || typeof v !== 'object') v = { issues: v }
  const count = (x) => Number.isInteger(x) && x > 0
  const rules = {
    batch: (x) => typeof x === 'string' && ID.test(x), issues: () => true, exclude: () => true, max: count, parallel: count,
    base: (x) => typeof x === 'string' && /^[\w./-]+$/.test(x), land: (x) => typeof x === 'boolean',
  }
  const out = {}
  for (const [k, x] of Object.entries(v)) {
    if (!rules[k]) refuse(`unknown key ${JSON.stringify(k)}`)
    if (x === undefined || x === null) continue
    if (!rules[k](x)) refuse(`${k} can't be ${JSON.stringify(x)}`)
    out[k] = k === 'issues' || k === 'exclude' ? numbers(x, k) : x
  }
  return out
}
const A = readArgs(args)
// What the next round starts with (batch-next): as given, with its own id and base.
const { batch: _id, base: _base, ...NEXT } = A
const MAX = A.max || 10
const PAR = A.parallel || 3
const BASE = A.base || 'origin/main'
const ON = BASE === 'origin/main' ? '' : ` --on ${BASE}` // a round on an open PR's branch takes only what needs it
const NAMED = Array.isArray(A.issues) && A.issues.length > 0
// Each step's agent reads its section of the plugin's runbook first.
const RB = "your section of the batch runbook (run batch-runbook '<section>', with the section named below)"
// The owner's paths (a batch touching one passes, stays a draft and waits on the owner) come from the project's
// settings, BATCH_OWNER_PATHS, which batch-land holds as well: the Settings step reads them, since a workflow script
// reads no file.
let OWNER_PATHS = null
const MAX_FINDINGS = 8 // per lens and slice; more escalates
const CAP_TRIES = 7 // capacity waits of up to 540 s each
const CI_TRIES = 12 // CI waits of up to 540 s each
const FIX_ROUNDS = 3 // rounds of fixing one failure: the next time it fails, the batch stops
// batch-land's exits a change to the branch can clear (a moved head, a conflict, behind main, a failed check),
// and the one worth another try (not merged yet). 5 (the owner's paths) waits on the owner; the rest stop.
const LAND_FIX = [4, 6, 7, 8], LAND_RETRY = [3]

// Every step's prompt opens with a [batch-step ...] tag, which the plugin's hooks/batch-step.sh reads to place the
// step's card on the panel and the telemetry board (the runbook's Board). Each step runs as one of the plugin's role
// agents, named batch:<role>. The model and effort default to the role agent's own.
const ROLE = { 'batch-reader': ['opus', 'high'], 'batch-builder': ['opus', 'medium'], 'batch-gater': ['opus', 'medium'], 'batch-runner': ['sonnet', 'low'] }
const step = (prompt, o) => {
  const [m, e] = ROLE[o.agentType] || ['', '']
  const issue = (String(o.label).match(/#(\d+)/) || [])[1] || 0
  const tag = `[batch-step batch=${A.batch || 'unclaimed'} phase=${o.phase} label=${String(o.label).replace(/\s+/g, '_')} issue=${issue} model=${o.model || m} effort=${o.effort || e} parallel=${PAR}]`
  return agent(`${tag}\n${prompt}`, { ...o, agentType: `batch:${o.agentType}` })
}

// --- schemas ---------------------------------------------------------------
const S = (props, req) => ({ type: 'object', properties: props, required: req || Object.keys(props) })
const STR = { type: 'string' }, INT = { type: 'integer' }, BOOL = { type: 'boolean' }
const ARR = (items) => ({ type: 'array', items })
const OK = S({ ok: BOOL, line: STR })
const SETTINGS = S({ owner_paths: STR, jev: BOOL, gate: STR })
const SCOPE = S({
  order: ARR(S({ number: INT, title: STR, blocked_by: ARR(INT) })),
  parents: ARR(INT), skipped: ARR(S({ number: INT, why: STR })), queue_empty: BOOL,
})
const DECISION = S({ id: STR, kind: { type: 'string', enum: ['question', 'task'] }, question: STR, recommendation: STR, sources: ARR(STR) })
const TRIAGE = S({
  number: INT, title: STR, ready: BOOL, why: STR, brief: STR,
  files: ARR(STR), migration: BOOL, area: STR, size: { type: 'number' },
  decisions: ARR(DECISION), jev: { type: 'object' },
  parts: ARR(S({ title: STR, body: STR, after: ARR(INT) })), // too large: the sub-issues to file, `after` by their place in the list
})
const SPLIT = S({ created: ARR(INT) })
const DECIDE = S({
  number: INT,
  settled: ARR(S({ id: STR, answer: STR, sources: ARR(STR) })),
  escalate: ARR(S({ id: STR, question: STR, recommendation: STR, options: ARR(STR), why: STR })),
  jev: { type: 'object' },
})
const SETUP = S({ branch: STR, worktree: STR, head: STR })
const BUILD = S({
  number: INT, status: { type: 'string', enum: ['done', 'stuck'] }, leaf_branch: STR, worktree: STR,
  tests_run: ARR(STR), self_review_fixed: INT, open_notes: ARR(STR), summary: STR,
})
const MERGE = S({ merged: BOOL, conflict: BOOL, head: STR, notes: STR, cleaned: BOOL })
const LEAVES = S({ removed: ARR(STR), kept: ARR(S({ issue: INT, branch: STR })), left: ARR(STR) })
const LEDGER = S({ merged: ARR(INT), head: STR, removed: ARR(STR), kept: ARR(S({ issue: INT, branch: STR })), base_open_issues: ARR(INT) })
const SLICES = S({ slices: ARR(S({ id: STR, paths: ARR(STR), issues: ARR(INT), lines: INT })), changed_paths: ARR(STR), head: STR })
const FINDINGS = S({ findings: ARR(S({ file: STR, line: INT, issue: INT, finding: STR, why: STR })) })
const VERDICT = S({ refuted: BOOL, why: STR })
const JEVF = S({ keep: { type: 'string', enum: ['yes', 'no', 'unsettled'] }, kind: STR, raw: { type: 'object' } })
const FIX = S({ fixed: ARR(STR), not_fixed: ARR(S({ id: STR, why: STR })), head: STR })
const GATE = S({ passed: BOOL, lines: ARR(S({ line: STR, passed: BOOL })), failed: ARR(STR), blocked: STR, fixes: INT, notes: STR, head: STR })
const MAIN = S({ ok: BOOL, why: STR, head: STR, changed_paths: ARR(STR) })
const REPAIR = S({ action: { type: 'string', enum: ['fixed', 'rerun', 'blocked'] }, why: STR, head: STR })
const SHIP = S({ pr: INT, url: STR, head: STR })
const CI = S({ state: { type: 'string', enum: ['pass', 'fail', 'conflict', 'pending'] }, failed: ARR(STR), head: STR })
const LAND = S({ merged: BOOL, exit: INT, reason: STR })
const PARENTS = S({ closed: ARR(INT), left: ARR(STR) })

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
const claimed = await step(`You are one agent in the batch workflow. Read ${RB} first.
Section: Batch id. Run batch-id${A.batch ? ` --claim ${A.batch}` : ''} and return the id it printed, alone, as line (its error when it failed), ok true only when it exited 0. Run it once.`,
  { agentType: 'batch-runner', label: 'batch id', phase: 'Select', schema: OK, model: 'haiku', effort: 'low' })
const id = claimed && claimed.ok ? claimed.line.trim() : ''
if (!ID.test(id) || (A.batch && A.batch !== id)) return { batch: A.batch || null, outcome: 'failed', step: 'batch id', reasons: [claimed ? claimed.line : 'the batch id step died'] }
A.batch = id
log(`batch ${id}`)
const conf = await twice(() => step(`You are one agent in the batch workflow, batch ${A.batch}. Read ${RB} first.
Section: Settings. Run batch-settings and return its JSON as it printed it.`,
  { agentType: 'batch-runner', label: 'settings', phase: 'Select', schema: SETTINGS, model: 'haiku', effort: 'low' }))
try { OWNER_PATHS = conf && conf.owner_paths ? new RegExp(conf.owner_paths) : null } catch { OWNER_PATHS = null }
if (!OWNER_PATHS) return { batch: A.batch, outcome: 'failed', step: 'settings', reasons: [conf ? `BATCH_OWNER_PATHS isn't a regular expression: ${conf.owner_paths}` : 'the settings step died'] }
if (!conf.gate) return { batch: A.batch, outcome: 'failed', step: 'settings', reasons: ['the project sets no gate: set BATCH_GATE in .claude/batch.env to the command its CI runs'] }
// Jev is optional and off unless the settings turn it on: then a check makes sure it answers.
const jevCheck = conf.jev ? await step(`You are one agent in the batch workflow, batch ${A.batch}. Read ${RB} first.
Section: Jev check. Run batch-jev --probe and return ok true only when it exited 0.`,
  { agentType: 'batch-runner', label: 'jev check', phase: 'Select', schema: OK, model: 'haiku', effort: 'low' }) : null
const JEV = !!(jevCheck && jevCheck.ok)
if (conf.jev && !JEV) log('Jev is unavailable: this run follows each section\'s no-Jev rule')
const CTX = `You are one agent in the batch workflow, batch ${A.batch}. Read ${RB} first: it holds the rules for your step, and the section to follow is named below. Run GitHub's CLI as batch-gh, never plain gh. Never merge to main yourself, never push main.${JEV ? '' : ' Jev is off this run: skip every Jev call and follow your section\'s no-Jev rule.'}`

// A value as one single-quoted argument: a plain command, which a worktree-isolated session's Bash allows.
const sq = (v) => `'${(typeof v === 'string' ? v : JSON.stringify(v)).replace(/'/g, "'\\''")}'`
const command = (label, ph, cmd) => twice(async () => {
  const r = await step(`${CTX}
Section: Panel. Run exactly this one command, its argument unchanged, and return what it printed as line, ok true only when it exited 0:
${cmd}`, { agentType: 'batch-runner', label, phase: ph, schema: OK, model: 'haiku', effort: 'low' })
  return r && r.ok ? r : null
})
const pn = await command('panel', 'Select', `batch-panel up${NAMED ? ` --issues ${A.issues.join(' ')}` : ''}`)
log(pn ? `panel: ${pn.line.trim()}` : "the panel didn't start: run batch-panel up")
// finish: the round's result, recorded on the panel. An issue that got nowhere counts against it there, and a second
// time becomes a question, so no issue is tried for ever.
const unasked = [], failing = []
const short = (x) => String(x).slice(0, 300)
const finish = async (result) => {
  const stuckNow = [...failing, ...unasked.map((u) => ({ number: u.issue, why: 'its questions did not reach the panel' })), ...(result.stuck || [])].map((x) => ({ number: x.number, why: short(x.why) }))
  const rec = await command('round', 'Ship', `batch-panel round ${sq({ batch: A.batch, outcome: result.outcome, pr: result.pr || null, url: result.url || null, merged: result.merged || [], reasons: (result.reasons || []).map(short), stuck: stuckNow })}`)
  const then = result.outcome === 'failed' ? 'Stop here and tell the owner why: a failed round starts no other.'
    : `Now run batch-next --args ${sq(NEXT)} and do what it says (batch-runbook Rounds): start the next round, wait in the background, or finish.`
  return { ...result, unasked, recorded: !!rec, next_args: NEXT, next: `${unasked.length ? 'First put each of unasked on the panel with batch-panel ask. ' : ''}${then}` }
}

const sel = NAMED
  ? await step(`${CTX}
Section: Scope. Run batch-scope --named ${A.issues.join(' ')}${(A.exclude || []).length ? ` --exclude ${A.exclude.join(' ')}` : ''}${ON} --max 98 and return its JSON as it printed it.`,
    { agentType: 'batch-runner', label: 'scope', phase: 'Select', schema: SCOPE, model: 'sonnet', effort: 'low' })
  : await step(`${CTX}
Section: Selection. Rank up to ${MAX + 6} queue issues, then run batch-scope --ranked <them, in rank order>${(A.exclude || []).length ? ` --exclude ${A.exclude.join(' ')}` : ''}${ON} --max ${MAX} and return its JSON as it printed it, with the issues you passed over added to skipped.`,
    { agentType: 'batch-reader', label: 'select', phase: 'Select', schema: SCOPE, model: 'sonnet', effort: 'medium' })
if (!sel) return finish({ batch: A.batch, outcome: 'failed', step: NAMED ? 'scope' : 'select', reasons: ['it died'] })
if (!sel.order.length) return finish({ batch: A.batch, outcome: 'nothing', queue_empty: sel.queue_empty, skipped: sel.skipped, parents: sel.parents })
log(`${sel.order.length} in build order; ${sel.skipped.length} skipped${NAMED ? ` (scope of ${A.issues.map((n) => '#' + n).join(' ')})` : ''}`)
const blockersOf = Object.fromEntries(sel.order.map((c) => [c.number, c.blocked_by || []]))

// What earlier rounds, or a run that died, left unfinished: the next build of an issue starts from it.
const leaves = await twice(() => step(`${CTX}
Section: Leftovers. Run batch-leaf leftovers ${A.batch} and return its JSON as it printed it.`,
  { agentType: 'batch-runner', label: 'leftovers', phase: 'Select', schema: LEAVES, model: 'haiku', effort: 'low' }))
if (!leaves) log('the leftovers step died: no build starts from an earlier one')
const earlierOf = (n) => (leaves ? leaves.kept : []).filter((k) => k.issue === n).map((k) => k.branch)

// --- Triage + Decide ---------------------------------------------------------
phase('Triage')
// One per issue triaged: its triage, its Decider's answers, and its open questions.
const issues = []
const splits = []

// The owner's questions: what only the owner can do or supply, what the Decider escalated or left unanswered (all of it when
// it died), and an issue triage found nothing to build in.
const questionsOf = ({ t, d }) => {
  if (!t.ready) return [{ id: 'not-ready', kind: 'notready', question: `Triage found nothing to build: ${t.why}`, options: ['Close the issue', 'Build it anyway'], recommendation: '', why: '' }]
  const tasks = t.decisions.filter((x) => x.kind === 'task').map((x) => ({ ...x, why: 'only you can do it' }))
  const choices = t.decisions.filter((x) => x.kind !== 'task')
  if (!choices.length) return tasks
  if (!d) return [...tasks, ...choices.map((x) => ({ ...x, why: 'the Decider died' }))]
  const answered = new Set([...d.settled, ...d.escalate].map((x) => x.id))
  return [...tasks, ...d.escalate, ...choices.filter((x) => !answered.has(x.id)).map((x) => ({ ...x, why: 'the Decider left it unanswered' }))]
}

const triageOne = async (c) => {
  const n = c.number // the issue the script chose, never the number an agent reported
  const t = await twice(() => step(`${CTX}
Section: Triage. Triage issue #${n} (${c.title}) against ${BASE}: verify its claim, write the brief, list the files it will touch, its open decisions and what only the owner can do or supply${JEV ? ', and ask Jev the triage set' : ''}. If it is too large, return the sub-issues to split it into as parts. Start from the brief saved on the issue, if there is one, and save yours there.`,
    { agentType: 'batch-reader', label: `triage #${n}`, phase: 'Triage', schema: TRIAGE, effort: 'high' }))
  const s = { c, t, d: null, open: [], split: false }
  if (!t) { failing.push({ number: n, why: 'its triage died' }); return s }
  if (t.ready && t.parts.length > 1) {
    s.split = true
    const made = await twice(() => step(`${CTX}
Section: Split. Issue #${n} (${c.title}) is too large for one build: file these sub-issues under it, in order, and return every sub-issue's number.
Parts: ${JSON.stringify(t.parts)}`, { agentType: 'batch-runner', label: `split #${n}`, phase: 'Triage', schema: SPLIT, model: 'sonnet', effort: 'medium' }))
    if (made && made.created.length) splits.push({ number: n, into: made.created })
    else failing.push({ number: n, why: 'it is too large, and splitting it failed' })
    return s
  }
  const choices = t.ready ? t.decisions.filter((x) => x.kind !== 'task') : []
  if (choices.length) {
    s.d = await step(`${CTX}
Section: Decider. Answer issue #${n}'s open decisions from the repo's sources, with quotes${JEV ? ', and ask Jev the decision set for each' : ''}.
Decisions: ${JSON.stringify(choices)}`,
      { agentType: 'batch-reader', label: `decide #${n}`, phase: 'Triage', schema: DECIDE, effort: 'high' })
  }
  // Saved on the issue, so a later round doesn't decide it again, or otherwise.
  if (s.d && s.d.settled.length) {
    const of = Object.fromEntries(choices.map((x) => [x.id, x.question]))
    const saved = await command(`settle #${n}`, 'Triage', `batch-panel decided --issue ${n} --answers ${sq(s.d.settled.map((x) => ({ id: x.id, question: of[x.id] || '', answer: x.answer, sources: x.sources })))}`)
    if (!saved) log(`#${n}: the Decider's answers weren't saved on the issue`)
  }
  s.open = questionsOf(s)
  if (s.open.length) {
    const items = s.open.map((q) => ({ id: q.id, kind: q.kind || 'question', question: q.question, options: q.options || [], recommendation: q.recommendation || '', why: q.why || '' }))
    const sent = await command(`ask #${n}`, 'Triage', `batch-panel ask --issue ${n} --batch ${A.batch} --title ${sq(c.title)} --questions ${sq(items)}`)
    if (!sent) unasked.push({ issue: n, title: c.title, questions: items })
  }
  return s
}

// Choose, in build order: no question open, its in-batch blockers chosen, at most one migration. The rest wait. An issue
// sharing a file with one chosen before it builds after it (after), from the integration tip that holds its change:
// built side by side, edits to a hub file often conflict at the merge, and a later round costs its own triage, review,
// gate and CI. Lockfiles aren't shared files: a merge regenerates them.
// admitMore adds to a pick and never takes back what it holds, so an issue answered while the round builds (lateJoin)
// joins without moving one already building.
const LOCKFILE = /(^|\/)(Cargo\.lock|package-lock\.json|pnpm-lock\.yaml|yarn\.lock)$/
const freshPick = () => ({ chosen: [], fileOwners: {}, migrations: 0 })
const admitMore = (p) => {
  const added = [], dropped = []
  const inRound = new Set(p.chosen.map((x) => x.number))
  for (const { c, t, d, open, split } of issues) {
    const n = c.number
    if (inRound.has(n)) continue
    if (!t) { dropped.push({ number: n, why: 'triage died' }); continue }
    if (split) { dropped.push({ number: n, why: 'too large: split into sub-issues' }); continue }
    if (open.length) { dropped.push({ number: n, why: "waits on the owner's answer" }); continue }
    const waitsOn = blockersOf[n] || []
    const missing = waitsOn.filter((b) => !inRound.has(b))
    if (missing.length) { dropped.push({ number: n, why: `waits on ${missing.map((b) => '#' + b).join(', ')}, not in this round` }); continue }
    if (p.chosen.length >= MAX) { dropped.push({ number: n, why: 'round full' }); continue }
    if (t.migration && p.migrations >= 1) { dropped.push({ number: n, why: 'second migration' }); continue }
    const shared = t.files.filter((f) => !LOCKFILE.test(f))
    const after = [...new Set(shared.flatMap((f) => p.fileOwners[f] || []))].filter((k) => !waitsOn.includes(k)).sort((a, b) => a - b)
    shared.forEach((f) => { (p.fileOwners[f] = p.fileOwners[f] || []).push(n) })
    if (t.migration) p.migrations++
    const entry = { ...t, number: n, title: c.title, blocked_by: waitsOn, after, settled: d ? d.settled : [], jev_decide: d ? d.jev : null }
    p.chosen.push(entry); added.push(entry); inRound.add(n)
  }
  return { added, dropped }
}
const choose = () => { const p = freshPick(); const { dropped } = admitMore(p); return { p, chosen: p.chosen, dropped } }

// Triage goes on down the order, a round's worth at a time, until the round is at least half full: questions and
// overlaps can empty a first helping.
let picked = { p: freshPick(), chosen: [], dropped: [] }
for (let at = 0; at < sel.order.length && picked.chosen.length < Math.ceil(MAX / 2);) {
  const wave = sel.order.slice(at, at + MAX + 2)
  at += wave.length
  const got = await parallel(wave.map((c) => () => triageOne(c)))
  issues.push(...got.map((s, i) => s || { c: wave[i], t: null, d: null, open: [], split: false }))
  picked = choose()
}
const pick = picked.p
const chosen = pick.chosen // grows as answered issues join (lateJoin); what is in it stays
const dropped = [...picked.dropped]
const waitingOf = () => issues.filter((s) => s.t && !s.split && s.open.length).map((s) => ({ number: s.c.number, title: s.c.title, questions: s.open.length }))
const waitingOn = waitingOf()
const triageOf = () => issues.filter((s) => s.t).map((s) => ({ number: s.c.number, jev: s.t.jev, decide_jev: s.d ? s.d.jev : null }))
const common = { batch: A.batch, dropped, waiting: waitingOn, splits, skipped: sel.skipped, triage: triageOf() }
if (waitingOn.length) log(`questions on the panel for ${waitingOn.map((x) => '#' + x.number).join(' ')}: the rest builds meanwhile, and each joins once answered`)
if (splits.length) log(`split ${splits.map((x) => `#${x.number} into ${x.into.map((k) => '#' + k).join(' ')}`).join('; ')}`)

// lateJoin: the waiting issues the owner has answered on the panel since, triaged again (triage reads the answers in
// ## Decided) and added to the round where they fit beside what it holds (Owner questions). Returns those added.
let joins = 0
const lateJoin = async (ph) => {
  const asked = waitingOn.map((x) => x.number)
  if (!asked.length || chosen.length >= MAX) return []
  joins++
  const r = await command(`answers r${joins}`, ph, `batch-panel answered --issues ${asked.join(' ')}`)
  let ready = []
  try { ready = r ? JSON.parse(r.line).answered.filter((n) => asked.includes(n)) : [] } catch { ready = [] }
  if (!ready.length) return []
  const again = await parallel(ready.map((n) => () => triageOne(issues.find((x) => x.c.number === n).c)))
  ready.forEach((n, i) => {
    const at = issues.findIndex((x) => x.c.number === n)
    issues[at] = again[i] || { c: issues[at].c, t: null, d: null, open: [], split: false }
  })
  const { added, dropped: still } = admitMore(pick)
  dropped.splice(0, dropped.length, ...still)
  waitingOn.splice(0, waitingOn.length, ...waitingOf())
  common.triage = triageOf()
  const joined = added.map((x) => '#' + x.number)
  log(`answered on the panel: ${ready.map((n) => '#' + n).join(' ')}; ${joined.length ? `${joined.join(' ')} join${joined.length === 1 ? 's' : ''} the round` : 'none fits this round'}`)
  return added
}
// Answers given while the rest was triaged count before anything builds.
await lateJoin('Triage')
log(`chosen ${chosen.map((c) => '#' + c.number).join(' ') || 'none'}; ${dropped.length} left for a later round`)
const ordered = chosen.filter((c) => c.after.length)
if (ordered.length) log(`sharing files, built in turn: ${ordered.map((c) => `#${c.number} after ${c.after.map((k) => '#' + k).join(' ')}`).join('; ')}`)
if (!chosen.length) return finish({ ...common, outcome: 'nothing' })

// --- Build -------------------------------------------------------------------
phase('Build')
const lead = chosen[0].number
const setup = await step(`${CTX}
Section: Integration branch. Create branch ${lead}-batch-${A.batch} from ${BASE} in its own worktree; reuse both when they already exist. Don't push it: the first merge does.`,
  { agentType: 'batch-runner', label: 'integration branch', phase: 'Build', schema: SETUP, model: 'sonnet', effort: 'low' })
if (!setup) return finish({ ...common, outcome: 'failed', step: 'integration branch', reasons: ['the integration branch step died'] })

// Each issue's merge outcome, which the issues it blocks wait on.
const mergedOf = {}, settle = {}
const track = (list) => list.forEach((c) => { mergedOf[c.number] = new Promise((r) => { settle[c.number] = r }) })
let running = 0
const buildOne = async (t) => {
  const n = t.number
  let merged = false
  try {
    const blockerResults = await Promise.all(t.blocked_by.map((b) => mergedOf[b]))
    const failedBlocker = t.blocked_by.find((_b, i) => !blockerResults[i])
    if (failedBlocker) return { number: n, status: 'stuck', why: `blocker #${failedBlocker} didn't merge` }
    // What shares a file with it goes first, merged or not: it builds on what merged, and one that failed holds nothing.
    const afterResults = await Promise.all(t.after.map((k) => mergedOf[k]))
    const before = t.after.filter((_k, i) => afterResults[i])
    await acquire()
    let b = null
    try {
      let cap = null
      for (let i = 0; i < CAP_TRIES && !(cap && cap.ok); i++) {
        cap = await serialCap(() => step(`${CTX}
Section: Capacity. Run batch-capacity --wait --reserve ${running} and return its last line, ok true only when it exited 0.`,
          { agentType: 'batch-runner', label: `capacity #${n}`, phase: 'Build', schema: OK, model: 'haiku', effort: 'low' }))
        if (cap && cap.ok) running++
      }
      if (!cap || !cap.ok) return { number: n, status: 'stuck', why: 'no capacity' }
      try {
        b = await step(`${CTX}
Section: Build. Build issue #${n} (${t.title}) in its own worktree on local branch batch-${A.batch}/leaf-${n} from ${setup.branch}'s tip. Test-first; run only new or directly affected tests; review your own diff in this same context against the issue and the project's conventions, fix what you find, and commit. Do not merge.
Brief:\n${t.brief}
Settled decisions: ${JSON.stringify(t.settled)}${before.length ? `\nShares files with ${before.map((k) => '#' + k).join(', ')}, merged into ${setup.branch} before this build: build on their changes there (Build, Shared files).` : ''}${earlierOf(n).length ? `\nAn earlier try at it is on ${earlierOf(n).join(', ')}, local and unreviewed: continue from it where it is sound (Build, An earlier try), and say in your summary what you took.` : ''}`,
          { agentType: 'batch-builder', label: `build #${n}`, phase: 'Build', schema: BUILD })
      } finally { running-- }
    } finally { release() }
    if (!b || b.status !== 'done') return { number: n, status: 'stuck', why: b ? b.summary : 'the build died' }
    const leaf = `batch-${A.batch}/leaf-${n}`
    const m = await serialMerge(async () => {
      const first = await step(`${CTX}
Section: Merge to integration. Merge ${leaf} into ${setup.branch} (worktree ${setup.worktree}) with --no-ff and the subject "GH #${n}: ${t.title}". On a conflict, abort and return conflict true. Then push ${setup.branch}, and run batch-leaf clear ${A.batch} ${n} --into ${setup.branch}.`,
        { agentType: 'batch-runner', label: `merge #${n}`, phase: 'Build', schema: MERGE, model: 'sonnet', effort: 'medium' })
      if (!first || !first.conflict) return first
      return step(`${CTX}
Section: Resolve. Merge ${leaf} into ${setup.branch} (worktree ${setup.worktree}) with --no-ff and the subject "GH #${n}: ${t.title}", resolving the conflict, rerun both sides' directly affected tests, push, then run batch-leaf clear ${A.batch} ${n} --into ${setup.branch}. Abort and return merged false if it can't be resolved.`,
        { agentType: 'batch-builder', label: `resolve #${n}`, phase: 'Build', schema: MERGE })
    })
    merged = !!(m && m.merged)
    return { number: n, status: merged ? 'merged' : 'stuck', why: merged ? '' : (m ? m.notes : 'the merge step died') }
  } finally { settle[n](merged) }
}
track(chosen)
const built = await pipeline([...chosen], buildOne)
// Until the review starts, an issue answered meanwhile joins and builds; the round reviews them all together.
for (let more = await lateJoin('Build'); more.length; more = await lateJoin('Build')) {
  track(more)
  built.push(...await pipeline(more, buildOne))
}

// What merged comes from the branch itself; a leaf left over gives up its worktree but keeps its work.
const ledger = await twice(() => step(`${CTX}
Section: Ledger. In ${setup.worktree}, list the issues the first-parent "GH #<n>:" merge subjects of ${BASE}..${setup.branch} name, the branch's head, and the open issues behind "GH #<n>:" commits in origin/main..${BASE}; then run batch-leaf sweep ${A.batch} --into ${setup.branch}, and return its kept, and its removed and left together as removed.`,
  { agentType: 'batch-runner', label: 'ledger', phase: 'Build', schema: LEDGER, model: 'sonnet', effort: 'low' }))
const chosenNums = chosen.map((c) => c.number)
const merged = ledger ? ledger.merged.filter((n) => chosenNums.includes(n)) : built.filter((x) => x && x.status === 'merged').map((x) => x.number)
if (!ledger) reasons.push('the ledger step died: what merged and the leftover worktrees are unchecked')
const keptOf = (n) => ((ledger ? ledger.kept : []).find((k) => k.issue === n) || {}).branch
const stuck = chosenNums.filter((n) => !merged.includes(n)).map((n) => ({ number: n, why: ((built.find((x) => x && x.number === n)) || {}).why || 'not merged', ...(keptOf(n) ? { branch: keptOf(n) } : {}) }))
if (stuck.length) log(`not merged: ${stuck.map((x) => '#' + x.number + (x.branch ? ` (kept as ${x.branch})` : '')).join(' ')}`)
if (!merged.length) {
  // The branch was never pushed, so origin has nothing that marks the lead issue as taken (batch-scope).
  await step(`${CTX}
Section: Nothing merged. Remove the empty integration branch ${setup.branch} and its worktree ${setup.worktree}, unless the branch holds a commit past ${BASE}.`,
    { agentType: 'batch-runner', label: 'remove branch', phase: 'Build', schema: OK, model: 'haiku', effort: 'low' })
  return finish({ ...common, outcome: 'nothing', stuck })
}
if (ledger && ledger.base_open_issues.length) yours.push(`stacked on ${BASE}, which carries open issues ${ledger.base_open_issues.map((n) => '#' + n).join(' ')}: its batch hasn't merged`)

// --- Review (whole branch) -----------------------------------------------------
const issuesById = Object.fromEntries(chosen.map((c) => [c.number, c]))
// Readers read the batch's code: the session's own checkout is another branch.
const READ = `Read the code in the integration worktree ${setup.worktree} or with git show ${setup.branch}:<path>, never the session's checkout.`
const jevDropped = []

const verify = async (f, tag) => {
  const refute = (label, extra) => step(`${CTX}
Section: Refute. Try to refute this finding on ${setup.branch}${extra}; default to refuted=true when unsure. ${READ}
Finding: ${JSON.stringify(f)}`, { agentType: 'batch-reader', label, phase: 'Review', schema: VERDICT, effort: 'medium' })
  const [r1, j] = await Promise.all([
    refute(`refute ${tag}`, ''),
    JEV ? step(`${CTX}
Section: Jev finding. Ask Jev the finding set about this finding and return the route. Run exactly this one command:
batch-jev --set finding --state ${sq({ finding: { text: f.finding, file: f.file, line: f.line }, issue: { title: issuesById[f.issue] ? issuesById[f.issue].title : '' } })}
Finding: ${JSON.stringify(f)}`, { agentType: 'batch-runner', label: `jev ${tag}`, phase: 'Review', schema: JEVF, model: 'haiku', effort: 'low' }) : null,
  ])
  // A dead refuter refutes nothing: the finding stands. The second refuter runs only when the first refuted.
  let real = !r1 || !r1.refuted
  if (!real) {
    const r2 = await refute(`refute2 ${tag}`, '; read the code at the line yourself')
    real = !r2 || !r2.refuted
  }
  const keep = j ? j.keep : 'unsettled'
  if (real && keep === 'no') jevDropped.push(f)
  return { ...f, id: tag, confirmed: real && keep !== 'no', jev: j }
}

// Reviewed again until nothing is found, then gated and through CI the same way.
// The limit is on one failure coming back, wherever the rounds between went: two fixes undoing each other stop too.
const seenOf = {}
let blockedBy = ''
const giveUp = (kind, ids) => {
  const over = [...new Set(ids.length ? ids : ['it'])].filter((x) => (seenOf[`${kind} ${x}`] = (seenOf[`${kind} ${x}`] || 0) + 1) > FIX_ROUNDS)
  if (over.length) blockedBy = `${kind}: ${over.join(', ')} still failed after ${FIX_ROUNDS} rounds of fixing`
  return over.length > 0
}
const same = (x, y) => !!x && !!y && x.length >= 7 && y.length >= 7 && (x.startsWith(y) || y.startsWith(x))
// The owner's-list paths the batch changes: as of the last merge of main, plus what each review since then read, so a fix
// made after that merge (the gate's, CI's) counts too.
const ownerPaths = new Set()
const noteOwned = (paths) => paths.filter((p) => OWNER_PATHS.test(p)).forEach((p) => ownerPaths.add(p))
const totals = { rounds: 0, found: 0, confirmed: 0 }
const disputed = [] // findings a fixer disputed and a refuter then refuted
let reviewedHead = null // the tip the last review read
let round = 0
let redo = [] // slices whose lens found more than it may report: read again in full

// reviewOnce: one round over what the branch changed since the last one, every slice through both lenses. Returns the
// confirmed findings, or null when the review couldn't be done.
const reviewOnce = async () => {
  round++
  const ph = round === 1 ? 'Review' : 'Fix'
  const what = !reviewedHead ? `Split the diff of ${setup.branch} against ${BASE} into slices of about 1,500 changed lines by area, and list every changed path.`
    : `Split only what ${setup.branch} gained since ${reviewedHead}, as for round 1, and list every path that changed: the section says how to read a merge of origin/main.`
  const scope = await twice(() => step(`${CTX}
Section: Review slices. ${what} Return the branch tip you read as head. ${READ}`,
    { agentType: 'batch-reader', label: round === 1 ? 'slices' : `slices r${round}`, phase: ph, schema: SLICES, model: 'sonnet', effort: 'medium' }))
  if (!scope) { blockedBy = `review round ${round} could not slice the diff`; return null }
  noteOwned(scope.changed_paths)
  // A path no slice covers is reviewed in a slice of its own.
  const sliced = new Set(scope.slices.flatMap((x) => x.paths))
  const rest = scope.changed_paths.filter((p) => !sliced.has(p) && !scope.slices.some((x) => x.paths.some((q) => q.endsWith('/') && p.startsWith(q))))
  const since = reviewedHead
  const slices = [...scope.slices.map((x) => ({ ...x, since })), ...(rest.length ? [{ id: 'rest', paths: rest, issues: merged, since }] : []), ...redo.map((x) => ({ ...x, id: `${x.id}again` }))]
  redo = []
  let dead = false
  const found = await pipeline(
    slices,
    (x) => parallel(['spec', 'standards'].map((lens) => () => twice(() => step(`${CTX}
Section: Review, the ${lens} lens. Review slice ${x.id} of ${setup.branch} ${x.since ? `since ${x.since}` : `against ${BASE}`}: paths ${JSON.stringify(x.paths)}; issues ${JSON.stringify(x.issues.map((n) => ({ n, title: issuesById[n] ? issuesById[n].title : '' })))}. Round ${round}. Report at most ${MAX_FINDINGS} findings, the most severe first. ${READ}`,
      { agentType: 'batch-reader', label: `${lens} ${x.id} r${round}`, phase: ph, schema: FINDINGS, effort: 'high' })))),
    (rs, x) => {
      if (!rs || rs.some((r) => !r)) { dead = true; return [] }
      if (rs.some((r) => r.findings.length >= MAX_FINDINGS)) redo.push(x)
      // One verification per distinct finding: the same text at the same line from both lenses counts once.
      const all = rs.flatMap((r) => r.findings.slice(0, MAX_FINDINGS))
      return [...new Map(all.map((f) => [`${f.file}:${f.line}:${f.finding.trim().toLowerCase()}`, f])).values()]
    },
    (fs, x) => parallel(fs.map((f, i) => () => verify(f, `${x.id}.${i} r${round}`))),
  )
  if (dead || found.some((x) => !x)) { blockedBy = `review round ${round} lost a reviewer twice, so part of the branch is unreviewed`; return null }
  reviewedHead = scope.head
  const all = found.flat().filter(Boolean)
  const confirmed = all.filter((f) => f.confirmed)
  totals.rounds = round
  totals.found += all.length
  totals.confirmed += confirmed.length
  log(`review round ${round}: ${all.length} findings, ${confirmed.length} confirmed`)
  return confirmed
}

// reviewClean: review and fix until a round leaves nothing open; false when it can't get there.
const reviewClean = async () => {
  let open = []
  for (;;) {
    const confirmed = await reviewOnce()
    if (!confirmed) return false
    open = [...open, ...confirmed]
    if (!open.length) {
      if (!redo.length) return true
      if (giveUp('review', redo.map((x) => `slice ${x.id}`))) return false
      continue
    }
    if (giveUp('review', open.map((f) => f.file))) return false
    const byIssue = {}
    open.forEach((f) => { (byIssue[f.issue] = byIssue[f.issue] || []).push(f) })
    const left = []
    for (const n of Object.keys(byIssue)) {
      const mine = byIssue[n]
      const fix = await step(`${CTX}
Section: Fix. On ${setup.branch} (worktree ${setup.worktree}), fix these confirmed findings for issue #${n}, run the directly affected tests, commit as "GH #${n}: review fixes" and push.
Findings: ${JSON.stringify(mine.map(({ id, file, line, finding, why }) => ({ id, file, line, finding, why })))}`,
        { agentType: 'batch-builder', label: `fix #${n}`, phase: 'Fix', schema: FIX })
      if (!fix) { left.push(...mine); continue }
      // The fixer may call a finding wrong: a refuter decides.
      for (const nf of fix.not_fixed) {
        const f = mine.find((x) => x.id === nf.id)
        if (!f) { left.push({ id: nf.id, file: `#${n}`, line: 0, issue: Number(n), finding: nf.why, why: 'left unfixed' }); continue }
        const v = await step(`${CTX}
Section: Refute. The fixer says this confirmed finding on ${setup.branch} is wrong: is the fixer right? refuted is true only if so; when unsure, false. ${READ}
Finding: ${JSON.stringify({ file: f.file, line: f.line, finding: f.finding, why: f.why })}
The fixer: ${nf.why}`, { agentType: 'batch-reader', label: `refute dispute ${f.id}`, phase: 'Fix', schema: VERDICT, effort: 'medium' })
        if (v && v.refuted) disputed.push(f)
        else left.push({ ...f, why: `${f.why} A fixer disputed it and was overruled: ${nf.why}` })
      }
    }
    open = left
  }
}

// repair: a builder-grade step that clears a failure of CI or the merge; null when it died.
const repair = (label, what) => step(`${CTX}
Section: Repair. On ${setup.branch} (worktree ${setup.worktree}): ${what}`,
  { agentType: 'batch-gater', label, phase: 'Ship', schema: REPAIR, effort: 'medium' })

// mergeMain: origin/main merged into the branch, whose tip it returns; null when it couldn't be.
const mergeMain = async () => {
  const m = await twice(() => step(`${CTX}
Section: Merge main. Bring ${setup.branch} (worktree ${setup.worktree}) up to date with origin/main.`,
    { agentType: 'batch-gater', label: 'merge main', phase: 'Gate', schema: MAIN, effort: 'medium' }))
  if (m && m.ok) {
    // The branch's own changes once it holds main, which replace what the reviews read so far: a review of the merge can
    // count main's own changes as the batch's.
    if (m.changed_paths && m.changed_paths.length) {
      ownerPaths.clear()
      noteOwned(m.changed_paths)
    }
    return m.head
  }
  blockedBy = `main could not be merged in: ${m ? m.why : 'the step died'}`
  return null
}

let gate = null, ship = null, ci = null, land = null, landed = false, cleanup = ''
const openPr = () => twice(() => step(`${CTX}
Section: PR. Open the batch PR, as a draft, from ${setup.branch} to main closing ${JSON.stringify(merged)}, its title one imperative sentence for the batch, with each issue's Acceptance and the batch's DECISIONS; return the one already open from that branch if there is one.
Settled decisions: ${JSON.stringify(chosen.filter((c) => merged.includes(c.number)).map((c) => ({ n: c.number, settled: c.settled })))}
Not merged this batch: ${JSON.stringify(stuck)}`,
  { agentType: 'batch-runner', label: 'pr', phase: 'Ship', schema: SHIP, model: 'sonnet', effort: 'medium' }))

// --- Review, Fix, Gate and Ship: round until green -------------------------------
// green: one pass from an unreviewed tip (dirty) to green CI; false when it can't get there. Each step that changes the
// branch sends it back through the review, and a tip the gate didn't pass back through the gate. Each gate runs on a
// branch that holds origin/main, so its tests run on what would merge.
let dirty = true
const green = async () => {
  let merges = 0 // merges of main since the last gate, capped so a busy main can't keep the gate waiting
  for (;;) {
    if (dirty) {
      phase(round ? 'Fix' : 'Review')
      if (!(await reviewClean())) return false
      dirty = false
    }
    if (!(gate && gate.passed && same(gate.head, reviewedHead))) {
      phase('Gate')
      if (merges < FIX_ROUNDS) {
        const head = await mergeMain()
        if (!head) return false
        if (!same(head, reviewedHead)) { merges++; dirty = true; continue }
      }
      merges = 0
      gate = await step(`${CTX}
Section: Gate. In ${setup.worktree}, run the full gate and suite once, fix what fails (two tries), and push.`,
        { agentType: 'batch-gater', label: 'gate', phase: 'Gate', schema: GATE, effort: 'medium' })
      if (gate && gate.blocked) { blockedBy = `gate: ${gate.blocked}`; return false }
      if ((!gate || !gate.passed) && giveUp('gate', gate ? gate.failed : ['the step died'])) return false
      if (!gate || !same(gate.head, reviewedHead)) {
        if (gate && gate.passed && giveUp('gate', [`it kept moving ${setup.branch}`])) return false
        dirty = true
        continue
      }
      if (!gate.passed) continue
    }
    phase('Ship')
    ship = ship || await openPr()
    if (!ship) { blockedBy = 'the PR did not open'; return false }
    for (;;) {
      ci = null
      for (let i = 0; i < CI_TRIES && !(ci && ci.state !== 'pending'); i++) {
        ci = await step(`${CTX}
Section: CI. Wait on PR #${ship.pr}'s checks and return their state.`,
          { agentType: 'batch-runner', label: 'ci', phase: 'Ship', schema: CI, model: 'haiku', effort: 'low' })
      }
      if (!ci) { blockedBy = 'the CI step died'; return false }
      if (ci.state === 'pending') { blockedBy = 'CI had not finished'; return false }
      if (!same(ci.head, reviewedHead)) {
        if (giveUp('CI', ["the PR's head moved"])) return false
        dirty = true
        break
      }
      if (ci.state === 'pass') return true
      // GitHub runs no CI on a PR that conflicts with main, so waiting would never end.
      if (ci.state === 'conflict') {
        if (giveUp('CI', ['a conflict with main'])) return false
        const head = await mergeMain()
        if (!head) return false
        if (same(head, reviewedHead)) continue
        dirty = true
        break
      }
      if (giveUp('CI', ci.failed)) return false
      const r = await repair('ci repair', `PR #${ship.pr}'s CI failed at ${ci.failed.join(', ')}: read its logs and fix the cause, or rerun a failure the code didn't cause.`)
      if (r && r.action === 'blocked') { blockedBy = `CI: ${r.why}`; return false }
      if (r && r.action === 'rerun') continue
      dirty = true
      break
    }
  }
}

const waits = () => [...reasons, ...yours]
const noteOwnerPaths = () => {
  const i = yours.findIndex((x) => x.startsWith("touches the owner's list"))
  if (i >= 0) yours.splice(i, 1)
  if (ownerPaths.size) yours.push(`touches the owner's list: ${[...ownerPaths].join(' ')}`)
}
// A batch PR stays a draft until it lands: marking it ready is what merges it (the repository's auto-merge, or
// BATCH_LAND=gh), so only batch-land does that. One that passed but waits on the owner stays a draft too, labeled
// as passed (batch-land --passed); the owner marks it ready to merge it.
let passed = false, landTried = false
const markPassed = async () => {
  const r = await command('passed', 'Ship', `batch-land --passed ${ship.pr}`)
  passed = !!r
  if (!passed) reasons.push("the PR passed, but couldn't be labeled as passed: look at it before merging")
}
for (;;) {
  const ok = await green()
  noteOwnerPaths()
  if (!ok) { reasons.push(blockedBy || 'it did not get to green'); break }
  if (reasons.length) break
  if (waits().length || A.land === false) { await markPassed(); break }
  landTried = true
  land = await step(`${CTX}
Section: Land. PR #${ship.pr} reviewed clean at ${reviewedHead}: run batch-land ${ship.pr} ${reviewedHead} and return its exit, and its last line as reason.`,
    { agentType: 'batch-runner', label: 'land', phase: 'Ship', schema: LAND, model: 'sonnet', effort: 'low' })
  if (land && land.merged && land.exit === 0) { landed = true; break }
  // GitHub says whether it merged, whatever the script's exit.
  const st = await twice(() => step(`${CTX}
Section: Land, the merge check. Run batch-gh pr view ${ship.pr} --json state --jq .state and return what it printed as line, ok true only when it exited 0. Change nothing.`,
    { agentType: 'batch-runner', label: 'landed check', phase: 'Ship', schema: OK, model: 'haiku', effort: 'low' }))
  const how = land ? `exit ${land.exit}, ${land.reason}` : 'the step died'
  if (st && st.ok && st.line.trim() === 'MERGED') {
    landed = true
    if (!land || land.exit !== 0) cleanup = `the PR merged, but the Land step said ${how}`
    break
  }
  if (!st || !st.ok) { reasons.push(`whether the PR merged is unknown (${how}): look at it before merging`); break }
  if (land && land.exit === 5) { yours.push(`touches the owner's paths: ${land.reason}`); await markPassed(); break }
  if (!land || !(LAND_FIX.includes(land.exit) || LAND_RETRY.includes(land.exit))) { reasons.push(`it did not land: ${how}`); break }
  if (giveUp('merge', [`exit ${land.exit}`])) { reasons.push(`it did not land: ${how}; ${blockedBy}`); break }
  if (LAND_FIX.includes(land.exit)) {
    const r = await repair('land repair', `the Land step held PR #${ship.pr} (${how}): clear what it names.`)
    if (r && r.action === 'blocked') { reasons.push(`it did not land: ${how}; ${r.why}`); break }
    dirty = true
  }
}
// A batch that stopped short of CI still gets its PR, a draft, so the owner sees the work.
if (!ship) ship = await openPr()
// land.sh holds what it doesn't merge; a Land step that died may not have.
if (ship && landTried && !landed) {
  const un = await command('draft', 'Ship', `batch-land --hold ${ship.pr}`)
  if (!un) reasons.push("the PR couldn't be turned back into a draft with auto-merge off: don't merge it")
}

const outcome = landed ? 'merged' : !ship ? 'failed' : waits().length ? 'escalated' : 'clean'
if (ship) {
  await step(`${CTX}
Section: Report. Comment the batch's verdict on PR #${ship.pr} for the owner.
Verdict: ${outcome === 'merged' ? `merged, clean at ${reviewedHead}` : outcome === 'clean' ? `clean at ${reviewedHead}: mark it ready to merge it` : reasons.length ? "don't merge: something is wrong or unchecked" : 'passed, and only the owner may merge it: mark it ready to merge it'}
Reasons: ${JSON.stringify([...waits(), ...(cleanup ? [cleanup] : [])])}
Findings only Jev dropped: ${JSON.stringify(jevDropped.map(({ file, line, finding }) => ({ file, line, finding })))}
Findings dropped after a fixer disputed them: ${JSON.stringify(disputed.map(({ file, line, finding }) => ({ file, line, finding })))}
Not merged this batch: ${JSON.stringify(stuck)}`, { agentType: 'batch-runner', label: 'report', phase: 'Ship', model: 'haiku', effort: 'low' })
}
let parents = null
if (landed) {
  parents = await step(`${CTX}
Section: Parents. Run batch-parents ${merged.join(' ')} and return its JSON as printed.`,
    { agentType: 'batch-runner', label: 'parents', phase: 'Ship', schema: PARENTS, model: 'haiku', effort: 'low' })
  if (!parents) cleanup = [cleanup, `the parent issues weren't checked: run batch-parents ${merged.join(' ')}`].filter(Boolean).join('; ')
}

return finish({
  ...common, outcome, reasons: waits(), draft: !!ship && !landed && reasons.length > 0, passed, cleanup, pr: ship ? ship.pr : null, url: ship ? ship.url : null, reviewed_head: reviewedHead,
  branch: setup.branch, lead, merged, stuck, queue_empty: sel.queue_empty,
  review: { ...totals, jev_dropped: jevDropped.length, disputed: disputed.length },
  parents, gate, ci,
})
