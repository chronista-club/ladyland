// mem_1CiBaMXghJvwMPw4sFv6Qc — Step 2: Compose ステージの永続化（window.kdl）・FocusGroup custody・設定 > 操作画面
import AppKit
import CreoUI
import Foundation
import Testing
@testable import Ladyland

@Suite("Compose: window.kdl の style / compose-destination / split / ピン留めタブ")
struct ComposeWindowPersistenceTests {
    @Test("KDL 往復: 出口アンカー・上下比率・折りたたみ・ピン留め UUID がすべて戻る")
    func kdlRoundTrip() throws {
        let a = UUID(), b = UUID(), c = UUID()
        var tabs = CUPinnableTabState<ComposeFocusTabID>()
        tabs.pin(.plugin(a))
        tabs.pin(.plugin(b))
        tabs.focus(.plugin(c))  // c は未ピンのプレビュー枠
        var prefs = WindowPreferences(mode: .windowed)
        prefs.composeDestination = .top
        prefs.composeSplit = 0.42
        prefs.composeFocusCollapsed = true
        prefs.composeFocusTabs = tabs

        let text = KDLMini.emit([prefs.kdlNode()])
        #expect(text.contains("style"))
        #expect(text.contains("compose-destination=\"top\""))
        let back = try #require(WindowPreferences.decodeKDL(try KDLMini.parse(text)))
        #expect(back.composeDestination == .top)
        #expect(back.composeSplit == 0.42)
        #expect(back.composeFocusCollapsed == true)
        #expect(back.composeFocusTabs == tabs)
        #expect(back.composeFocusTabs?.pinnedIDs == [.plugin(a), .plugin(b)])
        #expect(back.composeFocusTabs?.previewID == .plugin(c))
        #expect(back.composeFocusTabs?.activeID == .plugin(c))
    }

    @Test("欠落は既定（middle / 比率未設定 / 展開 / タブなし）— 導入前の window.kdl もそのまま読める")
    func missingFieldsFallBack() throws {
        let legacy = #"window mode="fullscreen" workspace-tab="compose""#
        let prefs = try #require(WindowPreferences.decodeKDL(try KDLMini.parse(legacy)))
        #expect(prefs.composeDestination == nil)
        #expect(prefs.composeSplit == nil)
        #expect(prefs.composeMapCollapsed == nil)
        #expect(prefs.composeFocusCollapsed == nil)
        #expect(prefs.composeFocusTabs == nil)
        // 何も設定していなければ書き出しにも出ない
        let text = KDLMini.emit([WindowPreferences(mode: .fullscreen).kdlNode()])
        #expect(!text.contains("style"))
        #expect(!text.contains("compose"))
    }

    @Test("壊れた値は fail-open: 未知のアンカー・UUID でない pin・未知の子ノードを無視して読み続ける")
    func corruptedValuesFailOpen() throws {
        let good = UUID()
        let text = """
        window mode="windowed" {
            style compose-destination="sideways" future-attr=#true
            compose split="wide" map-collapsed="yes" focus-collapsed="yes" {
                focus-tabs active="nope" preview="also-nope" {
                    pin "not-a-uuid"
                    pin "\(good.uuidString)"
                    pin "\(good.uuidString)"
                    unknown-child 1
                }
            }
            hologram 3
        }
        """
        let prefs = try #require(WindowPreferences.decodeKDL(try KDLMini.parse(text)))
        #expect(prefs.mode == .windowed)
        #expect(prefs.composeDestination == nil)
        #expect(prefs.composeSplit == nil)
        #expect(prefs.composeMapCollapsed == nil)
        #expect(prefs.composeFocusCollapsed == nil)
        #expect(prefs.composeFocusTabs?.pinnedIDs == [.plugin(good)])  // 重複は正規化で 1 つ
        #expect(prefs.composeFocusTabs?.previewID == nil)
        #expect(prefs.composeFocusTabs?.activeID == .plugin(good))
    }

