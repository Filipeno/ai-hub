# Offline test for System 2 (send-direct.ps1, codex-direct.ps1, routing-direct.json): temp folders, mock programs, no real helper is called.
#   pwsh -NoProfile -File bin\test-two-systems.ps1      prints "<n> passed, <m> failed", exit 1 on any failure
$ErrorActionPreference = 'Stop'
$bin = $PSScriptRoot
$hubRoot = Split-Path $bin -Parent
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('two-systems-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $tmp | Out-Null
$state = Join-Path $tmp 'state'; $inbox = Join-Path $tmp 'inbox'; $mockBin = Join-Path $tmp 'mockbin'
New-Item -ItemType Directory -Force $state, $inbox, $mockBin | Out-Null
$pass = 0; $fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { $script:pass++; Write-Host "pass $name" } else { $script:fail++; Write-Host "FAIL $name $detail" } }
$envBase = @{ AIHUB_STATE = $state; AIHUB_INBOX = $inbox }
function Run([string[]]$a, [hashtable]$extra = @{}) {
    $all = $envBase + $extra
    $saved = @{}; foreach ($k in $all.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $all[$k]) }
    try { $o = & pwsh -NoProfile -File @a 2>&1 | Out-String; return @{ code = $LASTEXITCODE; text = $o } }
    finally { foreach ($k in $all.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) } }
}
$send = "$bin\send-direct.ps1"
$n = 0
function Job { $script:n++; return (Join-Path $tmp "job$script:n") }
function Result([string]$dir) { Get-Content (Join-Path $dir 'result.json') -Raw | ConvertFrom-Json }

# ---- mocks ----
# stub helper standing in for ask.ps1: writes -Out, exit code from STUB_CODE, optional sleep from STUB_SLEEP
Set-Content (Join-Path $tmp 'stub-helper.ps1') @'
param([string]$Helper, [switch]$NoFallback, [switch]$NoDisk, [string]$Kind, [string]$Effort, [string]$Dir, [string]$Out, [string]$TaskFile, [string]$Thread)
if ($env:STUB_SLEEP) { Start-Sleep -Seconds ([int]$env:STUB_SLEEP) }
$code = if ($env:STUB_CODE) { [int]$env:STUB_CODE } else { 0 }
if ($code -eq 0) { Set-Content $Out ("stub answer from $Helper kind=$Kind effort=$Effort thread=$Thread task=" + (Get-Content $TaskFile -Raw).Trim()) }
if ($code -eq 10) { Write-Output "QUESTION id=x-$Helper helper=${Helper}: red or blue?" }
exit $code
'@
$rd = Get-Content (Join-Path $hubRoot 'routing-direct.json') -Raw | ConvertFrom-Json -AsHashtable
foreach ($h in 'gemini', 'perplexity', 'local', 'agy') { $rd.participants[$h].call.script = (Join-Path $tmp 'stub-helper.ps1') }
$rdFile = Join-Path $tmp 'routing-direct.json'; $rd | ConvertTo-Json -Depth 20 | Set-Content $rdFile
$envStub = @{ AIHUB_ROUTING_DIRECT = $rdFile }
# mock codex: reads -C and -o from its arguments, writes inside or outside the job folder depending on MOCK_MODE
Set-Content (Join-Path $mockBin 'mock-codex.ps1') @'
$a = $args
$null = [Console]::In.ReadToEnd()
$c = $null; $o = $null
for ($i = 0; $i -lt $a.Count; $i++) { if ($a[$i] -ceq '-C') { $c = $a[$i + 1] }; if ($a[$i] -ceq '-o') { $o = $a[$i + 1] } }
if ($c) { Set-Location $c }
switch ($env:MOCK_MODE) {
    'inside' { Set-Content (Join-Path (Get-Location) 'patch.diff') 'diff --git a/x b/x' }
    'outside' { Set-Content $env:MOCK_OUTSIDE 'tampered' }
    'delete' { Remove-Item $env:MOCK_OUTSIDE }
}
if ($o) { Set-Content $o 'mock codex done' }
exit 0
'@
Set-Content (Join-Path $mockBin 'codex.cmd') "@echo off`r`npwsh -NoProfile -File `"%~dp0mock-codex.ps1`" %*`r`n"
# mock claude: prints one JSON object; remembers the first turn per session in a file so a resume can answer "what did I say"
Set-Content (Join-Path $mockBin 'mock-claude.ps1') @'
$a = $args
$prompt = [Console]::In.ReadToEnd().Trim()
$mem = Join-Path $env:MOCK_CLAUDE_DIR 'memory.txt'
$sid = $null; for ($i = 0; $i -lt $a.Count; $i++) { if ($a[$i] -eq '--resume') { $sid = $a[$i + 1] } }
Add-Content (Join-Path $env:MOCK_CLAUDE_DIR 'calls.log') ("args=" + ($a -join ' '))
if ($sid) { $first = if (Test-Path $mem) { Get-Content $mem -Raw } else { '(nothing)' }; $text = "You said: $($first.Trim())" }
else { Set-Content $mem $prompt; $sid = 'mock-session-0001'; $text = 'Noted.' }
@{ type = 'result'; is_error = $false; result = $text; session_id = $sid; total_cost_usd = 0.001; usage = @{ input_tokens = 11; output_tokens = 5 } } | ConvertTo-Json -Compress
'@
Set-Content (Join-Path $mockBin 'claude.cmd') "@echo off`r`npwsh -NoProfile -File `"%~dp0mock-claude.ps1`" %*`r`n"
$claudeDir = Join-Path $tmp 'claude-mock'; New-Item -ItemType Directory -Force $claudeDir | Out-Null

