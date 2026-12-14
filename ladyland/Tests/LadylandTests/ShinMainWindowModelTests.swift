// mem_1ChzXhBNELcyw3j3pKRCM7 / mem_1Ci285K7dtwxvvjPUQrbcq — シン・Main Window 空間骨格 & 左レール 1 軸 5 動詞ステージ (Compose / Play / Mix / Edit / Produce) 純粋状態テスト
import CreoUI
import Foundation
import Testing
@testable import Ladyland

@Suite("シン・Main Window 空間骨格 & 5動詞左レール")
struct ShinMainWindowModelTests {
    @Test("5動詞ステージ (Compose / Play / Mix / Edit / Produce) の初期姿勢とロック規則が設計合意 (1=B) と一致する")
    func defaultStagePosturesAndLocks() {
        var state = ShinStageShellState()
        #expect(state.workspaceTab == .compose)
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.rightPeekOpen)
        #expect(state.currentPosture.rightTab == .strip)
        #expect(state.currentPosture.downEdgeMode == .tiles)
        #expect(!state.isDestructiveEditLocked)
        #expect(state.allowsTextFieldEditing)
        #expect(!state.isProduceStage)

        state.selectStage(.play)
        #expect(state.workspaceTab == .play)
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(!state.currentPosture.rightPeekOpen)
        #expect(state.currentPosture.downEdgeMode == .tiles)
        #expect(state.isDestructiveEditLocked)
        #expect(!state.allowsTextFieldEditing)
        #expect(!state.isProduceStage)

        state.selectStage(.mix)
        #expect(state.workspaceTab == .mix)
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(!state.currentPosture.rightPeekOpen)
        #expect(state.currentPosture.downEdgeMode == .tiles)
        #expect(!state.isDestructiveEditLocked)
        #expect(state.allowsTextFieldEditing)
        #expect(!state.isProduceStage)

        state.selectStage(.edit)
        #expect(state.workspaceTab == .edit)
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(!state.currentPosture.rightPeekOpen)
        #expect(state.currentPosture.downEdgeMode == .tiles)
        #expect(!state.isDestructiveEditLocked)
        #expect(state.allowsTextFieldEditing)
        #expect(!state.isProduceStage)

