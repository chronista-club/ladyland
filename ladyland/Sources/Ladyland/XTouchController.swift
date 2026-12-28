import Foundation
import Combine
import RotoKit

@MainActor
final class XTouchController: ObservableObject {
    @Published private(set) var bank = XTouchBank()
    @Published private(set) var stemBankStart = 0
    @Published private(set) var stemBankPending = 0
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
    var transportStateProvider: (() -> (playing: Bool, cycle: Bool))?

    init(
        rack: InstrumentRack,
        onSelect: @escaping (Int) -> Void,
        onSelectBus: ((Int) -> Void)? = nil,
        onChange: @escaping () -> Void
    ) {
        self.rack = rack
        self.onSelect = onSelect
        self.onSelectBus = onSelectBus ?? { [weak rack] busIndex in rack?.selectBus(busIndex) }
        self.onChange = onChange
    }

    private var task: Task<Void, Never>?
    private var sent: [String: [UInt8]] = [:]
    private var stemTouched: Set<Int> = []

    /// 現在タッチされている物理フェーダー集合（0..<8 = Ch 1〜8, 8 = Master）
    var activeTouched: Set<Int> {
        bank.touched.union(stemTouched)
    }

    /// Produce Stems 直結バンクを使う状態か（ステムが 1 本以上装填済みかつ Produce Stems 表示中）
    var isUsingStemBank: Bool {
        produceStemsActive && !rack.loadedStemSlots.isEmpty
    }

    /// Master (index 8) 以外のチャンネルフェーダー (0..<8) に触れているか
    private var hasChannelTouch: Bool {
        !activeTouched.subtracting([8]).isEmpty
    }

    static func maxStemBankStart(stemCount: Int) -> Int {
        guard stemCount > 8 else { return 0 }
        return ((stemCount - 1) / 8) * 8
    }

    private func clampedStemStart(stemCount: Int) -> Int {
        min(max(0, stemBankStart), Self.maxStemBankStart(stemCount: stemCount))
    }

    /// Produce マルチトラック波形面が前面にある間 `true` にし、X-Touch Ch 1〜8 を装填済みステム列へ 1:1 直結させる
    func setProduceStemsActive(_ active: Bool) {
        guard produceStemsActive != active else {
            let maxStart = Self.maxStemBankStart(stemCount: rack.loadedStemSlots.count)
            if stemBankStart > maxStart {
                stemBankStart = maxStart
                stemBankPending = 0
            }
            return
        }
        produceStemsActive = active
        let maxStart = Self.maxStemBankStart(stemCount: rack.loadedStemSlots.count)
        if stemBankStart > maxStart {
            stemBankStart = maxStart
            stemBankPending = 0
        }
        // フェーダー位置と LCD を即座に再投影させるため送信済みフェーダーキャッシュを無効化
        for ch in 0..<8 {
            sent.removeValue(forKey: "fader.\(ch)")
        }
    }

    /// 指定した `slotIndex` が現在 X-Touch の Ch 1〜8 (`0..<8`) に割り当たっていればそのチャンネルを返す
    func assignedChannel(forSlotIndex slotIndex: Int) -> Int? {
        guard layer == .tracks else { return nil }
        for (channel, strip) in strips.enumerated() where strip.index == slotIndex {
            return channel
        }
        return nil
    }

    func isChannelTouched(_ channel: Int) -> Bool {
        activeTouched.contains(channel)
    }

    /// 現在 X-Touch の Tracks レイヤー（および画面 Mini Mixer / XTouchSurfaceView）が表示する Track slotIndex 列
    var activeTrackIndices: [Int] {
        if isUsingStemBank {
            let loaded = rack.loadedStemSlots
            let start = clampedStemStart(stemCount: loaded.count)
            let end = min(start + 8, loaded.count)
            return start < end ? loaded[start..<end].map(\.index) : []
        }
        return bank.indices(trackCount: rack.slots.count)
    }

    var hasPendingBankMove: Bool {
        isUsingStemBank ? stemBankPending != 0 : bank.pending != 0
    }

    var canMoveBankBackward: Bool {
        if isUsingStemBank {
            let base = clampedStemStart(stemCount: rack.loadedStemSlots.count)
            return base + stemBankPending > 0
        }
        return bank.start + bank.pending > 0
    }

