// mem_1Ci19PKAURdVA6WDue6DWB — Meta Module (MetaLayer × MetaFocus): Center Z軸デプス Settings 展開とステージ復帰テスト
import AppKit
import Foundation
import Testing
@testable import Ladyland

@Suite("Meta Module — MetaLayer & MetaFocus")
struct MetaFocusTests {
    @Test("MetaFocusState: トグル開閉で Stage の Z軸デプス値 (scale / opacity / blur) が切り替わり、閉じた後も直近タブを記憶する")
    func toggleTransitionsAndDepthParameters() {
        var meta = MetaFocusState()
        #expect(!meta.isFocused)
        #expect(meta.activeSurface == nil)
        #expect(meta.selectedSettingsTab == .midiGear)
        #expect(meta.stageScale == 1.0)
        #expect(meta.stageOpacity == 1.0)
        #expect(meta.stageBlurRadius == 0)

        meta.toggleSettings()
        #expect(meta.isFocused)
        #expect(meta.activeSurface == .settings)
        #expect(meta.stageScale < 1.0)
        #expect(meta.stageOpacity < 1.0)
        #expect(meta.stageBlurRadius > 0)

        meta.selectedSettingsTab = .appearance
        meta.toggleSettings()
        #expect(!meta.isFocused)
        #expect(meta.activeSurface == nil)
        #expect(meta.stageScale == 1.0)
        #expect(meta.stageOpacity == 1.0)
        #expect(meta.stageBlurRadius == 0)

        // 再び開いたときは前回見ていたタブ (.appearance) が復元される
        meta.toggleSettings()
        #expect(meta.isFocused)
        #expect(meta.selectedSettingsTab == .appearance)
    }

    @Test("文脈直行オープン openSettings(tab:) は閉状態から直行し、既に開いている間も閉じずに該当タブへ切り替える")
    func contextDeepLinkOpensOrSwitchesSettingsTab() {
        var meta = MetaFocusState()
        meta.openSettings(tab: .audioOutput)
        #expect(meta.isFocused)
        #expect(meta.activeSurface == .settings)
        #expect(meta.selectedSettingsTab == .audioOutput)

        // 開いている最中に別導線（例: Produce の Snapshot 部分読込）から呼ばれた場合は閉じずにタブだけ移る
        meta.openSettings(tab: .snapshots)
        #expect(meta.isFocused)
        #expect(meta.selectedSettingsTab == .snapshots)

        meta.dismiss()
        #expect(!meta.isFocused)
    }

    @Test("直前の 5動詞 Stage を保持したまま Studio / Settings 両サーフェスを往復・復帰でき、左 Rail 操作時は自動で Meta Focus を解除する")
    func preservesPreviousStageLaneAndSwitchesBetweenStudioAndSettings() {
        var shell = ShinStageShellState(workspaceTab: .edit)
        var meta = MetaFocusState()

        meta.toggleStudio()
        #expect(meta.isFocused)
        #expect(meta.activeSurface == .studio)
        #expect(shell.workspaceTab == .edit)

        // Studio 展開中に toggleSettings を呼ぶと閉じずにそのまま Settings 面へ切り替わる
        meta.toggleSettings()
        #expect(meta.isFocused)
        #expect(meta.activeSurface == .settings)

        // Settings 展開中に toggleStudio を呼ぶと Studio 面へ切り替わり、もう一度 toggleStudio で奥の Edit ステージへ復帰する
        meta.toggleStudio()
        #expect(meta.activeSurface == .studio)
        meta.toggleStudio()
        #expect(!meta.isFocused)
        #expect(shell.workspaceTab == .edit)

        // Meta Focus 展開中に左 Rail の別ステージ (/mix) を押した場合は自動で Meta Focus を解除してそのステージへ移る
        meta.openStudio()
        #expect(meta.isFocused)
        shell.navigateLeftRail(route: "/mix", dismissingMetaFocus: &meta)
        #expect(!meta.isFocused)
        #expect(shell.workspaceTab == .mix)
    }

    @MainActor
    @Test("SettingsTab 全 7 カテゴリが一意の有効な SF Symbol アイコンと 3 言語タイトルを持つ")
    func settingsTabsHaveValidIconsAndTitles() {
        let tabs = SettingsTab.allCases
        #expect(tabs.count == 7)
        for tab in tabs {
            #expect(!tab.title(in: .en).isEmpty)
            #expect(!tab.title(in: .ja).isEmpty)
            #expect(!tab.title(in: .de).isEmpty)
            #expect(NSImage(systemSymbolName: tab.icon, accessibilityDescription: nil) != nil)
        }
    }

