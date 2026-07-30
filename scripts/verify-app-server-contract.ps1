[CmdletBinding()]
param([string]$NodeCommand = "node")

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$launcher = Join-Path (Split-Path -Parent $PSScriptRoot) "kit\codex-app-server-launcher.mjs"
$launcherUri = ([Uri]$launcher).AbsoluteUri
$launcherUriJson = ConvertTo-Json $launcherUri -Compress
$code = "const m = await import($launcherUriJson); m.verifyCodexCli(); m.verifyProtocolContract(); console.log('App-server contract verified');"
& $NodeCommand --input-type=module -e $code
if ($LASTEXITCODE -ne 0) {
    exit $LASTEXITCODE
}
