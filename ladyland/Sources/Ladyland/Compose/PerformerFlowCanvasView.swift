//! Compose 上段の **演者コンテナ Node Flow キャンバス**（design/20 §2・§3）。
//!
//! - 区画（キャンバス背景）は直角 0pt
//! - **全ケーブル + Probe 点は背景の単一 `Canvas` 1 枚**で一括描画し、その上に角丸カードを座標配置する
//! - 座標はすべて `ComposeFlowLayoutMath` の純粋計算（自由ドラッグ配置なし — Non-goal 1）
//! - 展開・出口アンカー変更は `LadylandRhythm`（`.interaction`）で拍に乗せて動かす

import CreoUI
import SwiftUI

struct PerformerFlowCanvasView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @Environment(\.ladylandRhythm) private var rhythm
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var appState: AppState
    @ObservedObject var probe: SignalProbeController
    let isPerformanceLocked: Bool

    /// Drum は鍵盤の選択（`rack.selected` = 0..<64）に乗らないので、展開だけを Compose が覚える
    @State private var drumExpanded = false

    var body: some View {
        let bindings = appState.composeKnobBindings()
        let input = Self.makeInput(appState: appState, drumExpanded: drumExpanded, knobBindings: bindings)
        let layout = ComposeFlowLayoutMath.layout(input)
        let nodes = Self.nodeIndex(appState: appState)
        let tabs = appState.composeFocusTabState
        ScrollView([.horizontal, .vertical]) {
            ZStack(alignment: .topLeading) {
                cableCanvas(layout)
                    .frame(width: layout.canvasSize.width, height: layout.canvasSize.height)
                    .allowsHitTesting(false)

                ForEach(layout.cards.sorted(by: cardOrder), id: \.id) { card in
                    cardView(card, input: input, nodes: nodes, bindings: bindings, tabs: tabs)
                        .offset(x: card.rect.minX, y: card.rect.minY)
                        .zIndex(zIndex(card))
                }

                probeHitTargets(layout)

                if let point = probe.activePoint {
                    probePopover(point: point, layout: layout)
                        .zIndex(100)
                }
            }
            .frame(width: layout.canvasSize.width, height: layout.canvasSize.height, alignment: .topLeading)
            .animation(rhythm.animation(.interaction, reduceMotion: reduceMotion), value: input.selectedPerformer)
            .animation(rhythm.animation(.interaction, reduceMotion: reduceMotion), value: input.anchor)
            .animation(rhythm.animation(.interaction, reduceMotion: reduceMotion), value: input.selectedBus)
        }
        .background(Rectangle().fill(theme.surfaceBgBase))
        .onChange(of: appState.rack.selected) { _, _ in drumExpanded = false }
    }

    // MARK: - 入力の組み立て（AppState → 純粋入力）

    @MainActor
    static func makeInput(
        appState: AppState, drumExpanded: Bool, knobBindings: [UUID: [ComposeKnobBinding]]
    ) -> ComposeFlowInput {
        let rack = appState.rack
        func modules(_ slot: InstrumentSlot) -> [ComposeModuleInput] {
            slot.midiFXNodes.map { ComposeModuleInput(id: $0.id, kind: .midiFX, title: $0.name) }
                + (slot.instrumentNode.map { [ComposeModuleInput(id: $0.id, kind: .instrument, title: $0.name)] } ?? [])
                + slot.audioFXNodes.map { ComposeModuleInput(id: $0.id, kind: .audioFX, title: $0.name) }
        }
        func sends(_ map: [Int: Float]) -> [Int] { map.filter { $0.value > 0 }.keys.sorted() }

        let selectedKey: ComposePerformerKey = drumExpanded ? .drum : .track(rack.selected)
        var performers: [ComposePerformerInput] = []
        for slot in rack.slots {
            let visible = ComposeFlowLayoutMath.isPerformerVisible(
                hasNodes: !slot.allNodes.isEmpty, hasCustomName: slot.customName != nil,
                isSelected: selectedKey == .track(slot.index))
            guard visible else { continue }
            performers.append(ComposePerformerInput(
                key: .track(slot.index), title: slot.trackName ?? "T\(slot.index + 1)",
                output: slot.outputTarget, sendBuses: sends(slot.sends), modules: modules(slot)))
        }
        let drum = rack.drumSlot
        if ComposeFlowLayoutMath.isPerformerVisible(
            hasNodes: !drum.allNodes.isEmpty, hasCustomName: drum.customName != nil, isSelected: drumExpanded) {
            performers.append(ComposePerformerInput(
                key: .drum, title: drum.customName ?? "Drum",
                output: drum.outputTarget, sendBuses: sends(drum.sends), modules: modules(drum)))
        }
        let buses = rack.buses.map { bus in
            ComposeBusInput(
                index: bus.index, title: bus.busName, output: bus.outputTarget, sendBuses: sends(bus.sends),
                modules: bus.audioFXNodes.map { ComposeModuleInput(id: $0.id, kind: .audioFX, title: $0.name) })
        }
        let selectedBus: Int? = {
            if case .bus(let index) = rack.activeStrip { return index }
            return nil
        }()
        let elevated = Set(knobBindings.keys)
        return ComposeFlowInput(
            performers: performers, buses: buses, masterTitle: "Master",
            selectedPerformer: selectedKey, selectedBus: selectedBus,
            anchor: appState.windowPlacement.composeDestinationAnchor,
            showsAddTrack: rack.slots.contains { $0.allNodes.isEmpty && $0.customName == nil },
            knobElevatedNodeIDs: elevated)
    }

    @MainActor
    static func nodeIndex(appState: AppState) -> [UUID: PluginNode] {
        var map: [UUID: PluginNode] = [:]
        let rack = appState.rack
        for slot in rack.slots + [rack.drumSlot] { for node in slot.allNodes { map[node.id] = node } }
        for bus in rack.buses { for node in bus.audioFXNodes { map[node.id] = node } }
        for node in rack.masterStrip.audioFXNodes { map[node.id] = node }
        return map
    }

    // MARK: - カード

    private func cardOrder(_ a: ComposeCardFrame, _ b: ComposeCardFrame) -> Bool {
        zIndex(a) < zIndex(b)
    }

    /// 親（コンテナ）は子より奥、浮上モジュールは手前
    private func zIndex(_ card: ComposeCardFrame) -> Double {
        (card.parent == nil ? 0 : 1) + card.zElevation
    }

    private func slot(for key: ComposePerformerKey) -> InstrumentSlot? {
        switch key {
        case .track(let index): return appState.rack.slots.indices.contains(index) ? appState.rack.slots[index] : nil
        case .drum: return appState.rack.drumSlot
        }
    }

    @ViewBuilder
    private func cardView(
        _ card: ComposeCardFrame, input: ComposeFlowInput, nodes: [UUID: PluginNode],
        bindings: [UUID: [ComposeKnobBinding]], tabs: CUPinnableTabState<UUID>
    ) -> some View {
        let size = card.rect.size
        switch card.id {
        case .performer(let key):
            if let slot = slot(for: key) {
                PerformerContainerCardView(
                    slot: slot, key: key,
                    title: input.performers.first { $0.key == key }?.title ?? "\(key)",
                    size: size, isExpanded: card.isExpanded, isPerformanceLocked: isPerformanceLocked,
                    onSelect: { select(key) })
            }
        case .patternPill(let key):
            PatternSeedPillView(story: appState.storyController, trackIndex: key.trackIndex, size: size)
        case .module(let id):
            if let node = nodes[id] {
                FlowModuleCardView(
                    node: node, size: size, zElevation: card.zElevation,
                    knobBindings: bindings[id] ?? [],
                    isFocused: tabs.activeID == id,
                    isPinned: tabs.isPinned(id),
                    isPerformanceLocked: isPerformanceLocked,
                    onFocus: { appState.composeFocus(id) },
                    onPin: { appState.composePin(id) },
                    onTogglePin: { appState.composeTogglePin(id) },
                    onOpenWindow: { openWindow(node) },
                    onToggleBypass: { toggleBypass(node) },
                    onRemove: { remove(node) })
            }
        case .bus(let index):
            if appState.rack.buses.indices.contains(index) {
                BusNodeCardView(
                    bus: appState.rack.buses[index], size: size, isExpanded: card.isExpanded,
                    isSelected: input.selectedBus == index, isPerformanceLocked: isPerformanceLocked)
            }
        case .master:
            DestinationNodeCardView(
                master: appState.rack.masterStrip, fieldLink: appState.fieldLink, probe: probe,
                size: size, anchor: input.anchor, focusedNodeID: tabs.activeID,
                pinnedIDs: Set(tabs.pinnedIDs), isPerformanceLocked: isPerformanceLocked)
        case .addTrack:
            AddTrackCardView(size: size, isEnabled: true) {
                if let empty = appState.rack.slots.first(where: { $0.allNodes.isEmpty && $0.customName == nil }) {
                    appState.select(empty.index)
                }
            }
        }
    }

    private func select(_ key: ComposePerformerKey) {
        switch key {
        case .track(let index):
            drumExpanded = false
            appState.select(index)
        case .drum:
            drumExpanded = true
        }
    }

    // MARK: - ノード操作（所属を引いて既存の AppState 経路へ）

    private func openWindow(_ node: PluginNode) {
        let slotIndex = appState.rack.slots.first { $0.allNodes.contains { $0.id == node.id } }?.index
        appState.openEditor(for: node, slotIndex: slotIndex)
    }

    private func toggleBypass(_ node: PluginNode) {
        let rack = appState.rack
        if let slot = (rack.slots + [rack.drumSlot]).first(where: { $0.allNodes.contains { $0.id == node.id } }) {
            appState.togglePluginBypass(node, in: slot)
        } else if let bus = rack.buses.first(where: { $0.audioFXNodes.contains { $0.id == node.id } }) {
            appState.togglePluginBypass(node, in: bus)
        } else {
            appState.toggleMasterPluginBypass(node)
        }
    }

    private func remove(_ node: PluginNode) {
        guard !isPerformanceLocked else { return }
        let rack = appState.rack
        if let slot = (rack.slots + [rack.drumSlot]).first(where: { $0.allNodes.contains { $0.id == node.id } }) {
            appState.removePlugin(node, from: slot)
        } else if let bus = rack.buses.first(where: { $0.audioFXNodes.contains { $0.id == node.id } }) {
            appState.removePlugin(node, from: bus)
        } else {
            appState.removeMasterPlugin(node)
        }
    }

    // MARK: - 単一 Canvas: ケーブル・ポート・Probe 点

    private func cableCanvas(_ layout: ComposeFlowLayout) -> some View {
        let active = probe.activePoint
        let ink = theme.textTertiary
        let brand = theme.brandPrimary
        let ductTint = theme.surfaceBgSubtle
        return Canvas { context, _ in
            // ダクト（直角の区画）— 束ねたハーネスが通る溝をうっすら見せる
            for duct in layout.ducts {
                let rect = CGRect(x: duct.minX, y: 0, width: duct.maxX - duct.minX, height: layout.canvasSize.height)
                context.fill(Path(rect), with: .color(ductTint.opacity(0.45)))
            }
            for cable in layout.cables {
                let path = Path(FlowCableRouter.path(for: cable.points))
                let lit = cable.probe != nil && cable.probe == active
                let style: StrokeStyle
                let color: Color
                switch cable.kind {
                case .audio:
                    style = StrokeStyle(lineWidth: lit ? 2.6 : 1.5, lineCap: .round, lineJoin: .round)
                    color = lit ? brand : ink
                case .auxSend:
                    style = StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round, dash: [3, 2])
                    color = ink.opacity(0.8)
                case .midi:
                    // MIDI リズムドット
                    style = StrokeStyle(lineWidth: lit ? 2.4 : 2, lineCap: .round, dash: [0.1, 4])
                    color = lit ? brand : brand.opacity(0.7)
                }
                context.stroke(path, with: .color(color), style: style)
            }
            // ポート
            for (_, ports) in layout.inputPorts {
                for port in ports { dot(&context, at: port, radius: 2.5, color: ink) }
            }
            for (_, ports) in layout.outputPorts {
                for port in ports { dot(&context, at: port, radius: 2.5, color: ink) }
            }
            // Probe 点（観測できるエッジ 1 本につき 1 点。Probe 中の 1 本だけ点灯）
            for cable in layout.cables {
                guard let point = cable.probe, let anchor = cable.probeAnchor else { continue }
                let lit = point == active
                dot(&context, at: anchor, radius: lit ? 5 : 3, color: lit ? brand : ink.opacity(0.85))
            }
            if let anchor = layout.masterOutputAnchor {
                let lit = active == .masterOutput
                dot(&context, at: anchor, radius: lit ? 5 : 3.2, color: lit ? brand : ink)
            }
        }
    }

    private func dot(_ context: inout GraphicsContext, at point: CGPoint, radius: CGFloat, color: Color) {
        context.fill(
            Path(ellipseIn: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)),
            with: .color(color))
    }

    /// Canvas は要素ごとのヒットテストを持たないので、Probe 点の上に透明な的を置く
    private func probeHitTargets(_ layout: ComposeFlowLayout) -> some View {
        let targets: [(SignalProbePoint, CGPoint)] = layout.cables.compactMap { cable in
            guard let point = cable.probe, let anchor = cable.probeAnchor else { return nil }
            return (point, anchor)
        } + (layout.masterOutputAnchor.map { [(.masterOutput, $0)] } ?? [])
        return ForEach(Array(targets.enumerated()), id: \.offset) { _, target in
            Circle()
                .fill(Color.clear)
                .frame(width: 14, height: 14)
                .contentShape(Circle())
                .onTapGesture { probe.select(probe.activePoint == target.0 ? nil : target.0) }
                .help(language.text("Probe this edge", "このエッジをプローブ", "Diese Kante abhören"))
                .offset(x: target.1.x - 7, y: target.1.y - 7)
                .zIndex(50)
        }
    }

    private func probePopover(point: SignalProbePoint, layout: ComposeFlowLayout) -> some View {
        let anchor = layout.cables.first { $0.probe == point }?.probeAnchor
            ?? (point == .masterOutput ? layout.masterOutputAnchor : nil)
            ?? CGPoint(x: ComposeFlowLayoutMath.Metrics.padding, y: ComposeFlowLayoutMath.Metrics.padding)
        let size = EdgeSignalProbeCardView.size
        let x = min(max(0, anchor.x - size.width / 2), max(0, layout.canvasSize.width - size.width))
        let above = anchor.y - size.height - 10
        let y = above >= 0 ? above : anchor.y + 10
        let rack = appState.rack
        let title = point.localizedTitle(
            in: language,
            trackName: { index in
                if index == ComposeFlowLayoutMath.drumTrackIndex { return rack.drumSlot.customName ?? "Drum" }
                return rack.slots.indices.contains(index) ? (rack.slots[index].trackName ?? "T\(index + 1)") : "T\(index + 1)"
            },
            busName: { index in rack.buses.indices.contains(index) ? rack.buses[index].busName : "Bus \(index + 1)" })
        return EdgeSignalProbeCardView(probe: probe, point: point, title: title)
            .offset(x: x, y: y)
    }
}
