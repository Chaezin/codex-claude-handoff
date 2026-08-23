<#
.SYNOPSIS
Create (or reuse) a visible Codex Desktop task for a handoff and hand it an instruction.

.DESCRIPTION
Claude-first entry point. Steps:
  1. Reuse state.json.visible_codex_thread_id when its rollout file still exists.
  2. Otherwise create a new thread via create-codex-desktop-task.mjs
     (cwd = -CodexProjectDir, which decides Codex Desktop sidebar grouping).
  3. Record the thread id in state.json.
  4. Deep link codex://threads/<id> to bring it up in Codex Desktop.
  5. Paste the instruction and press the submit key (CTRL+ENTER for a
     multi-line draft, ENTER for a single-line one), but ONLY after verifying
     the foreground window belongs to the Codex Desktop package.
  6. Confirm the submit by counting user_message entries in the rollout file.

Safety: keystrokes go to whatever holds focus. Every send is gated on a
foreground check against the OpenAI.Codex process set; on mismatch the script
aborts without typing anything.

Note: -Instruction is placed on the clipboard, overwriting its previous content.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ProjectDir,
    [string]$CodexProjectDir = "",
    [string]$Instruction = "",
    [string]$Model = "",
    [int]$SettleSeconds = 15,
    [switch]$NoPaste,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$codexHome = if ($env:CODEX_HOME) {
    $env:CODEX_HOME
} else {
    Join-Path ([Environment]::GetFolderPath("UserProfile")) ".codex"
}

$handoffDir = Join-Path $ProjectDir ".handoff"
$statePath = Join-Path $handoffDir "state.json"
if (-not (Test-Path -LiteralPath $statePath)) {
    throw "state.json not found: $statePath (initialize the handoff first)"
}

if (-not $CodexProjectDir) { $CodexProjectDir = $ProjectDir }
if (-not (Test-Path -LiteralPath $CodexProjectDir)) {
    throw "CodexProjectDir does not exist: $CodexProjectDir"
}

if (-not $Instruction) {
    $Instruction = "`$handoff-visible-codex-loop 项目路径 $ProjectDir"
}

Add-Type @"
using System;
using System.Runtime.InteropServices;
public class HandoffFg {
  [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll")] static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  public static void TapAlt() {
    // Windows only lets a process call SetForegroundWindow when it is already
    // the foreground process, was started by it, or received the last input
    // event. A handoff started while Codex Desktop itself holds focus meets
    // none of those, and the call is refused outright — measured 2026-08-10:
    // SetForegroundWindow returned false and focus never moved.
    //
    // Tapping ALT makes this process the last input receiver, which satisfies
    // the rule. Same measurement: with the tap, the call returned true and the
    // target window came forward. The two focus re-checks before paste and
    // before submit still guard against typing into the wrong window.
    keybd_event(0x12, 0, 0, UIntPtr.Zero);
    System.Threading.Thread.Sleep(40);
    keybd_event(0x12, 0, 2, UIntPtr.Zero);
    System.Threading.Thread.Sleep(80);
  }
  public static void PressSubmit(bool withCtrl) {
    // VK_RETURN via keybd_event. SendKeys "{ENTER}" was observed 2026-07-27 to
    // land in the Codex composer without submitting; a real key down/up pair is
    // what the Electron composer reacts to.
    //
    // The Codex composer submits a multi-line draft on CTRL+ENTER only. A bare
    // ENTER inserts another newline and leaves the text sitting in the box —
    // observed 2026-07-27 on a 6-line instruction, which the script then
    // correctly reported as INSTRUCTION_PENDING_MANUAL_SEND.
    if (withCtrl) {
      keybd_event(0x11, 0x1D, 0, UIntPtr.Zero);
      System.Threading.Thread.Sleep(40);
    }
    keybd_event(0x0D, 0x1C, 0, UIntPtr.Zero);
    System.Threading.Thread.Sleep(60);
    keybd_event(0x0D, 0x1C, 2, UIntPtr.Zero);
    if (withCtrl) {
      System.Threading.Thread.Sleep(40);
      keybd_event(0x11, 0x1D, 2, UIntPtr.Zero);
    }
  }
}
"@

function Get-CodexProcessIds {
    # Codex Desktop ships inside the OpenAI.Codex MSIX package; its main process
    # is named ChatGPT.exe, so never match on the name "codex".
    @(Get-Process | Where-Object { $_.Path -like "*OpenAI.Codex*" } | ForEach-Object { $_.Id })
}

