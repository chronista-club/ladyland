//! Produce 時間レンズ向け Master 出力 WAV 録音・バウンス (`MasterAudioRecorder`) と
//! ストリップ横断の純粋レベル／Peak Hold／Clip 計算 (`AudioMeterMath`)。
//!
//! リアルタイム音声スレッド上の原則:
//! - `MasterRecordSession` は `Synchronization.Atomic` によるロックフリー SPSC リングバッファと
//!   事前生成した `DispatchSourceUserDataAdd` を用い、tap スレッドと `writerQueue` 間のロック競合と
//!   毎ブロックのクロージャ確保をゼロにする。
//! - ディスク書き込み (`AVAudioFile.write`) は専用シリアル `writerQueue` 上でのみ実行する。

import AVFoundation
import Foundation
import Synchronization
import os.lock

/// メーター減衰・Peak Hold・Clip 判定の純粋計算層 (`calculations`)。
enum AudioMeterMath {
    /// 0.0 dBFS 相当のデジタルクリップ閾値。
    static let clipThreshold: Float = 0.999

    /// 瞬間ピークと減衰係数から次フレームの表示レベルを求める。
    static func decayedLevel(current: Float, newPeak: Float, decay: Float = 0.7) -> Float {
        max(newPeak, current * decay)
    }

    /// Peak Hold を更新する（明示リセットまで最大値を保持）。
    static func updatedPeakHold(currentHold: Float, newPeak: Float) -> Float {
        max(currentHold, newPeak)
    }

    /// これ未満の表示レベルは無音とみなして 0 に落とし切る（-100 dBFS）。
    /// 落とし切らないと `current * decay` が denormal まで数百フレーム尾を引き、
    /// 無音でも `@Published level` が毎タップ書き換わって objectWillChange を空撃ちする
    static let silenceFloor: Float = 1e-5

    /// 次フレームの表示レベル。`decayedLevel` に silence floor の 0 丸めを足したもの（メーター表示用）
    static func nextLevel(current: Float, newPeak: Float) -> Float {
        let next = decayedLevel(current: current, newPeak: newPeak)
        return next < silenceFloor ? 0 : next
    }

    /// Clip ラッチを更新する（一度閾値を超えたら明示リセットまで保持）。
    static func isClipped(alreadyClipped: Bool, newPeak: Float) -> Bool {
        alreadyClipped || newPeak >= clipThreshold
    }

    // MARK: 表示（dB カーブ・テンポ連動の残光）

    /// リニア振幅 → メーター表示位置 0...1（`floorDB`...0 dBFS を dB 線形に。-12 dBFS = 0.75 / -3 dBFS = 0.9375）
    static func meterNormalized(linearPeak: Float, floorDB: Float = -48) -> Float {
        guard linearPeak > 0 else { return 0 }
        return min(1, max(0, 1 - 20 * log10f(linearPeak) / floorDB))
    }

    /// 残光が溶け切るまでの拍数 = 2φ（黄金比 × 2 = 1 + √5 ≈ 3.236 拍）
    static let afterglowBeats: Double = 1 + 5.0.squareRoot()

    /// 残光が溶け切るまでの秒数 = 2φ 拍（BPM は 40...240 に丸める）
    static func afterglowSeconds(bpm: Double) -> Double {
        (afterglowBeats * 60) / min(max(bpm.isFinite ? bpm : 120, 40), 240)
    }

    /// メーターへ配るテンポ（1 BPM 単位。MIDI Clock の微振動で View を起こさない）
    static func meterTempo(_ bpm: Double) -> Double { bpm.isFinite ? bpm.rounded() : 120 }

    /// 左右別のピーク振幅（モノラルは左右同値、3ch 以上は先頭 2ch）
    static func stereoPeakAmplitude(of buffer: AVAudioPCMBuffer) -> (left: Float, right: Float) {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0, let data = buffer.floatChannelData else { return (0, 0) }
        // インターリーブでも floatChannelData[ch] は先頭 ch サンプルを指し、stride 刻みで読める
        let stride = buffer.stride
        func peak(_ channel: Int) -> Float {
            let samples = data[channel]
            var peak: Float = 0
            for i in 0..<frames { peak = max(peak, abs(samples[i * stride])) }
            return peak
        }
        let left = peak(0)
        return (left, channels > 1 ? peak(1) : left)
    }

