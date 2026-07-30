[CmdletBinding()]
param(
    [string]$CodexHome = "",
    [string]$ClaudeHome = "",
    [switch]$DryRun,
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not $CodexHome) {
    $CodexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path ([Environment]::GetFolderPath("UserProfile")) ".codex" }
}
if (-not $ClaudeHome) {
    $ClaudeHome = if ($env:CLAUDE_HOME) { $env:CLAUDE_HOME } else { Join-Path ([Environment]::GetFolderPath("UserProfile")) ".claude" }
}

$stamp = Get-Date -Format "yyyyMMdd-HHmmss"
$items = @(
    @{ Source = Join-Path $repoRoot "skills\handoff-runner"; Target = Join-Path $CodexHome "skills\handoff-runner" },
    @{ Source = Join-Path $repoRoot "skills\handoff-visible-codex-loop"; Target = Join-Path $CodexHome "skills\handoff-visible-codex-loop" },
    @{ Source = Join-Path $repoRoot "kit"; Target = Join-Path $CodexHome "handoff-kit" },
    @{ Source = Join-Path $repoRoot "integrations\claude-code\skills\handoff-runner"; Target = Join-Path $ClaudeHome "skills\handoff-runner" },
    @{ Source = Join-Path $repoRoot "integrations\claude-code\skills\handoff-visible-cc-loop"; Target = Join-Path $ClaudeHome "skills\handoff-visible-cc-loop" },
    @{ Source = Join-Path $repoRoot "integrations\claude-code\skills\codex-counterspec"; Target = Join-Path $ClaudeHome "skills\codex-counterspec" }
)

$items | ForEach-Object { Write-Output "INSTALL_TARGET $($_.Target)" }
if ($DryRun) {
    Write-Output "Dry run only; no files changed."
    return
}

$manifest = @()
try {
    foreach ($installEntry in $items) {
        $backup = $null
        if (Test-Path -LiteralPath $installEntry.Target) {
            if (-not $Force) {
                throw "An install target already exists. Re-run with -Force to back it up before replacement."
            }
            $backup = "$($installEntry.Target).backup-$stamp"
            Move-Item -LiteralPath $installEntry.Target -Destination $backup
        }
        $manifest += [pscustomobject]@{ target = $installEntry.Target; backup = $backup }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $installEntry.Target) | Out-Null
        Copy-Item -LiteralPath $installEntry.Source -Destination $installEntry.Target -Recurse
    }
} catch {
    for ($index = $manifest.Count - 1; $index -ge 0; $index--) {
        $completedEntry = $manifest[$index]
        if (Test-Path -LiteralPath $completedEntry.target) {
            Remove-Item -LiteralPath $completedEntry.target -Recurse -Force
        }
        if ($completedEntry.backup -and (Test-Path -LiteralPath $completedEntry.backup)) {
            Move-Item -LiteralPath $completedEntry.backup -Destination $completedEntry.target
        }
    }
    throw
}
$manifestPath = Join-Path $CodexHome "handoff-kit-install.json"
$manifest | ConvertTo-Json -Depth 4 | Set-Content -Encoding UTF8 -LiteralPath $manifestPath
Write-Output "Installed. Manifest: $manifestPath"
