[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Root,
    [string]$AllowlistPath = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$resolvedRoot = [System.IO.Path]::GetFullPath($Root)
if (-not $AllowlistPath) {
    $AllowlistPath = Join-Path $resolvedRoot "release-allowlist.txt"
}

$allowed = @(
    Get-Content -Encoding UTF8 -LiteralPath $AllowlistPath |
        ForEach-Object { $_.Trim().Replace("\", "/") } |
        Where-Object { $_ -and -not $_.StartsWith("#") } |
        Sort-Object -Unique
)
$actual = @(
    Get-ChildItem -LiteralPath $resolvedRoot -File -Recurse -Force |
        Where-Object { $_.FullName -notmatch "[\\/]\.git[\\/]" } |
        ForEach-Object {
            [System.IO.Path]::GetRelativePath($resolvedRoot, $_.FullName).Replace("\", "/")
        } |
        Sort-Object -Unique
)

$missing = @($allowed | Where-Object { $_ -notin $actual })
$unexpected = @($actual | Where-Object { $_ -notin $allowed })

if ($missing.Count -gt 0) {
    Write-Output "MISSING"
    $missing | ForEach-Object { Write-Output "  $_" }
}
if ($unexpected.Count -gt 0) {
    Write-Output "UNEXPECTED"
    $unexpected | ForEach-Object { Write-Output "  $_" }
}
if ($missing.Count -gt 0 -or $unexpected.Count -gt 0) {
    exit 1
}

Write-Output "Allowlist matches exactly: $($actual.Count) files"