    /// `AVAudioPCMBuffer` (Float32 非インターリーブ / インターリーブ両対応) の最大絶対振幅を返す。
    static func peakAmplitude(of buffer: AVAudioPCMBuffer) -> Float {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0, buffer.format.commonFormat == .pcmFormatFloat32 else {
            return 0
        }
        var peak: Float = 0
        if buffer.format.isInterleaved {
            let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            if let first = abl.first,
               let ptr = first.mData?.assumingMemoryBound(to: Float.self) {
                let totalSamples = frames * channels
                for i in 0..<totalSamples {
                    peak = max(peak, abs(ptr[i]))
                }
            }
        } else if let data = buffer.floatChannelData {
            for ch in 0..<channels {
                let channelPtr = data[ch]
                for i in 0..<frames {
                    peak = max(peak, abs(channelPtr[i]))
                }
            }
        }
        return peak
    }
}

/// Master WAV バウンスの量子化形式。
enum MasterBounceBitDepth: String, Codable, CaseIterable, Sendable {
    case pcm24Bit
    case float32

    func localizedTitle(in language: AppLanguage) -> String {
        switch self {
        case .pcm24Bit:
            return language.text("24-bit PCM WAV", "24-bit PCM WAV", "24-Bit PCM WAV")
        case .float32:
            return language.text("32-bit Float WAV", "32-bit Float WAV", "32-Bit Float WAV")
        }
    }
}

/// 1 回の録音セッション分のロックフリー SPSC リングバッファ＋非同期 WAV ライタ。
private final class MasterRecordSession: @unchecked Sendable {
    struct FinalStats: Sendable {
        var recordedFrames: Int64
        var peakLevel: Float
        var clipped: Bool
        var droppedFrames: Int64
        var rateMismatchStopped: Bool
        var errorMessage: String?
    }

    let id = UUID()
    let url: URL
    let sampleRate: Double
    let bitDepth: MasterBounceBitDepth

    private let capacityFrames: Int
    private let ringLeft: UnsafeMutablePointer<Float>
    private let ringRight: UnsafeMutablePointer<Float>

    // SPSC 単調増加フレームカウンタ (producer が writeCount を releasing 更新、consumer が readCount を releasing 更新)
    private let readCount = Atomic<Int64>(0)
    private let writeCount = Atomic<Int64>(0)
    private let producerBusy = Atomic<Bool>(false)
    private let accepting = Atomic<Bool>(true)

    private let droppedCount = Atomic<Int64>(0)
    private let peakBits = Atomic<UInt32>(Float(0).bitPattern)
    private let clippedFlag = Atomic<Bool>(false)
    private let rateMismatchFlag = Atomic<Bool>(false)

    private let writerQueue: DispatchQueue
    private let drainSource: DispatchSourceUserDataAdd
    private var audioFile: AVAudioFile?
    private var writeError: String?
    private let drainBuffer: AVAudioPCMBuffer
    private let drainChunkFrames: Int = 16_384
    private let onProgress: @Sendable (UUID, Int64, Float, Bool, Int64, Bool) -> Void

    init(
        url: URL,
        sampleRate: Double,
        bitDepth: MasterBounceBitDepth,
        writerQueue: DispatchQueue,
        onProgress: @escaping @Sendable (UUID, Int64, Float, Bool, Int64, Bool) -> Void
    ) throws {
        let validRate = sampleRate > 0 ? sampleRate : 48_000
        self.url = url
        self.sampleRate = validRate
        self.bitDepth = bitDepth
        self.writerQueue = writerQueue
        self.onProgress = onProgress

        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)

