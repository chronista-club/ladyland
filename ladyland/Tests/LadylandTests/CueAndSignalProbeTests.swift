// mem_1CiBaMB5TUERsNyDXACFBM — Step 1: 3 モード独立 Cue ルータ ＆ 単一 Roving Signal Probe 核
import AVFoundation
import Foundation
import Testing
@testable import Ladyland

// MARK: - 純粋層: Cue 出力先・ゲート・SPSC リング・適応リサンプラ・クロスフェード

@Suite("Cue 出力先・ゲート・SPSC リング・適応リサンプラ")
struct CueRoutingPureTests {
    @Test("CueOutputDestination: 永続化文字列と Codable の往復、既定は inPlaceMain")
    func destinationRoundTrip() throws {
        let cases: [CueOutputDestination] = [
            .inPlaceMain, .sameDevicePair(startChannel: 3), .sameDevicePair(startChannel: 5),
            .separateDevice(uid: "AppleUSBAudioEngine:Zenith:2:1"),
        ]
        for dest in cases {
            #expect(CueOutputDestination(persistedString: dest.persistedString) == dest)
            let data = try JSONEncoder().encode(dest)
            #expect(try JSONDecoder().decode(CueOutputDestination.self, from: data) == dest)
        }
        #expect(CueOutputDestination.default == .inPlaceMain)
        #expect(CueOutputDestination(persistedString: nil) == nil)
        #expect(CueOutputDestination(persistedString: "same-device:1") == nil)  // Main と重なる
        #expect(CueOutputDestination(persistedString: "same-device:x") == nil)
        #expect(CueOutputDestination(persistedString: "device:") == nil)
        #expect(CueOutputDestination(persistedString: "bogus") == nil)
    }

