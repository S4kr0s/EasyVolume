![EasyVolume](docs/images/banner.jpg)

# EasyVolume

A volume slider and peak limiter for every app, right in the menu bar. No audio driver needed.

macOS gives you one volume slider for the whole system. When a game is too loud, a browser tab drowns
out your music or someone in voice chat peaks your headphones, you have to dig through each app's own
settings. EasyVolume puts a slider and an optional peak limiter for every app that plays sound into
the menu bar, using the Core Audio process taps built into macOS.

![EasyVolume's menu bar panel with volume sliders for Music, Steam, Discord and Safari, and the Discord voice channel below](docs/images/1-panel.jpg)

## Features

- **Volume per app (0–200%)**: turn apps down, mute them, or boost quiet ones up to 200%. Apps left at
  100% with no limiter are never touched.
- **Peak limiter per app**: the waveform button on a row caps loud peaks (−40 to 0 dBFS). Quiet audio
  passes unchanged; the orange number shows how much the limiter is turning the app down right now.
- **Grouped by app**: helper processes (Discord's renderer, Safari's WebKit processes) are grouped
  under their app. Right-click a row to reset its volume to 100% or reset everything.
- **No driver, nothing to clean up**: switching headphones or speakers rebuilds the taps
  automatically, and if EasyVolume quits or crashes, every app goes straight back to normal output.
- **Discord voice channel (optional, off by default)**: shows who is in your current Discord voice
  channel, the volume you set for them in Discord, and who is speaking. Read-only, nothing in Discord
  changes.

![App rows in EasyVolume with Steam's peak limiter set to −9 dB and live gain reduction in orange](docs/images/2-apps.jpg)
*The peak limiter on Steam holds loud peaks at the ceiling and shows the gain reduction in orange.*

![The Discord voice channel section, connected to "Game night" with three members and their Discord volumes](docs/images/3-discord.jpg)
*The optional, read-only Discord voice channel view. Setup: [docs/DISCORD.md](docs/DISCORD.md).*

![EasyVolume Settings with Launch at login, Updates and the Advanced section](docs/images/4-settings.jpg)
*Settings: Launch at login, updates, and the Discord switch under Advanced.*

## Download & install

1. Download `EasyVolume-<version>.zip` from the [latest release](https://github.com/S4kr0s/EasyVolume/releases/latest).
2. Unzip it, move **EasyVolume.app** to `/Applications` and open it. It is signed with an Apple
   Developer ID and notarized, so macOS opens it without warnings.
3. Click the sliders icon in the menu bar to open the mixer. Opening EasyVolume again from Finder or
   Launchpad while it runs also opens the panel.
4. **First launch:** none. The first time you change an app's volume or turn on a limiter, macOS asks
   for **System Audio Recording**. Core Audio process taps need it so EasyVolume can change an app's
   audio before it reaches your speakers. Nothing is recorded, saved or sent anywhere. Until you allow
   it, EasyVolume leaves every app alone; if you denied it, the panel shows an **Open System Settings**
   button.

You can turn on **Launch at login** in Settings.

### Requirements

- macOS 15 Sequoia or later, Apple Silicon
- No virtual audio driver or kernel extension
- English and German

### Updates

EasyVolume updates itself with [Sparkle](https://sparkle-project.org). On the second launch it asks
once whether to check for updates automatically. **Check for Updates…** and the switch for automatic
checks are in the **Updates** section of Settings (the gear in the panel).

## Privacy

EasyVolume has no accounts, analytics or telemetry. Audio never leaves your Mac and is never written
to disk.

It contacts only these servers:

| Server | When | Why |
| --- | --- | --- |
| `github.com` | Update check (can be turned off) | Reads `appcast.xml` from the latest release |
| `release-assets.githubusercontent.com` | When you install an update | Downloads the update |
| `discord.com` | Only with the Discord view turned on | Exchanges an OAuth token (`/api/oauth2/token`) |
| `cdn.discordapp.com` | Only with the Discord view turned on | Loads avatars |

The Discord view also talks to the Discord app on your Mac over its local IPC socket. Because
EasyVolume is open source it can't ship a Discord client secret, so the view needs your own free
Discord application; its secret and tokens are kept in the macOS Keychain. See
[docs/DISCORD.md](docs/DISCORD.md) for setup and removal.

Update checks send no system profile or identifier. Builds from source have no update feed and make
no network connections unless you turn on the Discord view.

## FAQ

### Are apps at 100% processed?

No. An app at 100% with its limiter off is never tapped or changed.

### I denied System Audio Recording and the sliders do nothing.

Click **Open System Settings** in the banner at the top of the panel and allow EasyVolume under
System Audio Recording. Apps keep playing normally until you do.

### What happens if EasyVolume quits or crashes?

The taps belong to the EasyVolume process. When it exits for any reason, macOS sends every app's
audio straight to the output again.

### What happens when I switch headphones or speakers?

EasyVolume rebuilds its taps on the new default output device.

### Why do two people talking at once in Discord show the same level?

Discord hands everyone in a voice channel to macOS as one mixed stream, so EasyVolume can't measure
people separately. Each speaking person's meter shows Discord's overall level.

## Build from source

You need Xcode 26 or later (Swift 6).

```sh
./build.sh                     # builds build/EasyVolume.app
open build/EasyVolume.app
swift test                     # unit tests
./build.sh --release           # Developer ID build: notarized zip and appcast.xml
./build.sh --release --local   # the same without notarization, for testing on this Mac
```

`./build.sh` signs with your Apple Development identity when there is one. That matters because macOS
ties the System Audio Recording permission to the signature, and ad-hoc builds ask again after every
rebuild. Releases are described in [docs/RELEASING.md](docs/RELEASING.md).

For debugging, `VM_DEBUG=1` logs the apps found and every tap's level once a second:

```sh
open -n --env VM_DEBUG=1 --stdout /tmp/vm.log build/EasyVolume.app
```

How it works: for each app that isn't at its defaults, EasyVolume creates a private Core Audio process
tap that mutes the app's own output, runs its audio through EasyVolume's volume and limiter, and plays
the result on the current default output device.

## Contributing

Bug reports, ideas and pull requests are welcome. Open an
[issue](https://github.com/S4kr0s/EasyVolume/issues) or read [CONTRIBUTING.md](CONTRIBUTING.md) first.
For security issues see [SECURITY.md](SECURITY.md).
An app that EasyVolume doesn't catch, or groups wrongly? An issue with its name helps.

## Credits & license

Made by **Sakros** ([sakros.de](https://sakros.de)).
Built with [EasyKit](https://github.com/S4kr0s/EasyKit) and [Sparkle](https://sparkle-project.org); see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

<!-- Support: add GitHub Sponsors and Ko-fi links here once they exist. -->

Licensed under the [GNU General Public License v3.0](LICENSE).

*Discord is a trademark of Discord Inc. EasyVolume is not affiliated with, endorsed by or sponsored by
Discord Inc.*

---

Part of the **Easy apps** by Sakros:
[EasyMove](https://github.com/S4kr0s/EasyMove) · [EasyVolume](https://github.com/S4kr0s/EasyVolume) · [EasyDisplaySwitcher](https://github.com/S4kr0s/EasyDisplaySwitcher) · [EasyVirtualAudio](https://github.com/S4kr0s/EasyVirtualAudio) · [EasyMacDSP](https://github.com/S4kr0s/EasyMacDSP) · [EasyUnquarantine](https://github.com/S4kr0s/EasyUnquarantine) · [EasyLauncher](https://github.com/S4kr0s/EasyLauncher) · [EasyKit](https://github.com/S4kr0s/EasyKit)