function Get-CodexForegroundWindow {
    param([int[]]$CodexPids)
    $h = [HandoffFg]::GetForegroundWindow()
    if ($h -eq [IntPtr]::Zero) { return $null }
    $wpid = 0
    [HandoffFg]::GetWindowThreadProcessId($h, [ref]$wpid) | Out-Null
    if ($CodexPids -contains $wpid) { return $h }
    return $null
}

function Get-RolloutFile {
    param([string]$Id)
    Get-ChildItem -Path (Join-Path $codexHome "sessions") -Recurse -Filter "*$Id*.jsonl" -ErrorAction SilentlyContinue |
        Select-Object -First 1
}

function Get-UserMessageCount {
    # Counting submitted user messages is the only proof that the composer was
    # actually flushed. Raw file growth is not: the seeding turn can still be
    # writing, which would report a submit that never happened.
    param([string]$Id)
    $f = Get-RolloutFile -Id $Id
    if (-not $f) { return 0 }
    @(Select-String -LiteralPath $f.FullName -Pattern '"type":"user_message"' -SimpleMatch -ErrorAction SilentlyContinue).Count
}

function Wait-ForNewUserMessage {
    param([string]$Id, [int]$BaselineCount, [int]$TimeoutSeconds = 15)
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 750
        if ((Get-UserMessageCount -Id $Id) -gt $BaselineCount) { return $true }
    }
    return $false
}

function Set-CodexForeground {
    $main = Get-Process | Where-Object { $_.Path -like "*OpenAI.Codex*" -and $_.MainWindowHandle -ne 0 } | Select-Object -First 1
    if (-not $main) { return $false }
    if ([HandoffFg]::IsIconic($main.MainWindowHandle)) { [HandoffFg]::ShowWindow($main.MainWindowHandle, 9) | Out-Null }
    [HandoffFg]::TapAlt()
    [HandoffFg]::SetForegroundWindow($main.MainWindowHandle) | Out-Null
    Start-Sleep -Milliseconds 600
    return [bool](Get-CodexForegroundWindow -CodexPids (Get-CodexProcessIds))
}

# ---------------------------------------------------------------- thread reuse
$state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
$existingThreadId = $null
if ($state.PSObject.Properties.Name -contains "visible_codex_thread_id") {
    $existingThreadId = $state.visible_codex_thread_id
}

$threadId = $null
if ($existingThreadId) {
    $rollout = Get-ChildItem -Path (Join-Path $codexHome "sessions") -Recurse -Filter "*$existingThreadId*.jsonl" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($rollout) {
        $threadId = $existingThreadId
        Write-Output "THREAD_REUSED $threadId"
    }
    else {
        Write-Output "THREAD_STALE $existingThreadId (rollout missing, creating a new task)"
    }
}

# ------------------------------------------------------------- thread creation
if (-not $threadId) {
    if ($DryRun) {
        Write-Output "DRYRUN would create a Codex Desktop task with cwd=$CodexProjectDir"
        return
    }
    $creator = Join-Path $PSScriptRoot "create-codex-desktop-task.mjs"
    $resolvedModel = if ($Model) { $Model } elseif ($env:CODEX_MODEL) { $env:CODEX_MODEL } else { "" }
    $out = & node $creator $CodexProjectDir "" $resolvedModel 2>&1
    $out | ForEach-Object { Write-Output $_ }
    $idLine = $out | Where-Object { $_ -match "^THREAD_ID " } | Select-Object -First 1
    if (-not $idLine) { throw "thread creation failed: no THREAD_ID in output" }
    $threadId = ($idLine -split " ", 2)[1].Trim()
    if ($out -match "SEED_ERROR") { throw "thread creation failed: $($out -join '; ')" }

    $state | Add-Member -NotePropertyName visible_codex_thread_id -NotePropertyValue $threadId -Force
    $state | Add-Member -NotePropertyName visible_codex_thread_cwd -NotePropertyValue $CodexProjectDir -Force
    $state | Add-Member -NotePropertyName visible_codex_thread_created_at -NotePropertyValue (Get-Date -Format "o") -Force
    $state | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $statePath -Encoding UTF8
    Write-Output "THREAD_RECORDED $threadId"
}

# ------------------------------------------------------------------- deep link
$codexPids = Get-CodexProcessIds
if (-not $codexPids) { throw "Codex Desktop is not running; start it and re-run." }

