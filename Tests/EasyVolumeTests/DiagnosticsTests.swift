import EasyKit
import XCTest
@testable import EasyVolume

/// Copy Diagnostics goes into public bug reports, so EasyVolume adds states and counts, never names.
@MainActor
final class DiagnosticsTests: XCTestCase {
    func testFieldsAreStatesAndCountsWithoutAppNames() {
        let h = Harness(.denied, processes: ["com.secret.player": true, "com.private.chat": true])
        let fields = h.mixer.diagnosticsFields
        let text = fields.map { "\($0.label): \($0.value)" }.joined(separator: "\n")
        XCTAssertFalse(text.contains("secret") || text.contains("private"), text)
        XCTAssertTrue(text.contains("Audio recording permission: denied"), text)
        XCTAssertTrue(text.contains("Apps playing audio: 2"), text)
    }

    /// An app with custom settings stays listed while paused, but is not counted as playing.
    func testPausedAppIsNotCountedAsPlaying() {
        let h = Harness(.denied, processes: ["com.example.player": false, "com.example.other": true],
                        saved: ["com.example.player": AppSettings(volume: 1.5)])
        XCTAssertEqual(h.mixer.apps.count, 2)
        XCTAssertTrue(h.mixer.diagnosticsFields.contains(DiagnosticsField("Apps playing audio", "1")))
    }

    func testAboutPointsAtTheRepositoryAndLicense() {
        let h = Harness(.granted, processes: [:])
        let discord = DiscordFeature(defaults: makeDefaults()) { _ in fatalError("Discord stays off") }
        let info = EasyVolumeAbout.info(mixer: h.mixer, discord: discord)
        XCTAssertEqual(info.license, "GPL-3.0")
        XCTAssertEqual(info.repository.absoluteString, "https://github.com/S4kr0s/EasyVolume")
        XCTAssertEqual(info.support, [], "no Support links (decision e35154)")
        XCTAssertTrue(info.diagnosticsFields().contains(DiagnosticsField("Discord display", "off")))
    }
}

@MainActor
final class MenuBarWhileOpenTests: XCTestCase {
    /// The app menu with Check for Updates… is reachable while Settings is open, and the app is
    /// menu-bar-only again once Settings closes (also when it is opened again).
    func testSettingsShowsTheAppMenuUntilItCloses() {
        var policies: [NSApplication.ActivationPolicy] = []
        let menuBar = MenuBarWhileOpen { policies.append($0) }
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        menuBar.show(window)
        window.orderFront(nil)
        XCTAssertEqual(policies, [.regular])
        window.close()
        XCTAssertEqual(policies, [.regular, .accessory])
        menuBar.show(window)
        window.orderFront(nil)
        window.close()
        XCTAssertEqual(policies, [.regular, .accessory, .regular, .accessory])
    }
}
