import AppKit
import EasyKit
import EasyUpdater
import SwiftUI

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static func main() {
        let app = NSApplication.shared
        do {
            if !UserDefaults.standard.bool(forKey: "EasyKit.migrated"),
               let domains = PreferenceMigration.domains(forBundleID: Bundle.main.bundleIdentifier) {
                try LegacyMigration.run(oldDomain: domains.old, newDomain: domains.new)
            }
        } catch {
            NSLog("EasyVolume preference migration failed: %@", error.localizedDescription)
        }
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    // Apply saved volumes at launch, independently of the panel's lifetime.
    private lazy var mixer = MixerModel()
    // Sparkle's updater, once per launch. Inactive (menu item disabled) in builds without SUPublicEDKey.
    private lazy var updater = AppUpdater()
    // Only reached while Discord is switched on, so the Keychain is never touched otherwise.
    private lazy var discord = DiscordFeature(prepare: { wanted in
        CredentialMigration.migrate(from: KeychainStore(service: KeychainStore.legacy),
                                    to: KeychainStore(service: KeychainStore.current), defaults: .standard,
                                    while: wanted)
    }) { [mixer] store in
        DiscordController(mixer: mixer, store: store ?? KeychainStore(service: KeychainStore.current))
    }
    private var item: NSStatusItem?
    private var panel: FloatingPanelController?
    private var settingsWindow: NSWindow?
    private let menuBar = MenuBarWhileOpen()
    private var advanced = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.item = item
        let button = item.button
        button?.image = NSImage(systemSymbolName: "slider.vertical.3", accessibilityDescription: "EasyVolume")
        DispatchQueue.main.async { [weak self] in self?.finishLaunch() }
    }

    private func finishLaunch() {
        guard let item else { return }
        installEditingCommands()
        let button = item.button
        button?.target = self
        button?.action = #selector(togglePanel)
        let settings: () -> Void = { [weak self] in self?.openSettings() }
        let controller = FloatingPanelController { [weak self, mixer, discord] in
            let screenHeight = item.button?.window?.screen?.visibleFrame.height ?? 690
            MenuView(mixer: mixer, discord: discord, advanced: self?.advanced ?? false,
                     maxBodyHeight: max(1, min(560, screenHeight - 130)), settings: settings)
                .environment(\.locale, MetricFormat.appLocale)
        }
        controller.onSettings = settings
        controller.onClose = { [mixer, discord] in
            discord.setPanelShown(false)
            mixer.setMetering(false)
        }
        panel = controller
    }

    // The app menu (About, Check for Updates…, Copy Diagnostics, Quit) shows while Settings is open
    // (see MenuBarWhileOpen);
    // the Discord credential fields use the Edit menu's responder-chain shortcuts.
    private func installEditingCommands() {
        let menu = NSMenu()
        let application = NSMenu()
        application.addItem(AboutWindow.menuItem { [mixer, discord] in EasyVolumeAbout.info(mixer: mixer, discord: discord) })
        application.addItem(updater.makeMenuItem())
        application.addItem(Diagnostics.menuItem { [mixer, discord] in mixer.diagnosticsFields + [discord.diagnosticsField] })
        application.addItem(.separator())
        application.addItem(withTitle: String(localized: "Quit EasyVolume"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let appItem = NSMenuItem()
        menu.addItem(appItem)
        appItem.submenu = application
        let edit = NSMenu(title: String(localized: "Edit"))
        edit.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem()
        menu.addItem(editItem)
        editItem.submenu = edit
        NSApp.mainMenu = menu
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let button = item?.button { togglePanel(button) }
        return false
    }

    @objc private func togglePanel(_ button: NSStatusBarButton) {
        advanced = NSEvent.modifierFlags.contains(.option)
        panel?.toggle(relativeTo: button)
        if panel?.isShown == true {
            mixer.setMetering(true)
            discord.setPanelShown(true)
        }
    }

    private func openSettings() {
        panel?.close()
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView:
                MixerSettings(discord: discord, mixer: mixer, updater: updater).environment(\.locale, MetricFormat.appLocale)))
            window.title = String(localized: "EasyVolume Settings")
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        if let settingsWindow { menuBar.show(settingsWindow) { [weak self] in self?.settingsWindow = nil } }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard let panel else { return }
        panel.close()
        discord.shutdown()
        mixer.shutdown()
    }
}
