[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectDir,

    [string]$HandoffDir,

    [Parameter(Mandatory = $true)]
    [string]$ReviewPath,

    [string]$ConsumedCounterspecPath = "",

    [string]$ClaudeCli = "claude",

    [ValidateSet("acceptEdits", "auto", "bypassPermissions", "default", "dontAsk", "plan")]
    [string]$ClaudePermissionMode = "plan",

    [string]$VSCodeWorkspaceDir = "",

    [string]$ReviewArchiveRoot = "handoff-reviews",

    [string]$ReviewName = "",

    [int]$MaxRounds = 7,

    [switch]$OpenClaudeSession,

    [switch]$NoOpenClaudeSession,

    [switch]$FinalizeOnCodexApproval,

    [switch]$StartHiddenRunner,

    [switch]$CleanHandoffOnFinal,

    [switch]$DryRunClaudeSession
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

function Get-ReviewVerdict {
    param([Parameter(Mandatory = $true)][string]$ResolvedReviewPath)

    $firstLine = Get-Content -Encoding UTF8 -LiteralPath $ResolvedReviewPath -TotalCount 1
    if ($firstLine -match '^VERDICT:\s*(APPROVED|REVISE|BLOCKED|-)\s*$') {
        return $Matches[1]
    }

    throw "Codex review is missing a valid verdict: $ResolvedReviewPath"
}

function Get-ReviewRound {
    param([Parameter(Mandatory = $true)][string]$ReviewName)

    if ($ReviewName -match '^round-(\d+)-codex-review\.md$') {
        return [int]$Matches[1]
    }

    throw "Codex review must be named round-<N>-codex-review.md: $ReviewName"
}

function Quote-ProcessArgument {
    param([Parameter(Mandatory = $true)][string]$Value)

    if ($Value -notmatch '[\s"]') {
        return $Value
    }

    return '"' + ($Value.Replace('"', '\"')) + '"'
}

function Write-ClaudeVisibleNextPrompt {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$ReviewName
    )

    $promptPath = Join-Path $ResolvedHandoffDir "claude-visible-next-prompt.md"
    $continuationLines = @(
        "不需要 PowerShell 把这段文字发送到输入框；Claude Code 自己的 `$handoff-visible-cc-loop 应每 5 分钟读取 `.handoff` 并发现这份新 review。",
        "使用 `$handoff-visible-cc-loop 读取这份 review 并继续。",
        "loop 间隔为 5 分钟。"
    )
    $promptLines = @(
        "这是给当前已有 Claude Code session 的续轮提示文件。",
        $continuationLines[0],
        "",
        "请使用 `$codex-counterspec 审核这份 Codex review：",
        "$ResolvedHandoffDir\$ReviewName",
        "",
        "同时读取：",
        "- $ResolvedHandoffDir\claude-vscode-session-prompt.md",
        "- $ResolvedHandoffDir\task.md",
        "- $ResolvedHandoffDir\state.json",
        "",
        "请把 counterspec Markdown 写回同一个 handoff 目录：",
        "$ResolvedHandoffDir",
        "",
        "要求：",
        "- 使用当前已有 Claude Code session；不要新建 session。",
        "- $($continuationLines[1])",
        "- $($continuationLines[2])",
        "- 第一行必须是 ``VERDICT: APPROVED``、``VERDICT: REVISE`` 或 ``VERDICT: BLOCKED``。",
        "- 第二行必须是 ``ROLE: claude``。",
        "- 使用中文。",
        "- 不要自己运行 continue-visible-handoff.ps1。",
        "- 写完后只报告 counterspec 文件路径；后续由 Codex 可见 loop 读取 ``.handoff``。"
    )
    $prompt = $promptLines -join [Environment]::NewLine
    $prompt | Set-Content -Encoding UTF8 -LiteralPath $promptPath
    return $promptPath
}

