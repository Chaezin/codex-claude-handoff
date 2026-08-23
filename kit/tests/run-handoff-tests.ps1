[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$kitRoot = Split-Path -Parent $PSScriptRoot
$initScript = Join-Path $kitRoot "init-handoff.ps1"
$stateScript = Join-Path $kitRoot "handoff-state.ps1"
$writeArtifactScript = Join-Path $kitRoot "write-handoff-artifact.ps1"
$syncArchiveScript = Join-Path $kitRoot "sync-handoff-archive.ps1"
function Assert-True {
    param(
        [Parameter(Mandatory = $true)][bool]$Condition,
        [Parameter(Mandatory = $true)][string]$Message
    )

    if (-not $Condition) {
        throw "Assertion failed: $Message"
    }
}

function Assert-Equal {
    param(
        $Actual,
        $Expected,
        [Parameter(Mandatory = $true)][string]$Message
    )

    if ($Actual -ne $Expected) {
        throw "Assertion failed: $Message. Expected '$Expected', got '$Actual'"
    }
}

function Read-State {
    param([Parameter(Mandatory = $true)][string]$HandoffDir)

    return (Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $HandoffDir "state.json") | ConvertFrom-Json)
}

function Write-State {
    param(
        [Parameter(Mandatory = $true)][string]$HandoffDir,
        [Parameter(Mandatory = $true)]$State
    )

    $State | ConvertTo-Json -Depth 20 | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $HandoffDir "state.json")
}

function New-FakeCodexCli {
    param([Parameter(Mandatory = $true)][string]$ProjectDir)

    $scriptPath = Join-Path $ProjectDir "fake-codex.js"
    @'
const fs = require("fs");
const outputIndex = process.argv.indexOf("-o");
if (outputIndex === -1 || !process.argv[outputIndex + 1]) {
  console.error("missing -o");
  process.exit(2);
}
fs.writeFileSync(process.argv[outputIndex + 1], "Automated Codex body\n", "utf8");
'@ | Set-Content -Encoding UTF8 -LiteralPath $scriptPath
    return $scriptPath
}

function New-FakeClaudeCli {
    param([Parameter(Mandatory = $true)][string]$ProjectDir)

    $scriptPath = Join-Path $ProjectDir "fake-claude.ps1"
    @'
Write-Output "VERDICT: APPROVED"
Write-Output "ROLE: claude"
Write-Output ""
Write-Output "Automated Claude approval."
'@ | Set-Content -Encoding UTF8 -LiteralPath $scriptPath
    return $scriptPath
}

function New-FakeApprovingCodexCli {
    param([Parameter(Mandatory = $true)][string]$ProjectDir)

    $scriptPath = Join-Path $ProjectDir "fake-approving-codex.js"
    @'
const fs = require("fs");
const outputIndex = process.argv.indexOf("-o");
if (outputIndex === -1 || !process.argv[outputIndex + 1]) {
  console.error("missing -o");
  process.exit(2);
}
fs.writeFileSync(process.argv[outputIndex + 1], "VERDICT: APPROVED\nROLE: codex\n\nApproved by fake Codex.\n", "utf8");
'@ | Set-Content -Encoding UTF8 -LiteralPath $scriptPath
    return $scriptPath
}

function New-TestProject {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ("handoff-kit-test-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    & git -C $root init | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "git init failed for test project"
    }
    return $root
}

function New-TestProjectWithSpace {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ("handoff kit test " + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    & git -C $root init | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "git init failed for test project"
    }
    return $root
}

