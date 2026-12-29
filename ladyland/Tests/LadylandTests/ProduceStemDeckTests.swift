// Action: mem_1CiSW2faGLtUneqfUTJT5x（Design: design/24-produce-stem-deck.md）
// Produce マルチトラック波形デッキ & 内蔵ステム音源 Lady Tape の単体・結合テスト

import AppKit
import AVFoundation
import Foundation
import SwiftUI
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

    @Test("24kHz / 32bit Float 長尺想定ステムを 96kHz エンジンでネイティブレート保持のまま高速読込・位相完全相殺再生し、レート変更で再デコードしない＆ディスクピークキャッシュが往復する")
    @MainActor
    func nativeRateFastLoadRateChangeZeroReloadAndWaveformPeakDiskCache() async throws {
        // Action: 長尺 32bit / 24kHz〜48kHz ステム高速ロード & ピークキャッシュ検証
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-fast-stem-\(UUID().uuidString)", isDirectory: true)
        let cacheDir = tempDir.appendingPathComponent("PeakCache", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 32-bit Float / 24kHz モノラル WAV を生成
        let wav24k = tempDir.appendingPathComponent("LongStem_24k_F32.wav")
        let sampleRate = 24_000.0
        let durationSeconds = 4.0
        let frameCount = AVAudioFrameCount(sampleRate * durationSeconds)
        let format24k = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
        )
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format24k, frameCapacity: frameCount))
        pcm.frameLength = frameCount
        let ch0 = try #require(pcm.floatChannelData?[0])
        for i in 0..<Int(frameCount) {
            let t = Double(i) / sampleRate
            ch0[i] = 0.80 * Float(sin(2.0 * .pi * (220.0 * t + 45.0 * t * t)))
        }
        do {
            let outFile = try AVAudioFile(
                forWriting: wav24k,
                settings: format24k.settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try outFile.write(from: pcm)
        }

        let rack = InstrumentRack()
        try rack.startOffline(sampleRate: 96_000, maximumFrames: 1024)
        defer { rack.engine.stop() }

        try await rack.load(LadyTape.catalogEntry, into: rack.slots[0])
        try await rack.load(LadyTape.catalogEntry, into: rack.slots[1])
        let tape0 = try #require(rack.slots[0].audioUnit?.auAudioUnit as? LadyTape)
        let tape1 = try #require(rack.slots[1].audioUnit?.auAudioUnit as? LadyTape)

        try tape0.loadFile(at: wav24k)
        try tape1.loadFile(at: wav24k)
        rack.slots[0].gain = AudioGainMath.unityFader
        rack.slots[1].gain = AudioGainMath.unityFader

        // 96kHz エンジン上でも 4倍膨張 (384,000 frames) させずネイティブ 24kHz (96,000 frames) のまま保持していること
        #expect(tape0.loadedBufferSampleRate == 24_000)
        #expect(tape0.loadedBufferFrameCount == Int(frameCount))

        // EngineRateFollowing の silenceForRateChange() -> refreshEngineRate() が走ってもバッファを破棄・再デコードしないこと
        let revBeforeRateRefresh = tape0.snapshot().revision
        tape0.silenceForRateChange()
        tape0.refreshEngineRate()
        #expect(tape0.snapshot().isLoading == false)
        #expect(tape0.loadedBufferFrameCount == Int(frameCount))
        #expect(tape0.snapshot().revision == revBeforeRateRefresh)

        // 96kHz エンジン上で 24kHz ステム 2 本（片方 Ø 位相反転）が Catmull-Rom 補間で完全相殺し、単体ではクリアに鳴ること
        tape1.phaseInverted = true
        rack.stemTransport.seek(to: 0.25)
        rack.stemTransport.play()
        let nullBlock = try rack.renderOffline(frames: 1024)
        #expect(Self.peak(of: nullBlock) < 1e-4)

        rack.slots[1].mute = true
        _ = try rack.renderOffline(frames: 1024)
        let soloBlock = try rack.renderOffline(frames: 1024)
        #expect(Self.peak(of: soloBlock) > 0.5)

        // WaveformPeakDiskCache が SourcePeakPyramid を正確にディスク保存・復元し、プレビュー波形と一致すること
        let diskCache = WaveformPeakDiskCache(directory: cacheDir)
        let key = try #require(LadyTapeBufferCache.makeKey(url: wav24k))
        let originalPeaks = try #require(tape0.activePeakPyramidForTesting)
        try diskCache.save(originalPeaks, frames: Int(frameCount), rate: sampleRate, for: key)
        let reloaded = try #require(diskCache.load(for: key, expectedFrames: Int(frameCount), expectedRate: sampleRate))
        #expect(reloaded.fine.lows == originalPeaks.fine.lows)
        #expect(reloaded.fine.highs == originalPeaks.fine.highs)
        #expect(reloaded.coarse.lows == originalPeaks.coarse.lows)
        #expect(reloaded.coarse.highs == originalPeaks.coarse.highs)

        let previewEnv = reloaded.previewEnvelope(
            frames: Int(frameCount),
            rate: sampleRate,
            startSeconds: 0,
            endSeconds: durationSeconds,
            columns: 240
        )
        let fullEnv = tape0.waveformPeaks(timelineStart: 0, timelineEnd: durationSeconds, columns: 240)
        #expect(previewEnv.highs.count == 240)
        #expect(previewEnv.highs == fullEnv.highs)
        #expect(previewEnv.lows == fullEnv.lows)

        // 破損した .llpeaks（frames に対して fineCount / coarseCount が不整合だがファイル長だけ辻褄が合うケース）を拒否すること
        let badSource = tempDir.appendingPathComponent("CorruptedPeaks.wav")
        try FileManager.default.copyItem(at: wav24k, to: badSource)
        let badKey = try #require(LadyTapeBufferCache.makeKey(url: badSource))
        try diskCache.save(originalPeaks, frames: Int(frameCount), rate: sampleRate, for: badKey)
        let cachedFiles = try FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "llpeaks" }
        // 直近追加された badKey 用の .llpeaks ファイルを不正な fineCount=2, coarseCount=1 (計 56 bytes) に書き換える
        for url in cachedFiles {
            let data = try Data(contentsOf: url)
            // badKey と key は SHA256 が異なるので key がまだ読める方を残すため、両方試さず badKey 側のみ特定する
            var mutated = Data(count: 32 + (2 * 2 + 1 * 2) * MemoryLayout<Float>.size)
            mutated.withUnsafeMutableBytes { dst in
                _ = data.withUnsafeBytes { src in
                    memcpy(dst.baseAddress!, src.baseAddress!, 24) // magic, frames, rate は正常値を維持
                }
                var badFine = Int32(2).littleEndian
                var badCoarse = Int32(1).littleEndian
                memcpy(dst.baseAddress!.advanced(by: 24), &badFine, 4)
                memcpy(dst.baseAddress!.advanced(by: 28), &badCoarse, 4)
            }
            let backup = data
            try mutated.write(to: url, options: .atomic)
            if diskCache.load(for: key, expectedFrames: Int(frameCount), expectedRate: sampleRate) == nil {
                // key 側だったので元に戻す
                try backup.write(to: url, options: .atomic)
            }
        }
        #expect(diskCache.loadWithMetadata(for: badKey) == nil)

        // loadFileAsync で別ファイルへ差し替える際、開始時点で旧バッファと旧編集値（Offset / Phase）を即クリアし、
        // ロード中にプレビュー波形上で行った Offset 編集は完了時に上書き消去せず保持すること
        let wavB = tempDir.appendingPathComponent("Replacement_24k_F32.wav")
        try FileManager.default.copyItem(at: wav24k, to: wavB)
        tape0.startOffsetSeconds = 1.25
        tape0.phaseInverted = true

        var observedInFlight = false
        var inFlightBufferFrames: Int? = -1
        var inFlightInitialOffset: Double = -999
        var inFlightInitialPhase = true
        tape0.onStateChanged = { [weak tape0] in
            guard let tape0, !observedInFlight, tape0.snapshot().isLoading else { return }
            observedInFlight = true
            inFlightBufferFrames = tape0.loadedBufferFrameCount
            inFlightInitialOffset = tape0.startOffsetSeconds
            inFlightInitialPhase = tape0.phaseInverted
            tape0.startOffsetSeconds = 0.375
        }
        defer { tape0.onStateChanged = nil }

        try await tape0.loadFileAsync(at: wavB)
        #expect(observedInFlight == true)
        #expect(inFlightBufferFrames == nil)
        #expect(abs(inFlightInitialOffset - 0.0) < 1e-6)
        #expect(inFlightInitialPhase == false)
        #expect(abs(tape0.startOffsetSeconds - 0.375) < 1e-6)
        #expect(tape0.phaseInverted == false)
        #expect(tape0.loadedBufferFrameCount == Int(frameCount))

        // AVAsset 非同期経路（動画コンテナ等）を CPU コア数超の 12 並列で同時実行しても協調スレッドプールが詰まらず完走すること
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    let buf = try await LadyTape.loadFromAVAssetAsync(url: wav24k, cacheKey: nil)
                    return buf.frames
                }
            }
            for try await decodedFrames in group {
                #expect(decodedFrames == Int(frameCount))
            }
        }
    }

    @Test("32bit Float +30dBFS 過大入力と -34dBFS 小音量 Air 素材に対し、非破壊 Clip Gain・ワンクリック Normalize (-6dB)・波形描画スケーリング・旧JSON互換セッション永続化が機能する")
    @MainActor
    func clipGainAndNormalizeRescueHot32BitFloatAndQuietAirStemsAndPersistAcrossSessions() async throws {
        // Action: mem_1CiWBmjYPEDpPZZrWVEqo1
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-clip-gain-\(UUID().uuidString)", isDirectory: true)
        let supportDir = tempDir.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sampleRate = 48_000.0
        let frameCount = AVAudioFrameCount(24_000) // 0.5s
        let monoFmt = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)
        )

        func writeFloatWAV(name: String, amplitude: Float) throws -> URL {
            let url = tempDir.appendingPathComponent(name)
            let buf = try #require(AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: frameCount))
            buf.frameLength = frameCount
            let dst = try #require(buf.floatChannelData?[0])
            for i in 0..<Int(frameCount) {
                let t = Double(i) / sampleRate
                dst[i] = amplitude * Float(sin(2.0 * .pi * 440.0 * t))
            }
            dst[1200] = amplitude // 厳密なサンプルピークを刻印
            let out = try AVAudioFile(
                forWriting: url,
                settings: monoFmt.settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try out.write(from: buf)
            return url
        }

        // 1) +30.103 dBFS (振幅 32.0) の 32-bit Float WAV と -33.979 dBFS (振幅 0.02) の小音量 Air WAV
        let hotURL = try writeFloatWAV(name: "01_HotMic_32f.wav", amplitude: 32.0)
        let quietURL = try writeFloatWAV(name: "02_QuietAir_32f.wav", amplitude: 0.02)

        let rack = InstrumentRack()
        try rack.startOffline(sampleRate: 48_000, maximumFrames: 1024)
        defer { rack.engine.stop() }

        try await rack.load(LadyTape.catalogEntry, into: rack.slots[0])
        try await rack.load(LadyTape.catalogEntry, into: rack.slots[1])
        let hotTape = try #require(rack.slots[0].audioUnit?.auAudioUnit as? LadyTape)
        let quietTape = try #require(rack.slots[1].audioUnit?.auAudioUnit as? LadyTape)

        // 新規非同期ロード時: > 0 dBFS の 32-bit Float 素材は自動で -6.0 dBFS へ Clip Gain が当たり、<= 0 dBFS 素材は 0.0 dB のまま
        try await hotTape.loadFileAsync(at: hotURL)
        try await quietTape.loadFileAsync(at: quietURL)

        let expectedHotPeakDB = 20.0 * log10f(32.0) // +30.103 dBFS
        let expectedHotClipGain = -6.0 - expectedHotPeakDB // -36.103 dB
        #expect(abs(hotTape.sourcePeakAmplitude - 32.0) < 1e-3)
        #expect(abs((hotTape.sourcePeakDB ?? 0) - expectedHotPeakDB) < 0.05)
        #expect(abs(hotTape.clipGainDB - expectedHotClipGain) < 0.05)
        #expect(abs(quietTape.clipGainDB - 0.0) < 1e-5)

        // 波形エンベロープも clipGainLinear を反映し、+30dBFS 素材が ±1.0 海苔にならず約 0.50 (-6dBFS) に収まること
        let hotPeaks = hotTape.waveformPeaks(timelineStart: 0, timelineEnd: 0.5, columns: 64)
        let hotWaveMax = hotPeaks.highs.max() ?? 0
        #expect(hotWaveMax > 0.45 && hotWaveMax < 0.55)

        // 小音量 Air 素材 (-34 dBFS) にワンクリック Normalize (-6.0 dBFS) を実行すると +27.98 dB 持ち上がり波形も可視化されること
        let normalizedQuietGain = try #require(quietTape.normalizeClipGain(targetPeakDB: -6.0))
        let expectedQuietGain = -6.0 - (20.0 * log10f(0.02)) // +27.979 dB
        #expect(abs(normalizedQuietGain - expectedQuietGain) < 0.05)
        let quietPeaks = quietTape.waveformPeaks(timelineStart: 0, timelineEnd: 0.5, columns: 64)
        let quietWaveMax = quietPeaks.highs.max() ?? 0
        #expect(quietWaveMax > 0.45 && quietWaveMax < 0.55)

        // オフライン再生でも +30dBFS 素材がフェーダー 0.0 dB のまま飽和せず適正レベル (< 0.6) で鳴ること
        rack.slots[0].gain = AudioGainMath.unityFader
        rack.slots[1].mute = true
        rack.stemTransport.seek(to: 0.02)
        rack.stemTransport.play()
        _ = try rack.renderOffline(frames: 1024)
        let renderedHot = try rack.renderOffline(frames: 1024)
        let renderedPeak = Self.peak(of: renderedHot)
        // -6.0 dBFS (= 10^(-6/20) ≈ 0.5012) で正確にレンダリングされ、+30 dBFS (32.0) の飽和が完全に解消していること
        #expect(renderedPeak > 0.45 && renderedPeak < 0.55)

        // fullState 往復で clipGainDB が保存・復元されること
        hotTape.clipGainDB = -24.5
        let savedState = hotTape.fullState
        try await rack.load(LadyTape.catalogEntry, into: rack.slots[2])
        let restoredTape = try #require(rack.slots[2].audioUnit?.auAudioUnit as? LadyTape)
        restoredTape.fullState = savedState
        #expect(abs(restoredTape.clipGainDB - (-24.5)) < 1e-4)

        // AppState 一括適正化 (normalizeAllProduceStems) で -29 dB に絞っていたフェーダーも 0.0 dB に戻り、Session 切替でも clipGainDB が往復すること
        let database = try RackDatabase.inMemory()
        let app = AppState(automaticallyLoadsStarterSet: false, supportDirectory: supportDir)
        await (try app.restoreSession(from: database))?.value
        let imported = await app.importStems(urls: [hotURL, quietURL])
        #expect(imported == [0, 1])

        let appHotTape = try #require(app.rack.slots[0].audioUnit?.auAudioUnit as? LadyTape)
        let appQuietTape = try #require(app.rack.slots[1].audioUnit?.auAudioUnit as? LadyTape)
        // 既存 bbstudio 状態を模擬: clipGain=0 のままフェーダーを -29 dB (gain ≈ 0.088) に絞っていた状態
        appHotTape.clipGainDB = 0
        app.setGain(app.rack.slots[0], to: 0.088)
        app.setGain(app.rack.slots[1], to: 0.35)

        app.normalizeAllProduceStems(targetPeakDB: -6.0, resetFadersToUnity: true)
        #expect(abs(appHotTape.clipGainDB - expectedHotClipGain) < 0.05)
        #expect(abs(appQuietTape.clipGainDB - expectedQuietGain) < 0.05)
        #expect(abs(app.rack.slots[0].gain - AudioGainMath.unityFader) < 1e-5)
        #expect(abs(app.rack.slots[1].gain - AudioGainMath.unityFader) < 1e-5)

        let s1ID = app.produceSessions.activeSession.id
        _ = app.createProduceSession(named: "Session 2")
        app.switchProduceSession(to: s1ID)
        #expect(abs(appHotTape.clipGainDB - expectedHotClipGain) < 0.05)
        #expect(abs(appQuietTape.clipGainDB - expectedQuietGain) < 0.05)

        // 旧フォーマット JSON（clipGainDB キー未含有）の ProduceSessionBook をゼロロスでデコードできること（既定 0.0 dB）
        let legacyJSON = """
        {"activeSessionID":"00000000-0000-0000-0000-000000000001","sessions":[{"id":"00000000-0000-0000-0000-000000000001","loopEnabled":false,"name":"Session 1","playheadSeconds":12.5,"takes":[{"customName":"TRACK01_01","filePath":"/tmp/t1.wav","gain":0.088,"mute":false,"pan":0,"phaseInverted":false,"solo":false,"startOffsetSeconds":0,"trackIndex":0,"trimInSeconds":0,"trimOutSeconds":10}]}],"version":1}
        """
        let decodedLegacy = try #require(ProduceSessionBook.decode(json: legacyJSON))
        #expect(decodedLegacy.activeSession.takes.count == 1)
        #expect(decodedLegacy.activeSession.takes[0].clipGainDB == 0)
        #expect(decodedLegacy.activeSession.takes[0].customName == "TRACK01_01")

        // 16MB超相当の未キャッシュ非同期デコード中 (_isLoading == true, ピーク未確定) に Normalize (-12.0 dBFS) が呼ばれた場合、
        // デコード完了の瞬間（RT バッファ公開前）に予約された -12.0 dBFS 正規化が正確に適用されること
        let uncachedHotURL = try writeFloatWAV(name: "03_UncachedInFlight_32f.wav", amplitude: 32.0)
        var requestedInFlightNormalize = false
        hotTape.onStateChanged = { [weak hotTape] in
            guard let hotTape, !requestedInFlightNormalize, hotTape.snapshot().isLoading else { return }
            requestedInFlightNormalize = true
            _ = hotTape.normalizeClipGain(targetPeakDB: -12.0)
        }
        defer { hotTape.onStateChanged = nil }
        try await hotTape.loadFileAsync(at: uncachedHotURL)
        #expect(requestedInFlightNormalize == true)
        let expectedMinus12Gain = -12.0 - expectedHotPeakDB // -42.103 dB (既定 -6dB の -36.103 dB ではなく予約値 -12dB が勝つこと)
        #expect(abs(hotTape.clipGainDB - expectedMinus12Gain) < 0.05)

        // ファイル欠損トラックでは normalizeAllProduceStems が保存済みフェーダー値 (0.088) を 0.0 dB で潰さないこと
        let missingURL = tempDir.appendingPathComponent("Missing_Stem.wav")
        appHotTape.applyTake(
            url: missingURL,
            startOffsetSeconds: 0,
            trimInSeconds: 0,
            trimOutSeconds: 0,
            phaseInverted: false,
            clipGainDB: 0
        )
        app.setGain(app.rack.slots[0], to: 0.088)
        app.normalizeAllProduceStems(targetPeakDB: -6.0, resetFadersToUnity: true)
        #expect(abs(app.rack.slots[0].gain - 0.088) < 1e-5)
    }

    @Test("ProduceStemDeckView が再生中でも一括適正化 (-6dB) と同一フレームで Clip dB 表示を即時更新し、ツールバー1行表示とフル桁トラック名幅を維持する")
    @MainActor
    func produceDeckLiveClipReadoutSyncsImmediatelyDuringPlayback() async throws {
        // Action: mem_1CiWF7Vpnnqh1hkKDSRTnx
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-deck-ui-\(UUID().uuidString)", isDirectory: true)
        let supportDir = tempDir.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fmt = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        let hotURL = tempDir.appendingPathComponent("TRACK07_ST_01.wav")
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 12_000))
        pcm.frameLength = 12_000
        let ch = try #require(pcm.floatChannelData?[0])
        for i in 0..<12_000 { ch[i] = 16.0 * Float(sin(Double(i) * 0.05)) }
        ch[500] = 32.0 // +30.103 dBFS -> Normalize -6.0 dBFS で -36.1 dB
        do {
            let out = try AVAudioFile(forWriting: hotURL, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try out.write(from: pcm)
        }

        let database = try RackDatabase.inMemory()
        let app = AppState(automaticallyLoadsStarterSet: false, supportDirectory: supportDir)
        await (try app.restoreSession(from: database))?.value
        _ = await app.importStems(urls: [hotURL])
        let tape = try #require(app.rack.slots[0].audioUnit?.auAudioUnit as? LadyTape)
        tape.clipGainDB = 0

        var measuredToolbarHeight: CGFloat = 0
        let root = ThemedRoot {
            ProduceStemDeckView(
                mode: .constant(.stems),
                initiallyExpandAllDetails: true,
                onToolbarHeightChange: { measuredToolbarHeight = $0 }
            )
            .environment(\.appLanguage, .ja)
            .environmentObject(app)
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1080, height: 640),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(x: 0, y: 0, width: 1080, height: 640)
        window.contentView = hosting
        defer {
            window.contentView = nil
            window.close()
        }
        hosting.layoutSubtreeIfNeeded()

        // 時刻テキスト（ツールバー）や再生ヘッド線（右波形レーン）を含まない、1行目トラックの左ヘッダ領域だけを厳密に描画比較
        func renderTrackRowHeaderPNG() throws -> Data {
            hosting.layoutSubtreeIfNeeded()
            let yOrigin: CGFloat = hosting.isFlipped ? 70 : (640 - 70 - ProduceStemDeckView.expandedRowHeight)
            let headerRect = NSRect(
                x: 0,
                y: yOrigin,
                width: ProduceStemDeckView.leftHeaderWidth - 8,
                height: ProduceStemDeckView.expandedRowHeight
            )
            let rep = try #require(hosting.bitmapImageRepForCachingDisplay(in: headerRect))
            hosting.cacheDisplay(in: headerRect, to: rep)
            return try #require(rep.representation(using: .png, properties: [:]))
        }

        let headerAtZeroDB = try renderTrackRowHeaderPNG()

        // 1. 再生中 (30fps playhead 更新稼働中) に Clip Gain のみ一括適正化 (-6.0 dBFS, フェーダー固定) を実行し、
        //    タイマー待ち無し（同一フレーム 0ms）で左ヘッダ（Clip スライダー＆ "-36.1 dB"）が即時更新され、リセットで元画像と完全一致すること
        app.rack.stemTransport.play()
        defer { app.rack.stemTransport.pause() }
        try await Task.sleep(for: .milliseconds(80))

        app.normalizeAllProduceStems(targetPeakDB: -6.0, resetFadersToUnity: false)
        let headerAfterNormalize = try renderTrackRowHeaderPNG()
        #expect(headerAfterNormalize != headerAtZeroDB, "再生中でも一括適正化の同一フレームで左ヘッダの Clip dB 表示が更新されること")

        app.resetAllProduceClipGains()
        let headerAfterReset = try renderTrackRowHeaderPNG()
        #expect(headerAfterReset == headerAtZeroDB, "再生中でも Clip Gain リセットの同一フレームで 0.0 dB 表示へ戻ること")

        // 2. 日本語 UI・長尺タイムカウンタ（36分超）でも上部ツールバーが縦折り返しを起こさず 1 行（<= 44pt）に収まること
        app.rack.stemTransport.seek(to: 2200.8)
        try await Task.sleep(for: .milliseconds(50))
        for testWidth: CGFloat in [960, 1080] {
            window.setContentSize(NSSize(width: testWidth, height: 640))
            hosting.frame = NSRect(x: 0, y: 0, width: testWidth, height: 640)
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
            #expect(
                measuredToolbarHeight > 20 && measuredToolbarHeight <= 44,
                "幅 \(testWidth)pt で上部ツールバーが縦折り返しせず 1 行に収まること (実測 \(measuredToolbarHeight)pt)"
            )
        }

        // 3. TRACK01_01 〜 TRACK07_ST_01 が TR..._01 に潰れない十分な左ヘッダ幅（>= 344pt）を持つこと
        #expect(ProduceStemDeckView.leftHeaderWidth >= 344)
    }

    @Test("真ん中 C の 270° Pan ロータリーノブ・TopEdge 統合トランスポート (Space トグル / 先頭戻し / Loop)・2段コンパクト左ヘッダが機能する")
    @MainActor
    func producePanRotaryKnobCompactHeaderAndUnifiedTopTransport() async throws {
        // Action: mem_1CiWJxqxxhpNczrJwEixWU
        // 1. PanKnobMath: 12時 (270°) = C、左振り = 135°..270° (L1..L50)、右振り = 270°..405° (R1..R50)、Shift 微調整
        #expect(PanKnobMath.angleDegrees(for: 0) == 270.0)
        #expect(PanKnobMath.angleDegrees(for: -1) == 135.0)
        #expect(PanKnobMath.angleDegrees(for: 1) == 405.0)
        #expect(PanKnobMath.readoutText(0) == "C")
        #expect(PanKnobMath.readoutText(-0.5) == "L25")
        #expect(PanKnobMath.readoutText(1.0) == "R50")

        let coarseRight = PanKnobMath.dragged(from: 0, deltaX: 35, deltaY: 0, fine: false)
        let fineRight = PanKnobMath.dragged(from: 0, deltaX: 35, deltaY: 0, fine: true)
        #expect(coarseRight > 0.45 && coarseRight < 0.55)
        #expect(abs(fineRight - coarseRight * 0.2) < 1e-4)
        #expect(PanKnobMath.dragged(from: 0.8, deltaX: 500, deltaY: 0, fine: false) == 1.0)
        #expect(PanKnobMath.dragged(from: -0.8, deltaX: 0, deltaY: 500, fine: false) == -1.0)

        // 2. PanRotaryKnob 描画: C (真上針) と左振り (-0.6 = L30) でピクセルが異なり、0 リセットで完全一致すること
        func renderKnobPNG(pan: Float) throws -> Data {
            let view = NSHostingView(
                rootView: ThemedRoot {
                    PanRotaryKnob(pan: pan, trackLabel: "T1", onChange: { _ in }, onReset: {})
                        .padding(4)
                }
            )
            view.frame = NSRect(x: 0, y: 0, width: 68, height: 28)
            view.layoutSubtreeIfNeeded()
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: rep)
            return try #require(rep.representation(using: .png, properties: [:]))
        }
        let centerPNG = try renderKnobPNG(pan: 0)
        let leftPNG = try renderKnobPNG(pan: -0.6)
        let resetPNG = try renderKnobPNG(pan: 0)
        #expect(centerPNG != leftPNG)
        #expect(resetPNG == centerPNG)

        // 3. TopEdge 統合トランスポート: Produce でのみ Space トグル再生/一時停止・先頭/Loop頭戻し・Loop ON/OFF が効くこと
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-pan-transport-\(UUID().uuidString)", isDirectory: true)
        let supportDir = tempDir.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fmt = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        let stemURL = tempDir.appendingPathComponent("TRACK01_01.wav")
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48_000))
        pcm.frameLength = 48_000
        do {
            let out = try AVAudioFile(forWriting: stemURL, settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try out.write(from: pcm)
        }

        let database = try RackDatabase.inMemory()
        let app = AppState(automaticallyLoadsStarterSet: false, supportDirectory: supportDir)
        await (try app.restoreSession(from: database))?.value
        _ = await app.importStems(urls: [stemURL])

        // Compose 等では Space を奪わない
        #expect(app.handleProduceSpaceKey(stage: .compose) == false)
        #expect(app.rack.stemTransport.isPlaying == false)

        // Produce では Space で Play ⇄ Pause トグル
        #expect(app.handleProduceSpaceKey(stage: .produce) == true)
        #expect(app.rack.stemTransport.isPlaying == true)
        #expect(app.handleProduceSpaceKey(stage: .produce) == true)
        #expect(app.rack.stemTransport.isPlaying == false)

        // Loop 設定時の先頭戻しは Loop 頭へ、解除後は 0.0s へ戻る
        app.rack.stemTransport.setLoop(start: 0.25, end: 0.75, enabled: true)
        app.rack.stemTransport.seek(to: 0.60)
        app.rewindProduceStemToStart()
        #expect(abs(app.rack.stemTransport.currentPositionSeconds - 0.25) < 1e-4)

        app.clearProduceStemLoop()
        #expect(app.rack.stemTransport.loopRange == nil)
        app.rack.stemTransport.seek(to: 0.60)
        app.rewindProduceStemToStart()
        #expect(abs(app.rack.stemTransport.currentPositionSeconds) < 1e-4)

        app.toggleProduceStemLoop()
        #expect(app.rack.stemTransport.loopEnabled == true)
        #expect(app.rack.stemTransport.loopRange != nil)

        // 4. 2段コンパクト行高 (<= 80pt) と詳細展開行高 (>= 114pt) の分離
        #expect(ProduceStemDeckView.compactRowHeight <= 80)
        #expect(ProduceStemDeckView.expandedRowHeight >= 114)

        // 5. R-Peek「ストリップ → インスペクタ」改名（route "/strip" 後方互換維持）と Bus Pan / Inspector 描画
        #expect(RightRailTab.strip.route == "/strip")
        #expect(RightRailTab.strip.localizedTitle(in: .ja) == "インスペクタ")
        #expect(RightRailTab.strip.localizedTitle(in: .en) == "Inspector")

        let bus0 = app.rack.buses[0]
        app.setBusPan(bus0, to: 0.4)
        #expect(abs(bus0.pan - 0.4) < 1e-5)

        // 6. Master リニア音量 (1.0 = 0.0 dB) の dB 表記と、Loop OFF (区間保持) 時の曲末尾再開が 0.0s へ戻ること
        #expect(AudioGainMath.linearGainDBText(1.0) == "0.0 dB")
        #expect(AudioGainMath.linearGainDBText(0.0) == "-∞ dB")

        app.rack.stemTransport.setLoop(start: 0.25, end: 0.75, enabled: false)
        app.rack.stemTransport.seek(to: 1.20) // maxEnd (1.0s) 到達後相当
        app.toggleProduceStemPlayback()
        defer { app.rack.stemTransport.pause() }
        #expect(app.rack.stemTransport.isPlaying == true)
        #expect(app.rack.stemTransport.currentPositionSeconds < 0.10)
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
