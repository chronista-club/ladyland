//! 直列プラグインスタック（PluginNode / MIDIFXStageBox / BusStrip / MasterStrip）（design/17）。

import AVFoundation
import Combine
import os

/// `aumi`（MIDI FX）1 段分のイベント入出力ボックス。
/// `allocateRenderResources()` 前に `midiOutputEventBlock` を固定配線し、
/// 順序入替・Bypass・席移動でもブロックを再代入せずに直列受け渡しを行う。
final class MIDIFXStageBox: @unchecked Sendable {
    private var lock = os_unfair_lock_s()
    private var emitted: [[UInt8]] = []
    private var sampleTime: Double = 0
    private var scheduleBlock: AUScheduleMIDIEventBlock?
    private var renderBlock: AURenderBlock?

    func bind(scheduleBlock: AUScheduleMIDIEventBlock?, renderBlock: AURenderBlock?) {
        os_unfair_lock_lock(&lock)
        self.scheduleBlock = scheduleBlock
        self.renderBlock = renderBlock
        os_unfair_lock_unlock(&lock)
    }

    func collect(length: Int, bytes: UnsafePointer<UInt8>) {
        guard length > 0 else { return }
        var copy = [UInt8](repeating: 0, count: length)
        for i in 0..<length { copy[i] = bytes[i] }
        emitted.append(copy)
    }

    /// 即時 MIDI イベント群をこの段に通し、出力された MIDI イベント群を返す。
    func processImmediate(_ inputs: [[UInt8]]) -> [[UInt8]] {
        guard !inputs.isEmpty else { return [] }
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        guard let renderBlock else { return inputs }
        emitted.removeAll(keepingCapacity: true)
        for event in inputs where !event.isEmpty {
            event.withUnsafeBufferPointer { ptr in
                scheduleBlock?(AUEventSampleTimeImmediate, 0, event.count, ptr.baseAddress!)
            }
        }
        var flags = AudioUnitRenderActionFlags()
        var ts = AudioTimeStamp()
        ts.mFlags = .sampleTimeValid
        ts.mSampleTime = sampleTime
        sampleTime += 1
        var emptyList = AudioBufferList(
            mNumberBuffers: 0,
            mBuffers: AudioBuffer(mNumberChannels: 0, mDataByteSize: 0, mData: nil))
        _ = renderBlock(&flags, &ts, 1, 0, &emptyList, nil)

        let out = emitted
        emitted.removeAll(keepingCapacity: true)
        return out
    }

    /// レンダー量子ごとのクロック駆動（アルペジエータ等の時間駆動 aumi 用）。
    /// RT スレッドをブロックしないよう全段で trylock のみを使う。
    func tickRenderQuantum(
        inputs: [[UInt8]] = [],
        timestamp: UnsafePointer<AudioTimeStamp>,
        frameCount: AUAudioFrameCount
    ) -> [[UInt8]] {
        guard os_unfair_lock_trylock(&lock) else { return [] }
        defer { os_unfair_lock_unlock(&lock) }
        guard let renderBlock else { return inputs }
        emitted.removeAll(keepingCapacity: true)
        for event in inputs where !event.isEmpty {
            event.withUnsafeBufferPointer { ptr in
                scheduleBlock?(AUEventSampleTimeImmediate, 0, event.count, ptr.baseAddress!)
            }
        }
        var flags = AudioUnitRenderActionFlags()
        var emptyList = AudioBufferList(
            mNumberBuffers: 0,
            mBuffers: AudioBuffer(mNumberChannels: 0, mDataByteSize: 0, mData: nil))
        _ = renderBlock(&flags, timestamp, frameCount, 0, &emptyList, nil)
        sampleTime = max(sampleTime, timestamp.pointee.mSampleTime + Double(frameCount))
        let out = emitted
        emitted.removeAll(keepingCapacity: true)
        return out
    }
}

/// CoreMIDI 等の任意スレッドから `@MainActor` を踏まずに直列 MIDI FX + 音源/aumf を叩ける配送先。
final class MIDIDeliveryTarget: @unchecked Sendable, Equatable {
    struct Sink: @unchecked Sendable {
        let scheduleBlock: AUScheduleMIDIEventBlock?
        let instrument: AVAudioUnitMIDIInstrument?