function Remove-TestProject {
    param([Parameter(Mandatory = $true)][string]$ProjectDir)

    $resolvedProjectDir = [System.IO.Path]::GetFullPath($ProjectDir)
    $resolvedTempDir = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
    if (-not $resolvedProjectDir.StartsWith($resolvedTempDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to delete path outside temp: $resolvedProjectDir"
    }

    if (Test-Path -LiteralPath $resolvedProjectDir) {
        foreach ($attempt in 1..5) {
            try {
                Remove-Item -Recurse -Force -LiteralPath $resolvedProjectDir
                return
            } catch {
                if ($attempt -eq 5) {
                    Write-Warning "Could not remove temp test project: $resolvedProjectDir"
                    return
                }
                Start-Sleep -Milliseconds 250
            }
        }
    }
}

function Test-InitIsIdempotentAndLocal {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex
        if ($LASTEXITCODE -ne 0) {
            throw "init-handoff failed"
        }

        $handoffDir = Join-Path $project ".handoff"
        Assert-True (Test-Path -LiteralPath $handoffDir) "handoff directory exists"
        Assert-True (Test-Path -LiteralPath (Join-Path $handoffDir ".git")) "handoff is a git repository"
        Assert-True (Test-Path -LiteralPath (Join-Path $handoffDir ".gitattributes")) "handoff pins text line endings"

        $state = Read-State -HandoffDir $handoffDir
        Assert-Equal $state.round 1 "initial round"
        Assert-Equal $state.turn "codex" "initial turn"
        Assert-Equal $state.status "active" "initial status"
        Assert-Equal $state.max_rounds 7 "max rounds"
        Assert-True ($state.PSObject.Properties.Name -contains "pending_review_file") "initial state has pending review field"
        Assert-Equal $state.pending_review_file $null "initial pending review is empty"
        Assert-True ($state.PSObject.Properties.Name -contains "visible_session_name") "initial state has visible session field"
        Assert-Equal $state.visible_round 1 "initial visible round"
        Assert-True ($state.PSObject.Properties.Name -contains "visible_final_review_file") "initial state has visible final review field"
        Assert-True ($state.PSObject.Properties.Name -contains "visible_stop_reason") "initial state has visible stop reason field"
        Assert-True ($state.PSObject.Properties.Name -contains "visible_last_runner_event") "initial state has visible runner event field"
        Assert-True ($state.PSObject.Properties.Name -contains "visible_last_prompt_submit_status") "initial state has prompt submit status field"

        $gitignorePath = Join-Path $project ".gitignore"
        Assert-True (-not (Test-Path -LiteralPath $gitignorePath)) "init does not update .gitignore by default"

        $log = @(& git -C $handoffDir log --oneline)
        Assert-True ($log.Count -ge 1) "handoff repository has an initial commit"

        & $initScript -ProjectDir $project -Initiator codex
        if ($LASTEXITCODE -ne 0) {
            throw "idempotent init failed"
        }
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-SetPendingReviewFile {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        $reviewPath = Join-Path $handoffDir "project-docs-codex-review.md"
        "# Review" | Set-Content -Encoding UTF8 -LiteralPath $reviewPath

        & $stateScript set-review -HandoffDir $handoffDir -BodyPath $reviewPath | Out-Null
        $state = Read-State -HandoffDir $handoffDir
        Assert-Equal $state.pending_review_file "project-docs-codex-review.md" "absolute review path is registered as leaf name"
        Assert-Equal $state.visible_last_codex_review_file "project-docs-codex-review.md" "set-review records latest visible Codex review"
        $codexHistory = @($state.history | Where-Object { ($_.round -eq 1) -and ($_.turn -eq "codex") })[0]
        Assert-Equal $codexHistory.file "project-docs-codex-review.md" "set-review replaces initial placeholder history file"

        $state.PSObject.Properties.Remove("pending_review_file")
        Write-State -HandoffDir $handoffDir -State $state
        & $stateScript set-review -HandoffDir $handoffDir -BodyPath "project-docs-codex-review.md" | Out-Null
        $state = Read-State -HandoffDir $handoffDir
        Assert-Equal $state.pending_review_file "project-docs-codex-review.md" "old state without pending field is upgraded"
        Assert-Equal $state.visible_last_codex_review_file "project-docs-codex-review.md" "upgraded state keeps latest visible Codex review"

        $outsideReviewPath = Join-Path $project "outside-codex-review.md"
        "# Outside" | Set-Content -Encoding UTF8 -LiteralPath $outsideReviewPath
        $failed = $false
        try {
            & $stateScript set-review -HandoffDir $handoffDir -BodyPath $outsideReviewPath | Out-Null
        } catch {
            $failed = $true
        }
        Assert-True $failed "review outside .handoff is rejected"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-WriteHandoffArtifactRestrictsOutput {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        $content = [string]::Join("`n", @(
            "# Handoff Task",
            "",
            "Source evidence:",
            "- D:\example-project\records\sample-plan.md"
        ))

        $writtenPath = & $writeArtifactScript -ProjectDir $project -ArtifactPath "task.md" -Content $content
        Assert-Equal $writtenPath (Join-Path $handoffDir "task.md") "artifact writer returns direct handoff path"
        $writtenText = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "task.md")
        Assert-Equal $writtenText $content "artifact writer preserves protected path references as content"

        $base64 = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($content))
        & $writeArtifactScript -ProjectDir $project -ArtifactPath "round-1-codex-review.md" -ContentBase64 $base64 | Out-Null
        Assert-Equal (Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-1-codex-review.md")) $content "artifact writer supports base64 content"

        $failedOutside = $false
        try {
            & $writeArtifactScript -ProjectDir $project -ArtifactPath "..\outside.md" -Content "outside" | Out-Null
        } catch {
            $failedOutside = $true
        }
        Assert-True $failedOutside "artifact writer rejects paths outside .handoff"

        $failedHidden = $false
        try {
            & $writeArtifactScript -ProjectDir $project -ArtifactPath ".gitignore" -Content "hidden" | Out-Null
        } catch {
            $failedHidden = $true
        }
        Assert-True $failedHidden "artifact writer rejects hidden files"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-HandoffArchiveDoesNotCleanActiveState {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"

        & $syncArchiveScript `
            -ProjectDir $project `
            -ReviewName "Active Plan" | Out-Null

        $archiveDir = Join-Path $project "handoff-reviews\Active-Plan"
        Assert-True (Test-Path -LiteralPath $handoffDir -PathType Container) "active sync does not clean .handoff"
        Assert-True (Test-Path -LiteralPath (Join-Path $archiveDir "task.md") -PathType Leaf) "active sync archives task"
        Assert-True (Test-Path -LiteralPath (Join-Path $archiveDir "state.latest.json") -PathType Leaf) "active sync archives latest state"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-HandoffArchiveCleansTerminalState {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        $codexReview = Join-Path $handoffDir "round-1-codex-review.md"
        $claudeReview = Join-Path $handoffDir "round-1-claude-counterspec.md"
        $launchLog = Join-Path $handoffDir "open-claude-visible-session.log"
        @("VERDICT: APPROVED", "ROLE: codex", "", "Approved plan.") | Set-Content -Encoding UTF8 -LiteralPath $codexReview
        @("VERDICT: APPROVED", "ROLE: claude", "", "Approved by Claude.") | Set-Content -Encoding UTF8 -LiteralPath $claudeReview
        "submit evidence" | Set-Content -Encoding UTF8 -LiteralPath $launchLog

        $state = Read-State -HandoffDir $handoffDir
        $state.status = "approved"
        $state.pending_review_file = $null
        $state.visible_last_codex_review_file = "round-1-codex-review.md"
        $state.visible_last_claude_counterspec_file = "round-1-claude-counterspec.md"
        $state.visible_final_review_file = "round-1-claude-counterspec.md"
        Write-State -HandoffDir $handoffDir -State $state

        & $syncArchiveScript `
            -ProjectDir $project `
            -ReviewName "Final Plan: Test" | Out-Null

        $archiveDir = Join-Path $project "handoff-reviews\Final-Plan-Test"
        Assert-True (-not (Test-Path -LiteralPath $handoffDir)) "terminal sync cleans .handoff"
        Assert-True (Test-Path -LiteralPath (Join-Path $archiveDir "round-1-codex-review.md") -PathType Leaf) "terminal sync archives Codex review"
        Assert-True (Test-Path -LiteralPath (Join-Path $archiveDir "round-1-claude-counterspec.md") -PathType Leaf) "terminal sync archives Claude counterspec"
        Assert-True (Test-Path -LiteralPath (Join-Path $archiveDir "open-claude-visible-session.log") -PathType Leaf) "terminal sync archives Claude launch diagnostics"
        Assert-True (Test-Path -LiteralPath (Join-Path $archiveDir "state.final.json") -PathType Leaf) "terminal sync archives final state"
        Assert-True (Test-Path -LiteralPath (Join-Path $archiveDir "final-summary.md") -PathType Leaf) "terminal sync writes final summary"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-HandoffArchiveKeepsOneStableUniqueFolderPerRun {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        & $syncArchiveScript -ProjectDir $project -ReviewName "Repeated Plan" | Out-Null
        $firstState = Read-State -HandoffDir (Join-Path $project ".handoff")
        $firstArchive = [string]$firstState.review_archive_dir

        @("VERDICT: -", "ROLE: codex", "", "Round one.") |
            Set-Content -Encoding UTF8 -LiteralPath (Join-Path $project ".handoff\round-1-codex-review.md")
        & $syncArchiveScript -ProjectDir $project -ReviewName "Wrong Later Name" | Out-Null
        $secondState = Read-State -HandoffDir (Join-Path $project ".handoff")
        Assert-Equal ([string]$secondState.review_archive_dir) $firstArchive "one run keeps one archive folder"
        Assert-True (Test-Path -LiteralPath (Join-Path $firstArchive "round-1-codex-review.md") -PathType Leaf) "round files stay in the run archive"

        Remove-Item -Recurse -Force -LiteralPath (Join-Path $project ".handoff")
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        & $syncArchiveScript -ProjectDir $project -ReviewName "Repeated Plan" | Out-Null
        $newState = Read-State -HandoffDir (Join-Path $project ".handoff")
        Assert-True (([string]$newState.review_archive_dir) -ne $firstArchive) "a later run with the same name gets an independent folder"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-WrapAndAdvanceRound {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"

        "Codex body" | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-1-codex.md.body")
        & $stateScript wrap -HandoffDir $handoffDir -Role codex | Out-Null

        $codexRound = Join-Path $handoffDir "round-1-codex.md"
        $codexHeader = @(Get-Content -Encoding UTF8 -LiteralPath $codexRound -TotalCount 2)
        Assert-Equal $codexHeader[0] "VERDICT: -" "wrap adds default verdict"
        Assert-Equal $codexHeader[1] "ROLE: codex" "wrap adds role"

        & $stateScript advance -HandoffDir $handoffDir -Role codex | Out-Null
        & $stateScript commit -HandoffDir $handoffDir -Role codex | Out-Null
        $state = Read-State -HandoffDir $handoffDir
        Assert-Equal $state.round 1 "execution verdict keeps same round"
        Assert-Equal $state.turn "claude" "execution verdict switches reviewer"

        @("VERDICT: REVISE", "ROLE: claude", "", "Needs another pass.") |
            Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-1-claude.md")
        & $stateScript advance -HandoffDir $handoffDir -Role claude | Out-Null
        & $stateScript commit -HandoffDir $handoffDir -Role claude | Out-Null
        $state = Read-State -HandoffDir $handoffDir
        Assert-Equal $state.round 2 "revise increments round"
        Assert-Equal $state.turn "codex" "revise switches turn"
        Assert-Equal $state.status "active" "revise keeps active under cap"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-ApprovedCappedHaltedAndBadHeader {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"

        @("VERDICT: APPROVED", "ROLE: codex", "", "Done.") |
            Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-1-codex.md")
        & $stateScript advance -HandoffDir $handoffDir -Role codex | Out-Null
        $state = Read-State -HandoffDir $handoffDir
        Assert-Equal $state.status "approved" "approved stops loop"

        $state.status = "active"
        $state.round = 8
        $state.max_rounds = 7
        $state.turn = "codex"
        Write-State -HandoffDir $handoffDir -State $state
        & $stateScript advance -HandoffDir $handoffDir -Role codex | Out-Null
        $state = Read-State -HandoffDir $handoffDir
        Assert-Equal $state.status "capped" "round greater than max caps loop"

        $state.status = "halted"
        Write-State -HandoffDir $handoffDir -State $state
        & $stateScript advance -HandoffDir $handoffDir -Role codex | Out-Null
        $state = Read-State -HandoffDir $handoffDir
        Assert-Equal $state.status "halted" "halted stays halted"
    } finally {
        Remove-TestProject -ProjectDir $project
    }

    $badProject = New-TestProject
    try {
        & $initScript -ProjectDir $badProject -Initiator codex | Out-Null
        $badHandoffDir = Join-Path $badProject ".handoff"
        "Missing verdict" | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $badHandoffDir "round-1-codex.md")

        $failed = $false
        try {
            & $stateScript advance -HandoffDir $badHandoffDir -Role codex | Out-Null
        } catch {
            $failed = $true
        }
        Assert-True $failed "missing verdict is rejected"
    } finally {
        Remove-TestProject -ProjectDir $badProject
    }
}

function Test-AutomatedCodexAndClaudeRounds {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        $fakeCodexCli = New-FakeCodexCli -ProjectDir $project
        $fakeClaudeCli = New-FakeClaudeCli -ProjectDir $project

        & (Join-Path $kitRoot "run-codex-round.ps1") `
            -ProjectDir $project `
            -CodexCli $fakeCodexCli | Out-Null
        $state = Read-State -HandoffDir $handoffDir
        Assert-Equal $state.turn "claude" "automated codex round switches to claude"
        Assert-True (Test-Path -LiteralPath (Join-Path $handoffDir "round-1-codex.md")) "automated codex round file exists"

        & (Join-Path $kitRoot "run-claude-round.ps1") `
            -ProjectDir $project `
            -ClaudeCli $fakeClaudeCli | Out-Null
        $state = Read-State -HandoffDir $handoffDir
        Assert-Equal $state.status "approved" "automated claude approval stops loop"
        Assert-True (Test-Path -LiteralPath (Join-Path $handoffDir "round-1-claude.md")) "automated claude round file exists"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-AutomatedLoopReachesApproved {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        $fakeCodexCli = New-FakeCodexCli -ProjectDir $project
        $fakeClaudeCli = New-FakeClaudeCli -ProjectDir $project

        & (Join-Path $kitRoot "run-handoff-loop.ps1") `
            -ProjectDir $project `
            -CodexCli $fakeCodexCli `
            -ClaudeCli $fakeClaudeCli `
            -MaxSteps 2 | Out-Null

        Assert-True (-not (Test-Path -LiteralPath $handoffDir)) "approved loop removes temporary .handoff"
        $finalStatePath = Get-ChildItem -LiteralPath (Join-Path $project "handoff-reviews") -Filter "state.final.json" -Recurse -File | Select-Object -First 1 -ExpandProperty FullName
        $state = Get-Content -Raw -Encoding UTF8 -LiteralPath $finalStatePath | ConvertFrom-Json
        Assert-Equal $state.status "approved" "loop archives approved final state"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-StartHandoffInitializesAndRuns {
    $project = New-TestProject
    try {
        $fakeCodexCli = New-FakeCodexCli -ProjectDir $project
        $fakeClaudeCli = New-FakeClaudeCli -ProjectDir $project

        & (Join-Path $kitRoot "start-handoff.ps1") `
            -ProjectDir $project `
            -CodexCli $fakeCodexCli `
            -ClaudeCli $fakeClaudeCli `
            -MaxSteps 2 | Out-Null

        $handoffDir = Join-Path $project ".handoff"
        Assert-True (-not (Test-Path -LiteralPath $handoffDir)) "start-handoff removes temporary .handoff after approval"
        $archiveDir = Get-ChildItem -LiteralPath (Join-Path $project "handoff-reviews") -Directory | Select-Object -First 1 -ExpandProperty FullName
        $state = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $archiveDir "state.final.json") | ConvertFrom-Json
        Assert-Equal $state.status "approved" "start-handoff archives approved final state"
        Assert-True (Test-Path -LiteralPath (Join-Path $archiveDir "round-1-codex.md")) "start-handoff archives codex round"
        Assert-True (Test-Path -LiteralPath (Join-Path $archiveDir "round-1-claude.md")) "start-handoff archives claude round"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-VisibleClaudeLauncherDryRun {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        $fakeClaudeCli = New-FakeClaudeCli -ProjectDir $project

        $launcherPath = & (Join-Path $kitRoot "open-claude-session.ps1") `
            -ProjectDir $project `
            -ClaudeCli $fakeClaudeCli `
            -SessionName "handoff-test-session" `
            -DryRun

        Assert-True (Test-Path -LiteralPath $launcherPath) "visible Claude launcher is generated"
        $launcherText = Get-Content -Raw -Encoding UTF8 -LiteralPath $launcherPath
        Assert-True ($launcherText.Contains("--name")) "launcher sets session name"
        Assert-True ($launcherText.Contains("handoff-test-session")) "launcher contains requested session name"
        Assert-True ($launcherText.Contains("--ide")) "launcher connects to IDE by default"
        Assert-True ($launcherText.Contains("PROTOCOL.md")) "launcher prompt references protocol"

        & (Join-Path $kitRoot "start-handoff.ps1") `
            -ProjectDir $project `
            -ClaudeCli $fakeClaudeCli `
            -OpenClaudeSession `
            -DryRunClaudeSession `
            -InitializeOnly | Out-Null

        Assert-True (Test-Path -LiteralPath (Join-Path $handoffDir "open-claude-visible-session.ps1")) "start-handoff can prepare visible launcher"

        $reviewPath = Join-Path $handoffDir "project-docs-codex-review.md"
        "# Review" | Set-Content -Encoding UTF8 -LiteralPath $reviewPath
        & $stateScript set-review -HandoffDir $handoffDir -BodyPath $reviewPath | Out-Null

        & (Join-Path $kitRoot "start-handoff.ps1") `
            -ProjectDir $project `
            -ClaudeCli $fakeClaudeCli `
            -VisibleReviewMode `
            -DryRunClaudeSession | Out-Null

        $visibleReviewLauncher = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "open-claude-visible-session.ps1")
        $vscodePromptPath = Join-Path $handoffDir "claude-vscode-session-prompt.md"
        $vscodePrompt = Get-Content -Raw -Encoding UTF8 -LiteralPath $vscodePromptPath
        Assert-True ($visibleReviewLauncher.Contains('$codex-counterspec')) "visible review launcher instructs Claude counterspec"
        Assert-True ($visibleReviewLauncher.Contains("不要写到 Desktop")) "visible review launcher keeps counterspec in handoff directory"
        Assert-True ($vscodePrompt.Contains('$codex-counterspec')) "visible review vscode prompt instructs Claude counterspec"
        Assert-True ($vscodePrompt.Contains("使用中文回复")) "visible review vscode prompt asks Claude to answer in Chinese"
        Assert-True ($vscodePrompt.Contains($reviewPath)) "visible review prompt includes registered review path"
        Assert-True ($vscodePrompt.Contains("不要自己运行 continue-visible-handoff.ps1")) "visible review prompt prevents Claude from starting a duplicate continuation"
        Assert-True ($vscodePrompt.Contains("每 5 分钟检查一次")) "visible review prompt asks Claude loop to use five-minute checks"
        Assert-True ($vscodePrompt.Contains('$handoff-visible-cc-loop')) "visible review prompt asks Claude to start its own loop"
        Assert-True ($visibleReviewLauncher.Contains("不要自己运行 continue-visible-handoff.ps1")) "terminal visible prompt prevents duplicate continuation"
        Assert-True (-not $vscodePrompt.Contains("*codex-review*.md")) "visible review prompt does not use review glob"
        Assert-True (-not $visibleReviewLauncher.Contains("*codex-review*.md")) "terminal launcher prompt does not use review glob"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $handoffDir "round-1-codex.md"))) "visible review mode does not start automated codex round"
        $state = Read-State -HandoffDir $handoffDir
        Assert-True (([string]$state.visible_session_name) -ne "") "visible review mode stores a reusable session name"
        Assert-Equal $state.visible_vscode_workspace_dir ([System.IO.Path]::GetFullPath($project)) "visible review defaults to project VS Code workspace"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-VisibleContinuationGeneratesNextReview {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        $fakeCodexCli = New-FakeCodexCli -ProjectDir $project
        $fakeClaudeCli = New-FakeClaudeCli -ProjectDir $project

        $state = Read-State -HandoffDir $handoffDir
        $state.visible_session_name = "审核 TestProject 文档入口"
        Write-State -HandoffDir $handoffDir -State $state

        @("VERDICT: REVISE", "ROLE: claude", "", "Need another Codex pass.") |
            Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-1-claude-counterspec.md")

        & (Join-Path $kitRoot "continue-visible-handoff.ps1") `
            -ProjectDir $project `
            -CodexCli $fakeCodexCli `
            -ClaudeCli $fakeClaudeCli `
            -VSCodeWorkspaceDir $env:USERPROFILE `
            -DryRunClaudeSession | Out-Null

        $codexReviewPath = Join-Path $handoffDir "round-2-codex-review.md"
        Assert-True (Test-Path -LiteralPath $codexReviewPath) "visible continuation writes next Codex review"
        $codexReviewHeader = @(Get-Content -Encoding UTF8 -LiteralPath $codexReviewPath -TotalCount 2)
        Assert-Equal $codexReviewHeader[0] "VERDICT: -" "visible continuation normalizes missing verdict"
        Assert-Equal $codexReviewHeader[1] "ROLE: codex" "visible continuation normalizes role"

        $state = Read-State -HandoffDir $handoffDir
        Assert-Equal $state.visible_round 2 "visible continuation advances visible round"
        Assert-Equal $state.pending_review_file "round-2-codex-review.md" "visible continuation registers pending review"
        Assert-Equal $state.visible_last_claude_counterspec_file "round-1-claude-counterspec.md" "visible continuation records consumed counterspec"
        Assert-Equal $state.visible_last_codex_review_file "round-2-codex-review.md" "visible continuation records Codex review"
        $claudeHistory = @($state.history | Where-Object { ($_.round -eq 1) -and ($_.turn -eq "claude") })[0]
        $codexHistory = @($state.history | Where-Object { ($_.round -eq 2) -and ($_.turn -eq "codex") })[0]
        Assert-Equal $claudeHistory.file "round-1-claude-counterspec.md" "visible continuation records Claude counterspec history file"
        Assert-Equal $claudeHistory.verdict "REVISE" "visible continuation records Claude counterspec verdict"
        Assert-Equal $codexHistory.file "round-2-codex-review.md" "visible continuation records Codex review history file"
        Assert-Equal $codexHistory.verdict "-" "visible continuation records Codex review verdict"

        & $stateScript validate-visible -HandoffDir $handoffDir | Out-Null

        $vscodePrompt = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "claude-vscode-session-prompt.md")
        Assert-True ($vscodePrompt.Contains($codexReviewPath)) "visible continuation reopens Claude with new Codex review"
        $launcherText = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "open-claude-visible-session.ps1")
        Assert-True ($launcherText.Contains("审核 TestProject 文档入口")) "visible continuation reuses stored session name"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-VisibleContinuationReconcilesExistingReview {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        $fakeCodexCli = New-FakeCodexCli -ProjectDir $project
        $fakeClaudeCli = New-FakeClaudeCli -ProjectDir $project

        $state = Read-State -HandoffDir $handoffDir
        $state.visible_session_name = "审核 TestProject reconcile"
        Write-State -HandoffDir $handoffDir -State $state

        @("VERDICT: REVISE", "ROLE: claude", "", "Need reconcile.") |
            Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-1-claude-counterspec.md")
        @("VERDICT: -", "ROLE: codex", "", "Existing Codex review.") |
            Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-2-codex-review.md")

        & (Join-Path $kitRoot "continue-visible-handoff.ps1") `
            -ProjectDir $project `
            -CodexCli $fakeCodexCli `
            -ClaudeCli $fakeClaudeCli `
            -VSCodeWorkspaceDir $env:USERPROFILE `
            -DryRunClaudeSession | Out-Null

        $state = Read-State -HandoffDir $handoffDir
        Assert-Equal $state.visible_round 2 "reconcile advances visible round"
        Assert-Equal $state.pending_review_file "round-2-codex-review.md" "reconcile registers existing review"
        Assert-Equal $state.visible_last_claude_counterspec_file "round-1-claude-counterspec.md" "reconcile records consumed counterspec"
        Assert-Equal $state.visible_last_codex_review_file "round-2-codex-review.md" "reconcile records existing Codex review"
        & $stateScript validate-visible -HandoffDir $handoffDir | Out-Null
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-VisibleAutoContinueRunnerConsumesCounterspecAndApproves {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        $fakeCodexCli = New-FakeApprovingCodexCli -ProjectDir $project
        $fakeClaudeCli = New-FakeClaudeCli -ProjectDir $project

        $state = Read-State -HandoffDir $handoffDir
        $state.visible_session_name = "审核 TestProject runner"
        Write-State -HandoffDir $handoffDir -State $state

        @("VERDICT: REVISE", "ROLE: claude", "", "Runner should consume this without a manual continue call.") |
            Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-1-claude-counterspec.md")

        & (Join-Path $kitRoot "run-visible-handoff.ps1") `
            -ProjectDir $project `
            -CodexCli $fakeCodexCli `
            -ClaudeCli $fakeClaudeCli `
            -PollSeconds 1 `
            -IdleTimeoutMinutes 1 `
            -DryRunClaudeSession | Out-Null

        Assert-True (-not (Test-Path -LiteralPath $handoffDir)) "visible runner cleans temporary .handoff after approval"
        $archiveDir = Get-ChildItem -LiteralPath (Join-Path $project "handoff-reviews") -Directory | Select-Object -First 1 -ExpandProperty FullName
        $state = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $archiveDir "state.final.json") | ConvertFrom-Json
        Assert-Equal $state.status "approved" "visible runner reaches approved without manual continue"
        Assert-Equal $state.visible_round 2 "visible runner advances visible round"
        Assert-Equal $state.pending_review_file $null "visible runner clears pending review after Codex approval"
        Assert-Equal $state.visible_final_review_file "round-2-codex-review.md" "visible runner records final Codex review after approval"
        Assert-Equal $state.visible_stop_reason "approved" "visible runner records approval stop reason"
        Assert-Equal $state.visible_last_claude_counterspec_file "round-1-claude-counterspec.md" "visible runner records consumed counterspec"
        Assert-Equal $state.visible_last_codex_review_file "round-2-codex-review.md" "visible runner records Codex review"
        Assert-True (Test-Path -LiteralPath (Join-Path $archiveDir "round-2-codex-review.md") -PathType Leaf) "visible runner archives final Codex review"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-VisibleRunnerRequiresOriginalCodexThread {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        $fakeClaudeCli = New-FakeClaudeCli -ProjectDir $project

        @("VERDICT: REVISE", "ROLE: claude", "", "Send this back to the original Codex thread.") |
            Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-1-claude-counterspec.md")

        & (Join-Path $kitRoot "run-visible-handoff.ps1") `
            -ProjectDir $project `
            -CodexCli "C:\does-not-exist\codex.js" `
            -ClaudeCli $fakeClaudeCli `
            -PollSeconds 1 `
            -IdleTimeoutMinutes 1 `
            -VisibleCodexThreadMode `
            -DryRunClaudeSession | Out-Null

        $state = Read-State -HandoffDir $handoffDir
        $promptPath = Join-Path $handoffDir "codex-visible-thread-next-prompt.md"
        Assert-Equal $state.status "active" "visible Codex thread mode keeps handoff active"
        Assert-Equal $state.pending_review_file $null "visible Codex thread mode clears stale pending review"
        Assert-Equal $state.visible_last_runner_event "manual_codex_review_required" "visible Codex thread mode asks original Codex thread to continue"
        Assert-Equal $state.visible_stop_reason "manual_codex_review_required" "visible Codex thread mode records manual Codex stop reason"
        Assert-Equal $state.visible_last_claude_counterspec_file "round-1-claude-counterspec.md" "visible Codex thread mode records consumed counterspec"
        Assert-True (Test-Path -LiteralPath $promptPath -PathType Leaf) "visible Codex thread mode writes next prompt"
        $prompt = Get-Content -Raw -Encoding UTF8 -LiteralPath $promptPath
        Assert-True ($prompt.Contains("不要启动后台 codex exec")) "visible Codex prompt forbids background Codex"
        Assert-True ($prompt.Contains("submit-visible-codex-review.ps1")) "visible Codex prompt includes submit command"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $handoffDir "round-2-codex-review.md"))) "visible Codex thread mode does not create background Codex review"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-SubmitVisibleCodexReviewContinuesOnRevise {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        $reviewPath = Join-Path $handoffDir "round-2-codex-review.md"

        @("VERDICT: REVISE", "ROLE: codex", "", "Revised Codex proposal for another Claude pass.") |
            Set-Content -Encoding UTF8 -LiteralPath $reviewPath

        & (Join-Path $kitRoot "submit-visible-codex-review.ps1") `
            -ProjectDir $project `
            -ReviewPath $reviewPath `
            -VSCodeWorkspaceDir $env:USERPROFILE | Out-Null

        $state = Read-State -HandoffDir $handoffDir
        $claudePromptPath = Join-Path $handoffDir "claude-visible-next-prompt.md"
        Assert-Equal $state.status "active" "submit keeps visible handoff active after Codex REVISE"
        Assert-Equal $state.visible_round 2 "submit records REVISE review round"
        Assert-Equal $state.pending_review_file "round-2-codex-review.md" "submit registers REVISE review for Claude"
        Assert-Equal $state.visible_last_codex_review_file "round-2-codex-review.md" "submit records REVISE review as latest Codex file"
        Assert-True (Test-Path -LiteralPath $claudePromptPath -PathType Leaf) "submit writes Claude next prompt for Codex REVISE"
        $claudePrompt = Get-Content -Raw -Encoding UTF8 -LiteralPath $claudePromptPath
        Assert-True ($claudePrompt.Contains("round-2-codex-review.md")) "Claude next prompt points at the REVISE review"
        & $stateScript validate-visible -HandoffDir $handoffDir | Out-Null
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-SubmitVisibleCodexReviewUsesFileLoopByDefault {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        $reviewPath = Join-Path $handoffDir "round-2-codex-review.md"
        $state = Read-State -HandoffDir $handoffDir
        $state.visible_session_name = "审核 TestProject visible session"
        $state | Add-Member -NotePropertyName "visible_vscode_workspace_dir" -NotePropertyValue $env:USERPROFILE -Force
        $state | Add-Member -NotePropertyName "visible_vscode_workspace_opened" -NotePropertyValue $true -Force
        Write-State -HandoffDir $handoffDir -State $state

        @("VERDICT: -", "ROLE: codex", "", "Revised Codex proposal for existing Claude session.") |
            Set-Content -Encoding UTF8 -LiteralPath $reviewPath

        $output = @(& (Join-Path $kitRoot "submit-visible-codex-review.ps1") `
            -ProjectDir $project `
            -ReviewPath $reviewPath `
            -VSCodeWorkspaceDir $env:USERPROFILE `
            -DryRunClaudeSession)

        $vscodePromptPath = Join-Path $handoffDir "claude-vscode-session-prompt.md"
        Assert-True (($output -join "`n").Contains("Claude Code visible loop owns continuation")) "submit defaults to file/state continuation"
        Assert-True (-not (Test-Path -LiteralPath $vscodePromptPath -PathType Leaf)) "submit does not rewrite VS Code Claude prompt by default"
        Assert-True (Test-Path -LiteralPath (Join-Path $handoffDir "claude-visible-next-prompt.md") -PathType Leaf) "submit writes file prompt for Claude loop recovery"

        Assert-True (-not (Test-Path -LiteralPath (Join-Path $handoffDir "open-claude-visible-session.ps1"))) "submit does not generate launcher by default"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-SubmitVisibleCodexApprovalRequiresExplicitFinalize {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        $reviewPath = Join-Path $handoffDir "round-2-codex-review.md"
        $state = Read-State -HandoffDir $handoffDir
        $state.visible_session_name = "审核 TestProject approve needs Claude"
        $state | Add-Member -NotePropertyName "visible_vscode_workspace_dir" -NotePropertyValue $env:USERPROFILE -Force
        $state | Add-Member -NotePropertyName "visible_vscode_workspace_opened" -NotePropertyValue $true -Force
        Write-State -HandoffDir $handoffDir -State $state

        @("VERDICT: APPROVED", "ROLE: codex", "", "Codex accepts the revised proposal but still sends it to Claude for visible confirmation.") |
            Set-Content -Encoding UTF8 -LiteralPath $reviewPath

        $output = @(& (Join-Path $kitRoot "submit-visible-codex-review.ps1") `
            -ProjectDir $project `
            -ReviewPath $reviewPath `
            -VSCodeWorkspaceDir $env:USERPROFILE `
            -DryRunClaudeSession)

        $state = Read-State -HandoffDir $handoffDir
        Assert-Equal $state.status "active" "Codex APPROVED does not terminate visible loop by default"
        Assert-Equal $state.pending_review_file "round-2-codex-review.md" "Codex APPROVED remains pending for Claude loop by default"
        Assert-True (($output -join "`n").Contains("Claude Code visible loop owns continuation")) "Codex APPROVED leaves continuation to Claude loop by default"
        Assert-True (Test-Path -LiteralPath (Join-Path $handoffDir "claude-visible-next-prompt.md") -PathType Leaf) "Codex APPROVED writes Claude next prompt by default"

        & (Join-Path $kitRoot "submit-visible-codex-review.ps1") `
            -ProjectDir $project `
            -ReviewPath $reviewPath `
            -VSCodeWorkspaceDir $env:USERPROFILE `
            -FinalizeOnCodexApproval `
            -DryRunClaudeSession | Out-Null

        Assert-True (-not (Test-Path -LiteralPath $handoffDir)) "explicit finalize cleans temporary .handoff"
        $archiveDir = Get-ChildItem -LiteralPath (Join-Path $project "handoff-reviews") -Directory | Select-Object -First 1 -ExpandProperty FullName
        $state = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $archiveDir "state.final.json") | ConvertFrom-Json
        Assert-Equal $state.status "approved" "explicit finalize lets Codex APPROVED terminate visible loop"
        Assert-Equal $state.pending_review_file $null "explicit finalize clears pending review"
        Assert-Equal $state.visible_final_review_file "round-2-codex-review.md" "explicit finalize records final Codex review"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-VisibleAutoContinueRunnerStopsOnClaudeApproval {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        $fakeClaudeCli = New-FakeClaudeCli -ProjectDir $project

        $state = Read-State -HandoffDir $handoffDir
        $state.visible_session_name = "审核 TestProject approval"
        $state.visible_round = 4
        $state.visible_last_claude_counterspec_file = "round-3-claude-counterspec.md"
        $state.visible_last_codex_review_file = "round-4-codex-review.md"
        $state.pending_review_file = "round-4-codex-review.md"
        Write-State -HandoffDir $handoffDir -State $state

        @("VERDICT: -", "ROLE: codex", "", "Existing final review.") |
            Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-4-codex-review.md")
        @("VERDICT: APPROVED", "ROLE: claude", "", "Claude approves the visible handoff.") |
            Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-4-claude-counterspec.md")

        & (Join-Path $kitRoot "run-visible-handoff.ps1") `
            -ProjectDir $project `
            -CodexCli "C:\does-not-exist\codex.js" `
            -ClaudeCli $fakeClaudeCli `
            -PollSeconds 1 `
            -IdleTimeoutMinutes 1 `
            -DryRunClaudeSession | Out-Null

        Assert-True (-not (Test-Path -LiteralPath $handoffDir)) "Claude approval cleans temporary .handoff"
        $archiveDir = Get-ChildItem -LiteralPath (Join-Path $project "handoff-reviews") -Directory | Select-Object -First 1 -ExpandProperty FullName
        $state = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $archiveDir "state.final.json") | ConvertFrom-Json
        Assert-Equal $state.status "approved" "visible runner stops on Claude approval"
        Assert-Equal $state.pending_review_file $null "visible runner clears pending review after Claude approval"
        Assert-Equal $state.visible_final_review_file "round-4-codex-review.md" "visible runner preserves final review after Claude approval"
        Assert-Equal $state.visible_stop_reason "approved" "visible runner records Claude approval stop reason"
        Assert-Equal $state.visible_round 4 "Claude approval does not create a new Codex round"
        Assert-Equal $state.visible_last_claude_counterspec_file "round-4-claude-counterspec.md" "visible runner records approved counterspec"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $archiveDir "round-5-codex-review.md"))) "visible runner does not call Codex after Claude approval"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-VisibleAutoContinueRunnerIdleTimeoutRequiresManualAction {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"

        & (Join-Path $kitRoot "run-visible-handoff.ps1") `
            -ProjectDir $project `
            -PollSeconds 1 `
            -IdleTimeoutMinutes 0.01 `
            -DryRunClaudeSession | Out-Null

        $state = Read-State -HandoffDir $handoffDir
        Assert-Equal $state.status "active" "idle timeout keeps handoff active for manual recovery"
        Assert-Equal $state.visible_stop_reason "idle_timeout" "idle timeout records stop reason"
        Assert-Equal $state.visible_last_runner_event "manual_required" "idle timeout records manual action requirement"
        Assert-True (([string]$state.visible_last_error).Contains("Timed out waiting")) "idle timeout records readable error"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-StartHandoffAutoContinueVisibleDryRun {
    $project = New-TestProjectWithSpace
    try {
        $fakeClaudeCli = New-FakeClaudeCli -ProjectDir $project
        $output = @(& (Join-Path $kitRoot "start-handoff.ps1") `
            -ProjectDir $project `
            -ClaudeCli $fakeClaudeCli `
            -VisibleReviewMode `
            -AutoContinueVisible `
            -VisibleCodexThreadMode `
            -VSCodeWorkspaceDir $env:USERPROFILE `
            -DryRunClaudeSession)

        Assert-True (($output -join "`n").Contains("Visible auto-continue runner dry run")) "start-handoff exposes visible auto-continue runner"
        Assert-True (($output -join "`n").Contains("run-visible-handoff.ps1")) "start-handoff dry run names visible runner"
        Assert-True (($output -join "`n").Contains('"' + $project + '"')) "start-handoff quotes project path for Start-Process"
        Assert-True (($output -join "`n").Contains("-NoLogo")) "visible runner starts without an interactive profile banner"
        $startScriptText = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $kitRoot "start-handoff.ps1")
        Assert-True ($startScriptText.Contains("VisibleRunnerWindow")) "start-handoff exposes a visible runner window option"
        Assert-True ($startScriptText.Contains("VisibleCodexThreadMode")) "start-handoff exposes visible Codex thread mode"
        Assert-True ($startScriptText.Contains('$runnerWindowStyle')) "runner window style is selected by option"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-VSCodeUriLaunchAvoidsCmdMangling {
    $scriptText = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $kitRoot "open-claude-session.ps1")

    Assert-True ($scriptText.Contains("function Resolve-VSCodeExecutable")) "open-claude-session resolves the real VS Code executable"
    Assert-True ($scriptText.Contains('"Code.exe"')) "code.cmd is upgraded to Code.exe when available"
    Assert-True ($scriptText.Contains('$codeArgs = @("--open-url", "--", $Uri)')) "VS Code URI launch uses an argument array"
    Assert-True ($scriptText.Contains('$codeArgs = @("--reuse-window", $ResolvedVSCodeWorkspaceDir)')) "VS Code workspace launch reuses the target window"
    Assert-True ($scriptText.Contains("reusing existing vscode workspace window")) "visible continuation avoids opening another workspace window"
    Assert-True (-not $scriptText.Contains('$codeArgs = "--open-url -- "')) "VS Code URI launch does not concatenate the URI into a cmd-sensitive string"
}

function Test-VisibleClaudePromptAutoSubmitExists {
    $scriptText = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $kitRoot "open-claude-session.ps1")

    Assert-True ($scriptText.Contains("function Invoke-VisibleClaudePromptSubmit")) "visible Claude prompt has auto-submit helper"
    Assert-True ($scriptText.Contains("function Invoke-ExistingVisibleClaudePrompt")) "visible Claude prompt can target an existing session without URI open"
    Assert-True ($scriptText.Contains("function Get-ExistingClaudeActivationTitles")) "existing-session submit builds project-specific title aliases"
    Assert-True ($scriptText.Contains("function Focus-ClaudeVisibleInput")) "visible submit explicitly focuses the Claude input"
    Assert-True ($scriptText.Contains("function Invoke-ClaudePromptPasteAndSubmit")) "existing-session submit uses a dedicated paste-and-submit helper"
    Assert-True ($scriptText.Contains('"审核 $projectName Handoff"')) "existing-session submit can match Chinese project handoff title"
    Assert-True ($scriptText.Contains('"审核 $projectName Handoff 任务"')) "existing-session submit can match Chinese task-style handoff title"
    Assert-True ($scriptText.Contains("Find-ExistingClaudeWindowProcess")) "existing-session submit can find a matching VS Code window title"
    Assert-True ($scriptText.Contains("Tried titles:")) "existing-session failure reports attempted safe aliases"
    Assert-True ($scriptText.Contains("dispatched_unverified")) "prompt submit is marked as dispatched but unverified until counterspec appears"
    Assert-True (-not $scriptText.Contains('Set-PromptSubmitStatus -ResolvedHandoffDir $ResolvedHandoffDir -Status "sent"')) "prompt submit no longer claims verified sent status"
    Assert-True ($scriptText.Contains("existing-session-only mode: not opening claude-code/open URI")) "existing-session mode avoids creating another Claude Code session"
    Assert-True ($scriptText.Contains("function Get-ClaudePromptSubmitKeys")) "auto-submit respects Claude send-key setting"
    Assert-True ($scriptText.Contains("[System.Windows.Forms.SendKeys]::SendWait")) "auto-submit sends the configured key"
    Assert-True ($scriptText.Contains('"Message input"')) "visible submit targets Claude's accessible Message input"
    Assert-True ($scriptText.Contains("UIAutomationClient")) "visible submit uses accessibility lookup instead of a fixed coordinate"
    Assert-True (-not $scriptText.Contains("clicked estimated Claude input area")) "visible submit no longer relies on a fixed input coordinate"
    $submitFunctionStart = $scriptText.IndexOf("function Invoke-ClaudeSubmitWithVerify")
    $submitFunctionEnd = $scriptText.IndexOf("function Invoke-ClaudePromptPasteAndSubmit", $submitFunctionStart)
    Assert-True (($submitFunctionStart -ge 0) -and ($submitFunctionEnd -gt $submitFunctionStart)) "submit helper can be isolated for regression checks"
    $submitFunction = $scriptText.Substring($submitFunctionStart, $submitFunctionEnd - $submitFunctionStart)
    $focusCallIndex = $submitFunction.IndexOf("Focus-ClaudeVisibleInput")
    $submitKeyIndex = $submitFunction.IndexOf("PressSubmit")
    Assert-True (($focusCallIndex -ge 0) -and ($submitKeyIndex -gt $focusCallIndex)) "2026-08-21 regression: input focus is verified before the submit key"
    Assert-True (-not $submitFunction.Contains("foreach (`$attempt in 1..2)")) "submit dispatch does not retry and risk a duplicate turn"
    Assert-True ($scriptText.Contains("title activation rejected because foreground was not VS Code")) "title activation is verified against the foreground process"
    Assert-True ($scriptText.Contains('$shell.AppActivate([int]$code.Id)')) "fallback activation targets the VS Code process id"
    Assert-True ($scriptText.Contains("ForceForegroundWindow")) "fallback activation can join the foreground input thread before targeting VS Code"
    Assert-True ($scriptText.Contains("thread-attached activation by VS Code process handle")) "thread-attached activation is logged and verified"
    Assert-True ($scriptText.Contains("claudeCode.useCtrlEnterToSend")) "auto-submit checks Ctrl+Enter setting"
    Assert-True ($scriptText.Contains("function Test-ClaudeSubmitAccepted")) "auto-submit verifies the prompt in the Claude transcript"
    Assert-True ($scriptText.Contains("function Invoke-ClaudeSubmitWithVerify")) "auto-submit retries and returns an explicit verification result"
    Assert-True ($scriptText.Contains('"submitted_verified"')) "auto-submit records transcript-confirmed submission"
    Assert-True ($scriptText.Contains('"manual_required"')) "auto-submit records the manual-send fallback"
    Assert-True ($scriptText.Contains('ClaudePermissionMode ''$ClaudePermissionMode'' cannot be applied through the VS Code Claude URI')) "non-default permission mode is rejected for VS Code URI sessions"
    Assert-True ($scriptText.Contains('$claudeArgs += @(''--permission-mode'', ''$ClaudePermissionMode'')')) "terminal Claude launcher applies the requested permission mode"
    Assert-True ($scriptText.Contains("审核这次可见 Codex-Claude handoff")) "visible prompt is localized to Chinese"
}

function Test-SubmitVisibleCodexReviewUsesFileLoopByDefaultStatic {
    $scriptText = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $kitRoot "submit-visible-codex-review.ps1")

    Assert-True ($scriptText.Contains('$shouldOpenClaudeSession = $OpenClaudeSession')) "submit defaults follow-up continuation to file/state mode"
    Assert-True ($scriptText.Contains('-ClaudePermissionMode $ClaudePermissionMode')) "submit forwards Claude permission mode when explicitly opening a session"
    Assert-True ($scriptText.Contains("Claude Code visible loop owns continuation")) "submit explains Claude loop owns continuation"
    Assert-True ($scriptText.Contains('每 5 分钟读取 `.handoff`')) "submit next prompt documents five-minute Claude loop"
}

function Test-VisibleReviewStateActionSubmitsAtomically {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        @"
VERDICT: REVISE
ROLE: claude

Visible-loop counterspec.
"@ | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-1-claude-counterspec.md")
        @"
VERDICT: -
ROLE: codex

Visible-loop review.
"@ | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-2-codex-review.md")

        & $stateScript submit-visible-review `
            -HandoffDir $handoffDir `
            -BodyPath "round-2-codex-review.md" `
            -CounterspecPath "round-1-claude-counterspec.md" | Out-Null

        $state = Read-State -HandoffDir $handoffDir
        Assert-Equal $state.visible_round 2 "visible submission advances visible round"
        Assert-Equal $state.visible_last_claude_counterspec_file "round-1-claude-counterspec.md" "visible submission records consumed counterspec"
        Assert-Equal $state.visible_last_codex_review_file "round-2-codex-review.md" "visible submission records generated review"
        Assert-Equal $state.pending_review_file "round-2-codex-review.md" "visible submission registers pending review"
        $claudeHistory = @($state.history | Where-Object { ($_.round -eq 1) -and ($_.turn -eq "claude") })
        $codexHistory = @($state.history | Where-Object { ($_.round -eq 2) -and ($_.turn -eq "codex") })
        Assert-Equal $claudeHistory.Count 1 "visible submission records one Claude history entry"
        Assert-Equal $claudeHistory[0].verdict "REVISE" "visible submission records Claude verdict"
        Assert-Equal $codexHistory.Count 1 "visible submission records one Codex history entry"
        Assert-Equal $codexHistory[0].verdict "-" "visible submission records Codex review verdict"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-VisibleReviewStateActionRejectsInvalidPairWithoutMutation {
    $project = New-TestProject
    try {
        & $initScript -ProjectDir $project -Initiator codex | Out-Null
        $handoffDir = Join-Path $project ".handoff"
        @"
VERDICT: REVISE
ROLE: claude

Counterspec.
"@ | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-1-claude-counterspec.md")
        @"
VERDICT: -
ROLE: codex

Wrong round review.
"@ | Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-3-codex-review.md")
        $before = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "state.json")
        $failed = $false
        try {
            & $stateScript submit-visible-review `
                -HandoffDir $handoffDir `
                -BodyPath "round-3-codex-review.md" `
                -CounterspecPath "round-1-claude-counterspec.md" | Out-Null
        } catch {
            $failed = $true
        }
        Assert-True $failed "invalid visible review pair is rejected"
        $after = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "state.json")
        Assert-Equal $after $before "rejected visible review pair leaves state byte-for-byte unchanged"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function New-PendingVisibleReviewProject {
    param([Parameter(Mandatory = $true)][string]$ProjectDir)

    & $initScript -ProjectDir $ProjectDir -Initiator claude | Out-Null
    $handoffDir = Join-Path $ProjectDir ".handoff"
    @("VERDICT: -", "ROLE: codex", "", "Codex review.") |
        Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-2-codex-review.md")
    $state = Read-State -HandoffDir $handoffDir
    $state.visible_round = 2
    $state.pending_review_file = "round-2-codex-review.md"
    $state.visible_last_codex_review_file = "round-2-codex-review.md"
    Write-State -HandoffDir $handoffDir -State $state
    return $handoffDir
}

