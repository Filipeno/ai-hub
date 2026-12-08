# Shared code for OpenAI-compatible helpers (groq, local, oracle ...). Everything about a helper is DATA in routing.json
# (helpers.<name>.openai_compat = true, base_url, key_file, kinds, max_input_kb, rpm, tpm, daily_cap, private, trains_on_data ...).
# Dot-source this file; it defines functions only. Used by ask.ps1, usage.ps1, selftest.ps1.
# Keys: DPAPI SecureString files in %LOCALAPPDATA%\ai-hub\keys\<name>.key (written by set-llm-key.ps1). The key is read to plain text
# only inside Invoke-OpenAICompat / the probe, is never printed, logged or written, and error text is scrubbed of it.
# Test overrides: AIHUB_STATE (state folder), AIHUB_KEYS_DIR (key folder).

function Get-OACStateDir { if ($env:AIHUB_STATE) { $env:AIHUB_STATE } else { 'D:\ai-hub\state' } }
function Get-OACKeysDir { if ($env:AIHUB_KEYS_DIR) { $env:AIHUB_KEYS_DIR } else { Join-Path $env:LOCALAPPDATA 'ai-hub\keys' } }
function Test-OACHelper($route, [string]$name) { [bool]($route.helpers -and $route.helpers.ContainsKey($name) -and $route.helpers[$name].openai_compat) }

function Test-OACKeyFile($cfg) { [bool]($cfg.key_file -and (Test-Path (Join-Path (Get-OACKeysDir) $cfg.key_file))) }
function Get-OACKey($cfg) {
    if (-not $cfg.key_file) { return $null }
    $f = Join-Path (Get-OACKeysDir) $cfg.key_file
    if (-not (Test-Path $f)) { return $null }
    try {
        $sec = (Get-Content $f -Raw).Trim() | ConvertTo-SecureString
        return [System.Net.NetworkCredential]::new('', $sec).Password
    } catch { return $null }
}
function Remove-OACSecret([string]$text, [string]$key) { if ($key -and $text) { $text.Replace($key, '***') } else { $text } }

function Get-OACParkedUntil([string]$name) {
    $f = Join-Path (Get-OACStateDir) 'cooldown.json'
    if (-not (Test-Path $f)) { return 0 }
    try { $c = Get-Content $f -Raw | ConvertFrom-Json -AsHashtable; if ($c.ContainsKey($name)) { return [int64]$c[$name] } } catch {}
    return 0
}

# ---- counters: daily request count + rolling 60 s window (requests, estimated tokens) ----
function Use-OACLock([string]$name, [scriptblock]$body) {
    $lock = [System.Threading.Mutex]::new($false, "Global\ai-hub-oac-$name")
    try { [void]$lock.WaitOne(10000) } catch [System.Threading.AbandonedMutexException] {}
    try { & $body } finally { try { $lock.ReleaseMutex() } catch {} }
}
function Read-OACCounter([string]$name) {
    $f = Join-Path (Get-OACStateDir) "$name-count.json"
    $today = (Get-Date).ToString('yyyy-MM-dd')
    $c = @{ date = $today; count = 0; recent = @() }
    if (Test-Path $f) {
        try { $j = Get-Content $f -Raw | ConvertFrom-Json -AsHashtable; if ($j.date -eq $today) { $c = $j; if (-not $c.recent) { $c.recent = @() } } } catch {}
    }
    return $c
}
function Get-OACCount([string]$name) { [int](Read-OACCounter $name).count }

# Returns @{ ok = $true } after counting the request, or @{ ok = $false; reason = 'cap'|'wait'; wait = <seconds> }.
function Reserve-OACRequest([string]$name, $cfg, [int]$tokens) {
    $f = Join-Path (Get-OACStateDir) "$name-count.json"
    Use-OACLock $name {
        $c = Read-OACCounter $name
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        if ([int]$cfg.daily_cap -gt 0 -and [int]$c.count -ge [int]$cfg.daily_cap) { return @{ ok = $false; reason = 'cap'; wait = 0 } }
        $recent = @($c.recent | Where-Object { $now - [int64]$_[0] -lt 60 })
        $usedTok = [int](($recent | ForEach-Object { [int]$_[1] } | Measure-Object -Sum).Sum)
        $tooMany = ([int]$cfg.rpm -gt 0 -and $recent.Count -ge [int]$cfg.rpm)
        $tooBig = ([int]$cfg.tpm -gt 0 -and ($usedTok + $tokens) -gt [int]$cfg.tpm)
        if ($tooMany -or $tooBig) {
            $wait = if ($recent.Count) { [math]::Max(1, 61 - ($now - [int64]$recent[0][0])) } else { 1 }
            return @{ ok = $false; reason = 'wait'; wait = [int]$wait }
        }
        $c.recent = @($recent) + , @($now, $tokens)
        $c.count = [int]$c.count + 1
        $tmp = "$f.$PID.tmp"
        $c | ConvertTo-Json -Depth 4 | Set-Content $tmp -Encoding utf8
        Move-Item $tmp $f -Force
        return @{ ok = $true }
    }
}

