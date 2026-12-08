# System 2: send a direct message to a helper and get the answer back, on the exit code (no done phrase, no browser).
#   send-direct.ps1 -From <who> -To <who>[,<who>...] -Task "<text>" | -TaskFile <file>   [-Kind ask] [-Effort medium] [-Out <file>] [-Dir <job folder>]
#                   [-JobId <id>] [-Topic <name>] [-ReplyTo <run id>] [-Resume <session id>] [-Repo <folder>] [-TimeoutMin <n>] [-NoWait] [-DryRun] [-Test] [-Force]
# Participants: claude, codex, gemini, perplexity, local, agy, muse, user (see routing-direct.json). Anyone can message anyone; -To a,b,c is a fan-out (one
# run id, one leg each, then a combined answer file made by a script, no model call). Browser bots (gemini-app, perplexity-app) are System 1: use ask.ps1.
# Envelope: JSON written to <job folder>\envelope.json (version, run_id, id, from, to, kind, effort, task, output, topic, reply_to, resume, timeout_min, status).
# Result: <job folder>\result.json (run_id, status ok|error|timeout|needs-input|queued-async|blocked, output, files_written, session, tokens, duration_sec, error)
# plus a marker: done.md / blocked.md / failed.md. One line per run in state\direct-runs.log (no task text).
# Guards: secret firewall (a task with a key, token or password is refused, nothing sent) | idempotency (-Out exists: nothing is sent again, -Force overrides)
# | timeout per participant | codex writes only inside its job folder (codex-direct.ps1).
# Exit codes: 0 ok or queued-async | 1 error | 2 timeout | 3 blocked (secret, bad arguments) | 10 needs-input (the helper asked a question)
# -DryRun prints the envelope and the exact call, changes nothing. -Test runs the whole flow against a fake responder (no helper is called).
# Test hooks: AIHUB_STATE, AIHUB_INBOX, AIHUB_ROUTING_DIRECT, AIHUB_DIRECT_TIMEOUT_SECONDS, AIHUB_CLAUDE_BIN, AIHUB_CLAUDE_ACTIVE (a file listing chats that are open right now, one id per line).
param(
    [Parameter(Mandatory)][string]$From,
    [Parameter(Mandatory)][string]$To,
    [string]$Task,
    [string]$TaskFile,
    [string]$Kind = '',
    [ValidateSet('', 'low', 'medium', 'high')][string]$Effort = '',
    [string]$Out,
    [string]$Dir,
    [string]$JobId,
    [string]$Topic,
    [string]$ReplyTo,
    [string]$Resume,
    [string[]]$Repo,
    [int]$TimeoutMin = 0,
    [switch]$NoWait,
    [switch]$DryRun,
    [switch]$Test,
    [switch]$Force
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\hub.ps1"
$hub = $script:Hub
$stateDir = if ($env:AIHUB_STATE) { $env:AIHUB_STATE } else { Join-Path $hub 'state' }
$inboxDir = if ($env:AIHUB_INBOX) { $env:AIHUB_INBOX } else { Join-Path $hub 'inbox\claude' }
$routing = Get-Content $(if ($env:AIHUB_ROUTING_DIRECT) { $env:AIHUB_ROUTING_DIRECT } else { Join-Path $hub 'routing-direct.json' }) -Raw | ConvertFrom-Json -AsHashtable
$parts = $routing.participants
$logFile = Join-Path $stateDir 'direct-runs.log'
New-Item -ItemType Directory -Force $stateDir | Out-Null
function Fail-Args([string]$msg) { Write-Output "ERROR: $msg"; exit 3 }

# ---- arguments ----
$browserBots = @('gemini-app', 'perplexity-app', 'muse-app')
$recipients = @($To -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
if ($From -in $browserBots -or ($recipients | Where-Object { $_ -in $browserBots })) { Fail-Args 'gemini-app, perplexity-app and muse-app are browser bots (System 1): use ask.ps1 -Helper <name> or muse-app. send-direct is for direct helpers.' }
if ($From -notin $parts.Keys) { Fail-Args "unknown sender '$From' (participants: $($parts.Keys -join ', '))." }
if ($recipients.Count -eq 0) { Fail-Args '-To is empty.' }
foreach ($r in $recipients) { if ($r -notin $parts.Keys) { Fail-Args "unknown recipient '$r' (participants: $($parts.Keys -join ', '))." }; if ($r -eq $From) { Fail-Args "$From cannot message itself." } }
if ($TaskFile) { if ($Task) { Fail-Args 'use either -Task or -TaskFile, not both.' }; if (-not (Test-Path $TaskFile -PathType Leaf)) { Fail-Args "task file not found: $TaskFile" }; $Task = Get-Content $TaskFile -Raw -Encoding utf8 }
if (-not $Task -or -not $Task.Trim()) { Fail-Args '-Task or -TaskFile is required.' }
if ($Topic -and $Topic -cnotmatch '^[a-z0-9-]{1,40}$') { Fail-Args '-Topic must be 1-40 characters from a-z, 0-9 and "-".' }
if ($JobId -and $JobId -cnotmatch '^[A-Za-z0-9-]{1,60}$') { Fail-Args '-JobId must be 1-60 characters from A-Z, a-z, 0-9 and "-".' }
if ($Resume -and $Resume -cnotmatch '^[A-Za-z0-9-]{8,64}$') { Fail-Args '-Resume must be a session id (8-64 characters from A-Z, a-z, 0-9 and "-").' }
if ($Resume -and $recipients.Count -gt 1) { Fail-Args '-Resume works with exactly one recipient.' }
if ($Out -and $recipients.Count -gt 1) { Fail-Args '-Out is for one recipient; a fan-out writes <job folder>\<recipient>\answer.md and <job folder>\combined.md.' }
if (-not $Kind) { $Kind = if ($recipients -contains 'codex') { 'code-edit' } else { 'ask' } }
if (-not $Effort) { $Effort = 'medium' }

# ---- secret firewall: nothing leaves with a key, token or password in it ----
$secretRx = '(?i)\b(api[_-]?key|apikey|secret|password|passwd|pwd|token|private[_-]?key)\s*[:=]\s*\S+|-----BEGIN [A-Z ]*PRIVATE KEY-----|\b(sk-[A-Za-z0-9]{8,}|ghp_[A-Za-z0-9]{20,}|xox[baprs]-[A-Za-z0-9-]{8,})|(?i)authorization:\s*bearer\s+\S+'

$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
$runId = "$stamp-$From-$($recipients -join '+')-" + ('{0:x4}' -f (Get-Random -Maximum 65536))
if (-not $JobId) { $JobId = "$stamp-$From-$($recipients -join '-')" -replace '[^A-Za-z0-9-]', '-'; if ($JobId.Length -gt 60) { $JobId = $JobId.Substring(0, 60) } }
$jobRoot = if ($Dir) { $Dir } else { Join-Path $hub "files\direct\$runId" }
$fan = $recipients.Count -gt 1

function Write-Run([string]$leg, [string]$status, [int]$code, [double]$secs) { Add-Content $logFile "$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss')) $leg status=$status exit=$code secs=$([math]::Round($secs, 1))" -ErrorAction SilentlyContinue }
function Get-TimeoutSeconds([string]$who) { if ($env:AIHUB_DIRECT_TIMEOUT_SECONDS) { return [int]$env:AIHUB_DIRECT_TIMEOUT_SECONDS }; return (Get-ParticipantTimeout $who) * 60 }
function Get-ParticipantTimeout([string]$who) { if ($TimeoutMin -gt 0) { return $TimeoutMin }; $t = $parts[$who].timeout_min; if ($t) { return [int]$t } else { return 30 } }
function Expand-Arg([string]$s, [hashtable]$v) { foreach ($k in $v.Keys) { $s = $s.Replace("{$k}", [string]$v[$k]) }; return $s }
function Build-CallArgs($call, [hashtable]$v) {
    $list = @()
    foreach ($a in $call.args) {
        if ($a -is [string]) { $list += (Expand-Arg $a $v) }
        elseif ($a.ContainsKey('if')) { if ($v[$a['if']]) { foreach ($x in $a.args) { $list += (Expand-Arg $x $v) } } }
    }
    return $list
}

# ---- one leg ----
function Send-Leg([string]$who) {
    $legId = if ($fan) { "$runId--$who" } else { $runId }
    $legDir = if ($fan) { Join-Path $jobRoot $who } else { $jobRoot }
    New-Item -ItemType Directory -Force $legDir | Out-Null
    $legDir = (Resolve-Path $legDir).Path
    $outFile = if ($Out) { $Out } else { Join-Path $legDir 'answer.md' }
    $started = Get-Date
    $envelope = [ordered]@{
        version = 1; run_id = $legId; id = $JobId; from = $From; to = $who; kind = $Kind; effort = $Effort; task = $Task.Trim()
        output = $outFile; topic = $Topic; reply_to = $ReplyTo; resume = $Resume; timeout_min = (Get-ParticipantTimeout $who); status = 'sent'
    }
    $result = [ordered]@{ run_id = $legId; from = $who; to = $From; status = 'error'; output = $outFile; files_written = @(); session = $null; tokens_in = $null; tokens_out = $null; cost_usd = $null; duration_sec = 0; error = $null }
    $marker = { param($kind, $text) Set-Content (Join-Path $legDir "$kind.md") "$text`n" }
    function Finish([string]$status, [int]$code, [string]$err = '') {
        $result.status = $status; $result.error = if ($err) { $err } else { $null }
        $result.duration_sec = [math]::Round(((Get-Date) - $started).TotalSeconds, 1)
        $result | ConvertTo-Json -Depth 5 | Set-Content (Join-Path $legDir 'result.json')
        $mk = switch ($status) { 'ok' { 'done' } 'queued-async' { 'done' } 'needs-input' { 'blocked' } 'blocked' { 'blocked' } default { 'failed' } }
        Set-Content (Join-Path $legDir "$mk.md") "${status}: $legId $From -> $who`n$err`n"
        Write-Run $legId $status $code $result.duration_sec
        Write-Host "$($status.ToUpper()) leg=$who run=$legId out=$outFile$(if ($err) { " ($err)" })"
        return $code
    }
    ($envelope | ConvertTo-Json -Depth 5) | Set-Content (Join-Path $legDir 'envelope.json')
    $taskPath = Join-Path $legDir 'task.md'
    Set-Content $taskPath $Task.Trim() -Encoding utf8
    $p = $parts[$who]
    $vars = @{ hub = $hub; kind = $(if ($Kind -eq 'ask') { 'general' } else { $Kind }); effort = $Effort; jobdir = $legDir; out = $outFile; taskfile = $taskPath; topic = $Topic; jobid = $JobId }

    if ($DryRun) {
        $desc = if ($p.call) { "pwsh -NoProfile -File $(Expand-Arg $p.call.script $vars) $((Build-CallArgs $p.call $vars) -join ' ')" } else { "built-in handler '$($p.handler)'" }
        Write-Host "[dry-run] envelope: $($envelope | ConvertTo-Json -Compress)"
        Write-Host "[dry-run] $who would be reached with: $desc"
        return 0
    }
    if ((Test-Path $outFile) -and -not $Force -and -not $Resume) {
        Write-Host "OK leg=$who already done: $outFile exists (use -Force to send again)"; return 0
    }
    if ($Test) {
        Set-Content $outFile "# Fake direct answer (TEST ONLY)`nFrom: $who`nRun: $legId`n"
        $result.output = $outFile
        return (Finish 'ok' 0)
    }

    # ---- built-in handlers ----
    switch ($p.handler) {
        'user' {
            Set-Content (Join-Path $legDir 'question-for-user.md') "Question from $From (run $legId):`n`n$($Task.Trim())`n"
            New-Item -ItemType Directory -Force $inboxDir | Out-Null
            Set-Content (Join-Path $inboxDir "$((Get-Date).ToString('yyyy-MM-dd-HHmm'))-question-for-user-$JobId.md") "# Question for the user`nFrom: $From   To: claude   Date: $((Get-Date).ToString('yyyy-MM-dd HH:mm'))`n## Task`nA helper asks the user: see $(Join-Path $legDir 'question-for-user.md'). Ask them (card or phone note); never answer for them.`n"
            $todo = Join-Path $PSScriptRoot 'todo.ps1'
            if (Test-Path $todo) { try { & $todo add -Title "A helper has a question for you ($JobId)" -Steps "1. Read $(Join-Path $legDir 'question-for-user.md') 2. Answer it to Claude." | Out-Null } catch {} }
            return (Finish 'queued-async' 0)
        }
        'muse' {
            $mArgs = @('-NoProfile', '-File', (Join-Path $PSScriptRoot 'ask-muse.ps1'), '-TaskFile', $taskPath, '-Kind', $Kind, '-Effort', $Effort, '-Out', $outFile, '-JobId', $JobId)
            if ($Topic) { $mArgs += @('-Topic', $Topic) }
            if ($NoWait) { $mArgs += @('-Drive', '-NoWait') }
            $o = & pwsh @mArgs 2>&1 | Out-String; $c = $LASTEXITCODE
            if ($c -eq 0) { return (Finish $(if ($NoWait) { 'queued-async' } else { 'ok' }) 0) }
            if ($c -eq 10) { return (Finish 'needs-input' 10 (($o.Trim() -split "`r?`n" | Select-Object -Last 1))) }
            if ($c -eq 2 -or $c -eq 3) { return (Finish 'error' 1 (($o.Trim() -split "`r?`n" | Select-Object -Last 1))) }
            return (Finish 'error' 1 "ask-muse exit $c")
        }
        'codex' {
            $cArgs = @('-NoProfile', '-File', (Join-Path $PSScriptRoot 'codex-direct.ps1'), '-TaskFile', $taskPath, '-JobDir', $legDir, '-Out', $outFile, '-Effort', $Effort, '-TimeoutMin', (Get-ParticipantTimeout 'codex'))
            if ($Repo) { $cArgs += @('-Repo', ($Repo -join ',')) }
            $o = & pwsh @cArgs 2>&1 | Out-String; $c = $LASTEXITCODE
            $line = ($o.Trim() -split "`r?`n" | Select-Object -Last 1)
            if (Test-Path (Join-Path $legDir 'files.txt')) { $result.files_written = @(Get-Content (Join-Path $legDir 'files.txt') | Where-Object { $_ }) }
            if ($c -eq 0) { return (Finish 'ok' 0) }
            if ($c -eq 2) { return (Finish 'timeout' 2 $line) }
            if ($c -eq 10) { return (Finish 'needs-input' 10 $line) }
            return (Finish 'error' 1 $line)
        }
        'claude' {
            # Headless Claude Code: claude -p reads the task on stdin and prints one JSON object (result, session_id, usage). A session id from an earlier answer
            # continues that chat with -Resume. A chat that is active right now is never resumed (two writers on one transcript).
            $bin = if ($env:AIHUB_CLAUDE_BIN) { $env:AIHUB_CLAUDE_BIN } else { 'claude' }
            $cArgs = @('-p', '--output-format', 'json', '--tools', '', '--model', "$($p.models[$Effort])")
            if ($Resume) {
                $active = @()
                if ($env:AIHUB_CLAUDE_ACTIVE -and (Test-Path $env:AIHUB_CLAUDE_ACTIVE)) { $active = @(Get-Content $env:AIHUB_CLAUDE_ACTIVE | Where-Object { $_ }) }
                if ($Resume -in $active) { return (Finish 'blocked' 3 "session $Resume is active right now (open in the Claude app or in use); refusing to resume it") }
                $projects = Join-Path ($env:CLAUDE_CONFIG_DIR ?? (Join-Path ([Environment]::GetFolderPath('UserProfile')) '.claude')) 'projects'
                $tr = @(Get-ChildItem $projects -Recurse -Depth 2 -Filter "$Resume.jsonl" -ErrorAction SilentlyContinue)
                if ($tr.Count -gt 0 -and ((Get-Date) - ($tr | Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime).TotalSeconds -lt 120) {
                    return (Finish 'blocked' 3 "session $Resume was written to in the last 2 minutes, so it looks active; refusing to resume it")
                }
                $cArgs += @('--resume', $Resume)
            }
            $prompt = $Task.Trim()
            $job = Start-Job -ArgumentList $bin, (, $cArgs), $prompt, $legDir -ScriptBlock {
                param($bin, $cArgs, $prompt, $dir)
                $cArgs = @($cArgs | ForEach-Object { $_ })
                Set-Location $dir
                $o = $prompt | & $bin @cArgs 2>&1 | Out-String
                @{ text = $o; code = $LASTEXITCODE }
            }
            if (-not (Wait-Job $job -Timeout (Get-TimeoutSeconds 'claude'))) { Stop-Job $job; Remove-Job $job -Force; return (Finish 'timeout' 2 'claude did not answer in time') }
            $r = Receive-Job $job; Remove-Job $job -Force
            $j = $null
            foreach ($l in @($r.text -split "`r?`n" | Where-Object { $_.Trim().StartsWith('{') } | Select-Object -Last 1)) { try { $j = $l | ConvertFrom-Json } catch {} }
            if (-not $j) { try { $j = $r.text | ConvertFrom-Json } catch {} }
            if ([int]$r.code -ne 0 -or -not $j -or $j.is_error) { $why = if ($j -and $j.result) { "$($j.result)" } else { ($r.text.Trim() -split "`r?`n" | Select-Object -Last 1) }; if ($why.Length -gt 200) { $why = $why.Substring(0, 200) }; return (Finish 'error' 1 "claude failed (code $($r.code)): $why") }
            Set-Content $outFile "$($j.result)" -Encoding utf8
            $result.session = $j.session_id
            if ($j.usage) { $result.tokens_in = $j.usage.input_tokens; $result.tokens_out = $j.usage.output_tokens }
            if ($null -ne $j.total_cost_usd) { $result.cost_usd = $j.total_cost_usd }
            if ("$($j.result)".TrimStart() -match '^QUESTION:') { return (Finish 'needs-input' 10 ("$($j.result)".Trim() -split "`r?`n")[0]) }
            return (Finish 'ok' 0)
        }
    }

    # ---- ask.ps1 helpers (gemini, perplexity, local, agy) ----
    if (-not $p.call) { return (Finish 'error' 1 "'$who' has no call configured in routing-direct.json") }
    if ($Resume) { return (Finish 'blocked' 3 "$who cannot resume a session: $($p.resume)") }
    $script = Expand-Arg $p.call.script $vars
    $callArgs = @('-NoProfile', '-File', $script) + (Build-CallArgs $p.call $vars)
    $job = Start-Job -ArgumentList (, $callArgs) -ScriptBlock { param($a) $a = @($a | ForEach-Object { $_ }); $o = & pwsh @a 2>&1 | Out-String; @{ text = $o; code = $LASTEXITCODE } }
    if (-not (Wait-Job $job -Timeout (Get-TimeoutSeconds $who))) { Stop-Job $job; Remove-Job $job -Force; return (Finish 'timeout' 2 "no answer within $(Get-ParticipantTimeout $who) minute(s)") }
    $r = Receive-Job $job; Remove-Job $job -Force
    $line = ($r.text.Trim() -split "`r?`n" | Select-Object -Last 1)
    if ([int]$r.code -eq 0 -and (Test-Path $outFile)) { return (Finish 'ok' 0) }
    if ([int]$r.code -eq 10) { return (Finish 'needs-input' 10 $line) }
    return (Finish 'error' 1 "$who failed (code $($r.code)): $line")
}

# ---- run: firewall first, then every leg ----
if ($Task -match $secretRx) {
    New-Item -ItemType Directory -Force $jobRoot | Out-Null
    Set-Content (Join-Path $jobRoot 'blocked.md') "Blocked: the task contains a secret pattern (key, token or password). Nothing was sent. Remove it and send again.`n"
    Write-Run $runId 'blocked' 3 0
    Write-Output 'BLOCKED: the task looks like it contains a secret (key, token or password). Nothing was sent.'
    exit 3
}
$codes = @()
foreach ($r in $recipients) { $codes += [int](Send-Leg $r | Select-Object -Last 1) }
if ($fan -and -not $DryRun) {
    # Deterministic combine, no model: the ok legs one after another. Different answers are all kept; nobody picks a winner.
    $combined = @("# Combined answers of run $runId", '')
    foreach ($r in $recipients) { $f = Join-Path (Join-Path $jobRoot $r) 'answer.md'; if (Test-Path $f) { $combined += "## $r"; $combined += (Get-Content $f -Raw); $combined += '' } else { $combined += "## $r"; $combined += '(no answer)'; $combined += '' } }
    Set-Content (Join-Path $jobRoot 'combined.md') $combined
    Write-Output "combined: $(Join-Path $jobRoot 'combined.md')"
}
$worst = ($codes | Measure-Object -Maximum).Maximum
exit $(if ($fan) { if (@($codes | Where-Object { $_ -eq 0 }).Count -gt 0) { 0 } else { $worst } } else { $worst })