function Test-FinalizeVisibleRecordsClaudeTerminalVerdict {
    foreach ($case in @(
            @{ Verdict = "APPROVED"; Status = "approved" },
            @{ Verdict = "BLOCKED"; Status = "blocked" }
        )) {
        $project = New-TestProject
        try {
            $handoffDir = New-PendingVisibleReviewProject -ProjectDir $project
            @("VERDICT: $($case.Verdict)", "ROLE: claude", "", "Claude terminal verdict.") |
                Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-3-claude-counterspec.md")

            & $stateScript finalize-visible `
                -HandoffDir $handoffDir `
                -Role claude `
                -Verdict $case.Verdict `
                -BodyPath "round-3-claude-counterspec.md" | Out-Null

            $state = Read-State -HandoffDir $handoffDir
            Assert-Equal $state.status $case.Status "finalize-visible sets terminal status for $($case.Verdict)"
            Assert-Equal $state.pending_review_file $null "finalize-visible clears pending_review_file"
            Assert-Equal $state.visible_final_review_file "round-2-codex-review.md" "finalize-visible records the closing Codex review"
            Assert-Equal $state.visible_last_claude_counterspec_file "round-3-claude-counterspec.md" "finalize-visible records the terminal counterspec"
            Assert-Equal $state.visible_stop_reason $case.Status "finalize-visible records the stop reason"
            Assert-Equal $state.visible_last_runner_event "done" "finalize-visible marks the runner done"
            $claudeHistory = @($state.history | Where-Object { ($_.round -eq 3) -and ($_.turn -eq "claude") })
            Assert-Equal $claudeHistory.Count 1 "finalize-visible records one Claude history entry"
            Assert-Equal $claudeHistory[0].verdict $case.Verdict "finalize-visible records the Claude verdict in history"

            & $stateScript validate-visible -HandoffDir $handoffDir | Out-Null
        } finally {
            Remove-TestProject -ProjectDir $project
        }
    }
}

