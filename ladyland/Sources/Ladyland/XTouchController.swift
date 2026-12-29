import Foundation
import Combine
import RotoKit

@MainActor
final class XTouchController: ObservableObject {
    /// ホスト起点（初期同期・Session/Bank/Layer切替・画面スライダー操作）でモーターを動かした直後の逆流抑止窓（秒）
    static let hostMotorEchoSuppressionWindow: TimeInterval = 0.20
    /// 静電タッチ未発火のフェーダー操作中に画面の `XT1〜XT8` バッジを点灯維持する時間窓（秒）
    static let touchlessActivityWindow: TimeInterval = 0.35
    /// タッチレス連続移動中の LCD SysEx 送信保留＆先行アシスト収束窓（秒）
    static let touchlessMotionSettleWindow: TimeInterval = 0.12
    /// タッチレス連続移動中のモーター先行アシスト予測時間（秒）と先行幅・最小検知刻み（0...1 スケール、X-Touch 10-bit ADC 1刻み = 16/16383 ≈ 0.000977 未満）
    static let touchlessLeadHorizon: TimeInterval = 0.035
    static let touchlessMaxLead: Float = 0.022
    static let touchlessMinLead: Float = 0.006
    static let touchlessStepThreshold: Float = 0.0004
    private static let mcuQuantizationEpsilon: Float = 1.5 / 16383.0

    static let disabledChannelsDefaultsKey = "ladyland.xtouch.disabledChannels"

    @Published private(set) var bank = XTouchBank()
    @Published private(set) var disabledChannels: Set<Int>
    @Published private(set) var stemBankStart = 0
    @Published private(set) var stemBankPending = 0
    @Published private(set) var busBankStart = 0
    @Published private(set) var busBankPending = 0
    @Published private(set) var produceStemsActive = false
    @Published private(set) var layer: MixerLayerMode = .tracks
    @Published private(set) var pendingLayer: MixerLayerMode?
    @Published private(set) var connected = false
    @Published private(set) var greeting = false
    @Published private(set) var error: String?
    let rack: InstrumentRack
    let onSelect: (Int) -> Void
    let onSelectBus: (Int) -> Void
    let onChange: () -> Void
    let now: () -> TimeInterval
    private let userDefaults: UserDefaults?
    var transportStateProvider: (() -> (playing: Bool, cycle: Bool))?

    init(
        rack: InstrumentRack,
        onSelect: @escaping (Int) -> Void,
        onSelectBus: ((Int) -> Void)? = nil,
        onChange: @escaping () -> Void,
        userDefaults: UserDefaults? = nil,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.rack = rack
        self.onSelect = onSelect
        self.onSelectBus = onSelectBus ?? { [weak rack] busIndex in rack?.selectBus(busIndex) }
        self.onChange = onChange
        self.userDefaults = userDefaults
        self.now = now
        if let saved = userDefaults?.array(forKey: Self.disabledChannelsDefaultsKey) as? [Int] {
            let valid = Array(Set(saved.filter { (0..<8).contains($0) })).sorted()
            self.disabledChannels = Set(valid.count >= 8 ? Array(valid.prefix(7)) : valid)
        } else {
            self.disabledChannels = []
        }
    }

    /// 現在有効（ON）な物理チャンネル番号列（0..<8、昇順。最低 1 本）
    var enabledChannels: [Int] {
        (0..<8).filter { !disabledChannels.contains($0) }
    }

    /// 1 ページあたりに割り当てられる有効チャンネル数（1...8）
    var pageWidth: Int {
        max(1, enabledChannels.count)
    }

    func isChannelEnabled(_ channel: Int) -> Bool {
        if channel == 8 { return true }
        return (0..<8).contains(channel) && !disabledChannels.contains(channel)
    }

    private func logicalOffset(forPhysicalChannel channel: Int) -> Int? {
        guard (0..<8).contains(channel), !disabledChannels.contains(channel) else { return nil }
        return enabledChannels.firstIndex(of: channel)
    }

    /// 物理チャンネル（0..<8）の有効 / スキップを切り替える。最後の 1 本を OFF にする操作は拒否する。
    @discardableResult
    func setChannelEnabled(_ channel: Int, _ enabled: Bool) -> Bool {
        guard (0..<8).contains(channel) else { return false }
        let next = enabled ? disabledChannels.subtracting([channel]) : disabledChannels.union([channel])
        guard next.count < 8 else { return false }
        applyDisabledChannels(next)
        return true
    }

    func resetDisabledChannels() {
        applyDisabledChannels([])
    }

