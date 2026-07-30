Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("handoff clean room " + [guid]::NewGuid().ToString("N"))
$codexHome = Join-Path $tempRoot "codex home"
$claudeHome = Join-Path $tempRoot "claude home"
$project = Join-Path $tempRoot "示例 project"

try {
    New-Item -ItemType Directory -Path $project -Force | Out-Null
    & (Join-Path $repoRoot "scripts\install.ps1") -CodexHome $codexHome -ClaudeHome $claudeHome
    & (Join-Path $repoRoot "scripts\verify-install.ps1") -CodexHome $codexHome -ClaudeHome $claudeHome

    $kit = Join-Path $codexHome "handoff-kit"
    & (Join-Path $kit "start-handoff.ps1") -ProjectDir $project -InitializeOnly
    $statePath = Join-Path $project ".handoff\state.json"
    $state = Get-Content -Raw -Encoding UTF8 -LiteralPath $statePath | ConvertFrom-Json
    if ($state.status -ne "active" -or $state.guard_status -ne "not_loaded") {
        throw "Clean-room initialization did not produce the expected state."
    }
    & (Join-Path $kit "handoff-state.ps1") validate-visible -HandoffDir (Join-Path $project ".handoff") | Out-Null

    & (Join-Path $repoRoot "scripts\uninstall.ps1") -CodexHome $codexHome -Force
    if (Test-Path -LiteralPath (Join-Path $codexHome "handoff-kit")) {
        throw "Uninstall left the installed kit behind."
    }
    Write-Output "Clean-room install, initialization, validation, and uninstall passed"
}
finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force
}
