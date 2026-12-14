import Foundation
import Combine
import RotoKit

@MainActor
final class XTouchController: ObservableObject {
    @Published private(set) var bank = XTouchBank()
    @Published private(set) var layer: MixerLayerMode = .tracks
    @Published private(set) var pendingLayer: MixerLayerMode?
    @Published private(set) var connected = false
    @Published private(set) var greeting = false
    @Published private(set) var error: String?
    let rack: InstrumentRack
    let onSelect: (Int) -> Void
    let onSelectBus: (Int) -> Void
    let onChange: () -> Void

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

    /// Master (index 8) 以外のチャンネルフェーダー (0..<8) に触れているか
    private var hasChannelTouch: Bool {
        !bank.touched.subtracting([8]).isEmpty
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
        bank.move(delta, trackCount: rack.slots.count)
    }

    func select(_ index: Int) { onSelect(index) }
    func selectBus(_ busIndex: Int) { onSelectBus(busIndex) }
    func setMaster(_ value: Float) { rack.masterGain = min(1, max(0, value)); onChange() }

    func handle(_ event: XTouchMCU.Event) {
        if case let .touch(index, down) = event {
            bank.touch(index, down: down, trackCount: rack.slots.count)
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
            if bank.touched.contains(8) { setMaster(gain) }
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
            let index = bank.start + channel
            guard rack.slots.indices.contains(index) else { return }
            let slot = rack.slots[index]
            switch event {
            case let .fader(_, gain):
                guard bank.touched.contains(channel) else { return } // motor echo はgainへ戻さない
                slot.gain = min(1, max(0, gain))
            case let .pan(_, delta): slot.pan = min(1, max(-1, slot.pan + Float(delta) * 0.02))
            case .centerPan: slot.pan = 0
            case .mute: slot.mute.toggle()
            case .solo: slot.solo.toggle()
            case .select: onSelect(index)
            default: return
            }
        case .buses:
            guard rack.buses.indices.contains(channel) else { return }
            let bus = rack.buses[channel]
            switch event {
            case let .fader(_, gain):
                guard bank.touched.contains(channel) else { return }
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

    var strips: [XTouchStrip] {
        switch layer {
        case .tracks:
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
                let start = bank.start
                let currentLayer = layer
                let frames = XTouchProjection.frames(
                    strips: strips,
                    master: rack.masterGain,
                    touched: bank.touched,
                    greeting: greeting,
                    busesActive: currentLayer == .buses
                )
                do {
                    for frame in frames {
                        try Task.checkCancellation()
                        guard start == bank.start, currentLayer == layer else { break }
                        if frame.key.hasPrefix("fader."), let i = Int(frame.key.dropFirst(6)), bank.touched.contains(i) { continue }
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
        task = nil; sent = [:]; pendingLayer = nil; bank.releaseTouches()
    }
}