        let settings: [String: Any]
        switch bitDepth {
        case .pcm24Bit:
            settings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: validRate,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 24,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        case .float32:
            settings = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: validRate,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        }

        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        guard let staging = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(drainChunkFrames)
        ) else {
            throw NSError(
                domain: "ladyland.bounce",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "WAV 書き出し用ステージングバッファを確保できません"]
            )
        }

        self.audioFile = file
        self.drainBuffer = staging
        // 約 4 秒分のヘッドルームを事前確保（192kHz でも 768,000 フレーム確保）
        self.capacityFrames = max(Int(validRate * 4.0), 192_000)
        self.ringLeft = .allocate(capacity: capacityFrames)
        self.ringRight = .allocate(capacity: capacityFrames)
        self.ringLeft.initialize(repeating: 0, count: capacityFrames)
        self.ringRight.initialize(repeating: 0, count: capacityFrames)

        let source = DispatchSource.makeUserDataAddSource(queue: writerQueue)
        self.drainSource = source
        source.setEventHandler { [weak self] in
            self?.drainToDisk()
        }
        source.activate()
    }

    deinit {
        drainSource.cancel()
        ringLeft.deinitialize(count: capacityFrames)
        ringLeft.deallocate()
        ringRight.deinitialize(count: capacityFrames)
        ringRight.deallocate()
    }

    private func recordAtomicPeak(_ blockPeak: Float) {
        if blockPeak >= AudioMeterMath.clipThreshold {
            clippedFlag.store(true, ordering: .relaxed)
        }
        var currentBits = peakBits.load(ordering: .relaxed)
        while blockPeak > Float(bitPattern: currentBits) {
            let result = peakBits.compareExchange(
                expected: currentBits,
                desired: blockPeak.bitPattern,
                ordering: .relaxed
            )
            if result.exchanged { break }
            currentBits = result.original
        }
    }

    /// リアルタイム tap または手動オフライン描画からのロックフリー SPSC 取り込み。
    func capture(_ buffer: AVAudioPCMBuffer) {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0, buffer.format.commonFormat == .pcmFormatFloat32 else {
            return
        }
        guard accepting.load(ordering: .acquiring) else { return }

        // 録音中のサンプルレート変化を検知したら破損 WAV 生成を防ぐため即座に保護停止する
        if abs(buffer.format.sampleRate - sampleRate) >= 1.0 {
            accepting.store(false, ordering: .releasing)
            rateMismatchFlag.store(true, ordering: .releasing)
            drainSource.add(data: 1)
            return
        }

        // デバイス切替等で旧 tap コールバックが並行飛来した極小窓のみ非ブロッキング保護し、欠落数に計上する
        guard producerBusy.compareExchange(
            expected: false,
            desired: true,
            ordering: .acquiring
        ).exchanged else {
            _ = droppedCount.wrappingAdd(Int64(frames), ordering: .relaxed)
            return
        }
        defer { producerBusy.store(false, ordering: .releasing) }

        guard accepting.load(ordering: .relaxed) else { return }

        let isInterleaved = buffer.format.isInterleaved
        var nonInterleavedL: UnsafePointer<Float>?
        var nonInterleavedR: UnsafePointer<Float>?
        var interleavedPtr: UnsafePointer<Float>?

        if isInterleaved {
            let abl = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            guard let raw = abl.first?.mData?.assumingMemoryBound(to: Float.self) else { return }
            interleavedPtr = UnsafePointer(raw)
        } else {
            guard let data = buffer.floatChannelData else { return }
            nonInterleavedL = UnsafePointer(data[0])
            nonInterleavedR = UnsafePointer(channels > 1 ? data[1] : data[0])
        }

        var blockPeak: Float = 0
        if let l = nonInterleavedL, let r = nonInterleavedR {
            for i in 0..<frames {
                let m = max(abs(l[i]), abs(r[i]))
                if m > blockPeak { blockPeak = m }
            }
        } else if let ptr = interleavedPtr {
            let count = frames * channels
            for i in 0..<count {
                let m = abs(ptr[i])
                if m > blockPeak { blockPeak = m }
            }
        }
        recordAtomicPeak(blockPeak)

        let written = writeCount.load(ordering: .relaxed)
        let consumed = readCount.load(ordering: .acquiring)
        let used = Int(written - consumed)
        let freeSpace = max(0, capacityFrames - used)
        let writable = min(frames, freeSpace)
        let dropped = frames - writable
        if dropped > 0 {
            _ = droppedCount.wrappingAdd(Int64(dropped), ordering: .relaxed)
        }
        guard writable > 0 else { return }

        let writeIndex = Int(written % Int64(capacityFrames))
        let firstSpan = min(writable, capacityFrames - writeIndex)
        let secondSpan = writable - firstSpan

        if let srcL = nonInterleavedL, let srcR = nonInterleavedR {
            ringLeft.advanced(by: writeIndex).update(from: srcL, count: firstSpan)
            ringRight.advanced(by: writeIndex).update(from: srcR, count: firstSpan)
            if secondSpan > 0 {
                ringLeft.update(from: srcL.advanced(by: firstSpan), count: secondSpan)
                ringRight.update(from: srcR.advanced(by: firstSpan), count: secondSpan)
            }
        } else if let src = interleavedPtr {
            for i in 0..<writable {
                let dstIdx = (writeIndex + i) % capacityFrames
                let base = i * channels
                let lSample = src[base]
                let rSample = channels > 1 ? src[base + 1] : lSample
                ringLeft[dstIdx] = lSample
                ringRight[dstIdx] = rSample
            }
        }

        writeCount.store(written + Int64(writable), ordering: .releasing)
        drainSource.add(data: 1)
    }

    /// `writerQueue` 専用ドレイン処理（producer とロックを一切共有しない）。
    private func drainToDisk() {
        while true {
            let consumed = readCount.load(ordering: .relaxed)
            let written = writeCount.load(ordering: .acquiring)
            let available = Int(written - consumed)
            guard available > 0, let dstData = drainBuffer.floatChannelData else { break }

            let chunk = min(available, drainChunkFrames)
            let readIndex = Int(consumed % Int64(capacityFrames))
            let firstSpan = min(chunk, capacityFrames - readIndex)
            let secondSpan = chunk - firstSpan

            let dstL = dstData[0]
            let dstR = dstData[1]
            dstL.update(from: ringLeft.advanced(by: readIndex), count: firstSpan)
            dstR.update(from: ringRight.advanced(by: readIndex), count: firstSpan)
            if secondSpan > 0 {
                dstL.advanced(by: firstSpan).update(from: ringLeft, count: secondSpan)
                dstR.advanced(by: firstSpan).update(from: ringRight, count: secondSpan)
            }

            readCount.store(consumed + Int64(chunk), ordering: .releasing)
            drainBuffer.frameLength = AVAudioFrameCount(chunk)

            if let file = audioFile {
                do {
                    try file.write(from: drainBuffer)
                } catch {
                    if writeError == nil {
                        writeError = error.localizedDescription
                    }
                }
            }

            let newConsumed = consumed + Int64(chunk)
            let peak = Float(bitPattern: peakBits.load(ordering: .relaxed))
            let isClipped = clippedFlag.load(ordering: .relaxed)
            let dropped = droppedCount.load(ordering: .relaxed)
            let mismatch = rateMismatchFlag.load(ordering: .acquiring)
            onProgress(id, newConsumed, peak, isClipped, dropped, mismatch)
        }

        if rateMismatchFlag.load(ordering: .acquiring) {
            let consumed = readCount.load(ordering: .relaxed)
            let peak = Float(bitPattern: peakBits.load(ordering: .relaxed))
            let isClipped = clippedFlag.load(ordering: .relaxed)
            let dropped = droppedCount.load(ordering: .relaxed)
            onProgress(id, consumed, peak, isClipped, dropped, true)
        }
    }

    func finish() async -> FinalStats {
        accepting.store(false, ordering: .releasing)
        return await withCheckedContinuation { continuation in
            writerQueue.async {
                self.drainToDisk()
                // AVAudioFile を解放して WAV ヘッダの data チャンク長を確定フラッシュする
                self.audioFile = nil
                let mismatch = self.rateMismatchFlag.load(ordering: .acquiring)
                let err = self.writeError ?? (mismatch ? "録音中にサンプルレートが変化したため WAV 整合性保護により停止しました" : nil)
                let stats = FinalStats(
                    recordedFrames: self.readCount.load(ordering: .relaxed),
                    peakLevel: Float(bitPattern: self.peakBits.load(ordering: .relaxed)),
                    clipped: self.clippedFlag.load(ordering: .relaxed),
                    droppedFrames: self.droppedCount.load(ordering: .relaxed),
                    rateMismatchStopped: mismatch,
                    errorMessage: err
                )
                continuation.resume(returning: stats)
            }
        }
    }
}