    @Test("JSON（旧 window.json）でも往復し、導入前の JSON も読める")
    func jsonRoundTrip() throws {
        var prefs = WindowPreferences.default
        prefs.composeDestination = .bottom
        prefs.composeSplit = 0.7
        prefs.composeFocusCollapsed = false
        var tabs = CUPinnableTabState<ComposeFocusTabID>()
        tabs.pin(.plugin(UUID()))
        prefs.composeFocusTabs = tabs
        let back = try JSONDecoder().decode(WindowPreferences.self, from: JSONEncoder().encode(prefs))
        #expect(back == prefs)
        let legacy = try JSONDecoder().decode(WindowPreferences.self, from: Data(#"{"mode":"windowed"}"#.utf8))
        #expect(legacy.composeDestination == nil && legacy.composeFocusTabs == nil)
    }

    @Test("WindowPlacementController: 設定 → flush → 次回起動で復元。既定値（middle）は書かない")
    @MainActor
    func controllerPersistsAcrossLaunch() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-compose-kdl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("window.kdl")

        let controller = WindowPlacementController(storeURL: url)
        #expect(controller.composeDestinationAnchor == .middle)
        #expect(controller.composeSplitRatio == WindowPlacementController.defaultComposeSplit)
        #expect(!controller.composeFocusCollapsed)
        #expect(controller.composeFocusTabs == CUPinnableTabState<ComposeFocusTabID>())

        let pinned = UUID()
        var tabs = CUPinnableTabState<ComposeFocusTabID>()
        tabs.pin(.plugin(pinned))
        controller.composeDestinationAnchor = .bottom
        controller.composeSplitRatio = 0.35
        controller.composeFocusCollapsed = true
        controller.composeFocusTabs = tabs
        controller.flush()

        let restored = WindowPlacementController(storeURL: url)
        #expect(restored.composeDestinationAnchor == .bottom)
        #expect(restored.composeSplitRatio == 0.35)
        #expect(restored.composeFocusCollapsed)
        #expect(restored.composeFocusTabs.pinnedIDs == [.plugin(pinned)])

        // 既定へ戻すと属性ごと消える（middle は省略 = 既定）
        restored.composeDestinationAnchor = .middle
        restored.flush()
        #expect(!(try String(contentsOf: url, encoding: .utf8)).contains("compose-destination"))
    }

    @Test("上下比率は範囲外・非有限を安全域へ丸める")
    @MainActor
    func splitRatioIsClamped() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-compose-split-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let controller = WindowPlacementController(storeURL: dir.appendingPathComponent("window.kdl"))
        controller.composeSplitRatio = 5
        #expect(controller.composeSplitRatio == WindowPlacementController.maxComposeSplit)
        controller.composeSplitRatio = -1
        #expect(controller.composeSplitRatio == WindowPlacementController.minComposeSplit)
        controller.composeSplitRatio = .nan
        #expect(controller.composeSplitRatio == WindowPlacementController.minComposeSplit)
    }

    @Test("Map 折りたたみ: KDL 往復・両方 #true の fail-open・上下排他と永続化")
    @MainActor
    func mapCollapsedPersistenceAndMutualExclusion() throws {
        var prefs = WindowPreferences(mode: .windowed)
        prefs.composeMapCollapsed = true
        let text = KDLMini.emit([prefs.kdlNode()])
        #expect(text.contains("map-collapsed=#true"))
        let back = try #require(WindowPreferences.decodeKDL(try KDLMini.parse(text)))
        #expect(back.composeMapCollapsed == true)
        #expect(back.composeFocusCollapsed == nil)

        // 手書き等で両方 #true になっていても同時 0pt にしない（Map を開く側へ fail-open）
        let bothText = """
        window mode="windowed" {
            compose map-collapsed=#true focus-collapsed=#true
        }
        """
        let safe = try #require(WindowPreferences.decodeKDL(try KDLMini.parse(bothText)))
        #expect(safe.composeMapCollapsed == nil)
        #expect(safe.composeFocusCollapsed == true)

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-compose-map-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("window.kdl")

        let controller = WindowPlacementController(storeURL: url)
        #expect(!controller.composeMapCollapsed)
        controller.composeFocusCollapsed = true
        #expect(controller.composeFocusCollapsed)
        #expect(!controller.composeMapCollapsed)

        // Map を畳むと FocusGroup は自動で開く
        controller.composeMapCollapsed = true
        #expect(controller.composeMapCollapsed)
        #expect(!controller.composeFocusCollapsed)
        controller.flush()

        let restored = WindowPlacementController(storeURL: url)
        #expect(restored.composeMapCollapsed)
        #expect(!restored.composeFocusCollapsed)

        // FocusGroup を畳むと Map は自動で開く
        restored.composeFocusCollapsed = true
        #expect(restored.composeFocusCollapsed)
        #expect(!restored.composeMapCollapsed)
        restored.flush()
        let saved = try String(contentsOf: url, encoding: .utf8)
        #expect(!saved.contains("map-collapsed"))
        #expect(saved.contains("focus-collapsed=#true"))
    }
}

