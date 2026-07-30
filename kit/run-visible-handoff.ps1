[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectDir,

    [string]$HandoffDir,

    [string]$CodexLauncher = "",

    [string]$CodexCli = "",

    [string]$Model = "",

    [ValidateSet("read-only", "workspace-write", "danger-full-access")]
    [string]$Sandbox = "read-only",

    [string]$ClaudeCli = "claude",

    [ValidateSet("acceptEdits", "auto", "bypassPermissions", "default", "dontAsk", "plan")]
    [string]$ClaudePermissionMode = "plan",

    [string]$ReviewArchiveRoot = "handoff-reviews",

    [string]$ReviewName = "",

    [string]$VSCodeWorkspaceDir = "",

    [int]$MaxRounds = 7,

    [int]$PollSeconds = 5,

    [double]$IdleTimeoutMinutes = 30,

    [switch]$VisibleCodexThreadMode,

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
        return $null
    }

    return $files[0].FullName
}

function Get-CounterspecVerdict {
    param([Parameter(Mandatory = $true)][string]$CounterspecPath)

    $firstLine = Get-Content -Encoding UTF8 -LiteralPath $CounterspecPath -TotalCount 1
    if ($firstLine -match '^VERDICT:\s*(APPROVED|REVISE|BLOCKED|-)\s*$') {
        return $Matches[1]
    }

    throw "Claude counterspec is missing a valid verdict: $CounterspecPath"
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

function Commit-VisibleState {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][ValidateSet("codex", "claude")][string]$Role,
        [Parameter(Mandatory = $true)][ValidateSet("APPROVED", "REVISE", "BLOCKED", "-")][string]$Verdict
    )

    & (Join-Path $PSScriptRoot "handoff-state.ps1") commit `
        -HandoffDir $ResolvedHandoffDir `
        -Role $Role `
        -Verdict $Verdict | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "handoff-state.ps1 commit failed"
    }
}

function Write-VisibleCodexThreadPrompt {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedProjectDir,
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$CounterspecPath,
        [Parameter(Mandatory = $true)][string]$CodexReviewPath,
        [Parameter(Mandatory = $true)][int]$Round
    )

    $guards = Resolve-HandoffGuards
    Update-HandoffGuardState -HandoffDir $ResolvedHandoffDir -Guards $guards | Out-Null
    $guardPrompt = Format-HandoffGuardPrompt -Guards $guards
    $submitScript = Join-Path $PSScriptRoot "submit-visible-codex-review.ps1"
    $promptPath = Join-Path $ResolvedHandoffDir "codex-visible-thread-next-prompt.md"
    $prompt = @"
请在当前这个原始 Codex 桌面线程里继续 handoff，不要启动后台 codex exec。

项目目录：
$ResolvedProjectDir

Handoff 目录：
$ResolvedHandoffDir

$guardPrompt

然后读取这些文件：
- $ResolvedHandoffDir\PROTOCOL.md
- $ResolvedHandoffDir\task.md
- $ResolvedHandoffDir\state.json
- $CounterspecPath

任务：
- 审核 Claude Code 刚写回的 counterspec。
- 独立判断 Claude 哪些意见成立、哪些不成立、哪些仍需核验。
- 在这个可见 Codex 线程中生成第 $Round 轮 Codex review。
- 只允许把 Markdown 写入：
  $CodexReviewPath
- 第一行必须是 `VERDICT: APPROVED`、`VERDICT: -` 或 `VERDICT: BLOCKED`。
- 第二行必须是 `ROLE: codex`。
- 使用中文。
- 不修改项目代码，不修改正式文档，不提交项目仓库。

写完后，运行这条命令把 review 登记回 handoff；它会登记 review，并写出给现有 Claude session 使用的提示文件。不要默认启动 hidden runner：

& "$submitScript" -ProjectDir "$ResolvedProjectDir" -HandoffDir "$ResolvedHandoffDir" -ReviewPath "$CodexReviewPath" -VSCodeWorkspaceDir "$ResolvedProjectDir"

只有当用户明确接受 PowerShell fallback 续轮时，才可以追加 -StartHiddenRunner。
"@
    $prompt | Set-Content -Encoding UTF8 -LiteralPath $promptPath
    return $promptPath
}

function Request-VisibleCodexThreadReview {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedProjectDir,
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$CounterspecPath,
        [Parameter(Mandatory = $true)][string]$CounterspecName,
        [Parameter(Mandatory = $true)][ValidateSet("APPROVED", "REVISE", "BLOCKED", "-")][string]$Verdict
    )

    $state = Read-HandoffState -ResolvedHandoffDir $ResolvedHandoffDir
    $counterspecRound = Get-CounterspecRound -CounterspecName $CounterspecName -State $state
    $nextRound = $counterspecRound + 1
    $codexReviewPath = Join-Path $ResolvedHandoffDir "round-$nextRound-codex-review.md"
    $promptPath = Write-VisibleCodexThreadPrompt `
        -ResolvedProjectDir $ResolvedProjectDir `
        -ResolvedHandoffDir $ResolvedHandoffDir `
        -CounterspecPath $CounterspecPath `
        -CodexReviewPath $codexReviewPath `
        -Round $nextRound

    Set-StateProperty -State $state -Name "visible_last_claude_counterspec_file" -Value $CounterspecName
    Set-StateProperty -State $state -Name "pending_review_file" -Value $null
    Set-StateProperty -State $state -Name "visible_stop_reason" -Value "manual_codex_review_required"
    Set-StateProperty -State $state -Name "visible_last_runner_event" -Value "manual_codex_review_required"
    Set-StateProperty -State $state -Name "visible_last_error" -Value "Claude counterspec is ready; continue in the original visible Codex thread using $promptPath"
    Write-HandoffState -ResolvedHandoffDir $ResolvedHandoffDir -State $state

    & (Join-Path $PSScriptRoot "handoff-state.ps1") record-visible `
        -HandoffDir $ResolvedHandoffDir `
        -Round $counterspecRound `
        -Role claude `
        -Verdict $Verdict `
        -BodyPath $CounterspecName | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "handoff-state.ps1 record-visible failed"
    }
    Commit-VisibleState -ResolvedHandoffDir $ResolvedHandoffDir -Role claude -Verdict $Verdict
    Write-Output "[manual_codex_review_required] Continue in the original Codex thread with: $promptPath"
}

function Complete-VisibleClaudeVerdict {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$CounterspecName,
        [Parameter(Mandatory = $true)][ValidateSet("APPROVED", "BLOCKED")][string]$Verdict
    )

    $state = Read-HandoffState -ResolvedHandoffDir $ResolvedHandoffDir
    $counterspecRound = Get-CounterspecRound -CounterspecName $CounterspecName -State $state
    $finalReviewFile = Get-StateString -State $state -Name "pending_review_file"
    if (-not $finalReviewFile) {
        $finalReviewFile = Get-StateString -State $state -Name "visible_last_codex_review_file"
    }
    Set-StateProperty -State $state -Name "visible_last_claude_counterspec_file" -Value $CounterspecName
    Set-StateProperty -State $state -Name "pending_review_file" -Value $null
    Set-StateProperty -State $state -Name "visible_final_review_file" -Value $finalReviewFile
    Set-StateProperty -State $state -Name "visible_stop_reason" -Value ($Verdict.ToLowerInvariant())
    Set-StateProperty -State $state -Name "visible_last_runner_event" -Value "done"
    Set-StateProperty -State $state -Name "visible_last_error" -Value $null
    if ($Verdict -eq "APPROVED") {
        $state.status = "approved"
    } else {
        $state.status = "blocked"
    }
    Write-HandoffState -ResolvedHandoffDir $ResolvedHandoffDir -State $state

    & (Join-Path $PSScriptRoot "handoff-state.ps1") record-visible `
        -HandoffDir $ResolvedHandoffDir `
        -Round $counterspecRound `
        -Role claude `
        -Verdict $Verdict `
        -BodyPath $CounterspecName | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "handoff-state.ps1 record-visible failed"
    }
    Commit-VisibleState -ResolvedHandoffDir $ResolvedHandoffDir -Role claude -Verdict $Verdict
}

