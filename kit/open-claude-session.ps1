[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectDir,

    [string]$HandoffDir,

    [string]$ClaudeCli = "claude",

    [string]$SessionName = "",

    [switch]$RemoteControl,

    [switch]$NoIde,

    [switch]$VisibleReviewMode,

    [switch]$UseTerminal,

    [switch]$ExistingSessionOnly,

    [string]$VSCodeWorkspaceDir = "",

    [ValidateSet("acceptEdits", "auto", "bypassPermissions", "default", "dontAsk", "plan")]
    [string]$ClaudePermissionMode = "plan",

    [switch]$DryRun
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

function Read-HandoffState {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    $statePath = Join-Path $ResolvedHandoffDir "state.json"
    if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) {
        throw "Missing state.json: $statePath"
    }

    return (Get-Content -Raw -Encoding UTF8 -LiteralPath $statePath | ConvertFrom-Json)
}

function Write-HandoffState {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)]$State
    )

    $statePath = Join-Path $ResolvedHandoffDir "state.json"
    $State | ConvertTo-Json -Depth 20 | Set-Content -Encoding UTF8 -LiteralPath $statePath
}

function Set-StateProperty {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][string]$Name,
        $Value
    )

    if ($State.PSObject.Properties.Name -contains $Name) {
        $State.$Name = $Value
        return
    }

    $State | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
}

function Get-StateString {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][string]$Name
    )

    if (-not ($State.PSObject.Properties.Name -contains $Name)) {
        return ""
    }

    return [string]$State.$Name
}

function Resolve-VisibleVSCodeWorkspace {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedProjectDir,
        [Parameter(Mandatory = $true)]$State,
        [string]$RequestedWorkspaceDir = ""
    )

    if ($RequestedWorkspaceDir) {
        return Resolve-FullPath -Path $RequestedWorkspaceDir
    }

    $storedWorkspace = Get-StateString -State $State -Name "visible_vscode_workspace_dir"
    if ($storedWorkspace) {
        return Resolve-FullPath -Path $storedWorkspace
    }

    return $ResolvedProjectDir
}

function Get-TaskTitleCandidate {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    $taskPath = Join-Path $ResolvedHandoffDir "task.md"
    if (-not (Test-Path -LiteralPath $taskPath -PathType Leaf)) {
        return ""
    }

    $lines = @(Get-Content -Encoding UTF8 -LiteralPath $taskPath)
    foreach ($line in $lines) {
        $cleanLine = ($line -replace '^\s{0,3}#{1,6}\s*', '')
        $cleanLine = ($cleanLine -replace '^\s*[-*+]\s*', '')
        $cleanLine = ($cleanLine -replace '^\s*\d+[.)]\s*', '')
        $cleanLine = ($cleanLine -replace '^\s*(Objective|Task|任务|目标|标题|项目)\s*[:：]\s*', '')
        $cleanLine = ($cleanLine -replace '[`*_#\[\]()]', '').Trim()
        if ($cleanLine.Length -ge 6) {
            return $cleanLine
        }
    }

    return ""
}

function Get-ShortSessionTitle {
    param([Parameter(Mandatory = $true)][string]$Text)

    $title = $Text -replace '[\r\n\t]+', ' '
    $title = $title -replace '[\\/:*?"<>|]+', ' '
    $title = $title -replace '\s{2,}', ' '
    $title = $title.Trim()
    if ($title.Length -gt 34) {
        return $title.Substring(0, 34).Trim()
    }

    return $title
}

function Get-OrCreateVisibleSessionName {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedProjectDir,
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)]$State,
        [string]$RequestedName
    )

    if ($RequestedName) {
        return $RequestedName
    }

    if (
        ($State.PSObject.Properties.Name -contains "visible_session_name") -and
        ([string]$State.visible_session_name)
    ) {
        return [string]$State.visible_session_name
    }

    $projectName = Split-Path -Leaf $ResolvedProjectDir
    if (-not $projectName) {
        $projectName = "project"
    }

    $taskTitle = Get-TaskTitleCandidate -ResolvedHandoffDir $ResolvedHandoffDir
    $baseName = if ($taskTitle) {
        Get-ShortSessionTitle -Text "审核 $projectName $taskTitle"
    } else {
        Get-ShortSessionTitle -Text "审核 $projectName handoff"
    }
    # Per-task uniqueness suffix: a brand-new handoff task must never resume a
    # previous task's visible Claude session. Within one task this name is
    # stored in state.json and returned verbatim by the reuse branch above, so
    # multi-round continuation still reuses the same session window.
    $sessionName = "$baseName #$(Get-Date -Format 'MMdd-HHmmss')"

    if ($State.PSObject.Properties.Name -contains "visible_session_name") {
        $State.visible_session_name = $sessionName
    } else {
        $State | Add-Member -NotePropertyName "visible_session_name" -NotePropertyValue $sessionName -Force
    }
    Write-HandoffState -ResolvedHandoffDir $ResolvedHandoffDir -State $State

    return $sessionName
}

function Get-PendingReviewPath {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)]$State
    )

    if (-not ($State.PSObject.Properties.Name -contains "pending_review_file")) {
        return ""
    }

    $pendingReviewFile = [string]$State.pending_review_file
    if (-not $pendingReviewFile) {
        return ""
    }

    if ([System.IO.Path]::IsPathRooted($pendingReviewFile)) {
        throw "pending_review_file must be a file name inside .handoff, not an absolute path: $pendingReviewFile"
    }

    $pendingReviewPath = [System.IO.Path]::GetFullPath((Join-Path $ResolvedHandoffDir $pendingReviewFile))
    $pendingReviewParent = [System.IO.Path]::GetFullPath((Split-Path -Parent $pendingReviewPath))
    if (-not $pendingReviewParent.Equals($ResolvedHandoffDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "pending_review_file must stay inside .handoff: $pendingReviewFile"
    }

    if (-not (Test-Path -LiteralPath $pendingReviewPath -PathType Leaf)) {
        return ""
    }

    return $pendingReviewPath
}

