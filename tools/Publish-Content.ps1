#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Manifest = 'manifest.ini',
    [string]$ContentRoot = 'content',
    [string]$Tag = 'content',
    [string]$Repo = '',
    [switch]$DryRun,
    [switch]$CreateRelease,
    [switch]$SkipVerify,
    [switch]$SkipManifest,
    [switch]$ReplaceAssets
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ManifestCommon.ps1')

function Invoke-Gh {
    param([Parameter(Mandatory)][string[]]$GhArguments)
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $code = 1
    try {
        $lines = & gh @GhArguments 2>&1
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $old
    }
    [pscustomobject]@{
        ExitCode = $code
        Output   = ((@($lines) | ForEach-Object { "$_" }) -join [Environment]::NewLine).Trim()
    }
}

if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
    throw 'gh CLI not found. Install it, then run: gh auth login'
}
if (-not (Test-Path -LiteralPath $Manifest -PathType Leaf)) {
    throw "manifest not found: $Manifest"
}

$m = Read-ContentManifest -Path $Manifest
$manifestFull = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Manifest)

if (-not $Repo) {
    $Repo = $env:GH_REPO
    if (-not $Repo -and (Get-Command git -ErrorAction SilentlyContinue)) {
        $old = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $url = (git remote get-url origin 2>$null) } finally { $ErrorActionPreference = $old }
        if ($url -and $url -match 'github\.com[:/]([^/]+)/(.+?)(?:\.git)?$') {
            $Repo = "$($Matches[1])/$($Matches[2])"
        }
    }
}
if (-not $Repo) {
    throw 'GitHub repository not set. Use -Repo owner/name or set GH_REPO.'
}

if (-not $SkipVerify) {
    $check = Test-ContentManifest -Manifest $m -Bundles $ContentRoot -VerifyFiles
    if ($check.Errors.Count -gt 0) {
        $check.Errors | ForEach-Object { Write-Host "error: $_" -ForegroundColor Red }
        throw 'manifest verification failed'
    }
}

$view = Invoke-Gh @('release', 'view', $Tag, '--repo', $Repo, '--json', 'assets')
$releaseJson = $view.Output
if ($view.ExitCode -ne 0 -or -not $releaseJson) {
    if (-not $CreateRelease) {
        throw ("release '$Tag' does not exist. Create it first:`n" +
               "  gh release create $Tag --repo $Repo --title 'Syndrome content' --notes 'Content channel' --latest=false")
    }
    if ($DryRun) {
        Write-Host "would create release '$Tag' in $Repo"
    }
    else {
        $created = Invoke-Gh @('release', 'create', $Tag, '--repo', $Repo,
            '--title', 'Syndrome content', '--notes', 'Content channel', '--latest=false')
        if ($created.ExitCode -ne 0) {
            throw "could not create release '$Tag': $($created.Output)"
        }
    }
    $releaseJson = '{"assets":[]}'
}

$release = $releaseJson | ConvertFrom-Json
$existing = @{}
if ($release.assets) {
    foreach ($asset in @($release.assets)) { $existing[$asset.name] = $true }
}

$root = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $ContentRoot).Path)
$root = $root.TrimEnd([char[]]@('\', '/'))
$rootPrefix = $root + [string][IO.Path]::DirectorySeparatorChar

$repoRoot = Split-Path -Parent $PSScriptRoot
$staging = Join-Path $repoRoot 'work\release-assets'
if (-not $DryRun) {
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $staging | Out-Null
}

$index = 0
$uploaded = 0
$skipped = 0

foreach ($b in $m.Bundles) {
    $index++

    if ($existing.ContainsKey($b.Asset) -and -not $ReplaceAssets) {
        $skipped++
        continue
    }

    $local = [IO.Path]::GetFullPath((Join-Path $root $b.Path))
    if (-not $local.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "path escapes content root: $($b.Path)"
    }
    if (-not (Test-Path -LiteralPath $local -PathType Leaf)) {
        throw "missing local bundle: $local"
    }

    if ($DryRun) {
        Write-Host "[$index/$($m.Bundles.Count)] would upload $($b.Path) -> $($b.Asset)"
        continue
    }

    if ($existing.ContainsKey($b.Asset)) {
        $deleted = Invoke-Gh @('release', 'delete-asset', $Tag, $b.Asset, '--repo', $Repo, '--yes')
        if ($deleted.ExitCode -ne 0) { throw "could not replace asset $($b.Asset): $($deleted.Output)" }
    }

    $staged = Join-Path $staging $b.Asset
    if (Test-Path -LiteralPath $staged) { Remove-Item -LiteralPath $staged -Force }
    try {
        New-Item -ItemType HardLink -Path $staged -Target $local | Out-Null
    }
    catch {
        Copy-Item -LiteralPath $local -Destination $staged -Force
    }
    if (-not (Test-Path -LiteralPath $staged -PathType Leaf)) {
        throw "could not stage asset: $($b.Asset)"
    }

    Write-Host "[$index/$($m.Bundles.Count)] upload $($b.Asset)"
    $upload = Invoke-Gh @('release', 'upload', $Tag, $staged, '--repo', $Repo)
    if ($upload.ExitCode -ne 0) { throw "upload failed: $($b.Asset): $($upload.Output)" }
    $uploaded++
}

if (-not $SkipManifest) {
    if ($DryRun) {
        Write-Host "would upload manifest $Manifest"
    }
    else {
        $manifestUpload = Invoke-Gh @('release', 'upload', $Tag, $manifestFull, '--clobber', '--repo', $Repo)
        if ($manifestUpload.ExitCode -ne 0) { throw "manifest upload failed: $($manifestUpload.Output)" }
    }
}

if (-not $DryRun) {
    $missing = @()
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $afterView = Invoke-Gh @('release', 'view', $Tag, '--repo', $Repo, '--json', 'assets')
        if ($afterView.ExitCode -ne 0 -or -not $afterView.Output) {
            throw "could not verify release: $($afterView.Output)"
        }
        $afterJson = $afterView.Output

        $after = $afterJson | ConvertFrom-Json
        $have = @{}
        if ($after.assets) {
            foreach ($asset in @($after.assets)) { $have[$asset.name] = $true }
        }

        $missing = @($m.Bundles | Where-Object { -not $have.ContainsKey($_.Asset) })
        if ($missing.Count -eq 0) { break }
        if ($attempt -lt 3) { Start-Sleep -Seconds 1 }
    }

    if ($missing.Count -gt 0) {
        $missing | ForEach-Object { Write-Host "missing: $($_.Asset)" -ForegroundColor Red }
        throw "$($missing.Count) asset(s) missing after upload"
    }

    Write-Host ("published {0} new asset(s), {1} already present" -f $uploaded, $skipped)
    Write-Host "manifest: https://github.com/$Repo/releases/download/$Tag/manifest.ini"
}
exit 0
