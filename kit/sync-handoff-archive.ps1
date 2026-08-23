[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectDir,

    [string]$HandoffDir,

    [string]$ReviewArchiveRoot = "handoff-reviews",

    [string]$ReviewName = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Resolve-FullPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    if ([System.IO.Path]::IsPathRooted($Path)) {
        return [System.IO.Path]::GetFullPath($Path)
    }

    return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).Path $Path))
}

function Read-HandoffState {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    $statePath = Join-Path $ResolvedHandoffDir "state.json"
    if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) {
        throw "Missing state.json: $statePath"
    }

    return (Get-Content -Raw -Encoding UTF8 -LiteralPath $statePath | ConvertFrom-Json)
}

function Write-HandoffState {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)]$State
    )

    $statePath = Join-Path $ResolvedHandoffDir "state.json"
    $State | ConvertTo-Json -Depth 20 | Set-Content -Encoding UTF8 -LiteralPath $statePath
}

function Set-StateProperty {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][string]$Name,
        $Value
    )

    if ($State.PSObject.Properties.Name -contains $Name) {
        $State.$Name = $Value
        return
    }

    $State | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
}

function Get-StateString {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][string]$Name
    )

    if (-not ($State.PSObject.Properties.Name -contains $Name)) {
        return ""
    }

    return [string]$State.$Name
}

function ConvertTo-SafeDirectoryName {
    param([Parameter(Mandatory = $true)][string]$Name)

    $invalidPattern = "[" + [regex]::Escape((-join [System.IO.Path]::GetInvalidFileNameChars())) + "]"
    $safe = ($Name -replace $invalidPattern, "-").Trim()
    $safe = $safe -replace "\s+", "-"
    $safe = $safe -replace "-{2,}", "-"
    $safe = $safe.Trim(".- ")
    if (-not $safe) {
        $safe = "handoff-review"
    }
    if ($safe.Length -gt 80) {
        $safe = $safe.Substring(0, 80).Trim(".- ")
    }
    if (-not $safe) {
        $safe = "handoff-review"
    }
    return $safe
}

function Get-DefaultReviewName {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][string]$ResolvedProjectDir
    )

    $storedName = Get-StateString -State $State -Name "review_archive_name"
    if ($storedName) {
        return $storedName
    }

    $sessionName = Get-StateString -State $State -Name "visible_session_name"
    if ($sessionName) {
        return $sessionName
    }

    $projectName = Split-Path -Leaf $ResolvedProjectDir
    if (-not $projectName) {
        $projectName = "project"
    }

    $startedAt = Get-StateString -State $State -Name "started_at"
    $stamp = if ($startedAt) {
        try {
            ([datetime]$startedAt).ToString("yyyyMMdd-HHmmss")
        } catch {
            (Get-Date -Format "yyyyMMdd-HHmmss")
        }
    } else {
        (Get-Date -Format "yyyyMMdd-HHmmss")
    }

    return "$projectName-$stamp"
}

function Remove-HandoffDirectory {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    $lastError = $null
    for ($attempt = 1; $attempt -le 6; $attempt++) {
        try {
            Remove-Item -Recurse -Force -LiteralPath $ResolvedHandoffDir -ErrorAction Stop
            return
        } catch {
            $lastError = $_
            if ($attempt -lt 6) {
                Start-Sleep -Milliseconds 150
            }
        }
    }

    throw "Failed to clean terminal handoff directory after 6 attempts: $ResolvedHandoffDir. $($lastError.Exception.Message)"
}

function Copy-IfExists {
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$DestinationDir,
        [string]$DestinationName = ""
    )

    if (-not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
        return
    }

    $targetName = if ($DestinationName) { $DestinationName } else { Split-Path -Leaf $SourcePath }
    Copy-Item -LiteralPath $SourcePath -Destination (Join-Path $DestinationDir $targetName) -Force
}

function Get-TerminalReviewFile {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$Pattern
    )

    $finalName = Get-StateString -State $State -Name "visible_final_review_file"
    if ($finalName -and ($finalName -like $Pattern)) {
        return $finalName
    }

    $lastCodexName = Get-StateString -State $State -Name "visible_last_codex_review_file"
    if ($lastCodexName -and ($lastCodexName -like $Pattern)) {
        return $lastCodexName
    }

    $lastClaudeName = Get-StateString -State $State -Name "visible_last_claude_counterspec_file"
    if ($lastClaudeName -and ($lastClaudeName -like $Pattern)) {
        return $lastClaudeName
    }

    $latest = Get-ChildItem -LiteralPath $ResolvedHandoffDir -Filter $Pattern -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc, Name |
        Select-Object -Last 1
    if ($latest) {
        return $latest.Name
    }

    return ""
}

function Write-FinalSummary {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$ArchiveDir
    )

    $proposalFile = Get-TerminalReviewFile -State $State -ResolvedHandoffDir $ResolvedHandoffDir -Pattern "*codex-review*.md"
    if (-not $proposalFile) {
        $proposalFile = Get-StateString -State $State -Name "visible_last_codex_review_file"
    }

    $approvalFile = Get-TerminalReviewFile -State $State -ResolvedHandoffDir $ResolvedHandoffDir -Pattern "*claude-counterspec*.md"
    if (-not $approvalFile) {
        $approvalFile = Get-StateString -State $State -Name "visible_final_review_file"
    }

    $lines = @(
        "# Handoff Final Summary",
        "",
        "- status: $($State.status)",
        "- proposal_file: $proposalFile",
        "- approval_or_final_file: $approvalFile",
        "- state_file: state.final.json",
        "- archived_at: $(Get-Date -Format o)"
    )

    $lines | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $ArchiveDir "final-summary.md")
}

