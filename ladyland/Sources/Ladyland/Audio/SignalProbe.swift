//! **単一 Roving Signal Probe 核**（`mem_1CiBaMB5TUERsNyDXACFBM` Step 1、design/19）。
//!
//! 任意の 1 エッジ（Track の MIDI 入力 → MIDI FX 各段 → Instrument 入力、Instrument 直後 →
//! Audio FX 各段 → Post-Fader、Bus / Master の各段）から、**グラフを繋ぎ替えずに**
//! 途中波形（MIDI エッジは通過ノート粒）と Cue 音声を取り出す。Probe は常に高々 1 つ。
//!
//! ## 拾い方（⚠️ design/17「やってはいけない」: 同一 bus への二重 `installTap` は即死）
//!
//! | 観測点 | 拾い方 |
//! |---|---|
//! | `AVAudioUnit` の出力（Inst / 各 FX / Track Post-Fader / Bus FX / Master FX） | `AudioUnitAddRenderNotify`（PostRender）。**Tap を張らない** — メーター Tap と何重にも共存できる |
//! | Tap 済みミキサー（Master 出口 / FX 無し Bus） | 既存メーター Tap クロージャからのロックフリー分岐（`ProbeTapBranch`） |
//! | MIDI エッジ | `MIDIProbeTap`（席ごと）が配送経路の各段でノート粒を記録 |
//!
//! つまり **Probe は `installTap` を一度も呼ばない**。高速に切り替えても二重 Tap 例外は
//! 構造的に起きない。Post-Fader はフェーダー値（`ProbeGainCell`）を掛けて再現する（Pan は掛けない）。
//!
//! 平時（`activePoint == nil`）は render notify を外し、分岐も MIDI 監視も解除する —
//! 追加の Tap も波形コピーもゼロ。

import AudioToolbox
import AVFoundation
import Synchronization

// MARK: - 観測点（Step 2 の Node Flow エッジがそのまま束縛するモデル）

enum SignalProbePoint: Equatable, Hashable, Sendable {
    /// Track の MIDI 入力（MIDI FX を通る前）。`track` は 0..<64、Drum = 64
    case trackMIDIInput(track: Int)
    /// 指定 MIDI FX 段の直後（Bypass 中の段は素通し = 直前の段と同じ粒）
    case trackMIDIFXOutput(track: Int, node: UUID)
    /// Instrument に届く MIDI（全 MIDI FX の後）
    case trackInstrumentMIDIInput(track: Int)
    /// Instrument の直後（LadySampler 内蔵 FX の前）
    case trackInstrumentOutput(track: Int)
    /// Track の指定 Audio FX 段の直後
    case trackAudioFXOutput(track: Int, node: UUID)
    /// Track の Post-Fader 出力（フェーダー・Mute・Solo 反映、Pan は除く）
    case trackPostFader(track: Int)
    /// Bus の指定 Audio FX 段の直後
    case busAudioFXOutput(bus: Int, node: UUID)
    /// Bus の Post-Fader 出力
    case busPostFader(bus: Int)
    /// Master の指定 Audio FX 段の直後
    case masterAudioFXOutput(node: UUID)
    /// Master 出口（Master メーター / WAV と同じ信号）
    case masterOutput

    var isMIDI: Bool {
        switch self {
        case .trackMIDIInput, .trackMIDIFXOutput, .trackInstrumentMIDIInput: return true
        default: return false
        }
    }
}

/// Cue の経路状態（UI 表示用）
enum CueRouteStatus: Equatable, Sendable {
    /// Cue Monitor OFF
    case idle
    /// 耳元へ流れている
    case active
    /// 望まれているが出せない（ch 不足・デバイス不在・HAL 起動失敗）— Main は無事
    case unavailable
}

/// UI オシロスコープ用の波形スナップショット
struct ProbeWaveformSnapshot: Equatable, Sendable {
    var left: [Float]
    var right: [Float]
    var sampleRate: Double
}

