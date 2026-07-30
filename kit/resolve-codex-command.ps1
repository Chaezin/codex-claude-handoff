Set-StrictMode -Version Latest

function Resolve-CodexModel {
    param([string]$Model = "")

    if ($Model) {
        return $Model
    }
    if ($env:CODEX_MODEL) {
        return $env:CODEX_MODEL
    }
    return ""
}

function Resolve-CodexInvocation {
    param(
        [string]$CodexCli = "",
        [string]$CodexLauncher = ""
    )

    $resolvedCli = $CodexCli
    if (-not $resolvedCli) {
        $resolvedCli = $env:CODEX_CLI
    }
    if (-not $resolvedCli) {
        $command = Get-Command codex -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command) {
            $resolvedCli = $command.Source
        }
    }
    if (-not $resolvedCli) {
        throw "Codex CLI is unavailable; install it, pass -CodexCli, or set CODEX_CLI."
    }
    if ([System.IO.Path]::IsPathRooted($resolvedCli) -and
        -not (Test-Path -LiteralPath $resolvedCli -PathType Leaf)) {
        throw "The configured Codex CLI path is unavailable."
    }

    if ($CodexLauncher) {
        return [pscustomobject]@{
            Command = $CodexLauncher
            PrefixArgs = @($resolvedCli)
        }
    }

    if ([System.IO.Path]::GetExtension($resolvedCli) -eq ".js") {
        $node = Get-Command node -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $node) {
            throw "Node.js is required to run the configured Codex CLI JavaScript entrypoint."
        }
        return [pscustomobject]@{
            Command = $node.Source
            PrefixArgs = @($resolvedCli)
        }
    }

    return [pscustomobject]@{
        Command = $resolvedCli
        PrefixArgs = @()
    }
}

function Invoke-CodexExec {
    param(
        [Parameter(Mandatory = $true)]$Invocation,
        [Parameter(Mandatory = $true)][string[]]$Arguments
    )

    $allArguments = @($Invocation.PrefixArgs) + $Arguments
    & $Invocation.Command @allArguments
    if ($LASTEXITCODE -ne 0) {
        throw "Codex CLI exited with code $LASTEXITCODE."
    }
}

function Resolve-HandoffGuards {
    $codexHome = if ($env:CODEX_HOME) {
        $env:CODEX_HOME
    } else {
        Join-Path ([Environment]::GetFolderPath("UserProfile")) ".codex"
    }
    $guardNames = @(
        "agents-best-practices",
        "clean-code-guard",
        "test-guard",
        "docs-guard"
    )

    @($guardNames | ForEach-Object {
        $path = Join-Path $codexHome "skills\$_\SKILL.md"
        [pscustomobject]@{
            Name = $_
            Path = $path
            Loaded = (Test-Path -LiteralPath $path -PathType Leaf)
        }
    })
}

function Update-HandoffGuardState {
    param(
        [Parameter(Mandatory = $true)][string]$HandoffDir,
        [Parameter(Mandatory = $true)][object[]]$Guards
    )

    $statePath = Join-Path $HandoffDir "state.json"
    $state = Get-Content -Raw -Encoding UTF8 -LiteralPath $statePath | ConvertFrom-Json
    $loaded = @($Guards | Where-Object Loaded)
    $missing = @($Guards | Where-Object { -not $_.Loaded } | ForEach-Object Name)
    $status = if ($loaded.Count -eq $Guards.Count) {
        "loaded"
    } elseif ($loaded.Count -eq 0) {
        "not_loaded"
    } else {
        "partial"
    }
    $state | Add-Member -NotePropertyName guard_status -NotePropertyValue $status -Force
    $state | Add-Member -NotePropertyName missing_guards -NotePropertyValue $missing -Force
    $state | ConvertTo-Json -Depth 20 | Set-Content -Encoding UTF8 -LiteralPath $statePath
    return $status
}

function Format-HandoffGuardPrompt {
    param([Parameter(Mandatory = $true)][object[]]$Guards)

    $loaded = @($Guards | Where-Object Loaded)
    $missing = @($Guards | Where-Object { -not $_.Loaded })
    $lines = @("可选增强 guard 状态：")
    if ($loaded.Count -gt 0) {
        $lines += "请读取并应用已发现的 guard："
        $lines += @($loaded | ForEach-Object { "- $($_.Path)" })
    }
    if ($missing.Count -gt 0) {
        $lines += "以下 guard 未安装，不得声称已应用："
        $lines += @($missing | ForEach-Object { "- $($_.Name)" })
    }
    $lines += "在 review 中加入 `## Guard Status`，内容必须与 state.json 的 guard_status 和 missing_guards 一致。"
    return ($lines -join [Environment]::NewLine)
}
