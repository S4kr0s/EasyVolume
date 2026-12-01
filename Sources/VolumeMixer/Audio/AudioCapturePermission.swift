import AppKit
import Foundation

/// The "System Audio Recording" (Audio Capture) permission that process taps need.
enum AudioCaptureStatus: Equatable, Sendable {
    case granted
    case denied
    /// Never asked, or the prompt was dismissed without a choice.
    case notDetermined
    /// The status can't be read on this system (the private TCC calls are missing or answer oddly).
    case unknown
}

/// Reads and requests the Audio Capture permission. Injected so the gating logic can be tested.
@MainActor
protocol AudioCapturePermissionProvider: AnyObject {
    func status() -> AudioCaptureStatus
    /// The same status, readable on any thread (the tap queue checks it right before creating a tap).
    nonisolated func backgroundStatus() -> @Sendable () -> AudioCaptureStatus
    /// Shows the system prompt if macOS still needs to ask. Never blocks; `completion` runs on the main actor.
    func request(_ completion: @escaping @MainActor () -> Void)
}

/// macOS has no public API for this permission. Creating a tap without it blocks the calling
/// thread until the prompt is answered, so the status is read through TCC's own calls (the same
/// ones the system uses) and the prompt is requested asynchronously before any tap exists.
@MainActor
final class TCCAudioCapturePermission: AudioCapturePermissionProvider {
    private typealias PreflightFn = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias RequestFn = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    nonisolated(unsafe) private static let service = "kTCCServiceAudioCapture" as CFString
    nonisolated(unsafe) private static let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    nonisolated private static let preflight: PreflightFn? = {
        guard let handle, let sym = dlsym(handle, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(sym, to: PreflightFn.self)
    }()
    nonisolated private static let requestAccess: RequestFn? = {
        guard let handle, let sym = dlsym(handle, "TCCAccessRequest") else { return nil }
        return unsafeBitCast(sym, to: RequestFn.self)
    }()

    func status() -> AudioCaptureStatus { Self.preflightStatus() }

    nonisolated func backgroundStatus() -> @Sendable () -> AudioCaptureStatus { { Self.preflightStatus() } }

    /// TCCAccessPreflight only reads the TCC database, so any thread may call it.
    nonisolated private static func preflightStatus() -> AudioCaptureStatus {
        guard let preflight else { return .unknown }
        return status(preflight: preflight(service, nil), canRequest: requestAccess != nil)
    }

    /// Without the request call no prompt can appear, so "not determined" counts as unknown
    /// (Try anyway) rather than offering an Ask again that does nothing.
    nonisolated static func status(preflight result: Int, canRequest: Bool) -> AudioCaptureStatus {
        switch result {
        case 0: return .granted
        case 1: return .denied
        case 2: return canRequest ? .notDetermined : .unknown
        default: return .unknown
        }
    }

    func request(_ completion: @escaping @MainActor () -> Void) {
        guard let requestAccess = Self.requestAccess else {
            completion()
            return
        }
        requestAccess(Self.service, nil) { _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { completion() } }
        }
    }

    static func openSystemSettings() {
        let pane = "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"
        if let url = URL(string: pane) { NSWorkspace.shared.open(url) }
    }
}
