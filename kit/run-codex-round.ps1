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

    [string]$ExtraPrompt = ""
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
    if (-not (Test-Path -LiteralPath $statePath)) {
        throw "Missing state.json: $statePath"
    }

    return (Get-Content -Raw -Encoding UTF8 -LiteralPath $statePath | ConvertFrom-Json)
}

function New-CodexPrompt {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)]$State,
        [string]$AdditionalPrompt
    )

    $roundFilePattern = Join-Path $ResolvedHandoffDir "round-*.md"
    $roundFiles = @(Get-ChildItem -LiteralPath $ResolvedHandoffDir -Filter "round-*.md" -File -ErrorAction SilentlyContinue |
        Sort-Object Name |
        Select-Object -ExpandProperty Name)
    $roundFileList = if ($roundFiles.Count -gt 0) { $roundFiles -join ", " } else { "(none)" }

    return @"
You are the Codex side of a local Codex-Claude handoff.

Read and follow these local files before producing this round:
- .handoff/PROTOCOL.md
- .handoff/task.md
- .handoff/state.json
- existing round files matching: $roundFilePattern

Current state:
- round: $($State.round)
- turn: $($State.turn)
- status: $($State.status)
- existing round files: $roundFileList

Produce only the body for round-$($State.round)-codex.md.body.
If this is an execution/proposal turn, use VERDICT: - or omit the header and the wrapper will add it.
If you are explicitly reviewing a Claude proposal, use one of VERDICT: APPROVED, REVISE, or BLOCKED.
Keep the output suitable for .handoff local git history. Do not modify project files.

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
        & (Join-Path $PSScriptRoot "handoff-state.ps1") $Action -HandoffDir $ResolvedHandoffDir -Role codex -Verdict $RoundVerdict
    } else {
        & (Join-Path $PSScriptRoot "handoff-state.ps1") $Action -HandoffDir $ResolvedHandoffDir -Role codex
    }
    if ($LASTEXITCODE -ne 0) {
        throw "handoff-state.ps1 $Action failed"
    }
}

function Get-BodyVerdict {
    param([Parameter(Mandatory = $true)][string]$BodyPath)

    $firstLine = Get-Content -Encoding UTF8 -LiteralPath $BodyPath -TotalCount 1
    if ($firstLine -match "^VERDICT:\s*(APPROVED|REVISE|BLOCKED|-)\s*$") {
        return $Matches[1]
    }

    return "-"
}

function Normalize-TextFile {
    param([Parameter(Mandatory = $true)][string]$Path)

    $lines = @(Get-Content -Encoding UTF8 -LiteralPath $Path)
    $lines | Set-Content -Encoding UTF8 -LiteralPath $Path
}

$resolvedProjectDir = Resolve-FullPath -Path $ProjectDir
$resolvedHandoffDir = if ($HandoffDir) {
    Resolve-FullPath -Path $HandoffDir
} else {
    Join-Path $resolvedProjectDir ".handoff"
}

$state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
if ($state.status -ne "active") {
    Write-Output "No Codex round: status=$($state.status)"
    return
}
if ($state.turn -ne "codex") {
    throw "State turn is '$($state.turn)', not 'codex'"
}

$bodyPath = Join-Path $resolvedHandoffDir "round-$($state.round)-codex.md.body"
if (Test-Path -LiteralPath $bodyPath) {
    throw "Body file already exists: $bodyPath"
}

$prompt = New-CodexPrompt -ResolvedHandoffDir $resolvedHandoffDir -State $state -AdditionalPrompt $ExtraPrompt

$invocation = Resolve-CodexInvocation -CodexCli $CodexCli -CodexLauncher $CodexLauncher
$resolvedModel = Resolve-CodexModel -Model $Model
$codexArgs = @(
    "exec",
    "-s", $Sandbox,
    "-C", $resolvedProjectDir,
    "--skip-git-repo-check",
    "-o", $bodyPath
)
if ($resolvedModel) {
    $codexArgs += @("-m", $resolvedModel)
}
$codexArgs += $prompt
Invoke-CodexExec -Invocation $invocation -Arguments $codexArgs
if (-not (Test-Path -LiteralPath $bodyPath)) {
    throw "Codex did not write output: $bodyPath"
}
if ((Get-Item -LiteralPath $bodyPath).Length -eq 0) {
    throw "Codex wrote an empty output: $bodyPath"
}

Normalize-TextFile -Path $bodyPath
$bodyVerdict = Get-BodyVerdict -BodyPath $bodyPath
Invoke-HandoffState -ResolvedHandoffDir $resolvedHandoffDir -Action wrap
Invoke-HandoffState -ResolvedHandoffDir $resolvedHandoffDir -Action commit -RoundVerdict $bodyVerdict
Invoke-HandoffState -ResolvedHandoffDir $resolvedHandoffDir -Action advance
Invoke-HandoffState -ResolvedHandoffDir $resolvedHandoffDir -Action commit -RoundVerdict $bodyVerdict

& (Join-Path $PSScriptRoot "handoff-state.ps1") show -HandoffDir $resolvedHandoffDir
