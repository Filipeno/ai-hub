// The Muse robot's own Chrome. Settings come from <hub>\config.json (all optional): museRobotProfile, chromePath.
// No TCP debugging port is ever opened: a port would let any local program drive the signed-in Muse profile.
//   login: a normal Chrome window on the profile, started with NO remote-debugging flag at all (nothing to attach to).
//   jobs:  Playwright launchPersistentContext, which talks to Chrome over a private pipe (--remote-debugging-pipe) and ends Chrome with the job
//          (context.close(), also when a job is blocked or times out). The sign-in lives in the profile folder, so it carries over.
import { spawn } from 'node:child_process'
import { existsSync, readFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { dirname, join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { chromium } from 'playwright-core'

const HERE = dirname(fileURLToPath(import.meta.url))
export const HUB = join(HERE, '..')

const config = (() => {
  try { return JSON.parse(readFileSync(join(HUB, 'config.json'), 'utf8')) } catch { return {} }
})()

export const PROFILE = process.env.MUSE_APP_PROFILE ?? config.museRobotProfile ?? join(homedir(), '.muse-app-profile')
export const APP = 'https://muse.ai'

const CANDIDATES = [
  process.env.MUSE_APP_CHROME,
  config.chromePath,
join(process.env.PROGRAMFILES ?? 'C:/Program Files', 'Google', 'Chrome', 'Application', 'chrome.exe'),  join(process.env['PROGRAMFILES(X86)'] ?? 'C:/Program Files (x86)', 'Google', 'Chrome', 'Application', 'chrome.exe'),  join(process.env.LOCALAPPDATA ?? '', 'Google', 'Chrome', 'Application', 'chrome.exe'),  join(process.env['PROGRAMFILES(X86)'] ?? 'C:/Program Files (x86)', 'Microsoft', 'Edge', 'Application', 'msedge.exe'),  join(process.env.PROGRAMFILES ?? 'C:/Program Files', 'Microsoft', 'Edge', 'Application', 'msedge.exe')
]
export const CHROME = CANDIDATES.find(p => p && existsSync(p))

// One-time login window: plain Chrome, no automation, no debugging port.
export function openLoginWindow () {
  if (!CHROME) throw new Error('Chrome or Edge not found. Install Chrome, or set chromePath in config.json.')
  spawn(CHROME, [`--user-data-dir=${PROFILE}`, '--no-first-run', '--no-default-browser-check', APP], { detached: true, stdio: 'ignore' }).unref()
}

// A job's browser. Throws a clear message when the profile is still in use (the login window is open).
export async function openContext ({ visible = false } = {}) {
  if (!CHROME) throw new Error('Chrome or Edge not found. Install Chrome, or set chromePath in config.json.')
  try {
    return await chromium.launchPersistentContext(PROFILE, {
      executablePath: CHROME,
      headless: !visible,
      viewport: { width: 1280, height: 900 },
      args: ['--no-first-run', '--no-default-browser-check', '--lang=en-US'],
      ignoreDefaultArgs: ['--enable-automation']
    })
  } catch (e) {
    throw new Error(`could not start Chrome on the Muse profile (is the login window still open? close it): ${String(e?.message ?? e).split('\n')[0]}`)
  }
}

// Headless Chrome announces itself as "HeadlessChrome"; send the user agent the normal window sends.
export const useNormalUserAgent = async (context, page) => {
  try {
    const session = await context.newCDPSession(page)
    const { userAgent } = await session.send('Browser.getVersion')
    await session.send('Emulation.setUserAgentOverride', { userAgent: userAgent.replace('HeadlessChrome', 'Chrome') })
  } catch {
    // keep the default
  }
}
