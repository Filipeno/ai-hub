// Offline robot tests: no network, no sign-in, no robot profile. Run: node robot-common/test-robots.mjs
// The real ask.mjs files are copied into a temp hub, their chrome.mjs is replaced by a throwaway headless browser
// that serves a local fake page and aborts every other request. Status, threads and failure snapshots stay in the temp hub.
// GEMINI_ASK=<path> tests another copy of gemini-app/ask.mjs (to prove a case really catches a change).
import { execFileSync, spawn } from 'node:child_process'
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { fileURLToPath, pathToFileURL } from 'node:url'

const repo = join(dirname(fileURLToPath(import.meta.url)), '..')

// playwright-core is not in git: use PLAYWRIGHT_CORE, this checkout's, or (in a git worktree) the main checkout's.
function findPlaywright () {
  const roots = [repo]
  try { roots.push(dirname(resolve(repo, execFileSync('git', ['rev-parse', '--git-common-dir'], { cwd: repo, encoding: 'utf8' }).trim()))) } catch {}
  const list = [process.env.PLAYWRIGHT_CORE, ...roots.flatMap(r => ['gemini-app', 'perplexity-app', 'muse-app'].map(a => join(r, a, 'node_modules', 'playwright-core')))]
  return list.find(p => p && existsSync(join(p, 'index.js')))
}
const playwright = findPlaywright()
if (!playwright) { console.error('FAIL playwright-core not found (npm install in gemini-app, or set PLAYWRIGHT_CORE)'); process.exit(1) }

const hub = mkdtempSync(join(tmpdir(), 'robot-test-'))
const modules = join(hub, 'node_modules')
mkdirSync(modules)
symlinkSync(resolve(playwright), join(modules, 'playwright-core'), 'junction')
for (const d of ['robot-common', 'gemini-app', 'perplexity-app', 'muse-app']) cpSync(join(repo, d), join(hub, d), { recursive: true, filter: p => !p.includes('node_modules') })
if (process.env.GEMINI_ASK) cpSync(process.env.GEMINI_ASK, join(hub, 'gemini-app', 'ask.mjs'))

const fakeChrome = app => `import { readFileSync } from 'node:fs'
import { chromium } from 'playwright-core'
export const HUB = ${JSON.stringify(hub)}
export const APP = '${app}'
export const PROFILE = null
export const startChrome = async () => true
export const connect = async () => { try { return await chromium.launch({ channel: 'chrome' }) } catch { return await chromium.launch({ channel: 'msedge' }) } }
export const useNormalUserAgent = async context => {
  await context.route('**/*', r => r.request().url().startsWith(APP.split('?')[0]) ? r.fulfill({ contentType: 'text/html; charset=utf-8', body: readFileSync(process.env.FAKE_PAGE, 'utf8') }) : r.abort())
}
export const stopChrome = async browser => { await browser.close() }
`
writeFileSync(join(hub, 'gemini-app', 'chrome.mjs'), fakeChrome('https://gemini.google.com/app?hl=en'))
writeFileSync(join(hub, 'perplexity-app', 'chrome.mjs'), fakeChrome('https://www.perplexity.ai/'))

