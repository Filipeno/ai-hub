// Smoke test for the Muse robot's browser start: Chrome must run on a private pipe (no TCP debugging port) and must be gone after context.close().
//   node muse-app/test-muse-chrome.mjs      SKIP (exit 0) when no Chrome or Edge is installed
import { spawnSync } from 'node:child_process'
import { mkdtempSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

const profile = mkdtempSync(join(tmpdir(), 'muse-chrome-test-'))
process.env.MUSE_APP_PROFILE = profile
const { CHROME, openContext } = await import('./chrome.mjs')
if (!CHROME) { console.log('SKIP: no Chrome or Edge found'); process.exit(0) }

let pass = 0
let fail = 0
const check = (name, ok, detail = '') => { if (ok) { pass++; console.log(`pass ${name}`) } else { fail++; console.log(`FAIL ${name} ${detail}`) } }
const cmdlines = () => {
  const ps = `Get-CimInstance Win32_Process | Where-Object { $_.Name -match 'chrome|msedge' -and $_.CommandLine -like '*${profile.replace(/'/g, "''")}*' } | ForEach-Object { $_.CommandLine }`
  return spawnSync('pwsh', ['-NoProfile', '-Command', ps], { encoding: 'utf8' }).stdout.split(/\r?\n/).filter(Boolean)
}
try {
  const ctx = await openContext({ visible: false })
  const page = await ctx.newPage()
  await page.goto('about:blank')
  const lines = cmdlines()
  check('Chrome is running on the test profile', lines.length > 0)
  check('uses --remote-debugging-pipe', lines.some(l => l.includes('--remote-debugging-pipe')))
  check('never opens a --remote-debugging-port', !lines.some(l => l.includes('--remote-debugging-port')))
  await ctx.close()
  await new Promise(r => setTimeout(r, 2000))
  check('Chrome is gone after context.close()', cmdlines().length === 0, cmdlines().join(' | ').slice(0, 200))
} catch (e) {
  check('browser start', false, String(e?.message ?? e).split('\n')[0])
} finally {
  try { rmSync(profile, { recursive: true, force: true }) } catch {}
}
console.log(`${pass} passed, ${fail} failed`)
process.exit(fail ? 1 : 0)