function Test-FinalizeVisibleRejectsRepeatCall {
    $project = New-TestProject
    try {
        $handoffDir = New-PendingVisibleReviewProject -ProjectDir $project
        @("VERDICT: APPROVED", "ROLE: claude", "", "Claude approval.") |
            Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-3-claude-counterspec.md")

        & $stateScript finalize-visible `
            -HandoffDir $handoffDir `
            -Role claude `
            -Verdict APPROVED `
            -BodyPath "round-3-claude-counterspec.md" | Out-Null

        $before = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "state.json")
        $failed = $false
        try {
            & $stateScript finalize-visible `
                -HandoffDir $handoffDir `
                -Role claude `
                -Verdict APPROVED `
                -BodyPath "round-3-claude-counterspec.md" | Out-Null
        } catch {
            $failed = $true
        }
        Assert-True $failed "finalize-visible refuses to run twice on a terminal handoff"
        $after = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "state.json")
        Assert-Equal $after $before "repeated finalize-visible leaves state byte-for-byte unchanged"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-FinalizeVisibleRejectsFileErrorsWithoutMutation {
    $project = New-TestProject
    try {
        $handoffDir = New-PendingVisibleReviewProject -ProjectDir $project
        @("VERDICT: REVISE", "ROLE: claude", "", "Not terminal.") |
            Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-3-claude-counterspec.md")
        $outsidePath = Join-Path $project "outside-claude-counterspec.md"
        @("VERDICT: APPROVED", "ROLE: claude", "", "Outside .handoff.") |
            Set-Content -Encoding UTF8 -LiteralPath $outsidePath

        $before = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "state.json")

        foreach ($case in @(
                @{ Body = "round-3-claude-counterspec.md"; Message = "finalize-visible rejects a counterspec whose header verdict does not match" },
                @{ Body = $outsidePath; Message = "finalize-visible rejects a counterspec outside .handoff" },
                @{ Body = "round-9-claude-counterspec.md"; Message = "finalize-visible rejects a missing counterspec" }
            )) {
            $failed = $false
            try {
                & $stateScript finalize-visible `
                    -HandoffDir $handoffDir `
                    -Role claude `
                    -Verdict APPROVED `
                    -BodyPath $case.Body | Out-Null
            } catch {
                $failed = $true
            }
            Assert-True $failed $case.Message
        }

        $afterRejections = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "state.json")
        Assert-Equal $afterRejections $before "rejected counterspec files leave state byte-for-byte unchanged"

        $state = Read-State -HandoffDir $handoffDir
        $state.pending_review_file = $null
        $state.visible_last_codex_review_file = $null
        Write-State -HandoffDir $handoffDir -State $state
        @("VERDICT: APPROVED", "ROLE: claude", "", "Claude approval.") |
            Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-4-claude-counterspec.md")
        $beforeNoReview = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "state.json")
        $failed = $false
        try {
            & $stateScript finalize-visible `
                -HandoffDir $handoffDir `
                -Role claude `
                -Verdict APPROVED `
                -BodyPath "round-4-claude-counterspec.md" | Out-Null
        } catch {
            $failed = $true
        }
        Assert-True $failed "finalize-visible rejects finalization with no Codex review to close"
        $afterNoReview = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "state.json")
        Assert-Equal $afterNoReview $beforeNoReview "rejected finalize-visible leaves state byte-for-byte unchanged"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