try {
    # 1. dry run and test mode
    $d = Job
    $r = Run @($send, '-From', 'local', '-To', 'perplexity', '-Task', 'What is 2+2?', '-DryRun', '-Dir', $d)
    Check 'DryRun local->perplexity: envelope with from, to, task' ($r.code -eq 0 -and $r.text -match '"from":"local"' -and $r.text -match '"to":"perplexity"' -and $r.text -match 'What is 2\+2\?') $r.text
    Check 'DryRun: names the real ask.ps1 call for perplexity' ($r.text -match 'ask\.ps1 -Helper perplexity -NoFallback -NoDisk') $r.text
    Check 'DryRun: no answer, no result file written' (-not (Test-Path (Join-Path $d 'answer.md')) -and -not (Test-Path (Join-Path $d 'result.json')))
    $d = Job
    $r = Run @($send, '-From', 'codex', '-To', 'gemini', '-Task', 'hello', '-Test', '-Dir', $d)
    Check 'Test codex->gemini: ok, answer, done marker' ($r.code -eq 0 -and (Test-Path (Join-Path $d 'answer.md')) -and (Test-Path (Join-Path $d 'done.md'))) $r.text
    $env1 = Get-Content (Join-Path $d 'envelope.json') -Raw | ConvertFrom-Json
    Check 'envelope: version 1, run id shape, from/to/kind' ($env1.version -eq 1 -and $env1.run_id -match '^\d{8}-\d{4}-codex-gemini-[0-9a-f]{4}$' -and $env1.from -eq 'codex' -and $env1.to -eq 'gemini' -and $env1.kind -eq 'ask')
    Check 'result.json: status ok, same run id' ((Result $d).status -eq 'ok' -and (Result $d).run_id -eq $env1.run_id)
    Check 'run log has one line without task text' ((Get-Content (Join-Path $state 'direct-runs.log') -Raw) -match 'codex-gemini-\w+ status=ok exit=0' -and (Get-Content (Join-Path $state 'direct-runs.log') -Raw) -notmatch 'hello')
    $r = Run @($send, '-From', 'codex', '-To', 'gemini', '-Task', 'hello', '-Test', '-Dir', $d)
    Check 'idempotent: second send does nothing' ($r.code -eq 0 -and $r.text -match 'already done') $r.text

    # 2. refusals
    $r = Run @($send, '-From', 'claude', '-To', 'gemini', '-Task', ('my pass' + 'word = hunter2hunter2'), '-Dir', (Job))
    Check 'secret firewall: exit 3, nothing sent' ($r.code -eq 3 -and $r.text -match 'secret') $r.text
    $r = Run @($send, '-From', 'claude', '-To', 'gemini-app', '-Task', 'x', '-Dir', (Job)); Check 'browser bot refused (System 1)' ($r.code -eq 3 -and $r.text -match 'browser bots') $r.text
    $r = Run @($send, '-From', 'claude', '-To', 'nobody', '-Task', 'x', '-Dir', (Job)); Check 'unknown recipient refused' ($r.code -eq 3) $r.text
    $r = Run @($send, '-From', 'claude', '-To', 'claude', '-Task', 'x', '-Dir', (Job)); Check 'self message refused' ($r.code -eq 3) $r.text

    # 3. ask.ps1-style helpers through the stub: ok, question, failure, timeout, topic
    $d = Job
    $r = Run @($send, '-From', 'claude', '-To', 'perplexity', '-Task', 'Find X', '-Kind', 'web-research', '-Effort', 'high', '-Topic', 'tt', '-Dir', $d) $envStub
    $ans = Get-Content (Join-Path $d 'answer.md') -Raw
    Check 'stub helper: ok, kind/effort/topic reached the helper, task text intact' ($r.code -eq 0 -and $ans -match 'kind=web-research effort=high thread=tt task=Find X') $r.text
    $r = Run @($send, '-From', 'claude', '-To', 'local', '-Task', 'q', '-Dir', (Job)) ($envStub + @{ STUB_CODE = '10' })
    Check 'helper asked a question: needs-input, exit 10, blocked marker' ($r.code -eq 10 -and $r.text -match 'NEEDS-INPUT') $r.text
    $d = Job
    $r = Run @($send, '-From', 'claude', '-To', 'agy', '-Task', 'q', '-Dir', $d) ($envStub + @{ STUB_CODE = '1' })
    Check 'helper failed: exit 1, failed marker, result status error' ($r.code -eq 1 -and (Test-Path (Join-Path $d 'failed.md')) -and (Result $d).status -eq 'error') $r.text
    $d = Job
    $r = Run @($send, '-From', 'claude', '-To', 'local', '-Task', 'q', '-Dir', $d) ($envStub + @{ STUB_SLEEP = '20'; AIHUB_DIRECT_TIMEOUT_SECONDS = '2' })
    Check 'timeout: exit 2, status timeout' ($r.code -eq 2 -and (Result $d).status -eq 'timeout') $r.text

    # 4. fan-out: one run id, one leg each, deterministic combine, one failing leg does not fail the run
    $d = Job
    $r = Run @($send, '-From', 'claude', '-To', 'gemini,local', '-Task', 'Compare', '-Dir', $d) $envStub
    Check 'fan-out: both legs answered and combined.md has both' ($r.code -eq 0 -and (Test-Path (Join-Path $d 'gemini\answer.md')) -and (Test-Path (Join-Path $d 'local\answer.md')) -and (Get-Content (Join-Path $d 'combined.md') -Raw) -match '## gemini' -and (Get-Content (Join-Path $d 'combined.md') -Raw) -match '## local') $r.text
    $e1 = (Get-Content (Join-Path $d 'gemini\envelope.json') -Raw | ConvertFrom-Json).run_id; $e2 = (Get-Content (Join-Path $d 'local\envelope.json') -Raw | ConvertFrom-Json).run_id
    Check 'fan-out: legs share the run id prefix' ($e1 -match '--gemini$' -and $e2 -match '--local$' -and ($e1 -replace '--gemini$', '') -eq ($e2 -replace '--local$', ''))

    # 5. user: never auto-answered
    $d = Job
    $r = Run @($send, '-From', 'codex', '-To', 'user', '-Task', 'Red or blue?', '-Dir', $d)
    Check 'user: queued-async, note in the inbox, no answer file' ($r.code -eq 0 -and (Result $d).status -eq 'queued-async' -and (Get-ChildItem $inbox -Filter '*question-for-user*').Count -ge 1 -and -not (Test-Path (Join-Path $d 'answer.md'))) $r.text

    # 6. muse through ask-muse.ps1 (scripted chat, no browser)
    $chat = Join-Path $tmp 'muse-chat.json'
    @{ url = 'https://muse.ai/chat/s1'; steps = @(@{ text = "Muse says hi.`n<<MUSE_DONE>>" }) } | ConvertTo-Json -Depth 6 | Set-Content $chat
    $d = Job
    $r = Run @($send, '-From', 'claude', '-To', 'muse', '-Task', 'Second opinion?', '-Kind', 'second-opinion', '-Dir', $d) @{ AIHUB_MUSE_FAKE = $chat }
    Check 'muse: ok through the robot route' ($r.code -eq 0 -and (Result $d).status -eq 'ok' -and (Get-Content (Join-Path $d 'answer.md') -Raw) -match 'Muse says hi') $r.text

    # 7. codex write boundary
    $repo = Join-Path $tmp 'repo'; New-Item -ItemType Directory -Force (Join-Path $repo 'src') | Out-Null
    Set-Content (Join-Path $repo 'src\app.txt') 'original'; Set-Content (Join-Path $repo 'README.md') 'readme'
    $envCodex = @{ PATH = "$mockBin$([IO.Path]::PathSeparator)$env:PATH"; MOCK_OUTSIDE = (Join-Path $repo 'src\app.txt') }
    $d = Job
    $r = Run @($send, '-From', 'claude', '-To', 'codex', '-Task', 'Fix app.txt', '-Dir', $d, '-Repo', $repo) ($envCodex + @{ MOCK_MODE = 'inside' })
    Check 'codex writes inside its job folder: ok, file listed' ($r.code -eq 0 -and (Result $d).status -eq 'ok' -and @((Result $d).files_written) -contains 'patch.diff' -and (Get-Content (Join-Path $repo 'src\app.txt') -Raw).Trim() -eq 'original') $r.text
    $d = Job
    $r = Run @($send, '-From', 'claude', '-To', 'codex', '-Task', 'Fix app.txt', '-Dir', $d, '-Repo', $repo) ($envCodex + @{ MOCK_MODE = 'outside' })
    Check 'codex writes outside its folder: job FAILED (exit 1) and the path is reported' ($r.code -eq 1 -and (Result $d).status -eq 'error' -and (Test-Path (Join-Path $d 'boundary.txt')) -and (Get-Content (Join-Path $d 'boundary.txt') -Raw) -match 'app\.txt') $r.text
    Check 'codex outside write: nothing reverted or deleted by the wrapper' ((Get-Content (Join-Path $repo 'src\app.txt') -Raw).Trim() -eq 'tampered')
    Set-Content (Join-Path $repo 'src\app.txt') 'original'
    $d = Job
    $r = Run @($send, '-From', 'claude', '-To', 'codex', '-Task', 'Fix app.txt', '-Dir', $d, '-Repo', $repo) ($envCodex + @{ MOCK_MODE = 'delete' })
    Check 'codex deletes a repo file: FAILED too' ($r.code -eq 1 -and (Get-Content (Join-Path $d 'boundary.txt') -Raw) -match 'deleted') $r.text
    Set-Content (Join-Path $repo 'src\app.txt') 'original'
    $d = Job
    $r = Run @($send, '-From', 'claude', '-To', 'codex', '-Task', 'Just look', '-Dir', $d, '-Repo', $repo) ($envCodex + @{ MOCK_MODE = 'none' })
    Check 'codex that changes nothing: ok' ($r.code -eq 0) $r.text

    # 8. claude (mock binary): two turns with -Resume, active chats refused
    $cb = @{ AIHUB_CLAUDE_BIN = (Join-Path $mockBin 'claude.cmd'); MOCK_CLAUDE_DIR = $claudeDir }
    $d = Job
    $r = Run @($send, '-From', 'codex', '-To', 'claude', '-Task', 'My favourite colour is teal.', '-Effort', 'low', '-Dir', $d) $cb
    $sid = (Result $d).session
    Check 'claude turn 1: ok, session id, tokens, model for low effort' ($r.code -eq 0 -and $sid -eq 'mock-session-0001' -and (Result $d).tokens_in -eq 11 -and (Get-Content (Join-Path $claudeDir 'calls.log') -Raw) -match '--model haiku') $r.text
    $d = Job
    $r = Run @($send, '-From', 'codex', '-To', 'claude', '-Task', 'What did I say in turn 1?', '-Resume', $sid, '-Dir', $d) $cb
    Check 'claude turn 2 with -Resume: answers from turn 1' ($r.code -eq 0 -and (Get-Content (Join-Path $d 'answer.md') -Raw) -match 'teal' -and (Get-Content (Join-Path $claudeDir 'calls.log') -Raw) -match '--resume mock-session-0001') $r.text
    $act = Join-Path $tmp 'active.txt'; Set-Content $act $sid
    $callsBefore = @(Get-Content (Join-Path $claudeDir 'calls.log')).Count
    $d = Job
    $r = Run @($send, '-From', 'codex', '-To', 'claude', '-Task', 'again', '-Resume', $sid, '-Dir', $d) ($cb + @{ AIHUB_CLAUDE_ACTIVE = $act })
    Check 'claude -Resume of an active chat is refused, the binary is not called' ($r.code -eq 3 -and (Result $d).status -eq 'blocked' -and @(Get-Content (Join-Path $claudeDir 'calls.log')).Count -eq $callsBefore) $r.text
    $r = Run @($send, '-From', 'codex', '-To', 'gemini', '-Task', 'again', '-Resume', 'abcdefgh-1234', '-Dir', (Job)) $envStub
    Check 'resume on a helper without sessions is refused with its reason' ($r.code -eq 3 -and $r.text -match 'not supported') $r.text
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "$pass passed, $fail failed"
exit $(if ($fail) { 1 } else { 0 })
