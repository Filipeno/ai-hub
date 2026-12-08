# Offline test for bin/muse-watch.ps1 (pwsh 7, Windows).
# Builds its own temp channel/hub folders, never touches the real ones.
# Prints one line per check and ends with "<n> passed, <m> failed".
# Exit code 1 if anything failed, else 0.
# Note: bin/test-todo-close.ps1 is not in this repo (live D:\ai-hub only),
# so this follows the style of bin/test-routing.ps1 / bin/test-cmd-targets.ps1 instead.
param(
    [string]$WatchScript = (Join-Path $PSScriptRoot 'muse-watch.ps1')
)

$ErrorActionPreference = 'Stop'
$passed = 0
$failed = 0
$shell = (Get-Process -Id $PID).Path
$watch = [IO.Path]::GetFullPath($WatchScript)
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('test-muse-watch-' + [guid]::NewGuid().ToString('N'))

function Check([string]$Name, [bool]$Condition) {
    if ($Condition) { $script:passed++; Write-Host "pass $Name" }
    else { $script:failed++; Write-Host "FAIL $Name" }
}

function New-Case([string]$Name) {
    $root = Join-Path $tempRoot $Name
    $channel = Join-Path $root 'channel'
    $hub = Join-Path $root 'hub'
    foreach ($dir in @($channel, (Join-Path $channel 'jobs'), (Join-Path $channel 'tasks'),
        (Join-Path $hub 'inbox\claude'), (Join-Path $hub 'state'))) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    return [pscustomobject]@{
        Root = $root; Channel = $channel; Hub = $hub
        Inbox = Join-Path $hub 'inbox\claude'
        StateFile = Join-Path $hub 'state\muse-seen.json'
    }
}

function New-OldFile([string]$Path, [string]$Text) {
    Set-Content -LiteralPath $Path -Value $Text -Encoding utf8
    (Get-Item -LiteralPath $Path).LastWriteTime = (Get-Date).AddMinutes(-5)
}

function New-FreshFile([string]$Path, [string]$Text) {
    Set-Content -LiteralPath $Path -Value $Text -Encoding utf8
}

function Invoke-Watch([string]$Channel, [string]$Hub, [switch]$DryRun) {
    $watchArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $watch,
        '-Channel', $Channel, '-Hub', $Hub)
    if ($DryRun) { $watchArgs += '-DryRun' }
    $out = & $shell @watchArgs 2>&1
    return @($out)
}

function Get-Notes([string]$Inbox) {
    return @(Get-ChildItem -LiteralPath $Inbox -Filter '*.md' -File -ErrorAction SilentlyContinue)
}

function Get-NoteText([string]$Inbox) {
    $notes = Get-Notes $Inbox
    if ($notes.Count -eq 0) { return '' }
    return (Get-Content -LiteralPath $notes[0].FullName -Raw -Encoding utf8)
}

try {
    if (-not (Test-Path -LiteralPath $watch -PathType Leaf)) {
        Write-Host "FAIL muse-watch.ps1 not found: $watch"
        Write-Host '0 passed, 1 failed'
        exit 1
    }
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null

    # 1. New job with no answer -> exactly one note in <Hub>/inbox/claude
    $c = New-Case 'case1'
    New-OldFile (Join-Path $c.Channel 'jobs\20261208-1300-foo.job.md') 'task: test job'
    Invoke-Watch $c.Channel $c.Hub | Out-Null
    $notes = Get-Notes $c.Inbox
    Check '1 new job -> exactly one note' ($notes.Count -eq 1)
    Check '1 note is a Job from Muse' ((Get-NoteText $c.Inbox) -match 'Job from Muse')

    # 2. Job that already has an answer next to it -> no note
    $c = New-Case 'case2'
    New-OldFile (Join-Path $c.Channel 'jobs\20261208-1300-foo.job.md') 'task: test job'
    New-OldFile (Join-Path $c.Channel 'jobs\20261208-1300-foo.answer.md') 'answer: done'
    Invoke-Watch $c.Channel $c.Hub | Out-Null
    Check '2 job with answer -> no note' ((Get-Notes $c.Inbox).Count -eq 0)

    # 3. New tasks/<id>.answer.md -> one "Answer from Muse" note
    $c = New-Case 'case3'
    New-OldFile (Join-Path $c.Channel 'tasks\20261208-1300-foo.answer.md') 'answer: done'
    Invoke-Watch $c.Channel $c.Hub | Out-Null
    $notes = Get-Notes $c.Inbox
    Check '3 new task answer -> exactly one note' ($notes.Count -eq 1)
    Check '3 note is an Answer from Muse' ((Get-NoteText $c.Inbox) -match 'Answer from Muse')

    # 4. Running twice -> no second note for the same file (state/muse-seen.json)
    $c = New-Case 'case4'
    New-OldFile (Join-Path $c.Channel 'jobs\20261208-1300-foo.job.md') 'task: test job'
    Invoke-Watch $c.Channel $c.Hub | Out-Null
    Invoke-Watch $c.Channel $c.Hub | Out-Null
    Check '4 second run -> still one note' ((Get-Notes $c.Inbox).Count -eq 1)
    Check '4 state file records the job' ((Test-Path -LiteralPath $c.StateFile) -and
        ((Get-Content -LiteralPath $c.StateFile -Raw) -match 'job:20261208-1300-foo\.job\.md'))

    # 5. File changed less than 30 s ago -> skipped, noted on a later run once older
    $c = New-Case 'case5'
    $job = Join-Path $c.Channel 'jobs\20261208-1300-foo.job.md'
    New-FreshFile $job 'task: test job'
    Invoke-Watch $c.Channel $c.Hub | Out-Null
    Check '5 fresh file -> skipped this run' ((Get-Notes $c.Inbox).Count -eq 0)
    (Get-Item -LiteralPath $job).LastWriteTime = (Get-Date).AddMinutes(-5)
    Invoke-Watch $c.Channel $c.Hub | Out-Null
    Check '5 aged file -> noted on later run' ((Get-Notes $c.Inbox).Count -eq 1)

    # 6. Bad job name (outside [A-Za-z0-9-]) -> "bad name" note that does NOT contain the file name
    $c = New-Case 'case6'
    $badName = 'bad name!.job.md'
    New-OldFile (Join-Path $c.Channel "jobs\$badName") 'task: test job'
    Invoke-Watch $c.Channel $c.Hub | Out-Null
    $notes = Get-Notes $c.Inbox
    $text = Get-NoteText $c.Inbox
    Check '6 bad name -> exactly one note' ($notes.Count -eq 1)
    Check '6 note is a bad-name note' ($text -match 'Muse file with a bad name')
    Check '6 note file is bad-name' ($notes.Count -eq 1 -and $notes[0].Name -match 'job-bad-name\.md$')
    Check '6 note does not contain the bad file name' ($text -notmatch [regex]::Escape('bad name!'))

    # 7. -DryRun writes no note and no state file
    $c = New-Case 'case7'
    New-OldFile (Join-Path $c.Channel 'jobs\20261208-1300-foo.job.md') 'task: test job'
    $out = Invoke-Watch $c.Channel $c.Hub -DryRun
    Check '7 DryRun -> no note' ((Get-Notes $c.Inbox).Count -eq 0)
    Check '7 DryRun -> no state file' (-not (Test-Path -LiteralPath $c.StateFile))
    Check '7 DryRun -> says would write' ((@($out) -join "`n") -match 'would write')
}
finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "$passed passed, $failed failed"
if ($failed) { exit 1 }
exit 0
