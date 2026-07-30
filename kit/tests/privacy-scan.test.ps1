Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$scanner = Join-Path $repoRoot "scripts\privacy-scan.ps1"
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("handoff-privacy-" + [guid]::NewGuid().ToString("N"))
$safeRoot = Join-Path $tempRoot "safe"
$badRoot = Join-Path $tempRoot "bad"
New-Item -ItemType Directory -Path $safeRoot, $badRoot -Force | Out-Null

try {
    "public example" | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $safeRoot "README.md")
    & $scanner -Root $safeRoot | Out-Null

    $privatePath = "C:" + "\Users\" + "sample-person\secret.txt"
    $fakeToken = "gh" + "p_" + ("x" * 30)
    "$privatePath`n$fakeToken" | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $badRoot "fixture.txt")
    $failed = $false
    $output = @()
    try {
        $output = @(& $scanner -Root $badRoot 2>&1)
    } catch {
        $failed = $true
        $output += $_.Exception.Message
    }
    if (-not $failed) {
        throw "Private path and fake token fixture must fail."
    }
    if (($output -join "`n").Contains($privatePath) -or ($output -join "`n").Contains($fakeToken)) {
        throw "Scanner output must not echo matched private text."
    }

    $denylist = Join-Path $tempRoot "private-denylist.txt"
    $privateTerm = "private" + "-publisher-name"
    $privateTerm | Set-Content -Encoding UTF8 -LiteralPath $denylist
    $privateTerm | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $safeRoot "private.txt")
    $failed = $false
    $output = @()
    try {
        $output = @(& $scanner -Root $safeRoot -ReleaseMode -PrivateDenylist $denylist 2>&1)
    } catch {
        $failed = $true
        $output += $_.Exception.Message
    }
    if (-not $failed) {
        throw "Private denylist fixture must fail release mode."
    }
    if (($output -join "`n").Contains($privateTerm)) {
        throw "Private denylist terms must not be printed."
    }

    Write-Output "Privacy scanner negative tests passed"
}
finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force
}
