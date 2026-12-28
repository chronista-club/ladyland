//! **Finger Sampler 50**（`'ldms'`）— FGDP-50 を物理コントローラにした SP-303 流の
//! 汎用マルチサンプラー（Blueprint `mem_1CiF7JLK7NsyHCUnp4woMU`、design/16）。
//!
//! 8 パッドの `LadySampler`（`'ldsp'`）とは別物で、あちらは一切触らない。
//!
//! ## 3 つのスレッドと持ち物
//!
//! | スレッド | 触るもの |
//! |---|---|
//! | render / CoreMIDI | **C++ 核（`LLMultiSampler`）だけ**。確保・ロック・ログなし |
//! | 制御スレッド | 核の制御リングを読み、`SP303Flow` を回して効果を実行する |
//! | main / ホスト | 読み込み・永続化・UI。ホスト側の状態は `lock` で守る |
//!
//! ## 不変条件: ソースは常にエンジンレートに変換済み
//!
//! `LadySampler` と同じ。レートが変わったら全ソースを外し（無音）、作り直してから戻す。
//! Zone のスライスは**秒**で持ち、核に渡すときにいまのレートでフレームへ直す。
//! 複数 Zone は同じソース（記述子 1 つ）を共有する — 26 パッドに切り出しても複製しない。

import AVFoundation
import os
import AppKit
import BuiltinDSP
import CoreMIDI
import Foundation
import Lpd8Kit
import SwiftUI

/// 変換済みのソース（ホスト所有）。核へは `descriptor` のポインタだけを渡す。
/// 差し替え後も核の柵（`LLMSFence`）が通るまで解放しない
final class MultiSourceBuffer: @unchecked Sendable {
    let left: UnsafeMutablePointer<Float>
    /// nil = mono（核には left と同じポインタを渡す）
    let right: UnsafeMutablePointer<Float>?
    private(set) var frames: Int
    let capacity: Int
    let rate: Double
    let descriptor: UnsafeMutablePointer<LLMSSource>
    /// 波形表示用の min/max の段（`commit` で 1 回だけ作り、以後不変）
    private(set) var peakPyramid: SourcePeakPyramid?

    init(capacity: Int, stereo: Bool, rate: Double) {
        self.capacity = max(1, capacity)
        left = .allocate(capacity: self.capacity)
        left.initialize(repeating: 0, count: self.capacity)
        if stereo {
            let r = UnsafeMutablePointer<Float>.allocate(capacity: self.capacity)
            r.initialize(repeating: 0, count: self.capacity)
            right = r
        } else {
            right = nil
        }
        frames = 0
        self.rate = rate
        descriptor = .allocate(capacity: 1)
        descriptor.initialize(to: LLMSSource(left: left, right: right ?? left, frames: 0))
    }

    /// 長尺ストリーム読み込み用（全領域の事前ゼロ埋めを省略し、`commit` 時に末尾余剰分のみゼロ埋めする）
    init(uninitializedCapacity: Int, stereo: Bool, rate: Double) {
        self.capacity = max(1, uninitializedCapacity)
        left = .allocate(capacity: self.capacity)
        right = stereo ? .allocate(capacity: self.capacity) : nil
        frames = 0
        self.rate = rate
        descriptor = .allocate(capacity: 1)
        descriptor.initialize(to: LLMSSource(left: left, right: right ?? left, frames: 0))
    }

    convenience init(left: [Float], right: [Float]?, rate: Double) {
        self.init(uninitializedCapacity: left.count, stereo: right != nil, rate: rate)
        if !left.isEmpty {
            left.withUnsafeBufferPointer { self.left.initialize(from: $0.baseAddress!, count: $0.count) }
        }
        if let right, let target = self.right {
            let copyCount = min(right.count, left.count)
            if copyCount > 0 {
                right.withUnsafeBufferPointer { target.initialize(from: $0.baseAddress!, count: copyCount) }
            }
            if copyCount < left.count {
                (target + copyCount).initialize(repeating: 0, count: left.count - copyCount)
            }
        }
        commit(frames: left.count)
    }

    /// 書き終えた長さを確定する（核へ渡す前に 1 回だけ。ディスクキャッシュ済みのピーク段があれば再スキャンを省略）
    func commit(frames: Int, precomputedPeaks: SourcePeakPyramid? = nil) {
        let clamped = min(max(0, frames), capacity)
        if clamped < capacity {
            (left + clamped).initialize(repeating: 0, count: capacity - clamped)
            if let right {
                (right + clamped).initialize(repeating: 0, count: capacity - clamped)
            }
        }
        self.frames = clamped
        descriptor.pointee.frames = Int64(self.frames)
        peakPyramid = precomputedPeaks ?? SourcePeakPyramid(left: left, right: right, frames: self.frames)
    }

    var isStereo: Bool { right != nil }
    var rightOrLeft: UnsafeMutablePointer<Float> { right ?? left }
    var duration: Double { rate > 0 ? Double(frames) / rate : 0 }

    deinit {
        left.deallocate()
        right?.deallocate()
        descriptor.deallocate()
    }
}

final class LadyMultiSampler: AUAudioUnit, EngineRateFollowing, RenderMetered, @unchecked Sendable {
    static let componentSubType: OSType = 0x6C646D73  // 'ldms'
    static let componentManufacturer: OSType = 0x4348524E  // 'CHRN'
    static let displayName = "Finger Sampler 50"

    /// 再サンプリングの最長（秒）。キャプチャバッファはこの長さで先に確保する
    static let maxResampleSeconds = 60.0
    /// 再サンプリングのオートスタート閾値（最初の発音で録り始める）
    static let resampleThreshold: Float = 0.0005

    let kernel: OpaquePointer
    private let bus: AUAudioUnitBus
    private var buses: AUAudioUnitBusArray!
    private var parameters: AUParameterTree!

    // MARK: ホスト側の状態（lock で守る。RT からは触らない）

    private let lock = NSLock()
    private struct LoadedSource {
        let key: String
        let name: String
        /// nil = 作り直し中（鳴らない）
        var buffer: MultiSourceBuffer?
        var envelope: LadySampler.PeakEnvelope
    }
    private var sources = [LoadedSource?](repeating: nil, count: Int(LLMSMaxSources))
    private var zones: [MultiZone] = []
    private var flow = SP303Flow()
    private var engineRate: Double = 44100
    private var sessionSourceKey: String?
    /// 波形の選択（秒）
    private var selection: (start: Double, end: Double)?
    /// 選択が無いときの A1 試聴の開始位置（秒）
    private var seekSecondsStorage: Double = 0
    /// 開いているセッションの中身が変わるたびに進む（波形を描き直す合図）
    private var sessionGeneration = 0
    /// セッションを開く / 復元するたびに進む（ズーム窓を全体表示へ戻す合図。レート変更の作り直しでは進めない）
    private var sessionOpenCount = 0
    private var retired: [(fence: UInt64, buffer: MultiSourceBuffer)] = []
    private typealias Capture = (left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, capacity: Int)
    private var capture: Capture?
    /// 柵が通らないうちに手放したキャプチャバッファ（`collectGarbage` が柵を見て解放する）
    private var retiredCaptures: [(fence: UInt64, capture: Capture)] = []
    private var pendingResampleKey: String?
    private var observedFocusRevision: UInt64 = 0
    private var localControlOn = true
    private var pendingLegacyPre113MapMigration = false
    private var heldNotes = Set<UInt8>()
    /// 割当後に鳴らし直したノート。ゲートを通った Note Off が再発音より先にボイスへ
    /// 届いていても、制御リングで Note Off を読んだら改めて離す
    private var retriggeredNotes = Set<UInt8>()
    private var lastChannel: UInt8 = 9
    private var drainedAt: UInt64 = 0
    private var controlRunning = false
    private var controlThread: Thread?
    private let wake = DispatchSemaphore(value: 0)