        state.selectStage(.produce)
        #expect(state.workspaceTab == .produce)
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.rightPeekOpen)
        #expect(state.currentPosture.downEdgeMode == .miniMixer)
        #expect(!state.isDestructiveEditLocked)
        #expect(state.allowsTextFieldEditing)
        #expect(state.isProduceStage)
    }

    @Test("5動詞ステージごとに開閉した Peek と downEdge モードが独立して記憶・復元される")
    func perStagePosturePersistenceAcrossSwitches() {
        var state = ShinStageShellState()

        // Compose で左 Catalog Peek を開き、右を ROTO に切り替え、下部を Collapsed にする
        state.navigateLeftRail(route: "/catalog")
        state.navigateRightRail(route: "/roto")
        state.setDownEdgeMode(.collapsed)
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekKind == .catalog)
        #expect(state.currentPosture.rightTab == .roto)
        #expect(state.currentPosture.downEdgeMode == .collapsed)

        // Play へ移るとステージ最大化姿勢（左右 Peek 閉じ・Tiles・ロック有効）になる
        state.navigateLeftRail(route: "/play")
        #expect(state.workspaceTab == .play)
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(!state.currentPosture.rightPeekOpen)
        #expect(state.currentPosture.downEdgeMode == .tiles)
        #expect(state.isDestructiveEditLocked)

        // Mix でも独自に右 /keystage を開ける
        state.navigateLeftRail(route: "/mix")
        state.navigateRightRail(route: "/keystage")
        #expect(state.currentPosture.rightPeekOpen)
        #expect(state.currentPosture.rightTab == .keystage)

        // Produce へ移ると Mini Mixer Dock が開く
        state.navigateLeftRail(route: "/produce")
        #expect(state.currentPosture.downEdgeMode == .miniMixer)

        // Compose に戻ると先ほど開いた Catalog Peek・ROTO・Collapsed がそのまま復元される
        state.navigateLeftRail(route: "/compose")
        #expect(state.workspaceTab == .compose)
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekKind == .catalog)
        #expect(state.currentPosture.rightPeekOpen)
        #expect(state.currentPosture.rightTab == .roto)
        #expect(state.currentPosture.downEdgeMode == .collapsed)

        // 既に Compose 上にいる状態で /compose をもう一度押すと左 Peek が畳まれてステージへ戻る
        state.navigateLeftRail(route: "/compose")
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(state.leftPathname == "/compose")
    }

    @Test("PL-4 Pseudo-route: 左 Rail の 5 動詞ステージ直行と Peek トグル、右 Rail の開閉トグルが一意に導出される")
    func leftAndRightRailPseudoRouteNavigation() {
        var state = ShinStageShellState()
        #expect(state.leftPathname == "/compose")
        #expect(state.rightPathname == "/strip")

        // ステージ直行 Rail (/mix) は workspaceTab を切り替え、左 Peek は開かない
        state.navigateLeftRail(route: "/mix")
        #expect(state.workspaceTab == .mix)
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(state.leftPathname == "/mix")

        // Peek Rail (/drafts) を押すと左 Peek が開き、同じ /drafts をもう一度押すと畳まれる
        state.navigateLeftRail(route: "/drafts")
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekKind == .drafts)
        #expect(state.leftPathname == "/drafts")

        state.navigateLeftRail(route: "/drafts")
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(state.leftPathname == "/mix")

        // Compose に戻って右 Rail の開閉トグルを確認
        state.navigateLeftRail(route: "/compose")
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
    @Test("WindowPlacementController は旧 window.json / window.kdl の mixer / story / studio / stageLens を 5 動詞へ後方互換復元し、showWorkspace で左 Peek も畳む")
    func windowPlacementSeedsAndMigratesLegacyPreferences() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-shin-shell-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("window.json")
        try Data(#"{"mode":"windowed","workspaceTab":"mixer","assignTab":"roto","assignSidebarExpanded":false}"#.utf8)
            .write(to: url)

        let placement = WindowPlacementController(storeURL: url)
        #expect(placement.stageShell.workspaceTab == .mix)
        #expect(placement.stageShell.currentPosture.rightTab == .roto)
        #expect(!placement.stageShell.currentPosture.rightPeekOpen)
        #expect(placement.stageShell.rightPathname.isEmpty)

        // 左 Peek (/catalog) を開いた状態から showWorkspace(.mix) を呼ぶと左 Peek が閉じてステージへ戻る
        placement.stageShell.navigateLeftRail(route: "/catalog")
        #expect(placement.stageShell.currentPosture.leftPeekOpen)
        placement.showWorkspace(.mix)
        #expect(placement.stageShell.workspaceTab == .mix)
        #expect(!placement.stageShell.currentPosture.leftPeekOpen)
        #expect(placement.stageShell.leftPathname == "/mix")

        // 旧 3×4 設定 (workspace-tab="play" stage-lens="compose") はロック無しの .compose へ移行され、
        // 旧 "perform" キーの姿勢は "play" へ引き継がれる
        let kdlURL = directory.appendingPathComponent("window.kdl")
        let legacyKDL = """
        window mode="fullscreen" workspace-tab="play" stage-lens="compose" {
            postures {
                posture "perform" down-edge="collapsed" left-kind="drafts" left-open=#false right-open=#true right-tab="lpd8"
            }
        }
        """
        try legacyKDL.write(to: kdlURL, atomically: true, encoding: .utf8)
        let migrated = WindowPlacementController(storeURL: kdlURL)
        #expect(migrated.stageShell.workspaceTab == .compose)
        #expect(!migrated.stageShell.isDestructiveEditLocked)
        var migratedShell = migrated.stageShell
        migratedShell.selectStage(.play)
        #expect(migratedShell.currentPosture.downEdgeMode == .collapsed)
        #expect(migratedShell.currentPosture.rightOpenAndTab == (true, .lpd8))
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

private extension StageLensPosture {
    var rightOpenAndTab: (Bool, RightRailTab) { (rightPeekOpen, rightTab) }
}
