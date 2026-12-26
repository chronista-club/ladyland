// mem_1ChzaD2ZU85UyYD7uX9VHg — S4: Produce Master WAV Bounce (MasterAudioRecorder) & Per-Strip Peak Hold / Clip 検証
import AVFoundation
import Foundation
import Testing
@testable import Ladyland

@Suite("Master WAV Bounce & Peak Hold", .serialized)
@MainActor
struct MasterBounceTests {
    init() {
        TestSteadyToneAU.register()
        TestAudioFXAU.register()
    }

    @Test("AudioMeterMath: ピーク振幅抽出・Peak Hold 保持・Clip ラッチ判定")
    func audioMeterMathCalculations() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64))
        buffer.frameLength = 64
        let ch0 = try #require(buffer.floatChannelData?[0])
        let ch1 = try #require(buffer.floatChannelData?[1])
        for i in 0..<64 {
            ch0[i] = 0.25
            ch1[i] = -0.62
        }

        let peak = AudioMeterMath.peakAmplitude(of: buffer)
        #expect(abs(peak - 0.62) < 0.0001)

        var hold: Float = 0
        var clipped = false
        hold = AudioMeterMath.updatedPeakHold(currentHold: hold, newPeak: peak)
        clipped = AudioMeterMath.isClipped(alreadyClipped: clipped, newPeak: peak)
        #expect(abs(hold - 0.62) < 0.0001)
        #expect(!clipped)

        // より小さいピークが来ても Peak Hold は下がらない
        hold = AudioMeterMath.updatedPeakHold(currentHold: hold, newPeak: 0.10)
        #expect(abs(hold - 0.62) < 0.0001)

        // 1.0 以上のピークで Clip がラッチされ、その後小さい信号が来ても維持される
        hold = AudioMeterMath.updatedPeakHold(currentHold: hold, newPeak: 1.05)
        clipped = AudioMeterMath.isClipped(alreadyClipped: clipped, newPeak: 1.05)
        clipped = AudioMeterMath.isClipped(alreadyClipped: clipped, newPeak: 0.10)
        #expect(abs(hold - 1.05) < 0.0001)
        #expect(clipped)
    }

    @Test("Track / Bus / Master 各ストリップの Peak Hold・Clip と一括リセット")
    func stripPeakHoldAndGlobalReset() {
        let rack = InstrumentRack()
        rack.slots[0].ingestSampledPeak(0.75)
        rack.buses[2].ingestSampledPeak(1.02)
        rack.masterStrip.ingestSampledPeak(0.88)

        #expect(abs(rack.slots[0].peakHold - 0.75) < 0.0001)
        #expect(!rack.slots[0].clipped)

        #expect(abs(rack.buses[2].peakHold - 1.02) < 0.0001)
        #expect(rack.buses[2].clipped)

        #expect(abs(rack.masterStrip.peakHold - 0.88) < 0.0001)
        #expect(!rack.masterStrip.clipped)

        // 単体リセット
        rack.buses[2].resetPeakHold()
        #expect(rack.buses[2].peakHold == 0)
        #expect(!rack.buses[2].clipped)
        #expect(abs(rack.slots[0].peakHold - 0.75) < 0.0001)

        // 全ストリップ一括リセット
        rack.masterStrip.ingestSampledPeak(1.10)
        #expect(rack.masterStrip.clipped)
        rack.resetAllPeakHolds()
        #expect(rack.slots[0].peakHold == 0)
        #expect(rack.masterStrip.peakHold == 0)
        #expect(!rack.masterStrip.clipped)
    }

    @Test("Master WAV Bounce (Float32 & 24-bit PCM): Track -> Bus FX -> Master FX の最終出力が正確なフレーム数で WAV 保存される")
    func offlineMasterWavBounceEndToEnd() async throws {
        let rack = InstrumentRack()
        rack.clearMasterAudioFX()
        try rack.startOffline(sampleRate: 48_000, maximumFrames: 512)
        defer { rack.engine.stop() }

        // Track 0 (SteadyTone: note 60 -> +0.10, フェーダー 0 dB) -> Bus 0 (Gain 2.0x) -> Master (Gain 2.0x) => 期待振幅 ~0.40
        let slot = rack.slots[0]
        slot.gain = AudioGainMath.unityFader
        try await rack.load(TestSteadyToneAU.component, into: slot)
        rack.setTrackOutput(slot, to: .bus(0))

        let busGain = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: rack.buses[0])
        busGain.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 2.0
        rack.buses[0].gain = AudioGainMath.unityFader

        let masterGain = try await rack.insertMasterAudioFX(TestAudioFXAU.gainComponent)
        masterGain.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 2.0

        // FloorBurstTap が同居していても競合・クラッシュしないことを確認
        rack.setFloorBurstTap { _, _ in }

        // AVAudioMixerNode のゲイン補間を収束させてからバウンス開始
        slot.sendMIDI([0x90, 60, 100])
        for _ in 0..<6 {
            _ = try rack.renderOffline(frames: 256)
        }
        rack.resetAllPeakHolds()

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-bounce-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let floatURL = MasterAudioRecorder.makeTimestampedWAVURL(in: tempDir, prefix: "TestFloat")
        let startedURL = try rack.startMasterBounce(to: floatURL, bitDepth: .float32)
        #expect(startedURL == floatURL)
        #expect(rack.masterRecorder.isRecording)

        let blocks = 8
        let framesPerBlock: AVAudioFrameCount = 256
        for _ in 0..<blocks {
            _ = try rack.renderOffline(frames: framesPerBlock)
        }

        let savedURL = try #require(await rack.stopMasterBounce())
        #expect(!rack.masterRecorder.isRecording)
        #expect(savedURL == floatURL)
        #expect(rack.masterRecorder.lastSavedURL == floatURL)
        #expect(FileManager.default.fileExists(atPath: savedURL.path))

        // 保存された WAV を読み戻してフレーム数・フォーマット・信号振幅を検証
        let readFile = try AVAudioFile(forReading: savedURL)
        let expectedFrames = AVAudioFramePosition(blocks * Int(framesPerBlock))
        #expect(readFile.length == expectedFrames)
        #expect(readFile.processingFormat.channelCount == 2)
        #expect(abs(readFile.processingFormat.sampleRate - 48_000) < 1)

        let readBuf = try #require(
            AVAudioPCMBuffer(pcmFormat: readFile.processingFormat, frameCapacity: AVAudioFrameCount(expectedFrames))
        )
        try readFile.read(into: readBuf)
        let recordedPeak = AudioMeterMath.peakAmplitude(of: readBuf)
        #expect(abs(recordedPeak - 0.40) < 0.02)
        #expect(abs(rack.masterStrip.peakHold - 0.40) < 0.02)
        #expect(!rack.masterRecorder.clipped)

        // 24-bit PCM バウンス + クリップ検出 + バウンス中の FloorBurstTap 動的着脱無瞬断の検証
        masterGain.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 6.0 // 0.10 * 2 * 6 = 1.20 (> 1.0 clip)
        let pcm24URL = MasterAudioRecorder.makeTimestampedWAVURL(in: tempDir, prefix: "Test24Bit")
        _ = try rack.startMasterBounce(to: pcm24URL, bitDepth: .pcm24Bit)
        _ = try rack.renderOffline(frames: framesPerBlock)
        rack.setFloorBurstTap(nil)
        _ = try rack.renderOffline(frames: framesPerBlock)
        rack.setFloorBurstTap { _, _ in }
        for _ in 0..<2 {
            _ = try rack.renderOffline(frames: framesPerBlock)
        }
        let saved24 = try #require(await rack.stopMasterBounce())
        let read24 = try AVAudioFile(forReading: saved24)
        #expect(read24.length == AVAudioFramePosition(4 * Int(framesPerBlock)))
        #expect(rack.masterRecorder.droppedFrames == 0)
        #expect(rack.masterRecorder.clipped)
        #expect(rack.masterStrip.clipped)

        // 連続録音時に前セッションの Clip ラッチやフレーム数が次セッションへ漏れないことを検証
        masterGain.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 1.0 // 0.10 * 2 * 1 = 0.20 (no clip)
        let cleanURL = MasterAudioRecorder.makeTimestampedWAVURL(in: tempDir, prefix: "TestCleanNext")
        _ = try rack.startMasterBounce(to: cleanURL, bitDepth: .float32)
        #expect(!rack.masterRecorder.clipped)
        #expect(rack.masterRecorder.recordedFrames == 0)
        _ = try rack.renderOffline(frames: framesPerBlock)
        _ = try #require(await rack.stopMasterBounce())
        #expect(!rack.masterRecorder.clipped)
        #expect(rack.masterRecorder.recordedFrames == Int64(framesPerBlock))
    }

    @Test("録音中のサンプルレート変化保護・およびスロット入替/アンロード時の PeakHold 整合性")
    func rateChangeProtectionAndSlotLifecyclePeakHold() async throws {
        let rack = InstrumentRack()
        try await rack.load(TestSteadyToneAU.component, into: rack.slots[0])
        rack.slots[0].ingestSampledPeak(1.05)
        #expect(rack.slots[0].clipped)

        // スロット入替で PeakHold / Clip が移動し、元の空席には残らない
        rack.swapSlots(0, 1)
        #expect(!rack.slots[0].clipped)
        #expect(rack.slots[0].peakHold == 0)
        #expect(rack.slots[1].clipped)
        #expect(abs(rack.slots[1].peakHold - 1.05) < 0.0001)

        // アンロードで PeakHold / Clip がクリアされる
        rack.unload(rack.slots[1])
        #expect(!rack.slots[1].clipped)
        #expect(rack.slots[1].peakHold == 0)

        // 48kHz 録音中に 96kHz バッファが流入したら破損 WAV を防ぐため保護停止する
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-rate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let url = MasterAudioRecorder.makeTimestampedWAVURL(in: tempDir, prefix: "RateGuard")
        try rack.masterRecorder.startRecording(to: url, sampleRate: 48_000, bitDepth: .float32)
        let fmt96 = try #require(AVAudioFormat(standardFormatWithSampleRate: 96_000, channels: 2))
        let buf96 = try #require(AVAudioPCMBuffer(pcmFormat: fmt96, frameCapacity: 128))
        buf96.frameLength = 128
        rack.masterRecorder.captureBuffer(buf96)
        _ = await rack.masterRecorder.stopRecording()
        #expect(rack.masterRecorder.recordedFrames == 0)
        #expect(rack.masterRecorder.lastError != nil)
    }
}
