#requires -Version 5.1
Set-StrictMode -Version Latest

function Read-ContentManifest {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "manifest not found: $Path" }

    $meta = [ordered]@{}
    $bundles = New-Object System.Collections.Generic.List[object]
    $lineNo = 0

    foreach ($raw in Get-Content -LiteralPath $Path) {
        $lineNo++
        $line = $raw.Trim()
        if ($line -eq '' -or $line.StartsWith('#')) { continue }

        if ($line -match '^([A-Za-z][A-Za-z0-9_]*)=(.*)$') {
            $key = $Matches[1]
            $value = $Matches[2].Trim()
            if ($meta.Contains($key)) { throw "line ${lineNo}: duplicate key '$key'" }
            $meta[$key] = $value
            continue
        }

        $parts = @($line -split '\s+')
        if ($parts.Count -ne 6 -or $parts[0] -ne 'bundle') {
            throw "line ${lineNo}: expected 'bundle <path> <size> <sha256> <base> <asset>'"
        }

        $bundles.Add([pscustomobject]@{
            Line     = $lineNo
            Path     = $parts[1]
            SizeText = $parts[2]
            Sha256   = $parts[3].ToLowerInvariant()
            Base     = $parts[4]
            Asset    = $parts[5]
        })
    }

    [pscustomobject]@{
        Meta    = $meta
        Bundles = $bundles.ToArray()
        Path    = (Resolve-Path -LiteralPath $Path).Path
    }
}