Start-Process "explorer.exe" -ArgumentList "codex://threads/$threadId"
Write-Output "DEEPLINK_SENT codex://threads/$threadId"

if ($NoPaste) {
    Write-Output "NOPASTE instruction not sent; paste it manually:"
    Write-Output $Instruction
    return
}

# --------------------------------------------------- focus settle, then verify
$main = Get-Process | Where-Object { $_.Path -like "*OpenAI.Codex*" -and $_.MainWindowHandle -ne 0 } | Select-Object -First 1
if ($main) {
    if ([HandoffFg]::IsIconic($main.MainWindowHandle)) { [HandoffFg]::ShowWindow($main.MainWindowHandle, 9) | Out-Null }
    [HandoffFg]::TapAlt()
    [HandoffFg]::SetForegroundWindow($main.MainWindowHandle) | Out-Null
}

$target = $null
$deadline = (Get-Date).AddSeconds($SettleSeconds)
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 500
    $hit = Get-CodexForegroundWindow -CodexPids (Get-CodexProcessIds)
    if ($hit) {
        Start-Sleep -Milliseconds 700
        $again = Get-CodexForegroundWindow -CodexPids (Get-CodexProcessIds)
        if ($again -and $again -eq $hit) { $target = $hit; break }
    }
}

if (-not $target) {
    $h = [HandoffFg]::GetForegroundWindow()
    $wpid = 0
    [HandoffFg]::GetWindowThreadProcessId($h, [ref]$wpid) | Out-Null
    $owner = (Get-Process -Id $wpid -ErrorAction SilentlyContinue).ProcessName
    throw "ABORT: foreground settled on '$owner' (pid $wpid), not Codex. Nothing was typed. Paste manually: $Instruction"
}

Write-Output "FOCUS_OK hwnd=$($target.ToInt64())"

if ($DryRun) {
    Write-Output "DRYRUN focus verified, no keystrokes sent"
    return
}

$baseline = Get-UserMessageCount -Id $threadId

Set-Clipboard -Value $Instruction
Start-Sleep -Milliseconds 400
if (-not (Get-CodexForegroundWindow -CodexPids (Get-CodexProcessIds))) { throw "ABORT: focus lost before paste." }

Add-Type -AssemblyName System.Windows.Forms
[System.Windows.Forms.SendKeys]::SendWait("^v")
Start-Sleep -Milliseconds 1500          # composer needs time to settle after paste
if (-not (Get-CodexForegroundWindow -CodexPids (Get-CodexProcessIds))) { throw "ABORT: focus lost after paste, ENTER not sent." }

Write-Output "PASTED"

# A multi-line draft needs CTRL+ENTER; a single-line one submits on ENTER. Try
# the matching key first, then the other one — the retry costs nothing and covers
# the case where the composer disagrees about what counts as multi-line.
$multiLine = $Instruction -match "`n"
$keyPlan = if ($multiLine) { @($true, $false) } else { @($false, $true) }

$sent = $false
for ($attempt = 1; $attempt -le $keyPlan.Count; $attempt++) {
    $withCtrl = $keyPlan[$attempt - 1]
    $keyName = if ($withCtrl) { "CTRL+ENTER" } else { "ENTER" }

    if (-not (Get-CodexForegroundWindow -CodexPids (Get-CodexProcessIds))) {
        Write-Output "REFOCUS attempt=$attempt (foreground left Codex)"
        if (-not (Set-CodexForeground)) {
            Write-Output "SUBMIT_SKIPPED attempt=$attempt focus not on Codex"
            break
        }
    }

    [HandoffFg]::PressSubmit($withCtrl)
    Write-Output "SUBMIT_SENT attempt=$attempt key=$keyName"
    if (Wait-ForNewUserMessage -Id $threadId -BaselineCount $baseline) {
        $sent = $true
        break
    }
    Write-Output "SUBMIT_UNCONFIRMED attempt=$attempt key=$keyName (no new user_message)"
    Start-Sleep -Milliseconds 1000
}

if ($sent) {
    Write-Output "INSTRUCTION_SENT"
}
else {
    Write-Output "INSTRUCTION_PENDING_MANUAL_SEND"
    Write-Output "The text is in the Codex composer but no turn started. Press Enter in Codex Desktop, or paste manually:"
    Write-Output $Instruction
}
