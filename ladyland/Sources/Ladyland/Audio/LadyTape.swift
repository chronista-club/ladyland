// Action: mem_1CiSW2faGLtUneqfUTJT5x（Design: design/24-produce-stem-deck.md）
//! 内蔵ステム音源 `Lady Tape`（各 Track 先頭 `AUAudioUnit`、`EngineRateFollowing` 対応）
//! および複数パート録音の一括割り当て計画 `StemBulkImporter`・単体エディタ `LadyTapeView`。

import Accelerate
import AppKit
import AVFoundation
import CoreAudioKit
import CoreMedia
import CreoUI
import CryptoKit
import Foundation
import os.lock
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

// MARK: - 一括インポート計画（純粋関数）

struct StemImportAssignment: Equatable, Sendable {
    let trackIndex: Int
    let url: URL
    let trackName: String
    let part: BandPart
}

enum StemBulkImporter {
    static let supportedExtensions: Set<String> = [
        "wav", "aiff", "aif", "m4a", "aac", "mp3", "flac", "caf", "mov", "mp4", "m4v",
    ]

    static func isSupportedFile(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    /// ドロップされた URL 群（フォルダを含む場合は直下の音声・動画ファイルを展開）から自然順の対象 URL 列を返す
    static func collectSupportedURLs(from inputs: [URL]) -> [URL] {
        let fm = FileManager.default
        var collected: [URL] = []
        var seen: Set<URL> = []
        func appendIfSupported(_ url: URL) {
            let std = url.standardizedFileURL
            guard isSupportedFile(std), !std.lastPathComponent.hasPrefix("."), seen.insert(std).inserted else {
                return
            }
            collected.append(std)
        }

        for url in inputs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let children = (try? fm.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                )) ?? []
                let sortedChildren = children.sorted {
                    $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
                }
                for child in sortedChildren {
                    appendIfSupported(child)
                }
            } else {
                appendIfSupported(url)
            }
        }

        return collected.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    /// 空リール `LadyTape` トラック（卓共有チャンネル）を最優先で再利用し、残りを未使用の空きトラックへ自然順で割り当てる
    static func plan(
        urls: [URL],
        occupiedTrackIndices: Set<Int>,
        reusableTapeTrackIndices: [Int] = [],
        maxTracks: Int
    ) -> [StemImportAssignment] {
        let sorted = urls.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        var seen: Set<Int> = []
        var available: [Int] = []
        for idx in reusableTapeTrackIndices.sorted() where (0..<maxTracks).contains(idx) && seen.insert(idx).inserted {
            available.append(idx)
        }
        for idx in 0..<maxTracks where !occupiedTrackIndices.contains(idx) && seen.insert(idx).inserted {
            available.append(idx)
        }
        return zip(sorted, available).map { url, trackIndex in
            let rawStem = url.deletingPathExtension().lastPathComponent
            let name = rawStem.isEmpty ? "Stem \(trackIndex + 1)" : rawStem
            return StemImportAssignment(
                trackIndex: trackIndex,
                url: url,
                trackName: name,
                part: inferStemPart(from: name)
            )
        }
    }

    /// `BandPart.classify` にスタジオ録音の典型ステム語彙（Kick / Snare / OH / Gtr / Air / Room 等）を補う
    static func inferStemPart(from name: String) -> BandPart {
        if let direct = BandPart.classify(name) {
            return direct
        }
        let tokens = name.lowercased()
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
        func hasPrefix(_ prefixes: [String]) -> Bool {
            tokens.contains { tok in prefixes.contains { tok.hasPrefix($0) } }
        }
        if hasPrefix(["kick", "bd", "snare", "sd", "hat", "hh", "tom", "oh", "overhead", "cym", "ride", "crash", "clap", "shaker", "tamb"]) {
            return .drums
        }
        if hasPrefix(["acg", "eg", "clean", "crunch", "riff", "tele", "strat", "lespaul"]) {
            return .guitar
        }
        if hasPrefix(["808", "pbass", "jbass", "low"]) {
            return .bass
        }
        return .kbd
    }
}

// MARK: - セッション間高速切替用 LRU デコードキャッシュ（非 RT スレッド専用・ネイティブレート保持 & Single-Flight）

final class LadyTapeBufferCache: @unchecked Sendable {
    static let shared = LadyTapeBufferCache()

    struct Key: Hashable, Sendable {
        let path: String
        let fileSize: Int64
        let mtimeNanoseconds: Int64
    }

    private struct Entry {
        let key: Key
        let buffer: MultiSourceBuffer
        let byteCost: Int
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var inFlight: [Key: Task<MultiSourceBuffer, Error>] = [:]
    private var totalBytes: Int = 0
    private let maxEntries = 48
    private let maxBytes = 2_560 * 1024 * 1024 // 約 2.5 GB 上限（ネイティブレート保持により複数長尺セッションが共存可能）

    static func makeKey(url: URL) -> Key? {
        let std = url.standardizedFileURL
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: std.path) else {
            return nil
        }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let mtimeNs = Int64((mtime * 1_000_000_000).rounded())
        return Key(path: std.path, fileSize: size, mtimeNanoseconds: mtimeNs)
    }

    func lookup(_ key: Key?) -> MultiSourceBuffer? {
        guard let key else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let idx = entries.firstIndex(where: { $0.key == key }) else { return nil }
        let hit = entries.remove(at: idx)
        entries.append(hit)
        return hit.buffer
    }

    func insert(_ buffer: MultiSourceBuffer, for key: Key?) {
        guard let key else { return }
        let channels = buffer.right == nil ? 1 : 2
        let cost = max(4096, buffer.capacity * channels * MemoryLayout<Float>.size)
        guard cost <= maxBytes else { return }
        lock.lock()
        defer { lock.unlock() }
        if let existingIdx = entries.firstIndex(where: { $0.key == key }) {
            totalBytes -= entries[existingIdx].byteCost
            entries.remove(at: existingIdx)
        }
        entries.append(Entry(key: key, buffer: buffer, byteCost: cost))
        totalBytes += cost
        while entries.count > maxEntries || totalBytes > maxBytes, !entries.isEmpty {
            let evicted = entries.removeFirst()
            totalBytes -= evicted.byteCost
        }
    }

    /// 同一ファイルへの同時デコード要求を 1 つの Task に合流させる（fullState 復元と applyTake の重複デコード防止）
    func loadOrJoin(
        key: Key?,
        loader: @Sendable @escaping () async throws -> MultiSourceBuffer
    ) async throws -> MultiSourceBuffer {
        if let cached = lookup(key) {
            return cached
        }
        guard let key else {
            return try await Task.detached(priority: .userInitiated) { try await loader() }.value
        }
        let (task, isOwner): (Task<MultiSourceBuffer, Error>, Bool) = lock.withLock {
            if let idx = entries.firstIndex(where: { $0.key == key }) {
                let hit = entries.remove(at: idx)
                entries.append(hit)
                let hitBuffer = hit.buffer
                return (Task { hitBuffer }, false)
            }
            if let existing = inFlight[key] {
                return (existing, false)
            }
            let created = Task.detached(priority: .userInitiated) { try await loader() }
            inFlight[key] = created
            return (created, true)
        }
        do {
            let buffer = try await task.value
            if isOwner {
                lock.withLock {
                    _ = inFlight.removeValue(forKey: key)
                }
                insert(buffer, for: key)
            }
            return buffer
        } catch {
            if isOwner {
                lock.withLock {
                    _ = inFlight.removeValue(forKey: key)
                }
            }
            throw error
        }
    }
}

// MARK: - 波形ピーク段のディスクキャッシュ（再起動・再読込時の数ミリ秒即時波形表示用）

