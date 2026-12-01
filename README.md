![EasyVolume](docs/images/banner.jpg)

# EasyVolume

A per-app volume mixer and peak limiter for the macOS menu bar — no audio driver required.

macOS gives you one volume slider for the whole system. If a game is too loud, a browser tab blasts over your music, or someone in voice chat peaks your headphones, you have to dig through each app's own settings. EasyVolume puts a slider and an optional peak limiter for every app right in your menu bar, using Apple's built-in Core Audio process taps.

![EasyVolume menu bar panel showing per-app volume sliders for Music, Steam, Discord and Safari, with the optional Discord voice channel section below](docs/images/1-panel.jpg)

## What it does

- **Per-app volume (0–200%):** Turn apps down, mute them, or boost quiet ones up to 200%. Apps left at 100% with no limiter are never touched.
- **Per-app peak limiter:** Click the waveform button on any row to cap loud peaks (−40 to 0 dBFS). Quiet audio passes through unchanged; louder peaks are held at the ceiling, with the orange number showing how much the limiter is turning the app down right now.
- **Grouped by app:** Helper processes (like Discord's renderer or Safari's WebKit processes) are grouped under their owning app, and right-clicking a slider lets you reset an app back to default.
- **No driver, no cleanup:** Uses Core Audio process taps directly. Switching headphones or speakers rebuilds taps automatically, and if EasyVolume quits or crashes, every app returns to normal output immediately.
- **Optional Discord voice channel view:** An advanced, opt-in feature (off by default) that shows who is in your current Discord voice channel, the volume you set for them in Discord, and who is speaking. Read-only — nothing in Discord is changed.
- **English and German:** Follows your macOS language setting.

![Close-up of app rows in EasyVolume, with Steam's peak limiter set to -9.0 dB and showing live gain reduction in orange](docs/images/2-apps.jpg)
*The per-app peak limiter on Steam, holding loud peaks at the chosen ceiling and showing live gain reduction in orange.*

![Close-up of the optional Discord voice channel section showing the connected 'Game night' channel and three members with their Discord volumes](docs/images/3-discord.jpg)
*The optional, read-only Discord voice channel view (off by default; see [docs/DISCORD.md](docs/DISCORD.md) for setup).*

## Download & install

1. Download `EasyVolume-1.0.0.zip` from the [latest release](https://github.com/S4kr0s/EasyVolume/releases/latest).
2. Unzip it and move `EasyVolume.app` into `/Applications`.
3. Open EasyVolume and click the sliders icon in the menu bar (double-clicking EasyVolume in Finder while it is running also toggles the panel).

EasyVolume is signed with an Apple Developer ID and notarized, so it opens without Gatekeeper warnings. You can enable **Launch at login** in Settings.

### System Audio Recording permission

The first time you change an app's volume or turn on a limiter, macOS asks for **System Audio Recording** (audio capture) permission. That is the permission Core Audio process taps require so EasyVolume can adjust an app's audio before sending it to your speakers or headphones.

Nothing is recorded, saved to disk, or sent over the network. Until you allow it, EasyVolume leaves every app alone; if you denied it earlier, the mixer shows a button that opens the right page in System Settings.

## Requirements

- macOS 15 (Sequoia) or later
- Apple Silicon Mac
- No virtual audio driver or kernel extension needed

## Updates

EasyVolume checks GitHub Releases for new versions via Sparkle and offers updates right inside the app. You can also check manually at any time via **Check for Updates…** in the app menu or Settings.

## Discord voice channel view (optional)

The Discord section is an advanced, opt-in feature and is off by default. It connects to your local Discord client over IPC to read your current voice channel, exchanges an OAuth token with `discord.com` (`/api/oauth2/token`), and loads avatars from `cdn.discordapp.com`.

Because EasyVolume is open source, it cannot ship a Discord client secret, so enabling this feature requires creating your own free Discord application (Client ID and Client Secret). Your secret and tokens are stored in the macOS Keychain. See [docs/DISCORD.md](docs/DISCORD.md) for step-by-step setup and removal instructions.

## FAQ & troubleshooting

**Do apps at 100% get processed?**
No. Any app left at 100% with its limiter turned off is never tapped or modified.

**I denied System Audio Recording permission, and sliders don't change volume.**
Open EasyVolume and click **Open System Settings** in the banner at the top of the panel, then allow EasyVolume under System Audio Recording. Apps keep playing normally until permission is granted.

**What happens if EasyVolume quits or crashes?**
Process taps belong to the EasyVolume process. If it exits for any reason, macOS immediately restores every app to normal direct output.

**What happens when I switch headphones or speakers?**
When your default output device changes, EasyVolume automatically rebuilds its active taps on the new device.

**Why do two people talking at the same time in Discord show the same meter level?**
Discord sends everyone in a voice channel to macOS as one mixed audio stream, so EasyVolume cannot measure individuals separately. Each speaking person's meter shows Discord's overall level while they talk.

## Building from source

Requires macOS 15+ on Apple Silicon and Xcode (Swift 6 toolchain).

```sh
./build.sh                 # builds build/EasyVolume.app (signed with your Apple Development identity)
open build/EasyVolume.app
```

Run the test suite with:

```sh
swift test
```

Signing with a stable identity matters because macOS ties the System Audio Recording permission to the app's signature — ad-hoc builds re-prompt after every rebuild. For release builds (`./build.sh --release`), see [docs/RELEASING.md](docs/RELEASING.md).

### How it works

For each app that is not at default settings, EasyVolume creates a private Core Audio process tap that mutes the app's direct output, routes its audio through EasyVolume's volume and peak-limiter DSP, and plays the result on the current default output device.

For debugging, launch with `VM_DEBUG=1` to log discovered apps and per-tap levels every second:

```sh
open -n --env VM_DEBUG=1 --stdout /tmp/vm.log build/EasyVolume.app
```

## Privacy

No telemetry, no accounts, and no analytics. Audio never leaves your Mac and is never written to disk.

Without the Discord feature enabled, EasyVolume makes no network requests besides checking GitHub Releases for updates (`github.com` and `release-assets.githubusercontent.com`, without system profiling). If you opt into the Discord voice channel view, it also contacts `discord.com` (`/api/oauth2/token`) and `cdn.discordapp.com` (avatars).

## Credits, support & license

Made by Sakros — [sakros.de](https://sakros.de).

Built with [Sparkle](https://github.com/sparkle-project/Sparkle) and [EasyKit](https://github.com/S4kr0s/EasyKit). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for third-party licenses.

<!-- Support: add GitHub Sponsors and Ko-fi links here once they exist. -->

Licensed under the **GNU General Public License v3.0** — see [LICENSE](LICENSE).

*Discord is a trademark of Discord Inc. EasyVolume is not affiliated with, endorsed by, or sponsored by Discord Inc.*

---

Part of the **Easy apps** by Sakros: [EasyMove](https://github.com/S4kr0s/EasyMove) · [EasyVolume](https://github.com/S4kr0s/EasyVolume) · [EasyDisplaySwitcher](https://github.com/S4kr0s/EasyDisplaySwitcher) · [EasyVirtualAudio](https://github.com/S4kr0s/EasyVirtualAudio) · [EasyMacDSP](https://github.com/S4kr0s/EasyMacDSP) · [EasyUnquarantine](https://github.com/S4kr0s/EasyUnquarantine) · [EasyLauncher](https://github.com/S4kr0s/EasyLauncher) · [EasyKit](https://github.com/S4kr0s/EasyKit)