function New-VisibleContinuationInstructions {
    return @"
- 写完第一份 counterspec 后，立刻在这个已有可见 session 中启动 `$handoff-visible-cc-loop`，每 5 分钟检查一次 `.handoff`。
- `$handoff-visible-cc-loop` 负责读取 Codex 后续写入的 `pending_review_file` / `round-*-codex-review.md`，不要等待 PowerShell 再把提示词发进输入框。
- 写完 counterspec 后不要自己运行 continue-visible-handoff.ps1。
- 如果第一行是 `VERDICT: REVISE`，只报告 counterspec 的完整绝对路径，然后保持 `$handoff-visible-cc-loop` 运行。
- 如果第一行是 `VERDICT: APPROVED` 或 `VERDICT: BLOCKED`，不要运行续轮命令，只报告 counterspec 的完整绝对路径和停止原因。
"@
}

function New-CompanionPrompt {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedProjectDir,
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][bool]$MainReviewMode,
        [Parameter(Mandatory = $true)][string]$ContinuationInstructions,
        [string]$PendingReviewPath = ""
    )

    $protocolPath = Join-Path $ResolvedHandoffDir "PROTOCOL.md"
    $taskPath = Join-Path $ResolvedHandoffDir "task.md"
    $statePath = Join-Path $ResolvedHandoffDir "state.json"
    $reviewInstruction = if ($PendingReviewPath) {
        "读取这份已登记的 Codex review，并使用 `$codex-counterspec 审核它：`r`n$PendingReviewPath"
    } else {
        "state.json 的 pending_review_file 没有登记 Codex review，或登记文件不存在。请报告这个精确阻塞点，然后停止。"
    }
    if ($MainReviewMode) {
        return @"
你是本地 Codex-Claude handoff 的可见 Claude Code 主审核窗口。
如果这个会话已经存在，请继续使用当前会话上下文，不要另开新任务。

先读取这些文件：
- $protocolPath
- $taskPath
- $statePath

你在这个可见窗口中的任务：
- $reviewInstruction
- 使用中文回复，并用中文撰写 counterspec Markdown。
- 在断言事实前，必须核验真实项目文件，不要直接相信 Codex 的说法。
- counterspec Markdown 必须写入同一个 handoff 目录，不要写到 Desktop：
  $ResolvedHandoffDir
- 文件名优先使用 round-<N>-claude-counterspec.md 或 claude-counterspec-YYYYMMDD-HHMM.md。
$ContinuationInstructions
- 除非用户在最终批准后明确要求，否则不要修改项目文件。
- 不要 commit、push、安装包或修改全局配置。
- 保持这个可见窗口作为主审核界面；不要依赖后台 claude -p 做主审核。

当前 handoff 目录：
$ResolvedHandoffDir
"@
    }

    return @"
你是本地 Codex-Claude handoff 的可见 Claude Code 辅助窗口。

先读取这些文件：
- $protocolPath
- $taskPath
- $statePath

你在这个可见窗口中的任务：
- 使用中文回复。
- 帮用户检查 handoff 状态。
- 解释 Codex 和 Claude 的 round 文件。
- 除非用户在最终批准后明确要求，否则不要修改项目文件。
- 不要 commit、push、安装包或修改全局配置。
- 自动 handoff loop 由 $PSScriptRoot 中的 PowerShell 脚本驱动。

当前 handoff 目录：
$ResolvedHandoffDir
"@
}

function Write-ClaudeLauncher {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedProjectDir,
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$ResolvedClaude,
        [Parameter(Mandatory = $true)][string]$VisibleSessionName,
        [Parameter(Mandatory = $true)][string]$Prompt,
        [Parameter(Mandatory = $true)][bool]$ConnectIde,
        [Parameter(Mandatory = $true)][bool]$EnableRemoteControl,
        [Parameter(Mandatory = $true)][string]$ClaudePermissionMode
    )

    $launcherPath = Join-Path $ResolvedHandoffDir "open-claude-visible-session.ps1"
    $logPath = Join-Path $ResolvedHandoffDir "open-claude-visible-session.log"
    $quotedClaude = $ResolvedClaude.Replace("'", "''")
    $quotedProject = $ResolvedProjectDir.Replace("'", "''")
    $quotedName = $VisibleSessionName.Replace("'", "''")
    $quotedLogPath = $logPath.Replace("'", "''")

    $launcherLines = @(
        '$ErrorActionPreference = "Stop"',
        "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8",
        "`$logPath = '$quotedLogPath'",
        "('[' + (Get-Date -Format o) + '] starting visible Claude session') | Add-Content -Encoding UTF8 -LiteralPath `$logPath",
        "Set-Location -LiteralPath '$quotedProject'",
        "`$claudeArgs = @('--name', '$quotedName')"
    )

    if ($ConnectIde) {
        $launcherLines += "`$claudeArgs += '--ide'"
    }
    if ($EnableRemoteControl) {
        $launcherLines += "`$claudeArgs += @('--remote-control', '$quotedName')"
    }
    if ($ClaudePermissionMode) {
        $launcherLines += "`$claudeArgs += @('--permission-mode', '$ClaudePermissionMode')"
    }

    $launcherLines += @(
        "`$prompt = @'",
        $Prompt,
        "'@",
        '$claudeArgs += $prompt',
        "('[' + (Get-Date -Format o) + '] command: $quotedClaude ' + (`$claudeArgs -join ' ')) | Add-Content -Encoding UTF8 -LiteralPath `$logPath",
        "try { Start-Transcript -Path `$logPath -Append | Out-Null } catch { }",
        "try {",
        "    & '$quotedClaude' @claudeArgs",
        "    `$exitCode = if (`$LASTEXITCODE -ne `$null) { `$LASTEXITCODE } else { 0 }",
        "    ('[' + (Get-Date -Format o) + '] claude exited with code ' + `$exitCode) | Add-Content -Encoding UTF8 -LiteralPath `$logPath",
        "    Write-Host ('Claude exited with code ' + `$exitCode)",
        "} catch {",
        "    ('[' + (Get-Date -Format o) + '] launcher error: ' + `$_.Exception.Message) | Add-Content -Encoding UTF8 -LiteralPath `$logPath",
        "    Write-Host ('Launcher error: ' + `$_.Exception.Message) -ForegroundColor Red",
        "}",
        "try { Stop-Transcript | Out-Null } catch { }",
        "Write-Host ('Log: ' + `$logPath)",
        "Read-Host 'Press Enter to close this Claude handoff window'"
    )

    $launcherLines | Set-Content -Encoding UTF8 -LiteralPath $launcherPath
    return $launcherPath
}