/// MIDI エッジを通過したノート粒
struct ProbeMIDIEvent: Equatable, Sendable {
    let status: UInt8
    let note: UInt8
    let velocity: UInt8
    /// 単調増加の時刻（ミリ秒、`DispatchTime.uptimeNanoseconds` 由来）
    let timestampMillis: UInt64

    var channel: UInt8 { status & 0x0F }
    var isNoteOn: Bool { status & 0xF0 == 0x90 && velocity > 0 }
}

// MARK: - Producer 側の部品

/// フェーダー値（Post-Fader 再現用）。main で書き、Tap / render スレッドで読む
final class ProbeGainCell: @unchecked Sendable {
    private let bits = Atomic<UInt32>(Float(1).bitPattern)
    var value: Float {
        get { Float(bitPattern: bits.load(ordering: .relaxed)) }
        set { bits.store(newValue.bitPattern, ordering: .relaxed) }
    }
}

/// UI 用の直近波形リング（上書き型。読み手は表示用なので破れた読みを許す）
final class ProbeWaveformRing: @unchecked Sendable {
    static let capacity = 4096
    private let left = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private let right = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
    private let written = Atomic<Int>(0)
    private let baseline = Atomic<Int>(0)
    private let rateBits = Atomic<UInt64>(0)

    init() {
        left.initialize(repeating: 0, count: Self.capacity)
        right.initialize(repeating: 0, count: Self.capacity)
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    func write(
        left srcL: UnsafePointer<Float>, right srcR: UnsafePointer<Float>, frames: Int,
        stride: Int, gain: Float, sampleRate: Double
    ) {
        rateBits.store(sampleRate.bitPattern, ordering: .relaxed)
        let start = written.load(ordering: .relaxed)
        // 直近 capacity 分だけで足りる
        let skip = max(0, frames - Self.capacity)
        for i in skip..<frames {
            let index = (start + i) & (Self.capacity - 1)
            let l = srcL[i * stride] * gain
            let r = srcR[i * stride] * gain
            left[index] = l.isFinite ? l : 0
            right[index] = r.isFinite ? r : 0
        }
        written.store(start + frames, ordering: .releasing)
    }

    /// これより前に書かれた分は以後見せない（Probe 先の切替時）
    func resetBaseline() {
        baseline.store(written.load(ordering: .acquiring), ordering: .releasing)
    }

    func snapshot(frames requested: Int) -> ProbeWaveformSnapshot {
        let frames = min(max(0, requested), Self.capacity)
        var l = [Float](repeating: 0, count: frames)
        var r = [Float](repeating: 0, count: frames)
        let end = written.load(ordering: .acquiring)
        let fresh = min(frames, max(0, end - baseline.load(ordering: .acquiring)))
        for k in 0..<fresh {
            let index = (end - fresh + k) & (Self.capacity - 1)
            l[frames - fresh + k] = left[index]
            r[frames - fresh + k] = right[index]
        }
        return ProbeWaveformSnapshot(
            left: l, right: r, sampleRate: Double(bitPattern: rateBits.load(ordering: .relaxed)))
    }
}

/// MIDI ノート粒のリング（多書き手可・上書き型。1 粒 = 64bit 1 語で破れない）
final class MIDIProbeRing: @unchecked Sendable {
    static let capacity = 256
    private let slots = UnsafeMutablePointer<UInt64>.allocate(capacity: capacity)
    private let head = Atomic<Int>(0)
    private let baseline = Atomic<Int>(0)

    init() {
        slots.initialize(repeating: 0, count: Self.capacity)
    }

    deinit { slots.deallocate() }

    /// RT 可: ノート On/Off だけ記録する（確保・ロックなし）
    @inline(__always)
    func record(_ event: [UInt8]) {
        guard event.count >= 3 else { return }
        let kind = event[0] & 0xF0
        guard kind == 0x80 || kind == 0x90 else { return }
        let millis = DispatchTime.now().uptimeNanoseconds / 1_000_000
        let packed = (millis & 0xFF_FFFF_FFFF) << 24
            | UInt64(event[0]) << 16 | UInt64(event[1] & 0x7F) << 8 | UInt64(event[2] & 0x7F)
        let index = head.wrappingAdd(1, ordering: .acquiringAndReleasing).oldValue
        // 64bit 整列の 1 語書き（HostTempo と同じく分断されない）
        (slots + (index & (Self.capacity - 1))).pointee = packed
    }