@Suite("Compose: 下段 FocusGroup の AU custody（鍵盤の演奏対象を奪わない）")
struct ComposeFocusCustodyTests {
    @Test("Compose かつ展開中かつ activeID が生存ノード → そのノードを貸し出す")
    func composeTabWins() {
        let id = UUID()
        let target = ComposeFocusCustody.resolve(
            workspaceTab: .compose, focusGroupCollapsed: false, activeID: .plugin(id), isLive: { $0 == id })
        #expect(target == .composeTab(id))
    }

    @Test("Compose で activeID が無い / 死んだノード / 折りたたみ中 → 何も借りない（他ステージのノードへ落ちない）")
    func composeWithoutLiveTabBorrowsNothing() {
        let dead = UUID()
        #expect(ComposeFocusCustody.resolve(
            workspaceTab: .compose, focusGroupCollapsed: false, activeID: nil, isLive: { _ in true }) == .composeEmpty)
        #expect(ComposeFocusCustody.resolve(
            workspaceTab: .compose, focusGroupCollapsed: false, activeID: .plugin(dead), isLive: { _ in false }) == .composeEmpty)
        #expect(ComposeFocusCustody.resolve(
            workspaceTab: .compose, focusGroupCollapsed: true, activeID: .plugin(dead), isLive: { _ in true }) == .composeEmpty)
    }

    @Test("Compose 以外のステージは従来どおり（選択ストリップのフォーカスノード）")
    func otherStagesKeepLegacyBehaviour() {
        let id = UUID()
        for tab in WorkspaceTab.allCases where tab != .compose {
            #expect(ComposeFocusCustody.resolve(
                workspaceTab: tab, focusGroupCollapsed: false, activeID: .plugin(id), isLive: { _ in true }) == .legacy)
        }
    }

    @Test("prune: 削除・アンロードされたノードのタブを掃除し、表示中が消えたら隣へ寄せる")
    func pruneRemovesDeadTabs() {
        let a = UUID(), b = UUID(), c = UUID()
        var tabs = CUPinnableTabState<ComposeFocusTabID>()
        tabs.pin(.plugin(a))
        tabs.pin(.plugin(b))
        tabs.focus(.plugin(c))
        tabs.focus(.plugin(b))
        let pruned = ComposeFocusCustody.pruned(tabs, liveIDs: [a, c])
        #expect(pruned.pinnedIDs == [.plugin(a)])
        #expect(pruned.previewID == .plugin(c))
        #expect(pruned.activeID != nil && pruned.activeID != .plugin(b))
        // 生存ノードが無ければ空
        #expect(ComposeFocusCustody.pruned(tabs, liveIDs: []).orderedIDs.isEmpty)
        // 何も消えなければ同一（無駄な保存を起こさない）
        #expect(ComposeFocusCustody.pruned(tabs, liveIDs: [a, b, c]) == tabs)
    }
}

@Suite("設定 > 操作画面（Workspace）")
struct WorkspaceSettingsTabTests {
    @Test("操作画面カテゴリ: 3 言語タイトルと有効な SF Symbol")
    @MainActor
    func workspaceTabTitles() {
        #expect(SettingsTab.allCases.contains(.workspace))
        #expect(SettingsTab.workspace.title(in: .en) == "Workspace")
        #expect(SettingsTab.workspace.title(in: .ja) == "操作画面")
        #expect(SettingsTab.workspace.title(in: .de) == "Arbeitsbereich")
        #expect(NSImage(systemSymbolName: SettingsTab.workspace.icon, accessibilityDescription: nil) != nil)
        // 既存カテゴリの raw 値は不変（保存・テストとの互換）
        #expect(SettingsTab.appearance.rawValue == "appearance")
        #expect(SettingsTab.window.rawValue == "window")
    }

    @Test("Style 第 1 属性: Compose 音の出口位置は 上端 / 中段（既定）/ 下端")
    func destinationChoicesAreLocalized() {
        #expect(ComposeDestinationAnchor.allCases.map { $0.title(in: .ja) } == ["上端", "中段（既定）", "下端"])
        #expect(ComposeDestinationAnchor.allCases.map { $0.title(in: .en) } == ["Top", "Middle (Default)", "Bottom"])
        #expect(ComposeDestinationAnchor.allCases.allSatisfy { !$0.title(in: .de).isEmpty })
    }
}

