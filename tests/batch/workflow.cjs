// Offline tests for the batch plugin's workflows/batch.js: the script's control flow, run with fake agents that
// answer by label, so scope, the choice of issues, blockers, review verification, its failure modes and the verdict are
// held without spending a token. It also holds the plugin's docs, agents and affected.sh to the scripts, and to what each
// shell test runs. Run: node tests/batch/workflow.cjs (or tests/batch/run.sh, every test)
const fs = require('fs')
const path = require('path')
const { spawnSync } = require('child_process')
const plugin = path.join(__dirname, '..', '..', 'plugins', 'batch')
const src = fs.readFileSync(path.join(plugin, 'workflows', 'batch.js'), 'utf8')
const body = src.replace(/^export const meta/m, 'const meta')
const ROLES = ['batch:batch-reader', 'batch:batch-builder', 'batch:batch-gater', 'batch:batch-runner', 'batch:batch-command']
// Each role agent's frontmatter model and effort, which a step runs with unless it passes its own.
const FRONT = Object.fromEntries(fs.readdirSync(path.join(plugin, 'agents')).filter((f) => /^batch-.*\.md$/.test(f)).map((f) => {
  const head = (/^---\n([\s\S]*?)\n---/.exec(fs.readFileSync(path.join(plugin, 'agents', f), 'utf8')) || [])[1] || ''
  const field = (k) => ((new RegExp(`^${k}: *(\\S+)`, 'm')).exec(head) || [])[1] || ''
  return [f.replace(/\.md$/, ''), { model: field('model'), effort: field('effort') }]
}))
// The test project's owner paths, as batch-settings would print them.
const OWNER_RE = '^(\\.claude/|\\.github/|docs/adr/|Cargo\\.toml$|tools/)'
// A command step's answer, { exit, out }: a script's JSON as its last line printed, after a line of its own talk.
const J = (v, exit = 0) => ({ exit, out: `log line\n${JSON.stringify(v)}` })
// batch-land's verdicts as its header gives them, by cause: [exit, next, the merged values it prints]. Below, the table
// is held to the header both ways, and real batch-land runs to both.
const LANDS = {
  merged: [0, 'done', [true]], 'merged-unreviewed': [11, 'done', [true]], pending: [3, 'retry', [false]], 'head-moved': [4, 'review', [false]],
  'owner-paths': [5, 'owner', [false]], conflict: [6, 'merge-main', [false]], behind: [7, 'merge-main', [false]], 'check-failed': [8, 'fix', [false]],
  closed: [9, 'stop', [false]], 'wrong-base': [9, 'stop', [false]], 'no-checks': [9, 'stop', [false]], blocked: [9, 'stop', [false]],
  'not-batch': [9, 'stop', [false]], 'not-ready': [9, 'stop', [false]], 'merge-refused': [9, 'stop', [false]], 'bad-pattern': [9, 'stop', [false]], 'too-many-files': [9, 'stop', [false]],
  killed: [9, 'stop', [false, null]], unheld: [10, 'stop', [false, null]], usage: [2, 'stop', [null]],
  running: [12, 'wait', [false]], 'command-retry': [13, 'retry', [false]], 'command-fix': [13, 'fix', [false]],
  'command-merge-main': [13, 'merge-main', [false]], 'command-review': [13, 'review', [false]], 'command-owner': [13, 'owner', [false]],
  'command-failed': [13, 'stop', [false]],
}
// A number names an exit's first cause above.
const causeOf = (x) => (typeof x === 'number' ? Object.keys(LANDS).find((c) => LANDS[c][0] === x) : x)
// The fake heads: full shas, as the script requires of every head it compares. H(k) is the integration branch's tip
// after k pushes; OTHER is a head no step of this run pushed.
const H = (k) => 'ab'.repeat(18) + String(k).padStart(4, '0')
const miscopied = (sha) => 'e' + sha.slice(1) // still a full sha, but no commit's
const OTHER = 'f'.repeat(40)
// landJson: batch-land's line for cause (or exit) x, echoing the PR and sha the land prompt's command names, as
// batch-land does; over: fields to change.
// holdJson(pr, sha, says): batch-land --hold's lines, its JSON last, as its header gives them: held, an open draft (says
// unset); 'MERGED' (at the reviewed head), 'MERGED other' (at OTHER), 'MERGED release' (into another base) or 'CLOSED':
// nothing to hold; 'unheld': open, couldn't be held, exit 1; 'unread': nor read, exit 1.
const holdJson = (pr, sha, says) => {
  const at = sha || H(1)
  const v = !says ? { held: true, state: 'OPEN', head: at, base: 'main' }
    : says === 'unheld' ? { held: false, state: 'OPEN', head: at, base: 'main' }
      : says === 'unread' ? { held: false, state: null, head: null, base: null }
        : says === 'MERGED other' ? { held: false, state: 'MERGED', head: OTHER, base: 'main' }
          : says === 'MERGED release' ? { held: false, state: 'MERGED', head: at, base: 'release' }
            : { held: false, state: says, head: at, base: 'main' }
  return { exit: says === 'unheld' || says === 'unread' ? 1 : 0, out: `land: #${pr} says\n${JSON.stringify({ pr, ...v, reviewed: sha || null })}` }
}
const landJson = (x, prompt, over = {}) => {
  const cause = causeOf(x)
  const [exit, next, [merged]] = LANDS[cause]
  const m = /\nbatch-land (\d+) '([0-9a-f]{40})'\n/.exec(prompt || '') || []
  const pr = m[1] ? +m[1] : null, reviewed = m[2] || null
  const head = ['merged-unreviewed', 'head-moved'].includes(cause) ? OTHER : reviewed
  const v = { merged, next, cause, exit, held: !['merged', 'merged-unreviewed', 'unheld', 'usage', 'closed', 'running'].includes(cause), reason: 'why ' + exit, pr, reviewed, head, base: 'main', ...over }
  return J(v, v.exit)
}
// A land answer given whole: cause x's line, for PR 9 at H(1), with over's changes.
const L = (x, over = {}) => ({ land: x, over })
// batch-land --owner's answer for PR 9 touching these of the owner's files: the first 50, and the count of all.
const owned = (fs) => ({ exit: fs.length ? 5 : 0, out: JSON.stringify({ pr: 9, count: fs.length, paths: fs.slice(0, 50) }) })

// Whether the plugin's guard lets the command role, which runs the command steps, or the role given, run cmd.
const guardPasses = (cmd, role = 'command') => spawnSync(path.join(__dirname, '..', '..', 'plugins', 'batch', 'hooks', 'batch-guard.sh'), {
  input: JSON.stringify({ agent_type: `batch:batch-${role}`, tool_input: { command: cmd } }), encoding: 'utf8',
}).status === 0

// The JSON a --b64 (or --state-b64) argument carries, as a string: one single-quoted standard base64 argument, then its
// --sum <bytes>:<crc32>.
const PAY = (flag = '--b64') => new RegExp(`${flag} '([A-Za-z0-9+/]*={0,2})' --sum (\\d+:[0-9a-f]{8})`)
const b64 = (p, flag = '--b64') => {
  const m = PAY(flag).exec(p || '')
  return m ? Buffer.from(m[1], 'base64').toString('utf8') : ''
}
// runbook(x): the real batch-runbook run for section x. section(x): the words it prints.
const runbook = (x) => spawnSync(path.join(plugin, 'bin', 'batch-runbook'), [x], { encoding: 'utf8' })
const section = (x) => runbook(x).stdout
// sandbox(name, tools): a folder of its own for a real script to run in, gone when the tests end: a git repository with
// empty settings and the fake commands in tools ({ file: text }). env: this process's without its BATCH_* variables,
// with the folder as the project.
const sandbox = (name, tools) => {
  const dir = fs.mkdtempSync(path.join(require('os').tmpdir(), `batch-${name}-`))
  process.on('exit', () => fs.rmSync(dir, { recursive: true, force: true }))
  spawnSync('git', ['init', '-q', dir])
  fs.writeFileSync(path.join(dir, 'batch.env'), '')
  for (const [file, text] of Object.entries(tools)) fs.writeFileSync(path.join(dir, file), text, { mode: 0o755 })
  const env = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith('BATCH_')))
  return { dir, env: { ...env, BATCH_ROOT: dir, BATCH_SETTINGS: path.join(dir, 'batch.env'), BATCH_STATE: path.join(dir, 'state') } }
}
// commentOf(prompt): the verdict comment the real batch-panel round posts for a round step's payload, run against a
// fake gh, so the words the owner reads are the script's own.
let panelBox = null
const commentOf = (prompt) => {
  panelBox = panelBox || sandbox('panel', { gh: `#!/usr/bin/env python3
import json, os, sys
a = sys.argv[1:]
if "-X" in a: open(os.environ["FIX"] + "/posted", "w").write(json.load(sys.stdin)["body"])
elif a[1] == "repos/{owner}/{repo}": print(json.dumps({"owner": {"login": "own"}}))
else: print("[]")
` })
  const { dir, env } = panelBox, posted = path.join(dir, 'posted')
  fs.rmSync(posted, { force: true })
  const r = spawnSync('python3', [path.join(plugin, 'bin', 'batch-panel'), 'round'], { cwd: dir, env: { ...env, FIX: dir, BATCH_GH: path.join(dir, 'gh') }, input: b64(prompt), encoding: 'utf8', timeout: 30000 })
  return r.status === 0 && fs.existsSync(posted) ? fs.readFileSync(posted, 'utf8') : `(no comment: exit ${r.status}, ${r.stderr})`
}
// jevRun(args, over): the real batch-jev, against a fake curl that prints $ANSWERS at $HTTP (200), or fails with $CURL_EXIT.
let jevBox = null
const jevRun = (args, over) => {
  jevBox = jevBox || sandbox('jev', { curl: '#!/usr/bin/env bash\ncat >/dev/null\nprintf \'%s\\n%s\' "$ANSWERS" "${HTTP:-200}"\nexit "${CURL_EXIT:-0}"\n' })
  const { dir, env } = jevBox
  return spawnSync(path.join(plugin, 'bin', 'batch-jev'), args,
    { cwd: dir, env: { ...env, TYPESAFE_API_KEY: 'k', PATH: `${dir}:${env.PATH}`, ...over }, input: '', encoding: 'utf8', timeout: 30000 })
}
// jevSays: how it fails a call: its exit, and the last line it prints, so what the script makes of it is held to the words
// batch-jev has.
const jevSays = (args, over = {}) => { const r = jevRun(args, over); return { exit: r.status, out: r.stderr.trim().split('\n').pop() } }
// routeOf(scores): the route the real batch-jev works out for a decision whose answers are these probabilities, against a
// fake curl, so what the script takes for Jev's word is what batch-jev prints. A null score: no answer to that question.
const routeOf = (scores) => {
  const all = { is_decision: 0.9, policy: 0.1, data_migration: 0, adr_change: 0.2, spending_or_terms: 0.05, product_direction: 0.9, sources_settle: 0.1, ...scores }
  const ANSWERS = JSON.stringify({ answers: Object.fromEntries(Object.entries(all).filter(([, p]) => p !== null).map(([k, noul]) => [k, { noul }])) })
  return JSON.parse(jevRun(['--set', 'decision', '--state', '{}'], { ANSWERS }).stdout).route
}
// Every payload a fake was handed: [label, base64, sum]. The scripts' own check (lib/common.py, payload) reads them all
// at the end, so the script's CRC-32 and the workflow's are held to agree on what the runs really sent.
const payloads = []
// What a script does with a payload: exit 65, the sum's exit, unless the base64 decodes to bytes of that sum. The test's
// own CRC-32 (zlib's) stands in for the script's here, one process per call being too slow; payloads, above, checks
// that the two agree.
const sumOf = (buf) => `${buf.length}:${(require('zlib').crc32(buf) >>> 0).toString(16).padStart(8, '0')}`
// A split's parts aren't on the command line: batch-split reads them from the Agent Split comment triage posted, and
// checks them against the sum of the parts triage returned (parts, as the fake triage returned them).
const partsOf = (o, n) => ((o.parts || {})[n] || []).map((title, i) => ({ title, body: `${title}: the whole body, café ✓ 😀\n- [ ] acceptance`, after: i ? [i - 1] : [] }))
const unsummed = (l, p, o) => {
  if (/^split /.test(l)) {
    const m = /\nbatch-split \d+ --from-issue --sum (\d+:[0-9a-f]{8})$/.exec(p || '')
    if (!m) return true
    const text = Buffer.from(JSON.stringify({ parts: partsOf(o, +l.split('#')[1]) }))
    payloads.push([l, text.toString('base64'), m[1]])
    return sumOf(text) !== m[1]
  }
  const m = PAY(/^jev /.test(l) ? '--state-b64' : '--b64').exec(p || '')
  if (!m) return true
  payloads.push([l, m[1], m[2]])
  return sumOf(Buffer.from(m[1], 'base64')) !== m[2]
}
// conforms: what in v breaks the JSON schema s, the subset the script's schemas use (type, properties, required,
// items, enum, pattern), as a list of messages. A keyword it doesn't know is a failure, so a schema that gains one gets
// a validator that reads it, not a check that silently passes.
const KNOWN = new Set(['type', 'properties', 'required', 'items', 'enum', 'pattern'])
const TYPES = {
  object: (x) => x !== null && typeof x === 'object' && !Array.isArray(x), array: Array.isArray, string: (x) => typeof x === 'string',
  integer: Number.isInteger, number: (x) => typeof x === 'number' && Number.isFinite(x), boolean: (x) => typeof x === 'boolean',
}
const conforms = (v, s, at = '$') => {
  const odd = Object.keys(s).filter((k) => !KNOWN.has(k))
  if (odd.length) return [`${at}: schema keyword ${odd.join(', ')} unknown to the test's validator`]
  if (s.type && !(TYPES[s.type] || (() => false))(v)) return [`${at}: ${JSON.stringify(v)} is not ${s.type}`]
  const out = []
  if (s.enum && !s.enum.includes(v)) out.push(`${at}: ${JSON.stringify(v)} not in ${JSON.stringify(s.enum)}`)
  if (s.pattern && !(typeof v === 'string' && new RegExp(s.pattern).test(v))) out.push(`${at}: ${JSON.stringify(v)} doesn't match ${s.pattern}`)
  if (s.type === 'object') {
    for (const k of s.required || []) if (!(k in v)) out.push(`${at}.${k}: missing`)
    for (const [k, p] of Object.entries(s.properties || {})) if (k in v) out.push(...conforms(v[k], p, `${at}.${k}`))
  }
  if (s.type === 'array' && s.items) v.forEach((x, i) => out.push(...conforms(x, s.items, `${at}[${i}]`)))
  return out
}
// Every fake answer that breaks its step's schema, across all runs: a fake the tool would refuse tests nothing.
const drift = []
// Every error the fakes threw that no scenario asked for (o.throws): an unmocked label, a bad tag, a loop. The script's
// step() turns a throw into a dead step, so without this list such a slip would pass as a step that died.
const broken = []
// A note a relay adds after the JSON on its line: no bracket in it, so the script drops it (jsonHead).
const NOTE = ' Note: the command printed this.'

function fakes(o) {
  const calls = [], prompts = {}, trace = [], refuterAsked = []
  // Each step's start (its label) and end (its label, ' ended'), in order.
  const ran = []
  // o.replay: a resume of an earlier run, { seen: its steps, how }: a finished step gives its saved answer at once: how
  // 'any', whenever it is called again as it was; 'prefix', only until the first call that isn't the one made then. lag:
  // ms a saved read of the panel takes, so that saved builds end while it runs and one read stands for several. A step
  // that died has no saved answer: it runs again. state: the branch and the gate's runs as the earlier run left them
  // (run's state), for steps that run anew after saved ones that pushed.
  const saved = o.replay ? o.replay.seen.filter((x) => x.answer !== null && x.answer !== undefined).map((x) => ({ ...x })) : []
  const left = (o.replay && o.replay.state) || { k: 1, kinds: {}, runs: {} }
  let cut = false, at = 0
  const replayed = (prompt) => {
    const i = o.replay.how === 'prefix' ? (!cut && saved[at] && saved[at].prompt === prompt ? at++ : -1) : saved.findIndex((x) => !x.used && x.prompt === prompt)
    if (i < 0) { cut = true; return null }
    saved[i].used = true
    return saved[i]
  }
  // Each call's label, prompt and the options the script passed (model, effort, schema, agentType).
  const seen = []
  const died = {}
  const merged = new Set(o.mergedBefore || [])
  // The panel's answers: each `answers r<k>` call takes the next list of o.answerSeq (none by default). An issue answered
  // there triages again with no question, unless o.askAgain holds it. o.answeredAt: { n: label }: the owner answers #n as
  // that step starts, and every read begun after that names it, as the real panel does.
  const answerSeq = [...(o.answerSeq || [])], answeredOn = new Set()
  const mainSeq = [...(o.mainSeq || [])], clashSeq = [...(o.clashSeq || [])], ciSeq = [...(o.ciSeq || [])], gateSeq = [...(o.gateSeq || [])], landSeq = [...(o.landSeq || [])], repairSeq = [...(o.repairSeq || [])], deaths = { ...(o.deaths || {}) }, throws = { ...(o.throws || {}) }
  // The PR step: each call takes the next of o.prSeq ('refused', 'refused y', by another check, 'dies' or 'open'),
  // then o.prAlways, else it opens.
  const prSeq = [...(o.prSeq || [])]
  const prCheckSeq = [...(o.prCheckSeq || [])]
  const jevChecks = [...(o.jevChecks || [])], downWhy = typeof o.jevDown === 'string' ? o.jevDown : 'TypeSafe answered HTTP 500'
  // The gate's runs by sha, each run started (its sha, " again" for --again), the gate's calls, the pushes it found, and
  // the gate repairs.
  const gates = { runs: { ...left.runs }, starts: [], calls: 0, moves: 0, repairs: 0 }
  // The integration branch's tip, which each step that pushes moves.
  let k = left.k
  const tip = () => H(k)
  // kinds[j]: what the push that made H(j) was, which batch-slices reads: 'main' a merge of origin/main that resolved
  // cleanly (it adds nothing to review), anything else a change.
  const kinds = { ...left.kinds }
  const push = (kind) => { k++; kinds[k] = kind }
  let lastMain = 'same' // what the last merge main met: a 'main conflict' step resolves it, or (blocked) can't
  // Every answer, the overrides a scenario passes in included, is checked against opts.schema. o.trail: { label: text },
  // text appended to the last line of that label's answer (its out), after the fake answered as it would, so its state
  // stays as it is: a relay that added a note. o.relayExit: { label: [exits] }: the exits that label's next answers are
  // relayed with, in place of the command's own: a relay that read one from the output.
  const relayExit = Object.fromEntries(Object.entries(o.relayExit || {}).map(([l, xs]) => [l, [...xs]]))
  const agent = async (prompt, opts) => {
    let v
    ran.push(opts.label)
    const was = o.replay ? replayed(prompt) : null
    if (was) {
      calls.push(opts.label)
      prompts[opts.label] = prompt
      if (o.replay.lag && /^answers/.test(opts.label)) await new Promise((res) => setTimeout(res, o.replay.lag))
      ran.push(`${opts.label} ended`)
      return was.answer
    }
    try { v = await answer(prompt, opts) } catch (e) { if (!e.fake) broken.push(`${opts.label}: ${e.message}`); throw e } finally { ran.push(`${opts.label} ended`) }
    if (o.trail && opts.label in o.trail && v && typeof v.out === 'string') v = { ...v, out: v.out + o.trail[opts.label] }
    if (v && relayExit[opts.label] && relayExit[opts.label].length) v = { ...v, exit: relayExit[opts.label].shift() }
    if (v !== null && v !== undefined && opts.schema) {
      const bad = conforms(v, opts.schema)
      if (bad.length) drift.push(`${opts.label}: ${bad.join('; ')}`)
    }
    const step = seen.find((x) => x.label === opts.label && x.prompt === prompt && !('answer' in x))
    if (step) step.answer = v
    return v
  }
  const answer = async (prompt, opts) => {
    const l = opts.label
    calls.push(l)
    prompts[l] = prompt
    trace.push(l + '\n' + prompt)
    seen.push({ label: l, prompt, opts })
    if (calls.length > 3000) throw new Error('more than 3000 steps: the script loops')
    // Every step runs as one of the plugin's role agents, batch:<role>, which limit its tools.
    if (!ROLES.includes(opts.agentType)) throw new Error(`${l}: agentType ${opts.agentType}`)
    if (!fs.existsSync(path.join(plugin, 'agents', opts.agentType.split(':')[1] + '.md'))) throw new Error(`${l}: no agents/${opts.agentType}.md`)
    // Every prompt opens with the board's tag (hooks/batch-step.sh).
    const tag = /^\[batch-step batch=(\S+) phase=(\S+) label=(\S+) issue=(\d+) model=(\S+) effort=(\S+) parallel=(\d+)\]\n/.exec(prompt)
    if (!tag || tag[2] !== opts.phase || tag[3] !== l.replace(/\s+/g, '_')) throw new Error(`${l}: no batch-step tag`)
    tag.shift()
    // The steps before the claim (settings, the Jev check, the claim itself) name no batch; every later one, the claimed id.
    const early = ['settings', 'batch id'].includes(l) || /^hold \d+$/.test(l)
    if (early ? tag[0] !== 'unclaimed' : !/^\d{4}-\d{2}-\d{2}-\d+$/.test(tag[0])) throw new Error(`${l}: tag batch=${tag[0]}`)
    // The tag reports what runs: the step's own model and effort, else its role agent's frontmatter.
    const front = FRONT[opts.agentType.split(':')[1]] || {}
    if (tag[4] !== (opts.model || front.model) || tag[5] !== (opts.effort || front.effort)) throw new Error(`${l}: tag model=${tag[4]} effort=${tag[5]}, but it runs ${opts.model || front.model}/${opts.effort || front.effort}`)
    seen[seen.length - 1].model = tag[4]
    seen[seen.length - 1].effort = tag[5]
    if (+tag[6] !== (o.par || 2)) throw new Error(`${l}: tag parallel ${tag[6]}`)
    const n = +((l.match(/#(\d+)/) || [])[1] || 0)
    if (+tag[3] !== n) throw new Error(`${l}: tag issue ${tag[3]}`)
    const blocked = o.blocked || {}
    // o.takes: { label: ms }, how long a step takes (o.slow: a build, by its issue).
    if (o.takes && o.takes[l]) await new Promise((res) => setTimeout(res, o.takes[l]))
    if (deaths[l] > 0) { deaths[l]--; return null }
    // o.throws: { label: n }, the first n calls reject, as agent() does when structured output never validates.
    if (throws[l] > 0) { throws[l]--; const e = new Error(`${l}: structured output failed validation five times`); e.fake = true; throw e }
    // o.raw: a step's answer as it is, whatever the label would answer.
    if (o.raw && l in o.raw) return o.raw[l]
    // A payload that doesn't match its sum, or has none, is what the script refuses: exit 65, a dead step.
    if (/^(ask |split |merge #|round$|jev (?!check$))/.test(l) && unsummed(l, prompt, o)) return { exit: 65, out: 'the base64 argument doesn\'t match its --sum' }
    if (l === 'batch id') return o.id === undefined ? { exit: 0, out: '2026-12-05-1' } : o.id
    if (l === 'panel') return { exit: o.noPanel ? 1 : 0, out: 'http://127.0.0.1:8799' }
    // batch-panel round: recorded, and with a PR and report, the verdict comment posted (o.commentFails: refused).
    if (l === 'round') {
      const v = JSON.parse(b64(prompt) || '{}')
      const c = v.pr && v.report ? (o.commentFails ? 'failed' : 'posted') : 'none'
      return J({ batch: o.roundBatch || v.batch, recorded: true, comment: c, why: c === 'failed' ? 'GitHub refused: HTTP 502' : '' })
    }
    if (l.startsWith('answers r')) {
      if (o.answersDie) return null
      const asked = prompt.split('--issues ')[1].split('\n')[0].split(' ').filter((x) => /^\d+$/.test(x)).map(Number)
      const given = Object.entries(o.answeredAt || {}).filter(([, at]) => ran.includes(at)).map(([x]) => +x)
      const got = (o.answeredAt ? given : answerSeq.shift() || []).filter((x) => asked.includes(x))
      got.forEach((x) => answeredOn.add(x))
      return J({ answered: got })
    }
    if (l === 'leftovers') return o.leftovers === undefined ? J({ removed: [], kept: [], left: [] }) : o.leftovers && J(o.leftovers)
    // batch-panel ask: the questions on the panel, and the Decider's answers saved (o.settleFails: GitHub refused them).
    if (l.startsWith('ask ')) {
      if (o.askFails) return null
      if (o.stepExit && prompt.includes('--from-step ')) return { exit: o.stepExit, out: 'panel: step unavailable' }
      const j = JSON.parse(b64(prompt))
      return J({ asked: j.questions.length, saved: o.settleFails ? 0 : j.answers.length, unsaved: o.settleFails && j.answers.length ? 'GitHub refused' : '' })
    }
    if (l.startsWith('split ')) return o.splitFails ? null : J({ created: [71, 72] })
    if (l === 'settings') {
      // batch-settings --start: the settings, Jev's probe (o.noJev: off, not asked; o.jevDown: no answer, true or why) and the PRs
      // left marked batch-landing (o.landing; o.landingUnread: not listed), each then held.
      // o.preflight: the preflight's result ({ ok, why }), BATCH_PREFLIGHT set. o.settles: BATCH_SETTLE_TOPICS.
      const v = { owner_paths: OWNER_RE, jev: !o.noJev, gate: 'make check', worktrees: '/wt', preflight: o.preflight ? 'check-it' : '', pr_title: o.prTitle || '', land_asks: o.landAsks || 12, migrations: 1, settle_topics: o.settles || '', problems: [], jev_ok: o.noJev ? null : !o.jevDown, jev_why: !o.noJev && o.jevDown ? `batch-jev: ${downWhy}` : '', landing: o.landingUnread ? null : o.landing || [], preflight_ok: o.preflight || null, milestone: +(/--milestone (\d+)/.exec(prompt) || [])[1] || null, ...o.settings }
      return o.settings === null ? null : J(v)
    }
    if (/^hold \d+$/.test(l)) return holdJson(+l.split(' ')[1], '', o.markedSays)
    // The Jev check before a group of Deciders: each takes the next of o.jevChecks ('up', or why it is down), then goes by
    // o.jevDown, as batch-jev --probe prints it.
    if (l === 'jev check') {
      const x = jevChecks.length ? jevChecks.shift() : o.jevDown ? downWhy : 'up'
      return x === 'up' ? J({ ok: true }) : { exit: 1, out: `batch-jev: ${x}` }
    }
    if (l === 'scope' || l === 'select') {
      const v = { order: (o.order || [1, 2, 3, 4]).map((k) => ({ number: k, title: (o.titles || {})[k] || 't' + k, blocked_by: blocked[k] || [] })), parents: [], skipped: [], queue_empty: !!o.queueEmpty, ...(o.ignored ? { ignored: o.ignored } : {}) }
      return J(v)
    }
    if (l.startsWith('triage')) {
      if (o.triageDies === n) return null
      if (o.triageOnce === n && !died[n]) { died[n] = 1; return null }
      const files = (o.files && o.files[n]) || (n === 3 ? ['shared'] : n === 1 ? ['shared', 'f1'] : ['f' + n])
      return { number: n, title: 't' + n, ready: n !== 4, why: n === 4 ? 'no acceptance' : '', brief: 'b', files, migration: (o.migrations || []).includes(n), area: 'pipeline', size: 1, decisions: [...((o.asks || [2]).includes(n) && (!answeredOn.has(n) || (o.askAgain || []).includes(n)) ? [{ id: 'd1', kind: 'question', question: "what's q", recommendation: 'r', sources: [] }] : []), ...((o.tasks || []).includes(n) && !answeredOn.has(n) ? [{ id: 't1', kind: 'task', question: 'plug it in', recommendation: '', sources: [] }] : [])], jev: {}, ...((o.triageJev || {})[n] ? { jev_error: o.triageJev[n] } : {}), parts: partsOf(o, n) }
    }
    if (l.startsWith('decide')) {
      if (o.decideDies) return null
      // A review's Decider (decide #n r<k>) settles what the fixer raised, or, with o.reviewAsks, sends it to the owner.
      // o.reviewRoute: Jev's route, which it relays for each.
      if (/ r\d+$/.test(l)) {
        if (o.reviewDecideDies) return null
        const put = JSON.parse(prompt.split('Decisions: ')[1])
        return { number: n, settled: o.reviewAsks ? [] : put.map((x) => ({ id: x.id, answer: 'keep it', sources: ['doc'] })), escalate: o.reviewAsks ? put.map((x) => ({ id: x.id, question: x.question, recommendation: 'keep it', options: ['keep it', 'change it'], recommended: 0, why: 'policy' })) : [], jev: o.reviewRoute ? Object.fromEntries(put.map((x) => [x.id, o.reviewRoute])) : {} }
      }
      if (o.unanswered) return { number: n, settled: [], escalate: [], jev: {} }
      if (o.decideSays) return { number: n, settled: [], escalate: [], jev: {}, ...(Array.isArray(o.decideSays) ? o.decideSays.length > 1 ? o.decideSays.shift() : o.decideSays[0] : o.decideSays) }
      return { number: n, settled: o.escalate ? [] : [{ id: 'd1', answer: 'r', sources: [] }], escalate: o.escalate ? [{ id: 'd1', question: 'q', recommendation: 'r', options: ['q', 'r'], recommended: 1, why: 'policy' }] : [], jev: {} }
    }
    if (l === 'integration branch') return J({ branch: '1-batch-x', worktree: '/w', head: tip() })
    // o.heldNow: the issue was labeled to stay out after the round chose it.
    if (l.startsWith('capacity') && o.unread === n) return J({ number: n, ok: false, why: "GitHub couldn't be read for 480s" }, 1)
    if (l.startsWith('capacity')) return o.heldNow === n ? J({ number: n, ok: false, why: 'labeled held' }, 3) : { exit: o.noCap === n ? 75 : 0, out: '{}' }
    if (l.startsWith('build')) {
      if (o.slow && o.slow[n]) await new Promise((res) => setTimeout(res, o.slow[n])) // a build that takes a while
      if (o.buildDies === n) return null
      return { number: n, status: o.stuck === n ? 'stuck' : 'done', leaf_branch: 'leaf', worktree: '/l', tests_run: [], self_review_fixed: 0, open_notes: (o.notes || {})[n] || [], summary: o.stuck === n ? (o.why || 'too hard') : '' }
    }
    // batch-merge: exit 3 on a conflict, which a builder's resolve #n takes (o.unresolved: it can't).
    if (l.startsWith('merge #')) {
      if (o.conflict === n) return J({ merged: false, conflict: true, cleaned: false, why: 'conflicts with 1-batch-x in: shared', head: tip() }, 3)
      merged.add(n)
      if (o.mergeDies === n) return null // pushed, then died
      return J({ merged: true, conflict: false, cleaned: true, why: '', head: tip() })
    }
    if (l.startsWith('resolve')) {
      if (o.unresolved) return { merged: false, notes: 'both rewrite parse()', cleaned: false }
      merged.add(n)
      return { merged: true, notes: '', cleaned: true }
    }
    // base_merged: o.baseMerged, else whether the base is origin/main.
    if (l === 'ledger') return o.ledgerDies ? null : o.ledger ? J(o.ledger) : J({ merged: [...merged].sort(), head: tip(), removed: [], kept: o.kept || [], base_open_issues: o.baseOpen || [], base_merged: o.baseMerged !== undefined ? o.baseMerged : / --base origin\/main /.test(prompt) })
    // batch-branch sync: origin's head moved (someone pushed), and the worktree is brought to it; o.syncRefused: it
    // can't be fast-forwarded (exit 1).
    if (l.startsWith('sync r')) {
      if (o.syncRefused) return J({ ok: false, head: tip(), why: "1-batch-x isn't behind origin/1-batch-x: it diverged from it, so it can't be fast-forwarded" }, 1)
      push('push') // someone else's push, which the sync brings in
      return J({ ok: true, head: tip(), why: '' })
    }
    // batch-slices <branch> --base <base> [--since <sha>] [--at <sha>], as its contract gives it: the tip is --at, which
    // must be origin's (else exit 1), or origin's; round 1 slices the branch against the base, a later round only what
    // the pushes since --since changed, and a merge of main that resolved cleanly (kinds 'main') changes nothing. crc is
    // the --sum of {head, slices}, by the test's own CRC-32 (zlib's). o.noChanges: round 1 finds no change.
    // o.slicePaths: more paths in round 1's slice (a directory prefix, a non-ASCII name). Relays that go wrong, each on
    // the first call of the label only: o.badSliceHead, a head that isn't a sha; o.badCrc, a crc a character off;
    // o.countOff, slices [] with changed 3. o.staleSlice: every later round answers the tip before the last push.
    if (l === 'slices' || l.startsWith('slices r')) {
      const m = /\nbatch-slices 1-batch-x --base (\S+)(?: --since ([0-9a-f]{40}))?(?: --at ([0-9a-f]{40}))?$/.exec(prompt)
      if (!m) throw new Error(`${l}: command ${prompt.split('\n').pop()}`)
      if (m[3] && m[3] !== tip()) return J({ error: `--at ${m[3]} isn't origin/1-batch-x` }, 1)
      const from = m[2] ? +m[2].slice(-4) : 0
      if (m[2] && (m[2] !== H(from) || from > k)) return J({ error: `${m[2]} isn't an ancestor of the tip` }, 1)
      const first = !died[`slices ${l}`]
      died[`slices ${l}`] = 1
      let slices
      if (!m[2]) slices = o.noChanges ? [] : [{ id: 's1', paths: ['f1', ...(o.ownerPaths || []), ...(o.slicePaths || [])], issues: [1], lines: 10 }, ...(o.moreSlices ? [{ id: 's2', paths: ['g/'], issues: [2, 1], lines: 1400 }, { id: 's3', paths: ['h1'], issues: [3], lines: 1500 }] : [])]
      else slices = Array.from({ length: k - from }, (_, i) => kinds[from + 1 + i]).some((x) => x !== 'main') ? [{ id: 's1', paths: ['f1', ...(o.latePaths || [])], issues: [1], lines: 5 }] : []
      if (o.countOff && first) slices = []
      const changed = o.countOff && first ? 3 : slices.reduce((n, x) => n + x.paths.length, 0)
      const head = o.badSliceHead && first ? 'head1' : o.staleSlice && m[2] ? H(k - 1) : tip()
      let crc = sumOf(Buffer.from(JSON.stringify({ head, slices })))
      if (o.badCrc && first) crc = crc.replace(/.$/, (c) => (c === '0' ? '1' : '0'))
      // o.headOff: the relay miscopied one hex character of the head; it is still a full sha, and only the crc catches it.
      if (o.headOff && first) return J({ head: head.replace(/.$/, (c) => (c === '0' ? '1' : '0')), slices, changed, crc })
      return J({ head, slices, changed, crc })
    }
    if (l.startsWith('spec') || l.startsWith('standards')) {
      if (o.lensDies && l.startsWith('spec')) return null
      const round = +l.split(' r').pop()
      // o.found: { pass: its findings }, what that pass's lenses find, and no other pass's.
      if (o.found) return { findings: o.found[round] || [] }
      // o.findIn: the rounds that find something, else the first o.findRounds (1).
      if (!o.findings || !((o.findIn ? o.findIn.includes(round) : round <= (o.findRounds || 1)) || o.sticky)) return { findings: [] }
      // o.long: each finding's file and text far past what a round record carries.
      if (o.many) return { findings: Array.from({ length: o.many }, (_, i) => ({ file: o.long ? 'src/' + 'x'.repeat(300) : 'f1', line: i, issue: 1, finding: (o.long ? 'y'.repeat(400) : 'bug ') + i, why: '' })) }
      const text = o.twoOnLine && l.startsWith('standards') ? 'tenant_id unbound' : o.quote ? "it's a bug" : 'bug'
      // o.twoIssues: a second finding, for issue 2, beside issue 1's.
      return { findings: [{ file: 'f1', line: 1, issue: 1, finding: text, why: '' }, ...(o.twoIssues ? [{ file: 'f2', line: 2, issue: 2, finding: 'bug 2', why: '' }] : [])] }
    }
    // A refuter is one agent for all it is given: it answers each finding, or dispute, by the id on its prompt's last line.
    if (l.startsWith('refute')) {
      const ids = JSON.parse(prompt.slice(prompt.lastIndexOf('\n') + 1).replace(/^(Findings|Disputes): /, '')).map((f) => f.id)
      refuterAsked.push([l, ids])
      // o.refuteIds: only these ids refuted (by both refuters), in place of o.refuted's all or none.
      // o.repeats: { id: the id it names as the waiting finding that one repeats }; o.repeats2, the second refuter's.
      // o.refuted2: whether the second refuter refutes, when not as the first.
      const same = (l.startsWith('refute2') && o.repeats2) || o.repeats || {}
      const say = (refuted) => ({ verdicts: ids.map((id) => ({ id, refuted: o.refuteIds && !l.startsWith('refute dispute') ? o.refuteIds.includes(id) : refuted, why: '', ...(id in same ? { repeats: same[id] } : {}) })) })
      if (l.startsWith('refute dispute')) return say(!!o.fixerRight)
      if (l.startsWith('refute2')) return say(o.refuted2 !== undefined ? o.refuted2 : !!o.refuted)
      return o.refuterDies ? null : say(!!o.refuted)
    }
    if (l.startsWith('jev')) return J({ answers: { more_than_nit: { noul: 0.9 } }, route: { keep: o.jevKeep || 'yes', kind: 'defect' } })
    if (l.startsWith('fix')) {
      if (o.fixDies) return null
      const fs_ = JSON.parse(prompt.split('Findings: ')[1]), ids = fs_.map((x) => x.id)
      if (o.disputes) return { fixed: [], not_fixed: ids.map((id) => ({ id, why: 'it is fine' })), undecided: [] }
      // o.undecides: issue 1's findings turn on a decision until they come back with its answer ('always': then too).
      // A list: only the findings of these ids.
      const un = fs_.filter((f) => o.undecides && (Array.isArray(o.undecides) ? o.undecides.includes(f.id) && !f.answer : f.issue === 1 && (o.undecides === 'always' || !f.answer)))
      const did = ids.filter((id) => !un.some((f) => f.id === id))
      // o.fixOmits: findings the fixer's answer leaves out: 'all', or those of the ids it lists, the first time each.
      const out = o.fixOmits === 'all' ? did : did.filter((id) => (o.fixOmits || []).includes(id) && !died[`omit ${id}`] && (died[`omit ${id}`] = 1))
      if (out.length < did.length && !o.asBuilt) push('fix') // o.asBuilt: the answer keeps what is there, or a fixer says fixed and pushes nothing
      return { fixed: did.filter((id) => !out.includes(id)), not_fixed: [], undecided: un.map((f) => ({ id: o.strangeId ? '9 r9' : f.id, issue: f.issue, question: 'SECRET keep or change?', recommendation: 'keep it', sources: ['#1: both'] })) }
    }
    // batch-gate --into <branch> --at <sha> [--again], as its contract gives it: runs are keyed by sha. The first call
    // for a sha, or --again on its finished run, checks the preconditions, else refuses (origin's tip isn't the sha: the
    // branch moved; o.gateDirty: uncommitted changes), then starts a run, which takes the next of o.gateSeq, else
    // o.gateAlways, else a pass: { failed: [names] } fails, { pending: n } is pending for n asks first, {} passes. --again
    // while a run goes on is refused. A call for a finished run answers its result at once and runs nothing. o.gateMoves:
    // the first n calls find origin moved by someone else's push. crc is the --sum of {state, head, failed}, by the
    // test's own CRC-32. Relays that go wrong, on the first call only: o.gateForge, the state turned to pass with the crc
    // left as printed; o.gateOther, a pass line of another head, its crc its own; o.gateBadCrc, the crc a character off.
    if (l === 'gate') {
      const m = /\nbatch-gate --into (\S+) --at (\S+)( --again)?$/.exec(prompt)
      if (!m || m[1] !== '1-batch-x' || !/^[0-9a-f]{40}$/.test(m[2])) return { exit: 2, out: `gate: usage: ${prompt.split('\n').pop()}` }
      const sha = m[2], again = !!m[3], first = gates.calls++ === 0
      const say = (state, failed, why = '') => {
        let v = { state, head: sha, failed, why, log: `/state/gate/1-batch-x/${sha}.log` }
        let crc = sumOf(Buffer.from(JSON.stringify({ state: v.state, head: v.head, failed: v.failed })))
        if (first && o.gateForge) v = { ...v, state: 'pass', failed: [] }
        if (first && o.gateOther) { v = { ...v, state: 'pass', head: OTHER, failed: [] }; crc = sumOf(Buffer.from(JSON.stringify({ state: 'pass', head: OTHER, failed: [] }))) }
        if (first && o.gateBadCrc) crc = crc.replace(/.$/, (c) => (c === '0' ? '1' : '0'))
        return J({ ...v, crc })
      }
      if (gates.moves < (o.gateMoves || 0)) { gates.moves++; push('push') }
      let run = gates.runs[sha]
      if (!run || (again && run.done)) {
        if (sha !== tip()) return say('refused', [], `head-moved: origin/1-batch-x is ${tip()}, not ${sha}`)
        if (o.gateDirty) return say('refused', [], 'dirty: the worktree has changes: M f1 (the branch moved on, they say)')
        const x = gateSeq.shift() || o.gateAlways || {}
        run = gates.runs[sha] = { left: x.pending || 0, failed: x.failed || [], done: false }
        gates.starts.push(again ? `${sha} again` : sha)
      } else if (again && !run.done) return say('refused', [], `running: the gate run for ${sha} is still going: ask without --again to wait for it`)
      if (run.left > 0) { run.left--; return say('pending', []) }
      run.done = true
      return say(run.failed.length ? 'fail' : 'pass', run.failed)
    }
    // batch-main: 'same' (nothing to merge), 'moved' (merged and pushed), 'conflict' (exit 3: the gater's main conflict
    // step resolves it, moving the tip), 'blocked' (exit 3, and the gater can't), 'failed' (exit 1), 'badhead', 'miscopied'
    // (moved, its head relayed a character off), 'clash' (merged and pushed, and with --since it may hold a clashing
    // migration; without, it says nothing of one). A --since the branch doesn't hold rules none out.
    if (l === 'merge main') {
      const x = lastMain = mainSeq.shift() || 'same'
      const [, since] = /\nbatch-main --into 1-batch-x --since (\S+)$/.exec(prompt) || []
      const may_clash = since ? x === 'clash' || !Array.from({ length: k + 1 }, (_x, j) => H(j)).includes(since) : null
      if (['moved', 'clash', 'miscopied'].includes(x)) push('main')
      if (x === 'conflict' || x === 'blocked') return J({ ok: false, conflict: true, why: 'conflicts with origin/main in: Cargo.lock', head: tip(), may_clash }, 3)
      if (x === 'failed') return J({ ok: false, conflict: false, why: 'origin/1-batch-x has diverged', head: '', may_clash }, 1)
      return J({ ok: true, conflict: false, why: '', head: x === 'badhead' ? 'HEAD' : x === 'miscopied' ? miscopied(tip()) : tip(), may_clash })
    }
    // The gater's look at a merge that may hold a clashing migration: the next of o.clashSeq, 'renumbered' (pushed),
    // 'fits' (no clash, nothing pushed), 'blocked', 'badhead' or 'miscopied' (fits, its head a character off), else
    // 'renumbered'.
    if (l === 'main migrations') {
      const x = clashSeq.shift() || 'renumbered'
      if (x === 'blocked') return { ok: false, why: 'both add the column plan', head: '' }
      if (x === 'renumbered') push('renumber')
      return { ok: true, why: '', head: x === 'badhead' ? 'HEAD' : x === 'miscopied' ? miscopied(tip()) : tip() }
    }
    if (l === 'main conflict') {
      if (lastMain === 'blocked') return { ok: false, why: 'too tangled', head: '' }
      push('resolve')
      return { ok: true, why: '', head: tip() }
    }
    if (l === 'pr') {
      if (o.noPr) return null
      const x = prSeq.shift() || o.prAlways || 'open'
      if (x === 'dies') return null
      return x.startsWith('refused') ? { pr: 0, url: '', why: x === 'refused y' ? 'check_y fails at f2:3' : 'check_x fails at f1:2' } : { pr: 9, url: 'u', why: '' }
    }
    // batch-pr check: the PR its command names, as asked (a draft from the branch to main, closing what it was given),
    // changed by the next of o.prCheckSeq.
    if (l === 'pr check') {
      const m = /\nbatch-pr check (\d+) --head (\S+)( --title '[^']*')?(?: --closes ([\d ]+))?$/.exec(prompt) || []
      const over = prCheckSeq.shift() || {}
      return J({ pr: +m[1], ok: true, draft: true, head: m[2], base: 'main', closes: m[4] ? m[4].split(' ').map(Number) : [], missing: [], extra: [], title: m[3] ? true : null, why: '', ...over })
    }
    // batch-ci --wait: its JSON, the state its rules give.
    if (l === 'ci') { const x = ciSeq.shift() || o.ciAlways || 'pass'; return J({ state: x.state || x, failed: x.failed || (x === 'fail' ? ['rust'] : []), head: typeof x === 'object' && 'head' in x ? x.head : tip() }) }
    if (l === 'ci repair' || l === 'land repair' || l === 'pr repair') { const x = repairSeq.shift() || 'fixed'; if (x === 'fixed') push('repair'); return { action: x, why: 'because' } }
    // A gate repair also names the failures it read in the log: the next of o.repairNames, else o.repairNamesAlways, else
    // none. o.repairWhy: its why.
    if (l === 'gate repair') {
      const x = repairSeq.shift() || 'fixed'
      if (x === 'fixed') push('repair')
      return { action: x, why: o.repairWhy || 'because', names: (o.repairNames || [])[gates.repairs++] || o.repairNamesAlways || [] }
    }
    // batch-land --passed: the line it prints, for the PR its command names (o.passedPr: another): a draft, or ready
    // with o.passedReady (BATCH_PASSED_READY=1). o.passedBrackets: the text it prints there instead.
    if (l === 'passed') {
      if (o.passedFails) return { exit: 1, out: `land: #9 couldn't be turned back into a draft with auto-merge off` }
      return { exit: 0, out: `land: #${o.passedPr || +/\nbatch-land --passed (\d+)/.exec(prompt)[1]} passed and waits on the owner${o.passedBrackets !== undefined ? o.passedBrackets : ` (${o.passedReady ? 'ready, auto-merge off' : 'a draft'}, labeled batch-passed)`}` }
    }
    // batch-land --hold after a land (holdJson): o.holdSays what the hold finds, o.draftFails that it can't hold the PR,
    // o.holdAnswer the step's answer as it is.
    if (l === 'pr hold') return holdJson(+/\nbatch-land --hold (\d+)$/m.exec(prompt)[1], '', o.holdSays)
    if (l === 'draft') {
      if (o.holdAnswer !== undefined) return o.holdAnswer
      const [, pr, sha] = /\nbatch-land --hold (\d+) ([0-9a-f]{40})$/m.exec(prompt) || []
      return holdJson(+pr, sha, o.draftFails ? (o.draftFails === 'unread' ? 'unread' : 'unheld') : o.holdSays)
    }
    // A number or a cause is batch-land's line for it, as its header gives it; L(x, over) the same with fields changed;
    // any other object is the step's answer as it is.
    if (l === 'land') {
      // batch-land matches the owner's paths first of all it checks: o.ownerFiles makes it answer 5 (next: owner).
      const x = landSeq.length ? landSeq.shift() : o.landAlways || ((o.ownerFiles || []).length ? 5 : 0)
      return typeof x === 'number' || typeof x === 'string' ? landJson(x, prompt) : x && x.land !== undefined ? landJson(x.land, prompt, x.over) : x
    }
    // The owner check: o.ownerFiles, the PR's files on the owner's list (exit 5), or o.ownerCheck, the answer as it is.
    if (l === 'owner check') return o.ownerCheck !== undefined ? o.ownerCheck : owned(o.ownerFiles || [])
    if (l === 'parents') return J({ closed: [100], left: [] })
    if (l === 'remove branch') return J({ removed: true, why: '' })
    // batch-branch remove <branch> --merged <pr>, as its contract gives it: exit 0 and its JSON whether it removed or
    // refused. It removes only for the round's own branch and PR (GitHub says it merged from that branch at its tip);
    // o.keepMerged: it refuses anyway, saying this (a dirty worktree, a tip past the merged head).
    if (l === 'remove merged') {
      const ok = !o.keepMerged && /\nbatch-branch remove 1-batch-x --merged 9$/.test(prompt)
      return J({ removed: ok, why: ok ? '' : o.keepMerged || "PR #9 didn't merge from 1-batch-x at its tip: left as it is" })
    }
    // batch-branch free <branch>: its JSON, exit 0, whether it freed or not. o.freeFails: why it didn't.
    if (l === 'free worktree') return J({ freed: !o.freeFails, why: o.freeFails || '' })
    throw new Error('unmocked agent ' + l)
  }
  const parallel = (ts) => Promise.all(ts.map((t) => t().catch(() => null)))
  const pipeline = (items, ...stages) => Promise.all(items.map(async (it, i) => {
    let v = it
    for (const s of stages) { try { v = await s(v, it, i) } catch { return null } }
    return v
  }))
  return { agent, parallel, pipeline, calls, prompts, trace, seen, gates, refuterAsked, ran, state: () => ({ k, kinds, runs: gates.runs }) }
}

const run = (o, args) => runRaw(o, { batch: '2026-12-05-1', parallel: 2, ...args })
// runRaw: args exactly as the Workflow tool would hand them to the script. o.body: the script's body to run instead (a
// mutant). logs: every line the script logged.
async function runRaw(o, args) {
  const f = fakes(o)
  const logs = []
  const fn = new Function('args', 'agent', 'parallel', 'pipeline', 'phase', 'log', 'return (async () => {' + (o.body || body) + '})()')
  const r = await fn(args, f.agent, f.parallel, f.pipeline, () => {}, (m) => logs.push(String(m)))
  return { r, calls: f.calls, prompts: f.prompts, trace: f.trace, seen: f.seen, logs, gates: f.gates, refuterAsked: f.refuterAsked, ran: f.ran, state: f.state() }
}

// A run that never ends leaves node nothing to do, and it would exit 0 with no word: that is a failure.
let ended = false
process.on('exit', (code) => { if (!ended && !code) { console.error('test_batch_workflow: FAIL a run never ended'); process.exitCode = 1 } })
let checks = 0, failures = 0
function check(desc, ok) { checks++; if (!ok) { failures++; console.error('test_batch_workflow: FAIL ' + desc) } }
const has = (r, re) => re.test(r.reasons.join(' | '))
const count2 = (calls, l) => calls.filter((c) => c === l).length
// relayed: a command step's prompt, its board tag and then its command, with no runbook section to read (the relay's
// rules are its agent definition's). cmdLine: the command, the prompt's last line when no note follows it.
const relayed = (p) => /^\[batch-step [^\]\n]*\]\nRun exactly this one command/.test(p || '') && !/runbook|Section:/i.test(p || '')
const cmdLine = (p) => String(p || '').split('\n').pop()

;(async () => {
  let { r, calls, prompts, seen, logs } = await run({}, { land: false })
  check('a clean batch is clean, waiting on the owner', r.outcome === 'clean' && r.reasons.length === 0)
  check('with land off, nothing lands', !calls.includes('land'))
  check('the verdict is commented on the PR by the round step, no agent', !calls.includes('report') && commentOf(prompts.round).includes(`clean at ${H(1)}: it is a draft, so mark it ready to merge it`) && r.commented)
  check('an unready issue waits on the owner', r.dropped.some((d) => d.number === 4 && d.kind === 'owner-answer' && /answer/.test(d.why)))
  check("the result carries what the round's record needs from the script", r.measured.max === 10 && r.measured.parallel === 2 && r.measured.land === false
    && JSON.stringify(r.measured.built.map((b) => b.number)) === '[1,2,3]' && r.measured.built[2].after.includes(1) && r.measured.built.every((b) => Array.isArray(b.blocked_by)) && !('chosen' in r.measured))
  check('an issue sharing a file with a chosen one stays in the round, built after it', !r.dropped.some((d) => d.number === 3) && calls.indexOf('build #3') > calls.indexOf('merge #1'))
  check('the rest merge', JSON.stringify(r.merged) === '[1,2,3]')
  check('the queue is ranked in code, by batch-scope --queue, as far down as two waves of triage reach', calls.includes('select') && !calls.includes('scope') && /\nbatch-scope --queue --max 22$/.test(prompts.select))
  check('the start is one step, the settings, the Jev check and the PRs left landing; then the claim, then the panel', calls.slice(0, 3).join() === 'settings,batch id,panel' && /\nbatch-settings --start$/.test(prompts.settings) && /in the foreground with a Bash timeout of 600000 ms/.test(prompts.settings))
  check('a given id is claimed as given', /batch-id --claim 2026-12-05-1( |$)/m.test(prompts['batch id']))

  ;({ r, calls } = await run({}, { land: true }))
  check('with land on, a clean batch merges', r.outcome === 'merged' && calls.includes('land') && r.commented)
  ;({ r, calls } = await run({}))
  check('land is on by default', r.outcome === 'merged' && calls.includes('land'))
  ;({ r, calls } = await run({ landAlways: 9 }, { land: true }))
  check('a land that stops escalates, held as a draft', r.outcome === 'escalated' && has(r, /did not land/) && r.draft && calls.includes('draft'))
  ;({ r, calls, prompts } = await run({}, { land: false }))
  check('  the record knows why the owner has it', JSON.stringify(r.measured.held) === '["land-off"]')
  check('with land off, a clean batch is labeled as passed, not landed', r.outcome === 'clean' && r.passed && calls.includes('passed') && !calls.includes('land') && /batch-land --passed 9/.test(prompts.passed))

  ;({ r, calls, prompts } = await run({}, { issues: [100] }))
  check('named issues resolve their scope with the script', calls.includes('scope') && /batch-scope --named 100/.test(prompts.scope))

  // A milestone: checked before an id is claimed, read again by each round, and followed as named issues are.
  ;({ r, calls, prompts } = await run({}, { milestone: 3, exclude: [5] }))
  check('a milestone is checked by the start, and resolves its scope with the script', /\nbatch-settings --start --milestone 3$/.test(prompts.settings) && calls.includes('scope') && !calls.includes('select') && /\nbatch-scope --milestone 3 --exclude 5 --max 98$/.test(prompts.scope))
  check('  the panel is told', /\nbatch-panel up --milestone 3$/.test(prompts.panel))
  check('  the next round is given it, not its issues', /batch-next --args '\{[^']*"milestone":3[^']*\}'/.test(r.next) && !/"issues"/.test(r.next))
  check("  and the round's record isn't: rounds over two milestones still compare", !('milestone' in r.measured))
  ;({ prompts } = await run({}, { milestone: 3, base: 'origin/7-batch-2026-12-04-1' }))
  check('  a round of it on an open PR takes only what needs it', /\nbatch-scope --milestone 3 --on origin\/7-batch-2026-12-04-1 --max 98$/.test(prompts.scope))
  ;({ r, calls } = await run({ settings: { milestone: null, problems: ['milestone 3 is closed: reopen it on GitHub to run it'] } }, { milestone: 3 }))
  check("a milestone that can't be run stops the run, no id claimed", r.outcome === 'failed' && r.step === 'settings' && /milestone 3 is closed/.test(r.reasons[0]) && !calls.includes('batch id'))
  ;({ r, calls } = await run({ settings: { milestone: 4 } }, { milestone: 3 }))
  check('a start that checked another milestone, or none, is a dead step', r.outcome === 'failed' && r.reasons[0] === 'the settings step died' && calls.filter((c) => c === 'settings').length === 2)
  ;({ r } = await run({ settings: { milestone: null } }, { milestone: 3 }))
  check('  with no problem given either', r.outcome === 'failed' && r.reasons[0] === 'the settings step died')

  // What a builder says the owner must do or decide, or that the project has wrong, reaches the owner.
  {
    let { r, logs, prompts } = await run({ stuck: 2, notes: { 1: ['  the fixture\n is   missing ', '', '   ', ...'bcdef'.split(''), 'one too many'], 2: ['the brief names a file that is gone'] } })
    const of = (n) => r.builder_notes.filter((x) => x.number === n).map((x) => x.note)
    check("a builder's notes reach the owner with the result, one line each, blanks dropped, five at most", JSON.stringify(of(1)) === '["the fixture is missing","b","c","d","e"]' && logs.some((x) => /^#1's builder noted: the fixture is missing$/.test(x)) && logs.some((x) => /2 more notes/.test(x)))
    check('  a stuck one\'s too', JSON.stringify(of(2)) === '["the brief names a file that is gone"]')
    check('  next says to tell the owner, and the PR is not told', /Tell the owner what the builders noted \(builder_notes\)/.test(r.next) && !b64(prompts.round).includes('fixture'))
    ;({ r } = await run({ notes: { 1: ['x'.repeat(900)] } }))
    check('  a long one is cut', r.builder_notes[0].note.length <= 300)
    ;({ r } = await run({}))
    check('with none, the result says nothing of them', !('builder_notes' in r) && !/builder_notes/.test(r.next))
    check('the runbook tells the builder what a note is for, and the owner\'s session what to do with it', /`open_notes`/.test(section('Build')) && /contradicts the code/.test(section('Build')) && /`builder_notes`/.test(section('Rounds')))
  }
  // A branch batch-scope ignored, empty and long unused, is named in the result for the owner to delete.
  {
    const old = [{ number: 2, branch: '2-old' }, { number: 7, branch: '7-older' }]
    let { r, logs, calls, prompts } = await run({ ignored: old })
    check('the old empty branches batch-scope ignored are in the result and the log, by name', r.outcome === 'merged' && JSON.stringify(r.ignored_branches) === JSON.stringify(old) && logs.some((x) => /2-old/.test(x) && /7-older/.test(x)))
    check('  next says to tell the owner, whose they are to delete', /Tell the owner of the old empty branches on origin that no longer keep an issue out, which they may delete \(ignored_branches\)/.test(r.next))
    check('  no step is given one, and the PR is not told', !Object.values(prompts).some((p) => /2-old|7-older/.test(p)) && !b64(prompts.round).includes('2-old') && !calls.some((c) => /old/.test(c)))
    ;({ r } = await run({ ignored: old, order: [] }))
    check('  a round with nothing to build names them too', r.outcome === 'nothing' && r.ignored_branches.length === 2)
    ;({ r } = await run({ ignored: [{ number: '2', branch: '2-old' }, { number: 7 }, null] }))
    check('  one that is not a number and a name is left out', r.outcome === 'merged' && !('ignored_branches' in r))
    ;({ r } = await run({}))
    check('with none, the result says nothing of them', !('ignored_branches' in r) && !/ignored_branches/.test(r.next))
    check('the runbook says what counts as taken, and what to do with them', /`BATCH_EMPTY_BRANCH_H`/.test(section('Scope')) && /`ignored_branches`/.test(section('Rounds')))
  }
  // A command that fails says why: its exit and its error reach the reasons and the log, not only "died".
  {
    const bad = (error, exit = 1) => ({ exit, out: `log line\n${JSON.stringify({ error })}` })
    let { r, logs, calls } = await run({ raw: { 'integration branch': bad('the setup command failed: lockfile out of date') } })
    check('a command that failed gives its exit and error as the reason', r.outcome === 'failed' && JSON.stringify(r.reasons) === '["the integration branch step failed (exit 1): the setup command failed: lockfile out of date"]')
    check('  and in the log', logs.includes('integration branch failed (exit 1): the setup command failed: lockfile out of date'))
    ;({ r } = await run({ raw: { select: { exit: 2, out: 'batch-scope: usage: --queue' } } }, {}))
    check('one that printed no JSON gives its last line', /^the (select|scope) step failed \(exit 2\): batch-scope: usage: --queue$/.test(r.reasons[0]))
    ;({ r } = await run({ raw: { 'integration branch': bad(`can't read /${'home'}/someone/wt/x: gone`) } }))
    check("  a home folder in it is written ~, since a reason reaches the PR", r.reasons[0].endsWith("can't read ~/wt/x: gone"))
    ;({ r, logs, calls } = await run({ raw: { ledger: bad('x'.repeat(900)) } }))
    check('one tried twice is logged once', count2(calls, 'ledger') === 2 && logs.filter((x) => /^ledger failed /.test(x)).length === 1)
    check('a long error is cut', has(r, /^the ledger step failed \(exit 1\): x{150,200}…: what merged/))
    ;({ r, logs } = await run({ deaths: { ledger: 1 } }))
    check('a step that answered the second time leaves no reason', r.outcome === 'merged' && r.reasons.length === 0)
  }
  // When the review gives up, what it found reaches the owner, not only the file's name.
  {
    let { r, prompts } = await run({ findings: true, sticky: true })
    const rep = JSON.parse(b64(prompts.round)).report
    check('a review that gives up hands over the findings still open', r.outcome === 'escalated' && r.open_findings.length >= 1 && r.open_findings.every((f) => f.file === 'f1' && f.finding === 'bug') && JSON.stringify(rep.open) === JSON.stringify(r.open_findings))
    check("  in the verdict comment too", /\*\*Findings still open\*\*\n- f1:1: bug/.test(commentOf(prompts.round)))
    ;({ r, prompts } = await run({ findings: true, many: 8, long: true, fixOmits: 'all' }))
    const cut = JSON.parse(b64(prompts.round)).report
    check('  five at most, cut, the rest counted', cut.open.length === 5 && cut.open.every((f) => f.file.length <= 160 && f.finding.length <= 160) && cut.more.open === 3)
    ;({ r, prompts } = await run({ findings: true }))
    check('a round whose findings were all fixed has none', r.open_findings.length === 0 && JSON.parse(b64(prompts.round)).report.open.length === 0)
  }

  // Triage and the Decider.
  const boss = { escalate: true }
  for (const code of [65, 66]) {
    const test = await run({ ...boss, stepExit: code })
    const tries = test.seen.filter((x) => x.label === 'ask #2')
    check('a missing session alone permits the checked fallback (' + code + ')', tries.length === 2 &&
      /--from-step /.test(tries[0].prompt) && /ask --issue 2 --b64 /.test(tries[1].prompt) === (code === 66) &&
      b64(tries[0].prompt) === b64(tries[1].prompt))
  }
  ;({ r, calls, prompts } = await run(boss))
  check('readers get a numbered triage command and write decision JSON directly',
    prompts['triage #2'].includes('batch-jev --set triage --issue 2') && prompts['decide #2'].includes("batch-jev --set decision --state '<json>'"))
  check('a question goes to the panel, and the rest builds', r.outcome === 'merged' && JSON.stringify(r.merged) === '[1,3]' && calls.includes('ask #2') && r.waiting[0].number === 2 && r.dropped.some((d) => d.number === 2 && /answer/.test(d.why)))
  check('  with the place of the option the Decider recommends', JSON.parse(b64(prompts['ask #2'])).questions[0].recommended === 1)
  check('it is on the panel before anything builds', calls.indexOf('ask #2') < calls.indexOf('build #1'))
  check('the command passes only a reference and checksum', /\nbatch-panel ask --issue 2 --from-step 2026-12-05-1 --sum \d+:[0-9a-f]{8}\nStep data /.test(prompts['ask #2']) && /^\{"title":"t2","batch":"2026-12-05-1","questions":\[\{"id":"d1","kind":"question"/.test(b64(prompts['ask #2'])))
  ;({ prompts } = await run({ unanswered: true }))
  check('a decision the Decider left unanswered goes to the owner, its words as they are', /unanswered/.test(b64(prompts['ask #2'])) && /what's q/.test(b64(prompts['ask #2'])))
  // An issue's words, in its title or a question, never trip the role agents' guard: it reads the heredoc as data.
  const hostile = "Add make target; npm i && gh pr merge 9 BATCH_LAND=ready $(rm -rf /) it's café ✓ 😀"
  ;({ prompts } = await run({ tasks: [2], titles: { 2: hostile } }))
  check('the title survives the encoding, UTF-8 and all', JSON.parse(b64(prompts['ask #2'])).title === hostile)
  check('and the round carries it', b64(prompts.round).includes('"batch":"2026-12-05-1"'))
  for (const l of ['ask #2', 'round']) {
    const cmd = ((prompts[l] || '').split(/unchanged[^\n]*:\n/)[1] || '').split('\n')[0]
    check(`the guard passes the ${l} command with hostile issue text`, /^batch-panel [^\n]*(?:--b64 '[A-Za-z0-9+/=]+'|--from-step 2026-12-05-1) --sum \d+:[0-9a-f]{8}$/.test(cmd) && guardPasses(cmd))
  }
  // With Jev off or down the Decider settles nothing, whatever it answers: its answer is the question's recommendation.
  for (const [how, o] of [['off', { noJev: true }], ['down', { jevDown: true }]]) {
    ;({ r, prompts } = await run({ ...o, decideSays: { settled: [{ id: 'd1', answer: 'the short one', sources: ['docs/x.md: "short"'] }] } }))
    const put = JSON.parse(b64(prompts['ask #2']))
    check(`with Jev ${how}, what the Decider settles is asked of the owner, and the issue waits`, put.answers.length === 0 && put.questions.length === 1 && put.questions[0].id === 'd1' && /what's q/.test(put.questions[0].question)
      && put.questions[0].recommendation === 'the short one' && /docs\/x\.md/.test(put.questions[0].why) && !r.merged.includes(2) && r.waiting.some((w) => w.number === 2))
    check('  which the record is told', r.measured.jev === false)
  }
  ;({ r, prompts } = await run({ decideSays: { settled: [{ id: 'd1', answer: ' ', sources: [] }, { id: 'other', answer: 'x', sources: [] }] } }))
  check('an empty answer settles nothing, nor does one to a decision nobody asked', JSON.parse(b64(prompts['ask #2'])).answers.length === 0 && JSON.parse(b64(prompts['ask #2'])).questions.map((q) => q.id).join() === 'd1' && !r.merged.includes(2) && r.measured.jev === true)
  ;({ r, prompts } = await run({ decideSays: { settled: [{ id: 'd1', answer: 'a', sources: [] }], escalate: [{ id: 'd1', question: 'q', recommendation: 'a', options: [], recommended: -1, why: 'policy' }] } }))
  check('a decision both settled and escalated is escalated', JSON.parse(b64(prompts['ask #2'])).answers.length === 0 && JSON.parse(b64(prompts['ask #2'])).questions.length === 1 && !r.merged.includes(2))
  // BATCH_SETTLE_TOPICS: a decision that is the owner's for product direction alone.
  {
    const product = routeOf({})
    const answer = { settled: [{ id: 'd1', answer: 'the short one', sources: ['docs/x.md: "short"'] }] }
    const settledIn = (prompts) => JSON.parse(/\nSettled decisions: (.*)/.exec(prompts.pr)[1])
    check("batch-jev's route for it names that topic alone", JSON.stringify([product.owner, product.why]) === '[true,["product_direction"]]')
    // The owner's topics are the decision set's (lib/jev.json) but for its two other questions. batch-jev's route, this
    // script and the rounds' records each hold a copy, which none of them can read from there.
    const topics = Object.keys(JSON.parse(fs.readFileSync(path.join(plugin, 'lib', 'jev.json'), 'utf8')).decision).filter((k) => !['is_decision', 'sources_settle'].includes(k)).sort().join()
    const copies = {
      'bin/batch-jev': routeOf(Object.fromEntries(topics.split(',').map((t) => [t, 0.9]))).why,
      'workflows/batch.js': new Function(`${(/^const SETTLE_TOPIC = .*$/m.exec(src) || [])[0]}\n${(/^const OWNER_TOPICS = .*$/m.exec(src) || [])[0]}\nreturn OWNER_TOPICS`)(),
      'lib/escalations.py': ((/^TOPICS = \(\n *#[^\n]*\n([^\n]*)\n/m.exec(fs.readFileSync(path.join(plugin, 'lib', 'escalations.py'), 'utf8')) || [])[1] || '').match(/[a-z_]+/g) || [],
    }
    const apart = Object.entries(copies).filter(([, xs]) => [...xs].sort().join() !== topics).map(([f, xs]) => `${f}: ${xs.join()}`)
    check(`every copy of the owner's topics is lib/jev.json's (${topics}; apart: ${apart.join(' | ') || 'none'})`, topics.split(',').length === 5 && !apart.length)
    // Empty, the default: the Decider's prompt, every route, payload and record as before there was a setting, whatever
    // Jev's route. The PR step's prompt alone names it, for what an earlier round settled (below).
    for (const jev of [{}, { d1: product }]) {
      const { r, calls, prompts } = await run({ decideSays: { ...answer, jev } })
      check('with the setting empty, the Decider is told nothing of it', prompts['decide #2'].endsWith(`Section: Decider. Answer issue #2's open decisions from the repo's sources, with quotes, and ask Jev the decision set for each.
Decisions: [{"id":"d1","kind":"question","question":"what's q","recommendation":"r","sources":[]}]`))
      check('  its word settles, as before', r.outcome === 'merged' && JSON.stringify(r.merged) === '[1,2,3]'
        && b64(prompts['ask #2']) === '{"title":"t2","batch":"2026-12-05-1","questions":[],"answers":[{"id":"d1","question":"what\'s q","answer":"the short one","sources":["docs/x.md: \\"short\\""]}]}')
      check('  the PR step is given what it was', prompts.pr.includes('Settled decisions: [{"n":1,"settled":[]},{"n":2,"settled":[{"id":"d1","answer":"the short one","sources":["docs/x.md: \\"short\\""]}]},{"n":3,"settled":[]}]\n') && count2(calls, 'pr') === 1)
      check("  and the round's record has nothing new", Object.keys(r.measured).sort().join() === 'built,failures,held,jev,land,max,parallel')
    }
    // Set: settled, and marked as the setting's wherever the owner reads it.
    let again
    let { r, prompts, logs } = await run({ settles: 'product_direction', decideSays: { ...answer, jev: { d1: product } } })
    check('with it set, one that is the owner\'s for product direction alone settles, and the issue builds', r.outcome === 'merged' && JSON.stringify(r.merged) === '[1,2,3]' && !r.waiting.some((w) => w.number === 2))
    check('  the Decider is told so', /\nBATCH_SETTLE_TOPICS=product_direction is set: /.test(prompts['decide #2']))
    check("  and, plainly, to return Jev's route for every decision it settles, since one without it is the owner's", /\nReturn in `jev`, under its id, Jev's whole route for every decision you settle, .*: one without its route goes to the owner\.\n/.test(prompts['decide #2'])
      && /With the setting on, return in `jev`, under its id, Jev's whole route for every decision you settle/.test(section('Decider')))
    check("  its answer is saved with the setting as the reason", JSON.stringify(JSON.parse(b64(prompts['ask #2'])).answers) === '[{"id":"d1","question":"what\'s q","answer":"the short one","sources":["docs/x.md: \\"short\\""],"setting":"BATCH_SETTLE_TOPICS=product_direction"}]')
    check("  the PR's DECISIONS too", settledIn(prompts)[1].settled[0].setting === 'BATCH_SETTLE_TOPICS=product_direction' && /name the setting as its reason/.test(prompts.pr))
    check('  the record says which', JSON.stringify(r.measured.rulings) === '[{"number":2,"id":"d1","by":"setting","setting":"BATCH_SETTLE_TOPICS=product_direction"}]')
    check('  and the log', logs.some((x) => /^#2: BATCH_SETTLE_TOPICS settled d1/.test(x)))
    // An issue that also asked the owner is triaged again once answered, and its triage finds that decision made already.
    ;({ r, calls: again, prompts } = await run({ settles: 'product_direction', tasks: [2], answerSeq: [[2]], decideSays: { ...answer, jev: { d1: product } } }))
    check("one settled before its issue waited on the owner is in the PR's DECISIONS still", r.merged.includes(2) && count2(again, 'triage #2') === 2 && count2(again, 'decide #2') === 1
      && JSON.stringify(settledIn(prompts)[2]) === '{"n":2,"settled":[{"id":"d1","question":"what\'s q","answer":"the short one","sources":["docs/x.md: \\"short\\""],"setting":"BATCH_SETTLE_TOPICS=product_direction"}]}')
    // One an earlier round settled is in its issue's Decided section alone: this round's triage finds it decided, whatever
    // became of the setting, or of Jev, since.
    for (const [how, o] of [['on', { settles: 'product_direction' }], ['empty', {}], ['on and Jev down', { settles: 'product_direction', jevDown: true }], ['on and Jev off', { settles: 'product_direction', noJev: true }]]) {
      const { r, prompts } = await run({ ...o, asks: [] })
      check(`with the setting ${how}, the PR's DECISIONS name it for one an earlier round settled`, r.merged.includes(2)
        && /\nIn DECISIONS, [^\n]*`## Decided` section says was settled because of the setting BATCH_SETTLE_TOPICS[^\n]*name the setting as its reason/.test(prompts.pr))
    }
    check('  as the runbook tells the PR step', /`## DECISIONS`[^\n]*`## Decided` section says was settled because of the setting `BATCH_SETTLE_TOPICS`/.test(section('PR')))
    // One its triage finds open again (its answer wasn't saved) is decided again: the last word counts, once.
    const twiceAsked = { settles: 'product_direction', tasks: [2], askAgain: [2], answerSeq: [[2]] }
    const later = (jev) => [{ ...answer, jev: { d1: product } }, { settled: [{ id: 'd1', answer: 'the long one', sources: [] }], jev: { d1: jev } }]
    ;({ r, calls: again, prompts } = await run({ ...twiceAsked, decideSays: later(product) }))
    check('one decided again is there once, as last answered', r.merged.includes(2) && count2(again, 'decide #2') === 2
      && JSON.stringify(settledIn(prompts)[2].settled) === '[{"id":"d1","question":"what\'s q","answer":"the long one","sources":[],"setting":"BATCH_SETTLE_TOPICS=product_direction"}]')
    ;({ r, prompts } = await run({ ...twiceAsked, decideSays: later(routeOf({ product_direction: 0.1 })) }))
    check("  and not as the setting's when the last answer wasn't", r.merged.includes(2) && JSON.stringify(settledIn(prompts)[2].settled) === '[{"id":"d1","answer":"the long one","sources":[]}]')
    // Whatever the Decider says, the script takes it only on Jev's route: any doubt is the owner's, the answer recommended.
    const { scores: _, ...unscored } = product
    for (const [how, jev] of [
      ['a second owner topic', { d1: routeOf({ policy: 0.9 }) }],
      ['an unsettled score on one', { d1: routeOf({ adr_change: 0.31 }) }],
      ["one Jev didn't answer", { d1: routeOf({ spending_or_terms: null }) }],
      ['product direction itself unanswered', { d1: routeOf({ product_direction: null }) }],
      ['another topic alone', { d1: routeOf({ product_direction: 0.1, data_migration: 0.8 }) }],
      ['no route for it', {}],
      ["another decision's route", { d2: product }],
      ['a note in place of a route', { d1: { skipped: 'Jev did not answer', owner: true } }],
      ['a route with no scores', { d1: unscored }],
      ['a route whose scores say otherwise', { d1: { ...product, scores: { ...product.scores, policy: 0.5 } } }],
      ['a score that is no number', { d1: { ...product, scores: { ...product.scores, policy: '0.1' } } }],
      ['a route whose owner says otherwise', { d1: { ...product, owner: false } }],
      ["an owner's route that names no topic", { d1: { ...product, why: [] } }],
      ["a route of no topic whose scores name one", { d1: { ...routeOf({ product_direction: 0.1 }), scores: product.scores } }],
    ]) {
      const { r, prompts } = await run({ settles: 'product_direction', decideSays: { ...answer, jev } })
      const put = JSON.parse(b64(prompts['ask #2']))
      check(`with it set, ${how} goes to the owner, and the issue waits`, put.answers.length === 0 && put.questions.length === 1 && put.questions[0].id === 'd1' && put.questions[0].question === "what's q"
        && put.questions[0].recommendation === 'the short one' && /docs\/x\.md/.test(put.questions[0].why) && !r.merged.includes(2) && r.waiting.some((w) => w.number === 2))
      check('  the record says so', JSON.stringify(r.measured.rulings) === '[{"number":2,"id":"d1","by":"owner"}]')
    }
    // One Jev sees no owner topic in settles as it does without the setting, and isn't the setting's.
    ;({ r, prompts } = await run({ settles: 'product_direction', decideSays: { ...answer, jev: { d1: routeOf({ product_direction: 0.3 }) } } }))
    check("with it set, one with no owner topic settles as before, the setting not named", r.merged.includes(2)&& JSON.stringify(settledIn(prompts)[1].settled[0]) === '{"id":"d1","answer":"the short one","sources":["docs/x.md: \\"short\\""]}' && !/setting/.test(b64(prompts['ask #2'])))
    check('  the record tells the two apart', JSON.stringify(r.measured.rulings) === '[{"number":2,"id":"d1","by":"decider"}]')
    ;({ r } = await run({ settles: 'product_direction', decideSays: { ...answer, jev: { d1: { owner: false, why: [] } } } }))
    check('  its scores left out or not', r.merged.includes(2))
    ;({ r, prompts } = await run({ settles: 'product_direction', decideSays: { escalate: [{ id: 'd1', question: 'q', recommendation: 'r', options: [], recommended: -1, why: 'not sure' }], jev: { d1: product } } }))
    check("one the Decider isn't confident of is the owner's still", JSON.parse(b64(prompts['ask #2'])).questions[0].why === 'not sure' && !r.merged.includes(2) && JSON.stringify(r.measured.rulings) === '[]')
    // Without Jev the setting does nothing: the prompt, the question and the record are those of a run without it.
    for (const [how, o] of [['off', { noJev: true }], ['down', { jevDown: true }]]) {
      const says = { ...o, decideSays: { ...answer, jev: { d1: product } } }
      const { r, prompts } = await run({ ...says, settles: 'product_direction' }), was = await run(says)
      check(`with Jev ${how}, nothing settles, the setting on or not`, r.waiting.some((w) => w.number === 2) && prompts['decide #2'] === was.prompts['decide #2'] && prompts['ask #2'] === was.prompts['ask #2'] && JSON.stringify(r.measured) === JSON.stringify(was.r.measured))
    }
    ;({ r } = await run({ settles: 'policy', decideSays: { ...answer, jev: { d1: routeOf({ product_direction: 0.1, policy: 0.9 }) } } }))
    check('a value the script does not know turns nothing on', !('rulings' in r.measured))
    check("the Decider's section has the rule its prompt points to, and the retro's says where the topic goes", /`BATCH_SETTLE_TOPICS`/.test(section('Decider')) && /`\["product_direction"\]`/.test(section('Decider')) && /BATCH_SETTLE_TOPICS=product_direction/.test(section('Retro')))
    check("  and the README's Settings lists it", /^\| `BATCH_SETTLE_TOPICS` \| none \| .*`product_direction`.*`BATCH_JEV=1`/m.test(fs.readFileSync(path.join(plugin, 'README.md'), 'utf8')))
  }
  // Jev down: why is kept, and Jev is asked again before the Deciders run, one check for all that run side by side.
  const CREDITS = 'TypeSafe answered HTTP 402: {"error": "out of credits"}'
  const askedOf = (prompts, n) => JSON.parse(b64(prompts[`ask #${n}`]))
  const roundOf = (prompts) => JSON.parse(b64(prompts.round))
  const three = { asks: [1, 2, 3], order: [1, 2, 3] }
  {
    let { r, calls, prompts } = await run({ ...three, jevDown: CREDITS })
    check('with Jev down at the start, one check before the triage wave\'s Deciders, not one for each', count2(calls, 'jev check') === 1 && [1, 2, 3].every((n) => calls.indexOf(`decide #${n}`) > calls.indexOf('jev check')))
    check('  a command step that waits, its place in the round named', relayed(prompts['jev check']) && /\nbatch-jev --probe\n/.test(prompts['jev check']) && /with a Bash timeout of 600000 ms/.test(prompts['jev check']) && /#1 #2 #3/.test(prompts['jev check']))
    check('  still down: each Decider is told so and to ask it nothing, and nothing settles', [1, 2, 3].every((n) => /Jev doesn't answer now: make no Jev call/.test(prompts[`decide #${n}`]) && !/ask Jev the decision set/.test(prompts[`decide #${n}`]) && askedOf(prompts, n).answers.length === 0 && askedOf(prompts, n).questions.length === 1) && r.outcome === 'nothing')
    check('  each question says why, on the panel at once', [1, 2, 3].every((n) => askedOf(prompts, n).questions[0].why.includes(`Jev didn't answer (${CREDITS})`)))
    check('  the record keeps the reason, and how many decisions went to the owner for it', JSON.stringify(r.jev_down) === JSON.stringify({ why: CREDITS, back: false, decisions: 3 }) && JSON.stringify(roundOf(prompts).jev_down) === JSON.stringify(r.jev_down) && r.measured.jev === false && !('without_jev' in r.measured))
    check('  and next says it, quoted', r.next.includes(`Jev doesn't answer`) && r.next.includes(JSON.stringify(CREDITS)) && /3 decisions/.test(r.next))
    // What the Decider sends itself says so too: with no Jev it sends every decision.
    ;({ prompts } = await run({ jevDown: CREDITS, escalate: true }))
    check("  also one the Decider sent itself, after its own reason", askedOf(prompts, 2).questions[0].why === `policy. Jev didn't answer (${CREDITS}): without it, every open decision comes to you.`)
    // One it left unanswered went to the owner for want of Jev like the rest, and says so too.
    ;({ r, prompts } = await run({ jevDown: CREDITS, unanswered: true }))
    check('  and one it left unanswered', askedOf(prompts, 2).questions[0].why === `the Decider left it unanswered. Jev didn't answer (${CREDITS}): without it, every open decision comes to you.` && r.jev_down.decisions === 1)
    // The relay of the check that dies is asked again; dead twice, Jev counts as down, for the reason known.
    ;({ r, calls } = await run({ jevDown: CREDITS, deaths: { 'jev check': 2 }, jevChecks: ['up'] }))
    check('  a check that dies twice leaves it down, for the reason it had', count2(calls, 'jev check') === 2 && r.jev_down.why === CREDITS && r.jev_down.back === false && r.waiting.some((w) => w.number === 2))
    // Only batch-jev's own yes, at its own exit, is one: a relay that mistook the exit doesn't turn a refusal into it.
    // One that gives no reason, or whose call was mistyped, leaves the reason known already.
    const was = 'TypeSafe answered HTTP 500'
    for (const [how, said, why] of [['a refusal relayed at exit 0', { exit: 0, out: `batch-jev: ${CREDITS}` }, CREDITS], ['no word at all', { exit: 0, out: '' }, was], ["another program's word", { exit: 1, out: 'op: no access' }, was], ['a call mistyped', jevSays(['--prob']), was]]) {
      ;({ r, prompts } = await run({ jevDown: was, raw: { 'jev check': said } }))
      check(`  ${how} is no answer`, askedOf(prompts, 2).answers.length === 0 && askedOf(prompts, 2).questions[0].why.includes(`Jev didn't answer (${why})`) && r.measured.jev === false && r.jev_down.why === why)
    }
    // With no open decision there is nothing to ask it for.
    ;({ r, calls } = await run({ asks: [], jevDown: CREDITS }))
    check('  with no Decider to run, no check, and the reason is kept all the same', !calls.includes('jev check') && r.jev_down.why === CREDITS && r.jev_down.decisions === 0 && r.next.includes(JSON.stringify(CREDITS)))
    // Down for good, each later triage wave asks once more; answering or off, nothing is asked and nothing said.
    for (const [how, o] of [['answering', {}], ['off', { noJev: true }]]) {
      const { r, calls, prompts } = await run({ ...three, ...o, findings: true })
      check(`with Jev ${how}, no check and no notice`, !calls.includes('jev check') && !('jev_down' in r) && !('jev_down' in roundOf(prompts)) && !/Jev/.test(r.next) && !/didn't answer/.test(b64(prompts['ask #2'])))
    }
  }
  // Back at the check: from there on the round is one whose Jev answered, in its prompts, its answers and its record.
  {
    const o = { ...three, jevDown: CREDITS, jevChecks: ['up'], findings: true }
    let { r, calls, prompts, seen, logs } = await run(o)
    check('with Jev back at the check, the Deciders ask it, and what they settle is settled', count2(calls, 'jev check') === 1 && [1, 2, 3].every((n) => /, and ask Jev the decision set for each\./.test(prompts[`decide #${n}`]) && !/Jev doesn't answer/.test(prompts[`decide #${n}`]) && askedOf(prompts, n).answers.length === 1 && !askedOf(prompts, n).questions.length) && r.outcome === 'merged')
    check('  so are the findings put to it', calls.includes('jev 0 r1'))
    check('  the record says it answered, that it had not, and that it cost no decision', r.measured.jev === true && !('without_jev' in r.measured) && JSON.stringify(roundOf(prompts).jev_down) === JSON.stringify({ why: CREDITS, back: true, decisions: 0 }))
    check('  next says both', /Tell the owner that Jev didn't answer for part of this round, and does again, with the error it gave, "TypeSafe answered HTTP 402/.test(r.next) && !/decisions? went to them/.test(r.next))
    check('  and the log', logs.some((x) => /^Jev answers again/.test(x)))
    check("  no step that makes no Jev call says a word of it, so none changes when it comes back", seen.filter((x) => !/^(triage|decide|jev) /.test(x.label)).every((x) => !/Jev/.test(x.prompt)))
    for (const how of ['any', 'prefix']) {
      const { r: again, calls: made } = await run({ ...o, jevChecks: ['asked anew'], replay: { seen, how } })
      check(`a resumed round (${how}) replays the check with the rest, and starts nothing anew`, JSON.stringify(again) === JSON.stringify(r) && made.length === calls.length)
    }
    // Back in time for one triage wave and not another: what each decision had is told apart.
    ;({ r, calls, prompts, seen } = await run({ ...three, asks: [1, 2], askAgain: [1], answerSeq: [[1]], jevDown: CREDITS, jevChecks: [CREDITS, 'up'] }))
    const checks2 = seen.filter((x) => x.label === 'jev check').map((x) => x.prompt)
    check('  the Deciders of each later triage wave have a check of their own while Jev is down', checks2.length === 2 && checks2[0] !== checks2[1] && calls.lastIndexOf('jev check') < calls.lastIndexOf('decide #1') && r.merged.includes(1) && !r.merged.includes(2))
    check('  and the record names the decisions left without it, since what another settled stands', r.measured.jev === true && JSON.stringify(r.measured.without_jev) === '[{"number":2,"id":"d1"}]' && r.jev_down.back && r.jev_down.decisions === 1 && /: 1 decision went to them for it\. /.test(r.next))
  }
  // It stops answering while the round runs: whoever was using it says so, and the next Decider asks again.
  {
    const ERR = `batch-jev: ${CREDITS}`, two = [{ id: 'd1', kind: 'question', question: 'one', recommendation: 'r', sources: [] }, { id: 'd2', kind: 'question', question: 'two', recommendation: 's', sources: [] }]
    const triage2 = { number: 2, title: 't2', ready: true, why: '', brief: 'b', files: ['f2'], migration: false, area: 'pipeline', size: 1, decisions: two, jev: {}, parts: [] }
    const none = routeOf({ product_direction: 0.1 })
    // A Decider that got one route and then the error: what has a route settles, the rest is the owner's.
    let { r, calls, prompts } = await run({ order: [1, 2, 3], raw: { 'triage #2': triage2 }, decideSays: { settled: [{ id: 'd1', answer: 'a', sources: [] }, { id: 'd2', answer: 'b', sources: ['doc'] }], jev: { d1: none }, jev_error: ERR } })
    check('a Decider Jev stopped answering settles only what has its route', !calls.includes('jev check') && askedOf(prompts, 2).answers.map((x) => x.id).join() === 'd1' && askedOf(prompts, 2).questions.map((x) => x.id).join() === 'd2' && r.waiting.some((w) => w.number === 2))
    check('  the question says why', askedOf(prompts, 2).questions[0].why === `the Decider would answer as recommended, but settles nothing without Jev. Its sources: doc. Jev didn't answer (${CREDITS}): without it, every open decision comes to you.`)
    check("  and so do the record, the panel's round and next", r.measured.jev === true && JSON.stringify(r.measured.without_jev) === '[{"number":2,"id":"d2"}]' && JSON.stringify(roundOf(prompts).jev_down) === JSON.stringify({ why: CREDITS, back: false, decisions: 1 }) && r.next.includes(JSON.stringify(CREDITS)))
    // Findings are put to it all the same, and one it answers shows it is back: the review's Decider needs no check.
    const review = { findings: true, undecides: true, order: [1, 2, 3], asks: [2] }
    const sentOn = { settled: [], escalate: [{ id: 'd1', question: 'q', recommendation: 'r', options: [], recommended: -1, why: 'policy' }], jev_error: ERR }
    ;({ r, calls, prompts } = await run({ ...review, decideSays: sentOn }))
    check('  a finding it answers since shows it is back, with no check', calls.includes('jev 0 r1') && !calls.includes('jev check') && /ask Jev the decision set/.test(prompts['decide #1 r1']) && r.jev_down.back)
    ;({ r, calls, prompts } = await run({ ...review, raw: { 'jev 0 r1': { exit: 1, out: ERR } }, decideSays: sentOn, jevChecks: ['up'] }))
    check("  else the next Decider, a review pass's, is preceded by a check, and asks Jev if it answers", count2(calls, 'jev check') === 1 && calls.indexOf('jev check') > calls.indexOf('jev 0 r1') && calls.indexOf('jev check') < calls.indexOf('decide #1 r1') && /ask Jev the decision set/.test(prompts['decide #1 r1']) && r.jev_down.back && r.jev_down.decisions === 1)
    // No error, or none in so many words: nothing changes.
    for (const said of ['', ' none ', 'N/A']) {
      ;({ r } = await run({ decideSays: { settled: [{ id: 'd1', answer: 'a', sources: [] }], jev_error: said } }))
      check(`  a Decider's jev_error of ${JSON.stringify(said)} is no failure`, r.merged.includes(2) && !('jev_down' in r))
    }
    // What isn't batch-jev's own line is never kept: it could be anything's words.
    ;({ r, prompts } = await run({ decideSays: { settled: [{ id: 'd1', answer: 'a', sources: [] }], jev_error: 'op: no access to SECRET' } }))
    check("  its own words, or a wrapper's, are not kept", r.jev_down.why === 'it failed and gave no reason (run batch-jev --probe)' && !/SECRET/.test(JSON.stringify(r) + b64(prompts['ask #2']) + b64(prompts.round)))
    ;({ r } = await run({ decideSays: { settled: [], jev_error: `x\nexit 1: batch-jev: ${'y'.repeat(900)} ${'/Us' + 'ers/someone'}/k` } }))
    check('  and what is kept is one line, cut', !/\n/.test(r.jev_down.why) && r.jev_down.why.length <= 200 && /…$/.test(r.jev_down.why))
    // Triage meets it first: its own Decider waits for a check, one for all such issues, and another issue's needs none.
    ;({ r, calls, prompts } = await run({ ...three, triageJev: { 1: ERR, 3: ERR } }))
    check('a triage Jev stopped answering has a check made before its Decider runs, one for the triage wave', count2(calls, 'jev check') === 1 && r.outcome === 'merged' && r.jev_down.back && r.jev_down.why === CREDITS)
    ;({ r, calls, prompts } = await run({ ...three, triageJev: { 1: ERR }, jevChecks: ['TypeSafe answered HTTP 500'] }))
    check('  still down, that Decider goes without, and one whose triage had it asks it still', /make no Jev call/.test(prompts['decide #1']) && /ask Jev the decision set/.test(prompts['decide #2']) && JSON.stringify(r.measured.without_jev) === '[{"number":1,"id":"d1"}]' && r.jev_down.why === 'TypeSafe answered HTTP 500')
    // The check after it dies: nothing says Jev is back, so what the triage said of it stands, everywhere it is told.
    ;({ r, calls, prompts } = await run({ ...three, triageJev: { 1: ERR }, deaths: { 'jev check': 2 } }))
    check('  the check dead twice, its reason is kept: in the question, the record and next', count2(calls, 'jev check') === 2 && askedOf(prompts, 1).questions[0].why.includes(`Jev didn't answer (${CREDITS})`)
      && JSON.stringify(r.jev_down) === JSON.stringify({ why: CREDITS, back: false, decisions: 1 }) && JSON.stringify(roundOf(prompts).jev_down) === JSON.stringify(r.jev_down) && r.next.includes(JSON.stringify(CREDITS)) && r.merged.includes(2))
    ;({ r, calls } = await run({ asks: [], order: [1, 2, 3], triageJev: { 1: ERR } }))
    check('  with no decision to make, no check, and the reason is kept', !calls.includes('jev check') && r.outcome === 'merged' && JSON.stringify(r.jev_down) === JSON.stringify({ why: CREDITS, back: false, decisions: 0 }))
    // A finding step that fails says why too; the finding stands, as before, and a later pass still puts its own to Jev.
    ;({ r, calls } = await run({ findings: true, raw: { 'jev 0 r1': { exit: 1, out: ERR } } }))
    check('a finding Jev failed on keeps the reason, and stands', r.review.confirmed === 1 && r.outcome === 'merged' && r.jev_down.why === CREDITS && !calls.includes('jev check'))
    check("  but not one whose relay died: that is no word of Jev's", !('jev_down' in (await run({ findings: true, raw: { 'jev 0 r1': null } })).r))
    ;({ r, calls } = await run({ ...review, asks: [], raw: { 'jev 0 r1': { exit: 1, out: ERR } }, jevChecks: ['TypeSafe answered HTTP 500'] }))
    check('  and the Decider of that pass is preceded by a check', count2(calls, 'jev check') === 1 && r.jev_down.why === 'TypeSafe answered HTTP 500' && r.jev_down.decisions === 1 && r.measured.jev === true)
  }
  // A call batch-jev refused as malformed says nothing of Jev, whoever made it; any other failure is an outage. Told
  // apart by batch-jev's own words, as the real one prints them.
  {
    const settles = { settled: [{ id: 'd1', answer: 'a', sources: [] }], jev: {} }
    const places = {
      'a triage': (x) => ({ asks: [], order: [1, 2, 3], triageJev: { 1: x.out } }),
      'a Decider': (x) => ({ decideSays: { ...settles, jev_error: x.out } }),
      'a finding': (x) => ({ findings: true, raw: { 'jev 0 r1': x } }),
    }
    const bad = {
      'bad usage': jevSays(['--set', 'decisions', '--state', '{}']), "a state that isn't JSON": jevSays(['--set', 'decision', '--state', 'it is']),
      'no state at all': jevSays(['--set', 'triage']), 'a bad --sum': jevSays(['--set', 'finding', '--state-b64', 'e30=', '--sum', '2:00000000']),
    }
    const out = {
      'no key': jevSays(['--set', 'decision', '--state', '{}'], { TYPESAFE_API_KEY: '' }), 'a failed request': jevSays(['--set', 'decision', '--state', '{}'], { CURL_EXIT: '28' }),
      'an HTTP error': jevSays(['--set', 'decision', '--state', '{}'], { HTTP: '402' }), "an answer that isn't JSON": jevSays(['--set', 'decision', '--state', '{}'], { ANSWERS: '<html>' }),
    }
    for (const [who, o] of Object.entries(places)) {
      for (const [how, said] of Object.entries(bad)) {
        const { r, prompts } = await run(o(said))
        check(`${how} in ${who}'s call to Jev is no outage (${said.out})`, said.exit > 1 && !('jev_down' in r) && !('jev_down' in roundOf(prompts)) && !/Jev/.test(r.next) && r.measured.jev === true)
      }
      for (const [how, said] of Object.entries(out)) {
        const { r } = await run(o(said))
        check(`${how} in ${who}'s is one, with its reason`, said.exit > 0 && !!r.jev_down && said.out === `batch-jev: ${r.jev_down.why}`)
      }
    }
    // What still goes to the owner: what a Decider settled with no route, as it says itself, but not as an outage.
    const wrong = bad["a state that isn't JSON"].out
    let { r, calls, prompts, logs } = await run(places['a Decider']({ out: wrong }))
    check("what that Decider has no route for is the owner's, its answer recommended, with no word of an outage", askedOf(prompts, 2).answers.length === 0 && askedOf(prompts, 2).questions[0].recommendation === 'a' && !/didn't answer/.test(askedOf(prompts, 2).questions[0].why)
      && JSON.stringify(r.measured.without_jev) === '[{"number":2,"id":"d1"}]' && logs.some((x) => /^#2: .*call to Jev/.test(x)))
    ;({ r, calls, prompts } = await run({ ...three, triageJev: { 1: wrong } }))
    check('after a triage whose call was malformed, its Decider asks Jev, with no check', !calls.includes('jev check') && /ask Jev the decision set/.test(prompts['decide #1']) && r.outcome === 'merged')
    // In a round with both, only the outage's decisions are counted as its cost.
    ;({ r } = await run({ ...three, asks: [1, 2], decideSays: [{ ...settles, jev_error: wrong }, { ...settles, jev_error: `batch-jev: ${CREDITS}` }] }))
    check('  and what a malformed call cost is not counted to an outage', r.jev_down.decisions === 1 && r.measured.without_jev.length === 2 && /: 1 decision went to them for it/.test(r.next))
  }
  // A Decider that settles with neither Jev's route nor a jev_error is taken at its word, and the log names the decision.
  {
    const settled = [{ id: 'd1', answer: 'a', sources: [] }], unsaid = (logs) => logs.filter((x) => /Jev's route/.test(x))
    let { r, logs } = await run({ decideSays: { settled } })
    check("a decision settled with no route and no error stands, and the log names it", r.merged.includes(2) && unsaid(logs).length === 1 && /^#2: .*\bd1\b/.test(unsaid(logs)[0]))
    ;({ r, logs } = await run({ decideSays: { settled, jev: { d1: routeOf({ product_direction: 0.1 }) } } }))
    check('  one with its route is not named', r.merged.includes(2) && !unsaid(logs).length)
    check('  as the runbook says', /neither its route nor a `jev_error`/.test(section('Decider')))
  }
  // BATCH_SETTLE_TOPICS goes by the same word: on once Jev is back, off for a Decider that has none.
  {
    const product = routeOf({}), says = { settles: 'product_direction', jevDown: CREDITS, decideSays: { settled: [{ id: 'd1', answer: 'the short one', sources: [] }], jev: { d1: product } } }
    let { r, prompts } = await run({ ...says, jevChecks: ['up'] })
    check('with Jev back, the setting settles, and is told to the Decider, the issue and the record', /BATCH_SETTLE_TOPICS=product_direction is set: /.test(prompts['decide #2']) && askedOf(prompts, 2).answers[0].setting === 'BATCH_SETTLE_TOPICS=product_direction' && r.merged.includes(2)
      && r.measured.jev === true && JSON.stringify(r.measured.rulings) === '[{"number":2,"id":"d1","by":"setting","setting":"BATCH_SETTLE_TOPICS=product_direction"}]')
    ;({ r, prompts } = await run(says))
    check('  still down, it settles nothing and is not named', !/BATCH_SETTLE_TOPICS/.test(prompts['decide #2']) && askedOf(prompts, 2).answers.length === 0 && r.measured.jev === false && !('rulings' in r.measured))
  }
  ;({ prompts } = await run({ decideDies: true }))
  check('so do those of a dead Decider', /Decider died/.test(b64(prompts['ask #2'])))
  ;({ r, calls, prompts } = await run({ tasks: [1], asks: [] }))
  check('what only the owner can do goes to the panel, past the Decider', /"kind":"task"/.test(b64(prompts['ask #1'])) && !calls.includes('decide #1') && !r.merged.includes(1))
  ;({ r, calls, prompts } = await run({ tasks: [2] }))
  const asked2 = JSON.parse(b64(prompts['ask #2']))
  check('beside a choice the Decider settles, whose answer the same call saves', JSON.stringify(asked2.questions.map((q) => q.id)) === '["t1"]' && JSON.stringify(asked2.answers.map((x) => x.id)) === '["d1"]' && calls.includes('decide #2') && !r.merged.includes(2))
  ;({ prompts } = await run({}))
  check('an issue with nothing to build asks whether to close it', /"notready"/.test(b64(prompts['ask #4'])) && /no acceptance/.test(b64(prompts['ask #4'])) && /Close the issue/.test(b64(prompts['ask #4'])))
  ;({ r, calls } = await run({ ...boss, asks: [1] }))
  check("an issue with a question holds no place: what it overlapped builds", r.merged.includes(3))
  ;({ r } = await run({ ...boss, asks: [1], order: [1, 5], blocked: { 5: [1] } }))
  check('what it blocks waits', r.outcome === 'nothing' && r.dropped.some((d) => d.number === 5 && /waits on #1/.test(d.why)))
  ;({ r, calls, prompts } = await run({ ...boss, askFails: true }))
  check("questions that don't reach the panel are handed to batch-next, after a second try", calls.filter((c) => c === 'ask #2').length === 2 && r.unasked.some((u) => u.issue === 2 && u.questions[0].id === 'd1') && new RegExp(`batch-next --unasked ${r.batch} --args '`).test(r.next) && /did not reach/.test(b64(prompts.round)))

  // Answered while the round runs: the issue triages again and joins, until the review starts.
  ;({ r, calls, prompts } = await run({ ...boss, answerSeq: [[2]] }))
  check('an issue answered during triage is triaged again and builds with the rest', JSON.stringify(r.merged) === '[1,2,3]' && calls.filter((c) => c === 'triage #2').length === 2 && calls.indexOf('answers r1') < calls.indexOf('integration branch'))
  check('the panel is asked only about what waits', /batch-panel answered --issues 2 4$/.test(prompts['answers r1'].trim()))
  check('it no longer waits', !r.waiting.some((x) => x.number === 2) && !r.dropped.some((d) => d.number === 2))
  ;({ r, calls } = await run({ ...boss, answerSeq: [[], [2]] }))
  check('one answered while the rest builds joins after it, before the review', JSON.stringify(r.merged) === '[1,2,3]' && calls.indexOf('build #2') > calls.indexOf('merge #1') && calls.indexOf('slices') > calls.indexOf('merge #2') && calls.filter((c) => c === 'slices').length === 1)
  const reads = calls.filter((c) => c.startsWith('answers r'))
  check('the panel is asked again until nothing joins, its last read after the last merge', calls.lastIndexOf(reads[reads.length - 1]) > Math.max(...[1, 2, 3].map((n) => calls.indexOf(`merge #${n}`))) && calls.indexOf('build #2') < calls.indexOf(reads[reads.length - 1]))
  check('  at most once a build, beside the first and the last', reads.length <= 5 && new Set(reads).size === reads.length)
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

  // The panel is read as the builds end, so an answered issue starts once a slot is free, not once every build has ended.
  {
    const F = { 1: ['a'], 2: ['b'], 3: ['c'], 5: ['e'], 6: ['g'] }
    // #1 is a long build, #3 a short one, and #2 waits on a question.
    const late = { ...boss, order: [1, 2, 3], files: F, slow: { 1: 80, 3: 10 } }
    const before = (ran, x, y) => ran.includes(x) && ran.includes(y) && ran.indexOf(x) < ran.indexOf(y)
    const times = (ran, x) => ran.filter((y) => y === x).length
    // most: how many steps of this kind ran at once, at most.
    const most = (ran, kind) => { let now = 0, top = 0; for (const x of ran) if (kind.test(x)) { now += x.endsWith(' ended') ? -1 : 1; top = Math.max(top, now) } return top }
    let { r, calls, logs, prompts, ran } = await run({ ...late, answeredAt: { 2: 'build #3' } })
    check('an issue answered during a short build starts when that ends, while a long one still runs', before(ran, 'build #3 ended', 'build #2') && before(ran, 'build #2 ended', 'build #1 ended') && JSON.stringify(r.merged) === '[1,2,3]')
    check('  triaged once more, and built and merged once', times(ran, 'triage #2') === 2 && times(ran, 'build #2') === 1 && times(ran, 'merge #2') === 1 && r.measured.built.map((x) => x.number).join() === '1,3,2')
    check('  before the review, which reads them all together', before(ran, 'merge #2 ended', 'slices') && before(ran, 'merge #1 ended', 'slices') && times(ran, 'slices') === 1)
    check('  and once nobody waits the panel is asked no more', calls.filter((c) => c.startsWith('answers')).join() === 'answers r1,answers r2')
    ;({ r, ran } = await run({ ...late, answeredAt: { 2: 'answers r3 ended' } }))
    check('the panel is read when a build ends and once after the last, not in between', most(ran, /^answers/) === 1 && ran.filter((x) => /^answers r\d+$/.test(x)).length === 4)
    ;({ r, ran } = await run({ ...late, answeredAt: { 2: 'merge #1' }, takes: { 'merge #1': 30 } }))
    check('an answer given while the last build merges still joins', JSON.stringify(r.merged) === '[1,2,3]' && before(ran, 'merge #1 ended', 'build #2') && before(ran, 'merge #2 ended', 'slices'))
    ;({ r, ran } = await run({ ...late, answeredAt: { 2: 'slices' } }))
    check('one given once the review has started waits for the next round', JSON.stringify(r.merged) === '[1,3]' && !ran.includes('build #2') && r.waiting.some((x) => x.number === 2))
    // Two builds that end together, their reads slow: one read at a time, and what it finds joins once.
    ;({ r, ran } = await run({ ...late, slow: { 1: 10, 3: 10 }, takes: { 'answers r2': 20, 'triage #2': 20, 'answers r3': 20 }, answeredAt: { 2: 'build #1' } }))
    check('two builds that end together add an issue once, by one read at a time', most(ran, /^answers/) === 1 && times(ran, 'triage #2') === 2 && times(ran, 'build #2') === 1 && JSON.stringify(r.merged) === '[1,2,3]')
    // The limits: as many builds at once as parallel, as many issues as max, each after what it waits on.
    ;({ r, ran, prompts } = await run({ ...late, order: [1, 2, 3, 5, 6], asks: [2, 6], slow: { 1: 60, 2: 20, 3: 10, 5: 20, 6: 20 }, answeredAt: { 2: 'build #3', 6: 'build #3' } }))
    check('joined issues take a slot like any other: never more builds at once than parallel', most(ran, /^build/) === 2 && JSON.stringify(r.merged) === '[1,2,3,5,6]' && before(ran, 'build #5', 'build #2'))
    ;({ r, ran } = await run({ ...late, order: [1, 2, 3, 6], asks: [2, 6], answeredAt: { 2: 'build #3', 6: 'build #3' } }, { max: 3 }))
    check('  nor more issues than max', JSON.stringify(r.merged) === '[1,2,3]' && !ran.includes('build #6') && r.dropped.some((x) => x.number === 6 && x.kind === 'full'))
    ;({ r, ran, prompts } = await run({ ...late, files: { ...F, 2: ['a'] }, answeredAt: { 2: 'build #3' } }))
    check('one that shares a file with a running build waits for its merge', before(ran, 'triage #2 ended', 'build #1 ended') && before(ran, 'merge #1 ended', 'build #2') && /Shares files with #1,/.test(prompts['build #2']) && JSON.stringify(r.merged) === '[1,2,3]')
    check('  though it was triaged again while that ran', ran.lastIndexOf('triage #2 ended') < ran.indexOf('build #1 ended'))
    ;({ r, ran } = await run({ ...late, blocked: { 2: [1] }, answeredAt: { 2: 'build #3' }, stuck: 1 }))
    check('one whose blocker is still building waits for it, and is stuck when that gets stuck', !ran.includes('build #2') && r.stuck.some((x) => x.number === 2 && /blocker #1/.test(x.why)) && JSON.stringify(r.merged) === '[3]')
    // A build that dies, or whose code throws, gives its slot back and is read after like any other.
    ;({ r, ran } = await run({ ...late, throws: { 'build #3': 1 }, answeredAt: { 2: 'build #3' } }))
    check('a build that dies still lets an answered issue start', before(ran, 'build #2 ended', 'build #1 ended') && JSON.stringify(r.merged) === '[1,2]' && r.stuck.some((x) => x.number === 3 && x.why === 'the build died'))
    const thrower = body.replace('    if (b) note(n, b.open_notes)\n', "    if (n === 3) throw new Error('unforeseen')\n")
    ;({ r, ran } = await run({ ...late, files: { ...F, 2: ['c'] }, body: thrower, answeredAt: { 2: 'build #3' } }))
    check('so does one whose script throws, even for an issue that waits on its files', thrower !== body && before(ran, 'build #2 ended', 'build #1 ended') && JSON.stringify(r.merged) === '[1,2]' && r.stuck.some((x) => x.number === 3))
    // A dead read adds nobody and says so; the next one asks again.
    ;({ r, ran, logs } = await run({ ...late, answeredAt: { 2: 'build #3' }, deaths: { 'answers r2': 2 } }))
    check('a dead read while a build still runs says that the panel is asked again', logs.includes("the panel's answers couldn't be read (the answers step died): #2 stay out for now: they are asked again when another build ends"))
    check('  adds nobody then, and the next read does', before(ran, 'build #1 ended', 'build #2') && JSON.stringify(r.merged) === '[1,2,3]' && JSON.stringify(r.answers_unread) === '[]')

    // A resumed round: the finished steps answer at once, so its builds end together, not one by one as they did. What
    // joined before joins again, whether Claude Code replays every finished step or only those before the first change.
    const S = { ...late, order: [1, 2, 3, 6], asks: [2, 6] }
    for (const [what, o] of [['while a build ran', { answeredAt: { 2: 'build #3' } }], ['after the last build', { answeredAt: { 2: 'answers r3 ended' } }], ['one each time', { answeredAt: { 2: 'build #3', 6: 'answers r3 ended' } }]]) {
      const first = await run({ ...S, ...o })
      for (const [how, lag] of [['any', 0], ['any', 5], ['prefix', 0], ['prefix', 5]]) {
        const again = await run({ ...S, ...o, replay: { seen: first.seen, how, lag }, mergedBefore: first.r.merged, answeredAt: Object.fromEntries(Object.keys(o.answeredAt).map((n) => [n, 'settings'])) })
        check(`a resumed round takes in what joined ${what} again (${how}${lag ? ', its reads slow' : ''})`, first.r.merged.includes(2) && JSON.stringify([...again.r.merged].sort()) === JSON.stringify([...first.r.merged].sort()) && again.r.outcome === 'merged')
      }
    }

    // An issue the second triage wave left untriaged for a blocker, #7 for #2 and #8 for #7: triaged once its blocker has
    // joined. The first wave is 1, 2, 3, 5, 6 and 9 with max 4, and only #1 has no question.
    const chain = { ...boss, order: [1, 2, 3, 5, 6, 9, 7, 8], asks: [2, 3, 5, 6, 9], blocked: { 7: [2], 8: [7] }, files: { 1: ['a'], 3: ['c'] } }
    const four = { max: 4 }
    // once: every issue the triage waves reached is in the result once, built or left.
    const once = (r, order = chain.order) => JSON.stringify([...r.dropped, ...r.measured.built].map((x) => x.number).sort()) === JSON.stringify([...order].sort())
    const why = (r, n) => (r.dropped.find((x) => x.number === n) || {}).why
    ;({ r, ran } = await run(chain, four))
    check("an issue left untriaged stays so while its blocker doesn't join", !ran.some((x) => /^triage #[78]$/.test(x)) && JSON.stringify(r.merged) === '[1]' && why(r, 7) === 'waits on #2, not in this round' && why(r, 8) === 'waits on #7, not in this round' && once(r))
    ;({ r, ran } = await run({ ...chain, answeredAt: { 2: 'triage #2' } }, four))
    check('  once its blocker has joined it is triaged and built, and so is what waits on it', JSON.stringify([...r.merged].sort()) === '[1,2,7,8]' && times(ran, 'triage #7') === 1 && times(ran, 'triage #8') === 1 && once(r))
    check('  each after what it waits on, all before the review', before(ran, 'merge #2 ended', 'build #7') && before(ran, 'merge #7 ended', 'build #8') && before(ran, 'merge #8 ended', 'slices') && times(ran, 'slices') === 1)
    // Its triage goes on beside the rest: the round's builds, the panel's reads and what they let in don't wait for it.
    ;({ r, ran } = await run({ ...chain, answeredAt: { 2: 'triage #2', 3: 'triage #7' }, slow: { 1: 20 }, takes: { 'triage #7': 120 } }, four))
    check('  its triage holds up no build', before(ran, 'triage #7', 'build #1 ended') && before(ran, 'merge #1 ended', 'triage #7 ended') && before(ran, 'merge #2 ended', 'triage #7 ended'))
    check('  nor the read of an answer given meanwhile', before(ran, 'build #3 ended', 'triage #7 ended') && JSON.stringify([...r.merged].sort()) === '[1,2,3,7]')
    check('  and what no longer has room is left for that, untriaged', !ran.includes('triage #8') && (r.dropped.find((x) => x.number === 8) || {}).kind === 'full' && once(r))
    ;({ r, ran } = await run({ ...chain, answeredAt: { 2: 'build #1' }, slow: { 1: 20 }, takes: { 'triage #7': 60 } }, four))
    check('  the same when its blocker is answered while the round builds', JSON.stringify([...r.merged].sort()) === '[1,2,7,8]' && before(ran, 'build #1 ended', 'triage #7') && before(ran, 'merge #2 ended', 'triage #7 ended') && before(ran, 'merge #8 ended', 'slices') && once(r))
    // One whose triage asks the owner waits on the panel like the others, and the last read asks for it.
    const asking = { ...chain, asks: [...chain.asks, 7], takes: { 'triage #7': 60 } }
    ;({ r, ran, prompts } = await run({ ...asking, answeredAt: { 2: 'triage #2' } }, four))
    const lastRead = prompts[Object.keys(prompts).filter((l) => l.startsWith('answers')).pop()]
    check('  one with a question of its own goes on the panel and waits', ran.includes('ask #7') && !ran.includes('build #7') && r.waiting.some((x) => x.number === 7) && why(r, 7) === "waits on the owner's answer" && why(r, 8) === 'waits on #7, not in this round' && !ran.includes('triage #8') && once(r))
    check('  the last read before the review asks for it, though every build had ended before', before(ran, 'merge #2 ended', 'triage #7 ended') && /batch-panel answered --issues 3 5 6 9 7$/m.test(lastRead) && /No build is left/.test(lastRead))
    ;({ r, ran } = await run({ ...asking, answeredAt: { 2: 'triage #2', 7: 'ask #7' } }, four))
    check('  answered in time, it joins, and what waits on it after it', JSON.stringify([...r.merged].sort()) === '[1,2,7,8]' && times(ran, 'triage #7') === 2 && !r.waiting.some((x) => x.number === 7) && before(ran, 'merge #8 ended', 'slices') && once(r))
    // The rest of what can become of it, each as for any other issue.
    ;({ r, ran, prompts } = await run({ ...chain, answeredAt: { 2: 'triage #2' }, triageDies: 7 }, four))
    check('  one whose triage dies is reported as that, and what waits on it stays out', (r.dropped.find((x) => x.number === 7) || {}).kind === 'triage-died' && JSON.parse(b64(prompts.round)).stuck.some((x) => x.number === 7 && x.why === 'its triage died') && why(r, 8) === 'waits on #7, not in this round' && !ran.includes('triage #8') && JSON.stringify([...r.merged].sort()) === '[1,2]' && once(r))
    const both = { ...chain, blocked: { 7: [2], 8: [2] }, answeredAt: { 2: 'triage #2' } }
    ;({ r, ran } = await run({ ...both, order: [1, 2, 3, 5, 6, 7, 8] }, { max: 3 }))
    check('  no more are triaged than have room', ran.includes('triage #7') && !ran.includes('triage #8') && JSON.stringify([...r.merged].sort()) === '[1,2,7]' && (r.dropped.find((x) => x.number === 8) || {}).kind === 'full')
    ;({ r, ran } = await run({ ...both, order: [1, 2, 3, 5, 6, 7, 8], asks: [2, 3, 5, 6, 7] }, { max: 3 }))
    check('  the next takes the place of one that asks', before(ran, 'triage #7 ended', 'triage #8') && JSON.stringify([...r.merged].sort()) === '[1,2,8]' && r.waiting.some((x) => x.number === 7))
    ;({ r, ran } = await run({ ...chain, blocked: { 7: [2], 8: [3] }, answeredAt: { 2: 'triage #2', 3: 'triage #7' }, slow: { 1: 20 }, takes: { 'triage #7': 120 } }, four))
    check('  one still in triage holds its place meanwhile', before(ran, 'build #3', 'triage #7 ended') && !ran.includes('triage #8') && JSON.stringify([...r.merged].sort()) === '[1,2,3,7]' && once(r))
    const lost = body.replace('  const s = { c, t, d: null, open: [], split: false }\n', "  if (n === 7) throw new Error('unforeseen')\n  const s = { c, t, d: null, open: [], split: false }\n")
    ;({ r, ran } = await run({ ...chain, answeredAt: { 2: 'triage #2' }, body: lost }, four))
    check('  one whose script throws is a dead triage too, and is not triaged again', lost !== body && times(ran, 'triage #7') === 1 && (r.dropped.find((x) => x.number === 7) || {}).kind === 'triage-died' && JSON.stringify([...r.merged].sort()) === '[1,2]' && once(r))
    ;({ r, ran } = await run({ ...chain, answeredAt: { 2: 'triage #2' }, stuck: 2 }, four))
    check("  one whose blocker joins but doesn't merge is stuck on it", r.stuck.some((x) => x.number === 7 && /blocker #2/.test(x.why)) && !ran.includes('build #7') && JSON.stringify(r.merged) === '[1]')
    ;({ r, ran } = await run({ ...chain, answeredAt: { 2: 'triage #2' }, deaths: { 'integration branch': 1 } }, four))
    check('  a round that fails before its triage still lists it once', r.outcome === 'failed' && !ran.includes('triage #7') && once(r) && why(r, 7) === 'what it waits on joined late, and the round ended before its triage')
    ;({ r, ran, prompts } = await run({ ...chain, files: { ...chain.files, 7: ['a'] }, answeredAt: { 2: 'triage #2' }, slow: { 1: 40 } }, four))
    check('  one that shares a file with a running build waits for its merge', before(ran, 'merge #1 ended', 'build #7') && /Shares files with #1,/.test(prompts['build #7']))
    for (const [what, o] of [['before the builds', { answeredAt: { 2: 'triage #2' } }], ['while a build ran', { answeredAt: { 2: 'build #1' }, slow: { 1: 20 } }], ['with a question of its own', { ...asking, answeredAt: { 2: 'triage #2', 7: 'ask #7' } }]]) {
      const S = { ...chain, ...o }, first = await run(S, four)
      for (const [how, lag] of [['any', 0], ['any', 5], ['prefix', 0], ['prefix', 5]]) {
        const again = await run({ ...S, replay: { seen: first.seen, how, lag }, mergedBefore: first.r.merged, answeredAt: Object.fromEntries(Object.keys(o.answeredAt).map((n) => [n, 'settings'])) }, four)
        check(`  a resumed round takes it in again, its blocker answered ${what} (${how}${lag ? ', its reads slow' : ''})`, JSON.stringify([...first.r.merged].sort()) === '[1,2,7,8]' && JSON.stringify([...again.r.merged].sort()) === '[1,2,7,8]' && again.r.outcome === 'merged' && once(again.r))
      }
    }
  }

  // The owner's list is batch-land's to match, on the PR's files: batch-land --owner before a PR passes without a land,
  // and batch-land itself, first of all, when it lands (its next: owner), so a land runs no check of its own.
  ;({ r, calls } = await run({ ownerFiles: ['Cargo.toml'] }))
  check("a land runs no owner check of its own: batch-land's owner answer passes it, a draft for the owner", !calls.includes('owner check') && calls.includes('land') && r.outcome === 'escalated' && has(r, /owner's paths: why 5/) && r.passed && !r.draft)
  // BATCH_LAND=command: a land command still running (running, wait) is asked again, which watches the same run; one
  // that finished unmerged says what to do next (command-<next>), as any other cause does.
  ;({ r, calls, logs } = await run({ landSeq: ['running', 'running', 0] }))
  check('a land command still running is asked again, without a round given up, until it merges', count2(calls, 'land') === 3 && r.outcome === 'merged' && logs.some((x) => /the land command is still running; asking again \(2 of 12\)/.test(x)) && !calls.includes('land repair'))
  ;({ r, calls } = await run({ landAlways: 'running' }))
  check('one still running after twelve asks (the default) is held, a draft, and says so', count2(calls, 'land') === 12 && r.outcome !== 'merged' && has(r, /still running after 12 asks/) && calls.includes('draft'))
  ;({ r, calls } = await run({ landAlways: 'running', landAsks: 3 }))
  check('BATCH_LAND_ASKS sets how many asks', count2(calls, 'land') === 3 && has(r, /still running after 3 asks/))
  ;({ r, calls, logs } = await run({ landSeq: ['running', null, 0] }))
  check('a land step that dies while the command runs is asked once more, not held', count2(calls, 'land') === 3 && r.outcome === 'merged' && !calls.includes('draft') && logs.some((x) => /died while the land command ran/.test(x)))
  ;({ r, calls } = await run({ landSeq: ['running', null, null] }))
  check('twice, and it is held', count2(calls, 'land') === 3 && r.outcome !== 'merged' && calls.includes('draft'))
  ;({ r, calls } = await run({ landSeq: ['command-merge-main', 0] }))
  check("a land command's exit that names merge-main merges main, then lands again", count2(calls, 'land') === 2 && calls.lastIndexOf('merge main') > calls.indexOf('land') && r.outcome === 'merged')
  ;({ r, calls } = await run({ landSeq: ['command-fix', 0] }))
  check('one that names fix is repaired, then lands again', calls.includes('land repair') && count2(calls, 'land') === 2 && r.outcome === 'merged')
  ;({ r } = await run({ landAlways: 'command-failed' }))
  check("one that names nothing stops, pointing at the command's log", r.outcome !== 'merged' && has(r, /BATCH_LAND_CMD\) didn't merge it/))
  ;({ r, calls } = await run({ landSeq: [L('running', { held: true }), 0] }))
  check('a running verdict that claims a hold disagrees with itself: no answer', r.outcome !== 'merged' || count2(calls, 'land') === 1)
  ;({ r, calls } = await run({ landSeq: [8, 0] }))
  check('nor before a land after a repair', !calls.includes('owner check') && count2(calls, 'land') === 2 && r.outcome === 'merged')
  ;({ r, calls, prompts } = await run({}, { land: false }))
  check('with land off it runs once, after CI and before the label', count2(calls, 'owner check') === 1 && calls.indexOf('owner check') > calls.indexOf('ci') && calls.indexOf('owner check') < calls.indexOf('passed') && /\nbatch-land --owner 9\n/.test(prompts['owner check']) && r.outcome === 'clean' && r.passed)
  ;({ r, calls } = await run({ ownerFiles: ['Cargo.toml', '.github/x.yml'] }, { land: false }))
  check("a PR touching the owner's list passes, a draft labeled for the owner, and doesn't land", r.outcome === 'escalated' && r.reasons.includes("touches the owner's list: Cargo.toml .github/x.yml") && r.passed && !r.draft && !calls.includes('land'))
  check('  the record knows it is the paths', JSON.stringify(r.measured.held) === '["owner-paths"]')
  ;({ r } = await run({ ownerFiles: Array.from({ length: 53 }, (_, i) => `ci/${i}.sh`) }, { land: false }))
  check('past 50 paths it names the first 50 and counts the rest', r.outcome === 'escalated' && r.passed && r.reasons.some((x) => x.includes(' ci/49.sh and 3 more')) && !has(r, /ci\/50\.sh/))
  // A relay cut short (seven paths, the last passed on alone) is no answer: asked again, then unchecked.
  for (const [what, out] of [['a path alone', 'migrations/2.sql'], ['fewer paths than it counts', '{"pr":9,"count":7,"paths":["migrations/2.sql"]}'], ['another PR', '{"pr":8,"count":1,"paths":["migrations/2.sql"]}'], ['none, at exit 5', '{"pr":9,"count":0,"paths":[]}']]) {
    ;({ r, calls } = await run({ ownerCheck: { exit: 5, out } }, { land: false }))
    check(`an owner check that answers ${what} is asked again, then unchecked: a draft, no label`, r.outcome === 'escalated' && r.draft && has(r, /couldn't be checked against the owner's paths/) && count2(calls, 'owner check') === 2 && !calls.includes('passed'))
  }
  ;({ r, calls } = await run({ ownerCheck: { exit: 0, out: owned(['.github/x.yml']).out } }, { land: false }))
  check("an owner check that exits 0 yet prints files is unchecked: a draft, no label", r.outcome === 'escalated' && r.draft && has(r, /couldn't be checked against the owner's paths/) && !calls.includes('land') && !calls.includes('passed'))
  ;({ r, calls, prompts } = await run({}, { land: false }))
  check("the owner check and the label say they land nothing, so an owner's \"land nothing\" doesn't stop them", ['owner check', 'passed'].every((l) => /\nIt lands and merges nothing: /.test(prompts[l])))
  ;({ r } = await run({ ownerCheck: { exit: 0, out: '' } }, { land: false }))
  check('one that says nothing is unchecked, not none', r.outcome === 'escalated' && r.draft && !r.passed && has(r, /couldn't be checked against the owner's paths/))
  ;({ r, calls } = await run({ ownerCheck: { exit: 9, out: "land: BATCH_OWNER_PATHS isn't a pattern grep -E accepts" } }, { land: false }))
  check("an owner check that can't check (a bad pattern) is tried again, then waits as unchecked: a draft, no label", r.outcome === 'escalated' && r.draft && has(r, /couldn't be checked against the owner's paths/) && count2(calls, 'owner check') === 2 && !calls.includes('passed'))
  ;({ r, calls } = await run({ deaths: { 'owner check': 2 } }, { land: false }))
  check('so does one that dies twice', r.outcome === 'escalated' && r.draft && !r.passed && !calls.includes('passed'))

  // Sharing files: built in turn, in build order, each from the tip holding what went before; lockfiles aren't shared.
  ;({ r, calls, prompts } = await run({ par: 4, slow: { 1: 30, 3: 30 }, asks: [], order: [1, 2, 3, 5], files: { 1: ['core.py', 'a'], 2: ['b', 'Cargo.lock'], 3: ['core.py', 'api.py'], 5: ['api.py', 'Cargo.lock', 'c'] } }, { parallel: 4 }))
  check('sharing files, all of them build in one round', JSON.stringify(r.merged) === '[1,2,3,5]' && !r.dropped.length)
  check('each after what it shares a file with', calls.indexOf('build #3') > calls.indexOf('merge #1') && calls.indexOf('build #5') > calls.indexOf('merge #3'))
  check('and told so', /Shares files with #1, merged into 1-batch-x/.test(prompts['build #3']) && /Shares files with #3,/.test(prompts['build #5']))
  check('a lockfile shares nothing', !/Shares files/.test(prompts['build #2']))
  // A generated path (BATCH_GENERATED, ignoring case) shares nothing either: issues sharing only one build side by side.
  ;({ r, calls, prompts } = await run({ par: 4, slow: { 1: 30 }, asks: [], order: [1, 2, 3], settings: { generated: '^openapi/.*\\.json$|^web/src/api/types\\.d\\.ts$' },
    files: { 1: ['OpenAPI/api.json', 'web/src/api/types.d.ts', 'a'], 2: ['openapi/api.json', 'b'], 3: ['openapi/api.json', 'a'] } }, { parallel: 4 }))
  check('issues sharing only a generated path build side by side', JSON.stringify(r.merged) === '[1,2,3]' && calls.indexOf('build #2') < calls.indexOf('merge #1') && !/Shares files/.test(prompts['build #2']))
  check('one sharing a path that is not generated still builds after', calls.indexOf('build #3') > calls.indexOf('merge #1') && /Shares files with #1,/.test(prompts['build #3']))
  ;({ r, calls, prompts } = await run({ par: 4, slow: { 1: 30 }, asks: [], order: [1, 2], settings: { generated: '(' }, files: { 1: ['openapi/x.json'], 2: ['openapi/x.json'] } }, { parallel: 4 }))
  check("a generated pattern the script can't read counts every path as shared", calls.indexOf('build #2') > calls.indexOf('merge #1'))
  // A path that may be shared (BATCH_SHARED_OK, read as BATCH_GENERATED is) orders nothing either, and is nothing more: a
  // conflict in it is a builder's to resolve by hand, and the review is told which of them two issues had.
  {
    const files = { 1: ['Docs/rules.md', 'a'], 2: ['docs/rules.md', 'b'], 3: ['docs/rules.md', 'a'] }
    const o = { par: 4, slow: { 1: 30 }, asks: [], order: [1, 2, 3], files: { ...files, 1: ['docs/rules.md', 'a'] }, conflict: 2, moreSlices: true, slicePaths: ['docs/rules.md'] }
    ;({ r, calls, prompts } = await run({ ...o, settings: { shared_ok: '\\.md$' } }, { parallel: 4 }))
    check('issues sharing only a path that may be shared build side by side', JSON.stringify(r.merged) === '[1,2,3]' && calls.indexOf('build #2') < calls.indexOf('merge #1') && !/Shares files/.test(prompts['build #2']) && !r.measured.built.find((x) => x.number === 2).after.length)
    check('  two that share another file too still build in turn', calls.indexOf('build #3') > calls.indexOf('merge #1') && /Shares files with #1,/.test(prompts['build #3']))
    check('  a conflict in it is resolved by hand: the Resolve step is told of no more generated paths', /a generated file, a lockfile, is regenerated/.test(prompts['resolve #2']) && !/\.md/.test(prompts['resolve #2']))
    const said = /BATCH_SHARED_OK[^\n]*/
    check('  the review of how the issues interact is told which one two of them had', /docs\/rules\.md \(#1, #2, #3\)/.test((said.exec(prompts['standards r1']) || [''])[0]) && !said.test(prompts['spec r1']))
    ;({ r, calls, prompts } = await run({ ...o, slicePaths: [], settings: { shared_ok: '\\.md$' } }, { parallel: 4 }))
    check('  not of one the branch never changed', !said.test(prompts['standards r1']))
    ;({ r, calls, prompts } = await run({ ...o, slicePaths: ['docs/'], files: { ...files, 1: ['a'] }, settings: { shared_ok: '\\.md$' } }, { parallel: 4 }))
    check('  one under a folder a slice names is told too, with the two issues that had it', /docs\/rules\.md \(#2, #3\)/.test((said.exec(prompts['standards r1']) || [''])[0]))
    ;({ r, calls, prompts } = await run({ ...o, files, settings: { shared_ok: '^DOCS/' } }, { parallel: 4 }))
    check('  its case is ignored', calls.indexOf('build #2') < calls.indexOf('merge #1'))
    ;({ r, calls, prompts } = await run(o, { parallel: 4 }))
    check('unset, the build order and the review are what they were', calls.indexOf('build #2') > calls.indexOf('merge #1') && /Shares files with #1,/.test(prompts['build #2']) && /Shares files with #1, #2,/.test(prompts['build #3']) && !said.test(prompts['standards r1']))
    ;({ r, calls, prompts, logs } = await run({ ...o, settings: { shared_ok: '(' } }, { parallel: 4 }))
    check('the runbook tells the builder, the resolver and the review what such a path means', /`BATCH_SHARED_OK`/.test(section('Build')) && /`BATCH_SHARED_OK`/.test(section('Review')) && /A path `BATCH_SHARED_OK` matches is not one of them: merge it by hand/.test(section('Resolve')))
    check("a pattern the script can't read leaves nothing out, and is logged", calls.indexOf('build #2') > calls.indexOf('merge #1') && logs.some((x) => /^BATCH_SHARED_OK \(\(\) isn't a pattern this script reads/.test(x)))
  }
  ;({ r, calls } = await run({ asks: [], order: [1, 5], blocked: { 5: [1] }, stuck: 1, files: { 1: ['x'], 5: ['x'] } }))
  check('a blocker that shares a file still sticks what it blocks', r.stuck.some((s) => s.number === 5 && /blocker #1/.test(s.why)) && !calls.includes('build #5'))

  // Migrations: a round takes BATCH_MIGRATIONS issues with one, built one after the other as if they shared a file.
  {
    const three = { settings: { migrations: 3 } }
    const alone = { par: 4, asks: [], order: [1, 2, 3, 5], files: { 1: ['a'], 2: ['b'], 3: ['c'], 5: ['e'] } }
    ;({ r, calls } = await run({ ...alone, migrations: [1, 2] }, { parallel: 4 }))
    check('with one migration a round, the default, a second is dropped', JSON.stringify(r.dropped) === '[{"number":2,"kind":"migration","why":"second migration"}]' && JSON.stringify(r.merged) === '[1,3,5]')
    ;({ r, calls } = await run({ ...alone, ...three, migrations: [1, 2, 3, 5], slow: { 1: 30, 2: 30 } }, { parallel: 4 }))
    check('with three, three of four are chosen, and the fourth dropped, saying what the limit is', JSON.stringify(r.merged) === '[1,2,3]' && JSON.stringify(r.dropped) === '[{"number":5,"kind":"migration","why":"more migrations than BATCH_MIGRATIONS takes (3)"}]')
    check('  each builds only after the one before has merged', calls.indexOf('build #2') > calls.indexOf('merge #1') && calls.indexOf('build #3') > calls.indexOf('merge #2'))
    ;({ r, calls } = await run({ ...alone, ...three, migrations: [1, 2, 3], slow: { 1: 30, 2: 30 }, stuck: 2 }, { parallel: 4 }))
    check('  or got stuck: that stops none after it', JSON.stringify(r.merged) === '[1,3,5]' && calls.indexOf('build #3') > calls.indexOf('build #2') && calls.indexOf('build #2') > calls.indexOf('merge #1'))
    check("  and an issue with none isn't held up by them", calls.indexOf('build #5') < calls.indexOf('merge #1'))
    // The middle one is stuck at once, by its own blocker, while the first still builds.
    ;({ r, calls } = await run({ ...alone, ...three, order: [1, 2, 5, 3], migrations: [1, 5, 3], blocked: { 5: [2] }, slow: { 1: 60 }, stuck: 2 }, { parallel: 4 }))
    check('  a middle one stuck early on its own blocker lets the last start no sooner', JSON.stringify(r.merged) === '[1,3]' && !calls.includes('build #5') && calls.indexOf('build #2') < calls.indexOf('merge #1') && calls.indexOf('build #3') > calls.indexOf('merge #1'))
    ;({ r, calls } = await run({ ...alone, ...three, order: [1, 2], migrations: [1, 2], blocked: { 2: [1] }, stuck: 1 }, { parallel: 4 }))
    check('  one that is its blocker too still sticks it', !calls.includes('build #2') && r.stuck.some((x) => x.number === 2 && /blocker #1/.test(x.why)) && !r.measured.built.find((x) => x.number === 2).after.length)
    // The prompt and the log say what each waited for: its turn, a shared file, or both.
    const turnOf = (n) => (/\nAdds a migration: [^\n]*/.exec(prompts[`build #${n}`]) || [''])[0]
    ;({ r, calls, prompts, logs } = await run({ ...alone, ...three, migrations: [1, 2, 3], files: { ...alone.files, 3: ['c', 'a'], 5: ['b'] } }, { parallel: 4 }))
    check("one that only waited its turn is told it adds a migration, and whose are there, not that it shares files", /#1 of this round among them, and give yours the next free number there, whatever the brief or an earlier try says \(Build, Migrations\)\.$/.test(turnOf(2)) && !/Shares files/.test(prompts['build #2']))
    check('  one that shares a file as well is told both', /#1, #2 of this round among them/.test(turnOf(3)) && /\nShares files with #1, merged into/.test(prompts['build #3']))
    check('  one that only shares a file, that alone', !turnOf(5) && /\nShares files with #2, merged into/.test(prompts['build #5']))
    check('  the log says which is which', logs.includes('sharing files, built in turn: #3 after #1; #5 after #2') && logs.includes('migrations, built in turn: #2 after #1; #3 after #1 #2'))
    check("  and the round's record can tell a wait for a migration from one for a file", JSON.stringify(r.measured.built.map((x) => [x.number, x.after, x.after_migration])) === '[[1,[],[]],[2,[1],[1]],[3,[1,2],[2]],[5,[2],[]]]')
    ;({ prompts } = await run({ ...alone, ...three, migrations: [1, 2, 3], stuck: 1, order: [1, 2, 3], blocked: { 3: [2] } }, { parallel: 4 }))
    check('  one that got stuck is no migration to read, and one that is a blocker too is', /: read those already on 1-batch-x first, and give/.test(turnOf(2)) && /first, #2 of this round among them,/.test(turnOf(3)))
    ;({ prompts } = await run({ ...alone, migrations: [1] }, { parallel: 4 }))
    check('with one a round too, its number comes from the branch', /: read those already on 1-batch-x first, and give yours the next free number there/.test(turnOf(1)))
    check('  and the runbook says so to the builder and to triage', /\*\*Migrations:\*\*/.test(section('Build')) && /next free number/.test(section('Build')) && /"the next free number"/.test(section('Triage')))
    // One that joins late, answered while the first builds: after all the round holds, and no more of them than its limit.
    const late = { ...alone, order: [2, 1, 3], asks: [2], escalate: true, answerSeq: [[], [2]], slow: { 1: 20, 3: 60 } }
    ;({ r, calls } = await run({ ...late, ...three, migrations: [1, 2, 3], order: [2, 1, 3, 5] }, { parallel: 4 }))
    check('a migration that joins late builds after those already in the round', JSON.stringify(r.merged) === '[1,2,3,5]' && calls.lastIndexOf('triage #2') < calls.indexOf('merge #3') && calls.indexOf('build #2') > calls.indexOf('merge #3') && JSON.stringify(r.measured.built.find((x) => x.number === 2).after) === '[1,3]')
    ;({ r, calls } = await run({ ...late, settings: { migrations: 2 }, migrations: [1, 2, 3] }, { parallel: 4 }))
    check('  and stays out when they fill the limit', JSON.stringify(r.merged) === '[1,3]' && calls.filter((c) => c === 'triage #2').length === 2 && r.dropped.some((d) => d.number === 2 && d.kind === 'migration'))
  }

  // Too large.
  ;({ r, calls, prompts } = await run({ parts: { 1: ['a', 'b'] } }))
  check('an issue too large is split, not built', calls.includes('split #1') && !calls.includes('build #1') && JSON.stringify(r.splits) === '[{"number":1,"into":[71,72]}]' && /\nbatch-split 1 --from-issue --sum \d+:[0-9a-f]{8}$/.test(prompts['split #1']))
  check('triage posts the parts on the issue, for batch-split to read: no body goes on a command line', /post the sub-issues to split it into on the issue, in an Agent Split comment, and return the same as parts/.test(prompts['triage #1']) && !/whole body/.test(prompts['split #1']))
  ;({ r, calls } = await run({ parts: { 2: ['a', 'b'] }, escalate: true }))
  check("its decisions go with its parts", !calls.includes('decide #2') && !calls.includes('ask #2'))
  ;({ calls } = await run({ parts: { 1: ['a'] } }))
  check('one part is no split', calls.includes('build #1') && !calls.includes('split #1'))
  ;({ r, prompts } = await run({ parts: { 1: ['a', 'b'] }, splitFails: true }))
  check('a failed split counts against the issue', !r.splits.length && /splitting it failed/.test(b64(prompts.round)))

  // Rounds.
  ;({ r, calls, prompts } = await run({}, { issues: [100], land: false, batch: '2026-12-05-1' }))
  check('the panel starts with what the run works on', /batch-panel up --issues 100/.test(prompts.panel))
  {
    // up prints the panel's second address (BATCH_PANEL_URL), which can be private, before the local one.
    const { r, logs, seen } = await run({ raw: { panel: { exit: 0, out: 'https://box.example.ts.net:8443\nhttp://127.0.0.1:8799\n' } } })
    check("the log says the panel's local address", logs.includes('panel: http://127.0.0.1:8799'))
    check('  and never its second one, nor does a later step or the result, when the relay gives both lines', ![...logs, ...seen.map((x) => x.prompt), JSON.stringify(r)].some((x) => /box\.example/.test(x)))
  }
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
  check('a stuck issue is recorded against it', /"stuck":\[\{"number":1,"why":"too hard"\}\]/.test(b64(prompts.round)))
  {
    const long = `${'The first sentence says what failed. '.repeat(6)}Then ${'more words '.repeat(30)}`
    ;({ prompts } = await run({ stuck: 1, why: long }))
    const why = JSON.parse(b64(prompts.round)).stuck[0].why
    check('a long reason ends at a sentence, and says it goes on', why.length <= 300 && why.endsWith('what failed. …') && long.startsWith(why.slice(0, -2)))
    ;({ prompts } = await run({ stuck: 1, why: 'word '.repeat(80) }))
    const w = JSON.parse(b64(prompts.round)).stuck[0].why
    check('  one with no sentence end ends at a word', w.length <= 300 && /word …$/.test(w))
  }
  ;({ r, calls } = await run({ deaths: { 'integration branch': 1 } }))
  check('a failed round is recorded and starts no other', r.outcome === 'failed' && calls.includes('round') && /stop here/.test(r.next))
  check('  and says which settings it ran with, though it built nothing', r.measured.parallel === 2 && r.measured.built.length > 0)
  check('  and sends its telemetry records first', /^Run batch-tally --batch \d{4}-\d{2}-\d{2}-\d+ --send /.test(r.next))
  ;({ r, calls } = await run({ ...boss, order: [2] }))
  check('a round with only questions goes on to what comes next', r.outcome === 'nothing' && calls.includes('round') && /batch-next/.test(r.next))
  // Triage fills the round: a second wave of twice what is missing, max + 2 at most, and never a third.
  const many = Array.from({ length: 40 }, (_, i) => i + 10)
  const triaged = () => calls.filter((c) => c.startsWith('triage')).length
  ;({ r, calls, logs } = await run({ ...boss, order: many, asks: many.slice(0, 6) }))
  check('a round past half full is still filled', triaged() === 20 && r.merged.length === 10 && !logs.some((l) => /left untriaged/.test(l)))
  ;({ r, calls } = await run({ ...boss, order: many, asks: many.slice(0, 3) }))
  check('  by a second wave of twice what is missing', triaged() === 14 && r.merged.length === 10)
  ;({ r, calls, logs } = await run({ ...boss, order: many, asks: many.slice(0, 20) }))
  check('  of max + 2 at most, and no third wave', triaged() === 24 && r.merged.length === 4
    && logs.includes('triage stopped after 2 waves with 4 of 10 places filled: 16 in the order left untriaged, for a later round to go on from'))
  ;({ r, calls, logs } = await run({ ...boss, order: many, asks: many }))
  check('  every issue waiting on a question still stops triage after two waves', triaged() === 24 && r.outcome === 'nothing' && logs.some((l) => /left untriaged/.test(l)))
  ;({ r, calls, logs } = await run({ ...boss, order: many.slice(0, 13), asks: many.slice(0, 6) }))
  check('  an order that runs out first logs no cap', triaged() === 13 && r.merged.length === 7 && !logs.some((l) => /left untriaged/.test(l)))
  ;({ r, calls } = await run({ order: many, asks: [] }))
  check('  a round its first wave fills triages no more', triaged() === 12 && r.merged.length === 10 && r.dropped.filter((d) => d.why === 'round full').length === 2)
  ;({ r, calls, prompts } = await run({ order: many, asks: many.slice(0, 1) }, { max: 4 }))
  check('  max is the places to fill', triaged() === 6 && r.merged.length === 4 && /\nbatch-scope --queue --max 10$/.test(prompts.select))
  // The second triage wave leaves out an issue whose blocker the first one left out, and takes the next in the order instead.
  const leftOf = (n) => JSON.stringify(r.dropped.filter((d) => d.number === n))
  const waitsOn = (n, b) => JSON.stringify([{ number: n, kind: 'blocker', why: `waits on #${b}, not in this round` }])
  ;({ r, calls } = await run({ ...boss, order: many, asks: many.slice(0, 4), blocked: { 22: [10], 23: [22], 24: [14], 25: [24] } }))
  check("  one whose blocker the first triage wave left out isn't triaged, nor is one that waits on that", !calls.includes('triage #22') && !calls.includes('triage #23') && leftOf(22) === waitsOn(22, 10) && leftOf(23) === waitsOn(23, 22))
  check('  one whose blocker the round holds, or the same triage wave, is', calls.includes('triage #24') && calls.includes('triage #25') && r.merged.includes(25))
  check('  and that triage wave is as large as ever, filled from further down the order', triaged() === 16 && calls.includes('triage #27') && !calls.includes('triage #28') && r.merged.length === 10)
  for (const [what, o] of [['a question', { asks: [10] }], ['a dead triage', { triageDies: 10 }], ['a split', { parts: { 10: ['a', 'b'] } }]]) {
    ;({ r, calls, logs } = await run({ ...boss, order: [10, 11, 12, 13, 14, 15], blocked: { 15: [10] }, ...o, asks: [11, 12, 13, 14, ...(o.asks || [])] }, { max: 3 }))
    check(`  whatever left the blocker out: ${what}`, !calls.includes('triage #15') && leftOf(15) === waitsOn(15, 10) && r.outcome === 'nothing')
    check(`    the log names it, and says nothing of triage waves when the order ran out (${what})`, logs.includes("left untriaged, waiting on what isn't in the round: #15") && logs.includes(`chosen none; ${r.dropped.length} left for a later round`) && !logs.some((l) => /triage stopped/.test(l)))
  }
  ;({ r, calls, logs } = await run({ ...boss, order: many, asks: many.slice(0, 20), blocked: { 22: [10], 23: [11] } }))
  check('  the rest of the order is counted apart from it', triaged() === 24 && r.merged.length === 6 && logs.includes("left untriaged, waiting on what isn't in the round: #22 #23")
    && logs.includes('triage stopped after 2 waves with 6 of 10 places filled: 14 more in the order left untriaged, for a later round to go on from'))
  ;({ r } = await run({ triageOnce: 1 }))
  check('a triage dead once is run again', r.merged.includes(1))
  ;({ r } = await run({ triageDies: 1 }))
  check('a dead triage is listed, not lost', r.dropped.some((d) => d.number === 1 && /triage died/.test(d.why)))

  // Blockers.
  ;({ r, calls } = await run({ ...boss, order: [1, 2, 5, 6], asks: [2], blocked: { 5: [2], 6: [5] } }))
  check('a same-wave owner wait saves the whole dependent chain', !calls.includes('triage #5') && !calls.includes('triage #6') && leftOf(5) === waitsOn(5, 2) && leftOf(6) === waitsOn(6, 5))
  ;({ r, calls } = await run({ ...boss, order: [1, 2, 5], asks: [2], blocked: { 5: [2] }, answerSeq: [[2, 2]] }))
  check('one recheck per answered blocker releases its child once', calls.filter((s) => s === 'triage #2').length === 2 && calls.filter((s) => s === 'triage #5').length === 1 && r.merged.includes(5))
  ;({ r, calls } = await run({ order: [1, 2, 5], asks: [], migrations: [1, 2], blocked: { 5: [2] } }))
  check('no read behind a second migration', !calls.includes('triage #5') && leftOf(5) === waitsOn(5, 2) && r.dropped.some((d) => d.number === 2 && d.kind === 'migration'))
  ;({ r } = await run({ order: [1, 5, 6], asks: [], blocked: { 5: [1] } }, { max: 2 }))
  check('a later independent issue cannot displace an earlier dependent', JSON.stringify(r.merged) === '[1,5]')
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
  ;({ r, calls } = await run({ heldNow: 1 }))
  check('an issue labeled to stay out after the round chose it is asked once and never built; the rest is', count2(calls, 'capacity #1') === 1 && !calls.includes('build #1') && r.stuck.some((s) => s.number === 1 && s.why === 'not built: labeled held, since the round chose it') && JSON.stringify(r.merged) === '[2,3]')
  ;({ r, calls } = await run({ unread: 1 }))
  check('nor is one GitHub could not be asked about: stuck with that why, the rest merged', count2(calls, 'capacity #1') === 1 && !calls.includes('build #1') && r.stuck.some((s) => s.number === 1 && /unknown \(GitHub couldn't be read for 480s\)/.test(s.why)) && JSON.stringify(r.merged) === '[2,3]')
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
  ;({ r, calls } = await run({}, { base: '7-batch-2026-12-05-0' }))
  check("stacked on a base not in origin/main, its issues all closed, it still waits on the owner: passed, a draft, no land", r.outcome === 'escalated' && r.passed && !r.draft && has(r, /stacked on 7-batch-2026-12-05-0, which isn't in origin\/main: merging this PR merges it too/) && !calls.includes('land'))
  ;({ r, calls } = await run({ baseMerged: true }, { base: '7-batch-2026-12-05-0' }))
  check('stacked on a base already in origin/main, it lands', r.outcome === 'merged' && calls.includes('land'))
  ;({ r, calls } = await run({ baseMerged: true, baseOpen: [77] }, { base: '7-batch-2026-12-05-0' }))
  check("in main, open issues there don't hold it", r.outcome === 'merged')
  ;({ r, calls, prompts } = await run({ stuck: 1, kept: [{ issue: 1, branch: 'batch-x/unfinished-1' }] }))
  check("a stuck issue's work is kept, and named in the result, the PR and the report", r.stuck[0].branch === 'batch-x/unfinished-1' && /unfinished-1/.test(prompts.pr) && /#1 \(its work: batch-x\/unfinished-1\)/.test(commentOf(prompts.round)))
  // batch-merge clears each leaf and batch-ledger sweeps the rest (tests/batch/merge.sh, ledger.sh).
  check('every cleanup is the scripts\'', /\nbatch-ledger 2026-12-05-1 --base origin\/main --into 1-batch-x$/.test(prompts.ledger) && /\nbatch-merge 2026-12-05-1 2 --into 1-batch-x --b64 '[A-Za-z0-9+/=]+' --sum \d+:[0-9a-f]{8}$/.test(prompts['merge #2']))
  ;({ prompts } = await run({ conflict: 1 }))
  check('after a resolved conflict too', /batch-leaf clear 2026-12-05-1 1 --into/.test(prompts['resolve #1']))
  ;({ r, calls, prompts } = await run({ leftovers: { removed: [], kept: [{ issue: 2, branch: 'batch-2026-12-04-1/unfinished-2' }, { issue: 2, branch: 'batch-2026-12-04-2/unfinished-2' }], left: [] } }))
  check('a build gets what earlier rounds left of its issue, and no other', /batch-2026-12-04-1\/unfinished-2, batch-2026-12-04-2\/unfinished-2/.test(prompts['build #2']) && !/earlier try/.test(prompts['build #1']) && calls.indexOf('leftovers') < calls.indexOf('triage #1'))
  ;({ r, calls } = await run({ leftovers: null }))
  check('a dead leftovers step is tried again, then stops nothing', r.outcome === 'merged' && calls.filter((c) => c === 'leftovers').length === 2)
  ;({ r, calls, prompts } = await run({}))
  check("the Decider's answers are saved on the issue, by the panel's ask", /\nbatch-panel ask --issue 2 --from-step 2026-12-05-1 --sum \d+:[0-9a-f]{8}\nStep data /.test(prompts['ask #2']) && JSON.stringify(JSON.parse(b64(prompts['ask #2'])).answers) === '[{"id":"d1","question":"what\'s q","answer":"r","sources":[]}]' && JSON.parse(b64(prompts['ask #2'])).questions.length === 0 && !calls.includes('ask #1'))
  check('triage starts from the saved brief, and saves its own', /brief saved on the issue/.test(prompts['triage #1']))
  ;({ r } = await run({ settleFails: true }))
  check("a failed save doesn't hold the issue", r.merged.includes(2))
  // batch-branch never pushes, and batch-merge pushes each merge (tests/batch/branch.sh, merge.sh).
  check('the integration branch is set up by batch-branch, and merged into by batch-merge', /\nbatch-branch setup 1 2026-12-05-1 origin\/main --worktrees '\/wt'$/.test(prompts['integration branch']) && /\nbatch-merge /.test(prompts['merge #2']))
  ;({ r, calls } = await run({ order: [1], stuck: 1 }))
  check('when nothing merges, the empty branch is removed and no PR opens', r.outcome === 'nothing' && calls.includes('remove branch') && !calls.includes('pr'))
  ;({ calls } = await run({}))
  check('a branch with merges is not removed as an empty one', !calls.includes('remove branch'))

  // Review fails closed.
  ;({ r, calls } = await run({ findings: true }))
  check('both lenses finding one problem verify it once', r.review.found === 1)
  check('a confirmed finding is fixed and re-reviewed', calls.includes('fix r1') && calls.includes('slices r2'))
  check('clean after the fix round', r.outcome === 'merged')
  check('the second refuter runs only when the first refutes', !calls.some((c) => c.startsWith('refute2')))
  // Readers read the commit the round reviews, by the sha the slicer returned, never a branch, HEAD, the worktree or the
  // session's checkout.
  ;({ r, calls, prompts } = await run({ findings: true }))
  check('round 1 slices the branch against the base by batch-slices, with no --since or --at', cmdLine(prompts.slices) === 'batch-slices 1-batch-x --base origin/main' && relayed(prompts.slices))
  check('a later round slices only what came since the reviewed head, with no --at when nothing was synced', cmdLine(prompts['slices r2']) === `batch-slices 1-batch-x --base origin/main --since ${H(1)}`)
  for (const l of ['spec r1', 'standards r1', 'refute r1']) {
    check(`${l} reads the sha the slicer returned, and nothing else`, prompts[l] && prompts[l].includes(`Read the code at ${H(1)} only: git show ${H(1)}:<path>`) && /never the worktree's files, a branch name, HEAD or the session's checkout/.test(prompts[l]))
  }
  check('round 1 diffs the base against that sha', prompts['spec r1'].includes(`at ${H(1)}, the whole of it, against origin/main (git diff origin/main...${H(1)})`))
  check('round 2 diffs the last reviewed head against its own', prompts['spec r2'].includes(`at ${H(2)}, the whole of it, since ${H(1)} (git diff ${H(1)}..${H(2)})`) && prompts['refute dispute r1'] === undefined)
  // The Jev finding step gets one plain command, built here, with the state as one base64 argument.
  ;({ prompts } = await run({ findings: true, quote: true }))
  const jp = prompts['jev 0 r1'] || ''
  check('the Jev finding step gets its exact command', /\nbatch-jev --set finding --state-b64 '[A-Za-z0-9+/=]+' --sum \d+:[0-9a-f]{8}$/.test(jp) && JSON.parse(b64(jp, '--state-b64')).finding.text.length > 0)
  check('  and no text of the finding outside its base64', jp && !jp.includes(JSON.parse(b64(jp, '--state-b64')).finding.text))
  check("a quote in the finding reaches Jev as written, off the command line", JSON.parse(b64(jp, '--state-b64')).finding.text === "it's a bug" && !/\nbatch-jev[^\n]*it's/.test(jp))
  ;({ r, prompts } = await run({ findings: true, twoOnLine: true }))
  check('two different findings on one line are both verified', r.review.found === 2)
  check('one diagnosis still requires independent answers', prompts['fix r1'].includes('Keep each id separate') && JSON.parse(prompts['fix r1'].split('Findings: ')[1]).length === 2)
  ;({ r, calls } = await run({ findings: true, findRounds: 3 }))
  check('findings are fixed round after round until none is left', r.outcome === 'merged' && r.review.rounds === 4 && calls.filter((c) => /^fix r\d+$/.test(c)).length === 3 && calls.filter((c) => c === 'gate').length === 1)
  ;({ r, calls } = await run({ findings: true, sticky: true }))
  check('one that never clears stops after three rounds of fixing, a draft', r.outcome === 'escalated' && r.draft && has(r, /f1 still failed after 3 rounds/) && calls.filter((c) => /^fix r\d+$/.test(c)).length === 3)
  check('the draft PR still opens, with no gate, CI or merge', calls.includes('pr') && !calls.includes('gate') && !calls.includes('ci') && !calls.includes('ready') && !calls.includes('land'))
  // A finding the fixer leaves out of its answer, or says it fixed with nothing pushed, is still open.
  {
    const given = (prompts, l) => JSON.parse(prompts[l].split('Findings: ')[1])
    const fixes = (calls) => calls.filter((c) => /^fix r\d+$/.test(c)).length
    let { r, calls, prompts } = await run({ findings: true, fixOmits: 'all' })
    check('a fixer that answers for no finding never clears them: the round stops, a draft, and nothing lands', r.outcome === 'escalated' && r.draft && has(r, /f1 still failed after 3 rounds/) && fixes(calls) === 3 && !calls.includes('land'))
    check('  the next fixer gets the finding again, told it was left out', given(prompts, 'fix r2').length === 1 && given(prompts, 'fix r2')[0].id === '0 r1' && /left it out/.test(given(prompts, 'fix r2')[0].why))
    ;({ r, calls, prompts } = await run({ findings: true, twoIssues: true, fixOmits: ['1 r1'] }))
    check('one of two left out goes back alone, and the round lands once it is fixed', r.outcome === 'merged' && fixes(calls) === 2 && JSON.stringify(given(prompts, 'fix r2').map((f) => f.id)) === '["1 r1"]')
    ;({ r, calls, prompts } = await run({ findings: true, asBuilt: true }))
    check('one called fixed with nothing pushed goes back, and stops the round like a failed fix', r.outcome === 'escalated' && has(r, /f1 still failed after 3 rounds/) && fixes(calls) === 3 && !calls.includes('land') && /pushed nothing/.test(given(prompts, 'fix r2')[0].why))
  }
  ;({ r, calls } = await run({ findings: true, disputes: true, fixerRight: true }))
  check('a disputed finding the refuter drops no longer holds the batch, and is reported', r.outcome === 'merged' && r.review.disputed === 1)
  ;({ r, calls } = await run({ findings: true, disputes: true }))
  check('one the refuter upholds goes back to be fixed, then stops', r.outcome === 'escalated' && calls.filter((c) => /^fix r\d+$/.test(c)).length === 3)
  ;({ r, prompts } = await run({ findings: true, jevKeep: 'no' }))
  check('a finding Jev calls a nit is not confirmed, and is reported though the PR merged', r.review.confirmed === 0 && r.review.jev_dropped === 1 && r.outcome === 'merged' && /\*\*Findings only Jev dropped\*\*\n- /.test(commentOf(prompts.round)))
  ;({ r, calls } = await run({ findings: true, refuted: true }))
  check('a finding both refuters refute is not confirmed', r.review.confirmed === 0 && calls.some((c) => c.startsWith('refute2')))
  // Refuting is one job: one agent per round for every finding, a second over only what the first refuted.
  {
    const { r, calls, refuterAsked } = await run({ findings: true, many: 3, refuteIds: ['1 r1'] })
    check('one refuter reads every finding of the round, and one more only the ones it refuted', count2(calls, 'refute r1') === 1 && count2(calls, 'refute2 r1') === 1
      && JSON.stringify(refuterAsked.filter(([l]) => / r1$/.test(l))) === JSON.stringify([['refute r1', ['0 r1', '1 r1', '2 r1']], ['refute2 r1', ['1 r1']]]) && r.review.found === 3 && r.review.confirmed === 2)
  }
  {
    const { calls, refuterAsked } = await run({ findings: true, many: 3, disputes: true, fixerRight: true })
    const d = refuterAsked.filter(([l]) => l.startsWith('refute dispute'))
    check("a fixer's disputes go to one refuter together", d.length >= 1 && d[0][0] === 'refute dispute r1' && d[0][1].length === 3 && count2(calls, 'refute dispute r1') === 1)
  }
  // A decision a fixer may not make: the Decider's, else the owner's, and never a failed fix while it waits.
  {
    const fixes = (calls) => calls.filter((c) => /^fix r\d+$/.test(c)).length
    const given = (prompts, l) => JSON.parse(prompts[l].split('Findings: ')[1])
    const U = { findings: true, undecides: true, order: [1, 2, 3] }
    let { r, calls, prompts, trace } = await run(U)
    check('a decision raised by a fixer goes to a Decider, whose answer goes back to the next fixer', r.outcome === 'merged' && calls.includes('decide #1 r1') && fixes(calls) === 2
      && given(prompts, 'fix r2').length === 1 && given(prompts, 'fix r2')[0].answer === 'keep it' && !('answer' in given(prompts, 'fix r1')[0]) && !calls.some((c) => c.startsWith('refute dispute')))
    const told = JSON.parse(b64(prompts['ask #1 r1']))
    check("and is saved on the issue under the finding's id, beside the questions there", told.keep === true && told.questions.length === 0 && told.answers[0].id === `review-${r.batch}-0-r1` && told.answers[0].question === 'SECRET keep or change?')
    check('the pass that raised it counts once as found, and coming back with its answer not at all', r.measured.failures['review f1'] === 1)

    ;({ r, calls, prompts } = await run({ ...U, reviewAsks: true, answerSeq: [[], [], [1]] }))
    check("what the Decider won't settle waits on the owner: the gate runs meanwhile, the PR doesn't open", r.outcome === 'merged'
      && calls.indexOf('answers r1') < calls.indexOf('gate') && calls.indexOf('gate') < calls.indexOf('answers r2') && calls.indexOf('answers r3') < calls.indexOf('fix r3') && calls.indexOf('fix r3') < calls.indexOf('pr'))
    check('the panel is read once before the gate, then waited on', /--issues 1$/.test(prompts['answers r1'].trim()) && /--issues 1 --wait$/.test(prompts['answers r2'].trim()))
    const asked = JSON.parse(b64(prompts['ask #1 r1']))
    check("the question is put as the Decider's, beside those open", asked.keep === true && asked.questions[0].id === `review-${r.batch}-0-r1` && asked.questions[0].recommended === 0 && asked.answers.length === 0)
    check("the fixer is told where the owner's answer is", given(prompts, 'fix r3')[0].answer.includes(`## Decided section under \`review-${r.batch}-0-r1\``))
    check('and what it changed is reviewed and gated again', calls.lastIndexOf('gate') > calls.indexOf('fix r3') && calls.includes('spec r4'))
    ;({ r, calls } = await run({ ...U, reviewAsks: true, asBuilt: true, answerSeq: [[], [1]] }))
    check('an answer that keeps what is built changes nothing, so nothing is read or gated again', r.outcome === 'merged' && calls.filter((c) => c === 'gate').length === 1 && !calls.includes('spec r4'))
    ;({ r, calls } = await run({ ...U, reviewAsks: true, answerSeq: [[1]] }))
    check('an answer already in when the review ends is applied before the gate', r.outcome === 'merged' && calls.indexOf('fix r3') < calls.indexOf('gate') && calls.filter((c) => c === 'gate').length === 1)
    ;({ r, calls } = await run({ ...U, twoIssues: true, reviewAsks: true, answerSeq: [[], [1]] }))
    check("the round's other findings are fixed meanwhile", r.outcome === 'merged' && fixes(calls) === 2)

    ;({ r, calls, prompts } = await run({ ...U, reviewAsks: true }))
    check('with no answer the round ends on a draft PR, saying whose answer it waits on', r.outcome === 'escalated' && r.draft && JSON.stringify(r.reasons) === JSON.stringify(["the review's question on #1 waits on your answer (the batch panel)"])
      && calls.filter((c) => c.startsWith('answers r')).length === 13 && calls.includes('pr') && !calls.includes('ci') && !calls.includes('land'))
    check('it is held for the question, and no failure', JSON.stringify(r.measured.held) === '["question"]' && r.measured.failures['review f1'] === 1)
    // Stopping and resuming: a copy with ANSWERS_AGAIN raised asks the panel anew; every prompt before that read is the same.
    const copy = body.replace('const ANSWERS_AGAIN = 0', 'const ANSWERS_AGAIN = 1')
    const again = await run({ ...U, reviewAsks: true, answerSeq: [[1]], body: copy })
    const upTo = again.calls.indexOf('answers r1')
    check("a copy that raises ANSWERS_AGAIN changes the panel's read and nothing before it", copy !== body && again.r.outcome === 'merged' && upTo > 0
      && again.calls.slice(0, upTo).every((l, i) => l === calls[i] && again.prompts[l] === prompts[l]) && again.prompts['answers r1'] !== prompts['answers r1'])
    check('what comes next says how it goes on once answered', /once it is answered you can finish this round.*Stopping and resuming/.test(r.next))
    check('no word of the question leaves in the round record', !/SECRET/.test(b64(prompts.round)))

    ;({ r, calls } = await run({ ...U, reviewAsks: true, deaths: { 'ask #1 r1': 2 } }))
    check("a question the panel didn't get is never taken as answered: the round stops and names it unasked", r.outcome === 'escalated' && !calls.some((c) => c.startsWith('answers r')) && r.unasked.length === 1 && r.unasked[0].keep === true && r.unasked[0].questions[0].id === `review-${r.batch}-0-r1`)
    ;({ r, prompts } = await run({ ...U, reviewDecideDies: true, answerSeq: [[1]] }))
    check("a Decider that dies leaves the question to the owner, in the fixer's words", r.outcome === 'merged' && JSON.parse(b64(prompts['ask #1 r1'])).questions[0].question === 'SECRET keep or change?')
    ;({ r, calls } = await run({ ...U, undecides: 'always' }))
    check('one sent back with its answer in hand counts as a failed fix, and stops', r.outcome === 'escalated' && has(r, /f1 still failed after 3 rounds/) && calls.filter((c) => c.startsWith('decide #1')).length === 1)
    ;({ r, calls, prompts } = await run({ ...U, noJev: true }))
    check("with Jev off, the review's Decider settles nothing either: the round waits on the owner", r.outcome === 'escalated' && !calls.includes('land') && fixes(calls) === 1
      && JSON.parse(b64(prompts['ask #1 r1'])).answers.length === 0 && JSON.parse(b64(prompts['ask #1 r1'])).questions[0].recommendation === 'keep it')
    // BATCH_SETTLE_TOPICS settles one the review raises too, and the PR says so: one settled before it opens, or after.
    const S = { ...U, asks: [], settles: 'product_direction', reviewRoute: routeOf({}) }
    const said = (p) => JSON.parse(/\nSettled decisions: (.*)/.exec(p)[1]).find((x) => x.n === 1).settled
    ;({ r, calls, prompts, trace } = await run(S))
    const id1 = `review-${r.batch}-0-r1`
    check("with BATCH_SETTLE_TOPICS set, a review's decision settles under it and goes back to the fixer", r.outcome === 'merged' && given(prompts, 'fix r2')[0].answer === 'keep it'
      && JSON.stringify(r.measured.rulings) === JSON.stringify([{ number: 1, id: id1, by: 'setting', setting: 'BATCH_SETTLE_TOPICS=product_direction' }]) && JSON.parse(b64(prompts['ask #1 r1'])).answers[0].setting === 'BATCH_SETTLE_TOPICS=product_direction')
    check("  the PR's DECISIONS have it, with its question", JSON.stringify(said(prompts.pr)) === JSON.stringify([{ id: id1, question: 'SECRET keep or change?', answer: 'keep it', sources: ['doc'], setting: 'BATCH_SETTLE_TOPICS=product_direction' }]) && count2(calls, 'pr') === 1)
    check('  as they never had with the setting empty', said((await run(U)).prompts.pr).length === 0)
    const late = { ...S, findIn: [2], ciSeq: ['fail'] }
    ;({ r, calls, prompts, trace } = await run(late))
    const prs = trace.filter((t) => t.startsWith('pr\n'))
    check('one settled after the PR opened is put in its DECISIONS before it lands', r.outcome === 'merged' && prs.length === 2 && said(prs[0]).length === 0 && said(prs[1])[0].setting === 'BATCH_SETTLE_TOPICS=product_direction'
      && /\nPR #9 is open\b/.test(prs[1]) && calls.lastIndexOf('pr') > calls.lastIndexOf('gate') && calls.lastIndexOf('pr check') > calls.lastIndexOf('pr') && calls.lastIndexOf('pr') < calls.indexOf('land'))
    ;({ r, calls } = await run({ ...late, settles: '' }))
    check('  with the setting empty the PR step is not asked again', r.outcome === 'merged' && count2(calls, 'pr') === 1)
    ;({ r, calls } = await run({ ...late, prSeq: ['open', 'refused', 'refused'] }))
    check("  one the PR couldn't be told of holds it: it doesn't land", r.outcome === 'escalated' && !calls.includes('land') && r.draft && r.reasons.length === 1 && /^PR #9's DECISIONS don't say what BATCH_SETTLE_TOPICS settled since it opened/.test(r.reasons[0]))
    ;({ r, calls, trace } = await run({ ...late, undecides: 'always' }))
    check('  and a round that stops with its PR open tells it too', r.outcome === 'escalated' && said(trace.filter((t) => t.startsWith('pr\n')).pop()).length === 1)
    ;({ r, calls, prompts } = await run({ ...U, strangeId: true }))
    check('one under an unknown id is asked of nobody, and goes back to the fixer with the finding it left out', !calls.some((c) => c.startsWith('decide #1')) && given(prompts, 'fix r2').some((f) => f.id === '9 r9' && f.finding === 'SECRET keep or change?')
      && given(prompts, 'fix r2').some((f) => f.id === '0 r1' && /left it out/.test(f.why)))
  }
  // A finding that waits on the owner, raised again in other words: three passes each find another problem in one file,
  // the third also one that goes to the owner, and the fourth finds that one again.
  {
    const given = (prompts, l) => (prompts[l] ? JSON.parse(prompts[l].split('Findings: ')[1]) : [])
    const f1 = (line, finding, issue = 1) => ({ file: 'f1', line, issue, finding, why: 'w' })
    const W = { order: [1, 2, 3], reviewAsks: true, undecides: ['1 r3'], repeats: { '0 r4': '1 r3' },
      found: { 1: [f1(1, 'one')], 2: [f1(2, 'two')], 3: [f1(3, 'three'), f1(9, 'the rule breaks the spec')], 4: [f1(8, 'spec and rule disagree')] } }
    let { r, calls, prompts, seen, logs } = await run({ ...W, answerSeq: [[], [1]] })
    check('a finding confirmed again while it waits on the owner is no failed fix: the round goes on to the gate, and lands once answered', r.outcome === 'merged' && r.measured.failures['review f1'] === 3
      && calls.indexOf('gate') > calls.indexOf('refute r4') && !calls.includes('fix r4'))
    check('  it is asked of the owner once', calls.filter((c) => /^(ask|decide) #\d+ r\d+$/.test(c)).join() === 'decide #1 r3,ask #1 r3')
    const back = given(prompts, 'fix r5')
    check('  the fixer gets both with the answer, each under its own id, in its own words', JSON.stringify(back.map((f) => [f.id, f.line, f.finding])) === '[["1 r3",9,"the rule breaks the spec"],["0 r4",8,"spec and rule disagree"]]'
      && back.every((f) => f.answer === `the owner's, in #1's ## Decided section under \`review-${r.batch}-1-r3\``))
    check('  it counts as found and confirmed, and the log says what it repeats', r.review.found === 5 && r.review.confirmed === 5 && logs.some((x) => /0 r4 is 1 r3 again/.test(x)))
    const words = 'a repeat named by mistake leaves its words here. '.repeat(12)
    ;({ r, logs } = await run({ ...W, found: { ...W.found, 4: [f1(8, words)] } }))
    check('  unanswered, its place and its own words, cut short, are in the log, so one named so by mistake leaves a record', r.outcome === 'escalated' && logs.some((x) => /0 r4 is 1 r3 again/.test(x) && /\bf1:8\b/.test(x) && x.includes(words.slice(0, 200)) && x.length < 500))
    const refute = (n) => seen.find((x) => x.label === `refute r${n}`)
    check('  the refuter is told what waits, and may name it; its answer still holds without', /\nSet aside for the owner's answer[^\n]*"id":"1 r3"[^\n]*"question":"SECRET keep or change\?"/.test(refute(4).prompt)
      && 'repeats' in refute(4).opts.schema.properties.verdicts.items.properties && !refute(4).opts.schema.properties.verdicts.items.required.includes('repeats'))
    check('  while nothing waits its prompt and schema say nothing of it', [1, 2, 3].every((n) => !/Set aside|repeats/.test(refute(n).prompt) && JSON.stringify(Object.keys(refute(n).opts.schema.properties.verdicts.items.properties)) === '["id","refuted","why"]'))
    check('  the runbook tells the refuter what repeats is, and to leave it out when unsure', /`repeats`/.test(section('Refute')) && /unsure/.test(section('Refute').split('A finding that already waits')[1] || ''))
    check('  with no answer the round waits on one question, not two, and nothing else holds it', await (async () => {
      const { r } = await run(W)
      return JSON.stringify(r.reasons) === JSON.stringify(["the review's question on #1 waits on your answer (the batch panel)"]) && JSON.stringify(r.measured.held) === '["question"]'
    })())
    // Only the id of a finding that waits is taken: the same file and issue say nothing, nor does an id that isn't one.
    for (const [what, repeats] of [['the refuter names none', {}], ['the id it names was fixed', { '0 r4': '0 r3' }], ['it names the finding itself', { '0 r4': '0 r4' }], ['it names no id', { '0 r4': 'f1' }]]) {
      ;({ r, calls } = await run({ ...W, repeats }))
      check(`a finding in the same file and issue is one of its own when ${what}: it counts`, r.measured.failures['review f1'] === 4)
    }
    // The first refuter refutes, the second keeps: the one that kept the finding says whether it repeats another.
    ;({ r, calls } = await run({ ...W, refuted: true, refuted2: false, repeats2: {} }))
    check('one the second refuter keeps, naming none, is one of its own', calls.includes('refute2 r4') && r.measured.failures['review f1'] === 4)
    ;({ r, calls } = await run({ ...W, refuted: true, refuted2: false, repeats: {}, repeats2: W.repeats }))
    check('  one it keeps as a repeat is set aside', calls.includes('refute2 r4') && r.measured.failures['review f1'] === 3)
    ;({ r, calls } = await run({ ...W, refuteIds: ['0 r4'] }))
    check('one both refuters refute is dropped, whatever it repeats', calls.includes('refute2 r4') && r.review.confirmed === 4 && r.measured.failures['review f1'] === 3)
    // The same problem laid to another issue: the answer is still the one its question got.
    ;({ r, prompts } = await run({ ...W, found: { ...W.found, 4: [f1(8, 'spec and rule disagree', 2)] }, answerSeq: [[1]] }))
    check('one laid to another issue is read by its own question, on the issue it was asked on', r.outcome === 'merged' && /--issues 1$/.test(prompts['answers r1'].trim()) && (given(prompts, 'fix r5').find((f) => f.id === '0 r4') || {}).answer === `the owner's, in #1's ## Decided section under \`review-${r.batch}-1-r3\``)

    // At the limit with a question open the panel is read before the round gives up, so a resume reads it anew.
    const again = (n) => body.replace('const ANSWERS_AGAIN = 0', `const ANSWERS_AGAIN = ${n}`)
    const Limit = { ...W, repeats: {}, found: { ...W.found, 4: [f1(20, 'four')] } }
    const stopped = await run(Limit)
    check('a file back past the limit stops the round, a draft, once the panel was read for the question still open', stopped.r.outcome === 'escalated' && stopped.r.draft && has(stopped.r, /^review: f1 still failed after 3 rounds of fixing \|/) && has(stopped.r, /waits on your answer/)
      && stopped.calls.indexOf('answers r1') > stopped.calls.indexOf('refute r4') && /--issues 1$/.test((stopped.prompts['answers r1'] || '').trim()) && !stopped.calls.includes('fix r4') && !stopped.calls.includes('gate'))
    for (const how of ['any', 'prefix']) {
      ;({ r, calls, prompts, seen } = await run({ ...Limit, answerSeq: [[1]], body: again(1), replay: { seen: stopped.seen, how, state: stopped.state }, mergedBefore: stopped.r.merged }))
      // seen: the steps that ran, not those that gave a saved answer.
      check(`resumed with ANSWERS_AGAIN raised, all before the read of the panel replays (${how})`, seen[0].label === 'answers r1' && calls.indexOf('answers r1') === stopped.calls.indexOf('answers r1'))
      check(`resumed after the answer with ANSWERS_AGAIN raised, the answer reaches a fixer, with what stopped the round (${how})`, JSON.stringify(given(prompts, 'fix r4').map((f) => [f.id, !!f.answer])) === '[["0 r4",false],["1 r3",true]]')
      check(`  and the round goes on from there to its merge (${how})`, r.outcome === 'merged' && calls.includes('spec r5') && calls.indexOf('gate') > calls.indexOf('spec r5'))
    }
    // An answer gets one round past the limit, no more: the file back again after it stops the round, in words that count it.
    const more = { ...Limit, found: { ...Limit.found, 5: [f1(21, 'five')] } }
    ;({ r, calls } = await run({ ...more, answerSeq: [[1]] }))
    check('an answer in by then gets one more round of fixing: a file back after that stops the round', r.outcome === 'escalated' && calls.includes('fix r4') && !calls.includes('fix r5') && JSON.stringify(r.reasons) === '["review: f1 still failed after 4 rounds of fixing"]' && r.measured.failures['review f1'] === 5)
    check('  the panel is asked no more once nothing waits', calls.filter((c) => c.startsWith('answers')).join() === 'answers r1')
    // That round may raise a question of its own, which another answer, and another resume, carry on from.
    const twoAsks = { ...more, undecides: ['1 r3', '0 r4'] }
    const first = await run({ ...twoAsks, answerSeq: [[1], []] })
    check('a question that round raises waits like the first', first.r.outcome === 'escalated' && first.calls.includes('ask #1 r4') && first.calls.includes('answers r2') && first.r.reasons.some((x) => /still failed after 4 rounds/.test(x)) && first.r.reasons.some((x) => /waits on your answer/.test(x)))
    for (const how of ['any', 'prefix']) {
      ;({ r, prompts } = await run({ ...twoAsks, answerSeq: [[1], [1]], body: again(1), replay: { seen: first.seen, how, state: first.state }, mergedBefore: first.r.merged }))
      check(`  and a resume brings its answer to a fixer too (${how})`, r.outcome === 'merged' && given(prompts, 'fix r5').some((f) => f.id === '0 r4' && /-0-r4`$/.test(f.answer || '')))
    }
    // Every way the review gives up reads the panel first: a lens at its findings limit each time, a lens that died (it runs
    // again on a resume), slices that came back wrong (a saved answer, wrong again on a resume).
    const full = Array.from({ length: 20 }, (_, i) => f1(i, `full ${i}`))
    const ways = {
      'at the findings limit': [{ ...W, undecides: ['0 r1'], repeats: {}, refuteIds: { includes: (id) => id !== '0 r1' }, refuted: true, found: { 1: full, 2: full, 3: full, 4: full, 5: full } }, /the findings limit still failed after 3 rounds/],
      'with a lens dead': [{ ...W, deaths: { 'spec r4': 2 } }, /review round 4 lost a reviewer twice/, { deaths: {} }],
      'with no slices to be had': [{ ...W, raw: { 'slices r4': { exit: 1, out: '{"error": "a bad object"}' } } }, /review round 4 could not slice the diff/],
    }
    for (const [what, [o, why, then = {}]] of Object.entries(ways)) {
      const first = await run(o)
      check(`a review that gives up ${what} has read the panel for the open question`, first.r.outcome === 'escalated' && has(first.r, why) && has(first.r, /waits on your answer/) && first.calls.includes('answers r1') && !first.calls.includes('gate'))
      for (const how of ['any', 'prefix']) {
        ;({ r, trace } = await run({ ...o, answerSeq: [[1]], ...then, body: again(1), replay: { seen: first.seen, how, state: first.state }, mergedBefore: first.r.merged }))
        check(`  so a resume after the answer brings it to a fixer, and goes on to the merge (${how})`, r.outcome === 'merged' && trace.some((t) => t.startsWith('fix r') && /"answer":"the owner's/.test(t)))
      }
    }
    ;({ r } = await run({ ...W, deaths: { 'spec r4': 2, 'spec r5': 2 }, answerSeq: [[1]] }))
    check("a finding whose answer came in, but no fixer had yet, is still open in the verdict", r.outcome === 'escalated' && has(r, /review round 5 lost a reviewer twice/) && !has(r, /waits on your answer/) && r.open_findings.some((f) => f.finding === 'the rule breaks the spec'))
    ;({ r, calls } = await run({ ...W, undecides: ['0 r1'], repeats: {}, refuteIds: { includes: (id) => id !== '0 r1' }, refuted: true, found: { 1: full }, deaths: { 'spec again r2': 2 }, answerSeq: [[1]] }))
    check('a whole-branch read that lost a reviewer is made whole again after an answer, not dropped', r.outcome === 'merged' && calls.includes('spec again r3') && calls.includes('standards again r3'))
    ;({ r, prompts } = await run({ ...W, found: { ...W.found, 4: [], 5: W.found[4] }, repeats: { '0 r5': '1 r3' }, deaths: { 'spec r4': 2 }, answerSeq: [[1]] }))
    check('one raised again once its answer is in, before a fixer had it, is set aside with it still', r.outcome === 'merged' && r.measured.failures['review f1'] === 3 && JSON.stringify(given(prompts, 'fix r5').map((f) => [f.id, !!f.answer])) === '[["1 r3",true],["0 r5",true]]')

    // An answer read before the pass that finds the file once more is owed its round of fixing too: at the limit the review
    // goes on for it, as for one read there.
    const owed = (trace) => trace.filter((t) => t.startsWith('fix r') && /"answer":"the owner's/.test(t)).map((t) => t.split('\n')[0])
    const late = { ...W, repeats: {}, found: { ...W.found, 4: [], 5: [f1(20, 'four')] } }
    ;({ r, trace } = await run({ ...late, deaths: { 'spec r4': 2 }, answerSeq: [[1]] }))
    check('an answer read after a pass that failed reaches a fixer, though the next pass finds its file past the limit', r.outcome === 'merged' && owed(trace).join() === 'fix r5')
    const lateSlices = { ...late, raw: { 'slices r4': { exit: 1, out: '{"error": "a bad object"}' } } }
    const lateFirst = await run(lateSlices)
    for (const how of ['any', 'prefix']) {
      ;({ r, trace } = await run({ ...lateSlices, answerSeq: [[1]], body: again(1), replay: { seen: lateFirst.seen, how, state: lateFirst.state }, mergedBefore: lateFirst.r.merged }))
      check(`  the same on a resume (${how})`, has(lateFirst.r, /could not slice the diff/) && r.outcome === 'merged' && owed(trace).join() === 'fix r5')
    }

    // However the review got there: a pass that fails after the answer was read (green's reads too), the findings limit, a
    // fixer that died with the answer in hand or left its finding out.
    const quiet = { ...W, repeats: {}, found: { ...W.found, 4: [] }, answerSeq: [[1]] }
    const badPass = { exit: 1, out: '{"error": "a bad object"}' }
    const paths = {
      'the pass after it was read fails': [{ ...quiet, raw: { 'slices r5': badPass } }, 'fix r6'],
      'the findings limit was where it was read': [{ ...quiet, refuted: true, refuteIds: { includes: (id) => /^(again\.)?\d+ r[4-7]$/.test(id) }, found: { ...W.found, 4: full, 5: full, 6: full, 7: full, 8: [f1(20, 'four')] } }, 'fix r8'],
      'the fixer given it died': [{ ...quiet, deaths: { 'fix r5': 1 } }, 'fix r5,fix r6'],
      'the fixer given it left it out': [{ ...quiet, fixOmits: ['1 r3'] }, 'fix r5,fix r6'],
    }
    for (const [what, [o, at]] of Object.entries(paths)) {
      ;({ r, trace } = await run(o))
      check(`an answer gets its round of fixing when ${what}`, r.outcome === 'merged' && owed(trace).join() === at)
    }

    // Once: nothing is owed after a fixer that had the answer, whatever it said of it, or after the round past the limit.
    const had = { ...quiet, found: { 1: [f1(1, 'one', 2)], 2: [f1(2, 'two', 2)], 3: [f1(3, 'three', 2), f1(9, 'the rule breaks the spec')] } }
    const spent = {
      'the fixer that had it says it is still undecided': [{ ...had, undecides: 'always' }, 'fix r5'],
      'the fixer given it past the limit leaves it out': [{ ...W, repeats: {}, fixOmits: ['1 r3'], answerSeq: [[1]] }, 'fix r4'],
      'two fixers given it die': [{ ...quiet, deaths: { 'fix r5': 1, 'fix r6': 1 } }, 'fix r5,fix r6'],
    }
    for (const [what, [o, at]] of Object.entries(spent)) {
      ;({ r, trace } = await run(o))
      check(`an answer buys no second round past the limit when ${what}`, r.outcome === 'escalated' && has(r, /^review: f1 still failed after \d rounds of fixing$/) && owed(trace).join() === at)
    }

    // What the result tells the session: that an answer finishes the round only where nothing else stopped it.
    const finishes = /once it is answered you can finish this round from where it stopped \(batch-runbook 'Stopping and resuming'\)/
    const only = /an answer alone may not finish this round\. It also stopped for another reason \(its reasons\)\. Once it is answered, a resume still brings the answer to a fixer and goes on from there \(batch-runbook 'Stopping and resuming'\)\. /
    const gateFails = { ...W, gateAlways: { failed: ['a'] } }
    const others = {
      'the review limit': [Limit, /f1 still failed after 3 rounds/],
      'a lens that died': [{ ...W, deaths: { 'spec r4': 2 } }, /lost a reviewer twice/],
      'the gate': [gateFails, /^gate: a still failed after 3 rounds/],
      'a gate step that died': [{ ...W, deaths: { gate: 9 } }, /^the gate step died/],
      'a merge of main': [{ ...W, mainSeq: ['blocked', 'blocked'] }, /main could not be merged in: too tangled/],
      'a question raised after CI failed, and the gate after that': [{ ...W, found: { 2: [f1(9, 'the rule breaks the spec')] }, undecides: ['0 r2'], ciSeq: ['fail'], gateSeq: [{}, { failed: ['a'] }, { failed: ['a'] }, { failed: ['a'] }, { failed: ['a'] }] }, /^gate: a still failed after 3 rounds/],
    }
    ;({ r } = await run(W))
    check('a round only its question stopped can be finished by an answer, and says so', finishes.test(r.next) && !only.test(r.next))
    for (const [what, [o, why]] of Object.entries(others)) {
      const first = await run(o)
      check(`stopped by ${what} with a question open, it says an answer alone may not be enough`, has(first.r, why) && has(first.r, /waits on your answer/) && only.test(first.r.next) && !finishes.test(first.r.next))
      for (const how of ['any', 'prefix']) {
        const { trace } = await run({ ...o, deaths: {}, answerSeq: [[1]], body: again(1), replay: { seen: first.seen, how, state: first.state }, mergedBefore: first.r.merged })
        check(`  and that a resume brings the answer to a fixer is true (${how})`, trace.some((t) => t.startsWith('fix r') && /"answer":"the owner's/.test(t)))
      }
    }
    // A question that never reached the panel: a resume runs the ask step again where it died, not where its command failed.
    const unread = /an answer alone may not finish this round\. The question didn't reach the panel while it ran: a resume asks it again only where the step that asks it died \(batch-runbook 'Stopping and resuming'\)\. /
    for (const [what, o, asked] of [['died', { ...W, deaths: { 'ask #1 r3': 2 } }, true], ['failed', { ...W, raw: { 'ask #1 r3': { exit: 1, out: '{"error": "no panel"}' } } }, false]]) {
      const first = await run(o)
      check(`  a question that didn't reach the panel, its ask step having ${what}, says what a resume does with it`, first.r.unasked.length === 1 && unread.test(first.r.next) && !/a fixer/.test(first.r.next) && !finishes.test(first.r.next))
      for (const how of ['any', 'prefix']) {
        ;({ r, trace } = await run({ ...o, deaths: {}, answerSeq: [[1]], body: again(1), replay: { seen: first.seen, how, state: first.state }, mergedBefore: first.r.merged }))
        check(`    and that is what it does (${how})`, asked ? r.outcome === 'merged' && owed(trace).length === 1 : r.outcome === 'escalated' && !owed(trace).length && unread.test(r.next))
      }
    }
    ;({ r } = await run({ ...W, found: { 1: [f1(1, 'one'), f1(9, 'two', 2)] }, undecides: ['0 r1', '1 r1'], repeats: {}, deaths: { 'ask #2 r1': 2 } }))
    check('  with one of two questions there, it says both what a resume asks again and what the answer to the other does', /an answer alone may not finish this round\. Not every question reached the panel while it ran: a resume asks one again only where the step that asks it died\. Once one is answered, a resume still brings the answer to a fixer/.test(r.next))
    const resuming = section('Stopping and resuming')
    check('the runbook says there what an answer does for each', /When only the question stopped it/.test(resuming) && /When something else stopped it too[^\n]*brings the answer to a fixer[^\n]*one more round of fixing/.test(resuming) && /didn't reach the panel[^\n]*step that asks it died[^\n]*asked then/.test(resuming))
    check("  and tells the fixer that findings under one id of the owner's answers are one problem, each answered for", /`answer` names the same id[^\n]*each by its own `id`/.test(section('Fix')))
  }
  // One fixer per round, whatever issues its findings are for; its disputes go to one refuter.
  {
    const { r, calls, prompts, refuterAsked } = await run({ findings: true, twoIssues: true, disputes: true, fixerRight: true })
    const fixes = calls.filter((c) => /^fix /.test(c))
    const fp = JSON.parse(prompts['fix r1'].split('Findings: ')[1])
    const d = refuterAsked.filter(([l]) => l.startsWith('refute dispute'))
    check("one round's findings for two issues go to one fixer, and its disputes to one refuter", r.outcome === 'merged' && JSON.stringify(fixes) === '["fix r1"]'
      && JSON.stringify(fp.map((f) => f.issue).sort()) === '[1,2]' && /one commit per issue you changed/.test(prompts['fix r1'])
      && JSON.stringify(d) === JSON.stringify([['refute dispute r1', fp.map((f) => f.id)]]) && r.review.disputed === 2)
  }
  ;({ r } = await run({ findings: true, refuterDies: true, refuted: true }))
  check('a dead refuter refutes nothing', r.review.confirmed === 1)
  ;({ r } = await run({ lensDies: true }))
  check('a lens dead twice leaves a draft', r.outcome === 'escalated' && r.draft && has(r, /unreviewed/))
  ;({ r } = await run({ deaths: { 'spec r1': 1, slices: 1, ledger: 1, pr: 1 } }))
  check('a step dead once is run again', r.outcome === 'merged')
  ;({ r } = await run({ deaths: { slices: 2 } }))
  check('a slicer dead twice leaves a draft', r.outcome === 'escalated' && r.draft && has(r, /could not slice/))
  // batch-slices covers every changed path (its own tests hold that): what its JSON says is what the round reads, once
  // the relay's copy is checked against the crc, and no slice means nothing to read.
  ;({ r, calls, logs } = await run({ noChanges: true }))
  check('no slices (nothing changed against the base) starts no lens, and the round is clean at the head the script read', r.outcome === 'merged' && !calls.some((c) => /^(spec|standards) /.test(c)) && r.review.rounds === 1 && r.reviewed_head === H(1) && logs.includes('review round 1: nothing changed against origin/main, so no slice to read'))
  ;({ r, calls, logs } = await run({ mainSeq: ['moved'] }))
  check('a clean merge of main adds nothing: its round reads no slice, starts no lens, and the gate runs once, at its head', r.outcome === 'merged' && count2(calls, 'slices r2') === 1 && !calls.some((c) => /^(spec|standards)( again)? r2$/.test(c)) && r.review.rounds === 2 && r.reviewed_head === H(2) && count2(calls, 'gate') === 1 && logs.includes(`review round 2: nothing changed since ${H(1)}, so no slice to read`))
  ;({ r, calls } = await run({ findings: true, many: 20, disputes: true, fixerRight: true }))
  check('a round with no slices still reads the whole branch again when a lens hit its limit', calls.includes('spec again r2') && !calls.includes('spec r2') && r.outcome === 'merged')
  ;({ r, calls } = await run({ countOff: true }))
  check('no slices with paths changed is a dead step: asked again, then read', count2(calls, 'slices') === 2 && r.outcome === 'merged' && calls.includes('spec r1'))
  ;({ r, calls } = await run({ badCrc: true }))
  check("slices that don't match their crc (a character the relay miscopied) are a dead step: asked again, then read", count2(calls, 'slices') === 2 && r.outcome === 'merged' && calls.includes('spec r1'))
  {
    const { r, calls } = await run({ headOff: true })
    check('a head a character off, still a full sha, fails the crc: a dead step, asked again, and the reviewed head is the real one', count2(calls, 'slices') === 2 && r.outcome === 'merged' && r.reviewed_head === H(1))
  }
  ;({ r, calls } = await run({ badCrc: true, deaths: { slices: 1 } }))
  check('a dead slicer, then a crc mismatch, stops the round: a draft, no lens', count2(calls, 'slices') === 2 && r.outcome === 'escalated' && r.draft && has(r, /review round 1 could not slice the diff/) && !calls.some((c) => /^(spec|standards) /.test(c)))
  ;({ r, calls, prompts } = await run({ slicePaths: ['src/', 'docs/café ✓ 😀.md'] }))
  check('a directory prefix and a non-ASCII path pass the crc, and reach the lenses as given', r.outcome === 'merged' && count2(calls, 'slices') === 1 && prompts['spec r1'].includes('"src/"') && prompts['spec r1'].includes('café ✓ 😀'))
  // Reviewers do different jobs, never different parts: however batch-slices cuts the change, each lens reads all of it.
  ;({ r, calls, prompts } = await run({ moreSlices: true }))
  check('several slices still start one reader per lens, each over every path and issue of the round', r.outcome === 'merged' && count2(calls, 'spec r1') === 1 && count2(calls, 'standards r1') === 1 && calls.filter((c) => /^(spec|standards) /.test(c)).length === 2
    && ['spec r1', 'standards r1'].every((l) => prompts[l].includes('the whole of it') && prompts[l].includes('paths ["f1","g/","h1"]') && /issues \[\{"n":1,[^\]]*\{"n":2,[^\]]*\{"n":3,/.test(prompts[l])))
  ;({ prompts } = await run({}, { base: 'origin/7-batch-z' }))
  check("a round on another batch's branch slices against it", cmdLine(prompts.slices) === 'batch-slices 1-batch-x --base origin/7-batch-z')
  ;({ r, calls, prompts } = await run({ findings: true, many: 20 }))
  check('a lens at its findings limit reads the whole branch again next round, against the base, in place of what came since', r.outcome === 'merged' && calls.includes('spec again r2') && calls.includes('standards again r2') && !calls.includes('spec r2') && prompts['spec again r2'].includes(`, the whole of it, against origin/main (git diff origin/main...${H(2)})`))
  ;({ r, calls } = await run({ findings: true, fixDies: true }))
  check('a fix step that keeps dying stops', r.outcome === 'escalated' && calls.filter((c) => /^fix r\d+$/.test(c)).length === 3)
  ;({ r, calls } = await run({ findings: true, jevDown: true }))
  check('with Jev down, no Jev step runs and findings still verify', !calls.some((c) => /^jev \d/.test(c)) && r.review.confirmed === 1)

  // Gate, owner paths and CI.
  // The gate is batch-gate --into, a command step; the gater only repairs a failure.
  {
    let gates
    ;({ r, calls, prompts, seen, gates } = await run({}))
    check('a gate that passes on its first ask starts no gater: one call, one run, at the reviewed head', r.outcome === 'merged' && count2(calls, 'gate') === 1 && !seen.some((x) => x.opts.agentType === 'batch:batch-gater') && JSON.stringify(gates.starts) === JSON.stringify([H(1)]) && cmdLine(prompts.gate) === `batch-gate --into 1-batch-x --at ${H(1)}` && relayed(prompts.gate))
    ;({ r, calls, prompts, seen, gates } = await run({ gateSeq: [{ failed: ['a'] }, { failed: ['b'] }] }))
    check('a failing gate is repaired, and the pushed head reviewed and gated, until it passes', r.outcome === 'merged' && count2(calls, 'gate') === 3 && count2(calls, 'gate repair') === 2 && JSON.stringify(gates.starts) === JSON.stringify([H(1), H(2), H(3)]) && r.reviewed_head === H(3) && r.gate.head === H(3))
    check('what a repair pushed is reviewed first: no confirm run before the review', calls.indexOf('slices r2') > calls.indexOf('gate repair') && calls.indexOf('gate', calls.indexOf('gate repair')) > calls.indexOf('slices r2'))
    const gr = seen.find((x) => x.label === 'gate repair')
    check('the gate repair is the gater, by the Repair section, told the head, the names and the log, in the Gate phase', gr.opts.agentType === 'batch:batch-gater' && gr.opts.phase === 'Gate' && /\nSection: Repair\./.test(gr.prompt) && gr.prompt.includes(`the gate failed at ${H(1)}, the reviewed head: a.`) && gr.prompt.includes(`Its log: /state/gate/1-batch-x/${H(1)}.log.`) && Object.keys(gr.opts.schema.properties).sort().join() === 'action,names,why')
    // A failed BATCH_PR_GATE ended the run before BATCH_GATE: the repair hears what failed, and nothing of the rest.
    ;({ r, calls, prompts } = await run({ gateSeq: [{ failed: ['BATCH_PR_GATE', 'pr-x'] }] }))
    check('a run BATCH_PR_GATE ended is repaired by its names, never told the rest passed', r.outcome === 'merged' && count2(calls, 'gate repair') === 1 && prompts['gate repair'].includes('the reviewed head: BATCH_PR_GATE, pr-x. Its log:') && !/pass/i.test(prompts['gate repair'].split('\nSection: Repair.')[1]))
    check("  and the runbook says there that BATCH_GATE didn't run", /When `BATCH_PR_GATE` is among them, `BATCH_GATE` didn't run/.test(section('Repair')) && /`BATCH_GATE` isn't started/.test(section('Gate')))
    ;({ r, calls, prompts, gates } = await run({ gateSeq: [{ failed: ['a'] }, {}], repairSeq: ['rerun'] }))
    check('a flake (rerun) is gated again with --again at the same head, with no review', r.outcome === 'merged' && !calls.includes('slices r2') && count2(calls, 'gate') === 2 && JSON.stringify(gates.starts) === JSON.stringify([H(1), `${H(1)} again`]) && cmdLine(prompts.gate) === `batch-gate --into 1-batch-x --at ${H(1)} --again` && r.reviewed_head === H(1))
    ;({ r, calls, seen, gates } = await run({ gateSeq: [{ failed: ['a'] }, { pending: 2 }], repairSeq: ['rerun'] }))
    const gl = seen.filter((x) => x.label === 'gate').map((x) => cmdLine(x.prompt))
    check('a rerun still pending is waited on without --again: --again once', r.outcome === 'merged' && gl.length === 4 && gl.filter((x) => / --again$/.test(x)).length === 1 && / --again$/.test(gl[1]) && gates.starts.length === 2)
    ;({ r, calls } = await run({ gateSeq: [{ failed: ['docker'] }], repairSeq: ['blocked'], repairWhy: 'no Docker on this computer' }))
    check('a failure nothing on the branch can fix (blocked) stops at once, a draft, with why', r.outcome === 'escalated' && r.draft && r.reasons[0] === 'gate: no Docker on this computer' && count2(calls, 'gate') === 1 && count2(calls, 'gate repair') === 1 && !calls.includes('slices r2') && !calls.includes('ci'))
    ;({ r, calls, gates } = await run({ gateSeq: [{ pending: 3 }] }))
    check('a pending gate is asked again on the same run until it finishes', r.outcome === 'merged' && count2(calls, 'gate') === 4 && gates.starts.length === 1)
    ;({ r, calls, gates } = await run({ gateSeq: [{ pending: 99 }] }))
    check('a gate still pending after eight asks stops, a draft: it had not finished', r.outcome === 'escalated' && r.draft && /^the gate had not finished: its run goes on, logging to \/state\/gate\/1-batch-x\/ab+/.test(r.reasons[0]) && count2(calls, 'gate') === 8 && gates.starts.length === 1 && !calls.includes('gate repair') && !calls.includes('ci'))
    ;({ r, calls } = await run({ deaths: { gate: 1 } }))
    check('a dead gate step is asked again, on the same run', r.outcome === 'merged' && count2(calls, 'gate') === 2)
    ;({ r, calls } = await run({ deaths: { gate: 8 } }))
    check('a gate step dead every ask stops', r.outcome === 'escalated' && r.draft && r.reasons[0] === 'the gate step died' && count2(calls, 'gate') === 8)
    ;({ r, calls, gates } = await run({ gateSeq: [{ failed: ['a'] }], gateForge: true }))
    check('a pass the relay made up (the crc as printed for the fail) is dead, asked again: the fail is repaired', r.outcome === 'merged' && count2(calls, 'gate') === 3 && count2(calls, 'gate repair') === 1 && gates.starts.length === 2)
    ;({ r, calls, gates } = await run({ gateBadCrc: true }))
    check('a crc a character off is dead, asked again, and the same run answers', r.outcome === 'merged' && count2(calls, 'gate') === 2 && gates.starts.length === 1)
    ;({ r, calls, gates } = await run({ gateSeq: [{ failed: ['a'] }], gateOther: true }))
    check("a pass at another head, its crc its own, is dead: asked again, the fail repaired", r.outcome === 'merged' && count2(calls, 'gate') === 3 && count2(calls, 'gate repair') === 1 && r.gate.head === r.reviewed_head)
    ;({ r, calls, prompts } = await run({ gateMoves: 1 }))
    check("a gate refused because the branch moved syncs to origin's tip, reviews it, and gates that head", r.outcome === 'merged' && calls.indexOf('sync r2') > calls.indexOf('gate') && calls.indexOf('slices r2') > calls.indexOf('sync r2') && count2(calls, 'gate') === 2 && cmdLine(prompts.gate) === `batch-gate --into 1-batch-x --at ${r.reviewed_head}` && r.reviewed_head === H(3) && !calls.includes('gate repair'))
    ;({ r, calls } = await run({ gateMoves: 99 }))
    check('a branch that keeps moving under the gate stops after three rounds', r.outcome === 'escalated' && r.draft && r.reasons[0] === 'gate: the branch moved still failed after 3 rounds of fixing' && count2(calls, 'gate') === 4 && !calls.includes('ci'))
    ;({ r, calls } = await run({ gateDirty: true }))
    check('any other refusal stops the round with its why, and syncs nothing', r.outcome === 'escalated' && r.draft && r.reasons[0] === 'gate: dirty: the worktree has changes: M f1 (the branch moved on, they say)' && count2(calls, 'gate') === 1 && !calls.some((c) => c.startsWith('sync')) && !calls.includes('gate repair'))
  }
  // batch-gate exits 0 with a fail, which the relay often gives as exit 1: taken as the fail it says, and nothing else is.
  {
    const ones = (n) => ({ relayExit: { gate: Array(n).fill(1) } })
    ;({ r, calls } = await run({ gateSeq: [{ failed: ['a'] }], ...ones(1) }))
    check('a gate fail relayed as exit 1 is repaired on the first ask', r.outcome === 'merged' && calls[calls.indexOf('gate') + 1] === 'gate repair' && count2(calls, 'gate repair') === 1 && count2(calls, 'gate') === 2)
    for (const [state, o] of [['pass', {}], ['pending', { gateSeq: [{ pending: 99 }] }], ['refused', { gateDirty: true }]]) {
      ;({ r, calls } = await run({ ...o, ...ones(8) }))
      check(`a gate's ${state} relayed as exit 1 is a dead step, every ask`, r.outcome === 'escalated' && r.draft && /^the gate step failed \(exit 1\): /.test(r.reasons[0]) && count2(calls, 'gate') === 8 && !calls.includes('gate repair') && !calls.includes('ci'))
    }
    for (const exit of [2, 3, 75]) {
      ;({ r, calls } = await run({ gateSeq: [{ failed: ['a'] }], relayExit: { gate: Array(8).fill(exit) } }))
      check(`a gate fail relayed as exit ${exit} is a dead step`, r.outcome === 'escalated' && count2(calls, 'gate') === 8 && !calls.includes('gate repair'))
    }
    ;({ r, calls } = await run({ gateSeq: [{ failed: ['a'] }], gateBadCrc: true, ...ones(1) }))
    check('a gate fail relayed as exit 1 with its crc a character off is dead: asked again, then repaired', r.outcome === 'merged' && calls[calls.indexOf('gate') + 1] === 'gate' && count2(calls, 'gate') === 3 && count2(calls, 'gate repair') === 1)
    const failAt = (head, over = {}) => J({ state: 'fail', head, failed: ['a'], why: '', log: '/l', crc: sumOf(Buffer.from(JSON.stringify({ state: 'fail', head, failed: ['a'] }))), ...over }, 1)
    for (const [why, gate] of [['of another head, its crc its own', failAt(OTHER)], ['with a key missing', failAt(H(1), { log: undefined })], ['cut short', { exit: 1, out: failAt(H(1)).out.slice(0, -1) }]]) {
      ;({ r, calls } = await run({ raw: { gate } }))
      check(`a gate fail relayed as exit 1 ${why} is a dead step`, r.outcome === 'escalated' && r.draft && count2(calls, 'gate') === 8 && !calls.includes('gate repair'))
    }
  }
  ;({ r, calls } = await run({ gateAlways: { failed: ['a'] } }))
  check('the same named gate failure stops after three rounds of repair, a draft, and starts no fourth repair', r.outcome === 'escalated' && r.draft && has(r, /gate: a still failed/) && count2(calls, 'gate') === 4 && count2(calls, 'gate repair') === 3 && calls.includes('pr') && !calls.includes('ci'))
  ;({ r, calls } = await run({ gateSeq: ['a', 'b', 'a', 'b', 'a', 'b', 'a', 'b'].map((x) => ({ failed: [x] })) }))
  check('two fixes undoing each other stop', r.outcome === 'escalated' && count2(calls, 'gate') === 7)
  ;({ r, calls } = await run({ gateSeq: ['a', 'b', 'c', 'd', 'e', 'f'].map((x) => ({ failed: [x] })) }))
  check('a new failure each round keeps going', r.outcome === 'merged' && count2(calls, 'gate') === 7)
  // A gate that names no check prints ["exit N"]: the repair's names count instead.
  ;({ r, calls } = await run({ gateSeq: Array(5).fill({ failed: ['exit 1'] }), repairNames: [['t1'], ['t2'], ['t3'], ['t4'], ['t5']] }))
  check('different failures the gate names by no check, each named by its repair, keep going', r.outcome === 'merged' && count2(calls, 'gate repair') === 5 && count2(calls, 'gate') === 6)
  ;({ r, calls, prompts } = await run({ gateAlways: { failed: ['exit 1'] }, repairNamesAlways: ['parse_test'] }))
  check('the same one, named alike by each repair, stops after three rounds', r.outcome === 'escalated' && r.reasons[0] === 'gate: parse_test still failed after 3 rounds of fixing' && count2(calls, 'gate repair') === 4 && count2(calls, 'gate') === 4)
  check('a repair is offered the names given before, and told the gate named no check', /\(it named no check\)/.test(prompts['gate repair']) && prompts['gate repair'].includes('reusing one of ["parse_test"] for a failure named before'))
  ;({ r, calls } = await run({ gateAlways: { failed: ['exit 1'] } }))
  check('unnamed by the gate and by its repairs too, it counts as its exit', r.outcome === 'escalated' && r.reasons[0] === 'gate: exit 1 still failed after 3 rounds of fixing' && count2(calls, 'gate repair') === 4)
  ;({ r, calls } = await run({ gateAlways: { failed: ['exit 1'] }, repairSeq: Array(9).fill('rerun'), repairNames: [['f1'], ['f2'], ['f3'], ['f4'], ['f5']] }))
  check('a flake rerun again and again stops after three reruns, however its repairs name it', r.outcome === 'escalated' && r.reasons[0] === 'gate: a rerun still failed after 3 rounds of fixing' && count2(calls, 'gate repair') === 4 && !calls.includes('slices r2'))
  ;({ r, calls } = await run({ gateSeq: [{ failed: ['a'] }], deaths: { 'gate repair': 1 } }))
  check('a gate repair that died is reviewed and gated again: the same head answers its recorded fail, repaired once more', r.outcome === 'merged' && count2(calls, 'gate repair') === 2 && count2(calls, 'gate') === 3)
  ;({ r, calls } = await run({ gateSeq: [{ failed: ['a'] }], findings: true, findIn: [2] }))
  check('a gate fix whose review finds something is fixed, reviewed and gated at the last head', r.outcome === 'merged' && count2(calls, 'gate') === 2 && r.gate.head === r.reviewed_head && r.reviewed_head === H(3))
  ;({ r, calls } = await run({ ownerFiles: ['tools/land'] }, { land: true }))
  check("the owner's paths (guardrails included) escalate, passed, as batch-land says", r.outcome === 'escalated' && has(r, /owner's paths/) && !r.draft && r.passed && calls.includes('passed') && calls.includes('land'))
  ;({ r, calls } = await run({ landAlways: 5 }))
  check("batch-land finding the owner's paths (next owner) escalates, passed, with no hold after the label, which would undo its ready", r.outcome === 'escalated' && has(r, /owner's paths: why 5/) && r.passed && !r.draft && !calls.includes('draft') && !calls.includes('landed check'))
  // How batch-land --passed left the PR reaches the verdict, whether a land stopped on the owner's paths or none ran.
  const reportOf = (p) => JSON.parse(b64(p.round)).report
  for (const [how, passedReady, words] of [['ready', true, 'it is ready, with auto-merge off, so merge it yourself'], ['a draft', false, 'it is a draft, so mark it ready to merge it']]) {
    ;({ r, calls, prompts } = await run({ landAlways: 5, passedReady }))
    check(`a PR that passed to the owner and was left ${how}: its verdict says so, and nothing holds it after`, r.passed && !calls.includes('draft') && calls.lastIndexOf('passed') > calls.lastIndexOf('land') && reportOf(prompts).passed_as === (passedReady ? 'ready' : 'draft') && commentOf(prompts.round).includes(`passed, and only the owner may merge it: ${words}\n`))
    ;({ r, prompts } = await run({ passedReady }, { land: false }))
    check(`  and with land off, a clean one left ${how}`, r.outcome === 'clean' && commentOf(prompts.round).includes(`clean at ${H(1)}: ${words}\n`))
  }
  for (const [what, passedBrackets] of [['cut short', ''], ['that says neither', ' (labeled batch-passed)']]) {
    ;({ r, calls, prompts } = await run({ landAlways: 5, passedBrackets }))
    check(`a label line ${what} doesn't say how it left the PR: no word that it passed, so it is held`, !r.passed && r.draft && reportOf(prompts).passed_as === null && has(r, /labeled as passed/) && count2(calls, 'draft') === 1 && /don't merge/.test(commentOf(prompts.round)))
  }
  for (const [why, o] of [['fails', { passedFails: true }], ['dies', { deaths: { passed: 2 } }]]) {
    ;({ r, calls, prompts } = await run({ landAlways: 5, ...o }))
    check(`one whose label step ${why} is held after it, and waits unchecked`, r.outcome === 'escalated' && !r.passed && r.draft && has(r, /labeled as passed/) && count2(calls, 'draft') === 1 && calls.indexOf('draft') > calls.lastIndexOf('passed') && /don't merge: something is wrong or unchecked/.test(commentOf(prompts.round)))
  }
  // With no land the label step may have marked the PR ready before it failed or died, so the hold runs after it too.
  const unlabeled = "the PR passed, but couldn't be labeled as passed: look at it before merging"
  for (const [why, o] of [['fails', { passedFails: true }], ['dies', { deaths: { passed: 2 } }], ['answers for another PR', { passedPr: 12 }]]) {
    ;({ r, calls, prompts } = await run(o, { land: false }))
    check(`with land off, one whose label step ${why} is held after it, once, at the reviewed head, and waits unchecked`, r.outcome === 'escalated' && !r.passed && r.draft && JSON.stringify(r.reasons) === JSON.stringify([unlabeled])
      && count2(calls, 'draft') === 1 && calls.indexOf('draft') > calls.lastIndexOf('passed') && prompts.draft.includes(`\nbatch-land --hold 9 ${H(1)}\n`) && /don't merge: something is wrong or unchecked/.test(commentOf(prompts.round)))
  }
  ;({ r, prompts } = await run({ passedFails: true, holdSays: 'MERGED' }, { land: false }))
  check('  a merge that hold finds counts as one, and no Land step is said to have spoken', r.outcome === 'merged' && r.reasons.length === 0 && r.cleanup === `the PR merged, but no Land step ran; before it merged: ${unlabeled}` && commentOf(prompts.round).includes(`merged, clean at ${H(1)}\n`))
  ;({ r, prompts } = await run({ passedFails: true, holdSays: 'MERGED other' }, { land: false }))
  check('  one at another head too, never clean', r.outcome === 'merged' && r.merged_unreviewed === OTHER && r.cleanup === `it merged at ${OTHER}, not the reviewed ${H(1)}, and no Land step ran: review what merged; before it merged: ${unlabeled}` && !/clean/.test(commentOf(prompts.round)))
  ;({ r } = await run({ passedFails: true, holdSays: 'MERGED' }, { base: '7-batch-2026-12-05-0' }))
  check('  what waited on the owner is said as it was before the merge, no reason to wait now', r.outcome === 'merged' && r.reasons.length === 0 && r.cleanup.startsWith(`the PR merged, but no Land step ran; before it merged: ${unlabeled}; stacked on 7-batch-2026-12-05-0, which isn't in origin/main: `))
  ;({ r, calls } = await run({ passedFails: true, holdSays: 'CLOSED' }, { land: false }))
  check('  one it finds closed adds nothing', r.outcome === 'escalated' && count2(calls, 'draft') === 1 && JSON.stringify(r.reasons) === JSON.stringify([unlabeled]))
  for (const [why, o] of [["finds open and can't hold", { draftFails: true }], ["can't read", { draftFails: 'unread' }], ['dies on, twice', { deaths: { draft: 2 } }]]) {
    ;({ r, calls } = await run({ passedFails: true, ...o }, { land: false }))
    check(`  one it ${why} says don't merge it, after the label's reason, and nothing of a land`, r.outcome === 'escalated' && r.draft && count2(calls, 'draft') === 2 && JSON.stringify(r.reasons) === JSON.stringify([unlabeled, "the PR couldn't be turned back into a draft with auto-merge off: don't merge it"]))
  }
  ;({ r, calls } = await run({ ownerCheck: { exit: 1, out: 'land: no' } }, { land: false }))
  check("with land off and the owner check failed, --passed is never tried, so nothing holds it", r.outcome === 'escalated' && !calls.includes('passed') && !calls.includes('draft'))
  {
    const off = []
    for (const [cause, [, next]] of Object.entries(LANDS)) {
      if (next === 'done') continue
      ;({ r, calls } = await run({ landAlways: cause }))
      const want = next === 'owner' ? 0 : 1
      if (count2(calls, 'draft') !== want || r.outcome !== 'escalated') off.push(`${cause}: ${count2(calls, 'draft')} holds, ${r.outcome}`)
    }
    check(`every land that didn't merge is held once after it, but one that passed to the owner (${off.join(', ') || 'ok'})`, !off.length)
  }
  ;({ r, calls } = await run({ ciSeq: ['fail'] }))
  check('failed CI is repaired, reviewed, gated and run again', r.outcome === 'merged' && calls.includes('ci repair') && calls.includes('slices r2') && calls.filter((c) => c === 'gate').length === 2 && calls.filter((c) => c === 'pr').length === 1)
  // batch-ci exits 0 with a fail, which the relay often gives as exit 1: taken as the fail it says, and nothing else is.
  {
    const ones = (n) => ({ relayExit: { ci: Array(n).fill(1) } })
    ;({ r, calls } = await run({ ciSeq: ['fail'], ...ones(1) }))
    check('failed CI relayed as exit 1 is repaired on the first ask', r.outcome === 'merged' && calls[calls.indexOf('ci') + 1] === 'ci repair' && count2(calls, 'ci repair') === 1 && count2(calls, 'ci') === 2)
    for (const state of ['pass', 'pending', 'conflict', 'no-checks', 'unreadable']) {
      ;({ r, calls } = await run(state === 'unreadable' ? { raw: { ci: J({ state, failed: [], head: '' }, 1) } } : { ciAlways: state, ...ones(12) }))
      check(`CI's ${state} relayed as exit 1 is a dead step, every ask`, r.outcome === 'escalated' && r.draft && /^the CI step failed \(exit 1\): /.test(r.reasons[0]) && count2(calls, 'ci') === 12 && count2(calls, 'merge main') === 1 && !calls.includes('ci repair') && !calls.includes('land'))
    }
    for (const exit of [2, 3, 75]) {
      ;({ r, calls } = await run({ ciAlways: 'fail', relayExit: { ci: Array(12).fill(exit) } }))
      check(`failed CI relayed as exit ${exit} is a dead step`, r.outcome === 'escalated' && count2(calls, 'ci') === 12 && !calls.includes('ci repair'))
    }
    const failAt = (head) => J({ state: 'fail', failed: ['rust'], head }, 1)
    for (const [why, ci] of [['at a head that is no full sha', failAt('abc1234')], ['with no head', failAt(undefined)], ['cut short', { exit: 1, out: failAt(H(1)).out.slice(0, -1) }]]) {
      ;({ r, calls } = await run({ raw: { ci } }))
      check(`failed CI relayed as exit 1 ${why} is a dead step`, r.outcome === 'escalated' && r.draft && count2(calls, 'ci') === 12 && !calls.includes('ci repair'))
    }
  }
  ;({ r, calls } = await run({ ciSeq: ['fail'], repairSeq: ['rerun'] }))
  check('a rerun needs no review or gate', r.outcome === 'merged' && !calls.includes('slices r2') && calls.filter((c) => c === 'gate').length === 1 && calls.filter((c) => c === 'ci').length === 2)
  ;({ r } = await run({ ciSeq: ['fail'], repairSeq: ['blocked'] }))
  check('a CI failure no change can fix stops, a draft', r.outcome === 'escalated' && r.draft && has(r, /CI: because/))
  ;({ r, calls } = await run({ ciAlways: 'fail' }))
  check('the same CI failure stops after three rounds', r.outcome === 'escalated' && r.draft && has(r, /CI: rust still failed/) && calls.filter((c) => c === 'ci repair').length === 3 && !calls.includes('land') && !calls.includes('passed'))
  ;({ r } = await run({ ciAlways: 'pending' }))
  check('CI that never finishes stops, a draft', r.outcome === 'escalated' && r.draft && has(r, /had not finished/))
  ;({ r, calls } = await run({ ciSeq: [{ state: 'pass', head: OTHER }] }))
  check("a PR whose head isn't the reviewed one is reviewed again", r.outcome === 'merged' && calls.includes('slices r2'))
  check('after its worktree is synced to that head', calls.indexOf('sync r2') > calls.indexOf('ci') && calls.indexOf('sync r2') < calls.indexOf('slices r2') && r.reviewed_head === H(2))
  ;({ r, calls } = await run({ ciSeq: ['no-checks'] }))
  check('CI that only skipped (no-checks) stops at once, a draft, saying so', r.outcome === 'escalated' && r.draft && count2(calls, 'ci') === 1 && /^CI: no check passed on PR #9, each one skipped or neutral/.test(r.reasons[0]) && !calls.includes('land'))
  ;({ r, calls } = await run({ ciSeq: [{ state: 'no-checks', head: OTHER }] }))
  check('at another head, it is a moved head first', calls.includes('sync r2') && count2(calls, 'ci') === 2 && r.outcome === 'merged')

  // Re-review reads what it reports: after origin's head moved (a held land's head-moved, CI at another head), the
  // worktree is fast-forwarded to it, and the round reads exactly the sha that sync returned.
  ;({ r, calls, prompts } = await run({ landSeq: [4, 0] }))
  check('a moved head is synced before the next review', calls.indexOf('sync r2') > calls.indexOf('land') && calls.indexOf('sync r2') < calls.indexOf('slices r2') && count2(calls, 'sync r2') === 1)
  check('the slicer is given the synced sha as --at, after --since the reviewed head, and its head is the reviewed one', cmdLine(prompts['slices r2']) === `batch-slices 1-batch-x --base origin/main --since ${H(1)} --at ${H(2)}` && r.reviewed_head === H(2))
  check('every reader of that round reads the synced sha', ['spec r2', 'standards r2'].every((l) => prompts[l].includes(`at ${H(2)}, the whole of it, since ${H(1)} (git diff ${H(1)}..${H(2)})`) && prompts[l].includes(`git show ${H(2)}:<path>`)))
  check('and lands at it', prompts.land.includes(`\nbatch-land 9 '${H(2)}'\n`))
  ;({ r, calls, prompts } = await run({ landSeq: [4, 0], findings: true, findIn: [2] }))
  check("a moved head's refuter reads the synced sha too", calls.indexOf('refute r2') > calls.indexOf('sync r2') && prompts['refute r2'].includes(`on 1-batch-x at ${H(2)}`) && prompts['refute r2'].includes(`git show ${H(2)}:<path>`) && r.outcome === 'merged' && r.reviewed_head === H(3))
  ;({ r, calls } = await run({ findings: true }))
  check('a review after a fix of its own syncs nothing', calls.includes('slices r2') && !calls.some((c) => c.startsWith('sync')))
  ;({ r, calls } = await run({ landSeq: [4, 0], staleSlice: true }))
  check("a slicer whose head isn't the synced sha is a dead step: asked again, then the round stops", r.outcome === 'escalated' && r.draft && count2(calls, 'slices r2') === 2 && has(r, /review round 2 could not slice the diff/) && count2(calls, 'land') === 1 && !calls.includes('spec r2'))
  ;({ r, calls } = await run({ landSeq: [4, 0], syncRefused: true }))
  check("a sync that isn't a fast-forward stops the round with its reason, before any review", r.outcome === 'escalated' && r.draft && has(r, /^review round 2 could not bring 1-batch-x to origin's tip, which moved: 1-batch-x isn't behind origin\/1-batch-x: it diverged/) && !calls.includes('slices r2') && count2(calls, 'draft') === 1)
  ;({ r, calls } = await run({ landSeq: [4, 0], deaths: { 'sync r2': 2 } }))
  check('a sync step dead twice stops it too', has(r, /the sync step died/) && !calls.includes('slices r2'))
  ;({ r, calls } = await run({ landSeq: [4, 0], raw: { 'sync r2': J({ ok: true, head: 'HEAD', why: '' }) } }))
  check('a sync ok at no full sha is a dead step', count2(calls, 'sync r2') === 2 && has(r, /the sync step died/))

  // A PR left marked batch-landing (a land that never finished) is held before the run claims anything. It may have
  // passed in the round that left it, so its passed label stays.
  ;({ r, calls, prompts } = await run({ landing: [42, 43] }))
  check('each PR left marked batch-landing is held, after the settings and before the claim', calls.indexOf('hold 42') > calls.indexOf('settings') && calls.indexOf('hold 43') < calls.indexOf('batch id') && /\nbatch-land --hold 42 --keep-passed$/m.test(prompts['hold 42']) && r.outcome === 'merged')
  ;({ r, calls } = await run({ landing: [42], deaths: { 'hold 42': 2 } }))
  check("one that can't be held is logged, and the run goes on", count2(calls, 'hold 42') === 2 && r.outcome === 'merged')
  ;({ r, calls, logs } = await run({ landingUnread: true }))
  check("a listing that failed holds nothing, logged with the hold to run by hand, and the run goes on", !calls.some((c) => /^hold /.test(c)) && r.outcome === 'merged' && logs.some((x) => /couldn't be listed: .*batch-land --hold <pr> --keep-passed/.test(x)))
  ;({ r, calls, logs } = await run({ landing: [42], markedSays: 'MERGED' }))
  check('one found merged has nothing to hold, logged so, asked once', count2(calls, 'hold 42') === 1 && logs.some((x) => /#42 was left .*: MERGED, nothing to hold/.test(x)) && r.outcome === 'merged')
  ;({ r, calls, logs } = await run({ landing: [42], markedSays: 'unheld' }))
  check("one found open that can't be held is asked once more, then logged as unheld", count2(calls, 'hold 42') === 2 && logs.some((x) => /#42 is left .*couldn't be held/.test(x)) && r.outcome === 'merged')
  // The start's parts must agree with the settings: Jev asked only when on, the PRs listed as numbers.
  for (const [why, over] of [['Jev on, not asked', { jev: true, jev_ok: null }], ['Jev down for no reason', { jev_ok: false, jev_why: '' }], ['Jev off, yet asked', { jev: false, jev_ok: true }], ['PRs that are no numbers', { landing: ['x'] }], ['no landing part', { landing: undefined }],
    ['a preflight set, not run', { preflight: 'check-it' }], ['a preflight run, none set', { preflight_ok: { ok: true, why: '' } }], ['a preflight with no word', { preflight: 'check-it', preflight_ok: { ok: 'yes' } }]]) {
    ;({ r, calls } = await run({ settings: over }))
    check(`a start with ${why} is a dead step, tried again, and the round fails before its claim`, r.outcome === 'failed' && r.step === 'settings' && count2(calls, 'settings') === 2 && !calls.includes('batch id'))
  }

  // The project's preflight (BATCH_PREFLIGHT): a failure stops the run before its claim, naming why.
  ;({ r, calls } = await run({ preflight: { ok: false, why: 'exit 1: the other system is running' } }))
  check('a preflight that failed stops the run before its claim, saying why', r.outcome === 'failed' && r.step === 'settings' && r.reasons[0] === "the project's preflight (BATCH_PREFLIGHT) failed: exit 1: the other system is running" && !calls.includes('batch id'))
  ;({ r } = await run({ preflight: { ok: true, why: '' } }))
  check('one that passed lets it run', r.outcome === 'merged')

  // Up to date with main before each gate, and when the PR conflicts.
  const count = (l) => calls.filter((c) => c === l).length
  ;({ r, calls } = await run({}))
  check('main is merged in before the gate', calls.indexOf('merge main') >= 0 && calls.indexOf('merge main') < calls.indexOf('gate') && count('merge main') === 1)
  check("a branch that has main's tip isn't reviewed again", !calls.includes('slices r2'))
  ;({ r, calls } = await run({ mainSeq: ['moved'] }))
  check('a merge of main is reviewed, then gated once', r.outcome === 'merged' && calls.indexOf('slices r2') < calls.indexOf('gate') && calls.includes('slices r2') && count('gate') === 1 && r.reviewed_head === H(2))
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
  check('the PR opens as a draft and lands once CI passes, at the reviewed head', /as a draft/.test(prompts.pr) && calls.indexOf('land') > calls.indexOf('ci') && prompts.land.includes(`\nbatch-land 9 '${H(1)}'\n`))
  check('every step runs GitHub through the shim', /Run GitHub's CLI as batch-gh/.test(prompts.pr) && /Run GitHub's CLI as batch-gh/.test(prompts['triage #1']))
  check("a merged batch looks at its issues' parents", /batch-parents 1 2 /.test(prompts.parents) && r.parents.closed[0] === 100)
  ;({ r, calls } = await run({}, { land: false }))
  check('an unmerged one leaves the parents', !calls.includes('parents') && calls.includes('passed') && !r.draft)
  ;({ r, calls } = await run({ passedFails: true }, { land: false }))
  check("a PR that can't be labeled as passed waits, unchecked", r.outcome === 'escalated' && has(r, /labeled as passed/) && r.draft && !calls.includes('land'))
  ;({ r, calls, prompts } = await run({ landAlways: 11 }))
  check('merged at a head that was not reviewed is merged, said loudly in the report', r.outcome === 'merged' && /merged at a head that wasn't reviewed/.test(r.cleanup) && /why 11/.test(r.cleanup) && /wasn't reviewed/.test(commentOf(prompts.round)) && !calls.includes('land repair') && !calls.includes('landed check') && calls.includes('parents'))
  check("its verdict never says clean: it names the head that merged", !/clean/.test(commentOf(prompts.round)) && commentOf(prompts.round).includes(`**Batch 2026-12-05-1:** merged, but at ${OTHER}, not the reviewed ${H(1)}: review what merged`) && r.merged_unreviewed === OTHER)
  check('and the round record carries the warning', JSON.parse(b64(prompts.round)).reasons.some((x) => /merged at a head that wasn't reviewed/.test(x)))
  ;({ r, prompts } = await run({}))
  check('a clean merge says clean, at the reviewed head', commentOf(prompts.round).includes(`**Batch 2026-12-05-1:** merged, clean at ${H(1)}`) && r.merged_unreviewed === null && JSON.parse(b64(prompts.round)).reasons.length === 0)
  // The PR is the runner's to open (its own pr create, which the project's hooks see); its Closes lines are batch-pr
  // closes', and batch-pr check reads back from GitHub that it is a draft from the branch to main closing exactly the
  // merged issues.
  ;({ r, calls, prompts } = await run({}))
  check('the PR step is told the Closes lines batch-pr closes prints, and the PR is checked after it', /Its Closes lines are what `batch-pr closes 1 2 3` prints, exactly: no other issue\./.test(prompts.pr) && calls.indexOf('pr check') === calls.indexOf('pr') + 1 && /\nbatch-pr check 9 --head 1-batch-x --closes 1 2 3$/.test(prompts['pr check']) && r.outcome === 'merged')
  ;({ r, calls, prompts } = await run({ prCheckSeq: [{ ok: false, extra: ['#7'], why: "it closes #7, which the batch didn't merge" }] }))
  check('a PR closing an issue the batch did not merge gets one more PR step, to edit its body, and checked again goes on', count2(calls, 'pr') === 2 && count2(calls, 'pr check') === 2 && /PR #9 is open, but it closes #7, which the batch didn't merge\. Edit it with batch-gh pr edit 9 \(--body-file - for its body, --title for its title\)/.test(prompts.pr) && r.outcome === 'merged')
  const wrong = { ok: false, extra: ['#7'], why: "it closes #7, which the batch didn't merge" }
  ;({ r, calls } = await run({ prCheckSeq: [wrong, wrong] }))
  check('one still wrong stops before CI: a draft, never landed, the why in the reasons', r.outcome === 'escalated' && r.draft && has(r, /the PR isn't the one the batch asked for: it closes #7/) && !calls.includes('ci') && !calls.includes('land') && count2(calls, 'pr') === 2)
  const ready = { ok: false, draft: false, why: "it isn't a draft" }
  ;({ r, calls } = await run({ prCheckSeq: [ready] }))
  check('a PR that opened ready is held at once, checked again, and goes on as a draft', count2(calls, 'pr hold') === 1 && calls.indexOf('pr hold') > calls.indexOf('pr check') && count2(calls, 'pr check') === 2 && r.outcome === 'merged' && count2(calls, 'pr') === 1)
  ;({ r, calls } = await run({ prCheckSeq: [ready, ready] }))
  check('one the hold leaves ready stops before CI, named', r.outcome === 'escalated' && has(r, /isn't the one the batch asked for: it isn't a draft/) && !calls.includes('ci') && !calls.includes('land'))
  ;({ r, calls, prompts } = await run({ prCheckSeq: [{ ok: false, draft: false, head: '2-batch-y', why: 'its branch is 2-batch-y, not 1-batch-x' }] }))
  check("a PR from another branch isn't the batch's: never held, edited, landed or commented on, the round stopped on it", count2(calls, 'pr') === 1 && !calls.includes('pr hold') && !calls.includes('draft') && !calls.includes('land') && !calls.includes('pr repair') && has(r, /returned #9, which isn't the batch's: its branch is 2-batch-y/) && JSON.parse(b64(prompts.round)).pr !== 9)
  ;({ r, calls } = await run({ findings: true, sticky: true, prCheckSeq: [wrong, wrong] }))
  check('a PR opened after the round stopped, still wrong, adds its why to the reasons', r.outcome === 'escalated' && has(r, /the PR isn't the one the batch asked for: it closes #7/) && count2(calls, 'pr') === 2 && !calls.includes('land'))
  ;({ r, calls } = await run({ prCheckSeq: [{ ok: true, why: '', closes: [1] }] }))
  check("a relay's ok that doesn't fit what it stands for isn't taken: asked again", count2(calls, 'pr check') === 2 && r.outcome === 'merged')
  // The project's title template (BATCH_PR_TITLE): the PR step is told it exactly, and the check verifies it.
  ;({ r, calls, prompts } = await run({ prTitle: 'Batch {batch}: GH {issues}' }))
  check('a title template is filled in, given to the PR step exactly, and checked', /its title exactly "Batch 2026-12-05-1: GH #1, #2, #3"/.test(prompts.pr) && /\nbatch-pr check 9 --head 1-batch-x --title 'Batch 2026-12-05-1: GH #1, #2, #3' --closes 1 2 3$/.test(prompts['pr check']) && r.outcome === 'merged')
  ;({ r, calls, prompts } = await run({ prTitle: 'Batch {batch}: GH {issues}', prCheckSeq: [{ ok: false, title: false, why: 'its title is "x", not "y"' }] }))
  check('a wrong title gets the one edit step, then goes on', count2(calls, 'pr') === 2 && /and its title is exactly "Batch 2026-12-05-1: GH #1, #2, #3"/.test(prompts.pr) && r.outcome === 'merged')
  ;({ r, calls } = await run({ prTitle: 'Batch {batch}: GH {issues}', prCheckSeq: [{ title: null }] }))
  check("a check that didn't read the title it was given isn't taken: asked again", count2(calls, 'pr check') === 2 && r.outcome === 'merged')
  ;({ r, prompts } = await run({}))
  check('with no template, the PR step writes one sentence and no title is checked', /its title one imperative sentence/.test(prompts.pr) && !/--title/.test(prompts['pr check']))
  ;({ r, calls } = await run({ deaths: { 'pr check': 2 } }))
  check("a check that dies twice leaves it unchecked: a draft, no land", r.outcome === 'escalated' && has(r, /closing issues couldn't be checked/) && !calls.includes('land'))
  // The verdict comment is batch-panel round's: the payload carries the facts, capped, and the comment's fate.
  ;({ r, calls, prompts } = await run({ findings: true, landAlways: 9 }))
  {
    const rep = JSON.parse(b64(prompts.round)).report
    check('a round with a PR sends its report: reviewed head, nothing merged unreviewed, a draft', rep && rep.reviewed_head === r.reviewed_head && rep.merged_unreviewed === null && rep.draft === true && Array.isArray(rep.jev_dropped) && rep.more && /don't merge: something is wrong or unchecked/.test(commentOf(prompts.round)))
  }
  ;({ r, prompts } = await run({ commentFails: true }))
  check("a comment GitHub refused: recorded, not commented, and next says to give the verdict", r.recorded && !r.commented && /^The verdict didn't reach PR #9 as a comment \(GitHub refused: HTTP 502\): tell the owner/.test(r.next))
  ;({ r, calls } = await run({ roundBatch: '2026-12-05-9' }))
  check('a round answer for another batch is a dead step, twice: unrecorded, and next says so', count2(calls, 'round') === 2 && !r.recorded && /the round step died/.test(r.next))
  ;({ r, calls, prompts, logs } = await run({ findings: true, jevKeep: 'no', deaths: { round: 2 } }))
  {
    const last = JSON.parse(b64(prompts.round)).report
    check('a round step dead twice with findings is sent once more without them, their count kept', count2(calls, 'round') === 3 && r.recorded && last.jev_dropped.length === 0 && last.disputed.length === 0 && last.more.jev_dropped + last.more.disputed > 0 && logs.some((x) => /without the findings/.test(x)))
  }
  ;({ r, calls } = await run({ deaths: { round: 2 } }))
  check('one with no findings to drop is not sent a third time', count2(calls, 'round') === 2 && !r.recorded)
  ;({ r, prompts } = await run({ findings: true, many: 20, long: true, jevKeep: 'no' }))
  {
    const rep = JSON.parse(b64(prompts.round)).report, cmd = prompts.round.split('\n').pop()
    const cut = rep.jev_dropped.every((f) => f.file.length <= 160 && f.finding.length <= 160)
    check(`the findings a round sends are capped: five, file and text cut, the rest counted, the command retypable (${cmd.length} characters, budget 9000)`,
      r.review.jev_dropped > 5 && rep.jev_dropped.length === 5 && cut && rep.more.jev_dropped === r.review.jev_dropped - 5 && cmd.length < 9000)
  }
  ;({ r, calls, prompts } = await run({ noPr: true }))
  check('no PR fails the run, and comments nothing', r.outcome === 'failed' && has(r, /did not open/) && !r.commented && !/"report"/.test(b64(prompts.round)))
  // No word from batch-land, or none on whether it merged: the PR is held, and the hold's JSON is GitHub's word on it,
  // read after the hold: its state, head and base. No other step reads it.
  ;({ r, calls, prompts } = await run({ landAlways: { exit: 3, out: 'it timed out, I think' }, holdSays: 'MERGED' }))
  check('a Land answer with no JSON is a dead step: held, and the hold, finding it merged at the reviewed head, a merge, named', r.outcome === 'merged' && r.reasons.length === 0 && r.cleanup === 'the PR merged, but the Land step said the step died' && calls.includes('parents') && count2(calls, 'draft') === 1 && calls.indexOf('draft') > calls.indexOf('land') && !calls.includes('landed check'))
  check('the hold names the reviewed head, and its JSON is read', prompts.draft.includes(`\nbatch-land --hold 9 ${H(1)}\n`) && /the last line it printed/.test(prompts.draft) && /\nIt lands and merges nothing: /.test(prompts.draft))
  check('a merge at the reviewed head is reported clean, the dead step in the reasons', commentOf(prompts.round).includes(`merged, clean at ${H(1)}`) && /the Land step said the step died/.test(commentOf(prompts.round)))
  ;({ r, prompts } = await run({ deaths: { land: 1 }, holdSays: 'MERGED' }))
  check('so is a Land step that died after the merge', r.outcome === 'merged')
  ;({ r, calls, prompts } = await run({ deaths: { land: 1 }, holdSays: 'MERGED other' }))
  check('a dead Land step whose PR merged at another head is merged-unreviewed, never clean', r.outcome === 'merged' && r.merged_unreviewed === OTHER && /it merged at f{40}, not the reviewed/.test(r.cleanup) && !/clean/.test(commentOf(prompts.round)) && commentOf(prompts.round).includes(`merged, but at ${OTHER}`) && calls.includes('parents'))
  check('and the round record carries it', JSON.parse(b64(prompts.round)).reasons.some((x) => /not the reviewed/.test(x)))
  ;({ r } = await run({ deaths: { land: 1 }, holdSays: 'MERGED release' }))
  check('one merged into another base says so', r.outcome === 'merged' && /it merged into release, not main/.test(r.cleanup))
  ;({ r, calls } = await run({ deaths: { land: 1 } }))
  check('a dead Land step, the hold having found it open and held it, did not land', r.outcome === 'escalated' && r.draft && JSON.stringify(r.reasons) === '["it did not land: the step died"]' && count2(calls, 'draft') === 1)
  ;({ r, calls } = await run({ deaths: { land: 1 }, draftFails: true }))
  check("one the hold found open but couldn't hold is asked once more, then did not land, unheld", r.outcome === 'escalated' && JSON.stringify(r.reasons) === JSON.stringify(["the PR couldn't be turned back into a draft with auto-merge off: don't merge it", 'it did not land: the step died']) && count2(calls, 'draft') === 2)
  ;({ r, calls } = await run({ deaths: { land: 1 }, draftFails: 'unread' }))
  check('with GitHub unread by the hold too, it is unknown, and not held', r.outcome === 'escalated' && JSON.stringify(r.reasons) === JSON.stringify(["the PR couldn't be turned back into a draft with auto-merge off: don't merge it", 'whether the PR merged is unknown (the step died): look at it before merging']) && count2(calls, 'draft') === 2)
  const holdLine = (v) => ({ exit: 0, out: JSON.stringify({ pr: 9, held: false, state: 'MERGED', head: H(1), base: 'main', reviewed: H(1), ...v }) })
  for (const [why, answer] of [['for another PR', holdLine({ pr: 12 })], ['for no sha given', holdLine({ reviewed: null })], ['merged, relayed with exit 1', { ...holdLine({}), exit: 1 }],
    ['held, yet merged', holdLine({ held: true })], ['merged at a head that is no sha', holdLine({ head: 'abc' })], ['unread, yet exit 0', holdLine({ state: null, head: null })],
    ['as words, not its JSON', { exit: 0, out: 'The state is MERGED' }]]) {
    ;({ r, calls } = await run({ deaths: { land: 1 }, holdAnswer: answer }))
    check(`a hold answer ${why} is no word, twice: unknown, unheld, never a merge`, r.outcome === 'escalated' && JSON.stringify(r.reasons) === JSON.stringify(["the PR couldn't be turned back into a draft with auto-merge off: don't merge it", 'whether the PR merged is unknown (the step died): look at it before merging']) && count2(calls, 'draft') === 2 && !calls.includes('parents'))
  }
  ;({ r } = await run({ landAlways: 9 }))
  check('exit 9 with the PR still open is no merge', r.outcome === 'escalated' && has(r, /did not land/))
  ;({ r, calls } = await run({ landAlways: L('unheld', { merged: null }) }))
  check("a land that couldn't say whether it merged (merged null) is held: open, it did not land", r.outcome === 'escalated' && r.reasons[0] === 'it did not land: exit 10, why 10' && count2(calls, 'draft') === 1 && calls.indexOf('draft') > calls.indexOf('land'))
  ;({ r, calls } = await run({ landAlways: L('unheld', { merged: null }), draftFails: 'unread' }))
  check("and, neither held nor GitHub readable, it is unknown and unheld", JSON.stringify(r.reasons) === JSON.stringify(["the PR couldn't be turned back into a draft with auto-merge off: don't merge it", 'whether the PR merged is unknown (exit 10, why 10): look at it before merging']) && count2(calls, 'draft') === 2)
  ;({ r, calls } = await run({ landAlways: L('unheld', { merged: null }), holdSays: 'MERGED' }))
  check('and, merged meanwhile at the reviewed head, it is a merge', r.outcome === 'merged' && count2(calls, 'draft') === 1)
  ;({ r, calls } = await run({ landSeq: [L('pending', { merged: null, reason: 'unread' })] }))
  check('merged null stops even where next says retry', r.reasons[0] === 'it did not land: exit 3, unread' && count2(calls, 'land') === 1 && count2(calls, 'draft') === 1)
  ;({ r, calls } = await run({ landSeq: [L('merged', { merged: false })] }))
  check('done with merged false is no answer: a dead step, held, the hold saying open', r.outcome === 'escalated' && r.reasons[0] === 'it did not land: the step died' && count2(calls, 'draft') === 1)
  ;({ r, calls } = await run({ landSeq: [L('pending', { next: 'onward' })] }))
  check('a next outside the list is no answer either', r.reasons[0] === 'it did not land: the step died' && count2(calls, 'draft') === 1)
  // batch-land's verdict echoes the PR and sha it was given: one for another PR, or another sha, is no answer.
  ;({ r, calls } = await run({ landSeq: [L('merged', { pr: 12 })] }))
  check('a merge verdict for another PR (a mistyped number) is a dead step: held, and no merge', r.outcome === 'escalated' && r.reasons[0] === 'it did not land: the step died' && !calls.includes('parents') && calls.indexOf('draft') > calls.indexOf('land'))
  ;({ r, calls } = await run({ landSeq: [L('merged', { reviewed: OTHER })] }))
  check('so is one at a sha that is not the reviewed head', r.outcome === 'escalated' && r.reasons[0] === 'it did not land: the step died' && !calls.includes('parents'))
  ;({ r, calls } = await run({ landSeq: [L('closed', { pr: null })] }))
  check('and one that names no PR', r.reasons[0] === 'it did not land: the step died' && count2(calls, 'draft') === 1)
  // The stops that need the owner say what for.
  ;({ r } = await run({ landAlways: 'blocked' }))
  check('blocked stops, telling the owner what GitHub needs', r.outcome === 'escalated' && r.draft && /^it did not land: exit 9, why 9; GitHub blocks its merge for something the batch can't give: an approving review, resolved conversations, signed commits or a required check/.test(r.reasons[0]))
  ;({ r } = await run({ landAlways: 'wrong-base' }))
  check('a wrong base stops, saying to retarget it', /retarget it to main/.test(r.reasons[0]))
  ;({ r } = await run({ landAlways: 'no-checks' }))
  check('no check passed stops, saying CI may skip drafts', /no check passed on it, each one skipped or neutral/.test(r.reasons[0]))
  ;({ r, calls } = await run({ landAlways: 'merge-refused' }))
  check('a refused merge stops with its reason', /GitHub refused the merge/.test(r.reasons[0]) && count2(calls, 'land') === 1)
  // The final hold, after a stop, that finds the PR merged after all counts the merge.
  ;({ r, calls, prompts } = await run({ landAlways: 10, holdSays: 'MERGED other' }))
  check('a hold after a stop that finds it merged at another head: merged-unreviewed, the stop named', r.outcome === 'merged' && r.merged_unreviewed === OTHER && r.reasons.length === 0 && /before it merged: it did not land: exit 10, why 10/.test(r.cleanup) && calls.includes('parents') && !/clean/.test(commentOf(prompts.round)) && commentOf(prompts.round).includes(`merged, but at ${OTHER}`))
  ;({ r, calls } = await run({ landAlways: 9, holdSays: 'CLOSED' }))
  check('one that finds it closed has nothing to hold, and asks nothing more', r.outcome === 'escalated' && r.reasons.length === 1 && count2(calls, 'draft') === 1)
  ;({ r, calls } = await run({ landAlways: 9, draftFails: true }))
  check("one that finds it open and can't hold it, twice, says don't merge it after the stop", r.outcome === 'escalated' && JSON.stringify(r.reasons) === JSON.stringify(['it did not land: exit 9, why 9', "the PR couldn't be turned back into a draft with auto-merge off: don't merge it"]) && count2(calls, 'draft') === 2)
  // --passed's line is about the PR asked of.
  ;({ r } = await run({ passedPr: 12 }, { land: false }))
  check('a passed label reported for another PR is no label', r.outcome === 'escalated' && !r.passed && has(r, /labeled as passed/))
  ;({ r, calls } = await run({ landSeq: [6, 0], mainSeq: ['same', 'moved'] }))
  check('a conflict with main (next merge-main) merges main in, then reviews, gates and lands, with no repair', r.outcome === 'merged' && !calls.includes('land repair') && calls.indexOf('merge main', calls.indexOf('land')) > 0 && calls.includes('slices r2') && count2(calls, 'gate') === 2 && count2(calls, 'land') === 2)
  ;({ r, calls } = await run({ landSeq: [7, 0] }))
  check('behind main, with nothing new to merge, waits on CI and lands again, with no review or gate', r.outcome === 'merged' && !calls.includes('land repair') && !calls.includes('slices r2') && count2(calls, 'merge main') === 2 && count2(calls, 'gate') === 1 && count2(calls, 'ci') === 2 && count2(calls, 'land') === 2)
  ;({ r, calls } = await run({ landSeq: [6], mainSeq: ['same', 'blocked'] }))
  check("a main that can't be merged in after a land stops with both reasons, held", r.outcome === 'escalated' && r.reasons[0] === 'it did not land: exit 6, why 6; main could not be merged in: too tangled' && count2(calls, 'draft') === 1)
  ;({ r, calls } = await run({ landSeq: [4, 0] }))
  check('a moved head (next review) is reviewed again and lands, with no repair', r.outcome === 'merged' && !calls.includes('land repair') && calls.includes('slices r2') && count2(calls, 'land') === 2)
  check('the PR it already opened is the one it lands: no second PR step after a moved head', count2(calls, 'pr') === 1)
  ;({ r, calls, prompts } = await run({ landSeq: [8, 0] }))
  check('a failed check (next fix) is repaired, reviewed, gated and landed', r.outcome === 'merged' && calls.includes('land repair') && calls.indexOf('slices r2') > calls.indexOf('land repair') && count2(calls, 'gate') === 2 && count2(calls, 'land') === 2)
  check('nor after a land repair', count2(calls, 'pr') === 1)
  check('its repair is told the cause and the exit', /\(check-failed, exit 8: why 8\)/.test(prompts['land repair']))
  ;({ r, calls } = await run({ landSeq: [3, 0] }))
  check('a land not merged yet is tried again, with nothing to repair', r.outcome === 'merged' && !calls.includes('land repair') && calls.filter((c) => c === 'gate').length === 1)
  check('nor after a land tried again', count2(calls, 'pr') === 1)
  ;({ r, calls } = await run({ landAlways: 8 }))
  check('a merge refused alike stops after three rounds, back to a draft', r.outcome === 'escalated' && r.draft && calls.filter((c) => c === 'land repair').length === 3 && calls.includes('draft'))
  // A PR that doesn't open: the project (its own hooks) or GitHub refused it. Repaired, reviewed and gated, then opened.
  ;({ r, calls, prompts } = await run({ prSeq: ['refused'] }))
  check('a refused PR is repaired, reviewed, gated and opened', r.outcome === 'merged' && count2(calls, 'pr') === 2 && count2(calls, 'pr repair') === 1 && count2(calls, 'gate') === 2 && calls.includes('slices r2') && calls.indexOf('slices r2') > calls.indexOf('pr repair'))
  check('the next PR prompt carries the refusal and what was done since', /The last try was refused: check_x fails at f1:2\nSince then: because/.test(prompts.pr))
  check('CI is asked for only after the PR opened', calls.indexOf('ci') > calls.lastIndexOf('pr') && r.pr === 9)
  check('  that round goes on, so its repair is not told it has stopped', !/already stopped/.test(prompts['pr repair']))
  check('the repair is told what refused it', /the PR did not open: check_x fails at f1:2\. Fix what refused it\./.test(prompts['pr repair']) && /Section: Repair\./.test(prompts['pr repair']))
  ;({ r, calls } = await run({ prSeq: ['refused'], repairSeq: ['rerun'] }))
  check('a repair that only needs another try (rerun) opens it again with no new review or gate', r.outcome === 'merged' && count2(calls, 'pr') === 2 && count2(calls, 'gate') === 1 && !calls.includes('slices r2'))
  ;({ r, calls } = await run({ prAlways: 'refused', repairSeq: ['blocked'] }))
  check('a refusal no change can clear (blocked) fails the round with both reasons, no CI and no report', r.outcome === 'failed' && r.pr === null && r.reasons[0] === 'the PR did not open: check_x fails at f1:2; because' && !calls.includes('ci') && !r.commented && count2(calls, 'pr') === 1)
  ;({ r, calls } = await run({ prAlways: 'refused' }))
  check('refused alike stops after three repairs, with no CI', r.outcome === 'failed' && count2(calls, 'pr repair') === 3 && count2(calls, 'pr') === 4 && !calls.includes('ci') && r.reasons[0] === 'the PR did not open: check_x fails at f1:2; PR: opening it still failed after 3 rounds of fixing')
  ;({ r, calls } = await run({ noPr: true }))
  check('a PR step dead twice fails the round at once: no repair, and no second try after the loop', r.outcome === 'failed' && r.reasons[0] === 'the PR did not open: the step died' && count2(calls, 'pr') === 2 && !calls.includes('pr repair'))
  ;({ r, calls, prompts } = await run({ prSeq: ['refused'], gateSeq: [{}], gateAlways: { failed: ['a'] } }))
  check('a round that stops past a repaired refusal still opens its draft after the loop, told of the refusal', r.outcome === 'escalated' && r.draft && r.pr === 9 && count2(calls, 'pr') === 2 && /The last try was refused/.test(prompts.pr) && !calls.includes('ci'))

  // A round that stopped before its PR step: its draft PR refused gets one repair and one more try, no loop. That repair
  // is pushed with no review and no gate.
  {
    const STOP = { findings: true, sticky: true } // the review gives up, so nothing was gated
    const last = (calls, re) => calls.reduce((at, c, i) => (re.test(c) ? i : at), -1)
    let { r, calls, prompts } = await run({ ...STOP, prSeq: ['refused'] })
    check('a stopped round whose PR is refused is repaired once and opens its draft, closing exactly the merged issues', r.outcome === 'escalated' && r.pr === 9 && r.draft
      && count2(calls, 'pr repair') === 1 && count2(calls, 'pr') === 2 && calls.lastIndexOf('pr') > calls.indexOf('pr repair')
      && /`batch-pr closes 1 2 3`/.test(prompts.pr) && /\nbatch-pr check 9 --head 1-batch-x --closes 1 2 3$/.test(prompts['pr check']))
    check('  it still says first why the round stopped', /^review: f1 still failed after 3 rounds of fixing$/.test(r.reasons[0]))
    check('  its repair counts as no review and no gate, and it is never passed, marked ready or landed', last(calls, /^(slices|spec|standards|gate|merge main)/) < calls.indexOf('pr repair')
      && !r.passed && !calls.some((c) => ['ci', 'owner check', 'passed', 'land', 'draft'].includes(c)))
    check('  the repair is told the refusal, and the next PR step the refusal and what was done since', /the PR did not open: check_x fails at f1:2\. Fix what refused it\./.test(prompts['pr repair'])
      && /The last try was refused: check_x fails at f1:2\nSince then: because/.test(prompts.pr))
    check('  and the repair, that the round has stopped, so nothing reviews or gates what it pushes', /The round has already stopped: nothing reviews or gates what you push, so change only what the refusal names\./.test(prompts['pr repair']))

    ;({ r, calls } = await run({ ...STOP, prSeq: ['refused', 'refused y'] }))
    check('refused twice, it ends with no PR and both refusals among its reasons, after why it stopped: no loop', r.outcome === 'failed' && r.pr === null && !r.commented
      && count2(calls, 'pr repair') === 1 && count2(calls, 'pr') === 2 && !calls.includes('pr check')
      && /^review: f1 still failed/.test(r.reasons[0]) && r.reasons.includes('the PR did not open: check_x fails at f1:2') && r.reasons.includes('it still did not open after its repair: check_y fails at f2:3'))
    ;({ r, calls } = await run({ ...STOP, prAlways: 'refused', repairSeq: ['blocked'] }))
    check('a repair that comes back blocked ends it there: no second try, no PR, and both reasons', r.outcome === 'failed' && r.pr === null && count2(calls, 'pr repair') === 1 && count2(calls, 'pr') === 1
      && r.reasons.length === 3 && /^review: f1 still failed/.test(r.reasons[0]) && r.reasons[1] === 'the PR did not open: check_x fails at f1:2' && r.reasons[2] === 'its repair was blocked: because')
    ;({ r, calls } = await run({ ...STOP, noPr: true }))
    check('a PR step that died is no refusal: no repair, and no third try', r.outcome === 'failed' && !calls.includes('pr repair') && count2(calls, 'pr') === 2)
    ;({ r, calls, prompts } = await run({ ...STOP, prCheckSeq: [{ ok: false, head: '2-batch-y', why: 'its branch is 2-batch-y, not 1-batch-x' }] }))
    check("nor is a PR that isn't the batch's: no repair, nothing done to it, and the round has none", r.outcome === 'failed' && r.pr === null && !calls.includes('pr repair') && count2(calls, 'pr') === 1
      && !calls.includes('pr hold') && has(r, /the PR did not open: the PR step returned #9, which isn't the batch's: its branch is 2-batch-y/) && JSON.parse(b64(prompts.round)).pr === null)
    ;({ r, calls } = await run({ ...STOP, prSeq: ['refused'], deaths: { 'pr repair': 1 } }))
    check('a repair that died still gets the one more try', r.pr === 9 && count2(calls, 'pr repair') === 1 && count2(calls, 'pr') === 2)
    ;({ r, calls } = await run({ ...STOP, prSeq: ['refused', 'dies', 'dies'] }))
    check('a second try that died says so beside the refusal', r.outcome === 'failed' && count2(calls, 'pr repair') === 1 && r.reasons.includes('the PR did not open: check_x fails at f1:2') && r.reasons.includes('it still did not open after its repair: the step died'))

    // What the repair pushed was read and gated by nothing, whatever passed at the head before it: the PR's body and its
    // comment say so, and so do the result and the round's record.
    const UNREAD = "the branch's last push, a repair of what refused the PR, had no review and no gate"
    ;({ r, calls, prompts } = await run({ findings: true, undecides: true, order: [1, 2, 3], reviewAsks: true, prSeq: ['refused'] }))
    const rec = JSON.parse(b64(prompts.round))
    check('stopped past its gate (the owner has not answered), it says what its repair pushed had no review and no gate', r.pr === 9 && r.draft && !r.passed && r.gate.passed && r.gate.head === r.reviewed_head
      && count2(calls, 'gate') === 1 && r.reasons.length === 2 && /waits on your answer/.test(r.reasons[0]) && r.reasons[1] === UNREAD && rec.reasons[1] === UNREAD && r.measured.held.includes('problem'))
    check("  the PR's comment says it, calls nothing clean or passed, and says not to merge", commentOf(prompts.round).includes(`- ${UNREAD}`) && /don't merge: something is wrong or unchecked/.test(commentOf(prompts.round)) && !/clean|passed/.test(commentOf(prompts.round)))
    const SAY = `Say in the body's first line that ${UNREAD}, and nowhere that this head was reviewed, gated or passed.`
    check("  and the PR step is told to say it in the PR's body", prompts.pr.includes(SAY))
    let seen
    ;({ r, calls, prompts, seen } = await run({ ...STOP, prSeq: ['refused'], prCheckSeq: [wrong] }))
    check('  as is an edit of the PR after it, so the body keeps it', r.pr === 9 && count2(calls, 'pr') === 3 && /PR #9 is open, but it closes #7/.test(prompts.pr) && prompts.pr.includes(SAY))
    check('  but not the first try, before any repair', !seen.find((x) => x.label === 'pr').prompt.includes(UNREAD))
    ;({ r, prompts } = await run({ ...STOP, prSeq: ['refused'], repairSeq: ['rerun'] }))
    check('a repair that pushed nothing (rerun: only the body was wrong) leaves the head as it was: nothing said of it', r.pr === 9 && r.reasons.length === 1 && !prompts.pr.includes('no review and no gate'))
    ;({ r, prompts } = await run({ ...STOP, prSeq: ['refused'], deaths: { 'pr repair': 1 } }))
    const DEAD = 'the repair of what refused the PR died, and anything it pushed had no review and no gate'
    check('one that died may have pushed: said as that, in the reasons and the body', r.reasons[1] === DEAD && prompts.pr.includes(DEAD))
    ;({ r } = await run({ ...STOP, prSeq: ['refused', 'refused y'] }))
    check('with no PR after it, the branch still holds the push: the reasons say so', r.reasons.length === 4 && r.reasons[3] === UNREAD)
    ;({ r, calls, prompts } = await run({ prSeq: ['refused', 'refused y'], gateSeq: [{}], gateAlways: { failed: ['a'] } }))
    check('a refusal repaired before the round stopped does not use up the one repair after it', r.pr === 9 && count2(calls, 'pr repair') === 2 && count2(calls, 'pr') === 3 && r.reasons[1] === UNREAD
      && /The last try was refused: check_y fails at f2:3/.test(prompts.pr))
    // With BATCH_SETTLE_TOPICS on: the PR the round ends with names the setting for what it settled, however many tries it took.
    const SETTLED = { ...STOP, settles: 'product_direction', decideSays: { settled: [{ id: 'd1', answer: 'the short one', sources: [] }], jev: { d1: routeOf({}) } } }
    const byIt = (p) => JSON.parse(/\nSettled decisions: (.*)/.exec(p)[1]).find((x) => x.n === 2).settled.map((x) => x.setting).join()
    const ruling = '[{"number":2,"id":"d1","by":"setting","setting":"BATCH_SETTLE_TOPICS=product_direction"}]'
    let trace
    ;({ r, calls, prompts, trace } = await run({ ...SETTLED, prSeq: ['refused'] }))
    check('with BATCH_SETTLE_TOPICS on, refused then opened: both tries are given what it settled, and nothing is left to tell the PR', r.outcome === 'escalated' && r.pr === 9 && r.draft && count2(calls, 'pr repair') === 1
      && JSON.stringify(trace.filter((t) => t.startsWith('pr\n')).map(byIt)) === '["BATCH_SETTLE_TOPICS=product_direction","BATCH_SETTLE_TOPICS=product_direction"]'
      && prompts.pr.includes(SAY) && r.reasons.length === 2 && r.reasons[1] === UNREAD && JSON.stringify(r.measured.rulings) === ruling)
    ;({ r, calls } = await run({ ...SETTLED, prSeq: ['refused', 'refused y'] }))
    check('  refused twice: no PR and no third try to tell one, both refusals its reasons, and the record still says what it settled', r.outcome === 'failed' && r.pr === null && count2(calls, 'pr repair') === 1 && count2(calls, 'pr') === 2
      && r.reasons.length === 4 && !has(r, /DECISIONS/) && r.reasons.includes('the PR did not open: check_x fails at f1:2') && r.reasons.includes('it still did not open after its repair: check_y fails at f2:3') && JSON.stringify(r.measured.rulings) === ruling)

    // The gate had not finished: its run goes on in the worktree the repair works in.
    const GOING = { gateSeq: [{ pending: 99 }], prSeq: ['refused'] }, STILL = /^the gate had not finished: its run goes on, logging to /
    ;({ r, calls, prompts } = await run(GOING))
    check('stopped on a gate still running, the repair is told of its run: where, at which head, and what a change does to it', r.pr === 9 && r.draft && count2(calls, 'gate') === 8 && count2(calls, 'pr repair') === 1
      && prompts['pr repair'].includes(` The gate's run at ${H(1)} may still be going in that worktree, logging to /state/gate/1-batch-x/${H(1)}.log. A change there, committed or not, fails it, which is fine once you push: its result counts for nothing then. Don't stop it or wait for it; with nothing to push, change nothing there, since its result still counts.`))
    const OVER = "the gate had not finished, and its run no longer counts for the branch: the PR's repair pushed after it started"
    check("  once it pushed, no reason reads as if that run's result were the branch's", JSON.stringify(r.reasons) === JSON.stringify([OVER, UNREAD]) && commentOf(prompts.round).includes(`- ${OVER}`) && !/its run goes on/.test(b64(prompts.round)))
    ;({ r } = await run({ ...GOING, prSeq: ['refused', 'refused y'] }))
    check('  nor with no PR after it', r.outcome === 'failed' && r.reasons[0] === OVER && !r.reasons.some((x) => STILL.test(x)))
    ;({ r } = await run({ ...GOING, deaths: { 'pr repair': 1 } }))
    check('  a repair that died may have pushed: said as that', r.reasons[0] === `${OVER.replace('pushed', 'died, and may have pushed,')}` && r.reasons[1] === DEAD)
    for (const x of ['rerun', 'blocked']) {
      ;({ r } = await run({ ...GOING, repairSeq: [x] }))
      check(`  one that pushed nothing (${x}) leaves the run's result the branch's`, STILL.test(r.reasons[0]))
    }
    ;({ r, prompts } = await run({ deaths: { gate: 8 }, prSeq: ['refused'] }))
    check('a gate step that died may have left a run going: the repair is told, and the reason stays', /The gate's run at [0-9a-f]{40} may still be going in that worktree\. /.test(prompts['pr repair']) && r.reasons[0] === 'the gate step died')
    ;({ prompts } = await run({ ...STOP, prSeq: ['refused'] }))
    check('with no run left going, it is told of none', !/may still be going/.test(prompts['pr repair']))
    check('the runbook tells the repair of it, and the owner whose result it is', /may still be going/.test(section('Repair')) && /no longer counts for the branch/.test(section('Until green')))
    check("the runbook says it where the owner, the gater and the PR step read: one repair, one more try, and no review or gate of what it pushed",
      /stopped before its PR step[^\n]*one repair and one more try[^\n]*no review and no gate/.test(section('Until green')) && /round has already stopped[^\n]*nothing reviews or gates what you push/.test(section('Repair')) && /first line of the body[^\n]*no review and no gate/.test(section('PR')))
  }

  // The command steps' JSON is the script's, parsed here: an exit it doesn't expect, or a last line that isn't JSON of
  // the right shape, is a dead step.
  ;({ r, calls } = await run({ raw: { scope: { exit: 0, out: 'here are the issues: 1, 2' } } }, { issues: [100] }))
  check('a scope answer that is no JSON fails the round as dead', r.outcome === 'failed' && r.step === 'scope' && JSON.stringify(r.reasons) === '["the scope step died"]')
  ;({ r, calls } = await run({ raw: { scope: J({ order: [{ number: '1' }], parents: [], skipped: [], queue_empty: false }) } }, { issues: [100] }))
  check('so does one of the wrong shape', r.outcome === 'failed' && r.step === 'scope')
  ;({ r, calls } = await run({ raw: { leftovers: J({ removed: [], kept: [], left: [] }, 1) } }))
  check('a script that exits non-zero is no answer, though it printed JSON', r.outcome === 'merged' && count2(calls, 'leftovers') === 2)
  ;({ r, calls } = await run({ findings: true, raw: { 'jev 0 r1': { exit: 1, out: 'batch-jev: the request failed' } } }))
  check('a Jev finding that failed is unsettled: the finding stands', r.review.confirmed === 1 && r.review.jev_dropped === 0)
  ;({ r, calls } = await run({ findings: true, jevKeep: 'no' }))
  check("Jev's route is read from batch-jev's JSON", r.review.jev_dropped === 1)
  ;({ r, calls } = await run({ ciSeq: ['pending', 'pending', 'pass'] }))
  check('pending CI is waited on', r.outcome === 'merged' && calls.filter((c) => c === 'ci').length === 3)

  // The batch's id.
  ;({ r, calls, prompts } = await runRaw({ par: 3, id: { exit: 0, out: '2026-12-05-9' } }, '48'))
  check('with no id, one is claimed and used', r.batch === '2026-12-05-9' && /\nbatch-branch setup 1 2026-12-05-9 /.test(prompts['integration branch']) && /(^| )batch-id( and|$)/m.test(prompts['batch id']))
  // The claim comes after the settings and the Jev check, and stops the run before the panel or any other step.
  for (const [why, id] of [['a failed claim', { exit: 1, out: "can't read origin" }], ['an id of the wrong shape', { exit: 0, out: 'done; 2026' }], ['a dead claim', null]]) {
    ;({ r, calls } = await runRaw({ par: 3, id }, '48'))
    check(`${why} stops the run`, r.outcome === 'failed' && r.step === 'batch id' && calls.join() === 'settings,batch id')
  }
  ;({ r } = await run({ id: { exit: 0, out: '2026-12-05-2' } }))
  check('a claim that answers another id than the one given stops the run', r.outcome === 'failed' && r.step === 'batch id')

  // The forms args take: a slash command passes text.
  for (const [args, named] of [['48', '48'], [' #48 50 ', '48 50'], ['48, #50,51', '48 50 51'], ['48 48', '48'], [48, '48'], [[48, '#50'], '48 50'], ['[48]', '48'],
    ['{"issues": [48], "land": false}', '48'], [{ issues: ['48'] }, '48'], [{ batch: '2026-12-05-1', issues: 48 }, '48']]) {
    ;({ calls, prompts } = await runRaw({ par: 3 }, args))
    check(`args ${JSON.stringify(args)} name ${named}`, calls.includes('scope') && prompts.scope.includes(`--named ${named} --max 98`))
  }
  for (const args of ['milestone 3', ' Milestone  #3 ', { milestone: 3 }, { milestone: '3' }, '{"milestone": 3}', { issues: [], milestone: 3 }]) {
    ;({ calls, prompts } = await runRaw({ par: 3 }, args))
    check(`args ${JSON.stringify(args)} take milestone 3`, calls.includes('scope') && !calls.includes('select') && /\nbatch-scope --milestone 3 --max 98$/.test(prompts.scope))
  }
  for (const [args, why] of [['milestone v1.2', /number, the one in its GitHub URL/], ['milestone', /number, the one in its GitHub URL/], ['milestone 3 48', /number, the one/], ["milestone 3 don't land", /number, the one/],
    [{ milestone: 'v1.2' }, /number, the one/], [{ milestone: 0 }, /number, the one/], [{ milestone: [3, 4] }, /number, the one/], [{ milestone: 3, issues: [48] }, /a milestone or issues, not both/]]) {
    let err = null
    try { await runRaw({}, args) } catch (e) { err = e }
    check(`args ${JSON.stringify(args)} are refused, saying why`, err && /^batch args: .*Starting a run/.test(err.message) && why.test(err.message))
  }
  for (const args of [undefined, null, '', '  ', {}]) {
    ;({ calls } = await runRaw({ par: 3 }, args))
    check(`args ${JSON.stringify(args)} take the queue`, calls.includes('select') && !calls.includes('scope'))
  }
  ;({ r, calls } = await runRaw({ par: 3 }, '{"issues": [48], "land": false}'))
  check('a JSON string keeps land off', !calls.includes('land') && r.commented)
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
  check('a settings step dead twice stops the run before any work, no id claimed', r.outcome === 'failed' && r.step === 'settings' && calls.filter((c) => c === 'settings').length === 2 && !calls.includes('panel') && !calls.includes('batch id'))
  ;({ r, calls } = await run({ settings: { problems: ["BATCH_OWNER_PATHS (^(oops) isn't a pattern grep -E accepts"] } }))
  check("the settings' problems (an owner pattern grep refuses) stop the run, each its reason", r.outcome === 'failed' && r.step === 'settings' && JSON.stringify(r.reasons) === '["BATCH_OWNER_PATHS (^(oops) isn\'t a pattern grep -E accepts"]' && !calls.includes('panel') && !calls.includes('batch id'))
  ;({ r, calls } = await run({ settings: { gate: { set: 'no' } } }))
  check('settings JSON of the wrong shape is a dead step, tried again', r.outcome === 'failed' && r.step === 'settings' && count2(calls, 'settings') === 2)
  ;({ r, calls } = await run({ settings: { owner_paths: OWNER_RE, jev: false, jev_ok: null, gate: '' } }))
  check('a project with no gate stops at the settings, before an id is claimed', r.outcome === 'failed' && r.step === 'settings' && /BATCH_GATE/.test(r.reasons[0]) && calls.join() === 'settings')
  ;({ r, calls } = await runRaw({ par: 3, settings: { problems: ['BATCH_PANEL_PORT (x) isn\'t a port number'] } }, '48'))
  check('a run given no id fails at its settings with batch null, and claims none', r.outcome === 'failed' && r.batch === null && calls.join() === 'settings')
  ;({ r, calls, seen } = await run({ jevDown: true, landing: [42] }))
  check('the steps before the claim are tagged batch=unclaimed, though the run was given an id', ['settings', 'hold 42', 'batch id'].every((l) => seen.find((x) => x.label === l).prompt.startsWith('[batch-step batch=unclaimed ')) && seen.find((x) => x.label === 'panel').prompt.startsWith('[batch-step batch=2026-12-05-1 '))
  check('a Jev check that fails leaves Jev out, and the run goes on', r.outcome === 'merged' && !calls.some((c) => /^jev \d/.test(c)) && /Jev doesn't answer now: make no Jev call/.test(seen.find((x) => x.label === 'triage #1').prompt))
  // A command step's prompt is its tag and its command: the relay's rules are its agent definition's, and it reads no
  // runbook. Every other step reads its section through batch-runbook, and its prompt names the section.
  {
    const off = [], kinds = new Set()
    for (const [o, args] of [[{}, {}], [{ findings: true, disputes: true }, {}], [{ landAlways: 4 }, {}], [{ ciSeq: ['fail'] }, {}], [{ conflict: 1 }, {}], [{ parts: { 1: ['a', 'b'] } }, {}],
      [{ mainSeq: ['conflict'] }, {}], [{}, { issues: [100] }], [{ prSeq: ['refused'] }, {}], [{ landSeq: [8, 0] }, {}], [{ escalate: true, answerSeq: [[2]] }, {}]]) {
      for (const s of (await run(o, args)).seen) {
        kinds.add(s.opts.agentType)
        if (s.opts.agentType === 'batch:batch-command') { if (!relayed(s.prompt)) off.push(`${s.label} (a relay asked to read the runbook)`) }
        else if (!/batch-runbook/.test(s.prompt) || !/\nSection: [^.\n]+\./.test(s.prompt)) off.push(`${s.label} (no section to read)`)
      }
    }
    check(`command prompts read no runbook, and every judging step's prompt still names its section to read with batch-runbook (${[...new Set(off)].slice(0, 4).join(', ') || 'ok'})`, !off.length && kinds.size === ROLES.length)
  }

  // Paths the tests above leave out, each with the reason it gives. The failure messages are pinned word for word where
  // the refactors move the code that writes them.
  ;({ r, calls } = await run({}))
  check("the result carries the gate and CI it passed", r.gate && r.gate.passed && r.gate.head === H(1) && r.ci && r.ci.state === 'pass' && r.ci.head === H(1))
  ;({ r, calls } = await run({ landSeq: [3, 0] }))
  check('a land retried opens no PR again and reviews nothing again', r.outcome === 'merged' && count('pr') === 1 && count('land') === 2 && !calls.includes('slices r2'))
  ;({ r, calls } = await run({ landSeq: [8, 0] }))
  check('a land repaired opens no PR again', r.outcome === 'merged' && count('pr') === 1 && count('land repair') === 1)
  ;({ r, calls } = await run({ landAlways: 10 }))
  check("exit 10, a PR batch-land couldn't hold, is held again", r.outcome === 'escalated' && r.draft && r.reasons[0] === 'it did not land: exit 10, why 10' && count('draft') === 1 && calls.indexOf('draft') > calls.indexOf('land'))
  ;({ r, calls } = await run({ deaths: { land: 1 } }))
  check('a Land step that died with the PR still open is held', r.outcome === 'escalated' && r.draft && r.reasons[0] === 'it did not land: the step died' && count('land') === 1 && count('draft') === 1)
  ;({ r, calls } = await run({ landAlways: 9, draftFails: true }))
  check("a hold that fails says don't merge it", r.outcome === 'escalated' && r.draft && count('draft') === 2 && r.reasons.length === 2 && r.reasons[1] === "the PR couldn't be turned back into a draft with auto-merge off: don't merge it")
  ;({ r, calls } = await run({ landAlways: 8 }))
  check('a merge refused alike names the cause that kept failing', r.reasons[0] === 'it did not land: exit 8, why 8; merge: check-failed still failed after 3 rounds of fixing' && count('land') === 4 && count('pr') === 1)
  ;({ r, calls } = await run({ landAlways: 3 }))
  check('a land never merged yet stops after three retries, with nothing repaired', r.outcome === 'escalated' && r.reasons[0] === 'it did not land: exit 3, why 3; merge: pending still failed after 3 rounds of fixing' && count('land') === 4 && !calls.includes('land repair') && count('draft') === 1)
  ;({ r, calls } = await run({ landSeq: [6, 7, 6, 7, 6, 7, 0] }))
  check('each cause counts its own rounds: two causes taking turns merge after six merges of main', r.outcome === 'merged' && count('merge main') === 7 && count('land repair') === 0 && count('land') === 7 && count('pr') === 1)
  ;({ r, calls } = await run({ landSeq: [8, 4, 8, 4, 8, 4, 0] }))
  check('a repair and a moved head taking turns merge too', r.outcome === 'merged' && count('land repair') === 3 && count('land') === 7)
  ;({ r, calls } = await run({ landSeq: [8, 0], repairSeq: ['blocked'] }))
  check('a land repair that is blocked stops with its reason', r.outcome === 'escalated' && r.draft && r.reasons[0] === 'it did not land: exit 8, why 8; because' && count('land') === 1 && count('draft') === 1)
  ;({ r, calls } = await run({ landSeq: [8, 0], deaths: { 'land repair': 1 } }))
  check('a land repair that died is not retried: the branch is reviewed again and lands', r.outcome === 'merged' && count('land repair') === 1 && calls.includes('slices r2') && count('land') === 2)
  ;({ r, calls } = await run({ landSeq: [8, 0], repairSeq: ['rerun'] }))
  check("a land repair's rerun is reviewed again like a fix (today's rule), then lands", r.outcome === 'merged' && count('land repair') === 1 && calls.includes('slices r2') && count('gate') === 1 && count('land') === 2)
  ;({ r, calls } = await run({ ciAlways: { state: 'pass', head: OTHER } }))
  check("a PR head that keeps moving stops after three rounds", r.outcome === 'escalated' && r.draft && r.reasons[0] === "CI: the PR's head moved still failed after 3 rounds of fixing" && count('ci') === 4 && count('pr') === 1 && !calls.includes('land'))
  ;({ r, calls } = await run({ deaths: { ci: 12 } }))
  check('a CI step dead every try stops', r.outcome === 'escalated' && r.draft && r.reasons[0] === 'the CI step died' && count('ci') === 12 && !calls.includes('land'))
  ;({ r, calls } = await run({ deaths: { ci: 2 } }))
  check('a CI step dead twice is waited on again', r.outcome === 'merged' && count('ci') === 3)
  ;({ r, calls } = await run({ deaths: { scope: 1 } }, { issues: [100] }))
  check('a dead Scope step fails the round, recorded, and is not retried', r.outcome === 'failed' && r.step === 'scope' && JSON.stringify(r.reasons) === '["the scope step died"]' && count('scope') === 1 && calls.includes('round') && !calls.includes('leftovers'))
  ;({ r, calls } = await run({ deaths: { select: 1 } }))
  check('so does a dead Selection step', r.outcome === 'failed' && r.step === 'select' && count('select') === 1)
  ;({ r, calls } = await run({ order: [], queueEmpty: true }))
  check('an empty order is nothing to do, the queue empty, and the round still recorded', r.outcome === 'nothing' && r.queue_empty === true && !calls.some((c) => c.startsWith('triage')) && !calls.includes('leftovers') && calls[calls.length - 1] === 'round' && /batch-next/.test(r.next))
  ;({ r, calls, prompts } = await run({}, { issues: [100] }))
  check('named issues build and land like the queue', r.outcome === 'merged' && !calls.includes('select') && relayed(prompts.scope))
  ;({ r, calls, prompts } = await run({ parts: { 1: ['a', 'b'] } }))
  check('a split is filed by a command step, and the rest builds', relayed(prompts['split #1']) && r.outcome === 'merged' && JSON.stringify(r.merged) === '[2,3]')
  ;({ r, calls, prompts } = await run({ order: [1], stuck: 1 }))
  check('nothing merged removes the branch by a command step, and records the stuck issue', relayed(prompts['remove branch']) && r.stuck[0].number === 1 && calls.includes('ledger') && calls[calls.length - 1] === 'round')

  // The steps that run one command: each as the command role, by the runbook's Command section, its command exactly,
  // alone on its own line, the model and effort it runs with (the role's haiku and low, or the model the step names),
  // the { exit, out } answer, and how many calls it makes, also when it dies or answers an exit it doesn't take. A change
  // to any of these changes this table in plain sight.
  // args/o: the scenario; n: its calls; died: calls when the first one dies; no: calls when each answers what noOpt
  // makes it answer (noBy names it; by default an exit it doesn't take).
  const FREES = { settings: { wt_free: 'make clean' } }
  const CMD_STEPS = [
    { label: 'batch id', cmd: 'batch-id --claim 2026-12-05-1', model: 'haiku', n: 1, died: 1, no: 1, noOpt: { id: { exit: 1, out: "can't read origin" } }, noBy: 'exit 1, which it takes' },
    { label: 'settings', cmd: 'batch-settings --start', model: 'haiku', n: 1, died: 2 },
    { label: 'panel', cmd: 'batch-panel up', model: 'haiku', n: 1, died: 2, no: 2, noOpt: { noPanel: true } },
    { label: 'scope', cmd: 'batch-scope --named 100 --max 98', model: 'sonnet', args: { issues: [100] }, n: 1, died: 1 },
    { label: 'scope', cmd: 'batch-scope --milestone 3 --max 98', model: 'sonnet', args: { milestone: 3 }, n: 1, died: 1 },
    { label: 'leftovers', cmd: 'batch-leaf leftovers 2026-12-05-1', model: 'haiku', n: 1, died: 2 },
    { label: 'capacity #1', cmd: /^batch-capacity --wait --reserve [01] --issue 1$/, model: 'haiku', n: 1, died: 2, dies: 7, diedAll: 7, no: 7, noOpt: { noCap: 1 } },
    { label: 'owner check', cmd: 'batch-land --owner 9', model: 'haiku', args: { land: false }, n: 1, died: 2 },
    { label: 'land', cmd: `batch-land 9 '${H(1)}'`, model: 'sonnet', n: 1, died: 1 },
    { label: 'parents', cmd: 'batch-parents 1 2 3', model: 'haiku', n: 1, died: 1 },
    { label: 'jev check', cmd: 'batch-jev --probe', model: 'haiku', o: { jevDown: true }, n: 1, died: 2 },
    { label: 'jev 0 r1', cmd: /^batch-jev --set finding --state-b64 '[A-Za-z0-9+/]+=*' --sum \d+:[0-9a-f]{8}$/, model: 'haiku', o: { findings: true }, n: 1, died: 1 },
    { label: 'passed', cmd: 'batch-land --passed 9', model: 'haiku', args: { land: false }, n: 1, died: 2, no: 2, noOpt: { passedFails: true } },
    { label: 'draft', cmd: `batch-land --hold 9 ${H(1)}`, model: 'haiku', o: { landAlways: 9 }, n: 1, died: 2, no: 2, noOpt: { draftFails: true } },
    { label: 'hold 42', cmd: 'batch-land --hold 42 --keep-passed', model: 'haiku', o: { landing: [42] }, n: 1, died: 2 },
    { label: 'sync r2', cmd: 'batch-branch sync 1-batch-x', model: 'haiku', o: { landSeq: [4, 0] }, n: 1, died: 2, no: 1, noOpt: { syncRefused: true }, noBy: 'exit 1, which it takes' },
    { label: 'ask #2', cmd: /^batch-panel ask --issue 2 --from-step 2026-12-05-1 --sum \d+:[0-9a-f]{8}$/, model: 'haiku', n: 1, died: 2, no: 1, noOpt: { settleFails: true }, noBy: 'its answers unsaved' },
    { label: 'ask #4', cmd: /^batch-panel ask --issue 4 --from-step 2026-12-05-1 --sum \d+:[0-9a-f]{8}$/, model: 'haiku', n: 1, died: 2, no: 2, noOpt: { askFails: true }, noBy: 'null' },
    { label: 'select', cmd: 'batch-scope --queue --max 22', model: 'sonnet', n: 1, died: 1 },
    { label: 'split #1', cmd: /^batch-split 1 --from-issue --sum \d+:[0-9a-f]{8}$/, model: 'haiku', o: { parts: { 1: ['a', 'b'] } }, n: 1, died: 2, no: 2, noOpt: { splitFails: true }, noBy: 'null' },
    { label: 'integration branch', cmd: "batch-branch setup 1 2026-12-05-1 origin/main --worktrees '/wt'", model: 'haiku', n: 1, died: 1 },
    { label: 'merge #1', cmd: /^batch-merge 2026-12-05-1 1 --into 1-batch-x --b64 '[A-Za-z0-9+/]+=*' --sum \d+:[0-9a-f]{8}$/, model: 'haiku', n: 1, died: 1 },
    { label: 'ledger', cmd: 'batch-ledger 2026-12-05-1 --base origin/main --into 1-batch-x', model: 'haiku', n: 1, died: 2 },
    { label: 'remove branch', cmd: 'batch-branch remove 1-batch-x origin/main', model: 'haiku', o: { order: [1], stuck: 1 }, n: 1, died: 2 },
    { label: 'merge main', cmd: 'batch-main --into 1-batch-x', model: 'haiku', n: 1, died: 2 },
    { label: 'merge main', cmd: `batch-main --into 1-batch-x --since ${H(1)}`, model: 'haiku', o: { migrations: [1] }, n: 1, died: 2 },
    { label: 'ci', cmd: 'batch-ci 9 --wait', model: 'haiku', n: 1, died: 2 },
    { label: 'gate', cmd: `batch-gate --into 1-batch-x --at ${H(1)}`, model: 'haiku', n: 1, died: 2, dies: 8, diedAll: 8, no: 2, noOpt: { gateBadCrc: true }, noBy: 'a crc a character off' },
    { label: 'gate', cmd: /^batch-gate --into 1-batch-x --at [0-9a-f]{40}( --again)?$/, model: 'haiku', o: { gateSeq: [{ failed: ['a'] }], repairSeq: ['rerun'] }, n: 2, died: 3 },
    { label: 'round', cmd: /^batch-panel round --b64 '[A-Za-z0-9+/]+=*' --sum \d+:[0-9a-f]{8}$/, model: 'haiku', n: 1, died: 2 },
    { label: 'answers r1', cmd: 'batch-panel answered --issues 2 4', model: 'haiku', o: { escalate: true }, n: 1, died: 2 },
    { label: 'remove merged', cmd: 'batch-branch remove 1-batch-x --merged 9', model: 'haiku', n: 1, died: 1, no: 1, noOpt: { keepMerged: 'the worktree holds untracked files' }, noBy: 'a refusal' },
    { label: 'free worktree', cmd: 'batch-branch free 1-batch-x', model: 'haiku', o: FREES, args: { land: false }, n: 1, died: 1, no: 1, noOpt: { freeFails: 'BATCH_WT_FREE failed (exit 4)' }, noBy: 'a failure' },
    { label: 'slices', cmd: 'batch-slices 1-batch-x --base origin/main', model: 'sonnet', n: 1, died: 2, no: 2, noOpt: { badCrc: true }, noBy: 'a crc a character off' },
    { label: 'slices r2', cmd: `batch-slices 1-batch-x --base origin/main --since ${H(1)}`, model: 'sonnet', o: { findings: true }, n: 1, died: 2 },
    { label: 'slices r2', cmd: `batch-slices 1-batch-x --base origin/main --since ${H(1)} --at ${H(2)}`, model: 'sonnet', o: { landSeq: [4, 0] }, n: 1, died: 2, no: 2, noOpt: { staleSlice: true }, noBy: 'a head not the synced one' },
  ]
  // The command a prompt holds: the last line that is a batch command, alone on its line.
  const commandOf = (p) => { const own = p.split('\n').filter((x) => /^batch-[\w-]+( |$)/.test(x)); return own.length ? own[own.length - 1] : '' }
  const sectionOf = (p) => (/\nSection: ([^.\n]+)\./.exec(p) || [])[1]
  const tableOk = (x, seen) => {
    const bad = []
    for (const s of seen.filter((y) => y.label === x.label)) {
      if (!relayed(s.prompt)) bad.push(`section ${sectionOf(s.prompt)} or a runbook read`)
      const c = commandOf(s.prompt)
      if (typeof x.cmd === 'string' ? c !== x.cmd : !x.cmd.test(c)) bad.push(`command ${JSON.stringify(c)}`)
      if (s.model !== x.model || s.effort !== 'low') bad.push(`model ${s.model} effort ${s.effort}`)
      if (s.opts.agentType !== 'batch:batch-command') bad.push(`agent ${s.opts.agentType}`)
      if (Object.keys((s.opts.schema || {}).properties || {}).sort().join() !== 'exit,out') bad.push(`schema ${Object.keys((s.opts.schema || {}).properties || {})}`)
    }
    return bad
  }
  for (const x of CMD_STEPS) {
    const res = await run(x.o || {}, x.args || {})
    const bad = tableOk(x, res.seen)
    check(`${x.label}: the command role, no runbook read, its command, ${x.model}/low, { exit, out } (${bad.join('; ') || 'ok'})`, !bad.length)
    const n = (cs) => cs.filter((c) => c === x.label).length
    check(`${x.label}: ${x.n} call in its scenario`, n(res.calls) === x.n)
    const d = await run({ ...(x.o || {}), deaths: { [x.label]: 1 } }, x.args || {})
    check(`${x.label}: ${x.died} calls when the first dies`, n(d.calls) === x.died)
    if (x.dies) {
      const all = await run({ ...(x.o || {}), deaths: { [x.label]: x.dies } }, x.args || {})
      check(`${x.label}: ${x.diedAll} calls when it dies ${x.dies} times`, n(all.calls) === x.diedAll)
    }
    if (x.no) {
      const f = await run({ ...(x.o || {}), ...x.noOpt }, x.args || {})
      check(`${x.label}: ${x.no} calls when it answers ${x.noBy || "an exit it doesn't take"}`, n(f.calls) === x.no)
    }
  }
  // Every call of a table label, in every scenario run here, keeps its role, section, model and schema.
  const wide = []
  for (const [o, args] of [[{}, {}], [{ findings: true }, {}], [{ landAlways: 9 }, {}], [{}, { land: false }], [{ escalate: true, answerSeq: [[], [2]] }, {}], [{}, { issues: [100] }], [{ landSeq: [4, 0], landing: [42] }, {}], [{ deaths: { land: 1 } }, {}]]) {
    const res = await run(o, args)
    for (const x of CMD_STEPS) {
      const like = res.seen.filter((s) => s.label.replace(/#\d+$/, '#').replace(/ r\d+$/, ' r').replace(/^jev (?!check).*/, 'jev') === x.label.replace(/#\d+$/, '#').replace(/ r\d+$/, ' r').replace(/^jev (?!check).*/, 'jev'))
      for (const s of like) {
        const sec = sectionOf(s.prompt)
        if (!relayed(s.prompt) || s.opts.agentType !== 'batch:batch-command' || s.model !== x.model || s.effort !== 'low' || Object.keys(s.opts.schema.properties).sort().join() !== 'exit,out') wide.push(`${s.label}: ${sec} ${s.model}/${s.effort}`)
      }
    }
  }
  check(`every call of a one-command step keeps its role, section, model, effort and schema (${wide.slice(0, 3).join('; ') || 'ok'})`, !wide.length)
  ;({ r } = await run({ id: { exit: 1, out: "can't read origin" } }))
  check('a failed claim gives its error as the reason', JSON.stringify(r.reasons) === '["can\'t read origin"]')
  ;({ r } = await run({ id: null }))
  check('a dead claim says so', JSON.stringify(r.reasons) === '["the batch id step died"]')

  // The deterministic steps are scripts: every command line a command step is given, as the workflow writes it, in
  // scenarios that reach each such step, passes the command role's guard, and every one of the plugin's commands that
  // the guard allows the role is one a step runs.
  {
    const lines = new Map()
    for (const [o, args] of [[{}, {}], [{ parts: { 1: ['a', 'b'] } }, {}], [{ order: [1], stuck: 1 }, {}], [{ escalate: true, answerSeq: [[2]] }, {}],
      [{ findings: true }, {}], [{}, { issues: [100] }], [{}, { land: false }], [{ landAlways: 9 }, {}], [{ landAlways: { exit: 9, out: 'no JSON' } }, {}], [{ landSeq: [4, 0], landing: [42] }, {}],
      [{ gateSeq: [{ failed: ['a'] }], repairSeq: ['rerun'] }, {}], [FREES, { land: false }]]) {
      const res = await run(o, args)
      for (const x of res.seen) if (x.opts.agentType === 'batch:batch-command') lines.set(commandOf(x.prompt), x.label)
    }
    const off = [...lines].filter(([c]) => !c || !guardPasses(c)).map(([c, l]) => `${l}: ${JSON.stringify(c)}`)
    const scripts = new Set([...lines.keys()].map((c) => c.split(' ')[0]))
    const allowed = ['batch-id', 'batch-settings', 'batch-jev', 'batch-panel', 'batch-scope', 'batch-leaf', 'batch-split', 'batch-branch', 'batch-capacity', 'batch-merge', 'batch-ledger', 'batch-main', 'batch-ci', 'batch-land', 'batch-parents', 'batch-slices', 'batch-gate']
    const unused = allowed.filter((x) => !scripts.has(x))
    check(`the command role's guard passes every command step's line (${lines.size} lines; refused: ${off.join(', ') || 'none'}; scripts never run: ${unused.join(', ') || 'none'})`, lines.size > 20 && !off.length && !unused.length)
  }
  ;({ r, calls, prompts } = await run({}))
  check('the steps that wait name the Bash timeout to pass', ['settings', 'capacity #1', 'ci', 'gate', 'integration branch', 'land', 'remove merged', 'round'].every((l) => /in the foreground with a Bash timeout of 600000 ms/.test(prompts[l])))
  ;({ r, calls } = await run({ raw: { 'integration branch': J({ branch: '1-batch-x; rm -rf /', worktree: '/w', head: H(1) }) } }))
  check('an integration branch name that is no plain ref is a dead step: the round fails before any build', r.outcome === 'failed' && r.step === 'integration branch' && !calls.some((c) => c.startsWith('capacity')))
  check("the settings' worktree folder reaches the integration branch and each build", /--worktrees '\/wt'$/.test(prompts['integration branch']) && /own worktree, \/wt\/batch-2026-12-05-1-leaf-1, on local branch/.test(prompts['build #1']))

  // A merge batch-merge found in conflict (exit 3) is a builder's to resolve.
  ;({ r, calls, prompts } = await run({ conflict: 1 }))
  const res1 = (await run({ conflict: 1 })).seen.find((x) => x.label === 'resolve #1')
  check('a conflict batch-merge aborted goes to a builder, by the Resolve section', calls.indexOf('resolve #1') > calls.indexOf('merge #1') && res1.opts.agentType === 'batch:batch-builder' && /\nSection: Resolve\./.test(res1.prompt) && /"GH #1: t1"/.test(res1.prompt) && r.merged.includes(1))
  ;({ r } = await run({ conflict: 1, unresolved: true }))
  check("one the builder can't resolve is stuck, with its why", !r.merged.includes(1) && r.stuck.some((x) => x.number === 1 && x.why === 'both rewrite parse()'))
  // What merged is batch-ledger's word, whatever a merge step said.
  ;({ r } = await run({ ledger: { merged: [1, 3], head: H(1), removed: [], kept: [{ issue: 2, branch: 'batch-2026-12-05-1/unfinished-2' }], base_open_issues: [], base_merged: true } }))
  check("what merged is the ledger's, from the branch: one a merge step called merged but the ledger doesn't is stuck, its work named", JSON.stringify(r.merged) === '[1,3]' && r.stuck.some((x) => x.number === 2 && x.branch === 'batch-2026-12-05-1/unfinished-2'))
  ;({ r, calls } = await run({ ledger: { merged: [1, 2, 3], head: H(1), removed: [] } }))
  check('a ledger line of the wrong shape is a dead step, tried again, then escalates', count2(calls, 'ledger') === 2 && r.outcome === 'escalated' && has(r, /the ledger step died/))
  // Merge main: batch-main merges, or leaves a conflict (exit 3) to the gater.
  ;({ r, calls, prompts } = await run({ mainSeq: ['conflict'] }))
  const mc = (await run({ mainSeq: ['conflict'] })).seen.find((x) => x.label === 'main conflict')
  check('merge repair checks changes and tests from both sides', mc.prompt.includes('git log --merge --oneline') && mc.prompt.includes("both sides' directly affected tests"))
  check('a conflict with main is the gater\'s to resolve, by the Merge main section, then reviewed and gated', calls.indexOf('main conflict') === calls.indexOf('merge main') + 1 && mc.opts.agentType === 'batch:batch-gater' && /\nSection: Merge main\./.test(mc.prompt) && /Cargo\.lock/.test(mc.prompt) && calls.includes('slices r2') && count2(calls, 'gate') === 1 && r.outcome === 'merged' && r.reviewed_head === H(2))
  ;({ r, calls } = await run({ mainSeq: ['failed'] }))
  check('a merge of main that failed short of a conflict stops with its why, and no gater', r.outcome === 'escalated' && r.draft && r.reasons[0] === 'main could not be merged in: origin/1-batch-x has diverged' && !calls.includes('main conflict') && !calls.includes('gate'))
  // A migration from main with the number of one of the round's is a second file, so git merges it without a conflict:
  // batch-main says when main gained what could be one, and the gater looks, only in a round that merged a migration.
  {
    const mig = { asks: [], migrations: [1] }
    const mains = (seen) => seen.filter((x) => x.label === 'merge main').map((x) => cmdLine(x.prompt))
    let seen
    ;({ r, calls, seen } = await run({ ...mig, mainSeq: ['clash'] }))
    const look = seen.find((x) => x.label === 'main migrations') || { prompt: '', opts: {} }
    check("a clean merge of main that may hold a clashing migration goes to the gater, by the Merge main section, told whose and since when", calls.indexOf('main migrations') === calls.indexOf('merge main') + 1 && count2(calls, 'main migrations') === 1 && look.opts.agentType === 'batch:batch-gater' && /\nSection: Merge main\./.test(look.prompt) && /Of this round, #1 has a migration/.test(look.prompt) && look.prompt.includes(`git diff ${H(1)}...origin/main`))
    check('  what it renumbered is reviewed, then gated once, at the tip it pushed', r.outcome === 'merged' && calls.includes('slices r2') && calls.indexOf('gate') > calls.indexOf('slices r2') && count2(calls, 'gate') === 1 && r.reviewed_head === H(3))
    check("  and the next merge of main asks only what main gained since that look", JSON.stringify(mains(seen)) === JSON.stringify([H(1), H(3)].map((x) => `batch-main --into 1-batch-x --since ${x}`)))
    ;({ r, calls } = await run({ ...mig, mainSeq: ['clash'], clashSeq: ['fits'] }))
    check('  with none that clashes the merge stands as it was', r.outcome === 'merged' && r.reviewed_head === H(2) && count2(calls, 'main migrations') === 1 && count2(calls, 'gate') === 1)
    ;({ r, calls, seen } = await run({ ...mig, mainSeq: ['moved'] }))
    check('  a merge that brought nothing that could be one costs no step', r.outcome === 'merged' && !calls.includes('main migrations') && r.reviewed_head === H(2) && mains(seen)[1].endsWith(H(2)))
    for (const [who, o] of [['merge', { mainSeq: ['miscopied'] }], ["gater's look", { mainSeq: ['clash'], clashSeq: ['miscopied'] }]]) {
      ;({ r, calls, seen } = await run({ ...mig, ...o }))
      check(`  a head the ${who} relayed a character off is no --since: the next merge counts from the tip the review read`, r.outcome === 'merged' && count2(calls, 'main migrations') === (o.clashSeq ? 1 : 0) && JSON.stringify(mains(seen)) === JSON.stringify([H(1), H(2)].map((x) => `batch-main --into 1-batch-x --since ${x}`)))
    }
    ;({ r, calls, seen } = await run({ ...mig, landSeq: [4, 0] }))
    check("  after a push no step of the run made, which may hold a merge of main, it counts from the tip before it", r.outcome === 'merged' && calls.includes('sync r2') && r.reviewed_head === H(2) && JSON.stringify(mains(seen)) === JSON.stringify([H(1), H(1)].map((x) => `batch-main --into 1-batch-x --since ${x}`)))
    for (const [why, o] of [['no migration', { ...mig, migrations: [] }], ['none that merged', { ...mig, stuck: 1 }]]) {
      ;({ r, calls, seen } = await run({ ...o, mainSeq: ['clash'] }))
      check(`  nor does any in a round with ${why}, which isn't asked`, r.outcome === 'merged' && !calls.includes('main migrations') && mains(seen).every((x) => x === 'batch-main --into 1-batch-x'))
    }
    ;({ r, calls } = await run({ ...mig, mainSeq: ['clash'], clashSeq: ['blocked'] }))
    check("a clash the gater can't clear is no clean merge: the round stops ungated, a draft, saying why", r.outcome === 'escalated' && r.draft && r.reasons[0] === "main is merged in, but its migrations and the round's aren't settled: both add the column plan" && !calls.includes('gate') && !calls.includes('land'))
    for (const [why, o] of [['dies twice', { deaths: { 'main migrations': 2 } }], ['twice names no full sha', { clashSeq: ['badhead', 'badhead'] }]]) {
      ;({ r, calls } = await run({ ...mig, mainSeq: ['clash'], ...o }))
      check(`  nor is one whose gater ${why}`, r.outcome === 'escalated' && r.draft && r.reasons[0] === "main is merged in, but its migrations and the round's aren't settled: the step died" && count2(calls, 'main migrations') === 2 && !calls.includes('gate'))
    }
    ;({ r, calls } = await run({ ...mig, raw: { 'merge main': J({ ok: true, conflict: false, why: '', head: H(1), may_clash: null }) } }))
    check("a batch-main that doesn't say, when asked, is a dead step", r.outcome === 'escalated' && count2(calls, 'merge main') === 2 && has(r, /main could not be merged in: the step died/) && !calls.includes('gate'))
    ;({ r, calls } = await run({ ...mig, ciSeq: ['conflict'], mainSeq: ['same', 'clash'] }))
    check('the merge CI asked for is looked at too, then reviewed and gated', r.outcome === 'merged' && calls.indexOf('main migrations') > calls.indexOf('ci') && count2(calls, 'gate') === 2 && r.reviewed_head === H(3))
    ;({ r, calls } = await run({ ...mig, landSeq: [6, 0], mainSeq: ['same', 'clash'] }))
    check('  and the one the land asked for', r.outcome === 'merged' && calls.indexOf('main migrations') > calls.indexOf('land') && count2(calls, 'gate') === 2 && r.reviewed_head === H(3))
    ;({ r, calls } = await run({ ...mig, landSeq: [6], mainSeq: ['same', 'clash'], clashSeq: ['blocked'] }))
    check('  which stops there when it stays', r.outcome === 'escalated' && r.reasons.some((x) => /^it did not land: .*; main is merged in, but its migrations/.test(x)))
    ;({ r, calls, prompts } = await run({ ...mig, migrations: [1, 3], settings: { migrations: 2 }, mainSeq: ['conflict'] }))
    check('a conflict and a clash are one step: the gater resolving it is told of the migrations', r.outcome === 'merged' && !calls.includes('main migrations') && /Of this round, #1, #3 have a migration/.test(prompts['main conflict']) && prompts['main conflict'].includes(`git diff ${H(1)}...origin/main`))
    ;({ prompts } = await run({ mainSeq: ['conflict'] }))
    check('  and with no migration in the round, of none', !/migration/.test(prompts['main conflict']))
    check('the runbook says how: the round renumbers its own, never main\'s, in their order, whichever step finds the clash', /never `main`'s/.test(section('Merge main')) && /in the order they have now/.test(section('Merge main')) && /Merge main[^\n]*Migrations/.test(section('Repair')) && /`may_clash`/.test(section('Merging main in')))
  }
  // CI's state is batch-ci's, from its own rules.
  ;({ r, calls } = await run({ ciSeq: ['pending', 'conflict', 'fail', 'pass'], mainSeq: ['same', 'same'] }))
  check('pending, conflict, fail and pass from batch-ci: waited on, main merged in, repaired, then landed', r.outcome === 'merged' && count2(calls, 'ci') === 4 && count2(calls, 'ci repair') === 1 && calls.indexOf('merge main', calls.indexOf('ci')) > 0 && count2(calls, 'land') === 1)
  // Heads: every head the script compares is a full sha, checked where it is read, on success only.
  ;({ r, calls } = await run({ badSliceHead: true }))
  check('a slicer that reads no full sha is a dead step, asked again', count2(calls, 'slices') === 2 && r.outcome === 'merged' && r.reviewed_head === H(1))
  ;({ r, calls, prompts } = await run({ gateSeq: [{ failed: ['a'] }] }))
  check('a land pins the head the gate passed, the one reviewed after the repair', r.outcome === 'merged' && r.gate.passed && r.gate.head === H(2) && prompts.land.includes(`\nbatch-land 9 '${H(2)}'\n`))
  ;({ r, calls } = await run({ raw: { gate: J({ state: 'pass', head: 'abc1234', failed: [], why: '', log: '/l', crc: sumOf(Buffer.from(JSON.stringify({ state: 'pass', head: 'abc1234', failed: [] }))) }) } }))
  check('a gate that passed at no full sha is no word, asked every try, then stops', count2(calls, 'gate') === 8 && r.reasons[0] === 'the gate step died')
  ;({ r, calls } = await run({ mainSeq: ['badhead'] }))
  check('a merge of main ok at no full sha is a dead step, asked again', count2(calls, 'merge main') === 2 && r.outcome === 'merged')
  ;({ r, calls } = await run({ ciSeq: [{ state: 'pass', head: 'abc1234' }] }))
  check("CI's pass at no full sha is no word: asked again", count2(calls, 'ci') === 2 && r.outcome === 'merged')
  ;({ r, calls } = await run({ ciSeq: [{ state: 'pending', head: '' }, 'pass'] }))
  check('a pending CI needs no head', count2(calls, 'ci') === 2 && r.outcome === 'merged')

  // Every section a prompt names is in the runbook, as batch-runbook finds it (the part before a comma), and every
  // runbook section is named by some prompt or is one only the owner reads (What each command does: the command steps
  // all read Command).
  const OWNER_ONLY = ['Setup', 'The batch App', 'Starting a run', 'Rounds', 'Panel', 'Owner questions', 'Jev', 'Until green', 'Round records', 'Retro', 'Telemetry', 'Board', 'Stopping and resuming', 'After the run', 'Contents', 'What each command does', 'Command', 'Report']
  const heads = new Set(fs.readFileSync(path.join(plugin, 'reference', 'batch-workflow.md'), 'utf8').split('\n').filter((x) => x.startsWith('## ')).map((x) => x.slice(3).trim().toLowerCase()))
  const named = new Set()
  for (const [o, args] of [[{}, {}], [{ findings: true, disputes: true }, {}], [{ landAlways: 4 }, {}], [{ ciSeq: ['fail'] }, {}], [{ conflict: 1 }, {}],
    [{ deaths: { 'integration branch': 1 } }, {}], [{ noChanges: true }, {}], [{}, { issues: [100] }], [{ order: [1], stuck: 1 }, {}],
    [{ parts: { 1: ['a', 'b'] } }, {}], [{ deaths: { land: 1 } }, {}], [{ landAlways: 9 }, {}], [{}, { land: false }], [{ mainSeq: ['conflict'] }, {}]]) {
    const { trace } = await run(o, { land: true, ...args })
    trace.forEach((t) => { for (const m of t.matchAll(/Section: ([^.\n]+)\./g)) named.add(m[1].split(',')[0].trim().toLowerCase()) })
  }
  const missing = [...named].filter((x) => !heads.has(x))
  check(`every section a prompt names is in the runbook (${named.size} named; missing: ${missing.join(', ') || 'none'})`, !missing.length)
  const owner = new Set(OWNER_ONLY.map((x) => x.toLowerCase()))
  const orphans = [...heads].filter((x) => !named.has(x) && !owner.has(x))
  check(`every runbook section is named by a prompt or read only by the owner (orphans: ${orphans.join(', ') || 'none'})`, !orphans.length)
  // batch-runbook prints a "## " section up to the next, and a "### " one inside it (the owner's reference) up to its next.
  const cmdSec = section('Command'), landSec = section('Land'), ciSec = section('ci')
  check('batch-runbook gives the Command section alone, and a reference subsection up to the next',
    /^## Command\n/.test(cmdSec) && !/\n## /.test(cmdSec) && /^### Land\n/.test(landSec) && !/\n##/.test(landSec) && /^### CI\n/.test(ciSec) && runbook('No such').status === 1)
  const stale = OWNER_ONLY.filter((x) => !heads.has(x.toLowerCase()))
  check(`every owner-only section is in the runbook (stale: ${stale.join(', ') || 'none'})`, !stale.length)

  // Each role agent's frontmatter model and effort are batch.js's ROLE for it, which the tag reports for a step that
  // passes neither (the fakes check each tag against the frontmatter), and every role has its agent file.
  {
    const ROLE = new Function(`${(/^const ROLE = \{[\s\S]*?\n\}/m.exec(src) || ['const ROLE = {}'])[0]}; return ROLE`)()
    const roles = [...new Set([...Object.keys(ROLE), ...Object.keys(FRONT), ...ROLES.map((x) => x.split(':')[1])])].sort()
    const off = roles.filter((k) => !ROLE[k] || !FRONT[k] || ROLE[k][0] !== FRONT[k].model || ROLE[k][1] !== FRONT[k].effort)
    check(`each agents/batch-*.md frontmatter model and effort match ROLE (${roles.length} roles; off: ${off.join(', ') || 'none'})`, roles.length === 5 && !off.length)
  }
  // The command role reads no runbook: its agent definition holds every rule of the runbook's Command section (the
  // owner's copy), and asks for no runbook read. The other four roles still read their section.
  {
    const def = (r) => fs.readFileSync(path.join(plugin, 'agents', `${r}.md`), 'utf8')
    const cmdDef = def('batch-command'), cmdSec = section('Command')
    const RULES = ['as a single Bash call|as one Bash call', 'no `; echo \\$\\?`, no `2>&1`, no pipe', 'in the foreground with that timeout', 'character for character', 'exits 65', 'Run it once', "the Bash tool's exit code", 'never read from the output', 'the last line it printed, exactly as printed', 'no note, no second line, no code fence', 'How the script reads it', 'a note on a line of its own']
    const miss = RULES.filter((x) => !new RegExp(x).test(cmdDef) || !new RegExp(x).test(cmdSec))
    const reading = ['batch-reader', 'batch-builder', 'batch-gater', 'batch-runner'].filter((r) => !/batch-runbook '<section>'/.test(def(r)))
    check(`the command role's definition holds the Command section's rules and reads no runbook; the other roles read theirs (missing: ${[...miss, ...reading.map((r) => `${r} reads none`)].join(', ') || 'none'})`, !miss.length && !reading.length && !/batch-runbook|Section:/.test(cmdDef) && /owner's copy/.test(cmdSec))
  }

  // A long command goes in the background and is checked on before the prompt cache lapses: the sections and the agents
  // that build, fix and repair say so, and Build says how, with commands that work and the guard passes.
  {
    const def = (r) => fs.readFileSync(path.join(plugin, 'agents', `${r}.md`), 'utf8')
    const build = section('Build'), texts = { Build: build, Fix: section('Fix'), Repair: section('Repair'), 'batch-builder.md': def('batch-builder'), 'batch-gater.md': def('batch-gater') }
    const RULE = [/may run over three minutes/, /in the background/, /at least every four minutes until it ends/, /isn't finished until the command has ended and you have read its result/, /[Nn]ever commit, push or return on a run you haven't read/]
    const miss = Object.entries(texts).flatMap(([k, t]) => [...RULE, ...(k === 'Build' ? [] : [/Build[^\n]*, A long command,/])].filter((x) => !x.test(t)).map((x) => `${k}: ${x.source}`))
    check(`the Build, Fix and Repair sections and the builder's and gater's agent files say how a long command is run (${miss.length} missing${miss.length ? ': ' + miss.slice(0, 3).join(' | ') : ''})`, !miss.length)
    const how = (/\*\*A long command:\*\*[\s\S]*/.exec(build) || [''])[0]
    const [start, look] = [/`(<command>;[^`]*)`/, /`(for [^`]*<output file>[^`]*)`/].map((x) => (x.exec(how) || [])[1] || '')
    check('  Build says how: with run_in_background, and no tool the two agents lack', /`run_in_background`/.test(how) && ['batch-builder', 'batch-gater'].every((r) => /^tools: Bash,/m.test(def(r))) && !/Monitor|TaskOutput|BashOutput/.test(how))
    check('  its commands pass the guard, for both', !!start && !!look && ['builder', 'gater'].every((r) => [start.replace('<command>', 'cargo test -p engine'), look.replaceAll('<output file>', '/x/tasks/b1.output')].every((c) => guardPasses(c, r))))
    const dir = fs.mkdtempSync(path.join(require('os').tmpdir(), 'batch-long-')), out = path.join(dir, 'out')
    try {
      const ran = start ? spawnSync('bash', ['-c', start.replace('<command>', '(printf "no newline"; exit 3)')], { encoding: 'utf8' }) : { stdout: '' }
      fs.writeFileSync(out, `${ran.stdout}\n[a line the tool adds]\n`)
      const saw = look ? spawnSync('bash', ['-c', look.replaceAll('<output file>', out)], { encoding: 'utf8', timeout: 5000 }) : { stdout: '' }
      check("  and they work: the command's own exit is kept, and the check sees it at once", ran.status === 3 && saw.status === 0 && /ended: exit 3\n/.test(saw.stdout))
    } finally { fs.rmSync(dir, { recursive: true, force: true }) }
  }

  // The README's commands list is the plugin's bin/, both ways.
  {
    const readme = fs.readFileSync(path.join(plugin, 'README.md'), 'utf8')
    const list = (readme.split('**Commands on the Bash `PATH`:**')[1] || '').split('\n## ')[0]
    const listed = new Set([...list.matchAll(/`(batch-[a-z-]+)`/g)].map((m) => m[1]))
    const bins = fs.readdirSync(path.join(plugin, 'bin')).filter((f) => f.startsWith('batch-'))
    const odd = [...bins.filter((b) => !listed.has(b)), ...[...listed].filter((b) => !bins.includes(b)).map((b) => `${b} (no such script)`)]
    check(`the README lists every command in bin/, and no other (${odd.join(', ') || 'ok'})`, bins.length > 20 && !odd.length)
  }

  // The plugin's scripts this file runs, as its own text names them: a change to one has to run this file, and the rule
  // for workflow scripts lists them. The same for each shell test: a change to a script it runs itself has to run that
  // test. One it reaches through another script isn't looked for.
  {
    const picked = (file) => spawnSync(path.join(__dirname, 'affected.sh'), ['--list', file], { encoding: 'utf8' }).stdout.split('\n')
    const picks = (f, t) => picked(`plugins/batch/${f}`).some((x) => [t, 'tests/batch/run.sh'].includes(x))
    const ranHere = [...new Set([...fs.readFileSync(__filename, 'utf8').matchAll(/'(bin|hooks)', '(batch-[\w.-]+)'/g)].map((m) => `${m[1]}/${m[2]}`))]
    const rule = fs.readFileSync(path.join(__dirname, '..', '..', '.claude', 'rules', 'workflow-scripts.md'), 'utf8')
    const odd = ranHere.filter((f) => !rule.includes(`\`${f.split('/')[1]}\``) || !picks(f, 'workflow.cjs'))
    check(`affected.sh and .claude/rules/workflow-scripts.md know each real script this file runs (${ranHere.length} run; missing: ${odd.join(', ') || 'none'})`, ranHere.length >= 5 && !odd.length)

    // A shell test runs a real script by its path under env.sh's $root (the plugin's bin/), $plugin or any other path to
    // plugins/batch, by its bare name with $root on the PATH, or from its own copy of the whole plugin. A script the test
    // wrote itself (> its path) is a fake, and what a test of the guard hands it is a bare name: neither counts. Any other
    // use of the two folders is unread ($root named as $plugin/bin), a brace list or a glob of scripts too, and fails the
    // check, so a new way to run a script isn't missed; a grep over a folder only reads it.
    const scripts = ['bin', 'hooks'].flatMap((d) => fs.readdirSync(path.join(plugin, d)).filter((f) => f.startsWith('batch-')).map((f) => `${d}/${f}`))
    const END = '(?![^\\s;&|()<>`])'
    const scriptsOf = (sh) => {
      let text = sh.replace(/^\s*#.*$/gm, '').replace(/["']/g, '').replace(/\$\{(\w+)\}?/g, (_, name) => `$${name}`)
      for (const [, fake] of text.matchAll(/(?<!>)> *(\S+\/batch-[\w.-]+)/g)) text = text.replaceAll(fake, '')
      text = text.replace(/>> *\S+/g, '').replace(/[^\s=:;&|<>(]*\/plugins\/batch(?![\w-])/g, () => '$plugin')
        .replace(/\$root\b/g, () => '$plugin/bin').replace(/\/bin\/\.\.\//g, '/')
      // cp -R names the copy, or the folder it goes into.
      for (const [, to] of text.matchAll(/\bcp -[rR] \$plugin ([^\s;&|]+)/g)) {
        for (const d of ['bin', 'hooks']) for (const copy of [to, path.posix.join(to, 'batch')]) text = text.replaceAll(`${copy}/${d}`, () => `$plugin/${d}`)
      }
      const onPath = /\bPATH=\S*\$plugin\/bin\b/.test(text)
      const runs = scripts.filter((f) => new RegExp(`\\$plugin/${f}${END}`).test(text)
        || (onPath && f.startsWith('bin/') && new RegExp(`(?<![\\w./$-])${f.slice(4)}(?![\\w./-])`).test(text)))
      const unread = text.replace(/\bcp -[rR] \$plugin |\bPATH=\S+|\broot=\$plugin\/bin\b|\bgrep\b.*/g, '')
        .match(new RegExp(`\\$plugin(?!/(${scripts.join('|')})${END}|/(?!bin\\b|hooks\\b)\\w)\\S*`, 'g')) || []
      return { runs, unread }
    }
    // Lines a test may hold: the scripts each runs, or that it is named as unread.
    const LINES = [
      ['"$root/batch-id"', 'bin/batch-id'],
      ['"${root}"/batch-id', 'bin/batch-id'],
      ['cp "$root"/batch-panel "$root"/batch-next "$tmp/bin/"', 'bin/batch-next bin/batch-panel'],
      ['cp "$root"/batch-{id,tally} "$tmp/bin/"', 'unread'],
      ['cp "$root"/{batch-id,batch-tally} "$tmp/bin/"', 'unread'],
      ['cp "$root"/batch-l* "$tmp/bin/"', 'unread'],
      ['"$here/../../plugins/batch/bin/batch-tally"', 'bin/batch-tally'],
      ['"$top/plugins/batch/bin/batch-tally"', 'bin/batch-tally'],
      ['cp -R "$plugin" "$tmp/plug"; "$tmp/plug/hooks/batch-step.sh"', 'hooks/batch-step.sh'],
      ['cp -R "$plugin" "$tmp/"; "$tmp/batch/bin/batch-tally"', 'bin/batch-tally'],
      ['PATH=$root:$PATH; batch-id', 'bin/batch-id'],
      ['echo x >"$tmp/bin/batch-gh"; "$tmp/bin/batch-gh"', ''],
      ["check builder 2 'batch-land 1'", ''],
    ]
    const misread = LINES.filter(([line, want]) => { const { runs, unread } = scriptsOf(line); return (unread.length ? 'unread' : runs.join(' ')) !== want }).map(([line]) => line)
    check(`the scripts a line of a shell test runs are read, or named as unread (misread: ${misread.join(' | ') || 'none'})`, !misread.length)
    const tests = fs.readdirSync(__dirname).filter((f) => f.endsWith('.sh') && !['affected.sh', 'env.sh', 'run.sh'].includes(f))
    let pairs = 0
    const lost = tests.flatMap((t) => {
      const { runs, unread } = scriptsOf(fs.readFileSync(path.join(__dirname, t), 'utf8'))
      pairs += runs.length
      const namesake = scripts.find((f) => path.basename(f, '.sh') === `batch-${path.basename(t, '.sh')}`)
      return [...runs.filter((f) => !picks(f, t)).map((f) => `${t} for ${f}`), ...unread.map((x) => `what ${t} runs by ${x}`), ...(namesake && !runs.includes(namesake) ? [`that ${t} runs ${namesake}`] : [])]
    })
    check(`affected.sh knows each real script a shell test runs (${pairs} pairs in ${tests.length} tests; missing: ${lost.join(', ') || 'none'})`, tests.length > 20 && !lost.length)
    const unheld = tests.filter((t) => ![t, 'workflow.cjs'].every((x) => picked(`tests/batch/${t}`).includes(x)))
    check(`a changed shell test picks itself and this file, which reads what it runs (not: ${unheld.join(', ') || 'none'})`, !unheld.length)
  }

  // The payloads every run above sent: the scripts' own check (lib/common.py, payload) takes each, so the workflow's
  // CRC-32 and the scripts' agree, on ASCII, multi-byte UTF-8 and emoji (the hostile title's "café ✓ 😀").
  {
    const os = require('os')
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'batch-sum-'))
    fs.writeFileSync(path.join(dir, 'batch.env'), 'BATCH_GATE=true\n')
    const py = 'import json, sys\nsys.path.insert(0, sys.argv[1])\nfrom common import payload\nbad = []\nfor l, b, s in json.load(sys.stdin):\n    try:\n        payload(b, s)\n    except Exception as e:\n        bad.append(f"{l}: {e}")\nprint(json.dumps(bad))'
    // From a file, not `input`: past the socket's 8 KB buffer, macOS sometimes loses the end of a socket's input, and
    // the script then waits on it for ever.
    const sent = path.join(dir, 'payloads.json')
    fs.writeFileSync(sent, JSON.stringify(payloads))
    const stdin = fs.openSync(sent)
    const v = spawnSync('python3', ['-I', '-c', py, path.join(plugin, 'lib')], { stdio: [stdin, 'pipe', 'pipe'], encoding: 'utf8', env: { ...process.env, BATCH_ROOT: dir, BATCH_SETTINGS: path.join(dir, 'batch.env') } })
    fs.closeSync(stdin)
    let bad = ['the check did not run: ' + (v.stderr || '').trim()]
    try { bad = JSON.parse(v.stdout) } catch {}
    const texts = payloads.map(([, b]) => Buffer.from(b, 'base64').toString('utf8'))
    const kinds = new Set(payloads.map(([l]) => l.split(/[ #]/)[0]))
    check(`the scripts' sum check passes every payload the runs sent (${payloads.length}; ${bad.slice(0, 3).join(' | ') || 'ok'})`,
      payloads.length > 50 && !bad.length && ['ask', 'split', 'merge', 'round', 'jev'].every((k) => kinds.has(k)))
    check('among them ASCII, multi-byte UTF-8 and emoji', texts.some((t) => /^[\x00-\x7f]*$/.test(t)) && texts.some((t) => /é/.test(t) && /✓/.test(t)) && texts.some((t) => /😀/.test(t)))
    const corrupt = [payloads[0][0], payloads[0][1].replace(/^./, (c) => (c === 'e' ? 'f' : 'e')), payloads[0][2]]
    const w = spawnSync('python3', ['-I', '-c', py, path.join(plugin, 'lib')], { input: JSON.stringify([corrupt]), encoding: 'utf8', env: { ...process.env, BATCH_ROOT: dir, BATCH_SETTINGS: path.join(dir, 'batch.env') } })
    check('and refuses one with a character changed', /match its --sum/.test(w.stdout))
    fs.rmSync(dir, { recursive: true, force: true })
  }
  // batch-land's verdicts, three ways: the LANDS table above (what the fakes answer) against batch-land's header table,
  // both ways; and real batch-land runs, against a fake gh, through the workflow's own LAND schema and readers (its
  // schema block, evaluated from the source), so neither the table nor the readers can drift from what it prints.
  {
    const os = require('os')
    const block = (/\/\/ --- schemas -+\n([\s\S]*?)\n\/\/ --- small concurrency helpers/.exec(src) || [])[1] || ''
    const W = new Function(`${block}\nreturn { LAND, HOLD, fits, landWord, holdWord, passedWord, jsonHead }`)()
    const landSrc = fs.readFileSync(path.join(plugin, 'bin', 'batch-land'), 'utf8')
    const header = landSrc.split('\n').slice(0, (landSrc.split('\n').findIndex((x) => !x.startsWith('#') && x.trim())) || 0)
    const rows = []
    let ex = null
    for (const line of header) {
      const m = /^#\s+(\d+)?\s+([a-z][a-z-]+)\s+(done|retry|review|merge-main|fix|owner|wait|stop)\s/.exec(line)
      if (!m) continue
      if (m[1]) ex = +m[1]
      rows.push(`${ex} ${m[2]} ${m[3]}`)
    }
    const table = Object.entries(LANDS).map(([c, [e, n]]) => `${e} ${c} ${n}`)
    const onlyHeader = rows.filter((x) => !table.includes(x)), onlyTable = table.filter((x) => !rows.includes(x))
    check(`the LANDS table is batch-land's header table, both ways (${rows.length} rows; only in the header: ${onlyHeader.join(', ') || 'none'}; only here: ${onlyTable.join(', ') || 'none'})`, rows.length >= 18 && !onlyHeader.length && !onlyTable.length)

    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'batch-land-'))
    spawnSync('git', ['init', '-q', dir])
    fs.writeFileSync(path.join(dir, 'batch.env'), '')
    const gh = path.join(dir, 'gh')
    fs.writeFileSync(gh, `#!/usr/bin/env bash
case "$1 $2" in
"pr view") q=''; while (($#)); do [[ $1 == --jq ]] && q=$2; shift; done
    if [[ -n $q ]]; then jq -r "$q" "$FIX/view.json"; else cat "$FIX/view.json"; fi ;;
"repo view") echo main ;;
"api --paginate") cat "$FIX/files.json" ;;
esac
exit 0
`, { mode: 0o755 })
    const env = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith('BATCH_')))
    Object.assign(env, { FIX: dir, BATCH_GH: gh, BATCH_ROOT: dir, BATCH_SETTINGS: path.join(dir, 'batch.env'), BATCH_STATE: path.join(dir, 'state'),
      BATCH_LAND_CALL_S: '5', BATCH_LAND_WAIT_S: '60', BATCH_LAND_POLL_S: '1', BATCH_LAND_SETTLE_S: '1' })
    const sha = '0123456789'.repeat(4)
    const check1 = (c) => ({ __typename: 'CheckRun', name: 'build', workflowName: 'ci', status: c === 'RUNNING' ? 'IN_PROGRESS' : 'COMPLETED', conclusion: c === 'RUNNING' ? '' : c, startedAt: '2026-01-01T00:00:00Z' })
    const view = (o = {}) => ({ number: 9, state: 'OPEN', headRefOid: sha, headRefName: '9-batch-2026-01-02-1', baseRefName: 'main', isDraft: true, mergeable: 'MERGEABLE', mergeStateStatus: 'BLOCKED', autoMergeRequest: null, statusCheckRollup: [check1(o.check || 'SUCCESS')], ...o.v })
    // The land command's stub: it runs until $FIX/release is there (2 minutes at most), then exits $FIX/exit.
    fs.writeFileSync(path.join(dir, 'landcmd'), '#!/usr/bin/env bash\nfor ((i = 0; i < 1200; i++)); do [[ -e $FIX/release ]] && break; sleep 0.1; done\nexit "$(cat "$FIX/exit")"\n', { mode: 0o755 })
    const cmd = (wait) => ({ BATCH_LAND: 'command', BATCH_LAND_CMD: path.join(dir, 'landcmd'), BATCH_LAND_EXITS: '7=fix', BATCH_LAND_WAIT_S: String(wait) })
    const landRun = (args, o = {}) => {
      fs.writeFileSync(path.join(dir, 'view.json'), JSON.stringify(view(o)))
      fs.writeFileSync(path.join(dir, 'files.json'), JSON.stringify((o.files || ['src/x.rs']).map((filename) => ({ filename }))))
      for (const [k, v] of Object.entries(o.prep || {})) fs.writeFileSync(path.join(dir, k), String(v))
      if (o.started) {
        const r = spawnSync('python3', ['-I', path.join(plugin, 'lib', 'landrun.py'), 'start', '9', sha, view().headRefName], { cwd: dir, env: { ...env, ...o.env }, encoding: 'utf8' })
        if (!/"state": "running"/.test(r.stdout)) return { exit: r.status, out: `landrun.py start: ${r.stdout}${r.stderr}` }
      }
      const p = spawnSync(path.join(plugin, 'bin', 'batch-land'), args, { cwd: dir, env: { ...env, ...o.env }, encoding: 'utf8', timeout: 30000 })
      return { exit: p.status, out: (p.stdout || '').trim() }
    }
    const lands = [
      [[], {}, 'usage'], [['9', 'xyz'], {}, 'usage'],
      [['9', sha], { v: { state: 'MERGED' } }, 'merged'], [['9', sha], { v: { state: 'MERGED', headRefOid: OTHER } }, 'merged-unreviewed'],
      [['9', sha], { v: { state: 'CLOSED' } }, 'closed'], [['9', sha], { v: { baseRefName: 'release' } }, 'wrong-base'],
      [['9', sha], { v: { headRefOid: OTHER } }, 'head-moved'], [['9', sha], { v: { mergeable: 'CONFLICTING' } }, 'conflict'],
      [['9', sha], { v: { mergeStateStatus: 'BEHIND' } }, 'behind'], [['9', sha], { check: 'FAILURE' }, 'check-failed'],
      [['9', sha], { check: 'RUNNING' }, 'pending'], [['9', sha], { check: 'SKIPPED' }, 'no-checks'],
      [['9', sha], { files: ['.github/workflows/x.yml'] }, 'owner-paths'], [['9', sha], { v: { headRefName: 'feature/x' } }, 'not-batch'],
      // BATCH_LAND=command: a run already going, and still going when the wait ends; released, its exit 7 is fix; then
      // one batch-land starts itself, whose exit names nothing. batch-land's wait counts its gate, so on a loaded machine
      // the gate can use up a wait this short, and pending is then the right answer. So the first run is started here,
      // through lib/landrun.py: a call that finds a run skips the gate (head and base null) and answers running at any
      // speed. land.sh holds the running answer of the call that starts the run.
      [['9', sha], { env: cmd(2), prep: { exit: 7 }, started: true }, 'running'],
      [['9', sha], { env: cmd(30), prep: { release: '' } }, 'command-fix'], [['9', sha], { env: cmd(30), prep: { exit: 9 } }, 'command-failed'],
    ]
    const off = []
    const causes = new Set()
    for (const [args, o, want] of lands) {
      const { exit, out } = landRun(args, o)
      // Read as the script reads it: jsonHead on the last line.
      const v = W.jsonHead(out.split('\n').pop())
      const row = v && LANDS[v.cause]
      const asked = args.length === 2 && /^[0-9a-f]{40}$/.test(args[1])
      const why = !v ? `no JSON (${out.slice(-120)})` : !W.fits(v, W.LAND) ? 'off the LAND schema' : v.cause !== want ? `cause ${v.cause} (${v.reason})` : v.exit !== exit ? `exit ${v.exit} printed, ${exit} returned`
        : !row || row[0] !== v.exit || row[1] !== v.next || !row[2].includes(v.merged) ? `not LANDS' ${v.cause}: ${v.exit} ${v.next} ${v.merged}`
          : (v.next === 'done') !== (v.merged === true) ? 'done and merged disagree'
            : asked !== !!W.landWord(v, 9, sha, exit) ? `landWord ${asked ? 'refuses' : 'takes'} it` : W.landWord(v, 12, sha, exit) || W.landWord(v, 9, OTHER, exit) ? 'landWord takes it for another PR or sha'
              : W.landWord(v, 9, sha, exit === 0 ? 8 : 0) ? 'landWord takes it relayed with another exit' : ''
      if (why) off.push(`${args.join(' ') || '(no args)'} ${want}: ${why}`)
      if (v) causes.add(v.cause)
    }
    check(`real batch-land lines fit LAND, LANDS and landWord, done with merged, at the exit relayed (${lands.length} runs; ${off.join(' | ') || 'ok'})`, !off.length && causes.size === 16)
    // [scene, args, exit, state, held, head]: the real --hold's last line fits HOLD, and holdWord takes it, at the exit
    // it gave, for that PR and sha only.
    const holds = [[{}, [sha], 0, 'OPEN', true, sha], [{}, [], 0, 'OPEN', true, sha], [{}, ['--keep-passed'], 0, 'OPEN', true, sha], [{ v: { state: 'MERGED' } }, [sha], 0, 'MERGED', false, sha],
      [{ v: { state: 'MERGED', headRefOid: OTHER } }, [sha], 0, 'MERGED', false, OTHER], [{ v: { state: 'CLOSED' } }, [sha], 0, 'CLOSED', false, sha]]
    const hoff = []
    for (const [o, at, want, state, held, head] of holds) {
      const { exit, out } = landRun(['--hold', '9', ...at], o)
      const v = W.jsonHead(out.trim().split('\n').pop()), given = at[0] === sha ? sha : ''
      const w = v && W.fits(v, W.HOLD) && W.holdWord(v, 9, given, exit)
      if (exit !== want || !w || w.state !== state || w.held !== held || w.head !== head || w.base !== 'main' || W.holdWord(v, 12, given, exit) || W.holdWord(v, 9, given ? '' : sha, exit) || W.holdWord(v, 9, given, exit ? 0 : 1)) {
        hoff.push(`${state}${given ? '' : ` (${at[0] || 'no sha'})`}: exit ${exit}, ${JSON.stringify(w)} from ${JSON.stringify(out)}`)
      }
    }
    for (const [setting, want] of [['0', 'draft'], ['1', 'ready']]) {
      const { exit, out } = landRun(['--passed', '9'], { env: { BATCH_PASSED_READY: setting } })
      if (exit !== 0 || W.passedWord(out, 9) !== want || W.passedWord(out, 12)) hoff.push(`BATCH_PASSED_READY=${setting}: exit ${exit}, ${JSON.stringify(W.passedWord(out, 9))} from ${JSON.stringify(out)}`)
    }
    check(`real batch-land --hold and --passed lines read as holdWord and passedWord take them, for that PR only, a passed one ready or a draft as the setting has it (${hoff.join(' | ') || 'ok'})`, !hoff.length)
    fs.rmSync(dir, { recursive: true, force: true })
  }

  // A step whose agent() call rejects (structured output that never validated, an agent that kept stalling) is a dead
  // step: logged, and the round still finishes, holds what it should and records itself.
  ;({ r, calls, logs } = await run({ throws: { land: 1 } }))
  check('a Land step that throws is a dead step: logged, held, and the round recorded', r.outcome === 'escalated' && r.draft && r.reasons[0] === 'it did not land: the step died' && count2(calls, 'draft') === 1 && r.recorded && logs.includes('land failed: land: structured output failed validation five times'))
  ;({ r } = await run({ throws: { land: 1 }, holdSays: 'MERGED' }))
  check('and one that merged before it threw is a merge', r.outcome === 'merged' && r.recorded)
  ;({ r, calls, logs } = await run({ landAlways: 9, throws: { draft: 2 } }))
  check("a hold that throws twice says don't merge it, and the round is recorded", r.outcome === 'escalated' && count2(calls, 'draft') === 2 && r.reasons.includes("the PR couldn't be turned back into a draft with auto-merge off: don't merge it") && r.recorded && logs.filter((x) => /^draft failed: /.test(x)).length === 2)
  ;({ r, calls, logs } = await run({ ...boss, throws: { 'answers r1': 2 }, answerSeq: [[2]] }))
  check('an answers read that throws is a dead read: logged, and the next read still joins what was answered', r.outcome === 'merged' && JSON.stringify(r.merged) === '[1,2,3]' && r.recorded && logs.some((x) => /^answers r1 failed: /.test(x)) && logs.some((x) => /^the panel's answers couldn't be read/.test(x)))
  ;({ r, calls } = await run({ throws: { ledger: 2 } }))
  check('a ledger that throws escalates, recorded', r.outcome === 'escalated' && has(r, /the ledger step died/) && count2(calls, 'ledger') === 2 && r.recorded)
  ;({ r, calls } = await run({ landing: [42], throws: { 'hold 42': 2 } }))
  check('a held marker that throws stops nothing', r.outcome === 'merged' && count2(calls, 'hold 42') === 2 && r.recorded)
  ;({ r } = await run({ throws: { round: 2 } }))
  check('a round record that throws twice gives the result, unrecorded', r.outcome === 'merged' && r.recorded === false)

  // Reading a relayed line (jsonHead): one JSON object or array starting the last line, then nothing, or whitespace and
  // a note with no bracket in it. Held three ways: a table, seeded random lines against a brute-force reference, and
  // through the script itself with a note on each command step's answer.
  const schemasOf = (text) => new Function(`${(/\/\/ --- schemas -+\n([\s\S]*?)\n\/\/ --- small concurrency helpers/.exec(text) || [])[1] || ''}\nreturn { jsonHead, landWord, SHA_RE }`)()
  // headRef: the reference. No string handling of its own: JSON.parse on every prefix that ends in a closing bracket,
  // the first that parses being where the value ends (a proper prefix of an object or array never parses).
  const headRef = (line) => {
    const s = String(line == null ? '' : line).trim()
    if (s[0] !== '{' && s[0] !== '[') return null
    for (let i = 0; i < s.length; i++) {
      if (s[i] !== '}' && s[i] !== ']') continue
      let v
      try { v = JSON.parse(s.slice(0, i + 1)) } catch { continue }
      const tail = s.slice(i + 1)
      return tail && (!/^\s/.test(tail) || /[[\]{}]/.test(tail)) ? null : v
    }
    return null
  }
  const ANS = { answered: [12, 15] }, AT = JSON.stringify(ANS)
  const LV = { merged: true, next: 'done', cause: 'merged', exit: 0, held: false, reason: 'merged at abc', pr: 9, reviewed: 'a'.repeat(40), head: 'a'.repeat(40), base: 'main' }, LT = JSON.stringify(LV)
  const HEADS = [
    ['exact line', AT, ANS], ['the lens failure: a note after it', `${AT} Note: 2 of the 3 asked were answered.`, ANS], ['note after a tab', `${AT}\tdone`, ANS],
    ['trailing spaces', `${AT}   `, ANS], ['trailing CR (CRLF output)', `${AT}\r`, ANS], ['leading spaces', `   ${AT}`, ANS], ['leading BOM', `\uFEFF${AT}`, ANS],
    ['leading no-break space', `\u00A0${AT}`, ANS], ['land verdict, a note in parentheses', `${LT} (exit 0, merged)`, LV], ['land verdict, a plain note', `${LT} — the PR merged.`, LV],
    ['text before: $ prompt', `$ ${AT}`, null], ['text before: out:', `out: ${AT}`, null], ['text before: a label', `answers: ${AT}`, null], ['inline code backticks', '`' + AT + '`', null],
    ['a code fence on the line', '```json ' + AT, null], ['a lone code fence', '```', null], ['two values, adjacent', `${AT}{"answered":[1]}`, null], ['two values, spaced', `${AT} {"answered":[1]}`, null],
    ['a correction holding JSON', `${AT} Correction: {"answered":[12]}`, null], ['a bracket in the note', `${AT} Note: see [1]`, null], ['a note glued on', `${AT}Note`, null],
    ['a comma after the value', `${AT}, more`, null], ['an extra closing brace', `${AT}}`, null], ['a string holding }', '{"why":"a } in it","answered":[1]}', { why: 'a } in it', answered: [1] }],
    ['a string holding } then a note', '{"why":"a } in it"} Note', { why: 'a } in it' }], ['an escaped quote then }', '{"why":"say \\"}\\" here"} x', { why: 'say "}" here' }],
    ['a string ending in an escaped backslash', '{"p":"C:\\\\"} x', { p: 'C:\\' }], ['an escaped backslash, quote and brace', '{"p":"\\\\\\"}"} x', { p: '\\"}' }],
    ['\\u escapes', '{"t":"\\u007d\\u0022"} n', { t: '}"' }], ['non-ASCII', '{"why":"conflit résolu ✓ 😀 }"} n', { why: 'conflit résolu ✓ 😀 }' }], ['U+2028 in a string', '{"t":"a\u2028b"}', { t: 'a\u2028b' }],
    ['nested', '{"a":{"b":[{"c":[[]]}]}} n', { a: { b: [{ c: [[]] }] } }], ['500 deep', '['.repeat(500) + ']'.repeat(500) + ' n', JSON.parse('['.repeat(500) + ']'.repeat(500))],
    ['a top-level array', '[1,2] n', [1, 2]], ['a top-level number', '42 Note', null], ['a top-level string', '"x" Note', null], ['true', 'true', null], ['null', 'null', null],
    ['cut short', '{"answered":[12,15', null], ['cut short in a string', '{"why":"half', null], ['mismatched brackets', '{"a":[1}', null], ['a mismatched closer', '{"a":1] n', null],
    ['a trailing comma', '{"a":1,} n', null], ['single quotes', "{'a':1} n", null], ['NaN', '{"a":NaN} n', null], ['a raw tab in a string', '{"a":"x\ty"}', null],
    ['empty', '', null], ['only spaces', '   ', null], ['undefined', undefined, null], ['a duplicate key (the last wins)', '{"merged":false,"merged":true}', { merged: true }],
    ['__proto__ stays an own key', '{"__proto__":{"x":1}} n', JSON.parse('{"__proto__":{"x":1}}')],
  ]
  // headFails: how a reader parts from the table and from the reference on seeded random lines, as a list of messages.
  const same2 = (a, b) => JSON.stringify(a) === JSON.stringify(b)
  const headFails = (reader, n = 20000) => {
    const out = []
    for (const [name, line, want] of HEADS) {
      let got
      try { got = reader(line) } catch (e) { got = `threw ${e.message}` }
      if (!same2(got, want) || !same2(headRef(line), want)) out.push(`${name}: ${JSON.stringify(got)}`)
    }
    let seed = 20261210
    const rnd = (k) => { seed = (seed * 1103515245 + 12345) & 0x7fffffff; return seed % k }
    const CH = ['a', ' ', '"', '\\', '}', '{', '[', ']', ',', ':', 'é', '😀', '\u2028', '\n', '\t', 'u', '0']
    const rstr = () => Array.from({ length: rnd(8) }, () => CH[rnd(CH.length)]).join('')
    const rval = (d) => {
      const k = rnd(d > 3 ? 4 : 7)
      if (k === 0) return rnd(1000) - 500
      if (k === 1) return rstr()
      if (k === 2) return [true, false, null][rnd(3)]
      if (k === 3) return rnd(2) ? 1.5e-3 : -0
      if (k === 4) return Array.from({ length: rnd(4) }, () => rval(d + 1))
      return Object.fromEntries(Array.from({ length: rnd(4) }, () => [rstr(), rval(d + 1)]))
    }
    const TAILS = ['', ' ', NOTE, ' Note: {"x":1}', '{}', ' [1]', 'x', '\t(ok)', ' }', ',', ' "q"']
    const LEADS = ['', ' ', '\uFEFF', '$ ', 'x', '`']
    let took = 0
    for (let t = 0; t < n && out.length < 5; t++) {
      const at = seed
      const v = rnd(2) ? Object.fromEntries(Array.from({ length: rnd(4) }, () => [rstr(), rval(1)])) : Array.from({ length: rnd(4) }, () => rval(1))
      let line = LEADS[rnd(LEADS.length)] + JSON.stringify(v) + TAILS[rnd(TAILS.length)]
      if (rnd(10) === 0) line = line.slice(0, rnd(line.length + 1))
      if (rnd(10) === 0) { const i = rnd(line.length + 1); line = line.slice(0, i) + CH[rnd(CH.length)] + line.slice(i) }
      let got
      try { got = reader(line) } catch (e) { got = `threw ${e.message}` }
      const want = headRef(line)
      if (want !== null) took++
      if (!same2(got, want)) out.push(`seed ${at}: ${JSON.stringify(line)} gave ${JSON.stringify(got)}, the reference ${JSON.stringify(want)}`)
    }
    if (n && took < n / 10) out.push(`only ${took} of ${n} random lines were taken: the generator lost its spread`)
    return out
  }
  const SW = schemasOf(src)
  const headOff = headFails(SW.jsonHead)
  check(`jsonHead takes what the table says, and agrees with the reference on 20,000 seeded random lines (${HEADS.length} rows; ${headOff.join(' | ') || 'ok'})`, !headOff.length)
  {
    let tails = []
    SW.jsonHead(`${AT}${NOTE}`, (t) => tails.push(t))
    SW.jsonHead(AT, (t) => tails.push(t))
    SW.jsonHead(`${AT} [1]`, (t) => tails.push(t))
    check('it says when it dropped a note, and only then', JSON.stringify(tails) === JSON.stringify([NOTE]))
  }

  // Through the script: a note after any command step's JSON (or its id) changes nothing, not even
  // the number of calls, and the lenient read is logged.
  const JSON_STEPS = new Set(['settings', 'select', 'scope', 'leftovers', 'answers r', 'ask #', 'split #', 'integration branch', 'merge #', 'ledger', 'remove branch', 'remove merged', 'free worktree', 'sync r', 'merge main', 'ci', 'land', 'parents', 'jev', 'batch id', 'draft', 'hold', 'round', 'slices', 'slices r', 'gate', 'pr check', 'pr hold', 'owner check'])
  const kindOf = (l) => l.replace(/#\d+$/, '#').replace(/ r\d+$/, ' r').replace(/^jev (?!check).*/, 'jev').replace(/^hold \d+$/, 'hold')
  {
    const off = [], logged = new Set(), jsonLabels = new Set(), tried = new Set()
    const sig = (x) => JSON.stringify([x.r.outcome, x.r.merged, x.r.reasons, x.r.cleanup, x.r.answers_unread, x.calls])
    for (const [o, args] of [[{}, {}], [{ ...boss, answerSeq: [[2]] }, {}], [{ landSeq: [4, 0], landing: [42], findings: true }, {}], [{ deaths: { land: 1 }, holdSays: 'MERGED' }, {}],
      [{}, { issues: [100] }], [{ parts: { 1: ['a', 'b'] }, conflict: 2 }, {}], [{ order: [1], stuck: 1 }, {}], [{ landAlways: 9 }, {}], [{}, { land: false }], [{ mainSeq: ['conflict'], ciSeq: ['pending', 'pass'] }, {}], [{ prCheckSeq: [{ ok: false, draft: false, why: "it isn't a draft" }] }, {}], [FREES, { land: false }]]) {
      const base = await run(o, args)
      const labels = [...new Set(base.seen.filter((x) => x.opts.agentType === 'batch:batch-command').map((x) => x.label))]
      for (const l of labels) {
        tried.add(kindOf(l))
        const noted = await run({ ...o, trail: { [l]: NOTE } }, args)
        if (sig(noted) !== sig(base)) off.push(`${l} in ${JSON.stringify(o)}: ${noted.r.outcome}, ${noted.calls.length} calls, not ${base.r.outcome}, ${base.calls.length}`)
        if (JSON_STEPS.has(kindOf(l))) jsonLabels.add(l)
        if (noted.logs.includes(`relay for ${l} carried extra text`)) logged.add(l)
      }
    }
    const missed = [...JSON_STEPS].filter((k) => !tried.has(k))
    // In some scenario a step is dead (a scenario's deaths): each JSON step's note is logged in at least one other.
    const unlogged = [...jsonLabels].filter((l) => !logged.has(l))
    const stray = [...logged].filter((l) => !jsonLabels.has(l))
    check(`a note after any command step's answer changes nothing, calls included (${tried.size} kinds of step; ${off.slice(0, 3).join(' | ') || 'ok'}; never tried: ${missed.join(', ') || 'none'})`, !off.length && !missed.length)
    check(`and each JSON read that dropped a note says so, and no other step (${[...unlogged, ...stray.map((l) => `${l} (not JSON)`)].join(', ') || 'ok'})`, !unlogged.length && !stray.length)
  }
  ;({ r, calls } = await run({ ...boss, answerSeq: [[2]], trail: { 'answers r1': ' Note: see [1]' } }))
  check('a note with a bracket in it is no answer: a dead read, asked again, and nothing joins on it', count2(calls, 'answers r1') === 2 && calls.includes('answers r2') && JSON.stringify(r.merged) === '[1,3]')
  ;({ r, calls } = await run({ raw: { settings: { exit: 0, out: `${JSON.stringify({ jev: true, gate: 'make check', worktrees: '/wt', preflight: '', pr_title: '', land_asks: 12, problems: [], jev_ok: true, landing: [], preflight_ok: null })}\nNote: the settings are fine.` } } }))
  check('a note on a line of its own is no answer: the last line is the contract', r.outcome === 'failed' && r.step === 'settings' && count2(calls, 'settings') === 2)
  ;({ r, logs } = await run({ id: { exit: 0, out: '2026-12-05-1 Note: claimed.' } }))
  check('a batch id with a note after it is the id, and the note logged', r.batch === '2026-12-05-1' && r.outcome === 'merged' && logs.includes('relay for batch id carried extra text'))
  ;({ r } = await run({ id: { exit: 0, out: '2026-12-05-1x' } }))
  check('an id glued to more is no id', r.outcome === 'failed' && r.step === 'batch id')
  ;({ r, logs } = await run({}))
  check('a clean relay logs no extra text', !logs.some((x) => /carried extra text/.test(x)))

  // A land verdict is checked against itself and the exit relayed: a forged or garbled one is no answer, so the PR is
  // held and GitHub asked, and nothing that follows a merge runs.
  const verdict = (relayExit, over) => ({ exit: relayExit, out: `log line\n${JSON.stringify({ merged: true, next: 'done', cause: 'merged', exit: 0, held: false, reason: 'merged', pr: 9, reviewed: H(1), head: H(1), base: 'main', ...over })}` })
  for (const [why, x] of [
    ['exit 8 claiming a merge', verdict(8, { cause: 'check-failed', exit: 8, held: true, reason: 'check failed', head: null, base: 'not-main' })],
    ['a merge printed with exit 0, relayed as exit 8', verdict(8, {})],
    ['a merge at a head that is not the reviewed one', verdict(0, { head: OTHER })],
    ['merged-unreviewed at the reviewed head', verdict(11, { cause: 'merged-unreviewed', exit: 11 })],
    ['merged-unreviewed at no full sha', verdict(11, { cause: 'merged-unreviewed', exit: 11, head: 'abc1234' })],
    ['a merge with exit 11', verdict(11, { exit: 11 })],
    ['a stop with merged true', verdict(9, { cause: 'blocked', exit: 9, next: 'stop' })],
  ]) {
    ;({ r, calls } = await run({ landSeq: [x] }))
    check(`a land verdict that disagrees (${why}) is no answer: held, read, not merged`, r.outcome === 'escalated' && r.reasons[0] === 'it did not land: the step died' && count2(calls, 'draft') === 1 && !calls.includes('parents') && !calls.includes('remove merged'))
  }
  ;({ r } = await run({ landSeq: [verdict(0, {})] }))
  check('the same verdict, true, is a merge', r.outcome === 'merged' && r.merged_unreviewed === null)

  // Mutants: the reader and the land check with one rule taken out, each patched into the script's own text. Each must
  // be told apart by the checks above, from the table and through a run, or those checks hold nothing.
  {
    const settingsRun = (b, problems, trail) => run({ body: b, settings: { problems }, trail: { settings: trail } }).then((x) => JSON.stringify(x.r.reasons))
    const MUTANTS = [
      ['whole-line parse', "  if (s[0] !== '{' && s[0] !== '[') return null\n  let depth", "  try { return JSON.parse(s) } catch { return null }\n  let depth",
        async (b) => (await run({ body: b })).r.outcome === 'merged' && (await run({ body: b, trail: { settings: NOTE } })).r.outcome === 'merged'],
      ['no string state', `    if (c === '"') str = true\n`, `    if (false) str = true\n`, async (b) => (await settingsRun(b, ['a } in it'], NOTE)) === '["a } in it"]'],
      ['no escape handling', `if (str) { if (c === '\\\\') i++; else if (c === '"') str = false; continue }`, `if (str) { if (c === '"') str = false; continue }`, async (b) => (await settingsRun(b, ['say "}" here'], NOTE)) === '["say \\"}\\" here"]'],
      ['any tail accepted', '      if (tail && (!/^\\s/.test(tail) || /[[\\]{}]/.test(tail))) return null\n', '', async (b) => (await settingsRun(b, ['x'], ' Correction: {"problems":[]}')) === '["the settings step died"]'],
      ['landWord without the relayed exit', '  if (!v || v.pr !== pr || v.reviewed !== sha || v.exit !== exit) return null', '  if (!v || v.pr !== pr || v.reviewed !== sha) return null',
        async (b) => (await run({ body: b, landSeq: [verdict(8, {})] })).r.outcome === 'escalated'],
      ['remove merged without --merged', 'batch-branch remove ${setup.branch} --merged ${ship.pr}', 'batch-branch remove ${setup.branch} ${BASE}', async (b) => !(await run({ body: b })).r.cleanup],
      // The slicer as a command step, and the relays' bare prompts.
      ['slices without the crc check', ' && v.crc === sumOf({ head: v.head, slices: v.slices })', '', async (b) => count2((await run({ body: b, badCrc: true })).calls, 'slices') === 2],
      ['slices at a head not the synced one', '(!synced || v.head === synced) && ', '', async (b) => { const x = await run({ body: b, landSeq: [4, 0], staleSlice: true }); return x.r.outcome === 'escalated' && count2(x.calls, 'slices r2') === 2 }],
      ['slices and changed unchecked', ' && (v.slices.length === 0) === (v.changed === 0)', '', async (b) => { const x = await run({ body: b, countOff: true }); return count2(x.calls, 'slices') === 2 && x.calls.includes('spec r1') }],
      ['lenses on empty slices', "scope.slices.length ? [join(scope.slices, { tag: '', since })] : []", "[join(scope.slices, { tag: '', since })]",
        async (b) => { const x = await run({ body: b, mainSeq: ['moved'] }); return x.r.outcome === 'merged' && !x.calls.some((c) => /^(spec|standards)( again)? r2$/.test(c)) }],
      ['slices with no --since', "${reviewedHead ? ` --since ${reviewedHead}` : ''}", '', async (b) => cmdLine((await run({ body: b, findings: true })).prompts['slices r2']) === `batch-slices 1-batch-x --base origin/main --since ${H(1)}`],
      ['slices with no --at', "${synced ? ` --at ${synced}` : ''}", '', async (b) => cmdLine((await run({ body: b, landSeq: [4, 0] })).prompts['slices r2']) === `batch-slices 1-batch-x --base origin/main --since ${H(1)} --at ${H(2)}`],
      // The gate as a command step: its word taken only with its crc, at the reviewed head; a repair's push reviewed
      // before the next gate; failures the gate names by no check counted by the repair's names; a rerun not reviewed.
      ['gate without the crc check', ' && v.crc === sumOf({ state: v.state, head: v.head, failed: v.failed })', '',
        async (b) => (await run({ body: b, gateSeq: [{ failed: ['a'] }], gateForge: true })).calls.includes('gate repair')],
      // A gate or CI fail relayed as exit 1 is taken, and no other state at that exit.
      ['any state taken at exit 1', " && whole && v.state === 'fail'", ' && whole', async (b) => {
        const x = await run({ body: b, relayExit: { gate: Array(8).fill(1) } }), y = await run({ body: b, relayExit: { ci: Array(12).fill(1) } })
        return x.r.outcome === 'escalated' && y.r.outcome === 'escalated'
      }],
      ['a fail taken at any exit', ' && r.exit === 1 && whole', ' && whole', async (b) => {
        const x = await run({ body: b, gateSeq: [{ failed: ['a'] }], relayExit: { gate: [2] } }), y = await run({ body: b, ciSeq: ['fail'], relayExit: { ci: [2] } })
        return count2(x.calls, 'gate') === 3 && !y.calls.includes('ci repair')
      }],
      ['a gate pass at another head', 'v.head === reviewedHead && ', '', async (b) => (await run({ body: b, gateSeq: [{ failed: ['a'] }], gateOther: true })).calls.includes('gate repair')],
      ['a confirm gate before the review', 'no confirm run first.\n        dirty = true', 'no confirm run first.\n        await gateRun(false)\n        dirty = true',
        async (b) => { const x = await run({ body: b, gateSeq: [{ failed: ['a'] }] }); return x.r.outcome === 'merged' && x.calls.indexOf('gate', x.calls.indexOf('gate repair')) > x.calls.indexOf('slices r2') }],
      ['unnamed gate failures counted alike', "named ? [] : said.length ? said : g.failed.length ? g.failed : ['exit']", "named ? [] : g.failed.length ? g.failed : ['exit']",
        async (b) => (await run({ body: b, gateSeq: Array(5).fill({ failed: ['exit 1'] }), repairNames: [['t1'], ['t2'], ['t3'], ['t4'], ['t5']] })).r.outcome === 'merged'],
      ['a gate rerun reviewed first', "if (r && r.action === 'rerun') { againAt = reviewedHead; continue }", "if (r && r.action === 'rerun') { dirty = true; continue }",
        async (b) => { const x = await run({ body: b, gateSeq: [{ failed: ['a'] }, {}], repairSeq: ['rerun'] }); return x.r.outcome === 'merged' && !x.calls.includes('slices r2') }],
      ['--again on every ask of a rerun', "again && i === 0 ? ' --again' : ''", "again ? ' --again' : ''",
        async (b) => (await run({ body: b, gateSeq: [{ failed: ['a'] }, { pending: 2 }], repairSeq: ['rerun'] })).r.outcome === 'merged'],
      ['every gate refusal synced and reviewed', 'if (!GATE_MOVED.test(g.why)) return', 'if (false) return',
        async (b) => (await run({ body: b, gateDirty: true })).r.reasons[0] === 'gate: dirty: the worktree has changes: M f1 (the branch moved on, they say)'],
      ['command prompts read the runbook', '    const r = await step(`Run exactly this one command', '    const r = await step(`${ctx()}\nSection: Command. Run exactly this one command',
        async (b) => (await run({ body: b, findings: true })).seen.filter((x) => x.opts.agentType === 'batch:batch-command').every((x) => relayed(x.prompt))],
    ]
    for (const [name, from, to, holds] of MUTANTS) {
      const mutant = body.replace(from, to)
      const applied = mutant !== body && body.split(from).length === 2
      const tableKills = /jsonHead|string|escape|tail|whole/.test(name) ? headFails(schemasOf(mutant).jsonHead, 2000).length > 0 : true
      const realHolds = await holds(body)
      const mutantHolds = await holds(mutant)
      check(`the mutant "${name}" is patched in, and killed (${applied ? '' : 'not applied; '}table ${tableKills ? 'kills' : 'misses'} it; the run ${realHolds ? 'holds' : 'fails'} on the script and ${mutantHolds ? 'holds' : 'fails'} on the mutant)`, applied && tableKills && realHolds && !mutantHolds)
    }
  }

  // A dead answers read is reported: logged, and the issues whose answers went unread named in the result and the
  // round record, never among its reasons (which would hold the PR as a draft).
  ;({ r, calls, logs, prompts } = await run({ ...boss, deaths: { 'answers r1': 2 }, answerSeq: [[2]] }))
  check('a dead first read logs that the waiting issues are asked again once the builds start', logs.includes("the panel's answers couldn't be read (the answers step died): #2 #4 stay out for now: they are asked again once the builds start"))
  check('and the next read still joins what was answered, clearing the unread', JSON.stringify(r.merged) === '[1,2,3]' && calls.includes('answers r2') && JSON.stringify(r.answers_unread) === '[]' && JSON.stringify(JSON.parse(b64(prompts.round)).answers_unread) === '[]')
  ;({ r, calls, logs, prompts } = await run({ ...boss, order: [2], deaths: { 'answers r1': 2 } }))
  check('a round of only questions whose read died records the unread, not as a reason', r.outcome === 'nothing' && JSON.stringify(r.answers_unread) === '[2]' && JSON.stringify(JSON.parse(b64(prompts.round)).answers_unread) === '[2]' && JSON.parse(b64(prompts.round)).reasons.length === 0 && logs.some((x) => /^the panel's answers couldn't be read .*: #2 stay out for now/.test(x)))
  ;({ r, calls, logs } = await run({ ...boss, answerSeq: [[]] }))
  check('a read that works, with nobody answered, logs nothing of it and records nothing', !logs.some((x) => /answers couldn't be read/.test(x)) && JSON.stringify(r.answers_unread) === '[]' && calls.includes('answers r2'))
  ;({ r, calls, logs, prompts } = await run({ ...boss, order: [1, 2, 4], answerSeq: [[], []], deaths: { 'answers r3': 2 } }))
  check('a dead read once no build is left logs that they join a later round, and asks no more', logs.includes("the panel's answers couldn't be read (the answers step died): #2 #4 stay out of this round: they join a later round") && !calls.includes('answers r4') && count2(calls, 'answers r3') === 2)
  check('its issues are in the result and the round record, and the PR still lands', JSON.stringify(r.answers_unread) === '[2,4]' && JSON.stringify(JSON.parse(b64(prompts.round)).answers_unread) === '[2,4]' && r.outcome === 'merged' && !r.reasons.length && !r.draft)

  // After a land that merged at the reviewed head, the integration worktree and branch go, by batch-branch remove
  // --merged <pr>; a refusal or a dead step is cleanup's, and the round record's.
  ;({ r, calls, prompts } = await run({}))
  check('a clean land removes the merged worktree once, after the parents, waiting, by its PR', count2(calls, 'remove merged') === 1 && calls.indexOf('remove merged') > calls.indexOf('parents') && /\nbatch-branch remove 1-batch-x --merged 9$/.test(prompts['remove merged']) && /Bash timeout of 600000 ms/.test(prompts['remove merged']) && r.cleanup === '')
  for (const [why, o, args] of [['merged at a head that was not reviewed', { landAlways: 11 }, {}], ['a stop', { landAlways: 9 }, {}], ['land off', {}, { land: false }], ['a dead Land step whose PR merged at another head', { deaths: { land: 1 }, holdSays: 'MERGED other' }, {}], ['nothing merged', { order: [1], stuck: 1 }, {}]]) {
    ;({ calls } = await run(o, args))
    check(`no merged worktree is removed after ${why}`, !calls.includes('remove merged'))
  }
  ;({ r, calls } = await run({ deaths: { land: 1 }, holdSays: 'MERGED' }))
  check('a dead Land step whose PR merged at the reviewed head removes it too', count2(calls, 'remove merged') === 1 && r.cleanup === 'the PR merged, but the Land step said the step died')
  ;({ r, prompts } = await run({ keepMerged: 'the worktree holds untracked files' }))
  check('a refusal is cleanup, and on the round record, and the round still merged', r.outcome === 'merged' && /^the integration worktree and branch 1-batch-x stay: the worktree holds untracked files; remove them by hand/.test(r.cleanup) && JSON.parse(b64(prompts.round)).reasons.some((x) => /stay: the worktree holds untracked files/.test(x)))
  ;({ r } = await run({ deaths: { 'remove merged': 1 } }))
  check('a dead remove step is cleanup too, not tried again', /stay: the remove merged step died/.test(r.cleanup))
  ;({ r } = await run({ deaths: { land: 1 }, holdSays: 'MERGED', keepMerged: 'a tip past the merged head' }))
  check("a refusal after a merge the merge check found keeps the check's word beside it", /^the PR merged, but the Land step said the step died; the integration worktree and branch 1-batch-x stay: a tip past the merged head/.test(r.cleanup))

  // A round that ends with its PR open runs the project's BATCH_WT_FREE in its worktree, by batch-branch free, once and
  // after its last step that could need a build; one that merged doesn't, nor one with no PR, nor any with it unset.
  {
    const frees = { settings: { wt_free: 'make clean' } }
    for (const [why, o, args] of [['a clean one, land off', {}, { land: false }], ['one that stopped on a failed land', { landAlways: 9 }, {}], ['one the land sent back until it stopped', { landSeq: [4, 4, 4, 4, 4, 4] }, {}],
      ["one whose CI won't pass", { ciSeq: Array(12).fill('fail') }, {}], ['one that leaves an issue waiting on an answer', { escalate: true }, { land: false }], ['one stopped by its gate, with a draft PR', { gateSeq: Array(12).fill({ failed: ['a'] }) }, {}]]) {
      const plain = await run(o, args)
      const { r, calls, prompts } = await run({ ...o, ...frees }, args)
      check(`${why}: the worktree is freed once, as the last step before the round's record, waiting (${r.outcome})`, r.pr === 9 && r.outcome !== 'merged' && count2(calls, 'free worktree') === 1 && calls[calls.length - 2] === 'free worktree' && calls[calls.length - 1] === 'round' && cmdLine(prompts['free worktree']) === 'batch-branch free 1-batch-x' && /Bash timeout of 600000 ms/.test(prompts['free worktree']))
      check('  and nothing else of the round differs, nor is the step run with the setting empty', JSON.stringify([r.outcome, r.reasons, r.cleanup, calls.filter((c) => c !== 'free worktree')]) === JSON.stringify([plain.r.outcome, plain.r.reasons, plain.r.cleanup, plain.calls]))
    }
    for (const [why, o, args] of [['merged', {}, {}], ['merged at a head that was not reviewed', { landAlways: 11 }, {}], ['found merged by the hold', { deaths: { land: 1 }, holdSays: 'MERGED' }, {}], ['ended with nothing merged into its branch', { order: [1], stuck: 1 }, {}]]) {
      const { calls } = await run({ ...o, ...frees }, args)
      check(`a round that ${why} frees nothing`, !calls.includes('free worktree'))
    }
    const ok = await run(frees, { land: false })
    const bad = await run({ ...frees, freeFails: 'BATCH_WT_FREE failed (exit 4): its log is ~/x.log' }, { land: false })
    check('a failure is cleanup, and on the round record, and changes no outcome', bad.r.outcome === ok.r.outcome && ok.r.outcome === 'clean' && ok.r.cleanup === '' && /^the build output of 1-batch-x's worktree stays: BATCH_WT_FREE failed \(exit 4\): its log is ~\/x\.log; /.test(bad.r.cleanup) && JSON.stringify(bad.r.reasons) === JSON.stringify(ok.r.reasons) && JSON.parse(b64(bad.prompts.round)).outcome === 'clean' && JSON.parse(b64(bad.prompts.round)).reasons.some((x) => /BATCH_WT_FREE failed/.test(x)))
    const dead = await run({ ...frees, deaths: { 'free worktree': 1 } }, { land: false })
    check('  so is a dead step, not tried again', dead.r.outcome === 'clean' && /stays: the free worktree step died/.test(dead.r.cleanup) && count2(dead.calls, 'free worktree') === 1)
    check('  and the command itself is on no command line', !Object.values(ok.prompts).some((p) => /make clean/.test(p)))
    check('the runbook says when it runs and what stays', /`BATCH_WT_FREE`/.test(section('Merged branch')) && /batch-branch free/.test(section('Merged branch')))
  }

  // 65, the scripts' exit for a payload that doesn't match its sum, is no step's answer: such a step is dead.
  check('no command step takes exit 65 as an answer', ![...src.matchAll(/exits: \[([^\]]*)\]/g)].some((m) => /\b65\b/.test(m[1])))

  // Every fake answer above matched its step's schema (type, required, enum, pattern), and the validator does reject.
  check(`every fake answers in its step's schema (${drift.length} off${drift.length ? ': ' + [...new Set(drift)].slice(0, 4).join(' | ') : ''})`, !drift.length)
  const probe = { type: 'object', properties: { ok: { type: 'boolean' }, s: { type: 'string', enum: ['a'] }, h: { type: 'string', pattern: '^[0-9a-f]{40}$' }, n: { type: 'array', items: { type: 'integer' } } }, required: ['ok', 's', 'h', 'n'] }
  check('the schema check rejects a wrong type, a missing key, an enum miss, a pattern miss and a bad item',
    !conforms({ ok: true, s: 'a', h: 'a'.repeat(40), n: [1] }, probe).length && conforms({ ok: 'yes', s: 'b', h: 'head', n: [1.5] }, probe).length === 4 &&
    conforms({ s: 'a', h: 'a'.repeat(40), n: [] }, probe).length === 1 && conforms({}, { type: 'object', additionalProperties: false }).length === 1)

  check(`no fake threw what no scenario asked for: an unmocked step, a bad tag, a loop (${[...new Set(broken)].slice(0, 4).join(' | ') || 'none'})`, !broken.length)
  ended = true
  console.log(`test_batch_workflow: ${checks} checks, ${failures} failures`)
  process.exit(failures ? 1 : 0)
})().catch((e) => { console.error(`test_batch_workflow: FAIL the run stopped: ${e.message}`); process.exit(1) })
