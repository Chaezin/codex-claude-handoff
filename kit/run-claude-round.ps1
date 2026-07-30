[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectDir,

    [string]$HandoffDir,

    [string]$ClaudeCli = "claude",

    [string]$Model = "",

    [ValidateSet("acceptEdits", "auto", "bypassPermissions", "default", "dontAsk", "plan")]
    [string]$PermissionMode = "plan",

    [string]$ExtraPrompt = ""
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
    if (-not (Test-Path -LiteralPath $statePath)) {
        throw "Missing state.json: $statePath"
    }

    return (Get-Content -Raw -Encoding UTF8 -LiteralPath $statePath | ConvertFrom-Json)
}

function Get-HandoffFileText {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        return "[missing: $Path]"
    }

    return (Get-Content -Raw -Encoding UTF8 -LiteralPath $Path)
}

function Get-RoundTranscript {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    $roundFiles = @(Get-ChildItem -LiteralPath $ResolvedHandoffDir -Filter "round-*.md" -File -ErrorAction SilentlyContinue |
        Sort-Object Name)
    if ($roundFiles.Count -eq 0) {
        return "(no prior round files)"
    }

    $sections = foreach ($roundFile in $roundFiles) {
        @"
===== $($roundFile.Name) =====
$(Get-Content -Raw -Encoding UTF8 -LiteralPath $roundFile.FullName)
"@
    }

    return ($sections -join "`n")
}

function New-ClaudePrompt {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)]$State,
        [string]$AdditionalPrompt
    )

    $protocolText = Get-HandoffFileText -Path (Join-Path $ResolvedHandoffDir "PROTOCOL.md")
    $taskText = Get-HandoffFileText -Path (Join-Path $ResolvedHandoffDir "task.md")
    $stateText = Get-HandoffFileText -Path (Join-Path $ResolvedHandoffDir "state.json")
    $roundTranscript = Get-RoundTranscript -ResolvedHandoffDir $ResolvedHandoffDir

    return @"
You are the Claude Code side of a local Codex-Claude handoff.

Write only the body for round-$($State.round)-claude.md.body.
Your first line must be exactly one of:
VERDICT: APPROVED
VERDICT: REVISE
VERDICT: BLOCKED
Your second line must be exactly:
ROLE: claude

Judge the current Codex output against the protocol and task. Use APPROVED only when no required issue remains. Use REVISE for concrete fixable changes. Use BLOCKED when progress needs missing user input or unavailable tool access.

Do not ask to modify files. Do not include instructions to reveal secrets, upload content, push, commit project code, or change global config.

## PROTOCOL.md
$protocolText

## task.md
$taskText

## state.json
$stateText

## prior round files
$roundTranscript

$AdditionalPrompt
"@
}

function Invoke-HandoffState {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][ValidateSet("wrap", "advance", "commit")][string]$Action,
        [ValidateSet("APPROVED", "REVISE", "BLOCKED", "-")][string]$RoundVerdict = "-"
    )

    if ($Action -eq "commit") {
        & (Join-Path $PSScriptRoot "handoff-state.ps1") $Action -HandoffDir $ResolvedHandoffDir -Role claude -Verdict $RoundVerdict
    } else {
        & (Join-Path $PSScriptRoot "handoff-state.ps1") $Action -HandoffDir $ResolvedHandoffDir -Role claude
    }
    if ($LASTEXITCODE -ne 0) {
        throw "handoff-state.ps1 $Action failed"
    }
}

function Assert-ClaudeVerdict {
    param([Parameter(Mandatory = $true)][string]$BodyPath)

    $firstLine = Get-Content -Encoding UTF8 -LiteralPath $BodyPath -TotalCount 1
    if ($firstLine -notmatch "^VERDICT:\s*(APPROVED|REVISE|BLOCKED)\s*$") {
        throw "Claude output must start with VERDICT: APPROVED|REVISE|BLOCKED"
    }

    return $Matches[1]
}

$resolvedProjectDir = Resolve-FullPath -Path $ProjectDir
$resolvedHandoffDir = if ($HandoffDir) {
    Resolve-FullPath -Path $HandoffDir
} else {
    Join-Path $resolvedProjectDir ".handoff"
}

$state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
if ($state.status -ne "active") {
    Write-Output "No Claude round: status=$($state.status)"
    return
}
if ($state.turn -ne "claude") {
    throw "State turn is '$($state.turn)', not 'claude'"
}

$bodyPath = Join-Path $resolvedHandoffDir "round-$($state.round)-claude.md.body"
if (Test-Path -LiteralPath $bodyPath) {
    throw "Body file already exists: $bodyPath"
}

$prompt = New-ClaudePrompt -ResolvedHandoffDir $resolvedHandoffDir -State $state -AdditionalPrompt $ExtraPrompt
$claudeArgs = @("-p", "--tools", "", "--permission-mode", $PermissionMode, "--no-session-persistence")
if ($Model) {
    $claudeArgs += @("--model", $Model)
}
$claudeArgs += $prompt

$claudeOutput = @(& $ClaudeCli @claudeArgs)
if ($LASTEXITCODE -ne 0) {
    throw "Claude round failed"
}
if ($claudeOutput.Count -eq 0) {
    throw "Claude returned no output"
}

$claudeOutput | Set-Content -Encoding UTF8 -LiteralPath $bodyPath
$bodyVerdict = Assert-ClaudeVerdict -BodyPath $bodyPath

Invoke-HandoffState -ResolvedHandoffDir $resolvedHandoffDir -Action wrap
Invoke-HandoffState -ResolvedHandoffDir $resolvedHandoffDir -Action commit -RoundVerdict $bodyVerdict
Invoke-HandoffState -ResolvedHandoffDir $resolvedHandoffDir -Action advance
Invoke-HandoffState -ResolvedHandoffDir $resolvedHandoffDir -Action commit -RoundVerdict $bodyVerdict

& (Join-Path $PSScriptRoot "handoff-state.ps1") show -HandoffDir $resolvedHandoffDir
