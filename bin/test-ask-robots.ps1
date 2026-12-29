# Offline test: what ask.ps1 does with a browser robot's exit code. Fake robots in a temp hub: no network, no sign-in.
param([string]$Ask = (Join-Path $PSScriptRoot 'ask.ps1'))   # another copy of ask.ps1, to prove a case catches it
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot
$hub = Join-Path ([IO.Path]::GetTempPath()) ('ask-robots-' + [guid]::NewGuid().ToString('N'))
$old = $env:AIHUB_STATE, $env:AIHUB_ROUTING
$failed = 0
try {
    Copy-Item (Join-Path $repo 'bin') (Join-Path $hub 'bin') -Recurse
    $route = Get-Content (Join-Path $repo 'routing.json') -Raw | ConvertFrom-Json -AsHashtable
    $route.kinds.general.chain = @('gemini-app', 'perplexity')   # so there is a helper after each robot
    $route | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $hub 'routing.json')
    # The copy gets its own robot locks (a real robot job must not be waited for) and no Perplexity API key.
    $src = (Get-Content $Ask -Raw).Replace("-app-robot')", "-app-robot-test')") -replace '(?m)^function Get-PerplexityKey \{', "function Get-PerplexityKey {`n    return `$null"
    Set-Content (Join-Path $hub 'bin\ask.ps1') $src
    @{ enabled = @('perplexity', 'gemini-app') } | ConvertTo-Json | Set-Content (Join-Path $hub 'config.json')
    foreach ($app in 'perplexity', 'gemini') {
        New-Item -ItemType Directory -Force (Join-Path $hub "$app-app") | Out-Null
        Set-Content (Join-Path $hub "$app-app\ask.mjs") @"
import { writeFileSync } from 'node:fs'
const code = Number(process.env.FAKE_$($app.ToUpper()) ?? 0)
if (code) console.error('FAILED: fake robot, log in page missing (step: test)')
else writeFileSync(process.argv[process.argv.indexOf('--out') + 1], 'answer from $app')
process.exit(code)
"@
    }
    $env:AIHUB_ROUTING = $null
    function Test-Case([string]$name, [string]$helper, [int]$code, [string]$next, [string]$text) {
        $env:AIHUB_STATE = Join-Path $hub "state-$([guid]::NewGuid().ToString('N'))"
        $route.kinds.general.chain = @($helper, $(if ($helper -eq 'perplexity') { 'gemini-app' } else { 'perplexity' }))
        $route | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $hub 'routing.json')
        $env:FAKE_PERPLEXITY = if ($helper -eq 'perplexity') { $code } else { 0 }
        $env:FAKE_GEMINI = if ($helper -eq 'gemini-app') { $code } else { 0 }
        $out = & pwsh -NoProfile -File (Join-Path $hub 'bin\ask.ps1') -Helper auto -NoDisk -SkipCheck -Effort low -Dir $hub -Out (Join-Path $hub "answer-$([guid]::NewGuid().ToString('N')).md") -Task 'hello' 2>&1 | Out-String
        $log = Get-Content (Join-Path $env:AIHUB_STATE 'ask.log') -Raw
        $cool = Join-Path $env:AIHUB_STATE 'cooldown.json'
        $parked = (Test-Path $cool) -and (Get-Content $cool -Raw) -match [regex]::Escape($helper)
        if ($out -match "OK helper=$next " -and $log -match [regex]::Escape($text) -and -not $parked) { Write-Output "PASS  $name" }
        else { $script:failed++; Write-Output "FAIL  $name (parked=$parked)`n$out`n$log" }
    }
    Test-Case 'perplexity exit 3: clear text, next helper' 'perplexity' 3 'gemini-app' 'Perplexity robot failed with exit code 3. FAILED: fake robot'
    Test-Case 'perplexity exit 8: permission card text, next helper' 'perplexity' 8 'gemini-app' 'Perplexity stopped on a permission card'
    Test-Case 'perplexity unknown exit 42' 'perplexity' 42 'gemini-app' 'exit code 42'
    Test-Case 'gemini-app exit 8: permission card text, next helper' 'gemini-app' 8 'perplexity' 'Gemini app stopped on a permission card'
    Test-Case 'gemini-app unknown exit 42' 'gemini-app' 42 'perplexity' 'Gemini app robot failed with exit code 42'
}
finally {
    $env:AIHUB_STATE, $env:AIHUB_ROUTING = $old
    Remove-Item Env:FAKE_PERPLEXITY, Env:FAKE_GEMINI -ErrorAction SilentlyContinue
    Remove-Item $hub -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Output "$failed failed"
exit [int]($failed -gt 0)