        func deliver(_ bytes: [UInt8]) {
            guard !bytes.isEmpty else { return }
            if let scheduleBlock {
                bytes.withUnsafeBufferPointer { ptr in
                    scheduleBlock(AUEventSampleTimeImmediate, 0, bytes.count, ptr.baseAddress!)
                }
            } else if let instrument {
                let s = bytes[0]
                let d1 = bytes.count > 1 ? bytes[1] : 0
                let d2 = bytes.count > 2 ? bytes[2] : 0
                instrument.sendMIDIEvent(s, data1: d1, data2: d2)
            }
        }
    }

    let identityToken: AnyHashable
    private let midiStages: [MIDIFXStageBox]
    private let sinks: [Sink]
    /// Roving Probe の MIDI 観測口（design/19）と、各有効段の観測範囲（元 index）
    private let probe: MIDIProbeTap?
    private let probeRanges: (input: Range<Int>, after: [Range<Int>])

    init(
        identityToken: AnyHashable, midiStages: [MIDIFXStageBox], sinks: [Sink],
        probe: MIDIProbeTap? = nil,
        probeRanges: (input: Range<Int>, after: [Range<Int>])? = nil
    ) {
        self.identityToken = identityToken
        self.midiStages = midiStages
        self.sinks = sinks
        self.probe = probe
        self.probeRanges = probeRanges ?? (0..<0, [])
    }

    /// 単一 `AVAudioUnitMIDIInstrument` 互換初期化（既存 MIDIRouterTests 用）
    convenience init(instrument: AVAudioUnitMIDIInstrument) {
        self.init(
            identityToken: AnyHashable(ObjectIdentifier(instrument)),
            midiStages: [],
            sinks: [Sink(scheduleBlock: nil, instrument: instrument)])
    }

    static func == (lhs: MIDIDeliveryTarget, rhs: MIDIDeliveryTarget) -> Bool {
        lhs.identityToken == rhs.identityToken
    }

    private static func messageBytes(status: UInt8, data1: UInt8, data2: UInt8) -> [UInt8] {
        switch status & 0xF0 {
        case 0xC0, 0xD0: return [status, data1]
        default: return [status, data1, data2]
        }
    }

    func sendMIDIEvent(_ status: UInt8, data1: UInt8, data2: UInt8) {
        var events: [[UInt8]] = [Self.messageBytes(status: status, data1: data1, data2: data2)]
        probe?.observe(events, input: true, stages: probeRanges.input)
        for (k, stage) in midiStages.enumerated() {
            events = stage.processImmediate(events)
            if let probe, k < probeRanges.after.count {
                probe.observe(events, input: false, stages: probeRanges.after[k])
            }
            if events.isEmpty { return }
        }
        probe?.observeInstrumentInput(events)
        for ev in events {
            for sink in sinks { sink.deliver(ev) }
        }
    }

    /// ターゲット切替・panic・デバイス解放時の孤児ノート消音。
    /// MIDI FX を通した変換後 Note Off と、下流直への Note Off + CC123（MIDI FX 存在時）を両方送る。
    func sendOrphanRelease(_ status: UInt8, data1: UInt8, data2: UInt8) {
        sendMIDIEvent(status, data1: data1, data2: data2)
        if !midiStages.isEmpty {
            let direct = Self.messageBytes(status: status, data1: data1, data2: data2)
            let channel = status & 0x0F
            let allNotesOff: [UInt8] = [0xB0 | channel, 123, 0]
            for sink in sinks {
                sink.deliver(direct)
                sink.deliver(allNotesOff)
            }
        }
    }
}

/// スタックに積まれるプラグイン 1 インスタンス（MIDI FX / Instrument / Audio FX 共通）。
@MainActor
final class PluginNode: ObservableObject, Identifiable {
    let id: UUID
    let kind: PluginKind
    let name: String
    let description: AudioComponentDescription
    let auAudioUnit: AUAudioUnit
    /// 音声バスを持つノード（Instrument / Audio FX）の AVAudioEngine 用ラッパー。MIDI FX は nil。
    let avAudioUnit: AVAudioUnit?
    let midiStage: MIDIFXStageBox?

    @Published private(set) var bypassed: Bool = false
    private(set) var cachedState: Data?

    init(
        id: UUID = UUID(),
        kind: PluginKind,
        name: String,
        description: AudioComponentDescription,
        auAudioUnit: AUAudioUnit,
        avAudioUnit: AVAudioUnit?,
        midiStage: MIDIFXStageBox? = nil
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.description = description
        self.auAudioUnit = auAudioUnit
        self.avAudioUnit = avAudioUnit
        self.midiStage = midiStage
    }

