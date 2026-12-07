// Offline tests for the batch plugin's workflows/batch.js: the script's control flow, run with fake agents that
// answer by label, so scope, the choice of issues, blockers, review verification, its failure modes and the verdict are
// held without spending a token. Run: node tests/batch/workflow.cjs (or tests/batch/run.sh, every test)
const fs = require('fs')
const path = require('path')
const plugin = path.join(__dirname, '..', '..', 'plugins', 'batch')
const src = fs.readFileSync(path.join(plugin, 'workflows', 'batch.js'), 'utf8')
const body = src.replace(/^export const meta/m, 'const meta')
const ROLES = ['batch:batch-reader', 'batch:batch-builder', 'batch:batch-gater', 'batch:batch-runner']
// The test project's owner paths, as batch-settings would print them.
const OWNER_RE = '^(\\.claude/|\\.github/|docs/adr/|Cargo\\.toml$|tools/)'

function fakes(o) {
  const calls = [], prompts = {}, trace = []
  const died = {}
  const merged = new Set()
  // The panel's answers: each `answers r<k>` call takes the next list of o.answerSeq (none by default). An issue answered
  // there triages again with no question, unless o.askAgain holds it.
  const answerSeq = [...(o.answerSeq || [])], answeredOn = new Set()
  const mainSeq = [...(o.mainSeq || [])], ciSeq = [...(o.ciSeq || [])], gateSeq = [...(o.gateSeq || [])], landSeq = [...(o.landSeq || [])], repairSeq = [...(o.repairSeq || [])], deaths = { ...(o.deaths || {}) }
  // The integration branch's tip, which each step that pushes moves.
  let k = 1
  const tip = () => `head000${k}`
  const agent = async (prompt, opts) => {
    const l = opts.label
    calls.push(l)
    prompts[l] = prompt
    trace.push(l + '\n' + prompt)
    // Every step runs as one of the plugin's role agents, batch:<role>, which limit its tools.
    if (!ROLES.includes(opts.agentType)) throw new Error(`${l}: agentType ${opts.agentType}`)
    if (!fs.existsSync(path.join(plugin, 'agents', opts.agentType.split(':')[1] + '.md'))) throw new Error(`${l}: no agents/${opts.agentType}.md`)
    // Every prompt opens with the board's tag (hooks/batch-step.sh).
    const tag = /^\[batch-step batch=\S+ phase=(\S+) label=(\S+) issue=(\d+) model=(\S+) effort=(\S+) parallel=(\d+)\]\n/.exec(prompt)
    if (!tag || tag[1] !== opts.phase || tag[2] !== l.replace(/\s+/g, '_')) throw new Error(`${l}: no batch-step tag`)
    if (+tag[6] !== (o.par || 2)) throw new Error(`${l}: tag parallel ${tag[6]}`)
    const n = +(l.split('#')[1] || 0)
    if (+tag[3] !== n) throw new Error(`${l}: tag issue ${tag[3]}`)
    const blocked = o.blocked || {}
    if (deaths[l] > 0) { deaths[l]--; return null }
    if (l === 'batch id') return o.id === undefined ? { ok: true, line: '2026-12-05-1' } : o.id
    if (l === 'panel') return { ok: !o.noPanel, line: 'http://localhost:8799' }
    if (l === 'round') return { ok: true, line: 'recorded' }
    if (l.startsWith('answers r')) {
      if (o.answersDie) return null
      const asked = prompt.split('--issues ')[1].trim().split(' ').map(Number)
      const got = (answerSeq.shift() || []).filter((x) => asked.includes(x))
      got.forEach((x) => answeredOn.add(x))
      return { ok: true, line: JSON.stringify({ answered: got }) }
    }
    if (l === 'leftovers') return o.leftovers === undefined ? { removed: [], kept: [], left: [] } : o.leftovers
    if (l.startsWith('settle ')) return o.settleFails ? null : { ok: true, line: 'saved' }
    if (l.startsWith('ask ')) return o.askFails ? null : { ok: true, line: 'asked' }
    if (l.startsWith('split ')) return o.splitFails ? null : { created: [71, 72] }
    if (l === 'settings') return o.settings !== undefined ? o.settings : { owner_paths: OWNER_RE, jev: !o.noJev, gate: 'make check' }
    if (l === 'jev check') return { ok: !o.jevDown, line: '' }
    if (l === 'scope' || l === 'select') return { order: (o.order || [1, 2, 3, 4]).map((k) => ({ number: k, title: 't' + k, blocked_by: blocked[k] || [] })), parents: [], skipped: [], queue_empty: false }
    if (l.startsWith('triage')) {
      if (o.triageDies === n) return null
      if (o.triageOnce === n && !died[n]) { died[n] = 1; return null }
      const files = (o.files && o.files[n]) || (n === 3 ? ['shared'] : n === 1 ? ['shared', 'f1'] : ['f' + n])
      return { number: n, title: 't' + n, ready: n !== 4, why: n === 4 ? 'no acceptance' : '', brief: 'b', files, migration: false, area: 'pipeline', size: 1, decisions: [...((o.asks || [2]).includes(n) && (!answeredOn.has(n) || (o.askAgain || []).includes(n)) ? [{ id: 'd1', kind: 'question', question: "what's q", recommendation: 'r', sources: [] }] : []), ...((o.tasks || []).includes(n) ? [{ id: 't1', kind: 'task', question: 'plug it in', recommendation: '', sources: [] }] : [])], jev: {}, parts: ((o.parts || {})[n] || []).map((title) => ({ title, body: '', after: [] })) }
    }
    if (l.startsWith('decide')) {
      if (o.decideDies) return null
      if (o.unanswered) return { number: n, settled: [], escalate: [], jev: {} }
      return { number: n, settled: o.escalate ? [] : [{ id: 'd1', answer: 'r', sources: [] }], escalate: o.escalate ? [{ id: 'd1', question: 'q', recommendation: 'r', options: [], why: 'policy' }] : [], jev: {} }
    }
    if (l === 'integration branch') return { branch: '1-batch-x', worktree: '/w', head: 'h0' }
    if (l.startsWith('capacity')) return { ok: o.noCap !== n, line: '{}' }
    if (l.startsWith('build')) {
      if (o.slow && o.slow[n]) await new Promise((res) => setTimeout(res, o.slow[n])) // a build that takes a while
      if (o.buildDies === n) return null
      return { number: n, status: o.stuck === n ? 'stuck' : 'done', leaf_branch: 'leaf', worktree: '/l', tests_run: [], self_review_fixed: 0, open_notes: [], summary: o.stuck === n ? 'too hard' : '' }
    }
    if (l.startsWith('merge #')) {
      if (o.conflict === n) return { merged: false, conflict: true, head: 'h', notes: 'conflict', cleaned: false }
      merged.add(n)
      if (o.mergeDies === n) return null // pushed, then died
      return { merged: true, conflict: false, head: 'h', notes: '', cleaned: true }
    }
    if (l.startsWith('resolve')) { merged.add(n); return { merged: true, conflict: false, head: 'h', notes: '', cleaned: true } }
    if (l === 'ledger') return o.ledgerDies ? null : { merged: [...merged].sort(), head: tip(), removed: [], kept: o.kept || [], base_open_issues: o.baseOpen || [] }
    if (l === 'slices') {
      if (o.noSlices) return { slices: [], changed_paths: ['f1'], head: tip() }
      return { slices: [{ id: 's1', paths: ['f1'], issues: [1], lines: 10 }], changed_paths: ['f1', ...(o.ownerPaths || []), ...(o.uncovered ? ['f9'] : [])], head: tip() }
    }
    if (l.startsWith('slices r')) return { slices: [{ id: 's1', paths: ['f1'], issues: [1], lines: 5 }], changed_paths: ['f1', ...(o.latePaths || [])], head: tip() }
    if (l.startsWith('spec') || l.startsWith('standards')) {
      if (o.lensDies && l.startsWith('spec')) return null
      const round = +l.split(' r').pop()
      if (!o.findings || !(round <= (o.findRounds || 1) || o.sticky)) return { findings: [] }
      if (o.many) return { findings: Array.from({ length: o.many }, (_, i) => ({ file: 'f1', line: i, issue: 1, finding: 'bug ' + i, why: '' })) }
      const text = o.twoOnLine && l.startsWith('standards') ? 'tenant_id unbound' : o.quote ? "it's a bug" : 'bug'
      return { findings: [{ file: 'f1', line: 1, issue: 1, finding: text, why: '' }] }
    }
    if (l.startsWith('refute dispute')) return { refuted: !!o.fixerRight, why: '' }
    if (l.startsWith('refute2')) return { refuted: !!o.refuted, why: '' }
    if (l.startsWith('refute')) return o.refuterDies ? null : { refuted: !!o.refuted, why: '' }
    if (l.startsWith('jev')) return { keep: o.jevKeep || 'yes', kind: 'defect', raw: {} }
    if (l.startsWith('fix')) {
      if (o.fixDies) return null
      const ids = JSON.parse(prompt.split('Findings: ')[1]).map((x) => x.id)
      if (o.disputes) return { fixed: [], not_fixed: ids.map((id) => ({ id, why: 'it is fine' })), head: tip() }
      k++
      return { fixed: ids, not_fixed: [], head: tip() }
    }
    if (l === 'gate') {
      const g = gateSeq.shift() || o.gateAlways || {}
      if (g.fixes) k++
      return { passed: !g.failed && !g.blocked, lines: [], failed: g.failed || [], blocked: g.blocked || '', fixes: g.fixes || 0, notes: '', head: tip() }
    }
    if (l === 'merge main') {
      const x = mainSeq.shift() || 'same'
      if (x === 'moved') k++
      return { ok: x !== 'blocked', why: x === 'blocked' ? 'too tangled' : '', head: tip(), ...(o.mainPaths ? { changed_paths: o.mainPaths } : {}) }
    }
    if (l === 'pr') return o.noPr ? null : { pr: 9, url: 'u', head: tip() }
    if (l === 'ci') { const x = ciSeq.shift() || o.ciAlways || 'pass'; return { state: x.state || x, failed: x.failed || (x === 'fail' ? ['rust'] : []), head: x.head || tip() } }
    if (l === 'ci repair' || l === 'land repair') { const x = repairSeq.shift() || 'fixed'; if (x === 'fixed') k++; return { action: x, why: 'because', head: tip() } }
    if (l === 'passed' || l === 'draft') return o[l + 'Fails'] ? { ok: false, line: 'denied' } : { ok: true, line: 'done' }
    if (l === 'land') { const x = landSeq.length ? landSeq.shift() : o.landAlways || 0; return { merged: x === 0, exit: x, reason: 'why ' + x } }
    if (l === 'landed check') return o.mergeState === undefined ? { ok: true, line: 'OPEN' } : o.mergeState
    if (l === 'parents') return { closed: [100], left: [] }
    if (l === 'remove branch') return { ok: true, line: '' }
    if (l === 'report') return 'ok'
    throw new Error('unmocked agent ' + l)
  }
  const parallel = (ts) => Promise.all(ts.map((t) => t().catch(() => null)))
  const pipeline = (items, ...stages) => Promise.all(items.map(async (it, i) => {
    let v = it
    for (const s of stages) { try { v = await s(v, it, i) } catch { return null } }
    return v
  }))
  return { agent, parallel, pipeline, calls, prompts, trace }
}