function Test-SafeRelativePath {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    if ($Value.Length -gt 240) { return $false }
    if ($Value.Contains('\') -or $Value.Contains(':')) { return $false }
    if ($Value.StartsWith('/') -or $Value.StartsWith('.')) { return $false }
    foreach ($segment in $Value.Split('/')) {
        if ($segment -eq '' -or $segment -eq '.' -or $segment -eq '..') { return $false }
    }
    return ($Value -match '^[A-Za-z0-9_./-]+$')
}

function Get-BundleBase {
    param([string]$Path)
    if ($Path -notmatch '_[0-9]+$') { return $null }
    return ($Path -replace '_[0-9]+$', '')
}

function Get-ContentAssetName {
    param([string]$Path, [string]$Sha256)
    return (($Path -replace '/', '__') + '__' + $Sha256.Substring(0, 12))
}

function Get-ContentSha256 {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Test-ContentManifest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Manifest,
        [string]$Bundles = '',
        [string]$GameManifest = '',
        [switch]$VerifyFiles
    )

    $errors = New-Object System.Collections.Generic.List[string]
    $warnings = New-Object System.Collections.Generic.List[string]
    $meta = $Manifest.Meta
    $entries = @($Manifest.Bundles)

    foreach ($key in @('format', 'version', 'game', 'content', 'moduleMin')) {
        if (-not $meta.Contains($key) -or [string]::IsNullOrWhiteSpace($meta[$key])) {
            $errors.Add("missing required key: $key")
        }
    }

    if ($meta.Contains('format') -and $meta['format'] -ne '1') {
        $errors.Add("unsupported format: $($meta['format']) (expected 1)")
    }

    if ($meta.Contains('version')) {
        $version = 0L
        if (-not [long]::TryParse($meta['version'], [ref]$version) -or $version -le 0) {
            $errors.Add("version must be a positive integer: $($meta['version'])")
        }
    }

    if ($meta.Contains('moduleMin')) {
        $moduleMin = 0
        if (-not [int]::TryParse($meta['moduleMin'], [ref]$moduleMin) -or $moduleMin -lt 0) {
            $errors.Add("moduleMin must be a non-negative integer: $($meta['moduleMin'])")
        }
    }

    if ($meta.Contains('baseline') -and $meta['baseline'] -ne '' -and
        $meta['baseline'] -notmatch '^\d+-[0-9a-f]{64}$') {
        $errors.Add("baseline must be <apkVersionCode>-<sha256>: $($meta['baseline'])")
    }

    if ($entries.Count -eq 0) { $errors.Add('manifest has no bundle lines') }
    if ($entries.Count -gt 1000) { $errors.Add("too many assets: $($entries.Count) (max 1000)") }

    $paths = @{}
    $bases = @{}
    $assets = @{}

    foreach ($b in $entries) {
        $label = "line $($b.Line) ($($b.Path))"

        if (-not (Test-SafeRelativePath $b.Path)) {
            $errors.Add("$label has an unsafe path")
            continue
        }

        $base = Get-BundleBase $b.Path
        if (-not $base) {
            $errors.Add("$label must end in _<version>")
            continue
        }
        if ($b.Base -ne $base) {
            $errors.Add("$label declares base '$($b.Base)' but path implies '$base'")
        }

        $size = 0L
        if (-not [long]::TryParse($b.SizeText, [ref]$size) -or $size -le 0) {
            $errors.Add("$label has an invalid size '$($b.SizeText)'")
        }

        if ($b.Sha256 -notmatch '^[0-9a-f]{64}$') {
            $errors.Add("$label has an invalid sha256")
            continue
        }

        $expectedAsset = Get-ContentAssetName $b.Path $b.Sha256
        if ($b.Asset -ne $expectedAsset) {
            $errors.Add("$label asset should be '$expectedAsset'")
        }
        if ($b.Asset.Length -gt 200 -or $b.Asset -notmatch '^[A-Za-z0-9_.-]+$') {
            $errors.Add("$label has an invalid asset name")
        }

        if ($paths.ContainsKey($b.Path)) { $errors.Add("$label duplicates a path") }
        else { $paths[$b.Path] = $true }

        if ($bases.ContainsKey($base)) { $errors.Add("$label duplicates base '$base'") }
        else { $bases[$base] = $b.Path }

        if ($assets.ContainsKey($b.Asset)) { $errors.Add("$label duplicates asset '$($b.Asset)'") }
        else { $assets[$b.Asset] = $b.Path }
    }

    if ($GameManifest) {
        if (-not (Test-Path -LiteralPath $GameManifest -PathType Leaf)) {
            $errors.Add("game manifest not found: $GameManifest")
        }
        else {
            try {
                $game = Get-Content -Raw -LiteralPath $GameManifest | ConvertFrom-Json
                if (-not $game.BundleNameToDetails) {
                    $errors.Add('game manifest has no BundleNameToDetails')
                }
                else {
                    $names = @($game.BundleNameToDetails.PSObject.Properties | ForEach-Object { $_.Name })
                    foreach ($base in $bases.Keys) {
                        if ($names -notcontains $base) {
                            $errors.Add("base not in AssetPathsManifest: $base")
                        }
                    }
                }
            }
            catch {
                $errors.Add("could not read game manifest: $($_.Exception.Message)")
            }
        }
    }

    if ($VerifyFiles) {
        if (-not $Bundles) {
            $errors.Add('-VerifyFiles requires -Bundles')
        }
        elseif (-not (Test-Path -LiteralPath $Bundles -PathType Container)) {
            $errors.Add("bundle root not found: $Bundles")
        }
        else {
            $root = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $Bundles).Path)
            $root = $root.TrimEnd([char[]]@('\', '/'))
            $rootPrefix = $root + [string][IO.Path]::DirectorySeparatorChar

            foreach ($b in $entries) {
                $local = [IO.Path]::GetFullPath((Join-Path $root $b.Path))
                if (-not $local.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                    $errors.Add("path escapes bundle root: $($b.Path)")
                    continue
                }
                if (-not (Test-Path -LiteralPath $local -PathType Leaf)) {
                    $errors.Add("missing file: $($b.Path)")
                    continue
                }

                $info = Get-Item -LiteralPath $local
                $size = 0L
                if ([long]::TryParse($b.SizeText, [ref]$size) -and $info.Length -ne $size) {
                    $errors.Add("size mismatch: $($b.Path)")
                }

                if ((Get-ContentSha256 $local) -ne $b.Sha256) {
                    $errors.Add("sha256 mismatch: $($b.Path)")
                }
            }
        }
    }

    [pscustomobject]@{
        Errors   = $errors.ToArray()
        Warnings = $warnings.ToArray()
        Meta     = $meta
        Bundles  = $entries
    }
}