    func setBypassed(_ flag: Bool) {
        guard bypassed != flag else { return }
        bypassed = flag
        auAudioUnit.shouldBypassEffect = flag
        (avAudioUnit as? AVAudioUnitEffect)?.bypass = flag
    }

    /// 外部 AU（iZotope PluginHooksAU 等のシェル遅延ロード型を含む）は、`allocateRenderResources()`
    /// （`AudioUnitInitialize`）が一度も走る前に `fullState` を読み書きすると、Core 未初期化のまま
    /// NULL 参照でクラッシュ（SIGSEGV）したり未初期化スタブ辞書を返すものがある。
    /// 未割当の間だけ一時的に `allocateRenderResources()` → 処理 → `deallocateRenderResources()` で包み、
    /// Core を安全に初期化しつつ後続の `AVAudioEngine.connect`（96kHz 等のバス形式変更）を妨げない。
    private func withInitializedExternalAU<T>(_ body: () -> T) -> T {
        let needsTempAllocation = !AudioUnitLoading.isBuiltIn(description) && !auAudioUnit.renderResourcesAllocated
        let allocated: Bool
        if needsTempAllocation {
            allocated = (try? auAudioUnit.allocateRenderResources()) != nil
        } else {
            allocated = false
        }
        defer {
            if allocated && auAudioUnit.renderResourcesAllocated {
                auAudioUnit.deallocateRenderResources()
            }
        }
        return body()
    }

    func refreshStateCache() {
        let state = withInitializedExternalAU { auAudioUnit.fullState }
        cachedState = RackStore.encodeState(state)
    }

    func applyState(_ blob: Data?) {
        guard let state = RackStore.decodeState(blob) else { return }
        withInitializedExternalAU {
            auAudioUnit.fullState = state
        }
        cachedState = blob
    }

    func snapshot() -> PluginNodeSnapshot {
        PluginNodeSnapshot(
            id: id,
            componentType: description.componentType,
            componentSubType: description.componentSubType,
            componentManufacturer: description.componentManufacturer,
            name: name,
            bypassed: bypassed ? true : nil,
            state: cachedState)
    }

    func tearDownMIDIRenderResourcesIfNeeded() {
        if kind == .midiFX, auAudioUnit.renderResourcesAllocated {
            auAudioUnit.deallocateRenderResources()
        }
    }

    /// Component 記述から PluginNode を非同期生成し、レンダー開始前に HostTempo を配線する。
    static func instantiate(
        description: AudioComponentDescription,
        name: String,
        expectedKind: PluginKind? = nil,
        id: UUID = UUID(),
        hostTempo: HostTempo
    ) async throws -> PluginNode {
        guard let classified = PluginKind.classify(description.componentType) else {
            throw NSError(
                domain: "ladyland", code: 2,
                userInfo: [NSLocalizedDescriptionKey: "\(name) は未対応の AU 種別です"])
        }
        if let expectedKind, classified != expectedKind {
            throw NSError(
                domain: "ladyland", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "\(name) の種別が一致しません（期待: \(expectedKind.rawValue)）"])
        }

        let options = AudioUnitLoading.options(for: description)
        switch classified {
        case .midiFX:
            let au = try await AUAudioUnit.instantiate(with: description, options: options)
            au.musicalContextBlock = hostTempo.musicalContextBlock
            au.transportStateBlock = hostTempo.transportStateBlock
            au.maximumFramesToRender = 4096
            let stage = MIDIFXStageBox()
            au.midiOutputEventBlock = { [weak stage] _, _, length, bytes in
                stage?.collect(length: length, bytes: bytes)
                return noErr
            }
            // Apple AUAudioUnit 契約: allocateRenderResources() より前にブロックを取得・キャッシュする
            let renderBlock = au.renderBlock
            let preScheduleBlock = au.scheduleMIDIEventBlock
            try au.allocateRenderResources()
            stage.bind(
                scheduleBlock: preScheduleBlock ?? au.scheduleMIDIEventBlock,
                renderBlock: renderBlock)
            let node = PluginNode(
                id: id, kind: .midiFX, name: name, description: description,
                auAudioUnit: au, avAudioUnit: nil, midiStage: stage)
            node.refreshStateCache()
            return node

        case .instrument:
            let unit = try await AVAudioUnit.instantiate(with: description, options: options)
            guard unit is AVAudioUnitMIDIInstrument else {
                throw NSError(
                    domain: "ladyland", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "\(name) は MIDI インストゥルメントではない"])
            }
            unit.auAudioUnit.musicalContextBlock = hostTempo.musicalContextBlock
            unit.auAudioUnit.transportStateBlock = hostTempo.transportStateBlock
            let node = PluginNode(
                id: id, kind: .instrument, name: name, description: unit.audioComponentDescription,
                auAudioUnit: unit.auAudioUnit, avAudioUnit: unit)
            return node

