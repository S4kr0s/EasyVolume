import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Lock-free atomic state shared with the HAL IOProc via raw pointer (zero ARC on audio thread).
struct TapAtomics: ~Copyable {
    let metering = Atomic<Bool>(false), detect = Atomic<Bool>(false)
    let gainBits = Atomic<UInt32>(Float(1).bitPattern), thresholdBits = Atomic<UInt32>(Float(1).bitPattern)
    let limiterOn = Atomic<Bool>(false), inputSignal = Atomic<Bool>(false)
    let peakBits = Atomic<UInt32>(0), reductionBits = Atomic<UInt32>(Float(1).bitPattern)
}

@inline(__always) private func loadAtomic(_ a: borrowing Atomic<Bool>, _ o: AtomicLoadOrdering) -> Bool {
    o == .acquiring ? a.load(ordering: .acquiring) : o == .sequentiallyConsistent ? a.load(ordering: .sequentiallyConsistent) : a.load(ordering: .relaxed)
}
@inline(__always) private func storeAtomic(_ a: borrowing Atomic<Bool>, _ v: Bool, _ o: AtomicStoreOrdering) {
    if o == .releasing { a.store(v, ordering: .releasing) } else if o == .sequentiallyConsistent { a.store(v, ordering: .sequentiallyConsistent) } else { a.store(v, ordering: .relaxed) }
}

struct AtomicFlagRef: Sendable {
    nonisolated(unsafe) let raw: UnsafeMutablePointer<TapAtomics>; let detect: Bool
    @inline(__always) func load(ordering o: AtomicLoadOrdering) -> Bool { detect ? loadAtomic(raw.pointee.detect, o) : loadAtomic(raw.pointee.metering, o) }
    @inline(__always) func store(_ v: Bool, ordering o: AtomicStoreOrdering) { if detect { storeAtomic(raw.pointee.detect, v, o) } else { storeAtomic(raw.pointee.metering, v, o) } }
}

final class TapParameters: Sendable {
    nonisolated(unsafe) let raw: UnsafeMutablePointer<TapAtomics>
    init() { raw = .allocate(capacity: 1); raw.initialize(to: TapAtomics()) }
    deinit { raw.deinitialize(count: 1); raw.deallocate() }

    var meteringEnabled: AtomicFlagRef { AtomicFlagRef(raw: raw, detect: false) }
    var detectSignal: AtomicFlagRef { AtomicFlagRef(raw: raw, detect: true) }
    var gain: Float { get { Float(bitPattern: raw.pointee.gainBits.load(ordering: .relaxed)) } set { raw.pointee.gainBits.store(newValue.bitPattern, ordering: .relaxed) } }
    var threshold: Float { get { Float(bitPattern: raw.pointee.thresholdBits.load(ordering: .relaxed)) } set { raw.pointee.thresholdBits.store(newValue.bitPattern, ordering: .relaxed) } }
    var limiterEnabled: Bool { get { raw.pointee.limiterOn.load(ordering: .relaxed) } set { raw.pointee.limiterOn.store(newValue, ordering: .relaxed) } }

    func report(peak: Float, reduction: Float) { reportAtomics(raw, peak: peak, reduction: reduction) }
    func reportInputSignal() { raw.pointee.inputSignal.store(true, ordering: .relaxed) }
    func takeInputSignal() -> Bool { raw.pointee.inputSignal.exchange(false, ordering: .relaxed) }
    func takeMeters() -> (peak: Float, reduction: Float) {
        (Float(bitPattern: raw.pointee.peakBits.exchange(0, ordering: .relaxed)),
         Float(bitPattern: raw.pointee.reductionBits.exchange(Float(1).bitPattern, ordering: .relaxed)))
    }
}

@inline(__always) private func reportAtomics(_ raw: UnsafeMutablePointer<TapAtomics>, peak: Float, reduction: Float) {
    if peak > 0, peak.isFinite { _ = raw.pointee.peakBits.max(peak.bitPattern, ordering: .relaxed) }
    if reduction >= 0, reduction < 1 { _ = raw.pointee.reductionBits.min(reduction == 0 ? 0 : reduction.bitPattern, ordering: .relaxed) }
}

struct DSPState {
    var currentGain: Double = 1, envelope: Float = 1, releaseCoef: Float = 0, gainSmoothCoef: Float = 0
    mutating func configure(sampleRate: Double) {
        let sr = Float(sampleRate > 0 ? sampleRate : 48_000)
        releaseCoef = 1 - exp(-1 / (0.15 * sr)); gainSmoothCoef = 1 - exp(-1 / (0.02 * sr))
    }
}

final class AppTap: MixerTap {
    let params: TapParameters, monitorOnly: Bool, processObjects: [AudioObjectID]
    private var tapID = AudioObjectID(kAudioObjectUnknown), aggregateID = AudioObjectID(kAudioObjectUnknown), ioProcID: AudioDeviceIOProcID?
    private struct RenderContext { let owner: Unmanaged<TapParameters>; let atomics: UnsafeMutablePointer<TapAtomics>; let monitorOnly: Bool; var state: DSPState }
    private var context: UnsafeMutablePointer<RenderContext>?

