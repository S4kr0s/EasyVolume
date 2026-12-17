import EasyKit
import Foundation

extension MixerModel {
    var diagnosticsFields: [DiagnosticsField] {
        [DiagnosticsField("Audio recording permission", "\(permission)" + (inferredGrant ? " (audio arrives)" : "")),
         DiagnosticsField("Apps playing audio", "\(apps.filter(\.isPlaying).count)"),
         DiagnosticsField("Apps with a tap error", "\(errors.count)"),
         DiagnosticsField("Apps with custom settings", "\(settings.count)")]
    }
}

extension DiscordFeature {
    var diagnosticsField: DiagnosticsField { DiagnosticsField("Discord display", isEnabled ? "on" : "off") }
}

enum EasyVolumeAbout {
    @MainActor static func info(mixer: MixerModel, discord: DiscordFeature) -> AboutInfo {
        AboutInfo(license: "GPL-3.0", repository: URL(string: "https://github.com/S4kr0s/EasyVolume") ?? AboutInfo.website,
                  support: [], diagnosticsFields: { mixer.diagnosticsFields + [discord.diagnosticsField] })
    }
}
