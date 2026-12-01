import EasyKit
import SwiftUI

struct DiscordSection: View {
    let discord: DiscordController
    let mixer: MixerModel
    @State private var showSetup = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: discord.channelName.map { "Discord · \($0)" } ?? "Discord")
                    .font(EasyTokens.sectionLabel)
                    .foregroundStyle(EasyTokens.inkSecondary)
                Spacer()
                connectionStatus
                statusControls
            }

            if showSetup || discord.state == .notConfigured {
                DiscordSetup(discord: discord, expanded: $showSetup)
            } else {
                switch discord.state {
                case .connected:
                    if discord.users.isEmpty {
                        (discord.channelName == nil ? Text("Join a voice channel to see its members here.") : Text("Nobody else is in this channel."))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(discord.users) { user in
                        DiscordUserRow(user: user, discordPeak: mixer.meters[DiscordController.discordBundleID]?.peak)
                    }
                    if !discord.users.isEmpty {
                        Text("Volumes as set in Discord. Discord sends everyone as one stream, so the meter shows Discord's level while that person is speaking.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                case .waitingForApproval:
                    Text("Approve the request in Discord to continue…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                case .connecting:
                    EmptyView()
                case .discordNotRunning:
                    Text("Discord isn't running. It will connect automatically when it starts.")
                        .font(.callout).foregroundStyle(.secondary)
                case .disconnected:
                    EmptyView()
                case .failed(let message):
                    Text(verbatim: message).font(.callout).foregroundStyle(EasyTokens.danger)
                case .notConfigured:
                    EmptyView()
                }
            }
        }
    }

    private var connectionStatus: StatusChip {
        switch discord.state {
        case .notConfigured: StatusChip(String(localized: "Setup needed"))
        case .connected: StatusChip(String(localized: "Connected"), state: .live)
        case .connecting: StatusChip(String(localized: "Connecting"))
        case .waitingForApproval: StatusChip(String(localized: "Awaiting approval"), state: .warning)
        case .discordNotRunning: StatusChip(String(localized: "Offline"))
        case .disconnected: StatusChip(String(localized: "Disconnected"))
        case .failed: StatusChip(String(localized: "Connection failed"), state: .danger)
        }
    }

    @ViewBuilder private var statusControls: some View {
        switch discord.state {
        case .notConfigured:
            EmptyView()
        case .connected, .connecting, .waitingForApproval:
            Menu {
                Button("Disconnect") { discord.userDisconnect() }
                Button("Change app credentials…") { showSetup = true }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        default:
            HStack(spacing: 8) {
                Button("Connect") { discord.connect() }
                Button {
                    showSetup.toggle()
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
            }
            .controlSize(.small)
        }
    }
}

private struct DiscordUserRow: View {
    let user: DiscordUser
    /// Discord's overall level; people can't be separated, so it's shown for whoever is speaking.
    let discordPeak: Float?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                AsyncImage(url: user.avatarURL) { image in
                    image.resizable()
                } placeholder: {
                    Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.secondary)
                }
                .frame(width: 20, height: 20)
                .clipShape(Circle())
                .overlay(Circle().stroke(user.speaking ? EasyTokens.live : Color.clear, lineWidth: 2))

                Text(verbatim: user.name).lineLimit(1)
                Spacer()
                Text(verbatim: MetricFormat.value(user.volume, .percent))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(user.volume > 100 ? EasyTokens.warn : EasyTokens.inkSecondary)
                    .fixedSize()
                    .help("Volume set for this person in Discord")
            }
            if let discordPeak {
                EasyKit.Meter(decibels: levelDB(user.speaking ? discordPeak : 0))
            }
        }
        .padding(.vertical, 3)
    }
}

private struct DiscordSetup: View {
    let discord: DiscordController
    @Binding var expanded: Bool
    @State private var clientID = ""
    @State private var secret = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Per-person volume uses Discord's local RPC, which needs your own (free) Discord application:")
                .font(.caption)
            VStack(alignment: .leading, spacing: 2) {
                Text("1. Open discord.com/developers/applications → New Application.")
                Text("2. OAuth2 → add redirect **\(DiscordController.redirectURI)** → Save.")
                Text("3. Copy the Client ID and (Reset) Client Secret below.")
                Text("4. Connect, then click Authorize in Discord.")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            Link("Open Developer Portal", destination: URL(string: "https://discord.com/developers/applications")!)
                .font(.caption)

            TextField("Client ID", text: $clientID)
            SecureField("Client Secret", text: $secret)
            HStack {
                if discord.hasStoredCredentials {
                    Button("Forget") {
                        discord.forgetCredentials()
                        expanded = false
                    }
                    Button("Cancel") { expanded = false }
                }
                Spacer()
                Button("Save & Connect") {
                    // A refused save keeps the old setup and shows why; nothing to connect with.
                    if discord.saveCredentials(clientID: clientID, secret: secret) { discord.connect() }
                    expanded = false
                }
                .keyboardShortcut(.defaultAction)
                // A new Client ID needs its own secret; the saved one belongs to the previous application.
                .disabled(clientID.isEmpty || (secret.isEmpty && (!discord.isConfigured
                    || clientID.trimmingCharacters(in: .whitespacesAndNewlines) != discord.clientID)))
            }
        }
        .textFieldStyle(.roundedBorder)
        .controlSize(.small)
        .onAppear { clientID = discord.clientID }
    }
}