    @Test("Cue 出力先は window.kdl（マシン固有）の cue-output に保存され、起動時に復元される")
    @MainActor
    func destinationPersistsInWindowKDL() throws {
        var prefs = WindowPreferences(mode: .fullscreen)
        #expect(WindowPreferences.decodeKDL([prefs.kdlNode()])?.cueOutput == nil)
        for dest in [CueOutputDestination.sameDevicePair(startChannel: 3), .separateDevice(uid: "Zenith-UID")] {
            prefs.cueOutput = dest
            #expect(WindowPreferences.decodeKDL([prefs.kdlNode()])?.cueOutput == dest)
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-cue-kdl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("window.kdl")
        let controller = WindowPlacementController(storeURL: url)
        #expect(controller.cueOutputDestination == .inPlaceMain)
        controller.cueOutputDestination = .sameDevicePair(startChannel: 5)
        controller.flush()
        #expect(try String(contentsOf: url, encoding: .utf8).contains("cue-output=\"same-device:5\""))
        #expect(WindowPlacementController(storeURL: url).cueOutputDestination == .sameDevicePair(startChannel: 5))
    }

    @Test("ステレオペア列挙: Main (1–2) を除いた 1-origin の 3–4, 5–6 …、奇数 ch の端は捨てる")
    func stereoPairsExcludeMain() {
        #expect(OutputDevice.cueStereoPairStarts(channelCount: 2).isEmpty)
        #expect(OutputDevice.cueStereoPairStarts(channelCount: 3).isEmpty)
        #expect(OutputDevice.cueStereoPairStarts(channelCount: 4) == [3])
        #expect(OutputDevice.cueStereoPairStarts(channelCount: 7) == [3, 5])
        #expect(OutputDevice.cueStereoPairStarts(channelCount: 8) == [3, 5, 7])
        #expect(OutputDevice.cueStereoPairStarts(channelCount: 0).isEmpty)
    }

    @Test("同一デバイスペアのチャンネルマップ: Ch 3–4 → [-1,-1,0,1]、足りなければ nil（fail-open）")
    func sameDeviceChannelMap() {
        #expect(CueHALOutput.channelMap(deviceChannels: 4, startChannel: 3) == [-1, -1, 0, 1])
        #expect(CueHALOutput.channelMap(deviceChannels: 8, startChannel: 5) == [-1, -1, -1, -1, 0, 1, -1, -1])
        #expect(CueHALOutput.channelMap(deviceChannels: 2, startChannel: 3) == nil)
        #expect(CueHALOutput.channelMap(deviceChannels: 3, startChannel: 3) == nil)
        #expect(CueHALOutput.channelMap(deviceChannels: 4, startChannel: 1) == nil)
        // 別デバイス = 先頭ペアへそのまま
        #expect(CueHALOutput.channelMap(deviceChannels: 2, startChannel: 1, allowMain: true) == [0, 1])
    }

    @Test("ゲート: In-Place は Play ロック中・録音中に閉じる。独立出力は Main に触らないので開いたまま")
    func gateBlocksInPlaceDuringPlayAndRecording() {
        #expect(CueMonitorGate.allowsCue(destination: .inPlaceMain, performanceLocked: false, recording: false))
        #expect(!CueMonitorGate.allowsCue(destination: .inPlaceMain, performanceLocked: true, recording: false))
        #expect(!CueMonitorGate.allowsCue(destination: .inPlaceMain, performanceLocked: false, recording: true))
        #expect(CueMonitorGate.allowsCue(destination: .sameDevicePair(startChannel: 3), performanceLocked: true, recording: true))
        #expect(CueMonitorGate.allowsCue(destination: .separateDevice(uid: "x"), performanceLocked: true, recording: true))
    }

    @Test("SPSC ステレオリング: 書いた順に読め、満杯は捨てて数え、空読みはゼロ")
    func ringWriteReadOverflow() {
        let ring = CueStereoRing(capacityFrames: 8)
        #expect(ring.capacityFrames == 8)
        var l: [Float] = (0..<6).map { Float($0) }
        var r: [Float] = (0..<6).map { -Float($0) }
        #expect(ring.write(left: &l, right: &r, frames: 6) == 6)
        #expect(ring.availableFrames == 6)
        #expect(ring.write(left: &l, right: &r, frames: 6) == 2)  // 残り 2 しか入らない
        #expect(ring.droppedFrames == 4)
        var outL = [Float](repeating: 9, count: 8)
        var outR = [Float](repeating: 9, count: 8)
        #expect(ring.read(left: &outL, right: &outR, frames: 8) == 8)
        #expect(outL == [0, 1, 2, 3, 4, 5, 0, 1])
        #expect(outR == [0, -1, -2, -3, -4, -5, 0, -1])
        #expect(ring.read(left: &outL, right: &outR, frames: 4) == 0)
    }

    @Test("NaN / ∞ は書き込み時に 0 へ潰す")
    func ringSanitizesNonFinite() {
        let ring = CueStereoRing(capacityFrames: 8)
        var l: [Float] = [.nan, 0.5, .infinity]
        var r: [Float] = [-.infinity, -0.5, .nan]
        _ = ring.write(left: &l, right: &r, frames: 3)
        var outL = [Float](repeating: 1, count: 3)
        var outR = [Float](repeating: 1, count: 3)
        _ = ring.read(left: &outL, right: &outR, frames: 3)
        #expect(outL == [0, 0.5, 0])
        #expect(outR == [0, -0.5, 0])
    }

    /// 正弦波 → リング → リサンプラ。ゼロ交差で周波数を測る
    private func resample(
        sourceRate: Double, outputRate: Double, frequency: Double, seconds: Double,
        amplitude: Float = 0.9, blockIn: Int = 512, blockOut: Int = 256
    ) -> [Float] {
        let ring = CueStereoRing(capacityFrames: 1 << 16)
        ring.sourceSampleRate = sourceRate
        var resampler = AdaptiveResampler()
        var produced: [Float] = []
        var phase = 0.0
        let totalIn = Int(sourceRate * seconds)
        var writtenIn = 0
        var l = [Float](repeating: 0, count: blockIn)
        var r = [Float](repeating: 0, count: blockIn)
        var outL = [Float](repeating: 0, count: blockOut)
        var outR = [Float](repeating: 0, count: blockOut)
        let outPerIn = outputRate / sourceRate
        var owedOut = 0.0
        while writtenIn < totalIn {
            for i in 0..<blockIn {
                let s = Float(sin(phase)) * amplitude
                l[i] = s
                r[i] = s
                phase += 2 * .pi * frequency / sourceRate
            }
            _ = ring.write(left: &l, right: &r, frames: blockIn)
            writtenIn += blockIn
            owedOut += Double(blockIn) * outPerIn
            while owedOut >= Double(blockOut) {
                resampler.render(from: ring, left: &outL, right: &outR, frames: blockOut, outputRate: outputRate)
                produced.append(contentsOf: outL)
                owedOut -= Double(blockOut)
            }
        }
        return produced
    }

    private func zeroCrossingFrequency(_ samples: [Float], rate: Double) -> Double {
        // 立ち上がり後（先頭 1/4 を捨てる）の上向きゼロ交差を数える
        let body = Array(samples.dropFirst(samples.count / 4))
        var crossings = 0
        var first: Int?
        var last = 0
        for i in 1..<body.count where body[i - 1] < 0 && body[i] >= 0 {
            crossings += 1
            if first == nil { first = i }
            last = i
        }
        guard let first, crossings > 1 else { return 0 }
        return Double(crossings - 1) * rate / Double(last - first)
    }

    @Test("適応リサンプラ: 192kHz 1kHz 正弦 → 48kHz で周波数維持・NaN なし・クリップなし")
    func resample192kTo48kKeepsFrequency() {
        let out = resample(sourceRate: 192_000, outputRate: 48_000, frequency: 1_000, seconds: 1.0)
        #expect(out.allSatisfy { $0.isFinite })
        #expect(out.allSatisfy { abs($0) <= 0.95 })
        let freq = zeroCrossingFrequency(out, rate: 48_000)
        #expect(abs(freq - 1_000) < 5, "measured \(freq) Hz")
        #expect((out.max() ?? 0) > 0.8)  // 振幅も保たれる
    }

    @Test("適応リサンプラ: 44.1kHz → 48kHz（アップ）と同一レートでも周波数維持")
    func resampleUpAndUnity() {
        let up = resample(sourceRate: 44_100, outputRate: 48_000, frequency: 440, seconds: 1.0)
        #expect(abs(zeroCrossingFrequency(up, rate: 48_000) - 440) < 3)
        let same = resample(sourceRate: 48_000, outputRate: 48_000, frequency: 440, seconds: 1.0)
        #expect(abs(zeroCrossingFrequency(same, rate: 48_000) - 440) < 3)
    }

    @Test("アンダーラン: 供給が途絶えたらゼロ埋め（無音）で、再供給後は再プライミングして復帰する")
    func underrunFillsSilence() {
        let ring = CueStereoRing(capacityFrames: 1 << 14)
        ring.sourceSampleRate = 48_000
        var resampler = AdaptiveResampler()
        var outL = [Float](repeating: 7, count: 512)
        var outR = [Float](repeating: 7, count: 512)
        // 何も書いていない → 全部 0
        let real0 = resampler.render(from: ring, left: &outL, right: &outR, frames: 512, outputRate: 48_000)
        #expect(real0 == 0)
        #expect(outL.allSatisfy { $0 == 0 } && outR.allSatisfy { $0 == 0 })

        // DC 0.5 を 256 フレームずつ十分に書く → プライミング後は 0.5 が出る
        var l = [Float](repeating: 0.5, count: 256)
        var r = [Float](repeating: 0.5, count: 256)
        for _ in 0..<16 { _ = ring.write(left: &l, right: &r, frames: 256) }
        _ = resampler.render(from: ring, left: &outL, right: &outR, frames: 512, outputRate: 48_000)
        #expect(abs(outL[511] - 0.5) < 1e-4)

        // 供給を止めて読み切る → 途中からゼロ埋め、NaN なし
        for _ in 0..<12 {
            _ = resampler.render(from: ring, left: &outL, right: &outR, frames: 512, outputRate: 48_000)
            #expect(outL.allSatisfy { $0.isFinite && abs($0) <= 0.5001 })
        }
        #expect(outL.allSatisfy { $0 == 0 })
        #expect(!resampler.isPrimed)
    }

    @Test("適応補正: リングが目標より溜まれば比を上げ、痩せれば下げる（±0.5% 以内）")
    func ratioCorrectionFollowsFill() {
        let ring = CueStereoRing(capacityFrames: 1 << 16)
        ring.sourceSampleRate = 48_000
        var resampler = AdaptiveResampler()
        var l = [Float](repeating: 0, count: 500)
        var r = [Float](repeating: 0, count: 500)
        for _ in 0..<40 { _ = ring.write(left: &l, right: &r, frames: 500) }
        var outL = [Float](repeating: 0, count: 64)
        var outR = [Float](repeating: 0, count: 64)
        resampler.render(from: ring, left: &outL, right: &outR, frames: 64, outputRate: 48_000)
        #expect(resampler.currentRatio > 1.0)
        #expect(resampler.currentRatio <= 1.005 + 1e-12)
    }

    @Test("クロスフェード: smoothPresence で Main → Cue へ単調に移り、戻すと Main に戻る")
    func crossfadeKernelMovesMonotonically() {
        var fade = CueCrossfade()
        let frames = 64
        let fadeFrames = 32.0
        var mainL = [Float](repeating: 0.5, count: frames)
        var mainR = [Float](repeating: 0.5, count: frames)
        let cue = [Float](repeating: -0.25, count: frames)
        fade.process(
            mainLeft: &mainL, mainRight: &mainR, cueLeft: cue, cueRight: cue,
            frames: frames, towardCue: true, fadeFrames: fadeFrames)
        // 前半は Main → Cue へ単調減少、32 フレーム目以降は完全に Cue
        for i in 1..<frames { #expect(mainL[i] <= mainL[i - 1] + 1e-6) }
        #expect(abs(mainL[frames - 1] - -0.25) < 1e-6)
        #expect(fade.isFullyCue)

        var backL = [Float](repeating: 0.5, count: frames)
        var backR = [Float](repeating: 0.5, count: frames)
        fade.process(
            mainLeft: &backL, mainRight: &backR, cueLeft: cue, cueRight: cue,
            frames: frames, towardCue: false, fadeFrames: fadeFrames)
        for i in 1..<frames { #expect(backL[i] >= backL[i - 1] - 1e-6) }
        #expect(abs(backL[frames - 1] - 0.5) < 1e-6)
        #expect(fade.isIdle)
    }
}

// MARK: - エンジン統合: Roving Probe・In-Place Cue・ガード・Cue 非混入

/// テスト用の Cue デバイス出力（実機 HAL を開かない）。消費者から手で引く
@MainActor
final class FakeCueDeviceOutput: CueDeviceOutput {
    let route: CueDeviceRoute
    let consumer: CueDeviceConsumer
    private(set) var stopped = false
    init(route: CueDeviceRoute, consumer: CueDeviceConsumer) {
        self.route = route
        self.consumer = consumer
    }
    func stop() { stopped = true }
    func pull(frames: Int, rate: Double = 48_000) -> [Float] {
        var l = [Float](repeating: 0, count: frames)
        var r = [Float](repeating: 0, count: frames)
        consumer.render(left: &l, right: &r, frames: frames, outputRate: rate)
        return l
    }
}

@Suite("Roving Signal Probe & Cue（オフライン音声検証）", .serialized)
@MainActor
struct SignalProbeEngineTests {
    init() {
        TestSteadyToneAU.register()
        TestAudioFXAU.register()
        TestMIDIFXAU.register()
    }

    private func channel0(_ buffer: AVAudioPCMBuffer) -> [Float] {
        Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    /// 末尾サンプル（DC 信号の定常値）
    private func sample(_ buffer: AVAudioPCMBuffer) -> Float {
        channel0(buffer).last ?? .nan
    }

    private func settle(_ rack: InstrumentRack, blocks: Int = 8) throws {
        for _ in 0..<blocks { _ = try rack.renderOffline(frames: 256) }
    }

    private func probePeak(_ rack: InstrumentRack) throws -> Float {
        try settle(rack)
        let snap = rack.signalProbe.readWaveformSnapshot(frames: 256)
        return max(snap.left.map { abs($0) }.max() ?? 0, snap.right.map { abs($0) }.max() ?? 0)
    }

    /// Track0: SteadyTone(0.10) → [Gain ×4] → [Gain ×0.5] → Bus0 [Gain ×3] → Master [Gain ×2]
    /// （フェーダーはすべて 0 dB。FX 付き Track / Bus のフェーダーと Trim は `GainStagingTests` で確かめる）
    private func makeChain() async throws -> (InstrumentRack, PluginNode, PluginNode, PluginNode, PluginNode) {
        let rack = InstrumentRack()
        rack.clearMasterAudioFX()
        try rack.startOffline(sampleRate: 48_000, maximumFrames: 512)
        let slot = rack.slots[0]
        slot.gain = AudioGainMath.unityFader
        try await rack.load(TestSteadyToneAU.component, into: slot)
        let fx1 = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: slot)
        fx1.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 4.0
        let fx2 = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: slot)
        fx2.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 0.5
        rack.setTrackOutput(slot, to: .bus(0))
        let busFX = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: rack.buses[0])
        busFX.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 3.0
        rack.buses[0].gain = AudioGainMath.unityFader
        let masterFX = try await rack.insertMasterAudioFX(TestAudioFXAU.gainComponent)
        masterFX.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 2.0
        slot.sendMIDI([0x90, 60, 100])
        return (rack, fx1, fx2, busFX, masterFX)
    }

    @Test("平時（activePoint == nil）は何も拾わない — 追加負荷ゼロ")
    func idleProbeCapturesNothing() async throws {
        let (rack, _, _, _, _) = try await makeChain()
        defer { rack.engine.stop() }
        #expect(rack.signalProbe.activePoint == nil)
        #expect(!rack.signalProbe.isCueMonitoring)
        try settle(rack)
        #expect(rack.signalProbe.attachedSourceCount == 0)
        #expect(rack.signalProbe.readWaveformSnapshot(frames: 64).left.allSatisfy { $0 == 0 })
    }

    @Test("Roving Probe を Inst → FX1 → FX2 → Post-Fader → Bus FX → Bus Post → Master FX → Master と動かすと途中波形レベルが段ごとに変わる")
    func rovingProbeFollowsChainLevels() async throws {
        let (rack, fx1, fx2, busFX, masterFX) = try await makeChain()
        defer { rack.engine.stop() }
        let probe = rack.signalProbe
        let expected: [(SignalProbePoint, Float)] = [
            (.trackInstrumentOutput(track: 0), 0.10),
            (.trackAudioFXOutput(track: 0, node: fx1.id), 0.40),
            (.trackAudioFXOutput(track: 0, node: fx2.id), 0.20),
            (.trackPostFader(track: 0), 0.20),
            (.busAudioFXOutput(bus: 0, node: busFX.id), 0.60),
            (.busPostFader(bus: 0), 0.60),
            (.masterAudioFXOutput(node: masterFX.id), 1.20),
            (.masterOutput, 1.20),
        ]
        for (point, level) in expected {
            probe.select(point)
            #expect(probe.activePoint == point)
            let peak = try probePeak(rack)
            #expect(abs(peak - level) < 0.01, "\(point): \(peak) != \(level)")
        }
        // Post-Fader はフェーダー値を反映し、実音（Master 出口）と一致する（FX 無し Track 1）
        let solo = rack.slots[1]
        try await rack.load(TestSteadyToneAU.component, into: solo)
        solo.gain = 0.8 * powf(0.5, 1 / 1.5)  // 実効 0.5 倍
        rack.slots[0].sendMIDI([0x80, 60, 0])
        solo.sendMIDI([0x90, 60, 100])
        probe.select(.trackPostFader(track: 1))
        #expect(abs(try probePeak(rack) - 0.05) < 0.005)
        probe.select(.masterOutput)
        #expect(abs(try probePeak(rack) - 0.10) < 0.005)  // Master FX ×2 = Post-Fader 0.05 × 2
        probe.select(nil)
        #expect(probe.attachedSourceCount == 0)
    }

    @Test("高速に 200 回プローブ先を切り替えても接続は常に高々 1 つ・グラフ変更中も落ちない（Probe は installTap を呼ばない）")
    func rapidSwitchingNeverDoubleAttaches() async throws {
        let (rack, fx1, fx2, busFX, masterFX) = try await makeChain()
        defer { rack.engine.stop() }
        let probe = rack.signalProbe
        let points: [SignalProbePoint] = [
            .trackInstrumentOutput(track: 0), .trackAudioFXOutput(track: 0, node: fx1.id),
            .trackAudioFXOutput(track: 0, node: fx2.id), .trackPostFader(track: 0),
            .busAudioFXOutput(bus: 0, node: busFX.id), .busPostFader(bus: 0),
            .masterAudioFXOutput(node: masterFX.id), .masterOutput,
            .trackMIDIInput(track: 0), .trackInstrumentMIDIInput(track: 0),
        ]
        for i in 0..<200 {
            probe.select(points[(i * 7) % points.count])
            #expect(probe.attachedSourceCount <= 1)
            if i % 9 == 0 { _ = try rack.renderOffline(frames: 64) }
        }
        // 切替中にメーター Tap を持つノード（最後の FX）を含むグラフ変更が起きても落ちない
        probe.select(.trackAudioFXOutput(track: 0, node: fx2.id))
        rack.removePluginNode(fx2.id, from: rack.slots[0])
        #expect(probe.attachedSourceCount <= 1)
        _ = try rack.renderOffline(frames: 64)
        probe.select(nil)
        #expect(probe.attachedSourceCount == 0)
    }

    @Test("MIDI エッジ: Track 入力 → MIDI FX 段 → Instrument 入力 の通過ノート粒をスナップショットで読める")
    func midiEdgeProbeRecordsNotes() async throws {
        let rack = InstrumentRack()
        rack.clearMasterAudioFX()
        try rack.startOffline(sampleRate: 48_000, maximumFrames: 512)
        defer { rack.engine.stop() }
        let slot = rack.slots[0]
        try await rack.load(TestSteadyToneAU.component, into: slot)
        let transpose = try await rack.insertMIDIFX(TestMIDIFXAU.transposeComponent, into: slot)  // +12
        let probe = rack.signalProbe

        probe.select(.trackMIDIInput(track: 0))
        slot.sendMIDI([0x90, 60, 100])
        slot.sendMIDI([0x80, 60, 0])
        var events = probe.readMIDISnapshot()
        #expect(events.map(\.note) == [60, 60])
        #expect(events.map(\.isNoteOn) == [true, false])
        #expect(events.first?.velocity == 100)

        probe.select(.trackMIDIFXOutput(track: 0, node: transpose.id))
        slot.sendMIDI([0x90, 60, 90])
        events = probe.readMIDISnapshot()
        #expect(events.map(\.note) == [72])  // 選び直しで古い粒は消える
        #expect(events.first?.velocity == 90)

        probe.select(.trackInstrumentMIDIInput(track: 0))
        rack.setPluginBypassed(transpose.id, true, in: slot)
        slot.sendMIDI([0x90, 64, 80])
        events = probe.readMIDISnapshot()
        #expect(events.map(\.note) == [64])

        probe.select(nil)
        slot.sendMIDI([0x90, 65, 80])
        #expect(probe.readMIDISnapshot().isEmpty)
    }

    @Test("In-Place Cue: Cue Monitor ON で Main 出力が拍フェードで Probe 信号へ移り、OFF で戻る")
    func inPlaceCueCrossfadesMainOutput() async throws {
        let (rack, _, _, _, _) = try await makeChain()
        defer { rack.engine.stop() }
        let probe = rack.signalProbe
        probe.setDestination(.inPlaceMain)
        probe.select(.trackInstrumentOutput(track: 0))  // 0.10
        try settle(rack)
        let mainBuffer = try rack.renderOffline(frames: 256)
        #expect(abs(sample(mainBuffer) - 1.20) < 0.01)

        probe.isCueMonitoring = true
        try settle(rack, blocks: 24)
        let cued = try rack.renderOffline(frames: 256)
        #expect(abs(sample(cued) - 0.10) < 0.01)
        // Master メーターは Main のまま（Cue は出力境界でだけ差し替わる）
        #expect(abs(rack.masterStrip.level - 1.20) < 0.1)

        probe.isCueMonitoring = false
        try settle(rack, blocks: 12)
        let back = try rack.renderOffline(frames: 256)
        #expect(abs(sample(back) - 1.20) < 0.01)
    }

    @Test("Play ロック / WAV 録音開始で In-Place Cue Monitor は即自動解除され、ロック中は ON にできない")
    func inPlaceCueAutoReleasesForPlayAndRecording() async throws {
        let (rack, _, _, _, _) = try await makeChain()
        defer { rack.engine.stop() }
        let probe = rack.signalProbe
        probe.setDestination(.inPlaceMain)
        probe.select(.trackInstrumentOutput(track: 0))

        probe.isCueMonitoring = true
        #expect(probe.isCueMonitoring)
        probe.updateGuards(performanceLocked: true, recording: false)
        #expect(!probe.isCueMonitoring)
        probe.isCueMonitoring = true
        #expect(!probe.isCueMonitoring)  // ロック中は立てられない
        probe.updateGuards(performanceLocked: false, recording: false)
        probe.isCueMonitoring = true
        #expect(probe.isCueMonitoring)

        // 録音開始 → 即解除（rack 経由でも、ガード経由でも）
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-cue-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try rack.startMasterBounce(to: MasterAudioRecorder.makeTimestampedWAVURL(in: dir, prefix: "Cue"))
        #expect(!probe.isCueMonitoring)
        // 録音中の Main 出力は Cue に汚されない
        try settle(rack, blocks: 16)
        let out = try rack.renderOffline(frames: 256)
        #expect(abs(sample(out) - 1.20) < 0.01)
        _ = await rack.stopMasterBounce()
    }

    @Test("同一デバイスペア / 別デバイス: Cue は独立出力にだけ流れ、WAV・Master メーター・Main 出力へ 1bit も混入しない")
    func independentCueNeverLeaksIntoMain() async throws {
        let (rack, _, _, _, _) = try await makeChain()
        defer { rack.engine.stop() }
        let probe = rack.signalProbe
        var made: [FakeCueDeviceOutput] = []
        probe.deviceOutputFactory = { route, consumer in
            let fake = FakeCueDeviceOutput(route: route, consumer: consumer)
            made.append(fake)
            return fake
        }
        probe.deviceChannelCountProvider = { 4 }
        probe.currentDeviceUIDProvider = { "fake-main" }

        // 参照: Cue なしの Main 出力
        probe.select(nil)
        try settle(rack)
        let referenceBuffer = try rack.renderOffline(frames: 256)
        let reference = channel0(referenceBuffer)

        for dest in [CueOutputDestination.sameDevicePair(startChannel: 3), .separateDevice(uid: "fake-uid")] {
            probe.setDestination(dest)
            probe.select(.trackInstrumentOutput(track: 0))
            probe.isCueMonitoring = true
            let fake = try #require(made.last)
            #expect(!fake.stopped)

            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("ladyland-cue-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            rack.resetAllPeakHolds()
            let url = try rack.startMasterBounce(
                to: MasterAudioRecorder.makeTimestampedWAVURL(in: dir, prefix: "Iso"), bitDepth: .float32)
            #expect(probe.isCueMonitoring)  // 独立出力は録音でも止めない
            var cuePeak: Float = 0
            for _ in 0..<16 {
                let main = try rack.renderOffline(frames: 256)
                #expect(channel0(main) == reference)  // Main 出力はビット一致
                cuePeak = max(cuePeak, fake.pull(frames: 256).map { abs($0) }.max() ?? 0)
            }
            _ = await rack.stopMasterBounce()
            #expect(abs(cuePeak - 0.10) < 0.01)  // Cue 側には Probe 信号
            #expect(rack.masterStrip.peakHold < 1.21 && rack.masterStrip.peakHold > 1.19)

            let file = try AVAudioFile(forReading: url)
            let buf = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buf)
            let samples = channel0(buf)
            #expect(!samples.isEmpty && samples.allSatisfy { $0 == reference[0] })  // WAV も Main と完全一致

            probe.isCueMonitoring = false
            #expect(fake.stopped)
        }
    }

    @Test("別デバイス指定の UID がいまの Main 出力と同じなら開かない（Main の Out 1–2 に Cue を重ねない）")
    func separateDeviceEqualToMainIsRefused() async throws {
        let (rack, _, _, _, _) = try await makeChain()
        defer { rack.engine.stop() }
        let probe = rack.signalProbe
        var factoryCalls = 0
        probe.deviceOutputFactory = { route, consumer in
            factoryCalls += 1
            return FakeCueDeviceOutput(route: route, consumer: consumer)
        }
        probe.currentDeviceUIDProvider = { "main-uid" }
        probe.select(.trackInstrumentOutput(track: 0))
        probe.setDestination(.separateDevice(uid: "main-uid"))
        probe.isCueMonitoring = true
        #expect(factoryCalls == 0)
        #expect(probe.cueRouteStatus == .unavailable)
        // Main を別デバイスへ切り替えたら開ける
        probe.currentDeviceUIDProvider = { "other-uid" }
        probe.revalidateRoute()
        #expect(factoryCalls == 1)
        #expect(probe.cueRouteStatus == .active)
        // 逆に Main がその UID に来たら閉じる
        probe.currentDeviceUIDProvider = { "main-uid" }
        probe.revalidateRoute()
        #expect(probe.cueRouteStatus == .unavailable)
    }

    @Test("WAV 録音の開始に失敗しても録音ガードが立ちっぱなしにならない")
    func failedBounceStartReleasesRecordingGuard() async throws {
        let (rack, _, _, _, _) = try await makeChain()
        defer { rack.engine.stop() }
        let probe = rack.signalProbe
        probe.setDestination(.inPlaceMain)
        probe.select(.trackInstrumentOutput(track: 0))
        let blocker = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-blocker-\(UUID().uuidString)")
        try Data("x".utf8).write(to: blocker)  // ファイルをディレクトリ扱いさせて失敗させる
        defer { try? FileManager.default.removeItem(at: blocker) }
        #expect(throws: (any Error).self) {
            try rack.startMasterBounce(to: blocker.appendingPathComponent("x.wav"))
        }
        #expect(!rack.masterRecorder.isRecording)
        probe.isCueMonitoring = true
        #expect(probe.isCueMonitoring)
    }

