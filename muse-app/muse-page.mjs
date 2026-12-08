// The two page drivers of the Muse robot. Both give the same small interface, so ask.mjs does not care which one it has:
//   open(threadUrl) -> { continued }   send(prompt)   observe() -> { text, cards }   click(card)   threadUrl() -> string|null   close()
//   realDriver()   drives muse.ai in the robot's own Chrome (Playwright over CDP).
//   fakeDriver()   replays a scripted chat (offline tests, no browser, no login).
// !! The muse.ai page was never seen when this was written. Every selector below is a PLACEHOLDER (guess). The first live run will
// !! probably fail at "find prompt box": that saves a snapshot of the visible controls (files/robot-failures/muse-app-*) so they can be fixed.
import { readFileSync } from 'node:fs'
import { HUB, connect, startChrome, stopChrome, useNormalUserAgent, APP } from './chrome.mjs'
import { closePopups, gotoWithRetry, saveFailure } from '../robot-common/robot-util.mjs'

const sleep = ms => new Promise(r => setTimeout(r, ms))

// ---- PLACEHOLDER selectors: adjust after the first live run ----
export const SEL = {
  composer: 'textarea, [contenteditable="true"], [role="textbox"]',
  // Messages written by Muse, newest last. First selector that matches anything wins.
  museMessages: ['[data-message-author-role="assistant"]', '[data-role="assistant"]', '[class*="assistant" i][class*="message" i]', '[class*="message" i][class*="muse" i]'],
  // Permission cards are dialogs for now; a card inside the chat would need its own selector.
  cardRoot: '[role="dialog"], [role="alertdialog"]',
  signedOut: 'a[href*="login"], a[href*="sign-in"], a[href*="signin"], button:has-text("Sign in"), button:has-text("Log in")'
}
export const THREAD_RX = /^https:\/\/([a-z0-9-]+\.)?muse\.ai\/[^\s?#]+$/

export class NotSignedIn extends Error {}
export class PageProblem extends Error {}

export async function realDriver () {
  const startedHere = await startChrome({ visible: false })
  const browser = await connect()
  const context = browser.contexts()[0] ?? (await browser.newContext())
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
      let continued = false
      if (threadUrl && THREAD_RX.test(threadUrl)) {
        try { await gotoWithRetry(page, threadUrl); await sleep(3000); continued = (await page.locator(SEL.composer).count()) > 0 && THREAD_RX.test(page.url().split(/[?#]/)[0]) } catch { continued = false }
      }
      if (!continued) { await gotoWithRetry(page, APP); await sleep(3000) }
      if ((await page.locator(SEL.signedOut).count().catch(() => 0)) > 0 && (await page.locator(SEL.composer).count().catch(() => 0)) === 0) throw new NotSignedIn('not signed in')
      await closePopups(page)
      step('find prompt box')
      await composer().waitFor({ state: 'visible', timeout: 30000 }).catch(() => { throw new PageProblem('find prompt box: no visible composer (placeholder selector)') })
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
      // Muse's own messages. Fallback when no message selector matches: the page text after our own prompt (so the echoed prompt never counts).
      let text = ''
      for (const sel of SEL.museMessages) {
        const n = await page.locator(sel).count().catch(() => 0)
        if (n > 0) { text = (await page.locator(sel).last().innerText().catch(() => '')).trim(); break }
      }
      if (!text) {
        const body = await page.locator('body').innerText().catch(() => '')
        const tail = sentPrompt.trim().split(/\r?\n/).filter(Boolean).pop() ?? ''
        const at = tail ? body.lastIndexOf(tail) : -1
        text = at >= 0 ? body.slice(at + tail.length).trim() : ''
      }
      const cards = []
      const roots = page.locator(SEL.cardRoot)
      for (let i = 0, n = await roots.count().catch(() => 0); i < n; i++) {
        const root = roots.nth(i)
        if (!(await root.isVisible().catch(() => false))) continue
        const body = (await root.innerText().catch(() => '')).replace(/\s+/g, ' ').trim()
        const labels = await root.locator('button').allInnerTexts().catch(() => [])
        const allow = labels.map(l => l.trim()).find(l => /^(allow|yes|approve|continue)$/i.test(l)) ?? ''
        // The card text is the dialog text without its button labels.
        let cardText = body
        for (const l of labels) if (l.trim()) cardText = cardText.split(l.trim()).join(' ')
        cards.push({ text: cardText.replace(/\s+/g, ' ').trim(), button: allow, index: i })
      }
      return { text, cards }
    },
    async click (card) {
      const root = page.locator(SEL.cardRoot).nth(card.index ?? 0)
      await root.locator('button').filter({ hasText: new RegExp(`^\\s*${card.button}\\s*$`, 'i') }).first().click()
      await sleep(1000)
    },
    threadUrl () { const u = page.url().split(/[?#]/)[0]; return THREAD_RX.test(u) && u.replace(/\/+$/, '') !== APP ? u : null },
    async fail (error) { return saveFailure(page, 'muse-app', lastStep, error) },
    async close () {
      try { await page.close() } catch {}
      if (startedHere) await stopChrome(browser); else await browser.close().catch(() => {})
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
      // The echoed prompt is in the page like in a real chat; a driver must never treat it as Muse's text.
      return { text: st.text ?? '', cards: st.cards ?? [] }
    },
    async click (card) { events.push({ type: 'click', card }) },
    threadUrl () { return script.url ?? null },
    async fail () { return null },
    async close () { events.push({ type: 'close' }); if (script.log) (await import('node:fs')).writeFileSync(script.log, events.map(e => JSON.stringify(e)).join('\n') + '\n') }
  }
  return driver
}
export { HUB }
