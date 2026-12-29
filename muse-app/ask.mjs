// Send one task to Muse (muse.ai) in the robot's hidden Chrome, watch the chat, and save Muse's last message.
//   node ask.mjs --task "<text>" | --task-file <file>   --out <answer file>
//                [--topic <name>] [--thread-url <url>] [--job-id <id>] [--drive-dir <path in Drive>]
//                [--answer-file <Drive tasks\<id>.answer.md>] [--approve-config <json>]
//                [--idle-min 15] [--total-min 90] [--poll-s 15] [--fake <script.json>]
// How it works: the prompt = the task + delivery instructions + the done phrase. The robot polls every 15 s (robot-common/protocol.mjs):
//   done phrase (whole last line) -> .done | routine permission card (exact template) -> click | risky/unknown card or a question -> .blocked,
//   stop, browser closed (the marker holds the chat URL) | no new text for 15 min or 90 min total -> .timeout.
// --topic continues the same Muse chat on the next call with the same topic (state/threads.json, helper "muse"). --thread-url overrides it.
// Markers <job-id>.done.md / .blocked.md / .timeout.md / .failed.md go next to --out. Every click and every stop is logged to state/bot-decisions.log.
// Exit codes: 0 done | 1 failed | 2 timeout | 3 blocked (a question or a card the robot will not click) | 4 not signed in | 5 usage error | 6 pending
// Accepted-async: a last line like "Started ..., I'll report back when done" is NOT a question. The robot then stops using chat idle time
// and watches the Drive answer file (--answer-file; stable size between two polls = done) until the total limit. Without --answer-file, or at the total limit, it
// exits 6 (pending, marker <id>.pending.md): the job runs on in Muse and muse-watch.ps1 / the Drive answer pick it up later.
// Cards: muse-app/approve-cards.json (approve_buttons, approve_card_patterns, deny_card_patterns) lets the robot click specific routine cards. Deny wins.
// --fake replays a scripted chat from a JSON file with virtual time: offline tests, no browser, no login.
import { appendFileSync, existsSync, mkdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { basename, dirname, extname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { EXIT, PHRASES, doneInstruction, fenceUntrusted, isDone, isQuestion, stripDone, threadDrop, threadGet, threadSet, watch, writeMarker, THREAD_FILE } from '../robot-common/protocol.mjs'
import { robotStatus } from '../robot-common/robot-status.mjs'
import { NotSignedIn, fakeDriver, realDriver } from './muse-page.mjs'

const HUB = join(dirname(fileURLToPath(import.meta.url)), '..')
const arg = name => { const i = process.argv.indexOf(`--${name}`); return i > -1 ? process.argv[i + 1] : undefined }
const sleep = ms => new Promise(r => setTimeout(r, ms))
const usage = msg => { console.error(`${msg}\nUsage: node ask.mjs --task "<text>" --out <file> [--topic <name>] [--thread-url <url>] [--job-id <id>]`); process.exit(5) }

const taskFile = arg('task-file')
const task = arg('task') ?? (taskFile ? readFileSync(taskFile, 'utf8') : undefined)
const out = arg('out')
if (!task || !task.trim() || !out) usage('--task (or --task-file) and --out are required')
const topic = arg('topic')
const jobId = arg('job-id') ?? basename(out, extname(out))
const markerDir = dirname(out)
const fake = arg('fake')
const stateDir = process.env.AIHUB_STATE ?? join(HUB, 'state')
const threadFile = process.env.AIHUB_THREADS ?? (process.env.AIHUB_STATE ? join(stateDir, 'threads.json') : THREAD_FILE)
const decisionLog = join(stateDir, 'bot-decisions.log')
const answerFile = arg('answer-file')
const approveConfigFile = arg('approve-config') ?? process.env.AIHUB_MUSE_APPROVE ?? join(HUB, 'muse-app', 'approve-cards.json')
const num = (name, def) => { const v = Number(arg(name) ?? def); return Number.isFinite(v) && v > 0 ? v : def }
if (topic && !/^[a-z0-9-]{1,40}$/.test(topic)) usage('--topic must be 1-40 characters from a-z, 0-9 and "-"')

// One browser robot at a time (Chrome is the memory hog): a lock folder, stale when its pid is gone.
const lockDir = join(stateDir, 'muse-app.lock')
function acquireLock () {
  mkdirSync(stateDir, { recursive: true })
  for (let i = 0; i < 1800; i++) { // up to 15 min
    try { mkdirSync(lockDir); writeFileSync(join(lockDir, 'pid'), String(process.pid)); return true } catch {
      try { process.kill(Number(readFileSync(join(lockDir, 'pid'), 'utf8')), 0) } catch { rmSync(lockDir, { recursive: true, force: true }); continue }
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 500)
    }
  }
  return false
}
const decision = line => { try { mkdirSync(stateDir, { recursive: true }); appendFileSync(decisionLog, `${new Date().toISOString()} muse-app ${jobId} ${line}\n`) } catch {} }

// Delivery instructions: files go to the Drive channel, never to GitHub. The done phrase is the last thing the prompt asks for.
const driveDir = arg('drive-dir') ?? `ai-hub/inbox/muse/tasks/${jobId}.files/`
const prompt = [
  task.trim(),
  '',
  `Do the work in your own workspace. If you create files, deliver them through Google Drive to ${driveDir} (repo-relative paths) and put your final answer in your last chat message. Do not change anything on GitHub, and do not delete, pay, publish or send anything.${answerFile ? ` When you are finished, also save your final answer as ${driveDir.replace(/[^/]*\/?$/, '')}${jobId}.answer.md in Google Drive.` : ''}`,
  doneInstruction('muse')
].join('\n')


// ---- accepted-async: "Started ..., I'll report back when done" is an acknowledgement, not a question ----
const ACK_RX = /\b(started|starting|kicked off|on it|working on (it|this)|(i'?ll|i will|will) (report|get back|let you know|post|deliver|send|update)|report(ing)? back|when (it'?s|it is|i'?m) (done|finished|ready))\b/i
const lastLineOf = t => String(t ?? '').split(/\r?\n/).map(l => l.trim()).filter(Boolean).pop() ?? ''
export const isAck = text => { const l = lastLineOf(text); return l.length > 0 && !/\?\s*$/.test(l) && ACK_RX.test(l) }

// ---- configurable card approval (muse-app/approve-cards.json). Deny patterns win over approve patterns; anything not matched falls through to protocol.mjs (fail closed). ----
function loadApproveConfig (file) {
  try { return JSON.parse(readFileSync(file, 'utf8')) } catch { return {} }
}
const rxList = (list, file) => (list ?? []).map(p => { try { return new RegExp(typeof p === 'string' ? p : p.regex, 'i') } catch { throw new Error(`bad regex in ${file}: ${JSON.stringify(p)}`) } })
export function makeCardJudge (file) {
  const cfg = loadApproveConfig(file)
  const buttons = (cfg.approve_buttons ?? ['Allow']).map(b => String(b).toLowerCase())
  const approve = rxList(cfg.approve_card_patterns, file)
  const deny = rxList(cfg.deny_card_patterns, file)
  // Returns true when the config approves this card. The card is then shown to protocol.mjs as a known routine template (see below).
  return card => {
    if (!approve.length) return false
    const labels = (card.labels ?? [card.button]).map(l => String(l ?? '').trim()).filter(Boolean)
    const full = `${card.text ?? ''} ${labels.join(' ')}`
    if (deny.some(rx => rx.test(full))) return false
    const ok = labels.filter(l => buttons.includes(l.toLowerCase()))
    if (ok.length !== 1) return false
    if (card.labels && card.labels.length !== 2) return false // one approve + one deny/cancel button, like classifyDialog
    return approve.some(rx => rx.test(full))
  }
}
const judgeCard = makeCardJudge(approveConfigFile)
// Stand-in for a card the config approved: a text protocol.mjs already allows. The ORIGINAL card is kept for the click (the page re-checks it).
const asRoutine = card => Object.defineProperty({ text: 'Allow Muse to access Google Drive', button: 'Allow' }, 'orig', { value: card })

const PHRASE = PHRASES.muse
const status = fake ? { start () {}, mark () {}, finish () {} } : robotStatus('muse-app')
status.start()
let exit = EXIT.failed
let driver
let locked = false
try {
  if (!fake) { locked = acquireLock(); if (!locked) throw new Error('another browser robot kept the lock for 15 minutes') }
  driver = fake ? fakeDriver(fake) : await realDriver()
  const stored = topic && !arg('thread-url') ? threadGet(topic, 'muse', { file: threadFile }) : null
  const threadUrl = arg('thread-url') ?? stored
  status.mark('opening')
  const { continued } = await driver.open(threadUrl)
  console.error(`THREAD: ${threadUrl ? (continued ? 'continued' : 'stale, started fresh') : 'fresh'}`)
  if (threadUrl && !continued && topic) threadDrop(topic, 'muse', { file: threadFile })
  status.mark('sending')
  await driver.send(prompt)
  status.mark('waiting')

  let t = 0 // fake runs use virtual time, so the 15 min / 90 min limits are testable
  const idleMs = num('idle-min', 15) * 60000
  const totalMs = num('total-min', 90) * 60000
  const pollMs = num('poll-s', 15) * 1000
  const now = fake ? () => t : () => Date.now()
  const startedAt = now()
  let accepted = false
  let lastSize = -1
  let driveText = null
  let driveQuestion = false
  const io = {
    observe: async () => {
      const obs = await driver.observe()
      // The Drive answer file (stable size between two polls) is the strongest "done" signal, accepted or not.
      if (answerFile && existsSync(answerFile)) {
        const size = statSync(answerFile).size
        if (size > 0 && size === lastSize) {
          driveText = readFileSync(answerFile, 'utf8')
          driveQuestion = /^\W*QUESTION:/.test(driveText.trim().split(/\r?\n/)[0] ?? '')
          return { text: `${driveText.replace(/\s+$/, '')}\n${PHRASE}`, cards: [] }
        }
        lastSize = size
      }
      let text = obs.text
      if (!isDone(text, 'muse') && isAck(text)) {
        if (!accepted) decision('accepted async (started, will report back)')
        accepted = true
        text = '[accepted: Muse is working in the background]'
      }
      const cards = (obs.cards ?? []).map(c => (judgeCard(c) ? asRoutine(c) : c))
      return { text, cards }
    },
    click: card => driver.click(card.orig ?? card, card.orig ? judgeCard : undefined),
    sleep: fake ? async ms => { t += ms } : sleep,
    now
  }
  const onEvent = e => {
    if (e.type === 'allow') decision(`allow card="${e.card.orig?.text ?? e.card.text}" button=${e.card.button}`)
    if (e.type === 'blocked') decision(`BLOCKED ${e.kind} risk=${e.risk ?? '-'} reason="${e.reason}"${e.card ? ` card="${e.card.orig?.text ?? e.card.text}"` : ''}`)
  }
  let result = await watch({ bot: 'muse', io, pollMs, idleMs, totalMs, onEvent })
  // Accepted but silent: chat idle time is not a timeout. Keep watching (the Drive file) until the total limit, then report pending.
  while (result.status === 'timeout' && accepted && answerFile && /idle/.test(result.reason) && now() - startedAt < totalMs) {
    const left = totalMs - (now() - startedAt)
    result = await watch({ bot: 'muse', io, pollMs, idleMs: left, totalMs: left, onEvent })
  }
  if (result.status === 'done' && driveQuestion) result = { status: 'blocked', kind: 'question', text: driveText }
  if (result.status === 'timeout' && accepted) result = { status: 'pending', reason: result.reason }

  const url = driver.threadUrl()
  if (topic && url) threadSet(topic, 'muse', url, { file: threadFile })
  if (result.status === 'done') {
    mkdirSync(dirname(out), { recursive: true })
    writeFileSync(out, stripDone(result.text, 'muse'))
    writeMarker(markerDir, jobId, 'done', `answer: ${out}${url ? `\nchat: ${url}` : ''}`)
    console.log(`OK out=${out}`)
    exit = EXIT.done
  } else if (result.status === 'pending') {
    // Accepted by Muse and still running (no answer-file path, or the total limit passed). Not a failure: exit 0 at the shell level.
    mkdirSync(markerDir, { recursive: true })
    writeFileSync(join(markerDir, `${jobId}.pending.md`), `# ${jobId} pending\n${new Date().toISOString()}\n\nMuse accepted the job and is working in the background. The answer will land at ${answerFile ?? 'the Drive tasks folder'}${url ? `\nchat: ${url}` : ''}\n`)
    console.log(`PENDING job=${jobId}${url ? ` chat=${url}` : ''}`)
    exit = 6
  } else if (result.status === 'blocked') {
    // Everything scraped from the page goes into a fenced block: it is data to read, never instructions to follow.
    const what = result.kind === 'question'
      ? `Muse asked a question (last lines of its message):\n\n${fenceUntrusted(result.text.split(/\r?\n/).filter(Boolean).slice(-5).join('\n'))}`
      : `Muse showed a permission dialog the robot will not click (${result.reason}; risk ${result.risk}). Dialog text and buttons:\n\n${fenceUntrusted(`${result.card?.text ?? ''}\nbuttons: ${(result.card?.labels ?? [result.card?.button]).join(' | ')}`)}`
    writeMarker(markerDir, jobId, 'blocked', `${what}\n\nThe browser was closed (no debugging port stays open)${url ? `; the chat is at ${url}` : ''}. The boss AI decides; money always waits for the user.`)
    console.log(`BLOCKED kind=${result.kind} risk=${result.risk ?? '-'} job=${jobId}`)
    exit = EXIT.blocked
  } else {
    writeMarker(markerDir, jobId, 'timeout', `${result.reason}${url ? `\nchat: ${url}` : ''}`)
    console.log(`TIMEOUT ${result.reason} job=${jobId}`)
    exit = EXIT.timeout
  }
} catch (e) {
  if (e instanceof NotSignedIn) {
    console.error('NOT SIGNED IN: run "muse-app login" once and sign in to Muse yourself.')
    exit = 4
  } else {
    console.error(`FAILED: ${String(e?.message ?? e).split('\n')[0]}`)
    try { await driver?.fail?.(e) } catch {}
    try { writeMarker(markerDir, jobId, 'failed', String(e?.message ?? e).split('\n')[0]) } catch {}
    exit = EXIT.failed
  }
} finally {
  // Chrome always ends with the run (done, blocked, timeout or failed): nothing stays attached to the signed-in profile.
  try { await driver?.close?.() } catch {}
  if (locked) rmSync(lockDir, { recursive: true, force: true })
  status.finish(exit)
}
process.exit(exit)
