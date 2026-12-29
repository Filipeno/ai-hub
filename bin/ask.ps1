# Run one job on the best helper AI, with model + effort chosen per task, automatic fallback, and question passing.
#   ask.ps1 -Task "<brief>" [-TaskFile <UTF-8 file>] [-Out <answer file>] [-Dir <folder>] [-Kind <kind>] [-Effort low|medium|high] [-Helper auto|gemini|gemini-app|codex|agy]
#           [-Mode read|edit] [-InputFile <material file>] [-DriveFile "name.md"] [-NoDisk] [-Model <override>] [-NoFallback]
#   ask.ps1 -AnswerId <id> -Answer "<text>"      answer a helper's question and run the job again
# Routing knowledge lives in <hub>\routing.json (who is good at what, models per effort, limits). Edit that, not this.
#   -Kind    web-research | big-read | summarize | extract | qa | second-opinion | code-edit | image | code-propose | review | general (default general).
#            It sets the helper order and the default effort. -Helper (not auto) puts one helper first.
#   -Effort  low = fast and cheap model, medium = everyday, high = strongest free model with long thinking.
#            It picks the model: Gemini CLI model list, Gemini app model + thinking level, Codex reasoning effort, agy model.
#   -TaskFile reads the task from a UTF-8 text file (use it for long briefs or text that shell quoting could change).
#   -Dir/-Out are optional: the default is <hub>\files\<kind>-<yyyyMMdd-HHmmss>\answer.md.
#   -InputFile  material for the job (text). Gemini CLI/Codex get it on stdin (one request, no folder roaming);
#            the Gemini app gets it uploaded as a file. Keep it under the chunk limits in routing.json (fanout.ps1 splits big input).
#   -NoDisk  the task needs nothing from the PC's disk, so the Gemini app may take it without attached files.
# Helpers: groq / local / oracle (OpenAI-compatible, text only, data in routing.json; lib\openai-compat.ps1) | gemini (free API keys) | gemini-app (Google AI plan, hidden Chrome, 25 jobs/day) | codex (only one that edits) | agy (tiny weekly quota).
# Questions: every brief tells the helper to reply "QUESTION: ..." instead of guessing; saved in <hub>\state\questions, exit 10.
# Exit codes: 0 done | 2 bad arguments | 3 no helper could do it | 10 the helper asked a question (answer with -AnswerId)
param(
    [ValidateSet('auto', 'gemini', 'gemini-app', 'perplexity', 'codex', 'agy', 'groq', 'local', 'oracle', 'muse')][string]$Helper = 'auto',
    [ValidateSet('read', 'edit')][string]$Mode = 'read',
    [string]$Kind = 'general',
    [ValidateSet('', 'low', 'medium', 'high')][string]$Effort = '',
    [string]$Dir,
    [string]$Out,
    [string]$Task,
    [string]$TaskFile,
    [string]$InputFile,
    [string]$Model,
    [switch]$NoDisk,
    [switch]$Private,      # input must not leave this PC: only helpers marked private in routing.json (local) may take it
    [switch]$SkipCheck,   # diagnostic probes (such as selftest) intentionally use very short answers
    [switch]$NoFallback,   # run only the named -Helper; fail instead of moving to the next one (used by council.ps1)
    [string]$Thread,       # named thread: the same name continues that helper's earlier conversation (codex, gemini-app, perplexity only)
    [string]$AnswerId,
    [string]$Answer,
    [string[]]$DriveFile   # file names in your Google Drive to attach (gemini-app only; works for folders you sync to Drive)
)

. "$PSScriptRoot\lib\hub.ps1"
$hub = $script:Hub
$cfg = Get-HubConfig

# Muse is a browser bot and async (minutes): ask.ps1 only hands the job over to ask-muse.ps1; Muse is never part of a fallback chain.
if ($Helper -eq 'muse') {
    if ($Private) { Write-Output 'ERROR: -Private: Muse is a cloud agent, not a private helper.'; exit 2 }
    if ($Mode -eq 'edit') { Write-Output 'ERROR: Muse never edits files on this PC (use -Kind code-propose, or Codex for edits).'; exit 2 }
    if ($DriveFile) { Write-Output 'ERROR: -DriveFile is not supported with -Helper muse (Muse reads Drive itself: name the file in the task).'; exit 2 }
    if ($AnswerId) { Write-Output 'ERROR: -AnswerId is not supported with -Helper muse.'; exit 2 }
    if ($TaskFile) { if ($Task) { Write-Output 'ERROR: use either -Task or -TaskFile, not both.'; exit 2 }; $museTask = Get-Content $TaskFile -Raw -Encoding utf8 } else { $museTask = $Task }
    if ($InputFile) { if (-not (Test-Path $InputFile -PathType Leaf)) { Write-Output "ERROR: input file not found: $InputFile"; exit 2 }; $museTask = "$museTask`n`n--- MATERIAL ---`n" + (Get-Content $InputFile -Raw -Encoding utf8) }
    $fw = @{ Task = $museTask; Kind = $Kind }
    if ($Effort) { $fw.Effort = $Effort }
    if ($Out) { $fw.Out = $Out }
    if ($Thread) { $fw.Topic = $Thread }
    & (Join-Path $PSScriptRoot 'ask-muse.ps1') @fw
    exit $LASTEXITCODE
}
$stateDir = if ($env:AIHUB_STATE) { $env:AIHUB_STATE } else { Join-Path $hub 'state' }   # AIHUB_STATE / AIHUB_ROUTING: test overrides
$questionDir = Join-Path $stateDir 'questions'
$cooldownFile = Join-Path $stateDir 'cooldown.json'
$appCountFile = Join-Path $stateDir 'gemini-app-count.json'
$pplxCountFile = Join-Path $stateDir 'perplexity-count.json'
$logFile = Join-Path $stateDir 'ask.log'
New-Item -ItemType Directory -Force $stateDir, $questionDir | Out-Null

$route = Get-Content $(if ($env:AIHUB_ROUTING) { $env:AIHUB_ROUTING } else { Join-Path $hub 'routing.json' }) -Raw | ConvertFrom-Json -AsHashtable
. (Join-Path $PSScriptRoot 'lib\openai-compat.ps1')
$AppDailyCap = [int]$route.limits.gemini_app_daily_cap
$park = $route.limits.park_hours