function Quote-NativeArgument {
    param([Parameter(Mandatory = $true)][string]$Value)

    if ($Value -notmatch '[\s"]') {
        return $Value
    }

    return '"' + ($Value.Replace('"', '\"')) + '"'
}

function Resolve-VSCodeExecutable {
    param([string]$CommandSource = "")

    if (-not $CommandSource) {
        return ""
    }

    $resolvedCommand = [System.IO.Path]::GetFullPath($CommandSource)
    if ([System.IO.Path]::GetExtension($resolvedCommand).Equals(".cmd", [System.StringComparison]::OrdinalIgnoreCase)) {
        $binDir = Split-Path -Parent $resolvedCommand
        $installDir = Split-Path -Parent $binDir
        $codeExe = Join-Path $installDir "Code.exe"
        if (Test-Path -LiteralPath $codeExe -PathType Leaf) {
            return [System.IO.Path]::GetFullPath($codeExe)
        }
    }

    return $resolvedCommand
}

function Join-LoggedArguments {
    param([string[]]$Arguments)

    return (($Arguments | ForEach-Object { Quote-NativeArgument -Value $_ }) -join " ")
}

function Write-VSCodePromptFile {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$Prompt
    )

    $promptPath = Join-Path $ResolvedHandoffDir "claude-vscode-session-prompt.md"
    $Prompt | Set-Content -Encoding UTF8 -LiteralPath $promptPath
    return $promptPath
}

function Add-LaunchLog {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$Message
    )

    $logPath = Join-Path $ResolvedHandoffDir "open-claude-visible-session.log"
    ('[' + (Get-Date -Format o) + '] ' + $Message) | Add-Content -Encoding UTF8 -LiteralPath $logPath
}

function Set-PromptSubmitStatus {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$Status,
        [string]$ErrorMessage = ""
    )

    $state = Read-HandoffState -ResolvedHandoffDir $ResolvedHandoffDir
    Set-StateProperty -State $state -Name "visible_last_prompt_submit_status" -Value $Status
    if ($ErrorMessage) {
        Set-StateProperty -State $state -Name "visible_last_error" -Value $ErrorMessage
    }
    Write-HandoffState -ResolvedHandoffDir $ResolvedHandoffDir -State $state
}

function Start-VSCodeUri {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [string]$CodeSource = ""
    )

    Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "opening uri: $Uri"
    if ($CodeSource) {
        $codeArgs = @("--open-url", "--", $Uri)
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "opening uri via vscode executable: $CodeSource $(Join-LoggedArguments -Arguments $codeArgs)"
        Start-Process -FilePath $CodeSource -ArgumentList $codeArgs
        return
    }

    Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "opening uri via explorer fallback"
    Start-Process -FilePath "explorer.exe" -ArgumentList $Uri
}

function Get-ClaudePromptSubmitKeys {
    $settingsPath = Join-Path $env:APPDATA "Code\User\settings.json"
    if (-not (Test-Path -LiteralPath $settingsPath -PathType Leaf)) {
        return "{ENTER}"
    }

    try {
        $settings = Get-Content -Raw -Encoding UTF8 -LiteralPath $settingsPath | ConvertFrom-Json
        if (
            ($settings.PSObject.Properties.Name -contains "claudeCode.useCtrlEnterToSend") -and
            ([bool]$settings."claudeCode.useCtrlEnterToSend")
        ) {
            return "^{ENTER}"
        }
    } catch {
        return "{ENTER}"
    }

    return "{ENTER}"
}