final class WaveformPeakDiskCache: @unchecked Sendable {
    static let shared: WaveformPeakDiskCache = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base
            .appendingPathComponent("com.chronista.ladyland", isDirectory: true)
            .appendingPathComponent("WaveformPeaks", isDirectory: true)
        return WaveformPeakDiskCache(directory: dir)
    }()

    private static let magic: UInt64 = 0x3130_3030_4B50_4C4C // "LLPK0001" (little-endian)
    private static let headerBytes = 32
    private static let maxCachedFiles = 128

    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    struct CachedMetadata {
        let pyramid: SourcePeakPyramid
        let frames: Int
        let rate: Double
    }

    private func fileURL(for key: LadyTapeBufferCache.Key) -> URL {
        let raw = "\(key.path)|\(key.fileSize)|\(key.mtimeNanoseconds)|v1"
        let digest = SHA256.hash(data: Data(raw.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(hex).llpeaks", isDirectory: false)
    }

    func loadWithMetadata(
        for key: LadyTapeBufferCache.Key?,
        expectedFrames: Int? = nil,
        expectedRate: Double? = nil
    ) -> CachedMetadata? {
        guard let key else { return nil }
        let url = fileURL(for: key)
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count >= Self.headerBytes
        else { return nil }

        return data.withUnsafeBytes { raw -> CachedMetadata? in
            guard let base = raw.baseAddress else { return nil }
            var storedMagic: UInt64 = 0
            var storedFrames: Int64 = 0
            var storedRateBits: UInt64 = 0
            var fineCount32: Int32 = 0
            var coarseCount32: Int32 = 0
            memcpy(&storedMagic, base, 8)
            memcpy(&storedFrames, base.advanced(by: 8), 8)
            memcpy(&storedRateBits, base.advanced(by: 16), 8)
            memcpy(&fineCount32, base.advanced(by: 24), 4)
            memcpy(&coarseCount32, base.advanced(by: 28), 4)

            guard UInt64(littleEndian: storedMagic) == Self.magic else { return nil }
            let rawFrames = Int64(littleEndian: storedFrames)
            guard rawFrames >= 0, rawFrames <= 4_000_000_000 else { return nil }
            let frames = Int(rawFrames)
            let rate = Double(bitPattern: UInt64(littleEndian: storedRateBits))
            let fineCount = Int(Int32(littleEndian: fineCount32))
            let coarseCount = Int(Int32(littleEndian: coarseCount32))
            guard rate > 0, rate.isFinite, fineCount >= 0, coarseCount >= 0 else { return nil }
            let expectedFineCount = frames > 0
                ? (frames + SourcePeakPyramid.fineBlock - 1) / SourcePeakPyramid.fineBlock
                : 0
            let expectedCoarseCount = expectedFineCount > 0
                ? (expectedFineCount + SourcePeakPyramid.coarseRatio - 1) / SourcePeakPyramid.coarseRatio
                : 0
            guard fineCount == expectedFineCount, coarseCount == expectedCoarseCount else { return nil }
            if let expectedFrames, frames != expectedFrames { return nil }
            if let expectedRate, abs(rate - expectedRate) > 1e-3 { return nil }

            let totalFloats = fineCount * 2 + coarseCount * 2
            let expectedBytes = Self.headerBytes + totalFloats * MemoryLayout<Float>.size
            guard data.count == expectedBytes else { return nil }

            func readFloats(offsetBytes: Int, count: Int) -> [Float] {
                guard count > 0 else { return [] }
                var arr = [Float](repeating: 0, count: count)
                _ = arr.withUnsafeMutableBytes { dst in
                    memcpy(dst.baseAddress!, base.advanced(by: offsetBytes), count * MemoryLayout<Float>.size)
                }
                return arr
            }

            let floatBytes = MemoryLayout<Float>.size
            let off0 = Self.headerBytes
            let off1 = off0 + fineCount * floatBytes
            let off2 = off1 + fineCount * floatBytes
            let off3 = off2 + coarseCount * floatBytes

            let fineLows = readFloats(offsetBytes: off0, count: fineCount)
            let fineHighs = readFloats(offsetBytes: off1, count: fineCount)
            let coarseLows = readFloats(offsetBytes: off2, count: coarseCount)
            let coarseHighs = readFloats(offsetBytes: off3, count: coarseCount)

            let pyramid = SourcePeakPyramid(
                fine: .init(block: SourcePeakPyramid.fineBlock, lows: fineLows, highs: fineHighs),
                coarse: .init(block: SourcePeakPyramid.fineBlock * SourcePeakPyramid.coarseRatio, lows: coarseLows, highs: coarseHighs)
            )
            return CachedMetadata(pyramid: pyramid, frames: frames, rate: rate)
        }
    }

    func load(
        for key: LadyTapeBufferCache.Key?,
        expectedFrames: Int? = nil,
        expectedRate: Double? = nil
    ) -> SourcePeakPyramid? {
        loadWithMetadata(for: key, expectedFrames: expectedFrames, expectedRate: expectedRate)?.pyramid
    }

    func save(_ pyramid: SourcePeakPyramid, frames: Int, rate: Double, for key: LadyTapeBufferCache.Key?) throws {
        guard let key,
              pyramid.fine.lows.count == pyramid.fine.highs.count,
              pyramid.coarse.lows.count == pyramid.coarse.highs.count
        else { return }

        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let fineCount = pyramid.fine.lows.count
        let coarseCount = pyramid.coarse.lows.count
        let totalFloats = fineCount * 2 + coarseCount * 2
        let totalBytes = Self.headerBytes + totalFloats * MemoryLayout<Float>.size
        var data = Data(count: totalBytes)

        data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            var leMagic = Self.magic.littleEndian
            var leFrames = Int64(frames).littleEndian
            var leRateBits = rate.bitPattern.littleEndian
            var leFine = Int32(clamping: fineCount).littleEndian
            var leCoarse = Int32(clamping: coarseCount).littleEndian
            memcpy(base, &leMagic, 8)
            memcpy(base.advanced(by: 8), &leFrames, 8)
            memcpy(base.advanced(by: 16), &leRateBits, 8)
            memcpy(base.advanced(by: 24), &leFine, 4)
            memcpy(base.advanced(by: 28), &leCoarse, 4)

            let floatBytes = MemoryLayout<Float>.size
            var cursor = Self.headerBytes
            for arr in [pyramid.fine.lows, pyramid.fine.highs, pyramid.coarse.lows, pyramid.coarse.highs] where !arr.isEmpty {
                let bytes = arr.count * floatBytes
                _ = arr.withUnsafeBytes { src in
                    memcpy(base.advanced(by: cursor), src.baseAddress!, bytes)
                }
                cursor += bytes
            }
        }

        let targetURL = fileURL(for: key)
        let tmpURL = directory.appendingPathComponent(".\(UUID().uuidString).tmp", isDirectory: false)
        try data.write(to: tmpURL, options: .atomic)
        if fm.fileExists(atPath: targetURL.path) {
            try? fm.removeItem(at: targetURL)
        }
        do {
            try fm.moveItem(at: tmpURL, to: targetURL)
        } catch {
            try? fm.removeItem(at: tmpURL)
            throw error
        }
        pruneOldEntriesIfNeeded()
    }

    private func pruneOldEntriesIfNeeded() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ), urls.count > Self.maxCachedFiles else { return }

        let sorted = urls.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }
        for victim in sorted.prefix(urls.count - Self.maxCachedFiles) {
            try? fm.removeItem(at: victim)
        }
    }
}

// MARK: - RT ボックス（ロックなし・ARC 解放なし）

private final class LadyTapeRTBox: @unchecked Sendable {
    let clockAddr = Atomic<UInt>(0)
    let bufferAddr = Atomic<UInt>(0)
    let bufferGen = Atomic<UInt64>(0)
    let rtAckBufferGen = Atomic<UInt64>(0)
    let engineRateBits = Atomic<UInt64>(Double(44_100).bitPattern)
    let silencedForRateChange = Atomic<UInt64>(0)
    let startOffsetBits = Atomic<UInt64>(Double(0).bitPattern)
    let trimInBits = Atomic<UInt64>(Double(0).bitPattern)
    let trimOutBits = Atomic<UInt64>(Double(0).bitPattern)
    let phaseInverted = Atomic<UInt64>(0)
    let clipGainLinearBits = Atomic<UInt64>(Double(1.0).bitPattern)

    // 以下は internalRenderBlock（単一 RT スレッド）のみが触る状態
    var latchedPlayGen: UInt64 = 0
    var originSampleTime: Int64 = 0
    var fadeInRemaining: Int = 0
}

// MARK: - Lady Tape 本体

final class LadyTape: AUAudioUnit, EngineRateFollowing, @unchecked Sendable {
    static let componentSubType: OSType = 0x6C647470      // 'ldtp'
    static let componentManufacturer: OSType = 0x4348524E // 'CHRN'
    static let displayName = "Lady Tape"
    static let editorSize = NSSize(width: 720, height: 260)
    static let clipGainRangeDB: ClosedRange<Float> = -60.0...36.0
    static let defaultNormalizeTargetPeakDB: Float = -6.0

    static func clampClipGainDB(_ db: Float) -> Float {
        guard db.isFinite else { return 0 }
        return min(max(db, clipGainRangeDB.lowerBound), clipGainRangeDB.upperBound)
    }

    /// ピークが 0 dBFS (振幅 1.0) を超えている 32-bit Float 素材のみ、初期読込時に自動で targetPeakDB (-6.0 dBFS) へ収める
    static func autoHeadroomClipGainDB(
        forPeak peak: Float,
        targetPeakDB: Float = LadyTape.defaultNormalizeTargetPeakDB
    ) -> Float {
        guard peak.isFinite, peak > 1.0001 else { return 0 }
        return clampClipGainDB(targetPeakDB - 20.0 * log10f(peak))
    }
    /// トリム境界のクリック防止マイクロフェード秒数（3ms）
    static let trimEdgeFadeSeconds: Double = 0.003
    /// メインスレッドを止めず裏並列デコードへ切り替えるファイルサイズ閾値（16 MB）
    static let asyncLoadByteThreshold: Int64 = 16 * 1024 * 1024
    /// ネイティブ PCM ストリーミング読み込みチャンク長（262,144 フレーム = モノラル約 1 MB）
    private static let nativeReadChunkFrames: AVAudioFrameCount = 262_144

    static var registeredDescription: AudioComponentDescription {
        AudioComponentDescription(
            componentType: kAudioUnitType_MusicDevice,
            componentSubType: componentSubType,
            componentManufacturer: componentManufacturer,
            componentFlags: 0,
            componentFlagsMask: 0
        )
    }

    static var catalogEntry: InstrumentComponent {
        InstrumentComponent(name: displayName, manufacturer: "", description: registeredDescription)
    }

    private static let registerOnce: Void = {
        AUAudioUnit.registerSubclass(
            LadyTape.self,
            as: registeredDescription,
            name: displayName,
            version: 1
        )
    }()

    static func register() {
        _ = registerOnce
    }

    enum TapeError: LocalizedError {
        case unreadableAudioTrack(String)
        case converterFailed

        var errorDescription: String? {
            switch self {
            case .unreadableAudioTrack(let name):
                return "音声トラックを読み込めません: \(name)"
            case .converterFailed:
                return "サンプルレート変換に失敗しました"
            }
        }
    }

    enum NormalizeOutcome: Equatable {
        case applied(Float)
        case deferredUntilLoaded
        case unavailable
    }

    struct Snapshot: Equatable {
        var sourceURL: URL?
        var fileName: String?
        var fileDuration: Double
        var startOffsetSeconds: Double
        var trimInSeconds: Double
        var trimOutSeconds: Double
        var phaseInverted: Bool
        var clipGainDB: Float = 0
        var sourcePeakDB: Float? = nil
        var isLoading: Bool
        var hasWaveform: Bool
        var errorMessage: String?
        var revision: UInt64
    }

    private let outputBus: AUAudioUnitBus
    private var busArray: AUAudioUnitBusArray!
    private var parameters: AUParameterTree!
    private let rtBox = LadyTapeRTBox()

    private let lock = NSLock()
    private var transportClock: StemTransportClock?
    private var currentEngineRate: Double = 44_100
    private var activeBuffer: MultiSourceBuffer?
    private var previewPyramid: SourcePeakPyramid?
    private var previewFrames: Int = 0
    private var previewRate: Double = 48_000
    private var activeBufferWriteGen: UInt64 = 0
    private var retiredBuffers: [(gen: UInt64, buffer: MultiSourceBuffer)] = []
    private var loadGeneration: UInt64 = 0