/// Master 出力の WAV 録音／バウンス管理オブジェクト（UI からは `@ObservedObject` で監視）。
@MainActor
final class MasterAudioRecorder: ObservableObject {
    @Published private(set) var isRecording: Bool = false
    @Published private(set) var recordedFrames: Int64 = 0
    @Published private(set) var sampleRate: Double = 48_000
    @Published private(set) var bitDepth: MasterBounceBitDepth = .pcm24Bit
    @Published private(set) var peakLevel: Float = 0
    @Published private(set) var clipped: Bool = false
    @Published private(set) var droppedFrames: Int64 = 0
    @Published private(set) var currentFileURL: URL?
    @Published private(set) var lastSavedURL: URL?
    @Published private(set) var lastError: String?

    private let sessionBox = OSAllocatedUnfairLock<MasterRecordSession?>(initialState: nil)
    private var activeSessionID: UUID?
    private let writerQueue = DispatchQueue(
        label: "club.chronista.ladyland.master-audio-recorder",
        qos: .userInitiated
    )

    var elapsedSeconds: TimeInterval {
        guard sampleRate > 0 else { return 0 }
        return Double(recordedFrames) / sampleRate
    }

    /// 既定のバウンス保存先ディレクトリ (`~/Music/Ladyland/Bounces`)。
    static func defaultBounceDirectory() -> URL {
        let music = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return music
            .appendingPathComponent("Ladyland", isDirectory: true)
            .appendingPathComponent("Bounces", isDirectory: true)
    }

