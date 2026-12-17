import CoreAudio
import Foundation

struct CoreAudioError: Error, CustomStringConvertible {
    let status: OSStatus; let what: String
    var description: String { "\(what) failed (OSStatus \(status))" }
}

@inline(__always) func check(_ status: OSStatus, _ what: @autoclosure () -> String) throws {
    if status != noErr { throw CoreAudioError(status: status, what: what()) }
}

func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
             element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
}

extension AudioObjectID {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    func read<T>(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, default value: T) -> T {
        var addr = address(selector, scope: scope), size = UInt32(MemoryLayout<T>.size), result = value
        let status = withUnsafeMutablePointer(to: &result) { AudioObjectGetPropertyData(self, &addr, 0, nil, &size, $0) }
        return status == noErr && size == MemoryLayout<T>.size ? result : value
    }

    func readString(_ selector: AudioObjectPropertySelector) -> String? {
        (read(selector, default: nil) as Unmanaged<CFString>?)?.takeRetainedValue() as String?
    }

    static func defaultOutputDevice() -> AudioObjectID {
        system.read(kAudioHardwarePropertyDefaultOutputDevice, default: AudioObjectID(kAudioObjectUnknown))
    }

    static func processObjects() -> [AudioObjectID] {
        var addr = address(kAudioHardwarePropertyProcessObjectList), size: UInt32 = 0
        let stride = MemoryLayout<AudioObjectID>.stride
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr,
              size > 0, size <= 1 << 20, Int(size).isMultiple(of: stride) else { return [] }
        return Array(unsafeUninitializedCapacity: Int(size) / stride) { buf, count in
            guard let base = buf.baseAddress, AudioObjectGetPropertyData(system, &addr, 0, nil, &size, base) == noErr,
                  Int(size) <= buf.count * stride, Int(size).isMultiple(of: stride) else { return }
            count = Int(size) / stride
        }
    }
}

final class PropertyListener {
    private let object: AudioObjectID
    private var addr: AudioObjectPropertyAddress
    private let block: AudioObjectPropertyListenerBlock
    init(object: AudioObjectID, selector: AudioObjectPropertySelector, handler: @escaping () -> Void) {
        self.object = object; self.addr = address(selector); self.block = { _, _ in handler() }
        AudioObjectAddPropertyListenerBlock(object, &addr, DispatchQueue.main, block)
    }
    deinit { AudioObjectRemovePropertyListenerBlock(object, &addr, DispatchQueue.main, block) }
}
