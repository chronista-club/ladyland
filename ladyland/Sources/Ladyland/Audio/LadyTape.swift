// Action: mem_1CiSW2faGLtUneqfUTJT5x（Design: design/24-produce-stem-deck.md）
//! 内蔵ステム音源 `Lady Tape`（各 Track 先頭 `AUAudioUnit`、`EngineRateFollowing` 対応）
//! および複数パート録音の一括割り当て計画 `StemBulkImporter`・単体エディタ `LadyTapeView`。

import AppKit
import AVFoundation
import CoreAudioKit
import CreoUI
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

// MARK: - セッション間高速切替用 LRU デコードキャッシュ（非 RT スレッド専用）

private final class LadyTapeBufferCache: @unchecked Sendable {
    static let shared = LadyTapeBufferCache()

    struct Key: Hashable {
        let path: String
        let rateBits: UInt64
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
    private var totalBytes: Int = 0
    private let maxEntries = 32
    private let maxBytes = 1_536 * 1024 * 1024 // 約 1.5 GB 上限

    static func makeKey(url: URL, rate: Double) -> Key? {
        let std = url.standardizedFileURL
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: std.path) else {
            return nil
        }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let mtimeNs = Int64((mtime * 1_000_000_000).rounded())
        return Key(path: std.path, rateBits: rate.bitPattern, fileSize: size, mtimeNanoseconds: mtimeNs)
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
}

// MARK: - RT ボックス（ロックなし・ARC 解放なし）

private final class LadyTapeRTBox: @unchecked Sendable {
    let clockAddr = Atomic<UInt>(0)
    let bufferAddr = Atomic<UInt>(0)
    let bufferGen = Atomic<UInt64>(0)
    let rtAckBufferGen = Atomic<UInt64>(0)
    let engineRateBits = Atomic<UInt64>(Double(44_100).bitPattern)
    let startOffsetBits = Atomic<UInt64>(Double(0).bitPattern)
    let trimInBits = Atomic<UInt64>(Double(0).bitPattern)
    let trimOutBits = Atomic<UInt64>(Double(0).bitPattern)
    let phaseInverted = Atomic<UInt64>(0)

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
    /// トリム境界のクリック防止マイクロフェード秒数（3ms）
    static let trimEdgeFadeSeconds: Double = 0.003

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

    struct Snapshot: Equatable {
        var sourceURL: URL?
        var fileName: String?
        var fileDuration: Double
        var startOffsetSeconds: Double
        var trimInSeconds: Double
        var trimOutSeconds: Double
        var phaseInverted: Bool
        var isLoading: Bool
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
    private var activeBufferWriteGen: UInt64 = 0
    private var retiredBuffers: [(gen: UInt64, buffer: MultiSourceBuffer)] = []
    private var loadGeneration: UInt64 = 0

