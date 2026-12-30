//! インストゥルメントラック & 直列プラグインスタック / Bus 1〜8 / Master（design/06 §4・design/17）。
//!
//! AVAudioEngine に 64 トラック + ドラム + 常設 8 Bus + Master スタックを構成する。
//! 各 Track は [MIDI FX 0..N] → [Instrument 0..1] → [Audio FX 0..N] → [Channel Mixer] を持ち、
//! Bus 1〜8 と Master も同じ Audio FX 直列スタックを持つ。

import AppKit
import AVFoundation
import Combine
import os.lock

enum AudioUnitLoading {
    static func isBuiltIn(_ description: AudioComponentDescription) -> Bool {
        [
            LadySynth.registeredDescription, LadyFM.registeredDescription, LadySampler.registeredDescription,
            LadyMultiSampler.registeredDescription, LadyRed.registeredDescription, LadyTape.registeredDescription,
        ].contains {
            $0.componentType == description.componentType
                && $0.componentSubType == description.componentSubType
                && $0.componentManufacturer == description.componentManufacturer
        }
    }

    static func options(
        for description: AudioComponentDescription,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        outOfProcessRequired: Bool = Bundle.main.object(forInfoDictionaryKey: "LadylandAUOutOfProcess") as? Bool ?? false
    ) -> AudioComponentInstantiationOptions {
        // プロセス内登録の自作音源は hosting service から見えない。
        return !isBuiltIn(description) && (outOfProcessRequired || environment["LADYLAND_AU_OUT_OF_PROCESS"] == "1")
            ? .loadOutOfProcess : []
    }
}

/// MIDI バイト列の生成 — 純関数（テスト対象）
enum MIDIBytes {
    /// 全 16ch への All Notes Off (CC123) + サスティンオフ (CC64=0)。
    static func allNotesOff() -> [[UInt8]] {
        (0..<16).flatMap { channel -> [[UInt8]] in
            let status = UInt8(0xB0 | channel)
            return [[status, 64, 0], [status, 123, 0]]
        }
    }
}

@MainActor
enum BusFollowing {
    /// **既定 on**。`LADYLAND_BUS_FOLLOW=0` でだけ切れる。
    static var enabled = ProcessInfo.processInfo.environment["LADYLAND_BUS_FOLLOW"] != "0"

    static var describe: String {
        enabled
            ? "bus-follow: on — 出力バスをデバイスのレートへ追従させる（既定。"
                + "LADYLAND_BUS_FOLLOW=0 で切る）"
            : "bus-follow: off — バスは 44.1kHz 固定（LADYLAND_BUS_FOLLOW=0）"
    }
}

/// 楽器スロット（Track / Drum）1 つ分の状態
@MainActor
final class InstrumentSlot: ObservableObject, Identifiable {
    let index: Int

    /// 前段 MIDI FX スタック（直列 0..N）
    @Published fileprivate(set) var midiFXNodes: [PluginNode] = []

    /// 先頭音源ノード（nil = 音源未ロード）
    @Published fileprivate(set) var instrumentNode: PluginNode?

    /// 後段 Audio FX スタック（直列 0..N）
    @Published fileprivate(set) var audioFXNodes: [PluginNode] = []

    /// FocusPane で現在フォーカスしているプラグイン個体 ID（nil = 先頭音源優先で自動選択）
    @Published var focusedNodeID: UUID?

    /// ロード済みの先頭音源 AU ノード（nil = 音源未ロード。既存互換プロパティ）
    var audioUnit: AVAudioUnit? { instrumentNode?.avAudioUnit }

    /// 先頭音源の表示名（空スロットは nil）
    var displayName: String? { instrumentNode?.name }

    /// この Track に積まれている全プラグイン（MIDI FX → 音源 → Audio FX の直列順）
    var allNodes: [PluginNode] {
        var list = midiFXNodes
        if let instrumentNode { list.append(instrumentNode) }
        list.append(contentsOf: audioFXNodes)
        return list
    }

    /// FocusPane / エディタ操作の対象ノード
    var focusedNode: PluginNode? {
        if let id = focusedNodeID, let matched = allNodes.first(where: { $0.id == id }) {
            return matched
        }
        return instrumentNode ?? audioFXNodes.first ?? midiFXNodes.first
    }

    /// 出力先（Master [既定] または Bus 0..<8）
    @Published fileprivate(set) var outputTarget: AudioOutputTarget = .master

    /// Post-Fader Aux Send（Bus index 0..<8 -> 送出量 0...1）
    @Published fileprivate(set) var sends: [Int: Float] = [:]

    /// スロットのマスター音量 0.0-1.0（↑↓ キーと GUI フェーダーが動かす）
    @Published var gain: Float = 0.8 {
        didSet { applyGain() }
    }

    /// ミュート。gain とは独立 — 解除でフェーダー位置がそのまま戻る。
    @Published var mute: Bool = false {
        didSet { applyGain() }
    }

    @Published var pan: Float = 0 { didSet { applyGain() } }
    @Published var solo = false { didSet { onSoloChanged?() } }
    var onSoloChanged: (() -> Void)?
    var soloSuppressed = false { didSet { applyGain() } }
    /// 正規化フェーダー値（表示・機材投影・判定用）。音へ掛けるのは `effectiveLinearGain`
    var effectiveGain: Float { mute || soloSuppressed ? 0 : gain }
    /// 実効フェーダー倍率（0.8 = 0 dB / 1.0 = +6 dB）
    var effectiveLinearGain: Float { AudioGainMath.faderLinearGain(from: effectiveGain) }

    /// INST 出口の Trim（dB、-12...+18）。音源に付く値 — 音源を外す / 差し替えると 0 dB へ戻る
    @Published var trimDB: Float = 0 {
        didSet { applyGain() }
    }
    var trimLinear: Float { AudioGainMath.dbToLinear(AudioGainMath.clampedTrimDB(trimDB)) }

    /// トラックカラー（ROTO 83 色パレットの index。nil = 未設定）。席の属性。
    @Published var rotoColor: UInt8?

    /// トラック名（nil = プラグイン名にフォールバック）。席の属性。
    @Published var customName: String?

    /// 表示に使うトラック名: **トラック名 > プラグイン名**
    var trackName: String? { customName ?? displayName }

    /// バンドのパート（Guitar / Bass / Drums / Kbd）の明示指定。nil = 名前から推論（`effectivePart`）
    @Published var explicitPart: BandPart?

    /// Compose の演者コンテナと club-field `sound.*` ステムが使う実効パート
    var effectivePart: BandPart {
        explicitPart ?? BandPart.infer(
            customName: customName,
            instrumentName: instrumentNode?.name,
            isDrumSlot: index == InstrumentRack.trackCount)
    }

    /// 出力ピークレベル（リニア。Post-FX / Post-Fader / Post-Pan レベルメーター表示用）
    @Published private(set) var levelLeft: Float = 0
    @Published private(set) var levelRight: Float = 0
    var level: Float { max(levelLeft, levelRight) }
    /// 終端（最終 FX または音源）の出力が 2ch 以上か（未ロードは false）
    @Published private(set) var isStereo = false
    /// Produce / Mixer 用 Peak Hold 最大値（明示リセットまで保持）
    @Published private(set) var peakHold: Float = 0
    /// 0 dBFS 超過クリップラッチ（明示リセットまで保持）
    @Published private(set) var clipped: Bool = false

    /// Keystage / ROTO ノブ → AU パラメータ割当
    @Published var knobMappings: [FaceKnobMapping] = []

    /// この席の棚 — 非アクティブな draft たち（design/06 §8 Drafts）
    @Published private(set) var drafts: [Draft] = []

    /// この席の既定（mako 要望 2026-08-06）
    @Published private(set) var defaultSnapshot: Draft?

    /// Post-FX 終端ミキサー & Aux Send 分岐ミキサー
    fileprivate var outputMixer = AVAudioMixerNode()
    /// 後段 FX があるときだけグラフに居る 2 段。FX（`AVAudioUnitEffect`）は `AVAudioMixing` ではなく
    /// 自分では音量・Pan を持てないので、入口（INST → trimMixer）と出口（faderMixer → outputMixer）の接続で掛ける
    fileprivate var trimMixer = AVAudioMixerNode()
    fileprivate var faderMixer = AVAudioMixerNode()
    fileprivate var sendMixers: [Int: AVAudioMixerNode] = [:]
    fileprivate weak var lastSamplerEffect: AVAudioNode?
    private weak var tappedNode: AVAudioNode?
    /// Roving Probe 用: Post-Fader 再現のフェーダー値（席の属性）と MIDI 観測口（design/19）
    let probeGain = ProbeGainCell()
    /// Roving Probe 用: INST 直後の Trim 倍率
    let probeTrimGain = ProbeGainCell()
    var midiProbe: MIDIProbeTap?
    private var preRenderObserverToken: Int?
    private weak var observedInstrumentAU: AUAudioUnit?

    nonisolated var id: Int { index }

    init(index: Int) {
        self.index = index
    }

    /// 全ノード（MIDI FX / 音源 / Audio FX）の fullState キャッシュを更新する（音の節目でだけ呼ぶ）
    func refreshStateCache() {
        for node in midiFXNodes { node.refreshStateCache() }
        instrumentNode?.refreshStateCache()
        for node in audioFXNodes { node.refreshStateCache() }
    }

    fileprivate func setInstrumentNode(_ node: PluginNode?, lastSamplerFX: AVAudioNode?) {
        removePreRenderObserver()
        instrumentNode = node
        lastSamplerEffect = lastSamplerFX
        if focusedNodeID == nil || (node != nil && !allNodes.contains(where: { $0.id == focusedNodeID })) {
            focusedNodeID = node?.id
        }
        installPreRenderObserverIfNeeded()
        applyGain()
    }

    fileprivate func setMIDIFXNodes(_ nodes: [PluginNode]) {
        midiFXNodes = nodes
        normalizeFocus()
        installPreRenderObserverIfNeeded()
    }

    fileprivate func setAudioFXNodes(_ nodes: [PluginNode]) {
        audioFXNodes = nodes
        normalizeFocus()
        installPreRenderObserverIfNeeded()
        applyGain()
    }

    fileprivate func normalizeFocus() {
        if let focusedNodeID, allNodes.contains(where: { $0.id == focusedNodeID }) {
            return
        }
        focusedNodeID = (instrumentNode ?? audioFXNodes.first ?? midiFXNodes.first)?.id
    }

    private struct MIDITargetToken: Hashable {
        let slotIndex: Int
        let activeStageIDs: [UUID]
        let instrumentID: UUID?
        let activeMusicFXIDs: [UUID]
    }

    /// MIDIRouter（CoreMIDI / PC キー演奏）から `@MainActor` を踏まずに直列 MIDI FX + 音源/aumf へ送る配送先
    func midiDeliveryTarget() -> MIDIDeliveryTarget? {
        var sinks: [MIDIDeliveryTarget.Sink] = []
        if let instUnit = instrumentNode?.avAudioUnit {
            sinks.append(
                MIDIDeliveryTarget.Sink(
                    scheduleBlock: instUnit.auAudioUnit.scheduleMIDIEventBlock,
                    instrument: instUnit as? AVAudioUnitMIDIInstrument))
        }
        var activeMusicFXIDs: [UUID] = []
        for fx in audioFXNodes where !fx.bypassed && fx.description.componentType == kAudioUnitType_MusicEffect {
            activeMusicFXIDs.append(fx.id)
            sinks.append(
                MIDIDeliveryTarget.Sink(
                    scheduleBlock: fx.auAudioUnit.scheduleMIDIEventBlock,
                    instrument: fx.avAudioUnit as? AVAudioUnitMIDIInstrument))
        }
        let activeMIDINodes = midiFXNodes.filter { !$0.bypassed && $0.midiStage != nil }
        let activeIndices = midiFXNodes.indices.filter { !midiFXNodes[$0].bypassed && midiFXNodes[$0].midiStage != nil }
        guard !sinks.isEmpty || !activeMIDINodes.isEmpty else { return nil }
        let token = MIDITargetToken(
            slotIndex: index,
            activeStageIDs: activeMIDINodes.map(\.id),
            instrumentID: instrumentNode?.id,
            activeMusicFXIDs: activeMusicFXIDs)
        return MIDIDeliveryTarget(
            identityToken: AnyHashable(token),
            midiStages: activeMIDINodes.compactMap(\.midiStage),
            sinks: sinks,
            probe: midiProbe,
            probeRanges: MIDIProbeTap.stageRanges(activeIndices: activeIndices, totalStages: midiFXNodes.count))
    }

    /// 時間駆動型 `aumi`（アルペジエータ等）がレンダー量子ごとにクロック進行できるよう、
    /// 音源の PreRender で非 Bypass の MIDI FX チェーンを全段 trylock（非ブロッキング）駆動する。
    private func installPreRenderObserverIfNeeded() {
        removePreRenderObserver()
        guard !midiFXNodes.isEmpty, let instAU = instrumentNode?.auAudioUnit else { return }
        let stages: [(MIDIFXStageBox, AUAudioUnit)] = midiFXNodes.compactMap { node in
            guard let stage = node.midiStage else { return nil }
            return (stage, node.auAudioUnit)
        }
        guard !stages.isEmpty else { return }
        let downstreamSchedule = instAU.scheduleMIDIEventBlock
        let downstreamSampler = instAU as? LadyMultiSampler
        let fxSchedules: [AUScheduleMIDIEventBlock?] = audioFXNodes.compactMap { node in
            guard !node.bypassed, node.description.componentType == kAudioUnitType_MusicEffect else { return nil }
            return node.auAudioUnit.scheduleMIDIEventBlock
        }
        let probe = midiProbe
        let token = instAU.token { actionFlags, timestamp, frameCount, _ in
            guard actionFlags.contains(.unitRenderAction_PreRender) else { return }
            var generated: [[UInt8]] = []
            for (idx, pair) in stages.enumerated() {
                let (stage, au) = pair
                if au.shouldBypassEffect { continue }
                let inputs = idx == 0 ? [] : generated
                generated = stage.tickRenderQuantum(
                    inputs: inputs, timestamp: timestamp, frameCount: frameCount)
            }
            guard !generated.isEmpty else { return }
            probe?.observeInstrumentInput(generated)
            // 時間駆動 aumi の非同期クロック排出は物理パッド操作ではないため、
            // LadyMultiSampler では常に発音専用（LLMSMIDIDirect）へ配信する
            for ev in generated where !ev.isEmpty {
                if let downstreamSampler {
                    downstreamSampler.sendDirectMIDI(ev)
                    ev.withUnsafeBufferPointer { ptr in
                        for fxSched in fxSchedules {
                            fxSched?(AUEventSampleTimeImmediate, 0, ev.count, ptr.baseAddress!)
                        }
                    }
                } else {
                    ev.withUnsafeBufferPointer { ptr in
                        downstreamSchedule?(AUEventSampleTimeImmediate, 0, ev.count, ptr.baseAddress!)
                        for fxSched in fxSchedules {
                            fxSched?(AUEventSampleTimeImmediate, 0, ev.count, ptr.baseAddress!)
                        }
                    }
                }
            }
        }
        preRenderObserverToken = token
        observedInstrumentAU = instAU
    }

    fileprivate func removePreRenderObserver() {
        if let token = preRenderObserverToken, let au = observedInstrumentAU {
            au.removeRenderObserver(token)
        }
        preRenderObserverToken = nil
        observedInstrumentAU = nil
    }

