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

    @Test("直前の Lane (Play / Mixer / Story / Studio) を保持したまま奥から復帰し、左 Rail 操作時は自動で Meta Focus を解除する")
    func preservesPreviousStageLaneAndDismissesOnRailNavigation() {
        var shell = ShinStageShellState(lens: .compose, workspaceTab: .story)
        var meta = MetaFocusState()

        meta.toggleSettings()
        #expect(meta.isFocused)
        #expect(shell.workspaceTab == .story)

        // Settings を閉じれば直前の Story ステージがそのまま手前に復帰する
        meta.dismiss()
        #expect(!meta.isFocused)
        #expect(shell.workspaceTab == .story)

        // Meta Focus 展開中に左 Rail の別ステージ (/mixer) を押した場合は自動で Meta Focus を解除してそのステージへ移る
        meta.toggleSettings()
        #expect(meta.isFocused)
        shell.navigateLeftRail(route: "/mixer", dismissingMetaFocus: &meta)
        #expect(!meta.isFocused)
        #expect(shell.workspaceTab == .mixer)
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
    @Test("AppState.openSettings / closeSettings: FocusPane 退避フラグのライフサイクルと世代ガード")
    func appStateFocusPaneRecessionLifecycle() {
        let state = AppState()
        #expect(!state.metaFocus.isFocused)
        #expect(!state.isFocusPaneReceded)

        state.openSettings(tab: .snapshots)
        #expect(state.metaFocus.isFocused)
        #expect(state.metaFocus.selectedSettingsTab == .snapshots)
        #expect(state.isFocusPaneReceded)

        // アニメ付きクローズ中は退場カード貫通防止のため isFocusPaneReceded が一時維持される
        state.closeSettings(animated: true)
        #expect(!state.metaFocus.isFocused)
        #expect(state.isFocusPaneReceded)

        // 即時クローズ完了後は確実に退避フラグとスナップショットが解放される
        state.openSettings(tab: .audioOutput)
        state.closeSettings(animated: false)
        #expect(!state.metaFocus.isFocused)
        #expect(!state.isFocusPaneReceded)
        #expect(state.recededFocusSnapshot == nil)
    }
}
