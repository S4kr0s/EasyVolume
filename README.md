# EasyVolume

A menu bar app for macOS that works like the Windows volume mixer:

- **Per-app volume**, 0–200% (100% is the default). Apps at 100% with no limiter are never touched.
- **Per-app limiter**: the waveform button on a row turns on a peak limiter. "Limit at" sets the ceiling (−40…0 dBFS). Quiet sounds pass through unchanged, and anything louder is held at the ceiling. The orange mark on the meter shows the ceiling, and the orange number shows how much the limiter is currently turning the app down.
- **Discord channel view** (optional, off by default): everyone in your current voice channel, the volume you set for them in Discord, who is speaking, and a level meter. Read-only, so nothing in Discord is changed.

Requires macOS 15 or later on an Apple Silicon Mac. It uses Core Audio process taps, so no audio driver needs to be installed. English and German.

## Build & run

```sh
./build.sh                 # → build/EasyVolume.app (signed with your Apple Development identity)
open build/EasyVolume.app
```

Click the menu bar icon to open the mixer. Double-clicking EasyVolume in Finder while it is running also toggles the panel.

The first time an app is adjusted, macOS asks for **System Audio Recording** permission. Allow it, because the app can't change other apps' volume without it. Until it is allowed, EasyVolume leaves every app alone; if you denied it, the mixer shows a button that opens the right page in System Settings. To keep it permanently, copy `build/EasyVolume.app` to `/Applications` and enable "Launch at login" in the menu.

## How it works

For each app that isn't at default settings, the app creates a private process tap. The tap mutes the app's direct output and passes its audio in. The app applies volume and limiting, then plays the result on the current output device. Helper processes are grouped under their owning app: Discord's "Helper (Renderer)", Safari's WebKit processes, and so on. When the default output device changes, all taps are rebuilt. Taps belong to this process, so if it quits or crashes, every app goes back to normal output immediately.

## Discord channel view

Turn it on under Settings → Advanced → Show Discord voice channel. [docs/DISCORD.md](docs/DISCORD.md) has the setup steps.

EasyVolume reads your current voice channel from Discord's local RPC API (read-only) and shows each person with the volume you set for them in Discord. A green ring shows who is speaking.

Discord sends everyone to macOS as one mixed stream, so the app can't measure people separately. Instead, each person's meter shows Discord's overall level while that person is speaking. If two people talk at once, both meters show the same level. To get this level, the app measures Discord's audio without modifying it, unless you've changed Discord's row in the mixer.

Setup (one time): create an application at https://discord.com/developers/applications. Under OAuth2, add the redirect `http://localhost`. Paste the Client ID and Client Secret into the Discord section of the menu, click Save & Connect, then click Authorize in Discord. The client secret and tokens are stored in your Keychain.

## Privacy

No telemetry, no analytics. The only network traffic is the update check against this repository's GitHub Releases on github.com, which serves the files from release-assets.githubusercontent.com (without system profiling) and, only if you turn on the Discord view, discord.com (OAuth token exchange) and cdn.discordapp.com (avatars). Discord credentials stay in your Keychain; audio never leaves your Mac.

## Debugging

`VM_DEBUG=1` logs discovered apps and per-tap levels every second:

```sh
open -n --env VM_DEBUG=1 --stdout /tmp/vm.log build/EasyVolume.app
```

## License

GPL-3.0, see [LICENSE](LICENSE). Third-party components: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
