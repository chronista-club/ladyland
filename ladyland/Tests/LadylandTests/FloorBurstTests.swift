import AVFoundation
import Foundation
import Testing
import UnisonClient
@testable import Ladyland

@Suite(.serialized)
struct FloorBurstTests {
    private static let liveAddress = ProcessInfo.processInfo.environment["LADYLAND_TEST_FLOOR_BURST_ADDR"]
    @Test func audioWireBytes() throws {
        let left: [Float] = [0, 1, -1, 8_388_607.0 / 8_388_608, -8_388_608.0 / 8_388_608]
        let right: [Float] = [1.0 / 8_388_608, -1.0 / 8_388_608, -2, 2, 0]
        let padding = Array(repeating: Float.zero, count: 475)
        let chunk = FloorBurstAudioChunk(
            seq: 0x0807060504030201, beginTimeUs: -2, beginBeats: 1_000_000,
            left: left + padding, right: right + padding)
        let bytes = chunk.encode()
        #expect(bytes.count == 2_912)
        #expect(Array(bytes.prefix(32)) == [
            1, 2, 3, 4, 5, 6, 7, 8, 0xfe, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
            0x40, 0x42, 0x0f, 0, 0, 0, 0, 0, 0xe0, 1, 0x80, 0xbb, 0, 0, 2, 1,
        ])
        #expect(Array(bytes.dropFirst(32).prefix(30)) == [
            0, 0, 0, 1, 0, 0, 0xff, 0xff, 0x7f, 0xff, 0xff, 0xff,
            0, 0, 0x80, 0, 0, 0x80, 0xff, 0xff, 0x7f, 0xff, 0xff, 0x7f,
            0, 0, 0x80, 0, 0, 0,
        ])
        let decoded = try #require(FloorBurstAudioChunk.decode(bytes))
        #expect(decoded.seq == chunk.seq)
        #expect(decoded.beginTimeUs == -2)
        #expect(decoded.beginBeats == 1_000_000)
        #expect(decoded.encode() == bytes)
        #expect(FloorBurstAudioChunk.decode(bytes.dropLast()) == nil)
    }

    @Test(arguments: [44_100, 48_000, 96_000, 192_000])
    func conversionAndCarry(rate: Int) throws {
        var packer = FloorBurstAudioPacker()
        let frames = rate / 100
        let first = Array(repeating: Float(0.25), count: frames - 20)
        let second = Array(repeating: Float(0.25), count: frames + 80)
        let third = Array(repeating: Float(0.25), count: frames)
        func append(_ samples: [Float]) -> [FloorBurstAudioChunk] {
            packer.append(left: samples, right: rate == 44_100 ? nil : samples.map { -$0 },
                          sampleRate: rate, nowUs: 1_000_000)
        }
        #expect(append(first).isEmpty)
        let chunks = append(second) + append(third)
        #expect(chunks.map(\.seq) == [0, 1, 2])
        #expect(chunks.map(\.beginTimeUs) == [1_025_000, 1_035_000, 1_045_000])
        for chunk in chunks {
            #expect(chunk.left.count == 480)
            #expect(chunk.left.allSatisfy { abs($0 - 0.25) < 0.00001 })
            let right: Float = rate == 44_100 ? 0.25 : -0.25
            #expect(chunk.right.allSatisfy { abs($0 - right) < 0.00001 })
        }
    }

    @Test func lateAudioReanchorsAndDiscardsPartialChunk() {
        var packer = FloorBurstAudioPacker()
        let first = packer.append(left: Array(repeating: 0, count: 700), right: nil,
                                  sampleRate: 48_000, nowUs: 1_000_000)
        let next = packer.append(left: Array(repeating: 0.5, count: 480), right: nil,
                                 sampleRate: 48_000, nowUs: 1_400_000)
        #expect(first.map(\.beginTimeUs) == [1_025_000])
        #expect(next.map(\.beginTimeUs) == [1_425_000])
        #expect(next.map(\.seq) == [1])
        #expect(next.first?.left.allSatisfy { $0 == 0.5 } == true)
    }

    @Test func downsamplingRejectsFrequenciesAboveOutputNyquist() throws {
        func rms(frequency: Double) throws -> Double {
            let input = (0..<3_840).map { Float(sin(2 * .pi * frequency * Double($0) / 192_000)) }
            var packer = FloorBurstAudioPacker()
            let chunks = packer.append(left: input, right: nil, sampleRate: 192_000, nowUs: 0)
            let chunk = try #require(chunks.first)
            let samples = chunk.left.dropFirst(24)
            return sqrt(samples.reduce(0.0) { $0 + Double($1 * $1) } / Double(samples.count))
        }
        let passband = try rms(frequency: 1_000)
        let stopband = try rms(frequency: 40_000)
        #expect(passband > 0.65)
        #expect(stopband < 0.01)
    }

    @Test(arguments: [true, false], [1, 2, 4])
    func captureCopiesInterleavedAndPlanar(interleaved: Bool, channelCount: Int) throws {
        let tag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channelCount)
        let layout = try #require(AVAudioChannelLayout(layoutTag: tag))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 96_000,
                                   interleaved: interleaved, channelLayout: layout)
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2))
        pcm.frameLength = 2
        let channels = try #require(pcm.floatChannelData)
        for channel in 0..<channelCount {
            channels[channel][0] = Float(channel + 1)
            channels[channel][pcm.stride] = Float(channel + 3)
        }
        let capture = FloorBurstCapture()
        capture.copy(pcm)
        let block = try #require(capture.pop())
        #expect(block.sampleRate == 96_000)
        #expect(block.left == [1, 3])
        #expect(block.right == (channelCount == 1 ? [1, 3] : [2, 4]))
    }

    @Test(.enabled(if: liveAddress != nil))
    func liveProtocol() async throws {
        let address = try #require(Self.liveAddress)
        let endpoint = try #require(FloorBurstAddress(address))
        let raw = try await FloorBurstRawAudioStream.open(endpoint)
        defer { raw.close() }
        let connection = try await UnisonClient.connect(to: endpoint.unison, trust: .skipVerify)
        defer { Task { await connection.disconnect() } }
        let control = try await connection.openChannel(FloorBurstControlChannel())
        let now = FloorBurstClock.nowMicros() + 25_000
        let timeline = FloorBurstTimeline(bpm: 123, timeOriginUs: now)
        let set = try await control.request(timeline, timeout: .seconds(2))
        #expect(set.ok)
        let samples = Array(repeating: Float(0.25), count: 480)
        let chunk = FloorBurstAudioChunk(
            seq: 0, beginTimeUs: now, beginBeats: 0, left: samples, right: samples)
        try await raw.send(chunk.encode())
        try await raw.receiveAck()
        let energy = try await control.request(FloorBurstFeed(
            slot: ".energy", atTimeUs: now,
            value: FloorBurstEnergy(rms: 0.25, peak: 0.25, selectedTrack: 1, activeTracks: [])),
            timeout: .seconds(2))
        let horizon = now + 10_000
        let cue = try await control.request(FloorBurstFeed(
            slot: ".cue", atTimeUs: horizon, value: FloorBurstCue(kind: "drop", label: "Drop")),
            timeout: .seconds(2))
        let pulse = try await control.request(FloorBurstFeed(
            slot: ".pulse", atTimeUs: now,
            value: FloorBurstPulse(bpm: 123, playing: true, storyBeat: 0)),
            timeout: .seconds(2))
        #expect(energy.entry.atTimeUs == now)
        #expect(energy.entry.value.peak == 0.25)
        #expect(cue.entry.atTimeUs == horizon)
        #expect(cue.entry.value == FloorBurstCue(kind: "drop", label: "Drop"))
        #expect(pulse.entry.value == FloorBurstPulse(bpm: 123, playing: true, storyBeat: 0))
    }

    @Test(.enabled(if: liveAddress != nil))
    @MainActor
    func liveLinkStartsCaptureAndStops() async throws {
        let address = try #require(Self.liveAddress)
        let link = FloorBurstLink(environment: ["LADYLAND_FLOOR_BURST_ADDR": address])
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 96_000, channels: 2))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 9_600))
        pcm.frameLength = 9_600
        let channels = try #require(pcm.floatChannelData)
        for i in 0..<9_600 {
            channels[0][i] = 0.375
            channels[1][i] = -0.375
        }

        var receive: FloorBurstLink.Tap?
        link.start(setTap: { receive = $0 }) { _ in
            .init(pulse: .init(bpm: 100, playing: true, storyBeat: 4),
                  selectedTrack: 1, activeTracks: [])
        }
        defer { link.setEnabled(false) }

        // Exercise the production capture, packer and ACK pump with 100 ms tap blocks.
        let deadline = ContinuousClock.now + .seconds(12)
        var position: AVAudioFramePosition = 0
        var sentCue = false
        while ContinuousClock.now < deadline {
            if let receive {
                receive(pcm, AVAudioTime(sampleTime: position, atRate: 96_000))
                position += 9_600
            }
            if link.connected, !sentCue {
                link.declareDownbeat()
                link.sendCue("break", label: "Integration break")
                sentCue = true
            }
            if sentCue, position >= 96_000 { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(link.connected)
        #expect(sentCue)
        #expect(position >= 96_000)
        await link.stop()
        #expect(!link.connected)
        #expect(receive == nil)
    }
}
