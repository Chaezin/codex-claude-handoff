Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$regenerate = Join-Path $repoRoot "scripts\regenerate-app-server-contract.ps1"
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("handoff-contract-test-" + [guid]::NewGuid().ToString("N"))
$schemaPayload = '{"const":"thread/start thread/resume turn/start turn/interrupt turn/started turn/completed item/started item/completed"}'

try {
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
    $fakeCodex = Join-Path $tempRoot "fake-codex.ps1"
    @'
param([Parameter(ValueFromRemainingArguments=$true)][string[]]$Rest)
if ($Rest[0] -eq "--version") {
    Write-Output "codex-cli test-version"
    exit 0
}
$outIndex = [Array]::IndexOf($Rest, "--out")
if ($outIndex -lt 0) { exit 2 }
$outDir = $Rest[$outIndex + 1]
New-Item -ItemType Directory -Path $outDir -Force | Out-Null
$env:HANDOFF_SCHEMA_PAYLOAD | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $outDir "schema.json")
'@ | Set-Content -Encoding UTF8 -LiteralPath $fakeCodex

    $contract = Join-Path $tempRoot "contract.json"
    $env:HANDOFF_SCHEMA_PAYLOAD = $schemaPayload
    & $regenerate -CodexCommand $fakeCodex -ContractPath $contract
    $generated = Get-Content -Raw -Encoding UTF8 -LiteralPath $contract | ConvertFrom-Json
    if ($generated.cli_version -ne "codex-cli test-version") {
        throw "Regeneration did not use the probed version."
    }

    $before = Get-FileHash -Algorithm SHA256 -LiteralPath $contract
    $env:HANDOFF_SCHEMA_PAYLOAD = '{"const":"thread/start"}'
    $failed = $false
    try {
        & $regenerate -CodexCommand $fakeCodex -ContractPath $contract
    } catch {
        $failed = $true
    }
    if (-not $failed) {
        throw "Incomplete protocol probe must fail."
    }
    $after = Get-FileHash -Algorithm SHA256 -LiteralPath $contract
    if ($before.Hash -ne $after.Hash) {
        throw "Failed regeneration must not modify the old contract."
    }
    Write-Output "Contract regeneration and atomic failure tests passed"
}
finally {
    Remove-Item Env:HANDOFF_SCHEMA_PAYLOAD -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tempRoot -Recurse -Force
}