    /// タイル並び替え・昇格用の中身取り出し（engine 上の接続を維持したまま席だけ移す）
    fileprivate func releaseContents() -> SlotContents {
        refreshLevelTap(install: false)
        let contents = SlotContents(
            midiFXNodes: midiFXNodes,
            instrumentNode: instrumentNode,
            audioFXNodes: audioFXNodes,
            focusedNodeID: focusedNodeID,
            outputTarget: outputTarget,
            sends: sends,
            outputMixer: outputMixer,
            trimMixer: trimMixer,
            faderMixer: faderMixer,
            sendMixers: sendMixers,
            lastSamplerEffect: lastSamplerEffect,
            gain: gain,
            trimDB: trimDB,
            mute: mute,
            pan: pan,
            solo: solo,
            rotoColor: rotoColor,
            customName: customName,
            explicitPart: explicitPart,
            knobMappings: knobMappings,
            levelLeft: levelLeft,
            levelRight: levelRight,
            peakHold: peakHold,
            clipped: clipped
        )
        removePreRenderObserver()
        midiFXNodes = []
        instrumentNode = nil
        audioFXNodes = []
        focusedNodeID = nil
        outputTarget = .master
        sends = [:]
        outputMixer = AVAudioMixerNode()
        trimMixer = AVAudioMixerNode()
        faderMixer = AVAudioMixerNode()
        sendMixers = [:]
        lastSamplerEffect = nil
        trimDB = 0
        clearLevels()
        resetPeakHold()
        knobMappings = []
        return contents
    }

    fileprivate func adoptContents(_ contents: SlotContents, installTap: Bool) {
        removePreRenderObserver()
        outputMixer = contents.outputMixer
        trimMixer = contents.trimMixer
        faderMixer = contents.faderMixer
        sendMixers = contents.sendMixers
        lastSamplerEffect = contents.lastSamplerEffect
        midiFXNodes = contents.midiFXNodes
        instrumentNode = contents.instrumentNode
        audioFXNodes = contents.audioFXNodes
        focusedNodeID = contents.focusedNodeID
        outputTarget = contents.outputTarget
        sends = contents.sends
        gain = contents.gain
        trimDB = contents.trimDB
        mute = contents.mute
        pan = contents.pan
        solo = contents.solo
        rotoColor = contents.rotoColor
        customName = contents.customName
        explicitPart = contents.explicitPart
        knobMappings = contents.knobMappings
        levelLeft = contents.levelLeft
        levelRight = contents.levelRight
        peakHold = contents.peakHold
        clipped = contents.clipped
        installPreRenderObserverIfNeeded()
        applyGain()
        refreshIsStereo()
        refreshLevelTap(install: installTap)
    }

    fileprivate func detachAll() {
        refreshLevelTap(install: false)
        removePreRenderObserver()
        for node in midiFXNodes { node.tearDownMIDIRenderResourcesIfNeeded() }
        midiFXNodes = []
        instrumentNode = nil
        audioFXNodes = []
        focusedNodeID = nil
        lastSamplerEffect = nil
        trimDB = 0
        clearLevels()
        resetPeakHold()
        knobMappings = []
    }

    private func clearLevels() {
        levelLeft = 0
        levelRight = 0
        refreshIsStereo()
    }

    /// 終端の出力チャンネル数を見直す（グラフを組み直したとき）
    fileprivate func refreshIsStereo() {
        let tail = instrumentNode == nil ? nil : upstreamBeforeOutputMixer()
        let next = tail.map { $0.numberOfOutputs > 0 && $0.outputFormat(forBus: 0).channelCount >= 2 } ?? false
        if next != isStereo { isStereo = next }
    }

    /// アドレスで AU パラメータを引く。`nodeID` が明示指定されている場合は該当ノードのみから引き、
    /// 削除済み `nodeID` が別プラグインの同アドレスへ誤フォールバックしないようにする。
    func parameter(at address: UInt64, nodeID: UUID? = nil) -> AUParameter? {
        if let nodeID {
            guard let target = allNodes.first(where: { $0.id == nodeID }) else { return nil }
            return target.auAudioUnit.parameterTree?.parameter(withAddress: address)
        }
        let fallback = instrumentNode ?? focusedNode
        return fallback?.auAudioUnit.parameterTree?.parameter(withAddress: address)
    }

    /// 割当 UI 用のパラメータ列挙（先頭音源。Step 2 で全ノード横断へ拡張）
    var parameterList: [AUParameter] {
        (instrumentNode ?? focusedNode)?.auAudioUnit.parameterTree?.allParameters ?? []
    }

    fileprivate func upstreamBeforeOutputMixer() -> AVAudioNode? {
        if let lastFX = audioFXNodes.last?.avAudioUnit {
            return lastFX
        }
        if let inst = instrumentNode?.avAudioUnit {
            if inst.auAudioUnit is LadySampler, let lastSamplerEffect {
                return lastSamplerEffect
            }
            return inst
        }
        return nil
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

    fileprivate func refreshLevelTap(install: Bool) {
        if let tapped = tappedNode, tapped.engine != nil {
            tapped.removeTap(onBus: 0)
        }
        tappedNode = nil
        guard install, let target = audioFXNodes.last?.avAudioUnit ?? instrumentNode?.avAudioUnit,
              target.engine != nil
        else { return }
        target.installTap(onBus: 0, bufferSize: 2048, format: nil) { [weak self] buffer, _ in
            let peak = AudioMeterMath.stereoPeakAmplitude(of: buffer)
            DispatchQueue.main.async {
                guard let self else { return }
                let gain = self.meterTapGain
                self.ingestSampledPeak(left: peak.left * gain.left, right: peak.right * gain.right)
            }
        }
        tappedNode = target
    }

    /// メーター Tap の生ピークを Post-Fader / Post-Pan に直す左右倍率。
    /// Tap 先が音源そのものなら Trim も掛ける（FX の出力には既に Trim が乗っている — 二重に掛けない）
    var meterTapGain: (left: Float, right: Float) {
        let tapsFX = audioFXNodes.last?.avAudioUnit != nil
        let gain = effectiveLinearGain * (tapsFX ? 1 : trimLinear)
        let balance = AudioGainMath.panBalance(pan)
        return (gain * balance.left, gain * balance.right)
    }

    fileprivate func applyGain() {
        let inst = instrumentNode?.avAudioUnit
        let hasPostFX = inst == nil || upstreamBeforeOutputMixer() !== inst
        let trim = trimLinear
        let fader = effectiveLinearGain
        probeTrimGain.value = trim
        probeGain.value = hasPostFX ? fader : trim * fader

        outputMixer.outputVolume = 1.0
        // FX 有り: INST →(trim)→ trimMixer → FX… → faderMixer →(fader / pan)→ outputMixer
        // FX 無し: INST →(trim × fader / pan)→ outputMixer
        (inst as? AVAudioMixing)?.volume = hasPostFX ? trim : trim * fader
        (inst as? AVAudioMixing)?.pan = hasPostFX ? 0 : pan
        for fx in audioFXNodes {
            (fx.avAudioUnit as? AVAudioMixing)?.volume = 1.0
            (fx.avAudioUnit as? AVAudioMixing)?.pan = 0
        }
        faderMixer.volume = fader
        faderMixer.pan = pan
    }

    /// MIDI バイト列を前段 MIDI FX スタックへ直列に通してから音源（および aumf）へ送る。
    /// `fromSequencer == true` のとき、`LadyMultiSampler` へは `LLMSMIDIDirect`（ゲート非経由）で送り、
    /// `Pad Learn` / 割当待機 / `FLOW` 操作子を誤発火させない。
    func sendMIDI(_ bytes: [UInt8], fromSequencer: Bool = false) {
        guard bytes.count >= 1 else { return }
        guard instrumentNode != nil || !midiFXNodes.isEmpty else { return }

        var events: [[UInt8]] = [bytes]
        // Roving Probe（design/19）: 監視中だけ段の範囲を組む。平時は原子読み 1 回
        let probe = midiProbe?.isArmed == true ? midiProbe : nil
        let ranges = probe.map { _ in
            MIDIProbeTap.stageRanges(
                activeIndices: midiFXNodes.indices.filter { !midiFXNodes[$0].bypassed && midiFXNodes[$0].midiStage != nil },
                totalStages: midiFXNodes.count)
        }
        if let probe, let ranges { probe.observe(events, input: true, stages: ranges.input) }
        var activeStep = 0
        for node in midiFXNodes where !node.bypassed {
            guard let stage = node.midiStage else { continue }
            events = stage.processImmediate(events)
            if let probe, let ranges, activeStep < ranges.after.count {
                probe.observe(events, input: false, stages: ranges.after[activeStep])
            }
            activeStep += 1
            if events.isEmpty { return }
        }
        probe?.observeInstrumentInput(events)
        for ev in events where !ev.isEmpty {
            deliverMIDIDirectlyToAudioNodes(ev, fromSequencer: fromSequencer)
        }
    }

    /// MIDI FX を経由せず音源・aumf へ直接送る（Bypass 切替時の消音や最終段配信用）
    fileprivate func deliverMIDIDirectlyToAudioNodes(_ bytes: [UInt8], fromSequencer: Bool = false) {
        guard !bytes.isEmpty else { return }
        if let unit = instrumentNode?.avAudioUnit {
            if fromSequencer, let sampler = unit.auAudioUnit as? LadyMultiSampler {
                sampler.sendDirectMIDI(bytes)
            } else if let schedule = unit.auAudioUnit.scheduleMIDIEventBlock {
                bytes.withUnsafeBufferPointer { ptr in
                    schedule(AUEventSampleTimeImmediate, 0, bytes.count, ptr.baseAddress!)
                }
            } else if let instrument = unit as? AVAudioUnitMIDIInstrument {
                let status = bytes[0]
                let data1 = bytes.count > 1 ? bytes[1] : 0
                let data2 = bytes.count > 2 ? bytes[2] : 0
                instrument.sendMIDIEvent(status, data1: data1, data2: data2)
            }
        }
        for fx in audioFXNodes where !fx.bypassed && fx.description.componentType == kAudioUnitType_MusicEffect {
            if let schedule = fx.auAudioUnit.scheduleMIDIEventBlock {
                bytes.withUnsafeBufferPointer { ptr in
                    schedule(AUEventSampleTimeImmediate, 0, bytes.count, ptr.baseAddress!)
                }
            } else if let musicFX = fx.avAudioUnit as? AVAudioUnitMIDIInstrument {
                let status = bytes[0]
                let data1 = bytes.count > 1 ? bytes[1] : 0
                let data2 = bytes.count > 2 ? bytes[2] : 0
                musicFX.sendMIDIEvent(status, data1: data1, data2: data2)
            }
        }
    }

    /// 全 16ch に All Notes Off (CC123) + サスティンオフ (CC64=0) を送る
    func allNotesOff() {
        for bytes in MIDIBytes.allNotesOff() {
            if !midiFXNodes.isEmpty {
                sendMIDI(bytes)
            }
            deliverMIDIDirectlyToAudioNodes(bytes)
        }
    }

    /// 現在の状態のスナップショット（fullState はキャッシュを読む）
    func snapshot() -> SlotSnapshot? {
        let hasStack = instrumentNode != nil || !midiFXNodes.isEmpty || !audioFXNodes.isEmpty
        let hasRouting = outputTarget != .master || !sends.isEmpty
        if !hasStack {
            guard !drafts.isEmpty || defaultSnapshot != nil || rotoColor != nil
                || customName != nil || explicitPart != nil || gain != 0.8
                || AudioGainMath.persistedTrimDB(trimDB) != nil || mute || pan != 0 || solo || hasRouting
            else { return nil }
            var snap = SlotSnapshot(
                index: index, componentType: 0, componentSubType: 0,
                componentManufacturer: 0, name: "", gain: gain, state: nil, knobs: nil)
            snap.trimDB = AudioGainMath.persistedTrimDB(trimDB)
            snap.mute = mute ? true : nil
            snap.pan = pan
            snap.solo = solo
            snap.rotoColor = rotoColor
            snap.customName = customName
            snap.part = explicitPart
            snap.drafts = drafts.isEmpty ? nil : drafts
            snap.defaultSnapshot = defaultSnapshot
            snap.outputTarget = outputTarget == .master ? nil : outputTarget
            snap.sends = sends.isEmpty ? nil : sends
            return snap
        }

        let desc = instrumentNode?.description ?? AudioComponentDescription(
            componentType: 0, componentSubType: 0, componentManufacturer: 0,
            componentFlags: 0, componentFlagsMask: 0)
        var snap = SlotSnapshot(
            index: index,
            componentType: desc.componentType,
            componentSubType: desc.componentSubType,
            componentManufacturer: desc.componentManufacturer,
            name: instrumentNode?.name ?? "",
            gain: gain,
            state: instrumentNode?.cachedState,
            knobs: knobMappings.isEmpty ? nil : knobMappings
        )
        snap.trimDB = AudioGainMath.persistedTrimDB(trimDB)
        snap.instrumentNodeID = instrumentNode?.id
        snap.midiFX = midiFXNodes.isEmpty ? nil : midiFXNodes.map { $0.snapshot() }
        snap.audioFX = audioFXNodes.isEmpty ? nil : audioFXNodes.map { $0.snapshot() }
        snap.outputTarget = outputTarget == .master ? nil : outputTarget
        snap.sends = sends.isEmpty ? nil : sends
        snap.mute = mute ? true : nil
        snap.pan = pan
        snap.solo = solo
        snap.rotoColor = rotoColor
        snap.customName = customName
        snap.part = explicitPart
        snap.drafts = drafts.isEmpty ? nil : drafts
        snap.defaultSnapshot = defaultSnapshot
        return snap
    }

    /// スナップショットの属性と各ノードの fullState を適用する（ノードのロード済みが前提）
    func applySnapshot(_ snap: SlotSnapshot) {
        instrumentNode?.applyState(snap.state)
        for fxSnap in snap.midiFX ?? [] {
            midiFXNodes.first(where: { $0.id == fxSnap.id })?.applyState(fxSnap.state)
        }
        for fxSnap in snap.audioFX ?? [] {
            audioFXNodes.first(where: { $0.id == fxSnap.id })?.applyState(fxSnap.state)
        }
        outputTarget = snap.outputTarget ?? .master
        sends = (snap.sends ?? [:]).filter { $0.value > 0 }
        for (busIdx, lvl) in sends {
            sendMixers[busIdx]?.outputVolume = lvl
        }
        gain = snap.gain
        trimDB = AudioGainMath.clampedTrimDB(snap.trimDB ?? 0)
        mute = snap.mute ?? false
        pan = min(1, max(-1, snap.pan ?? 0))
        solo = snap.solo ?? false
        rotoColor = snap.rotoColor
        customName = snap.customName
        explicitPart = snap.part
        knobMappings = snap.knobs ?? []
        drafts = snap.drafts ?? []
        defaultSnapshot = snap.defaultSnapshot
    }

    // MARK: - Drafts（design/06 §8）

    func captureDraft() -> Draft? {
        guard instrumentNode != nil || !midiFXNodes.isEmpty || !audioFXNodes.isEmpty else {
            return nil
        }
        refreshStateCache()
        let desc = instrumentNode?.description ?? AudioComponentDescription(
            componentType: 0, componentSubType: 0, componentManufacturer: 0,
            componentFlags: 0, componentFlagsMask: 0)
        // 稼働中ノードと Draft / Default で PluginNode.id が重複して VC 台帳や DB 参照が衝突しないよう新規採番する。
        // 同時に knobMappings 内の nodeID も同じ辞書で張り替え、スタック横断マクロ割当を保存先へ引き継ぐ。
        var idMap: [UUID: UUID] = [:]
        let freshInstID: UUID? = instrumentNode.map { inst in
            let newID = UUID()
            idMap[inst.id] = newID
            return newID
        }
        let freshMIDI: [PluginNodeSnapshot]? = midiFXNodes.isEmpty ? nil : midiFXNodes.map {
            var s = $0.snapshot()
            let newID = UUID()
            idMap[$0.id] = newID
            s.id = newID
            return s
        }
        let freshAudio: [PluginNodeSnapshot]? = audioFXNodes.isEmpty ? nil : audioFXNodes.map {
            var s = $0.snapshot()
            let newID = UUID()
            idMap[$0.id] = newID
            s.id = newID
            return s
        }
        let remappedKnobs: [FaceKnobMapping]? = knobMappings.isEmpty ? nil : knobMappings.map { mapping in
            var copy = mapping
            if let oldID = copy.nodeID, let newID = idMap[oldID] {
                copy.nodeID = newID
            }
            return copy
        }
        return Draft(
            id: UUID(),
            componentType: desc.componentType,
            componentSubType: desc.componentSubType,
            componentManufacturer: desc.componentManufacturer,
            name: instrumentNode?.name ?? audioFXNodes.first?.name ?? midiFXNodes.first?.name ?? "(stack)",
            gain: gain,
            state: instrumentNode?.cachedState,
            knobs: remappedKnobs,
            savedAt: Date(),
            instrumentNodeID: freshInstID,
            midiFX: freshMIDI,
            audioFX: freshAudio,
            trimDB: AudioGainMath.persistedTrimDB(trimDB)
        )
    }

    fileprivate func stashDraft() {
        if let draft = captureDraft() {
            drafts.append(draft)
        }
    }

    /// 今のスタックの写しを棚へ置く（席は外さない — Compose 左リストの右クリック「ドラフト棚へ保存」）
    @discardableResult
    func keepCopyOnShelf() -> Bool {
        guard let draft = captureDraft() else { return false }
        drafts.append(draft)
        return true
    }

    func rememberAsDefault() {
        defaultSnapshot = captureDraft()
    }

    func forgetDefault() {
        defaultSnapshot = nil
    }

    fileprivate func removeDraft(id: UUID) -> Draft? {
        guard let index = drafts.firstIndex(where: { $0.id == id }) else { return nil }
        return drafts.remove(at: index)
    }

    fileprivate func popLatestDraft() -> Draft? {
        drafts.popLast()
    }

    fileprivate func applyDraftScalars(_ draft: Draft) {
        instrumentNode?.applyState(draft.state)
        for fxSnap in draft.midiFX ?? [] {
            midiFXNodes.first(where: { $0.id == fxSnap.id })?.applyState(fxSnap.state)
        }
        for fxSnap in draft.audioFX ?? [] {
            audioFXNodes.first(where: { $0.id == fxSnap.id })?.applyState(fxSnap.state)
        }
        gain = draft.gain
        trimDB = AudioGainMath.clampedTrimDB(draft.trimDB ?? 0)
        knobMappings = draft.knobs ?? []
    }

    fileprivate func exchangeDrafts(with other: InstrumentSlot) {
        swap(&drafts, &other.drafts)
    }

    /// 席の属性を初期状態へ戻す（Workspace 切替で「新しい snapshot に無い席」を空ける — design/22）。
    /// ノードの撤去は `tearDownSlotContentsWithoutStashing` が先に済ませている前提
    fileprivate func resetSeatMetadata() {
        customName = nil
        explicitPart = nil
        rotoColor = nil
        gain = 0.8
        trimDB = 0
        pan = 0
        mute = false
        solo = false
        soloSuppressed = false
        knobMappings = []
        defaultSnapshot = nil
        drafts = []
        outputTarget = .master
        sends = [:]
        focusedNodeID = nil
        resetPeakHold()
    }
}

extension InstrumentSlot: KnobControllableStrip {
    var stripTarget: MixStripTarget { .track(index) }
    var rotoTrackKey: Int { index }
    var stripDisplayName: String? { trackName }
    var stackPluginNodes: [PluginNode] { allNodes }
    var defaultMacroNodeID: UUID? { instrumentNode?.id }

