[CmdletBinding()]
param(
    [string]$CodexCommand = "codex",
    [string]$ContractPath = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not $ContractPath) {
    $ContractPath = Join-Path $repoRoot "kit\codex-app-server-protocol-contract.json"
}
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("handoff-contract-" + [guid]::NewGuid().ToString("N"))
$schemaDir = Join-Path $tempRoot "schema"
New-Item -ItemType Directory -Path $schemaDir -Force | Out-Null

try {
    $version = (& $CodexCommand --version).Trim()
    if ($LASTEXITCODE -ne 0 -or -not $version) {
        throw "Unable to read the Codex CLI version."
    }
    & $CodexCommand app-server generate-json-schema --experimental --out $schemaDir | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Protocol schema generation failed."
    }
    $schemaFiles = @(Get-ChildItem -LiteralPath $schemaDir -File -Recurse | Sort-Object FullName)
    if ($schemaFiles.Count -eq 0) {
        throw "Protocol probe produced no schema files."
    }
    $schemaText = ($schemaFiles | ForEach-Object { Get-Content -Raw -Encoding UTF8 -LiteralPath $_.FullName }) -join "`n"
    foreach ($name in @("thread/start", "thread/resume", "turn/start", "turn/interrupt", "turn/started", "turn/completed", "item/started", "item/completed")) {
        if (-not $schemaText.Contains($name)) {
            throw "Protocol probe is missing a required method or event."
        }
    }
    $hashInput = [System.Text.Encoding]::UTF8.GetBytes($schemaText)
    $hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($hashInput))
    $contract = [ordered]@{
        schema_version = 1
        cli_version = $version
        generated_schema_sha256 = $hash
        required_methods = @("thread/start", "thread/resume", "turn/start", "turn/interrupt")
        required_events = @("turn/started", "turn/completed", "item/started", "item/completed")
    }
    $tempContract = Join-Path $tempRoot "contract.json"
    $contract | ConvertTo-Json -Depth 5 | Set-Content -Encoding UTF8 -LiteralPath $tempContract
    Move-Item -LiteralPath $tempContract -Destination $ContractPath -Force
    Write-Output "Contract regenerated for $version"
}
finally {
    if (Test-Path -LiteralPath $tempRoot) {
        Remove-Item -LiteralPath $tempRoot -Recurse -Force
    }
}
