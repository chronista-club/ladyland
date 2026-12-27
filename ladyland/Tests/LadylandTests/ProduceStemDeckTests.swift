// Action: mem_1CiSW2faGLtUneqfUTJT5x（Design: design/24-produce-stem-deck.md）
// Produce マルチトラック波形デッキ & 内蔵ステム音源 Lady Tape の単体・結合テスト

import AVFoundation
import Foundation
import Testing
@testable import Ladyland

@Suite("StemTransportClock — サンプル同期タイムラインとループ折り返し")
struct StemTransportClockTests {
    @Test("停止中はシーク位置を保持し、再生とループ折り返しが純粋計算と一致する")
    func timelineResolutionAndLoopWrap() {
        let clock = StemTransportClock()
        #expect(!clock.isPlaying)
        #expect(clock.currentPositionSeconds == 0)

        clock.seek(to: 12.5)
        #expect(clock.currentPositionSeconds == 12.5)

        // ループ無し: anchor + elapsed がそのまま進み、負にならない
        let snapNoLoop = clock.snapshotForRender()
        #expect(StemTransportClock.resolvePosition(snapshot: snapNoLoop, elapsedSeconds: 3.25) == 15.75)

        // ループ有り [10.0, 14.0) (幅 4.0s): 12.5s から 3.25s 進むと 15.75 -> 11.75s へ折り返す
        clock.setLoop(start: 10.0, end: 14.0, enabled: true)
        clock.play()
        #expect(clock.isPlaying)
        let snapLoop = clock.snapshotForRender()
        let wrapped = StemTransportClock.resolvePosition(snapshot: snapLoop, elapsedSeconds: 3.25)
        #expect(abs(wrapped - 11.75) < 1e-9)

        // 一時停止すると現在位置で止まり、rewind でループ先頭（または 0）へ戻る
        clock.reportRenderedPosition(seconds: 11.75, elapsedSamples: 48_000, generation: snapLoop.generation)
        clock.pause()
        #expect(!clock.isPlaying)
        #expect(abs(clock.currentPositionSeconds - 11.75) < 1e-6)

        clock.rewindToStart()
        #expect(abs(clock.currentPositionSeconds - 10.0) < 1e-6)

        clock.setLoopEnabled(false)
        clock.rewindToStart()
        #expect(clock.currentPositionSeconds == 0)
    }
}

