import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Parameters shared between the UI (main thread) and the realtime IOProc.
/// Floats are stored as their bit patterns in atomics so the audio thread never takes a lock.
final class TapParameters: Sendable {
    let meteringEnabled = Atomic<Bool>(false)
    let detectSignal = Atomic<Bool>(false)
    private let gainBits = Atomic<UInt32>(Float(1).bitPattern)
    private let thresholdBits = Atomic<UInt32>(Float(1).bitPattern)
    private let limiterOn = Atomic<Bool>(false)

    // Meters, written by the audio thread, consumed (and reset) by the UI.
    private let peakBits = Atomic<UInt32>(0)
    private let reductionBits = Atomic<UInt32>(Float(1).bitPattern)
    /// Set by the audio thread whenever the tap delivered a non-silent input buffer.
    private let inputSignal = Atomic<Bool>(false)

    var gain: Float {
        get { Float(bitPattern: gainBits.load(ordering: .relaxed)) }
        set { gainBits.store(newValue.bitPattern, ordering: .relaxed) }
    }
    /// Limiter ceiling as linear amplitude (1.0 == 0 dBFS).
    var threshold: Float {
        get { Float(bitPattern: thresholdBits.load(ordering: .relaxed)) }
        set { thresholdBits.store(newValue.bitPattern, ordering: .relaxed) }
    }
    var limiterEnabled: Bool {
        get { limiterOn.load(ordering: .relaxed) }
        set { limiterOn.store(newValue, ordering: .relaxed) }
    }

    /// Audio thread: report the loudest output sample and the deepest limiter gain reduction of a buffer.
    func report(peak: Float, reduction: Float) {
        // Nonnegative IEEE floats sort by their bit patterns. Each update is
        // indivisible with respect to the UI's exchange-and-reset.
        if peak.isFinite { _ = peakBits.max(peak.bitPattern, ordering: .relaxed) }
        _ = reductionBits.min(reduction.bitPattern, ordering: .relaxed)
    }

    /// Audio thread: note that the tap delivered real (non-silent) audio.
    func reportInputSignal() {
        inputSignal.store(true, ordering: .relaxed)
    }

    /// Main thread: whether non-silent input arrived since the last call (and reset).
    func takeInputSignal() -> Bool {
        inputSignal.exchange(false, ordering: .relaxed)
    }

    /// UI thread: read the meters since the last call and reset them.
    func takeMeters() -> (peak: Float, reduction: Float) {
        let peak = Float(bitPattern: peakBits.exchange(0, ordering: .relaxed))
        let reduction = Float(bitPattern: reductionBits.exchange(Float(1).bitPattern, ordering: .relaxed))
        return (peak, reduction)
    }
}

/// State touched only by the audio thread.
struct DSPState {
    var currentGain: Double = 1  // Float glides can stall several ulps short of the target
    var envelope: Float = 1      // limiter gain, 1 == no reduction
    var releaseCoef: Float = 0
    var gainSmoothCoef: Float = 0

    mutating func configure(sampleRate: Double) {
        let sr = Float(sampleRate > 0 ? sampleRate : 48_000)
        releaseCoef = 1 - exp(-1 / (0.15 * sr))     // 150 ms release
        gainSmoothCoef = 1 - exp(-1 / (0.02 * sr))  // 20 ms volume glide, avoids zipper noise
    }
}

/// Taps a set of processes (one app), mutes their direct output and re-plays it on the
/// output device with gain and an optional peak limiter applied. A `monitorOnly` tap leaves
/// the app's audio alone and only measures its level.
final class AppTap: MixerTap {
    let params: TapParameters
    let monitorOnly: Bool
    let processObjects: [AudioObjectID]

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private struct RenderContext {
        let params: Unmanaged<TapParameters>
        let monitorOnly: Bool
        var state: DSPState
    }
    private var context: UnsafeMutablePointer<RenderContext>?

    init(processObjects: [AudioObjectID], outputDevice: AudioObjectID, params: TapParameters, name: String,
         monitorOnly: Bool = false) throws {
        self.processObjects = processObjects
        self.params = params
        self.monitorOnly = monitorOnly
        do {
            try start(outputDevice: outputDevice, name: name)
        } catch {
            stop()
            throw error
        }
    }

    deinit { stop() }

    private func start(outputDevice: AudioObjectID, name: String) throws {
        guard let outputUID = outputDevice.readString(kAudioDevicePropertyDeviceUID) else {
            throw CoreAudioError(status: -1, what: "Reading output device UID")
        }

        let description = CATapDescription(stereoMixdownOfProcesses: processObjects)
        description.name = "EasyVolume \(name)"
        description.isPrivate = true
        description.muteBehavior = monitorOnly ? .unmuted : .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(description, &tapID), "Creating process tap for \(name)")