    /// 再サンプリング / Bounce の書き出し先（Workspace ごと — design/22。テストで差し替える）。
    /// main が書き、制御スレッドが読む。⚠️ `lock` とは**別のロック** — `finishResample` は `lock` を
    /// 握ったままここを読むので、同じ非再帰ロックを取ると自己デッドロックする
    private let samplesDirectoryStorage = OSAllocatedUnfairLock<URL>(
        initialState: MultiSamplerWAV.defaultSamplesDirectory)
    var samplesDirectory: URL {
        get { samplesDirectoryStorage.withLock { $0 } }
        set { samplesDirectoryStorage.withLock { $0 = newValue } }
    }
    /// Workspace 所持のセッション録音の置き場（音源メニューの一覧と取り込み先）。ロックの扱いは `samplesDirectory` と同じ
    private let sessionsDirectoryStorage = OSAllocatedUnfairLock<URL>(
        initialState: MultiSamplerWAV.defaultSessionsDirectory)
    var sessionsDirectory: URL {
        get { sessionsDirectoryStorage.withLock { $0 } }
        set { sessionsDirectoryStorage.withLock { $0 = newValue } }
    }
    private var markSnapStorage: MarkSnap = .zeroCross
    /// A2 MARK の頭出し補正（UI が書き、制御スレッドが読む）
    var markSnap: MarkSnap {
        get { lock.lock(); defer { lock.unlock() }; return markSnapStorage }
        set { lock.lock(); markSnapStorage = newValue; lock.unlock() }
    }
    // ⚠️ コールバックは main が差し替え、制御スレッドが読む — クロージャ（2 語）を素で持つと
    // 読み書きが裂ける。`lock` で守り、呼ぶときはロックの外で取り出した値を呼ぶ
    // （呼び出し箇所はすべてロック外。NSLock は再入できない）
    private var onStateChangedStorage: (() -> Void)?
    private var onTransportStorage: ((FlowTransportAction) -> Void)?
    /// `.transport` 通知の追い越し防止（ロック順は常に `transportDeliveryLock -> lock` の単方向のみ）
    private let transportDeliveryLock = NSLock()
    private var onLocalControlChangedStorage: ((Bool) -> Void)?
    private var fgdpOutputStorage: ([UInt8]) -> Bool = LadyMultiSampler.sendToFingerDrumPad

