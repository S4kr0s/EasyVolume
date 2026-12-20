# EasyVolume

Menu-bar per-app volume mixer for macOS 15+ on Apple Silicon, GPL-3.0. SwiftPM executable `EasyVolume` (sources in `Sources/VolumeMixer`).

- Build: `./build.sh` (dev, Apple Development identity), `./build.sh --release` (Developer ID, notarized; see docs/RELEASING.md). Version is `VERSION`; CFBundleVersion is the commit count (`git rev-list --count HEAD`; shallow clones are refused, `BUILD_NUMBER` overrides).
- Test: `swift test`. Tests cover the permission gate, Discord opt-in, migration, localization completeness, number formats and build.sh with fake tools.

<!-- tix:agents:begin -->
tix holds this repo's tickets. Use it only when Philipp mentions tix or a ticket, or in a tix run (`TIX_RUN` or `TIX_BATCH` set, or a folder under `~/Projects/.tix-wt`); otherwise work on a branch with a PR to main. In a tix run, run `tix claim <id>`; it prints your steps. Coordinators: `tix procedure coordinator --project EVOL`.
<!-- tix:agents:end -->