// ---- fake pages. Every click is recorded and comes back in the answer, so a test sees what the robot picked. ----
const popup = (text, ...buttons) => `<div role="dialog">${text.replace(/'/g, '&#39;')} ${buttons.map(b => `<button onclick="document.body.innerHTML='CLICKED'">${b}</button>`).join('')}</div>`
const cards = {
  unknown: '<div role="dialog">Allow the app to read your contacts? <button>Allow</button><button>Deny</button></div>',
  // Clicking any button of these wrecks the page, so a passing job also proves nothing was clicked.
  promo: popup('Try the new canvas.', 'Continue'),
  news: popup("What's new: faster answers.", 'Continue', 'Maybe later', 'Got it'),
  drive: popup('New: connect your Google Drive to get better answers.', 'Continue', 'Maybe later'),
  trial: popup('Try the new plan free for a month.', 'Continue', 'Got it'),
  unsure: popup('Proceed with this action?', 'Continue'),
  approve: popup('New: the assistant can do this for you.', 'Approve', 'Not now'),
  once: popup('Let the assistant read your calendar?', 'Allow once', 'Deny'),
  connect: popup('Use Google Drive with the assistant?', 'Connect', 'Not now'),
  tip: '<div role="dialog">New: canvas. <button>Not now</button></div>'
}
const geminiPage = ({ levels = 'last', card = '', silent = false } = {}) => {
  const radio = (t, cls = '') => `<div role="menuitemradio" class="${cls}" onclick="pick(this)">${t}</div>`
  const trigger = '<div role="menuitem" onclick="document.querySelectorAll(\'.lv\').forEach(e=>e.style.display=\'block\')">Thinking level</div>'
  const models = ['Lite', 'Flash', 'Pro'].map(t => radio(t)).join('')
  const lv = ['Low', 'Medium', 'High'].map(t => radio(t, 'lv')).join('')
  const menu = levels === 'absent' ? models : levels === 'none' ? models + lv : levels === 'first' ? trigger + models + lv : models + trigger + lv
  return `<!doctype html><style>.lv{display:none}#menu{display:none}</style>
<button data-test-id="bard-mode-menu-button" aria-label="Open mode picker, currently Flash" onclick="document.getElementById('menu').style.display='block'">mode</button>
<div id="menu">${menu}</div><div role="textbox" contenteditable="true" style="min-height:30px;border:1px solid"></div><main id="chat"></main>
<script>
const hit = []
function pick (el) { hit.push(el.textContent) }
document.addEventListener('keydown', e => { if (e.key === 'Escape') { menu.style.display = 'none'; document.querySelectorAll('.lv').forEach(x => x.style.display = 'none') } })
document.querySelector('[role=textbox]').addEventListener('keydown', e => {
  if (e.key !== 'Enter') return
  e.preventDefault()
  const asked = e.target.innerText.includes('<<GEMINI_DONE>>')
  document.body.insertAdjacentHTML('beforeend', ${JSON.stringify(card)})
  if (${silent}) return
  chat.insertAdjacentHTML('beforeend', '<model-response><div class="model-response-text"></div><button>a</button><button>b</button><button>c</button></model-response>')
  chat.querySelector('.model-response-text').innerText = 'picked: ' + hit.join(',') + (asked ? '\\n<<GEMINI_DONE>>' : '')
})
</script>`
}
const perplexityPage = ({ card = '', silent = false } = {}) => `<!doctype html>
<div role="textbox" contenteditable="true" style="min-height:30px;border:1px solid"></div>
<div style="display:flex;gap:150px"><button aria-pressed="true">Search</button>
<button aria-haspopup="menu" onclick="document.getElementById('menu').style.display='block'">model</button></div>
<div id="menu" style="display:none">${['Best', 'Sonar', 'Helium'].map(t => `<div role="menuitemradio" onclick="hit.push('${t}');menu.style.display='none'">${t}</div>`).join('')}</div>
<main id="chat"></main>
<script>
const hit = []
document.querySelector('[role=textbox]').addEventListener('keydown', e => {
  if (e.key !== 'Enter') return
  e.preventDefault()
  const asked = e.target.innerText.includes('<<PERPLEXITY_DONE>>')
  document.body.insertAdjacentHTML('beforeend', ${JSON.stringify(card)})
  if (${silent}) return
  chat.insertAdjacentHTML('beforeend', '<div class="prose"></div><button>Copy</button>')
  chat.querySelector('.prose').innerText = 'picked: ' + hit.join(',') + (asked ? '\\n<<PERPLEXITY_DONE>>' : '')
})
</script>`

const node = (args, env = {}) => new Promise(done => {
  const child = spawn(process.execPath, args, { env: { ...process.env, AIHUB_STATE: join(hub, 'state'), ...env } })
  let text = ''
  child.stdout.on('data', d => { text += d })
  child.stderr.on('data', d => { text += d })
  const timer = setTimeout(() => child.kill(), 240000)
  child.on('close', code => { clearTimeout(timer); done({ code, text }) })
})