function Test-FinalizeVisibleThenArchiveCleansHandoff {
    $project = New-TestProject
    try {
        $handoffDir = New-PendingVisibleReviewProject -ProjectDir $project
        @("VERDICT: APPROVED", "ROLE: claude", "", "Claude approval.") |
            Set-Content -Encoding UTF8 -LiteralPath (Join-Path $handoffDir "round-3-claude-counterspec.md")

        & $stateScript finalize-visible `
            -HandoffDir $handoffDir `
            -Role claude `
            -Verdict APPROVED `
            -BodyPath "round-3-claude-counterspec.md" | Out-Null

        & $syncArchiveScript `
            -ProjectDir $project `
            -ReviewName "Claude Finalized" | Out-Null

        $archiveDir = Join-Path $project "handoff-reviews\Claude-Finalized"
        Assert-True (-not (Test-Path -LiteralPath $handoffDir)) "archive after Claude finalization removes .handoff"
        Assert-True (Test-Path -LiteralPath (Join-Path $archiveDir "state.final.json") -PathType Leaf) "archive after Claude finalization writes final state"
        Assert-True (Test-Path -LiteralPath (Join-Path $archiveDir "final-summary.md") -PathType Leaf) "archive after Claude finalization writes final summary"
        Assert-True (Test-Path -LiteralPath (Join-Path $archiveDir "round-3-claude-counterspec.md") -PathType Leaf) "archive after Claude finalization keeps the terminal counterspec"
        $finalState = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $archiveDir "state.final.json") | ConvertFrom-Json
        Assert-Equal $finalState.status "approved" "archived final state keeps the approved status"
    } finally {
        Remove-TestProject -ProjectDir $project
    }
}

