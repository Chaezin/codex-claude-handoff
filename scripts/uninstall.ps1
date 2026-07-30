[CmdletBinding()]
param(
    [string]$CodexHome = "",
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if (-not $Force) {
    throw "Uninstall is destructive. Re-run with -Force after reviewing the install manifest."
}
if (-not $CodexHome) {
    $CodexHome = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path ([Environment]::GetFolderPath("UserProfile")) ".codex" }
}
$manifestPath = Join-Path $CodexHome "handoff-kit-install.json"
if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) {
    throw "Install manifest not found."
}

$manifest = @(Get-Content -Raw -Encoding UTF8 -LiteralPath $manifestPath | ConvertFrom-Json)
foreach ($item in $manifest) {
    if (Test-Path -LiteralPath $item.target) {
        $removed = $false
        for ($attempt = 1; $attempt -le 10; $attempt++) {
            try {
                Remove-Item -LiteralPath $item.target -Recurse -Force
                $removed = $true
                break
            } catch {
                if ($attempt -eq 10) { throw }
                Start-Sleep -Milliseconds 250
            }
        }
        if (-not $removed) {
            throw "Unable to remove an installed target."
        }
    }
    if ($item.backup -and (Test-Path -LiteralPath $item.backup)) {
        Move-Item -LiteralPath $item.backup -Destination $item.target
    }
}
Remove-Item -LiteralPath $manifestPath -Force
Write-Output "Uninstalled and restored recorded backups."