    /// 保存の節目をホストへ知らせる（`fullState` を取り直してもらう）
    var onStateChanged: (() -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return onStateChangedStorage }
        set { lock.lock(); onStateChangedStorage = newValue; lock.unlock() }
    }
    /// Slice B（Drum Pad Orbits）が購読する A4–A7 のトランスポート
    var onTransport: ((FlowTransportAction) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return onTransportStorage }
        set { lock.lock(); onTransportStorage = newValue; lock.unlock() }
    }
    /// 手動で Local Control を切り替えた結果をホスト（AppState）へ知らせる
    var onLocalControlChanged: ((Bool) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return onLocalControlChangedStorage }
        set { lock.lock(); onLocalControlChangedStorage = newValue; lock.unlock() }
    }
    /// FGDP-50 への送信口（既定は CoreMIDI の `"Finger Drum Pad"` 宛。テストで差し替える）
    var fgdpOutput: ([UInt8]) -> Bool {
        get { lock.lock(); defer { lock.unlock() }; return fgdpOutputStorage }
        set { lock.lock(); fgdpOutputStorage = newValue; lock.unlock() }
    }

    enum MarkSnap: String, CaseIterable, Sendable {
        case off, zeroCross, transient
    }

    enum Failure: Error, Equatable {
        case noSource, noFreeSourceSlot, noZone, nothingCaptured
    }

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        bus = try AUAudioUnitBus(format: AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!)
        kernel = LLMSCreate()!
        try super.init(componentDescription: componentDescription, options: options)
        buses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [bus])
        let children = MultiZone.Knob.allCases.map { knob -> AUParameter in
            AUParameterTree.createParameter(
                withIdentifier: knob.identifier, name: knob.title,
                address: AUParameterAddress(knob.rawValue),
                min: knob.range.lowerBound, max: knob.range.upperBound,
                unit: knob.unit, unitName: nil,
                flags: [.flag_IsReadable, .flag_IsWritable],
                valueStrings: nil, dependentParameters: nil)
        }
        parameters = AUParameterTree.createTree(withChildren: children)
        let pointer = kernel
        // ⚠️ ホスト自動化は RT から呼ぶことがある — 核の atomic へ書くだけ
        parameters.implementorValueObserver = { parameter, value in
            LLMSSetFocusParam(pointer, UInt32(parameter.address), value)
        }
        parameters.implementorValueProvider = { parameter in
            LLMSFocusParam(pointer, UInt32(parameter.address))
        }
        lock.lock()
        applyRolesLocked()
        applyGateLocked()
        lock.unlock()
    }

    deinit {
        lock.lock()
        controlRunning = false
        let pending = capture
        capture = nil
        let retiredCaptures = self.retiredCaptures
        self.retiredCaptures = []
        lock.unlock()
        for entry in retiredCaptures { entry.capture.left.deallocate(); entry.capture.right.deallocate() }
        wake.signal()
        LLMSDestroy(kernel)
        pending?.left.deallocate()
        pending?.right.deallocate()
    }

    override var outputBusses: AUAudioUnitBusArray { buses }
    override var parameterTree: AUParameterTree? {
        get { parameters }
        set { /* 8 つの CTRL つまみは固定 */ }
    }

    override func deallocateRenderResources() {
        // render が止まる前に、鳴っているもの・試聴・録音を止める
        LLMSSilence(kernel)
        LLMSAuditionStop(kernel)
        _ = LLMSCaptureDisarm(kernel)
        lock.lock()
        flow.auditionStopped()
        lock.unlock()
        super.deallocateRenderResources()
    }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        refreshEngineRate()
        startControlThread()
    }

    // MARK: - RT の入口（核へ直結）

    override var scheduleMIDIEventBlock: AUScheduleMIDIEventBlock? {
        let pointer = kernel
        let semaphore = wake
        return { time, _, count, bytes in
            LLMSMIDI(pointer, time, UInt32(clamping: count), bytes)
            semaphore.signal()  // 制御スレッドを起こす（確保なし）
        }
    }

    /// ゲート・制御リングを通さずボイスへ直接送る（シーケンサー再生用。
    /// `Pad Learn` や `waitingPadForChop` / `waitingPadForResample` / `FLOW` 操作子を誤発火させない）
    func sendDirectMIDI(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        bytes.withUnsafeBufferPointer { ptr in
            LLMSMIDIDirect(kernel, AUEventSampleTimeImmediate, UInt32(clamping: ptr.count), ptr.baseAddress)
        }
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let pointer = kernel
        let metering: Int32 = RenderMetering.enabled ? 1 : 0
        return { _, timestamp, frames, _, output, events, _ in
            LLMSRender(pointer, frames, output, timestamp.pointee.mSampleTime, events, metering)
        }
    }

    // MARK: - エンジンレート

    func silenceForRateChange() {
        LLMSSilence(kernel)
        LLMSAuditionStop(kernel)
    }

    func refreshEngineRate() { applyEngineRate(bus.format.sampleRate) }

    /// レートが変わったら全ソースを外して（無音）作り直す。Zone はフレームを引き直す
    func applyEngineRate(_ rate: Double) {
        guard rate > 0 else { return }
        lock.lock()
        guard rate != engineRate else { lock.unlock(); return }
        engineRate = rate
        LLMSSetRate(kernel, rate)
        LLMSAuditionStop(kernel)
        var keys: [String] = []
        for slot in sources.indices {
            guard let source = sources[slot] else { continue }
            keys.append(source.key)
            if let buffer = source.buffer {
                LLMSSetSource(kernel, Int32(slot), nil)
                retired.append((LLMSFence(kernel), buffer))
            }
            sources[slot]?.buffer = nil
        }
        flow.auditionStopped()
        publishZonesLocked()
        lock.unlock()
        NSLog("multisampler: エンジン %.0f Hz — ソース %d 本を作り直す（それまで鳴らない）", rate, keys.count)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            for key in keys {
                guard let self else { return }
                guard self.currentRate == rate else { return }
                do {
                    let buffer = try Self.prepare(key: key, rate: rate)
                    self.install(key: key, buffer: buffer, rate: rate)
                } catch {
                    NSLog("multisampler: ⚠️ %@ の作り直しに失敗 — %@", key, error.localizedDescription)
                }
            }
        }
    }

    var currentRate: Double {
        lock.lock(); defer { lock.unlock() }
        return engineRate
    }

    // MARK: - ソースの読み込み

    /// キーからエンジンレートのバッファを作る（内蔵キットは合成、ファイルは変換）
    static func prepare(key: String, rate: Double) throws -> MultiSourceBuffer {
        if let name = MultiSourceKey.starterName(key), let voice = MultiStarterKit.Voice(rawValue: name) {
            return MultiSourceBuffer(left: MultiStarterKit.render(voice, rate: rate), right: nil, rate: rate)
        }
        guard let url = URL(string: key) else { throw Failure.noSource }
        return try load(url: url, rate: rate)
    }

    /// ファイルをエンジンレートの Float32（mono / stereo）へ変換する。
    /// ⚠️ 長尺（30 分超）を想定して**ファイルから少しずつ読み、変換先へ直接書く**（全体の複製を作らない）
    static func load(url: URL, rate: Double) throws -> MultiSourceBuffer {
        let file = try AVAudioFile(forReading: url)
        let source = file.processingFormat
        let channels = AVAudioChannelCount(min(2, max(1, Int(source.channelCount))))
        let stereo = channels == 2
        let length = Int(file.length)
        let estimate = Int((Double(length) * rate / source.sampleRate).rounded(.up)) + 8192
        let buffer = MultiSourceBuffer(capacity: estimate, stereo: stereo, rate: rate)
        guard length > 0 else { buffer.commit(frames: 0); return buffer }
        let chunk: AVAudioFrameCount = 32768
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: chunk),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                         channels: channels, interleaved: false),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: chunk * 2 + 4096)
        else { throw LadySampler.SamplerError.bufferAllocation }

        var written = 0
        // 3ch 以上は先頭 2ch を L/R として使う
        func append(_ pcm: AVAudioPCMBuffer) {
            guard let data = pcm.floatChannelData else { return }
            let count = min(Int(pcm.frameLength), buffer.capacity - written)
            guard count > 0 else { return }
            (buffer.left + written).update(from: data[0], count: count)
            if let right = buffer.right {
                (right + written).update(from: data[min(1, Int(pcm.format.channelCount) - 1)], count: count)
            }
            written += count
        }

        if source.sampleRate == rate && Int(source.channelCount) <= 2 {
            while file.framePosition < file.length {
                try file.read(into: input, frameCount: chunk)
                if input.frameLength == 0 { break }
                append(input)
            }
            buffer.commit(frames: written)
            return buffer
        }
        guard let converter = AVAudioConverter(from: source, to: target) else {
            throw LadySampler.SamplerError.converterUnavailable
        }
        var readError: Error?
        var ended = false
        while true {
            output.frameLength = 0
            var failure: NSError?
            let status = converter.convert(to: output, error: &failure) { _, outStatus in
                // ⚠️ 終端で read を呼ぶと eofErr を投げる — 読む前に判定する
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
        buffer.commit(frames: written)
        return buffer
    }

    /// 変換済みバッファを席へ入れる（同じキーがあればそこへ、無ければ空き席へ）。
    /// レートが変わっていたら捨てる（古いレートの音は鳴らさない）
    @discardableResult
    private func install(key: String, buffer: MultiSourceBuffer, rate: Double) -> Int? {
        let envelope = Self.envelope(buffer)
        lock.lock()
        defer { lock.unlock() }
        guard rate == engineRate else { return nil }
        let slot: Int
        if let existing = sources.firstIndex(where: { $0?.key == key }) {
            slot = existing
        } else if let free = sources.firstIndex(where: { $0 == nil }) {
            slot = free
        } else {
            pruneSourcesLocked()
            guard let free = sources.firstIndex(where: { $0 == nil }) else { return nil }
            slot = free
        }
        let old = sources[slot]?.buffer
        LLMSSetSource(kernel, Int32(slot), buffer.descriptor)
        if let old { retired.append((LLMSFence(kernel), old)) }
        sources[slot] = LoadedSource(key: key, name: Self.displayName(for: key), buffer: buffer, envelope: envelope)
        if key == sessionSourceKey { sessionGeneration += 1 }
        publishZonesLocked()
        return slot
    }

    static func displayName(for key: String) -> String {
        if let name = MultiSourceKey.starterName(key) { return "Starter \(name)" }
        return URL(string: key)?.deletingPathExtension().lastPathComponent ?? key
    }

    static func envelope(_ buffer: MultiSourceBuffer) -> LadySampler.PeakEnvelope {
        let count = buffer.frames
        guard count > 0 else { return LadySampler.PeakEnvelope(lows: [], highs: []) }
        let buckets = LadySampler.PeakEnvelope.bucketCount
        var lows = [Float](repeating: 0, count: buckets)
        var highs = [Float](repeating: 0, count: buckets)
        let per = max(1, count / buckets)
        let right = buffer.rightOrLeft
        for bucket in 0..<buckets {
            let start = bucket * per
            guard start < count else { break }
            let end = min(count, start + per)
            var low: Float = 0, high: Float = 0
            for index in start..<end {
                let l = buffer.left[index], r = right[index]
                low = min(low, l, r)
                high = max(high, l, r)
            }
            lows[bucket] = low
            highs[bucket] = high
        }
        return LadySampler.PeakEnvelope(lows: lows, highs: highs)
    }

    /// どの Zone にも、波形スライサーにも、割当待ちにも使われていないソースを外す
    private func pruneSourcesLocked() {
        var used = Set(zones.compactMap(\.sourceKey))
        if let sessionSourceKey { used.insert(sessionSourceKey) }
        if let pendingResampleKey { used.insert(pendingResampleKey) }
        for slot in sources.indices {
            guard let source = sources[slot], !used.contains(source.key) else { continue }
            LLMSSetSource(kernel, Int32(slot), nil)
            if let buffer = source.buffer { retired.append((LLMSFence(kernel), buffer)) }
            sources[slot] = nil
        }
    }

    private func slotLocked(for key: String?) -> Int? {
        guard let key else { return nil }
        return sources.firstIndex { $0?.key == key }
    }

    private func bufferLocked(for key: String?) -> MultiSourceBuffer? {
        slotLocked(for: key).flatMap { sources[$0]?.buffer }
    }

    /// 柵が通った差し替え前のバッファを解放する
    private func collectGarbage() {
        lock.lock()
        var freed: [MultiSourceBuffer] = []
        retired.removeAll { entry in
            guard LLMSFencePassed(kernel, entry.fence) != 0 else { return false }
            freed.append(entry.buffer)
            return true
        }
        var captures: [Capture] = []
        retiredCaptures.removeAll { entry in
            guard LLMSFencePassed(kernel, entry.fence) != 0 else { return false }
            captures.append(entry.capture)
            return true
        }
        lock.unlock()
        withExtendedLifetime(freed) {}  // 解放は lock の外
        for capture in captures { capture.left.deallocate(); capture.right.deallocate() }
    }

    /// render が一巡するのを待つ（止まっていれば即座に通る）。
    /// 戻り値 = 柵が通ったか。**false のときは RT がまだ古いポインタを握っている可能性がある** —
    /// 呼び手はそのメモリを解放せず `retireCaptureLocked` へ回すこと
    @discardableResult
    private func waitForRender(timeout: TimeInterval = 0.25) -> (passed: Bool, fence: UInt64) {
        let fence = LLMSFence(kernel)
        let deadline = Date().addingTimeInterval(timeout)
        while LLMSFencePassed(kernel, fence) == 0 && Date() < deadline { usleep(500) }
        return (LLMSFencePassed(kernel, fence) != 0, fence)
    }

    /// キャプチャバッファを手放す。柵が通っていればすぐ、そうでなければ回収待ちへ
    private func release(_ capture: Capture, fence: UInt64, passed: Bool) {
        if passed {
            capture.left.deallocate(); capture.right.deallocate()
        } else {
            lock.lock(); retiredCaptures.append((fence, capture)); lock.unlock()
            NSLog("multisampler: ⚠️ render の柵が通らない — キャプチャバッファの解放を後回しにする")
        }
    }

    // MARK: - 公開する読み込み操作

    /// 内蔵スターターキット（26 パッド。HH 3 枚はチョークグループ 1）
    func loadStarterKit() {
        let rate = currentRate
        for entry in MultiStarterKit.layout {
            let key = MultiSourceKey.starter(entry.voice.rawValue)
            let buffer = MultiSourceBuffer(left: MultiStarterKit.render(entry.voice, rate: rate), right: nil, rate: rate)
            install(key: key, buffer: buffer, rate: rate)
        }
        lock.lock()
        detachFocusLocked()
        for entry in MultiStarterKit.layout {
            var zone = MultiZone.pad(entry.pad, note: flow.padMap.note(for: entry.pad),
                                     sourceKey: MultiSourceKey.starter(entry.voice.rawValue))
            zone.chokeGroup = entry.choke
            if entry.voice == .crash || entry.voice == .crash2 || entry.voice == .ride {
                zone.atTarget = .cymbalDamp
            }
            setZoneLocked(zone, for: entry.pad)
        }
        pruneSourcesLocked()
        publishZonesLocked()
        refocusLocked()
        lock.unlock()
        notifyParameters()
        onStateChanged?()
    }

    /// セッション録音（長尺）を読み込んで波形スライサー / A1 試聴の対象にする
    @discardableResult
    func loadSessionSource(url: URL) throws -> String {
        let rate = currentRate
        let buffer = try Self.load(url: url, rate: rate)
        let key = MultiSourceKey.file(url)
        guard install(key: key, buffer: buffer, rate: rate) != nil else { throw Failure.noFreeSourceSlot }
        lock.lock()
        if flow.auditioning { LLMSAuditionStop(kernel); flow.auditionStopped() }
        sessionSourceKey = key
        selection = nil
        seekSecondsStorage = 0
        sessionGeneration += 1
        sessionOpenCount += 1
        pruneSourcesLocked()
        lock.unlock()
        onStateChanged?()
        return key
    }

    /// 任意のファイルを丸ごと 1 パッドへ
    func assignFile(url: URL, to pad: FgdpPadID) throws {
        let rate = currentRate
        let buffer = try Self.load(url: url, rate: rate)
        let key = MultiSourceKey.file(url)
        guard install(key: key, buffer: buffer, rate: rate) != nil else { throw Failure.noFreeSourceSlot }
        lock.lock()
        detachFocusLocked()
        var zone = MultiZone.pad(pad, note: flow.padMap.note(for: pad), sourceKey: key)
        if let index = zoneIndexLocked(for: pad) { zone.chokeGroup = zones[index].chokeGroup }
        setZoneLocked(zone, for: pad)
        pruneSourcesLocked()
        publishZonesLocked()
        refocusLocked()
        lock.unlock()
        notifyParameters()
        onStateChanged?()
    }

    /// 波形スライサーの選択（秒）。nil で解除
    func setSelection(start: Double?, end: Double?) {
        lock.lock()
        if let start, let end, end > start { selection = (start, end) } else { selection = nil }
        lock.unlock()
        onStateChanged?()
    }

    // MARK: - Zone

    private func zoneIndexLocked(for pad: FgdpPadID) -> Int? {
        zones.firstIndex { $0.pad == pad }
    }

    private func setZoneLocked(_ zone: MultiZone, for pad: FgdpPadID) {
        if let index = zoneIndexLocked(for: pad) {
            zones[index] = zone
        } else if zones.count < Int(LLMSMaxZones) {
            zones.append(zone)
        }
    }

    func zone(for pad: FgdpPadID) -> MultiZone? {
        lock.lock(); defer { lock.unlock() }
        foldFocusLocked()
        return zoneIndexLocked(for: pad).map { zones[$0] }
    }

    /// 全ゾーン（ベロシティレイヤー・鍵盤マルチサンプルを含む）を差し替える
    func setZones(_ newZones: [MultiZone]) {
        lock.lock()
        detachFocusLocked()
        zones = Array(newZones.prefix(Int(LLMSMaxZones)))
        pruneSourcesLocked()
        publishZonesLocked()
        refocusLocked()
        lock.unlock()
        notifyParameters()
        onStateChanged?()
    }

    func allZones() -> [MultiZone] {
        lock.lock(); defer { lock.unlock() }
        foldFocusLocked()
        return zones
    }

    /// UI からの編集（フォーカス中なら CTRL つまみの値も揃える）
    func updateZone(for pad: FgdpPadID, _ mutate: (inout MultiZone) -> Void) {
        lock.lock()
        foldFocusLocked()
        guard let index = zoneIndexLocked(for: pad) else { lock.unlock(); return }
        mutate(&zones[index])
        publishZonesLocked()
        if Int(LLMSFocusZone(kernel)) == index { writeFocusParamsLocked(index) }
        lock.unlock()
        notifyParameters()
        onStateChanged?()
    }

    func clearPad(_ pad: FgdpPadID) {
        lock.lock()
        detachFocusLocked()
        zones.removeAll { $0.pad == pad }
        pruneSourcesLocked()
        publishZonesLocked()
        refocusLocked()
        lock.unlock()
        notifyParameters()
        onStateChanged?()
    }

    private func publishZonesLocked() {
        var table = [LLMSZone](repeating: LLMSZone(), count: zones.count)
        for (index, zone) in zones.enumerated() {
            table[index] = zone.coreZone(sourceID: Int32(slotLocked(for: zone.sourceKey) ?? -1), rate: engineRate)
        }
        table.withUnsafeBufferPointer { LLMSSetZones(kernel, $0.baseAddress, Int32($0.count)) }
    }

    // MARK: - フォーカス（Last-Hit Auto-Focus × CTRL つまみ 8 本）

    /// 核の CTRL つまみの値（ホスト自動化で動いたもの）をモデルへ畳み込む
    private func foldFocusLocked() {
        let index = Int(LLMSFocusZone(kernel))
        guard zones.indices.contains(index) else { return }
        for knob in MultiZone.Knob.allCases {
            zones[index].set(knob, Double(LLMSFocusParam(kernel, UInt32(knob.rawValue))))
        }
    }

    /// `zones` を並べ替える / 差し替える**前に**呼ぶ。つまみの値をいまの Zone へ畳み込み、
    /// 核のフォーカスを外す — 後で古い index のまま別の Zone へ畳み込まないように
    private func detachFocusLocked() {
        foldFocusLocked()
        LLMSSetFocus(kernel, -1)
    }

    private func writeFocusParamsLocked(_ index: Int) {
        for knob in MultiZone.Knob.allCases {
            LLMSSetFocusParam(kernel, UInt32(knob.rawValue), Float(zones[index].value(knob)))
        }
        observedFocusRevision = LLMSFocusRevision(kernel)
    }

    private func applyFocusLocked(_ pad: FgdpPadID?) {
        foldFocusLocked()
        flow.focusedPad = pad
        LLMSSetFocus(kernel, -1)
        publishZonesLocked()
        guard let pad, let index = zoneIndexLocked(for: pad) else {
            observedFocusRevision = LLMSFocusRevision(kernel)
            return
        }
        writeFocusParamsLocked(index)
        LLMSSetFocus(kernel, Int32(index))
    }

    /// Zone の並びが変わった後、同じパッドへフォーカスを付け直す
    private func refocusLocked() { applyFocusLocked(flow.focusedPad) }

    /// UI でパッドを選ぶ（叩いたのと同じ扱い）
    func focus(_ pad: FgdpPadID?) {
        lock.lock()
        applyFocusLocked(pad)
        lock.unlock()
        notifyParameters()
    }

    /// パッドに割り当てられたソースの表示名（未割当なら nil）
    func sourceName(for pad: FgdpPadID) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let zone = zoneIndexLocked(for: pad).map({ zones[$0] }),
              let slot = slotLocked(for: zone.sourceKey) else { return nil }
        return sources[slot]?.name
    }

    var focusedPad: FgdpPadID? {
        lock.lock(); defer { lock.unlock() }
        return flow.focusedPad
    }

    /// つまみの表示（ROTO / Keystage）を新しいフォーカスの値へ揃える
    private func notifyParameters() {
        guard let parameters else { return }
        for parameter in parameters.allParameters {
            parameter.setValue(LLMSFocusParam(kernel, UInt32(parameter.address)), originator: nil)
        }
        // ⚠️ 自分の setValue も observer 経由で focusRevision を進める。ここで揃えないと
        // 次の制御 tick が「つまみが動いた」と見て保存を求める（叩くたびに保存が走る）
        lock.lock()
        observedFocusRevision = LLMSFocusRevision(kernel)
        lock.unlock()
    }

    // MARK: - FLOW / PLAY

    private func applyRolesLocked() {
        var roles = [Int32](repeating: Int32(LLMSRoleNone), count: 128)
        // 並びの逆から組む — 同じノートが重なったら並びの先のパッドが勝つ（`FgdpPadMap.pad(forNote:)` と同じ）
        for pad in FgdpPadID.allCases.reversed() {
            roles[Int(flow.padMap.note(for: pad))] = Int32(pad.isTopRow ? LLMSRoleFlowPad : LLMSRolePad)
        }
        for note in 0..<128 {
            LLMSSetNoteRole(kernel, Int32(note), roles[note])
        }
    }

    private func applyGateLocked() {
        let gate = flow.gate
        LLMSSetGate(kernel, gate.flowMode ? 1 : 0, gate.armPads ? 1 : 0, gate.learn ? 1 : 0)
    }

    func setMode(_ mode: SamplerSurfaceMode) {
        lock.lock()
        let effects = flow.setMode(mode)
        applyGateLocked()
        lock.unlock()
        perform(effects)
        onStateChanged?()
    }

    func startPadLearn() {
        lock.lock()
        let effects = flow.startLearn()
        applyGateLocked()
        lock.unlock()
        perform(effects)
    }

    func cancelPadLearn() {
        lock.lock(); flow.cancelLearn(); applyGateLocked(); lock.unlock()
    }

    func cancelWaiting() {
        lock.lock(); flow.cancelWaiting(); applyGateLocked(); lock.unlock()
    }

    /// パッド ↔ ノート対応を差し替える（サンプルや音作りを失わず `P07 Normal Rx` 等へ張り替える）
    func applyPadMap(_ map: FgdpPadMap) {
        lock.lock()
        let effects = flow.replacePadMap(map)
        for index in zones.indices {
            guard let pad = zones[index].pad else { continue }
            let mapped = Int(map.note(for: pad))
            zones[index].keyLow = mapped
            zones[index].keyHigh = mapped
            zones[index].rootKey = mapped
        }
        applyRolesLocked()
        publishZonesLocked()
        applyGateLocked()
        lock.unlock()
        perform(effects)
        onStateChanged?()
    }

    var padMap: FgdpPadMap {
        lock.lock(); defer { lock.unlock() }
        return flow.padMap
    }

    /// Slice B 用: Drum Pad Orbits の状態を FLOW へ写す（`A4` / `A6` / `A7` の巡回の起点を揃える）
    func syncOrbitState(recording: Bool? = nil, quantize: FlowQuantize? = nil, cycle: FlowCycle? = nil) {
        lock.lock()
        flow.syncOrbit(recording: recording, quantize: quantize, cycle: cycle)
        lock.unlock()
    }

    /// Slice B 用: ERASE を押しているか
    var isEraseHeld: Bool {
        lock.lock(); defer { lock.unlock() }
        return flow.isEraseHeld
    }

    var flowState: SP303Flow {
        lock.lock(); defer { lock.unlock() }
        return flow
    }

    // MARK: - 制御スレッド

    private func startControlThread() {
        lock.lock()
        guard controlThread == nil else { lock.unlock(); return }
        controlRunning = true
        let semaphore = wake
        let thread = Thread { [weak self] in
            while true {
                // 40ms ごとにも起きる — A8 の長押し判定は MIDI が来なくても進める
                _ = semaphore.wait(timeout: .now() + .milliseconds(40))
                guard let self, self.isControlRunning else { return }
                self.processControlEvents()
            }
        }
        thread.name = "ladyland.multisampler.control"
        thread.qualityOfService = .userInteractive
        controlThread = thread
        lock.unlock()
        thread.start()
    }

    private var isControlRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        return controlRunning
    }

    /// 制御リングを読み切り、`SP303Flow` を回して効果を実行する。
    /// 制御スレッドは引数なしで呼び（`event.timeNs` と同一の `CLOCK_UPTIME_RAW` を使用）、
    /// テストは仮想時刻 `now` を明示的に渡して同期的に進める
    func processControlEvents(now: TimeInterval? = nil) {
        let tickNow = now ?? Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000.0
        var effects: [SP303Flow.Effect] = []
        var event = LLMSControlEvent()
        var lateOffs: [(UInt8, UInt8)] = []
        lock.lock()
        let wasAuditioning = flow.auditioning
        if flow.auditioning, LLMSAuditionPosition(kernel) < 0 { flow.auditionStopped() }
        while LLMSPopControl(kernel, &event) != 0 {
            let eventTime: TimeInterval
            if let now {
                eventTime = now
            } else if event.timeNs > 0 {
                eventTime = Double(event.timeNs) / 1_000_000_000.0
            } else {
                eventTime = tickNow
            }
            let input: SP303Flow.Input
            switch event.kind {
            case 1:
                heldNotes.insert(event.note)
                lastChannel = event.channel
                input = .noteOn(event.note, velocity: event.value)
            case 0:
                heldNotes.remove(event.note)
                if retriggeredNotes.remove(event.note) != nil {
                    lateOffs.append((event.note, event.channel))
                }
                input = .noteOff(event.note)
            default:
                input = .pressure(event.note, value: event.value, at: eventTime)
            }
            effects += flow.handle(input, context: contextLocked(now: eventTime))
        }
        effects += flow.handle(.tick(tickNow))
        // 遅れた Note Off はまとめて最後に送る。同じ束で打ち直されたノート（フラム）には送らない
        for (note, channel) in lateOffs where !heldNotes.contains(note) {
            var off: [UInt8] = [0x80 | (channel & 0x0F), note, 0]
            LLMSMIDIDirect(kernel, AUEventSampleTimeImmediate, 3, &off)
        }
        var changed = wasAuditioning != flow.auditioning
        let revision = LLMSFocusRevision(kernel)
        if revision != observedFocusRevision {
            observedFocusRevision = revision
            foldFocusLocked()
            changed = true
        }
        applyGateLocked()
        lock.unlock()
        perform(effects)
        collectGarbage()
        if changed && !effects.contains(where: \.changesDocument) { onStateChanged?() }
    }

    private func contextLocked(now: TimeInterval) -> SP303Flow.Context {
        let position = LLMSAuditionPosition(kernel)
        let rate = engineRate
        let frames = selection.map { (Int(($0.start * rate).rounded()), Int(($0.end * rate).rounded())) }
        let buffer = bufferLocked(for: sessionSourceKey)
        let snap = markSnapStorage
        return SP303Flow.Context(
            auditionPosition: flow.auditioning && position >= 0 ? Int(position) : nil,
            selection: frames.map { (start: $0.0, end: $0.1) },
            snap: { frame in buffer.map { Self.snap(frame, in: $0, mode: snap) } ?? frame },
            now: now)
    }

    /// MARK の頭出し補正。ゼロクロス（±3ms）または直前のトランジェント（-50ms..+10ms）
    static func snap(_ frame: Int, in buffer: MultiSourceBuffer, mode: MarkSnap) -> Int {
        let count = buffer.frames
        guard count > 2, mode != .off else { return min(max(0, frame), max(0, count - 1)) }
        let data = buffer.left
        var target = min(max(0, frame), count - 1)
        if mode == .transient {
            let hop = max(1, Int(buffer.rate / 1000))
            let from = max(hop, target - hop * 50), to = min(count - hop, target + hop * 10)
            var best = target, bestRise: Float = 0
            var previous: Float = 0
            var index = from - hop
            while index + hop <= to {
                var energy: Float = 0
                for i in index..<(index + hop) { energy += abs(data[i]) }
                if index >= from, energy - previous > bestRise { bestRise = energy - previous; best = index }
                previous = energy
                index += hop
            }
            target = best
        }
        let window = max(1, Int(buffer.rate * 0.003))
        var best = target
        var distance = Int.max
        for i in max(1, target - window)...min(count - 1, target + window) {
            let crossed = (data[i - 1] <= 0 && data[i] > 0) || (data[i - 1] >= 0 && data[i] < 0)
            if crossed, abs(i - target) < distance { distance = abs(i - target); best = i }
        }
        return best
    }

    private func perform(_ effects: [SP303Flow.Effect]) {
        guard !effects.isEmpty else { return }
        for effect in effects {
            switch effect {
            case let .audition(play):
                if play { startAudition() } else { stopAudition() }
            case .marked:
                break
            case let .assignSlice(pad, start, end):
                assignSlice(pad, startFrame: start, endFrame: end)
            case .startResample:
                startResample()
            case .finishResample:
                finishResample()
            case let .assignResample(pad):
                assignResample(pad)
            case let .retrigger(pad, velocity):
                retrigger(pad, velocity: velocity)
            case let .transport(action):
                // ロック順: transportDeliveryLock -> lock（追い越し・デッドロックを同時に防ぐ）
                transportDeliveryLock.lock()
                lock.lock()
                let handler = onTransportStorage
                let resolved: FlowTransportAction
                if case .eraseHeld = action {
                    resolved = .eraseHeld(flow.isEraseHeld)
                } else {
                    resolved = action
                }
                lock.unlock()
                handler?(resolved)
                transportDeliveryLock.unlock()
            case .modeChanged:
                break
            case let .focus(pad):
                // 同じパッドの連打では何もしない（表の再公開とつまみの通知を省く）
                lock.lock()
                let index = zoneIndexLocked(for: pad).map(Int32.init) ?? -1
                let same = LLMSFocusZone(kernel) == index && index >= 0
                if !same { applyFocusLocked(pad) } else { flow.focusedPad = pad }
                lock.unlock()
                if !same { notifyParameters() }
            case let .learned(pad, note):
                lock.lock()
                for index in zones.indices where zones[index].pad != nil {
                    let mapped = Int(flow.padMap.note(for: zones[index].pad!))
                    zones[index].keyLow = mapped; zones[index].keyHigh = mapped; zones[index].rootKey = mapped
                }
                applyRolesLocked()
                publishZonesLocked()
                lock.unlock()
                _ = (pad, note)
            case .learnFinished:
                break
            }
        }
        lock.lock(); applyGateLocked(); lock.unlock()
        // ⚠️ 保存（ホストの重い fullState 取り直し）は永続状態が変わったときだけ。
        // 叩くたびのフォーカス移動では呼ばない
        if effects.contains(where: \.changesDocument) { onStateChanged?() }
    }

    // MARK: - A1 試聴

    func startAudition() {
        lock.lock()
        if let slot = slotLocked(for: sessionSourceKey), sources[slot]?.buffer != nil {
            let from = Int64(((selection?.start ?? seekSecondsStorage) * engineRate).rounded())
            LLMSAuditionStart(kernel, Int32(slot), from, 1)
            flow.auditionStarted()
        } else {
            flow.auditionStopped()
        }
        lock.unlock()
    }

    func stopAudition() {
        lock.lock()
        LLMSAuditionStop(kernel)
        flow.auditionStopped()
        lock.unlock()
    }

    /// 選択が無いときの A1 試聴の開始位置（秒）
    var seekSeconds: Double {
        lock.lock(); defer { lock.unlock() }
        return seekSecondsStorage
    }

    /// シーク。試聴中ならその場で新しい位置から鳴らし続ける
    func seekSession(to seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        guard seconds.isFinite, let slot = slotLocked(for: sessionSourceKey), let buffer = sources[slot]?.buffer else { return }
        seekSecondsStorage = min(max(0, seconds), buffer.duration)
        // 素材の終わりで止まった直後（flow がまだ気づいていない）に鳴らし直さないよう、核の位置も見る
        if flow.auditioning, LLMSAuditionPosition(kernel) >= 0 {
            LLMSAuditionStart(kernel, Int32(slot), Int64((seekSecondsStorage * engineRate).rounded()), 1)
        }
    }

    // MARK: - 波形スライサー

    private var sessionBuffer: MultiSourceBuffer? {
        lock.lock(); defer { lock.unlock() }
        return bufferLocked(for: sessionSourceKey)
    }

    /// 可視区間のピーク。`lock` 下では参照を取るだけで、集計はロックの外（制御スレッドを待たせない）
    func sessionWaveformPeaks(startSeconds: Double, endSeconds: Double, columns: Int) -> LadySampler.PeakEnvelope {
        sessionBuffer?.waveformPeaks(startSeconds: startSeconds, endSeconds: endSeconds, columns: columns)
            ?? LadySampler.PeakEnvelope(lows: [], highs: [])
    }

    /// 波形ドラッグの端を `markSnap` で補正する（A2 MARK と同じ規則）
    func snapSeconds(_ seconds: Double) -> Double {
        lock.lock()
        let buffer = bufferLocked(for: sessionSourceKey)
        let mode = markSnapStorage
        lock.unlock()
        guard mode != .off, seconds.isFinite, let buffer, buffer.frames > 0 else { return seconds }
        let clamped = min(max(0, seconds), buffer.duration)
        return Double(Self.snap(Int((clamped * buffer.rate).rounded()), in: buffer, mode: mode)) / buffer.rate
    }

    // MARK: - A2 MARK → パッド

    private func assignSlice(_ pad: FgdpPadID, startFrame: Int, endFrame: Int) {
        lock.lock()
        guard let key = sessionSourceKey, slotLocked(for: key) != nil else { lock.unlock(); return }
        let rate = engineRate
        detachFocusLocked()
        var zone = MultiZone.pad(pad, note: flow.padMap.note(for: pad), sourceKey: key)
        if let index = zoneIndexLocked(for: pad) { zone.chokeGroup = zones[index].chokeGroup }
        zone.sliceStart = Double(startFrame) / rate
        zone.sliceEnd = Double(endFrame) / rate
        setZoneLocked(zone, for: pad)
        pruneSourcesLocked()
        publishZonesLocked()
        applyFocusLocked(pad)
        lock.unlock()
        notifyParameters()
    }

    /// 割当直後の確認。ゲートで止めた打鍵を、核へ直接鳴らし直す
    private func retrigger(_ pad: FgdpPadID, velocity: UInt8) {
        lock.lock()
        let note = flow.padMap.note(for: pad)
        let channel = lastChannel & 0x0F
        let held = heldNotes.contains(note)
        if held { retriggeredNotes.insert(note) }
        lock.unlock()
        var bytes: [UInt8] = [0x90 | channel, note, max(1, velocity)]
        LLMSMIDIDirect(kernel, AUEventSampleTimeImmediate, 3, &bytes)
        if !held {
            // もう離されていた（Gate / Loop が鳴りっぱなしにならないように）
            var off: [UInt8] = [0x80 | channel, note, 0]
            LLMSMIDIDirect(kernel, AUEventSampleTimeImmediate, 3, &off)
        }
    }

    // MARK: - A3 RESAMPLE

    private func startResample() {
        lock.lock()
        let capacity = Int(engineRate * Self.maxResampleSeconds)
        let previous = capture
        let left = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        let right = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        left.initialize(repeating: 0, count: capacity)
        right.initialize(repeating: 0, count: capacity)
        capture = (left, right, capacity)
        LLMSCaptureArm(kernel, left, right, Int64(capacity), Self.resampleThreshold)
        lock.unlock()
        if let previous {
            let wait = waitForRender()
            release(previous, fence: wait.fence, passed: wait.passed)
        }
    }

    private func finishResample() {
        _ = LLMSCaptureDisarm(kernel)
        let wait = waitForRender()
        lock.lock()
        let captured = capture
        capture = nil
        let rate = engineRate
        let directory = samplesDirectory
        lock.unlock()
        // 柵が通ってから数え直す（最後のブロックが書いたぶんまで含める）。
        // 通らなかったら RT がまだ書いているかもしれない — 読まずに失敗扱いにする
        let frames = wait.passed ? Int(LLMSCaptureFrames(kernel)) : 0
        defer { if let captured { release(captured, fence: wait.fence, passed: wait.passed) } }
        guard let captured, frames > 0 else {
            lock.lock(); flow.resampleFailed(); applyGateLocked(); lock.unlock()
            return
        }
        let buffer = MultiSourceBuffer(capacity: frames, stereo: true, rate: rate)
        buffer.left.update(from: captured.left, count: frames)
        buffer.right!.update(from: captured.right, count: frames)
        buffer.commit(frames: frames)
        let url = MultiSamplerWAV.uniqueURL(in: directory, prefix: "Resample")
        do {
            try MultiSamplerWAV.write(left: buffer.left, right: buffer.right!, frames: frames, rate: rate, to: url)
        } catch {
            NSLog("multisampler: ⚠️ 再サンプリングの書き出しに失敗 — %@", error.localizedDescription)
            lock.lock(); flow.resampleFailed(); applyGateLocked(); lock.unlock()
            return
        }
        let key = MultiSourceKey.file(url)
        lock.lock(); pendingResampleKey = key; lock.unlock()
        guard install(key: key, buffer: buffer, rate: rate) != nil else {
            lock.lock(); pendingResampleKey = nil; flow.resampleFailed(); applyGateLocked(); lock.unlock()
            return
        }
        lock.lock(); flow.resampleReady(); applyGateLocked(); lock.unlock()
        NSLog("multisampler: 再サンプリング %.2f 秒 → %@", Double(frames) / rate, url.lastPathComponent)
    }

    private func assignResample(_ pad: FgdpPadID) {
        lock.lock()
        guard let key = pendingResampleKey else { lock.unlock(); return }
        pendingResampleKey = nil
        detachFocusLocked()
        var zone = MultiZone.pad(pad, note: flow.padMap.note(for: pad), sourceKey: key)
        if let index = zoneIndexLocked(for: pad) { zone.chokeGroup = zones[index].chokeGroup }
        setZoneLocked(zone, for: pad)
        pruneSourcesLocked()
        publishZonesLocked()
        applyFocusLocked(pad)
        lock.unlock()
        notifyParameters()
    }

    /// 最後に書き出した再サンプリング（割当待ちのもの）
    var pendingResampleURL: URL? {
        lock.lock(); defer { lock.unlock() }
        return pendingResampleKey.flatMap(URL.init(string:))
    }

    // MARK: - Zone のオフライン Bounce

    /// Zone を（スライス + Pitch / Filter / Drive / ADSR 込みで）オフラインレンダリングして
    /// `samplesDirectory` へ独立ワンショット WAV として書き出す。
    /// `replace` なら Zone のソースを書き出した WAV へ差し替え、音作りを中立へ戻す（二重がけしない）
    @discardableResult
    func bounceZoneToWAV(pad: FgdpPadID, replace: Bool = true) throws -> URL {
        lock.lock()
        foldFocusLocked()
        guard let index = zoneIndexLocked(for: pad) else { lock.unlock(); throw Failure.noZone }
        let zone = zones[index]
        guard let source = bufferLocked(for: zone.sourceKey) else { lock.unlock(); throw Failure.noSource }
        let rate = engineRate
        let directory = samplesDirectory
        lock.unlock()

        let rendered = try Self.renderOffline(zone: zone, source: source, rate: rate)
        let url = MultiSamplerWAV.uniqueURL(in: directory, prefix: "\(pad.rawValue) Bounce")
        try MultiSamplerWAV.write(left: rendered.left, right: rendered.rightOrLeft, frames: rendered.frames,
                                  rate: rate, to: url)
        guard replace else { return url }
        let key = MultiSourceKey.file(url)
        guard install(key: key, buffer: rendered, rate: rate) != nil else { throw Failure.noFreeSourceSlot }
        lock.lock()
        detachFocusLocked()
        if let index = zoneIndexLocked(for: pad) {
            zones[index].sourceKey = key
            zones[index].resetToneToNeutral()
            zones[index].fadeMs = 0  // 頭と尻は焼き込み済み
        }
        pruneSourcesLocked()
        publishZonesLocked()
        refocusLocked()
        lock.unlock()
        notifyParameters()
        onStateChanged?()
        return url
    }

    /// 1 ゾーンを独立した核でレンダリングする（本番の核・render スレッドには触れない）
    static func renderOffline(zone: MultiZone, source: MultiSourceBuffer, rate: Double,
                              maxSeconds: Double = 120) throws -> MultiSourceBuffer {
        guard let temp = LLMSCreate() else { throw Failure.noSource }
        defer { LLMSDestroy(temp) }
        LLMSSetRate(temp, rate)
        LLMSSetSource(temp, 0, source.descriptor)
        var probe = zone
        probe.keyLow = 60; probe.keyHigh = 60; probe.rootKey = 60
        probe.velLow = 1; probe.velHigh = 127
        var core = probe.coreZone(sourceID: 0, rate: rate)
        LLMSSetZones(temp, &core, 1)
        let start = zone.sliceStart + zone.startFineMs / 1000
        let end = (zone.sliceEnd ?? source.duration) + zone.endFineMs / 1000
        let pitchRatio = pow(2, (zone.pitchSemitones + zone.fineCents / 100) / 12)
        let bodyFrames = Int(max(0, end - start) * rate / pitchRatio)
        let tailFrames = zone.triggerMode == .oneShot ? 0 : Int(zone.release * rate * 8)
        let limit = min(Int(maxSeconds * rate), bodyFrames + tailFrames + Int(rate * 0.01))
        let output = MultiSourceBuffer(capacity: max(1, limit), stereo: true, rate: rate)
        var on: [UInt8] = [0x90, 60, 127]
        LLMSMIDIDirect(temp, AUEventSampleTimeImmediate, 3, &on)
        let block = 512
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        var written = 0
        if zone.triggerMode != .oneShot {
            // ⚠️ 絶対サンプル時刻で予約する（render の sampleTime = 書いたフレーム数）。
            // Immediate だとブロック頭で即 Off になり、1 ブロックより短い Zone が無音になる
            var off: [UInt8] = [0x80, 60, 0]
            LLMSMIDIDirect(temp, Int64(max(1, bodyFrames)), 3, &off)
        }
        while written < limit {
            let frames = min(block, limit - written)
            list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4),
                                  mData: UnsafeMutableRawPointer(output.left + written))
            list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4),
                                  mData: UnsafeMutableRawPointer(output.right! + written))
            _ = LLMSRender(temp, UInt32(frames), list.unsafeMutablePointer, Double(written), nil, 0)
            written += frames
            if LLMSActiveVoices(temp) == 0 { break }
        }
        output.commit(frames: written)
        return output
    }

    // MARK: - FGDP-50 Local Control

    /// `[FGDP Local Off]` トグル。送れたら表示フラグを更新してホストへ知らせる
    @discardableResult
    func setFGDPLocalControl(on: Bool) -> Bool {
        let sent = fgdpOutput(FgdpLocalControl.allChannels(localOn: on))
        if sent {
            lock.lock(); localControlOn = on; lock.unlock()
            let handler = onLocalControlChanged
            handler?(on)
        }
        return sent
    }

    /// 自動 Local Control Off や他スロット操作の結果を表示フラグへ反映する（MIDI 送信はしない）
    func syncLocalControlFlag(on: Bool) {
        lock.lock(); localControlOn = on; lock.unlock()
    }

    var isFGDPLocalControlOn: Bool {
        lock.lock(); defer { lock.unlock() }
        return localControlOn
    }

    static func sendToFingerDrumPad(_ bytes: [UInt8]) -> Bool {
        guard let destination = try? MIDISysExSender.destination(matching: FgdpLocalControl.destinationName) else {
            return false
        }
        return MIDISysExSender.sendRaw(bytes, to: destination)
    }

    /// 1 メッセージ（3 bytes 等）ずつ CoreMIDI `"Finger Drum Pad"` へ直接送る。全通成功時のみ `true`
    static func sendMessagesToFingerDrumPad(_ messages: [[UInt8]]) -> Bool {
        guard !messages.isEmpty,
              let destination = try? MIDISysExSender.destination(matching: FgdpLocalControl.destinationName) else {
            return false
        }
        for message in messages where !message.isEmpty {
            if !MIDISysExSender.sendRaw(message, to: destination) {
                return false
            }
        }
        return true
    }

    // MARK: - 永続化

    private static let documentKey = "club.chronista.ladyland.multisampler.document"

    func document() -> MultiSamplerDocument {
        lock.lock(); defer { lock.unlock() }
        foldFocusLocked()
        var doc = MultiSamplerDocument()
        doc.sources = sources.compactMap { $0?.key }
        doc.zones = zones
        doc.padNotes = flow.padMap.encodedNotes()
        doc.mode = flow.mode
        doc.sessionSource = sessionSourceKey
        doc.selectionStart = selection?.start
        doc.selectionEnd = selection?.end
        doc.quantize = flow.quantize
        doc.cycle = flow.cycle
        doc.focusedPad = flow.focusedPad
        return doc
    }

    /// ドキュメントから復元する（ソースは同期で読み直す — `LadySampler` と同じ作法）
    func restore(_ doc: MultiSamplerDocument) {
        let rate = currentRate
        for key in doc.sources {
            do {
                let buffer = try Self.prepare(key: key, rate: rate)
                install(key: key, buffer: buffer, rate: rate)
            } catch {
                NSLog("multisampler: ⚠️ %@ の復元に失敗 — %@", key, error.localizedDescription)
            }
        }
        lock.lock()
        detachFocusLocked()
        zones = Array(doc.zones.prefix(Int(LLMSMaxZones)))
        let decodedMap = FgdpPadMap(encoded: doc.padNotes)
        if decodedMap == .legacyPre113Guessed {
            pendingLegacyPre113MapMigration = true
            flow.padMap = .p07
            for index in zones.indices {
                guard let pad = zones[index].pad else { continue }
                let mapped = Int(FgdpPadMap.p07.note(for: pad))
                zones[index].keyLow = mapped
                zones[index].keyHigh = mapped
                zones[index].rootKey = mapped
            }
        } else {
            pendingLegacyPre113MapMigration = false
            flow.padMap = decodedMap
        }
        _ = flow.setMode(doc.mode)
        flow.quantize = doc.quantize
        flow.cycle = doc.cycle
        sessionSourceKey = doc.sessionSource
        seekSecondsStorage = 0
        sessionGeneration += 1
        sessionOpenCount += 1
        if let start = doc.selectionStart, let end = doc.selectionEnd, end > start {
            selection = (start, end)
        } else {
            selection = nil
        }
        applyRolesLocked()
        applyGateLocked()
        pruneSourcesLocked()
        publishZonesLocked()
        applyFocusLocked(doc.focusedPad)
        lock.unlock()
        notifyParameters()
    }

    /// `restore(_:)` 時に `legacyPre113Guessed → p07` 自動マイグレーションが走ったことを一度だけ消費する
    /// （同じトラックの `DrumOrbitDocument` / `StoryDocument` のノート番号を同期移行するため）
    func consumePendingLegacyPre113MapMigration() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let pending = pendingLegacyPre113MapMigration
        pendingLegacyPre113MapMigration = false
        return pending
    }

    /// RT / CoreMIDI スレッドからロック無しで参照できる `Pad Learn` 状態と上段 `A1–A8` ノート判定
    nonisolated var isLearningPadMap: Bool { LLMSIsLearning(kernel) != 0 }
    nonisolated func isActiveLinkGroupTopRowNote(_ note: UInt8) -> Bool {
        LLMSIsActiveTopRowNote(kernel, Int32(note)) != 0
    }

    override var fullState: [String: Any]? {
        get {
            var state = super.fullState ?? [:]
            if let data = try? JSONEncoder().encode(document()) {
                state[Self.documentKey] = String(decoding: data, as: UTF8.self)
            }
            return state
        }
        set {
            super.fullState = newValue
            guard let text = newValue?[Self.documentKey] as? String,
                  let doc = try? JSONDecoder().decode(MultiSamplerDocument.self, from: Data(text.utf8))
            else { return }
            restore(doc)
        }
    }

    // MARK: - UI 用の写し

    struct PadInfo: Equatable {
        var pad: FgdpPadID
        var note: UInt8
        var sourceName: String?
        var loaded: Bool
        var level: Float
        var chokeGroup: Int
    }

    struct Snapshot {
        var mode: SamplerSurfaceMode
        var padMap: FgdpPadMap
        var statusText: String
        var focusedPad: FgdpPadID?
        var learningPad: FgdpPadID?
        var pads: [PadInfo]
        var focusedZone: MultiZone?
        var sessionName: String?
        var sessionEnvelope: LadySampler.PeakEnvelope?
        var sessionDuration: Double
        var sessionGeneration: Int
        var sessionOpenCount: Int
        var seekSeconds: Double
        var selection: (start: Double, end: Double)?
        var auditionSeconds: Double?
        var markStartSeconds: Double?
        var markEndSeconds: Double?
        var waitingForPad: Bool
        var resampling: Bool
        var quantize: FlowQuantize
        var cycle: FlowCycle
        var orbitRecording: Bool
        var eraseHeld: Bool
        var localControlOn: Bool
        var activeVoices: Int
    }

    func snapshot() -> Snapshot {
        lock.lock(); defer { lock.unlock() }
        foldFocusLocked()
        let rate = engineRate
        let pads = FgdpPadID.allCases.map { pad -> PadInfo in
            let note = flow.padMap.note(for: pad)
            let zone = zoneIndexLocked(for: pad).map { zones[$0] }
            let slot = slotLocked(for: zone?.sourceKey)
            return PadInfo(pad: pad, note: note,
                           sourceName: slot.flatMap { sources[$0]?.name },
                           loaded: slot.flatMap { sources[$0]?.buffer } != nil,
                           level: LLMSNoteLevel(kernel, Int32(note)),
                           chokeGroup: zone?.chokeGroup ?? 0)
        }
        let session = slotLocked(for: sessionSourceKey).flatMap { sources[$0] }
        let position = LLMSAuditionPosition(kernel)
        return Snapshot(
            mode: flow.mode, padMap: flow.padMap, statusText: flow.statusText,
            focusedPad: flow.focusedPad, learningPad: flow.learningPad, pads: pads,
            focusedZone: flow.focusedPad.flatMap { zoneIndexLocked(for: $0) }.map { zones[$0] },
            sessionName: session?.name,
            sessionEnvelope: session?.envelope,
            sessionDuration: session?.buffer?.duration ?? 0,
            sessionGeneration: sessionGeneration,
            sessionOpenCount: sessionOpenCount,
            seekSeconds: seekSecondsStorage,
            selection: selection,
            auditionSeconds: flow.auditioning && position >= 0 ? Double(position) / rate : nil,
            markStartSeconds: flow.markStart.map { Double($0) / rate },
            markEndSeconds: flow.markEnd.map { Double($0) / rate },
            waitingForPad: flow.waitingPadForChop || flow.waitingPadForResample,
            resampling: flow.resampling,
            quantize: flow.quantize, cycle: flow.cycle,
            orbitRecording: flow.orbitRecording, eraseHeld: flow.isEraseHeld,
            localControlOn: localControlOn,
            activeVoices: Int(LLMSActiveVoices(kernel)))
    }

    // MARK: - 画面

    override func requestViewController(completionHandler: @escaping (NSViewController?) -> Void) {
        Task { @MainActor in
            let controller = NSHostingController(rootView: ThemedRoot { LadyMultiSamplerView(sampler: self) })
            controller.preferredContentSize = NSSize(width: 980, height: 640)
            completionHandler(controller)
        }
    }

    // MARK: - 登録

    static var registeredDescription: AudioComponentDescription {
        AudioComponentDescription(
            componentType: kAudioUnitType_MusicDevice, componentSubType: componentSubType,
            componentManufacturer: componentManufacturer, componentFlags: 0, componentFlagsMask: 0)
    }

    static var catalogEntry: InstrumentComponent {
        InstrumentComponent(name: displayName, manufacturer: "", description: registeredDescription)
    }

    static func register() {
        AUAudioUnit.registerSubclass(
            LadyMultiSampler.self, as: registeredDescription, name: displayName, version: 1)
    }

    // MARK: - render の計測

    var meteredName: String { "multisampler" }

    func drainRenderStats() -> RenderStats? {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let stats = LLMSDrainMeter(kernel)
        lock.lock()
        let since = drainedAt
        drainedAt = now
        let rate = engineRate
        lock.unlock()
        guard stats.calls > 0 else { return nil }
        return RenderStats(calls: stats.calls, totalNs: stats.totalNs, maxNs: stats.maxNs,
                           frameCount: stats.frameCount, sampleRate: rate, frames: stats.frames,
                           elapsedNs: since > 0 ? now - since : 0)
    }
}