    func resetBaseline() {
        baseline.store(head.load(ordering: .acquiring), ordering: .releasing)
    }

    func snapshot() -> [ProbeMIDIEvent] {
        let end = head.load(ordering: .acquiring)
        let count = min(Self.capacity, max(0, end - baseline.load(ordering: .acquiring)))
        return (0..<count).map { k in
            let packed = slots[(end - count + k) & (Self.capacity - 1)]
            return ProbeMIDIEvent(
                status: UInt8(truncatingIfNeeded: packed >> 16),
                note: UInt8(truncatingIfNeeded: packed >> 8),
                velocity: UInt8(truncatingIfNeeded: packed),
                timestampMillis: packed >> 24)
        }
    }
}

/// 席ごとの MIDI 観測口。監視先は 1 語（0 = 監視しない）なので配送経路の負荷は原子読み 1 回
final class MIDIProbeTap: @unchecked Sendable {
    static let off = 0
    static let input = 1
    static let instrumentInput = 2
    static func afterStage(_ index: Int) -> Int { 3 + index }

    let ring: MIDIProbeRing
    private let watch = Atomic<Int>(0)

    init(ring: MIDIProbeRing) {
        self.ring = ring
    }

    var isArmed: Bool { watch.load(ordering: .relaxed) != Self.off }
    var watchCode: Int { watch.load(ordering: .relaxed) }

    func arm(_ code: Int) { watch.store(code, ordering: .releasing) }
    func disarm() { watch.store(Self.off, ordering: .releasing) }

    /// `events` = MIDI FX の元 index で `stages` の範囲を通った直後の粒（Bypass 段は素通しなので
    /// 範囲で表す）。`input == true` は Track 入力そのもの
    @inline(__always)
    func observe(_ events: [[UInt8]], input: Bool, stages: Range<Int>) {
        let code = watch.load(ordering: .acquiring)
        guard code != Self.off else { return }
        let hit: Bool
        if code == Self.input {
            hit = input
        } else if code >= 3 {
            hit = stages.contains(code - 3)
        } else {
            hit = false
        }
        guard hit else { return }
        for event in events { ring.record(event) }
    }

    @inline(__always)
    func observeInstrumentInput(_ events: [[UInt8]]) {
        guard watch.load(ordering: .acquiring) == Self.instrumentInput else { return }
        for event in events { ring.record(event) }
    }

    /// 有効段の元 index 列から、各観測呼び出しの範囲を組む（main / CoreMIDI スレッド用）
    static func stageRanges(activeIndices: [Int], totalStages: Int) -> (input: Range<Int>, after: [Range<Int>]) {
        let input = 0..<(activeIndices.first ?? totalStages)
        let after = activeIndices.enumerated().map { k, origin in
            origin..<(k + 1 < activeIndices.count ? activeIndices[k + 1] : totalStages)
        }
        return (input, after)
    }
}

/// Probe の受け口。Producer（render notify / Tap 分岐）はここへ書き、Consumer（Cue 出力）と
/// UI（波形スナップショット）はここから読む。世代番号で古い Producer の書き込みを捨てる
final class SignalProbeSink: @unchecked Sendable {
    /// Cue 用 SPSC リング（192kHz でも約 340ms 分）
    let cueRing = CueStereoRing(capacityFrames: 1 << 16)
    let waveform = ProbeWaveformRing()
    let midi = MIDIProbeRing()
    let hostTempo: HostTempo?

    enum Consumer: UInt8 {
        case inPlace = 1
        case device = 2
    }

