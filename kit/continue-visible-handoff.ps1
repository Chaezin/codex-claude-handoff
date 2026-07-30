[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectDir,

    [string]$HandoffDir,

    [string]$CounterspecPath = "",

    [string]$CodexLauncher = "",

    [string]$CodexCli = "",

    [string]$Model = "",

    [ValidateSet("read-only", "workspace-write", "danger-full-access")]
    [string]$Sandbox = "read-only",

    [string]$ClaudeCli = "claude",

    [ValidateSet("acceptEdits", "auto", "bypassPermissions", "default", "dontAsk", "plan")]
    [string]$ClaudePermissionMode = "plan",

    [string]$VSCodeWorkspaceDir = "",

    [string]$ReviewArchiveRoot = "handoff-reviews",

    [string]$ReviewName = "",

    [int]$MaxRounds = 7,

    [switch]$CleanHandoffOnFinal,

    [switch]$DryRunClaudeSession
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "resolve-codex-command.ps1")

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

function Get-LatestClaudeCounterspec {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    $files = @(Get-ChildItem -LiteralPath $ResolvedHandoffDir -File -Filter "*claude-counterspec*.md" -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTimeUtc, Name -Descending)
    if ($files.Count -eq 0) {
        throw "No Claude counterspec found in $ResolvedHandoffDir"
    }

    return $files[0].FullName
}

function Get-NextVisibleRound {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][string]$ResolvedCounterspecPath
    )

    $counterspecName = Split-Path -Leaf $ResolvedCounterspecPath
    if ($counterspecName -match '^round-(\d+)-claude-counterspec\.md$') {
        return ([int]$Matches[1] + 1)
    }

    if ($State.PSObject.Properties.Name -contains "visible_round") {
        return ([int]$State.visible_round + 1)
    }

    return 2
}

function Get-CounterspecRound {
    param(
        [Parameter(Mandatory = $true)][string]$CounterspecName,
        [Parameter(Mandatory = $true)]$State
    )

    if ($CounterspecName -match '^round-(\d+)-claude-counterspec\.md$') {
        return [int]$Matches[1]
    }

    if ($State.PSObject.Properties.Name -contains "visible_round") {
        return [int]$State.visible_round
    }

    return [int]$State.round
}

function Get-NextCodexReviewPath {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][int]$Round
    )

    $reviewPath = Join-Path $ResolvedHandoffDir "round-$Round-codex-review.md"
    return $reviewPath
}

function New-VisibleCodexPrompt {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$ResolvedCounterspecPath,
        [Parameter(Mandatory = $true)][string]$CodexReviewPath,
        [Parameter(Mandatory = $true)][int]$Round
    )

    $guards = Resolve-HandoffGuards
    Update-HandoffGuardState -HandoffDir $ResolvedHandoffDir -Guards $guards | Out-Null
    $guardPrompt = Format-HandoffGuardPrompt -Guards $guards

    return @"
你是 Codex 侧的可见 handoff 迭代审核者。

$guardPrompt

然后读取这些 handoff 文件：
- $ResolvedHandoffDir\PROTOCOL.md
- $ResolvedHandoffDir\task.md
- $ResolvedHandoffDir\state.json
- $ResolvedCounterspecPath

目标：
- 审核 Claude Code 刚写回的 counterspec。
- 独立判断 Claude 哪些意见成立、哪些不成立、哪些仍需核验。
- 生成第 $Round 轮 Codex review Markdown，内容将保存到：
  $CodexReviewPath
- 如果 Claude 的 counterspec 已经足够且无需再纠错，第一行写 `VERDICT: APPROVED`。
- 如果还需要 Claude 继续核验你的新方案，第一行写 `VERDICT: -`。
- 如果缺少用户输入或工具权限导致无法继续，第一行写 `VERDICT: BLOCKED`。
- 第二行写 `ROLE: codex`。
- 使用中文。
- 不修改项目代码，不修改正式文档，不提交项目仓库，只输出这份 Markdown。

输出必须是 Markdown 文件正文，不要解释你将要做什么。
"@
}

