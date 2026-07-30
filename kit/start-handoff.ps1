[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectDir,

    [ValidateSet("codex", "claude")]
    [string]$Initiator = "codex",

    [int]$MaxRounds = 7,

    [int]$MaxSteps = 10,

    [string]$CodexLauncher = "",

    [string]$CodexCli = "",

    [string]$CodexModel = "",

    [ValidateSet("read-only", "workspace-write", "danger-full-access")]
    [string]$CodexSandbox = "read-only",

    [string]$ClaudeCli = "claude",

    [string]$ClaudeModel = "",

    [ValidateSet("acceptEdits", "auto", "bypassPermissions", "default", "dontAsk", "plan")]
    [string]$ClaudePermissionMode = "plan",

    [string]$ExtraPrompt = "",

    [switch]$OpenClaudeSession,

    [switch]$ClaudeRemoteControl,

    [switch]$DryRunClaudeSession,

    [switch]$VisibleReviewMode,

    [switch]$AutoContinueVisible,

    [switch]$VisibleRunnerWindow,

    [switch]$VisibleCodexThreadMode,

    [switch]$UseTerminalClaudeSession,

    [string]$VSCodeWorkspaceDir = "",

    [string]$ReviewArchiveRoot = "handoff-reviews",

    [string]$ReviewName = "",

    [switch]$CleanHandoffOnFinal,

    [switch]$InitializeOnly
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

function Quote-ProcessArgument {
    param([Parameter(Mandatory = $true)][string]$Value)

    if ($Value -notmatch '[\s"]') {
        return $Value
    }

    return '"' + ($Value.Replace('"', '\"')) + '"'
}

$resolvedProjectDir = Resolve-FullPath -Path $ProjectDir
$handoffDir = Join-Path $resolvedProjectDir ".handoff"

if ($VisibleReviewMode) {
    $OpenClaudeSession = $true
}

if (-not (Test-Path -LiteralPath $handoffDir)) {
    & (Join-Path $PSScriptRoot "init-handoff.ps1") `
        -ProjectDir $resolvedProjectDir `
        -Initiator $Initiator `
        -MaxRounds $MaxRounds
    if ($LASTEXITCODE -ne 0) {
        throw "init-handoff.ps1 failed"
    }
}

if ($InitializeOnly) {
    if ($OpenClaudeSession) {
        & (Join-Path $PSScriptRoot "open-claude-session.ps1") `
            -ProjectDir $resolvedProjectDir `
            -HandoffDir $handoffDir `
            -ClaudeCli $ClaudeCli `
            -RemoteControl:$ClaudeRemoteControl `
            -VisibleReviewMode:$VisibleReviewMode `
            -UseTerminal:$UseTerminalClaudeSession `
            -VSCodeWorkspaceDir $VSCodeWorkspaceDir `
            -ClaudePermissionMode $ClaudePermissionMode `
            -DryRun:$DryRunClaudeSession
    }
    & (Join-Path $PSScriptRoot "sync-handoff-archive.ps1") `
        -ProjectDir $resolvedProjectDir `
        -HandoffDir $handoffDir `
        -ReviewArchiveRoot $ReviewArchiveRoot `
        -ReviewName $ReviewName | Out-Null
    Write-Output "Initialized handoff: $handoffDir"
    return
}

if ($OpenClaudeSession) {
    & (Join-Path $PSScriptRoot "open-claude-session.ps1") `
        -ProjectDir $resolvedProjectDir `
        -HandoffDir $handoffDir `
        -ClaudeCli $ClaudeCli `
        -RemoteControl:$ClaudeRemoteControl `
        -VisibleReviewMode:$VisibleReviewMode `
        -UseTerminal:$UseTerminalClaudeSession `
        -VSCodeWorkspaceDir $VSCodeWorkspaceDir `
        -ClaudePermissionMode $ClaudePermissionMode `
        -DryRun:$DryRunClaudeSession
}

if ($VisibleReviewMode) {
    & (Join-Path $PSScriptRoot "sync-handoff-archive.ps1") `
        -ProjectDir $resolvedProjectDir `
        -HandoffDir $handoffDir `
        -ReviewArchiveRoot $ReviewArchiveRoot `
        -ReviewName $ReviewName | Out-Null
    Write-Output "Visible review mode prepared: $handoffDir"
    if ($AutoContinueVisible) {
        $runnerPath = Join-Path $PSScriptRoot "run-visible-handoff.ps1"
        $runnerArgs = @(
            "-NoLogo",
            "-NoProfile",
            "-ExecutionPolicy", "Bypass",
            "-File", $runnerPath,
            "-ProjectDir", $resolvedProjectDir,
            "-HandoffDir", $handoffDir,
            "-Sandbox", $CodexSandbox,
            "-ClaudeCli", $ClaudeCli,
            "-ClaudePermissionMode", $ClaudePermissionMode,
            "-ReviewArchiveRoot", $ReviewArchiveRoot,
            "-MaxRounds", ([string]$MaxRounds)
        )
        if ($CodexLauncher) {
            $runnerArgs += @("-CodexLauncher", $CodexLauncher)
        }
        if ($CodexCli) {
            $runnerArgs += @("-CodexCli", $CodexCli)
        }
        if ($CodexModel) {
            $runnerArgs += @("-Model", $CodexModel)
        }
        if ($ReviewName) {
            $runnerArgs += @("-ReviewName", $ReviewName)
        }
        if ($CleanHandoffOnFinal) {
            $runnerArgs += "-CleanHandoffOnFinal"
        }
        if ($VisibleCodexThreadMode) {
            $runnerArgs += "-VisibleCodexThreadMode"
        }
        if ($VSCodeWorkspaceDir) {
            $runnerArgs += @("-VSCodeWorkspaceDir", $VSCodeWorkspaceDir)
        }
        if ($DryRunClaudeSession) {
            $runnerArgs += "-DryRunClaudeSession"
            $runnerCommandLine = ($runnerArgs | ForEach-Object { Quote-ProcessArgument -Value $_ }) -join " "
            Write-Output "Visible auto-continue runner dry run: pwsh $runnerCommandLine"
        } else {
            $runnerCommandLine = ($runnerArgs | ForEach-Object { Quote-ProcessArgument -Value $_ }) -join " "
            $runnerWindowStyle = if ($VisibleRunnerWindow) { "Normal" } else { "Hidden" }
            Start-Process -FilePath "pwsh" -ArgumentList $runnerCommandLine -WindowStyle $runnerWindowStyle | Out-Null
            $runnerVisibility = if ($VisibleRunnerWindow) { "visible" } else { "hidden" }
            Write-Output "Visible auto-continue runner started $runnerVisibility. Log: $(Join-Path $handoffDir 'run-visible-handoff.log')"
        }
    } else {
        Write-Output "No background Codex or Claude CLI loop was started."
    }
    return
}

& (Join-Path $PSScriptRoot "run-handoff-loop.ps1") `
    -ProjectDir $resolvedProjectDir `
    -HandoffDir $handoffDir `
    -MaxSteps $MaxSteps `
    -CodexLauncher $CodexLauncher `
    -CodexCli $CodexCli `
    -CodexModel $CodexModel `
    -CodexSandbox $CodexSandbox `
    -ClaudeCli $ClaudeCli `
    -ClaudeModel $ClaudeModel `
    -ClaudePermissionMode $ClaudePermissionMode `
    -ReviewArchiveRoot $ReviewArchiveRoot `
    -ReviewName $ReviewName `
    -CleanHandoffOnFinal:$CleanHandoffOnFinal `
    -ExtraPrompt $ExtraPrompt
