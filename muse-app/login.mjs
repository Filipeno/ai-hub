// One-time login: opens a normal Chrome window with the Muse robot's own profile at muse.ai.
// Sign in to Muse yourself (the robot never types a password), send one test message, then CLOSE the window. The window has no debugging port.
import { openLoginWindow, PROFILE } from './chrome.mjs'

openLoginWindow()
console.log(`Chrome opened (robot profile: ${PROFILE}).`)
console.log('Sign in to Muse, send one test message, then CLOSE that Chrome window. After that, jobs run hidden in the background.')
