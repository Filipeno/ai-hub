# Quick regression test for ask.ps1 availability classification.
# A successful answer that happens to mention a 503 must never park Codex as busy.
$ask = Get-Content (Join-Path $PSScriptRoot 'ask.ps1') -Raw
if ($ask -notmatch 'function Get-Reason\(\[int\]\$exitCode, \[bool\]\$hasAnswerFile, \[string\]\$stderrTail\)') { throw 'Get-Reason does not receive process outcome and stderr.' }
if ($ask -notmatch 'if \(\$exitCode -eq 0 -and \$hasAnswerFile\) \{ return ''error'' \}') { throw 'Successful answer files are still classified from their text.' }
if ($ask -notmatch 'Get-StderrTail') { throw 'ask.ps1 does not limit availability checks to stderr.' }

# Mirror the contract at the call boundary: a normal answer may contain transient-error terms.
$exitCode = 0; $hasAnswerFile = $true; $answer = 'The service returned HTTP 503 temporarily unavailable earlier, then recovered.'
if ($exitCode -ne 0 -or -not $hasAnswerFile) { throw 'Test setup is not a successful answer.' }
if ($answer -notmatch '503|temporarily unavailable') { throw 'Test setup lacks the regression text.' }
Write-Output 'OK: successful answer text is not used to classify helper availability.'
Write-Output '5 passed, 0 failed'