$limitRx = 'usage limit|hit your .{0,20}limit|quota|rate.?limit|429|exhausted|too many requests|try again (later|in)|capacity|limit (is )?reached'
$busyRx = 'high demand|503|overloaded|temporarily unavailable'
$goneRx = 'no longer available|404|not found for api|is not found'
$authRx = 'not logged in|log ?in|unauthenticated|401|403|api key|ineligible|no longer supported|not signed in'
$questionRule = "If you cannot do this task well without more information, do not guess: reply with only one line that starts with QUESTION: followed by your question."

function Write-Log([string]$msg) { Add-Content $logFile ("{0:yyyy-MM-dd HH:mm} {1}" -f (Get-Date), $msg) }

# ---- answering a question: load the saved job and run it again with the answer ----
$qa = @()
if ($AnswerId) {
    $qFile = Join-Path $questionDir "$AnswerId.json"
    if (-not (Test-Path $qFile)) { Write-Output "ERROR: no open question with id $AnswerId."; exit 2 }
    if (-not $Answer) { Write-Output 'ERROR: -Answer "<text>" is required with -AnswerId.'; exit 2 }
    $saved = Get-Content $qFile -Raw | ConvertFrom-Json
    $Helper = $saved.helper; $Mode = $saved.mode; $Dir = $saved.dir; $Out = $saved.out; $Task = $saved.task
    $DriveFile = @($saved.driveFile | Where-Object { $_ }); $Kind = "$($saved.kind)"; $Effort = "$($saved.effort)"; $InputFile = "$($saved.inputFile)"
    if (-not $Thread -and $saved.thread) { $Thread = "$($saved.thread)" }   # a question re-run keeps its thread
    if (-not $Kind) { $Kind = 'general' }
    # A resumed job keeps its privacy flags. A question file without them (older format) is treated as private: fail closed.
    $Private = if ($saved.PSObject.Properties['private']) { [bool]$saved.private } else { $true }
    if ($saved.PSObject.Properties['noFallback']) { $NoFallback = [bool]$saved.noFallback }
    $qa = @($saved.qa | Where-Object { $_ }) + @([pscustomobject]@{ q = $saved.question; a = $Answer })
    Remove-Item $qFile
    Get-ChildItem (Join-Path $hub 'inbox\claude') -Filter "*$AnswerId*.md" -ErrorAction SilentlyContinue |
        Move-Item -Destination (Join-Path $hub 'inbox\claude\done') -Force
    Write-Log "answer to $AnswerId given; running again"
}
if ($TaskFile) {
    if ($Task) { Write-Output 'ERROR: use either -Task or -TaskFile, not both.'; exit 2 }
    if (-not (Test-Path $TaskFile -PathType Leaf)) { Write-Output "ERROR: task file not found: $TaskFile"; exit 2 }
    $Task = Get-Content $TaskFile -Raw -Encoding utf8
}
if (-not $Task -or -not $Task.Trim()) { Write-Output 'ERROR: -Task or -TaskFile is required (or -AnswerId and -Answer).'; exit 2 }
if ($Thread -and $Thread -cnotmatch '^[a-z0-9-]{1,40}$') { Write-Output 'ERROR: -Thread must be 1-40 characters from a-z, 0-9 and "-".'; exit 2 }
if (-not $Dir) { $Dir = Join-Path $hub ('files\{0}-{1}' -f $Kind, (Get-Date -Format 'yyyyMMdd-HHmmss')) }
if (-not $Out) { $Out = Join-Path $Dir 'answer.md' }
if ($InputFile -and -not (Test-Path $InputFile)) { Write-Output "ERROR: input file not found: $InputFile"; exit 2 }
$outParent = Split-Path $Out -Parent
New-Item -ItemType Directory -Force $Dir | Out-Null
if ($outParent) { New-Item -ItemType Directory -Force $outParent | Out-Null }

$kindInfo = if ($route.kinds.ContainsKey($Kind)) { $route.kinds[$Kind] } else { $route.kinds['general'] }
if (-not $Effort) { $Effort = $kindInfo.effort }
if ($kindInfo.noDisk) { $NoDisk = [switch]::Present }
if ($kindInfo.edit -and $Mode -eq 'read') { $Mode = 'edit' }

$prompt = $Task
foreach ($p in $qa) { $prompt += "`n`nEarlier you asked: $($p.q)`nAnswer: $($p.a)" }
$prompt += "`n`n$questionRule"