    var canMoveBankForward: Bool {
        if isUsingStemBank {
            let count = rack.loadedStemSlots.count
            let maxStart = Self.maxStemBankStart(stemCount: count)
            let base = clampedStemStart(stemCount: count)
            return base + stemBankPending < maxStart
        }
        return bank.start + bank.pending < max(0, rack.slots.count - 8)
    }

    var compactBankRangeLabel: String {
        if isUsingStemBank {
            let loaded = rack.loadedStemSlots
            let start = clampedStemStart(stemCount: loaded.count)
            let end = min(start + 8, loaded.count)
            return start < end ? "Stems \(start + 1)–\(end)" : "Stems"
        }
        let start = bank.start
        let end = min(start + 8, rack.slots.count)
        return "T\(start + 1)–T\(end)"
    }

    var navigationHeaderLabel: String {
        if isUsingStemBank {
            let loaded = rack.loadedStemSlots
            let start = clampedStemStart(stemCount: loaded.count)
            let end = min(start + 8, loaded.count)
            return start < end ? "Stems \(start + 1)–\(end) / \(loaded.count) Stems" : "0 Stems"
        }
        return "T\(bank.start + 1)–T\(min(bank.start + 8, rack.slots.count)) / \(rack.slots.count) Tracks"
    }

    func setLayer(_ target: MixerLayerMode) {
        if hasChannelTouch {
            pendingLayer = (target == layer) ? nil : target
        } else {
            pendingLayer = nil
            if layer != target {
                layer = target
            }
        }
    }

    func toggleLayer() {
        let effective = pendingLayer ?? layer
        setLayer(effective == .tracks ? .buses : .tracks)
    }

    func move(_ delta: Int) {
        guard layer == .tracks else { return }
        if isUsingStemBank {
            let count = rack.loadedStemSlots.count
            let maxStart = Self.maxStemBankStart(stemCount: count)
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
            bank.move(delta, trackCount: rack.slots.count)
        }
    }

    func select(_ index: Int) { onSelect(index) }
    func selectBus(_ busIndex: Int) { onSelectBus(busIndex) }
    func setMaster(_ value: Float) { rack.masterGain = min(1, max(0, value)); onChange() }

    func handle(_ event: XTouchMCU.Event) {
        if case let .touch(index, down) = event {
            guard (0...8).contains(index) else { return }
            if down {
                if isUsingStemBank {
                    stemTouched.insert(index)
                    objectWillChange.send()
                } else {
                    bank.touch(index, down: true, trackCount: rack.slots.count)
                }
            } else {
                let removedStemTouch = stemTouched.remove(index) != nil
                if bank.touched.contains(index) {
                    bank.touch(index, down: false, trackCount: rack.slots.count)
                }
                if !hasChannelTouch, stemBankPending != 0 {
                    let maxStart = Self.maxStemBankStart(stemCount: rack.loadedStemSlots.count)
                    let base = min(max(0, stemBankStart), maxStart)
                    stemBankStart = min(maxStart, max(0, base + stemBankPending))
                    stemBankPending = 0
                } else if removedStemTouch {
                    objectWillChange.send()
                }
            }
            // release 後には現在値をもう一度送り、抑止期間中の値と揃える。
            if !down {
                sent.removeValue(forKey: "fader.\(index)")
                if !hasChannelTouch, let next = pendingLayer {
                    pendingLayer = nil
                    layer = next
                }
            }
            return
        }
        guard !greeting else { return }
        if case .toggleBuses = event { toggleLayer(); return }
        if case let .move(delta) = event { move(delta); return }
        if case let .fader(8, gain) = event {
            if activeTouched.contains(8) { setMaster(gain) }
            return
        }
        let channel: Int
        switch event {
        case let .fader(i, _), let .pan(i, _), let .mute(i), let .solo(i), let .select(i), let .centerPan(i):
            channel = i
        default:
            return
        }
        guard (0..<8).contains(channel) else { return }

        switch layer {
        case .tracks:
            let slot: InstrumentSlot
            let targetSlotIndex: Int
            if isUsingStemBank {
                let loaded = rack.loadedStemSlots
                let stemIdx = clampedStemStart(stemCount: loaded.count) + channel
                guard loaded.indices.contains(stemIdx) else { return }
                slot = loaded[stemIdx]
                targetSlotIndex = slot.index
            } else {
                let index = bank.start + channel
                guard rack.slots.indices.contains(index) else { return }
                slot = rack.slots[index]
                targetSlotIndex = index
            }
            switch event {
            case let .fader(_, gain):
                guard activeTouched.contains(channel) else { return } // motor echo はgainへ戻さない
                slot.gain = min(1, max(0, gain))
            case let .pan(_, delta): slot.pan = min(1, max(-1, slot.pan + Float(delta) * 0.02))
            case .centerPan: slot.pan = 0
            case .mute: slot.mute.toggle()
            case .solo: slot.solo.toggle()
            case .select: onSelect(targetSlotIndex)
            default: return
            }
        case .buses:
            guard rack.buses.indices.contains(channel) else { return }
            let bus = rack.buses[channel]
            switch event {
            case let .fader(_, gain):
                guard activeTouched.contains(channel) else { return }
                bus.gain = min(1, max(0, gain))
            case let .pan(_, delta): bus.pan = min(1, max(-1, bus.pan + Float(delta) * 0.02))
            case .centerPan: bus.pan = 0
            case .mute: bus.mute.toggle()
            case .solo: bus.solo.toggle()
            case .select: onSelectBus(channel)
            default: return
            }
        }
        onChange()
    }