function Add-VisibleInputNativeMethods {
    if ("VisibleHandoffNativeMethods" -as [type]) {
        return
    }

    Add-Type @"
using System;
using System.Runtime.InteropServices;

public static class VisibleHandoffNativeMethods {
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll")]
    public static extern void mouse_event(uint dwFlags, uint dx, uint dy, uint dwData, UIntPtr dwExtraInfo);

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool BringWindowToTop(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern IntPtr SetActiveWindow(IntPtr hWnd);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);

    [DllImport("kernel32.dll")]
    public static extern uint GetCurrentThreadId();

    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);

    // SendKeys "{ENTER}" was observed 2026-07-27 to leave the prompt sitting in
    // the Claude Code composer without submitting. A real key down/up pair via
    // keybd_event is what the Electron webview reacts to.
    public static void PressSubmit(bool withCtrl) {
        if (withCtrl) { keybd_event(0x11, 0x1D, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(40); }
        keybd_event(0x0D, 0x1C, 0, UIntPtr.Zero);
        System.Threading.Thread.Sleep(60);
        keybd_event(0x0D, 0x1C, 2, UIntPtr.Zero);
        if (withCtrl) { System.Threading.Thread.Sleep(40); keybd_event(0x11, 0x1D, 2, UIntPtr.Zero); }
    }

    // SetForegroundWindow alone can be rejected when another app owns the foreground.
    // Temporarily joining the foreground and target input queues permits an
    // explicit, process-checked VS Code activation without typing into whichever
    // application happened to be active.
    public static bool ForceForegroundWindow(IntPtr target) {
        IntPtr foreground = GetForegroundWindow();
        uint ignored;
        uint foregroundThread = GetWindowThreadProcessId(foreground, out ignored);
        uint targetThread = GetWindowThreadProcessId(target, out ignored);
        uint currentThread = GetCurrentThreadId();
        bool attachedForeground = false;
        bool attachedTarget = false;

        try {
            if (foregroundThread != 0 && foregroundThread != currentThread) {
                attachedForeground = AttachThreadInput(currentThread, foregroundThread, true);
            }
            if (targetThread != 0 && targetThread != currentThread && targetThread != foregroundThread) {
                attachedTarget = AttachThreadInput(currentThread, targetThread, true);
            }

            BringWindowToTop(target);
            SetActiveWindow(target);
            SetForegroundWindow(target);
            return GetForegroundWindow() == target;
        } finally {
            if (attachedTarget) {
                AttachThreadInput(currentThread, targetThread, false);
            }
            if (attachedForeground) {
                AttachThreadInput(currentThread, foregroundThread, false);
            }
        }
    }

    public const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
    public const uint MOUSEEVENTF_LEFTUP = 0x0004;

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }
}
"@
}

function Invoke-MouseClick {
    param(
        [Parameter(Mandatory = $true)][int]$X,
        [Parameter(Mandatory = $true)][int]$Y
    )

    Add-VisibleInputNativeMethods
    [System.Windows.Forms.Cursor]::Position = New-Object System.Drawing.Point($X, $Y)
    Start-Sleep -Milliseconds 120
    [VisibleHandoffNativeMethods]::mouse_event(
        [VisibleHandoffNativeMethods]::MOUSEEVENTF_LEFTDOWN,
        0,
        0,
        0,
        [UIntPtr]::Zero
    )
    Start-Sleep -Milliseconds 80
    [VisibleHandoffNativeMethods]::mouse_event(
        [VisibleHandoffNativeMethods]::MOUSEEVENTF_LEFTUP,
        0,
        0,
        0,
        [UIntPtr]::Zero
    )
}

function Focus-ClaudeVisibleInput {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    Add-VisibleInputNativeMethods
    $handle = [VisibleHandoffNativeMethods]::GetForegroundWindow()
    if ($handle -eq [IntPtr]::Zero) {
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "could not get foreground window for Claude input focus"
        return $false
    }

    $rect = New-Object VisibleHandoffNativeMethods+RECT
    if (-not [VisibleHandoffNativeMethods]::GetWindowRect($handle, [ref]$rect)) {
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "could not get foreground window rect for Claude input focus"
        return $false
    }

    $width = $rect.Right - $rect.Left
    $height = $rect.Bottom - $rect.Top
    if (($width -lt 400) -or ($height -lt 300)) {
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "foreground window too small for safe Claude input focus: ${width}x${height}"
        return $false
    }

    $inputX = [int]($rect.Left + ($width * 0.62))
    $inputY = [int]($rect.Bottom - [Math]::Min(95, [Math]::Max(60, [int]($height * 0.08))))
    Invoke-MouseClick -X $inputX -Y $inputY
    Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "clicked estimated Claude input area at $inputX,$inputY"
    Start-Sleep -Milliseconds 250
    return $true
}

function Test-ForegroundIsVSCode {
    Add-VisibleInputNativeMethods
    $h = [VisibleHandoffNativeMethods]::GetForegroundWindow()
    if ($h -eq [IntPtr]::Zero) { return $false }
    $wpid = 0
    [VisibleHandoffNativeMethods]::GetWindowThreadProcessId($h, [ref]$wpid) | Out-Null
    $proc = Get-Process -Id $wpid -ErrorAction SilentlyContinue
    if (-not $proc) { return $false }
    return ($proc.ProcessName -eq "Code") -or ($proc.ProcessName -eq "Code - Insiders")
}

