import EasyKit
import SwiftUI

struct AppRow: View {
    let app: AudioApp
    let mixer: MixerModel

    let advanced: Bool

    private var settings: AppSettings { mixer.settings(for: app.id) }

    private var volume: Binding<Double> {
        Binding(
            get: { settings.volume * 100 },
            set: { percent in mixer.update(app.id) { $0.volume = percent / 100 } }
        )
    }

    var body: some View {
        let meter = mixer.meters[app.id]
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Group {
                    if let icon = app.owner.icon {
                        Image(nsImage: icon).resizable()
                    } else {
                        Image(systemName: "app.dashed").resizable()
                    }
                }
                .frame(width: 20, height: 20)
                .opacity(app.isPlaying ? 1 : 0.5)

                MixerVolumeSlider(app.name, volume: volume, levelDB: levelDB(meter?.peak))
                    .contextMenu {
                        Button("Reset volume to \(MetricFormat.value(100, .percent))") {
                            mixer.update(app.id) { $0.volume = 1 }
                        }
                        Button("Reset everything for \(app.name)") { mixer.reset(app.id) }
                    }

                Button {
                    mixer.update(app.id) { $0.limiterEnabled.toggle() }
                } label: {
                    Image(systemName: "waveform.badge.minus")
                        .foregroundStyle(settings.limiterEnabled ? EasyTokens.ink : EasyTokens.inkDisabled)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Limit loud peaks")
                .accessibilityValue(settings.limiterEnabled ? Text("On") : Text("Off"))
                .help(settings.limiterEnabled ? Text("Turn the limiter off") : Text("Limit loud peaks"))
            }

            if advanced {
                Text(verbatim: app.id).font(EasyTokens.hint).foregroundStyle(EasyTokens.inkSecondary)
            }

            if settings.limiterEnabled {
                LimiterControls(app: app, mixer: mixer, reduction: meter?.reduction ?? 1)
            }

            if let error = mixer.errors[app.id] {
                Text(verbatim: error.message)
                    .font(.caption2)
                    .foregroundStyle(EasyTokens.danger)
                    .help(error.detail)
            }
        }
        .padding(.vertical, 4)
    }
}

private struct LimiterControls: View {
    let app: AudioApp
    let mixer: MixerModel
    let reduction: Float

    var body: some View {
        let threshold = mixer.settings(for: app.id).limiterThresholdDB
        let reductionDB = 20 * log10(max(reduction, 0.0001))
        HStack(spacing: 6) {
            Text("Limit at")
                .font(.caption)
                .foregroundStyle(.secondary)
            Slider(value: Binding(
                get: { threshold },
                set: { v in mixer.update(app.id) { $0.limiterThresholdDB = v.rounded() } }
            ), in: -40...0)
            .controlSize(.mini)
            Text(verbatim: MetricFormat.value(threshold, .decibels))
                .font(.caption.monospacedDigit())
                .fixedSize()
            Text(verbatim: reductionDB < -0.5 ? MetricFormat.value(Double(reductionDB), .decibels) : "")
                .font(.caption.monospacedDigit())
                .foregroundStyle(EasyTokens.warn)
                .frame(minWidth: 48, alignment: .trailing)
                .help("How much the limiter is currently turning this app down (dB)")
        }
        .padding(.leading, 28)
    }
}