    func parameter(for mapping: FaceKnobMapping) -> AUParameter? {
        parameter(at: mapping.address, nodeID: mapping.nodeID)
    }
}

/// スロットの中身一式（並び替え・昇格で運ぶもの）
fileprivate struct SlotContents {
    var midiFXNodes: [PluginNode]
    var instrumentNode: PluginNode?
    var audioFXNodes: [PluginNode]
    var focusedNodeID: UUID?
    var outputTarget: AudioOutputTarget
    var sends: [Int: Float]
    var outputMixer: AVAudioMixerNode
    var trimMixer: AVAudioMixerNode
    var faderMixer: AVAudioMixerNode
    var sendMixers: [Int: AVAudioMixerNode]
    var lastSamplerEffect: AVAudioNode?
    var gain: Float
    var trimDB: Float
    var mute: Bool
    var pan: Float
    var solo: Bool
    var rotoColor: UInt8?
    var customName: String?
    var explicitPart: BandPart?
    var knobMappings: [FaceKnobMapping]
    var levelLeft: Float
    var levelRight: Float
    var peakHold: Float
    var clipped: Bool
}

/// ラック本体 — 64 トラック + ドラム + 常設 8 Bus + Master スタック
@MainActor
final class InstrumentRack: ObservableObject {
    static let trackCount = 64
    static let visibleCount = 8
    static var bankCount: Int { trackCount / visibleCount }
    static let busCount = BusStrip.count

    let engine = AVAudioEngine()
    @Published var masterGain: Float = 1 {
        didSet { engine.mainMixerNode.outputVolume = masterGain }
    }

    func refreshSolos() {
        let allTracks = slots + [drumSlot]
        let trackInputs: [SoloResolution.Strip] = allTracks.map { slot in
            SoloResolution.Strip(
                solo: slot.solo,
                output: slot.outputTarget,
                activeSends: Set(slot.sends.filter { $0.value > 0 }.keys))
        }
        let busInputs: [SoloResolution.Strip] = buses.map { bus in
            SoloResolution.Strip(
                solo: bus.solo,
                output: bus.outputTarget,
                activeSends: Set(bus.sends.filter { $0.value > 0 }.keys))
        }
        let resolved = SoloResolution.resolve(tracks: trackInputs, buses: busInputs)
        for (idx, slot) in allTracks.enumerated() {
            slot.soloSuppressed = resolved.trackSuppressed[idx]
        }
        for (idx, bus) in buses.enumerated() {
            bus.soloSuppressed = resolved.busSuppressed[idx]
        }
    }

    let slots: [InstrumentSlot]
    let drumSlot: InstrumentSlot
    let buses: [BusStrip]
    let masterStrip = MasterStrip()

    var onInstrumentStateChanged: (() -> Void)?
    /// 楽器がパラメータの中身を差し替えた（絶対値ノブのピックアップを仕切り直す合図）
    var onInstrumentProjected: ((AUAudioUnit) -> Void)?

    @Published private(set) var selected = 0
    @Published private(set) var activeStrip: MixStripTarget = .track(0)
    var bankStart: Int { (selected / Self.visibleCount) * Self.visibleCount }
    @Published private(set) var outputDeviceUID: String?

    /// カタログ（音源 / MIDI FX / Audio FX）。AU 追加・削除通知とアプリ前面復帰で自動更新する
    @Published private(set) var catalog: [InstrumentComponent] = []
    @Published private(set) var midiFXCatalog: [InstrumentComponent] = []
    @Published private(set) var audioFXCatalog: [InstrumentComponent] = []

    private static var builtInInstruments: [InstrumentComponent] {
        [
            LadySynth.catalogEntry, LadyFM.catalogEntry, LadySampler.catalogEntry,
            LadyMultiSampler.catalogEntry, LadyRed.catalogEntry, LadyTape.catalogEntry,
        ]
    }

    /// サンプラー後段のエフェクト 4 段（サンプラー個体ごとに独立保持 — Track と Drum 席で同時稼働可能）
    private var samplerEffects: [ObjectIdentifier: [AVAudioUnitEffect]] = [:]

    private func makeSamplerEffects() -> [AVAudioUnitEffect] {
        [
            kAudioUnitSubType_Delay,
            kAudioUnitSubType_MatrixReverb,
            kAudioUnitSubType_Distortion,
            kAudioUnitSubType_LowPassFilter,
        ].map { subType in
            let desc = AudioComponentDescription(
                componentType: kAudioUnitType_Effect,
                componentSubType: subType,
                componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0,
                componentFlagsMask: 0)
            let effect = AVAudioUnitEffect(audioComponentDescription: desc)
            effect.bypass = true
            return effect
        }
    }

    private func ensureSamplerEffects(for unit: AVAudioUnit) -> [AVAudioUnitEffect] {
        guard let sampler = unit.auAudioUnit as? LadySampler else { return [] }
        let key = ObjectIdentifier(sampler)
        if let existing = samplerEffects[key] { return existing }
        let created = makeSamplerEffects()
        samplerEffects[key] = created
        return created
    }

    private func removeSamplerEffects(for unit: AVAudioUnit?) {
        guard let sampler = unit?.auAudioUnit as? LadySampler else { return }
        if let effects = samplerEffects.removeValue(forKey: ObjectIdentifier(sampler)) {
            for fx in effects where fx.engine != nil {
                engine.disconnectNodeInput(fx)
                engine.disconnectNodeOutput(fx)
                engine.detach(fx)
            }
        }
        if samplerEffects.isEmpty {
            samplerEventTimer?.invalidate()
            samplerEventTimer = nil
        }
    }

    private var samplerEventTimer: Timer?
    private let floorBurstTapBox = OSAllocatedUnfairLock<FloorBurstLink.Tap?>(initialState: nil)
    private var floorBurstTapInstalled = false
    /// Produce レンズ用 Master 出力 WAV バウンスレコーダ
    let masterRecorder = MasterAudioRecorder()
    /// Produce マルチトラックステム同期再生クロック（design/24）
    let stemTransport = StemTransportClock()

    /// `LadyTape` を積んでいる稼働スロット一覧（空リール卓チャンネルを含む、T1〜T64 順）
    var stemSlots: [InstrumentSlot] {
        slots.filter { $0.audioUnit?.auAudioUnit is LadyTape }
    }

    /// 音声リールが装填されている `LadyTape` スロット一覧（現セッションの可視・操作対象ステム列、T1〜T64 順）
    var loadedStemSlots: [InstrumentSlot] {
        slots.filter { ($0.audioUnit?.auAudioUnit as? LadyTape)?.sourceURL != nil }
    }

    var hasLoadedStems: Bool {
        !loadedStemSlots.isEmpty
    }

    var maxStemTimelineSeconds: Double {
        slots.reduce(0.0) { acc, slot in
            guard let tape = slot.audioUnit?.auAudioUnit as? LadyTape else { return acc }
            return max(acc, tape.timelineEndSeconds)
        }
    }
    /// ラック中身の世代。丸ごと入れ替え（`restore(replacingAllSlots:)` = Workspace 切替）のたびに進む。
    /// 非同期ロードは開始時の世代を控え、`await` 復帰時に変わっていたら装着しない（Santa R1 F2）
    private(set) var contentGeneration: UInt64 = 0

    /// 生成した AU を装着してよいか（世代が変わっていたら捨てる — まだ engine に attach していない）
    private func ensureGeneration(_ expected: UInt64) throws {
        guard expected == contentGeneration else { throw CancellationError() }
    }

    /// Master WAV Bounce の保存先（アクティブ Workspace の `~/Music/Ladyland/Bounces/<slug>/` — design/22）
    var bounceDirectory: URL = MasterAudioRecorder.defaultBounceDirectory()
    private var offlineRenderFormat: AVAudioFormat?
    private var masterFXExplicitlyConfigured = false

    private let fallbackMasterLimiter: AVAudioUnitEffect = {
        var desc = AudioComponentDescription()
        desc.componentType = kAudioUnitType_Effect
        desc.componentSubType = kAudioUnitSubType_PeakLimiter
        desc.componentManufacturer = kAudioUnitManufacturer_Apple
        return AVAudioUnitEffect(audioComponentDescription: desc)
    }()

    /// Master スタック内の PeakLimiter（初期状態で常設。既存テスト互換プロパティ）
    var masterLimiter: AVAudioUnitEffect {
        if let node = masterStrip.audioFXNodes.first(where: {
            $0.description.componentSubType == kAudioUnitSubType_PeakLimiter
        }), let effect = node.avAudioUnit as? AVAudioUnitEffect {
            return effect
        }
        return fallbackMasterLimiter
    }

    /// **ホストのテンポ**（全プラグインで 1 つ）
    let hostTempo: HostTempo

    /// 単一 Roving Signal Probe ＋ 3 モード独立 Cue（design/19）
    let signalProbe: SignalProbeController
    /// Master 出口 Tap からの Probe 分岐（二重 Tap を張らない）
    let masterProbeBranch: ProbeTapBranch
    private var probeCancellables = Set<AnyCancellable>()
    private var catalogCancellables = Set<AnyCancellable>()

    /// システムの AU 一覧を再スキャンし、増減があった種別だけ publish する（変化なしなら無発火）。
    func refreshCatalog() {
        let nextCatalog = PluginCatalog.instruments(builtIns: Self.builtInInstruments)
        let nextMIDIFX = PluginCatalog.midiEffects()
        let nextAudioFX = PluginCatalog.audioEffects()
        if catalog != nextCatalog { catalog = nextCatalog }
        if midiFXCatalog != nextMIDIFX { midiFXCatalog = nextMIDIFX }
        if audioFXCatalog != nextAudioFX { audioFXCatalog = nextAudioFX }
    }