    /// タイムスタンプ付きの `.wav` 保存先 URL を生成する純関数。
    nonisolated static func makeTimestampedWAVURL(
        in directory: URL,
        prefix: String = "Ladyland-Bounce",
        date: Date = Date()
    ) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: date)
        return directory.appendingPathComponent("\(prefix)-\(stamp).wav")
    }

    /// リアルタイム tap またはオフライン描画から呼ばれる録音エントリ。
    nonisolated func captureBuffer(_ buffer: AVAudioPCMBuffer) {
        let session = sessionBox.withLock { $0 }
        session?.capture(buffer)
    }

    func startRecording(
        to url: URL,
        sampleRate: Double,
        bitDepth: MasterBounceBitDepth = .pcm24Bit
    ) throws {
        if isRecording {
            throw NSError(
                domain: "ladyland.bounce",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Master バウンスは既に録音中です"]
            )
        }
        let validRate = sampleRate > 0 ? sampleRate : 48_000
        let session = try MasterRecordSession(
            url: url,
            sampleRate: validRate,
            bitDepth: bitDepth,
            writerQueue: writerQueue
        ) { [weak self] sessionID, frames, peak, isClipped, dropped, rateMismatch in
            Task { @MainActor [weak self] in
                guard let self, self.isRecording, self.activeSessionID == sessionID else { return }
                self.recordedFrames = max(self.recordedFrames, frames)
                self.peakLevel = max(self.peakLevel, peak)
                if isClipped { self.clipped = true }
                self.droppedFrames = max(self.droppedFrames, dropped)
                if rateMismatch {
                    _ = await self.stopRecording()
                }
            }
        }

        activeSessionID = session.id
        sessionBox.withLock { $0 = session }
        self.sampleRate = validRate
        self.bitDepth = bitDepth
        self.recordedFrames = 0
        self.peakLevel = 0
        self.clipped = false
        self.droppedFrames = 0
        self.currentFileURL = url
        self.lastError = nil
        self.isRecording = true
    }

    @discardableResult
    func stopRecording() async -> URL? {
        let session = sessionBox.withLock { (slot: inout MasterRecordSession?) -> MasterRecordSession? in
            let current = slot
            slot = nil
            return current
        }
        guard let session else {
            activeSessionID = nil
            isRecording = false
            return nil
        }

        let finishingID = session.id
        let stats = await session.finish()
        guard activeSessionID == nil || activeSessionID == finishingID else {
            return stats.recordedFrames > 0 ? session.url : nil
        }
        activeSessionID = nil
        self.isRecording = false
        self.recordedFrames = stats.recordedFrames
        self.peakLevel = stats.peakLevel
        self.clipped = stats.clipped
        self.droppedFrames = stats.droppedFrames
        self.currentFileURL = nil
        self.lastError = stats.errorMessage
        if stats.errorMessage == nil || stats.recordedFrames > 0 {
            self.lastSavedURL = session.url
            return session.url
        }
        return nil
    }
}