function Get-ClaudeProjectTranscriptDir {
    param([Parameter(Mandatory = $true)][string]$WorkspaceDir)

    # Claude Code stores transcripts under ~/.claude/projects/<slug>, where the
    # slug is the workspace path with ':' and '\' replaced by '-'.
    # Claude Code stores project transcripts under a path-derived slug.
    $slug = $WorkspaceDir.TrimEnd('\').Replace(':', '-').Replace('\', '-')
    Join-Path (Join-Path $env:USERPROFILE ".claude\projects") $slug
}

function Test-ClaudeSubmitAccepted {
    <#
      A submitted prompt shows up in the session transcript; a prompt merely
      pasted into the composer does not. Matching on the unique visible session
      name avoids false positives from other Claude sessions writing to the same
      project directory at the same time.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$WorkspaceDir,
        [Parameter(Mandatory = $true)][string]$Marker,
        [int]$TimeoutSeconds = 25
    )

    if (-not $Marker) { return $false }
    $dir = Get-ClaudeProjectTranscriptDir -WorkspaceDir $WorkspaceDir
    if (-not (Test-Path -LiteralPath $dir)) { return $false }

    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $cutoff = (Get-Date).AddMinutes(-3)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 1000
        $candidates = Get-ChildItem -LiteralPath $dir -Filter "*.jsonl" -ErrorAction SilentlyContinue |
            Where-Object { $_.LastWriteTime -gt $cutoff }
        foreach ($file in $candidates) {
            if (Select-String -LiteralPath $file.FullName -SimpleMatch -Pattern $Marker -Quiet -ErrorAction SilentlyContinue) {
                return $true
            }
        }
    }
    return $false
}

function Invoke-ClaudeSubmitWithVerify {
    <#
      Presses the configured submit key with a real key event, then proves the
      turn actually started. Returns "submitted_verified", "dispatched_unverified"
      or "manual_required".
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [string]$WorkspaceDir = "",
        [string]$Marker = ""
    )

    Add-VisibleInputNativeMethods
    $withCtrl = (Get-ClaudePromptSubmitKeys) -eq "^{ENTER}"

    foreach ($attempt in 1..2) {
        if (-not (Test-ForegroundIsVSCode)) {
            Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "submit attempt $attempt skipped: foreground is not VS Code"
            return "manual_required"
        }

        [VisibleHandoffNativeMethods]::PressSubmit($withCtrl)
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "pressed Claude submit key (ctrl=$withCtrl) attempt $attempt"

        if (-not $WorkspaceDir -or -not $Marker) {
            return "dispatched_unverified"
        }
        if (Test-ClaudeSubmitAccepted -WorkspaceDir $WorkspaceDir -Marker $Marker) {
            Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "submit verified in Claude transcript on attempt $attempt"
            return "submitted_verified"
        }
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "submit unconfirmed on attempt $attempt; transcript did not record the prompt"
        Start-Sleep -Milliseconds 1200
    }

    return "manual_required"
}

function Invoke-ClaudePromptPasteAndSubmit {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][bool]$ClickInputFirst,
        [string]$WorkspaceDir = "",
        [string]$Marker = ""
    )

    if ($ClickInputFirst) {
        Focus-ClaudeVisibleInput -ResolvedHandoffDir $ResolvedHandoffDir | Out-Null
    }

    if (-not (Test-ForegroundIsVSCode)) {
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "paste skipped: foreground is not VS Code; nothing was typed"
        Set-PromptSubmitStatus `
            -ResolvedHandoffDir $ResolvedHandoffDir `
            -Status "manual_required" `
            -ErrorMessage "Foreground window was not VS Code; prompt was not pasted."
        return
    }

    [System.Windows.Forms.SendKeys]::SendWait("^a")
    Start-Sleep -Milliseconds 120
    [System.Windows.Forms.SendKeys]::SendWait("^v")
    Start-Sleep -Milliseconds 900

    $status = Invoke-ClaudeSubmitWithVerify `
        -ResolvedHandoffDir $ResolvedHandoffDir `
        -WorkspaceDir $WorkspaceDir `
        -Marker $Marker

    $message = switch ($status) {
        "submitted_verified" { "Prompt was pasted and the Claude transcript recorded the turn." }
        "dispatched_unverified" { "Submit key was dispatched but no verification marker was available." }
        default { "Prompt is in the Claude composer but no turn started; press Enter in VS Code." }
    }
    Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "paste-and-submit result: $status"
    Set-PromptSubmitStatus -ResolvedHandoffDir $ResolvedHandoffDir -Status $status -ErrorMessage $message
}

