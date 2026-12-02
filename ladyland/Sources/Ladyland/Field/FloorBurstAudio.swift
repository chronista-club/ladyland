import AVFoundation
import Darwin
import Foundation
import Synchronization

enum FloorBurstClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func ticksToMicros(_ ticks: UInt64) -> Int64 {
        let nanos = UInt128(ticks) * UInt128(max(1, timebase.numer)) / UInt128(max(1, timebase.denom))
        return Int64(truncatingIfNeeded: nanos / 1_000)
    }

    static func nowMicros() -> Int64 { ticksToMicros(mach_absolute_time()) }
}

/// floor-burst/src/audio.rs: 32-byte header + interleaved stereo PCM S24LE.
struct FloorBurstAudioChunk: Sendable {
    static let sampleRate = 48_000
    static let framesPerChunk = 480
    static let chunkDurationUs: Int64 = 10_000

    var seq: UInt64
    var beginTimeUs: Int64
    var beginBeats: Int64
    let left: [Float]
    let right: [Float]

    func encode() -> Data {
        precondition(left.count == right.count && left.count <= UInt16.max)
        var bytes = Data(capacity: 32 + left.count * 6)
        bytes.appendInteger(seq.littleEndian)
        bytes.appendInteger(beginTimeUs.littleEndian)
        bytes.appendInteger(beginBeats.littleEndian)
        bytes.appendInteger(UInt16(left.count).littleEndian)
        bytes.appendInteger(UInt32(Self.sampleRate).littleEndian)
        bytes.append(contentsOf: [2, 1])
        for (l, r) in zip(left, right) {
            Self.appendSample(l, to: &bytes)
            Self.appendSample(r, to: &bytes)
        }
        return bytes
    }

    static func decode(_ bytes: Data) -> Self? {
        guard bytes.count >= 32 else { return nil }
        return bytes.withUnsafeBytes { raw in
            let frames = Int(UInt16(littleEndian: raw.loadUnaligned(fromByteOffset: 24, as: UInt16.self)))
            guard raw.count == 32 + frames * 6,
                  UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 26, as: UInt32.self)) == sampleRate,
                  raw[30] == 2, raw[31] == 1 else { return nil }
            func sample(_ offset: Int) -> Float {
                let bits = Int32(raw[offset]) | (Int32(raw[offset + 1]) << 8) | (Int32(raw[offset + 2]) << 16)
                return Float((bits << 8) >> 8) / 8_388_608
            }
            return Self(
                seq: UInt64(littleEndian: raw.loadUnaligned(as: UInt64.self)),
                beginTimeUs: Int64(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: Int64.self)),
                beginBeats: Int64(littleEndian: raw.loadUnaligned(fromByteOffset: 16, as: Int64.self)),
                left: (0..<frames).map { sample(32 + $0 * 6) },
                right: (0..<frames).map { sample(35 + $0 * 6) })
        }
    }

    private static func appendSample(_ sample: Float, to data: inout Data) {
        let scaled = (max(-1, min(1, sample.isNaN ? 0 : sample)) * 8_388_608).rounded()
        let value = Int32(min(scaled, 8_388_607))
        data.append(UInt8(truncatingIfNeeded: value))
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value >> 16))
    }
}

/// Worker-side streaming sinc resampler. A rational phase accumulator avoids drift and
/// the cutoff follows the lower Nyquist frequency when downsampling.
struct FloorBurstAudioPacker {
    static let playoutLeadUs: Int64 = 25_000
    private static let rate = FloorBurstAudioChunk.sampleRate
    private static let frames = FloorBurstAudioChunk.framesPerChunk
    private static let radius = 24
    private static let phases = 256
    private var inputRate = 0
    private var filters: [[Float]] = []
    private var phase = 0
    private var inputLeft: [Float] = []
    private var inputRight: [Float] = []
    private var outputLeft: [Float] = []
    private var outputRight: [Float] = []
    private var originTimeUs: Int64?
    private var emittedFrames: Int64 = 0
    private var seq: UInt64 = 0

    var horizonUs: Int64? {
        originTimeUs.map { $0 + emittedFrames * 1_000_000 / Int64(Self.rate) }
    }

    mutating func append(
        left: [Float], right: [Float]?, sampleRate: Int, nowUs: Int64, discontinuity: Bool = false
    ) -> [FloorBurstAudioChunk] {
        guard !left.isEmpty, right == nil || right?.count == left.count,
              (8_000...384_000).contains(sampleRate) else { return [] }
        if inputRate != sampleRate {
            inputRate = sampleRate
            filters = sampleRate == Self.rate ? [] : Self.makeFilters(inputRate: sampleRate)
            resetConverter()
        } else if discontinuity {
            resetConverter()
        }
        if let horizonUs, nowUs - horizonUs > 250_000 {
            originTimeUs = nil
            resetConverter()
        }
        if originTimeUs == nil {
            originTimeUs = nowUs + Self.playoutLeadUs
            emittedFrames = 0
        }

        if sampleRate == Self.rate {
            outputLeft.append(contentsOf: left)
            outputRight.append(contentsOf: right ?? left)
        } else {
            resample(left: left, right: right ?? left)
        }
        var chunks: [FloorBurstAudioChunk] = []
        var start = 0
        while start + Self.frames <= outputLeft.count, let horizonUs {
            let frames = start..<(start + Self.frames)
            chunks.append(FloorBurstAudioChunk(
                seq: seq, beginTimeUs: horizonUs, beginBeats: 0,
                left: Array(outputLeft[frames]), right: Array(outputRight[frames])))
            seq &+= 1
            emittedFrames += Int64(Self.frames)
            start += Self.frames
        }
        outputLeft.removeFirst(start)
        outputRight.removeFirst(start)
        return chunks
    }

