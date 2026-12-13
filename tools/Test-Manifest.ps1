#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Manifest = 'manifest.ini',
    [string]$Bundles = '',
    [string]$GameManifest = '',
    [switch]$SchemaOnly,
    [switch]$VerifyFiles,
    [switch]$CheckRelease,
    [string]$Tag = 'content',
    [string]$Repo = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'ManifestCommon.ps1')

if (-not (Test-Path -LiteralPath $Manifest -PathType Leaf)) {
    throw "manifest not found: $Manifest"
}

$m = Read-ContentManifest -Path $Manifest
$verify = $VerifyFiles -and -not $SchemaOnly
$gameArg = if ($SchemaOnly) { '' } else { $GameManifest }

$check = Test-ContentManifest -Manifest $m -Bundles $Bundles -GameManifest $gameArg -VerifyFiles:$verify

if ($check.Warnings.Count -gt 0) {
    $check.Warnings | ForEach-Object { Write-Warning $_ }
}

if ($check.Errors.Count -gt 0) {
    $check.Errors | ForEach-Object { Write-Host "error: $_" -ForegroundColor Red }
    Write-Host ("manifest: {0} error(s)" -f $check.Errors.Count)
    exit 1
}

if ($CheckRelease) {
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
        throw 'gh CLI is required for -CheckRelease'
    }
    if (-not $Repo) { $Repo = $env:GH_REPO }
    if (-not $Repo) { throw '-Repo or GH_REPO is required for -CheckRelease' }

    $json = gh release view $Tag --repo $Repo --json assets 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $json) {
        throw "release '$Tag' not found in $Repo"
    }

    $release = $json | ConvertFrom-Json
    $have = @()
    if ($release.assets) { $have = @($release.assets | ForEach-Object { $_.name }) }

    $missing = @($m.Bundles | Where-Object { $have -notcontains $_.Asset })
    if ($missing.Count -gt 0) {
        $missing | ForEach-Object { Write-Host "error: missing release asset: $($_.Asset)" -ForegroundColor Red }
        Write-Host ("release: {0} missing asset(s)" -f $missing.Count)
        exit 1
    }

    Write-Host "release '$Tag': all $($m.Bundles.Count) assets present"
}

Write-Host ("manifest OK: {0} bundles, version {1}, game {2}, content {3}" -f `
    $m.Bundles.Count, $m.Meta['version'], $m.Meta['game'], $m.Meta['content'])
exit 0
