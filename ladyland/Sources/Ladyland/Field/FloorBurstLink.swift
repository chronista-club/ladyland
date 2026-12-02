import AVFoundation
import Foundation
import UnisonClient
import os

@MainActor
final class FloorBurstLink: ObservableObject {
    struct Projection {
        let pulse: FloorBurstPulse
        let selectedTrack: Int
        let activeTracks: [FloorBurstEnergy.Track]
    }

    typealias Tap = @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void
    @Published private(set) var enabled: Bool
    @Published private(set) var connected = false
    let canEnable: Bool

    // SetTimeline clears the server's replay cache. Follow meaningful tempo
    // changes, while keeping MIDI clock jitter in the ordinary pulse updates.
    private static let timelineBPMThreshold = 2.0
    private let address: FloorBurstAddress
    private var setTap: ((Tap?) -> Void)?
    private var project: ((Bool) -> Projection)?
    private var runner: Task<Void, Never>?
    private var sessionState: FloorBurstSessionState?
    private var generation = 0
    private var downbeat: Int64?
    private var cues: [(value: FloorBurstCue, atTimeUs: Int64)] = []

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        canEnable = environment["LADYLAND_FLOOR_BURST"] != "0"
        enabled = canEnable
        address = environment["LADYLAND_FLOOR_BURST_ADDR"].flatMap(FloorBurstAddress.init)
            ?? FloorBurstAddress(FloorBurstAddress.defaultValue)!
    }

    func start(setTap: @escaping (Tap?) -> Void, project: @escaping (Bool) -> Projection) {
        self.setTap = setTap
        self.project = project
        startRunner()
    }

    func setEnabled(_ enabled: Bool) {
        let enabled = enabled && canEnable
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        if enabled {
            startRunner()
        } else {
            generation += 1
            runner?.cancel()
            runner = nil
            finishSession()
        }
    }

    func stop() async {
        let running = runner
        setEnabled(false)
        await running?.value
    }

    func declareDownbeat() {
        guard let horizon = sessionState?.currentAudioHorizonUs else { return }
        downbeat = horizon
        queueCue(FloorBurstCue(kind: "downbeat", label: "Downbeat"), at: horizon)
    }

    func sendCue(_ kind: String, label: String? = nil) {
        guard connected, let horizon = sessionState?.currentAudioHorizonUs else { return }
        queueCue(FloorBurstCue(kind: kind, label: label ?? kind), at: horizon)
    }

    private func queueCue(_ cue: FloorBurstCue, at horizon: Int64) {
        if cues.count == 32 { cues.removeFirst() }
        cues.append((cue, horizon))
    }

    private func startRunner() {
        guard enabled, runner == nil, setTap != nil, project != nil else { return }
        let generation = generation
        runner = Task { [weak self] in
            while let self, !Task.isCancelled {
                // Server absence is normal. It neither starts a tap nor depends on fieldd.
                try? await self.runSession()
                guard generation == self.generation, !Task.isCancelled else { return }
                self.finishSession()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func finishSession() {
        if sessionState != nil { setTap?(nil) }
        sessionState = nil
        connected = false
        downbeat = nil
        cues.removeAll(keepingCapacity: true)
    }

    private func runSession() async throws {
        let address = address
        let connection = try await floorBurstTimeout(.seconds(5)) {
            try await UnisonClient.connect(to: address.unison, trust: .skipVerify)
        }
        do {
            try await runChannels(over: connection)
        } catch {
            await connection.disconnect()
            throw error
        }
        await connection.disconnect()
    }

    private func runChannels(over connection: Connection) async throws {
        let channel = try await connection.openChannel(FloorBurstControlChannel(), timeout: .seconds(2))
        let raw = try await FloorBurstRawAudioStream.open(address)
        defer { raw.close() }
        try Task.checkCancellation()

        let capture = FloorBurstCapture()
        let state = FloorBurstSessionState()
        sessionState = state
        setTap? { buffer, time in capture.copy(buffer, at: time) }

        let (audio, enqueue) = AsyncStream<FloorBurstAudioChunk>.makeStream(bufferingPolicy: .bufferingNewest(32))
        let (credits, returnCredit) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(16))
        let (receipts, expectAck) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(16))
        for _ in 0..<16 { returnCredit.yield(()) }

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await Self.packAudio(from: capture, state: state, into: enqueue) }
            // A bounded window allows a round trip to span several 10 ms chunks.
            group.addTask {
                var available = credits.makeAsyncIterator()
                // Do not send audio before the corresponding initial SetTimeline response.
                while state.timeline == nil { try await Task.sleep(for: .milliseconds(2)) }
                for await var chunk in audio {
                    guard await available.next() != nil else { return }
                    if FloorBurstClock.nowMicros() - chunk.beginTimeUs > 250_000 {
                        returnCredit.yield(())
                        continue
                    }
                    guard let timeline = state.timeline else { return }
                    chunk.beginBeats = timeline.beats(at: chunk.beginTimeUs)
                    try await raw.send(chunk.encode())
                    expectAck.yield(())
                }
            }
            group.addTask {
                for await _ in receipts {
                    try await raw.receiveAck()
                    returnCredit.yield(())
                }
            }
            group.addTask { @MainActor in try await self.runControl(channel, state: state) }
            defer {
                group.cancelAll()
                enqueue.finish()
                returnCredit.finish()
                expectAck.finish()
            }
            try await group.next()
        }
    }

    private func runControl(
        _ channel: StreamChannel<FloorBurstControlChannel>, state: FloorBurstSessionState
    ) async throws {
        // Match the first audio timestamp when the engine has started producing blocks.
        // Keep the control channel available even if no audio device is rendering.
        let firstAudioDeadline = ContinuousClock.now + .milliseconds(250)
        while state.firstAudioTimeUs == nil, ContinuousClock.now < firstAudioDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        guard let initial = project?(false) else { return }
        let firstAudioTimeUs = state.firstAudioTimeUs
        var timeline = FloorBurstTimeline(
            bpm: initial.pulse.bpm, timeOriginUs: firstAudioTimeUs ?? state.currentAudioHorizonUs)
        try await sendTimeline(timeline, over: channel, state: state)
        try Task.checkCancellation()
        connected = true

        var waitingForFirstAudio = firstAudioTimeUs == nil
        var lastPulse: FloorBurstPulse?
        var nextEnergy = ContinuousClock.now
        while !Task.isCancelled {
            let energyDue = ContinuousClock.now >= nextEnergy
            guard let projection = project?(energyDue) else { return }
            let pulse = projection.pulse
            let playOrigin = downbeat
            downbeat = nil
            let audioOrigin = waitingForFirstAudio ? state.firstAudioTimeUs : nil
            if playOrigin != nil || audioOrigin != nil { waitingForFirstAudio = false }
            let nextTimeline = FloorBurstTimeline(
                bpm: pulse.bpm, timeOriginUs: playOrigin ?? audioOrigin ?? timeline.timeOriginUs)
            let oldBPM = 60_000_000 / Double(timeline.tempo.microsPerBeat)
            let newBPM = 60_000_000 / Double(nextTimeline.tempo.microsPerBeat)
            if playOrigin != nil || audioOrigin != nil || abs(oldBPM - newBPM) >= Self.timelineBPMThreshold {
                try await sendTimeline(nextTimeline, over: channel, state: state)
                timeline = nextTimeline
            }

            if !cues.isEmpty {
                let cue = cues.removeFirst()
                _ = try await channel.request(
                    FloorBurstFeed(slot: ".cue", atTimeUs: cue.atTimeUs, value: cue.value),
                    timeout: .seconds(2))
            }

            if energyDue {
                nextEnergy = ContinuousClock.now + .milliseconds(100)
                let meter = state.takeMeter()
                let energy = FloorBurstEnergy(
                    rms: meter.rms, peak: meter.peak, selectedTrack: projection.selectedTrack,
                    activeTracks: projection.activeTracks)
                _ = try await channel.request(FloorBurstFeed(
                    slot: ".energy", atTimeUs: meter.atTimeUs ?? state.currentAudioHorizonUs, value: energy),
                    timeout: .seconds(2))
            }
            if playOrigin != nil || pulse.playing != lastPulse?.playing || (energyDue && pulse != lastPulse) {
                _ = try await channel.request(FloorBurstFeed(
                    slot: ".pulse", atTimeUs: state.currentAudioHorizonUs, value: pulse),
                    timeout: .seconds(2))
                lastPulse = pulse
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func sendTimeline(
        _ timeline: FloorBurstTimeline, over channel: StreamChannel<FloorBurstControlChannel>,
        state: FloorBurstSessionState
    ) async throws {
        let response = try await channel.request(timeline, timeout: .seconds(2))
        guard response.ok else { throw FloorBurstConnectionError.rejected }
        state.setTimeline(timeline)
    }

    private nonisolated static func packAudio(
        from capture: FloorBurstCapture, state: FloorBurstSessionState,
        into enqueue: AsyncStream<FloorBurstAudioChunk>.Continuation
    ) async throws {
        var packer = FloorBurstAudioPacker()
        var nextPosition: Int64?
        while !Task.isCancelled {
            guard let block = capture.pop() else {
                try await Task.sleep(for: .milliseconds(2))
                continue
            }
            let chunks = packer.append(
                left: block.left, right: block.right, sampleRate: block.sampleRate,
                nowUs: FloorBurstClock.nowMicros(),
                discontinuity: nextPosition.map { $0 != block.position } ?? false)
            nextPosition = block.position + Int64(block.left.count)
            for chunk in chunks {
                state.record(chunk)
                enqueue.yield(chunk)
            }
        }
    }
}

/// Shared by the control and packing tasks. The realtime tap never enters this lock.
private final class FloorBurstSessionState: Sendable {
    struct Meter {
        var squares: Double = 0
        var samples = 0
        var peak: Double = 0
        var atTimeUs: Int64?
        var rms: Double { samples == 0 ? 0 : sqrt(squares / Double(samples)) }
    }

    private struct Storage {
        var timeline: FloorBurstTimeline?
        var firstAudioTimeUs: Int64?
        var endTimeUs: Int64?
        var meter = Meter()
    }

    private let storage = OSAllocatedUnfairLock(initialState: Storage())

    var timeline: FloorBurstTimeline? { storage.withLock { $0.timeline } }
    var firstAudioTimeUs: Int64? { storage.withLock { $0.firstAudioTimeUs } }

    var currentAudioHorizonUs: Int64 {
        let now = FloorBurstClock.nowMicros()
        let end = storage.withLock { $0.endTimeUs }
        return end.flatMap { $0 >= now ? $0 : nil } ?? now + FloorBurstAudioPacker.playoutLeadUs
    }

    func setTimeline(_ timeline: FloorBurstTimeline) {
        storage.withLock { $0.timeline = timeline }
    }

    func record(_ chunk: FloorBurstAudioChunk) {
        var squares: Double = 0
        var peak: Double = 0
        for channel in [chunk.left, chunk.right] {
            for sample in channel where sample.isFinite {
                let value = min(1, abs(Double(sample)))
                squares += value * value
                peak = max(peak, value)
            }
        }
        storage.withLock { [squares, peak] in
            if $0.firstAudioTimeUs == nil { $0.firstAudioTimeUs = chunk.beginTimeUs }
            $0.endTimeUs = chunk.beginTimeUs + FloorBurstAudioChunk.chunkDurationUs
            $0.meter.atTimeUs = $0.meter.atTimeUs ?? chunk.beginTimeUs
            $0.meter.squares += squares
            $0.meter.samples += chunk.left.count + chunk.right.count
            $0.meter.peak = max(peak, $0.meter.peak)
        }
    }

    func takeMeter() -> Meter {
        storage.withLock {
            let result = $0.meter
            $0.meter = Meter()
            return result
        }
    }
}
