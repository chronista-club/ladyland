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

    @Test("5動詞ステージごとに右 Peek と downEdge モードが独立して記憶・復元され、Rail で入ったステージは自分の L-Peek を開く")
    func perStagePosturePersistenceAcrossSwitches() {
        var state = ShinStageShellState()

        // Compose で左 Catalog Peek を開き、右を ROTO に切り替え、下部を Collapsed にする
        state.navigateLeftRail(route: "/catalog")
        state.navigateRightRail(route: "/roto")
        state.setDownEdgeMode(.collapsed)
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekTarget == .tool(.catalog))
        #expect(state.currentPosture.rightTab == .roto)
        #expect(state.currentPosture.downEdgeMode == .collapsed)

        // Play へ移ると右 Peek 閉じ・Tiles・ロック有効。左はクリックした Play 自身の L-Peek が開く（VP 方式）
        state.navigateLeftRail(route: "/play")
        #expect(state.workspaceTab == .play)
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekTarget == .stage)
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

        // Compose に戻ると右 ROTO・Collapsed は復元され、左は Compose 自身の L-Peek が開く
        state.navigateLeftRail(route: "/compose")
        #expect(state.workspaceTab == .compose)
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekTarget == .stage)
        #expect(state.currentPosture.leftPeekKind == .catalog)
        #expect(state.currentPosture.rightPeekOpen)
        #expect(state.currentPosture.rightTab == .roto)
        #expect(state.currentPosture.downEdgeMode == .collapsed)

        // 既に Compose の L-Peek を出している状態で /compose をもう一度押すと畳まれる
        state.navigateLeftRail(route: "/compose")
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(state.leftPathname == "/compose")
    }

    @Test("PL-4 Pseudo-route: 左 Rail は VP 方式（押したアイコンが自分の L-Peek を開き、再押下で畳む）、右 Rail は開閉トグル")
    func leftAndRightRailPseudoRouteNavigation() {
        var state = ShinStageShellState()
        #expect(state.leftPathname == "/compose")
        #expect(state.rightPathname == "/strip")

        // 別ステージ (/mix) を押すと workspaceTab が切り替わり、Mix 自身の L-Peek が開く
        state.navigateLeftRail(route: "/mix")
        #expect(state.workspaceTab == .mix)
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekTarget == .stage)
        #expect(state.leftPathname == "/mix")

        // ツール Rail (/drafts) を押すとステージは変えずに Drafts を出し、同じ /drafts をもう一度押すと畳まれる
        state.navigateLeftRail(route: "/drafts")
        #expect(state.workspaceTab == .mix)
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekTarget == .tool(.drafts))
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

    @Test("同じステージのアイコン: ツール表示中ならステージ L-Peek へ切替、ステージ表示中なら畳む、畳まれていれば開く")
    func sameStageIconCyclesBetweenToolStageAndCollapsed() {
        var state = ShinStageShellState()
        // 既定: Compose・L-Peek 畳み
        #expect(!state.currentPosture.leftPeekOpen)

        // 畳まれている → 現ステージの L-Peek を開く
        state.navigateLeftRail(route: "/compose")
        #expect(state.workspaceTab == .compose)
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekTarget == .stage)
        #expect(state.leftPathname == "/compose")

        // Catalog を出す（ステージは Compose のまま）
        state.navigateLeftRail(route: "/catalog")
        #expect(state.workspaceTab == .compose)
        #expect(state.currentPosture.leftPeekTarget == .tool(.catalog))
        #expect(state.leftPathname == "/catalog")

        // ツール表示中に /compose → 畳まずに Compose の L-Peek へ戻る
        state.navigateLeftRail(route: "/compose")
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekTarget == .stage)
        #expect(state.leftPathname == "/compose")
        // 最後に使ったツールは覚えている
        #expect(state.currentPosture.leftPeekKind == .catalog)

        // ステージ表示中に /compose → 畳む
        state.navigateLeftRail(route: "/compose")
        #expect(!state.currentPosture.leftPeekOpen)
        #expect(state.leftPathname == "/compose")

        // Catalog 表示中に /drafts → 畳まずに Drafts へ差し替え
        state.navigateLeftRail(route: "/catalog")
        state.navigateLeftRail(route: "/drafts")
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekTarget == .tool(.drafts))

        // ステージ L-Peek 表示中に /catalog → Catalog へ差し替え（畳まない）
        state.navigateLeftRail(route: "/compose")
        #expect(state.currentPosture.leftPeekTarget == .stage)
        state.navigateLeftRail(route: "/catalog")
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekTarget == .tool(.catalog))

        // 未知の route は何もしない
        let before = state
        state.navigateLeftRail(route: "/unknown")
        #expect(state == before)
    }

    @Test("別ステージへ Rail で入ると、そのステージで畳んでいた／ツールを出していた姿勢に関わらずステージ L-Peek が開く")
    func switchingStageAlwaysOpensDestinationStagePeek() {
        var state = ShinStageShellState()
        state.navigateLeftRail(route: "/play")
        state.navigateLeftRail(route: "/drafts")          // Play で Drafts を出す
        #expect(state.currentPosture.leftPeekTarget == .tool(.drafts))
        state.navigateLeftRail(route: "/mix")
        state.navigateLeftRail(route: "/play")
        #expect(state.workspaceTab == .play)
        #expect(state.currentPosture.leftPeekOpen)
        #expect(state.currentPosture.leftPeekTarget == .stage)
        #expect(state.leftPathname == "/play")

        // setLeftPeekOpen(false)（L-Peek の折りたたみボタン）で畳むと Rail は Play を点灯したまま
        state.setLeftPeekOpen(false)
        #expect(state.leftPathname == "/play")

        // プログラム的な selectStage はステージの保存姿勢をそのまま復元する（L-Peek を勝手に開かない）
        state.selectStage(.edit)
        #expect(!state.currentPosture.leftPeekOpen)
    }

    @Test("StageLensPosture は旧 JSON（leftPeekShowsStage 欠落）を読めて、新フィールドも往復する")
    func stageLensPostureJSONBackwardCompatibility() throws {
        let legacy = #"{"leftPeekOpen":true,"leftPeekKind":"drafts","rightPeekOpen":false,"rightTab":"roto","downEdgeMode":"tiles"}"#
        let decoded = try JSONDecoder().decode(StageLensPosture.self, from: Data(legacy.utf8))
        #expect(decoded.leftPeekOpen)
        #expect(decoded.leftPeekTarget == .tool(.drafts))
        #expect(decoded.rightTab == .roto)

        var posture = StageLensPosture.defaultPosture(for: .mix)
        #expect(posture.leftPeekTarget == .stage)
        posture.leftPeekOpen = true
        let data = try JSONEncoder().encode(posture)
        let restored = try JSONDecoder().decode(StageLensPosture.self, from: data)
        #expect(restored == posture)
        #expect(restored.leftPeekTarget == .stage)
    }

    @Test("LeftPeekTarget の保存値は stage / catalog / drafts で往復し、未知の値は nil")
    func leftPeekTargetSavedRawValues() {
        #expect(LeftPeekTarget.stage.savedRawValue == "stage")
        #expect(LeftPeekTarget.tool(.catalog).savedRawValue == "catalog")
        #expect(LeftPeekTarget.tool(.drafts).savedRawValue == "drafts")
        for target in [LeftPeekTarget.stage, .tool(.catalog), .tool(.drafts)] {
            #expect(LeftPeekTarget(savedRawValue: target.savedRawValue) == target)
        }
        #expect(LeftPeekTarget(savedRawValue: "mixer") == nil)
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
        // left-target 欠落の旧データは「ツール（left-kind）」として読む
        #expect(migratedShell.currentPosture.leftPeekTarget == .tool(.drafts))
    }

    @MainActor
    @Test("window.kdl の left-target は stage / ツールを往復し、欠落・未知値でもクラッシュせず姿勢を落とさない")
    func windowKDLLeftTargetRoundTripAndFailOpen() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-left-target-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("window.kdl")

        var prefs = WindowPreferences(mode: .windowed)
        prefs.stagePostures = [
            "mix": StageLensPosture(
                leftPeekOpen: true, leftPeekKind: .drafts, leftPeekShowsStage: true,
                rightPeekOpen: false, rightTab: .strip, downEdgeMode: .tiles),
            "compose": StageLensPosture(
                leftPeekOpen: true, leftPeekKind: .catalog, leftPeekShowsStage: false,
                rightPeekOpen: true, rightTab: .strip, downEdgeMode: .tiles),
        ]
        try WindowStore.save(prefs, to: url)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("left-target=\"stage\""))
        #expect(text.contains("left-target=\"catalog\""))
        // 旧版が読む left-kind も書き続ける（最後に使ったツール）
        #expect(text.contains("left-kind=\"drafts\""))
        let loaded = WindowStore.load(from: url)
        #expect(loaded == prefs)
        #expect(loaded?.stagePostures?["mix"]?.leftPeekTarget == .stage)
        #expect(loaded?.stagePostures?["mix"]?.leftPeekKind == .drafts)
        #expect(loaded?.stagePostures?["compose"]?.leftPeekTarget == .tool(.catalog))

        // 未知の left-target は姿勢を捨てずにステージ L-Peek として読む（fail-open）
        let odd = """
        window mode="windowed" workspace-tab="edit" {
            postures {
                posture "edit" down-edge="tiles" left-kind="catalog" left-open=#true left-target="hologram" right-open=#false right-tab="strip"
            }
        }
        """
        try odd.write(to: url, atomically: true, encoding: .utf8)
        let oddLoaded = WindowStore.load(from: url)
        #expect(oddLoaded?.stagePostures?["edit"]?.leftPeekOpen == true)
        #expect(oddLoaded?.stagePostures?["edit"]?.leftPeekTarget == .stage)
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