const run = (o, args) => runRaw(o, { batch: '2026-12-05-1', parallel: 2, ...args })
// runRaw: args exactly as the Workflow tool would hand them to the script.
async function runRaw(o, args) {
  const f = fakes(o)
  const fn = new Function('args', 'agent', 'parallel', 'pipeline', 'phase', 'log', 'return (async () => {' + body + '})()')
  const r = await fn(args, f.agent, f.parallel, f.pipeline, () => {}, () => {})
  return { r, calls: f.calls, prompts: f.prompts, trace: f.trace }
}

let checks = 0, failures = 0
function check(desc, ok) { checks++; if (!ok) { failures++; console.error('test_batch_workflow: FAIL ' + desc) } }
const has = (r, re) => re.test(r.reasons.join(' | '))

;(async () => {
  let { r, calls, prompts } = await run({}, { land: false })
  check('a clean batch is clean, waiting on the owner', r.outcome === 'clean' && r.reasons.length === 0)
  check('with land off, nothing lands', !calls.includes('land'))
  check('the verdict is reported on the PR', calls.includes('report') && /clean at head0001/.test(prompts.report))
  check('an unready issue waits on the owner', r.dropped.some((d) => d.number === 4 && /answer/.test(d.why)))
  check('an issue sharing a file with a chosen one stays in the round, built after it', !r.dropped.some((d) => d.number === 3) && calls.indexOf('build #3') > calls.indexOf('merge #1'))
  check('the rest merge', JSON.stringify(r.merged) === '[1,2,3]')
  check('the queue is ranked by a reader', calls.includes('select') && !calls.includes('scope'))
  check('the id is claimed first, then Jev checked, then the panel started', calls.slice(0, 4).join() === 'batch id,settings,jev check,panel')
  check('a given id is claimed as given', /batch-id --claim 2026-12-05-1 /.test(prompts['batch id']))

  ;({ r, calls } = await run({}, { land: true }))
  check('with land on, a clean batch merges', r.outcome === 'merged' && calls.includes('land') && calls.includes('report'))
  ;({ r, calls } = await run({}))
  check('land is on by default', r.outcome === 'merged' && calls.includes('land'))
  ;({ r, calls } = await run({ landAlways: 9 }, { land: true }))
  check('a land that stops escalates, held as a draft', r.outcome === 'escalated' && has(r, /did not land/) && r.draft && calls.includes('draft'))
  ;({ r, calls, prompts } = await run({}, { land: false }))
  check('with land off, a clean batch is labeled as passed, not landed', r.outcome === 'clean' && r.passed && calls.includes('passed') && !calls.includes('land') && /batch-land --passed 9/.test(prompts.passed))

  ;({ r, calls, prompts } = await run({}, { issues: [100] }))
  check('named issues resolve their scope with the script', calls.includes('scope') && /batch-scope --named 100/.test(prompts.scope))

  // Triage and the Decider.
  const boss = { escalate: true }
  ;({ r, calls, prompts } = await run(boss))
  check('a question goes to the panel, and the rest builds', r.outcome === 'merged' && JSON.stringify(r.merged) === '[1,3]' && calls.includes('ask #2') && r.waiting[0].number === 2 && r.dropped.some((d) => d.number === 2 && /answer/.test(d.why)))
  check('it is on the panel before anything builds', calls.indexOf('ask #2') < calls.indexOf('build #1'))
  check('in one plain command, quoted for the shell', /batch-panel ask --issue 2 --batch 2026-12-05-1 --title 't2' --questions '\[\{"id":"d1","kind":"question"/.test(prompts['ask #2']))
  ;({ prompts } = await run({ unanswered: true }))
  check('a decision the Decider left unanswered goes to the owner, its quote escaped', /unanswered/.test(prompts['ask #2']) && /what'\\''s q/.test(prompts['ask #2']))
  ;({ prompts } = await run({ decideDies: true }))
  check('so do those of a dead Decider', /Decider died/.test(prompts['ask #2']))
  ;({ r, calls, prompts } = await run({ tasks: [1], asks: [] }))
  check('what only the owner can do goes to the panel, past the Decider', /"kind":"task"/.test(prompts['ask #1']) && !calls.includes('decide #1') && !r.merged.includes(1))
  ;({ r, calls, prompts } = await run({ tasks: [2] }))
  check('beside a choice the Decider settles', /"t1"/.test(prompts['ask #2']) && !/"d1"/.test(prompts['ask #2']) && calls.includes('decide #2') && !r.merged.includes(2))
  ;({ prompts } = await run({}))
  check('an issue with nothing to build asks whether to close it', /"notready"/.test(prompts['ask #4']) && /no acceptance/.test(prompts['ask #4']) && /Close the issue/.test(prompts['ask #4']))
  ;({ r, calls } = await run({ ...boss, asks: [1] }))
  check("an issue with a question holds no place: what it overlapped builds", r.merged.includes(3))
  ;({ r } = await run({ ...boss, asks: [1], order: [1, 5], blocked: { 5: [1] } }))
  check('what it blocks waits', r.outcome === 'nothing' && r.dropped.some((d) => d.number === 5 && /waits on #1/.test(d.why)))
  ;({ r, calls, prompts } = await run({ ...boss, askFails: true }))
  check("questions that don't reach the panel are handed to the session, after a second try", calls.filter((c) => c === 'ask #2').length === 2 && r.unasked.some((u) => u.issue === 2 && u.questions[0].id === 'd1') && /unasked/.test(r.next) && /did not reach/.test(prompts.round))

  // Answered while the round runs: the issue triages again and joins, until the review starts.
  ;({ r, calls, prompts } = await run({ ...boss, answerSeq: [[2]] }))
  check('an issue answered during triage is triaged again and builds with the rest', JSON.stringify(r.merged) === '[1,2,3]' && calls.filter((c) => c === 'triage #2').length === 2 && calls.indexOf('answers r1') < calls.indexOf('integration branch'))
  check('the panel is asked only about what waits', /batch-panel answered --issues 2 4$/.test(prompts['answers r1'].trim()))
  check('it no longer waits', !r.waiting.some((x) => x.number === 2) && !r.dropped.some((d) => d.number === 2))
  ;({ r, calls } = await run({ ...boss, answerSeq: [[], [2]] }))
  check('one answered while the rest builds joins after it, before the review', JSON.stringify(r.merged) === '[1,2,3]' && calls.indexOf('build #2') > calls.indexOf('merge #1') && calls.indexOf('slices') > calls.indexOf('merge #2') && calls.filter((c) => c === 'slices').length === 1)
  check('the panel is asked again until nothing joins', calls.includes('answers r3') && !calls.includes('answers r4'))
  ;({ r, calls, prompts } = await run({ ...boss, files: { 2: ['shared'] }, answerSeq: [[2]] }))
  check('a joiner sharing a file with the round builds after what it shares with', calls.indexOf('build #2') > calls.indexOf('merge #3') && JSON.stringify(r.merged) === '[1,2,3]' && /Shares files with #1, #3, merged into/.test(prompts['build #2']))
  ;({ r, calls } = await run({ ...boss, answerSeq: [[2]], askAgain: [2] }))
  check('a joiner whose triage asks again goes back on the panel and waits', calls.filter((c) => c === 'ask #2').length === 2 && !calls.includes('build #2') && r.waiting.some((x) => x.number === 2))
  ;({ r } = await run({ ...boss, asks: [1], order: [1, 5], blocked: { 5: [1] }, answerSeq: [[1]] }))
  check('what an answered issue blocks follows it in', r.outcome === 'merged' && JSON.stringify(r.merged) === '[1,5]')
  ;({ r, calls } = await run({ ...boss, answersDie: true }))
  check("a panel that can't be read joins nothing, and the round goes on", r.outcome === 'merged' && JSON.stringify(r.merged) === '[1,3]' && !calls.includes('build #2'))
  ;({ calls } = await run({ ...boss, answerSeq: [[2]] }, { max: 1 }))
  check('a full round asks nothing', !calls.some((c) => c.startsWith('answers')))

  // The owner's list is checked against the branch's own changes once it holds main, not main's changes a review read.
  ;({ r } = await run({ ownerPaths: ['tools/panel'], mainPaths: ['f1', 'src/app/main.py'] }))
  check("main's own owner paths, read by a review round, don't hold the batch", r.outcome === 'merged' && !has(r, /owner's list/))
  ;({ r } = await run({ mainPaths: ['f1', 'Cargo.toml'] }))
  check("the batch's own owner path still does", r.outcome !== 'merged' && has(r, /owner's list: Cargo\.toml/))

  ;({ r } = await run({ mainPaths: ['f1'], gateSeq: [{ fixes: 1 }], latePaths: ['tools/gh'] }))
  check("so does one a fix adds after main's last merge", r.outcome !== 'merged' && has(r, /owner's list: tools\/gh/))
  ;({ r } = await run({ ownerPaths: ['tools/gh'], mainPaths: [] }))
  check('a merge that returns no paths leaves what the reviews read', has(r, /owner's list: tools\/gh/))

  // Sharing files: built in turn, in build order, each from the tip holding what went before; lockfiles aren't shared.
  ;({ r, calls, prompts } = await run({ par: 4, slow: { 1: 30, 3: 30 }, asks: [], order: [1, 2, 3, 5], files: { 1: ['core.py', 'a'], 2: ['b', 'Cargo.lock'], 3: ['core.py', 'api.py'], 5: ['api.py', 'Cargo.lock', 'c'] } }, { parallel: 4 }))
  check('sharing files, all of them build in one round', JSON.stringify(r.merged) === '[1,2,3,5]' && !r.dropped.length)
  check('each after what it shares a file with', calls.indexOf('build #3') > calls.indexOf('merge #1') && calls.indexOf('build #5') > calls.indexOf('merge #3'))
  check('and told so', /Shares files with #1, merged into 1-batch-x/.test(prompts['build #3']) && /Shares files with #3,/.test(prompts['build #5']))
  check('a lockfile shares nothing', !/Shares files/.test(prompts['build #2']))
  ;({ r, calls } = await run({ asks: [], order: [1, 5], blocked: { 5: [1] }, stuck: 1, files: { 1: ['x'], 5: ['x'] } }))
  check('a blocker that shares a file still sticks what it blocks', r.stuck.some((s) => s.number === 5 && /blocker #1/.test(s.why)) && !calls.includes('build #5'))

  // Too large.
  ;({ r, calls, prompts } = await run({ parts: { 1: ['a', 'b'] } }))
  check('an issue too large is split, not built', calls.includes('split #1') && !calls.includes('build #1') && JSON.stringify(r.splits) === '[{"number":1,"into":[71,72]}]' && /"title":"a"/.test(prompts['split #1']))
  ;({ r, calls } = await run({ parts: { 2: ['a', 'b'] }, escalate: true }))
  check("its decisions go with its parts", !calls.includes('decide #2') && !calls.includes('ask #2'))
  ;({ calls } = await run({ parts: { 1: ['a'] } }))
  check('one part is no split', calls.includes('build #1') && !calls.includes('split #1'))
  ;({ r, prompts } = await run({ parts: { 1: ['a', 'b'] }, splitFails: true }))
  check('a failed split counts against the issue', !r.splits.length && /splitting it failed/.test(prompts.round))

  // Rounds.
  ;({ r, calls, prompts } = await run({}, { issues: [100], land: false, batch: '2026-12-05-1' }))
  check('the panel starts with what the run works on', /batch-panel up --issues 100/.test(prompts.panel))
  check('a round ends by recording itself and naming what comes next', calls[calls.length - 1] === 'round' && /batch-next --args '\{"parallel":2,"issues":\[100\],"land":false\}'/.test(r.next) && r.recorded)
  ;({ r } = await run({}, { base: 'origin/7-batch-2026-12-04-1' }))
  check('its id and base are not the next one\'s', !/batch-2026|2026-12-05/.test(r.next))
  ;({ prompts } = await run({}, { issues: [100], base: 'origin/7-batch-2026-12-04-1' }))
  check('a round on an open PR takes only what needs it', /--on origin\/7-batch-2026-12-04-1 /.test(prompts.scope))
  ;({ prompts } = await run({}, { issues: [100] }))
  check('one from main takes all', !/--on/.test(prompts.scope) && /--max 98/.test(prompts.scope))
  ;({ r } = await run({ noPanel: true }))
  check('no panel stops nothing', r.outcome === 'merged')
  ;({ r, prompts } = await run({ stuck: 1 }))
  check('a stuck issue is recorded against it', /"stuck":\[\{"number":1,"why":"too hard"\}\]/.test(prompts.round))
  ;({ r, calls } = await run({ deaths: { 'integration branch': 1 } }))
  check('a failed round is recorded and starts no other', r.outcome === 'failed' && calls.includes('round') && /Stop here/.test(r.next))
  ;({ r, calls } = await run({ ...boss, order: [2] }))
  check('a round with only questions goes on to what comes next', r.outcome === 'nothing' && calls.includes('round') && /batch-next/.test(r.next))
  const many = Array.from({ length: 40 }, (_, i) => i + 10)
  ;({ r, calls } = await run({ ...boss, order: many, asks: many.slice(0, 20) }))
  check('triage goes on until the round is half full', calls.filter((c) => c.startsWith('triage')).length === 36 && r.merged.length === 10)
  ;({ r, calls } = await run({ order: many, asks: [] }))
  check('and no further', calls.filter((c) => c.startsWith('triage')).length === 12 && r.merged.length === 10 && r.dropped.filter((d) => d.why === 'round full').length === 2)
  ;({ r } = await run({ triageOnce: 1 }))
  check('a triage dead once is run again', r.merged.includes(1))
  ;({ r } = await run({ triageDies: 1 }))
  check('a dead triage is listed, not lost', r.dropped.some((d) => d.number === 1 && /triage died/.test(d.why)))

  // Blockers.
  ;({ r, calls } = await run({ order: [1, 5], blocked: { 5: [1] }, files: { 5: ['f1'] } }))
  check('a blocked issue builds only after its blocker merges', calls.indexOf('build #5') > calls.indexOf('merge #1'))
  check("a blocked issue may share its blocker's files", JSON.stringify(r.merged) === '[1,5]')
  ;({ r, calls } = await run({ order: [1, 5], blocked: { 5: [1] }, stuck: 1 }))
  check("a blocker that didn't merge sticks what waits on it", r.stuck.some((s) => s.number === 5 && /blocker #1/.test(s.why)) && !calls.includes('build #5'))
  ;({ r } = await run({ order: [4, 5], blocked: { 5: [4] } }))
  check('an issue whose blocker left the batch is dropped', r.dropped.some((d) => d.number === 5 && /waits on #4/.test(d.why)))

  // Build and merge.
  ;({ r } = await run({ stuck: 1 }))
  check('a stuck build is reported and the rest merge, what shares its files too', r.stuck.some((s) => s.number === 1) && JSON.stringify(r.merged) === '[2,3]' && !/Shares files/.test(prompts['build #3']))
  ;({ r } = await run({ buildDies: 1 }))
  check('a dead build is stuck, not lost', r.stuck.some((s) => s.number === 1 && /died/.test(s.why)))
  ;({ r, calls } = await run({ noCap: 1 }))
  check('no capacity after every try is stuck', r.stuck.some((s) => s.number === 1 && /capacity/.test(s.why)) && calls.filter((c) => c === 'capacity #1').length === 7)
  ;({ r, calls } = await run({ conflict: 1 }))
  check('a conflicted merge goes to a builder to resolve', calls.includes('resolve #1') && r.merged.includes(1))
  ;({ r } = await run({ mergeDies: 1 }))
  check('what merged comes from the branch, not the merge step', r.merged.includes(1))
  ;({ r } = await run({ ledgerDies: true }))
  check('a dead ledger escalates', r.outcome === 'escalated' && has(r, /ledger/))
  ;({ r } = await run({ baseOpen: [77] }, { base: '7-batch-2026-12-05-0' }))
  check('stacked on an unmerged batch escalates, ready', r.outcome === 'escalated' && has(r, /#77/) && !r.draft)
  ;({ r, calls, prompts } = await run({ stuck: 1, kept: [{ issue: 1, branch: 'batch-x/unfinished-1' }] }))
  check("a stuck issue's work is kept, and named in the result, the PR and the report", r.stuck[0].branch === 'batch-x/unfinished-1' && /unfinished-1/.test(prompts.pr) && /unfinished-1/.test(prompts.report))
  check('every cleanup is the script\'s', /batch-leaf sweep 2026-12-05-1 --into 1-batch-x/.test(prompts.ledger) && /batch-leaf clear 2026-12-05-1 2 --into 1-batch-x/.test(prompts['merge #2']))
  ;({ prompts } = await run({ conflict: 1 }))
  check('after a resolved conflict too', /batch-leaf clear 2026-12-05-1 1 --into/.test(prompts['resolve #1']))
  ;({ r, calls, prompts } = await run({ leftovers: { removed: [], kept: [{ issue: 2, branch: 'batch-2026-12-04-1/unfinished-2' }, { issue: 2, branch: 'batch-2026-12-04-2/unfinished-2' }], left: [] } }))
  check('a build gets what earlier rounds left of its issue, and no other', /batch-2026-12-04-1\/unfinished-2, batch-2026-12-04-2\/unfinished-2/.test(prompts['build #2']) && !/earlier try/.test(prompts['build #1']) && calls.indexOf('leftovers') < calls.indexOf('triage #1'))
  ;({ r, calls } = await run({ leftovers: null }))
  check('a dead leftovers step is tried again, then stops nothing', r.outcome === 'merged' && calls.filter((c) => c === 'leftovers').length === 2)
  ;({ r, calls, prompts } = await run({}))
  check("the Decider's answers are saved on the issue", /batch-panel decided --issue 2 --answers '\[\{"id":"d1","question":"what'\\''s q","answer":"r"/.test(prompts['settle #2']) && !calls.includes('settle #1'))
  check('triage starts from the saved brief, and saves its own', /brief saved on the issue/.test(prompts['triage #1']))
  ;({ r } = await run({ settleFails: true }))
  check("a failed save doesn't hold the issue", r.merged.includes(2))
  check('the integration branch is not pushed until a merge', /Don't push it/.test(prompts['integration branch']) && /Then push 1-batch-x, and run/.test(prompts['merge #2']))
  ;({ r, calls } = await run({ order: [1], stuck: 1 }))
  check('when nothing merges, the empty branch is removed and no PR opens', r.outcome === 'nothing' && calls.includes('remove branch') && !calls.includes('pr'))
  ;({ calls } = await run({}))
  check('a branch with merges is not removed', !calls.includes('remove branch'))

  // Review fails closed.
  ;({ r, calls } = await run({ findings: true }))
  check('both lenses finding one problem verify it once', r.review.found === 1)
  check('a confirmed finding is fixed and re-reviewed', calls.includes('fix #1') && calls.includes('slices r2'))
  check('clean after the fix round', r.outcome === 'merged')
  check('the second refuter runs only when the first refutes', !calls.some((c) => c.startsWith('refute2')))
  // Readers read the batch's code, never the session's checkout (batch 2026-12-06-3 read the session's).
  ;({ r, calls, prompts } = await run({ findings: true }))
  for (const l of ['slices', 'spec s1 r1', 'standards s1 r1', 'refute s1.0 r1']) {
    check(`${l} reads the integration worktree`, prompts[l] && prompts[l].includes('/w') && /never the session's checkout/.test(prompts[l]))
  }
  // The Jev finding step gets one plain command, built here, with the state as a single-quoted argument.
  ;({ prompts } = await run({ findings: true, quote: true }))
  const jp = prompts['jev s1.0 r1'] || ''
  check('the Jev finding step gets its exact command', jp.includes("batch-jev --set finding --state '{"))
  check("a quote in the finding is escaped for the shell", jp.includes(`it'\\''s`))
  ;({ r } = await run({ findings: true, twoOnLine: true }))
  check('two different findings on one line are both verified', r.review.found === 2)
  ;({ r, calls } = await run({ findings: true, findRounds: 3 }))
  check('findings are fixed round after round until none is left', r.outcome === 'merged' && r.review.rounds === 4 && calls.filter((c) => c === 'fix #1').length === 3 && calls.filter((c) => c === 'gate').length === 1)
  ;({ r, calls } = await run({ findings: true, sticky: true }))
  check('one that never clears stops after three rounds of fixing, a draft', r.outcome === 'escalated' && r.draft && has(r, /f1 still failed after 3 rounds/) && calls.filter((c) => c === 'fix #1').length === 3)
  check('the draft PR still opens, with no gate, CI or merge', calls.includes('pr') && !calls.includes('gate') && !calls.includes('ci') && !calls.includes('ready') && !calls.includes('land'))
  ;({ r, calls } = await run({ findings: true, disputes: true, fixerRight: true }))
  check('a disputed finding the refuter drops no longer holds the batch, and is reported', r.outcome === 'merged' && r.review.disputed === 1)
  ;({ r, calls } = await run({ findings: true, disputes: true }))
  check('one the refuter upholds goes back to be fixed, then stops', r.outcome === 'escalated' && calls.filter((c) => c === 'fix #1').length === 3)
  ;({ r, prompts } = await run({ findings: true, jevKeep: 'no' }))
  check('a finding Jev calls a nit is not confirmed, and is reported though the PR merged', r.review.confirmed === 0 && r.review.jev_dropped === 1 && r.outcome === 'merged' && /Findings only Jev dropped: \[\{/.test(prompts.report))
  ;({ r, calls } = await run({ findings: true, refuted: true }))
  check('a finding both refuters refute is not confirmed', r.review.confirmed === 0 && calls.some((c) => c.startsWith('refute2')))
  ;({ r } = await run({ findings: true, refuterDies: true, refuted: true }))
  check('a dead refuter refutes nothing', r.review.confirmed === 1)
  ;({ r } = await run({ lensDies: true }))
  check('a lens dead twice leaves a draft', r.outcome === 'escalated' && r.draft && has(r, /unreviewed/))
  ;({ r } = await run({ deaths: { 'spec s1 r1': 1, slices: 1, ledger: 1, pr: 1 } }))
  check('a step dead once is run again', r.outcome === 'merged')
  ;({ r } = await run({ deaths: { slices: 2 } }))
  check('a slicer dead twice leaves a draft', r.outcome === 'escalated' && r.draft && has(r, /could not slice/))
  ;({ r, calls } = await run({ noSlices: true }))
  check('no slices for a changed diff reviews the paths anyway', r.outcome === 'merged' && calls.includes('spec rest r1'))
  ;({ r, prompts } = await run({ uncovered: true }))
  check('a changed path no slice covers gets a slice', r.outcome === 'merged' && /"f9"/.test(prompts['standards rest r1']) && !/"f1"/.test(prompts['standards rest r1']))
  ;({ r, calls, prompts } = await run({ findings: true, many: 8 }))
  check('a lens at its findings limit reads the slice again in full', r.outcome === 'merged' && calls.includes('spec s1again r2') && /against origin\/main/.test(prompts['spec s1again r2']) && /since head0001/.test(prompts['spec s1 r2']))
  ;({ r, calls } = await run({ findings: true, fixDies: true }))
  check('a fix step that keeps dying stops', r.outcome === 'escalated' && calls.filter((c) => c === 'fix #1').length === 3)
  ;({ r, calls } = await run({ findings: true, jevDown: true }))
  check('with Jev down, no Jev step runs and findings still verify', !calls.some((c) => c.startsWith('jev ') && c !== 'jev check') && r.review.confirmed === 1)

  // Gate, owner paths and CI.
  ;({ r, calls } = await run({ gateSeq: [{ failed: ['a'], fixes: 1 }, { failed: ['b'] }] }))
  check('a failing gate runs again until it passes', r.outcome === 'merged' && calls.filter((c) => c === 'gate').length === 3)
  check('what it pushed is reviewed first', calls.indexOf('slices r2') > calls.indexOf('gate') && r.reviewed_head === 'head0002')
  ;({ r, calls } = await run({ gateAlways: { failed: ['a'] } }))
  check('the same gate failure stops after three rounds, a draft', r.outcome === 'escalated' && r.draft && has(r, /gate: a still failed/) && calls.filter((c) => c === 'gate').length === 4 && calls.includes('pr') && !calls.includes('ci'))
  ;({ r, calls } = await run({ gateSeq: ['a', 'b', 'a', 'b', 'a', 'b', 'a', 'b'].map((x) => ({ failed: [x], fixes: 1 })) }))
  check('two fixes undoing each other stop', r.outcome === 'escalated' && calls.filter((c) => c === 'gate').length === 7)
  ;({ r, calls } = await run({ gateSeq: ['a', 'b', 'c', 'd', 'e', 'f'].map((x) => ({ failed: [x], fixes: 1 })) }))
  check('a new failure each round keeps going', r.outcome === 'merged' && calls.filter((c) => c === 'gate').length === 7)
  ;({ r, calls } = await run({ gateSeq: [{ blocked: 'no Docker' }] }))
  check('a gate no change can fix stops at once', r.outcome === 'escalated' && has(r, /no Docker/) && calls.filter((c) => c === 'gate').length === 1)
  ;({ r, calls } = await run({ gateSeq: [{ fixes: 1 }] }))
  check('a gate fix is reviewed, then lands without another gate', r.outcome === 'merged' && calls.includes('slices r2') && calls.filter((c) => c === 'gate').length === 1)
  ;({ r, calls } = await run({ gateSeq: [{ fixes: 1 }], findings: true, findRounds: 3 }))
  check('one whose review finds something is fixed and gated again', r.outcome === 'merged')
  ;({ r } = await run({ deaths: { gate: 1 } }))
  check('a dead gate runs again', r.outcome === 'merged')
  ;({ r, calls } = await run({ ownerPaths: ['tools/land'] }, { land: true }))
  check("the owner's list (guardrails included) escalates without landing, passed", r.outcome === 'escalated' && has(r, /owner's list/) && !r.draft && r.passed && calls.includes('passed') && !calls.includes('land'))
  ;({ r } = await run({ findings: true, latePaths: ['docs/adr/0011-x.md'] }))
  check('a fix that touches the list escalates too', r.outcome === 'escalated' && has(r, /docs\/adr/))
  ;({ r, calls } = await run({ landAlways: 5 }))
  check("land.sh finding the owner's paths escalates, passed", r.outcome === 'escalated' && has(r, /owner's paths/) && r.passed && !r.draft)
  ;({ r, calls } = await run({ ciSeq: ['fail'] }))
  check('failed CI is repaired, reviewed, gated and run again', r.outcome === 'merged' && calls.includes('ci repair') && calls.includes('slices r2') && calls.filter((c) => c === 'gate').length === 2 && calls.filter((c) => c === 'pr').length === 1)
  ;({ r, calls } = await run({ ciSeq: ['fail'], repairSeq: ['rerun'] }))
  check('a rerun needs no review or gate', r.outcome === 'merged' && !calls.includes('slices r2') && calls.filter((c) => c === 'gate').length === 1 && calls.filter((c) => c === 'ci').length === 2)
  ;({ r } = await run({ ciSeq: ['fail'], repairSeq: ['blocked'] }))
  check('a CI failure no change can fix stops, a draft', r.outcome === 'escalated' && r.draft && has(r, /CI: because/))
  ;({ r, calls } = await run({ ciAlways: 'fail' }))
  check('the same CI failure stops after three rounds', r.outcome === 'escalated' && r.draft && has(r, /CI: rust still failed/) && calls.filter((c) => c === 'ci repair').length === 3 && !calls.includes('land') && !calls.includes('passed'))
  ;({ r } = await run({ ciAlways: 'pending' }))
  check('CI that never finishes stops, a draft', r.outcome === 'escalated' && r.draft && has(r, /had not finished/))
  ;({ r, calls } = await run({ ciSeq: [{ state: 'pass', head: 'other0000' }] }))
  check("a PR whose head isn't the reviewed one is reviewed again", r.outcome === 'merged' && calls.includes('slices r2'))

  // Up to date with main before each gate, and when the PR conflicts.
  const count = (l) => calls.filter((c) => c === l).length
  ;({ r, calls } = await run({}))
  check('main is merged in before the gate', calls.indexOf('merge main') >= 0 && calls.indexOf('merge main') < calls.indexOf('gate') && count('merge main') === 1)
  check("a branch that has main's tip isn't reviewed again", !calls.includes('slices r2'))
  ;({ r, calls } = await run({ mainSeq: ['moved'] }))
  check('a merge of main is reviewed, then gated once', r.outcome === 'merged' && calls.indexOf('slices r2') < calls.indexOf('gate') && calls.includes('slices r2') && count('gate') === 1 && r.reviewed_head === 'head0002')
  ;({ r, calls } = await run({ mainSeq: Array(9).fill('moved') }))
  check('a main that keeps moving holds up a gate three times at most', r.outcome === 'merged' && count('merge main') === 3 && count('gate') === 1)
  ;({ r, calls } = await run({ gateSeq: [{ failed: ['a'], fixes: 1 }], mainSeq: ['moved', 'same', 'moved'] }))
  check('a later gate merges main in too', r.outcome === 'merged' && count('gate') === 2 && count('merge main') === 4)
  ;({ r, calls } = await run({ mainSeq: ['blocked'] }))
  check("a main that can't be merged in stops, a draft", r.outcome === 'escalated' && r.draft && has(r, /too tangled/) && !calls.includes('gate'))
  ;({ r, calls } = await run({ deaths: { 'merge main': 2 } }))
  check('so does a merge step that dies twice', r.outcome === 'escalated' && has(r, /main could not be merged in: the step died/))
  ;({ r, calls } = await run({ ciSeq: ['conflict'], mainSeq: ['same', 'moved'] }))
  check('a PR that conflicts with main is merged, reviewed, gated and run again', r.outcome === 'merged' && calls.includes('slices r2') && count('gate') === 2 && count('ci') === 2 && !calls.includes('ci repair'))
  ;({ r, calls } = await run({ ciSeq: ['conflict'] }))
  check('a conflict already cleared only waits on CI again', r.outcome === 'merged' && !calls.includes('slices r2') && count('gate') === 1 && count('ci') === 2)
  ;({ r, calls } = await run({ ciAlways: 'conflict' }))
  check('one that keeps coming back stops after three rounds, a draft', r.outcome === 'escalated' && r.draft && has(r, /a conflict with main still failed/))

  // A draft until it lands: marking it ready merges it.
  ;({ r, calls, prompts } = await run({}))
  check('the PR opens as a draft and lands once CI passes, at the reviewed head', /as a draft/.test(prompts.pr) && calls.indexOf('land') > calls.indexOf('ci') && /batch-land 9 head0001 /.test(prompts.land))
  check('every step runs GitHub through the shim', /Run GitHub's CLI as batch-gh/.test(prompts.pr) && /Run GitHub's CLI as batch-gh/.test(prompts['triage #1']))
  check("a merged batch looks at its issues' parents", /batch-parents 1 2 /.test(prompts.parents) && r.parents.closed[0] === 100)
  ;({ r, calls } = await run({}, { land: false }))
  check('an unmerged one leaves the parents', !calls.includes('parents') && calls.includes('passed') && !r.draft)
  ;({ r, calls } = await run({ passedFails: true }, { land: false }))
  check("a PR that can't be labeled as passed waits, unchecked", r.outcome === 'escalated' && has(r, /labeled as passed/) && r.draft && !calls.includes('land'))
  ;({ r, calls } = await run({ noPr: true }))
  check('no PR fails the run', r.outcome === 'failed' && has(r, /did not open/) && !calls.includes('report'))
  ;({ r, calls } = await run({ landAlways: 3, mergeState: { ok: true, line: 'MERGED' } }))
  check('a land GitHub merged after all is a merge, named', r.outcome === 'merged' && r.reasons.length === 0 && /exit 3/.test(r.cleanup) && calls.includes('parents') && !calls.includes('draft'))
  ;({ r } = await run({ deaths: { land: 1 }, mergeState: { ok: true, line: 'MERGED' } }))
  check('so is a Land step that died after the merge', r.outcome === 'merged')
  ;({ r } = await run({ landAlways: 9 }))
  check('exit 9 with the PR still open is no merge', r.outcome === 'escalated' && has(r, /did not land/))
  ;({ r } = await run({ landAlways: 1, mergeState: null }))
  check('a merge no one can confirm says so', r.outcome === 'escalated' && has(r, /unknown/))
  ;({ r, calls } = await run({ landSeq: [6, 0] }))
  check('a conflict with main is repaired, reviewed, gated and landed', r.outcome === 'merged' && calls.includes('land repair') && calls.includes('slices r2') && calls.filter((c) => c === 'gate').length === 2 && calls.filter((c) => c === 'land').length === 2)
  ;({ r, calls } = await run({ landSeq: [3, 0] }))
  check('a land not merged yet is tried again, with nothing to repair', r.outcome === 'merged' && !calls.includes('land repair') && calls.filter((c) => c === 'gate').length === 1)
  ;({ r, calls } = await run({ landAlways: 8 }))
  check('a merge refused alike stops after three rounds, back to a draft', r.outcome === 'escalated' && r.draft && calls.filter((c) => c === 'land repair').length === 3 && calls.includes('draft'))
  ;({ r, calls } = await run({ ciSeq: ['pending', 'pending', 'pass'] }))
  check('pending CI is waited on', r.outcome === 'merged' && calls.filter((c) => c === 'ci').length === 3)

  // The batch's id.
  ;({ r, calls, prompts } = await runRaw({ par: 3, id: { ok: true, line: '2026-12-05-9' } }, '48'))
  check('with no id, one is claimed and used', r.batch === '2026-12-05-9' && /batch-2026-12-05-9/.test(prompts['integration branch']) && /batch-id and/.test(prompts['batch id']))
  for (const [why, id] of [['a failed claim', { ok: false, line: "can't read origin" }], ['an id of the wrong shape', { ok: true, line: 'done; 2026' }], ['a dead claim', null]]) {
    ;({ r, calls } = await runRaw({ par: 3, id }, '48'))
    check(`${why} stops the run`, r.outcome === 'failed' && r.step === 'batch id' && calls.length === 1)
  }
  ;({ r } = await run({ id: { ok: true, line: '2026-12-05-2' } }))
  check('a claim that answers another id than the one given stops the run', r.outcome === 'failed' && r.step === 'batch id')

  // The forms args take: a slash command passes text.
  for (const [args, named] of [['48', '48'], [' #48 50 ', '48 50'], ['48, #50,51', '48 50 51'], ['48 48', '48'], [48, '48'], [[48, '#50'], '48 50'], ['[48]', '48'],
    ['{"issues": [48], "land": false}', '48'], [{ issues: ['48'] }, '48'], [{ batch: '2026-12-05-1', issues: 48 }, '48']]) {
    ;({ calls, prompts } = await runRaw({ par: 3 }, args))
    check(`args ${JSON.stringify(args)} name ${named}`, calls.includes('scope') && prompts.scope.includes(`--named ${named} --max 98`))
  }
  for (const args of [undefined, null, '', '  ', {}]) {
    ;({ calls } = await runRaw({ par: 3 }, args))
    check(`args ${JSON.stringify(args)} take the queue`, calls.includes('select') && !calls.includes('scope'))
  }
  ;({ calls } = await runRaw({ par: 3 }, '{"issues": [48], "land": false}'))
  check('a JSON string keeps land off', !calls.includes('land') && calls.includes('report'))
  for (const args of ["48 don't land", '48 land=false', '48-50', '2026-12-05-1', '0', -1, 1.5, true, [48, 'x'], [[48]], '{"issues": [48]', { issue: 48 }, { lnad: false }, { land: 'false' },
    { issues: ['all'] }, { issues: {} }, { batch: 'x' }, { max: '5' }, { parallel: 0 }, { exclude: ['y'] }, { base: '' }, { base: 'x; y' }, { resume: 1 }, { resume: [48] }, { resume: [['x']] }, { resume: '[[]]' }, { answers: {} }]) {
    let err = null
    const f = runRaw({}, args)
    try { await f } catch (e) { err = e }
    check(`args ${JSON.stringify(args)} are refused`, err && /^batch args: .*Starting a run/.test(err.message))
  }

  // The settings: what the script can't read itself, from one step.
  ;({ r, calls } = await run({ noJev: true, findings: true }))
  check('with Jev off in the settings, no Jev step runs at all', r.outcome === 'merged' && !calls.some((c) => c.startsWith('jev')))
  ;({ r, calls } = await run({ settings: null }))
  check('a settings step dead twice stops the run before any work', r.outcome === 'failed' && r.step === 'settings' && calls.filter((c) => c === 'settings').length === 2 && !calls.includes('panel'))
  ;({ r, calls } = await run({ settings: { owner_paths: '^(oops', jev: false, gate: 'make check' } }))
  check('owner paths that are no regular expression stop the run', r.outcome === 'failed' && r.step === 'settings' && /regular expression/.test(r.reasons[0]))
  ;({ r } = await run({ settings: { owner_paths: '^lib/', jev: false, gate: 'make check' }, mainPaths: ['f1', 'lib/x.py'] }))
  check("the project's own owner paths hold a batch", r.outcome !== 'merged' && has(r, /owner's list: lib\/x\.py/))
  ;({ r, calls } = await run({ settings: { owner_paths: OWNER_RE, jev: false, gate: '' } }))
  check('a project with no gate stops at the settings, before any triage', r.outcome === 'failed' && r.step === 'settings' && /BATCH_GATE/.test(r.reasons[0]) && !calls.some((c) => c.startsWith('triage')))
  ;({ prompts } = await run({}))
  check('every step reads its section of the runbook through batch-runbook', /batch-runbook/.test(prompts['triage #1']) && /batch-runbook/.test(prompts['batch id']))

  // Every section a prompt names is in the runbook, as batch-runbook finds it: the part before a comma.
  const heads = new Set(fs.readFileSync(path.join(plugin, 'reference', 'batch-workflow.md'), 'utf8').split('\n').filter((x) => x.startsWith('## ')).map((x) => x.slice(3).toLowerCase()))
  const named = new Set()
  for (const o of [{}, { findings: true, disputes: true }, { landAlways: 4 }, { ciSeq: ['fail'] }, { conflict: 1 }, { deaths: { 'integration branch': 1 } }, { noSlices: true }]) {
    const { trace } = await run(o, { land: true })
    trace.forEach((t) => { for (const m of t.matchAll(/Section: ([^.\n]+)\./g)) named.add(m[1]) })
  }
  const missing = [...named].filter((x) => !heads.has(x.split(',')[0].trim().toLowerCase()))
  check(`every section a prompt names is in the runbook (${named.size} named)`, named.size > 25 && !missing.length)
  if (missing.length) console.log('  missing:', missing)

  console.log(`test_batch_workflow: ${checks} checks, ${failures} failures`)
  process.exit(failures ? 1 : 0)
})()