    @Test("独立 Cue を OFF→即 ON しても古い出力は先に止まり、出力は常に 1 本")
    func reopeningDeviceOutputStopsPending() async throws {
        let (rack, _, _, _, _) = try await makeChain()
        defer { rack.engine.stop() }
        let probe = rack.signalProbe
        var made: [FakeCueDeviceOutput] = []
        probe.deviceOutputFactory = { route, consumer in
            let fake = FakeCueDeviceOutput(route: route, consumer: consumer)
            made.append(fake)
            return fake
        }
        probe.currentDeviceUIDProvider = { "main-uid" }
        probe.select(.trackInstrumentOutput(track: 0))
        probe.setDestination(.separateDevice(uid: "cue-uid"))
        probe.deferredStopForTesting = true  // 実時間と同じ遅延停止を強制
        probe.isCueMonitoring = true
        probe.isCueMonitoring = false
        #expect(made.count == 1 && !made[0].stopped)  // フェード待ち
        probe.isCueMonitoring = true
        #expect(made.count == 2)
        #expect(made[0].stopped)  // 再オープン前に古い方を止める
        #expect(made.filter { !$0.stopped }.count == 1)
    }

    @Test("同一デバイスペア指定でデバイスの ch が足りない / 存在しない UID → Cue 無音で fail-open、Main は鳴り続ける")
    func missingChannelsOrDeviceFailOpen() async throws {
        let (rack, _, _, _, _) = try await makeChain()
        defer { rack.engine.stop() }
        let probe = rack.signalProbe
        var factoryCalls = 0
        probe.deviceOutputFactory = { route, consumer in
            factoryCalls += 1
            return nil  // HAL 起動失敗を模す
        }
        probe.deviceChannelCountProvider = { 2 }
        probe.currentDeviceUIDProvider = { "fake-main" }
        probe.select(.trackInstrumentOutput(track: 0))

        probe.setDestination(.sameDevicePair(startChannel: 3))
        probe.isCueMonitoring = true
        #expect(factoryCalls == 0)  // ch 不足は開きにすら行かない
        #expect(probe.cueRouteStatus == .unavailable)

        probe.setDestination(.separateDevice(uid: "no-such-device-\(UUID().uuidString)"))
        #expect(probe.cueRouteStatus == .unavailable)
        // 実ファクトリでも存在しない UID は nil（HAL を開かない）
        #expect(CueHALOutput.make(route: CueDeviceRoute(deviceUID: "no-such-\(UUID().uuidString)", startChannel: 1), consumer: CueDeviceConsumer(sink: probe.sink)) == nil)

        try settle(rack)
        let out = try rack.renderOffline(frames: 256)
        #expect(abs(sample(out) - 1.20) < 0.01)
        #expect(rack.engine.isRunning)
    }
}