function Normalize-CodexReviewHeader {
    param([Parameter(Mandatory = $true)][string]$ReviewPath)

    $lines = @(Get-Content -Encoding UTF8 -LiteralPath $ReviewPath)
    if ($lines.Count -eq 0) {
        throw "Codex review is empty: $ReviewPath"
    }

    if ($lines[0] -notmatch '^VERDICT:\s*(APPROVED|REVISE|BLOCKED|-)\s*$') {
        $lines = @("VERDICT: -", "ROLE: codex", "") + $lines
    } elseif (($lines.Count -lt 2) -or ($lines[1] -notmatch '^ROLE:\s*codex\s*$')) {
        $remaining = if ($lines.Count -gt 1) { @($lines[1..($lines.Count - 1)]) } else { @() }
        $lines = @($lines[0], "ROLE: codex", "") + $remaining
    }

    $lines | Set-Content -Encoding UTF8 -LiteralPath $ReviewPath
}

function Get-ReviewVerdict {
    param([Parameter(Mandatory = $true)][string]$ReviewPath)

    $firstLine = Get-Content -Encoding UTF8 -LiteralPath $ReviewPath -TotalCount 1
    if ($firstLine -match '^VERDICT:\s*(APPROVED|REVISE|BLOCKED|-)\s*$') {
        return $Matches[1]
    }

    throw "Codex review is missing a valid verdict: $ReviewPath"
}

function Get-CounterspecVerdict {
    param([Parameter(Mandatory = $true)][string]$CounterspecPath)

    $firstLine = Get-Content -Encoding UTF8 -LiteralPath $CounterspecPath -TotalCount 1
    if ($firstLine -match '^VERDICT:\s*(APPROVED|REVISE|BLOCKED|-)\s*$') {
        return $Matches[1]
    }

    throw "Claude counterspec is missing a valid verdict: $CounterspecPath"
}

function Invoke-HandoffStateCommand {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string[]]$Arguments
    )

    $commandArguments = @($Arguments + @("-HandoffDir", $ResolvedHandoffDir))
    & (Join-Path $PSScriptRoot "handoff-state.ps1") @commandArguments | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "handoff-state.ps1 $($Arguments[0]) failed"
    }
}

function Record-VisibleRound {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][int]$Round,
        [Parameter(Mandatory = $true)][ValidateSet("codex", "claude")][string]$Role,
        [Parameter(Mandatory = $true)][ValidateSet("APPROVED", "REVISE", "BLOCKED", "-")][string]$Verdict,
        [Parameter(Mandatory = $true)][string]$FileName
    )

    & (Join-Path $PSScriptRoot "handoff-state.ps1") record-visible `
        -HandoffDir $ResolvedHandoffDir `
        -Round $Round `
        -Role $Role `
        -Verdict $Verdict `
        -BodyPath $FileName | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "handoff-state.ps1 record-visible failed"
    }
}

function Invoke-HandoffCommit {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][ValidateSet("APPROVED", "REVISE", "BLOCKED", "-")][string]$Verdict
    )

    & (Join-Path $PSScriptRoot "handoff-state.ps1") commit `
        -HandoffDir $ResolvedHandoffDir `
        -Role codex `
        -Verdict $Verdict | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "handoff-state.ps1 commit failed"
    }
}

function Complete-VisibleCodexTerminalState {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][ValidateSet("approved", "blocked", "capped")][string]$Status,
        [Parameter(Mandatory = $true)][string]$FinalReviewFile,
        [Parameter(Mandatory = $true)][string]$StopReason,
        [Parameter(Mandatory = $true)][ValidateSet("APPROVED", "REVISE", "BLOCKED", "-")][string]$CommitVerdict
    )

    $State.status = $Status
    Set-StateProperty -State $State -Name "pending_review_file" -Value $null
    Set-StateProperty -State $State -Name "visible_final_review_file" -Value $FinalReviewFile
    Set-StateProperty -State $State -Name "visible_stop_reason" -Value $StopReason
    Set-StateProperty -State $State -Name "visible_last_runner_event" -Value "done"
    Set-StateProperty -State $State -Name "visible_last_error" -Value $null
    Write-HandoffState -ResolvedHandoffDir $ResolvedHandoffDir -State $State
    Invoke-HandoffCommit -ResolvedHandoffDir $ResolvedHandoffDir -Verdict $CommitVerdict
}

