import AppKit
import EasyKit
import EasyUpdater
import SwiftUI

@main @MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    static func main() {
        let app = NSApplication.shared
        do {
            if !UserDefaults.standard.bool(forKey: "EasyKit.migrated"),
               let d = PreferenceMigration.domains(forBundleID: Bundle.main.bundleIdentifier) { try LegacyMigration.run(oldDomain: d.old, newDomain: d.new) }
        } catch { NSLog("EasyVolume preference migration failed: %@", error.localizedDescription) }
        let delegate = AppDelegate(); app.delegate = delegate; withExtendedLifetime(delegate) { app.run() }
    }

    private lazy var mixer = MixerModel()
    private lazy var updater = AppUpdater()
    private lazy var discord = DiscordFeature(prepare: { wanted in
        CredentialMigration.migrate(from: KeychainStore(service: KeychainStore.legacy),
                                    to: KeychainStore(service: KeychainStore.current), defaults: .standard, while: wanted)
    }) { [mixer] in DiscordController(mixer: mixer, store: $0 ?? KeychainStore(service: KeychainStore.current)) }
    private var item: NSStatusItem?, panel: FloatingPanelController?, settingsWindow: NSWindow?
    private let menuBar = MenuBarWhileOpen(); private var advanced = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength); self.item = item
        item.button?.image = NSImage(systemSymbolName: "slider.vertical.3", accessibilityDescription: "EasyVolume")
        DispatchQueue.main.async { [weak self] in self?.finishLaunch() }
    }

    private func finishLaunch() {
        guard let item else { return }
        installEditingCommands(); item.button?.target = self; item.button?.action = #selector(togglePanel)
        let settings: () -> Void = { [weak self] in self?.openSettings() }
        let controller = FloatingPanelController { [weak self, mixer, discord] in
            let height = item.button?.window?.screen?.visibleFrame.height ?? 690
            MenuView(mixer: mixer, discord: discord, advanced: self?.advanced ?? false,
                     maxBodyHeight: max(1, min(560, height - 130)), settings: settings).environment(\.locale, MetricFormat.appLocale)
        }
        controller.onSettings = settings
        controller.onClose = { [mixer, discord] in discord.setPanelShown(false); mixer.setMetering(false) }
        panel = controller
    }

    private func installEditingCommands() {
        let menu = NSMenu(), appMenu = NSMenu(), edit = NSMenu(title: String(localized: "Edit"))
        appMenu.addItem(AboutWindow.menuItem { [mixer, discord] in EasyVolumeAbout.info(mixer: mixer, discord: discord) })
        appMenu.addItem(updater.makeMenuItem())
        appMenu.addItem(Diagnostics.menuItem { [mixer, discord] in mixer.diagnosticsFields + [discord.diagnosticsField] })
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Quit EasyVolume"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        for (title, sel, key) in [(String(localized: "Cut"), #selector(NSText.cut(_:)), "x"), (String(localized: "Copy"), #selector(NSText.copy(_:)), "c"),
                                  (String(localized: "Paste"), #selector(NSText.paste(_:)), "v"), (String(localized: "Select All"), #selector(NSText.selectAll(_:)), "a")] {
            edit.addItem(withTitle: title, action: sel, keyEquivalent: key)
        }
        for sub in [appMenu, edit] { let i = NSMenuItem(); i.submenu = sub; menu.addItem(i) }
        NSApp.mainMenu = menu
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let button = item?.button { togglePanel(button) }; return false
    }

    @objc private func togglePanel(_ button: NSStatusBarButton) {
        advanced = NSEvent.modifierFlags.contains(.option); panel?.toggle(relativeTo: button)
        if panel?.isShown == true { mixer.setMetering(true); discord.setPanelShown(true) }
    }

    private func openSettings() {
        panel?.close()
        if settingsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView:
                MixerSettings(discord: discord, mixer: mixer, updater: updater).environment(\.locale, MetricFormat.appLocale)))
            w.title = String(localized: "EasyVolume Settings"); w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false; w.center(); settingsWindow = w
        }
        if let settingsWindow { menuBar.show(settingsWindow) { [weak self] in self?.settingsWindow = nil } }
        NSApp.activate(ignoringOtherApps: true); settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard let panel else { return }
        panel.close(); discord.shutdown(); mixer.shutdown()
    }
}
