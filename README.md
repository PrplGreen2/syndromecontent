# Syndrome content channel

Modified PvZH 1.65.27 asset bundles for Syndrome, built for content association 1.67.8.
Git holds the small manifest and tooling; the payload lives in the `content` GitHub Release.

## Client

```text
BaseUrl  = https://github.com/PrplGreen2/syndromecontent/releases/download/content
Manifest = GET <BaseUrl>/manifest.ini
Payload  = GET <BaseUrl>/<asset>      # size and sha256 checked against the manifest
```

## Publish

```powershell
# Put the cache-style bundle tree in content/ (every filename ends in _<version>).
.\tools\New-Manifest.ps1 -Bundles content -Version 202612130001 `
    -Baseline '293-<sha256-of-baseline.ini>'

# Optional: validate base names against the APK's AssetPathsManifest.
.\tools\Test-Manifest.ps1 -Manifest manifest.ini -VerifyFiles -Bundles content `
    -GameManifest 'D:\PvZH-Modding\Sprig\Sprig-main\work\AssetPathsManifest'

git add manifest.ini
git commit -m "Publish content 202612130001"
.\tools\Publish-Content.ps1 -Manifest manifest.ini -ContentRoot content `
    -Tag content -Repo PrplGreen2/syndromecontent
```

`gh` is required for `Publish-Content.ps1` and `-CheckRelease`. It is not installed by
default; install it and run `gh auth login`.

The `AssetPathsManifest` file is inside `input\Game.apk` at
`assets/AssetBundles/AssetPathsManifest`. Extract it once if you want base-name validation.

## Rules

- `version` must increase; clients ignore an older or equal manifest.
- `game` and `content` are hard gates; a mismatch is refused by the client.
- `moduleMin` protects clients with an older updater.
- `baseline` is copied from the APK build (`Bloom/Syndrome/module/content/baseline.ini`).
- Keep every bundle path ending in `_<version>`; `base` is the game bundle identity
  without that suffix. This matters for names such as `ui/pvp_tier_1`.
- Never delete old release assets; upload content-addressed assets first, then replace
  `manifest.ini` last. A bad manifest can be corrected by pointing back at old assets.
- Do not commit anything under `content/`; the manifest is the only artifact in git.

## Limits

- GitHub Releases: 2 GiB per asset, 1000 assets per release, no documented bandwidth cap.
- The rolling release tag is `content`; do not move clients to `latest`.
- The client downloads only hashes that differ from the APK baseline or the active
  generation, so a typical text/card update is a few MB.