    private mutating func resetConverter() {
        phase = 0
        inputLeft.removeAll(keepingCapacity: true)
        inputRight.removeAll(keepingCapacity: true)
        outputLeft.removeAll(keepingCapacity: true)
        outputRight.removeAll(keepingCapacity: true)
    }

    private mutating func resample(left: [Float], right: [Float]) {
        let radius = Self.radius
        if inputLeft.isEmpty {
            inputLeft = Array(repeating: left[0], count: radius)
            inputRight = Array(repeating: right[0], count: radius)
            phase = radius * Self.rate
        }
        inputLeft.append(contentsOf: left)
        inputRight.append(contentsOf: right)
        while phase / Self.rate + radius < inputLeft.count {
            let coefficients = filters[(phase % Self.rate) * Self.phases / Self.rate]
            let start = phase / Self.rate - radius + 1
            var l: Float = 0
            var r: Float = 0
            for i in coefficients.indices {
                l += coefficients[i] * inputLeft[start + i]
                r += coefficients[i] * inputRight[start + i]
            }
            outputLeft.append(l)
            outputRight.append(r)
            phase += inputRate
        }
        let consumed = phase / Self.rate - radius
        inputLeft.removeFirst(consumed)
        inputRight.removeFirst(consumed)
        phase -= consumed * Self.rate
    }

    private static func makeFilters(inputRate: Int) -> [[Float]] {
        let cutoff = 0.94 * min(1, Double(rate) / Double(inputRate))
        return (0..<phases).map { phase in
            let fraction = Double(phase) / Double(phases)
            let taps = ((1 - radius)...radius).map { tap in
                let x = Double(tap) - fraction
                let angle = Double.pi * x / Double(radius)
                let window = 0.42 + 0.5 * cos(angle) + 0.08 * cos(2 * angle)
                let sinc = x == 0 ? cutoff : sin(.pi * x * cutoff) / (.pi * x)
                return window * sinc
            }
            let gain = taps.reduce(0, +)
            return taps.map { Float($0 / gain) }
        }
    }
}

/// Preallocated SPSC ring. The AVAudio tap only copies samples and publishes the slot
/// with release ordering. The worker releases a slot after copying it out.
final class FloorBurstCapture: @unchecked Sendable {
    struct Block {
        let left: [Float]
        let right: [Float]
        let sampleRate: Int
        let position: Int64
    }

    private struct Slot {
        var count = 0
        var rate = 0
        var position: Int64 = 0
    }

    private static let capacity = 16
    private static let framesPerSlot = 4_096
    private let samples = UnsafeMutablePointer<Float>.allocate(
        capacity: capacity * framesPerSlot * 2)
    private let slots = UnsafeMutablePointer<Slot>.allocate(capacity: capacity)
    private let read = Atomic<Int>(0)
    private let written = Atomic<Int>(0)
    private let copying = Atomic<Bool>(false)
    private var nextPosition: Int64 = 0

    init() {
        samples.initialize(repeating: 0, count: Self.capacity * Self.framesPerSlot * 2)
        slots.initialize(repeating: Slot(), count: Self.capacity)
    }

    deinit {
        slots.deinitialize(count: Self.capacity)
        slots.deallocate()
        samples.deinitialize(count: Self.capacity * Self.framesPerSlot * 2)
        samples.deallocate()
    }

    func copy(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime? = nil) {
        // A tap being replaced during a device change may still have a callback in flight.
        guard copying.compareExchange(expected: false, desired: true, ordering: .acquiring).exchanged else {
            return
        }
        defer { copying.store(false, ordering: .releasing) }
        guard let channels = buffer.floatChannelData else { return }
        let format = buffer.format
        let rate = format.sampleRate
        guard format.channelCount > 0, (8_000...384_000).contains(rate) else { return }
        let left = channels[0]
        let right = format.channelCount > 1 ? channels[1] : left
        let stride = buffer.stride
        let length = Int(buffer.frameLength)
        let position = time.flatMap { $0.isSampleTimeValid ? $0.sampleTime : nil } ?? nextPosition
        nextPosition = position + Int64(length)

        var offset = 0
        while offset < length {
            let head = written.load(ordering: .relaxed)
            guard head - read.load(ordering: .acquiring) < Self.capacity else { return }
            let slot = head % Self.capacity
            let count = min(Self.framesPerSlot, length - offset)
            let dstL = samples + slot * Self.framesPerSlot * 2
            let dstR = dstL + Self.framesPerSlot
            if stride == 1 {
                dstL.update(from: left + offset, count: count)
                dstR.update(from: right + offset, count: count)
            } else {
                for i in 0..<count {
                    let index = (offset + i) * stride
                    dstL[i] = left[index]
                    dstR[i] = right[index]
                }
            }
            slots[slot] = Slot(count: count, rate: Int(rate.rounded()), position: position + Int64(offset))
            written.store(head + 1, ordering: .releasing)
            offset += count
        }
    }

    func pop() -> Block? {
        let tail = read.load(ordering: .relaxed)
        guard tail < written.load(ordering: .acquiring) else { return nil }
        let slot = tail % Self.capacity
        let info = slots[slot]
        let left = samples + slot * Self.framesPerSlot * 2
        let right = left + Self.framesPerSlot
        let block = Block(
            left: Array(UnsafeBufferPointer(start: left, count: info.count)),
            right: Array(UnsafeBufferPointer(start: right, count: info.count)),
            sampleRate: info.rate, position: info.position)
        read.store(tail + 1, ordering: .releasing)
        return block
    }
}
