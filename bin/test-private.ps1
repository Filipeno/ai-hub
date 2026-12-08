# Offline test for the -Private / edit-mode hardening: nothing leaves the PC, no helper is called.
#   pwsh -NoProfile -File bin\test-private.ps1      prints "<n> passed, <m> failed", exit 1 on any failure
$ErrorActionPreference = 'Stop'
$bin = $PSScriptRoot
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('private-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $tmp | Out-Null
$pass = 0; $fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') { if ($ok) { $script:pass++; Write-Host "pass $name" } else { $script:fail++; Write-Host "FAIL $name $detail" } }
function Run([string[]]$a, [hashtable]$env = @{}) {
    foreach ($k in $env.Keys) { Set-Item "env:$k" $env[$k] }
    try { $o = & pwsh -NoProfile -File @a 2>&1 | Out-String; return @{ code = $LASTEXITCODE; text = $o } }
    finally { foreach ($k in $env.Keys) { Remove-Item "env:$k" -ErrorAction SilentlyContinue } }
}
try {
    $src = Join-Path $tmp 'small.txt'; Set-Content $src 'hello'

    # 1. route.ps1 -Private puts -Private into every command it prints
    $r = Run @("$bin\route.ps1", '-Task', 'summarize this file', '-Source', $src, '-Private')
    Check 'route -Private: fanout command carries -Private' ($r.text -match 'fanout\.ps1.*-Private') $r.text
    $r = Run @("$bin\route.ps1", '-Task', 'fix the bug', '-Edit', '-Private')
    Check 'route -Private -Edit: ask command carries -Private' ($r.text -match 'ask\.ps1.*-Private') $r.text
    $r = Run @("$bin\route.ps1", '-Task', ('explain how hashing works in detail and compare the common algorithms ' * 6), '-Private')
    Check 'route -Private: plain ask command carries -Private' ($r.text -match 'ask\.ps1.*-Private') $r.text

    # 2. fanout -Private with a kind that has no private helper: error, no fallback to gemini, nothing sent
    $out = Join-Path $tmp 'out.md'
    $r = Run @("$bin\fanout.ps1", '-Task', 'extract names', '-Source', $src, '-Kind', 'extract', '-Out', $out, '-Private')
    Check 'fanout -Private: no private lane -> error exit 2' ($r.code -eq 2 -and $r.text -match 'no private helper') "$($r.code) $($r.text)"
    Check 'fanout -Private: no output written' (-not (Test-Path $out))

    # 3. ask.ps1 -AnswerId: a question file without privacy flags resumes as private (fail closed)
    $state = Join-Path $tmp 'state'; New-Item -ItemType Directory -Force (Join-Path $state 'questions') | Out-Null
    $q = [pscustomobject]@{ id = 'x1'; helper = 'gemini'; mode = 'read'; dir = $tmp; out = (Join-Path $tmp 'a.md'); task = 'secret job'; kind = 'general'; effort = 'low'; question = 'which?'; qa = @() }
    $q | ConvertTo-Json | Set-Content (Join-Path $state 'questions\x1.json')
    $r = Run @("$bin\ask.ps1", '-AnswerId', 'x1', '-Answer', 'blue') @{ AIHUB_STATE = $state }
    Check 'ask -AnswerId: old question file resumes as private, gemini refused' ($r.code -eq 2 -and $r.text -match 'not a private helper') "$($r.code) $($r.text)"

    # 4. a saved private flag is restored even for a non-private-looking helper
    $q | Add-Member private $true -Force; $q | Add-Member noFallback $true -Force
    $q | ConvertTo-Json | Set-Content (Join-Path $state 'questions\x1.json')
    $r = Run @("$bin\ask.ps1", '-AnswerId', 'x1', '-Answer', 'blue') @{ AIHUB_STATE = $state }
    Check 'ask -AnswerId: saved private=true is restored' ($r.code -eq 2 -and $r.text -match 'not a private helper') "$($r.code) $($r.text)"

    # 5. source checks: Save-Question writes the flags, Codex edit mode keeps the job folder
    $ask = Get-Content "$bin\ask.ps1" -Raw
    Check 'Save-Question stores private and noFallback' ($ask -match 'private = \[bool\]\$Private; noFallback = \[bool\]\$NoFallback')
    Check 'Codex edit mode: -C stays the job folder (hub root only for read jobs)' ($ask -match '\$codexDir = if \(\$Mode -ne ''edit'' -and \$Dir\.StartsWith')
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "$pass passed, $fail failed"
exit $(if ($fail) { 1 } else { 0 })
