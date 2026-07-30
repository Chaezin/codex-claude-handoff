[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectDir,

    [string]$HandoffDir,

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

    [string]$ReviewArchiveRoot = "handoff-reviews",

    [string]$ReviewName = "",

    [switch]$CleanHandoffOnFinal,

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

$resolvedProjectDir = Resolve-FullPath -Path $ProjectDir
$resolvedHandoffDir = if ($HandoffDir) {
    Resolve-FullPath -Path $HandoffDir
} else {
    Join-Path $resolvedProjectDir ".handoff"
}

for ($step = 1; $step -le $MaxSteps; $step++) {
    $state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
    if ($state.status -ne "active") {
        & (Join-Path $PSScriptRoot "sync-handoff-archive.ps1") `
            -ProjectDir $resolvedProjectDir `
            -HandoffDir $resolvedHandoffDir `
            -ReviewArchiveRoot $ReviewArchiveRoot `
            -ReviewName $ReviewName `
            -CleanHandoffOnFinal:$CleanHandoffOnFinal | Out-Null
        Write-Output "Stopped: status=$($state.status)"
        return
    }

    if ($state.turn -eq "codex") {
        & (Join-Path $PSScriptRoot "run-codex-round.ps1") `
            -ProjectDir $resolvedProjectDir `
            -HandoffDir $resolvedHandoffDir `
            -CodexLauncher $CodexLauncher `
            -CodexCli $CodexCli `
            -Model $CodexModel `
            -Sandbox $CodexSandbox `
            -ExtraPrompt $ExtraPrompt | Out-Host
    } elseif ($state.turn -eq "claude") {
        & (Join-Path $PSScriptRoot "run-claude-round.ps1") `
            -ProjectDir $resolvedProjectDir `
            -HandoffDir $resolvedHandoffDir `
            -ClaudeCli $ClaudeCli `
            -Model $ClaudeModel `
            -PermissionMode $ClaudePermissionMode `
            -ExtraPrompt $ExtraPrompt | Out-Host
    } else {
        throw "Unknown turn: $($state.turn)"
    }

    $state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
    & (Join-Path $PSScriptRoot "sync-handoff-archive.ps1") `
        -ProjectDir $resolvedProjectDir `
        -HandoffDir $resolvedHandoffDir `
        -ReviewArchiveRoot $ReviewArchiveRoot `
        -ReviewName $ReviewName `
        -CleanHandoffOnFinal:($CleanHandoffOnFinal -and ($state.status -ne "active")) | Out-Null
    if ($state.status -ne "active") {
        Write-Output "Stopped: status=$($state.status)"
        return
    }
}

$state = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
Write-Output "Stopped after MaxSteps=$MaxSteps with status=$($state.status), round=$($state.round), turn=$($state.turn)"