    init(processObjects: [AudioObjectID], outputDevice: AudioObjectID, params: TapParameters, name: String, monitorOnly: Bool = false) throws {
        self.processObjects = processObjects; self.params = params; self.monitorOnly = monitorOnly
        do { try start(outputDevice: outputDevice, name: name) } catch { stop(); throw error }
    }
    deinit { stop() }

    private func start(outputDevice: AudioObjectID, name: String) throws {
        guard let outputUID = outputDevice.readString(kAudioDevicePropertyDeviceUID) else { throw CoreAudioError(status: -1, what: "Reading output device UID") }
        let desc = CATapDescription(stereoMixdownOfProcesses: processObjects)
        desc.name = "EasyVolume \(name)"; desc.isPrivate = true; desc.muteBehavior = monitorOnly ? .unmuted : .mutedWhenTapped
        try check(AudioHardwareCreateProcessTap(desc, &tapID), "Creating process tap for \(name)")
        guard let tapUID = tapID.readString(kAudioTapPropertyUID) else { throw CoreAudioError(status: -1, what: "Reading tap UID") }
        let comp: [String: Any] = [
            kAudioAggregateDeviceNameKey: "EasyVolume \(name)", kAudioAggregateDeviceUIDKey: "EasyVolume-" + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID, kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: true]],
        ]
        try check(AudioHardwareCreateAggregateDevice(comp as CFDictionary, &aggregateID), "Creating aggregate device for \(name)")
        var dsp = DSPState()
        dsp.configure(sampleRate: aggregateID.read(kAudioDevicePropertyNominalSampleRate, default: Float64(48_000)))
        dsp.currentGain = Double(params.gain)
        let render = UnsafeMutablePointer<RenderContext>.allocate(capacity: 1)
        render.initialize(to: RenderContext(owner: .passRetained(params), atomics: params.raw, monitorOnly: monitorOnly, state: dsp))
        context = render
        // Pure C IOProc operating strictly on raw pointer atomics: zero ARC, locks, or allocations.
        try check(AudioDeviceCreateIOProcID(aggregateID, { _, _, input, _, output, _, raw in
            guard let r = raw?.assumingMemoryBound(to: RenderContext.self) else { return kAudio_ParamError }
            processAudio(input: input, output: output, atomics: r.pointee.atomics, monitorOnly: r.pointee.monitorOnly, state: &r.pointee.state)
            return noErr
        }, render, &ioProcID), "Creating IOProc for \(name)")
        guard let ioProcID else { throw CoreAudioError(status: -1, what: "Missing IOProc") }
        disableNonTapInputs()
        try check(AudioDeviceStart(aggregateID, ioProcID), "Starting audio for \(name)")
    }

    private func disableNonTapInputs() {
        guard let ioProcID else { return }
        var addr = address(kAudioDevicePropertyIOProcStreamUsage, scope: kAudioObjectPropertyScopeInput), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(aggregateID, &addr, 0, nil, &size) == noErr,
              size >= MemoryLayout<AudioHardwareIOProcStreamUsage>.size, size <= 1 << 20 else { return }
        let cap = size, raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16); defer { raw.deallocate() }
        raw.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1).pointee.mIOProc = unsafeBitCast(ioProcID, to: UnsafeMutableRawPointer.self)
        guard AudioObjectGetPropertyData(aggregateID, &addr, 0, nil, &size, raw) == noErr,
              size <= cap, Self.selectTapStream(raw, byteCount: Int(size)) else { return }
        AudioObjectSetPropertyData(aggregateID, &addr, 0, nil, size, raw)
    }

    static func selectTapStream(_ raw: UnsafeMutableRawPointer, byteCount: Int) -> Bool {
        typealias Usage = AudioHardwareIOProcStreamUsage
        guard byteCount >= MemoryLayout<Usage>.size, let offset = MemoryLayout<Usage>.offset(of: \.mStreamIsOn) else { return false }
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
            detached = AudioDeviceDestroyIOProcID(aggregateID, ioProcID) == noErr; self.ioProcID = nil
        }
        if aggregateID != kAudioObjectUnknown {
            let st = AudioHardwareDestroyAggregateDevice(aggregateID)
            detached = detached || st == noErr || st == kAudioHardwareBadObjectError; aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        if detached, let context { context.pointee.owner.release(); context.deinitialize(count: 1); context.deallocate() }
        context = nil
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID); tapID = AudioObjectID(kAudioObjectUnknown) }
    }
}

@inline(__always) private func softClip(_ x: Float) -> Float {
    let knee: Float = 0.95, a = abs(x)
    guard a > knee else { return x }
    let over = (a - knee) / (1 - knee), shaped = knee + (1 - knee) * (over / (1 + over))
    return x < 0 ? -shaped : shaped
}

private extension AudioBuffer {
    var frames: Int { mNumberChannels > 0 ? Int(mDataByteSize) / (MemoryLayout<Float>.stride * Int(mNumberChannels)) : 0 }
    func silence() { if let mData { memset(mData, 0, Int(mDataByteSize)) } }
}

