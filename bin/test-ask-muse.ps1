# Offline test for ask-muse.ps1 and ask.ps1 -Helper muse: temp state/inbox folders, a scripted Muse chat for the robot (no browser, no login, no network).
#   pwsh -NoProfile -File bin\test-ask-muse.ps1      prints "<n> passed, <m> failed", exit 1 on any failure
$ErrorActionPreference = 'Stop'
$bin = $PSScriptRoot
$hubRoot = Split-Path $bin -Parent
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('ask-muse-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $tmp | Out-Null
$state = Join-Path $tmp 'state'; $inbox = Join-Path $tmp 'inbox'
$pass = 0; $fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { $script:pass++; Write-Host "pass $name" } else { $script:fail++; Write-Host "FAIL $name $detail" } }
$envBase = @{ AIHUB_STATE = $state; AIHUB_INBOX = $inbox; AIHUB_MUSE_POLL_SECONDS = '1' }
function Run([string[]]$a, [hashtable]$extra = @{}) {
    $all = $envBase + $extra
    $saved = @{}; foreach ($k in $all.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $all[$k]) }
    try { $o = & pwsh -NoProfile -File @a 2>&1 | Out-String; return @{ code = $LASTEXITCODE; text = $o } }
    finally { foreach ($k in $all.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) } }
}
$n = 0
function Script([hashtable]$s) { $script:n++; $f = Join-Path $tmp "chat$n.json"; $log = Join-Path $tmp "events$n.jsonl"; $s.log = $log; $s | ConvertTo-Json -Depth 8 | Set-Content $f; return @{ file = $f; log = $log } }
function Events($s) { if (Test-Path $s.log) { @(Get-Content $s.log | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json }) } else { @() } }
try {
    $ask = "$bin\ask-muse.ps1"

    # 1. validation, nothing sent
    $r = Run @($ask, '-Task', 'Say hello', '-Kind', 'code-edit', '-DryRun')
    Check 'DryRun: prints the plan, kind code-edit maps to code-propose' ($r.code -eq 0 -and $r.text -match 'DRYRUN' -and $r.text -match 'kind=code-propose') $r.text
    Check 'DryRun: no job counted' (-not (Test-Path (Join-Path $state 'muse-count.json')))
    $r = Run @($ask, '-Task', 'x', '-Kind', 'image', '-DryRun'); Check 'kind image refused (exit 2)' ($r.code -eq 2) $r.text
    $r = Run @($ask, '-Task', ('my api' + '_key' + ' = ' + 'abcdef' + '123456'), '-DryRun'); Check 'a secret in the task is refused (exit 2)' ($r.code -eq 2 -and $r.text -match 'secret') $r.text
    $r = Run @($ask, '-Task', 'x', '-Topic', 'Bad Topic', '-DryRun'); Check 'bad topic refused (exit 2)' ($r.code -eq 2) $r.text
    $r = Run @($ask, '-Task', 'x', '-JobId', '../evil', '-DryRun'); Check 'bad job id refused (exit 2)' ($r.code -eq 2) $r.text
    $r = Run @($ask); Check 'no task refused (exit 2)' ($r.code -eq 2) $r.text

    # 2. robot route: done, answer copied to -Out, count, log
    $out1 = Join-Path $tmp 'a1\answer.md'
    $s1 = Script @{ url = 'https://muse.ai/chat/t1'; steps = @(@{ text = 'working' }, @{ text = "Hello from Muse.`n<<MUSE_DONE>>" }) }
    $r = Run @($ask, '-Task', 'Say hello', '-Out', $out1, '-Topic', 'demo', '-JobId', 'job-a') @{ AIHUB_MUSE_FAKE = $s1.file }
    Check 'robot route: exit 0 and OK line' ($r.code -eq 0 -and $r.text -match 'OK helper=muse') $r.text
    Check 'robot route: answer in -Out without the phrase' ((Test-Path $out1) -and (Get-Content $out1 -Raw) -match 'Hello from Muse' -and (Get-Content $out1 -Raw) -notmatch 'MUSE_DONE')
    $sent = (Events $s1 | Where-Object { $_.type -eq 'send' } | Select-Object -First 1).prompt
    Check 'prompt carries the task, kind and effort' ($sent -match 'Say hello' -and $sent -match 'Kind: general' -and $sent -match 'Effort: medium')
    Check 'daily count is 1' ((Get-Content (Join-Path $state 'muse-count.json') -Raw | ConvertFrom-Json).count -eq 1)
    Check 'muse.log has the job' ((Get-Content (Join-Path $state 'muse.log') -Raw) -match 'job job-a ok')

    # 3. same topic continues the same chat
    $s2 = Script @{ url = 'https://muse.ai/chat/t1'; steps = @(@{ text = "Again.`n<<MUSE_DONE>>" }) }
    $r = Run @($ask, '-Task', 'And again', '-Out', (Join-Path $tmp 'a2\answer.md'), '-Topic', 'demo', '-JobId', 'job-b') @{ AIHUB_MUSE_FAKE = $s2.file }
    $open = Events $s2 | Where-Object { $_.type -eq 'open' } | Select-Object -First 1
    Check 'second call with the same topic opens the first chat' ($r.code -eq 0 -and $open.threadUrl -eq 'https://muse.ai/chat/t1') ($open | ConvertTo-Json -Compress)

    # 4. blocked: a payment card -> exit 10, note + marker, no phone note without todo.ps1, nothing clicked
    $s3 = Script @{ steps = @(@{ text = 'working'; cards = @(@{ text = 'Pay for this upgrade? Allow Deny'; labels = @('Allow', 'Deny'); index = 0 }) }) }
    $out3 = Join-Path $tmp 'a3\answer.md'
    $r = Run @($ask, '-Task', 'needs money', '-Out', $out3, '-JobId', 'job-c') @{ AIHUB_MUSE_FAKE = $s3.file }
    Check 'blocked: exit 10 with kind and risk' ($r.code -eq 10 -and $r.text -match 'BLOCKED job=job-c kind=permission risk=money') $r.text
    Check 'blocked: marker next to -Out, nothing clicked' ((Test-Path (Join-Path (Split-Path $out3) 'job-c.blocked.md')) -and -not (Events $s3 | Where-Object { $_.type -eq 'click' }))
    $note = Get-ChildItem $inbox -Filter '*muse-blocked-job-c*' -ErrorAction SilentlyContinue | Select-Object -First 1
    Check 'blocked: note in the inbox, with no page text in it' ($note -and ((Get-Content $note.FullName -Raw) -notmatch 'Pay for this upgrade') -and ((Get-Content $note.FullName -Raw) -match 'untrusted'))

    # 5. not signed in
    $s4 = Script @{ notSignedIn = $true; steps = @(@{ text = '' }) }
    $r = Run @($ask, '-Task', 'x', '-Out', (Join-Path $tmp 'a4\answer.md'), '-JobId', 'job-d') @{ AIHUB_MUSE_FAKE = $s4.file }
    Check 'not signed in: exit 3 with the login hint' ($r.code -eq 3 -and $r.text -match 'muse-app login') $r.text

    # 6. daily cap (cap 2 in a temp routing file; two jobs already counted)
    $rt = Get-Content (Join-Path $hubRoot 'routing.json') -Raw | ConvertFrom-Json -AsHashtable
    $rt.limits.muse_daily_cap = 2
    $rtFile = Join-Path $tmp 'routing.json'; $rt | ConvertTo-Json -Depth 20 | Set-Content $rtFile
    @{ date = (Get-Date).ToString('yyyy-MM-dd'); count = 2 } | ConvertTo-Json | Set-Content (Join-Path $state 'muse-count.json')
    $r = Run @($ask, '-Task', 'x', '-DryRun') @{ AIHUB_ROUTING = $rtFile }
    Check 'daily cap reached: exit 2' ($r.code -eq 2 -and $r.text -match 'daily cap') $r.text
    Remove-Item (Join-Path $state 'muse-count.json')

    # 7. Drive route: task file format, answer picked up when its size is stable, QUESTION answers, -NoWait
    $chan = Join-Path $tmp 'channel'; New-Item -ItemType Directory -Force (Join-Path $chan 'tasks') | Out-Null
    Set-Content (Join-Path $chan 'tasks\drv1.answer.md') "Drive answer.`n"
    $outD = Join-Path $tmp 'd1\answer.md'
    $r = Run @($ask, '-Drive', '-Channel', $chan, '-Task', "Second opinion`nline two", '-Kind', 'second-opinion', '-Effort', 'high', '-Topic', 'dt', '-Out', $outD, '-JobId', 'drv1')
    Check 'drive route: OK and answer copied' ($r.code -eq 0 -and (Get-Content $outD -Raw) -match 'Drive answer') $r.text
    $tf = Get-Content (Join-Path $chan 'tasks\drv1.task.md') -Raw
    Check 'drive route: task file has task block, kind, effort, output, thread' ($tf -match '(?m)^task: \|' -and $tf -match '(?m)^kind: second-opinion' -and $tf -match '(?m)^effort: high' -and $tf -match '(?m)^output: drv1\.answer\.md' -and $tf -match '(?m)^thread: dt')
    Set-Content (Join-Path $chan 'tasks\drv2.answer.md') "QUESTION: red or blue?`n"
    $r = Run @($ask, '-Drive', '-Channel', $chan, '-Task', 'x', '-Out', (Join-Path $tmp 'd2\answer.md'), '-JobId', 'drv2')
    Check 'drive route: a QUESTION answer exits 10' ($r.code -eq 10) $r.text
    $r = Run @($ask, '-Drive', '-Channel', $chan, '-Task', 'x', '-NoWait', '-JobId', 'drv3', '-Out', (Join-Path $tmp 'd3\answer.md'))
    Check 'drive route: -NoWait writes the task and returns' ($r.code -eq 0 -and (Test-Path (Join-Path $chan 'tasks\drv3.task.md'))) $r.text
    $r = Run @($ask, '-Drive', '-Channel', $chan, '-Task', 'x', '-NoWait', '-JobId', 'drv3', '-Out', (Join-Path $tmp 'd3\answer.md'))
    Check 'drive route: an existing job id is refused' ($r.code -eq 2) $r.text

    # 8. ask.ps1 -Helper muse is only a redirect
    $s5 = Script @{ url = 'https://muse.ai/chat/t9'; steps = @(@{ text = "Via ask.`n<<MUSE_DONE>>" }) }
    $out5 = Join-Path $tmp 'a5\answer.md'
    $r = Run @("$bin\ask.ps1", '-Helper', 'muse', '-Task', 'Hi', '-Out', $out5, '-Thread', 'viaask') @{ AIHUB_MUSE_FAKE = $s5.file }
    Check 'ask.ps1 -Helper muse: redirect works' ($r.code -eq 0 -and (Test-Path $out5)) $r.text
    $open = Events $s5 | Where-Object { $_.type -eq 'open' } | Select-Object -First 1
    Check 'ask.ps1 -Thread becomes the Muse topic' ((Get-Content (Join-Path $state 'threads.json') -Raw | ConvertFrom-Json).viaask.muse.id_or_url -eq 'https://muse.ai/chat/t9')
    $r = Run @("$bin\ask.ps1", '-Helper', 'muse', '-Task', 'Hi', '-Private'); Check 'ask.ps1 -Helper muse -Private refused' ($r.code -eq 2) $r.text
    $r = Run @("$bin\ask.ps1", '-Helper', 'muse', '-Task', 'Hi', '-Mode', 'edit'); Check 'ask.ps1 -Helper muse -Mode edit refused' ($r.code -eq 2) $r.text

    # 9. Muse is in no kinds chain (it is async), and routing has its daily cap
    $rj = Get-Content (Join-Path $hubRoot 'routing.json') -Raw | ConvertFrom-Json -AsHashtable
    Check 'muse is in no kinds chain' (-not (@($rj.kinds.Values | ForEach-Object { $_.chain }) -contains 'muse'))
    Check 'routing.json: muse is async+manual with daily cap 10' ($rj.helpers.muse.async -and $rj.helpers.muse.manual -and [int]$rj.limits.muse_daily_cap -eq 10)
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "$pass passed, $fail failed"
exit $(if ($fail) { 1 } else { 0 })