        guard let tapUID = tapID.readString(kAudioTapPropertyUID) else {
            throw CoreAudioError(status: -1, what: "Reading tap UID")
        }

        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: "EasyVolume \(name)",
            kAudioAggregateDeviceUIDKey: "EasyVolume-" + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapUIDKey: tapUID,
                kAudioSubTapDriftCompensationKey: true,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregateID),
                  "Creating aggregate device for \(name)")

        var dsp = DSPState()
        dsp.configure(sampleRate: aggregateID.read(kAudioDevicePropertyNominalSampleRate, default: Float64(48_000)))
        dsp.currentGain = Double(params.gain)
        // A C IOProc avoids both dispatch and Swift block-bridging retains. The
        // context has one writer (HAL) between AudioDeviceStart and teardown.
        let render = UnsafeMutablePointer<RenderContext>.allocate(capacity: 1)
        render.initialize(to: RenderContext(params: .passRetained(params), monitorOnly: monitorOnly, state: dsp))
        context = render
        try check(AudioDeviceCreateIOProcID(aggregateID, { _, _, input, _, output, _, raw in
            guard let render = raw?.assumingMemoryBound(to: RenderContext.self) else { return kAudio_ParamError }
            // The context owns params through teardown. Borrow without ARC on this thread.
            render.pointee.params._withUnsafeGuaranteedRef { params in
                process(input: input, output: output, params: params,
                        monitorOnly: render.pointee.monitorOnly, state: &render.pointee.state)
            }
            return noErr
        }, render, &ioProcID), "Creating IOProc for \(name)")
        guard let ioProcID else { throw CoreAudioError(status: -1, what: "Missing IOProc") }
        disableNonTapInputs()
        try check(AudioDeviceStart(aggregateID, ioProcID), "Starting audio for \(name)")
    }

    /// If the output device also has inputs (a headset mic), the aggregate exposes them before
    /// the tap. Tell the HAL our IOProc doesn't use them so the mic is never opened (which
    /// would also drop Bluetooth headsets to their low-quality call codec).
    private func disableNonTapInputs() {
        guard let ioProcID else { return }
        var addr = address(kAudioDevicePropertyIOProcStreamUsage, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(aggregateID, &addr, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioHardwareIOProcStreamUsage>.size, size <= 1 << 20 else { return }
        let capacity = size
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        let usage = raw.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1)
        usage.pointee.mIOProc = unsafeBitCast(ioProcID, to: UnsafeMutableRawPointer.self)
        guard AudioObjectGetPropertyData(aggregateID, &addr, 0, nil, &size, raw) == noErr,
              size <= capacity, Self.selectTapStream(raw, byteCount: Int(size)) else { return }
        AudioObjectSetPropertyData(aggregateID, &addr, 0, nil, size, raw)
    }

    static func selectTapStream(_ raw: UnsafeMutableRawPointer, byteCount: Int) -> Bool {
        typealias Usage = AudioHardwareIOProcStreamUsage
        guard byteCount >= MemoryLayout<Usage>.size,
              let offset = MemoryLayout<Usage>.offset(of: \.mStreamIsOn) else { return false }
        let count = Int(raw.assumingMemoryBound(to: Usage.self).pointee.mNumberStreams)
        guard count > 1, count <= (byteCount - offset) / MemoryLayout<UInt32>.stride else { return false }
        let flags = (raw + offset).assumingMemoryBound(to: UInt32.self)
        for i in 0..<count { flags[i] = i == count - 1 ? 1 : 0 }
        return true
    }

    func stop() {
        var detached = true
        if let ioProcID {
            AudioDeviceStop(aggregateID, ioProcID)
            detached = AudioDeviceDestroyIOProcID(aggregateID, ioProcID) == noErr
            self.ioProcID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            let status = AudioHardwareDestroyAggregateDevice(aggregateID)
            detached = detached || status == noErr || status == kAudioHardwareBadObjectError
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        // Never free a callback's storage if HAL refused both detach operations.
        if detached, let context {
            context.pointee.params.release()
            context.deinitialize(count: 1)
            context.deallocate()
        }
        context = nil
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }
}

// MARK: - Realtime processing

/// Gentle knee above 0.95 so boosted audio saturates softly instead of hard-clipping at the DAC.
@inline(__always)
private func softClip(_ x: Float) -> Float {
    let knee: Float = 0.95
    let a = abs(x)
    guard a > knee else { return x }
    let over = (a - knee) / (1 - knee)
    let shaped = knee + (1 - knee) * (over / (1 + over))
    return x < 0 ? -shaped : shaped
}

private extension AudioBuffer {
    var frames: Int {
        guard mNumberChannels > 0 else { return 0 }
        return Int(mDataByteSize) / (MemoryLayout<Float>.stride * Int(mNumberChannels))
    }

    func silence() {
        if let mData { memset(mData, 0, Int(mDataByteSize)) }
    }
}

// HAL supplies a variable-length C array starting at the final struct member.
// A buffer view avoids generic CoreAudio collection metadata on the render thread.
private func buffers(_ list: UnsafePointer<AudioBufferList>) -> UnsafeBufferPointer<AudioBuffer> {
    let offset = MemoryLayout<AudioBufferList>.size - MemoryLayout<AudioBuffer>.size
    let base = (UnsafeRawPointer(list) + offset).assumingMemoryBound(to: AudioBuffer.self)
    return UnsafeBufferPointer(start: base, count: Int(list.pointee.mNumberBuffers))
}

@inline(__always)
func process(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>,
             params: TapParameters, monitorOnly: Bool, state: inout DSPState) {
    let inputs = buffers(input), outputs = buffers(UnsafePointer(output))
    let metering = params.meteringEnabled.load(ordering: .relaxed)
    let detect = params.detectSignal.load(ordering: .relaxed)

    // The tap is the final input stream, after any disabled microphone streams.
    guard let tap = inputs.last, let inData = tap.mData?.assumingMemoryBound(to: Float.self),
          tap.frames > 0 else {
        for buffer in outputs { buffer.silence() }
        return
    }
    let inChannels = Int(tap.mNumberChannels)
    let rightIn = min(1, inChannels - 1)
    var peak: Float = 0
    if monitorOnly {
        for buffer in outputs { buffer.silence() }
        guard metering || detect else { return }
        for i in 0..<(tap.frames * inChannels) {
            peak = max(peak, abs(inData[i]))
            if !metering && peak > 0 { break }
        }
        if detect && peak > 0 { params.reportInputSignal() }
        if metering { params.report(peak: peak, reduction: 1) }
        return
    }

    guard let first = outputs.first, let outLeft = first.mData?.assumingMemoryBound(to: Float.self),
          first.frames > 0 else {
        for buffer in outputs { buffer.silence() }
        return
    }
    let outChannels = Int(first.mNumberChannels)
    var frames = min(tap.frames, first.frames)
    var outRight: UnsafeMutablePointer<Float>?
    if outChannels == 1 && outputs.count >= 2 {
        let right = outputs[1]
        guard right.mNumberChannels == 1, let data = right.mData, right.frames > 0 else {
            for buffer in outputs { buffer.silence() }
            return
        }
        outRight = data.assumingMemoryBound(to: Float.self)
        frames = min(frames, right.frames)
    }
    // Skip clearing only buffers that will be completely overwritten.
    for i in 0..<outputs.count {
        let buffer = outputs[i]
        if i > 0 && (i != 1 || outRight == nil) || buffer.mNumberChannels > 2 ||
            Int(buffer.mDataByteSize) != frames * Int(buffer.mNumberChannels) * MemoryLayout<Float>.stride {
            buffer.silence()
        }
    }

    let targetGain = Double(params.gain)
    let limiterOn = params.limiterEnabled
    if !limiterOn { state.envelope = 1 }
    // The usual hidden stereo path has no per-frame control work and can vectorize.
    if !metering && !detect && !limiterOn && inChannels == 2 && outChannels == 2 &&
        state.currentGain == targetGain && targetGain <= 1 {
        let gain = Float(targetGain)
        for i in 0..<(frames * 2) { outLeft[i] = inData[i] * gain }
        return
    }
    let threshold = max(params.threshold, 0.001)
    var deepest: Float = 1
    var heard = false
    for frame in 0..<frames {
        if state.currentGain != targetGain {
            let delta = targetGain - state.currentGain
            state.currentGain = abs(delta) <= 1e-6 ? targetGain : state.currentGain + delta * Double(state.gainSmoothCoef)
        }
        let gain = Float(state.currentGain)
        let inL = inData[frame * inChannels], inR = inData[frame * inChannels + rightIn]
        if detect && !heard { heard = inL != 0 || inR != 0 }
        var l = inL * gain
        var r = inR * gain

        if limiterOn {
            // Stereo-linked peak limiter: instant attack, smooth release.
            let level = max(abs(l), abs(r))
            let target: Float = level > threshold ? threshold / level : 1
            if target < state.envelope {
                state.envelope = target
            } else {
                state.envelope += (target - state.envelope) * state.releaseCoef
            }
            l *= state.envelope
            r *= state.envelope
            if metering { deepest = min(deepest, state.envelope) }
        }

        if gain > 1 {
            l = softClip(l)
            r = softClip(r)
        }
        if metering { peak = max(peak, abs(l), abs(r)) }

        if let outRight {
            outLeft[frame] = l
            outRight[frame] = r
        } else if outChannels >= 2 {
            outLeft[frame * outChannels] = l
            outLeft[frame * outChannels + 1] = r
        } else {
            outLeft[frame] = (l + r) * 0.5
        }
    }

    if heard { params.reportInputSignal() }
    if metering { params.report(peak: peak, reduction: deepest) }
}