@Suite("Compose: AppState の custody 結線（鍵盤を奪わず、消えたタブの次へ付け替える）")
struct ComposeAppStateCustodyTests {
    @Test("ピン留め中の表示ノードを消す → 隣のタブを借り直す。ステージ切替でも同期的に付け替わり、rack.selected は不変")
    @MainActor
    func removingActivePinnedNodeRebindsNextTab() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-compose-custody-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = AppState(supportDirectory: dir)
        await (try app.restoreSession(from: try RackDatabase.inMemory()))?.value
        app.windowPlacement.workspaceTab = .compose
        app.select(5)

        let a = PluginNode.makeDefaultMasterPeakLimiter(hostTempo: app.rack.hostTempo)
        let b = PluginNode.makeDefaultMasterPeakLimiter(hostTempo: app.rack.hostTempo)
        app.rack.masterStrip.setAudioFXNodes([a, b])
        app.composePin(a.id)
        app.composePin(b.id)
        app.composeFocus(a.id)
        #expect(app.composeFocusCustody == .composeTab(a.id))
        #expect(app.focusPaneNodeID == a.id)
        #expect(app.rack.selected == 5)

        // 削除をラック側で再現 → 節目の掃除で隣（b）へ寄り、その場で借り直す
        app.rack.masterStrip.setAudioFXNodes([b])
        app.pruneComposeFocusTabs()
        #expect(app.composeFocusTabState.activeID == .plugin(b.id))
        #expect(app.focusPaneNodeID == b.id)
        #expect(app.rack.selected == 5)

