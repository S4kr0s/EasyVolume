# Changelog

## 1.1.0

- Run mixer DSP directly on the HAL thread, bound IPC reads, coalesce settings writes, and streamline the codebase.
- Updated `EasyKit` to 1.0.1 for lower idle CPU, smaller memory footprint, and deferred updater startup.

## 1.0.0

First public release.

- Per-app volume from 0 to 200% and a per-app peak limiter, from the menu bar.
- English and German.
- Asks for the System Audio Recording permission before it touches any app, and explains what to do when it was denied.
- The Discord voice channel view is off by default; turn it on under Settings → Advanced (see docs/DISCORD.md).
- Settings, the login item note and Discord credentials carry over from the earlier VolumeMixer builds.
- Updates through Sparkle: Check for Updates… in the app menu and Settings, with an automatic-check option.
- About window with acknowledgements, and Copy Diagnostics for bug reports (it stays on your clipboard).
- Signed with Developer ID and notarized.
