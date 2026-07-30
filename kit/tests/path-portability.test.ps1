Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$kitRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $kitRoot "resolve-codex-command.ps1")
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("handoff 路径 test " + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -ne $Expected) {
        throw "$Message. Expected '$Expected', got '$Actual'."
    }
}

try {
    $explicitCli = Join-Path $tempRoot "explicit codex.js"
    $envCli = Join-Path $tempRoot "environment codex.js"
    "" | Set-Content -Encoding UTF8 -LiteralPath $explicitCli
    "" | Set-Content -Encoding UTF8 -LiteralPath $envCli
    $oldCli = $env:CODEX_CLI
    $oldModel = $env:CODEX_MODEL
    $env:CODEX_CLI = $envCli
    $env:CODEX_MODEL = "environment-model"

    $explicit = Resolve-CodexInvocation -CodexCli $explicitCli
    Assert-Equal $explicit.PrefixArgs[0] $explicitCli "Explicit CodexCli must beat the environment"

    $fromEnvironment = Resolve-CodexInvocation
    Assert-Equal $fromEnvironment.PrefixArgs[0] $envCli "Environment CodexCli must be used when no explicit value exists"

    Assert-Equal (Resolve-CodexModel -Model "explicit-model") "explicit-model" "Explicit model must beat the environment"
    Assert-Equal (Resolve-CodexModel) "environment-model" "Environment model must be used when no explicit value exists"
    $env:CODEX_MODEL = ""
    Assert-Equal (Resolve-CodexModel) "" "No model source must produce no override"

    $handoffDir = Join-Path $tempRoot ".handoff"
    New-Item -ItemType Directory -Path $handoffDir | Out-Null
    '{"status":"active"}' | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "state.json")
    $oldHome = $env:CODEX_HOME
    $env:CODEX_HOME = Join-Path $tempRoot "codex-home"

    $guards = Resolve-HandoffGuards
    Assert-Equal (Update-HandoffGuardState -HandoffDir $handoffDir -Guards $guards) "not_loaded" "No guards must be recorded honestly"

    $firstGuard = Join-Path $env:CODEX_HOME "skills\agents-best-practices"
    New-Item -ItemType Directory -Path $firstGuard -Force | Out-Null
    "" | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $firstGuard "SKILL.md")
    $guards = Resolve-HandoffGuards
    Assert-Equal (Update-HandoffGuardState -HandoffDir $handoffDir -Guards $guards) "partial" "One guard must be partial"

    foreach ($name in @("clean-code-guard", "test-guard", "docs-guard")) {
        $dir = Join-Path $env:CODEX_HOME "skills\$name"
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        "" | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $dir "SKILL.md")
    }
    $guards = Resolve-HandoffGuards
    Assert-Equal (Update-HandoffGuardState -HandoffDir $handoffDir -Guards $guards) "loaded" "All guards must be loaded"

    Write-Output "Path, resolver, model, and guard-state tests passed"
}
finally {
    $env:CODEX_CLI = $oldCli
    $env:CODEX_MODEL = $oldModel
    $env:CODEX_HOME = $oldHome
    Remove-Item -LiteralPath $tempRoot -Recurse -Force
}