    init() {
        let tempo = HostTempo()
        hostTempo = tempo
        signalProbe = SignalProbeController(hostTempo: tempo)
        masterProbeBranch = ProbeTapBranch(sink: signalProbe.sink)
        slots = (0..<Self.trackCount).map(InstrumentSlot.init)
        drumSlot = InstrumentSlot(index: Self.trackCount)
        buses = (0..<Self.busCount).map(BusStrip.init)

        LadySynth.register()
        LadyFM.register()
        LadySampler.register()
        LadyMultiSampler.register()
        LadyRed.register()
        LadyTape.register()
        refreshCatalog()

        NotificationCenter.default
            .publisher(for: AVAudioUnitComponentManager.registrationsChangedNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshCatalog() }
            }
            .store(in: &catalogCancellables)
        NotificationCenter.default
            .publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshCatalog() }
            }
            .store(in: &catalogCancellables)

        // Master 初期状態: Apple PeakLimiter 1 台入り
        let defaultLimiter = PluginNode.makeDefaultMasterPeakLimiter(hostTempo: hostTempo)
        masterStrip.setAudioFXNodes([defaultLimiter])

        for slot in slots + [drumSlot] {
            slot.onSoloChanged = { [weak self] in self?.refreshSolos() }
        }
        for bus in buses {
            bus.onSoloChanged = { [weak self] in self?.refreshSolos() }
            bus.probeBranch = ProbeTapBranch(sink: signalProbe.sink, gain: bus.probeGain)
        }
        for slot in slots + [drumSlot] {
            slot.midiProbe = MIDIProbeTap(ring: signalProbe.sink.midi)
        }
        configureSignalProbe()

        let found = catalog.contains { $0.name == LadySynth.displayName }
        NSLog(
            "synth: %@ を登録 — カタログに%@（全 %d 機種）",
            LadySynth.displayName, found ? "出た" : "**出なかった**", catalog.count)
    }

    var slotRows: [[InstrumentSlot]] {
        stride(from: 0, to: Self.trackCount, by: Self.visibleCount).map { start in
            Array(slots[start..<(start + Self.visibleCount)])
        }
    }

    func selectOffset(_ delta: Int) {
        let count = Self.trackCount
        select(((selected + delta) % count + count) % count)
    }

    private var shouldInstallMeterTaps: Bool {
        !engine.isInManualRenderingMode
    }

    private func activeGraphFormat() -> AVAudioFormat? {
        if let offlineRenderFormat {
            return offlineRenderFormat
        }
        return BusFollowing.enabled ? deviceFormat() : nil
    }

    /// エンジンをハードウェア出力で開始する（起動時に一度）
    func start() throws {
        offlineRenderFormat = nil
        NSLog("%@", BusFollowing.describe)
        NSLog("%@", RotoService.describeFlags)
        NSLog("%@", KeystageService.Handshake.describe)
        attachPermanentNodes()

        OutputDevice.pin(nameContains: "L6max", engine: engine)

        let mixerFormat = BusFollowing.enabled ? deviceFormat() : nil
        let probe = engine.outputNode.outputFormat(forBus: 0)
        NSLog(
            "device[start 前]: %.0f Hz / %u ch（合流点へ渡す形式: %@）",
            probe.sampleRate, probe.channelCount,
            mixerFormat.map { String(format: "%.0f Hz / %u ch", $0.sampleRate, $0.channelCount) }
                ?? "なし（追従しない）")
        connectAllBusesAndMaster(format: mixerFormat)
        reconnectAllLoadedTracks(format: mixerFormat)

        do {
            try engine.start()
            hostTempo.running = true
        } catch {
            NSLog(
                "engine: ⚠️ 明示フォーマットで始動できない（%@）— 従来の繋ぎ方で再試行",
                error.localizedDescription)
            connectAllBusesAndMaster(format: nil)
            reconnectAllLoadedTracks(format: nil)
            try engine.start()
            hostTempo.running = true
        }
        let after = engine.outputNode.outputFormat(forBus: 0)
        NSLog("device[start 後]: %.0f Hz / %u ch", after.sampleRate, after.channelCount)

        realignMixerChain()
        refreshAllLevelTaps()
        installFloorBurstTapIfReady()
        logMixerFormat(at: "起動")
        signalProbe.refresh()
    }

    /// オフライン手動レンダリングでエンジンを開始する（決定論的オーディオ検証用）
    func startOffline(
        sampleRate: Double = 48_000,
        maximumFrames: AVAudioFrameCount = 512
    ) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            throw NSError(
                domain: "ladyland", code: 10,
                userInfo: [NSLocalizedDescriptionKey: "オフライン用フォーマットを生成できません"])
        }
        if engine.isRunning {
            hostTempo.running = false
            stemTransport.reanchorForEngineStop()
            engine.stop()
        }
        offlineRenderFormat = format
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: maximumFrames)
        attachPermanentNodes()
        connectAllBusesAndMaster(format: format)
        reconnectAllLoadedTracks(format: format)
        try engine.start()
        hostTempo.running = true
        signalProbe.refresh()
    }

    /// オフライン手動レンダリングで 1 ブロックを描画する
    func renderOffline(frames: AVAudioFrameCount = 256) throws -> AVAudioPCMBuffer {
        let format = engine.manualRenderingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw NSError(
                domain: "ladyland", code: 11,
                userInfo: [NSLocalizedDescriptionKey: "オフライン出力バッファを生成できません"])
        }
        let status = try engine.renderOffline(frames, to: buffer)
        guard status == .success || status == .insufficientDataFromInputNode else {
            throw NSError(
                domain: "ladyland", code: 12,
                userInfo: [NSLocalizedDescriptionKey: "renderOffline failed (\(status.rawValue))"])
        }
        let peak = AudioMeterMath.stereoPeakAmplitude(of: buffer)
        masterStrip.ingestSampledPeak(left: peak.left, right: peak.right)
        masterRecorder.captureBuffer(buffer)
        masterProbeBranch.forward(buffer)
        // In-Place Cue は Main の消費者（メーター / WAV / Probe）の**後ろ** = 出力境界でだけ差し替える
        if signalProbe.destination == .inPlaceMain {
            signalProbe.inPlaceMonitor.process(
                buffer.mutableAudioBufferList, frames: Int(buffer.frameLength), sampleRate: format.sampleRate)
        }
        return buffer
    }

    /// 全ストリップ（Track / Drum / Bus 1–8 / Master）の Peak Hold と Clip ラッチを一括クリアする。
    func resetAllPeakHolds() {
        for slot in slots { slot.resetPeakHold() }
        drumSlot.resetPeakHold()
        for bus in buses { bus.resetPeakHold() }
        masterStrip.resetPeakHold()
    }

    /// 現在の Master 出力サンプルレート（未始動時は出力デバイスまたは 48kHz フォールバック）。
    var currentSampleRate: Double {
        if let offline = offlineRenderFormat?.sampleRate, offline > 0 {
            return offline
        }
        if engine.isRunning {
            let outRate = masterStrip.outputMixer.outputFormat(forBus: 0).sampleRate
            if outRate > 0 { return outRate }
        }
        if let devRate = deviceFormat()?.sampleRate, devRate > 0 {
            return devRate
        }
        return 48_000
    }

    /// Master 最終出力の WAV 録音／バウンスを開始する。
    @discardableResult
    func startMasterBounce(
        to url: URL? = nil,
        bitDepth: MasterBounceBitDepth = .pcm24Bit
    ) throws -> URL {
        let targetURL = url ?? MasterAudioRecorder.makeTimestampedWAVURL(in: bounceDirectory)
        // In-Place Cue Monitor は録音開始の前に即解除（design/19）
        signalProbe.setRecording(true)
        do {
            try masterRecorder.startRecording(
                to: targetURL,
                sampleRate: currentSampleRate,
                bitDepth: bitDepth
            )
        } catch {
            // 開始に失敗 → ガードを戻す（立ちっぱなしで In-Place が永久に拒まれないように）
            signalProbe.setRecording(masterRecorder.isRecording)
            throw error
        }
        installFloorBurstTapIfReady()
        return targetURL
    }

    /// Master WAV 録音／バウンスを停止して WAV ヘッダを確定し、保存された URL を返す。
    @discardableResult
    func stopMasterBounce() async -> URL? {
        let url = await masterRecorder.stopRecording()
        signalProbe.setRecording(masterRecorder.isRecording)
        return url
    }

    private func attachPermanentNodes() {
        for bus in buses {
            if bus.inputMixer.engine == nil { engine.attach(bus.inputMixer) }
            if bus.outputMixer.engine == nil { engine.attach(bus.outputMixer) }
            for fx in bus.audioFXNodes {
                if let unit = fx.avAudioUnit, unit.engine == nil { engine.attach(unit) }
            }
        }
        if masterStrip.outputMixer.engine == nil {
            engine.attach(masterStrip.outputMixer)
        }
        for fx in masterStrip.audioFXNodes {
            if let unit = fx.avAudioUnit, unit.engine == nil { engine.attach(unit) }
        }
    }

    private func connectAllBusesAndMaster(format: AVAudioFormat?) {
        for bus in buses {
            rewireBusChain(bus, format: format)
        }
        connectMixerChain(format: format)
    }

    private func reconnectAllLoadedTracks(format: AVAudioFormat?) {
        for slot in slots + [drumSlot] where slot.instrumentNode != nil {
            let fmt = slot.audioUnit.flatMap(alignedBusFormat) ?? format
            rewireTrackChain(slot, format: fmt)
        }
    }

    private func refreshAllLevelTaps() {
        let install = shouldInstallMeterTaps && engine.isRunning
        for slot in slots + [drumSlot] {
            slot.refreshLevelTap(install: install && slot.instrumentNode != nil)
        }
        for bus in buses {
            bus.refreshLevelTap(install: install)
        }
    }

    /// 走行中エンジンのグラフ変更を安全な停止窓で包む（ObjC NSException 防止 + fail-open）
    private func withEngineGraphMutation(_ mutate: (AVAudioFormat?) -> Void) {
        let wasRunning = engine.isRunning
        if wasRunning {
            removeFloorBurstTap()
            for slot in slots + [drumSlot] { slot.refreshLevelTap(install: false) }
            for bus in buses { bus.refreshLevelTap(install: false) }
            hostTempo.running = false
            stemTransport.reanchorForEngineStop()
            engine.stop()
        }
        let fmt = activeGraphFormat()
        mutate(fmt)
        if wasRunning {
            if !restart(true) {
                connectAllBusesAndMaster(format: nil)
                reconnectAllLoadedTracks(format: nil)
                _ = restart(true)
            }
            refreshAllLevelTaps()
            installFloorBurstTapIfReady()
        }
        signalProbe.refresh()
    }

    private func detachMixer(_ mixer: AVAudioMixerNode) {
        guard mixer.engine != nil else { return }
        engine.disconnectNodeInput(mixer)
        engine.disconnectNodeOutput(mixer)
        engine.detach(mixer)
    }

    private func rewireTrackChain(_ slot: InstrumentSlot, format: AVAudioFormat?) {
        slot.refreshLevelTap(install: false)
        guard let instNode = slot.instrumentNode, let instUnit = instNode.avAudioUnit else {
            for mixer in [slot.outputMixer, slot.trimMixer, slot.faderMixer] { detachMixer(mixer) }
            for (_, sm) in slot.sendMixers where sm.engine != nil {
                engine.detach(sm)
            }
            slot.sendMixers.removeAll()
            for fx in slot.audioFXNodes {
                if let u = fx.avAudioUnit, u.engine != nil {
                    engine.detach(u)
                }
            }
            slot.refreshIsStereo()
            return
        }

        if instUnit.engine == nil { engine.attach(instUnit) }
        if slot.outputMixer.engine == nil { engine.attach(slot.outputMixer) }
        for fx in slot.audioFXNodes {
            if let u = fx.avAudioUnit, u.engine == nil { engine.attach(u) }
        }

        engine.disconnectNodeOutput(instUnit)
        let perSamplerEffects = ensureSamplerEffects(for: instUnit)
        for sfx in perSamplerEffects {
            if sfx.engine == nil { engine.attach(sfx) }
            engine.disconnectNodeInput(sfx)
            engine.disconnectNodeOutput(sfx)
        }
        for fx in slot.audioFXNodes {
            if let u = fx.avAudioUnit {
                engine.disconnectNodeInput(u)
                engine.disconnectNodeOutput(u)
            }
        }
        engine.disconnectNodeInput(slot.outputMixer)
        engine.disconnectNodeOutput(slot.outputMixer)

        let hasPostFX = !perSamplerEffects.isEmpty || slot.audioFXNodes.contains { $0.avAudioUnit != nil }
        for mixer in [slot.trimMixer, slot.faderMixer] {
            if !hasPostFX {
                detachMixer(mixer)
            } else if mixer.engine == nil {
                engine.attach(mixer)
            } else {
                engine.disconnectNodeInput(mixer)
                engine.disconnectNodeOutput(mixer)
            }
        }

        var previous: AVAudioNode = instUnit
        if hasPostFX {
            engine.connect(previous, to: slot.trimMixer, format: format)
            previous = slot.trimMixer
        }
        for sfx in perSamplerEffects {
            engine.connect(previous, to: sfx, format: format)
            previous = sfx
        }
        for fx in slot.audioFXNodes {
            if let u = fx.avAudioUnit {
                engine.connect(previous, to: u, format: format)
                previous = u
            }
        }
        if hasPostFX {
            engine.connect(previous, to: slot.faderMixer, format: format)
            previous = slot.faderMixer
        }
        engine.connect(previous, to: slot.outputMixer, format: format)
        connectStripDownstream(
            outputMixer: slot.outputMixer,
            outputTarget: slot.outputTarget,
            sends: slot.sends,
            sendMixers: &slot.sendMixers,
            format: format)
        slot.applyGain()
        slot.refreshIsStereo()
    }

    private func rewireBusChain(_ bus: BusStrip, format: AVAudioFormat?) {
        bus.refreshLevelTap(install: false)
        if bus.inputMixer.engine == nil { engine.attach(bus.inputMixer) }
        if bus.outputMixer.engine == nil { engine.attach(bus.outputMixer) }
        for fx in bus.audioFXNodes {
            if let u = fx.avAudioUnit, u.engine == nil { engine.attach(u) }
        }

        engine.disconnectNodeOutput(bus.inputMixer)
        for fx in bus.audioFXNodes {
            if let u = fx.avAudioUnit {
                engine.disconnectNodeInput(u)
                engine.disconnectNodeOutput(u)
            }
        }
        engine.disconnectNodeInput(bus.outputMixer)
        engine.disconnectNodeOutput(bus.outputMixer)

        var previous: AVAudioNode = bus.inputMixer
        for fx in bus.audioFXNodes {
            if let u = fx.avAudioUnit {
                engine.connect(previous, to: u, format: format)
                previous = u
            }
        }
        if previous === bus.inputMixer {
            detachMixer(bus.faderMixer)
        } else {
            if bus.faderMixer.engine == nil { engine.attach(bus.faderMixer) }
            engine.disconnectNodeInput(bus.faderMixer)
            engine.disconnectNodeOutput(bus.faderMixer)
            engine.connect(previous, to: bus.faderMixer, format: format)
            previous = bus.faderMixer
        }
        engine.connect(previous, to: bus.outputMixer, format: format)
        connectStripDownstream(
            outputMixer: bus.outputMixer,
            outputTarget: bus.outputTarget,
            sends: bus.sends,
            sendMixers: &bus.sendMixers,
            format: format)
        bus.applyMix()
    }

    private func connectStripDownstream(
        outputMixer: AVAudioMixerNode,
        outputTarget: AudioOutputTarget,
        sends: [Int: Float],
        sendMixers: inout [Int: AVAudioMixerNode],
        format: AVAudioFormat?
    ) {
        let primaryDest: AVAudioMixerNode
        switch outputTarget {
        case .master:
            primaryDest = engine.mainMixerNode
        case .bus(let b) where (0..<buses.count).contains(b):
            primaryDest = buses[b].inputMixer
        default:
            primaryDest = engine.mainMixerNode
        }

        let activeSends = sends
            .filter { $0.value > 0 && (0..<buses.count).contains($0.key) }
            .sorted { $0.key < $1.key }

        // 不要になった sendMixer を外す
        let activeBusKeys = Set(activeSends.map(\.key))
        for (busIdx, sm) in sendMixers where !activeBusKeys.contains(busIdx) {
            if sm.engine != nil {
                engine.disconnectNodeInput(sm)
                engine.disconnectNodeOutput(sm)
                engine.detach(sm)
            }
        }
        sendMixers = sendMixers.filter { activeBusKeys.contains($0.key) }

        if activeSends.isEmpty {
            engine.connect(outputMixer, to: primaryDest, format: format)
            return
        }

        var points: [AVAudioConnectionPoint] = [
            AVAudioConnectionPoint(node: primaryDest, bus: primaryDest.nextAvailableInputBus)
        ]
        for (busIdx, level) in activeSends {
            let sm = sendMixers[busIdx] ?? AVAudioMixerNode()
            sendMixers[busIdx] = sm
            if sm.engine == nil { engine.attach(sm) }
            engine.disconnectNodeInput(sm)
            engine.disconnectNodeOutput(sm)
            sm.outputVolume = level
            let destMixer = buses[busIdx].inputMixer
            if destMixer.engine == nil { engine.attach(destMixer) }
            engine.connect(sm, to: destMixer, format: format)
            points.append(AVAudioConnectionPoint(node: sm, bus: 0))
        }
        engine.connect(outputMixer, to: points, fromBus: 0, format: format)
    }

    private func realignMixerChain() {
        guard offlineRenderFormat == nil, BusFollowing.enabled, let target = deviceFormat() else { return }
        let current = engine.mainMixerNode.outputFormat(forBus: 0)
        guard current.sampleRate != target.sampleRate else { return }

        defer {
            refreshAllLevelTaps()
            installFloorBurstTapIfReady()
            signalProbe.refresh()
        }
        NSLog(
            "mixer: 合流点が %.0f Hz のまま — %.0f Hz へ揃え直す",
            current.sampleRate, target.sampleRate)
        let wasRunning = engine.isRunning
        if wasRunning {
            for slot in slots + [drumSlot] { slot.refreshLevelTap(install: false) }
            for bus in buses { bus.refreshLevelTap(install: false) }
            hostTempo.running = false
            stemTransport.reanchorForEngineStop()
            engine.stop()
        }
        connectAllBusesAndMaster(format: target)
        reconnectAllLoadedTracks(format: target)
        if restart(wasRunning) { return }

        NSLog("mixer: ⚠️ 揃え直しに失敗 — 従来の繋ぎ方へ戻す")
        connectAllBusesAndMaster(format: nil)
        reconnectAllLoadedTracks(format: nil)
        if !restart(wasRunning) {
            NSLog("mixer: ⚠️ 戻した後もエンジンが始動しない — 音が出ない状態")
        }
    }

    func setFloorBurstTap(_ handler: FloorBurstLink.Tap?) {
        floorBurstTapBox.withLock { $0 = handler }
        installFloorBurstTapIfReady()
    }

    private func removeFloorBurstTap() {
        guard floorBurstTapInstalled else { return }
        if masterStrip.outputMixer.engine != nil {
            masterStrip.outputMixer.removeTap(onBus: 0)
        }
        floorBurstTapInstalled = false
    }

    private func installFloorBurstTapIfReady() {
        guard !floorBurstTapInstalled, shouldInstallMeterTaps, engine.isRunning,
              masterStrip.outputMixer.engine != nil
        else { return }
        let format = masterStrip.outputMixer.outputFormat(forBus: 0)
        guard format.commonFormat == .pcmFormatFloat32,
              format.sampleRate > 0, format.channelCount > 0 else { return }
        let floorBox = floorBurstTapBox
        let recorder = masterRecorder
        let probeBranch = masterProbeBranch
        masterStrip.outputMixer.installTap(onBus: 0, bufferSize: 512, format: nil) { [weak self] buffer, time in
            let floorHandler = floorBox.withLock { $0 }
            floorHandler?(buffer, time)
            recorder.captureBuffer(buffer)
            probeBranch.forward(buffer)
            let peak = AudioMeterMath.stereoPeakAmplitude(of: buffer)
            DispatchQueue.main.async {
                self?.masterStrip.ingestSampledPeak(left: peak.left, right: peak.right)
            }
        }
        floorBurstTapInstalled = true
    }

    /// `mainMixer → [Master Audio FX...] → masterStrip.outputMixer → outputNode` を繋ぐ
    private func connectMixerChain(format: AVAudioFormat?) {
        removeFloorBurstTap()
        if masterStrip.outputMixer.engine == nil {
            engine.attach(masterStrip.outputMixer)
        }
        engine.disconnectNodeOutput(engine.mainMixerNode)
        for fx in masterStrip.audioFXNodes {
            if let u = fx.avAudioUnit {
                if u.engine == nil { engine.attach(u) }
                engine.disconnectNodeInput(u)
                engine.disconnectNodeOutput(u)
            }
        }
        engine.disconnectNodeInput(masterStrip.outputMixer)
        engine.disconnectNodeOutput(masterStrip.outputMixer)

        var previous: AVAudioNode = engine.mainMixerNode
        for fx in masterStrip.audioFXNodes {
            if let u = fx.avAudioUnit {
                engine.connect(previous, to: u, format: format)
                previous = u
            }
        }
        engine.connect(previous, to: masterStrip.outputMixer, format: format)
        engine.connect(masterStrip.outputMixer, to: engine.outputNode, format: format)
    }

    private func deviceFormat() -> AVAudioFormat? {
        if let offlineRenderFormat { return offlineRenderFormat }
        let output = engine.outputNode.outputFormat(forBus: 0)
        guard output.sampleRate > 0 else { return nil }
        let channels = max(1, min(output.channelCount, 2))
        guard let format = AVAudioFormat(
            standardFormatWithSampleRate: output.sampleRate, channels: channels)
        else {
            NSLog(
                "mixer: ⚠️ %.0f Hz / %u ch のフォーマットを作れない — 追従を諦める",
                output.sampleRate, output.channelCount)
            return nil
        }
        return format
    }

    private func logMixerFormat(at moment: String) {
        let rates = (slots + [drumSlot]).compactMap { slot -> String? in
            guard let sampler = slot.audioUnit?.auAudioUnit as? LadySampler,
                  let effects = samplerEffects[ObjectIdentifier(sampler)] else { return nil }
            return effects.map { String(format: "%.0f", $0.outputFormat(forBus: 0).sampleRate) }
                .joined(separator: "/")
        }
        let fx = rates.isEmpty ? "未接続（サンプラー未ロード）" : rates.joined(separator: ", ")
        NSLog(
            "mixer[%@]: FX %@ / mainMixer %.0f / masterOut %.0f / device %.0f",
            moment, fx,
            engine.mainMixerNode.outputFormat(forBus: 0).sampleRate,
            masterStrip.outputMixer.outputFormat(forBus: 0).sampleRate,
            engine.outputNode.outputFormat(forBus: 0).sampleRate)
    }

    private(set) var wantedOutputUID: String?

    @discardableResult
    func switchOutput(toUID uid: String) -> Bool {
        guard let device = OutputDevice.all().first(where: { $0.uid == uid }) else {
            NSLog("output: uid %@ が見つからない — 現状維持（現れたら切替）", uid)
            wantedOutputUID = uid
            return false
        }
        wantedOutputUID = nil
        slots.forEach { $0.allNotesOff() }
        drumSlot.allNotesOff()
        stemTransport.reanchorForEngineStop()
        removeFloorBurstTap()
        defer { installFloorBurstTapIfReady() }
        guard OutputDevice.select(id: device.id, engine: engine) else { return false }
        outputDeviceUID = uid
        followOutputRate()
        signalProbe.refresh()
        signalProbe.revalidateRoute()
        return true
    }

    private func startSamplerEventDrain() {
        guard samplerEventTimer == nil else { return }
        samplerEventTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) {
            [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                for slot in self.slots + [self.drumSlot] {
                    guard let sampler = slot.audioUnit?.auAudioUnit as? LadySampler else { continue }
                    for message in sampler.drainEvents() { NSLog("%@", message) }
                }
                self.drainRenderStats()
            }
        }
    }

    private func drainRenderStats() {
        guard RenderMetering.enabled else { return }
        var units: [RenderMetered] = []
        for slot in slots + [drumSlot] {
            for node in slot.allNodes {
                if let metered = node.auAudioUnit as? RenderMetered {
                    units.append(metered)
                }
            }
        }
        for bus in buses {
            for node in bus.audioFXNodes {
                if let metered = node.auAudioUnit as? RenderMetered {
                    units.append(metered)
                }
            }
        }
        for unit in units {
            guard let stats = unit.drainRenderStats() else { continue }
            let name = unit.meteredName
            let reason = RenderLogGate.reason(for: stats, previous: renderLogSeen[name])
            renderLogSeen[name] = RenderLogGate.Mark(stats)
            guard let reason else { continue }
            NSLog("%@%@", reason.prefix, stats.line(name))
        }
    }

    private var renderLogSeen: [String: RenderLogGate.Mark] = [:]

    func applySamplerEffects(_ sampler: LadySampler) {
        guard let effects = samplerEffects[ObjectIdentifier(sampler)] else { return }
        let states = sampler.effectStates()
        for (index, effect) in effects.enumerated() where index < states.count {
            let enabled = states[index]
            if effect.bypass == enabled {
                NSLog("sampler: FX%d を %@", index + 1, enabled ? "入れた" : "切った")
            }
            effect.bypass = !enabled
        }
    }

    func alignedBusFormat(_ unit: AVAudioUnit) -> AVAudioFormat? {
        if let offlineRenderFormat {
            if let instrument = unit.auAudioUnit as? any EngineRateFollowing {
                try? instrument.outputBusses[0].setFormat(offlineRenderFormat)
            }
            return offlineRenderFormat
        }
        let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        guard BusFollowing.enabled, rate > 0,
            let instrument = unit.auAudioUnit as? any EngineRateFollowing
        else { return nil }
        let bus = instrument.outputBusses[0]
        guard bus.format.sampleRate != rate,
            let next = AVAudioFormat(
                standardFormatWithSampleRate: rate, channels: bus.format.channelCount)
        else { return nil }
        do {
            try bus.setFormat(next)
            return next
        } catch {
            NSLog(
                "audio: ⚠️ 起動時の %.0f Hz 追従に失敗（%@）— 既定のまま続行",
                rate, error.localizedDescription)
            return nil
        }
    }

    func followOutputRate() {
        guard offlineRenderFormat == nil, BusFollowing.enabled else { return }
        let rate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        guard rate > 0 else { return }

        var targets: [BusFollow] = []
        for slot in slots + [drumSlot] {
            guard let unit = slot.audioUnit,
                let instrument = unit.auAudioUnit as? any EngineRateFollowing
            else { continue }
            let previous = instrument.outputBusses[0].format
            guard previous.sampleRate != rate else { continue }
            targets.append(
                BusFollow(slot: slot, unit: unit, instrument: instrument, previous: previous))
        }
        let mixerNeedsFollow = abs(engine.mainMixerNode.outputFormat(forBus: 0).sampleRate - rate) > 1
        guard !targets.isEmpty || mixerNeedsFollow else { return }
        defer {
            refreshAllLevelTaps()
            installFloorBurstTapIfReady()
            signalProbe.refresh()
        }

        let wasRunning = engine.isRunning
        if wasRunning {
            removeFloorBurstTap()
            for slot in slots + [drumSlot] { slot.refreshLevelTap(install: false) }
            for bus in buses { bus.refreshLevelTap(install: false) }
            hostTempo.running = false
            stemTransport.reanchorForEngineStop()
            engine.stop()
        }

        let previousMixer = engine.mainMixerNode.outputFormat(forBus: 0)
        let nextMixer = deviceFormat()
        connectAllBusesAndMaster(format: nextMixer)
        let targetIndices = Set(targets.map { $0.slot.index })
        for slot in slots + [drumSlot] where slot.instrumentNode != nil && !targetIndices.contains(slot.index) {
            rewireTrackChain(slot, format: nextMixer)
        }

        let applied = applyBusRate(targets, to: rate)

        if applied.count == targets.count, restart(wasRunning) {
            logMixerFormat(at: "追従直後")
            applied.forEach { $0.instrument.refreshEngineRate() }
            NSLog("sampler: 出力バスを %.0f Hz へ追従させた（%d 席）", rate, applied.count)
            applied.forEach { logFormatViews($0.unit, at: "追従直後") }
            return
        }

        NSLog("sampler: ⚠️ %.0f Hz への追従に失敗 — 元のレートへ戻す", rate)
        revertBusRate(applied)
        connectAllBusesAndMaster(format: previousMixer)
        for slot in slots + [drumSlot] where slot.instrumentNode != nil && !targetIndices.contains(slot.index) {
            rewireTrackChain(slot, format: previousMixer)
        }
        if !restart(wasRunning) {
            connectAllBusesAndMaster(format: nil)
            reconnectAllLoadedTracks(format: nil)
            if !restart(wasRunning) {
                NSLog("sampler: ⚠️ 戻した後もエンジンが始動しない — 音が出ない状態")
            }
        }
        applied.forEach { $0.instrument.refreshEngineRate() }
    }

    private struct BusFollow {
        let slot: InstrumentSlot
        let unit: AVAudioUnit
        let instrument: any EngineRateFollowing
        let previous: AVAudioFormat
    }

    private func applyBusRate(_ targets: [BusFollow], to rate: Double) -> [BusFollow] {
        var applied: [BusFollow] = []
        for target in targets {
            target.instrument.silenceForRateChange()
            guard let next = AVAudioFormat(
                standardFormatWithSampleRate: rate,
                channels: target.previous.channelCount)
            else {
                NSLog("sampler: ⚠️ %.0f Hz のフォーマットを作れない", rate)
                return applied
            }
            do {
                engine.disconnectNodeOutput(target.unit)
                try target.instrument.outputBusses[0].setFormat(next)
                rewireTrackChain(target.slot, format: next)
                applied.append(target)
            } catch {
                NSLog(
                    "sampler: ⚠️ バスの形式を %.0f Hz にできない（%@）",
                    rate, error.localizedDescription)
                return applied
            }
        }
        return applied
    }

    private func revertBusRate(_ applied: [BusFollow]) {
        for target in applied {
            engine.disconnectNodeOutput(target.unit)
            try? target.instrument.outputBusses[0].setFormat(target.previous)
            rewireTrackChain(target.slot, format: target.previous)
        }
    }

    private func restart(_ wasRunning: Bool) -> Bool {
        guard wasRunning else { return true }
        do {
            try engine.start()
            hostTempo.running = true
            return true
        } catch {
            NSLog("sampler: ⚠️ エンジンを掛け直せない — %@", error.localizedDescription)
            return false
        }
    }

    private func logFormatViews(_ unit: AVAudioUnit, at moment: String) {
        guard let instrument = unit.auAudioUnit as? any EngineRateFollowing else { return }
        let au = instrument.outputBusses[0].format.sampleRate
        let node = unit.outputFormat(forBus: 0).sampleRate
        let mixer = engine.mainMixerNode.outputFormat(forBus: 0).sampleRate
        let device = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let mark = abs(au - node) > 1 ? " ⚠️ AU と node が食い違い" : ""
        NSLog(
            "format[%@]: AU %.0f / node %.0f / mixer %.0f / device %.0f%@",
            moment, au, node, mixer, device, mark)
    }

    /// Mac のシステム既定出力へ戻す（Workspace 切替で保存先デバイスが無い / 未指定のとき — design/22）。
    /// 前の Workspace の出力デバイスを居座らせない。`keepWanted` = 保存デバイスが後から現れたら切り替える
    func useSystemDefaultOutput(keepWanted: String?) {
        outputDeviceUID = nil
        wantedOutputUID = keepWanted
        guard engine.isRunning, !engine.isInManualRenderingMode,
              let def = OutputDevice.defaultOutputID() else { return }
        let defaultUID = OutputDevice.all().first { $0.id == def }?.uid
        guard OutputDevice.currentInfo(engine: engine)?.uid != defaultUID else { return }
        slots.forEach { $0.allNotesOff() }
        drumSlot.allNotesOff()
        stemTransport.reanchorForEngineStop()
        removeFloorBurstTap()
        defer { installFloorBurstTapIfReady() }
        _ = OutputDevice.select(id: def, engine: engine)
        followOutputRate()
        signalProbe.refresh()
        signalProbe.revalidateRoute()
    }

    func resetOutputToDefault() {
        outputDeviceUID = nil
        wantedOutputUID = nil
        slots.forEach { $0.allNotesOff() }
        drumSlot.allNotesOff()
        if let l6max = OutputDevice.all().first(where: { $0.name.contains("L6max") }) {
            _ = OutputDevice.select(id: l6max.id, engine: engine)
        } else if let def = OutputDevice.defaultOutputID() {
            _ = OutputDevice.select(id: def, engine: engine)
        }
        followOutputRate()
        signalProbe.refresh()
        signalProbe.revalidateRoute()
    }

    func installDebugRMSTap() {
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, _ in
            guard let data = buffer.floatChannelData?[0] else { return }
            let frames = Int(buffer.frameLength)
            guard frames > 0 else { return }
            var sum: Float = 0
            for i in 0..<frames { sum += data[i] * data[i] }
            let rms = (sum / Float(frames)).squareRoot()
            if rms > 0.0005 {
                NSLog("audio RMS %.4f", rms)
            }
        }
    }

    func select(_ index: Int) {
        guard (0..<Self.trackCount).contains(index) else { return }
        activeStrip = .track(index)
        guard index != selected else { return }
        slots[selected].allNotesOff()
        selected = index
    }

    func selectBus(_ busIndex: Int) {
        guard buses.indices.contains(busIndex) else { return }
        activeStrip = .bus(busIndex)
    }

    func selectNext() { selectOffset(+1) }
    func selectPrevious() { selectOffset(-1) }

    func swapSlots(_ a: Int, _ b: Int) {
        guard a != b,
              (0..<Self.trackCount).contains(a),
              (0..<Self.trackCount).contains(b) else { return }
        let installTap = shouldInstallMeterTaps && engine.isRunning
        let contentsA = slots[a].releaseContents()
        let contentsB = slots[b].releaseContents()
        slots[a].adoptContents(contentsB, installTap: installTap && contentsB.instrumentNode != nil)
        slots[b].adoptContents(contentsA, installTap: installTap && contentsA.instrumentNode != nil)
        slots[a].exchangeDrafts(with: slots[b])
        if selected == a {
            selected = b
        } else if selected == b {
            selected = a
        }
        if activeStrip == .track(a) {
            activeStrip = .track(b)
        } else if activeStrip == .track(b) {
            activeStrip = .track(a)
        }
        signalProbe.refresh()
    }

    func setMusicalTempo(_ bpm: Double?) {
        hostTempo.bpm = bpm
    }

    var selectedSlot: InstrumentSlot { slots[selected] }

    /// 現在 Inspector / ROTO INST / Keystage 顔つまみがフォーカスしている編集対象ストリップ
    var activeKnobStrip: any KnobControllableStrip {
        switch activeStrip {
        case .track(let index):
            return slots.indices.contains(index) ? slots[index] : selectedSlot
        case .bus(let busIndex):
            return buses.indices.contains(busIndex) ? buses[busIndex] : selectedSlot
        }
    }

    // MARK: - 音源およびスタック（MIDI FX / Audio FX）のロード・挿入・並替・削除

    func load(
        _ component: InstrumentComponent, into slot: InstrumentSlot, expectingGeneration: UInt64? = nil
    ) async throws {
        try await load(
            description: component.description, name: component.name, into: slot,
            expectingGeneration: expectingGeneration)
    }

    /// 先頭音源をロード（または差し替え）する。既存の前後スタック（MIDI FX / Audio FX）は維持し、
    /// 差し替え前のスタック一式は暗黙 draft として棚に退避する。
    func load(
        description: AudioComponentDescription,
        name: String,
        id: UUID = UUID(),
        stashingPrevious: Bool = true,
        into slot: InstrumentSlot,
        expectingGeneration: UInt64? = nil
    ) async throws {
        let generation = expectingGeneration ?? contentGeneration
        let newNode = try await instantiateInstrumentNode(
            description: description,
            name: name,
            id: id)
        try Task.checkCancellation()
        try ensureGeneration(generation)
        installPreparedInstrument(newNode, into: slot, stashingPrevious: stashingPrevious)
    }

    func instantiateInstrumentNode(
        description: AudioComponentDescription,
        name: String,
        id: UUID = UUID()
    ) async throws -> PluginNode {
        try await PluginNode.instantiate(
            description: description,
            name: name,
            expectedKind: .instrument,
            id: id,
            hostTempo: hostTempo)
    }

    func installPreparedInstrument(
        _ newNode: PluginNode,
        into slot: InstrumentSlot,
        stashingPrevious: Bool = false,
        preparedFormat: AVAudioFormat? = nil
    ) {
        guard let unit = newNode.avAudioUnit else { return }

        if stashingPrevious && (slot.instrumentNode != nil || !slot.midiFXNodes.isEmpty || !slot.audioFXNodes.isEmpty) {
            slot.stashDraft()
        }

        let oldInstrument = slot.instrumentNode
        if oldInstrument != nil {
            slot.allNotesOff()
        }

        withEngineGraphMutation { baseFormat in
            if let oldUnit = oldInstrument?.avAudioUnit {
                slot.refreshLevelTap(install: false)
                removeSamplerEffects(for: oldUnit)
                if oldUnit.engine != nil {
                    engine.disconnectNodeOutput(oldUnit)
                    engine.detach(oldUnit)
                }
            }
            slot.knobMappings = []
            // Trim は音源ごとの値。復元に失敗して Trim だけ残った空席に別の音源を載せたときも持ち越さない
            // （復元・draft の経路は装着後に自分の Trim を入れ直す）
            slot.trimDB = 0
            engine.attach(unit)
            let connectFormat = preparedFormat ?? alignedBusFormat(unit) ?? baseFormat
            let perSamplerFX = ensureSamplerEffects(for: unit)
            slot.setInstrumentNode(newNode, lastSamplerFX: perSamplerFX.last)
            rewireTrackChain(slot, format: connectFormat)
        }

        if !engine.isRunning {
            slot.refreshLevelTap(install: shouldInstallMeterTaps)
        }

        (unit.auAudioUnit as? any EngineRateFollowing)?.refreshEngineRate()
        logFormatViews(unit, at: "ロード直後")
        wireBuiltInCallbacks(on: unit)
        newNode.refreshStateCache()
    }

    private func wireBuiltInCallbacks(on unit: AVAudioUnit) {
        if let synth = unit.auAudioUnit as? BuiltinSynthAU {
            synth.onStateChanged = { [weak self] in
                Task { @MainActor in self?.onInstrumentStateChanged?() }
            }
        }
        if let red = unit.auAudioUnit as? LadyRed {
            red.onStateChanged = { [weak self] in
                Task { @MainActor in self?.onInstrumentStateChanged?() }
            }
            red.onProjected = { [weak self, weak red] in
                guard let red else { return }
                // 画面からの切替は同期で知らせる — 先に積まれたノブの CC が新しい Slot へ飛び込まないように
                if Thread.isMainThread { MainActor.assumeIsolated { self?.onInstrumentProjected?(red) } }
                else { Task { @MainActor in self?.onInstrumentProjected?(red) } }
            }
        }
        if let multi = unit.auAudioUnit as? LadyMultiSampler {
            multi.onStateChanged = { [weak self] in
                Task { @MainActor in self?.onInstrumentStateChanged?() }
            }
        }
        if let tape = unit.auAudioUnit as? LadyTape {
            tape.bindTransport(stemTransport)
            tape.onStateChanged = { [weak self] in
                Task { @MainActor in self?.onInstrumentStateChanged?() }
            }
        }
        if let sampler = unit.auAudioUnit as? LadySampler {
            sampler.onSamplesChanged = { [weak self] in
                Task { @MainActor in self?.onInstrumentStateChanged?() }
            }
            sampler.onEffectsChanged = { [weak self, weak sampler] in
                Task { @MainActor in
                    guard let self, let sampler else { return }
                    self.applySamplerEffects(sampler)
                }
            }
            applySamplerEffects(sampler)
            startSamplerEventDrain()
        }
    }

    /// Track 前段へ MIDI FX（`aumi`）を挿入する（`at: nil` は末尾追加、0 は先頭＝最前段への挿入）
    @discardableResult
    func insertMIDIFX(
        _ component: InstrumentComponent,
        into slot: InstrumentSlot,
        at index: Int? = nil,
        id: UUID = UUID(),
        expectingGeneration: UInt64? = nil
    ) async throws -> PluginNode {
        let generation = expectingGeneration ?? contentGeneration
        let node = try await PluginNode.instantiate(
            description: component.description,
            name: component.name,
            expectedKind: .midiFX,
            id: id,
            hostTempo: hostTempo)
        try ensureGeneration(generation)
        var list = slot.midiFXNodes
        let pos = min(max(index ?? list.count, 0), list.count)
        list.insert(node, at: pos)
        slot.setMIDIFXNodes(list)
        slot.focusedNodeID = node.id
        signalProbe.refresh()
        return node
    }

    func moveMIDIFX(in slot: InstrumentSlot, from source: Int, to destination: Int) {
        var list = slot.midiFXNodes
        guard list.indices.contains(source), source != destination else { return }
        let item = list.remove(at: source)
        let target = min(max(destination, 0), list.count)
        list.insert(item, at: target)
        slot.setMIDIFXNodes(list)
        signalProbe.refresh()
    }

    /// Track 後段へ Audio FX（`aufx` / `aumf`）を挿入する（`at: nil` は末尾追加、任意位置への前後挿入対応）
    @discardableResult
    func insertAudioFX(
        _ component: InstrumentComponent,
        into slot: InstrumentSlot,
        at index: Int? = nil,
        id: UUID = UUID(),
        expectingGeneration: UInt64? = nil
    ) async throws -> PluginNode {
        let generation = expectingGeneration ?? contentGeneration
        let node = try await PluginNode.instantiate(
            description: component.description,
            name: component.name,
            expectedKind: .audioFX,
            id: id,
            hostTempo: hostTempo)
        try ensureGeneration(generation)
        var list = slot.audioFXNodes
        let pos = min(max(index ?? list.count, 0), list.count)
        list.insert(node, at: pos)
        withEngineGraphMutation { baseFormat in
            slot.setAudioFXNodes(list)
            let fmt = slot.audioUnit.flatMap(alignedBusFormat) ?? baseFormat
            rewireTrackChain(slot, format: fmt)
        }
        slot.focusedNodeID = node.id
        node.refreshStateCache()
        return node
    }

    func moveAudioFX(in slot: InstrumentSlot, from source: Int, to destination: Int) {
        var list = slot.audioFXNodes
        guard list.indices.contains(source), source != destination else { return }
        let item = list.remove(at: source)
        let target = min(max(destination, 0), list.count)
        list.insert(item, at: target)
        withEngineGraphMutation { baseFormat in
            slot.setAudioFXNodes(list)
            let fmt = slot.audioUnit.flatMap(alignedBusFormat) ?? baseFormat
            rewireTrackChain(slot, format: fmt)
        }
    }

    /// Bus ストリップへ Audio FX を挿入する
    @discardableResult
    func insertAudioFX(
        _ component: InstrumentComponent,
        into bus: BusStrip,
        at index: Int? = nil,
        id: UUID = UUID(),
        expectingGeneration: UInt64? = nil
    ) async throws -> PluginNode {
        let generation = expectingGeneration ?? contentGeneration
        let node = try await PluginNode.instantiate(
            description: component.description,
            name: component.name,
            expectedKind: .audioFX,
            id: id,
            hostTempo: hostTempo)
        try ensureGeneration(generation)
        var list = bus.audioFXNodes
        let pos = min(max(index ?? list.count, 0), list.count)
        list.insert(node, at: pos)
        withEngineGraphMutation { baseFormat in
            bus.setAudioFXNodes(list)
            rewireBusChain(bus, format: baseFormat)
        }
        bus.focusedNodeID = node.id
        node.refreshStateCache()
        return node
    }

    func moveAudioFX(in bus: BusStrip, from source: Int, to destination: Int) {
        var list = bus.audioFXNodes
        guard list.indices.contains(source), source != destination else { return }
        let item = list.remove(at: source)
        let target = min(max(destination, 0), list.count)
        list.insert(item, at: target)
        withEngineGraphMutation { baseFormat in
            bus.setAudioFXNodes(list)
            rewireBusChain(bus, format: baseFormat)
        }
    }

    /// Master ストリップへ Audio FX を挿入する
    @discardableResult
    func insertMasterAudioFX(
        _ component: InstrumentComponent,
        at index: Int? = nil,
        id: UUID = UUID(),
        expectingGeneration: UInt64? = nil
    ) async throws -> PluginNode {
        let generation = expectingGeneration ?? contentGeneration
        let node = try await PluginNode.instantiate(
            description: component.description,
            name: component.name,
            expectedKind: .audioFX,
            id: id,
            hostTempo: hostTempo)
        try ensureGeneration(generation)
        masterFXExplicitlyConfigured = true
        var list = masterStrip.audioFXNodes
        let pos = min(max(index ?? list.count, 0), list.count)
        list.insert(node, at: pos)
        withEngineGraphMutation { baseFormat in
            masterStrip.setAudioFXNodes(list)
            connectMixerChain(format: baseFormat)
        }
        masterStrip.focusedNodeID = node.id
        node.refreshStateCache()
        return node
    }

    func moveMasterAudioFX(from source: Int, to destination: Int) {
        var list = masterStrip.audioFXNodes
        guard list.indices.contains(source), source != destination else { return }
        masterFXExplicitlyConfigured = true
        let item = list.remove(at: source)
        let target = min(max(destination, 0), list.count)
        list.insert(item, at: target)
        withEngineGraphMutation { baseFormat in
            masterStrip.setAudioFXNodes(list)
            connectMixerChain(format: baseFormat)
        }
    }

    func clearMasterAudioFX() {
        masterFXExplicitlyConfigured = true
        let oldNodes = masterStrip.audioFXNodes
        withEngineGraphMutation { baseFormat in
            masterStrip.setAudioFXNodes([])
            connectMixerChain(format: baseFormat)
            for old in oldNodes {
                if let u = old.avAudioUnit, u.engine != nil {
                    engine.detach(u)
                }
            }
        }
    }

    // MARK: - Bypass（無瞬断）と個別ノード削除

    func setPluginBypassed(_ nodeID: UUID, _ bypassed: Bool, in slot: InstrumentSlot) {
        guard let node = slot.allNodes.first(where: { $0.id == nodeID }) else { return }
        if node.kind == .midiFX && bypassed != node.bypassed {
            for bytes in MIDIBytes.allNotesOff() {
                slot.deliverMIDIDirectlyToAudioNodes(bytes)
            }
        }
        node.setBypassed(bypassed)
    }

    func setPluginBypassed(_ nodeID: UUID, _ bypassed: Bool, in bus: BusStrip) {
        bus.audioFXNodes.first(where: { $0.id == nodeID })?.setBypassed(bypassed)
    }

    func setMasterPluginBypassed(_ nodeID: UUID, _ bypassed: Bool) {
        masterStrip.audioFXNodes.first(where: { $0.id == nodeID })?.setBypassed(bypassed)
    }

    func removePluginNode(_ nodeID: UUID, from slot: InstrumentSlot) {
        slot.knobMappings.removeAll { $0.nodeID == nodeID }
        if let mIdx = slot.midiFXNodes.firstIndex(where: { $0.id == nodeID }) {
            var list = slot.midiFXNodes
            let removed = list.remove(at: mIdx)
            for bytes in MIDIBytes.allNotesOff() {
                slot.deliverMIDIDirectlyToAudioNodes(bytes)
            }
            slot.setMIDIFXNodes(list)
            removed.tearDownMIDIRenderResourcesIfNeeded()
            signalProbe.refresh()
            return
        }
        if slot.instrumentNode?.id == nodeID {
            let oldInst = slot.instrumentNode
            slot.allNotesOff()
            withEngineGraphMutation { baseFormat in
                slot.setInstrumentNode(nil, lastSamplerFX: nil)
                slot.trimDB = 0
                rewireTrackChain(slot, format: baseFormat)
                removeSamplerEffects(for: oldInst?.avAudioUnit)
                if let u = oldInst?.avAudioUnit, u.engine != nil {
                    engine.detach(u)
                }
            }
            return
        }
        if let aIdx = slot.audioFXNodes.firstIndex(where: { $0.id == nodeID }) {
            var list = slot.audioFXNodes
            let removed = list.remove(at: aIdx)
            withEngineGraphMutation { baseFormat in
                slot.setAudioFXNodes(list)
                let fmt = slot.audioUnit.flatMap(alignedBusFormat) ?? baseFormat
                rewireTrackChain(slot, format: fmt)
                if let u = removed.avAudioUnit, u.engine != nil {
                    engine.detach(u)
                }
            }
        }
    }

    func removePluginNode(_ nodeID: UUID, from bus: BusStrip) {
        guard let idx = bus.audioFXNodes.firstIndex(where: { $0.id == nodeID }) else { return }
        bus.knobMappings.removeAll { $0.nodeID == nodeID }
        var list = bus.audioFXNodes
        let removed = list.remove(at: idx)
        withEngineGraphMutation { baseFormat in
            bus.setAudioFXNodes(list)
            rewireBusChain(bus, format: baseFormat)
            if let u = removed.avAudioUnit, u.engine != nil {
                engine.detach(u)
            }
        }
    }

    func removeMasterPluginNode(_ nodeID: UUID) {
        guard let idx = masterStrip.audioFXNodes.firstIndex(where: { $0.id == nodeID }) else { return }
        masterFXExplicitlyConfigured = true
        var list = masterStrip.audioFXNodes
        let removed = list.remove(at: idx)
        withEngineGraphMutation { baseFormat in
            masterStrip.setAudioFXNodes(list)
            connectMixerChain(format: baseFormat)
            if let u = removed.avAudioUnit, u.engine != nil {
                engine.detach(u)
            }
        }
    }

    // MARK: - Output 先切替と Post-Fader Aux Send（DAG 循環防止付き）

    func setTrackOutput(_ slot: InstrumentSlot, to target: AudioOutputTarget) {
        let normalized: AudioOutputTarget
        if case .bus(let b) = target, !(0..<buses.count).contains(b) {
            normalized = .master
        } else {
            normalized = target
        }
        guard slot.outputTarget != normalized else { return }
        slot.outputTarget = normalized
        if slot.instrumentNode != nil {
            withEngineGraphMutation { baseFormat in
                let fmt = slot.audioUnit.flatMap(alignedBusFormat) ?? baseFormat
                rewireTrackChain(slot, format: fmt)
            }
        }
        refreshSolos()
    }

    /// Send 量 0 で休眠中の Bus 間 `sendMixer` があれば切断し、AVAudioEngine 内部グラフの偽閉路を防ぐ
    private func pruneDormantBusSendMixers(format: AVAudioFormat?) {
        for candidate in buses {
            let hasDormant = candidate.sendMixers.keys.contains { (candidate.sends[$0] ?? 0) <= 0 }
            if hasDormant {
                rewireBusChain(candidate, format: format)
            }
        }
    }

    /// `sourceBusIndex` の主出力を `.bus(targetBusIndex)` へ変更しても DAG 閉路が生じないか判定する
    func canRouteBusOutput(from sourceBusIndex: Int, to targetBusIndex: Int) -> Bool {
        guard buses.indices.contains(sourceBusIndex),
              buses.indices.contains(targetBusIndex)
        else { return false }
        let currentOutputs = buses.enumerated().map { idx, bus in
            idx == sourceBusIndex ? AudioOutputTarget.master : bus.outputTarget
        }
        return BusRoutingGraph.canRoute(
            fromBus: sourceBusIndex,
            toBus: targetBusIndex,
            outputs: currentOutputs,
            sends: buses.map(\.sends)
        )
    }

    /// `sourceBusIndex` から `targetBusIndex` へ有効 Send (> 0) を張っても DAG 閉路が生じないか判定する
    func canRouteBusSend(from sourceBusIndex: Int, to targetBusIndex: Int) -> Bool {
        guard buses.indices.contains(sourceBusIndex),
              buses.indices.contains(targetBusIndex)
        else { return false }
        var currentSends = buses.map(\.sends)
        currentSends[sourceBusIndex].removeValue(forKey: targetBusIndex)
        return BusRoutingGraph.canRoute(
            fromBus: sourceBusIndex,
            toBus: targetBusIndex,
            outputs: buses.map(\.outputTarget),
            sends: currentSends
        )
    }

    @discardableResult
    func setBusOutput(_ busIndex: Int, to target: AudioOutputTarget) -> Bool {
        guard buses.indices.contains(busIndex) else { return false }
        if case .bus(let targetBus) = target {
            guard canRouteBusOutput(from: busIndex, to: targetBus) else { return false }
        }
        let bus = buses[busIndex]
        guard bus.outputTarget != target else { return true }
        bus.setOutputTarget(target)
        withEngineGraphMutation { baseFormat in
            pruneDormantBusSendMixers(format: baseFormat)
            rewireBusChain(bus, format: baseFormat)
        }
        refreshSolos()
        return true
    }

    func setTrackSend(_ slot: InstrumentSlot, busIndex: Int, level: Float) {
        guard (0..<buses.count).contains(busIndex) else { return }
        let clamped = min(1, max(0, level))
        let hadActiveMixer = slot.sendMixers[busIndex] != nil
        if clamped <= 0 {
            slot.sends.removeValue(forKey: busIndex)
        } else {
            slot.sends[busIndex] = clamped
        }

        if hadActiveMixer {
            // 既に分岐ミキサーが接続済みなら outputVolume の変更のみで無瞬断反映
            slot.sendMixers[busIndex]?.outputVolume = clamped
            if clamped <= 0 && !engine.isRunning {
                withEngineGraphMutation { baseFormat in
                    let fmt = slot.audioUnit.flatMap(alignedBusFormat) ?? baseFormat
                    rewireTrackChain(slot, format: fmt)
                }
            }
        } else if clamped > 0 && slot.instrumentNode != nil {
            withEngineGraphMutation { baseFormat in
                let fmt = slot.audioUnit.flatMap(alignedBusFormat) ?? baseFormat
                rewireTrackChain(slot, format: fmt)
            }
        }
        refreshSolos()
    }

    @discardableResult
    func setBusSend(_ sourceBusIndex: Int, toBus targetBusIndex: Int, level: Float) -> Bool {
        guard buses.indices.contains(sourceBusIndex),
              buses.indices.contains(targetBusIndex)
        else { return false }
        let clamped = min(1, max(0, level))
        if clamped > 0 {
            guard canRouteBusSend(from: sourceBusIndex, to: targetBusIndex) else { return false }
        }
        let bus = buses[sourceBusIndex]
        let hadActiveMixer = bus.sendMixers[targetBusIndex] != nil
        bus.setSendLevel(clamped, forBus: targetBusIndex)
        if !hadActiveMixer && clamped > 0 {
            withEngineGraphMutation { baseFormat in
                pruneDormantBusSendMixers(format: baseFormat)
                rewireBusChain(bus, format: baseFormat)
            }
        }
        refreshSolos()
        return true
    }

    /// 席を空にする（現在のスタック一式を暗黙 draft として棚に入れてから外す）
    func unload(_ slot: InstrumentSlot) {
        let oldNodes = slot.allNodes
        guard !oldNodes.isEmpty else { return }
        slot.stashDraft()
        slot.allNotesOff()
        let oldMixers = [slot.outputMixer, slot.trimMixer, slot.faderMixer]
        let oldSendMixers = Array(slot.sendMixers.values)

        withEngineGraphMutation { _ in
            slot.detachAll()
            for mixer in oldMixers { detachMixer(mixer) }
            for sm in oldSendMixers where sm.engine != nil {
                engine.disconnectNodeInput(sm)
                engine.disconnectNodeOutput(sm)
                engine.detach(sm)
            }
            slot.sendMixers.removeAll()
            for node in oldNodes {
                removeSamplerEffects(for: node.avAudioUnit)
                if let u = node.avAudioUnit, u.engine != nil {
                    engine.disconnectNodeInput(u)
                    engine.disconnectNodeOutput(u)
                    engine.detach(u)
                }
            }
        }
    }

    /// 全ロード済みプラグインの fullState キャッシュを更新する（重い保存の直前に呼ぶ）
    func refreshAllStateCaches() {
        func refresh(_ slot: InstrumentSlot) {
            guard !slot.allNodes.isEmpty else { return }
            let start = DispatchTime.now().uptimeNanoseconds
            slot.refreshStateCache()
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            if ms > 50 {
                NSLog(
                    "fullState 高: slot %d (%@) %.1fms", slot.index + 1,
                    slot.displayName ?? "?", ms)
            }
        }
        for slot in slots { refresh(slot) }
        refresh(drumSlot)
        for bus in buses { bus.refreshStateCaches() }
        masterStrip.refreshStateCaches()
    }

    // MARK: - Drafts の切替と昇格（スタック一式の復元）

    private func tearDownSlotContentsWithoutStashing(_ slot: InstrumentSlot) {
        let oldNodes = slot.allNodes
        let oldMixers = [slot.outputMixer, slot.trimMixer, slot.faderMixer]
        let oldSendMixers = Array(slot.sendMixers.values)
        guard !oldNodes.isEmpty || oldMixers.contains { $0.engine != nil } || !oldSendMixers.isEmpty else { return }
        slot.allNotesOff()
        withEngineGraphMutation { _ in
            slot.detachAll()
            for mixer in oldMixers { detachMixer(mixer) }
            for sm in oldSendMixers where sm.engine != nil {
                engine.disconnectNodeInput(sm)
                engine.disconnectNodeOutput(sm)
                engine.detach(sm)
            }
            slot.sendMixers.removeAll()
            for node in oldNodes {
                removeSamplerEffects(for: node.avAudioUnit)
                if let u = node.avAudioUnit, u.engine != nil {
                    engine.disconnectNodeInput(u)
                    engine.disconnectNodeOutput(u)
                    engine.detach(u)
                }
            }
        }
    }

    /// draft のスタック一式を席へ着せる。**新しいノードをすべて生成し世代を確かめてから**、
    /// 初めて棚から外す（`beforeCommit`）・今のスタックを退避 / 撤去する — `await` の途中で Workspace が
    /// 切り替わったり生成に失敗したりしても、席も棚も壊さない（Santa R2-2）
    private func restoreDraftStack(
        _ draft: Draft, into slot: InstrumentSlot, stashCurrent: Bool,
        beforeCommit: () -> Void = {}
    ) async throws {
        let generation = contentGeneration

        // 稼働中の他席と UUID が衝突しないよう、復元ごとに必要なら新規 UUID を採番し、knobs の nodeID も同期する
        // （着せ替える席の今のノードは撤去されるので数えない）
        let occupiedIDs = Set((slots + [drumSlot]).filter { $0 !== slot }.flatMap { $0.allNodes.map(\.id) })
            .union(buses.flatMap { $0.audioFXNodes.map(\.id) })
            .union(masterStrip.audioFXNodes.map(\.id))
        var idMap: [UUID: UUID] = [:]
        func safeID(_ preferred: UUID?) -> UUID {
            guard let preferred else { return UUID() }
            if occupiedIDs.contains(preferred) {
                let fresh = UUID()
                idMap[preferred] = fresh
                return fresh
            }
            return preferred
        }

        // MIDI FX 生成
        var newMIDIFX: [PluginNode] = []
        for fxSnap in draft.midiFX ?? [] {
            let resolvedID = safeID(fxSnap.id)
            if let node = try? await PluginNode.instantiate(
                description: fxSnap.description, name: fxSnap.name,
                expectedKind: .midiFX, id: resolvedID, hostTempo: hostTempo) {
                node.setBypassed(fxSnap.bypassed == true)
                node.applyState(fxSnap.state)
                newMIDIFX.append(node)
            }
        }

        // Audio FX 生成
        var newAudioFX: [PluginNode] = []
        for fxSnap in draft.audioFX ?? [] {
            let resolvedID = safeID(fxSnap.id)
            if let node = try? await PluginNode.instantiate(
                description: fxSnap.description, name: fxSnap.name,
                expectedKind: .audioFX, id: resolvedID, hostTempo: hostTempo) {
                node.setBypassed(fxSnap.bypassed == true)
                node.applyState(fxSnap.state)
                newAudioFX.append(node)
            }
        }

        // 先頭音源生成（失敗したら throw — まだ何も壊していない）
        var newInstrument: PluginNode?
        if draft.componentType != 0 {
            let instID = safeID(draft.instrumentNodeID)
            if let oldInstID = draft.instrumentNodeID, oldInstID != instID {
                idMap[oldInstID] = instID
            }
            newInstrument = try await instantiateInstrumentNode(
                description: draft.description, name: draft.name, id: instID)
        }
        try Task.checkCancellation()
        try ensureGeneration(generation)

        // ── ここから同期: 棚から外す → 今のスタックを退避 / 撤去 → 装着 ──
        beforeCommit()
        if stashCurrent && !slot.allNodes.isEmpty {
            slot.stashDraft()
        }
        tearDownSlotContentsWithoutStashing(slot)
        slot.setMIDIFXNodes(newMIDIFX)
        slot.setAudioFXNodes(newAudioFX)
        if let newInstrument {
            installPreparedInstrument(newInstrument, into: slot, stashingPrevious: false)
        } else {
            withEngineGraphMutation { baseFormat in
                rewireTrackChain(slot, format: baseFormat)
            }
        }
        var adjustedDraft = draft
        if !idMap.isEmpty, let knobs = adjustedDraft.knobs {
            adjustedDraft.knobs = knobs.map { mapping in
                var copy = mapping
                if let oldID = copy.nodeID, let newID = idMap[oldID] {
                    copy.nodeID = newID
                }
                return copy
            }
        }
        slot.applyDraftScalars(adjustedDraft)
    }

    func loadDefault(on slot: InstrumentSlot) async {
        guard let snapshot = slot.defaultSnapshot else { return }
        do {
            try await restoreDraftStack(snapshot, into: slot, stashCurrent: false)
            NSLog("default: %@ を既定へ戻した", snapshot.name)
        } catch {
            NSLog("default: %@ の復元に失敗: %@", snapshot.name, String(describing: error))
        }
    }

    func activateDraft(withID id: UUID, on slot: InstrumentSlot) async {
        guard let draft = slot.drafts.first(where: { $0.id == id }) else { return }
        do {
            // 棚から外すのは装着の直前（生成失敗・切替で棚の音色を失わない）
            try await restoreDraftStack(draft, into: slot, stashCurrent: true) {
                _ = slot.removeDraft(id: id)
            }
        } catch {
            NSLog("draft: %@ の切替に失敗: %@", draft.name, String(describing: error))
        }
    }

    nonisolated static func promotionTarget(from index: Int, occupied: [Bool]) -> Int? {
        let count = occupied.count
        for step in 1..<count {
            let candidate = (index + step) % count
            if !occupied[candidate] { return candidate }
        }
        return nil
    }

    @discardableResult
    func promoteActiveDraft() async -> Int? {
        let source = selectedSlot
        guard !source.allNodes.isEmpty,
              let target = Self.promotionTarget(
                  from: selected, occupied: slots.map { !$0.allNodes.isEmpty })
        else { return nil }

        let installTap = shouldInstallMeterTaps && engine.isRunning
        let contents = source.releaseContents()
        slots[target].adoptContents(contents, installTap: installTap && contents.instrumentNode != nil)
        selected = target
        activeStrip = .track(target)
        signalProbe.refresh()

        if let next = source.drafts.last {
            do {
                // 棚から外すのは装着の直前（Santa R2-2）
                try await restoreDraftStack(next, into: source, stashCurrent: false) {
                    _ = source.popLatestDraft()
                }
            } catch {
                NSLog("draft: 工房の着せ直しに失敗 (%@): %@", next.name,
                      String(describing: error))
            }
        }
        refreshSolos()
        return target
    }

    // MARK: - 永続化（Snapshot / Restore）

    enum RestoreTarget: Equatable {
        case drum
        case track(Int)
        case invalid
    }

    static func restoreTarget(snapIndex: Int, savedTrackCount: Int) -> RestoreTarget {
        if snapIndex == savedTrackCount { return .drum }
        if (0..<min(savedTrackCount, trackCount)).contains(snapIndex) {
            return .track(snapIndex)
        }
        return .invalid
    }

    func snapshot() -> RackSnapshot {
        var snaps = slots.compactMap { $0.snapshot() }
        if let drum = drumSlot.snapshot() {
            snaps.append(drum)
        }
        // 未接続で切り替えられなかった保存デバイス（wanted）も保存する — 開いて閉じただけで NULL に消さない（Santa R2-5）
        var snapshot = RackSnapshot(
            slots: snaps, selected: selected, outputDeviceUID: outputDeviceUID ?? wantedOutputUID)
        snapshot.trackCount = Self.trackCount
        snapshot.masterGain = masterGain
        let busSnaps = buses.compactMap { $0.snapshot() }
        snapshot.buses = busSnaps.isEmpty ? nil : busSnaps
        if masterFXExplicitlyConfigured || masterStrip.audioFXNodes.count != 1
            || masterStrip.audioFXNodes.first?.description.componentSubType != kAudioUnitSubType_PeakLimiter
            || masterStrip.audioFXNodes.first?.bypassed == true
        {
            snapshot.masterFX = masterStrip.audioFXNodes.map { $0.snapshot() }
        }
        return snapshot
    }

    /// - Parameter replacingAllSlots: true = **ラック丸ごとの入れ替え**（起動時復元・Workspace 切替）。
    ///   snapshot.slots に無い稼働席（Track 0..<64 + Drum）も完全に撤去し、席の属性を初期状態へ戻す —
    ///   非アクティブ Workspace の AU が AVAudioEngine の裏で動き続けない（design/22）。
    ///   false = 席単位の部分ロード（.lldata の選択席取り込み）で、他の席には触れない
    /// - Parameter expectingGeneration: 部分ロード（.lldata）の開始時に控えた世代。`await` の間に丸ごと入れ替え
    ///   （Workspace 切替）が走ったら、生成したノードを捨てて何も装着せずに戻る（Santa R2-3）
    func restore(
        from snapshot: RackSnapshot, resetGlobals: Bool = true, replacingAllSlots: Bool = false,
        expectingGeneration: UInt64? = nil
    ) async {
        if replacingAllSlots { contentGeneration &+= 1 }  // 進行中の非同期ロードは装着させない（Santa R1 F2）
        let generation = replacingAllSlots ? contentGeneration : (expectingGeneration ?? contentGeneration)
        guard generation == contentGeneration else { return }
        if resetGlobals {
            masterGain = min(1, max(0, snapshot.masterGain ?? 1))
            masterStrip.resetMeterState()

            // Master スタックの復元（nil = 初期 PeakLimiter 1 台へ戻す）
            let oldMasterNodes = masterStrip.audioFXNodes
            let newMasterFX: [PluginNode]
            if let masterSnaps = snapshot.masterFX {
                masterFXExplicitlyConfigured = true
                var loaded: [PluginNode] = []
                for fxSnap in masterSnaps {
                    if let node = try? await PluginNode.instantiate(
                        description: fxSnap.description, name: fxSnap.name,
                        expectedKind: .audioFX, id: fxSnap.id, hostTempo: hostTempo) {
                        node.setBypassed(fxSnap.bypassed == true)
                        node.applyState(fxSnap.state)
                        loaded.append(node)
                    }
                }
                guard generation == contentGeneration else { return }
                newMasterFX = loaded
            } else {
                masterFXExplicitlyConfigured = false
                newMasterFX = [PluginNode.makeDefaultMasterPeakLimiter(hostTempo: hostTempo)]
            }
            withEngineGraphMutation { baseFormat in
                masterStrip.setAudioFXNodes(newMasterFX)
                connectMixerChain(format: baseFormat)
                for old in oldMasterNodes {
                    if let u = old.avAudioUnit, u.engine != nil { engine.detach(u) }
                }
            }

            // Bus 1〜8 の復元（snapshot.buses に無い Bus は既定状態へリセット）
            let busSnapMap = Dictionary(
                uniqueKeysWithValues: (snapshot.buses ?? [])
                    .filter { buses.indices.contains($0.index) }
                    .map { ($0.index, $0) })

            for bus in buses {
                let oldFX = bus.audioFXNodes
                if let busSnap = busSnapMap[bus.index] {
                    var newFX: [PluginNode] = []
                    for fxSnap in busSnap.audioFX ?? [] {
                        if let node = try? await PluginNode.instantiate(
                            description: fxSnap.description, name: fxSnap.name,
                            expectedKind: .audioFX, id: fxSnap.id, hostTempo: hostTempo) {
                            node.setBypassed(fxSnap.bypassed == true)
                            node.applyState(fxSnap.state)
                            newFX.append(node)
                        }
                    }
                    guard generation == contentGeneration else { return }
                    bus.resetToDefaults()
                    bus.customName = busSnap.customName
                    bus.rotoColor = busSnap.rotoColor
                    bus.gain = busSnap.gain
                    bus.pan = min(1, max(-1, busSnap.pan ?? 0))
                    bus.mute = busSnap.mute ?? false
                    bus.solo = busSnap.solo ?? false
                    bus.knobMappings = busSnap.knobs ?? []
                    withEngineGraphMutation { baseFormat in
                        bus.setAudioFXNodes(newFX)
                        rewireBusChain(bus, format: baseFormat)
                        for old in oldFX {
                            if let u = old.avAudioUnit, u.engine != nil { engine.detach(u) }
                        }
                    }
                } else if !bus.isDefaultState || !oldFX.isEmpty || !bus.sendMixers.isEmpty {
                    bus.resetToDefaults()
                    withEngineGraphMutation { baseFormat in
                        bus.setAudioFXNodes([])
                        rewireBusChain(bus, format: baseFormat)
                        for old in oldFX {
                            if let u = old.avAudioUnit, u.engine != nil { engine.detach(u) }
                        }
                    }
                }
            }
            for (_, busSnap) in busSnapMap.sorted(by: { $0.key < $1.key }) {
                if let out = busSnap.outputTarget {
                    _ = setBusOutput(busSnap.index, to: out)
                }
                for (targetBus, lvl) in (busSnap.sends ?? [:]).sorted(by: { $0.key < $1.key }) {
                    _ = setBusSend(busSnap.index, toBus: targetBus, level: lvl)
                }
            }
        }

        let savedTrackCount = snapshot.trackCount ?? 8
        if replacingAllSlots {
            for slot in slots + [drumSlot] {
                tearDownSlotContentsWithoutStashing(slot)  // detachAll がノード参照も外す
                slot.resetSeatMetadata()
            }
        }
        for snap in snapshot.slots {
            let slot: InstrumentSlot
            switch Self.restoreTarget(snapIndex: snap.index, savedTrackCount: savedTrackCount) {
            case .drum: slot = drumSlot
            case .track(let index): slot = slots[index]
            case .invalid: continue
            }

            // 稼働中の旧ノード（音源・MIDI FX・Audio FX・分岐ミキサー）を先に完全撤去する
            tearDownSlotContentsWithoutStashing(slot)

            // 前段 MIDI FX と後段 Audio FX を復元
            var restoredMIDIFX: [PluginNode] = []
            for fxSnap in snap.midiFX ?? [] {
                if let node = try? await PluginNode.instantiate(
                    description: fxSnap.description, name: fxSnap.name,
                    expectedKind: .midiFX, id: fxSnap.id, hostTempo: hostTempo) {
                    node.setBypassed(fxSnap.bypassed == true)
                    node.applyState(fxSnap.state)
                    restoredMIDIFX.append(node)
                }
            }
            guard generation == contentGeneration else { return }
            slot.setMIDIFXNodes(restoredMIDIFX)

            var restoredAudioFX: [PluginNode] = []
            for fxSnap in snap.audioFX ?? [] {
                if let node = try? await PluginNode.instantiate(
                    description: fxSnap.description, name: fxSnap.name,
                    expectedKind: .audioFX, id: fxSnap.id, hostTempo: hostTempo) {
                    node.setBypassed(fxSnap.bypassed == true)
                    node.applyState(fxSnap.state)
                    restoredAudioFX.append(node)
                }
            }
            guard generation == contentGeneration else { return }
            slot.setAudioFXNodes(restoredAudioFX)

            slot.outputTarget = snap.outputTarget ?? .master
            slot.sends = (snap.sends ?? [:]).filter { $0.value > 0 }

            if snap.componentType == 0 {
                slot.applySnapshot(snap)
                continue
            }
            do {
                try await load(
                    description: snap.description,
                    name: snap.name,
                    id: snap.instrumentNodeID ?? UUID(),
                    stashingPrevious: false,
                    into: slot,
                    expectingGeneration: generation)
                slot.applySnapshot(snap)
            } catch is CancellationError {
                return  // 丸ごと入れ替えに追い越された（装着していない）
            } catch {
                NSLog("restore: slot %d (%@) failed: %@", snap.index + 1, snap.name,
                      String(describing: error))
                // 音源が生成できなくても、席の属性と**共有棚**は必ず戻す（次の保存で棚を消さない — Santa R2-1）
                slot.applySnapshot(snap)
            }
        }

        refreshSolos()
        if resetGlobals {
            if (0..<Self.trackCount).contains(snapshot.selected) {
                selected = snapshot.selected
            }
            activeStrip = .track(selected)
            if let uid = snapshot.outputDeviceUID {
                _ = switchOutput(toUID: uid)
            }
        }
        NSLog("restore: %d slots restored", snapshot.slots.count)
        signalProbe.refresh()
    }

    func routeKeyboard(_ bytes: [UInt8]) {
        selectedSlot.sendMIDI(bytes)
    }

    func routeDrums(_ bytes: [UInt8]) {
        drumSlot.sendMIDI(bytes)
    }
}