    private var _sourceURL: URL?
    private var _fileDuration: Double = 0
    private var _startOffsetSeconds: Double = 0
    private var _trimInSeconds: Double = 0
    private var _trimOutSeconds: Double = 0
    private var _phaseInverted: Bool = false
    private var _clipGainDB: Float = 0
    private var _sourcePeakAmplitude: Float = 0
    private var _clipGainEditedDuringLoad: Bool = false
    private var _pendingNormalizeTargetDB: Float? = nil
    private var _isLoading: Bool = false
    private var _errorMessage: String?
    private var _uiRevision: UInt64 = 0
    private var _onStateChanged: (() -> Void)?
    private var coalescedStateWorkItem: DispatchWorkItem?

    var onStateChanged: (() -> Void)? {
        get { lock.withLock { _onStateChanged } }
        set { lock.withLock { _onStateChanged = newValue } }
    }

    private func fireStateChangedNow() {
        let callback = lock.withLock { _onStateChanged }
        callback?()
    }

    private func notifyStateChangedDebounced() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.coalescedStateWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.fireStateChangedNow()
            }
            self.coalescedStateWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(180), execute: item)
        }
    }

    override init(
        componentDescription: AudioComponentDescription,
        options: AudioComponentInstantiationOptions = []
    ) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        outputBus = try AUAudioUnitBus(format: format)
        try super.init(componentDescription: componentDescription, options: options)
        busArray = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outputBus])

        let offsetParam = AUParameterTree.createParameter(
            withIdentifier: "start_offset_ms",
            name: "Offset",
            address: 0,
            min: -60_000,
            max: 60_000,
            unit: .milliseconds,
            unitName: "ms",
            flags: [.flag_IsReadable, .flag_IsWritable],
            valueStrings: nil,
            dependentParameters: nil
        )
        let phaseParam = AUParameterTree.createParameter(
            withIdentifier: "phase_invert",
            name: "Phase Invert",
            address: 1,
            min: 0,
            max: 1,
            unit: .boolean,
            unitName: nil,
            flags: [.flag_IsReadable, .flag_IsWritable],
            valueStrings: ["Normal", "Invert"],
            dependentParameters: nil
        )
        let clipGainParam = AUParameterTree.createParameter(
            withIdentifier: "clip_gain_db",
            name: "Clip Gain",
            address: 2,
            min: Self.clipGainRangeDB.lowerBound,
            max: Self.clipGainRangeDB.upperBound,
            unit: .decibels,
            unitName: "dB",
            flags: [.flag_IsReadable, .flag_IsWritable],
            valueStrings: nil,
            dependentParameters: nil
        )
        let tree = AUParameterTree.createTree(withChildren: [offsetParam, phaseParam, clipGainParam])
        tree.implementorValueObserver = { [weak self] param, value in
            guard let self else { return }
            switch param.address {
            case 0: self.startOffsetSeconds = Double(value) / 1000.0
            case 1: self.phaseInverted = value >= 0.5
            case 2: self.clipGainDB = value
            default: break
            }
        }
        tree.implementorValueProvider = { [weak self] param in
            guard let self else { return 0 }
            switch param.address {
            case 0: return AUValue(self.startOffsetSeconds * 1000.0)
            case 1: return self.phaseInverted ? 1 : 0
            case 2: return self.clipGainDB
            default: return 0
            }
        }
        parameters = tree
    }

    deinit {
        rtBox.clockAddr.store(0, ordering: .releasing)
        rtBox.bufferAddr.store(0, ordering: .releasing)
    }

    override var outputBusses: AUAudioUnitBusArray { busArray }
    override var parameterTree: AUParameterTree? {
        get { parameters }
        set {}
    }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        refreshEngineRate()
    }

    func bindTransport(_ clock: StemTransportClock?) {
        lock.lock()
        transportClock = clock
        let raw = clock.map { UInt(bitPattern: Unmanaged.passUnretained($0).toOpaque()) } ?? 0
        rtBox.clockAddr.store(raw, ordering: .releasing)
        lock.unlock()
    }

    // MARK: - EngineRateFollowing（ネイティブレート保持: レート変更時もバッファ破棄・再デコードは一切不要）

    func silenceForRateChange() {
        rtBox.silencedForRateChange.store(1, ordering: .releasing)
    }

    func refreshEngineRate() {
        let nextRate = outputBus.format.sampleRate
        guard nextRate > 0 else { return }
        lock.lock()
        currentEngineRate = nextRate
        rtBox.engineRateBits.store(nextRate.bitPattern, ordering: .releasing)
        rtBox.silencedForRateChange.store(0, ordering: .releasing)
        lock.unlock()
    }

    /// テスト・診断用: 現在保持しているネイティブバッファのサンプルレートとフレーム数
    var loadedBufferSampleRate: Double? {
        lock.lock(); defer { lock.unlock() }
        return activeBuffer?.rate
    }

    var loadedBufferFrameCount: Int? {
        lock.lock(); defer { lock.unlock() }
        return activeBuffer?.frames
    }

    var activePeakPyramidForTesting: SourcePeakPyramid? {
        lock.lock(); defer { lock.unlock() }
        return activeBuffer?.peakPyramid ?? previewPyramid
    }

    // MARK: - 公開プロパティ & ファイルロード

    var sourceURL: URL? {
        lock.lock(); defer { lock.unlock() }
        return _sourceURL
    }

    var fileDuration: Double {
        lock.lock(); defer { lock.unlock() }
        return _fileDuration
    }

    var startOffsetSeconds: Double {
        get {
            lock.lock(); defer { lock.unlock() }
            return _startOffsetSeconds
        }
        set {
            let clean = newValue.isFinite ? min(max(newValue, -3600), 3600) : 0
            var changed = false
            lock.lock()
            if abs(_startOffsetSeconds - clean) > 1e-7 {
                _startOffsetSeconds = clean
                rtBox.startOffsetBits.store(clean.bitPattern, ordering: .releasing)
                _uiRevision &+= 1
                changed = true
            }
            lock.unlock()
            if changed { notifyStateChangedDebounced() }
        }
    }

    var trimInSeconds: Double {
        get {
            lock.lock(); defer { lock.unlock() }
            return _trimInSeconds
        }
        set {
            var changed = false
            lock.lock()
            let maxIn = _fileDuration > 0 ? max(0, _trimOutSeconds - 0.01) : max(0, newValue)
            let clean = newValue.isFinite ? min(max(0, newValue), maxIn) : 0
            if abs(_trimInSeconds - clean) > 1e-7 {
                _trimInSeconds = clean
                rtBox.trimInBits.store(clean.bitPattern, ordering: .releasing)
                _uiRevision &+= 1
                changed = true
            }
            lock.unlock()
            if changed { notifyStateChangedDebounced() }
        }
    }

    var trimOutSeconds: Double {
        get {
            lock.lock(); defer { lock.unlock() }
            return _trimOutSeconds
        }
        set {
            var changed = false
            lock.lock()
            let upper = _fileDuration > 0 ? _fileDuration : max(0, newValue)
            let lower = min(upper, _trimInSeconds + 0.01)
            let clean = newValue.isFinite ? min(max(newValue, lower), upper) : upper
            if abs(_trimOutSeconds - clean) > 1e-7 {
                _trimOutSeconds = clean
                rtBox.trimOutBits.store(clean.bitPattern, ordering: .releasing)
                _uiRevision &+= 1
                changed = true
            }
            lock.unlock()
            if changed { notifyStateChangedDebounced() }
        }
    }

    var phaseInverted: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return _phaseInverted
        }
        set {
            var changed = false
            lock.lock()
            if _phaseInverted != newValue {
                _phaseInverted = newValue
                rtBox.phaseInverted.store(newValue ? 1 : 0, ordering: .releasing)
                _uiRevision &+= 1
                changed = true
            }
            lock.unlock()
            if changed { fireStateChangedNow() }
        }
    }

    private func storeClipGainLocked(_ db: Float) {
        let clean = Self.clampClipGainDB(db)
        _clipGainDB = clean
        let linear = Double(AudioGainMath.dbToLinear(clean))
        rtBox.clipGainLinearBits.store(linear.bitPattern, ordering: .releasing)
    }

    var clipGainDB: Float {
        get {
            lock.lock(); defer { lock.unlock() }
            return _clipGainDB
        }
        set {
            let clean = Self.clampClipGainDB(newValue)
            var changed = false
            lock.lock()
            _clipGainEditedDuringLoad = true
            _pendingNormalizeTargetDB = nil
            if abs(_clipGainDB - clean) > 1e-4 {
                storeClipGainLocked(clean)
                _uiRevision &+= 1
                changed = true
            }
            lock.unlock()
            if changed { notifyStateChangedDebounced() }
        }
    }

    var sourcePeakAmplitude: Float {
        lock.lock(); defer { lock.unlock() }
        return _sourcePeakAmplitude
    }

    var sourcePeakDB: Float? {
        let peak = sourcePeakAmplitude
        guard peak.isFinite, peak > 1e-7 else { return nil }
        return 20.0 * log10f(peak)
    }

    /// 素材全体の最大ピークが `targetPeakDB`（既定 `-6.0 dBFS`）になるよう非破壊 `clipGainDB` を等倍設定する（裏デコード中なら完了時に自動適用予約）
    func requestNormalizeClipGain(targetPeakDB: Float = LadyTape.defaultNormalizeTargetPeakDB) -> NormalizeOutcome {
        lock.lock()
        let peak = _sourcePeakAmplitude
        if peak.isFinite, peak > 1e-6 {
            let next = Self.clampClipGainDB(targetPeakDB - 20.0 * log10f(peak))
            _clipGainEditedDuringLoad = true
            _pendingNormalizeTargetDB = nil
            storeClipGainLocked(next)
            _uiRevision &+= 1
            lock.unlock()
            fireStateChangedNow()
            return .applied(next)
        }
        if _isLoading {
            _clipGainEditedDuringLoad = true
            _pendingNormalizeTargetDB = targetPeakDB
            lock.unlock()
            return .deferredUntilLoaded
        }
        lock.unlock()
        return .unavailable
    }

    @discardableResult
    func normalizeClipGain(targetPeakDB: Float = LadyTape.defaultNormalizeTargetPeakDB) -> Float? {
        if case .applied(let next) = requestNormalizeClipGain(targetPeakDB: targetPeakDB) {
            return next
        }
        return nil
    }

    /// タイムライン上の可視クリップ終点（秒）
    var timelineEndSeconds: Double {
        lock.lock(); defer { lock.unlock() }
        guard _fileDuration > 0 else { return 0 }
        let out = _trimOutSeconds > 0 ? min(_fileDuration, _trimOutSeconds) : _fileDuration
        return max(0, _startOffsetSeconds + out)
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        let peakDB: Float? = (_sourcePeakAmplitude.isFinite && _sourcePeakAmplitude > 1e-7)
            ? (20.0 * log10f(_sourcePeakAmplitude))
            : nil
        return Snapshot(
            sourceURL: _sourceURL,
            fileName: _sourceURL?.lastPathComponent,
            fileDuration: _fileDuration,
            startOffsetSeconds: _startOffsetSeconds,
            trimInSeconds: _trimInSeconds,
            trimOutSeconds: _trimOutSeconds,
            phaseInverted: _phaseInverted,
            clipGainDB: _clipGainDB,
            sourcePeakDB: peakDB,
            isLoading: _isLoading,
            hasWaveform: activeBuffer != nil || previewPyramid != nil,
            errorMessage: _errorMessage,
            revision: _uiRevision
        )
    }

    /// タイムライン区間 `[timelineStart, timelineEnd)` に対応する波形ピーク列を返す（ロック外で高速抽出・Clip Gain スケール連動）
    func waveformPeaks(timelineStart: Double, timelineEnd: Double, columns: Int) -> LadySampler.PeakEnvelope {
        guard columns > 0, timelineEnd > timelineStart else {
            return LadySampler.PeakEnvelope(lows: [], highs: [])
        }
        lock.lock()
        let buffer = activeBuffer
        let preview = previewPyramid
        let pFrames = previewFrames
        let pRate = previewRate
        let offset = _startOffsetSeconds
        let linearGain = AudioGainMath.dbToLinear(_clipGainDB)
        lock.unlock()

        let raw: LadySampler.PeakEnvelope
        if let buffer {
            raw = buffer.waveformPeaks(
                startSeconds: timelineStart - offset,
                endSeconds: timelineEnd - offset,
                columns: columns
            )
        } else if let preview, pFrames > 0, pRate > 0 {
            raw = preview.previewEnvelope(
                frames: pFrames,
                rate: pRate,
                startSeconds: timelineStart - offset,
                endSeconds: timelineEnd - offset,
                columns: columns
            )
        } else {
            return LadySampler.PeakEnvelope(lows: [], highs: [])
        }

        if abs(linearGain - 1.0) <= 1e-5 || raw.highs.isEmpty {
            return raw
        }
        return LadySampler.PeakEnvelope(
            lows: raw.lows.map { $0 * linearGain },
            highs: raw.highs.map { $0 * linearGain }
        )
    }

    /// 現在の再生ヘッド位置に、このトラックの `trimInSeconds` 開始点を揃える
    func alignTrimStart(toTimelineSeconds playheadSeconds: Double) {
        let trimIn = trimInSeconds
        startOffsetSeconds = playheadSeconds - trimIn
    }

    func nudgeOffset(byMilliseconds ms: Double) {
        startOffsetSeconds += ms / 1000.0
    }

    /// 卓の `LadyTape` ノード・FX・Bus Send を維持したまま音声リールだけを空にする（マルチセッション切替用）
    func unloadFile() {
        lock.lock()
        loadGeneration &+= 1
        _sourceURL = nil
        _fileDuration = 0
        _startOffsetSeconds = 0
        _trimInSeconds = 0
        _trimOutSeconds = 0
        _phaseInverted = false
        _sourcePeakAmplitude = 0
        _clipGainEditedDuringLoad = false
        _pendingNormalizeTargetDB = nil
        storeClipGainLocked(0)
        _isLoading = false
        _errorMessage = nil
        previewPyramid = nil
        previewFrames = 0
        rtBox.startOffsetBits.store(Double(0).bitPattern, ordering: .releasing)
        rtBox.trimInBits.store(Double(0).bitPattern, ordering: .releasing)
        rtBox.trimOutBits.store(Double(0).bitPattern, ordering: .releasing)
        rtBox.phaseInverted.store(0, ordering: .releasing)
        _uiRevision &+= 1
        swapActiveBufferLocked(nil)
        lock.unlock()
        fireStateChangedNow()
    }

    /// セッション切替時に 1 トラック分のリールと編集値を一括適用する（LRU キャッシュヒット時は < 1ms、16MB 超は非同期並列＆プレビュー波形即表示）
    func applyTake(
        url: URL?,
        startOffsetSeconds: Double,
        trimInSeconds: Double,
        trimOutSeconds: Double,
        phaseInverted: Bool,
        clipGainDB: Float = 0
    ) {
        guard let rawURL = url else {
            unloadFile()
            return
        }
        let stdURL = rawURL.standardizedFileURL
        let cleanOffset = startOffsetSeconds.isFinite ? min(max(startOffsetSeconds, -3600), 3600) : 0

        // 既に同一 URL がロード済み、または現在非同期ロード中なら編集値だけを更新して重複デコードを防ぐ
        lock.lock()
        if _sourceURL == stdURL, (activeBuffer != nil || _isLoading) {
            let knownDuration = activeBuffer?.duration ?? _fileDuration
            let resolvedOut: Double
            if knownDuration > 0 {
                resolvedOut = (trimOutSeconds.isFinite && trimOutSeconds > 0 && trimOutSeconds <= knownDuration)
                    ? trimOutSeconds : knownDuration
            } else {
                resolvedOut = trimOutSeconds.isFinite ? max(0, trimOutSeconds) : 0
            }
            let resolvedIn = trimInSeconds.isFinite
                ? (knownDuration > 0 ? min(max(0, trimInSeconds), max(0, resolvedOut - 0.005)) : max(0, trimInSeconds))
                : 0
            _startOffsetSeconds = cleanOffset
            _trimInSeconds = resolvedIn
            _trimOutSeconds = resolvedOut
            _phaseInverted = phaseInverted
            _clipGainEditedDuringLoad = true
            _pendingNormalizeTargetDB = nil
            storeClipGainLocked(clipGainDB)
            _errorMessage = nil
            rtBox.startOffsetBits.store(cleanOffset.bitPattern, ordering: .releasing)
            rtBox.trimInBits.store(resolvedIn.bitPattern, ordering: .releasing)
            rtBox.trimOutBits.store(resolvedOut.bitPattern, ordering: .releasing)
            rtBox.phaseInverted.store(phaseInverted ? 1 : 0, ordering: .releasing)
            _uiRevision &+= 1
            lock.unlock()
            fireStateChangedNow()
            return
        }
        lock.unlock()

        loadOrScheduleTake(
            url: stdURL,
            startOffsetSeconds: cleanOffset,
            trimInSeconds: trimInSeconds,
            trimOutSeconds: trimOutSeconds,
            phaseInverted: phaseInverted,
            clipGainDB: clipGainDB
        )
    }

    private func loadOrScheduleTake(
        url stdURL: URL,
        startOffsetSeconds cleanOffset: Double,
        trimInSeconds: Double,
        trimOutSeconds: Double,
        phaseInverted: Bool,
        clipGainDB: Float
    ) {
        let rate = max(8_000, outputBus.format.sampleRate)
        guard FileManager.default.fileExists(atPath: stdURL.path) else {
            let cleanIn = trimInSeconds.isFinite ? max(0, trimInSeconds) : 0
            let cleanOut = trimOutSeconds.isFinite ? max(0, trimOutSeconds) : 0
            lock.lock()
            loadGeneration &+= 1
            _sourceURL = stdURL
            _fileDuration = 0
            _startOffsetSeconds = cleanOffset
            _trimInSeconds = cleanIn
            _trimOutSeconds = cleanOut
            _phaseInverted = phaseInverted
            _sourcePeakAmplitude = 0
            _clipGainEditedDuringLoad = true
            _pendingNormalizeTargetDB = nil
            storeClipGainLocked(clipGainDB)
            _isLoading = false
            _errorMessage = "ファイルが見つかりません: \(stdURL.lastPathComponent)"
            previewPyramid = nil
            previewFrames = 0
            rtBox.startOffsetBits.store(cleanOffset.bitPattern, ordering: .releasing)
            rtBox.trimInBits.store(cleanIn.bitPattern, ordering: .releasing)
            rtBox.trimOutBits.store(cleanOut.bitPattern, ordering: .releasing)
            rtBox.phaseInverted.store(phaseInverted ? 1 : 0, ordering: .releasing)
            _uiRevision &+= 1
            swapActiveBufferLocked(nil)
            lock.unlock()
            fireStateChangedNow()
            return
        }

        let cacheKey = LadyTapeBufferCache.makeKey(url: stdURL)
        if let cached = LadyTapeBufferCache.shared.lookup(cacheKey) {
            installTakeBuffer(
                cached,
                url: stdURL,
                engineRate: rate,
                startOffsetSeconds: cleanOffset,
                trimInSeconds: trimInSeconds,
                trimOutSeconds: trimOutSeconds,
                phaseInverted: phaseInverted,
                clipGainDB: clipGainDB
            )
            fireStateChangedNow()
            return
        }

        // 16MB 未満の小ファイル（単体テスト・短尺クリップ）は同期即時ロード、16MB 以上の長尺ステムはヘッダ＆ピークキャッシュ即反映＋裏並列ロード
        if (cacheKey?.fileSize ?? 0) < Self.asyncLoadByteThreshold {
            if let buffer = try? Self.decodeNativeAudio(at: stdURL, cacheKey: cacheKey) {
                LadyTapeBufferCache.shared.insert(buffer, for: cacheKey)
                installTakeBuffer(
                    buffer,
                    url: stdURL,
                    engineRate: rate,
                    startOffsetSeconds: cleanOffset,
                    trimInSeconds: trimInSeconds,
                    trimOutSeconds: trimOutSeconds,
                    phaseInverted: phaseInverted,
                    clipGainDB: clipGainDB
                )
            } else {
                markLoadFailed(url: stdURL, message: "音声を読み込めません: \(stdURL.lastPathComponent)")
            }
            fireStateChangedNow()
            return
        }

        let probed = Self.probeHeaderAndCachedPeaks(at: stdURL, cacheKey: cacheKey)
        let provisionalDuration = probed.duration
        let resolvedOut: Double
        if provisionalDuration > 0 {
            resolvedOut = (trimOutSeconds.isFinite && trimOutSeconds > 0 && trimOutSeconds <= provisionalDuration)
                ? trimOutSeconds : provisionalDuration
        } else {
            resolvedOut = trimOutSeconds.isFinite ? max(0, trimOutSeconds) : 0
        }
        let resolvedIn = trimInSeconds.isFinite
            ? (provisionalDuration > 0 ? min(max(0, trimInSeconds), max(0, resolvedOut - 0.005)) : max(0, trimInSeconds))
            : 0

        let expectedGen: UInt64 = lock.withLock {
            loadGeneration &+= 1
            currentEngineRate = rate
            rtBox.engineRateBits.store(rate.bitPattern, ordering: .releasing)
            _sourceURL = stdURL
            _fileDuration = provisionalDuration
            _startOffsetSeconds = cleanOffset
            _trimInSeconds = resolvedIn
            _trimOutSeconds = resolvedOut
            _phaseInverted = phaseInverted
            _sourcePeakAmplitude = probed.cached?.pyramid.maxAbsPeak ?? 0
            _clipGainEditedDuringLoad = true
            _pendingNormalizeTargetDB = nil
            storeClipGainLocked(clipGainDB)
            _isLoading = true
            _errorMessage = nil
            previewPyramid = probed.cached?.pyramid
            previewFrames = probed.frames
            previewRate = probed.rate
            rtBox.startOffsetBits.store(cleanOffset.bitPattern, ordering: .releasing)
            rtBox.trimInBits.store(resolvedIn.bitPattern, ordering: .releasing)
            rtBox.trimOutBits.store(resolvedOut.bitPattern, ordering: .releasing)
            rtBox.phaseInverted.store(phaseInverted ? 1 : 0, ordering: .releasing)
            _uiRevision &+= 1
            swapActiveBufferLocked(nil)
            return loadGeneration
        }
        fireStateChangedNow()

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            do {
                let buffer = try await Self.decodeNativeAudioAsync(at: stdURL, cacheKey: cacheKey)
                let applied = self.commitPreservingAsyncBuffer(buffer, expectedGen: expectedGen)
                if applied {
                    self.fireStateChangedNow()
                }
            } catch {
                let applied = self.finishAsyncLoadFailure(error: error, expectedGen: expectedGen)
                if applied {
                    self.fireStateChangedNow()
                }
            }
        }
    }

    private func installTakeBuffer(
        _ buffer: MultiSourceBuffer,
        url stdURL: URL,
        engineRate rate: Double,
        startOffsetSeconds cleanOffset: Double,
        trimInSeconds: Double,
        trimOutSeconds: Double,
        phaseInverted: Bool,
        clipGainDB: Float
    ) {
        let resolvedOut = (trimOutSeconds.isFinite && trimOutSeconds > 0 && trimOutSeconds <= buffer.duration)
            ? trimOutSeconds : buffer.duration
        let resolvedIn = trimInSeconds.isFinite
            ? min(max(0, trimInSeconds), max(0, resolvedOut - 0.005)) : 0
        let peak = buffer.peakPyramid?.maxAbsPeak ?? 0
        lock.lock()
        loadGeneration &+= 1
        currentEngineRate = rate
        rtBox.engineRateBits.store(rate.bitPattern, ordering: .releasing)
        _sourceURL = stdURL
        _fileDuration = buffer.duration
        _startOffsetSeconds = cleanOffset
        _trimInSeconds = resolvedIn
        _trimOutSeconds = resolvedOut
        _phaseInverted = phaseInverted
        _sourcePeakAmplitude = peak
        _clipGainEditedDuringLoad = true
        _pendingNormalizeTargetDB = nil
        storeClipGainLocked(clipGainDB)
        _isLoading = false
        _errorMessage = nil
        previewPyramid = nil
        previewFrames = 0
        rtBox.startOffsetBits.store(cleanOffset.bitPattern, ordering: .releasing)
        rtBox.trimInBits.store(resolvedIn.bitPattern, ordering: .releasing)
        rtBox.trimOutBits.store(resolvedOut.bitPattern, ordering: .releasing)
        rtBox.phaseInverted.store(phaseInverted ? 1 : 0, ordering: .releasing)
        _uiRevision &+= 1
        swapActiveBufferLocked(buffer)
        lock.unlock()
    }

    private func commitPreservingAsyncBuffer(_ buffer: MultiSourceBuffer, expectedGen: UInt64) -> Bool {
        let peak = buffer.peakPyramid?.maxAbsPeak ?? 0
        return lock.withLock {
            guard loadGeneration == expectedGen else { return false }
            let r = max(8_000, outputBus.format.sampleRate)
            currentEngineRate = r
            rtBox.engineRateBits.store(r.bitPattern, ordering: .releasing)
            _fileDuration = buffer.duration
            _sourcePeakAmplitude = peak
            if let pendingTarget = _pendingNormalizeTargetDB {
                _pendingNormalizeTargetDB = nil
                if peak.isFinite, peak > 1e-6 {
                    storeClipGainLocked(Self.clampClipGainDB(pendingTarget - 20.0 * log10f(peak)))
                }
            } else if !_clipGainEditedDuringLoad {
                storeClipGainLocked(Self.autoHeadroomClipGainDB(forPeak: peak))
            }
            if _trimOutSeconds <= 0 || _trimOutSeconds > buffer.duration {
                _trimOutSeconds = buffer.duration
            }
            _trimInSeconds = min(max(0, _trimInSeconds), max(0, _trimOutSeconds - 0.005))
            rtBox.trimInBits.store(_trimInSeconds.bitPattern, ordering: .releasing)
            rtBox.trimOutBits.store(_trimOutSeconds.bitPattern, ordering: .releasing)
            _isLoading = false
            _errorMessage = nil
            previewPyramid = nil
            previewFrames = 0
            _uiRevision &+= 1
            swapActiveBufferLocked(buffer)
            return true
        }
    }

    private func markLoadFailed(url: URL, message: String) {
        lock.lock()
        loadGeneration &+= 1
        _sourceURL = url
        _fileDuration = 0
        _sourcePeakAmplitude = 0
        _pendingNormalizeTargetDB = nil
        _isLoading = false
        _errorMessage = message
        previewPyramid = nil
        previewFrames = 0
        _uiRevision &+= 1
        swapActiveBufferLocked(nil)
        lock.unlock()
    }

    /// 同期ファイルロード（テスト・小ファイル用。ネイティブサンプルレート保持）
    func loadFile(at url: URL, preservingEdits: Bool = false) throws {
        let stdURL = url.standardizedFileURL
        let rate = max(8_000, outputBus.format.sampleRate)
        let cacheKey = LadyTapeBufferCache.makeKey(url: stdURL)
        let buffer: MultiSourceBuffer
        if let cached = LadyTapeBufferCache.shared.lookup(cacheKey) {
            buffer = cached
        } else {
            buffer = try Self.decodeNativeAudio(at: stdURL, cacheKey: cacheKey)
            LadyTapeBufferCache.shared.insert(buffer, for: cacheKey)
        }

        let peak = buffer.peakPyramid?.maxAbsPeak ?? 0
        lock.lock()
        loadGeneration &+= 1
        currentEngineRate = rate
        rtBox.engineRateBits.store(rate.bitPattern, ordering: .releasing)
        _sourceURL = stdURL
        _fileDuration = buffer.duration
        _sourcePeakAmplitude = peak
        _pendingNormalizeTargetDB = nil
        _isLoading = false
        _errorMessage = nil
        previewPyramid = nil
        previewFrames = 0
        if !preservingEdits {
            _startOffsetSeconds = 0
            _trimInSeconds = 0
            _trimOutSeconds = buffer.duration
            _clipGainEditedDuringLoad = false
            storeClipGainLocked(Self.autoHeadroomClipGainDB(forPeak: peak))
            rtBox.startOffsetBits.store(Double(0).bitPattern, ordering: .releasing)
            rtBox.trimInBits.store(Double(0).bitPattern, ordering: .releasing)
            rtBox.trimOutBits.store(buffer.duration.bitPattern, ordering: .releasing)
        } else {
            if _trimOutSeconds <= 0 || _trimOutSeconds > buffer.duration {
                _trimOutSeconds = buffer.duration
            }
            _trimInSeconds = min(max(0, _trimInSeconds), max(0, _trimOutSeconds - 0.005))
            rtBox.trimInBits.store(_trimInSeconds.bitPattern, ordering: .releasing)
            rtBox.trimOutBits.store(_trimOutSeconds.bitPattern, ordering: .releasing)
        }
        _uiRevision &+= 1
        swapActiveBufferLocked(buffer)
        lock.unlock()

        fireStateChangedNow()
    }

    /// 非同期ファイルロード（UI ドロップ時に全トラック並列で走り、ディスクキャッシュがあれば波形を数ミリ秒で先行表示する）
    func loadFileAsync(at url: URL) async throws {
        let stdURL = url.standardizedFileURL
        let cacheKey = LadyTapeBufferCache.makeKey(url: stdURL)
        let probed = Self.probeHeaderAndCachedPeaks(at: stdURL, cacheKey: cacheKey)
        let expectedGen = beginAsyncLoad(url: stdURL, probed: probed)
        fireStateChangedNow()
        do {
            let buffer = try await Self.decodeNativeAudioAsync(at: stdURL, cacheKey: cacheKey)
            let applied = commitPreservingAsyncBuffer(buffer, expectedGen: expectedGen)
            if applied { fireStateChangedNow() }
        } catch {
            let applied = finishAsyncLoadFailure(error: error, expectedGen: expectedGen)
            if applied { fireStateChangedNow() }
            throw error
        }
    }

    private func beginAsyncLoad(
        url: URL,
        probed: (duration: Double, frames: Int, rate: Double, cached: WaveformPeakDiskCache.CachedMetadata?)
    ) -> UInt64 {
        let previewPeak = probed.cached?.pyramid.maxAbsPeak ?? 0
        return lock.withLock {
            let r = max(8_000, outputBus.format.sampleRate)
            currentEngineRate = r
            rtBox.engineRateBits.store(r.bitPattern, ordering: .releasing)
            loadGeneration &+= 1
            _sourceURL = url
            _fileDuration = probed.duration
            _startOffsetSeconds = 0
            _trimInSeconds = 0
            _trimOutSeconds = probed.duration
            _phaseInverted = false
            _sourcePeakAmplitude = previewPeak
            _clipGainEditedDuringLoad = false
            _pendingNormalizeTargetDB = nil
            storeClipGainLocked(Self.autoHeadroomClipGainDB(forPeak: previewPeak))
            rtBox.startOffsetBits.store(Double(0).bitPattern, ordering: .releasing)
            rtBox.trimInBits.store(Double(0).bitPattern, ordering: .releasing)
            rtBox.trimOutBits.store(probed.duration.bitPattern, ordering: .releasing)
            rtBox.phaseInverted.store(0, ordering: .releasing)
            previewPyramid = probed.cached?.pyramid
            previewFrames = probed.frames
            previewRate = probed.rate
            _isLoading = true
            _errorMessage = nil
            _uiRevision &+= 1
            swapActiveBufferLocked(nil)
            return loadGeneration
        }
    }

    private func finishAsyncLoadFailure(error: Error, expectedGen: UInt64) -> Bool {
        lock.withLock {
            guard loadGeneration == expectedGen else { return false }
            _pendingNormalizeTargetDB = nil
            _isLoading = false
            _errorMessage = error.localizedDescription
            previewPyramid = nil
            previewFrames = 0
            _uiRevision &+= 1
            return true
        }
    }

    private func swapActiveBufferLocked(_ next: MultiSourceBuffer?) {
        let acked = rtBox.rtAckBufferGen.load(ordering: .acquiring)
        retiredBuffers.removeAll { $0.gen <= acked }

        activeBufferWriteGen &+= 1
        let nextGen = activeBufferWriteGen
        if let old = activeBuffer {
            retiredBuffers.append((gen: nextGen, buffer: old))
        }
        activeBuffer = next
        let raw = next.map { UInt(bitPattern: Unmanaged.passUnretained($0).toOpaque()) } ?? 0
        rtBox.bufferAddr.store(raw, ordering: .releasing)
        rtBox.bufferGen.store(nextGen, ordering: .releasing)
    }

    // MARK: - ネイティブレート高速デコード & 波形ピークキャッシュ（WAV / AIFF / M4A / CAF / MOV / MP4）

    private static func probeHeaderAndCachedPeaks(
        at url: URL,
        cacheKey: LadyTapeBufferCache.Key?
    ) -> (duration: Double, frames: Int, rate: Double, cached: WaveformPeakDiskCache.CachedMetadata?) {
        if let cached = WaveformPeakDiskCache.shared.loadWithMetadata(for: cacheKey) {
            let dur = cached.rate > 0 ? Double(cached.frames) / cached.rate : 0
            return (dur, cached.frames, cached.rate, cached)
        }
        let ext = url.pathExtension.lowercased()
        let isVideo = ext == "mov" || ext == "mp4" || ext == "m4v"
        if !isVideo, let file = try? AVAudioFile(forReading: url) {
            let rate = max(8_000, file.processingFormat.sampleRate)
            let frames = Int(max(0, file.length))
            let dur = rate > 0 ? Double(frames) / rate : 0
            return (dur, frames, rate, nil)
        }
        return (0, 0, 48_000, nil)
    }

    private static let decodeWorkQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.chronista.ladyland.ladytape.decode"
        q.qualityOfService = .userInitiated
        q.maxConcurrentOperationCount = max(2, min(6, ProcessInfo.processInfo.activeProcessorCount))
        return q
    }()

    private static func runBlockingDecode<T: Sendable>(
        _ work: @Sendable @escaping () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            decodeWorkQueue.addOperation {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    static func decodeNativeAudioAsync(
        at url: URL,
        cacheKey: LadyTapeBufferCache.Key? = nil
    ) async throws -> MultiSourceBuffer {
        let key = cacheKey ?? LadyTapeBufferCache.makeKey(url: url)
        return try await LadyTapeBufferCache.shared.loadOrJoin(key: key) {
            let ext = url.pathExtension.lowercased()
            let isVideoContainer = ext == "mov" || ext == "mp4" || ext == "m4v"
            if !isVideoContainer,
               let direct = try? await runBlockingDecode({ try loadNativeAudioFile(url: url, cacheKey: key) })
            {
                return direct
            }
            return try await loadFromAVAssetAsync(url: url, cacheKey: key)
        }
    }

    static func decodeNativeAudio(
        at url: URL,
        cacheKey: LadyTapeBufferCache.Key? = nil
    ) throws -> MultiSourceBuffer {
        let key = cacheKey ?? LadyTapeBufferCache.makeKey(url: url)
        let ext = url.pathExtension.lowercased()
        let isVideoContainer = ext == "mov" || ext == "mp4" || ext == "m4v"
        if !isVideoContainer, let direct = try? loadNativeAudioFile(url: url, cacheKey: key) {
            return direct
        }
        return try loadFromAVAssetSync(url: url, cacheKey: key)
    }

    /// 元ファイルのネイティブサンプルレートのまま 1MB 大チャンクで高速読み込みする（AVAudioConverter リサンプリングを一切行わない）
    private static func loadNativeAudioFile(
        url: URL,
        cacheKey: LadyTapeBufferCache.Key?
    ) throws -> MultiSourceBuffer {
        let file = try AVAudioFile(forReading: url)
        let source = file.processingFormat
        let nativeRate = max(8_000, source.sampleRate)
        let channels = AVAudioChannelCount(min(2, max(1, Int(source.channelCount))))
        let stereo = channels == 2
        let length = Int(max(0, file.length))
        guard length > 0 else {
            let empty = MultiSourceBuffer(capacity: 1, stereo: stereo, rate: nativeRate)
            empty.commit(frames: 0)
            return empty
        }

        let chunk = nativeReadChunkFrames
        let buffer = MultiSourceBuffer(uninitializedCapacity: length + 4096, stereo: stereo, rate: nativeRate)
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: chunk) else {
            throw LadySampler.SamplerError.bufferAllocation
        }

        var written = 0
        func append(_ pcm: AVAudioPCMBuffer) {
            guard let data = pcm.floatChannelData else { return }
            let count = min(Int(pcm.frameLength), buffer.capacity - written)
            guard count > 0 else { return }
            (buffer.left + written).initialize(from: data[0], count: count)
            if let right = buffer.right {
                let rChan = min(1, Int(pcm.format.channelCount) - 1)
                (right + written).initialize(from: data[rChan], count: count)
            }
            written += count
        }

        if source.commonFormat == .pcmFormatFloat32 && !source.isInterleaved {
            while file.framePosition < file.length {
                try file.read(into: input, frameCount: chunk)
                if input.frameLength == 0 { break }
                append(input)
            }
        } else {
            guard let target = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: nativeRate,
                channels: channels,
                interleaved: false
            ),
                  let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: chunk + 4096),
                  let converter = AVAudioConverter(from: source, to: target)
            else {
                throw LadySampler.SamplerError.converterUnavailable
            }
            var readError: Error?
            var ended = false
            while true {
                output.frameLength = 0
                var failure: NSError?
                let status = converter.convert(to: output, error: &failure) { _, outStatus in
                    if ended || file.framePosition >= file.length {
                        ended = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    do {
                        try file.read(into: input, frameCount: chunk)
                    } catch {
                        readError = error
                        ended = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    if input.frameLength == 0 {
                        ended = true
                        outStatus.pointee = .endOfStream
                        return nil
                    }
                    outStatus.pointee = .haveData
                    return input
                }
                if let failure { throw failure }
                if let readError { throw readError }
                if output.frameLength > 0 { append(output) }
                if status == .endOfStream || status == .error { break }
                if status == .haveData && output.frameLength == 0 && ended { break }
            }
        }

        let cachedPeaks = WaveformPeakDiskCache.shared.load(
            for: cacheKey,
            expectedFrames: written,
            expectedRate: nativeRate
        )
        buffer.commit(frames: written, precomputedPeaks: cachedPeaks)
        if cachedPeaks == nil, let builtPeaks = buffer.peakPyramid, let cacheKey {
            let finalFrames = written
            DispatchQueue.global(qos: .utility).async {
                try? WaveformPeakDiskCache.shared.save(
                    builtPeaks,
                    frames: finalFrames,
                    rate: nativeRate,
                    for: cacheKey
                )
            }
        }
        return buffer
    }

    private struct UncheckedAssetTrack: @unchecked Sendable {
        let asset: AVURLAsset
        let track: AVAssetTrack
    }

    /// 動画コンテナ等の非同期デコード（DispatchSemaphore や AVAssetReader.copyNextSampleBuffer で協調スレッドプールを一切塞がない）
    static func loadFromAVAssetAsync(
        url: URL,
        cacheKey: LadyTapeBufferCache.Key?
    ) async throws -> MultiSourceBuffer {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let cmDuration = try await asset.load(.duration)
        let secs = CMTimeGetSeconds(cmDuration)
        let durationSeconds = secs.isFinite ? max(0, secs) : 0
        guard let audioTrack = tracks.first else {
            throw TapeError.unreadableAudioTrack(url.lastPathComponent)
        }
        let formatDescs = (try? await audioTrack.load(.formatDescriptions)) ?? []
        let detectedRate = formatDescs.compactMap { desc in
            CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee.mSampleRate
        }.first { $0 >= 8_000 } ?? 48_000
        let boxed = UncheckedAssetTrack(asset: asset, track: audioTrack)
        let fileName = url.lastPathComponent
        return try await runBlockingDecode {
            try readPCMFromAssetTrack(
                asset: boxed.asset,
                audioTrack: boxed.track,
                durationSeconds: durationSeconds,
                rate: detectedRate,
                cacheKey: cacheKey,
                fileName: fileName
            )
        }
    }

    /// 動画コンテナ等の同期フォールバック（同期 loadFile / 16MB 未満の即時ロード専用）
    private static func loadFromAVAssetSync(
        url: URL,
        cacheKey: LadyTapeBufferCache.Key?
    ) throws -> MultiSourceBuffer {
        let semaphore = DispatchSemaphore(value: 0)
        final class ResultBox: @unchecked Sendable {
            var result: Result<MultiSourceBuffer, Error>?
        }
        let box = ResultBox()
        Task.detached(priority: .userInitiated) {
            do {
                let buf = try await loadFromAVAssetAsync(url: url, cacheKey: cacheKey)
                box.result = .success(buf)
            } catch {
                box.result = .failure(error)
            }
            semaphore.signal()
        }
        semaphore.wait()
        return try box.result!.get()
    }

    private static func readPCMFromAssetTrack(
        asset: AVURLAsset,
        audioTrack: AVAssetTrack,
        durationSeconds: Double,
        rate: Double,
        cacheKey: LadyTapeBufferCache.Key?,
        fileName: String
    ) throws -> MultiSourceBuffer {
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw TapeError.unreadableAudioTrack(fileName)
        }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? TapeError.unreadableAudioTrack(fileName)
        }

        let estimatedFrames = max(4096, Int((durationSeconds * rate).rounded(.up)) + 16_384)
        var leftSamples: [Float] = []
        var rightSamples: [Float] = []
        leftSamples.reserveCapacity(estimatedFrames)
        rightSamples.reserveCapacity(estimatedFrames)
        var scratch: [Float] = []

        while reader.status == .reading, let sampleBuffer = output.copyNextSampleBuffer() {
            defer { CMSampleBufferInvalidate(sampleBuffer) }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }
            let totalLength = CMBlockBufferGetDataLength(blockBuffer)
            let bytesPerFrame = MemoryLayout<Float>.size * 2
            let frameCount = totalLength / bytesPerFrame
            guard frameCount > 0 else { continue }
            let floatCount = frameCount * 2
            if scratch.count < floatCount {
                scratch = [Float](repeating: 0, count: floatCount)
            }
            let copyBytes = floatCount * MemoryLayout<Float>.size
            let copyStatus = scratch.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(
                    blockBuffer,
                    atOffset: 0,
                    dataLength: copyBytes,
                    destination: raw.baseAddress!
                )
            }
            guard copyStatus == kCMBlockBufferNoErr else { continue }
            for i in 0..<frameCount {
                leftSamples.append(scratch[i * 2])
                rightSamples.append(scratch[i * 2 + 1])
            }
        }

        if reader.status == .failed {
            throw reader.error ?? TapeError.converterFailed
        }
        let buffer = MultiSourceBuffer(uninitializedCapacity: max(1, leftSamples.count), stereo: true, rate: rate)
        let count = leftSamples.count
        if count > 0 {
            leftSamples.withUnsafeBufferPointer { buffer.left.initialize(from: $0.baseAddress!, count: count) }
            if let right = buffer.right {
                rightSamples.withUnsafeBufferPointer { right.initialize(from: $0.baseAddress!, count: min($0.count, count)) }
            }
        }
        let cachedPeaks = WaveformPeakDiskCache.shared.load(
            for: cacheKey,
            expectedFrames: count,
            expectedRate: rate
        )
        buffer.commit(frames: count, precomputedPeaks: cachedPeaks)
        if cachedPeaks == nil, let builtPeaks = buffer.peakPyramid, let cacheKey {
            DispatchQueue.global(qos: .utility).async {
                try? WaveformPeakDiskCache.shared.save(builtPeaks, frames: count, rate: rate, for: cacheKey)
            }
        }
        return buffer
    }

    // MARK: - RT レンダリング（ゼロロック・ゼロ確保・ゼロ ARC・4点エルミート補間）

    @inline(__always)
    private static func sampleCatmullRom(
        _ ptr: UnsafePointer<Float>,
        _ idx: Int,
        _ frac: Float,
        _ totalFrames: Int
    ) -> Float {
        if frac <= 1e-6 {
            return ptr[idx]
        }
        let i0 = idx > 0 ? idx - 1 : 0
        let i1 = idx
        let i2 = idx + 1 < totalFrames ? idx + 1 : totalFrames - 1
        let i3 = idx + 2 < totalFrames ? idx + 2 : totalFrames - 1
        let y0 = ptr[i0]
        let y1 = ptr[i1]
        let y2 = ptr[i2]
        let y3 = ptr[i3]
        let c0 = y1
        let c1 = 0.5 * (y2 - y0)
        let c2 = y0 - 2.5 * y1 + 2.0 * y2 - 0.5 * y3
        let c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2)
        return ((c3 * frac + c2) * frac + c1) * frac + c0
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let rt = rtBox
        let edgeFade = Self.trimEdgeFadeSeconds
        return { _, timestamp, frames, _, output, _, _ in
            let abl = UnsafeMutableAudioBufferListPointer(output)
            let frameCount = Int(frames)
            guard frameCount > 0, !abl.isEmpty else { return noErr }
            for i in 0..<abl.count {
                if let ptr = abl[i].mData {
                    memset(ptr, 0, Int(abl[i].mDataByteSize))
                }
            }

            let bufGen = rt.bufferGen.load(ordering: .acquiring)
            let rawBufAddr = rt.bufferAddr.load(ordering: .acquiring)
            defer { rt.rtAckBufferGen.store(bufGen, ordering: .releasing) }

            let rawClockAddr = rt.clockAddr.load(ordering: .acquiring)
            guard rawClockAddr != 0,
                  let clockOpaque = UnsafeMutableRawPointer(bitPattern: rawClockAddr)
            else {
                rt.latchedPlayGen = 0
                return noErr
            }
            let clock = Unmanaged<StemTransportClock>.fromOpaque(clockOpaque).takeUnretainedValue()
            let snap = clock.snapshotForRender()

            guard snap.isPlaying else {
                rt.latchedPlayGen = 0
                return noErr
            }

            let engineRate = Double(bitPattern: rt.engineRateBits.load(ordering: .relaxed))
            let validEngineRate = engineRate > 0 ? engineRate : 48_000

            let blockSampleTime = Int64(timestamp.pointee.mSampleTime.rounded())
            if rt.latchedPlayGen != snap.generation || blockSampleTime < rt.originSampleTime {
                rt.latchedPlayGen = snap.generation
                rt.originSampleTime = blockSampleTime
                rt.fadeInRemaining = 64
            }
            let baseElapsedSamples = max(0, blockSampleTime - rt.originSampleTime)

            guard rt.silencedForRateChange.load(ordering: .acquiring) == 0,
                  rawBufAddr != 0,
                  let bufOpaque = UnsafeMutableRawPointer(bitPattern: rawBufAddr)
            else {
                let endElapsed = baseElapsedSamples + Int64(frameCount)
                let endSec = StemTransportClock.resolvePosition(
                    snapshot: snap,
                    elapsedSeconds: Double(endElapsed) / validEngineRate
                )
                clock.reportRenderedPosition(seconds: endSec, elapsedSamples: endElapsed, generation: snap.generation)
                return noErr
            }

            let buf = Unmanaged<MultiSourceBuffer>.fromOpaque(bufOpaque).takeUnretainedValue()
            let totalFrames = buf.frames
            let bufRate = buf.rate
            guard totalFrames > 0, bufRate > 0 else { return noErr }

            let startOffset = Double(bitPattern: rt.startOffsetBits.load(ordering: .relaxed))
            let trimIn = Double(bitPattern: rt.trimInBits.load(ordering: .relaxed))
            let trimOut = Double(bitPattern: rt.trimOutBits.load(ordering: .relaxed))
            let polarity: Float = rt.phaseInverted.load(ordering: .relaxed) != 0 ? -1.0 : 1.0
            let clipGain = Float(Double(bitPattern: rt.clipGainLinearBits.load(ordering: .relaxed)))

            let duration = buf.duration
            let effTrimIn = max(0, trimIn)
            let effTrimOut = trimOut > 0 ? min(duration, trimOut) : duration
            guard effTrimOut > effTrimIn else { return noErr }

            let srcL = buf.left
            let srcR = buf.right
            let isNonInterleavedStereo = abl.count >= 2
            let isInterleavedStereo = abl.count == 1 && abl[0].mNumberChannels == 2
            guard let out0 = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let out1 = isNonInterleavedStereo ? abl[1].mData?.assumingMemoryBound(to: Float.self) : nil

            for i in 0..<frameCount {
                let elapsedSec = Double(baseElapsedSamples + Int64(i)) / validEngineRate
                let timelineSec = StemTransportClock.resolvePosition(snapshot: snap, elapsedSeconds: elapsedSec)
                let fileSec = timelineSec - startOffset

                var ramp: Float = 1.0
                if rt.fadeInRemaining > 0 {
                    ramp = Float(64 - rt.fadeInRemaining) / 64.0
                    rt.fadeInRemaining -= 1
                }

                guard fileSec >= effTrimIn, fileSec < effTrimOut else { continue }
                let fPos = fileSec * bufRate
                let idx = Int(fPos)
                guard idx >= 0, idx < totalFrames else { continue }

                let frac = Float(fPos - Double(idx))
                let sL = Self.sampleCatmullRom(srcL, idx, frac, totalFrames)
                let sR = srcR.map { Self.sampleCatmullRom($0, idx, frac, totalFrames) } ?? sL

                var env: Float = ramp
                if fileSec - effTrimIn < edgeFade {
                    env = min(env, Float((fileSec - effTrimIn) / edgeFade))
                }
                if effTrimOut - fileSec < edgeFade {
                    env = min(env, Float((effTrimOut - fileSec) / edgeFade))
                }

                let gain = env * polarity * clipGain
                if isNonInterleavedStereo {
                    out0[i] = sL * gain
                    out1?[i] = sR * gain
                } else if isInterleavedStereo {
                    out0[i * 2] = sL * gain
                    out0[i * 2 + 1] = sR * gain
                } else {
                    out0[i] = (sL + sR) * 0.5 * gain
                }
            }

            let endElapsed = baseElapsedSamples + Int64(frameCount)
            let endSec = StemTransportClock.resolvePosition(
                snapshot: snap,
                elapsedSeconds: Double(endElapsed) / validEngineRate
            )
            clock.reportRenderedPosition(seconds: endSec, elapsedSamples: endElapsed, generation: snap.generation)
            return noErr
        }
    }

    // MARK: - fullState 永続化

    override var fullState: [String: Any]? {
        get {
            var state = super.fullState ?? [:]
            lock.lock()
            state["ladyTapeVersion"] = 1
            if let path = _sourceURL?.path {
                state["filePath"] = path
            }
            state["startOffsetSeconds"] = _startOffsetSeconds
            state["trimInSeconds"] = _trimInSeconds
            state["trimOutSeconds"] = _trimOutSeconds
            state["phaseInverted"] = _phaseInverted
            state["clipGainDB"] = _clipGainDB
            lock.unlock()
            return state
        }
        set {
            super.fullState = newValue
            guard let state = newValue else { return }
            let savedOffset = (state["startOffsetSeconds"] as? NSNumber)?.doubleValue ?? 0
            let savedTrimIn = (state["trimInSeconds"] as? NSNumber)?.doubleValue ?? 0
            let savedTrimOut = (state["trimOutSeconds"] as? NSNumber)?.doubleValue ?? 0
            let savedPhase = (state["phaseInverted"] as? Bool)
                ?? ((state["phaseInverted"] as? NSNumber)?.boolValue ?? false)
            let savedClipGain = (state["clipGainDB"] as? NSNumber)?.floatValue ?? 0
            let savedPath = state["filePath"] as? String
            let cleanOffset = savedOffset.isFinite ? min(max(savedOffset, -3600), 3600) : 0

            if let savedPath, !savedPath.isEmpty {
                let url = URL(fileURLWithPath: savedPath).standardizedFileURL
                loadOrScheduleTake(
                    url: url,
                    startOffsetSeconds: cleanOffset,
                    trimInSeconds: savedTrimIn,
                    trimOutSeconds: savedTrimOut,
                    phaseInverted: savedPhase,
                    clipGainDB: savedClipGain
                )
            } else {
                lock.lock()
                loadGeneration &+= 1
                _sourceURL = nil
                _fileDuration = 0
                _startOffsetSeconds = cleanOffset
                _trimInSeconds = savedTrimIn.isFinite ? max(0, savedTrimIn) : 0
                _trimOutSeconds = savedTrimOut.isFinite ? max(0, savedTrimOut) : 0
                _phaseInverted = savedPhase
                _sourcePeakAmplitude = 0
                _clipGainEditedDuringLoad = true
                _pendingNormalizeTargetDB = nil
                storeClipGainLocked(savedClipGain)
                _isLoading = false
                _errorMessage = nil
                previewPyramid = nil
                previewFrames = 0
                rtBox.startOffsetBits.store(cleanOffset.bitPattern, ordering: .releasing)
                rtBox.trimInBits.store(_trimInSeconds.bitPattern, ordering: .releasing)
                rtBox.trimOutBits.store(_trimOutSeconds.bitPattern, ordering: .releasing)
                rtBox.phaseInverted.store(savedPhase ? 1 : 0, ordering: .releasing)
                _uiRevision &+= 1
                swapActiveBufferLocked(nil)
                lock.unlock()
            }
        }
    }

    // MARK: - Custom AU View（Compose FocusGroup / 別ウィンドウ表示用）

    override func supportedViewConfigurations(
        _ availableViewConfigurations: [AUAudioUnitViewConfiguration]
    ) -> IndexSet {
        IndexSet(integersIn: availableViewConfigurations.indices)
    }

    override func requestViewController(completionHandler: @escaping (NSViewController?) -> Void) {
        Task { @MainActor in
            let host = NSHostingController(rootView: ThemedRoot { LadyTapeView(tape: self) })
            host.sizingOptions = []
            host.preferredContentSize = Self.editorSize
            completionHandler(host)
        }
    }
}