    private let generation = Atomic<UInt64>(0)
    private let producerBusy = Atomic<Bool>(false)
    private let cueFeed = Atomic<Bool>(false)
    private let inPlaceGate = Atomic<Bool>(false)
    private let deviceGate = Atomic<Bool>(false)
    private let flushRequests = Atomic<UInt8>(0)

    init(hostTempo: HostTempo? = nil) {
        self.hostTempo = hostTempo
    }

    /// クロスフェード長の元になるテンポ（render スレッドからロックフリーで読む）
    var tempoBPM: Double? { hostTempo?.bpm }

    var currentGeneration: UInt64 { generation.load(ordering: .acquiring) }

    /// 新しい世代を始める（main）。以後、古い世代の書き込みは捨てられる
    func beginGeneration() -> UInt64 {
        generation.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
    }

    var inPlaceGateOpen: Bool { inPlaceGate.load(ordering: .relaxed) }
    var deviceGateOpen: Bool { deviceGate.load(ordering: .relaxed) }
    var isFeedingCue: Bool { cueFeed.load(ordering: .relaxed) }

    func setGates(feed: Bool, inPlace: Bool, device: Bool) {
        cueFeed.store(feed, ordering: .releasing)
        inPlaceGate.store(inPlace, ordering: .releasing)
        deviceGate.store(device, ordering: .releasing)
    }

    /// Probe 先が変わった — 溜まった古い Cue を各 Consumer に捨てさせる
    func requestFlush() {
        flushRequests.store(Consumer.inPlace.rawValue | Consumer.device.rawValue, ordering: .releasing)
    }

    /// Consumer（RT）: 自分宛ての捨て要求があれば消費してリングを空にする
    func consumeFlushRequest(_ consumer: Consumer) -> Bool {
        let bit = consumer.rawValue
        let old = flushRequests.bitwiseAnd(~bit, ordering: .acquiringAndReleasing).oldValue
        guard old & bit != 0 else { return false }
        cueRing.discardAll()
        return true
    }

    /// Producer（RT / Tap スレッド）: 1 ブロック取り込む。確保・ロックなし
    func capture(
        generation expected: UInt64, buffers: UnsafeMutableAudioBufferListPointer, frames: Int,
        sampleRate: Double, gain: Float
    ) {
        guard frames > 0, expected == generation.load(ordering: .acquiring),
              let first = buffers.first, let p0 = first.mData?.assumingMemoryBound(to: Float.self)
        else { return }
        let l: UnsafePointer<Float>
        let r: UnsafePointer<Float>
        let stride: Int
        if buffers.count >= 2, let p1 = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
            l = UnsafePointer(p0)
            r = UnsafePointer(p1)
            stride = 1
        } else if first.mNumberChannels >= 2 {
            l = UnsafePointer(p0)
            r = UnsafePointer(p0 + 1)
            stride = Int(first.mNumberChannels)
        } else {
            l = UnsafePointer(p0)
            r = UnsafePointer(p0)
            stride = 1
        }
        // 切替の瞬間に旧 Producer が並走した極小窓だけ、待たずに捨てる
        guard producerBusy.compareExchange(expected: false, desired: true, ordering: .acquiring).exchanged else {
            return
        }
        defer { producerBusy.store(false, ordering: .releasing) }
        waveform.write(left: l, right: r, frames: frames, stride: stride, gain: gain, sampleRate: sampleRate)
        guard cueFeed.load(ordering: .relaxed) else { return }
        if cueRing.sourceSampleRate != sampleRate { cueRing.sourceSampleRate = sampleRate }
        cueRing.write(left: l, right: r, frames: frames, stride: stride, gain: gain)
    }
}

/// 既存メーター Tap からのロックフリー分岐（Tap 済みミキサー用）。二重 `installTap` をしない
final class ProbeTapBranch: @unchecked Sendable {
    let sink: SignalProbeSink
    let gain: ProbeGainCell?
    private let armed = Atomic<UInt64>(0)

    init(sink: SignalProbeSink, gain: ProbeGainCell? = nil) {
        self.sink = sink
        self.gain = gain
    }

