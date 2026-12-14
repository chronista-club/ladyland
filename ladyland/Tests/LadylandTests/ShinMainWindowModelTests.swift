// mem_1ChzXhBNELcyw3j3pKRCM7 — S5: シン・Main Window 空間骨格 (CUEdgeShell / CURail) & 3時間視点レンズ (Compose -> Perform -> Produce) 純粋状態テスト
import CreoUI
import Foundation
import Testing
@testable import Ladyland

@Suite("シン・Main Window 空間骨格 & 3時間視点レンズ")
struct ShinMainWindowModelTests {
    @Test("各レンズ (Compose / Perform / Produce) の初期姿勢が設計合意と一致する")
    func defaultLensPostures() {
        var state = ShinStageShellState()
        #expect(state.lens == .compose)
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.rightPeekOpen)
        #expect(state.currentPosture.rightTab == .strip)
        #expect(state.currentPosture.downEdgeMode == .tiles)
        #expect(!state.isDestructiveEditLocked)
        #expect(state.allowsTextFieldEditing)

        state.selectLens(.perform)
        #expect(state.lens == .perform)
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(!state.currentPosture.rightPeekOpen)
        #expect(state.currentPosture.downEdgeMode == .tiles)
        #expect(state.isDestructiveEditLocked)
        #expect(!state.allowsTextFieldEditing)

        state.selectLens(.produce)
        #expect(state.lens == .produce)
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.rightPeekOpen)
        #expect(state.currentPosture.downEdgeMode == .miniMixer)
        #expect(!state.isDestructiveEditLocked)
        #expect(state.allowsTextFieldEditing)
    }

    @Test("レンズごとに開閉した Peek と downEdge モードが独立して記憶・復元される")
    func perLensPosturePersistenceAcrossSwitches() {
        var state = ShinStageShellState()

        // Compose で左 Catalog Peek を開き、右を ROTO に切り替え、下部を Collapsed にする
        state.navigateLeftRail(route: "/catalog")
        state.navigateRightRail(route: "/roto")
        state.setDownEdgeMode(.collapsed)
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekKind == .catalog)
        #expect(state.currentPosture.rightTab == .roto)
        #expect(state.currentPosture.downEdgeMode == .collapsed)

        // Perform へ移るとステージ最大化姿勢（左右 Peek 閉じ・Tiles）になる
        state.selectLens(.perform)
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(!state.currentPosture.rightPeekOpen)
        #expect(state.currentPosture.downEdgeMode == .tiles)

        // Produce へ移ると Mini Mixer Dock が開く
        state.selectLens(.produce)
        #expect(state.currentPosture.downEdgeMode == .miniMixer)

        // Compose に戻ると先ほど開いた Catalog Peek・ROTO・Collapsed がそのまま復元される
        state.selectLens(.compose)
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekKind == .catalog)
        #expect(state.currentPosture.rightPeekOpen)
        #expect(state.currentPosture.rightTab == .roto)
        #expect(state.currentPosture.downEdgeMode == .collapsed)
    }

    @Test("PL-4 Pseudo-route: 左 Rail のステージ直行と Peek トグル、右 Rail の開閉トグルが一意に導出される")
    func leftAndRightRailPseudoRouteNavigation() {
        var state = ShinStageShellState()
        #expect(state.leftPathname == "/play")
        #expect(state.rightPathname == "/strip")

        // ステージ直行 Rail (/mixer) は workspaceTab を切り替え、左 Peek は開かない
        state.navigateLeftRail(route: "/mixer")
        #expect(state.workspaceTab == .mixer)
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(state.leftPathname == "/mixer")

        // Peek Rail (/drafts) を押すと左 Peek が開き、同じ /drafts をもう一度押すと畳まれる
        state.navigateLeftRail(route: "/drafts")
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekKind == .drafts)
        #expect(state.leftPathname == "/drafts")

        state.navigateLeftRail(route: "/drafts")
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(state.leftPathname == "/mixer")

        // 右 Rail: 既に開いている /strip をもう一度押すと閉じ、閉じた間は rightPathname も空になりアイコンが消灯する
        #expect(state.currentPosture.rightPeekOpen)
        state.navigateRightRail(route: "/strip")
        #expect(!state.currentPosture.rightPeekOpen)
        #expect(state.rightPathname.isEmpty)

        state.navigateRightRail(route: "/log")
        #expect(state.currentPosture.rightPeekOpen)
        #expect(state.currentPosture.rightTab == .log)
        #expect(state.rightPathname == "/log")
    }

    @MainActor
    @Test("WindowPlacementController は起動時に window.json の workspaceTab と右面を stageShell に復元し、showWorkspace で左 Peek も畳む")
    func windowPlacementSeedsAndSyncsStageShell() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-shin-shell-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("window.json")
        try Data(#"{"mode":"windowed","workspaceTab":"mixer","assignTab":"roto","assignSidebarExpanded":false}"#.utf8)
            .write(to: url)

        let placement = WindowPlacementController(storeURL: url)
        #expect(placement.stageShell.workspaceTab == .mixer)
        #expect(placement.stageShell.currentPosture.rightTab == .roto)
        #expect(!placement.stageShell.currentPosture.rightPeekOpen)
        #expect(placement.stageShell.rightPathname.isEmpty)

        // 左 Peek (/catalog) を開いた状態から showWorkspace(.mixer) を呼ぶと左 Peek が閉じてステージへ戻る
        placement.stageShell.navigateLeftRail(route: "/catalog")
        #expect(placement.stageShell.currentPosture.leftPeekOpen)
        placement.showWorkspace(.mixer)
        #expect(placement.stageShell.workspaceTab == .mixer)
        #expect(!placement.stageShell.currentPosture.leftPeekOpen)
        #expect(placement.stageShell.leftPathname == "/mixer")
    }

    @Test("RightRailTab と既存 SurfaceTab の相互変換が後方互換を保つ")
    func rightRailTabAndSurfaceTabCompatibility() {
        #expect(RightRailTab(surfaceTab: .track) == .strip)
        #expect(RightRailTab(surfaceTab: .roto) == .roto)
        #expect(RightRailTab(surfaceTab: .keystage) == .keystage)
        #expect(RightRailTab(surfaceTab: .lpd8) == .lpd8)
        // 旧設定で中央面 (jack / mixer / story) が残っていた場合は .strip へフォールバック
        #expect(RightRailTab(surfaceTab: .jack) == .strip)
        #expect(RightRailTab.strip.surfaceTab == .track)
        #expect(RightRailTab.roto.surfaceTab == .roto)
    }
}