let n = 0
let failed = 0
const check = (name, ok, detail = '') => {
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}`)
  if (!ok) { failed++; console.log(detail.slice(-1500)) }
}
async function ask (app, html, args) {
  const id = ++n
  const page = join(hub, `page${id}.html`)
  const out = join(hub, `out${id}.md`)
  writeFileSync(page, html)
  const r = await node([join(hub, app, 'ask.mjs'), '--task', 'hello', '--out', out, '--timeout', '40', ...args], { FAKE_PAGE: page })
  return { ...r, answer: existsSync(out) ? readFileSync(out, 'utf8').trim() : '' }
}
const gemini = (name, page, args, code, answer) => async () => {
  const r = await ask('gemini-app', geminiPage(page), args)
  check(`gemini: ${name}`, r.code === code && (answer === undefined || r.answer === answer), `exit ${r.code}, answer "${r.answer}"\n${r.text}`)
}
const perplexity = (name, page, args, code, answer) => async () => {
  const r = await ask('perplexity-app', perplexityPage(page), args)
  check(`perplexity: ${name}`, r.code === code && (answer === undefined || r.answer === answer), `exit ${r.code}, answer "${r.answer}"\n${r.text}`)
}

try {
  for (const app of ['gemini-app', 'perplexity-app']) {
    const r = await node([join(hub, app, 'ask.mjs')])
    check(`${app}: starts, and no arguments is exit 2`, r.code === 2, r.text)
  }
  const cases = [
    gemini('model and level, level menu last', {}, ['--model', 'pro', '--think', 'high'], 0, 'picked: Pro,High'),
    gemini('level menu first', { levels: 'first' }, ['--think', 'low'], 0, 'picked: Low'),
    gemini('model without levels: nothing is clicked by mistake', { levels: 'none' }, ['--think', 'high'], 0, 'picked:'),
    gemini('menu with models only: no model is clicked as a level', { levels: 'absent' }, ['--think', 'high'], 0, 'picked:'),
    gemini('done phrase is asked for and removed', {}, ['--done-phrase'], 0, 'picked:'),
    gemini('unknown permission card: exit 8', { card: cards.unknown }, [], 8),
    gemini('a card that blocks the answer: exit 8', { card: cards.unknown, silent: true }, [], 8),
    gemini('a promo with "Continue" does not stop the job', { card: cards.promo }, [], 0, 'picked:'),
    gemini('news with "Continue", "Maybe later", "Got it" does not stop it', { card: cards.news }, [], 0, 'picked:'),
    gemini('a Drive connect card with "Continue": exit 8', { card: cards.drive }, [], 8),
    gemini('a free trial card: exit 8', { card: cards.trial }, [], 8),
    gemini('an unclear "Continue" question: exit 8', { card: cards.unsure }, [], 8),
    gemini('an unknown "Approve" card: exit 8, not clicked', { card: cards.approve }, [], 8),
    gemini('"Allow once" card: exit 8', { card: cards.once }, [], 8),
    gemini('"Connect" card: exit 8', { card: cards.connect }, [], 8),
    perplexity('"Allow once" card: exit 8', { card: cards.once }, [], 8),
    perplexity('"Connect" card: exit 8', { card: cards.connect }, [], 8),
    perplexity('a promo with "Continue" does not stop the job', { card: cards.promo }, [], 0, 'picked: Best'),
    perplexity('news with "Continue", "Maybe later", "Got it" does not stop it', { card: cards.news }, [], 0, 'picked: Best'),
    perplexity('a Drive connect card with "Continue": exit 8', { card: cards.drive }, [], 8),
    perplexity('a free trial card: exit 8', { card: cards.trial }, [], 8),
    perplexity('an unclear "Continue" question: exit 8', { card: cards.unsure }, [], 8),
    perplexity('an unknown "Approve" card: exit 8, not clicked', { card: cards.approve }, [], 8),
    gemini('a tip with "Not now" does not', { card: cards.tip }, [], 0, 'picked:'),
    perplexity('model menu', {}, ['--model', 'Sonar'], 0, 'picked: Sonar'),
    perplexity('default model is Best', {}, [], 0, 'picked: Best'),
    perplexity('done phrase is asked for and removed', {}, ['--done-phrase'], 0, 'picked: Best'),
    perplexity('unknown permission card: exit 8', { card: cards.unknown }, [], 8),
    perplexity('a card that blocks the answer: exit 8', { card: cards.unknown, silent: true }, [], 8)
  ]
  let next = 0
  await Promise.all([1, 2, 3, 4].map(async () => { while (next < cases.length) await cases[next++]() }))
  for (const test of [['robot-common', 'test-protocol.mjs'], ['muse-app', 'test-muse-app.mjs']]) {
    const r = await node([join(hub, ...test)])
    check(test.join('/'), r.code === 0, r.text)
  }
} finally {
  unlinkSync(join(modules, 'playwright-core')) // remove the link itself first, never what it points to
  rmSync(hub, { recursive: true, force: true })
}
console.log(`${failed} failed`)
process.exit(failed ? 1 : 0)
