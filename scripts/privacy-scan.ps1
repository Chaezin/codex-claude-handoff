[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Root,
    [switch]$ReleaseMode,
    [switch]$FailOnReview,
    [string]$PrivateDenylist = $env:HANDOFF_PRIVATE_DENYLIST,
    [int64]$MaximumFileBytes = 5MB
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$resolvedRoot = [System.IO.Path]::GetFullPath($Root)
if (-not (Test-Path -LiteralPath $resolvedRoot -PathType Container)) {
    throw "Scan root does not exist."
}
if ($ReleaseMode -and -not $PrivateDenylist) {
    throw "ReleaseMode requires HANDOFF_PRIVATE_DENYLIST outside the release root."
}
if ($PrivateDenylist) {
    $resolvedDenylist = [System.IO.Path]::GetFullPath($PrivateDenylist)
    if ($resolvedDenylist.StartsWith($resolvedRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "The private denylist must stay outside the release root."
    }
    if (-not (Test-Path -LiteralPath $resolvedDenylist -PathType Leaf)) {
        throw "The private denylist file is unavailable."
    }
}

$macUserPathPattern = '(?i)(?<![A-Za-z0-9_])/' + 'User' + 's/(?!<|YOUR_|example)[^/\s"''`]+'
$fileUserUriPattern = '(?i)file:///+[A-Z]:/' + 'User' + 's/'
$blockRules = [ordered]@{
    "WIN_USER_PATH" = '(?i)\b[A-Z]:[\\/]+Users[\\/]+(?!<|YOUR_|example)[^\\/\s"''`]+'
    "MAC_USER_PATH" = $macUserPathPattern
    "FILE_USER_URI" = $fileUserUriPattern
    "CLAUDE_USER_SLUG" = '(?i)\b[A-Z]--Users-[A-Za-z0-9_-]+'
    "EMAIL" = '(?i)\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b'
    "GITHUB_REMOTE" = '(?i)(?:https://|git@)github\.com[:/][^\s"''`]+'
    "TOKEN" = '(?i)\b(?:gh[opusr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,}|sk-[A-Za-z0-9_-]{20,})\b'
    "AUTH_HEADER" = '(?i)\b(?:Authorization|Cookie)\s*:\s*\S+'
    "FEISHU_OPEN_ID" = '\bou_[A-Za-z0-9]{20,}\b'
}
$reviewRules = [ordered]@{
    "MODEL_ID" = '\b(?:gpt|o)[-_][A-Za-z0-9._-]+\b'
    "CONFIG_REFERENCE" = '(?i)\bconfig\.toml\b'
    "MCP_SERVER_REFERENCE" = '(?i)\bmcp_servers\.'
}

$findings = [System.Collections.Generic.List[object]]::new()
function Add-Finding {
    param([string]$Severity, [string]$Rule, [string]$RelativePath)
    $findings.Add([pscustomobject]@{
        Severity = $Severity
        Rule = $Rule
        File = $RelativePath
    })
}

$entries = @(Get-ChildItem -LiteralPath $resolvedRoot -Force -Recurse)
foreach ($entry in $entries) {
    $relative = [System.IO.Path]::GetRelativePath($resolvedRoot, $entry.FullName).Replace("\", "/")
    if ($relative -match '(^|/)\.git(/|$)') {
        if ($entry.PSIsContainer -and $relative -ne ".git") {
            Add-Finding -Severity BLOCK -Rule NESTED_GIT -RelativePath $relative
        }
        continue
    }
    if ($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        Add-Finding -Severity BLOCK -Rule REPARSE_POINT -RelativePath $relative
    }
    if (-not $entry.PSIsContainer -and $entry.Length -gt $MaximumFileBytes) {
        Add-Finding -Severity BLOCK -Rule LARGE_FILE -RelativePath $relative
    }
    if (-not $entry.PSIsContainer) {
        $alternateStreams = @(
            Get-Item -LiteralPath $entry.FullName -Stream * -ErrorAction SilentlyContinue |
                Where-Object { $_.Stream -ne ':$DATA' }
        )
        if ($alternateStreams.Count -gt 0) {
            Add-Finding -Severity BLOCK -Rule ALTERNATE_DATA_STREAM -RelativePath $relative
        }
    }
}

$files = @($entries | Where-Object {
    -not $_.PSIsContainer -and
    [System.IO.Path]::GetRelativePath($resolvedRoot, $_.FullName) -notmatch '(^|[\\/])\.git([\\/]|$)'
})
foreach ($file in $files) {
    $relative = [System.IO.Path]::GetRelativePath($resolvedRoot, $file.FullName).Replace("\", "/")
    $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
    if ($bytes -contains 0) {
        continue
    }
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    foreach ($rule in $blockRules.GetEnumerator()) {
        if ($rule.Key -eq "EMAIL") {
            $unsafeEmails = @(
                [regex]::Matches($text, $rule.Value) |
                    ForEach-Object Value |
                    Where-Object { $_ -notmatch '(?i)@(local|example)\.invalid$' }
            )
            if ($unsafeEmails.Count -gt 0) {
                Add-Finding -Severity BLOCK -Rule $rule.Key -RelativePath $relative
            }
        } elseif ($text -match $rule.Value) {
            Add-Finding -Severity BLOCK -Rule $rule.Key -RelativePath $relative
        }
    }
    foreach ($rule in $reviewRules.GetEnumerator()) {
        if ($text -match $rule.Value) {
            Add-Finding -Severity REVIEW -Rule $rule.Key -RelativePath $relative
        }
    }
}

if ($PrivateDenylist) {
    $privateTerms = @(
        Get-Content -Encoding UTF8 -LiteralPath $resolvedDenylist |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ }
    )
    foreach ($file in $files) {
        $relative = [System.IO.Path]::GetRelativePath($resolvedRoot, $file.FullName).Replace("\", "/")
        $text = Get-Content -Raw -Encoding UTF8 -LiteralPath $file.FullName -ErrorAction SilentlyContinue
        foreach ($term in $privateTerms) {
            if ($text -and $text.Contains($term, [System.StringComparison]::OrdinalIgnoreCase)) {
                Add-Finding -Severity BLOCK -Rule PRIVATE_DENYLIST -RelativePath $relative
                break
            }
        }
    }
}

if (Test-Path -LiteralPath (Join-Path $resolvedRoot ".git") -PathType Container) {
    $tracked = @(& git -C $resolvedRoot ls-files)
    foreach ($path in $tracked) {
        if ($path -match '(^|/)(?:\.handoff|\.codex-archive|handoff-reviews)(/|$)') {
            Add-Finding -Severity BLOCK -Rule TRACKED_PRIVATE_RUNTIME -RelativePath $path
        }
    }
}

$unique = @($findings | Sort-Object Severity, Rule, File -Unique)
$unique | ForEach-Object {
    Write-Output "$($_.Severity)`t$($_.Rule)`t$($_.File)"
}
$blockCount = @($unique | Where-Object Severity -eq BLOCK).Count
$reviewCount = @($unique | Where-Object Severity -eq REVIEW).Count
Write-Output "SUMMARY`tBLOCK=$blockCount`tREVIEW=$reviewCount"

if ($blockCount -gt 0 -or ($FailOnReview -and $reviewCount -gt 0)) {
    throw "Privacy scan failed: BLOCK=$blockCount REVIEW=$reviewCount"
}