function Invoke-VisibleClaudePromptSubmit {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$VisibleSessionName,
        [string]$WorkspaceDir = ""
    )

    Start-Sleep -Milliseconds 1800
    Set-PromptSubmitStatus -ResolvedHandoffDir $ResolvedHandoffDir -Status "written"

    try {
        Add-Type -AssemblyName System.Windows.Forms
        Add-VisibleInputNativeMethods

        $shell = New-Object -ComObject WScript.Shell
        $activated = $false
        foreach ($title in @($VisibleSessionName, "Claude Code", "Visual Studio Code")) {
            if ($shell.AppActivate($title)) {
                Start-Sleep -Milliseconds 300
                if (Test-ForegroundIsVSCode) {
                    $activated = $true
                    Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "activated VS Code window by title: $title"
                    break
                }
                Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "title activation rejected because foreground was not VS Code: $title"
            }
        }

        # Title matching fails whenever the window caption differs from the
        # session name. Fall back to the VS Code process's own main window.
        if (-not $activated) {
            $code = Get-Process -Name "Code", "Code - Insiders" -ErrorAction SilentlyContinue |
                Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
            if ($code) {
                if ([VisibleHandoffNativeMethods]::IsIconic($code.MainWindowHandle)) {
                    [VisibleHandoffNativeMethods]::ShowWindow($code.MainWindowHandle, 9) | Out-Null
                }
                $pidActivated = $shell.AppActivate([int]$code.Id)
                Start-Sleep -Milliseconds 500
                $activated = Test-ForegroundIsVSCode
                Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "fallback activation by VS Code process id (accepted=$pidActivated): $activated"
                if (-not $activated) {
                    $forced = [VisibleHandoffNativeMethods]::ForceForegroundWindow($code.MainWindowHandle)
                    Start-Sleep -Milliseconds 500
                    $activated = Test-ForegroundIsVSCode
                    Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "thread-attached activation by VS Code process handle (accepted=$forced): $activated"
                }
            }
        }

        if (-not $activated) {
            Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "auto-submit skipped: could not activate VS Code/Claude Code window"
            Set-PromptSubmitStatus `
                -ResolvedHandoffDir $ResolvedHandoffDir `
                -Status "manual_required" `
                -ErrorMessage "Could not activate VS Code/Claude Code window for prompt submit"
            return
        }

        Start-Sleep -Milliseconds 600
        # The Claude URI already focuses the composer. Clicking a fixed
        # window-bottom coordinate here can hit VS Code's terminal panel when
        # that panel is open, moving focus away from the prompt before submit.
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "preserving URI-provided Claude composer focus before submit"

        $status = Invoke-ClaudeSubmitWithVerify `
            -ResolvedHandoffDir $ResolvedHandoffDir `
            -WorkspaceDir $WorkspaceDir `
            -Marker $VisibleSessionName

        $message = switch ($status) {
            "submitted_verified" { "Claude transcript recorded the submitted prompt." }
            "dispatched_unverified" { "Submit key was dispatched but no verification marker was available." }
            default { "Prompt is in the Claude composer but no turn started; press Enter in VS Code." }
        }
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "visible submit result: $status"
        Set-PromptSubmitStatus -ResolvedHandoffDir $ResolvedHandoffDir -Status $status -ErrorMessage $message
    } catch {
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "auto-submit failed: $($_.Exception.Message)"
        Set-PromptSubmitStatus `
            -ResolvedHandoffDir $ResolvedHandoffDir `
            -Status "failed" `
            -ErrorMessage $_.Exception.Message
    }
}

function Set-VisibleClipboardText {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$Text
    )

    try {
        Set-Clipboard -Value $Text
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "copied visible Claude prompt to clipboard"
        return $true
    } catch {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            [System.Windows.Forms.Clipboard]::SetText($Text)
            Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "copied visible Claude prompt to clipboard via Windows Forms"
            return $true
        } catch {
            Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "clipboard copy failed: $($_.Exception.Message)"
            return $false
        }
    }
}

function Get-ExistingClaudeActivationTitles {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedProjectDir,
        [Parameter(Mandatory = $true)][string]$VisibleSessionName
    )

    $titles = New-Object System.Collections.Generic.List[string]
    function Add-ActivationTitle {
        param([string]$Title)

        $candidate = ($Title -replace '\s{2,}', ' ').Trim()
        if (($candidate.Length -ge 4) -and (-not $titles.Contains($candidate))) {
            $titles.Add($candidate) | Out-Null
        }
    }

    Add-ActivationTitle -Title $VisibleSessionName
    Add-ActivationTitle -Title ($VisibleSessionName -replace '\s+Task$', '')
    Add-ActivationTitle -Title ($VisibleSessionName -replace '\s+Handoff\s+Task$', ' Handoff')
    Add-ActivationTitle -Title ($VisibleSessionName -replace '\s+Task$', ' 任务')

    if ($VisibleSessionName -match '^(审核\s+\S+\s+Handoff)') {
        Add-ActivationTitle -Title $Matches[1]
        Add-ActivationTitle -Title "$($Matches[1]) 任务"
    }

    $projectName = Split-Path -Leaf $ResolvedProjectDir
    if ($projectName) {
        Add-ActivationTitle -Title "审核 $projectName Handoff"
        Add-ActivationTitle -Title "审核 $projectName Handoff 任务"
        Add-ActivationTitle -Title "$projectName Handoff"
        Add-ActivationTitle -Title "审核 $projectName"
    }

    return @($titles)
}

function Find-ExistingClaudeWindowProcess {
    param([Parameter(Mandatory = $true)][string[]]$ActivationTitles)

    $codeProcesses = @(Get-Process -Name "Code" -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowTitle })
    foreach ($title in $ActivationTitles) {
        $matched = @($codeProcesses | Where-Object {
                $_.MainWindowTitle.IndexOf($title, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
            } | Select-Object -First 1)
        if ($matched.Count -gt 0) {
            return $matched[0]
        }
    }

    return $null
}

function Invoke-ExistingVisibleClaudePrompt {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedProjectDir,
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$VisibleSessionName,
        [Parameter(Mandatory = $true)][string]$Prompt,
        [string]$WorkspaceDir = ""
    )

    Set-PromptSubmitStatus -ResolvedHandoffDir $ResolvedHandoffDir -Status "written"
    $copied = Set-VisibleClipboardText -ResolvedHandoffDir $ResolvedHandoffDir -Text $Prompt

    try {
        Add-Type -AssemblyName System.Windows.Forms
        $shell = New-Object -ComObject WScript.Shell
        $activationTitles = @(Get-ExistingClaudeActivationTitles `
                -ResolvedProjectDir $ResolvedProjectDir `
                -VisibleSessionName $VisibleSessionName)
        $activatedBy = ""
        foreach ($title in $activationTitles) {
            if ($shell.AppActivate($title)) {
                $activatedBy = $title
                break
            }
        }

        if (-not $activatedBy) {
            $codeProcess = Find-ExistingClaudeWindowProcess -ActivationTitles $activationTitles
            if ($codeProcess) {
                if ($shell.AppActivate([int]$codeProcess.Id)) {
                    $activatedBy = "pid $($codeProcess.Id): $($codeProcess.MainWindowTitle)"
                }
            }
        }

        if (-not $activatedBy) {
            $message = "Could not activate existing Claude Code session. Tried titles: $($activationTitles -join ' | ')"
            Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "existing-session submit skipped: $message"
            Set-PromptSubmitStatus `
                -ResolvedHandoffDir $ResolvedHandoffDir `
                -Status "manual_required" `
                -ErrorMessage "$(if ($copied) { 'Prompt copied to clipboard. ' } else { '' })$message"
            return
        }

        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "activated existing Claude session by: $activatedBy"
        Start-Sleep -Milliseconds 500
        Invoke-ClaudePromptPasteAndSubmit `
            -ResolvedHandoffDir $ResolvedHandoffDir `
            -ClickInputFirst:$true `
            -WorkspaceDir $WorkspaceDir `
            -Marker $VisibleSessionName
    } catch {
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "existing-session submit failed: $($_.Exception.Message)"
        Set-PromptSubmitStatus `
            -ResolvedHandoffDir $ResolvedHandoffDir `
            -Status "failed" `
            -ErrorMessage $_.Exception.Message
    }
}

function Open-VSCodeClaudeSession {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedProjectDir,
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$ResolvedVSCodeWorkspaceDir,
        [Parameter(Mandatory = $true)][string]$VisibleSessionName,
        [Parameter(Mandatory = $true)][string]$PromptPath,
        [Parameter(Mandatory = $true)][bool]$OpenWorkspaceWindow,
        [switch]$ExistingSessionOnly,
        [string]$PendingReviewPath = ""
    )

    $codeCommand = Get-Command "code.cmd" -ErrorAction SilentlyContinue
    if (-not $codeCommand) {
        $codeCommand = Get-Command "code" -ErrorAction SilentlyContinue
    }
    $codeSource = if ($codeCommand) { Resolve-VSCodeExecutable -CommandSource $codeCommand.Source } else { "" }

    if ($codeSource -and $OpenWorkspaceWindow) {
        $codeArgs = @("--reuse-window", $ResolvedVSCodeWorkspaceDir)
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "opening vscode workspace: $codeSource $(Join-LoggedArguments -Arguments $codeArgs)"
        Start-Process -FilePath $codeSource -ArgumentList $codeArgs -WorkingDirectory $ResolvedVSCodeWorkspaceDir
        Start-Sleep -Milliseconds 2500
    } elseif ($codeSource) {
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "reusing existing vscode workspace window: $ResolvedVSCodeWorkspaceDir"
    } else {
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "code command not found; using vscode uri only"
    }

    $shortPrompt = @"
请使用 `$codex-counterspec 审核这次可见 Codex-Claude handoff。

会话名称目标：$VisibleSessionName
如果这个 Claude Code 会话已经存在，请继续在该会话里审核 state.json.pending_review_file 指向的新文件。
项目目录：$ResolvedProjectDir
Handoff 目录：$ResolvedHandoffDir
VS Code 工作区：$ResolvedVSCodeWorkspaceDir

请先读取并遵守这个文件：
$PromptPath

然后读取这些绝对路径 handoff 文件：
$(Join-Path $ResolvedHandoffDir "task.md")
$(Join-Path $ResolvedHandoffDir "state.json")

已登记的 Codex review：
$(if ($PendingReviewPath) { $PendingReviewPath } else { "state.json 的 pending_review_file 没有登记 Codex review，或登记文件不存在。请报告这个精确阻塞点，然后停止。" })

请使用中文回复。请用 `$codex-counterspec` 审核已登记的 Codex review，并把 counterspec Markdown 写回同一个 handoff 目录：
$ResolvedHandoffDir

写完 counterspec 后：
"- 立刻在这个已有可见 session 中启动 `$handoff-visible-cc-loop`，每 5 分钟检查一次 `.handoff`。
- 不要自己运行 continue-visible-handoff.ps1。
- 如果第一行是 VERDICT: REVISE，只报告 counterspec 路径，然后保持 `$handoff-visible-cc-loop` 运行。
- 如果第一行是 VERDICT: APPROVED 或 VERDICT: BLOCKED，只报告 counterspec 路径和停止原因。
"@

    $encodedPrompt = [System.Uri]::EscapeDataString($shortPrompt)
    $encodedSession = [System.Uri]::EscapeDataString($VisibleSessionName)
    if ($ExistingSessionOnly) {
        Add-LaunchLog -ResolvedHandoffDir $ResolvedHandoffDir -Message "existing-session-only mode: not opening claude-code/open URI"
        Invoke-ExistingVisibleClaudePrompt `
            -ResolvedProjectDir $ResolvedProjectDir `
            -ResolvedHandoffDir $ResolvedHandoffDir `
            -VisibleSessionName $VisibleSessionName `
            -Prompt $shortPrompt `
            -WorkspaceDir $ResolvedVSCodeWorkspaceDir
        return
    }

    Start-VSCodeUri -Uri "vscode://command/claude-vscode.sidebar.open" -ResolvedHandoffDir $ResolvedHandoffDir -CodeSource $codeSource
    Start-Sleep -Milliseconds 300
    Start-VSCodeUri -Uri "vscode://anthropic.claude-code/open?session=$encodedSession&prompt=$encodedPrompt" -ResolvedHandoffDir $ResolvedHandoffDir -CodeSource $codeSource
    Invoke-VisibleClaudePromptSubmit `
        -ResolvedHandoffDir $ResolvedHandoffDir `
        -VisibleSessionName $VisibleSessionName `
        -WorkspaceDir $ResolvedVSCodeWorkspaceDir
}

function Start-VisibleTerminal {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedProjectDir,
        [Parameter(Mandatory = $true)][string]$LauncherPath,
        [Parameter(Mandatory = $true)][string]$VisibleSessionName
    )

    $wt = Get-Command "wt.exe" -ErrorAction SilentlyContinue
    if ($wt) {
        $wtArgumentLine = @(
            "new-tab",
            "--title", (Quote-NativeArgument -Value $VisibleSessionName),
            "--startingDirectory", (Quote-NativeArgument -Value $ResolvedProjectDir),
            "pwsh",
            "-NoExit",
            "-ExecutionPolicy", "Bypass",
            "-File", (Quote-NativeArgument -Value $LauncherPath)
        ) -join " "

        Start-Process `
            -FilePath $wt.Source `
            -ArgumentList $wtArgumentLine `
            -WorkingDirectory $ResolvedProjectDir
        return
    }

    $pwshArgumentLine = @(
        "-NoExit",
        "-ExecutionPolicy", "Bypass",
        "-File", (Quote-NativeArgument -Value $LauncherPath)
    ) -join " "

    Start-Process `
        -FilePath "pwsh" `
        -ArgumentList $pwshArgumentLine `
        -WorkingDirectory $ResolvedProjectDir `
        -WindowStyle Normal
}

$resolvedProjectDir = Resolve-FullPath -Path $ProjectDir
$resolvedHandoffDir = if ($HandoffDir) {
    Resolve-FullPath -Path $HandoffDir
} else {
    Join-Path $resolvedProjectDir ".handoff"
}

if (-not (Test-Path -LiteralPath $resolvedHandoffDir)) {
    throw "Missing handoff directory: $resolvedHandoffDir"
}

$resolvedClaude = (Get-Command $ClaudeCli -ErrorAction Stop).Source
$handoffState = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
$resolvedVSCodeWorkspaceDir = Resolve-VisibleVSCodeWorkspace `
    -ResolvedProjectDir $resolvedProjectDir `
    -State $handoffState `
    -RequestedWorkspaceDir $VSCodeWorkspaceDir
Set-StateProperty -State $handoffState -Name "visible_vscode_workspace_dir" -Value $resolvedVSCodeWorkspaceDir
$openWorkspaceWindow = -not ([bool](Get-StateString -State $handoffState -Name "visible_vscode_workspace_opened"))
Write-HandoffState -ResolvedHandoffDir $resolvedHandoffDir -State $handoffState
$visibleSessionName = Get-OrCreateVisibleSessionName `
    -ResolvedProjectDir $resolvedProjectDir `
    -ResolvedHandoffDir $resolvedHandoffDir `
    -State $handoffState `
    -RequestedName $SessionName
$pendingReviewPath = Get-PendingReviewPath -ResolvedHandoffDir $resolvedHandoffDir -State $handoffState
$continuationInstructions = New-VisibleContinuationInstructions
$prompt = New-CompanionPrompt `
    -ResolvedProjectDir $resolvedProjectDir `
    -ResolvedHandoffDir $resolvedHandoffDir `
    -MainReviewMode:$VisibleReviewMode `
    -ContinuationInstructions $continuationInstructions `
    -PendingReviewPath $pendingReviewPath

$launcherPath = Write-ClaudeLauncher `
    -ResolvedProjectDir $resolvedProjectDir `
    -ResolvedHandoffDir $resolvedHandoffDir `
    -ResolvedClaude $resolvedClaude `
    -VisibleSessionName $visibleSessionName `
    -Prompt $prompt `
    -ConnectIde:(-not $NoIde) `
    -EnableRemoteControl:$RemoteControl `
    -ClaudePermissionMode $ClaudePermissionMode

$vscodePromptPath = Write-VSCodePromptFile `
    -ResolvedHandoffDir $resolvedHandoffDir `
    -Prompt $prompt

if ($DryRun) {
    Write-Output $launcherPath
    return
}

if ($VisibleReviewMode -and -not $UseTerminal -and $ClaudePermissionMode -ne "plan") {
    throw "ClaudePermissionMode '$ClaudePermissionMode' cannot be applied through the VS Code Claude URI. Re-run with -UseTerminal to launch Claude CLI with this permission mode."
}

if ($VisibleReviewMode -and -not $UseTerminal) {
    Open-VSCodeClaudeSession `
        -ResolvedProjectDir $resolvedProjectDir `
        -ResolvedHandoffDir $resolvedHandoffDir `
        -ResolvedVSCodeWorkspaceDir $resolvedVSCodeWorkspaceDir `
        -VisibleSessionName $visibleSessionName `
        -PromptPath $vscodePromptPath `
        -OpenWorkspaceWindow:$openWorkspaceWindow `
        -ExistingSessionOnly:$ExistingSessionOnly `
        -PendingReviewPath $pendingReviewPath
    $handoffState = Read-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
    Set-StateProperty -State $handoffState -Name "visible_vscode_workspace_opened" -Value $true
    Write-HandoffState -ResolvedHandoffDir $resolvedHandoffDir -State $handoffState
} else {
    Start-VisibleTerminal `
        -ResolvedProjectDir $resolvedProjectDir `
        -LauncherPath $launcherPath `
        -VisibleSessionName $visibleSessionName
}

if ($VisibleReviewMode -and -not $UseTerminal) {
    Write-Output "Started VS Code Claude Code session '$visibleSessionName' for project $resolvedProjectDir in workspace $resolvedVSCodeWorkspaceDir"
} else {
    Write-Output "Started visible Claude Code session '$visibleSessionName' for $resolvedProjectDir"
}