    private func applyDisabledChannels(_ next: Set<Int>) {
        let sanitized = Set(next.filter { (0..<8).contains($0) })
        guard sanitized.count < 8, sanitized != disabledChannels else { return }
        let newlyDisabled = sanitized.subtracting(disabledChannels)
        let nextWidth = max(1, 8 - sanitized.count)
        for ch in newlyDisabled {
            stemTouched.remove(ch)
            busTouched.remove(ch)
            if bank.touched.contains(ch) {
                bank.touch(ch, down: false, trackCount: rack.slots.count, windowSize: nextWidth)
            }
            clearTouchlessActivity(for: ch)
            clearTouchlessMotion(for: ch)
            hostMotorSuppressedUntil.removeValue(forKey: ch)
        }
        disabledChannels = sanitized
        userDefaults?.set(Array(sanitized).sorted(), forKey: Self.disabledChannelsDefaultsKey)

        let maxStem = Self.maxStemBankStart(stemCount: rack.loadedStemSlots.count, pageWidth: nextWidth)
        if stemBankStart > maxStem { stemBankStart = maxStem }
        if stemBankStart + stemBankPending > maxStem { stemBankPending = maxStem - stemBankStart }

        let maxBus = Self.maxStemBankStart(stemCount: rack.buses.count, pageWidth: nextWidth)
        if busBankStart > maxBus { busBankStart = maxBus }
        if busBankStart + busBankPending > maxBus { busBankPending = maxBus - busBankStart }

        bank.clamp(trackCount: rack.slots.count, windowSize: nextWidth)

        if !hasChannelTouch {
            if stemBankPending != 0 {
                stemBankStart = min(maxStem, max(0, stemBankStart + stemBankPending))
                stemBankPending = 0
            }
            if busBankPending != 0 {
                busBankStart = min(maxBus, max(0, busBankStart + busBankPending))
                busBankPending = 0
            }
            if bank.pending != 0 {
                bank.move(0, trackCount: rack.slots.count, windowSize: nextWidth)
            }
            if let nextLayer = pendingLayer {
                pendingLayer = nil
                layer = nextLayer
            }
        }
        invalidateFaderCacheForHostSwitch()
    }

    private struct TouchlessAssistState {
        var lastActualGain: Float
        var lastTimestamp: TimeInterval
        var lastDirection: Int
        var activeMotorTarget: Float
    }

    private var task: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?
    private var sendWakePending = false
    private var sent: [String: [UInt8]] = [:]
    private var stemTouched: Set<Int> = []
    private var busTouched: Set<Int> = []
    private var hostMotorSuppressedUntil: [Int: TimeInterval] = [:]
    private var touchlessActiveUntil: [Int: TimeInterval] = [:]
    private var touchlessExpiryTasks: [Int: Task<Void, Never>] = [:]
    private var touchlessAssist: [Int: TouchlessAssistState] = [:]
    private var touchlessSettleUntil: [Int: TimeInterval] = [:]
    private var touchlessSettleTasks: [Int: Task<Void, Never>] = [:]
    private var urgentFaderChannels: Set<Int> = []
    /// 実機フェーダー受信に由来する目標エコーバイト列（これが一致する送信はホスト起点モーター移動とみなさない）
    private var hardwareDrivenFaderBytes: [Int: [UInt8]] = [:]

    /// 現在タッチされている物理フェーダー集合（0..<8 = Ch 1〜8, 8 = Master）
    var activeTouched: Set<Int> {
        bank.touched.union(stemTouched).union(busTouched)
    }

    /// ホスト起点のモーター移動直後として記録し、200ms 間だけ未タッチ `.fader` の逆流を抑止する
    func noteHostMotorCommand(channel: Int) {
        guard (0...8).contains(channel) else { return }
        hostMotorSuppressedUntil[channel] = now() + Self.hostMotorEchoSuppressionWindow
    }

    /// 指定チャンネルがホスト起点モーター移動直後の逆流抑止窓内にあるか
    func isHostMotorSuppressed(_ channel: Int) -> Bool {
        guard let deadline = hostMotorSuppressedUntil[channel] else { return false }
        if now() < deadline {
            return true
        }
        hostMotorSuppressedUntil.removeValue(forKey: channel)
        return false
    }

    /// 静電タッチ中、または直近のタッチレスフェーダー移動中であれば `true`（`XT1〜XT8` バッジ等の表示用・副作用なし）
    func isChannelActive(_ channel: Int) -> Bool {
        if activeTouched.contains(channel) { return true }
        guard let deadline = touchlessActiveUntil[channel] else { return false }
        return now() < deadline
    }

    private func wakeSendLoop() {
        sendWakePending = true
        sleepTask?.cancel()
        sleepTask = nil
    }

    private func waitNextSendCycle() async throws {
        if sendWakePending {
            sendWakePending = false
            try Task.checkCancellation()
            await Task.yield()
            return
        }
        let sleeper = Task<Void, Never> {
            _ = try? await Task.sleep(for: .milliseconds(50))
        }
        sleepTask = sleeper
        await withTaskCancellationHandler {
            await sleeper.value
        } onCancel: {
            sleeper.cancel()
        }
        sleepTask = nil
        sendWakePending = false
        try Task.checkCancellation()
    }

