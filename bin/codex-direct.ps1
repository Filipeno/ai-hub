# Run one Codex job with a hard write boundary: Codex READS everything, WRITES only inside its job folder.
#   codex-direct.ps1 -TaskFile <file> -JobDir <folder> -Out <answer file> [-Effort low|medium|high] [-Repo <folder>[,<folder>]] [-TimeoutMin 60]
# How: ask.ps1 -Helper codex -Mode edit runs Codex with the job folder as its workspace (sandbox workspace-write, -C = job folder). Before and after the
# run this script takes a manifest of every file under -Repo (path, size, time, SHA-256 up to 1 MB) and compares them. Any file that changed, appeared or
# vanished outside the job folder FAILS the job: the paths go to <JobDir>\boundary.txt and the exit code is 1. Nothing is deleted or reverted; the sender decides.
# -Repo defaults to the git root of the current folder. Skipped when walking: .git, node_modules, and at a repo root state\ files\ inbox\ (hub runtime folders).
# Exit codes: 0 done | 1 failed (Codex failed, no answer, or it wrote outside the job folder) | 2 timeout | 10 Codex asked a question
# Test hook: a `codex` program earlier on PATH (a mock) is used instead of the real one; AIHUB_STATE points the logs elsewhere.
param(
    [Parameter(Mandatory)][string]$TaskFile,
    [Parameter(Mandatory)][string]$JobDir,
    [Parameter(Mandatory)][string]$Out,
    [ValidateSet('', 'low', 'medium', 'high')][string]$Effort = '',
    [string[]]$Repo,
    [int]$TimeoutMin = 60
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\hub.ps1"
if (-not (Test-Path $TaskFile -PathType Leaf)) { Write-Output "ERROR: task file not found: $TaskFile"; exit 1 }
New-Item -ItemType Directory -Force $JobDir | Out-Null
$JobDir = (Resolve-Path $JobDir).Path
$Repo = @($Repo | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
if ($Repo.Count -eq 0) {
    $top = (& git rev-parse --show-toplevel 2>$null)
    $Repo = @(if ($LASTEXITCODE -eq 0 -and $top) { $top } else { (Get-Location).Path })
}
$Repo = @($Repo | ForEach-Object { (Resolve-Path $_).Path })
$skipNames = @('.git', 'node_modules')
$skipAtRoot = @('state', 'files', 'inbox')

function Get-Manifest([string[]]$roots) {
    $m = @{}
    foreach ($root in $roots) {
        $stack = [System.Collections.Generic.Stack[string]]::new(); $stack.Push($root)
        while ($stack.Count) {
            $d = $stack.Pop()
            foreach ($e in Get-ChildItem -LiteralPath $d -Force -ErrorAction SilentlyContinue) {
                if ($e.PSIsContainer) {
                    if ($e.Name -in $skipNames) { continue }
                    if ($e.Parent.FullName -eq $root -and $e.Name -in $skipAtRoot) { continue }
                    if ($e.FullName -eq $JobDir) { continue }
                    $stack.Push($e.FullName)
                } else {
                    if ($e.FullName.StartsWith($JobDir + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { continue }
                    $h = if ($e.Length -le 1MB) { try { (Get-FileHash -LiteralPath $e.FullName -Algorithm SHA256).Hash } catch { 'unreadable' } } else { 'big' }
                    $m[$e.FullName] = "$($e.Length)|$($e.LastWriteTimeUtc.Ticks)|$h"
                }
            }
        }
    }
    return $m
}

$before = Get-Manifest $Repo
$brief = (Get-Content $TaskFile -Raw -Encoding utf8).Trim()
$rules = @"
$brief

--- RULES FOR THIS JOB ---
You may READ any file you need. You may WRITE only inside your current folder (the job folder): put every new or changed file there, keeping its relative path, or write one patch file. Do not modify, create or delete anything else, and never commit, push, publish or delete. Describe what you did in your final answer.
"@
$ask = Join-Path $PSScriptRoot 'ask.ps1'
$askArgs = @('-NoProfile', '-File', $ask, '-Helper', 'codex', '-Mode', 'edit', '-Kind', 'code-edit', '-NoFallback', '-Dir', $JobDir, '-Out', $Out, '-Task', $rules)
if ($Effort) { $askArgs += @('-Effort', $Effort) }
$job = Start-Job -ArgumentList (, $askArgs) -ScriptBlock { param($a) $a = @($a | ForEach-Object { $_ }); $o = & pwsh @a 2>&1 | Out-String; @{ text = $o; code = $LASTEXITCODE } }
if (-not (Wait-Job $job -Timeout ($TimeoutMin * 60))) {
    Stop-Job $job; Remove-Job $job -Force
    Write-Output "TIMEOUT: Codex did not finish within $TimeoutMin minute(s)."
    exit 2
}
$res = Receive-Job $job; Remove-Job $job -Force
$code = [int]$res.code
$lastLine = ($res.text.Trim() -split "`r?`n" | Select-Object -Last 1)

# ---- boundary check, before anything else is believed ----
$after = Get-Manifest $Repo
$changed = @()
foreach ($k in $after.Keys) { if (-not $before.ContainsKey($k)) { $changed += "new: $k" } elseif ($before[$k] -ne $after[$k]) { $changed += "changed: $k" } }
foreach ($k in $before.Keys) { if (-not $after.ContainsKey($k)) { $changed += "deleted: $k" } }
if ($changed.Count -gt 0) {
    $shown = @($changed | Sort-Object | Select-Object -First 50)
    Set-Content (Join-Path $JobDir 'boundary.txt') (@("Codex changed $($changed.Count) file(s) outside its job folder ($JobDir). Nothing was reverted or deleted.") + $shown)
    Write-Output "FAILED: Codex changed $($changed.Count) file(s) outside its job folder: $(($shown | Select-Object -First 5) -join '; ')$(if ($changed.Count -gt 5) { ' ...' }). See $(Join-Path $JobDir 'boundary.txt')"
    exit 1
}

if ($code -eq 10) { Write-Output $res.text.Trim(); exit 10 }
if ($code -ne 0) { Write-Output "FAILED: Codex job failed (code $code): $lastLine"; exit 1 }
if (-not (Test-Path $Out)) { Write-Output 'FAILED: Codex returned success but wrote no answer file.'; exit 1 }
$written = @(Get-ChildItem -LiteralPath $JobDir -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName.Substring($JobDir.Length + 1) } | Where-Object { $_ -notin 'boundary.txt', 'files.txt', 'envelope.json', 'result.json', 'answer.md' -and $_ -ne (Split-Path $Out -Leaf) })
Set-Content (Join-Path $JobDir 'files.txt') $written
Write-Output "OK out=$Out files_written=$($written.Count)"
exit 0