Test-InitIsIdempotentAndLocal
Test-SetPendingReviewFile
Test-WriteHandoffArtifactRestrictsOutput
Test-HandoffArchiveDoesNotCleanActiveState
Test-HandoffArchiveCleansTerminalState
Test-HandoffArchiveKeepsOneStableUniqueFolderPerRun
Test-WrapAndAdvanceRound
Test-ApprovedCappedHaltedAndBadHeader
Test-AutomatedCodexAndClaudeRounds
Test-AutomatedLoopReachesApproved
Test-StartHandoffInitializesAndRuns
Test-VisibleClaudeLauncherDryRun
Test-VisibleContinuationGeneratesNextReview
Test-VisibleContinuationReconcilesExistingReview
Test-VisibleAutoContinueRunnerConsumesCounterspecAndApproves
Test-VisibleRunnerRequiresOriginalCodexThread
Test-SubmitVisibleCodexReviewContinuesOnRevise
Test-SubmitVisibleCodexReviewUsesFileLoopByDefault
Test-SubmitVisibleCodexApprovalRequiresExplicitFinalize
Test-VisibleAutoContinueRunnerStopsOnClaudeApproval
Test-VisibleAutoContinueRunnerIdleTimeoutRequiresManualAction
Test-StartHandoffAutoContinueVisibleDryRun
Test-VSCodeUriLaunchAvoidsCmdMangling
Test-VisibleClaudePromptAutoSubmitExists
Test-SubmitVisibleCodexReviewUsesFileLoopByDefaultStatic
Test-VisibleReviewStateActionSubmitsAtomically
Test-VisibleReviewStateActionRejectsInvalidPairWithoutMutation
Test-FinalizeVisibleRecordsClaudeTerminalVerdict
Test-FinalizeVisibleRejectsRepeatCall
Test-FinalizeVisibleRejectsFileErrorsWithoutMutation
Test-FinalizeVisibleThenArchiveCleansHandoff

Write-Output "All handoff-kit tests passed."
