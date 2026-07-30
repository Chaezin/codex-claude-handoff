[CmdletBinding()]
param(
    [string]$CodexHome = "",
    [string]$ClaudeHome = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if (-not $CodexHome) {
    $CodexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path ([Environment]::GetFolderPath("UserProfile")) ".codex" }
}
if (-not $ClaudeHome) {
    $ClaudeHome = if ($env:CLAUDE_HOME) { $env:CLAUDE_HOME } else { Join-Path ([Environment]::GetFolderPath("UserProfile")) ".claude" }
}
$required = @(
    (Join-Path $CodexHome "skills\handoff-runner\SKILL.md"),
    (Join-Path $CodexHome "skills\handoff-visible-codex-loop\SKILL.md"),
    (Join-Path $CodexHome "handoff-kit\start-handoff.ps1"),
    (Join-Path $CodexHome "handoff-kit\state-schema.json"),
    (Join-Path $ClaudeHome "skills\handoff-runner\SKILL.md"),
    (Join-Path $ClaudeHome "skills\handoff-visible-cc-loop\SKILL.md"),
    (Join-Path $ClaudeHome "skills\codex-counterspec\SKILL.md")
)
$missing = @($required | Where-Object { -not (Test-Path -LiteralPath $_ -PathType Leaf) })
if ($missing.Count -gt 0) {
    $missing | ForEach-Object { Write-Output "MISSING $_" }
    exit 1
}
Write-Output "Install verified: $($required.Count) required files"
