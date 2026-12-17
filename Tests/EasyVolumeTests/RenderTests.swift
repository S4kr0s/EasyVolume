import CoreAudio
import XCTest
@testable import EasyVolume

final class RenderTests: XCTestCase {
    let params = TapParameters()
    var dsp = DSPState()

    private func render(_ samples: [Float], channels: UInt32 = 2, monitor: Bool = false,
                        rightBytes: Int? = nil, missingRight: Bool = false) -> ([Float], [Float]) {
        let frames = samples.count / 2
        var left = [Float](repeating: 9, count: frames * Int(channels))
        var right = [Float](repeating: 9, count: frames + 1)
        let outputs = AudioBufferList.allocate(maximumBuffers: rightBytes == nil ? 1 : 2)
        defer { free(outputs.unsafeMutablePointer) }
        samples.withUnsafeBytes { input in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                mNumberChannels: 2, mDataByteSize: UInt32(input.count), mData: UnsafeMutableRawPointer(mutating: input.baseAddress)))
            left.withUnsafeMutableBytes { first in
                right.withUnsafeMutableBytes { second in
                    outputs[0] = AudioBuffer(mNumberChannels: channels, mDataByteSize: UInt32(first.count), mData: first.baseAddress)
                    if let rightBytes {
                        outputs[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(rightBytes),
                                                 mData: missingRight ? nil : second.baseAddress)
                    }
                    process(input: &list, output: outputs.unsafeMutablePointer, params: params, monitorOnly: monitor, state: &dsp)
                }
            }
        }
        return (left, right)
    }

    func testPlanarBoundsAndMissingRight() {
        let samples: [Float] = [1, -1, 0.5, 0.25]
        let (left, right) = render(samples, channels: 1, rightBytes: 4)
        XCTAssertEqual(left, [1, 0])
        XCTAssertEqual(right, [-1, 9, 9])
        XCTAssertEqual(render(samples, channels: 1, rightBytes: 8, missingRight: true).0, [0, 0])
        XCTAssertEqual(render(samples, channels: 1, rightBytes: 0).1, [9, 9, 9])
        XCTAssertEqual(render(samples, channels: 1).0, [0, 0.375])
        XCTAssertEqual(render(samples, channels: 4).0, [1, -1, 0, 0, 0.5, 0.25, 0, 0])
    }

    func testPlanarStressPreservesGuardSamples() {
        let samples = [Float](repeating: 0.5, count: 128)
        for size in 0...256 {
            let (left, right) = render(samples, channels: 1, rightBytes: size)
            XCTAssertTrue(left.prefix(size / 4).allSatisfy { $0 == 0.5 })
            XCTAssertTrue(left.dropFirst(size / 4).allSatisfy { $0 == 0 })
            XCTAssertTrue(right.prefix(size / 4).allSatisfy { $0 == 0.5 })
            XCTAssertTrue(right.dropFirst((size + 3) / 4).allSatisfy { $0 == 9 })
        }
    }

    func testMalformedStreamUsageCannotOverwriteFlags() throws {
        typealias Usage = AudioHardwareIOProcStreamUsage
        let offset = try XCTUnwrap(MemoryLayout<Usage>.offset(of: \.mStreamIsOn))
        let raw = UnsafeMutableRawPointer.allocate(byteCount: offset + 12, alignment: 16)
        defer { raw.deallocate() }
        let usage = raw.bindMemory(to: Usage.self, capacity: 1)
        usage.initialize(to: Usage(mIOProc: raw, mNumberStreams: 0, mStreamIsOn: 0))
        let flags = (raw + offset).assumingMemoryBound(to: UInt32.self)
        for count in [0, 1, 3, 1000, UInt32.max] {
            usage.pointee.mNumberStreams = count
            flags[0] = 9
            XCTAssertFalse(AppTap.selectTapStream(raw, byteCount: offset + 8))
            XCTAssertEqual(flags[0], 9)
        }
        usage.pointee.mNumberStreams = 2
        XCTAssertFalse(AppTap.selectTapStream(raw, byteCount: offset + 7))
        XCTAssertTrue(AppTap.selectTapStream(raw, byteCount: offset + 8))
        XCTAssertEqual(flags[0], 0)
        XCTAssertEqual(flags[1], 1)
    }

    func testSteadyGainSkipsKneeAndBoostClipsSymmetrically() {
        XCTAssertEqual(render([1, -1]).0, [1, -1])
        dsp.currentGain = 0.5
        params.gain = 0.5
        XCTAssertEqual(render([1, -1]).0, [0.5, -0.5])
        dsp.currentGain = 2
        params.gain = 2
        let boosted = render([1, -1]).0
        XCTAssertGreaterThan(boosted[0], 0.95)
        XCTAssertLessThan(boosted[0], 1)
        XCTAssertEqual(boosted[0], -boosted[1])
    }

    func testSteadyStereoFastPathMatchesMeteredOutput() {
        let samples = (0..<2048).map { sin(Float($0)) }
        for step in 0...100 {
            params.gain = Float(step) / 100
            dsp.currentGain = Double(params.gain)
            params.meteringEnabled.store(false, ordering: .relaxed)
            let fast = render(samples).0
            params.meteringEnabled.store(true, ordering: .relaxed)
            XCTAssertEqual(fast, render(samples).0)
        }
    }

    func testConcurrentParameterChangesAndMeterResets() {
        let p = params
        dsp.configure(sampleRate: 48_000)
        DispatchQueue.concurrentPerform(iterations: 2) { worker in
            if worker == 0 {
                for tick in 0..<10_000 {
                    p.gain = Float(tick % 201) / 100
                    p.limiterEnabled = tick.isMultiple(of: 3)
                    p.meteringEnabled.store(tick.isMultiple(of: 2), ordering: .relaxed)
                    let meter = p.takeMeters()
                    XCTAssertTrue((0...1).contains(meter.reduction))
                    XCTAssertTrue((0...1).contains(meter.peak))
                }
            } else {
                for _ in 0..<1000 {
                    let samples = self.render([Float](repeating: 0.75, count: 128)).0
                    XCTAssertTrue(samples.allSatisfy { $0.isFinite && abs($0) <= 1 })
                }
            }
        }
    }

    func testGainGlidesAndSnapsToExactTarget() {
        dsp.configure(sampleRate: 48_000)
        for target: Float in [0, 1.5, 0.25, 1] {
            params.gain = target
            _ = render([1, -1])
            XCTAssertNotEqual(dsp.currentGain, Double(target))
            _ = render([Float](repeating: 1, count: 48_000))
            XCTAssertEqual(dsp.currentGain, Double(target))
            dsp.currentGain += 0.0000005
            _ = render([1, -1])
            XCTAssertEqual(dsp.currentGain, Double(target))
        }
    }

    func testStereoLimiterAndHiddenPermissionProbe() {
        params.limiterEnabled = true
        params.threshold = 0.25
        params.detectSignal.store(true, ordering: .relaxed)
        XCTAssertEqual(render([1, -0.5]).0, [0.25, -0.125])
        XCTAssertTrue(params.takeInputSignal())
        XCTAssertEqual(params.takeMeters().peak, 0)
        XCTAssertEqual(render([1, 0], monitor: true).0, [0, 0])
        XCTAssertTrue(params.takeInputSignal())
        params.meteringEnabled.store(true, ordering: .relaxed)
        _ = render([1, -0.5])
        let meters = params.takeMeters()
        XCTAssertEqual(meters.peak, 0.25)
        XCTAssertEqual(meters.reduction, 0.25)
        XCTAssertEqual(render([1, -0.5], monitor: true).0, [0, 0])
        XCTAssertEqual(params.takeMeters().peak, 1)
        params.limiterEnabled = false
        _ = render([1, -0.5])
        XCTAssertEqual(dsp.envelope, 1)
    }
}