        case .audioFX:
            let unit = try await AVAudioUnit.instantiate(with: description, options: options)
            unit.auAudioUnit.musicalContextBlock = hostTempo.musicalContextBlock
            unit.auAudioUnit.transportStateBlock = hostTempo.transportStateBlock
            let node = PluginNode(
                id: id, kind: .audioFX, name: name, description: unit.audioComponentDescription,
                auAudioUnit: unit.auAudioUnit, avAudioUnit: unit)
            return node
        }
    }

    /// Master 初期状態用の Apple PeakLimiter ノードを同期生成する。
    static func makeDefaultMasterPeakLimiter(hostTempo: HostTempo) -> PluginNode {
        var desc = AudioComponentDescription()
        desc.componentType = kAudioUnitType_Effect
        desc.componentSubType = kAudioUnitSubType_PeakLimiter
        desc.componentManufacturer = kAudioUnitManufacturer_Apple
        let effect = AVAudioUnitEffect(audioComponentDescription: desc)
        effect.auAudioUnit.musicalContextBlock = hostTempo.musicalContextBlock
        effect.auAudioUnit.transportStateBlock = hostTempo.transportStateBlock
        let node = PluginNode(
            kind: .audioFX, name: "AUPeakLimiter", description: desc,
            auAudioUnit: effect.auAudioUnit, avAudioUnit: effect)
        node.refreshStateCache()
        return node
    }
}

/// 常設 Bus ストリップ（Bus 1〜Bus 8）。
@MainActor
final class BusStrip: ObservableObject, Identifiable {
    static let count = 8

    let index: Int
    nonisolated var id: Int { index }

    @Published var customName: String?
    var busName: String { customName ?? "Bus \(index + 1)" }

    @Published var rotoColor: UInt8?

    @Published var gain: Float = 0.8 {
        didSet { applyMix() }
    }
    @Published var pan: Float = 0 {
        didSet { applyMix() }
    }
    @Published var mute: Bool = false {
        didSet { applyMix() }
    }
    @Published var solo: Bool = false {
        didSet { onSoloChanged?() }
    }
    var onSoloChanged: (() -> Void)?
    var soloSuppressed: Bool = false {
        didSet { applyMix() }
    }
    /// 正規化フェーダー値（表示・機材投影・判定用）。音へ掛けるのは `effectiveLinearGain`
    var effectiveGain: Float { mute || soloSuppressed ? 0 : gain }
    /// 実効フェーダー倍率（0.8 = 0 dB / 1.0 = +6 dB）
    var effectiveLinearGain: Float { AudioGainMath.faderLinearGain(from: effectiveGain) }

    @Published private(set) var levelLeft: Float = 0
    @Published private(set) var levelRight: Float = 0
    var level: Float { max(levelLeft, levelRight) }
    let isStereo = true
    @Published private(set) var peakHold: Float = 0
    @Published private(set) var clipped: Bool = false
    @Published private(set) var audioFXNodes: [PluginNode] = []
    @Published private(set) var outputTarget: AudioOutputTarget = .master
    @Published private(set) var sends: [Int: Float] = [:]
    @Published var knobMappings: [FaceKnobMapping] = []
    @Published var focusedNodeID: UUID?

    let inputMixer = AVAudioMixerNode()
    let outputMixer = AVAudioMixerNode()
    /// Bus FX があるときだけグラフに居る（FX は `AVAudioMixing` ではないので、ここの接続で音量・Pan を掛ける）
    let faderMixer = AVAudioMixerNode()
    var sendMixers: [Int: AVAudioMixerNode] = [:]
    private weak var tappedNode: AVAudioNode?
    /// Roving Probe 用: Post-Fader 再現のフェーダー値と、メーター Tap からの分岐（design/19）
    let probeGain = ProbeGainCell()
    var probeBranch: ProbeTapBranch?

