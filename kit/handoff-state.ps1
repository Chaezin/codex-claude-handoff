[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet("init", "new-round", "wrap", "advance", "commit", "show", "set-review", "record-visible", "submit-visible-review", "finalize-visible", "validate-visible")]
    [string]$Action,

    [string]$HandoffDir = (Join-Path (Get-Location).Path ".handoff"),

    [ValidateSet("codex", "claude")]
    [string]$Role,

    [ValidateSet("APPROVED", "REVISE", "BLOCKED", "-")]
    [string]$Verdict,

    [string]$BodyPath,

    [string]$CounterspecPath,

    [string]$ErrorMessage,

    [string]$ProjectDir,

    [int]$Round = 0,

    [int]$MaxRounds = 7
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

function Get-StatePath {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)
    return (Join-Path $ResolvedHandoffDir "state.json")
}

function Read-State {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    $statePath = Get-StatePath -ResolvedHandoffDir $ResolvedHandoffDir
    if (-not (Test-Path -LiteralPath $statePath)) {
        throw "Missing state.json: $statePath"
    }

    return (Get-Content -Raw -Encoding UTF8 -LiteralPath $statePath | ConvertFrom-Json)
}

function Write-State {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)]$State
    )

    $statePath = Get-StatePath -ResolvedHandoffDir $ResolvedHandoffDir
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

function Switch-HandoffRole {
    param([Parameter(Mandatory = $true)][ValidateSet("codex", "claude")][string]$CurrentRole)

    if ($CurrentRole -eq "codex") {
        return "claude"
    }

    return "codex"
}

function Get-RoundFileName {
    param(
        [Parameter(Mandatory = $true)][int]$Round,
        [Parameter(Mandatory = $true)][ValidateSet("codex", "claude")][string]$RoundRole
    )

    return "round-$Round-$RoundRole.md"
}

function Get-RoundFilePath {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][int]$Round,
        [Parameter(Mandatory = $true)][ValidateSet("codex", "claude")][string]$RoundRole
    )

    return (Join-Path $ResolvedHandoffDir (Get-RoundFileName -Round $Round -RoundRole $RoundRole))
}

function Read-RoundHeader {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][ValidateSet("codex", "claude")][string]$ExpectedRole
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "Missing round file: $Path"
    }

    $header = @(Get-Content -Encoding UTF8 -LiteralPath $Path -TotalCount 2)
    if ($header.Count -lt 2) {
        throw "Round file must start with VERDICT and ROLE lines: $Path"
    }

    if ($header[0] -notmatch "^VERDICT:\s*(APPROVED|REVISE|BLOCKED|-)\s*$") {
        throw "Invalid or missing VERDICT line: $Path"
    }
    $roundVerdict = $Matches[1]

    if ($header[1] -notmatch "^ROLE:\s*(codex|claude)\s*$") {
        throw "Invalid or missing ROLE line: $Path"
    }
    $roundRole = $Matches[1]

    if ($roundRole -ne $ExpectedRole) {
        throw "ROLE line says '$roundRole' but expected '$ExpectedRole': $Path"
    }

    return [pscustomobject]@{
        Verdict = $roundVerdict
        Role    = $roundRole
    }
}

function Test-HistoryEntryExists {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][int]$Round,
        [Parameter(Mandatory = $true)][ValidateSet("codex", "claude")][string]$RoundRole
    )

    foreach ($entry in @($State.history)) {
        if (($entry.round -eq $Round) -and ($entry.turn -eq $RoundRole)) {
            return $true
        }
    }

    return $false
}

function Add-HistoryEntry {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][int]$Round,
        [Parameter(Mandatory = $true)][ValidateSet("codex", "claude")][string]$RoundRole,
        [string]$FileName = ""
    )

    if (Test-HistoryEntryExists -State $State -Round $Round -RoundRole $RoundRole) {
        if ($FileName) {
            foreach ($entry in @($State.history)) {
                if (($entry.round -eq $Round) -and ($entry.turn -eq $RoundRole)) {
                    $entry.file = $FileName
                    return
                }
            }
        }
        return
    }

    $entry = [pscustomobject]@{
        round   = $Round
        turn    = $RoundRole
        file    = if ($FileName) { $FileName } else { Get-RoundFileName -Round $Round -RoundRole $RoundRole }
        verdict = $null
    }
    $State.history = @(@($State.history) + $entry)
}