extension SP303Flow.Effect {
    /// `fullState` に残る状態を変える効果か（保存の節目）
    var changesDocument: Bool {
        switch self {
        case .assignSlice, .assignResample, .modeChanged, .learned, .learnFinished: true
        case let .transport(action):
            switch action {
            case .quantize, .cycle: true
            case .orbitRecord, .eraseHeld: false
            }
        case .audition, .marked, .startResample, .finishResample, .retrigger, .focus: false
        }
    }
}

extension MultiZone {
    /// 核へ渡す形。スライスの秒をいまのレートのフレームへ直す
    func coreZone(sourceID: Int32, rate: Double) -> LLMSZone {
        func frames(_ seconds: Double?) -> Int64 {
            guard let seconds, seconds.isFinite else { return 0 }
            return Int64((max(0, seconds) * rate).rounded())
        }
        var core = LLMSZone()
        core.active = 1
        core.keyLow = Int32(keyLow); core.keyHigh = Int32(keyHigh); core.rootKey = Int32(rootKey)
        core.velLow = Int32(velLow); core.velHigh = Int32(velHigh)
        core.pitchKeyTrack = Float(pitchKeyTrack)
        core.sourceID = sourceID
        core.sliceStartFrame = frames(sliceStart)
        core.sliceEndFrame = frames(sliceEnd)
        core.loopStartFrame = frames(loopStart)
        core.loopEndFrame = frames(loopEnd)
        core.fadeFrames = Int64((max(0, fadeMs) / 1000 * rate).rounded())
        core.startFineMs = Float(startFineMs); core.endFineMs = Float(endFineMs)
        core.triggerMode = Int32(triggerMode.rawValue)
        core.chokeGroup = Int32(min(8, max(0, chokeGroup)))
        core.gain = Float(gain); core.pan = Float(pan)
        core.pitchSemitones = Float(pitchSemitones); core.fineCents = Float(fineCents)
        core.attack = Float(attack); core.decay = Float(decay)
        core.sustain = Float(sustain); core.release = Float(release)
        core.cutoff = Float(cutoff); core.resonance = Float(resonance); core.drive = Float(drive)
        core.atTarget = Int32(atTarget.rawValue)
        core.stretchRatio = Float(stretchRatio)
        return core
    }
}
