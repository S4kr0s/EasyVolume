import EasyKit
import EasyUpdater
import ServiceManagement
import SwiftUI

struct MenuView: View {
    let mixer: MixerModel
    let discord: DiscordFeature
    let advanced: Bool
    let maxBodyHeight: CGFloat
    let settings: () -> Void

    var body: some View {
        Panel("EasyVolume", settings: settings, quit: { NSApp.terminate(nil) },
              hostBacked: true, maxBodyHeight: maxBodyHeight) {
            PermissionBannerView(mixer: mixer)
            Text("Apps").font(EasyTokens.sectionLabel).foregroundStyle(EasyTokens.inkSecondary)
            if mixer.apps.isEmpty {
                Text("No apps are playing audio right now.")
                    .font(EasyTokens.body)
                    .foregroundStyle(EasyTokens.inkSecondary)
            }
            ForEach(mixer.apps) { app in
                AppRow(app: app, mixer: mixer, advanced: advanced)
                    .mixerTile()
            }
            if let controller = discord.controller {
                DiscordSection(discord: controller, mixer: mixer)
                    .mixerTile()
            }
        }
    }
}

/// Explains a missing System Audio Recording permission and offers the way out.
/// Apps keep playing normally (no tap exists) until the permission is there.
struct PermissionBannerView: View {
    let mixer: MixerModel

    var body: some View {
        switch mixer.banner {
        case .none:
            EmptyView()
        case .requesting:
            note("Allow System Audio Recording in the prompt so EasyVolume can change app volumes.")
        case .askAgain:
            note("EasyVolume needs System Audio Recording permission to change app volumes.") {
                Button("Ask again") { mixer.requestPermission() }
            }
        case .denied:
            note("EasyVolume needs System Audio Recording permission to change app volumes. Apps play normally until you allow it.") {
                Button("Open System Settings") { TCCAudioCapturePermission.openSystemSettings() }
            }
        case .unknown(let probing):
            if probing {
                note("Checking whether audio capture works. Play some audio in an app you adjusted.") {
                    Button("Open System Settings") { TCCAudioCapturePermission.openSystemSettings() }
                }
            } else {
                note("EasyVolume couldn't check the System Audio Recording permission.") {
                    Button("Try anyway") { mixer.tryAnyway() }.disabled(!mixer.canTryAnyway)
                        .help("Change an app's volume first, then try again.")
                    Button("Open System Settings") { TCCAudioCapturePermission.openSystemSettings() }
                }
            }
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        note(text) { EmptyView() }
    }

    private func note<Buttons: View>(_ text: LocalizedStringKey, @ViewBuilder buttons: () -> Buttons) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text)
                .font(EasyTokens.body)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) { buttons() }
                .controlSize(.small)
        }
        .mixerTile()
    }
}

extension View {
    func mixerTile() -> some View {
        padding(EasyTokens.space3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(EasyTokens.surfaceTile, in: RoundedRectangle(cornerRadius: EasyTokens.radiusMd))
    }
}

struct MixerSettings: View {
    let discord: DiscordFeature
    let mixer: MixerModel
    let updater: AppUpdater
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var showLoginNote = LoginItemNote.isShown()

    var body: some View {
        VStack(alignment: .leading, spacing: EasyTokens.space3) {
            Text("General").font(EasyTokens.sectionLabel).foregroundStyle(EasyTokens.inkSecondary)
            Toggle("Launch at login", isOn: Binding(get: { launchAtLogin }, set: { on in
                if on { try? SMAppService.mainApp.register() } else { try? SMAppService.mainApp.unregister() }
                launchAtLogin = SMAppService.mainApp.status == .enabled
            }))
            .toggleStyle(.checkbox)
            if showLoginNote {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Coming from Volume Mixer? Turn Launch at login on again, and remove the old VolumeMixer entry in System Settings → General → Login Items.")
                        .font(EasyTokens.hint)
                        .foregroundStyle(EasyTokens.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Got it") {
                        LoginItemNote.dismiss()
                        showLoginNote = false
                    }
                    .controlSize(.small)
                }
            }

            Divider()

            Text("Updates").font(EasyTokens.sectionLabel).foregroundStyle(EasyTokens.inkSecondary)
            UpdateSettings(updater)

            Divider()

            Text("Advanced").font(EasyTokens.sectionLabel).foregroundStyle(EasyTokens.inkSecondary)
            Toggle("Show Discord voice channel", isOn: Binding(get: { discord.isEnabled },
                                                               set: { discord.setEnabled($0) }))
                .toggleStyle(.checkbox)
            Text("Shows who is in your Discord voice channel. Needs your own Discord application; off by default.")
                .font(EasyTokens.hint)
                .foregroundStyle(EasyTokens.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Link("How to set it up", destination: URL(string: "https://github.com/S4kr0s/EasyVolume/blob/main/docs/DISCORD.md")!)
                .font(EasyTokens.hint)

            Divider()

            HStack(spacing: EasyTokens.space2) {
                Button("About EasyVolume") { AboutWindow.show(EasyVolumeAbout.info(mixer: mixer, discord: discord)) }
                CopyDiagnosticsButton(fields: { mixer.diagnosticsFields + [discord.diagnosticsField] })
            }
            .controlSize(.small)
        }
        .onAppear { launchAtLogin = SMAppService.mainApp.status == .enabled }
        .padding(EasyTokens.space6)
        .frame(width: 320, alignment: .leading)
        .background(EasyTokens.surfaceWindow)
    }
}

func levelDB(_ peak: Float?) -> Double {
    20 * log10(max(0.001, Double(peak ?? 0)))
}