function Set-HistoryVerdict {
    param(
        [Parameter(Mandatory = $true)]$State,
        [Parameter(Mandatory = $true)][int]$Round,
        [Parameter(Mandatory = $true)][ValidateSet("codex", "claude")][string]$RoundRole,
        [Parameter(Mandatory = $true)][ValidateSet("APPROVED", "REVISE", "BLOCKED", "-")][string]$RoundVerdict,
        [string]$FileName = ""
    )

    Add-HistoryEntry -State $State -Round $Round -RoundRole $RoundRole -FileName $FileName

    foreach ($entry in @($State.history)) {
        if (($entry.round -eq $Round) -and ($entry.turn -eq $RoundRole)) {
            $entry.verdict = $RoundVerdict
            return
        }
    }
}

function Initialize-HandoffState {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    New-Item -ItemType Directory -Force -Path $ResolvedHandoffDir | Out-Null

    if (-not $Role) {
        throw "Action init requires -Role codex|claude"
    }

    $resolvedProjectDir = if ($ProjectDir) {
        Resolve-FullPath -Path $ProjectDir
    } else {
        [System.IO.Path]::GetFullPath((Join-Path $ResolvedHandoffDir ".."))
    }

    $state = [pscustomobject]@{
        project      = $resolvedProjectDir
        round        = 1
        max_rounds   = $MaxRounds
        turn         = $Role
        last_verdict = $null
        pending_review_file = $null
        visible_session_name = $null
        visible_round = 1
        visible_last_claude_counterspec_file = $null
        visible_last_codex_review_file = $null
        visible_final_review_file = $null
        visible_stop_reason = $null
        visible_last_error = $null
        visible_last_runner_event = $null
        visible_last_prompt_submit_status = $null
        guard_status = "not_loaded"
        missing_guards = @(
            "agents-best-practices",
            "clean-code-guard",
            "test-guard",
            "docs-guard"
        )
        status       = "active"
        initiator    = $Role
        started_at   = (Get-Date -Format o)
        history      = @(
            [pscustomobject]@{
                round   = 1
                turn    = $Role
                file    = Get-RoundFileName -Round 1 -RoundRole $Role
                verdict = $null
            }
        )
    }

    Write-State -ResolvedHandoffDir $ResolvedHandoffDir -State $state
    Write-Output "Initialized state: $(Get-StatePath -ResolvedHandoffDir $ResolvedHandoffDir)"
}