function Assert-SafeCleanupTarget {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedProjectDir,
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$ArchiveDir,
        [Parameter(Mandatory = $true)]$State
    )

    $status = [string]$State.status
    if (@("approved", "blocked", "capped", "halted") -notcontains $status) {
        throw "Refusing to clean non-terminal handoff: status=$status"
    }

    $handoffLeaf = Split-Path -Leaf $ResolvedHandoffDir
    if ($handoffLeaf -ne ".handoff") {
        throw "Refusing to clean non-.handoff directory: $ResolvedHandoffDir"
    }

    $projectPrefix = $ResolvedProjectDir.TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    if (-not $ResolvedHandoffDir.StartsWith($projectPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to clean handoff outside project: $ResolvedHandoffDir"
    }

    $finalStatePath = Join-Path $ArchiveDir "state.final.json"
    if (-not (Test-Path -LiteralPath $finalStatePath -PathType Leaf)) {
        throw "Refusing to clean before final state is archived: $finalStatePath"
    }
}

$resolvedProjectDir = Resolve-FullPath -Path $ProjectDir
$resolvedHandoffDir = if ($HandoffDir) {
    Resolve-FullPath -Path $HandoffDir
} else {
    Join-Path $resolvedProjectDir ".handoff"
}

if (-not (Test-Path -LiteralPath $resolvedHandoffDir -PathType Container)) {
    throw "Missing handoff directory: $resolvedHandoffDir"
}

$state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
$storedReviewName = Get-StateString -State $state -Name "review_archive_name"
$safeReviewName = ConvertTo-SafeDirectoryName -Name $(if ($storedReviewName) { $storedReviewName } elseif ($ReviewName) { $ReviewName } else { Get-DefaultReviewName -State $state -ResolvedProjectDir $resolvedProjectDir })
$resolvedArchiveRoot = if ([System.IO.Path]::IsPathRooted($ReviewArchiveRoot)) {
    [System.IO.Path]::GetFullPath($ReviewArchiveRoot)
} else {
    [System.IO.Path]::GetFullPath((Join-Path $resolvedProjectDir $ReviewArchiveRoot))
}
$archiveDir = Join-Path $resolvedArchiveRoot $safeReviewName
if (-not $storedReviewName -and (Test-Path -LiteralPath $archiveDir)) {
    $baseReviewName = $safeReviewName
    $suffix = Get-Date -Format "yyyyMMdd-HHmmss"
    $safeReviewName = "$baseReviewName-$suffix"
    $archiveDir = Join-Path $resolvedArchiveRoot $safeReviewName
    $counter = 2
    while (Test-Path -LiteralPath $archiveDir) {
        $safeReviewName = "$baseReviewName-$suffix-$counter"
        $archiveDir = Join-Path $resolvedArchiveRoot $safeReviewName
        $counter++
    }
}

New-Item -ItemType Directory -Force -Path $archiveDir | Out-Null

Set-StateProperty -State $state -Name "review_archive_root" -Value $resolvedArchiveRoot
Set-StateProperty -State $state -Name "review_archive_name" -Value $safeReviewName
Set-StateProperty -State $state -Name "review_archive_dir" -Value $archiveDir
Write-HandoffState -ResolvedHandoffDir $resolvedHandoffDir -State $state

Copy-IfExists -SourcePath (Join-Path $resolvedHandoffDir "task.md") -DestinationDir $archiveDir
Copy-IfExists -SourcePath (Join-Path $resolvedHandoffDir "PROTOCOL.md") -DestinationDir $archiveDir
Copy-IfExists -SourcePath (Join-Path $resolvedHandoffDir "state.json") -DestinationDir $archiveDir -DestinationName "state.latest.json"
Copy-IfExists -SourcePath (Join-Path $resolvedHandoffDir "open-claude-visible-session.log") -DestinationDir $archiveDir

Get-ChildItem -LiteralPath $resolvedHandoffDir -File -ErrorAction SilentlyContinue |
    Where-Object {
        ($_.Name -like "*.md") -and (
            ($_.Name -like "*codex-review*.md") -or
            ($_.Name -like "*claude-counterspec*.md") -or
            ($_.Name -like "round-*.md") -or
            ($_.Name -in @("claude-visible-next-prompt.md", "codex-visible-thread-next-prompt.md", "claude-vscode-session-prompt.md"))
        )
    } |
    ForEach-Object {
        Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $archiveDir $_.Name) -Force
    }

$state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
if (@("approved", "blocked", "capped", "halted") -contains [string]$state.status) {
    $state | ConvertTo-Json -Depth 20 | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $archiveDir "state.final.json")
    Write-FinalSummary -State $state -ResolvedHandoffDir $resolvedHandoffDir -ArchiveDir $archiveDir

    Assert-SafeCleanupTarget -ResolvedProjectDir $resolvedProjectDir -ResolvedHandoffDir $resolvedHandoffDir -ArchiveDir $archiveDir -State $state
    Remove-HandoffDirectory -ResolvedHandoffDir $resolvedHandoffDir
    Write-Output "Archived handoff to $archiveDir and cleaned $resolvedHandoffDir"
    return
}

Write-Output "Archived handoff to $archiveDir"
