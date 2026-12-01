# Contributing

Bug reports and pull requests are welcome.

- Build with `./build.sh` (macOS 15 or later, Apple Silicon, Xcode 26 or later) and run the tests with `swift test`.
- Keep the build free of warnings, and add a test for behaviour you change.
- UI text goes through the strings files: add every new string to `Resources/en.lproj/Localizable.strings` and `Resources/de.lproj/Localizable.strings`. `swift test` fails when one is missing. `Text("literal")` is localized; dynamic text uses `Text(verbatim:)`; AppKit code and errors use `String(localized:)`.
- The UI follows EasyKit's “Mac Utility Line” design system (Panel surface, mixer volume slider).
- By contributing you agree that your contribution is licensed under GPL-3.0, like the rest of the project.

## Runtime rules
- Audio taps need the System Audio Recording permission (TCC `kTCCServiceAudioCapture`). Never create a tap before it is granted: that blocks the thread on the system prompt. Permission prompts need a person's click; never script around TCC.
- Bundle ID `de.sakros.EasyVolume`; settings and Keychain items migrate from `dev.philipp.VolumeMixer` (kept, never deleted).