// MARK: - 単体 AU ビュー（Compose の下段 Focus 等で開いたときのコンパクト波形パネル）

struct LadyTapeView: View {
    private static let refreshTimer = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()

    @Environment(\.creoTheme) private var theme
    @Environment(\.appLanguage) private var language
    let tape: LadyTape

    @State private var snap: LadyTape.Snapshot
    @State private var choosingFile = false

    init(tape: LadyTape) {
        self.tape = tape
        _snap = State(initialValue: tape.snapshot())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
            HStack(spacing: CreoUITokens.spacingS) {
                Label("Lady Tape", systemImage: "waveform")
                    .font(LadylandFont.bodyBold)
                    .foregroundColor(theme.brandPrimary)

                Text(snap.fileName ?? language.text("No audio file loaded", "音声ファイル未装填", "Keine Audiodatei"))
                    .font(LadylandFont.caption)
                    .foregroundColor(snap.fileName == nil ? theme.textTertiary : theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer()

                Button {
                    _ = tape.normalizeClipGain()
                    snap = tape.snapshot()
                } label: {
                    Text(String(format: "Norm -6dB (Clip %+.1f dB)", snap.clipGainDB))
                        .font(LadylandFont.captionNumber)
                }
                .controlSize(.small)
                .disabled(!snap.hasWaveform)

                Button {
                    tape.phaseInverted.toggle()
                    snap = tape.snapshot()
                } label: {
                    Text("Ø Phase")
                        .font(LadylandFont.caption.bold())
                        .foregroundColor(snap.phaseInverted ? theme.brandPrimary : theme.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                                .fill(snap.phaseInverted ? theme.brandPrimarySubtle : theme.surfaceBgSubtle)
                        )
                }
                .buttonStyle(.plain)

                Button(language.text("Load Audio…", "ファイル選択…", "Datei laden …")) {
                    choosingFile = true
                }
                .controlSize(.small)
            }

            if let err = snap.errorMessage {
                Text(err)
                    .font(LadylandFont.caption)
                    .foregroundColor(theme.semanticError)
            }

            GeometryReader { geo in
                let width = max(1, Int(geo.size.width))
                let dur = max(0.1, snap.fileDuration)
                let peaks = tape.waveformPeaks(
                    timelineStart: snap.startOffsetSeconds,
                    timelineEnd: snap.startOffsetSeconds + dur,
                    columns: width
                )
                Canvas { ctx, size in
                    let midY = size.height * 0.5
                    ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(theme.surfaceBgBase))
                    guard !peaks.highs.isEmpty else { return }
                    let colW = size.width / CGFloat(peaks.highs.count)
                    var path = Path()
                    for idx in peaks.highs.indices {
                        let hi = CGFloat(min(1, max(0, peaks.highs[idx])))
                        let lo = CGFloat(max(-1, min(0, peaks.lows[idx])))
                        let top = midY - hi * (size.height * 0.46)
                        let bottom = midY - lo * (size.height * 0.46)
                        let rect = CGRect(
                            x: CGFloat(idx) * colW,
                            y: top,
                            width: max(1, colW),
                            height: max(1, bottom - top)
                        )
                        path.addRect(rect)
                    }
                    ctx.fill(path, with: .color(theme.brandPrimary.opacity(0.8)))
                }
                .clipShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
                .overlay(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .strokeBorder(theme.surfaceBorder, lineWidth: 1)
                )
            }
            .frame(minHeight: 88)

            HStack(spacing: CreoUITokens.spacingM) {
                HStack(spacing: 4) {
                    Text("Offset:")
                        .font(LadylandFont.caption)
                        .foregroundColor(theme.textSecondary)
                    Text(String(format: "%+.1f ms", snap.startOffsetSeconds * 1000))
                        .font(LadylandFont.captionNumber)
                        .frame(width: 76, alignment: .trailing)
                    ForEach([-10.0, -1.0, 1.0, 10.0], id: \.self) { delta in
                        Button(delta > 0 ? "+\(Int(delta))ms" : "\(Int(delta))ms") {
                            tape.nudgeOffset(byMilliseconds: delta)
                            snap = tape.snapshot()
                        }
                        .controlSize(.mini)
                    }
                    Button("0") {
                        tape.startOffsetSeconds = 0
                        snap = tape.snapshot()
                    }
                    .controlSize(.mini)
                }

                Spacer()

                if snap.fileDuration > 0 {
                    Text(String(
                        format: "Trim: %.2fs – %.2fs / %.2fs",
                        snap.trimInSeconds,
                        snap.trimOutSeconds,
                        snap.fileDuration
                    ))
                    .font(LadylandFont.captionNumber)
                    .foregroundColor(theme.textSecondary)
                }
            }
        }
        .padding(CreoUITokens.spacingM)
        .background(theme.surfaceSurface)
        .onReceive(Self.refreshTimer) { _ in
            let latest = tape.snapshot()
            if latest != snap { snap = latest }
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.audio, .movie]) { result in
            if case .success(let url) = result {
                Task {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    try? await tape.loadFileAsync(at: url)
                    await MainActor.run { snap = tape.snapshot() }
                }
            }
        }
    }
}