function Set-PendingReviewFile {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    if (-not $BodyPath) {
        throw "Action set-review requires -BodyPath"
    }

    $resolvedReviewPath = if ([System.IO.Path]::IsPathRooted($BodyPath)) {
        [System.IO.Path]::GetFullPath($BodyPath)
    } else {
        [System.IO.Path]::GetFullPath((Join-Path $ResolvedHandoffDir $BodyPath))
    }

    if (-not (Test-Path -LiteralPath $resolvedReviewPath -PathType Leaf)) {
        throw "Missing review file: $resolvedReviewPath"
    }

    $resolvedReviewParent = [System.IO.Path]::GetFullPath((Split-Path -Parent $resolvedReviewPath))
    if (-not $resolvedReviewParent.Equals($ResolvedHandoffDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Review file must be inside handoff directory: $resolvedReviewPath"
    }

    $state = Read-State -ResolvedHandoffDir $ResolvedHandoffDir
    $reviewFileName = Split-Path -Leaf $resolvedReviewPath
    Set-StateProperty -State $state -Name "pending_review_file" -Value $reviewFileName
    Set-StateProperty -State $state -Name "visible_last_codex_review_file" -Value $reviewFileName

    $visibleRound = if ($state.PSObject.Properties.Name -contains "visible_round") {
        [int]$state.visible_round
    } else {
        [int]$state.round
    }
    Add-HistoryEntry -State $state -Round $visibleRound -RoundRole "codex" -FileName $reviewFileName

    Write-State -ResolvedHandoffDir $ResolvedHandoffDir -State $state
    Write-Output "Registered pending review: $reviewFileName"
}

function Record-VisibleHistory {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    if ($Round -lt 1) {
        throw "Action record-visible requires -Round"
    }
    if (-not $Role) {
        throw "Action record-visible requires -Role codex|claude"
    }
    if (-not $Verdict) {
        throw "Action record-visible requires -Verdict"
    }
    if (-not $BodyPath) {
        throw "Action record-visible requires -BodyPath"
    }

    $fileName = Split-Path -Leaf $BodyPath
    if (-not $fileName) {
        throw "Visible history BodyPath must include a file name"
    }

    $state = Read-State -ResolvedHandoffDir $ResolvedHandoffDir
    Set-HistoryVerdict -State $state -Round $Round -RoundRole $Role -RoundVerdict $Verdict -FileName $fileName
    Write-State -ResolvedHandoffDir $ResolvedHandoffDir -State $state
    Write-Output "Recorded visible history: round=$Round turn=$Role file=$fileName verdict=$Verdict"
}

function Resolve-DirectHandoffFile {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Label
    )

    $resolvedPath = if ([System.IO.Path]::IsPathRooted($Path)) {
        [System.IO.Path]::GetFullPath($Path)
    } else {
        [System.IO.Path]::GetFullPath((Join-Path $ResolvedHandoffDir $Path))
    }
    if (-not (Test-Path -LiteralPath $resolvedPath -PathType Leaf)) {
        throw "Missing ${Label}: $resolvedPath"
    }
    $resolvedParent = [System.IO.Path]::GetFullPath((Split-Path -Parent $resolvedPath))
    if (-not $resolvedParent.Equals($ResolvedHandoffDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "$Label must be a direct file inside .handoff: $resolvedPath"
    }
    return $resolvedPath
}

function Submit-VisibleReviewState {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    if (-not $BodyPath -or -not $CounterspecPath) {
        throw "Action submit-visible-review requires -BodyPath and -CounterspecPath"
    }
    $reviewPath = Resolve-DirectHandoffFile -ResolvedHandoffDir $ResolvedHandoffDir -Path $BodyPath -Label "Codex review"
    $counterspecResolvedPath = Resolve-DirectHandoffFile -ResolvedHandoffDir $ResolvedHandoffDir -Path $CounterspecPath -Label "Claude counterspec"
    $reviewName = Split-Path -Leaf $reviewPath
    $counterspecName = Split-Path -Leaf $counterspecResolvedPath
    if ($reviewName -notmatch '^round-(\d+)-codex-review\.md$') {
        throw "Codex review must be named round-<N>-codex-review.md: $reviewName"
    }
    $reviewRound = [int]$Matches[1]
    if ($counterspecName -match '^round-(\d+)-claude-counterspec\.md$') {
        $counterspecRound = [int]$Matches[1]
    } elseif ($counterspecName -match '^[A-Za-z0-9][A-Za-z0-9._-]*claude-counterspec[A-Za-z0-9._-]*\.md$') {
        $counterspecRound = $reviewRound - 1
    } else {
        throw "Counterspec name must be round-<N>-claude-counterspec.md or contain claude-counterspec: $counterspecName"
    }
    if ($reviewRound -ne ($counterspecRound + 1)) {
        throw "Codex review round must follow counterspec round: $counterspecRound -> $reviewRound"
    }
    $reviewHeader = Read-RoundHeader -Path $reviewPath -ExpectedRole "codex"
    $counterspecHeader = Read-RoundHeader -Path $counterspecResolvedPath -ExpectedRole "claude"
    if ($reviewHeader.Verdict -ne "-") {
        throw "Codex review verdict must be '-': $reviewName"
    }
    if ($counterspecHeader.Verdict -ne "REVISE") {
        throw "Visible continuation only consumes Claude REVISE counterspecs: $counterspecName"
    }

    $state = Read-State -ResolvedHandoffDir $ResolvedHandoffDir
    if ($state.status -ne "active") {
        throw "Visible review submission requires active state, got: $($state.status)"
    }
    if ([int]$state.visible_round -ne $counterspecRound) {
        throw "Counterspec round does not match visible_round: $counterspecRound != $($state.visible_round)"
    }
    if ($reviewRound -gt [int]$state.max_rounds) {
        throw "Codex review exceeds max_rounds: $reviewRound > $($state.max_rounds)"
    }

    Set-HistoryVerdict -State $state -Round $counterspecRound -RoundRole "claude" -RoundVerdict "REVISE" -FileName $counterspecName
    Set-HistoryVerdict -State $state -Round $reviewRound -RoundRole "codex" -RoundVerdict "-" -FileName $reviewName
    Set-StateProperty -State $state -Name "visible_round" -Value $reviewRound
    Set-StateProperty -State $state -Name "visible_last_claude_counterspec_file" -Value $counterspecName
    Set-StateProperty -State $state -Name "visible_last_codex_review_file" -Value $reviewName
    Set-StateProperty -State $state -Name "pending_review_file" -Value $reviewName
    Set-StateProperty -State $state -Name "visible_last_runner_event" -Value "codex_review_ready"
    Set-StateProperty -State $state -Name "visible_stop_reason" -Value $null
    Set-StateProperty -State $state -Name "visible_last_error" -Value $null
    Write-State -ResolvedHandoffDir $ResolvedHandoffDir -State $state
    Write-Output "Submitted visible review state: counterspec=$counterspecName review=$reviewName"
}

function Complete-VisibleClaudeTerminalState {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    if ($Role -and ($Role -ne "claude")) {
        throw "Action finalize-visible only finalizes Claude verdicts, got role: $Role"
    }
    if (@("APPROVED", "BLOCKED") -notcontains $Verdict) {
        throw "Action finalize-visible requires -Verdict APPROVED or BLOCKED"
    }
    if (-not $BodyPath) {
        throw "Action finalize-visible requires -BodyPath"
    }

    $counterspecPath = Resolve-DirectHandoffFile -ResolvedHandoffDir $ResolvedHandoffDir -Path $BodyPath -Label "Claude counterspec"
    $counterspecName = Split-Path -Leaf $counterspecPath
    $counterspecHeader = Read-RoundHeader -Path $counterspecPath -ExpectedRole "claude"
    if ($counterspecHeader.Verdict -ne $Verdict) {
        throw "Counterspec verdict is '$($counterspecHeader.Verdict)' but -Verdict is '$Verdict': $counterspecName"
    }

    $state = Read-State -ResolvedHandoffDir $ResolvedHandoffDir
    if ($state.status -ne "active") {
        throw "Visible finalization requires active state, got: $($state.status)"
    }

    $counterspecRound = if ($Round -ge 1) {
        $Round
    } elseif ($counterspecName -match '^round-(\d+)-claude-counterspec\.md$') {
        [int]$Matches[1]
    } elseif ($state.PSObject.Properties.Name -contains "visible_round") {
        [int]$state.visible_round
    } else {
        [int]$state.round
    }

    $finalReviewFile = if ($state.PSObject.Properties.Name -contains "pending_review_file") {
        [string]$state.pending_review_file
    } else {
        ""
    }
    if (-not $finalReviewFile) {
        $finalReviewFile = if ($state.PSObject.Properties.Name -contains "visible_last_codex_review_file") {
            [string]$state.visible_last_codex_review_file
        } else {
            ""
        }
    }
    if (-not $finalReviewFile) {
        throw "Visible finalization requires a Codex review to close: no pending_review_file or visible_last_codex_review_file"
    }
    $finalReviewPath = Resolve-DirectHandoffFile -ResolvedHandoffDir $ResolvedHandoffDir -Path $finalReviewFile -Label "final Codex review"
    $finalReviewFile = Split-Path -Leaf $finalReviewPath

    Set-HistoryVerdict -State $state -Round $counterspecRound -RoundRole "claude" -RoundVerdict $Verdict -FileName $counterspecName
    Set-StateProperty -State $state -Name "visible_last_claude_counterspec_file" -Value $counterspecName
    Set-StateProperty -State $state -Name "pending_review_file" -Value $null
    Set-StateProperty -State $state -Name "visible_final_review_file" -Value $finalReviewFile
    Set-StateProperty -State $state -Name "visible_stop_reason" -Value $Verdict.ToLowerInvariant()
    Set-StateProperty -State $state -Name "visible_last_runner_event" -Value "done"
    Set-StateProperty -State $state -Name "visible_last_error" -Value $null
    Set-StateProperty -State $state -Name "status" -Value $(if ($Verdict -eq "APPROVED") { "approved" } else { "blocked" })
    Write-State -ResolvedHandoffDir $ResolvedHandoffDir -State $state
    Write-Output "Finalized visible handoff: status=$($state.status) counterspec=$counterspecName final_review=$finalReviewFile"
}

function Assert-VisibleState {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    $state = Read-State -ResolvedHandoffDir $ResolvedHandoffDir
    $validStatuses = @("active", "approved", "capped", "blocked", "halted")
    if ($validStatuses -notcontains [string]$state.status) {
        throw "Invalid status in visible state: $($state.status)"
    }

    if ([int]$state.max_rounds -lt 1) {
        throw "max_rounds must be at least 1"
    }
    if (($state.PSObject.Properties.Name -contains "visible_round") -and ([int]$state.visible_round -gt [int]$state.max_rounds)) {
        throw "visible_round exceeds max_rounds: $($state.visible_round) > $($state.max_rounds)"
    }

    $pendingReviewFile = if ($state.PSObject.Properties.Name -contains "pending_review_file") {
        [string]$state.pending_review_file
    } else {
        ""
    }

    if ($state.status -ne "active") {
        if ($pendingReviewFile) {
            throw "Terminal visible state must not keep pending_review_file: $pendingReviewFile"
        }
    } elseif ($pendingReviewFile) {
        if ([System.IO.Path]::IsPathRooted($pendingReviewFile)) {
            throw "pending_review_file must be a file name inside .handoff, not an absolute path: $pendingReviewFile"
        }
        $pendingReviewPath = [System.IO.Path]::GetFullPath((Join-Path $ResolvedHandoffDir $pendingReviewFile))
        $pendingReviewParent = [System.IO.Path]::GetFullPath((Split-Path -Parent $pendingReviewPath))
        if (-not $pendingReviewParent.Equals($ResolvedHandoffDir, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "pending_review_file must stay inside .handoff: $pendingReviewFile"
        }
        if (-not (Test-Path -LiteralPath $pendingReviewPath -PathType Leaf)) {
            throw "pending_review_file does not exist: $pendingReviewFile"
        }
    }

    foreach ($propertyName in @("visible_last_claude_counterspec_file", "visible_last_codex_review_file", "visible_final_review_file")) {
        if (-not ($state.PSObject.Properties.Name -contains $propertyName)) {
            continue
        }
        $fileName = [string]$state.$propertyName
        if (-not $fileName) {
            continue
        }
        if ([System.IO.Path]::IsPathRooted($fileName)) {
            throw "$propertyName must be a file name inside .handoff, not an absolute path: $fileName"
        }
        $filePath = [System.IO.Path]::GetFullPath((Join-Path $ResolvedHandoffDir $fileName))
        $fileParent = [System.IO.Path]::GetFullPath((Split-Path -Parent $filePath))
        if (-not $fileParent.Equals($ResolvedHandoffDir, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "$propertyName must stay inside .handoff: $fileName"
        }
        if (-not (Test-Path -LiteralPath $filePath -PathType Leaf)) {
            throw "$propertyName does not exist: $fileName"
        }
    }

    Write-Output "Visible state valid: status=$($state.status)"
}

function New-RoundBody {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    $state = Read-State -ResolvedHandoffDir $ResolvedHandoffDir
    if ($state.status -ne "active") {
        throw "Cannot create a new round while status is '$($state.status)'"
    }

    if (-not $Role) {
        $Role = $state.turn
    }

    if ($Role -ne $state.turn) {
        throw "State turn is '$($state.turn)' but requested '$Role'"
    }

    $bodyPath = Join-Path $ResolvedHandoffDir "$(Get-RoundFileName -Round $state.round -RoundRole $Role).body"
    if (Test-Path -LiteralPath $bodyPath) {
        throw "Body file already exists: $bodyPath"
    }

    $templatePath = Join-Path $PSScriptRoot "templates\round-$Role.md"
    if (Test-Path -LiteralPath $templatePath) {
        $templateLines = @(Get-Content -Encoding UTF8 -LiteralPath $templatePath)
        if ($templateLines.Count -gt 2) {
            $templateLines = $templateLines[3..($templateLines.Count - 1)]
        }
        $templateLines | Set-Content -Encoding UTF8 -LiteralPath $bodyPath
    } else {
        "# $Role round $($state.round)" | Set-Content -Encoding UTF8 -LiteralPath $bodyPath
    }

    Write-Output $bodyPath
}

function Wrap-RoundBody {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    $state = Read-State -ResolvedHandoffDir $ResolvedHandoffDir
    if ($state.status -ne "active") {
        throw "Cannot wrap while status is '$($state.status)'"
    }

    if (-not $Role) {
        $Role = $state.turn
    }

    if ($Role -ne $state.turn) {
        throw "State turn is '$($state.turn)' but requested '$Role'"
    }

    $resolvedBodyPath = if ($BodyPath) {
        Resolve-FullPath -Path $BodyPath
    } else {
        Join-Path $ResolvedHandoffDir "$(Get-RoundFileName -Round $state.round -RoundRole $Role).body"
    }

    if (-not (Test-Path -LiteralPath $resolvedBodyPath)) {
        throw "Missing body file: $resolvedBodyPath"
    }

    $roundPath = Get-RoundFilePath -ResolvedHandoffDir $ResolvedHandoffDir -Round $state.round -RoundRole $Role
    if (Test-Path -LiteralPath $roundPath) {
        throw "Refusing to overwrite existing round file: $roundPath"
    }

    $bodyLines = @(Get-Content -Encoding UTF8 -LiteralPath $resolvedBodyPath)
    $bodyVerdict = $null

    if (($bodyLines.Count -gt 0) -and ($bodyLines[0] -match "^VERDICT:\s*(APPROVED|REVISE|BLOCKED|-)\s*$")) {
        $bodyVerdict = $Matches[1]
        $bodyLines = if ($bodyLines.Count -gt 1) { @($bodyLines[1..($bodyLines.Count - 1)]) } else { @() }
    }

    if (($bodyLines.Count -gt 0) -and ($bodyLines[0] -match "^ROLE:\s*(codex|claude)\s*$")) {
        $bodyRole = $Matches[1]
        if ($bodyRole -ne $Role) {
            throw "Body ROLE says '$bodyRole' but expected '$Role': $resolvedBodyPath"
        }
        $bodyLines = if ($bodyLines.Count -gt 1) { @($bodyLines[1..($bodyLines.Count - 1)]) } else { @() }
    }

    $finalVerdict = if ($PSBoundParameters.ContainsKey("Verdict")) {
        $Verdict
    } elseif ($bodyVerdict) {
        $bodyVerdict
    } else {
        "-"
    }

    @("VERDICT: $finalVerdict", "ROLE: $Role", "") + $bodyLines |
        Set-Content -Encoding UTF8 -LiteralPath $roundPath

    Write-Output $roundPath
}

function Advance-HandoffState {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    $state = Read-State -ResolvedHandoffDir $ResolvedHandoffDir
    if ($state.status -ne "active") {
        Write-Output "No advance: status=$($state.status)"
        return
    }

    if ($state.round -gt $state.max_rounds) {
        $state.status = "capped"
        Write-State -ResolvedHandoffDir $ResolvedHandoffDir -State $state
        Write-Output "Capped: round=$($state.round) max_rounds=$($state.max_rounds)"
        return
    }

    if (-not $Role) {
        $Role = $state.turn
    }

    if ($Role -ne $state.turn) {
        throw "State turn is '$($state.turn)' but requested '$Role'"
    }

    $roundPath = Get-RoundFilePath -ResolvedHandoffDir $ResolvedHandoffDir -Round $state.round -RoundRole $Role
    $header = Read-RoundHeader -Path $roundPath -ExpectedRole $Role
    $roundVerdict = $header.Verdict

    Set-HistoryVerdict -State $state -Round $state.round -RoundRole $Role -RoundVerdict $roundVerdict
    $state.last_verdict = $roundVerdict

    if ($roundVerdict -eq "-") {
        $state.turn = Switch-HandoffRole -CurrentRole $Role
        Add-HistoryEntry -State $state -Round $state.round -RoundRole $state.turn
    } elseif ($roundVerdict -eq "APPROVED") {
        $state.status = "approved"
    } else {
        $state.round = [int]$state.round + 1
        $state.turn = Switch-HandoffRole -CurrentRole $Role
        if ($state.round -gt $state.max_rounds) {
            $state.status = "capped"
        } else {
            Add-HistoryEntry -State $state -Round $state.round -RoundRole $state.turn
        }
    }

    Write-State -ResolvedHandoffDir $ResolvedHandoffDir -State $state
    Write-Output "Advanced: round=$($state.round) turn=$($state.turn) status=$($state.status) verdict=$roundVerdict"
}

function Ensure-GitIdentity {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    & git -C $ResolvedHandoffDir config core.autocrlf false

    & git -C $ResolvedHandoffDir config user.name | Out-Null
    if ($LASTEXITCODE -ne 0) {
        & git -C $ResolvedHandoffDir config user.name "codex-handoff"
    }

    & git -C $ResolvedHandoffDir config user.email | Out-Null
    if ($LASTEXITCODE -ne 0) {
        & git -C $ResolvedHandoffDir config user.email "codex-handoff@local.invalid"
    }
}

function Commit-HandoffState {
    param([Parameter(Mandatory = $true)][string]$ResolvedHandoffDir)

    if (-not (Test-Path -LiteralPath (Join-Path $ResolvedHandoffDir ".git"))) {
        throw "Not a handoff git repository: $ResolvedHandoffDir"
    }

    Ensure-GitIdentity -ResolvedHandoffDir $ResolvedHandoffDir
    & git -C $ResolvedHandoffDir add -A
    if ($LASTEXITCODE -ne 0) {
        throw "git add failed"
    }

    & git -C $ResolvedHandoffDir diff --cached --quiet
    if ($LASTEXITCODE -eq 0) {
        Write-Output "No handoff changes to commit."
        return
    }

    $state = Read-State -ResolvedHandoffDir $ResolvedHandoffDir
    $commitRole = if ($Role) { $Role } else { $state.turn }
    $commitVerdict = if ($Verdict) { $Verdict } elseif ($state.last_verdict) { $state.last_verdict } else { "-" }
    $message = "round-$($state.round) | turn=$commitRole | verdict=$commitVerdict"

    & git -C $ResolvedHandoffDir commit -m $message
    if ($LASTEXITCODE -ne 0) {
        throw "git commit failed"
    }
}

$resolvedHandoffDir = Resolve-FullPath -Path $HandoffDir

switch ($Action) {
    "init" {
        Initialize-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
    }
    "new-round" {
        New-RoundBody -ResolvedHandoffDir $resolvedHandoffDir
    }
    "wrap" {
        Wrap-RoundBody -ResolvedHandoffDir $resolvedHandoffDir
    }
    "advance" {
        Advance-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
    }
    "commit" {
        Commit-HandoffState -ResolvedHandoffDir $resolvedHandoffDir
    }
    "set-review" {
        Set-PendingReviewFile -ResolvedHandoffDir $resolvedHandoffDir
    }
    "record-visible" {
        Record-VisibleHistory -ResolvedHandoffDir $resolvedHandoffDir
    }
    "submit-visible-review" {
        Submit-VisibleReviewState -ResolvedHandoffDir $resolvedHandoffDir
    }
    "finalize-visible" {
        Complete-VisibleClaudeTerminalState -ResolvedHandoffDir $resolvedHandoffDir
    }
    "validate-visible" {
        Assert-VisibleState -ResolvedHandoffDir $resolvedHandoffDir
    }
    "show" {
        Read-State -ResolvedHandoffDir $resolvedHandoffDir | ConvertTo-Json -Depth 20
    }
}