    var isArmed: Bool { armed.load(ordering: .relaxed) != 0 }
    func arm(generation: UInt64) { armed.store(generation, ordering: .releasing) }
    func disarm() { armed.store(0, ordering: .releasing) }

    /// メーター Tap / `renderOffline` から呼ぶ
    @inline(__always)
    func forward(_ buffer: AVAudioPCMBuffer) {
        let generation = armed.load(ordering: .acquiring)
        guard generation != 0, buffer.format.commonFormat == .pcmFormatFloat32 else { return }
        sink.capture(
            generation: generation,
            buffers: UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList),
            frames: Int(buffer.frameLength), sampleRate: buffer.format.sampleRate,
            gain: gain?.value ?? 1)
    }
}

/// render notify の refCon。外した後も render スレッドが握っている可能性があるので、
/// 外してからしばらく生かしてから解放する（`SignalProbeController.retire`）
final class ProbeRenderContext: @unchecked Sendable {
    let sink: SignalProbeSink
    let generation: UInt64
    let gain: ProbeGainCell?
    let sampleRate: Double

    init(sink: SignalProbeSink, generation: UInt64, gain: ProbeGainCell?, sampleRate: Double) {
        self.sink = sink
        self.generation = generation
        self.gain = gain
        self.sampleRate = sampleRate
    }
}

private let probeRenderNotify: AURenderCallback = { refCon, flags, _, bus, frames, ioData in
    let f = flags.pointee
    guard f.contains(.unitRenderAction_PostRender), !f.contains(.unitRenderAction_PostRenderError),
          bus == 0, let ioData else { return noErr }
    let context = Unmanaged<ProbeRenderContext>.fromOpaque(refCon).takeUnretainedValue()
    context.sink.capture(
        generation: context.generation, buffers: UnsafeMutableAudioBufferListPointer(ioData),
        frames: Int(frames), sampleRate: context.sampleRate, gain: context.gain?.value ?? 1)
    return noErr
}

/// Main 出力（`outputNode`）の render notify の refCon
private final class InPlaceRenderContext: @unchecked Sendable {
    let monitor: CueInPlaceMonitor
    let sampleRate: Double
    init(monitor: CueInPlaceMonitor, sampleRate: Double) {
        self.monitor = monitor
        self.sampleRate = sampleRate
    }
}

private let inPlaceRenderNotify: AURenderCallback = { refCon, flags, _, bus, frames, ioData in
    let f = flags.pointee
    guard f.contains(.unitRenderAction_PostRender), !f.contains(.unitRenderAction_PostRenderError),
          bus == 0, let ioData else { return noErr }
    let context = Unmanaged<InPlaceRenderContext>.fromOpaque(refCon).takeUnretainedValue()
    context.monitor.process(ioData, frames: Int(frames), sampleRate: context.sampleRate)
    return noErr
}

// MARK: - 観測点の解決（InstrumentRack が実装）

/// 観測点 → 拾い方
enum SignalProbeSource {
    /// `AVAudioUnit` 出力の PostRender（`gain` は Post-Fader 再現用）
    case renderNotify(AVAudioUnit, gain: ProbeGainCell?)
    /// 既存メーター Tap からの分岐
    case branch(ProbeTapBranch)
    /// MIDI 観測口と監視コード
    case midi(MIDIProbeTap, code: Int)
    /// いまは存在しない（空席・削除済みノード）
    case unavailable
}

@MainActor
protocol SignalProbeHost: AnyObject {
    func probeSource(for point: SignalProbePoint) -> SignalProbeSource
    /// Main 出力ユニット（In-Place 用 render notify の取り付け先）。手動レンダリング中は nil
    var probeMainOutputUnit: (unit: AudioUnit, sampleRate: Double)? { get }
    /// 手動（オフライン）レンダリング中か — 切替を即時にし、実 HAL を遅延停止しない
    var probeIsManualRendering: Bool { get }
}

// MARK: - Controller