        // Compose → Play: 切替の通知の中で同期的に従来の解決（空の Track 6 = 何も借りない）へ
        app.windowPlacement.workspaceTab = .play
        #expect(app.composeFocusCustody == .legacy)
        #expect(app.focusPaneNodeID == nil)
        // Play → Compose: タブのノードへ戻る
        app.windowPlacement.workspaceTab = .compose
        #expect(app.focusPaneNodeID == b.id)
        // 畳むと何も借りない（別窓エディタが custody を持てる）
        app.setComposeFocusCollapsed(true)
        #expect(app.focusPaneNodeID == nil)
        #expect(app.rack.selected == 5)
        // Map を畳むと下段が排他的に開いて custody が戻る
        app.setComposeMapCollapsed(true)
        #expect(app.windowPlacement.composeMapCollapsed)
        #expect(!app.windowPlacement.composeFocusCollapsed)
        #expect(app.focusPaneNodeID == b.id)
        #expect(app.rack.selected == 5)
    }

    @Test("unload と clearMasterAudioFX でも消えたタブが即掃除され、生き残りのピン留めタブへ custody が移る")
    @MainActor
    func unloadAndClearMasterPruneFocusTabsImmediately() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-compose-unload-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = AppState(supportDirectory: dir)
        await (try app.restoreSession(from: try RackDatabase.inMemory()))?.value
        app.windowPlacement.workspaceTab = .compose
        app.select(3)

        let slot0 = app.rack.slots[0]
        let synthComp = try #require(app.rack.catalog.first { $0.name == LadySynth.displayName })
        try await app.rack.load(synthComp, into: slot0)
        let slotInst = try #require(slot0.instrumentNode)
        let busFX = PluginNode.makeDefaultMasterPeakLimiter(hostTempo: app.rack.hostTempo)
        app.rack.buses[0].setAudioFXNodes([busFX])
        let masterFX = PluginNode.makeDefaultMasterPeakLimiter(hostTempo: app.rack.hostTempo)
        app.rack.masterStrip.setAudioFXNodes([masterFX])

        app.composePin(slotInst.id)
        app.composePin(masterFX.id)
        app.composePin(busFX.id)
        app.composeFocus(slotInst.id)
        #expect(app.focusPaneNodeID == slotInst.id)
        #expect(app.rack.selected == 3)

        // Track 1 を unload → slotInst のタブが消え、右隣の masterFX へ即座に借り直される
        app.unload(slot0)
        #expect(app.composeFocusTabState.orderedIDs == [.plugin(masterFX.id), .plugin(busFX.id)])
        #expect(app.focusPaneNodeID == masterFX.id)
        #expect(app.rack.selected == 3)

        // Master FX を全消去 → masterFX のタブが消え、生き残りの busFX へ即座に借り直される
        app.clearMasterAudioFX()
        #expect(app.composeFocusTabState.orderedIDs == [.plugin(busFX.id)])
        #expect(app.focusPaneNodeID == busFX.id)
        #expect(app.rack.selected == 3)
    }

    @Test("Compose で T1 / T2 / D / Bus をクリックすると、ピン留めタブを保ったまま押した席のプラグインが Focus に出る")
    @MainActor
    func selectingTrackOrBusInComposeFocusesItsPlugin() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-compose-track-click-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = AppState(supportDirectory: dir)
        await (try app.restoreSession(from: try RackDatabase.inMemory()))?.value
        app.windowPlacement.workspaceTab = .compose

        let synthComp = try #require(app.rack.catalog.first { $0.name == LadySynth.displayName })
        let redComp = try #require(app.rack.catalog.first { $0.name == LadyRed.displayName })
        try await app.rack.load(synthComp, into: app.rack.slots[0])
        try await app.rack.load(redComp, into: app.rack.slots[1])
        try await app.rack.load(synthComp, into: app.rack.drumSlot)
        let t1Node = try #require(app.rack.slots[0].instrumentNode)
        let t2Node = try #require(app.rack.slots[1].instrumentNode)
        let drumNode = try #require(app.rack.drumSlot.instrumentNode)

        let masterFX = PluginNode.makeDefaultMasterPeakLimiter(hostTempo: app.rack.hostTempo)
        app.rack.masterStrip.setAudioFXNodes([masterFX])
        app.composePin(masterFX.id)

        let busFX = PluginNode.makeDefaultMasterPeakLimiter(hostTempo: app.rack.hostTempo)
        app.rack.buses[0].setAudioFXNodes([busFX])

        // 下段を畳んでいても、T1 をクリックしたら開いて T1 の音源が Focus に出る
        app.setComposeFocusCollapsed(true)
        app.selectTrackInCompose(app.rack.slots[0])
        #expect(!app.windowPlacement.composeFocusCollapsed)
        #expect(app.rack.selected == 0)
        #expect(app.composeFocusTabState.pinnedIDs == [.plugin(masterFX.id)])
        #expect(app.composeFocusTabState.activeID == .plugin(t1Node.id))
        #expect(app.focusPaneNodeID == t1Node.id)

        // T2 をクリック → ピン留めを保ったままプレビューが T2（Lady Red）へ切り替わる
        app.selectTrackInCompose(app.rack.slots[1])
        #expect(app.rack.selected == 1)
        #expect(app.composeFocusTabState.pinnedIDs == [.plugin(masterFX.id)])
        #expect(app.focusPaneNodeID == t2Node.id)

        // Drum 席（D）をクリック → 鍵盤の選択（T2）は動かさず、Focus に Drum 音源が出る
        app.selectTrackInCompose(app.rack.drumSlot)
        #expect(app.drumSeatFocused && app.rack.selected == 1)
        #expect(app.focusPaneNodeID == drumNode.id)

        // 空トラック（T4）をクリック → 前のトラックの未ピンプレビューを残さず閉じる（ピン留めタブへ戻る）
        app.selectTrackInCompose(app.rack.slots[3])
        #expect(!app.drumSeatFocused && app.rack.selected == 3)
        #expect(app.composeFocusTabState.previewID == nil)
        #expect(app.focusPaneNodeID == masterFX.id)

        // Bus 1 をクリック → Bus 1 の FX が Focus に出る
        app.selectBusInCompose(0)
        #expect(app.focusPaneNodeID == busFX.id)
    }

    @Test("Compose で選択中トラックに音源をロード・差し替えすると、新しい音源がそのまま Focus に出る")
    @MainActor
    func loadingInstrumentOnSelectedTrackInComposeFocusesIt() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-compose-load-focus-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = AppState(supportDirectory: dir)
        await (try app.restoreSession(from: try RackDatabase.inMemory()))?.value
        app.windowPlacement.workspaceTab = .compose

        let synthComp = try #require(app.rack.catalog.first { $0.name == LadySynth.displayName })
        let redComp = try #require(app.rack.catalog.first { $0.name == LadyRed.displayName })

        // 空の選択中トラック（T1）にロード → そのまま Focus に出る
        app.selectTrackInCompose(app.rack.slots[0])
        #expect(app.focusPaneNodeID == nil)
        let loaded1 = await app.loadInstrument(synthComp, into: app.rack.slots[0])
        #expect(loaded1)
        let inst1 = try #require(app.rack.slots[0].instrumentNode)
        #expect(app.focusPaneNodeID == inst1.id)

        // 別音源（Lady Red）へ差し替え → 旧タブが消えて新しい音源が Focus に出る
        let loaded2 = await app.loadInstrument(redComp, into: app.rack.slots[0])
        #expect(loaded2)
        let inst2 = try #require(app.rack.slots[0].instrumentNode)
        #expect(app.focusPaneNodeID == inst2.id)

        // 非選択トラック（T2）へのロードは今の T1 の Focus を奪わない
        let loadedOther = await app.loadInstrument(synthComp, into: app.rack.slots[1])
        #expect(loadedOther)
        #expect(app.focusPaneNodeID == inst2.id)
    }
}