# ---- readiness: config, key, parking, daily cap, and (local/oracle) GET /models within 2 s. Never starts anything. ----
function Test-OACEndpoint($cfg, [int]$seconds = 2) {
    try {
        $h = @{}
        $key = Get-OACKey $cfg
        if ($key) { $h['Authorization'] = "Bearer $key" }
        $r = Invoke-WebRequest -Uri ($cfg.base_url.TrimEnd('/') + '/models') -Headers $h -TimeoutSec $seconds -SkipHttpErrorCheck -UseBasicParsing
        return ([int]$r.StatusCode -eq 200)
    } catch { return $false }
}
function Test-OACReady($route, [string]$name, [switch]$NoProbe) {
    if (-not (Test-OACHelper $route $name)) { return [pscustomobject]@{ ready = $false; reason = 'not configured' } }
    $cfg = $route.helpers[$name]
    if (-not $cfg.enabled -or -not "$($cfg.base_url)".Trim()) { return [pscustomobject]@{ ready = $false; reason = 'disabled' } }
    if ($cfg.key_file -and -not $cfg.key_optional -and -not (Test-OACKeyFile $cfg)) { return [pscustomobject]@{ ready = $false; reason = 'no key' } }
    if ((Get-OACParkedUntil $name) -gt [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) { return [pscustomobject]@{ ready = $false; reason = 'cooldown' } }
    if ([int]$cfg.daily_cap -gt 0 -and (Get-OACCount $name) -ge [int]$cfg.daily_cap) { return [pscustomobject]@{ ready = $false; reason = 'cap' } }
    if ($cfg.probe_models -and -not $NoProbe) {
        $secs = [int]($route.limits.local_probe_seconds ?? 2)
        if (-not (Test-OACEndpoint $cfg $secs)) { return [pscustomobject]@{ ready = $false; reason = 'not running' } }
    }
    return [pscustomobject]@{ ready = $true; reason = '' }
}

# ---- the one shared call: POST /chat/completions (system + user), write the answer to -Out ----
# Returns @{ ok; model } or @{ ok = $false; reason = limit|busy|auth|model_gone|skip|cap|error; detail; parkHours }. The caller parks and logs.
# TEXT ONLY: the helper gets no tools and no files; a code-edit style request comes back as proposed code or a diff in the answer.
function Invoke-OpenAICompat {
    param($Route, [string]$Name, [string]$Prompt, [string]$Material, [string]$Out, [string]$Effort = 'medium', [string]$Model)
    $cfg = $Route.helpers[$Name]
    $system = 'You are a text-only assistant inside a helper pipeline. You cannot read or change files and have no tools. If asked to edit code, reply with the proposed code or a unified diff as text; nothing is written to disk. Answer directly and concisely.'
    $user = if ($Material) { "$Prompt`n`n--- MATERIAL ---`n$Material" } else { $Prompt }
    $maxKb = [int]($cfg.max_input_kb ?? 0)
    if ($maxKb -gt 0 -and $user.Length -gt $maxKb * 1KB) {
        return @{ ok = $false; reason = 'skip'; detail = "input is $([int]($user.Length / 1KB)) KB, over the $maxKb KB $Name takes" }
    }
    $tokens = [int][math]::Ceiling(($user.Length + $system.Length) / 3.0) + 500   # rough: chars/3 + room for the answer
    if ([int]$cfg.tpm -gt 0 -and $tokens -gt [int]$cfg.tpm) { return @{ ok = $false; reason = 'skip'; detail = "about $tokens tokens, over the $($cfg.tpm) tokens/min $Name allows" } }
    for ($try = 0; ; $try++) {
        $res = Reserve-OACRequest $Name $cfg $tokens
        if ($res.ok) { break }
        if ($res.reason -eq 'cap') { return @{ ok = $false; reason = 'cap'; detail = "daily cap of $($cfg.daily_cap) requests reached" } }
        if ($res.wait -gt 30 -or $try -ge 3) { return @{ ok = $false; reason = 'skip'; detail = "per-minute limit; next slot in $($res.wait) s" } }
        Start-Sleep -Seconds $res.wait
    }
    $key = Get-OACKey $cfg
    $headers = @{}
    if ($key) { $headers['Authorization'] = "Bearer $key" }
    $models = if ($Model) { @($Model) } else { @($Route.models[$Name][$Effort]) }
    $timeout = [int]($cfg.timeout_seconds ?? 60)
    $url = $cfg.base_url.TrimEnd('/') + '/chat/completions'
    $last = @{ ok = $false; reason = 'model_gone'; detail = "no model of $Name accepted" }
    try {
        foreach ($m in $models) {
            $body = @{ model = $m; stream = $false; messages = @(@{ role = 'system'; content = $system }, @{ role = 'user'; content = $user }) } | ConvertTo-Json -Depth 6 -Compress
            try {
                $resp = Invoke-WebRequest -Uri $url -Method Post -Headers $headers -Body ([Text.Encoding]::UTF8.GetBytes($body)) -ContentType 'application/json; charset=utf-8' -TimeoutSec $timeout -SkipHttpErrorCheck -UseBasicParsing
            } catch {
                $msg = Remove-OACSecret "$($_.Exception.Message)" $key
                return @{ ok = $false; reason = 'busy'; detail = "no answer from ${Name}: $msg" }
            }
            $code = [int]$resp.StatusCode
            $j = $null; try { $j = $resp.Content | ConvertFrom-Json } catch {}
            $errMsg = Remove-OACSecret "$($j.error.message)" $key
            if ($errMsg.Length -gt 150) { $errMsg = $errMsg.Substring(0, 150) }
            if ($code -eq 200) {
                $text = "$($j.choices[0].message.content)"
                if (-not $text.Trim()) { return @{ ok = $false; reason = 'error'; detail = "$m returned an empty answer" } }
                Set-Content -LiteralPath $Out -Value $text -Encoding utf8
                return @{ ok = $true; model = "$Name/$m" }
            }
            if ($code -eq 429) {
                $ra = 0.0; $raw = "$(@($resp.Headers['Retry-After'])[0])"
                if (-not [double]::TryParse($raw, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$ra)) { $ra = 0.0 }
                $hours = if ($ra -gt 0) { [math]::Min([math]::Max($ra, 30) / 3600.0, 24) } else { [double]($Route.limits.park_hours.limit ?? 5) }
                return @{ ok = $false; reason = 'limit'; detail = "HTTP 429 on ${m}: $errMsg (Retry-After $raw)"; parkHours = $hours }
            }
            if ($code -in 401, 403) { return @{ ok = $false; reason = 'auth'; detail = "HTTP $code key rejected by ${Name}" } }
            if ($code -ge 500) { return @{ ok = $false; reason = 'busy'; detail = "HTTP $code from ${Name}: $errMsg" } }
            if ($code -eq 404 -or ($code -eq 400 -and $errMsg -match 'model')) { $last = @{ ok = $false; reason = 'model_gone'; detail = "model $m not available: $errMsg" }; continue }
            return @{ ok = $false; reason = 'error'; detail = "HTTP $code from ${Name}: $errMsg" }
        }
        return $last
    } finally { $key = $null; $headers = $null }
}

# Selftest check: returns @{ status = 'ok'|'skip'|'fail'; detail }. Missing key / server not running / disabled / parked is a skip, not a failure.
function Test-OACSelf($Route, [string]$Name, [string]$TmpDir) {
    $r = Test-OACReady $Route $Name
    if (-not $r.ready) { return @{ status = 'skip'; detail = "skipped: $($r.reason)" } }
    New-Item -ItemType Directory -Force $TmpDir | Out-Null
    $out = Join-Path $TmpDir "$Name.md"
    Remove-Item $out -ErrorAction SilentlyContinue
    $x = Invoke-OpenAICompat -Route $Route -Name $Name -Prompt 'Reply with just the word: ok' -Out $out -Effort low
    $ans = if (Test-Path $out) { (Get-Content $out -Raw).Trim() } else { '' }
    if ($x.ok -and $ans -match '\bok\b') { return @{ status = 'ok'; detail = 'answered' } }
    if (-not $x.ok -and $x.reason -in 'limit', 'cap', 'skip') { return @{ status = 'skip'; detail = "skipped: $($x.reason) $($x.detail)" } }
    return @{ status = 'fail'; detail = if ($x.ok) { 'answer did not contain ok' } else { "$($x.reason): $($x.detail)" } }
}