$resolvedProjectDir = Resolve-FullPath -Path $ProjectDir
$resolvedHandoffDir = if ($HandoffDir) {
    Resolve-FullPath -Path $HandoffDir
} else {
    Join-Path $resolvedProjectDir ".handoff"
}

$state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
if ($state.status -ne "active") {
    Write-Output "No visible continuation: status=$($state.status)"
    return
}

if ((-not ($state.PSObject.Properties.Name -contains "max_rounds")) -or ([int]$state.max_rounds -lt $MaxRounds)) {
    Set-StateProperty -State $state -Name "max_rounds" -Value $MaxRounds
    Write-HandoffState -ResolvedHandoffDir $resolvedHandoffDir -State $state
}

$resolvedCounterspecPath = if ($CounterspecPath) {
    Resolve-FullPath -Path $CounterspecPath
} else {
    Get-LatestClaudeCounterspec -ResolvedHandoffDir $resolvedHandoffDir
}
if (-not (Test-Path -LiteralPath $resolvedCounterspecPath -PathType Leaf)) {
    throw "Missing Claude counterspec: $resolvedCounterspecPath"
}

$lastCounterspec = Get-StateString -State $state -Name "visible_last_claude_counterspec_file"
$counterspecName = Split-Path -Leaf $resolvedCounterspecPath
if ($lastCounterspec -and ($lastCounterspec -eq $counterspecName)) {
    throw "No new Claude counterspec to consume: $counterspecName"
}

$counterspecRound = Get-CounterspecRound -CounterspecName $counterspecName -State $state
$counterspecVerdict = Get-CounterspecVerdict -CounterspecPath $resolvedCounterspecPath
$nextRound = Get-NextVisibleRound -State $state -ResolvedCounterspecPath $resolvedCounterspecPath
if ($nextRound -gt [int]$state.max_rounds) {
    Set-StateProperty -State $state -Name "visible_last_claude_counterspec_file" -Value $counterspecName
    Record-VisibleRound -ResolvedHandoffDir $resolvedHandoffDir -Round $counterspecRound -Role claude -Verdict $counterspecVerdict -FileName $counterspecName
    $state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
    $finalReviewFile = Get-StateString -State $state -Name "pending_review_file"
    if (-not $finalReviewFile) {
        $finalReviewFile = Get-StateString -State $state -Name "visible_last_codex_review_file"
    }
    Complete-VisibleCodexTerminalState `
        -ResolvedHandoffDir $resolvedHandoffDir `
        -State $state `
        -Status "capped" `
        -FinalReviewFile $finalReviewFile `
        -StopReason "max_rounds" `
        -CommitVerdict "BLOCKED"
    Write-Output "Visible handoff capped before round $nextRound; max_rounds=$($state.max_rounds)"
    return
}

$codexReviewPath = Get-NextCodexReviewPath -ResolvedHandoffDir $resolvedHandoffDir -Round $nextRound
if (Test-Path -LiteralPath $codexReviewPath -PathType Leaf) {
    Write-Output "Reconciling existing Codex review: $codexReviewPath"
} else {
    $prompt = New-VisibleCodexPrompt `
        -ResolvedHandoffDir $resolvedHandoffDir `
        -ResolvedCounterspecPath $resolvedCounterspecPath `
        -CodexReviewPath $codexReviewPath `
        -Round $nextRound

    $invocation = Resolve-CodexInvocation -CodexCli $CodexCli -CodexLauncher $CodexLauncher
    $resolvedModel = Resolve-CodexModel -Model $Model
    $codexArgs = @(
        "exec",
        "-s", $Sandbox,
        "-C", $resolvedProjectDir,
        "--skip-git-repo-check",
        "-o", $codexReviewPath
    )
    if ($resolvedModel) {
        $codexArgs += @("-m", $resolvedModel)
    }
    $codexArgs += $prompt
    Invoke-CodexExec -Invocation $invocation -Arguments $codexArgs
    if (-not (Test-Path -LiteralPath $codexReviewPath -PathType Leaf)) {
        throw "Codex did not write visible review: $codexReviewPath"
    }
}

