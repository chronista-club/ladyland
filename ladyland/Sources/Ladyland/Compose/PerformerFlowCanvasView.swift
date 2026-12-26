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

    /// Drum は鍵盤の選択（`rack.selected` = 0..<64）に乗らない — Drum 席を見ていることは
    /// `AppState.drumSeatFocused` が覚える（ドラムの演奏先の解決にも効くので Compose の外に置く）
    private var drumFocused: Bool { appState.drumSeatFocused }
    /// 空パート（所属 0）を開いたとき — 選択トラックが居ないパートを展開する上書き
    @State private var partOverride: BandPart?

    var body: some View {
        let bindings = appState.composeKnobBindings()
        let input = Self.makeInput(
            appState: appState, drumFocused: drumFocused, partOverride: partOverride, knobBindings: bindings)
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
            .animation(rhythm.animation(.interaction, reduceMotion: reduceMotion), value: input.selectedPart)
            .animation(rhythm.animation(.interaction, reduceMotion: reduceMotion), value: input.anchor)
            .animation(rhythm.animation(.interaction, reduceMotion: reduceMotion), value: input.selectedBus)
        }
        .background(Rectangle().fill(theme.surfaceBgBase))
        .onChange(of: appState.rack.selected) { _, _ in
            partOverride = nil
        }
    }

    // MARK: - 入力の組み立て（AppState → 純粋入力）

    /// 所属トラックに数える席: 稼働トラック（音源/FX 搭載・カスタム名）+ `+` で足した席（explicitPart）+ いま見ている席
    /// + ドラムの演奏先（`+ トラック` で作った空の Drums 席が、鍵盤を持ち替えても `Drums` に見え続ける）
    @MainActor
    static func memberSlots(appState: AppState, drumFocused: Bool) -> [InstrumentSlot] {
        let rack = appState.rack
        let focus = drumFocused ? ComposeFlowLayoutMath.drumTrackIndex : rack.selected
        let drumTarget = appState.activeDrumSlot
        let showsDrumTarget = drumTarget.effectivePart == .drums
            && (AppState.isActiveTrack(drumTarget) || drumTarget.explicitPart != nil)
        return (rack.slots + [rack.drumSlot]).filter { slot in
            ComposeFlowLayoutMath.isPerformerVisible(
                hasNodes: !slot.allNodes.isEmpty, hasCustomName: slot.customName != nil,
                hasExplicitPart: slot.explicitPart != nil,
                // 選択だけで見せる空席は、ユーザーが明示的に選んだときに限る（Santa R2-4）
                isSelected: (slot.index == focus && appState.hasExplicitEmptySelection)
                    || (showsDrumTarget && slot.index == drumTarget.index))
        }
    }

    @MainActor
    static func makeInput(
        appState: AppState, drumFocused: Bool, partOverride: BandPart?,
        knobBindings: [UUID: [ComposeKnobBinding]]
    ) -> ComposeFlowInput {
        let rack = appState.rack
        func modules(_ slot: InstrumentSlot) -> [ComposeModuleInput] {
            slot.midiFXNodes.map { ComposeModuleInput(id: $0.id, kind: .midiFX, title: $0.name) }
                + (slot.instrumentNode.map { [ComposeModuleInput(id: $0.id, kind: .instrument, title: $0.name)] } ?? [])
                + slot.audioFXNodes.map { ComposeModuleInput(id: $0.id, kind: .audioFX, title: $0.name) }
        }
        func sends(_ map: [Int: Float]) -> [Int] { map.filter { $0.value > 0 }.keys.sorted() }

        let focusSlot = drumFocused ? rack.drumSlot : rack.slots[rack.selected]
        let tracks = memberSlots(appState: appState, drumFocused: drumFocused).map { slot in
            ComposeTrackInput(
                index: slot.index, title: PerformerContainerCardView.trackTitle(slot), part: slot.effectivePart,
                output: slot.outputTarget, sendBuses: sends(slot.sends), modules: modules(slot))
        }
        let performers = ComposeFlowLayoutMath.bundleParts(
            tracks, focusTrack: focusSlot.index, drumFocusTrack: appState.activeDrumTrackIndex)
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
            selectedPart: partOverride ?? focusSlot.effectivePart, selectedBus: selectedBus,
            anchor: appState.windowPlacement.composeDestinationAnchor,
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

    private func slot(at index: Int) -> InstrumentSlot? {
        if index == ComposeFlowLayoutMath.drumTrackIndex { return appState.rack.drumSlot }
        return appState.rack.slots.indices.contains(index) ? appState.rack.slots[index] : nil
    }

    @ViewBuilder
    private func cardView(
        _ card: ComposeCardFrame, input: ComposeFlowInput, nodes: [UUID: PluginNode],
        bindings: [UUID: [ComposeKnobBinding]], tabs: CUPinnableTabState<ComposeFocusTabID>
    ) -> some View {
        let size = card.rect.size
        switch card.id {
        case .performer(let part):
            let members = Self.memberSlots(appState: appState, drumFocused: drumFocused)
                .filter { $0.effectivePart == part }
            PerformerContainerCardView(
                part: part, members: members,
                voices: members.filter(AppState.isActiveTrack).count,
                focusSlot: input.performers.first { $0.part == part }?.focusTrack.flatMap(slot(at:)),
                size: size, isExpanded: card.isExpanded, isPerformanceLocked: isPerformanceLocked,
                onSelectPart: { selectPart(part, members: members) },
                onSelectTrack: { selectTrack($0) },
                onAddTrack: { addTrack(in: part) })
        case .patternPill(let part):
            if let track = input.performers.first(where: { $0.part == part })?.focusTrack {
                PatternSeedPillView(story: appState.storyController, trackIndex: track, part: part, size: size)
            }
        case .module(let id):
            if let node = nodes[id] {
                FlowModuleCardView(
                    node: node, size: size, zElevation: card.zElevation,
                    knobBindings: bindings[id] ?? [],
                    trimSlot: node.kind == .instrument ? instrumentOwner(of: id) : nil,
                    isFocused: tabs.activeID == .plugin(id),
                    isPinned: tabs.isPinned(.plugin(id)),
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
                master: appState.rack.masterStrip, probe: probe,
                size: size, anchor: input.anchor, focusedNodeID: tabs.activeID?.pluginID,
                pinnedIDs: Set(tabs.pinnedIDs.compactMap(\.pluginID)), isPerformanceLocked: isPerformanceLocked)
        case .vision(let kind):
            VisionPeerCardView(fieldLink: appState.fieldLink, kind: kind, size: size)
        case .field:
            FieldSSOTCardView(fieldLink: appState.fieldLink, size: size, isPerformanceLocked: isPerformanceLocked)
        }
    }

    private func instrumentOwner(of id: UUID) -> InstrumentSlot? {
        (appState.rack.slots + [appState.rack.drumSlot]).first { $0.instrumentNode?.id == id }
    }

    /// 畳んだパートを開く: 所属トラックが居ればその先頭（選択中が居ればそれ）を演奏対象に、空なら展開だけ
    private func selectPart(_ part: BandPart, members: [InstrumentSlot]) {
        let active = members.filter(AppState.isActiveTrack)
        // 鍵盤の演奏対象がこのパートに居ればそれを保つ（勝手に先頭へ移さない）
        if let pick = active.first(where: { $0.index == appState.rack.selected }) ?? active.first {
            selectTrack(pick)
        } else {
            partOverride = part
        }
    }

    /// トラック切替ピル: 鍵盤の演奏対象と下段チェーン表示を切り替える（Drum 席 64 は Compose の中だけで覚える）
    private func selectTrack(_ slot: InstrumentSlot) {
        partOverride = nil
        if slot.index == ComposeFlowLayoutMath.drumTrackIndex {
            appState.focusDrumSlot()
        } else {
            appState.select(slot.index)
        }
    }

    private func addTrack(in part: BandPart) {
        guard !isPerformanceLocked, appState.addTrack(in: part) != nil else { return }
        partOverride = nil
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
        let vision = theme.brandSecondary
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
                case .vision:
                    // DarkNight → FIELD の Vision ハーネス（Sound と見分ける長破線）
                    style = StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round, dash: [6, 3])
                    color = vision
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
