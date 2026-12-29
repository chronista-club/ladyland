//! ミキサー画面（P3: creo-ui の視覚言語に統一）。
//!
//! GUI は制御面の一級市民（design/06 §3）: スロット一覧・選択中・音量を
//! 常時表示する。操作は十字キーだけで「持ち替えて整える」が完結する:
//!   クリック / 数字キー 1-8 = ダイレクト選択
//!   ← → = スロットの順送り / 戻し
//!   ↑ ↓ = 選択中スロットのマスター音量の増減
//!
//! 視覚は creo-ui トークンに統一（Creo エコシステム共通のアイデンティティ）:
//! - 選択中 = brand primary
//! - 選択中なのに空 = semantic warning（弾いても音が出ない事故の視覚警告）
//! - エラー = CreoToast

import AppKit
import CreoUI
import SwiftUI

struct ContentView: View {
    @Environment(\.creoTheme) private var theme
    @Environment(\.appLanguage) private var language
    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var appDelegate: AppDelegate
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 全アプリ拍同期（design/19）: いま鳴っているテンポで UI の呼吸を決める
    private var rhythm: LadylandRhythm { LadylandRhythm(bpm: appState.playbackBPM) }

    /// ↑↓ 一回あたりの音量ステップ
    private let gainStep: Float = 0.05

    private var shellState: ShinStageShellState {
        get { appState.windowPlacement.stageShell }
        nonmutating set {
            appState.windowPlacement.stageShell = newValue
            if appState.windowPlacement.workspaceTab != newValue.workspaceTab {
                appState.windowPlacement.workspaceTab = newValue.workspaceTab
            }
        }
    }

    // タイル並び替え（design/06 §8 追補）: バッジを掴むと Lane 上に
    // Layout Grid Frame が浮かび、リリースでスワップ確定
    @State private var drag: TileDragState?

    /// キーモニタの保持（⚠️ 捨てると多重登録の余地 — 監査 2026-08-09 D-2）
    @State private var keyMonitors: [Any] = []
    /// 着地アニメ中（完了時に swapTiles を確定して offset を即リセット）
    @State private var settle: (source: Int, target: Int)?
    /// 各セル枠の Lane 座標（PreferenceKey で収集。ヒットテストとガイドの基準）
    @State private var tileFrames: [Int: CGRect] = [:]

    /// ドラッグ中の左 / 右 Peek 幅（離すまで永続化しない）
    @State private var draggingLeftWidth: CGFloat?
    @State private var leftSplitterDragStartWidth: CGFloat?
    @State private var draggingWidth: CGFloat?
    @State private var splitterDragStartWidth: CGFloat?