@Suite("Lady Tape — オフライン複数ステム 0 サンプル同期・頭合わせ・音量・永続化")
struct ProduceStemDeckTests {
    /// 非周期チャープ＋減衰包絡のテスト WAV（周期一致の偽陰性を防ぐため、どの 2 ブロックも一致しない波形）
    private static func writeTestWAV(
        at url: URL,
        sampleRate: Double,
        seconds: Double,
        frequency: Double = 223.7,
        amplitude: Float = 0.5
    ) throws {
        let frames = AVAudioFrameCount((sampleRate * seconds).rounded())
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false)
        )
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        pcm.frameLength = frames
        let left = try #require(pcm.floatChannelData?[0])
        let right = try #require(pcm.floatChannelData?[1])
        for i in 0..<Int(frames) {
            let t = Double(i) / sampleRate
            let chirpPhase = 2.0 * Double.pi * (frequency * t + 173.3 * t * t)
            let env = Float(exp(-0.45 * t))
            let sample = amplitude * env * Float(sin(chirpPhase))
            left[i] = sample
            right[i] = sample * 0.8
        }
        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try file.write(from: pcm)
    }

    @Test("2 トラックの同波形 + 位相反転 Ø で完全相殺（0 サンプル同期）し、オフセット・トリム・ヴォリューム調整がそのまま効く")
    @MainActor
    func multiStemZeroSamplePhaseNullOffsetTrimAndVolume() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-stem-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // レコーダー想定 48kHz と 別デバイス Air 想定 44.1kHz の混在でもエンジン 48kHz で位相一致・再生できることを検証
        let wav48 = tempDir.appendingPathComponent("01_Drums.wav")
        let wav44 = tempDir.appendingPathComponent("02_Air.wav")
        try Self.writeTestWAV(at: wav48, sampleRate: 48_000, seconds: 1.0, frequency: 375.0, amplitude: 0.6)
        try Self.writeTestWAV(at: wav44, sampleRate: 44_100, seconds: 1.0, frequency: 375.0, amplitude: 0.6)

        let rack = InstrumentRack()
        try rack.startOffline(sampleRate: 48_000, maximumFrames: 1024)
        defer { rack.engine.stop() }

        try await rack.load(LadyTape.catalogEntry, into: rack.slots[0])
        try await rack.load(LadyTape.catalogEntry, into: rack.slots[1])

        let tape0 = try #require(rack.slots[0].audioUnit?.auAudioUnit as? LadyTape)
        let tape1 = try #require(rack.slots[1].audioUnit?.auAudioUnit as? LadyTape)

        // まずは非周期チャープ WAV を 3 トラック (T1=+0.5x, T2=+0.5x, T3=-1.0x Ø) に載せ、
        // どのトラックも 1 サンプルも階段ズレせず複数ブロック連続で完全ゼロ相殺されることを確認
        try await rack.load(LadyTape.catalogEntry, into: rack.slots[2])
        let tape2 = try #require(rack.slots[2].audioUnit?.auAudioUnit as? LadyTape)
        try tape0.loadFile(at: wav48)
        try tape1.loadFile(at: wav48)
        try tape2.loadFile(at: wav48)
        // T1 + T2 (各 -6.02 dB = リニア 0.5) と T3 (0 dB = リニア 1.0, 位相反転 Ø) で 3 トラック合算 = 0
        let halfLinearFader = AudioGainMath.unityFader * powf(0.5, 1.0 / 1.5)
        rack.slots[0].gain = halfLinearFader
        rack.slots[1].gain = halfLinearFader
        rack.slots[2].gain = AudioGainMath.unityFader
        tape2.phaseInverted = true

        // トリム境界のマイクロフェード (3ms) を過ぎた 0.1s 地点から再生（2 ブロック連続検証）
        rack.stemTransport.seek(to: 0.1)
        rack.stemTransport.play()

        let cancelledBlock1 = try rack.renderOffline(frames: 1024)
        let cancelledBlock2 = try rack.renderOffline(frames: 1024)
        let cancelPeak = max(Self.peak(of: cancelledBlock1), Self.peak(of: cancelledBlock2))
        #expect(cancelPeak < 1e-4, "3 トラック非周期波形でも 1 サンプルもズレず完全相殺されること (observed: \(cancelPeak))")

        // 再生途中にエンジン再始動（グラフ変更＝T4 追加）が走ってもスタッターせず 0 サンプル同期を維持すること
        try await rack.load(LadyTape.catalogEntry, into: rack.slots[3])
        let afterRestartBlock = try rack.renderOffline(frames: 1024)
        #expect(Self.peak(of: afterRestartBlock) < 1e-4, "再生中のエンジン再始動後も 3 トラック相殺が維持されること")

        rack.slots[0].gain = AudioGainMath.unityFader
        rack.slots[1].gain = AudioGainMath.unityFader
        rack.slots[2].mute = true

        /// Master PeakLimiter の先読み遅延（約 7ms = ~336 samples）を 1 ブロック流してから定常ピークを測る
        func steadyPeak() throws -> Float {
            _ = try rack.renderOffline(frames: 1024)
            return Self.peak(of: try rack.renderOffline(frames: 1024))
        }

        // T2 を Mute すれば T1 単体の音が出る
        rack.slots[1].mute = true
        let basePeak = try steadyPeak()
        #expect(basePeak > 0.5, "単体トラックで正常に発音すること (observed: \(basePeak))")

        // T1 のヴォリューム（フェーダー）を半分近くに絞ると出力も比例して下がる（0.6 * 0.3535 ≈ 0.212）
        rack.slots[0].gain = 0.4
        let attenuatedPeak = try steadyPeak()
        #expect(attenuatedPeak > 0.15 && attenuatedPeak < basePeak * 0.5)
        rack.slots[0].gain = AudioGainMath.unityFader

        // Air 側（T2）に 44.1kHz 素材を載せ、開始オフセット +0.20s（200ms 遅らせて鳴らす）と Trim を検証
        try tape1.loadFile(at: wav44)
        tape1.phaseInverted = false
        tape1.startOffsetSeconds = 0.20
        rack.slots[0].mute = true
        rack.slots[1].mute = false

        // t = 0.05s では startOffset 0.20s より前なので無音（2 ブロック進めても t ≈ 0.093s < 0.20s）
        rack.stemTransport.seek(to: 0.05)
        #expect(try steadyPeak() < 1e-6)

        // t = 0.30s（fileTime = 0.10s）では 44.1kHz → 48kHz 変換済みの音が鳴る
        rack.stemTransport.seek(to: 0.30)
        #expect(try steadyPeak() > 0.5)

        // 左端トリム trimIn = 0.25s にすると fileTime = 0.10s はトリム外となり無音、かつ同期基準 startOffset は不変
        tape1.trimInSeconds = 0.25
        #expect(tape1.startOffsetSeconds == 0.20)
        rack.stemTransport.seek(to: 0.30)
        #expect(try steadyPeak() < 1e-6)

        // t = 0.50s（fileTime = 0.30s > trimIn 0.25s）では再び鳴る
        rack.stemTransport.seek(to: 0.50)
        #expect(try steadyPeak() > 0.5)
    }

    @Test("Lady Tape の fullState 永続化でファイル・オフセット・トリム・位相反転が往復する")
    @MainActor
    func fullStateRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-tape-state-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let wav = tempDir.appendingPathComponent("Bass_Take1.wav")
        try Self.writeTestWAV(at: wav, sampleRate: 48_000, seconds: 2.0, frequency: 110.0)

        let original = try LadyTape(componentDescription: LadyTape.registeredDescription)
        try original.loadFile(at: wav)
        original.startOffsetSeconds = -0.425
        original.trimInSeconds = 0.15
        original.trimOutSeconds = 1.65
        original.phaseInverted = true

        let saved = try #require(original.fullState)

        let restored = try LadyTape(componentDescription: LadyTape.registeredDescription)
        restored.fullState = saved

        #expect(restored.sourceURL?.standardizedFileURL == wav.standardizedFileURL)
        #expect(abs(restored.startOffsetSeconds - (-0.425)) < 1e-6)
        #expect(abs(restored.trimInSeconds - 0.15) < 1e-6)
        #expect(abs(restored.trimOutSeconds - 1.65) < 1e-6)
        #expect(restored.phaseInverted == true)
        #expect(restored.fileDuration > 1.9)
    }

    @Test("一括インポート計画: 使用中トラックを飛ばして空席へ自然順に割り当て、名前と BandPart を推論する")
    func bulkImportAssignsEmptySlotsWithNaturalOrderAndPartInference() {
        let urls = [
            URL(fileURLWithPath: "/tmp/2_Bass_DI.wav"),
            URL(fileURLWithPath: "/tmp/10_Air_Room.m4a"),
            URL(fileURLWithPath: "/tmp/1_Drums_Main.wav"),
            URL(fileURLWithPath: "/tmp/3_Guitar_Amp.wav"),
        ]
        // T0 (index 0) と T2 (index 2) が既に使用中と仮定
        let occupied: Set<Int> = [0, 2]
        let plan = StemBulkImporter.plan(urls: urls, occupiedTrackIndices: occupied, maxTracks: 64)

        #expect(plan.count == 4)
        // 自然順: 1_Drums_Main -> 2_Bass_DI -> 3_Guitar_Amp -> 10_Air_Room
        #expect(plan[0].trackIndex == 1)
        #expect(plan[0].trackName == "1_Drums_Main")
        #expect(plan[0].part == .drums)

        #expect(plan[1].trackIndex == 3)
        #expect(plan[1].trackName == "2_Bass_DI")
        #expect(plan[1].part == .bass)

        #expect(plan[2].trackIndex == 4)
        #expect(plan[2].trackName == "3_Guitar_Amp")
        #expect(plan[2].part == .guitar)

        #expect(plan[3].trackIndex == 5)
        #expect(plan[3].trackName == "10_Air_Room")
    }

    @Test("AppState.importStems でフォルダごと空席へ一括装填され、SQLite 保存・復元でもオフセット・位相反転・音量が往復する")
    @MainActor
    func appStateBulkImportAndDatabasePersistence() async throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-app-stems-\(UUID().uuidString)", isDirectory: true)
        let stemsDir = rootDir.appendingPathComponent("BandSession", isDirectory: true)
        let supportDir = rootDir.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: stemsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        try Self.writeTestWAV(at: stemsDir.appendingPathComponent("01_Drums.wav"), sampleRate: 48_000, seconds: 0.5)
        try Self.writeTestWAV(at: stemsDir.appendingPathComponent("02_Bass.wav"), sampleRate: 48_000, seconds: 0.5)
        try Self.writeTestWAV(at: stemsDir.appendingPathComponent("03_Air_iPhone.wav"), sampleRate: 44_100, seconds: 0.5)

        let database = try RackDatabase.inMemory()
        let app = AppState(automaticallyLoadsStarterSet: false, supportDirectory: supportDir)
        await (try app.restoreSession(from: database))?.value

        let imported = await app.importStems(urls: [stemsDir])
        #expect(imported == [0, 1, 2])
        #expect(app.rack.slots[0].customName == "01_Drums")
        #expect(app.rack.slots[0].effectivePart == .drums)
        #expect(app.rack.slots[1].customName == "02_Bass")
        #expect(app.rack.slots[1].effectivePart == .bass)
        #expect(app.rack.slots[2].customName == "03_Air_iPhone")

        // Air トラックの頭合わせと Bass のヴォリューム調整
        let airTape = try #require(app.rack.slots[2].audioUnit?.auAudioUnit as? LadyTape)
        airTape.startOffsetSeconds = 0.042
        airTape.phaseInverted = true
        app.setGain(app.rack.slots[1], to: 0.62)
        app.saveRack(refresh: .all)

        // 別インスタンスへ復元して全設定が保持されていることを検証
        let loaded = try database.load()
        let snapshot = try #require(loaded)
        let restoredRack = InstrumentRack()
        await restoredRack.restore(from: snapshot, replacingAllSlots: true)

        #expect(restoredRack.slots[0].customName == "01_Drums")
        #expect(restoredRack.slots[1].customName == "02_Bass")
        #expect(abs(restoredRack.slots[1].gain - 0.62) < 1e-5)

        let restoredAir = try #require(restoredRack.slots[2].audioUnit?.auAudioUnit as? LadyTape)
        #expect(abs(restoredAir.startOffsetSeconds - 0.042) < 1e-6)
        #expect(restoredAir.phaseInverted == true)
        #expect(restoredAir.sourceURL?.lastPathComponent == "03_Air_iPhone.wav")

        // Workspace 切替時は stemTransport のカーソル位置とループがリセットされ別曲へ漏れないこと
        app.rack.stemTransport.seek(to: 18.5)
        app.rack.stemTransport.setLoop(start: 4.0, end: 12.0, enabled: true)
        #expect(await app.createWorkspace(named: "Next Song"))
        #expect(app.rack.stemTransport.currentPositionSeconds == 0)
        #expect(!app.rack.stemTransport.isPlaying)
        #expect(app.rack.stemTransport.loopRange == nil)
    }

    private static func peak(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData else { return 0 }
        let n = Int(buffer.frameLength)
        let chCount = Int(buffer.format.channelCount)
        var maxVal: Float = 0
        for ch in 0..<chCount {
            let ptr = channels[ch]
            for i in 0..<n {
                maxVal = max(maxVal, abs(ptr[i]))
            }
        }
        return maxVal
    }
}
