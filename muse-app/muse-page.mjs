// The two page drivers of the Muse robot. Both give the same small interface, so ask.mjs does not care which one it has:
//   open(threadUrl) -> { continued }   send(prompt)   observe() -> { text, cards }   click(card)   threadUrl() -> string|null   close()
//   realDriver()   drives muse.ai in the robot's own Chrome (Playwright launchPersistentContext over a pipe; no debugging port).
//   fakeDriver()   replays a scripted chat (offline tests, no browser, no login).
// Selectors come from the real muse.ai page (probed read-only 2026-12-08).
// Muse has ONE main chat at https://muse.ai/ plus "side chats". A job must never type into the main chat: a fresh job opens
// https://muse.ai/thread/new (the "New side chat" page; the URL becomes /thread/<id> after the first message) and checks it is empty.
import { readFileSync } from 'node:fs'
import { HUB, openContext, useNormalUserAgent, APP } from './chrome.mjs'
import { clickAllowIfUnchanged, closePopups, DIALOG_SEL, gotoWithRetry, readDialogs, saveFailure } from '../robot-common/robot-util.mjs'
import { classifyDialog, dialogFingerprint } from '../robot-common/protocol.mjs'

const sleep = ms => new Promise(r => setTimeout(r, ms))
export const NEW_CHAT_URL = `${APP}/thread/new`

export const SEL = {
  composer: 'textarea[aria-label="Message"], textarea[placeholder="Message"]',
  // Every chat bubble group is a div[data-message-item] with data-message-role = user | assistant.
  message: '[data-message-item="true"]',
  // Fallback new-chat path: the chat switcher popover has a "New side chat" button.
  chatSwitcher: '[data-testid="hatch-chat-switcher-trigger"]',
  newChatButtonName: 'New side chat',
  cardRoot: '[role="dialog"], [role="alertdialog"]',
  signedOut: 'a[href*="login"], a[href*="sign-in"], a[href*="signin"], button:has-text("Sign in"), button:has-text("Log in")'
}
// A saved conversation: https://muse.ai/thread/<id> (never /thread/new, never the main chat at /).
export const THREAD_RX = /^https:\/\/muse\.ai\/thread\/(?!new$)[A-Za-z0-9_-]+$/

export class NotSignedIn extends Error {}
export class PageProblem extends Error {}

// Allow-type button of a card ("Allow", "Allow once", "Yes", ...). The judge (approve-cards.json) still demands exactly one plain "Allow" + one deny button.
export const ALLOWISH = /^(allow( once| always)?|always allow|yes|approve|continue)$/i
const BTN = 'button, [role="button"], input[type="button"], input[type="submit"]'
const raceTo = (p, ms, fallback) => Promise.race([p, sleep(ms).then(() => fallback)])
const PANEL_BASE = 1000 // index of a side-panel card = PANEL_BASE + n (dialog cards use their dialog index)

// Real muse.ai shows permission cards NOT in the chat but in the right-hand side panel (shield tab of the Muse profile panel, section "Needs review").
// A bar above the message box says "A task needs review" with a "Review" link that opens it. Each card: GitHub icon, title, body, fields (Action, Account, ...), buttons Allow + Deny.
// This reader finds every visible plain "Allow" button, climbs to the biggest ancestor that still holds exactly one Allow and one Deny
// (and not the "Needs review" / "Approvals history" headings), and reports { text, labels, index, panel: true }. It tags the card with data-robot-card for the click.
export function readReviewCards (page) {
  return raceTo(page.evaluate(({ btnSel, base }) => {
    const vis = el => { const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0 }
    const norm = s => (s || '').replace(/\s+/g, ' ').trim()
    const txt = b => norm(b.innerText || b.value || '')
    document.querySelectorAll('[data-robot-card]').forEach(e => e.removeAttribute('data-robot-card'))
    const out = []
    const seen = new Set()
    for (const a of [...document.querySelectorAll(btnSel)].filter(b => vis(b) && /^allow$/i.test(txt(b)))) {
      let el = a
      while (el.parentElement && el.parentElement !== document.body) {
        const p = el.parentElement
        const bs = [...p.querySelectorAll(btnSel)].filter(vis).map(txt)
        if (bs.filter(t => /^allow$/i.test(t)).length > 1 || bs.filter(t => /^deny$/i.test(t)).length > 1) break
        if (/needs review|approvals history/i.test(norm(p.innerText))) break
        el = p
      }
      if (seen.has(el)) continue
      seen.add(el)
      const labels = [...el.querySelectorAll(btnSel)].filter(vis).map(txt).filter(Boolean) // icon-only buttons (chevrons) have no text and are not counted
      const n = out.length
      el.setAttribute('data-robot-card', String(n))
      out.push({ text: norm(el.innerText), labels, index: base + n, panel: true })
    }
    return out
  }, { btnSel: BTN, base: PANEL_BASE }), 4000, []).catch(() => [])
}