    private static func bandPartHexRGB(_ part: BandPart) -> UInt32 {
        UInt32(part.accentHex.dropFirst(), radix: 16) ?? 0xffffff
    }

    var strips: [XTouchStrip] {
        switch layer {
        case .tracks:
            if isUsingStemBank {
                let loaded = rack.loadedStemSlots
                let start = clampedStemStart(stemCount: loaded.count)
                let end = min(start + 8, loaded.count)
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
            return bank.indices(trackCount: rack.slots.count).map { index in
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
            return rack.buses.map { bus in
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

    private var activeBankIdentity: (stemMode: Bool, start: Int) {
        if isUsingStemBank {
            return (true, clampedStemStart(stemCount: rack.loadedStemSlots.count))
        }
        return (false, bank.start)
    }

    /// 一接続につき一本の送信ループ。release は await stop してから Quiesced へ。
    func start(ready: @escaping @MainActor () async -> Void,
               greetingDuration: TimeInterval = 0.8,
               send: @escaping @MainActor ([UInt8]) async throws -> Void) {
        guard task == nil else { return }
        connected = true; greeting = true; error = nil; sent = [:]
        task = Task { [weak self] in
            await ready()
            guard let self, !Task.isCancelled else { return }
            let deadline = Date().addingTimeInterval(greetingDuration)
            while !Task.isCancelled {
                greeting = Date() < deadline
                let bankIdentity = activeBankIdentity
                let currentLayer = layer
                let touchedNow = activeTouched
                let transportState = transportStateProvider?()
                    ?? (playing: rack.stemTransport.isPlaying,
                        cycle: rack.stemTransport.loopEnabled && rack.stemTransport.loopRange != nil)
                let frames = XTouchProjection.frames(
                    strips: strips,
                    master: rack.masterGain,
                    touched: touchedNow,
                    greeting: greeting,
                    busesActive: currentLayer == .buses,
                    transportPlaying: transportState.playing,
                    cycleActive: transportState.cycle
                )
                do {
                    for frame in frames {
                        try Task.checkCancellation()
                        guard bankIdentity == activeBankIdentity, currentLayer == layer else { break }
                        if frame.key.hasPrefix("fader."), let i = Int(frame.key.dropFirst(6)), activeTouched.contains(i) { continue }
                        guard sent[frame.key] != frame.bytes else { continue }
                        try await send(frame.bytes)
                        try Task.checkCancellation()
                        sent[frame.key] = frame.bytes
                    }
                    error = nil
                    try await Task.sleep(for: .milliseconds(50))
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
        task?.cancel()
        await task?.value
        task = nil; sent = [:]; pendingLayer = nil
        stemTouched.removeAll(); stemBankPending = 0
        bank.releaseTouches()
    }
}
