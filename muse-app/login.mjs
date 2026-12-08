// One-time login: opens a normal Chrome window with the Muse robot's own profile at muse.ai.
// Sign in to Muse yourself (the robot never types a password), send one test message, then close the window.
import { startChrome, PROFILE } from './chrome.mjs'

const started = await startChrome({ visible: true })
console.log(started ? `Chrome opened (robot profile: ${PROFILE}).` : 'The robot Chrome is already running; use its window.')
console.log('Sign in to Muse, send one test message, then CLOSE that Chrome window. After that, jobs run hidden in the background.')