@MainActor
final class SignalProbeController: ObservableObject {
    @Published private(set) var activePoint: SignalProbePoint?
    /// Cue Monitor。ガード（In-Place の Play ロック / 録音中）が閉じている間は立たない
    @Published var isCueMonitoring = false {
        didSet {
            guard isCueMonitoring != oldValue else { return }
            if isCueMonitoring && !cueAllowed {
                isCueMonitoring = false
                return
            }
            applyRoute()
        }
    }
    @Published private(set) var destination: CueOutputDestination = .default
    @Published private(set) var cueRouteStatus: CueRouteStatus = .idle

    let sink: SignalProbeSink
    let inPlaceMonitor: CueInPlaceMonitor
    weak var host: SignalProbeHost?

    /// Cue デバイス出力の生成（テストは偽物を注入）
    var deviceOutputFactory: (CueDeviceRoute, CueDeviceConsumer) -> CueDeviceOutput? = {
        CueHALOutput.make(route: $0, consumer: $1)
    }
    /// いまの Main 出力デバイスの出力 ch 数
    var deviceChannelCountProvider: () -> Int = { 2 }
    /// いまの Main 出力デバイスの UID
    var currentDeviceUIDProvider: () -> String? = { nil }

    private(set) var performanceLocked = false
    private(set) var recording = false

    private enum Attachment {
        case renderNotify(AudioUnit, ProbeRenderContext, keepAlive: AVAudioUnit)
        case branch(ProbeTapBranch)
        case midi(MIDIProbeTap)
    }

    private var attachment: Attachment?
    private var inPlaceAttachment: (unit: AudioUnit, context: InPlaceRenderContext)?
    private var deviceOutput: CueDeviceOutput?
    private var deviceRoute: CueDeviceRoute?
    /// フェード待ちで遅延停止中の旧出力（再オープン前に必ず止める — Cue リングの読み手は 1 つ）
    private var pendingStop: (output: CueDeviceOutput, task: Task<Void, Never>)?
    /// テスト用: 手動レンダリングでも実時間と同じ遅延停止を使う
    var deferredStopForTesting = false
    private var switchTask: Task<Void, Never>?
    /// 外した refCon（期限まで生かす）
    private var retired: [(expires: UInt64, object: AnyObject)] = []
    private static let retireDelayNanos: UInt64 = 1_000_000_000

    init(hostTempo: HostTempo? = nil) {
        sink = SignalProbeSink(hostTempo: hostTempo)
        inPlaceMonitor = CueInPlaceMonitor(sink: sink)
    }

    /// 接続中の拾い口の数（常に 0 か 1）
    var attachedSourceCount: Int { attachment == nil ? 0 : 1 }

    private var cueAllowed: Bool {
        CueMonitorGate.allowsCue(destination: destination, performanceLocked: performanceLocked, recording: recording)
    }

    // MARK: 観測点

