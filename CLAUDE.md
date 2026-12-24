# EasyVolume

Menu-bar per-app volume mixer for macOS 15+ on Apple Silicon, GPL-3.0. SwiftPM executable `EasyVolume` (sources in `Sources/VolumeMixer`).

- Build: `./build.sh` (dev, Apple Development identity), `./build.sh --release` (Developer ID, notarized; see docs/RELEASING.md). Version is `VERSION`; CFBundleVersion is the commit count (`git rev-list --count HEAD`; shallow clones are refused, `BUILD_NUMBER` overrides).
- Test: `swift test`. Tests cover the permission gate, Discord opt-in, migration, localization completeness, number formats and build.sh with fake tools.