    init(index: Int) {
        self.index = index
    }

    var focusedNode: PluginNode? {
        if let id = focusedNodeID, let found = audioFXNodes.first(where: { $0.id == id }) {
            return found
        }
        return audioFXNodes.first
    }

    func setAudioFXNodes(_ nodes: [PluginNode]) {
        audioFXNodes = nodes
        if let focusedNodeID, !nodes.contains(where: { $0.id == focusedNodeID }) {
            self.focusedNodeID = nodes.first?.id
        } else if focusedNodeID == nil {
            focusedNodeID = nodes.first?.id
        }
        applyMix()
    }

    func setOutputTarget(_ target: AudioOutputTarget) {
        outputTarget = target
    }

    func setSendLevel(_ level: Float, forBus busIndex: Int) {
        let clamped = min(1, max(0, level))
        if clamped <= 0 {
            sends.removeValue(forKey: busIndex)
        } else {
            sends[busIndex] = clamped
        }
        sendMixers[busIndex]?.outputVolume = clamped
    }

    func applyMix() {
        let fader = effectiveLinearGain
        probeGain.value = fader
        outputMixer.outputVolume = 1.0
        let hasFX = audioFXNodes.contains { $0.avAudioUnit != nil }
        inputMixer.volume = hasFX ? 1.0 : fader
        inputMixer.pan = hasFX ? 0 : pan
        for fx in audioFXNodes {
            (fx.avAudioUnit as? AVAudioMixing)?.volume = 1.0
            (fx.avAudioUnit as? AVAudioMixing)?.pan = 0
        }
        faderMixer.volume = fader
        faderMixer.pan = pan
    }

    func ingestSampledPeak(_ postFaderPeak: Float) {
        ingestSampledPeak(left: postFaderPeak, right: postFaderPeak)
    }

    func ingestSampledPeak(left: Float, right: Float) {
        // 値が変わったときだけ書く（無音アイドルで objectWillChange を空撃ちしない — fix-menu-stability）
        let nextLeft = AudioMeterMath.nextLevel(current: levelLeft, newPeak: left)
        if nextLeft != levelLeft { levelLeft = nextLeft }
        let nextRight = AudioMeterMath.nextLevel(current: levelRight, newPeak: right)
        if nextRight != levelRight { levelRight = nextRight }
        let postFaderPeak = max(left, right)
        let nextHold = AudioMeterMath.updatedPeakHold(currentHold: peakHold, newPeak: postFaderPeak)
        if nextHold != peakHold { peakHold = nextHold }
        let nextClipped = AudioMeterMath.isClipped(alreadyClipped: clipped, newPeak: postFaderPeak)
        if nextClipped != clipped { clipped = nextClipped }
    }

    func resetPeakHold() {
        if peakHold != 0 { peakHold = 0 }
        if clipped { clipped = false }
    }

    func resetMeterState() {
        levelLeft = 0
        levelRight = 0
        resetPeakHold()
    }

    func refreshLevelTap(install: Bool) {
        if let tapped = tappedNode, tapped.engine != nil {
            tapped.removeTap(onBus: 0)
        }
        tappedNode = nil
        guard install else { return }
        let target: AVAudioNode = audioFXNodes.last?.avAudioUnit ?? inputMixer
        guard target.engine != nil else { return }
        let branch = probeBranch
        target.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] buffer, _ in
            // Probe は二重 Tap を張らず、このメーター Tap から分岐する（FX 無し Bus の Post-Fader）
            branch?.forward(buffer)
            let peak = AudioMeterMath.stereoPeakAmplitude(of: buffer)
            DispatchQueue.main.async {
                guard let self else { return }
                let balance = AudioGainMath.panBalance(self.pan)
                let fader = self.effectiveLinearGain
                self.ingestSampledPeak(left: peak.left * fader * balance.left, right: peak.right * fader * balance.right)
            }
        }
        tappedNode = target
    }

    func refreshStateCaches() {
        for node in audioFXNodes { node.refreshStateCache() }
    }

    var isDefaultState: Bool {
        customName == nil && rotoColor == nil && abs(gain - 0.8) < 0.0001
            && abs(pan) < 0.0001 && !mute && !solo && audioFXNodes.isEmpty
            && outputTarget == .master && sends.isEmpty && knobMappings.isEmpty
    }

    func snapshot() -> BusSnapshot? {
        guard !isDefaultState else { return nil }
        return BusSnapshot(
            index: index,
            customName: customName,
            rotoColor: rotoColor,
            gain: gain,
            pan: abs(pan) < 0.0001 ? nil : pan,
            mute: mute ? true : nil,
            solo: solo ? true : nil,
            audioFX: audioFXNodes.isEmpty ? nil : audioFXNodes.map { $0.snapshot() },
            outputTarget: outputTarget == .master ? nil : outputTarget,
            sends: sends.isEmpty ? nil : sends,
            knobs: knobMappings.isEmpty ? nil : knobMappings)
    }

    func resetToDefaults() {
        customName = nil
        rotoColor = nil
        gain = 0.8
        pan = 0
        mute = false
        solo = false
        outputTarget = .master
        sends = [:]
        knobMappings = []
        focusedNodeID = nil
        levelLeft = 0
        levelRight = 0
        resetPeakHold()
    }
}