function Stop-VisibleRunnerForManualAction {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$Reason,
        [Parameter(Mandatory = $true)][string]$Message
    )

    $state = Read-HandoffState -ResolvedHandoffDir $ResolvedHandoffDir
    Set-StateProperty -State $state -Name "visible_stop_reason" -Value $Reason
    Set-StateProperty -State $state -Name "visible_last_runner_event" -Value "manual_required"
    Set-StateProperty -State $state -Name "visible_last_error" -Value $Message
    Write-HandoffState -ResolvedHandoffDir $ResolvedHandoffDir -State $state
    Commit-VisibleState -ResolvedHandoffDir $ResolvedHandoffDir -Role claude -Verdict "-"
    Write-Output "[manual_required] $Message"
}

if ($PollSeconds -lt 1) {
    throw "PollSeconds must be at least 1"
}
if ($IdleTimeoutMinutes -le 0) {
    throw "IdleTimeoutMinutes must be greater than 0"
}

$resolvedProjectDir = Resolve-FullPath -Path $ProjectDir
$resolvedHandoffDir = if ($HandoffDir) {
    Resolve-FullPath -Path $HandoffDir
} else {
    Join-Path $resolvedProjectDir ".handoff"
}

try {
    $projectName = Split-Path -Leaf $resolvedProjectDir
    $host.UI.RawUI.WindowTitle = "handoff-runner - $projectName - watching .handoff"
} catch {
}