    @Test("FocusPaneMode: Meta Focus 展開中は AppKit NSView 貫通を防ぐため .recededForMetaFocus へ退避し、解除で即 .hosting へ復帰する")
    func focusPaneModeRecedesDuringMetaFocus() {
        #expect(
            FocusPaneMode.decide(
                hasUnit: true,
                hasView: true,
                editorOnScreen: false,
                recededForMetaFocus: true
            ) == .recededForMetaFocus
        )
        #expect(
            FocusPaneMode.decide(
                hasUnit: true,
                hasView: true,
                editorOnScreen: false,
                recededForMetaFocus: false
            ) == .hosting
        )
    }

    @MainActor
    @Test("AppState: Studio / Settings の Meta Focus 相互切替と FocusPane 退避フラグのライフサイクル・世代ガード")
    func appStateFocusPaneRecessionLifecycle() {
        let state = AppState()
        #expect(!state.metaFocus.isFocused)
        #expect(!state.isFocusPaneReceded)

        state.toggleStudio()
        #expect(state.metaFocus.activeSurface == .studio)
        #expect(state.isFocusPaneReceded)

        // Studio 展開中に toggleSettings を呼ぶと退避フラグを落とさず Settings へ直接切り替わる
        state.toggleSettings()
        #expect(state.metaFocus.activeSurface == .settings)
        #expect(state.isFocusPaneReceded)

        state.openSettings(tab: .snapshots)
        #expect(state.metaFocus.isFocused)
        #expect(state.metaFocus.selectedSettingsTab == .snapshots)
        #expect(state.isFocusPaneReceded)

        // アニメ付きクローズ中は退場カード貫通防止のため isFocusPaneReceded が一時維持される
        state.closeMetaFocus(animated: true)
        #expect(!state.metaFocus.isFocused)
        #expect(state.isFocusPaneReceded)

        // 即時クローズ完了後は確実に退避フラグとスナップショットが解放される
        state.openStudio()
        state.closeMetaFocus(animated: false)
        #expect(!state.metaFocus.isFocused)
        #expect(!state.isFocusPaneReceded)
        #expect(state.recededFocusSnapshot == nil)
    }

    @Test("MetaFocusState 外周 margin (0〜32 pt, 既定 8 pt): 1pt 刻みクランプ・非有限値防御・0pt 密着時の角丸 0 導出")
    func metaFocusMarginClampAndCornerRadius() {
        #expect(MetaFocusState.defaultMargin == 8)
        #expect(MetaFocusState.marginRange == 0...32)
        #expect(MetaFocusState.clampedMargin(-5) == 0)
        #expect(MetaFocusState.clampedMargin(0) == 0)
        #expect(MetaFocusState.clampedMargin(8.4) == 8)
        #expect(MetaFocusState.clampedMargin(15.6) == 16)
        #expect(MetaFocusState.clampedMargin(64) == 32)
        #expect(MetaFocusState.clampedMargin(.nan) == MetaFocusState.defaultMargin)
        #expect(MetaFocusState.clampedMargin(.infinity) == MetaFocusState.defaultMargin)

        #expect(MetaFocusState.cardCornerRadius(forMargin: 0, defaultRadius: 12) == 0)
        #expect(MetaFocusState.cardCornerRadius(forMargin: -4, defaultRadius: 12) == 0)
        #expect(MetaFocusState.cardCornerRadius(forMargin: 1, defaultRadius: 12) == 12)
        #expect(MetaFocusState.cardCornerRadius(forMargin: 8, defaultRadius: 12) == 12)
    }

    @MainActor
    @Test("WindowPlacementController.metaFocusMargin: window.kdl 保存復元・0〜32 pt クランプ・旧 window.json からの自動移行")
    func windowPlacementPersistsMetaFocusMarginInKDLAndMigratesFromLegacyJSON() throws {
        #expect(WindowStore.url.lastPathComponent == "window.kdl")

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-meta-margin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // 旧 window.json だけが存在する状態から window.kdl 指定で起動 → 旧設定を引き継ぎ、未設定 margin は既定 8 pt
        let legacyJSON = directory.appendingPathComponent("window.json")
        let kdlURL = directory.appendingPathComponent("window.kdl")
        try Data(#"{"mode":"windowed","assignSidebarWidth":412}"#.utf8).write(to: legacyJSON)

        let controller = WindowPlacementController(storeURL: kdlURL)
        #expect(controller.mode == .windowed)
        #expect(controller.assignSidebarWidth == 412)
        #expect(controller.metaFocusMargin == 8)

        controller.metaFocusMargin = -12
        #expect(controller.metaFocusMargin == 0)

        controller.metaFocusMargin = 99
        #expect(controller.metaFocusMargin == 32)

        controller.metaFocusMargin = 14
        controller.flush()

        // 保存後は window.kdl が KDL 形式で生成され、旧設定 + 新しい metaFocusMargin が復元される
        let kdlText = try String(contentsOf: kdlURL, encoding: .utf8)
        #expect(kdlText.contains("window "))
        #expect(kdlText.contains("meta-focus-margin="))

        let reloaded = WindowPlacementController(storeURL: kdlURL)
        #expect(reloaded.mode == .windowed)
        #expect(reloaded.assignSidebarWidth == 412)
        #expect(reloaded.metaFocusMargin == 14)

        // 手書き等で範囲外の値が入った window.kdl も読み出し時に 0...32 pt へクランプされる
        try "window mode=\"fullscreen\" meta-focus-margin=120\n".write(
            to: kdlURL, atomically: true, encoding: .utf8
        )
        let outOfRangeReloaded = WindowPlacementController(storeURL: kdlURL)
        #expect(outOfRangeReloaded.metaFocusMargin == 32)
    }

    @Test("WindowStore (window.kdl): WindowPreferences 全フィールドが KDL で完全往復し、不正 KDL は nil を返す")
    func windowStoreFullKDLRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-window-kdl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("window.kdl")

        var prefs = WindowPreferences(
            mode: .windowed,
            frame: [24, 48, 1512, 920],
            screenUUID: "display-uuid-1"
        )
        prefs.assignSidebarExpanded = true
        prefs.assignTab = .roto
        prefs.workspaceTab = .mix
        prefs.language = .ja
        prefs.debugLogExpanded = false
        prefs.drumPaneExpanded = true
        prefs.assignSidebarWidth = 388
        prefs.leftPeekWidth = 304
        prefs.metaFocusMargin = 10
        prefs.showKeyboardShortcuts = false
        prefs.stageLens = .produce
        prefs.stagePostures = [
            "compose": StageLensPosture(
                leftPeekOpen: true,
                leftPeekKind: .drafts,
                rightPeekOpen: true,
                rightTab: .strip,
                downEdgeMode: .tiles
            ),
            "produce": StageLensPosture(
                leftPeekOpen: false,
                leftPeekKind: .catalog,
                rightPeekOpen: true,
                rightTab: .roto,
                downEdgeMode: .miniMixer
            ),
        ]
        prefs.panes = [
            "jack": PanePlacement(frame: [80, 90, 960, 720], screenUUID: "ext-uuid", open: true),
            "lpd8": PanePlacement(frame: nil, screenUUID: nil, open: false),
        ]
        prefs.desk = [
            "lpd8": DeskPlacement(x: 0.42, depth: 0.58)
        ]
        prefs.docks = [
            "mixer": "nanokontrol.faders"
        ]

        try WindowStore.save(prefs, to: url)
        let parsedNodes = try KDLMini.parse(String(contentsOf: url, encoding: .utf8))
        #expect(parsedNodes.first?.name == "window")
        #expect(WindowStore.load(from: url) == prefs)

        // 空辞書 vs nil の区別も保持される
        var emptyMaps = WindowPreferences(mode: .fullscreen)
        emptyMaps.stagePostures = [:]
        emptyMaps.panes = [:]
        emptyMaps.desk = [:]
        emptyMaps.docks = [:]
        try WindowStore.save(emptyMaps, to: url)
        #expect(WindowStore.load(from: url) == emptyMaps)

        // 不正テキストや別ルートノードは nil（fail-open で既定へ落とす）
        try "not valid kdl =".write(to: url, atomically: true, encoding: .utf8)
        #expect(WindowStore.load(from: url) == nil)
        try "other mode=\"fullscreen\"\n".write(to: url, atomically: true, encoding: .utf8)
        #expect(WindowStore.load(from: url) == nil)
    }
}