    private func scheduleTouchlessExpiry(for channel: Int) {
        touchlessExpiryTasks[channel]?.cancel()
        let delayMs = Int((Self.touchlessActivityWindow * 1000).rounded(.up)) + 15
        touchlessExpiryTasks[channel] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled else { return }
            if let deadline = self.touchlessActiveUntil[channel], self.now() >= deadline {
                self.touchlessActiveUntil.removeValue(forKey: channel)
                self.touchlessExpiryTasks.removeValue(forKey: channel)
                self.objectWillChange.send()
            }
        }
    }

    private func clearTouchlessActivity(for channel: Int) {
        touchlessExpiryTasks[channel]?.cancel()
        touchlessExpiryTasks.removeValue(forKey: channel)
        touchlessActiveUntil.removeValue(forKey: channel)
    }

    private func isTouchlessMoving(_ channel: Int) -> Bool {
        guard let deadline = touchlessSettleUntil[channel] else { return false }
        if now() < deadline {
            return true
        }
        _ = settleExpiredTouchlessMotionIfNeeded(for: channel)
        return false
    }

    private func clearTouchlessMotion(for channel: Int) {
        touchlessSettleTasks[channel]?.cancel()
        touchlessSettleTasks.removeValue(forKey: channel)
        touchlessSettleUntil.removeValue(forKey: channel)
        touchlessAssist.removeValue(forKey: channel)
        urgentFaderChannels.remove(channel)
    }

    @discardableResult
    private func settleExpiredTouchlessMotionIfNeeded(for channel: Int) -> Bool {
        guard let deadline = touchlessSettleUntil[channel], now() >= deadline else { return false }
        touchlessSettleTasks[channel]?.cancel()
        touchlessSettleTasks.removeValue(forKey: channel)
        touchlessSettleUntil.removeValue(forKey: channel)
        touchlessAssist.removeValue(forKey: channel)
        // 先行アシスト解除と同時に hardwareDrivenFaderBytes を原子的に実位置で刻印し、自己抑止の誤発火を防ぐ
        let settledBytes = XTouchMCU.fader(channel, currentActualFaderGain(for: channel))
        hardwareDrivenFaderBytes[channel] = settledBytes
        if sent["fader.\(channel)"] != settledBytes {
            urgentFaderChannels.insert(channel)
        }
        return true
    }

    private func settleAllExpiredTouchlessMotions() {
        for channel in Array(touchlessSettleUntil.keys) {
            _ = settleExpiredTouchlessMotionIfNeeded(for: channel)
        }
    }

    private func scheduleTouchlessSettle(for channel: Int) {
        touchlessSettleTasks[channel]?.cancel()
        let delayMs = Int((Self.touchlessMotionSettleWindow * 1000).rounded(.up)) + 15
        touchlessSettleTasks[channel] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled else { return }
            if self.settleExpiredTouchlessMotionIfNeeded(for: channel) {
                self.wakeSendLoop()
            }
        }
    }

    private func recordHardwareFaderInput(channel: Int, clampedGain: Float) {
        guard !activeTouched.contains(channel) else { return }
        let t = now()
        let wasActive = isChannelActive(channel)
        touchlessActiveUntil[channel] = t + Self.touchlessActivityWindow
        scheduleTouchlessExpiry(for: channel)

        var motorTarget = clampedGain
        var shouldSendMotorUpdate = true

        if let prev = touchlessAssist[channel], (t - prev.lastTimestamp) <= Self.touchlessMotionSettleWindow {
            let dt = max(0.003, t - prev.lastTimestamp)
            let delta = clampedGain - prev.lastActualGain
            if abs(delta) >= Self.touchlessStepThreshold {
                let direction = delta > 0 ? 1 : -1
                let reversed = (prev.lastDirection != 0 && direction != prev.lastDirection)
                let passedPreviousTarget = (direction > 0 && clampedGain > prev.activeMotorTarget + Self.mcuQuantizationEpsilon)
                    || (direction < 0 && clampedGain < prev.activeMotorTarget - Self.mcuQuantizationEpsilon)
                if reversed || passedPreviousTarget || prev.lastDirection == 0 {
                    let velocity = abs(delta) / Float(dt)
                    let lead = min(Self.touchlessMaxLead, max(Self.touchlessMinLead, velocity * Float(Self.touchlessLeadHorizon)))
                    let rawTarget = min(1, max(0, clampedGain + Float(direction) * lead))
                    let quantizedTarget = Float((rawTarget * 16383).rounded()) / 16383.0
                    motorTarget = quantizedTarget
                    touchlessAssist[channel] = TouchlessAssistState(
                        lastActualGain: clampedGain,
                        lastTimestamp: t,
                        lastDirection: direction,
                        activeMotorTarget: quantizedTarget
                    )
                } else {
                    // 前回の先行目標までの区間を滑走中（またはモーター追従分）: 自走ループ防止のため先行目標を更新しない
                    motorTarget = prev.activeMotorTarget
                    shouldSendMotorUpdate = false
                    touchlessAssist[channel] = TouchlessAssistState(
                        lastActualGain: clampedGain,
                        lastTimestamp: t,
                        lastDirection: prev.lastDirection,
                        activeMotorTarget: prev.activeMotorTarget
                    )
                }
            } else {
                // サブステップ変動は lastActualGain / lastTimestamp を据え置き、累積差分が閾値を超えるまで保持する
                motorTarget = prev.activeMotorTarget
                shouldSendMotorUpdate = false
            }
        } else {
            let quantizedInitial = Float((clampedGain * 16383).rounded()) / 16383.0
            motorTarget = quantizedInitial
            touchlessAssist[channel] = TouchlessAssistState(
                lastActualGain: clampedGain,
                lastTimestamp: t,
                lastDirection: 0,
                activeMotorTarget: quantizedInitial
            )
        }

        touchlessSettleUntil[channel] = t + Self.touchlessMotionSettleWindow
        scheduleTouchlessSettle(for: channel)

        if shouldSendMotorUpdate {
            hardwareDrivenFaderBytes[channel] = XTouchMCU.fader(channel, motorTarget)
            sent.removeValue(forKey: "fader.\(channel)")
            urgentFaderChannels.insert(channel)
            wakeSendLoop()
        }
        if !wasActive {
            objectWillChange.send()
        }
    }

    private func currentActualFaderGain(for channel: Int) -> Float {
        if channel == 8 {
            return rack.masterGain
        }
        guard let offset = logicalOffset(forPhysicalChannel: channel) else { return 0 }
        switch layer {
        case .tracks:
            if isUsingStemBank {
                let loaded = rack.loadedStemSlots
                let idx = clampedStemStart(stemCount: loaded.count) + offset
                return loaded.indices.contains(idx) ? loaded[idx].gain : 0
            } else {
                let idx = bank.start + offset
                return rack.slots.indices.contains(idx) ? rack.slots[idx].gain : 0
            }
        case .buses:
            let idx = clampedBusStart(busCount: rack.buses.count) + offset
            return rack.buses.indices.contains(idx) ? rack.buses[idx].gain : 0
        }
    }

    private func currentFaderBytes(for channel: Int) -> [UInt8] {
        _ = settleExpiredTouchlessMotionIfNeeded(for: channel)
        if let assist = touchlessAssist[channel] {
            return XTouchMCU.fader(channel, assist.activeMotorTarget)
        }
        return XTouchMCU.fader(channel, currentActualFaderGain(for: channel))
    }

    /// Produce Stems 直結バンクを使う状態か（ステムが 1 本以上装填済みかつ Produce Stems 表示中）
    var isUsingStemBank: Bool {
        produceStemsActive && !rack.loadedStemSlots.isEmpty
    }

    /// Master (index 8) 以外のチャンネルフェーダー (0..<8) に触れているか
    private var hasChannelTouch: Bool {
        !activeTouched.subtracting([8]).isEmpty
    }

    static func maxStemBankStart(stemCount: Int, pageWidth: Int = 8) -> Int {
        let w = max(1, pageWidth)
        guard stemCount > w else { return 0 }
        return ((stemCount - 1) / w) * w
    }

    private func clampedStemStart(stemCount: Int) -> Int {
        min(max(0, stemBankStart), Self.maxStemBankStart(stemCount: stemCount, pageWidth: pageWidth))
    }

    private func clampedBusStart(busCount: Int) -> Int {
        min(max(0, busBankStart), Self.maxStemBankStart(stemCount: busCount, pageWidth: pageWidth))
    }

    /// Produce マルチトラック波形面が前面にある間 `true` にし、有効な X-Touch Ch を装填済みステム列へ 1:1 直結させる
    func setProduceStemsActive(_ active: Bool) {
        guard produceStemsActive != active else {
            let maxStart = Self.maxStemBankStart(stemCount: rack.loadedStemSlots.count, pageWidth: pageWidth)
            if stemBankStart > maxStart {
                stemBankStart = maxStart
                stemBankPending = 0
                invalidateFaderCacheForHostSwitch()
            }
            return
        }
        produceStemsActive = active
        let maxStart = Self.maxStemBankStart(stemCount: rack.loadedStemSlots.count, pageWidth: pageWidth)
        if stemBankStart > maxStart {
            stemBankStart = maxStart
            stemBankPending = 0
        }
        invalidateFaderCacheForHostSwitch()
    }

    /// Session 切替・Bank/Layer 移動・Workspace 切替などホスト側の担当切替時に送信済みフェーダーキャッシュを無効化して即座に再投影させる
    func invalidateFaderCacheForHostSwitch(includeMaster: Bool = false) {
        let upper = includeMaster ? 8 : 7
        for ch in 0...upper {
            clearTouchlessMotion(for: ch)
            sent.removeValue(forKey: "fader.\(ch)")
            hardwareDrivenFaderBytes.removeValue(forKey: ch)
        }
        wakeSendLoop()
    }

    /// 画面スライダー等ホスト側の音量変更を通知し、残存エコー印を消して送信ループを即時起床させる
    func noteHostGainEdited(channel: Int) {
        guard (0...8).contains(channel) else { return }
        clearTouchlessMotion(for: channel)
        hardwareDrivenFaderBytes.removeValue(forKey: channel)
        wakeSendLoop()
    }

    /// 指定した `slotIndex` が現在 X-Touch の有効物理チャンネル (`0..<8`) に割り当たっていればそのチャンネルを返す
    func assignedChannel(forSlotIndex slotIndex: Int) -> Int? {
        guard layer == .tracks else { return nil }
        for (channel, strip) in channelStrips.enumerated() where strip?.index == slotIndex {
            return channel
        }
        return nil
    }

    func assignedChannel(forBusIndex busIndex: Int) -> Int? {
        guard layer == .buses else { return nil }
        for (channel, strip) in channelStrips.enumerated() where strip?.index == busIndex {
            return channel
        }
        return nil
    }

    func isChannelTouched(_ channel: Int) -> Bool {
        activeTouched.contains(channel)
    }

    /// 現在 X-Touch の Tracks レイヤー（および画面 Mini Mixer / XTouchSurfaceView）が表示する Track slotIndex 列
    var activeTrackIndices: [Int] {
        let w = pageWidth
        if isUsingStemBank {
            let loaded = rack.loadedStemSlots
            let start = clampedStemStart(stemCount: loaded.count)
            let end = min(start + w, loaded.count)
            return start < end ? loaded[start..<end].map(\.index) : []
        }
        return bank.indices(trackCount: rack.slots.count, windowSize: w)
    }

    /// 現在 X-Touch の Buses レイヤーが表示する Bus index 列
    var activeBusIndices: [Int] {
        let w = pageWidth
        let count = rack.buses.count
        let start = clampedBusStart(busCount: count)
        let end = min(start + w, count)
        return start < end ? Array(start..<end) : []
    }

    var hasPendingBankMove: Bool {
        switch layer {
        case .tracks:
            return isUsingStemBank ? stemBankPending != 0 : bank.pending != 0
        case .buses:
            return busBankPending != 0
        }
    }

    var canMoveBankBackward: Bool {
        switch layer {
        case .tracks:
            if isUsingStemBank {
                let base = clampedStemStart(stemCount: rack.loadedStemSlots.count)
                return base + stemBankPending > 0
            }
            return bank.start + bank.pending > 0
        case .buses:
            let base = clampedBusStart(busCount: rack.buses.count)
            return base + busBankPending > 0
        }
    }

    var canMoveBankForward: Bool {
        let w = pageWidth
        switch layer {
        case .tracks:
            if isUsingStemBank {
                let count = rack.loadedStemSlots.count
                let maxStart = Self.maxStemBankStart(stemCount: count, pageWidth: w)
                let base = clampedStemStart(stemCount: count)
                return base + stemBankPending < maxStart
            }
            return bank.start + bank.pending < max(0, rack.slots.count - w)
        case .buses:
            let count = rack.buses.count
            let maxStart = Self.maxStemBankStart(stemCount: count, pageWidth: w)
            let base = clampedBusStart(busCount: count)
            return base + busBankPending < maxStart
        }
    }

    var enabledChannelsShortLabel: String {
        let enabled = enabledChannels
        guard let first = enabled.first, let last = enabled.last else { return "XT" }
        if enabled.count == 8 { return "X-Touch" }
        if enabled.count == 1 { return "XT\(first + 1)" }
        let isContiguous = (last - first + 1 == enabled.count)
        return isContiguous ? "XT\(first + 1)–\(last + 1)" : "XT(\(enabled.count)ch)"
    }

    func compactProduceIndicatorLabel(stemCount: Int) -> String {
        let prefix = enabledChannelsShortLabel
        if layer == .buses {
            let buses = activeBusIndices
            if let first = buses.first, let last = buses.last {
                return disabledChannels.isEmpty
                    ? "X-Touch: BUS \(first + 1)–\(last + 1)"
                    : "\(prefix): B\(first + 1)–B\(last + 1)"
            }
            return "\(prefix): BUS"
        }
        let start = clampedStemStart(stemCount: stemCount)
        let end = min(start + pageWidth, stemCount)
        return start < end ? "\(prefix): \(start + 1)–\(end)" : prefix
    }

    var compactBankRangeLabel: String {
        let w = pageWidth
        if layer == .buses {
            let buses = activeBusIndices
            if let first = buses.first, let last = buses.last {
                return "B\(first + 1)–B\(last + 1)"
            }
            return "Buses"
        }
        if isUsingStemBank {
            let loaded = rack.loadedStemSlots
            let start = clampedStemStart(stemCount: loaded.count)
            let end = min(start + w, loaded.count)
            return start < end ? "Stems \(start + 1)–\(end)" : "Stems"
        }
        let start = bank.start
        let end = min(start + w, rack.slots.count)
        return "T\(start + 1)–T\(end)"
    }

    var navigationHeaderLabel: String {
        let w = pageWidth
        if layer == .buses {
            let buses = activeBusIndices
            if let first = buses.first, let last = buses.last {
                return "B\(first + 1)–B\(last + 1) / \(rack.buses.count) Buses"
            }
            return "0 Buses"
        }
        if isUsingStemBank {
            let loaded = rack.loadedStemSlots
            let start = clampedStemStart(stemCount: loaded.count)
            let end = min(start + w, loaded.count)
            return start < end ? "Stems \(start + 1)–\(end) / \(loaded.count) Stems" : "0 Stems"
        }
        return "T\(bank.start + 1)–T\(min(bank.start + w, rack.slots.count)) / \(rack.slots.count) Tracks"
    }

    func setLayer(_ target: MixerLayerMode) {
        if hasChannelTouch {
            pendingLayer = (target == layer) ? nil : target
        } else {
            pendingLayer = nil
            if layer != target {
                layer = target
                invalidateFaderCacheForHostSwitch()
            }
        }
    }

    func toggleLayer() {
        let effective = pendingLayer ?? layer
        setLayer(effective == .tracks ? .buses : .tracks)
    }

    func move(_ rawDelta: Int) {
        let w = pageWidth
        let delta: Int
        if rawDelta == 8 {
            delta = w
        } else if rawDelta == -8 {
            delta = -w
        } else {
            delta = rawDelta
        }
        let before = activeBankIdentity
        switch layer {
        case .tracks:
            if isUsingStemBank {
                let count = rack.loadedStemSlots.count
                let maxStart = Self.maxStemBankStart(stemCount: count, pageWidth: w)
                let base = min(max(0, stemBankStart), maxStart)
                let target = min(maxStart, max(0, base + stemBankPending + delta))
                if !hasChannelTouch {
                    stemBankStart = target
                    stemBankPending = 0
                } else {
                    stemBankStart = base
                    stemBankPending = target - base
                }
            } else {
                bank.move(delta, trackCount: rack.slots.count, windowSize: w)
            }
        case .buses:
            let count = rack.buses.count
            let maxStart = Self.maxStemBankStart(stemCount: count, pageWidth: w)
            let base = min(max(0, busBankStart), maxStart)
            let target = min(maxStart, max(0, base + busBankPending + delta))
            if !hasChannelTouch {
                busBankStart = target
                busBankPending = 0
            } else {
                busBankStart = base
                busBankPending = target - base
            }
        }
        if before != activeBankIdentity {
            invalidateFaderCacheForHostSwitch()
        }
    }

    func select(_ index: Int) { onSelect(index) }
    func selectBus(_ busIndex: Int) { onSelectBus(busIndex) }
    func setMaster(_ value: Float) {
        rack.masterGain = min(1, max(0, value))
        onChange()
        noteHostGainEdited(channel: 8)
    }

    func handle(_ event: XTouchMCU.Event) {
        if case let .touch(index, down) = event {
            guard (0...8).contains(index) else { return }
            if down {
                guard isChannelEnabled(index) else { return }
                hostMotorSuppressedUntil.removeValue(forKey: index)
                clearTouchlessActivity(for: index)
                clearTouchlessMotion(for: index)
                if index == 8 {
                    bank.touch(8, down: true, trackCount: rack.slots.count, windowSize: pageWidth)
                } else if layer == .buses {
                    busTouched.insert(index)
                    objectWillChange.send()
                } else if isUsingStemBank {
                    stemTouched.insert(index)
                    objectWillChange.send()
                } else {
                    bank.touch(index, down: true, trackCount: rack.slots.count, windowSize: pageWidth)
                }
            } else {
                guard isChannelEnabled(index) || activeTouched.contains(index) else { return }
                let bankBefore = activeBankIdentity
                let layerBefore = layer
                let removedStemTouch = stemTouched.remove(index) != nil
                let removedBusTouch = busTouched.remove(index) != nil
                if bank.touched.contains(index) {
                    bank.touch(index, down: false, trackCount: rack.slots.count, windowSize: pageWidth)
                }
                let w = pageWidth
                if !hasChannelTouch {
                    if stemBankPending != 0 {
                        let maxStart = Self.maxStemBankStart(stemCount: rack.loadedStemSlots.count, pageWidth: w)
                        let base = min(max(0, stemBankStart), maxStart)
                        stemBankStart = min(maxStart, max(0, base + stemBankPending))
                        stemBankPending = 0
                    }
                    if busBankPending != 0 {
                        let maxStart = Self.maxStemBankStart(stemCount: rack.buses.count, pageWidth: w)
                        let base = min(max(0, busBankStart), maxStart)
                        busBankStart = min(maxStart, max(0, base + busBankPending))
                        busBankPending = 0
                    }
                    if bank.pending != 0 {
                        bank.move(0, trackCount: rack.slots.count, windowSize: w)
                    }
                    if let next = pendingLayer {
                        pendingLayer = nil
                        layer = next
                    }
                }
                if removedStemTouch || removedBusTouch {
                    objectWillChange.send()
                }
                // release 後には現在値を即座にもう一度送り、抑止期間中の値と揃える。
                if bankBefore != activeBankIdentity || layerBefore != layer {
                    invalidateFaderCacheForHostSwitch()
                } else if isChannelEnabled(index) {
                    hardwareDrivenFaderBytes[index] = currentFaderBytes(for: index)
                    sent.removeValue(forKey: "fader.\(index)")
                    urgentFaderChannels.insert(index)
                    wakeSendLoop()
                }
            }
            return
        }
        guard !greeting else { return }
        if case .toggleBuses = event { toggleLayer(); return }
        if case let .move(delta) = event { move(delta); return }
        if case let .fader(8, gain) = event {
            guard activeTouched.contains(8) || !isHostMotorSuppressed(8) else { return }
            let clamped = min(1, max(0, gain))
            rack.masterGain = clamped
            recordHardwareFaderInput(channel: 8, clampedGain: clamped)
            onChange()
            return
        }
        let channel: Int
        switch event {
        case let .fader(i, _), let .pan(i, _), let .mute(i), let .solo(i), let .select(i), let .centerPan(i):
            channel = i
        default:
            return
        }
        guard let offset = logicalOffset(forPhysicalChannel: channel) else { return }

        switch layer {
        case .tracks:
            let slot: InstrumentSlot
            let targetSlotIndex: Int
            if isUsingStemBank {
                let loaded = rack.loadedStemSlots
                let stemIdx = clampedStemStart(stemCount: loaded.count) + offset
                guard loaded.indices.contains(stemIdx) else {
                    if case .fader = event, !activeTouched.contains(channel), !isHostMotorSuppressed(channel) {
                        sent.removeValue(forKey: "fader.\(channel)")
                        wakeSendLoop()
                    }
                    return
                }
                slot = loaded[stemIdx]
                targetSlotIndex = slot.index
            } else {
                let index = bank.start + offset
                guard rack.slots.indices.contains(index) else {
                    if case .fader = event, !activeTouched.contains(channel), !isHostMotorSuppressed(channel) {
                        sent.removeValue(forKey: "fader.\(channel)")
                        wakeSendLoop()
                    }
                    return
                }
                slot = rack.slots[index]
                targetSlotIndex = index
            }
            switch event {
            case let .fader(_, gain):
                guard activeTouched.contains(channel) || !isHostMotorSuppressed(channel) else { return }
                let clamped = min(1, max(0, gain))
                slot.gain = clamped
                recordHardwareFaderInput(channel: channel, clampedGain: clamped)
            case let .pan(_, delta): slot.pan = min(1, max(-1, slot.pan + Float(delta) * 0.02))
            case .centerPan: slot.pan = 0
            case .mute: slot.mute.toggle()
            case .solo: slot.solo.toggle()
            case .select: onSelect(targetSlotIndex)
            default: return
            }
        case .buses:
            let busIdx = clampedBusStart(busCount: rack.buses.count) + offset
            guard rack.buses.indices.contains(busIdx) else {
                if case .fader = event, !activeTouched.contains(channel), !isHostMotorSuppressed(channel) {
                    sent.removeValue(forKey: "fader.\(channel)")
                    wakeSendLoop()
                }
                return
            }
            let bus = rack.buses[busIdx]
            switch event {
            case let .fader(_, gain):
                guard activeTouched.contains(channel) || !isHostMotorSuppressed(channel) else { return }
                let clamped = min(1, max(0, gain))
                bus.gain = clamped
                recordHardwareFaderInput(channel: channel, clampedGain: clamped)
            case let .pan(_, delta): bus.pan = min(1, max(-1, bus.pan + Float(delta) * 0.02))
            case .centerPan: bus.pan = 0
            case .mute: bus.mute.toggle()
            case .solo: bus.solo.toggle()
            case .select: onSelectBus(busIdx)
            default: return
            }
        }
        onChange()
    }

    private static func bandPartHexRGB(_ part: BandPart) -> UInt32 {
        UInt32(part.accentHex.dropFirst(), radix: 16) ?? 0xffffff
    }

    var strips: [XTouchStrip] {
        let w = pageWidth
        switch layer {
        case .tracks:
            if isUsingStemBank {
                let loaded = rack.loadedStemSlots
                let start = clampedStemStart(stemCount: loaded.count)
                let end = min(start + w, loaded.count)
                guard start < end else { return [] }
                return loaded[start..<end].map { slot in
                    let rgb = slot.rotoColor.map { Roto.Color.palette[Int($0) % Roto.Color.palette.count] }
                        ?? Self.bandPartHexRGB(slot.effectivePart)
                    return XTouchStrip(
                        index: slot.index,
                        name: slot.trackName ?? "T\(slot.index + 1)",
                        gain: slot.gain,
                        pan: slot.pan,
                        mute: slot.mute,
                        solo: slot.solo,
                        selected: rack.activeStrip == .track(slot.index),
                        color: XTouchMCU.stripColor(rgb: rgb)
                    )
                }
            }
            return bank.indices(trackCount: rack.slots.count, windowSize: w).map { index in
                let slot = rack.slots[index]
                let rgb = slot.rotoColor.map { Roto.Color.palette[Int($0) % Roto.Color.palette.count] }
                return XTouchStrip(
                    index: index,
                    name: slot.trackName ?? "T\(index + 1)",
                    gain: slot.gain,
                    pan: slot.pan,
                    mute: slot.mute,
                    solo: slot.solo,
                    selected: rack.activeStrip == .track(index),
                    color: XTouchMCU.stripColor(rgb: rgb)
                )
            }
        case .buses:
            return activeBusIndices.map { busIdx in
                let bus = rack.buses[busIdx]
                let rgb = bus.rotoColor.map { Roto.Color.palette[Int($0) % Roto.Color.palette.count] }
                let trimmed = bus.customName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let shortName = trimmed.isEmpty ? "B\(bus.index + 1)" : trimmed
                return XTouchStrip(
                    index: bus.index,
                    name: shortName,
                    gain: bus.gain,
                    pan: bus.pan,
                    mute: bus.mute,
                    solo: bus.solo,
                    selected: rack.activeStrip == .bus(bus.index),
                    color: XTouchMCU.stripColor(rgb: rgb)
                )
            }
        }
    }

    /// 物理チャンネル 0..<8 ごとの割り当てストリップ（スキップした物理チャンネルや余り席は `nil`＝パーク）
    var channelStrips: [XTouchStrip?] {
        let logical = strips
        return (0..<8).map { channel in
            guard let offset = logicalOffset(forPhysicalChannel: channel),
                  logical.indices.contains(offset)
            else { return nil }
            return logical[offset]
        }
    }

    private struct BankIdentity: Equatable {
        var layer: MixerLayerMode
        var stemMode: Bool
        var start: Int
        var disabledMask: Int
    }

    private var activeBankIdentity: BankIdentity {
        let mask = disabledChannels.reduce(0) { $0 | (1 << $1) }
        switch layer {
        case .tracks:
            if isUsingStemBank {
                return BankIdentity(
                    layer: .tracks,
                    stemMode: true,
                    start: clampedStemStart(stemCount: rack.loadedStemSlots.count),
                    disabledMask: mask
                )
            }
            return BankIdentity(layer: .tracks, stemMode: false, start: bank.start, disabledMask: mask)
        case .buses:
            return BankIdentity(
                layer: .buses,
                stemMode: false,
                start: clampedBusStart(busCount: rack.buses.count),
                disabledMask: mask
            )
        }
    }

    private func sendFaderIfNeeded(
        channel faderChannel: Int,
        send: @escaping @MainActor ([UInt8]) async throws -> Void
    ) async throws {
        urgentFaderChannels.remove(faderChannel)
        guard !activeTouched.contains(faderChannel) else { return }
        let faderKey = "fader.\(faderChannel)"
        let payloadBytes = currentFaderBytes(for: faderChannel)
        guard sent[faderKey] != payloadBytes else {
            if hardwareDrivenFaderBytes[faderChannel] == payloadBytes {
                hardwareDrivenFaderBytes.removeValue(forKey: faderChannel)
            }
            return
        }
        let isHardwareEcho = (hardwareDrivenFaderBytes[faderChannel] == payloadBytes)
        if !isHardwareEcho {
            hardwareDrivenFaderBytes.removeValue(forKey: faderChannel)
        }
        try await send(payloadBytes)
        try Task.checkCancellation()
        sent[faderKey] = payloadBytes
        if hardwareDrivenFaderBytes[faderChannel] == payloadBytes {
            hardwareDrivenFaderBytes.removeValue(forKey: faderChannel)
        }
        if !isHardwareEcho {
            noteHostMotorCommand(channel: faderChannel)
        }
    }

    /// 一接続につき一本の送信ループ。release は await stop してから Quiesced へ。
    func start(ready: @escaping @MainActor () async -> Void,
               greetingDuration: TimeInterval = 0.8,
               send: @escaping @MainActor ([UInt8]) async throws -> Void) {
        guard task == nil else { return }
        connected = true; greeting = true; error = nil; sent = [:]
        sendWakePending = false
        for settleTask in touchlessSettleTasks.values {
            settleTask.cancel()
        }
        touchlessSettleTasks.removeAll()
        touchlessSettleUntil.removeAll()
        touchlessAssist.removeAll()
        urgentFaderChannels.removeAll()
        hostMotorSuppressedUntil.removeAll()
        hardwareDrivenFaderBytes.removeAll()
        task = Task { [weak self] in
            await ready()
            guard let self, !Task.isCancelled else { return }
            let deadline = Date().addingTimeInterval(greetingDuration)
            while !Task.isCancelled {
                greeting = Date() < deadline
                let bankIdentity = activeBankIdentity
                let currentLayer = layer
                self.settleAllExpiredTouchlessMotions()
                do {
                    // 1) タッチレスフェーダー移動・タッチ解除の 3-byte モーター目標値を SysEx / 全投影生成より先に最優先で即送する
                    if !greeting, !urgentFaderChannels.isEmpty {
                        for faderChannel in urgentFaderChannels.sorted() {
                            try Task.checkCancellation()
                            guard bankIdentity == activeBankIdentity, currentLayer == layer else { break }
                            try await self.sendFaderIfNeeded(channel: faderChannel, send: send)
                        }
                    }

                    let touchedNow = activeTouched
                    let transportState = transportStateProvider?()
                        ?? (playing: rack.stemTransport.isPlaying,
                            cycle: rack.stemTransport.loopEnabled && rack.stemTransport.loopRange != nil)
                    let frames = XTouchProjection.frames(
                        channelStrips: channelStrips,
                        master: rack.masterGain,
                        touched: touchedNow,
                        greeting: greeting,
                        busesActive: currentLayer == .buses,
                        transportPlaying: transportState.playing,
                        cycleActive: transportState.cycle
                    )
                    for frame in frames {
                        try Task.checkCancellation()
                        guard bankIdentity == activeBankIdentity, currentLayer == layer else { break }
                        if !greeting,
                           frame.key.hasPrefix("lcd."),
                           frame.key.hasSuffix(".1"),
                           let lcdChannel = Int(frame.key.dropFirst(4).dropLast(2)),
                           self.isTouchlessMoving(lcdChannel) {
                            // 連続フェーダー移動中は 15-byte LCD SysEx を保留し、指が止まった後に最終値だけ送る
                            continue
                        }
                        if frame.key.hasPrefix("fader."), let faderChannel = Int(frame.key.dropFirst(6)) {
                            try await self.sendFaderIfNeeded(channel: faderChannel, send: send)
                            continue
                        }
                        guard sent[frame.key] != frame.bytes else { continue }
                        try await send(frame.bytes)
                        try Task.checkCancellation()
                        sent[frame.key] = frame.bytes
                    }
                    error = nil
                    try await waitNextSendCycle()
                } catch {
                    if Task.isCancelled { break }
                    self.error = "X-Touch送信: \(error.localizedDescription)"
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        }
    }

    func stop() async {
        connected = false; greeting = false
        sleepTask?.cancel()
        sleepTask = nil
        sendWakePending = false
        urgentFaderChannels.removeAll()
        for expiryTask in touchlessExpiryTasks.values {
            expiryTask.cancel()
        }
        touchlessExpiryTasks.removeAll()
        touchlessActiveUntil.removeAll()
        for settleTask in touchlessSettleTasks.values {
            settleTask.cancel()
        }
        touchlessSettleTasks.removeAll()
        touchlessSettleUntil.removeAll()
        touchlessAssist.removeAll()
        hostMotorSuppressedUntil.removeAll()
        hardwareDrivenFaderBytes.removeAll()
        task?.cancel()
        await task?.value
        task = nil; sent = [:]; pendingLayer = nil
        stemTouched.removeAll(); stemBankPending = 0
        busTouched.removeAll(); busBankPending = 0
        bank.releaseTouches()
    }
}