$resolvedProjectDir = Resolve-FullPath -Path $ProjectDir
$resolvedHandoffDir = if ($HandoffDir) {
    Resolve-FullPath -Path $HandoffDir
} else {
    Join-Path $resolvedProjectDir ".handoff"
}
$resolvedReviewPath = Resolve-FullPath -Path $ReviewPath

if (-not (Test-Path -LiteralPath $resolvedReviewPath -PathType Leaf)) {
    throw "Missing Codex review: $resolvedReviewPath"
}

$reviewParent = [System.IO.Path]::GetFullPath((Split-Path -Parent $resolvedReviewPath))
if (-not $reviewParent.Equals($resolvedHandoffDir, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Codex review must be inside .handoff: $resolvedReviewPath"
}

$reviewFileName = Split-Path -Leaf $resolvedReviewPath
$round = Get-ReviewRound -ReviewName $reviewFileName
$verdict = Get-ReviewVerdict -ResolvedReviewPath $resolvedReviewPath
$state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir

if ($ConsumedCounterspecPath) {
    if ($verdict -ne "-") {
        throw "A Codex review submitted after consuming a counterspec must use VERDICT: -"
    }
    & (Join-Path $PSScriptRoot "handoff-state.ps1") submit-visible-review `
        -HandoffDir $resolvedHandoffDir `
        -BodyPath $resolvedReviewPath `
        -CounterspecPath $ConsumedCounterspecPath | Out-Null
    if (-not $?) {
        throw "handoff-state.ps1 submit-visible-review failed"
    }
    & (Join-Path $PSScriptRoot "handoff-state.ps1") validate-visible `
        -HandoffDir $resolvedHandoffDir | Out-Null
    if (-not $?) {
        throw "handoff-state.ps1 validate-visible failed after visible review submission"
    }
} else {
    Set-StateProperty -State $state -Name "visible_round" -Value $round
    Set-StateProperty -State $state -Name "visible_last_codex_review_file" -Value $reviewFileName
    Set-StateProperty -State $state -Name "visible_last_runner_event" -Value "codex_review_ready"
    Set-StateProperty -State $state -Name "visible_stop_reason" -Value $null
    Set-StateProperty -State $state -Name "visible_last_error" -Value $null
    Write-HandoffState -ResolvedHandoffDir $resolvedHandoffDir -State $state

    & (Join-Path $PSScriptRoot "handoff-state.ps1") record-visible `
        -HandoffDir $resolvedHandoffDir `
        -Round $round `
        -Role codex `
        -Verdict $verdict `
        -BodyPath $reviewFileName | Out-Null
    if (-not $?) {
        throw "handoff-state.ps1 record-visible failed"
    }
}

$terminalByCodex = ($verdict -eq "BLOCKED") -or (($verdict -eq "APPROVED") -and $FinalizeOnCodexApproval)

if ($terminalByCodex) {
    $state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
    $state.status = if ($verdict -eq "APPROVED") { "approved" } else { "blocked" }
    Set-StateProperty -State $state -Name "pending_review_file" -Value $null
    Set-StateProperty -State $state -Name "visible_final_review_file" -Value $reviewFileName
    Set-StateProperty -State $state -Name "visible_stop_reason" -Value ($verdict.ToLowerInvariant())
    Set-StateProperty -State $state -Name "visible_last_runner_event" -Value "done"
    Write-HandoffState -ResolvedHandoffDir $resolvedHandoffDir -State $state
} elseif (-not $ConsumedCounterspecPath) {
    & (Join-Path $PSScriptRoot "handoff-state.ps1") set-review `
        -HandoffDir $resolvedHandoffDir `
        -BodyPath $resolvedReviewPath | Out-Null
    if (-not $?) {
        throw "handoff-state.ps1 set-review failed"
    }
}

& (Join-Path $PSScriptRoot "handoff-state.ps1") commit `
    -HandoffDir $resolvedHandoffDir `
    -Role codex `
    -Verdict $verdict | Out-Null
if (-not $?) {
    throw "handoff-state.ps1 commit failed"
}

$claudePromptPath = $null
if ($ConsumedCounterspecPath -and (-not $terminalByCodex)) {
    $claudePromptPath = Write-ClaudeVisibleNextPrompt `
        -ResolvedHandoffDir $resolvedHandoffDir `
        -ReviewName $reviewFileName
}

& (Join-Path $PSScriptRoot "sync-handoff-archive.ps1") `
    -ProjectDir $resolvedProjectDir `
    -HandoffDir $resolvedHandoffDir `
    -ReviewArchiveRoot $ReviewArchiveRoot `
    -ReviewName $ReviewName `
    -CleanHandoffOnFinal:($CleanHandoffOnFinal -and $terminalByCodex) | Out-Null

if ($terminalByCodex) {
    Write-Output "Submitted visible Codex review: $resolvedReviewPath verdict=$verdict"
    return
}

if (-not $terminalByCodex) {
    if (-not $claudePromptPath) {
        $claudePromptPath = Write-ClaudeVisibleNextPrompt `
            -ResolvedHandoffDir $resolvedHandoffDir `
            -ReviewName $reviewFileName
    }

    $sessionName = ""
    $state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
    if ($state.PSObject.Properties.Name -contains "visible_session_name") {
        $sessionName = [string]$state.visible_session_name
    }

    $shouldOpenClaudeSession = $OpenClaudeSession
    if ($shouldOpenClaudeSession) {
        $existingSessionOnly = -not $OpenClaudeSession
        & (Join-Path $PSScriptRoot "open-claude-session.ps1") `
            -ProjectDir $resolvedProjectDir `
            -HandoffDir $resolvedHandoffDir `
            -ClaudeCli $ClaudeCli `
            -VisibleReviewMode `
            -SessionName $sessionName `
            -ExistingSessionOnly:$existingSessionOnly `
            -VSCodeWorkspaceDir $VSCodeWorkspaceDir `
            -ClaudePermissionMode $ClaudePermissionMode `
            -DryRun:$DryRunClaudeSession | Out-Null
        if (-not $?) {
            throw "open-claude-session.ps1 failed"
        }
    }

    if ($StartHiddenRunner) {
        $runnerPath = Join-Path $PSScriptRoot "run-visible-handoff.ps1"
        $runnerArgs = @(
            "-NoLogo",
            "-NoProfile",
            "-ExecutionPolicy", "Bypass",
            "-File", $runnerPath,
            "-ProjectDir", $resolvedProjectDir,
            "-HandoffDir", $resolvedHandoffDir,
            "-ClaudePermissionMode", $ClaudePermissionMode,
            "-ReviewArchiveRoot", $ReviewArchiveRoot,
            "-MaxRounds", ([string]$MaxRounds),
            "-VisibleCodexThreadMode"
        )
        if ($ReviewName) {
            $runnerArgs += @("-ReviewName", $ReviewName)
        }
        if ($CleanHandoffOnFinal) {
            $runnerArgs += "-CleanHandoffOnFinal"
        }
        if ($VSCodeWorkspaceDir) {
            $runnerArgs += @("-VSCodeWorkspaceDir", $VSCodeWorkspaceDir)
        }
        $runnerCommandLine = ($runnerArgs | ForEach-Object { Quote-ProcessArgument -Value $_ }) -join " "
        Start-Process -FilePath "pwsh" -ArgumentList $runnerCommandLine -WindowStyle Hidden | Out-Null
    }
}

Write-Output "Submitted visible Codex review: $resolvedReviewPath verdict=$verdict"
if (-not $terminalByCodex) {
    Write-Output "Claude prompt for existing session: $claudePromptPath"
    if ($shouldOpenClaudeSession) {
        Write-Output "Requested existing Claude session review: $sessionName"
    } else {
        Write-Output "Claude session notify skipped: Claude Code visible loop owns continuation and should read pending_review_file from .handoff"
    }
}