$runnerLogPath = Join-Path $resolvedHandoffDir "run-visible-handoff.log"
$transcriptActive = $false
try {
    Start-Transcript -Path $runnerLogPath -Append | Out-Null
    $transcriptActive = $true
} catch {
    Write-Warning "Could not start visible runner transcript: $($_.Exception.Message)"
}

$deadline = (Get-Date).AddMinutes($IdleTimeoutMinutes)
Write-Output "Visible handoff runner started: $resolvedHandoffDir"

try {
while ($true) {
    $state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
    $status = Get-StateString -State $state -Name "status"
    if ($status -and ($status -ne "active")) {
        if ($transcriptActive) {
            try {
                Stop-Transcript | Out-Null
                $transcriptActive = $false
            } catch {
            }
        }
        & (Join-Path $PSScriptRoot "sync-handoff-archive.ps1") `
            -ProjectDir $resolvedProjectDir `
            -HandoffDir $resolvedHandoffDir `
            -ReviewArchiveRoot $ReviewArchiveRoot `
            -ReviewName $ReviewName `
            -CleanHandoffOnFinal:$CleanHandoffOnFinal | Out-Null
        Write-Output "[done] Visible handoff runner stopped: status=$status"
        return
    }

    $latestCounterspecPath = Get-LatestClaudeCounterspec -ResolvedHandoffDir $resolvedHandoffDir
    if (-not $latestCounterspecPath) {
        if ((Get-Date) -ge $deadline) {
            Stop-VisibleRunnerForManualAction `
                -ResolvedHandoffDir $resolvedHandoffDir `
                -Reason "idle_timeout" `
                -Message "Timed out waiting for a Claude counterspec in $resolvedHandoffDir"
            return
        }
        Write-Output "[watching] Waiting for Claude counterspec..."
        Start-Sleep -Seconds $PollSeconds
        continue
    }

    $latestCounterspecName = Split-Path -Leaf $latestCounterspecPath
    $lastCounterspecName = Get-StateString -State $state -Name "visible_last_claude_counterspec_file"
    if ($latestCounterspecName -eq $lastCounterspecName) {
        if ((Get-Date) -ge $deadline) {
            Stop-VisibleRunnerForManualAction `
                -ResolvedHandoffDir $resolvedHandoffDir `
                -Reason "idle_timeout" `
                -Message "Timed out waiting for a new Claude counterspec after $lastCounterspecName"
            return
        }
        Write-Output "[watching] Waiting for new Claude counterspec after $lastCounterspecName..."
        Start-Sleep -Seconds $PollSeconds
        continue
    }

    $deadline = (Get-Date).AddMinutes($IdleTimeoutMinutes)
    Write-Output "[detected] Consuming Claude counterspec: $latestCounterspecName"
    $verdict = Get-CounterspecVerdict -CounterspecPath $latestCounterspecPath
    if ($verdict -eq "APPROVED" -or $verdict -eq "BLOCKED") {
        Complete-VisibleClaudeVerdict `
            -ResolvedHandoffDir $resolvedHandoffDir `
            -CounterspecName $latestCounterspecName `
            -Verdict $verdict
        if ($transcriptActive) {
            try {
                Stop-Transcript | Out-Null
                $transcriptActive = $false
            } catch {
            }
        }
        & (Join-Path $PSScriptRoot "sync-handoff-archive.ps1") `
            -ProjectDir $resolvedProjectDir `
            -HandoffDir $resolvedHandoffDir `
            -ReviewArchiveRoot $ReviewArchiveRoot `
            -ReviewName $ReviewName `
            -CleanHandoffOnFinal:$CleanHandoffOnFinal | Out-Null
        Write-Output "[done] Visible handoff runner stopped on Claude verdict: $verdict"
        return
    }

    if ($VisibleCodexThreadMode) {
        Request-VisibleCodexThreadReview `
            -ResolvedProjectDir $resolvedProjectDir `
            -ResolvedHandoffDir $resolvedHandoffDir `
            -CounterspecPath $latestCounterspecPath `
            -CounterspecName $latestCounterspecName `
            -Verdict $verdict
        & (Join-Path $PSScriptRoot "sync-handoff-archive.ps1") `
            -ProjectDir $resolvedProjectDir `
            -HandoffDir $resolvedHandoffDir `
            -ReviewArchiveRoot $ReviewArchiveRoot `
            -ReviewName $ReviewName | Out-Null
        return
    }

    Write-Output "[codex] Starting Codex visible continuation for $latestCounterspecName"
    if ($transcriptActive) {
        try {
            Stop-Transcript | Out-Null
            $transcriptActive = $false
        } catch {
        }
    }
    & (Join-Path $PSScriptRoot "continue-visible-handoff.ps1") `
        -ProjectDir $resolvedProjectDir `
        -HandoffDir $resolvedHandoffDir `
        -CounterspecPath $latestCounterspecPath `
        -CodexLauncher $CodexLauncher `
        -CodexCli $CodexCli `
        -Model $Model `
        -Sandbox $Sandbox `
        -ClaudeCli $ClaudeCli `
        -ClaudePermissionMode $ClaudePermissionMode `
        -ReviewArchiveRoot $ReviewArchiveRoot `
        -ReviewName $ReviewName `
        -VSCodeWorkspaceDir $VSCodeWorkspaceDir `
        -MaxRounds $MaxRounds `
        -DryRunClaudeSession:$DryRunClaudeSession
    if ($LASTEXITCODE -ne 0) {
        throw "continue-visible-handoff.ps1 failed"
    }
    if (-not (Test-Path -LiteralPath $resolvedHandoffDir -PathType Container)) {
        Write-Output "[done] Visible handoff archived and temporary directory cleaned"
        return
    }
    try {
        Start-Transcript -Path $runnerLogPath -Append | Out-Null
        $transcriptActive = $true
    } catch {
        Write-Warning "Could not resume visible runner transcript: $($_.Exception.Message)"
    }
    $state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
    if (([string]$state.status -ne "active") -and $transcriptActive) {
        try {
            Stop-Transcript | Out-Null
            $transcriptActive = $false
        } catch {
        }
    }
    & (Join-Path $PSScriptRoot "sync-handoff-archive.ps1") `
        -ProjectDir $resolvedProjectDir `
        -HandoffDir $resolvedHandoffDir `
        -ReviewArchiveRoot $ReviewArchiveRoot `
        -ReviewName $ReviewName `
        -CleanHandoffOnFinal:($CleanHandoffOnFinal -and ([string]$state.status -ne "active")) | Out-Null
    Write-Output "[state] pending_review_file=$($state.pending_review_file) status=$($state.status)"
    if ([string]$state.status -ne "active") {
        return
    }
}
} finally {
    if ($transcriptActive) {
        try {
            Stop-Transcript | Out-Null
        } catch {
        }
    }
}
