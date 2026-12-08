# Free structural check for a helper answer. Exit 0 = OK, exit 1 = FLAG.
#   check-answer.ps1 <answer.md> -Kind <kind>
param(
    [Parameter(Position = 0, Mandatory = $true)][string]$Answer,
    [string]$Kind = 'general'
)

$reasons = New-Object System.Collections.Generic.List[string]
if (-not (Test-Path $Answer -PathType Leaf)) {
    $reasons.Add('answer file is missing')
    $text = ''
} else {
    $text = Get-Content $Answer -Raw -ErrorAction SilentlyContinue
}
$trimmed = "$text".Trim()
if (-not $trimmed) { $reasons.Add('answer is empty') }
elseif ($Kind -in @('web-research', 'big-read', 'summarize') -and $trimmed.Length -lt 200) { $reasons.Add("answer is too short ($($trimmed.Length) chars; need 200 for $Kind)") }

$bad = '(?im)^\s*(i (can''t|cannot|won''t)|sorry[,!]?.{0,100}(can''t|cannot|unable)|i''m unable|as an ai.{0,100}(cannot|can''t)|please (log|sign) ?in|sign in to continue|log in to continue|create an account|authentication required|access denied)\b'
if ($trimmed -match $bad) { $reasons.Add('answer looks like a refusal or login page') }
if ($Kind -eq 'web-research' -and $trimmed -notmatch '(?im)^\s*sources?\s*:|https?://') {
    $reasons.Add('web-research answer has no Sources heading or URL')
}

if ($reasons.Count) {
    Write-Output "FLAG: $($reasons -join '; ')"
    exit 1
}
Write-Output 'OK'
exit 0