    var body: some View {
        ZStack {
            CUEdgeShell(upEdgeSpan: .full, downEdgeSpan: .center) {
                centerStage
            } upEdge: {
                GlobalStageBarView(
                    stage: shellState.workspaceTab,
                    recorder: appState.masterRecorder,
                    stagePeekOpen: shellState.currentPosture.leftPeekOpen
                        && shellState.currentPosture.leftPeekTarget == .stage,
                    onStagePillTap: { navigateLeftRail("/\(shellState.workspaceTab.rawValue)") }
                )
            } leftEdge: {
                HStack(spacing: 0) {
                    CURail(
                        registry: leftRailRegistry,
                        pathname: shellState.leftPathname,
                        onNavigate: { navigateLeftRail($0) },
                        region: .leftEdge,
                        peekWidth: draggingLeftWidth ?? appState.windowPlacement.leftPeekWidth,
                        resizing: draggingLeftWidth != nil,
                        peekOpen: shellState.currentPosture.leftPeekOpen
                    )
                    if shellState.currentPosture.leftPeekOpen {
                        leftSplitter
                    }
                }
            } rightEdge: {
                HStack(spacing: 0) {
                    if shellState.currentPosture.rightPeekOpen {
                        splitter
                    }
                    CURail(
                        registry: rightRailRegistry,
                        pathname: shellState.rightPathname,
                        onNavigate: { route in
                            var updated = shellState
                            updated.navigateRightRail(route: route)
                            shellState = updated
                        },
                        region: .rightEdge,
                        peekWidth: draggingWidth ?? appState.windowPlacement.assignSidebarWidth,
                        resizing: draggingWidth != nil,
                        peekOpen: shellState.currentPosture.rightPeekOpen
                    )
                }
            } downEdge: {
                bottomStageDock
            }

            if let error = appState.startupError {
                VStack {
                    Spacer()
                    CreoToast(
                        title: language.text("Error", "エラー", "Fehler"),
                        description: error.resolve(in: language),
                        variant: .error
                    ) {
                        appState.startupError = nil
                    }
                    .padding(.bottom, CreoUITokens.spacingL)
                }
            }

            if appState.editorModeOn {
                EditorOverlay()
            }
        }
        .frame(minWidth: WindowPlacement.minimumSize.width, minHeight: WindowPlacement.minimumSize.height)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.surfaceBgBase)
        .onChange(of: shellState.workspaceTab) { _, next in
            if appState.metaFocus.isFocused {
                appState.closeMetaFocus()
            }
            if next.isPerformanceLocked {
                NSApp?.keyWindow?.makeFirstResponder(nil)
            }
        }
        .environment(\.ladylandRhythm, rhythm)
        .environment(\.meterTempoBPM, AudioMeterMath.meterTempo(appState.playbackBPM))
        .onAppear {
            appState.start()
            installKeyMonitor()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                if let text = NSApp?.keyWindow?.firstResponder as? NSTextView,
                   text.isEditable, text.string.isEmpty {
                    NSApp?.keyWindow?.makeFirstResponder(nil)
                }
            }
        }
    }

    /// 左 Rail（と upEdge のステージ名ピル）からの遷移。`MetaFocus` が前面なら畳んでから遷移する
    private func navigateLeftRail(_ route: String) {
        var updated = shellState
        var meta = appState.metaFocus
        updated.navigateLeftRail(route: route, dismissingMetaFocus: &meta)
        if meta != appState.metaFocus {
            appState.closeMetaFocus()
        }
        shellState = updated
    }

    // MARK: - Left & Right CURail Registries (PL-3 / PL-4)

    private var leftRailRegistry: [CURailDef] {
        var defs: [CURailDef] = WorkspaceTab.allCases.enumerated().map { idx, tab in
            CURailDef(
                id: tab.rawValue,
                systemImage: tab.icon,
                labelKey: tab.localizedTitle(in: language),
                route: "/\(tab.rawValue)",
                order: idx,
                anchor: .top,
                peek: { AnyView(leftVerbStagePeek(for: tab)) }
            )
        }
        defs.append(
            CURailDef(
                id: LeftPeekKind.catalog.rawValue,
                systemImage: LeftPeekKind.catalog.icon,
                labelKey: LeftPeekKind.catalog.localizedTitle(in: language),
                route: LeftPeekKind.catalog.route,
                order: 10,
                anchor: .bottom,
                peek: { AnyView(leftCatalogPeek) }
            )
        )
        defs.append(
            CURailDef(
                id: LeftPeekKind.drafts.rawValue,
                systemImage: LeftPeekKind.drafts.icon,
                labelKey: LeftPeekKind.drafts.localizedTitle(in: language),
                route: LeftPeekKind.drafts.route,
                order: 11,
                anchor: .bottom,
                badge: appState.rack.selectedSlot.drafts.isEmpty ? nil : "\(appState.rack.selectedSlot.drafts.count)",
                peek: { AnyView(leftDraftsPeek) }
            )
        )
        return defs
    }

    private var rightRailRegistry: [CURailDef] {
        RightRailTab.allCases.enumerated().map { idx, tab in
            CURailDef(
                id: tab.rawValue,
                systemImage: tab.icon,
                labelKey: tab.localizedTitle(in: language),
                route: tab.route,
                order: idx,
                anchor: tab.anchor,
                peek: { AnyView(rightInspectorPeek(for: tab)) }
            )
        }
    }

    // MARK: - Center Stage & Meta Layer (Compose / Play / Mix / Edit / Produce ⇄ Meta Focus: Studio + Settings)

    private var centerStage: some View {
        MetaLayerContainer(
            focus: appState.metaFocus,
            margin: appState.windowPlacement.metaFocusMargin,
            onDismiss: { appState.closeMetaFocus() }
        ) {
            stageSurfaceBody
        } metaContent: {
            switch appState.metaFocus.activeSurface {
            case .studio:
                StudioMetaView(
                    isPerformanceLocked: shellState.isDestructiveEditLocked,
                    onClose: { appState.closeMetaFocus() }
                )
            case .settings:
                SettingsMetaView(
                    selectedTab: Binding(
                        get: { appState.metaFocus.selectedSettingsTab },
                        set: { appState.metaFocus.selectedSettingsTab = $0 }
                    ),
                    isPerformanceLocked: shellState.isDestructiveEditLocked,
                    onClose: { appState.closeMetaFocus() }
                )
            case nil:
                EmptyView()
            }
        }
    }

    @ViewBuilder
    private var stageSurfaceBody: some View {
        VStack(spacing: 0) {
            if let pane = shellState.workspaceTab.paneID {
                HStack {
                    Text(shellState.workspaceTab.localizedTitle(in: language))
                        .font(LadylandFont.deskHeading)
                    Spacer()
                    panePopOutButton(pane)
                }
                .padding(.horizontal, CreoUITokens.spacingM)
                .padding(.vertical, 6)
                Divider()
            }
            workspaceContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func panePopOutButton(_ pane: PaneID) -> some View {
        Button { appState.panes.open(pane, appState: appState) } label: {
            Image(systemName: "macwindow.badge.plus")
                .foregroundStyle(theme.textSecondary)
        }
        .buttonStyle(.borderless)
        .help(language.text("Open in Separate Window", "別ウィンドウで開く", "In eigenem Fenster öffnen"))
    }

    private var splitter: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: draggingWidth == nil)) { context in
            Rectangle()
                .fill(splitterColor(at: context.date))
                .frame(width: draggingWidth != nil ? 3 : 1)
                .contentShape(Rectangle().inset(by: -4))
                .onHover { hovering in
                    if hovering { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
                }
                .gesture(splitterDrag)
        }
    }

    private func splitterColor(at date: Date) -> Color {
        guard draggingWidth != nil else { return theme.textTertiary.opacity(0.3) }
        let bpm = max(appState.playbackBPM, 1)
        let beat = date.timeIntervalSince1970 / (60.0 / bpm)
        let onBeat = beat - beat.rounded(.down) < 0.5
        return onBeat ? theme.brandPrimary : theme.brandPrimarySubtle
    }

    private var splitterDrag: some Gesture {
        DragGesture(coordinateSpace: .global)
            .onChanged { value in
                let start = splitterDragStartWidth ?? appState.windowPlacement.assignSidebarWidth
                splitterDragStartWidth = start
                let width = start - value.translation.width
                draggingWidth = min(
                    max(width, WindowPlacementController.minSidebarWidth),
                    WindowPlacementController.maxSidebarWidth)
            }
            .onEnded { _ in
                if let width = draggingWidth {
                    appState.windowPlacement.assignSidebarWidth = width
                }
                draggingWidth = nil
                splitterDragStartWidth = nil
            }
    }

    private var leftSplitter: some View {
        Rectangle()
            .fill(draggingLeftWidth != nil ? theme.brandPrimary : theme.textTertiary.opacity(0.3))
            .frame(width: draggingLeftWidth != nil ? 3 : 1)
            .contentShape(Rectangle().inset(by: -4))
            .onHover { hovering in
                if hovering { NSCursor.resizeLeftRight.set() } else { NSCursor.arrow.set() }
            }
            .gesture(leftSplitterDrag)
    }

    private var leftSplitterDrag: some Gesture {
        DragGesture(coordinateSpace: .global)
            .onChanged { value in
                let start = leftSplitterDragStartWidth ?? appState.windowPlacement.leftPeekWidth
                leftSplitterDragStartWidth = start
                let width = start + value.translation.width
                draggingLeftWidth = min(
                    max(width, WindowPlacementController.minLeftPeekWidth),
                    WindowPlacementController.maxLeftPeekWidth)
            }
            .onEnded { _ in
                if let width = draggingLeftWidth {
                    appState.windowPlacement.leftPeekWidth = width
                }
                draggingLeftWidth = nil
                leftSplitterDragStartWidth = nil
            }
    }

    // MARK: - Left & Right Peek Bodies

    private func leftVerbStagePeek(for tab: WorkspaceTab) -> some View {
        LeftVerbStagePeekView(
            stage: tab,
            isPerformanceLocked: tab.isPerformanceLocked,
            onCollapse: {
                var updated = shellState
                updated.setLeftPeekOpen(false)
                shellState = updated
            },
            onOpenTool: { navigateLeftRail($0.route) }
        )
    }

    private var leftCatalogPeek: some View {
        LeftCatalogPeekView(rack: appState.rack, isPerformanceLocked: shellState.isDestructiveEditLocked)
    }

    private var leftDraftsPeek: some View {
        LeftDraftsPeekView(
            slot: appState.rack.selectedSlot,
            isPerformanceLocked: shellState.isDestructiveEditLocked
        )
    }

    @ViewBuilder
    private func rightInspectorPeek(for tab: RightRailTab) -> some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
            HStack {
                Text(tab.localizedTitle(in: language))
                    .font(LadylandFont.deskHeading)
                Spacer()
                if appState.roto.connected && tab == .strip {
                    HStack(spacing: 3) {
                        ShortcutHint("⌥←")
                        Button { appState.roto.stepSmartPage(-1) } label: {
                            Image(systemName: "chevron.left")
                        }
                        .buttonStyle(.borderless)
                        .disabled(appState.rotoPage == 0)
                        Text("P\(appState.rotoPage + 1)")
                            .font(LadylandFont.caption)
                            .monospacedDigit()
                        Button { appState.roto.stepSmartPage(+1) } label: {
                            Image(systemName: "chevron.right")
                        }
                        .buttonStyle(.borderless)
                        .disabled(appState.rotoPage >= RotoPageLayout.smartPageCount - 1)
                        ShortcutHint("⌥→")
                    }
                }
                if let pane = tab.paneID {
                    panePopOutButton(pane)
                }
            }

            switch tab {
            case .strip:
                inspectorTargetSwitcher
                ScrollView(.vertical) {
                    Group {
                        if appState.isMasterStripFocused {
                            MasterEditPanel(
                                rack: appState.rack,
                                master: appState.rack.masterStrip,
                                recorder: appState.masterRecorder,
                                isPerformanceLocked: shellState.isDestructiveEditLocked
                            )
                        } else if case .bus(let busIdx) = appState.rack.activeStrip,
                                  appState.rack.buses.indices.contains(busIdx) {
                            let bus = appState.rack.buses[busIdx]
                            BusEditPanel(
                                bus: bus,
                                cellColor: { appState.instSeatColor($0) },
                                explicitCellColor: { appState.rotoSeatCellColors()[$0] },
                                setCellColor: { appState.setCellColor($0, to: $1) },
                                onMappingsChanged: { appState.knobMappingsChanged() },
                                isPerformanceLocked: shellState.isDestructiveEditLocked
                            )
                            .id("bus-\(busIdx)")
                        } else {
                            TrackEditPanel(
                                slot: appState.rack.selectedSlot,
                                onColorChanged: { appState.setTrackColor(appState.rack.selectedSlot, to: $0) },
                                onNameChanged: { appState.setTrackName(appState.rack.selectedSlot, to: $0) },
                                onMuteToggled: { appState.toggleMute(appState.rack.selectedSlot) },
                                onGainChanged: { appState.setGain(appState.rack.selectedSlot, to: $0) },
                                cellColor: { appState.instSeatColor($0) },
                                explicitCellColor: { appState.rotoSeatCellColors()[$0] },
                                setCellColor: { appState.setCellColor($0, to: $1) },
                                onMappingsChanged: { appState.knobMappingsChanged() },
                                hasPageDefault: appState.selectedPluginHasPageDefault,
                                onSavePageDefault: { appState.savePluginPageDefault() },
                                onLoadPageDefault: { appState.loadPluginPageDefault() },
                                onExportDefaults: { appState.exportPluginPageDefaults() },
                                onImportDefaults: { appState.importPluginPageDefaults() },
                                isPerformanceLocked: shellState.isDestructiveEditLocked
                            )
                            .id("track-\(appState.rack.selected)")
                        }
                    }
                    .padding(.trailing, 2)
                }
            case .roto:
                embeddedPane(.roto)
            case .keystage:
                embeddedPane(.keystage)
            case .lpd8:
                embeddedPane(.lpd8)
            case .log:
                DebugLogView(log: appState.debugLog, compact: true)
                    .disabled(!shellState.allowsTextFieldEditing)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(CreoUITokens.spacingM)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// R-Peek インスペクタ上部で対象（選択中 Track ⇄ Bus 1–8 ⇄ Master）を切り替えるバー
    private var inspectorTargetSwitcher: some View {
        let isMaster = appState.isMasterStripFocused
        let activeBusIdx: Int? = {
            guard !isMaster, case .bus(let idx) = appState.rack.activeStrip else { return nil }
            return idx
        }()
        let isTrack = !isMaster && activeBusIdx == nil

        return HStack(spacing: 3) {
            Button {
                appState.select(appState.rack.selected)
            } label: {
                Text("Track (T\(appState.rack.selected + 1))")
                    .font(LadylandFont.chipBold)
                    .lineLimit(1)
                    .foregroundColor(isTrack ? theme.brandPrimary : theme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                            .fill(isTrack ? theme.brandPrimarySubtle : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
            }
            .buttonStyle(.plain)

            HStack(spacing: 3) {
                Text(activeBusIdx.map { "Bus \($0 + 1)" } ?? "Bus 1–8")
                    .font(LadylandFont.chipBold)
                    .lineLimit(1)
                PopUpMenuIndicator()
            }
            .foregroundColor(activeBusIdx != nil ? theme.brandPrimary : theme.textSecondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .fill(activeBusIdx != nil ? theme.brandPrimarySubtle : Color.clear)
            )
            .popUpMenu(help: language.text("Inspect Bus Channel", "Bus チャンネルを表示", "Bus-Kanal inspizieren")) {
                appState.rack.buses.map { bus in
                    .action(
                        "B\(bus.index + 1): \(bus.busName) (\(bus.audioFXNodes.count) FX)",
                        checked: activeBusIdx == bus.index
                    ) {
                        appState.selectBus(bus.index)
                    }
                }
            }

            Button {
                appState.selectMasterStrip()
            } label: {
                Text("Master")
                    .font(LadylandFont.chipBold)
                    .lineLimit(1)
                    .foregroundColor(isMaster ? theme.brandSecondary : theme.textSecondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                            .fill(isMaster ? theme.brandSecondarySubtle : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
            }
            .buttonStyle(.plain)
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .fill(theme.surfaceBgBase)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .strokeBorder(theme.surfaceBorder, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func embeddedPane(_ pane: PaneID) -> some View {
        if appState.panes.isOpen(pane) {
            DetachedPaneStub(pane: pane)
        } else {
            SurfaceContent(pane: pane)
        }
    }

    @ViewBuilder
    private var workspaceContent: some View {
        switch shellState.workspaceTab {
        case .compose:
            // 演者コンテナ Node Flow × 下段 FocusGroup（design/20）。Play / Produce は従来のまま
            ComposeStageView(isPerformanceLocked: shellState.isDestructiveEditLocked)
        case .play:
            playStageContent
        case .produce:
            ProduceStageView {
                playStageContent
            }
        case .edit:
            embeddedPane(.story)
        case .mix:
            embeddedPane(.xtouch)
        }
    }

    @ViewBuilder
    private var playStageContent: some View {
        let locked = shellState.isDestructiveEditLocked
        VStack(spacing: CreoUITokens.spacingXs) {
            PlayStripHeaderBar(rack: appState.rack, stage: shellState.workspaceTab)

            if appState.isMasterStripFocused {
                MasterChainBarView(
                    master: appState.rack.masterStrip,
                    isPerformanceLocked: locked
                )
                let isReceded = appState.metaFocus.isFocused || appState.isFocusPaneReceded
                let activeNode = appState.rack.masterStrip.focusedNode
                FocusPaneNodeView(
                    activeNode: activeNode,
                    fallbackTitle: "Master",
                    hosted: appState.focusPaneView,
                    editorOnScreen: activeNode.map { appState.editors.isOpenOnScreen($0.id) } ?? false,
                    thumbnail: appState.thumbnails.image(for: activeNode),
                    recededForMetaFocus: isReceded,
                    recededSnapshot: appState.recededSnapshotImage(for: activeNode),
                    onOpenWindow: {
                        if let activeNode { appState.openEditor(for: activeNode, slotIndex: nil) }
                    }
                )
            } else if case .bus(let idx) = appState.rack.activeStrip,
                      appState.rack.buses.indices.contains(idx) {
                let isReceded = appState.metaFocus.isFocused || appState.isFocusPaneReceded
                let bus = appState.rack.buses[idx]
                BusChainBarView(bus: bus, isPerformanceLocked: locked)
                let activeNode = bus.focusedNode
                FocusPaneNodeView(
                    activeNode: activeNode,
                    fallbackTitle: bus.busName,
                    hosted: appState.focusPaneView,
                    editorOnScreen: activeNode.map { appState.editors.isOpenOnScreen($0.id) } ?? false,
                    thumbnail: appState.thumbnails.image(for: activeNode),
                    recededForMetaFocus: isReceded,
                    recededSnapshot: appState.recededSnapshotImage(for: activeNode),
                    onOpenWindow: {
                        if let activeNode { appState.openEditor(for: activeNode, slotIndex: nil) }
                    }
                )
            } else {
                let isReceded = appState.metaFocus.isFocused || appState.isFocusPaneReceded
                let slot = appState.rack.selectedSlot
                PluginChainBarView(
                    slot: slot,
                    isPerformanceLocked: locked
                )
                FocusPaneView(
                    slot: slot,
                    hosted: appState.focusPaneView,
                    editorOnScreen: appState.editors.isOpenOnScreen(for: slot),
                    thumbnail: appState.thumbnails.image(for: slot),
                    recededForMetaFocus: isReceded,
                    recededSnapshot: appState.recededSnapshotImage(for: slot.focusedNode),
                    onOpenWindow: { appState.openEditor(for: slot) }
                )
            }
        }
        .padding(.horizontal, CreoUITokens.spacingM)
        .padding(.vertical, CreoUITokens.spacingXs)
    }

    // MARK: - downEdge (Tiles Deck / Mini Mixer / Collapsed)

    private var bottomStageDock: some View {
        BottomStageDockView(
            mode: shellState.currentPosture.downEdgeMode,
            stage: shellState.workspaceTab,
            isPerformanceLocked: shellState.isDestructiveEditLocked,
            xtouch: appState.xtouch,
            recorder: appState.masterRecorder,
            onSelectMode: { nextMode in
                var updated = shellState
                updated.setDownEdgeMode(nextMode)
                shellState = updated
            }
        ) {
            trackLane
        }
    }

    // MARK: - トラックレーン（横一列。mako 裁定 2026-08-02）

    /// **focus の Track が常にここにある**という制約。レーン自身が横に滑り、
    /// focus タイルはこの位置から動かない — 目線を固定できるのがライブで効く。
    /// 端では滑りを止める（左右に空白を作らない）
    private static let focusPin: CGFloat = 0.5  // レーン可視幅に対する比率（中央）

    private var trackLane: some View {
        GeometryReader { geometry in
            let step = SlotView.width + CreoUITokens.spacingS
            let visible = geometry.size.width
            let total = step * CGFloat(InstrumentRack.trackCount) - CreoUITokens.spacingS
            // focus タイルの左端が pin に来るような並びの offset
            let wanted =
                visible * Self.focusPin - SlotView.width / 2
                - CGFloat(appState.rack.selected) * step
            // 端で止める（総幅が可視幅に収まるなら滑らせない）
            let offset = total <= visible ? 0 : min(0, max(visible - total, wanted))

            HStack(spacing: CreoUITokens.spacingS) {
                ForEach(appState.rack.slots) { slot in
                    // セル（動かない枠）とタイル（浮遊する中身）を分離 —
                    // ガイドとヒットテストの基準はセル、offset はタイルだけ
                    ZStack {
                        tileCellGuide(for: slot.index)
                        SlotView(
                            slot: slot,
                            isSelected: slot.index == appState.rack.selected,
                            catalog: appState.rack.catalog,
                            thumbnail: appState.thumbnails.image(for: slot),
                            onSelect: { appState.select(slot.index) },
                            onLoad: { appState.load($0, into: slot) },
                            onActivateDraft: { appState.activateDraft($0, on: slot) },
                            onOpenEditor: { appState.openEditor(for: slot) },
                            onOpenAssign: {
                                appState.select(slot.index)
                                var updated = shellState
                                updated.navigateRightRail(route: "/strip")
                                updated.setRightPeekOpen(true)
                                shellState = updated
                            },
                            onToggleMute: { appState.toggleMute(slot) },
                            onDragChanged: { value in
                                guard !shellState.isDestructiveEditLocked else { return }
                                dragChanged(slot.index, value)
                            },
                            onDragEnded: { value in
                                guard !shellState.isDestructiveEditLocked else { return }
                                dragEnded(value)
                            },
                            compact: true,
                            isPerformanceLocked: shellState.isDestructiveEditLocked,
                            shortcutKey: ShortcutHintModel.activeBankDigitKey(
                                slotIndex: slot.index,
                                bankStart: appState.rack.bankStart
                            )
                        )
                        .scaleEffect(drag?.sourceIndex == slot.index ? 1.04 : 1)
                        .shadow(
                            color: .black.opacity(drag?.sourceIndex == slot.index ? 0.3 : 0),
                            radius: 8, y: 4)
                        .animation(
                            rhythm.animation(.micro, reduceMotion: reduceMotion),
                            value: drag?.sourceIndex == slot.index)
                        .offset(tileOffset(for: slot.index))
                    }
                    // シンセ入力の固定先バッジ（spec/09 Jack。鍵1 = Keystage、
                    // 鍵2 = NCXse / MiniLab。両方同じ席なら並ぶ）
                    .overlay(alignment: .topTrailing) {
                        HStack(spacing: 2) {
                            if appState.synthInput1Slot == slot.index {
                                CreoBadge(language.text("Keys 1", "鍵1", "Keys 1"), variant: .brand, size: .s, shape: .square)
                                    .help(language.text(
                                        "Keyboard 1 (Keystage) plays this Track. Right-click to unpin.",
                                        "鍵盤 1（Keystage）はこの席を弾く（右クリックで解除）",
                                        "Tastatur 1 (Keystage) spielt diesen Track. Rechtsklick hebt die Bindung auf."
                                    ))
                            }
                            if appState.miniLabSlot == slot.index {
                                CreoBadge("MiniLab", variant: .brand, size: .s, shape: .square)
                            }
                            if appState.secondKeyboardSlot == slot.index {
                                CreoBadge(language.text("Keys 2", "鍵2", "Keys 2"), variant: .brand, size: .s, shape: .square)
                                    .help(language.text(
                                        "Numa plays this Track. Right-click to unpin.",
                                        "Numaはこの席を弾く（右クリックで解除）",
                                        "Numa spielt diesen Track. Rechtsklick hebt die Bindung auf."
                                    ))
                            }
                        }
                        .padding(4)
                    }
                    .contextMenu {
                        // シンセ入力の固定（spec/09 Jack — 「Keystage は A Track、
                        // MiniLab は B Track」。nil = 選択に追従）
                        if appState.synthInput1Slot == slot.index {
                            Button(language.text(
                                "Unpin Keyboard 1 (Keystage) and Follow Selection",
                                "鍵盤 1（Keystage）の固定を解除（選択に追従）",
                                "Tastatur 1 (Keystage) lösen und Auswahl folgen"
                            )) {
                                appState.synthInput1Slot = nil
                            }
                        } else {
                            Button(language.text(
                                "Pin Keyboard 1 (Keystage) to This Track",
                                "鍵盤 1（Keystage）をこの席に固定",
                                "Tastatur 1 (Keystage) an diesen Track binden"
                            )) {
                                appState.synthInput1Slot = slot.index
                            }
                        }
                        if appState.secondKeyboardSlot == slot.index {
                            Button(language.text("Unpin Numa and Follow Selection", "Numaの固定を解除（選択に追従）", "Numa lösen und Auswahl folgen")) {
                                appState.secondKeyboardSlot = nil
                            }
                        } else {
                            Button(language.text("Pin Numa to This Track", "Numaをこの席に固定", "Numa an diesen Track binden")) {
                                appState.secondKeyboardSlot = slot.index
                            }
                        }
                        if appState.miniLabSlot == slot.index {
                            Button(language.text(
                                "Unpin MiniLab and Follow Selection",
                                "MiniLab の固定を解除（選択に追従）",
                                "MiniLab lösen und Auswahl folgen"
                            )) { appState.miniLabSlot = nil }
                        } else {
                            Button(language.text(
                                "Pin MiniLab to This Track",
                                "MiniLab をこの席に固定",
                                "MiniLab an diesen Track binden"
                            )) { appState.miniLabSlot = slot.index }
                        }
                        // 席を空にする（今の姿は draft として棚に残る —
                        // タイルメニューから着せ直せる）
                        if slot.audioUnit != nil && !shellState.isDestructiveEditLocked {
                            Divider()
                            Button(language.text("Remove Instrument", "音源を外す（空にする）", "Instrument entfernen"), role: .destructive) {
                                appState.unload(slot)
                            }
                        }
                    }
                    .background(TileFrameReader(index: slot.index))
                    .zIndex(tileZIndex(for: slot.index))
                }
            }
            .offset(x: offset)
            .animation(rhythm.animation(.interaction, reduceMotion: reduceMotion), value: appState.rack.selected)
            .frame(width: visible, alignment: .leading)
            .clipped()
        }
        .frame(height: SlotView.compactHeight)
        .coordinateSpace(name: "lane")
        .onPreferenceChange(TileFramesKey.self) { tileFrames = $0 }
    }

    // MARK: - タイル並び替え（design/06 §8 追補）

    /// ホバー中の着地先セル（ドラッグ中のみ）
    private var hoveredTarget: Int? {
        guard let drag else { return nil }
        return TileDragMath.target(frames: tileFrames, point: drag.location)
    }

    /// Layout Grid Frame — ドラッグ中だけ浮かぶセルの枠ガイド。
    /// ホバー先 = brand primary の実線 + subtle 塗り（着地予告）、
    /// 掴んだ元 = 減光した破線、他のセル = 破線
    @ViewBuilder
    private func tileCellGuide(for index: Int) -> some View {
        if let drag {
            let isTarget = index == hoveredTarget && index != drag.sourceIndex
            RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                .fill(isTarget ? theme.brandPrimarySubtle : Color.clear)
                .overlay(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                        .strokeBorder(
                            isTarget
                                ? theme.brandPrimary
                                : theme.surfaceBorderSubtle.opacity(
                                    index == drag.sourceIndex ? 0.5 : 1),
                            style: StrokeStyle(
                                lineWidth: isTarget ? 2 : 1, dash: isTarget ? [] : [4])
                        )
                )
        }
    }

    /// タイルの浮遊 offset: ドラッグ中はポインタ追従、着地アニメ中は
    /// 双方が相手セルへ滑る
    private func tileOffset(for index: Int) -> CGSize {
        if let drag, drag.sourceIndex == index {
            return drag.translation
        }
        if let settle,
           let sourceFrame = tileFrames[settle.source],
           let targetFrame = tileFrames[settle.target] {
            if settle.source == index {
                return TileDragMath.settleOffset(source: sourceFrame, target: targetFrame)
            }
            if settle.target == index {
                return TileDragMath.settleOffset(source: targetFrame, target: sourceFrame)
            }
        }
        return .zero
    }

    /// ドラッグ中 / 着地中のタイルは隣のタイルの上に浮かせる
    private func tileZIndex(for index: Int) -> Double {
        (drag?.sourceIndex == index || settle?.source == index) ? 10 : 0
    }

    private func dragChanged(_ index: Int, _ value: DragGesture.Value) {
        guard settle == nil else { return }  // 着地アニメ中は新規ドラッグを受けない
        drag = TileDragState(
            sourceIndex: index, translation: value.translation, location: value.location)
    }

    private func dragEnded(_ value: DragGesture.Value) {
        guard let drag else { return }
        let source = drag.sourceIndex
        let target = TileDragMath.target(frames: tileFrames, point: value.location)
        if let target, target != source {
            // 着地: 双方のタイルを相手のセルへ滑らせ、完了と同時に中身を交換して
            // offset を 0 へ即時リセット — 画面上は同じ絵なので繋ぎ目が見えない
            withAnimation(
                rhythm.animation(.interaction, reduceMotion: reduceMotion),
                completionCriteria: .logicallyComplete
            ) {
                settle = (source: source, target: target)
                self.drag = nil
            } completion: {
                appState.swapTiles(source, target)
                settle = nil
            }
        } else {
            // 枠外 or 元のセルでリリース: 元位置へ戻すだけ（スワップなし）
            withAnimation(rhythm.animation(.interaction, entering: false, reduceMotion: reduceMotion)) {
                self.drag = nil
            }
        }
    }

    /// ウィンドウ全体のキーモニタを登録する。
    ///
    /// フォーカス（firstResponder）に依存しない — ライブ運用では
    /// メニュー操作やクリックの後でも数字/方向キーが常に効く必要がある。
    /// 旧実装（背面 NSView の firstResponder 方式）は Menu 操作で
    /// フォーカスを失いキーが死ぬ問題があった。
    private func installKeyMonitor() {
        // ⚠️ **多重登録ガード**（監査 2026-08-09 D-2）— 戻り値を保持せず捨てて
        // いたので、View が作り直されると監視が重なる余地があった。演奏モード
        // のような状態持ちの処理を足すと二重発音になるので、ここで塞ぐ
        guard keyMonitors.isEmpty else { return }
        if let down = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { event in
            handleKey(event) ? nil : event
        }) { keyMonitors.append(down) }
        // keyUp は演奏モードの Note Off 専用（他の役割は keyDown で完結）
        if let up = NSEvent.addLocalMonitorForEvents(matching: .keyUp, handler: { event in
            appState.playKeyUp(event.keyCode) ? nil : event
        }) { keyMonitors.append(up) }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        // ⌥ のページ送りキーだけは**どのウィンドウが key でも通す**
        // （mako 2026-08-08「機材繋いでないと効かない」— 実際は機材ではなく、
        // Debug/設定ウィンドウが key の間このガードが全キーを返していた）。
        // テキスト編集中はすぐ下の NSTextView ガードが守るので奪い過ぎない
        let isPageStepKey =
            event.modifierFlags.contains(.option)
            && [123, 124, 43, 47].contains(Int(event.keyCode))
        // Debug/Pane ウィンドウやモーダルダイアログ・シートが key の間は飲まない —
        // TextField 等の通常入力や Esc でのダイアログキャンセル (.cancelAction) を壊さないため
        if appState.debugWindow.isKeyWindow
            || appState.panes.isAnyKeyWindow
            || NSApp?.keyWindow?.sheetParent != nil
            || NSApp?.modalWindow != nil,
            !isPageStepKey { return false }
        // Meta Focus (Settings 等の手前レイヤ) 展開中は:
        // - テキスト入力中 (LPD8 プリセット名等) はそのまま通す
        // - Esc で Meta Focus を閉じて奥の直前 Stage へ即復帰する
        // - 1-8 / 矢印 / Tab / ⌘⏎ 等の裏ステージ単キー操作は誤爆させない
        if appState.metaFocus.isFocused {
            if let text = NSApp?.keyWindow?.firstResponder as? NSTextView, text.isEditable {
                if !shellState.allowsTextFieldEditing {
                    NSApp?.keyWindow?.makeFirstResponder(nil)
                } else if event.keyCode == 53, !text.hasMarkedText() {
                    NSApp?.keyWindow?.makeFirstResponder(nil)
                    appState.closeMetaFocus()
                    return true
                } else {
                    return false
                }
            }
            if event.keyCode == 53 {
                appState.closeMetaFocus()
                return true
            }
            if !isPageStepKey {
                return false
            }
        }
        // **テキスト入力中は一切奪わない**（2026-08-04）。
        // 別ウィンドウは上で除いていたが、メインウィンドウ内の
        // 別名の編集・ログのフィルタは素通しで、数字キーがスロット選択に、
        // ⌥←→ が ROTO のページ送りに食われていた
        // ⚠️ **編集できるものだけ**除外する（2026-08-04 の修正が広すぎた）。
        // `.textSelection(.enabled)` を付けた Text も NSTextView になるので、
        // ログの行を一度クリックしただけで ⌥←→ が死んでいた
        if let text = NSApp?.keyWindow?.firstResponder as? NSTextView, text.isEditable {
            if shellState.allowsTextFieldEditing {
                return false
            }
            // Perform レンズ中はメイン画面内 TextField にフォーカスを奪わせず、Esc Panic 等のライブキーを確実に通す
            NSApp?.keyWindow?.makeFirstResponder(nil)
        }
        // Esc = パニック（全消音）。**ライブの最後の砦** — 音が残ったら
        // 何をおいてもまず止められる手段が要る。修飾キー無しで即座に効かせる
        // ⚠️ エディタモード中だけは先にエディタモードを閉じる（上段の Esc 刻印と
        // 閉じるボタンの対）。パニックは次の Esc で届く
        if event.keyCode == 53 {
            if appState.closeEditorModeOnEscape() { return true }
            appState.panic()
            return true
        }
        // Tab = PC キーボード演奏モード切替（mako 依頼 2026-08-09 — 機材ゼロで
        // 起動して音を出す。cortex の Tab と同じ）。⚠️ 修飾付きは OS のもの。
        // フォーカス移動は失うが、ContentView に FocusState は 1 つも無い
        if event.keyCode == 48,
            event.modifierFlags.intersection([.command, .option, .control]).isEmpty
        {
            if !event.isARepeat { appState.togglePlayMode() }
            return true
        }
        // 演奏モード中の音符キー（A 行 = 白鍵 / W 行 = 黒鍵 / Z・X = オクターブ）。
        // ⚠️ **リピートは捨てる** — 押しっぱなしが数十発の Note On になる
        // （cortex が `key_event.repeat` で潰していた罠）。音符キーのリピートは
        // 「飲んで何もしない」— 他の役割へも回さない。
        // ⚠️ 数字 1-8（トラック選択）・矢印・Esc はこの下で今までどおり生きる
        if appState.playModeOn,
            event.modifierFlags.intersection([.command, .option, .control]).isEmpty
        {
            if event.isARepeat {
                if KeyPlay.semitoneOffsets[event.keyCode] != nil
                    || event.keyCode == KeyPlay.octaveDownKey
                    || event.keyCode == KeyPlay.octaveUpKey
                {
                    return true
                }
            } else if appState.playKeyDown(event.keyCode) {
                return true
            }
        }
        // Produce ステージの Space キー = ステム同時再生 / 一時停止トグル（TopEdge 統合トランスポート）
        if event.keyCode == 49,
            event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
            shellState.workspaceTab == .produce,
            !appState.editorModeOn,
            appState.rack.hasLoadedStems
        {
            if !event.isARepeat {
                _ = appState.handleProduceSpaceKey(stage: shellState.workspaceTab)
            }
            return true
        }
        // Cmd+矢印 = 選択カーソルの 2D 移動（←→ = ±1、↑↓ = 行ジャンプ ±8。
        // 全体ラップ。mako 裁定 2026-08-01「1 画面内で完結」）
        if event.modifierFlags.contains(.command) {
            switch event.keyCode {
            case 123: appState.selectOffset(-1); return true
            case 124: appState.selectOffset(+1); return true
            case 126: appState.selectOffset(-InstrumentRack.visibleCount); return true
            case 125: appState.selectOffset(+InstrumentRack.visibleCount); return true
            case 36:  // Cmd+Return = アクティブ draft を空きトラックへ昇格（Perform ロック中は抑止）
                guard !shellState.isDestructiveEditLocked else { return true }
                appState.promoteDraft()
                return true
            default: break
            }
        }
        // ⌥← / ⌥→ と ⌥, / ⌥. = ROTO の SMART ページを繰る（mako 2026-08-04、
        // < > キーは mako 2026-08-08「opt+</> で Page 切り替えを動かそう」—
        // 画面の ‹ › ボタンと同じ刻印で覚えられる）。
        // **ROTO のボタンからは繰れない** — ← → / SEL / MODE は MIDI を
        // 一切送っていないことがログで確定した（ch16 は 1 通も来ない）。
        // 繰れるのはここと画面のボタンだけ
        if event.modifierFlags.contains(.option) {
            switch event.keyCode {
            case 123, 43: appState.roto.stepSmartPage(-1); return true  // ← / ,(<)
            case 124, 47: appState.roto.stepSmartPage(+1); return true  // → / .(>)
            default: break
            }
        }
        // 数字キー 1-8 = アクティブバンク（選択のいる行）の列を選択 — LED と同じ対応
        if let chars = event.charactersIgnoringModifiers,
           let digit = Int(chars), (1...InstrumentRack.visibleCount).contains(digit) {
            appState.select(appState.rack.bankStart + digit - 1)
            return true
        }
        switch event.keyCode {
        case 123: // ← 戻し
            appState.selectPrevious()
            return true
        case 124: // → 順送り
            appState.selectNext()
            return true
        case 126: // ↑ 選択中スロットの音量アップ
            appState.adjustSelectedGain(+gainStep)
            return true
        case 125: // ↓ 選択中スロットの音量ダウン
            appState.adjustSelectedGain(-gainStep)
            return true
        default:
            return false
        }
    }
}

/// セル枠の Lane 座標を PreferenceKey へ流す。offset の影響を受けない
/// ZStack セル側に付ける — ガイドとヒットテストの基準は動かないセル
private struct TileFrameReader: View {
    let index: Int

    var body: some View {
        GeometryReader { geo in
            Color.clear.preference(
                key: TileFramesKey.self,
                value: [index: geo.frame(in: .named("lane"))]
            )
        }
    }
}

private struct TileFramesKey: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// 楽器スロットのタイル
///
/// 状態と色の対応（creo-ui セマンティック）:
/// - 選択中 + ロード済み = brand primary（いま鳴る楽器）
/// - 選択中 + 空 = **semantic warning**（弾いても音が出ない — ライブ事故の視覚警告)
/// - 非選択 = surface
struct SlotView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @ObservedObject var slot: InstrumentSlot
    let isSelected: Bool
    let catalog: [InstrumentComponent]
    let thumbnail: NSImage?
    let onSelect: () -> Void
    let onLoad: (InstrumentComponent) -> Void
    let onActivateDraft: (Draft) -> Void
    let onOpenEditor: () -> Void
    let onOpenAssign: () -> Void
    let onToggleMute: () -> Void
    let onDragChanged: (DragGesture.Value) -> Void
    let onDragEnded: (DragGesture.Value) -> Void

    /// focus pane レイアウト用の圧縮表示 — 全 24 トラック表示を守ったまま
    /// 画面中央にプラグイン view の場所を空ける（mako 裁定 2026-08-01）。
    /// 圧縮時はエディタ/割当ボタンを畳む（エディタは focus pane、割当は
    /// R Area から届く — タイル上の複製を削る）
    var compact = false
    var isPerformanceLocked = false
    var shortcutKey: String? = nil

    /// billboard（規則的に並ぶタイルの面 — mako 命名 2026-08-01）の 1 枚。
    /// 幅はフルスクリーン 13" に 8 列 + ドラム列 + R Area が収まる上限から逆算
    /// （48 padding + 11 アクセント + 8W + 56 + 18 + W + 357 ≤ 1470 → W ≤ 108）
    static let width: CGFloat = 104
    static let compactHeight: CGFloat = 104
    /// 顔（サムネ）— 右にメーターを並べた残り幅（104 - 12 padding - 間隔 8 - フェーダー 8 - L/R メーター 7.5）
    static let thumbSize = CGSize(width: 68, height: 42)

    private var isEmptySelected: Bool { isSelected && slot.audioUnit == nil }

    private var fillColor: Color {
        if isEmptySelected { return theme.semanticWarningSubtle }
        if isSelected { return theme.brandPrimarySubtle }
        return theme.surfaceSurface
    }

    private var borderColor: Color {
        if isEmptySelected { return theme.semanticWarning }
        if isSelected { return theme.brandPrimary }
        return theme.surfaceBorderSubtle
    }

    var body: some View {
        VStack(spacing: 4) {
            // ヘッダ = ドラッグハンドル + 番号 + 音量値。
            // 番号バッジだけが掴める（クリック選択・サムネタップ・メニューとの
            // 誤発を構造で防ぐ。design/06 §8 追補）。単クリックは
            // minimumDistance 未満なのでタイルの選択タップに抜ける
            HStack(spacing: 3) {
                HStack(spacing: 3) {
                    Image(systemName: "line.3.horizontal")
                        .font(LadylandFont.caption)
                        .foregroundColor(theme.textTertiary)
                    Text("\(slot.index + 1)")
                        .font(LadylandFont.badgeNumber)
                        .foregroundColor(
                            isSelected ? theme.textPrimary : theme.textSecondary)
                }
                .contentShape(Rectangle())
                .onHover { hovering in
                    guard !isPerformanceLocked else { return }
                    if hovering { NSCursor.openHand.push() } else { NSCursor.pop() }
                }
                .gesture(
                    DragGesture(minimumDistance: 2, coordinateSpace: .named("lane"))
                        .onChanged(onDragChanged)
                        .onEnded(onDragEnded)
                )

                if let shortcutKey {
                    ShortcutHint(shortcutKey, leadingSystemImage: "keyboard")
                }

                Spacer(minLength: 0)

                // 音量値はヘッダ右へ（旧: バー直下）— カードの縦を詰める。
                // クリックでミュート（主は ROTO MIXER 冊のボタン — こちらで
                // 切って実機トグルとズレても、ボタン 1 押しで再び一致する）
                if slot.audioUnit != nil {
                    Button(action: onToggleMute) {
                        if slot.mute {
                            Image(systemName: "speaker.slash.fill")
                                .font(LadylandFont.caption)
                                .foregroundColor(theme.semanticError)
                        } else {
                            Text(String(format: "%.0f", slot.gain * 100))
                                .font(LadylandFont.captionNumber)
                                .foregroundColor(theme.textTertiary)
                        }
                    }
                    .buttonStyle(.plain)
                    .help(slot.mute ? language.text("Unmute", "ミュート解除", "Mute aufheben") : language.text("Mute", "ミュート", "Mute"))
                }
            }

            if isPerformanceLocked {
                Text(slot.trackName ?? language.text("(empty)", "（空き）", "(leer)"))
                    .font(LadylandFont.body)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundColor(slot.trackName == nil ? theme.textTertiary : theme.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                CatalogMenu(
                    current: slot.displayName, drafts: slot.drafts, catalog: catalog,
                    onLoad: onLoad, onActivateDraft: onActivateDraft)
            }

            // 顔（サムネ）とメーターを横に並べる（mako 裁定 2026-08-01
            // 「メータをアイコンの右に持ってこよう」— 縦長のカードを詰める）
            HStack(spacing: 4) {
                PluginThumb(
                    image: thumbnail, level: slot.level, isLoaded: slot.audioUnit != nil,
                    seed: Double(slot.index) * 1.7, onOpen: onOpenEditor,
                    size: Self.thumbSize)

                if isEmptySelected {
                    // 音が出ない状態の明示（P1 実機で踏んだ事故の再発防止）
                    Label(language.text("Silent", "無音", "Stumm"), systemImage: "exclamationmark.triangle.fill")
                        .font(LadylandFont.caption)
                        .foregroundColor(theme.semanticWarningText)
                        .labelStyle(.titleAndIcon)
                        .frame(maxWidth: .infinity)
                } else {
                    GainBar(
                        gain: slot.gain, isSelected: isSelected,
                        height: Self.thumbSize.height)
                    LevelBar(
                        levelLeft: slot.levelLeft, levelRight: slot.levelRight, isStereo: slot.isStereo,
                        height: Self.thumbSize.height)
                }
            }

            if !compact, slot.audioUnit != nil {
                HStack(spacing: CreoUITokens.spacingS) {
                    // 音色を作る場所 = プラグイン自身の画面（design/06 §2）
                    Button(action: onOpenEditor) {
                        Image(systemName: "slider.horizontal.3")
                            .font(LadylandFont.caption)
                            .foregroundColor(theme.textSecondary)
                    }
                    .buttonStyle(.borderless)
                    .help(language.text("Open Plug-in Window", "プラグイン画面を開く", "Plug-in-Fenster öffnen"))

                    // ⚠️ **サンプラーだけは空のままだと絶対に鳴らない**
                    // （mako 2026-08-06「音を割り当てる動線がないね」）。
                    // 他のプラグインは画面を開かなくても音が出るので
                    // `slider.horizontal.3` で足りるが、これは**割り当てに
                    // 辿り着けないと無音のまま**なので、専用の口を出す
                    if slot.displayName == LadySampler.displayName {
                        Button(action: onOpenEditor) {
                            Image(systemName: "waveform.badge.plus")
                                .font(LadylandFont.caption)
                                .foregroundColor(theme.brandPrimary)
                        }
                        .buttonStyle(.borderless)
                        .help(language.text("Assign Sounds to the 8 Pads", "8 パッドに音を割り当てる", "Sounds den 8 Pads zuweisen"))
                    }

                    // 顔つまみ割当 — 選択して R Area の割当サイドバーを開く
                    // （旧ポップオーバーは 2026-08-01 の常設化で廃止）
                    Button(action: onOpenAssign) {
                        Image(systemName: "dial.medium")
                            .font(LadylandFont.caption)
                            .foregroundColor(
                                slot.knobMappings.isEmpty
                                    ? theme.textSecondary : theme.brandPrimary)
                    }
                    .buttonStyle(.borderless)
                    .help(language.text("Open Inspector", "面を開く（R Area）", "Inspektor öffnen"))
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .frame(width: SlotView.width, height: compact ? SlotView.compactHeight : 132)
        .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusM).fill(fillColor))
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                .stroke(borderColor, lineWidth: isSelected ? 2 : 1)
        )
        // トラックカラーのストライプ（Track 面で設定。未設定なら出さない —
        // 枠や地は選択状態が使っているので、左端の細い帯だけを色に貸す）
        .overlay(alignment: .leading) {
            if let color = slot.rotoColor {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(RotoPaletteMap.color(color))
                    .frame(width: 3)
                    .padding(.vertical, 8)
                    .padding(.leading, 1.5)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }
}

/// プラグイン画面のサムネ（design/06 §8 追補 — プラグイン UI はそれ自体が「顔」）。
/// エディタを開いた時に自動で撮られ、再起動後も残る。クリックでエディタを開く。
/// サムネが無い（未撮影 / Metal 系で撮れない）ロード済みスロットは
/// 磁性流体プレースホルダ — 液中の流体が音で緩やかに反応する生きた顔
struct PluginThumb: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let image: NSImage?
    let level: Float
    let isLoaded: Bool
    let seed: Double
    let onOpen: () -> Void
    var size = CGSize(width: 88, height: 50)

    var body: some View {
        if let image {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(theme.surfaceBorderSubtle, lineWidth: 1)
                )
                .onTapGesture(perform: onOpen)
                .help(language.text("Open Plug-in Window", "プラグイン画面を開く", "Plug-in-Fenster öffnen"))
        } else if isLoaded {
            FerrofluidThumb(level: level, seed: seed)
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .stroke(theme.surfaceBorderSubtle, lineWidth: 1)
                )
                .onTapGesture(perform: onOpen)
                .help(language.text(
                    "Open Plug-in Window and Capture Preview",
                    "プラグイン画面を開く（開くとサムネ撮影を試みる）",
                    "Plug-in-Fenster öffnen und Vorschau aufnehmen"
                ))
        } else {
            // 空スロット — 顔の場所を確保して行の高さを揃える
            RoundedRectangle(cornerRadius: 4)
                .fill(theme.surfaceBgBase.opacity(0.4))
                .frame(width: size.width, height: size.height)
        }
    }
}

/// AU カタログのプルダウン（メーカー別サブメニュー + この席の棚 = Drafts）
struct CatalogMenu: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let current: String?
    var drafts: [Draft] = []
    let catalog: [InstrumentComponent]
    let onLoad: (InstrumentComponent) -> Void
    var onActivateDraft: (Draft) -> Void = { _ in }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    var body: some View {
        Text(current ?? language.text("(empty)", "（空き）", "(leer)"))
            .font(LadylandFont.body)
            .lineLimit(1)
            .truncationMode(.tail)
            .foregroundColor(current == nil ? theme.textTertiary : theme.textPrimary)
            .withPopUpMenuIndicator()
            .frame(maxWidth: .infinity, alignment: .leading)
            // AppKit NSMenu（クリック時に 1 回だけ組む）。メーター付きカードの再描画でメーカー別の二段目が閉じない
            .popUpMenu { menuItems() }
    }

    private func menuItems() -> [PopUpMenuItem] {
        var items: [PopUpMenuItem] = []
        // 棚（新しい順）— 選ぶと着替える。今の姿は暗黙で棚に入るので無損失
        if !drafts.isEmpty {
            items.append(.label(language.text("Drafts", "ドラフト", "Entwürfe")))
            items += drafts.reversed().map { draft in
                .action("\(draft.name)  \(Self.timeFormatter.string(from: draft.savedAt))") { onActivateDraft(draft) }
            }
            items.append(.separator)
        }
        items += PluginCatalogMenu.items(
            catalog, emptyHint: language.text("No Instruments", "音源なし", "Keine Instrumente"), onPick: onLoad)
        return items
    }
}

/// スロット音量の縦フェーダー表示（設定値）
struct GainBar: View {
    @Environment(\.creoTheme) private var theme
    let gain: Float
    let isSelected: Bool
    var height: CGFloat = 44

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(theme.levelTrack)
                RoundedRectangle(cornerRadius: 2)
                    .fill(isSelected ? theme.live : theme.standby)
                    .frame(height: geo.size.height * CGFloat(gain))
            }
        }
        .frame(width: 8, height: height)
    }
}
