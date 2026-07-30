[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = "High")]
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectDir,

    [Parameter(Mandatory = $true)]
    [ValidateSet("codex", "claude")]
    [string]$Initiator,

    [switch]$UpdateGitignore,

    [int]$MaxRounds = 7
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

function Assert-ExistingHandoff {
    param([Parameter(Mandatory = $true)][string]$HandoffDir)

    $requiredFiles = @("PROTOCOL.md", "state.json", "task.md")
    foreach ($fileName in $requiredFiles) {
        $path = Join-Path $HandoffDir $fileName
        if (-not (Test-Path -LiteralPath $path)) {
            throw "Existing .handoff is incomplete; missing $fileName at $HandoffDir"
        }
    }

    if (-not (Test-Path -LiteralPath (Join-Path $HandoffDir ".git"))) {
        throw "Existing .handoff is missing its local git repository: $HandoffDir"
    }

    Write-Output "Existing .handoff validated; no files overwritten: $HandoffDir"
}

function Initialize-LocalGitRepository {
    param([Parameter(Mandatory = $true)][string]$HandoffDir)

    & git -C $HandoffDir init
    if ($LASTEXITCODE -ne 0) {
        throw "git init failed in $HandoffDir"
    }

    & git -C $HandoffDir config core.autocrlf false
    & git -C $HandoffDir config user.name "codex-handoff"
    & git -C $HandoffDir config user.email "codex-handoff@local.invalid"
}

function Copy-TextFileForHandoff {
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Destination
    )

    $lines = @(Get-Content -Encoding UTF8 -LiteralPath $Source)
    $lines | Set-Content -Encoding UTF8 -LiteralPath $Destination
}

function Add-GitignoreEntry {
    param([Parameter(Mandatory = $true)][string]$ResolvedProjectDir)

    $projectGitDir = Join-Path $ResolvedProjectDir ".git"
    if (-not (Test-Path -LiteralPath $projectGitDir)) {
        return
    }

    $gitignorePath = Join-Path $ResolvedProjectDir ".gitignore"
    if (-not $UpdateGitignore) {
        Write-Output "Suggestion: add .handoff/ to $gitignorePath"
        return
    }

    if (-not $PSCmdlet.ShouldProcess($gitignorePath, "append .handoff/")) {
        Write-Output "Skipped .gitignore update."
        return
    }

    $existingLines = if (Test-Path -LiteralPath $gitignorePath) {
        @(Get-Content -Encoding UTF8 -LiteralPath $gitignorePath)
    } else {
        @()
    }

    if ($existingLines -notcontains ".handoff/") {
        @($existingLines + ".handoff/") | Set-Content -Encoding UTF8 -LiteralPath $gitignorePath
    }
}

$resolvedProjectDir = Resolve-FullPath -Path $ProjectDir
if (-not (Test-Path -LiteralPath $resolvedProjectDir)) {
    throw "ProjectDir does not exist: $resolvedProjectDir"
}

$handoffDir = Join-Path $resolvedProjectDir ".handoff"
if (Test-Path -LiteralPath $handoffDir) {
    Assert-ExistingHandoff -HandoffDir $handoffDir
    return
}

New-Item -ItemType Directory -Force -Path $handoffDir | Out-Null

Copy-TextFileForHandoff -Source (Join-Path $PSScriptRoot "PROTOCOL.md") -Destination (Join-Path $handoffDir "PROTOCOL.md")
Copy-TextFileForHandoff -Source (Join-Path $PSScriptRoot "templates\task.md") -Destination (Join-Path $handoffDir "task.md")
"* text eol=crlf" | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir ".gitattributes")

& (Join-Path $PSScriptRoot "handoff-state.ps1") init `
    -HandoffDir $handoffDir `
    -Role $Initiator `
    -ProjectDir $resolvedProjectDir `
    -MaxRounds $MaxRounds

Initialize-LocalGitRepository -HandoffDir $handoffDir
Add-GitignoreEntry -ResolvedProjectDir $resolvedProjectDir

& (Join-Path $PSScriptRoot "handoff-state.ps1") commit `
    -HandoffDir $handoffDir `
    -Role $Initiator `
    -Verdict "-"

Write-Output "Created handoff repository: $handoffDir"
