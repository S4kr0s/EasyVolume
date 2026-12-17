import AppKit
import Foundation

enum AudioCaptureStatus: Equatable, Sendable { case granted, denied, notDetermined, unknown }

@MainActor protocol AudioCapturePermissionProvider: AnyObject {
    func status() -> AudioCaptureStatus
    nonisolated func backgroundStatus() -> @Sendable () -> AudioCaptureStatus
    func request(_ completion: @escaping @MainActor () -> Void)
}

@MainActor final class TCCAudioCapturePermission: AudioCapturePermissionProvider {
    private typealias PreflightFn = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias RequestFn = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
    nonisolated(unsafe) private static let service = "kTCCServiceAudioCapture" as CFString
    nonisolated(unsafe) private static let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    nonisolated private static let preflight: PreflightFn? = handle.flatMap { dlsym($0, "TCCAccessPreflight") }.map { unsafeBitCast($0, to: PreflightFn.self) }
    nonisolated private static let requestAccess: RequestFn? = handle.flatMap { dlsym($0, "TCCAccessRequest") }.map { unsafeBitCast($0, to: RequestFn.self) }

    func status() -> AudioCaptureStatus { Self.preflightStatus() }
    nonisolated func backgroundStatus() -> @Sendable () -> AudioCaptureStatus { { Self.preflightStatus() } }
    nonisolated private static func preflightStatus() -> AudioCaptureStatus {
        preflight.map { status(preflight: $0(service, nil), canRequest: requestAccess != nil) } ?? .unknown
    }
    nonisolated static func status(preflight result: Int, canRequest: Bool) -> AudioCaptureStatus {
        switch result { case 0: .granted; case 1: .denied; case 2: canRequest ? .notDetermined : .unknown; default: .unknown }
    }
    func request(_ completion: @escaping @MainActor () -> Void) {
        guard let requestAccess = Self.requestAccess else { completion(); return }
        requestAccess(Self.service, nil) { _ in DispatchQueue.main.async { MainActor.assumeIsolated(completion) } }
    }
    static func openSystemSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") { NSWorkspace.shared.open(url) }
    }
}