@Suite("Compose: 4 パート束ね × club-field ステム（AppState 結線）")
struct ComposeFourPartAppStateTests {
    @MainActor
    private func makeApp() async throws -> (AppState, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-compose-parts-\(UUID().uuidString)", isDirectory: true)
        let app = AppState(supportDirectory: dir)
        await (try app.restoreSession(from: try RackDatabase.inMemory()))?.value
        return (app, dir)
    }

    @Test("36 トラックのラックが左列 4 パートコンテナに束ねられ、ステムの voices が 36 本に一致する")
    @MainActor
    func thirtySixTracksBundleIntoFourParts() async throws {
        let (app, dir) = try await makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let names = [
            "Salzburg (Piano)", "Montreal (E.Piano)", "Madrid (Bass)", "BB LEAD", "Dublin (Semi-modular)",
            "Recife (Drum)", "Tokyo (E.Perc)", "Lady Sampler", "Guitar Rig",
        ]
        for index in 0..<36 {
            app.setTrackName(app.rack.slots[index], to: index < names.count ? names[index] : "Keys \(index + 1)")
        }
        app.select(4)  // Dublin
        let input = PerformerFlowCanvasView.makeInput(
            appState: app, drumFocused: false, partOverride: nil, knobBindings: [:])
        #expect(input.performers.map(\.part) == BandPart.allCases)
        #expect(input.selectedPart == .kbd)
        #expect(input.performers.first { $0.part == .kbd }?.focusTrack == 4)
        #expect(input.performers.first { $0.part == .guitar }?.focusTrack == 8)

        let stems = app.fieldSoundStems()
        #expect(stems.values.map(\.voices).reduce(0, +) == 36)
        #expect(stems[.drums]?.voices == 3)
        #expect(stems[.bass]?.voices == 1)
        #expect(stems[.guitar]?.voices == 1)
        #expect(stems[.kbd]?.active == "Dublin (Semi-modular)")

        // 4 パートの外部ケーブルは重複しない（全員 Master → 各パート 1 本）
        let layout = ComposeFlowLayoutMath.layout(input)
        let partCables = layout.cables.filter { cable in
            guard cable.isExternal, case .performer = cable.from else { return false }
            return true
        }
        #expect(partCables.count == 4)
    }

    @Test("パート移動（明示指定）と + Track（空き席をパートに割り当てて選択）")
    @MainActor
    func setTrackPartAndAddTrack() async throws {
        let (app, dir) = try await makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let madrid = app.rack.slots[0]
        app.setTrackName(madrid, to: "Madrid (Bass)")
        #expect(madrid.effectivePart == .bass)
        app.setTrackPart(madrid, to: .guitar)
        #expect(madrid.effectivePart == .guitar)
        #expect(app.fieldSoundStems()[.guitar]?.voices == 1)
        app.setTrackPart(madrid, to: nil)
        #expect(madrid.effectivePart == .bass)

        let added = try #require(app.addTrack(in: .drums))
        #expect(added.index == 1)
        #expect(added.explicitPart == .drums)
        #expect(app.rack.selected == 1)
        let input = PerformerFlowCanvasView.makeInput(
            appState: app, drumFocused: false, partOverride: nil, knobBindings: [:])
        #expect(input.selectedPart == .drums)
        #expect(input.performers.first { $0.part == .drums }?.focusTrack == 1)
        // 空き席は稼働トラックではないので voices には数えない
        #expect(app.fieldSoundStems()[.drums]?.voices == 0)
    }
}