Normalize-CodexReviewHeader -ReviewPath $codexReviewPath
$verdict = Get-ReviewVerdict -ReviewPath $codexReviewPath

$state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
Set-StateProperty -State $state -Name "visible_round" -Value $nextRound
Set-StateProperty -State $state -Name "visible_last_claude_counterspec_file" -Value $counterspecName
Set-StateProperty -State $state -Name "visible_last_codex_review_file" -Value (Split-Path -Leaf $codexReviewPath)
Set-StateProperty -State $state -Name "visible_last_runner_event" -Value "codex_review_ready"
Set-StateProperty -State $state -Name "visible_last_error" -Value $null
Write-HandoffState -ResolvedHandoffDir $resolvedHandoffDir -State $state

Record-VisibleRound -ResolvedHandoffDir $resolvedHandoffDir -Round $counterspecRound -Role claude -Verdict $counterspecVerdict -FileName $counterspecName
Record-VisibleRound -ResolvedHandoffDir $resolvedHandoffDir -Round $nextRound -Role codex -Verdict $verdict -FileName (Split-Path -Leaf $codexReviewPath)
$state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir

if ($verdict -eq "APPROVED") {
    Complete-VisibleCodexTerminalState `
        -ResolvedHandoffDir $resolvedHandoffDir `
        -State $state `
        -Status "approved" `
        -FinalReviewFile (Split-Path -Leaf $codexReviewPath) `
        -StopReason "approved" `
        -CommitVerdict $verdict
    & (Join-Path $PSScriptRoot "sync-handoff-archive.ps1") `
        -ProjectDir $resolvedProjectDir `
        -HandoffDir $resolvedHandoffDir `
        -ReviewArchiveRoot $ReviewArchiveRoot `
        -ReviewName $ReviewName `
        -CleanHandoffOnFinal:$CleanHandoffOnFinal | Out-Null
    Write-Output "Codex approved Claude counterspec: $codexReviewPath"
    return
}

if ($verdict -eq "BLOCKED") {
    Complete-VisibleCodexTerminalState `
        -ResolvedHandoffDir $resolvedHandoffDir `
        -State $state `
        -Status "blocked" `
        -FinalReviewFile (Split-Path -Leaf $codexReviewPath) `
        -StopReason "blocked" `
        -CommitVerdict $verdict
    & (Join-Path $PSScriptRoot "sync-handoff-archive.ps1") `
        -ProjectDir $resolvedProjectDir `
        -HandoffDir $resolvedHandoffDir `
        -ReviewArchiveRoot $ReviewArchiveRoot `
        -ReviewName $ReviewName `
        -CleanHandoffOnFinal:$CleanHandoffOnFinal | Out-Null
    Write-Output "Codex blocked visible handoff: $codexReviewPath"
    return
}

& (Join-Path $PSScriptRoot "handoff-state.ps1") set-review `
    -HandoffDir $resolvedHandoffDir `
    -BodyPath $codexReviewPath | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "handoff-state.ps1 set-review failed"
}

Invoke-HandoffCommit -ResolvedHandoffDir $resolvedHandoffDir -Verdict $verdict

& (Join-Path $PSScriptRoot "sync-handoff-archive.ps1") `
    -ProjectDir $resolvedProjectDir `
    -HandoffDir $resolvedHandoffDir `
    -ReviewArchiveRoot $ReviewArchiveRoot `
    -ReviewName $ReviewName | Out-Null

$sessionName = Get-StateString -State (Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir) -Name "visible_session_name"
& (Join-Path $PSScriptRoot "open-claude-session.ps1") `
    -ProjectDir $resolvedProjectDir `
    -HandoffDir $resolvedHandoffDir `
    -ClaudeCli $ClaudeCli `
    -VisibleReviewMode `
    -SessionName $sessionName `
    -VSCodeWorkspaceDir $VSCodeWorkspaceDir `
    -ClaudePermissionMode $ClaudePermissionMode `
    -DryRun:$DryRunClaudeSession | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "open-claude-session.ps1 failed"
}

Write-Output "Registered next Codex review and reopened visible Claude session: $codexReviewPath"