    /// Probe 先を選ぶ（nil = 外す）。Cue が鳴っている間は前後を拍クロスフェードで繋ぐ
    func select(_ point: SignalProbePoint?) {
        guard point != activePoint || (point != nil && attachment == nil) else { return }
        activePoint = point
        switchTask?.cancel()
        switchTask = nil
        let audible = isCueMonitoring && cueRouteStatus == .active
        guard audible, let host, !host.probeIsManualRendering else {
            reattach()
            return
        }
        // 前の信号を拍フェードで抜いてから付け替え、新しい信号をフェードで入れる
        sink.setGates(feed: sink.isFeedingCue, inPlace: false, device: false)
        let fade = LadylandRhythm.audioCrossfadeSeconds(bpm: sink.tempoBPM)
        switchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(fade))
            guard let self, !Task.isCancelled else { return }
            self.reattach()
        }
    }

    /// グラフ変更・席の入替・レート変更の後に呼ぶ（同じ観測点を付け直す。フェードなし）
    func refresh() {
        guard activePoint != nil || inPlaceAttachment != nil else { return }
        switchTask?.cancel()
        switchTask = nil
        reattach()
    }

    func readWaveformSnapshot(frames: Int = 1024) -> ProbeWaveformSnapshot {
        sink.waveform.snapshot(frames: frames)
    }

    func readMIDISnapshot() -> [ProbeMIDIEvent] {
        sink.midi.snapshot()
    }

    private func reattach() {
        detach()
        sink.waveform.resetBaseline()
        sink.midi.resetBaseline()
        sink.requestFlush()
        if let point = activePoint, let host {
            let generation = sink.beginGeneration()
            switch host.probeSource(for: point) {
            case .renderNotify(let unit, let gain):
                let format = unit.outputFormat(forBus: 0)
                if format.commonFormat == .pcmFormatFloat32, format.sampleRate > 0 {
                    let context = ProbeRenderContext(
                        sink: sink, generation: generation, gain: gain, sampleRate: format.sampleRate)
                    let refCon = Unmanaged.passUnretained(context).toOpaque()
                    if AudioUnitAddRenderNotify(unit.audioUnit, probeRenderNotify, refCon) == noErr {
                        attachment = .renderNotify(unit.audioUnit, context, keepAlive: unit)
                    }
                }
            case .branch(let branch):
                branch.arm(generation: generation)
                attachment = .branch(branch)
            case .midi(let tap, let code):
                tap.arm(code)
                attachment = .midi(tap)
            case .unavailable:
                break
            }
        }
        applyRoute()
    }

    private func detach() {
        switch attachment {
        case .renderNotify(let unit, let context, let keepAlive)?:
            AudioUnitRemoveRenderNotify(unit, probeRenderNotify, Unmanaged.passUnretained(context).toOpaque())
            retire(context, keepAlive)
        case .branch(let branch)?:
            branch.disarm()
        case .midi(let tap)?:
            tap.disarm()
        case nil:
            break
        }
        attachment = nil
    }

    /// render スレッドが外した直後の refCon を握っていても落ちないよう、少し生かしてから捨てる
    private func retire(_ objects: AnyObject...) {
        let now = DispatchTime.now().uptimeNanoseconds
        retired.removeAll { $0.expires <= now }
        let expires = now + Self.retireDelayNanos
        retired.append(contentsOf: objects.map { (expires, $0) })
        DispatchQueue.main.asyncAfter(deadline: .now() + .nanoseconds(Int(Self.retireDelayNanos))) { [weak self] in
            let now = DispatchTime.now().uptimeNanoseconds
            self?.retired.removeAll { $0.expires <= now }
        }
    }

    // MARK: Cue 出力先とガード

    func setDestination(_ destination: CueOutputDestination) {
        finishPendingStop()  // フェード待ちの旧出力を残したまま別経路で Cue を読ませない
        guard destination != self.destination else {
            applyRoute()
            return
        }
        self.destination = destination
        stopDeviceOutput(immediately: true)
        if isCueMonitoring && !cueAllowed { isCueMonitoring = false }
        applyRoute()
    }

    /// Play ステージ遷移・WAV 録音の開始/終了で呼ぶ。In-Place の Cue Monitor は即解除する
    func updateGuards(performanceLocked: Bool, recording: Bool) {
        self.performanceLocked = performanceLocked
        self.recording = recording
        if isCueMonitoring && !cueAllowed {
            isCueMonitoring = false  // didSet → applyRoute
        } else {
            applyRoute()
        }
    }

    func setRecording(_ recording: Bool) {
        updateGuards(performanceLocked: performanceLocked, recording: recording)
    }

    func setPerformanceLocked(_ locked: Bool) {
        updateGuards(performanceLocked: locked, recording: recording)
    }

    /// 出力デバイスの挿抜・Main 出力の切替の後に呼ぶ（独立 Cue を開き直す）
    func revalidateRoute() {
        stopDeviceOutput(immediately: true)
        applyRoute()
    }

    /// いまの状態から Cue の経路（ゲート・In-Place notify・独立 HAL）を組み直す
    private func applyRoute() {
        let audioPoint = activePoint.map { !$0.isMIDI } ?? false
        let wantCue = isCueMonitoring && cueAllowed && audioPoint && attachment != nil
        let manual = (host?.probeIsManualRendering ?? true) && !deferredStopForTesting

        // In-Place: Main 出力の render notify は Probe 中ずっと付けておき、ゲートでフェードさせる
        if destination == .inPlaceMain, activePoint != nil, !manual {
            installInPlaceIfNeeded()
        } else {
            removeInPlace()
        }

        switch destination {
        case .inPlaceMain:
            stopDeviceOutput(immediately: manual)
            sink.setGates(feed: wantCue, inPlace: wantCue, device: false)
            cueRouteStatus = wantCue ? .active : .idle
        case .sameDevicePair, .separateDevice:
            guard wantCue else {
                sink.setGates(feed: false, inPlace: false, device: false)
                stopDeviceOutput(immediately: manual)
                cueRouteStatus = .idle
                return
            }
            guard let route = resolveDeviceRoute() else {
                stopDeviceOutput(immediately: true)
                sink.setGates(feed: false, inPlace: false, device: false)
                cueRouteStatus = .unavailable
                return
            }
            if deviceOutput == nil || deviceRoute != route {
                stopDeviceOutput(immediately: true)
                finishPendingStop()
                sink.requestFlush()
                if let output = deviceOutputFactory(route, CueDeviceConsumer(sink: sink)) {
                    deviceOutput = output
                    deviceRoute = route
                }
            }
            let active = deviceOutput != nil
            sink.setGates(feed: active, inPlace: false, device: active)
            cueRouteStatus = active ? .active : .unavailable
        }
    }

    private func resolveDeviceRoute() -> CueDeviceRoute? {
        switch destination {
        case .inPlaceMain:
            return nil
        case .sameDevicePair(let start):
            guard CueHALOutput.channelMap(deviceChannels: deviceChannelCountProvider(), startChannel: start) != nil,
                  let uid = currentDeviceUIDProvider()
            else { return nil }
            return CueDeviceRoute(deviceUID: uid, startChannel: start)
        case .separateDevice(let uid):
            // いまの Main 出力と同じデバイスなら開かない — Out 1–2 で Main に Cue が重なる
            guard uid != currentDeviceUIDProvider() else { return nil }
            return CueDeviceRoute(deviceUID: uid, startChannel: 1)
        }
    }

    /// 独立 Cue を止める。実時間では拍フェードで抜けきるのを待ってから HAL を閉じる
    private func stopDeviceOutput(immediately: Bool) {
        guard let output = deviceOutput else { return }
        deviceOutput = nil
        deviceRoute = nil
        if immediately {
            output.stop()
        } else {
            finishPendingStop()
            let fade = LadylandRhythm.audioCrossfadeSeconds(bpm: sink.tempoBPM)
            let task = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(fade * 2))
                guard !Task.isCancelled else { return }
                self?.finishPendingStop()
            }
            pendingStop = (output, task)
        }
    }

    private func finishPendingStop() {
        guard let pending = pendingStop else { return }
        pendingStop = nil
        pending.task.cancel()
        pending.output.stop()
    }

    private func installInPlaceIfNeeded() {
        guard let main = host?.probeMainOutputUnit else {
            removeInPlace()
            return
        }
        if let current = inPlaceAttachment, current.unit == main.unit,
           current.context.sampleRate == main.sampleRate {
            return
        }
        removeInPlace()
        let context = InPlaceRenderContext(monitor: inPlaceMonitor, sampleRate: main.sampleRate)
        if AudioUnitAddRenderNotify(main.unit, inPlaceRenderNotify, Unmanaged.passUnretained(context).toOpaque()) == noErr {
            inPlaceAttachment = (main.unit, context)
        }
    }

    private func removeInPlace() {
        guard let current = inPlaceAttachment else { return }
        AudioUnitRemoveRenderNotify(
            current.unit, inPlaceRenderNotify, Unmanaged.passUnretained(current.context).toOpaque())
        retire(current.context)
        inPlaceAttachment = nil
    }
}