    private var _sourceURL: URL?
    private var _fileDuration: Double = 0
    private var _startOffsetSeconds: Double = 0
    private var _trimInSeconds: Double = 0
    private var _trimOutSeconds: Double = 0
    private var _phaseInverted: Bool = false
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
        let tree = AUParameterTree.createTree(withChildren: [offsetParam, phaseParam])
        tree.implementorValueObserver = { [weak self] param, value in
            guard let self else { return }
            switch param.address {
            case 0: self.startOffsetSeconds = Double(value) / 1000.0
            case 1: self.phaseInverted = value >= 0.5
            default: break
            }
        }
        tree.implementorValueProvider = { [weak self] param in
            guard let self else { return 0 }
            switch param.address {
            case 0: return AUValue(self.startOffsetSeconds * 1000.0)
            case 1: return self.phaseInverted ? 1 : 0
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

    // MARK: - EngineRateFollowing

    func silenceForRateChange() {
        lock.lock()
        swapActiveBufferLocked(nil)
        lock.unlock()
    }

    func refreshEngineRate() {
        let nextRate = outputBus.format.sampleRate
        guard nextRate > 0 else { return }
        lock.lock()
        rtBox.engineRateBits.store(nextRate.bitPattern, ordering: .releasing)
        let previousRate = currentEngineRate
        let currentBufRate = activeBuffer?.rate
        let url = _sourceURL
        currentEngineRate = nextRate
        let needsReload = url != nil && (activeBuffer == nil || currentBufRate != nextRate || previousRate != nextRate)
        if !needsReload {
            lock.unlock()
            return
        }
        loadGeneration &+= 1
        let gen = loadGeneration
        _isLoading = true
        _uiRevision &+= 1
        lock.unlock()

        guard let url else { return }
        // 短尺・オフライン検証、または非メインスレッドでは同期変換し、UI スレッド上の大容量ファイルだけ裏で変換する
        let fileBytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if !Thread.isMainThread || fileBytes < 16 * 1024 * 1024 {
            if let buffer = try? Self.decodeAudio(at: url, rate: nextRate) {
                commitReloadedBuffer(buffer, rate: nextRate, expectedGeneration: gen)
            } else {
                lock.lock()
                if loadGeneration == gen {
                    _isLoading = false
                    _uiRevision &+= 1
                }
                lock.unlock()
            }
        } else {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                do {
                    let buffer = try Self.decodeAudio(at: url, rate: nextRate)
                    self.commitReloadedBuffer(buffer, rate: nextRate, expectedGeneration: gen)
                } catch {
                    self.lock.lock()
                    if self.loadGeneration == gen {
                        self._isLoading = false
                        self._errorMessage = error.localizedDescription
                        self._uiRevision &+= 1
                    }
                    self.lock.unlock()
                }
            }
        }
    }

    private func commitReloadedBuffer(_ buffer: MultiSourceBuffer, rate: Double, expectedGeneration: UInt64) {
        lock.lock()
        guard loadGeneration == expectedGeneration, currentEngineRate == rate else {
            lock.unlock()
            return
        }
        _fileDuration = buffer.duration
        if _trimOutSeconds <= 0 || _trimOutSeconds > buffer.duration {
            _trimOutSeconds = buffer.duration
        }
        _trimInSeconds = min(max(0, _trimInSeconds), max(0, _trimOutSeconds - 0.005))
        rtBox.trimInBits.store(_trimInSeconds.bitPattern, ordering: .releasing)
        rtBox.trimOutBits.store(_trimOutSeconds.bitPattern, ordering: .releasing)
        _isLoading = false
        _errorMessage = nil
        _uiRevision &+= 1
        swapActiveBufferLocked(buffer)
        lock.unlock()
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
        return Snapshot(
            sourceURL: _sourceURL,
            fileName: _sourceURL?.lastPathComponent,
            fileDuration: _fileDuration,
            startOffsetSeconds: _startOffsetSeconds,
            trimInSeconds: _trimInSeconds,
            trimOutSeconds: _trimOutSeconds,
            phaseInverted: _phaseInverted,
            isLoading: _isLoading,
            errorMessage: _errorMessage,
            revision: _uiRevision
        )
    }

    /// タイムライン区間 `[timelineStart, timelineEnd)` に対応する波形ピーク列を返す（ロック外で高速抽出）
    func waveformPeaks(timelineStart: Double, timelineEnd: Double, columns: Int) -> LadySampler.PeakEnvelope {
        lock.lock()
        let buffer = activeBuffer
        let offset = _startOffsetSeconds
        lock.unlock()
        guard let buffer, columns > 0, timelineEnd > timelineStart else {
            return LadySampler.PeakEnvelope(lows: [], highs: [])
        }
        return buffer.waveformPeaks(
            startSeconds: timelineStart - offset,
            endSeconds: timelineEnd - offset,
            columns: columns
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
        _isLoading = false
        _errorMessage = nil
        rtBox.startOffsetBits.store(Double(0).bitPattern, ordering: .releasing)
        rtBox.trimInBits.store(Double(0).bitPattern, ordering: .releasing)
        rtBox.trimOutBits.store(Double(0).bitPattern, ordering: .releasing)
        rtBox.phaseInverted.store(0, ordering: .releasing)
        _uiRevision &+= 1
        swapActiveBufferLocked(nil)
        lock.unlock()
        fireStateChangedNow()
    }

    /// セッション切替時に 1 トラック分のリールと編集値を一括適用する（LRU キャッシュヒット時は < 1ms）
    func applyTake(
        url: URL?,
        startOffsetSeconds: Double,
        trimInSeconds: Double,
        trimOutSeconds: Double,
        phaseInverted: Bool
    ) {
        guard let rawURL = url else {
            unloadFile()
            return
        }
        let stdURL = rawURL.standardizedFileURL
        let rate = max(8_000, outputBus.format.sampleRate)
        let cleanOffset = startOffsetSeconds.isFinite ? min(max(startOffsetSeconds, -3600), 3600) : 0

        // 既に同一 URL が現エンジンレートで載っているならデコードもバッファ差し替えも不要
        lock.lock()
        if _sourceURL == stdURL, let existing = activeBuffer, existing.rate == rate {
            let resolvedOut = (trimOutSeconds.isFinite && trimOutSeconds > 0 && trimOutSeconds <= existing.duration)
                ? trimOutSeconds : existing.duration
            let resolvedIn = trimInSeconds.isFinite
                ? min(max(0, trimInSeconds), max(0, resolvedOut - 0.005)) : 0
            _startOffsetSeconds = cleanOffset
            _trimInSeconds = resolvedIn
            _trimOutSeconds = resolvedOut
            _phaseInverted = phaseInverted
            _isLoading = false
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

        if FileManager.default.fileExists(atPath: stdURL.path),
           let buffer = try? Self.decodeAudio(at: stdURL, rate: rate)
        {
            let resolvedOut = (trimOutSeconds.isFinite && trimOutSeconds > 0 && trimOutSeconds <= buffer.duration)
                ? trimOutSeconds : buffer.duration
            let resolvedIn = trimInSeconds.isFinite
                ? min(max(0, trimInSeconds), max(0, resolvedOut - 0.005)) : 0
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
            _isLoading = false
            _errorMessage = nil
            rtBox.startOffsetBits.store(cleanOffset.bitPattern, ordering: .releasing)
            rtBox.trimInBits.store(resolvedIn.bitPattern, ordering: .releasing)
            rtBox.trimOutBits.store(resolvedOut.bitPattern, ordering: .releasing)
            rtBox.phaseInverted.store(phaseInverted ? 1 : 0, ordering: .releasing)
            _uiRevision &+= 1
            swapActiveBufferLocked(buffer)
            lock.unlock()
        } else {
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
            _isLoading = false
            _errorMessage = "ファイルが見つかりません: \(stdURL.lastPathComponent)"
            rtBox.startOffsetBits.store(cleanOffset.bitPattern, ordering: .releasing)
            rtBox.trimInBits.store(cleanIn.bitPattern, ordering: .releasing)
            rtBox.trimOutBits.store(cleanOut.bitPattern, ordering: .releasing)
            rtBox.phaseInverted.store(phaseInverted ? 1 : 0, ordering: .releasing)
            _uiRevision &+= 1
            swapActiveBufferLocked(nil)
            lock.unlock()
        }
        fireStateChangedNow()
    }

    /// 同期ファイルロード（テスト・小ファイル・復元用）
    func loadFile(at url: URL, preservingEdits: Bool = false) throws {
        let stdURL = url.standardizedFileURL
        let rate = max(8_000, outputBus.format.sampleRate)
        let buffer = try Self.decodeAudio(at: stdURL, rate: rate)

        lock.lock()
        loadGeneration &+= 1
        currentEngineRate = rate
        rtBox.engineRateBits.store(rate.bitPattern, ordering: .releasing)
        _sourceURL = stdURL
        _fileDuration = buffer.duration
        _isLoading = false
        _errorMessage = nil
        if !preservingEdits {
            _startOffsetSeconds = 0
            _trimInSeconds = 0
            _trimOutSeconds = buffer.duration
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

    /// 非同期ファイルロード（UI ドロップ時にメインスレッド・協調プールを止めない）
    func loadFileAsync(at url: URL) async throws {
        let stdURL = url.standardizedFileURL
        let (rate, expectedGen) = beginAsyncLoad(url: stdURL)
        do {
            let buffer = try await Self.decodeAudioAsync(at: stdURL, rate: rate)
            let applied = finishAsyncLoadSuccess(buffer: buffer, rate: rate, expectedGen: expectedGen)
            if applied { fireStateChangedNow() }
        } catch {
            finishAsyncLoadFailure(error: error, expectedGen: expectedGen)
            throw error
        }
    }

    private func beginAsyncLoad(url: URL) -> (rate: Double, gen: UInt64) {
        lock.withLock {
            let r = max(8_000, outputBus.format.sampleRate)
            currentEngineRate = r
            loadGeneration &+= 1
            _sourceURL = url
            _isLoading = true
            _errorMessage = nil
            _uiRevision &+= 1
            return (r, loadGeneration)
        }
    }

    private func finishAsyncLoadSuccess(buffer: MultiSourceBuffer, rate: Double, expectedGen: UInt64) -> Bool {
        lock.withLock {
            guard loadGeneration == expectedGen else { return false }
            rtBox.engineRateBits.store(rate.bitPattern, ordering: .releasing)
            _fileDuration = buffer.duration
            _startOffsetSeconds = 0
            _trimInSeconds = 0
            _trimOutSeconds = buffer.duration
            rtBox.startOffsetBits.store(Double(0).bitPattern, ordering: .releasing)
            rtBox.trimInBits.store(Double(0).bitPattern, ordering: .releasing)
            rtBox.trimOutBits.store(buffer.duration.bitPattern, ordering: .releasing)
            _isLoading = false
            _errorMessage = nil
            _uiRevision &+= 1
            swapActiveBufferLocked(buffer)
            return true
        }
    }

    private func finishAsyncLoadFailure(error: Error, expectedGen: UInt64) {
        lock.withLock {
            if loadGeneration == expectedGen {
                _isLoading = false
                _errorMessage = error.localizedDescription
                _uiRevision &+= 1
            }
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

    // MARK: - 音声 / 動画デコード（WAV / AIFF / M4A / CAF / MOV / MP4）

    static func decodeAudioAsync(at url: URL, rate: Double) async throws -> MultiSourceBuffer {
        let cacheKey = LadyTapeBufferCache.makeKey(url: url, rate: rate)
        if let cached = LadyTapeBufferCache.shared.lookup(cacheKey) {
            return cached
        }
        let ext = url.pathExtension.lowercased()
        let isVideoContainer = ext == "mov" || ext == "mp4" || ext == "m4v"
        if !isVideoContainer {
            if let direct = try? await Task.detached(priority: .userInitiated, operation: {
                try LadyMultiSampler.load(url: url, rate: rate)
            }).value {
                LadyTapeBufferCache.shared.insert(direct, for: cacheKey)
                return direct
            }
        }
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let cmDuration = try await asset.load(.duration)
        let secs = CMTimeGetSeconds(cmDuration)
        let durationSeconds = secs.isFinite ? max(0, secs) : 0
        guard let audioTrack = tracks.first else {
            throw TapeError.unreadableAudioTrack(url.lastPathComponent)
        }
        let decoded = try await Task.detached(priority: .userInitiated) {
            try readPCMFromAssetTrack(asset: asset, audioTrack: audioTrack, durationSeconds: durationSeconds, rate: rate, fileName: url.lastPathComponent)
        }.value
        LadyTapeBufferCache.shared.insert(decoded, for: cacheKey)
        return decoded
    }

    static func decodeAudio(at url: URL, rate: Double) throws -> MultiSourceBuffer {
        let cacheKey = LadyTapeBufferCache.makeKey(url: url, rate: rate)
        if let cached = LadyTapeBufferCache.shared.lookup(cacheKey) {
            return cached
        }
        let ext = url.pathExtension.lowercased()
        let isVideoContainer = ext == "mov" || ext == "mp4" || ext == "m4v"
        if !isVideoContainer {
            if let direct = try? LadyMultiSampler.load(url: url, rate: rate) {
                LadyTapeBufferCache.shared.insert(direct, for: cacheKey)
                return direct
            }
        }
        let decoded = try loadFromAVAssetSync(url: url, rate: rate)
        LadyTapeBufferCache.shared.insert(decoded, for: cacheKey)
        return decoded
    }

    /// 同期フォールバック（専用 OS スレッドで分離し、Swift 協調スレッドプールの枯渇を起こさない）
    private static func loadFromAVAssetSync(url: URL, rate: Double) throws -> MultiSourceBuffer {
        let semaphore = DispatchSemaphore(value: 0)
        final class ResultBox: @unchecked Sendable {
            var result: Result<MultiSourceBuffer, Error>?
        }
        let box = ResultBox()
        let asset = AVURLAsset(url: url)
        Task.detached(priority: .userInitiated) {
            do {
                let tracks = try await asset.loadTracks(withMediaType: .audio)
                let cmDuration = try await asset.load(.duration)
                let secs = CMTimeGetSeconds(cmDuration)
                let durationSeconds = secs.isFinite ? max(0, secs) : 0
                guard let audioTrack = tracks.first else {
                    throw TapeError.unreadableAudioTrack(url.lastPathComponent)
                }
                let buf = try readPCMFromAssetTrack(
                    asset: asset,
                    audioTrack: audioTrack,
                    durationSeconds: durationSeconds,
                    rate: rate,
                    fileName: url.lastPathComponent
                )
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
        return MultiSourceBuffer(left: leftSamples, right: rightSamples, rate: rate)
    }

    // MARK: - RT レンダリング（ゼロロック・ゼロ確保・ゼロ ARC）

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

            guard rawBufAddr != 0,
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

            let duration = buf.duration
            let effTrimIn = max(0, trimIn)
            let effTrimOut = trimOut > 0 ? min(duration, trimOut) : duration
            guard effTrimOut > effTrimIn else { return noErr }

            let srcL = buf.left
            let srcR = buf.rightOrLeft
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
                let nextIdx = min(idx + 1, totalFrames - 1)
                let sL = srcL[idx] + (srcL[nextIdx] - srcL[idx]) * frac
                let sR = srcR[idx] + (srcR[nextIdx] - srcR[idx]) * frac

                var env: Float = ramp
                if fileSec - effTrimIn < edgeFade {
                    env = min(env, Float((fileSec - effTrimIn) / edgeFade))
                }
                if effTrimOut - fileSec < edgeFade {
                    env = min(env, Float((effTrimOut - fileSec) / edgeFade))
                }

                let gain = env * polarity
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
            let savedPath = state["filePath"] as? String

            lock.lock()
            _startOffsetSeconds = savedOffset.isFinite ? savedOffset : 0
            _trimInSeconds = savedTrimIn.isFinite ? max(0, savedTrimIn) : 0
            _trimOutSeconds = savedTrimOut.isFinite ? max(0, savedTrimOut) : 0
            _phaseInverted = savedPhase
            rtBox.startOffsetBits.store(_startOffsetSeconds.bitPattern, ordering: .releasing)
            rtBox.trimInBits.store(_trimInSeconds.bitPattern, ordering: .releasing)
            rtBox.trimOutBits.store(_trimOutSeconds.bitPattern, ordering: .releasing)
            rtBox.phaseInverted.store(_phaseInverted ? 1 : 0, ordering: .releasing)
            _uiRevision &+= 1
            lock.unlock()

            if let savedPath, !savedPath.isEmpty {
                let url = URL(fileURLWithPath: savedPath)
                if FileManager.default.fileExists(atPath: url.path) {
                    try? loadFile(at: url, preservingEdits: true)
                } else {
                    lock.lock()
                    _sourceURL = url
                    _errorMessage = "ファイルが見つかりません: \(url.lastPathComponent)"
                    _uiRevision &+= 1
                    lock.unlock()
                }
            } else {
                lock.lock()
                _sourceURL = nil
                _fileDuration = 0
                _isLoading = false
                _errorMessage = nil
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
        .onReceive(Timer.publish(every: 0.2, on: .main, in: .common).autoconnect()) { _ in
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
