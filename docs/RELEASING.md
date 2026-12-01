# Releasing

1. Update `VERSION` and add a `## x.y.z` section to `CHANGELOG.md`. Merge to main.
2. Build main with `./build.sh` and look at the panel, Settings and About once in English and once in German (`open build/EasyVolume.app --args -AppleLanguages "(de)"`; quit between runs). Every label should be in that language and nothing cut off. The tests check that every string is translated, not how it renders. In Settings, turn on automatic update checks, quit and relaunch to see it stays on, and run Check for Updates… once (it should say you're up to date).
3. Tag the merge commit `vx.y.z` and push the tag. `.github/workflows/release.yml` tests, builds, signs with Developer ID, notarizes, staples, writes `appcast.xml` and publishes a GitHub Release with the ZIP and the appcast. It is marked "latest", which is where the app's `SUFeedURL` (`releases/latest/download/appcast.xml`) points, so users get the update from then on.

`CFBundleShortVersionString` comes from `VERSION`; `CFBundleVersion` is the commit count (`git rev-list --count HEAD`), which Sparkle compares, so it grows with every release. build.sh refuses a shallow clone (the release workflow checks out with `fetch-depth: 0`). `BUILD_NUMBER` overrides it, for example when building from a source archive.

The workflow uses the `release` environment. Restrict it to `v*` tags (Settings → Environments → release → Deployment branches and tags) and store the secrets there, so branch workflows can't read them.

## Secrets and variables (in the `release` environment)

Same names as EasyLauncher, so `EasyLauncher/Scripts/set-apple-secrets.sh` can set the Apple ones.

| Name | Kind | What |
|---|---|---|
| `APPLE_CERTIFICATE` | secret | Developer ID Application certificate with its key, as a base64 `.p12` |
| `APPLE_CERTIFICATE_PASSWORD` | secret | the `.p12` password |
| `APPLE_SIGNING_IDENTITY` | secret | e.g. `Developer ID Application: Name (TEAMID)` |
| `APPLE_API_KEY` | secret | App Store Connect API key ID (for notarytool) |
| `APPLE_API_ISSUER` | secret | its issuer ID |
| `APPLE_API_KEY_P8` | secret | the `.p8` file's text |
| `SPARKLE_PRIVATE_KEY` | secret | Sparkle EdDSA private key (`generate_keys -x`); never commit it |
| `SPARKLE_PUBLIC_KEY` | variable | its public key, unless `Resources/sparkle-public-key.txt` is committed |
| `EASYKIT_TOKEN` | secret | read access to EasyKit, only while that repository is private |

The public key in a shipped app can't change: an update signed with another key is refused. Keep a backup of the private key.

## Locally

```sh
./build.sh --release                    # needs NOTARY_PROFILE (xcrun notarytool store-credentials) and the Sparkle keys
./build.sh --release --local            # same, without notarization, for testing; refused in CI
```

Every release build checks the app as it comes out of the final ZIP (`codesign --verify --deep --strict`, `stapler validate`, `spctl`) and verifies the appcast's signature against the app's `SUPublicEDKey` with `Scripts/verify-appcast.swift`.
