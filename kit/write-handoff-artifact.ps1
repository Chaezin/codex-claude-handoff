[CmdletBinding(DefaultParameterSetName = "Content")]
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectDir,

    [Parameter(Mandatory = $true)]
    [string]$ArtifactPath,

    [Parameter(Mandatory = $true, ParameterSetName = "Content")]
    [AllowEmptyString()]
    [string]$Content,

    [Parameter(Mandatory = $true, ParameterSetName = "Base64")]
    [string]$ContentBase64,

    [Parameter(Mandatory = $true, ParameterSetName = "Stdin")]
    [switch]$FromStdin
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Resolve-FullPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    return [System.IO.Path]::GetFullPath($Path)
}

function Assert-DirectHandoffArtifactPath {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedHandoffDir,
        [Parameter(Mandatory = $true)][string]$CandidatePath
    )

    $targetPath = if ([System.IO.Path]::IsPathRooted($CandidatePath)) {
        Resolve-FullPath -Path $CandidatePath
    } else {
        Resolve-FullPath -Path (Join-Path $ResolvedHandoffDir $CandidatePath)
    }

    $targetParent = Resolve-FullPath -Path (Split-Path -Parent $targetPath)
    if (-not [string]::Equals($targetParent, $ResolvedHandoffDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "ArtifactPath must be a direct file inside .handoff: $CandidatePath"
    }

    $leaf = Split-Path -Leaf $targetPath
    if ([string]::IsNullOrWhiteSpace($leaf)) {
        throw "ArtifactPath must include a file name."
    }
    if ($leaf.StartsWith(".", [System.StringComparison]::Ordinal)) {
        throw "ArtifactPath must not target hidden or git-control files: $leaf"
    }

    return $targetPath
}

$resolvedProjectDir = Resolve-FullPath -Path $ProjectDir
$resolvedHandoffDir = Resolve-FullPath -Path (Join-Path $resolvedProjectDir ".handoff")
if (-not (Test-Path -LiteralPath $resolvedHandoffDir -PathType Container)) {
    throw "Handoff directory does not exist: $resolvedHandoffDir"
}

$targetPath = Assert-DirectHandoffArtifactPath -ResolvedHandoffDir $resolvedHandoffDir -CandidatePath $ArtifactPath
if (Test-Path -LiteralPath $targetPath -PathType Container) {
    throw "ArtifactPath points to a directory, not a file: $targetPath"
}

$text = switch ($PSCmdlet.ParameterSetName) {
    "Content" { $Content }
    "Base64" { [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($ContentBase64)) }
    "Stdin" { [Console]::In.ReadToEnd() }
}

Set-Content -Encoding UTF8 -LiteralPath $targetPath -Value $text -NoNewline
Write-Output $targetPath