extension BusStrip: KnobControllableStrip {
    var stripTarget: MixStripTarget { .bus(index) }
    var rotoTrackKey: Int { 1000 + index }
    var stripDisplayName: String? { busName }
    var stackPluginNodes: [PluginNode] { audioFXNodes }
    var defaultMacroNodeID: UUID? { audioFXNodes.first?.id }

    func parameter(for mapping: FaceKnobMapping) -> AUParameter? {
        if let targetID = mapping.nodeID {
            guard let target = audioFXNodes.first(where: { $0.id == targetID }) else { return nil }
            return target.auAudioUnit.parameterTree?.parameter(withAddress: mapping.address)
        }
        return audioFXNodes.first?.auAudioUnit.parameterTree?.parameter(withAddress: mapping.address)
    }
}

/// Master ストリップ（mainMixer 後段の Audio FX スタック + 最終出口ミキサー）。
@MainActor
final class MasterStrip: ObservableObject {
    @Published private(set) var levelLeft: Float = 0
    @Published private(set) var levelRight: Float = 0
    var level: Float { max(levelLeft, levelRight) }
    let isStereo = true
    @Published private(set) var peakHold: Float = 0
    @Published private(set) var clipped: Bool = false
    @Published private(set) var audioFXNodes: [PluginNode] = []
    @Published var focusedNodeID: UUID?
    let outputMixer = AVAudioMixerNode()

    func ingestSampledPeak(_ peak: Float) {
        ingestSampledPeak(left: peak, right: peak)
    }

    func ingestSampledPeak(left: Float, right: Float) {
        // 値が変わったときだけ書く（無音アイドルで objectWillChange を空撃ちしない — fix-menu-stability）
        let nextLeft = AudioMeterMath.nextLevel(current: levelLeft, newPeak: left)
        if nextLeft != levelLeft { levelLeft = nextLeft }
        let nextRight = AudioMeterMath.nextLevel(current: levelRight, newPeak: right)
        if nextRight != levelRight { levelRight = nextRight }
        let peak = max(left, right)
        let nextHold = AudioMeterMath.updatedPeakHold(currentHold: peakHold, newPeak: peak)
        if nextHold != peakHold { peakHold = nextHold }
        let nextClipped = AudioMeterMath.isClipped(alreadyClipped: clipped, newPeak: peak)
        if nextClipped != clipped { clipped = nextClipped }
    }

    func resetPeakHold() {
        if peakHold != 0 { peakHold = 0 }
        if clipped { clipped = false }
    }

    func resetMeterState() {
        levelLeft = 0
        levelRight = 0
        resetPeakHold()
    }

    var focusedNode: PluginNode? {
        if let id = focusedNodeID, let found = audioFXNodes.first(where: { $0.id == id }) {
            return found
        }
        return audioFXNodes.first
    }

    func setAudioFXNodes(_ nodes: [PluginNode]) {
        audioFXNodes = nodes
        if let focusedNodeID, !nodes.contains(where: { $0.id == focusedNodeID }) {
            self.focusedNodeID = nodes.first?.id
        } else if focusedNodeID == nil {
            focusedNodeID = nodes.first?.id
        }
    }

    func refreshStateCaches() {
        for node in audioFXNodes { node.refreshStateCache() }
    }
}