// MARK: - Roving Signal Probe の観測点解決（design/19）

extension InstrumentRack: SignalProbeHost {
    private func probeSlot(_ track: Int) -> InstrumentSlot? {
        if track == Self.trackCount { return drumSlot }
        return slots.indices.contains(track) ? slots[track] : nil
    }

    func probeSource(for point: SignalProbePoint) -> SignalProbeSource {
        switch point {
        case .trackMIDIInput(let track):
            guard let tap = probeSlot(track)?.midiProbe else { return .unavailable }
            return .midi(tap, code: MIDIProbeTap.input)
        case .trackMIDIFXOutput(let track, let node):
            guard let slot = probeSlot(track), let tap = slot.midiProbe,
                  let index = slot.midiFXNodes.firstIndex(where: { $0.id == node })
            else { return .unavailable }
            return .midi(tap, code: MIDIProbeTap.afterStage(index))
        case .trackInstrumentMIDIInput(let track):
            guard let tap = probeSlot(track)?.midiProbe else { return .unavailable }
            return .midi(tap, code: MIDIProbeTap.instrumentInput)
        case .trackInstrumentOutput(let track):
            guard let slot = probeSlot(track), let unit = slot.instrumentNode?.avAudioUnit
            else { return .unavailable }
            return .renderNotify(unit, gain: slot.probeTrimGain)
        case .trackAudioFXOutput(let track, let node):
            guard let unit = probeSlot(track)?.audioFXNodes.first(where: { $0.id == node })?.avAudioUnit
            else { return .unavailable }
            return .renderNotify(unit, gain: nil)
        case .trackPostFader(let track):
            guard let slot = probeSlot(track),
                  let unit = slot.upstreamBeforeOutputMixer() as? AVAudioUnit
            else { return .unavailable }
            return .renderNotify(unit, gain: slot.probeGain)
        case .busAudioFXOutput(let bus, let node):
            guard buses.indices.contains(bus),
                  let unit = buses[bus].audioFXNodes.first(where: { $0.id == node })?.avAudioUnit
            else { return .unavailable }
            return .renderNotify(unit, gain: nil)
        case .busPostFader(let bus):
            guard buses.indices.contains(bus) else { return .unavailable }
            let strip = buses[bus]
            if let unit = strip.audioFXNodes.last?.avAudioUnit {
                return .renderNotify(unit, gain: strip.probeGain)
            }
            // FX 無し Bus はメーター Tap（inputMixer）からの分岐（実時間のみ）
            guard let branch = strip.probeBranch else { return .unavailable }
            return .branch(branch)
        case .masterAudioFXOutput(let node):
            guard let unit = masterStrip.audioFXNodes.first(where: { $0.id == node })?.avAudioUnit
            else { return .unavailable }
            return .renderNotify(unit, gain: nil)
        case .masterOutput:
            return .branch(masterProbeBranch)
        }
    }

    var probeMainOutputUnit: (unit: AudioUnit, sampleRate: Double)? {
        guard !engine.isInManualRenderingMode, let unit = engine.outputNode.audioUnit else { return nil }
        let rate = engine.outputNode.inputFormat(forBus: 0).sampleRate
        guard rate > 0 else { return nil }
        return (unit, rate)
    }

    var probeIsManualRendering: Bool { engine.isInManualRenderingMode }

    fileprivate func configureSignalProbe() {
        signalProbe.host = self
        signalProbe.deviceChannelCountProvider = { [weak self] in
            guard let self else { return 0 }
            return OutputDevice.currentInfo(engine: self.engine)?.outputChannels ?? 0
        }
        signalProbe.currentDeviceUIDProvider = { [weak self] in
            guard let self else { return nil }
            return OutputDevice.currentInfo(engine: self.engine)?.uid
        }
        // 録音が自分で止まった（レート変化の保護停止など）ときもガードを戻す
        masterRecorder.$isRecording
            .removeDuplicates()
            .sink { [weak self] recording in self?.signalProbe.setRecording(recording) }
            .store(in: &probeCancellables)
    }
}