# ---- cooldowns (ids: codex, agy, gemini-app, gemini#<last4>@<model> = one key on one model, gemini@<model> = model busy/gone) ----
function Get-Cooldown {
    if (Test-Path $cooldownFile) { try { return Get-Content $cooldownFile -Raw | ConvertFrom-Json -AsHashtable } catch {} }
    return @{}
}
function Set-Cooldown([string]$who, [double]$hours) {
    # Several ask.ps1 processes can run at once (fanout.ps1): take a machine-wide lock around the read-modify-write.
    $lock = [System.Threading.Mutex]::new($false, 'Global\ai-hub-cooldown')
    try { [void]$lock.WaitOne(10000) } catch [System.Threading.AbandonedMutexException] {}
    try {
        $c = Get-Cooldown
        $c[$who] = [DateTimeOffset]::UtcNow.AddHours($hours).ToUnixTimeSeconds()
        $c | ConvertTo-Json | Set-Content $cooldownFile
    } finally { try { $lock.ReleaseMutex() } catch {} }
}
function Test-Cooldown([string]$who) {
    $c = Get-Cooldown
    return ($c.ContainsKey($who) -and [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -lt [int64]$c[$who])
}

# ---- Gemini keys: the file named by geminiKeysFile in config.json (default ~\.gemini\api-keys.txt, one per line), else the user env variable. Never printed or logged. ----
function Get-GeminiKeys {
    $f = $cfg.geminiKeysFile
    $keys = @()
    if (Test-Path $f) { $keys = @(Get-Content $f | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') }) }
    if ($keys.Count -eq 0) {
        $k = [Environment]::GetEnvironmentVariable('GEMINI_API_KEY', 'User')
        if ($k) { $keys = @($k) }
    }
    return ,$keys
}
function Get-GeminiModels { if ($Model) { return ,@($Model) } else { return ,@($route.models.gemini[$Effort]) } }
function Test-GeminiReady {
    foreach ($m in (Get-GeminiModels)) {
        if (Test-Cooldown "gemini@$m") { continue }
        foreach ($k in (Get-GeminiKeys)) { if (-not (Test-Cooldown ("gemini#" + $k.Substring($k.Length - 4) + "@$m"))) { return $true } }
    }
    return $false
}

# ---- Gemini app daily cap ----
function Get-AppCount {
    $today = (Get-Date).ToString('yyyy-MM-dd')
    if (Test-Path $appCountFile) { try { $c = Get-Content $appCountFile -Raw | ConvertFrom-Json; if ($c.date -eq $today) { return [int]$c.count } } catch {} }
    return 0
}
function Add-AppCount { @{ date = (Get-Date).ToString('yyyy-MM-dd'); count = (Get-AppCount) + 1 } | ConvertTo-Json | Set-Content $appCountFile }

# ---- Perplexity (pay-as-you-go API): key, and a daily job cap so a loop cannot run up a bill ----
function Get-PerplexityKey {
    $f = $cfg.perplexityKeyFile
    if ($f -and (Test-Path $f)) { $k = (Get-Content $f -Raw).Trim(); if ($k) { return $k } }
    return [Environment]::GetEnvironmentVariable('PERPLEXITY_API_KEY', 'User')
}
function Get-PplxCount {
    $today = (Get-Date).ToString('yyyy-MM-dd')
    if (Test-Path $pplxCountFile) { try { $c = Get-Content $pplxCountFile -Raw | ConvertFrom-Json; if ($c.date -eq $today) { return [int]$c.count } } catch {} }
    return 0
}
function Add-PplxCount { @{ date = (Get-Date).ToString('yyyy-MM-dd'); count = (Get-PplxCount) + 1 } | ConvertTo-Json | Set-Content $pplxCountFile }

# ---- named threads (-Thread <name>): a follow-up job continues that helper's earlier conversation ----
# state\threads.json = { "<name>": { "<helper>": { "id_or_url": "...", "updated": <unix seconds> } } }. Only codex (session id), gemini-app and
# perplexity (chat URL) have threads; each helper keeps its own entry under the name, so a fallback to another helper starts fresh there.
# An entry unused for 7 days expires. A thread that no longer works never fails the job: the helper starts fresh and the entry is replaced.
$threadFile = Join-Path $stateDir 'threads.json'
$threadHelpers = @('codex', 'gemini-app', 'perplexity')
$threadTtl = 7 * 86400
function Use-ThreadLock([scriptblock]$body) {
    $lock = [System.Threading.Mutex]::new($false, 'Global\ai-hub-threads')
    try { [void]$lock.WaitOne(10000) } catch [System.Threading.AbandonedMutexException] {}
    try { & $body } finally { try { $lock.ReleaseMutex() } catch {} }
}
function Read-Threads {
    if (Test-Path $threadFile) {
        try { $t = Get-Content $threadFile -Raw | ConvertFrom-Json -AsHashtable; if ($t -is [hashtable]) { return $t } } catch { Write-Log 'threads.json unreadable: continuing with no threads' }
    }
    return @{}
}
function Write-Threads($t) {   # temp file + rename: a reader never sees half a file
    $tmp = "$threadFile.$PID.tmp"
    $t | ConvertTo-Json -Depth 5 | Set-Content $tmp -Encoding utf8
    Move-Item $tmp $threadFile -Force
}
function Get-ThreadRef([string]$who) {   # the stored id or URL of this thread for this helper; $null when there is none or it expired
    if (-not $Thread -or $who -notin $threadHelpers) { return $null }
    Use-ThreadLock {
        $e = (Read-Threads)[$Thread]?[$who]
        if (-not $e -or -not $e.id_or_url) { return }
        if ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [int64]$e.updated -gt $threadTtl) { Write-Log "thread ${Thread}: $who entry expired (7 days unused); starting fresh"; return }
        return "$($e.id_or_url)"
    }
}
function Set-ThreadRef([string]$who, [string]$ref) {
    if (-not $Thread -or $who -notin $threadHelpers -or -not $ref) { return }
    Use-ThreadLock {
        $t = Read-Threads
        if ($t[$Thread] -isnot [hashtable]) { $t[$Thread] = @{} }
        $t[$Thread][$who] = @{ id_or_url = $ref; updated = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
        Write-Threads $t
    }
}
function Remove-ThreadRef([string]$who) {
    Use-ThreadLock {
        $t = Read-Threads
        if ($t[$Thread] -is [hashtable] -and $t[$Thread].ContainsKey($who)) { $t[$Thread].Remove($who); if ($t[$Thread].Count -eq 0) { $t.Remove($Thread) }; Write-Threads $t }
    }
}

function Get-StderrTail([string]$path) {
    if (-not (Test-Path $path)) { return '' }
    # Helper stdout is its answer and can legitimately discuss HTTP errors. Only stderr from a
    # failed run (or one that failed to create its answer file) is evidence of helper availability.
    return ((Get-Content $path -ErrorAction SilentlyContinue | Select-Object -Last 40) -join "`n")
}
function Get-Reason([int]$exitCode, [bool]$hasAnswerFile, [string]$stderrTail) {
    if ($exitCode -eq 0 -and $hasAnswerFile) { return 'error' }
    # Codex echoes the whole conversation to stderr, so a task that only mentions "rate limit" or "quota" looked like a
    # limit hit (2026-11-16 00:07). When the log has real error lines, classify by those alone.
    $errLines = @($stderrTail -split "`n" | Where-Object { $_ -match '^\s*(ERROR|Error:|error:|fatal)' -or $_ -match 'temporarily unavailable' })
    if ($errLines) { $stderrTail = $errLines -join "`n" }
    elseif ($stderrTail -match 'tokens used') { return 'error' }   # a Codex transcript with no error line: not a limit, not busy
    if ($stderrTail -match $busyRx) { 'busy' } elseif ($stderrTail -match $limitRx) { 'limit' } elseif ($stderrTail -match $goneRx) { 'model_gone' } elseif ($stderrTail -match $authRx) { 'auth' } else { 'error' }
}
function Get-Detail([string]$stderrTail) { ($stderrTail.Trim() -split "`n" | Select-Object -Last 2) -join ' ' }
function Get-Material { if ($InputFile) { Get-Content $InputFile -Raw } else { $null } }

# Returns @{ ok; reason; detail; model } for one helper. On ok the answer is in $Out.
# --ignore-user-config drops the user's Codex config, including the Windows sandbox choice: carry that one setting over.
function Get-CodexSandboxArgs {
    $toml = Join-Path ($env:CODEX_HOME ?? (Join-Path $HOME '.codex')) 'config.toml'
    if ((Test-Path $toml) -and ((Get-Content $toml -Raw) -match '(?ms)^\[windows\][^\[]*?^\s*sandbox\s*=\s*"([^"]+)"')) { return @('-c', "windows.sandbox=`"$($Matches[1])`"") }
    return @()
}
# Codex sometimes hangs with 0 CPU and never returns. Run it in a job and watch it: when its CPU time and stderr log
# stop changing for limits.codex_idle_seconds, or it runs past limits.codex_timeout_seconds, kill it (exit 124 = timed out).
function Invoke-CodexWatched($cargs, [string]$prompt, [string]$material, [string]$workdir = '', [string]$jsonFile = '') {
    $idleMax = [int]($route.limits.codex_idle_seconds ?? 240)
    $hardMax = [int]($route.limits.codex_timeout_seconds ?? 1800)
    # $workdir: `codex exec resume` has no -C, so the job starts in the folder. $jsonFile: with --json (thread jobs only) stdout is
    # the event stream that carries the session id; without it stdout is dropped as before.
    $job = Start-Job -ArgumentList (, $cargs), $prompt, $material, $err, $workdir, $jsonFile -ScriptBlock {
        param($cargs, $prompt, $material, $err, $workdir, $jsonFile)
        $cargs = @($cargs | ForEach-Object { $_ })   # the job hands the list over nested one level deep
        if ($workdir) { Set-Location $workdir }
        if ($jsonFile) {
            if ($material) { ("$prompt`n`n--- MATERIAL ---`n$material") | & codex @cargs - 2>$err | Set-Content $jsonFile }
            else { & codex @cargs $prompt 2>$err | Set-Content $jsonFile }
        }
        elseif ($material) { $null = ("$prompt`n`n--- MATERIAL ---`n$material") | & codex @cargs - 2>$err }
        else { $null = & codex @cargs $prompt 2>$err }
        $LASTEXITCODE
    }
    $start = Get-Date; $lastChange = $start; $lastCpu = -1.0; $lastLog = -1L
    $outMark = [regex]::Escape($Out)
    while (-not (Wait-Job $job -Timeout 15)) {
        $procs = @(Get-CimInstance Win32_Process -Filter "Name='codex.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match $outMark })
        $ids = @($procs.ProcessId)
        $kids = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $_.ParentProcessId -in $ids })
        $cpu = 0.0; foreach ($p in @($procs) + $kids) { $cpu += ((Get-Process -Id $p.ProcessId -ErrorAction SilentlyContinue).TotalProcessorTime.TotalSeconds ?? 0) }
        $log = if (Test-Path $err) { (Get-Item $err).Length } else { 0 }
        if ($jsonFile -and (Test-Path $jsonFile)) { $log += (Get-Item $jsonFile).Length }   # the event stream is progress too
        if ([math]::Abs($cpu - $lastCpu) -gt 0.3 -or $log -ne $lastLog) { $lastChange = Get-Date; $lastCpu = $cpu; $lastLog = $log }
        $idle = ((Get-Date) - $lastChange).TotalSeconds; $total = ((Get-Date) - $start).TotalSeconds
        if ($idle -ge $idleMax -or $total -ge $hardMax) {
            foreach ($id in $ids) { taskkill /T /F /PID $id 2>&1 | Out-Null }
            Stop-Job $job; Remove-Job $job -Force
            $why = if ($idle -ge $idleMax) { "hung: no progress for $([int]$idle) s" } else { "timed out after $([int]$total) s" }
            Add-Content $err "temporarily unavailable: codex $why (killed by the hub watchdog)"
            Write-Log "codex $why, killed"
            return 124
        }
    }
    $code = Receive-Job $job | Select-Object -Last 1
    Remove-Job $job -Force
    return [int]($code ?? 1)
}

# After a threaded robot job: the robot says in one fixed stderr line whether it continued, started fresh or found the stored chat gone
# ("THREAD: continued|fresh|stale"), and writes the chat URL it ended on to --thread-out. Store that URL; log only the name and the word.
function Complete-RobotThread([string]$who, [string]$thrOut, [int]$code, [string]$errFile) {
    $how = 'fresh'
    foreach ($l in (Get-Content $errFile -ErrorAction SilentlyContinue)) { if ($l -match '^THREAD: (continued|fresh|stale)\b') { $how = $Matches[1] } }
    $url = if (Test-Path $thrOut) { (Get-Content $thrOut -Raw -ErrorAction SilentlyContinue)?.Trim() } else { $null }
    $shape = if ($who -eq 'gemini-app') { '^https://gemini\.google\.com/app/[0-9a-f]+$' } else { '^https://www\.perplexity\.ai/(search|session)/[\w.-]+$' }
    if ($code -eq 0 -and $url -and $url -match $shape) { Set-ThreadRef $who $url }   # replaces a stale entry too; a failed job leaves the old one
    Write-Log "thread ${Thread}: $who $(if ($how -eq 'stale') { 'stored chat was gone; started fresh' } else { $how })"
}

# Reads the --json event stream of a threaded Codex job: returns the session id and copies error events into the stderr log,
# so Get-Reason still sees usage limits, busy and auth errors (with --json they arrive on stdout, not stderr).
function Read-CodexEvents([string]$jsonFile, [int]$code) {
    $id = $null
    foreach ($line in (Get-Content $jsonFile -ErrorAction SilentlyContinue)) {
        try { $ev = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        if ($ev.type -eq 'thread.started' -and $ev.thread_id) { $id = "$($ev.thread_id)" }
        elseif ($code -ne 0 -and $ev.type -in 'error', 'turn.failed') { $m = $ev.message ?? $ev.error.message; if ($m) { Add-Content $err "ERROR: $m" } }
    }
    return $id
}

# An exit code a browser robot has no own message for. Never parks the helper: the next one in the chain gets the job.
function Get-RobotFailure([string]$name, [int]$code, [string]$errFile) {
    if ($code -eq 8) { return @{ ok = $false; reason = 'error'; detail = "$name stopped on a permission card and clicked nothing; open the app and answer it yourself (state\bot-decisions.log)" } }
    $tail = if (Test-Path $errFile) { (@(Get-Content $errFile | Where-Object { $_.Trim() } | Select-Object -Last 2) -join ' ').Trim() } else { '' }
    $what = if ($code -eq 0) { 'gave no answer' } else { "failed with exit code $code" }
    return @{ ok = $false; reason = 'error'; detail = "$name robot $what. $tail".Trim() }
}

function Invoke-Helper([string]$who) {
    # OpenAI-compatible helpers (groq, local, oracle ...) share one function; it never touches files other than the answer.
    if (Test-OACHelper $route $who) {
        $material = Get-Material
        return Invoke-OpenAICompat -Route $route -Name $who -Prompt $prompt -Material $material -Out $Out -Effort $Effort -Model $Model
    }
    $err = New-TemporaryFile
    $thrOut = $null; $jsonFile = $null
    try {
        switch ($who) {
            'codex' {
                $cfg = $route.models.codex[$Effort]
                # A generated files\... directory is an output folder, not a Codex workspace. Recent Codex CLIs can fail
                # workspace routing discovery there; keep explicit project directories unchanged and use the hub workspace for defaults.
                $codexDir = if ($Mode -ne 'edit' -and $Dir.StartsWith((Join-Path $hub 'files'), [System.StringComparison]::OrdinalIgnoreCase)) { $hub } else { $Dir }   # edit mode: Codex writes ONLY inside its job folder
                # --ignore-user-config: hub jobs need none of the MCP servers, plugins or hooks of the Codex app (Figma, Cloudflare,
                # Context7 ... fail with AuthRequired, Blender/Roblox try to connect). Login still comes from CODEX_HOME.
                $cargs = @('exec', '--ignore-user-config') + (Get-CodexSandboxArgs) + @('--skip-git-repo-check', '-s', $(if ($Mode -eq 'edit') { 'workspace-write' } else { 'read-only' }), '-C', $codexDir, '-o', $Out,
                    '-m', $(if ($Model) { $Model } else { $cfg.model }), '-c', "model_reasoning_effort=$($cfg.effort)")
                $material = Get-Material
                if (-not $Thread) {
                    $code = Invoke-CodexWatched $cargs $prompt $material
                } else {
                    # Threaded job: --json gives the session id (thread.started). A stored id continues that session with `codex exec resume`
                    # (no -s / -C there: the sandbox goes in as a config value, the folder as the job's working directory).
                    $jsonFile = New-TemporaryFile
                    $sandbox = if ($Mode -eq 'edit') { 'workspace-write' } else { 'read-only' }
                    $ref = Get-ThreadRef 'codex'
                    $how = 'fresh'
                    if ($ref) {
                        $rargs = @('exec', 'resume', '--ignore-user-config') + (Get-CodexSandboxArgs) + @('--skip-git-repo-check', '-c', "sandbox_mode=`"$sandbox`"", '-o', $Out,
                            '-m', $(if ($Model) { $Model } else { $cfg.model }), '-c', "model_reasoning_effort=$($cfg.effort)", '--json', $ref)
                        $code = Invoke-CodexWatched $rargs $prompt $material $codexDir $jsonFile
                        [void](Read-CodexEvents $jsonFile $code)
                        $why = Get-StderrTail $err
                        # Only a session that is gone starts fresh. A usage limit or a busy service takes the normal parking path instead.
                        if ($code -ne 0 -and $why -match 'no rollout found|thread/resume|no session|no thread|session .*not found|invalid (session|thread)' -and $why -notmatch $limitRx) {
                            $how = 'stale'
                            Remove-ThreadRef 'codex'
                            Set-Content $err ''; Set-Content $jsonFile ''; Remove-Item $Out -ErrorAction SilentlyContinue
                            $ref = $null
                        } else { $how = 'continued' }
                    }
                    if (-not $ref) {
                        $code = Invoke-CodexWatched ($cargs + '--json') $prompt $material '' $jsonFile
                    }
                    $newId = Read-CodexEvents $jsonFile $code
                    # A value that is not a session id (corrupted entry) makes Codex open a NEW session instead of failing: the id differs.
                    if ($how -eq 'continued' -and $newId -and $newId -ne $ref) { $how = 'stale' }
                    if ($code -eq 0 -and (Test-Path $Out) -and $newId) { Set-ThreadRef 'codex' $newId }
                    Write-Log "thread ${Thread}: codex $(if ($how -eq 'stale') { 'stored session was gone; started fresh and replaced it' } else { $how })"
                }
                $answer = if (Test-Path $Out) { Get-Content $Out -Raw } else { '' }
                $usedModel = "$($cfg.model)/$($cfg.effort)"
            }
            'perplexity' {
                # Perplexity Agent API (pay as you go): live web search with sources. Needs a key: perplexity-key add
                $key = Get-PerplexityKey
                if (-not $key) {
                    # No API key: use the Perplexity web app through its hidden-Chrome robot (your Perplexity plan). Search mode only.
                    $robotJs = Join-Path $hub 'perplexity-app\ask.mjs'
                    if (-not (Test-Path $robotJs)) { return @{ ok = $false; reason = 'auth'; detail = 'no Perplexity API key and no robot (run: perplexity-key add, or perplexity-app login)' } }
                    $robotLock = [System.Threading.Mutex]::new($false, 'Global\perplexity-app-robot')
                    try { [void]$robotLock.WaitOne(900000) } catch [System.Threading.AbandonedMutexException] {}
                    $capApp = [int]$route.limits.perplexity_app_daily_cap
                    if ((Get-PplxCount) -ge $capApp) { try { $robotLock.ReleaseMutex() } catch {}; return @{ ok = $false; reason = 'cap'; detail = "daily cap of $capApp Perplexity app jobs reached" } }
                    Add-PplxCount
                    $appModel = $route.models['perplexity-app'][$Effort]
                    $appPrompt = $prompt
                    $robotArgs = @('--timeout', '150', '--model', $appModel, '--out', $Out)
                    if ($DriveFile) { $robotArgs += '--drive'; $appPrompt = "Use these files from my Google Drive: $($DriveFile -join ', '). $prompt" }
                    if ($InputFile) { $robotArgs += @('--file', $InputFile) }
                    if ($Thread) { $thrOut = New-TemporaryFile; $robotArgs += @('--thread-out', $thrOut); $ref = Get-ThreadRef 'perplexity'; if ($ref) { $robotArgs += @('--thread-url', $ref) } }
                    try { $text = & node $robotJs @robotArgs --task $appPrompt 2>$err | Out-String; $code = $LASTEXITCODE } finally { try { $robotLock.ReleaseMutex() } catch {} }
                    if ($Thread) { Complete-RobotThread 'perplexity' $thrOut $code $err }
                    $answer = if ($code -eq 0 -and (Test-Path $Out)) { Get-Content $Out -Raw } else { '' }
                    if ($code -eq 4) { return @{ ok = $false; reason = 'auth'; detail = 'Perplexity robot not signed in (run: perplexity-app login)' } }
                    if ($code -eq 5) { return @{ ok = $false; reason = 'limit'; detail = 'Perplexity says a usage limit is reached' } }
                    if ($code -eq 7) { return @{ ok = $false; reason = 'busy'; detail = 'Perplexity answered with an error message' } }
                    if ($code -eq 0 -and $answer.Trim()) { return @{ ok = $true; model = "app/$appModel" } }
                    return Get-RobotFailure 'Perplexity' $code $err
                }
                $cap = [int]$route.limits.perplexity_daily_cap
                if ((Get-PplxCount) -ge $cap) { return @{ ok = $false; reason = 'cap'; detail = "daily cap of $cap Perplexity jobs reached" } }
                $material = Get-Material
                $inputText = if ($material) { "$prompt`n`n--- MATERIAL ---`n$material" } else { $prompt }
                $base = if ($cfg.perplexityBaseUrl) { $cfg.perplexityBaseUrl } else { 'https://api.perplexity.ai' }
                $body = @{ effort = $route.models.perplexity[$Effort]; input = $inputText } | ConvertTo-Json -Depth 5 -Compress
                Add-PplxCount
                try {
                    $res = Invoke-RestMethod -Method Post -Uri "$base/v1/agent" -Headers @{ Authorization = "Bearer $key" } `
                        -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 240
                } catch {
                    $status = if ($_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
                    $msg = "$($_.ErrorDetails.Message)"
                    $why = if ($status -in 401, 403) { 'auth' }
                           elseif ($status -eq 402 -or $msg -match 'credit|billing|insufficient|payment') { 'limit' }   # out of credit: top up, then it comes back
                           elseif ($status -eq 429 -or $status -ge 500 -or $msg -match 'overloaded') { 'busy' }
                           elseif ($status -eq 404) { 'model_gone' }
                           else { 'error' }
                    return @{ ok = $false; reason = $why; detail = "HTTP $status " + $msg.Substring(0, [Math]::Min(150, $msg.Length)) }
                }
                $message = @($res.output | Where-Object { $_.type -eq 'message' }) | Select-Object -Last 1
                $answer = (@($message.content | Where-Object { $_.type -eq 'output_text' }) | ForEach-Object { $_.text }) -join "`n"
                $sources = @($res.output | Where-Object { $_.type -eq 'search_results' } | ForEach-Object { $_.results })
                if ($answer.Trim() -and $sources.Count -gt 0) {
                    $answer += "`n`nSources:`n" + ((@($sources | Select-Object -First 8 | ForEach-Object { "- $($_.title) - $($_.url)" })) -join "`n")
                }
                if (-not $answer.Trim()) { return @{ ok = $false; reason = 'error'; detail = 'Perplexity returned no answer text' } }
                Set-Content $Out $answer
                $cost = $res.usage.cost.total_cost
                if ($cost) { Write-Log ("perplexity cost `${0}" -f $cost) }
                return @{ ok = $true; model = "agent/$Effort" }
            }
            'agy' {
                $agy = Join-Path $env:LOCALAPPDATA 'agy\bin\agy.exe'
                if (-not (Test-Path $agy)) { return @{ ok = $false; reason = 'auth'; detail = 'agy not installed' } }
                $material = Get-Material
                if ($material -and $material.Length -gt ([int]$route.limits.agy_max_inline_kb * 1KB)) { return @{ ok = $false; reason = 'skip'; detail = 'material too big for agy' } }
                $agyPrompt = if ($material) { "$prompt`n`n--- MATERIAL ---`n$material" } else { $prompt }
                $usedModel = if ($Model) { $Model } else { $route.models.agy[$Effort] }
                Push-Location $Dir
                try { $answer = & $agy -p $agyPrompt --mode plan --model $usedModel --print-timeout 5m 2>$err | Out-String; $code = $LASTEXITCODE } finally { Pop-Location }
                $text = $answer
                if ($code -eq 0 -and $answer.Trim()) { Set-Content $Out $answer }
            }
            'gemini-app' {
                # Hidden Chrome robot typing into gemini.google.com. Exit 4 = not signed in, 5 = app limit reached, 6 = Drive file not found.
                # One robot Chrome only: jobs from parallel ask.ps1 processes wait their turn here.
                $robotLock = [System.Threading.Mutex]::new($false, 'Global\gemini-app-robot')
                try { [void]$robotLock.WaitOne(900000) } catch [System.Threading.AbandonedMutexException] {}
                if ((Get-AppCount) -ge $AppDailyCap) { try { $robotLock.ReleaseMutex() } catch {}; return @{ ok = $false; reason = 'cap'; detail = "daily cap of $AppDailyCap jobs reached" } }
                Add-AppCount
                $cfg = $route.models['gemini-app'][$Effort]
                $robot = @('--task', $prompt, '--out', $Out, '--timeout', '300', '--model', $cfg.model, '--think', $cfg.think)
                foreach ($f in $DriveFile) { $robot += @('--drive', $f) }
                if ($InputFile) { $robot += @('--file', $InputFile) }
                if ($Thread) { $thrOut = New-TemporaryFile; $robot += @('--thread-out', $thrOut); $ref = Get-ThreadRef 'gemini-app'; if ($ref) { $robot += @('--thread-url', $ref) } }
                try { $text = & node (Join-Path $hub 'gemini-app\ask.mjs') @robot 2>$err | Out-String; $code = $LASTEXITCODE } finally { try { $robotLock.ReleaseMutex() } catch {} }
                if ($Thread) { Complete-RobotThread 'gemini-app' $thrOut $code $err }
                $answer = if ($code -eq 0 -and (Test-Path $Out)) { Get-Content $Out -Raw } else { '' }
                $usedModel = "$($cfg.model)/$($cfg.think)"
                if ($code -eq 4) { return @{ ok = $false; reason = 'auth'; detail = 'robot Chrome not signed in (run: gemini-app login)' } }
                if ($code -eq 6) { return @{ ok = $false; reason = 'error'; detail = 'Drive file not found by the Gemini picker' } }
                if ($code -eq 5) { return @{ ok = $false; reason = 'limit'; detail = 'Gemini app says the limit is reached' } }
                if ($code -notin 0, 7) { return Get-RobotFailure 'Gemini app' $code $err }
            }
            'gemini' {
                # Per effort a list of models; each (key, model) pair has its own daily quota and its own parking.
                $last = @{ ok = $false; reason = 'limit'; detail = 'no Gemini key/model available' }
                $material = Get-Material
                # The free API times out (240 s) on very large inputs (>1 MB seen 2026-11-15, e.g. a 1.5 MB fanout chunk meant
                # for the Gemini app). Pass such material on to the next helper instead of waiting for the timeout.
                $maxKb = [int]($route.limits.gemini_max_input_kb ?? 400)
                if ($material -and $material.Length -gt $maxKb * 1KB) { return @{ ok = $false; reason = 'skip'; detail = "material is $([int]($material.Length / 1KB)) KB, over the $maxKb KB the Gemini API handles in time" } }
                foreach ($m in (Get-GeminiModels)) {
                    if (Test-Cooldown "gemini@$m") { continue }
                    foreach ($key in (Get-GeminiKeys)) {
                        $tail = $key.Substring($key.Length - 4)
                        $id = "gemini#$tail@$m"
                        if (Test-Cooldown $id) { continue }
                        # Run the CLI in a job with a time limit: it retries some errors (e.g. a 429 inside its web search) forever.
                        $job = Start-Job -ArgumentList $prompt, $m, $material, $key, $Dir, $err -ScriptBlock {
                            param($prompt, $m, $material, $key, $dir, $err)
                            $env:GEMINI_API_KEY = $key
                            Set-Location $dir
                            if ($material) { $text = $material | & gemini -p $prompt -m $m --skip-trust 2>$err | Out-String }
                            else { $text = & gemini -p $prompt -m $m --skip-trust 2>$err | Out-String }
                            @{ answer = $text; code = $LASTEXITCODE }
                        }
                        if (Wait-Job $job -Timeout $route.limits.gemini_cli_timeout_seconds) {
                            $res = Receive-Job $job; $answer = "$($res.answer)"; $code = $res.code
                        } else {
                            Stop-Job $job; $answer = ''; $code = 124
                            Add-Content $err "temporarily unavailable: timed out after $($route.limits.gemini_cli_timeout_seconds) s"
                        }
                        Remove-Job $job -Force
                        if ($code -eq 0 -and $answer.Trim()) { Set-Content $Out $answer; return @{ ok = $true; model = $m } }
                        $stderrTail = Get-StderrTail $err
                        $reason = Get-Reason $code (Test-Path $Out) $stderrTail
                        $last = @{ ok = $false; reason = $reason; detail = "key ...$tail on ${m}: " + (Get-Detail $stderrTail) }
                        switch ($reason) {
                            'limit' { Set-Cooldown $id $park.limit; Write-Log "gemini key ...$tail hit its limit on $m"; continue }
                            'busy' { Set-Cooldown "gemini@$m" $park.busy; Write-Log "gemini $m busy"; break }
                            'model_gone' { Set-Cooldown "gemini@$m" $park.model_gone; Write-Log "gemini $m not available"; break }
                            'auth' { Set-Cooldown $id $park.key_rejected; Write-Log "gemini key ...$tail rejected on $m"; continue }
                            default { return $last }   # other error: the task itself is the problem
                        }
                        if ($reason -in 'busy', 'model_gone') { break }   # next model
                    }
                }
                return $last
            }
        }
        # A zero-exit helper that created its answer file has answered. Let check-answer.ps1
        # judge its contents rather than mistaking words inside the answer for a service outage.
        if ($code -eq 0 -and (Test-Path $Out)) { return @{ ok = $true; model = $usedModel } }
        $stderrTail = Get-StderrTail $err
        return @{ ok = $false; reason = (Get-Reason $code (Test-Path $Out) $stderrTail); detail = (Get-Detail $stderrTail) }
    } finally { @($err, $thrOut, $jsonFile) | Where-Object { $_ } | Remove-Item -ErrorAction SilentlyContinue }
}

# Saves a helper's question and tells the caller. The boss AI answers it, or asks the user.
function Save-Question([string]$who, [string]$question) {
    $id = (Get-Date).ToString('yyyyMMdd-HHmmss') + "-$who"
    [pscustomobject]@{ id = $id; helper = $who; mode = $Mode; dir = $Dir; out = $Out; task = $Task; driveFile = $DriveFile; kind = $Kind; effort = $Effort; inputFile = $InputFile; thread = $Thread; private = [bool]$Private; noFallback = [bool]$NoFallback; qa = $qa; question = $question } |
        ConvertTo-Json -Depth 5 | Set-Content (Join-Path $questionDir "$id.json")
    $msg = @"
# Question from $who
From: $who   To: claude   Date: $((Get-Date).ToString('yyyy-MM-dd HH:mm'))   Id: $id
## Question
$question
## Original task
$Task
## How to answer
The boss AI answers if it knows; otherwise it asks the user. Then run:
pwsh -NoProfile -File "$hub\bin\ask.ps1" -AnswerId $id -Answer "<answer>"
(You can also run: ask-answer $id "<answer>")
"@
    Set-Content (Join-Path $hub "inbox\claude\$((Get-Date).ToString('yyyy-MM-dd-HHmm'))-from-$who-question-$id.md") $msg
    Remove-Item $Out -ErrorAction SilentlyContinue
    Write-Log "$who asked a question ($id)"
    Write-Output "QUESTION id=$id helper=${who}: $question"
    exit 10
}

# ---- build the chain: the kind's helper order, an explicit -Helper first ----
$chain = @($kindInfo.chain)
if ($Mode -eq 'edit') { $chain = @('codex') }
elseif ($Helper -ne 'auto') { $chain = @($Helper) + @($chain | Where-Object { $_ -ne $Helper }) }
if ($Mode -eq 'edit' -and $Helper -notin 'auto', 'codex') { Write-Output 'ERROR: Only Codex edits files. Use -Helper codex or do the job yourself.'; exit 2 }
# The Gemini app cannot see the PC's disk: it joins only for tasks without local files, or with files attached/uploaded, or when named.
$appOk = $NoDisk -or $DriveFile -or $InputFile -or $Helper -eq 'gemini-app'
if (-not $appOk) { $chain = @($chain | Where-Object { $_ -ne 'gemini-app' }) }
# Perplexity cannot see the disk either: it joins only for no-disk jobs, attached/Drive files, or when named.
if (-not ($NoDisk -or $InputFile -or $DriveFile -or $Helper -eq 'perplexity')) { $chain = @($chain | Where-Object { $_ -ne 'perplexity' }) }
if ($NoFallback -and $Helper -ne 'auto') { $chain = @($Helper) }
# OpenAI-compatible helpers only take the kinds listed for them (unless named); -Private keeps only helpers marked private (they never leave the PC).
$chain = @($chain | Where-Object { -not (Test-OACHelper $route $_) -or $_ -eq $Helper -or $Kind -in @($route.helpers[$_].kinds) })
if ($Private) {
    if ($Helper -ne 'auto' -and -not $route.helpers[$Helper].private) { Write-Output "ERROR: -Private: $Helper is not a private helper (only helpers marked private in routing.json, such as local, qualify)."; exit 2 }
    $chain = @($chain | Where-Object { $route.helpers[$_].private })
}
# Always keep the rest of the helpers as last resorts (read jobs only).
if ($Mode -ne 'edit' -and -not $NoFallback) { foreach ($h in 'gemini', 'gemini-app', 'codex', 'agy', 'local') {
    if ($h -in $chain -or $h -in @($kindInfo.never) -or ($h -eq 'gemini-app' -and -not $appOk)) { continue }
    if (Test-OACHelper $route $h) { if ($Kind -notin @($route.helpers[$h].kinds)) { continue } }
    elseif ($Private) { continue }
    if ($Private -and -not $route.helpers[$h].private) { continue }
    $chain += $h
} }

# Only the AIs the user chose to connect (config.json, written by install.ps1) take part.
$chain = @($chain | Where-Object { Test-HelperEnabled $_ $cfg })
if ($chain.Count -eq 0) { Write-Output 'ERROR: none of the AIs this job needs is connected. Run install.ps1 again or edit "enabled" in config.json.'; exit 3 }

Write-Log "job kind=$Kind effort=$Effort mode=$Mode chain=$($chain -join '>')"
$checker = Join-Path $PSScriptRoot 'check-answer.ps1'
$checkerRetryUsed = $false
foreach ($who in $chain) {
    if (Test-OACHelper $route $who) {
        $ready = Test-OACReady $route $who
        if (-not $ready.ready) { Write-Log "$who skipped ($($ready.reason))"; continue }
    } else {
        $parked = if ($who -eq 'gemini') { -not (Test-GeminiReady) } else { Test-Cooldown $who }
        if ($parked) { Write-Log "$who skipped (cooldown)"; continue }
    }
    if ($Thread -and $who -notin $threadHelpers) { Write-Log "thread ${Thread}: $who has no threads; -Thread ignored" }
    $r = Invoke-Helper $who
    if ($r.ok) {
        $first = (Get-Content $Out | Where-Object { $_.Trim() } | Select-Object -First 1)
        if ($first -match '^\W*QUESTION:\s*(.+)$') { Save-Question $who $Matches[1].Trim() }
        if (-not $SkipCheck -and (Test-Path $checker)) {
            $check = & $checker $Out -Kind $Kind 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) {
                $reason = ($check.Trim() -replace '[\r\n]+', ' ')
                Write-Log "$who answer flagged: $reason"
                Remove-Item $Out -ErrorAction SilentlyContinue
                if ($checkerRetryUsed) {
                    Write-Log 'answer checker retry already used; stopping after second flagged answer'
                    break
                }
                $checkerRetryUsed = $true
                continue
            }
        }
        Write-Log "$who ok ($Mode, $Effort, $($r.model)) -> $Out"
        Write-Output "OK helper=$who model=$($r.model) effort=$Effort out=$Out"
        exit 0
    }
    if ($who -ne 'gemini' -and $r.reason -notin 'cap', 'skip') {   # Gemini parks each key+model on its own, inside Invoke-Helper
        switch ($r.reason) {
            'limit' { Set-Cooldown $who $(if ($r.parkHours) { $r.parkHours } elseif ($who -eq 'agy') { $park.agy_limit } else { $park.limit }) }   # parkHours: Retry-After of an OpenAI-compatible 429
            'busy'  { Set-Cooldown $who $park.busy }
            'auth'  { Set-Cooldown $who $park.auth }
        }
    }
    Write-Log "$who failed: $($r.reason) $($r.detail)"
}

Write-Output "FAILED: no helper could do this job (see $logFile). Do the job yourself and note it in HANDOFF.md."
exit 3