private func buffers(_ list: UnsafePointer<AudioBufferList>) -> UnsafeBufferPointer<AudioBuffer> {
    let off = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers) ?? (MemoryLayout<AudioBufferList>.size - MemoryLayout<AudioBuffer>.size)
    return UnsafeBufferPointer(start: (UnsafeRawPointer(list) + off).assumingMemoryBound(to: AudioBuffer.self), count: Int(list.pointee.mNumberBuffers))
}

func process(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>,
             params: TapParameters, monitorOnly: Bool, state: inout DSPState) {
    processAudio(input: input, output: output, atomics: params.raw, monitorOnly: monitorOnly, state: &state)
}

@inline(__always) private func processAudio(input: UnsafePointer<AudioBufferList>, output: UnsafeMutablePointer<AudioBufferList>,
                                            atomics: UnsafeMutablePointer<TapAtomics>, monitorOnly: Bool, state: inout DSPState) {
    let inputs = buffers(input), outputs = buffers(UnsafePointer(output))
    let metering = atomics.pointee.metering.load(ordering: .relaxed), detect = atomics.pointee.detect.load(ordering: .relaxed)
    guard let tap = inputs.last, let inData = tap.mData?.assumingMemoryBound(to: Float.self), tap.frames > 0 else {
        for b in outputs { b.silence() }; return
    }
    let inCh = Int(tap.mNumberChannels), rightIn = min(1, inCh - 1)
    var peak: Float = 0
    if monitorOnly {
        for b in outputs { b.silence() }
        guard metering || detect else { return }
        for i in 0..<(tap.frames * inCh) { peak = max(peak, abs(inData[i])); if !metering && peak > 0 { break } }
        if detect && peak > 0 { atomics.pointee.inputSignal.store(true, ordering: .relaxed) }
        if metering { reportAtomics(atomics, peak: peak, reduction: 1) }
        return
    }
    guard let first = outputs.first, let outLeft = first.mData?.assumingMemoryBound(to: Float.self), first.frames > 0 else {
        for b in outputs { b.silence() }; return
    }
    let outCh = Int(first.mNumberChannels)
    var frames = min(tap.frames, first.frames), outRight: UnsafeMutablePointer<Float>?
    if outCh == 1 && outputs.count >= 2 {
        let r = outputs[1]
        guard r.mNumberChannels == 1, let data = r.mData, r.frames > 0 else { for b in outputs { b.silence() }; return }
        outRight = data.assumingMemoryBound(to: Float.self); frames = min(frames, r.frames)
    }
    for i in 0..<outputs.count {
        let b = outputs[i]
        if i > 0 && (i != 1 || outRight == nil) || b.mNumberChannels > 2 ||
            Int(b.mDataByteSize) != frames * Int(b.mNumberChannels) * MemoryLayout<Float>.stride { b.silence() }
    }
    let targetGain = Double(Float(bitPattern: atomics.pointee.gainBits.load(ordering: .relaxed)))
    let limiterOn = atomics.pointee.limiterOn.load(ordering: .relaxed)
    if !limiterOn { state.envelope = 1 }
    if !metering && !detect && !limiterOn && inCh == 2 && outCh == 2 && state.currentGain == targetGain && targetGain <= 1 {
        let gain = Float(targetGain); for i in 0..<(frames * 2) { outLeft[i] = inData[i] * gain }; return
    }
    let threshold = max(Float(bitPattern: atomics.pointee.thresholdBits.load(ordering: .relaxed)), 0.001)
    var deepest: Float = 1, heard = false
    for frame in 0..<frames {
        if state.currentGain != targetGain {
            let d = targetGain - state.currentGain
            state.currentGain = abs(d) <= 1e-6 ? targetGain : state.currentGain + d * Double(state.gainSmoothCoef)
        }
        let gain = Float(state.currentGain), inL = inData[frame * inCh], inR = inData[frame * inCh + rightIn]
        if detect && !heard { heard = inL != 0 || inR != 0 }
        var l = inL * gain, r = inR * gain
        if limiterOn {
            let lvl = max(abs(l), abs(r)), target: Float = lvl > threshold ? threshold / lvl : 1
            state.envelope = target < state.envelope ? target : state.envelope + (target - state.envelope) * state.releaseCoef
            l *= state.envelope; r *= state.envelope; if metering { deepest = min(deepest, state.envelope) }
        }
        if gain > 1 { l = softClip(l); r = softClip(r) }
        if metering { peak = max(peak, abs(l), abs(r)) }
        if let outRight { outLeft[frame] = l; outRight[frame] = r }
        else if outCh >= 2 { outLeft[frame * outCh] = l; outLeft[frame * outCh + 1] = r }
        else { outLeft[frame] = (l + r) * 0.5 }
    }
    if heard { atomics.pointee.inputSignal.store(true, ordering: .relaxed) }
    if metering { reportAtomics(atomics, peak: peak, reduction: deepest) }
}