// When the "A task needs review" bar is there, open the Review panel (the bar's "Review" link, then the shield tab if "Needs review" is still not visible).
async function openReviewPanel (page) {
  if (!(await page.getByText(/a task needs review/i).first().isVisible().catch(() => false))) return
  const open = () => page.getByText(/^\s*needs review\s*$/i).first().isVisible().catch(() => false)
  if (await open()) return
  const link = page.locator('button, a, [role="button"]').filter({ hasText: /^\s*Review\s*$/ })
  if ((await link.count().catch(() => 0)) === 1) await link.first().click({ timeout: 3000 }).catch(() => {})
  await sleep(1000)
  if (await open()) return
  await page.locator('[role="tab"]').nth(1).click({ timeout: 3000 }).catch(() => {}) // tab 2 = shield
  await sleep(1000)
}

export async function realDriver () {
  const context = await openContext({ visible: false }) // pipe, no TCP port; closing the context ends Chrome
  const page = await context.newPage()
  await useNormalUserAgent(context, page)
  await page.setViewportSize({ width: 1280, height: 900 })
  let lastStep = 'start'
  let sentPrompt = ''
  const step = label => { lastStep = label; if (process.env.ROBOT_DEBUG) console.error(`[step] ${label}`) }
  const composer = () => page.locator(SEL.composer).last()
  return {
    async open (threadUrl) {
      step('opening')
      const msgCount = () => page.locator(SEL.message).count().catch(() => 0)
      let continued = false
      if (threadUrl && THREAD_RX.test(threadUrl)) {
        try { await gotoWithRetry(page, threadUrl); await sleep(3000); continued = (await page.locator(SEL.composer).count()) > 0 && THREAD_RX.test(page.url().split(/[?#]/)[0]) } catch { continued = false }
      }
      if (!continued) {
        step('new chat')
        await gotoWithRetry(page, NEW_CHAT_URL); await sleep(3000)
      }
      if ((await page.locator(SEL.signedOut).count().catch(() => 0)) > 0 && (await page.locator(SEL.composer).count().catch(() => 0)) === 0) throw new NotSignedIn('not signed in')
      await closePopups(page)
      step('find prompt box')
      await composer().waitFor({ state: 'visible', timeout: 30000 }).catch(() => { throw new PageProblem('find prompt box: no visible composer') })
      if (!continued) {
        // Verify an empty new chat. If the URL did not hold, use the chat switcher's "New side chat" button once.
        const isNew = async () => page.url().split(/[?#]/)[0].replace(/\/+$/, '') === NEW_CHAT_URL && (await msgCount()) === 0
        if (!(await isNew())) {
          await page.locator(SEL.chatSwitcher).click({ timeout: 10000 }).catch(() => {})
          await sleep(1000)
          await page.getByRole('button', { name: SEL.newChatButtonName }).first().click({ timeout: 10000 }).catch(() => {})
          await sleep(3000)
        }
        if (!(await isNew())) throw new PageProblem(`new chat: not in an empty new conversation (url ${page.url().split(/[?#]/)[0]}, messages ${await msgCount()})`)
      }
      return { continued }
    },
    async send (prompt) {
      step('sending')
      sentPrompt = prompt
      const box = composer()
      await box.click()
      await page.keyboard.insertText(prompt)
      await sleep(400)
      await page.keyboard.press('Enter')
    },
    async observe () {
      // Muse's reply = every assistant bubble after the LAST user bubble, joined (our own prompt, with its done-phrase instruction, is a user bubble and never counts).
      const text = await page.evaluate(sel => {
        const items = [...document.querySelectorAll(sel)]
        let last = -1
        items.forEach((e, i) => { if (e.getAttribute('data-message-role') === 'user') last = i })
        return items.slice(last + 1).filter(e => e.getAttribute('data-message-role') === 'assistant').map(e => (e.innerText ?? '').trim()).filter(Boolean).join('\n')
      }, SEL.message).catch(() => '')
      // Dialogs with an allow-type button, with their FULL text and all button labels (judged by classifyDialog in protocol.mjs).
      await openReviewPanel(page).catch(() => {})
      const cards = [...(await readDialogs(page)), ...(await readReviewCards(page))].filter(d => d.labels.some(l => ALLOWISH.test(l)))
      return { text: text.trim(), cards }
    },
    // Right before clicking, the dialog is read again and judged again; if it changed, nothing is clicked (false) and the watcher looks again.
    // judge = the approve-cards.json judge, given only for a card it approved. Without it the strict protocol.mjs templates apply.
    async click (card, judge) {
      let ok
      if (card.panel || judge) {
        const now = (card.panel ? await readReviewCards(page) : await readDialogs(page)).find(d => d.index === card.index)
        const okNow = now && dialogFingerprint(now) === dialogFingerprint(card) && (judge ? judge(now) : classifyDialog(now, 'muse').verdict === 'allow')
        const root = okNow && (card.panel ? page.locator(`[data-robot-card="${card.index - PANEL_BASE}"]`) : page.locator(DIALOG_SEL).nth(card.index))
        const btn = root && root.locator(BTN).filter({ hasText: /^\s*Allow\s*$/ })
        ok = Boolean(btn) && (await btn.count().catch(() => 0)) === 1 // not exactly one Allow button: do not guess
        if (ok) await btn.first().click().catch(() => {})
      } else ok = await clickAllowIfUnchanged(page, card, 'muse')
      if (ok) await sleep(1000)
      return ok
    },
    threadUrl () { const u = page.url().split(/[?#]/)[0]; return THREAD_RX.test(u) ? u : null },
    async fail (error) { return saveFailure(page, 'muse-app', lastStep, error) },
    async close () {
      try { await context.close() } catch {} // ends Chrome, also after a blocked or timed-out run
    }
  }
}

// ---- offline: a scripted chat. script = { url, notSignedIn, steps: [{ text, cards }], log } ----
// observe() hands out the steps one by one (the last step repeats). A routine card that was clicked is removed from the next steps.
export function fakeDriver (scriptFile) {
  const script = JSON.parse(readFileSync(scriptFile, 'utf8'))
  const events = []
  let i = 0
  const driver = {
    events,
    async open (threadUrl) {
      if (script.notSignedIn) throw new NotSignedIn('not signed in')
      events.push({ type: 'open', threadUrl: threadUrl ?? null })
      return { continued: Boolean(threadUrl) }
    },
    async send (prompt) { events.push({ type: 'send', prompt }) },
    async observe () {
      const st = script.steps[Math.min(i++, script.steps.length - 1)]
      // Test hook: a step may drop a file (the Drive answer) when it is served: { writeFile: { path, content } }.
      if (st.writeFile) { const fs = await import('node:fs'); fs.mkdirSync((await import('node:path')).dirname(st.writeFile.path), { recursive: true }); fs.writeFileSync(st.writeFile.path, st.writeFile.content) }
      // The echoed prompt is in the page like in a real chat; a driver must never treat it as Muse's text.
      return { text: st.text ?? '', cards: st.cards ?? [] }
    },
    async click (card) { if (script.refuseClicks) return false; events.push({ type: 'click', card }); return true },
    threadUrl () { return script.url ?? null },
    async fail () { return null },
    async close () { events.push({ type: 'close' }); if (script.log) (await import('node:fs')).writeFileSync(script.log, events.map(e => JSON.stringify(e)).join('\n') + '\n') }
  }
  return driver
}
export { HUB }
