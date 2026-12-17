import AppKit

/// An accessory app has no menu bar. While Settings is open EasyVolume is a regular app, so its menu
/// (About, Check for Updates…, Copy Diagnostics, Quit) and the Edit shortcuts are reachable; closing
/// Settings makes it a menu-bar-only app again.
@MainActor
final class MenuBarWhileOpen {
    private let setPolicy: @MainActor (NSApplication.ActivationPolicy) -> Void
    private var observer: NSObjectProtocol?

    init(setPolicy: @escaping @MainActor (NSApplication.ActivationPolicy) -> Void = { @MainActor in NSApp.setActivationPolicy($0) }) {
        self.setPolicy = setPolicy
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Call right before showing the window.
    func show(_ window: NSWindow, onClose: @escaping @MainActor () -> Void = {}) {
        setPolicy(.regular)
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let observer = self.observer { NotificationCenter.default.removeObserver(observer) }
                self.observer = nil
                self.setPolicy(.accessory)
                onClose()
            }
        }
    }
}
