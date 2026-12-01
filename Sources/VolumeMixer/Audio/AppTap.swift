import AudioToolbox
import CoreAudio
import Foundation
import Synchronization

/// Parameters shared between the UI (main thread) and the realtime IOProc.
/// Floats are stored as their bit patterns in atomics so the audio thread never takes a lock.
final class TapParameters: @unchecked Sendable {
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
        if peak > Float(bitPattern: peakBits.load(ordering: .relaxed)) {
            peakBits.store(peak.bitPattern, ordering: .relaxed)
        }
        if reduction < Float(bitPattern: reductionBits.load(ordering: .relaxed)) {
            reductionBits.store(reduction.bitPattern, ordering: .relaxed)
        }
    }

    /// Audio thread: note that the tap delivered real (non-silent) audio.
    func reportInputSignal() {
        if !inputSignal.load(ordering: .relaxed) { inputSignal.store(true, ordering: .relaxed) }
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
private struct DSPState {
    var currentGain: Float = 1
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
    private(set) var processObjects: [AudioObjectID]

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "EasyVolume.io", qos: .userInteractive)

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
        dsp.currentGain = params.gain
        let params = self.params
        let monitorOnly = self.monitorOnly

        try check(AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, queue) { _, input, _, output, _ in
            process(input: input, output: output, params: params, monitorOnly: monitorOnly, state: &dsp)
        }, "Creating IOProc for \(name)")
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
              size >= UInt32(MemoryLayout<AudioHardwareIOProcStreamUsage>.size) else { return }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        let usage = raw.bindMemory(to: AudioHardwareIOProcStreamUsage.self, capacity: 1)
        usage.pointee.mIOProc = unsafeBitCast(ioProcID, to: UnsafeMutableRawPointer.self)
        guard AudioObjectGetPropertyData(aggregateID, &addr, 0, nil, &size, raw) == noErr else { return }
        let count = Int(usage.pointee.mNumberStreams)
        guard count > 1 else { return }
        let flags = (raw + MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!)
            .bindMemory(to: UInt32.self, capacity: count)
        for i in 0..<count { flags[i] = i == count - 1 ? 1 : 0 }
        AudioObjectSetPropertyData(aggregateID, &addr, 0, nil, size, raw)
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let ioProcID {
                AudioDeviceStop(aggregateID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
        }
        ioProcID = nil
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

private func frameCount(_ buf: AudioBuffer) -> Int {
    Int(buf.mDataByteSize) / (MemoryLayout<Float>.size * max(Int(buf.mNumberChannels), 1))
}

private func process(input: UnsafePointer<AudioBufferList>,
                     output: UnsafeMutablePointer<AudioBufferList>,
                     params: TapParameters,
                     monitorOnly: Bool,
                     state: inout DSPState) {
    let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
    let outList = UnsafeMutableAudioBufferListPointer(output)

    // Silence every output channel first; we only fill the first two.
    for buf in outList {
        if let data = buf.mData { memset(data, 0, Int(buf.mDataByteSize)) }
    }

    // The tap is the last input stream of the aggregate (the output device may contribute
    // its own input streams, e.g. a headset microphone, before it). It is interleaved stereo.
    guard let tapBuf = inList.last, let inData = tapBuf.mData?.assumingMemoryBound(to: Float.self),
          let firstOut = outList.first else { return }
    let inChannels = max(Int(tapBuf.mNumberChannels), 1)
    let rightIn = min(1, inChannels - 1)

    // Output is normally one interleaved buffer; fall back to planar (one buffer per channel).
    let outChannels = max(Int(firstOut.mNumberChannels), 1)
    let planar = outChannels == 1 && outList.count >= 2
    guard let outLeft = firstOut.mData?.assumingMemoryBound(to: Float.self) else { return }
    let outRight = planar ? outList[1].mData?.assumingMemoryBound(to: Float.self) : nil

    let frames = min(frameCount(tapBuf), frameCount(firstOut))
    guard frames > 0 else { return }

    if monitorOnly {
        // The app still plays normally; we only measure it (output stays silent).
        var peak: Float = 0
        for i in 0..<(frames * inChannels) { peak = max(peak, abs(inData[i])) }
        if peak > 0 { params.reportInputSignal() }
        params.report(peak: peak, reduction: 1)
        return
    }

    let targetGain = params.gain
    let limiterOn = params.limiterEnabled
    let threshold = max(params.threshold, 0.001)
    var peak: Float = 0
    var deepest: Float = 1
    var inputPeak: Float = 0

    for frame in 0..<frames {
        state.currentGain += (targetGain - state.currentGain) * state.gainSmoothCoef
        let inL = inData[frame * inChannels], inR = inData[frame * inChannels + rightIn]
        inputPeak = max(inputPeak, abs(inL), abs(inR))
        var l = inL * state.currentGain
        var r = inR * state.currentGain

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
            deepest = min(deepest, state.envelope)
        } else {
            state.envelope = 1
        }

        l = softClip(l)
        r = softClip(r)
        peak = max(peak, abs(l), abs(r))

        if planar {
            outLeft[frame] = l
            outRight?[frame] = r
        } else if outChannels >= 2 {
            outLeft[frame * outChannels] = l
            outLeft[frame * outChannels + 1] = r
        } else {
            outLeft[frame] = (l + r) * 0.5
        }
    }

    if inputPeak > 0 { params.reportInputSignal() }
    params.report(peak: peak, reduction: deepest)
}
