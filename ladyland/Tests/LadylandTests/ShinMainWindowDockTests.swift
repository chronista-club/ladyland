// mem_1ChzXhMaeBDEY7Geg9ZjKD — S6: シン・Main Window downEdge 3モード Dock・左 Peek カタログ/Draft 棚・window.json 全レンズ姿勢永続化テスト
import AudioToolbox
import CreoUI
import Foundation
import Testing
@testable import Ladyland

@Suite("シン・Main Window Dock・左 Peek・全レンズ姿勢永続化 (S6)")
struct ShinMainWindowDockTests {
    @MainActor
    @Test("WindowPlacementController がアクティブレンズ・全レンズ別姿勢・左 Peek 幅を window.json に永続化・復元する")
    func persistsAndRestoresFullStageLensPosturesAndLeftPeekWidth() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-shin-dock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("window.json")

        do {
            let controller = WindowPlacementController(storeURL: url)
            // Compose 姿勢をカスタマイズ: 左 Catalog Peek 開 + 下部 Collapsed
            var shell = controller.stageShell
            shell.navigateLeftRail(route: "/catalog")
            shell.setDownEdgeMode(.collapsed)
            // Produce へ切り替え、右を ROTO、下部を Mini Mixer のまま維持
            shell.selectStage(.produce)
            shell.navigateRightRail(route: "/roto")
            controller.stageShell = shell
            controller.leftPeekWidth = 332
            controller.flush()
        }

        // 再起動相当: 新しい WindowPlacementController で全ステージ姿勢と左 Peek 幅が復元される
        let reloaded = WindowPlacementController(storeURL: url)
        #expect(reloaded.stageShell.workspaceTab == .produce)
        #expect(reloaded.stageShell.currentPosture.rightTab == .roto)
        #expect(reloaded.stageShell.currentPosture.rightPeekOpen)
        #expect(reloaded.stageShell.currentPosture.downEdgeMode == .miniMixer)
        #expect(reloaded.leftPeekWidth == 332)

        // Compose に戻すと、再起動前に Compose で開いていた左 Catalog Peek と Collapsed が復元される
        var switched = reloaded.stageShell
        switched.selectStage(.compose)
        #expect(switched.currentPosture.leftPeekOpen)
        #expect(switched.currentPosture.leftPeekKind == .catalog)
        #expect(switched.currentPosture.downEdgeMode == .collapsed)
    }

    @MainActor
    @Test("debugLogExpanded / assignTab の双方向同期と旧 assignTab (.jack) の後方互換保持")
    func syncsLegacyDebugLogAndAssignTabBidirectionally() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-shin-legacy-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("window.json")
        try Data(#"{"mode":"windowed","assignTab":"jack"}"#.utf8).write(to: url)

        let controller = WindowPlacementController(storeURL: url)
        #expect(controller.assignTab == .jack)
        // workspaceTab だけを変えても旧 assignTab == .jack が勝手に .track に上書きされない
        controller.workspaceTab = .edit
        controller.flush()

        let afterWorkspaceChange = WindowPlacementController(storeURL: url)
        #expect(afterWorkspaceChange.workspaceTab == .edit)
        #expect(afterWorkspaceChange.assignTab == .jack)

        // debugLogExpanded = true で右 Rail が /log に開き、assignTab = .roto で /roto へ戻る
        afterWorkspaceChange.assignTab = .roto
        afterWorkspaceChange.debugLogExpanded = true
        #expect(afterWorkspaceChange.stageShell.currentPosture.rightPeekOpen)
        #expect(afterWorkspaceChange.stageShell.currentPosture.rightTab == .log)

        afterWorkspaceChange.assignTab = .roto
        #expect(afterWorkspaceChange.stageShell.currentPosture.rightTab == .roto)
        #expect(!afterWorkspaceChange.debugLogExpanded)
    }

    @MainActor
    @Test("leftPeekWidth が最小・最大幅へクランプされ、旧 window.json からは既定幅で読める")
    func clampsLeftPeekWidthAndFallsBackForLegacyJSON() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-shin-leftwidth-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("window.json")
        try Data(#"{"mode":"fullscreen"}"#.utf8).write(to: url)

        let controller = WindowPlacementController(storeURL: url)
        #expect(controller.leftPeekWidth == CGFloat(WindowPlacementController.defaultLeftPeekWidth))

        controller.leftPeekWidth = 80
        #expect(controller.leftPeekWidth == WindowPlacementController.minLeftPeekWidth)

        controller.leftPeekWidth = 999
        #expect(controller.leftPeekWidth == WindowPlacementController.maxLeftPeekWidth)
    }

    @Test("PluginCatalogBrowserModel: 種別フィルタ・メーカー/名前検索・メーカー別ソートと挿入先解決")
    func pluginCatalogFilteringGroupingAndTargetResolution() {
        let instA = InstrumentComponent(
            name: "Lady MPE",
            manufacturer: "Chronista",
            description: AudioComponentDescription(
                componentType: kAudioUnitType_MusicDevice,
                componentSubType: 0x4c4d5045,
                componentManufacturer: 0x4348524e,
                componentFlags: 0,
                componentFlagsMask: 0
            )
        )
        let midiA = InstrumentComponent(
            name: "Chord Trigger",
            manufacturer: "Chronista",
            description: AudioComponentDescription(
                componentType: kAudioUnitType_MIDIProcessor,
                componentSubType: 0x43485244,
                componentManufacturer: 0x4348524e,
                componentFlags: 0,
                componentFlagsMask: 0
            )
        )
        let fxApple = InstrumentComponent(
            name: "AUDelay",
            manufacturer: "Apple",
            description: AudioComponentDescription(
                componentType: kAudioUnitType_Effect,
                componentSubType: 0x64656c79,
                componentManufacturer: 0x6170706c,
                componentFlags: 0,
                componentFlagsMask: 0
            )
        )

        // 1. 全種別・クエリ空 → メーカー昇順 (Apple, Chronista)
        let allSections = PluginCatalogBrowserModel.filterAndGroup(
            instruments: [instA],
            midiFX: [midiA],
            audioFX: [fxApple],
            filter: .all,
            query: "  "
        )
        #expect(allSections.map(\.manufacturer) == ["Apple", "Chronista"])
        #expect(allSections[0].items.map(\.name) == ["AUDelay"])
        #expect(allSections[1].items.count == 2)

        // 2. 種別フィルタ (.midiFX)
        let midiOnly = PluginCatalogBrowserModel.filterAndGroup(
            instruments: [instA],
            midiFX: [midiA],
            audioFX: [fxApple],
            filter: .midiFX,
            query: ""
        )
        #expect(midiOnly.count == 1)
        #expect(midiOnly[0].items.map(\.name) == ["Chord Trigger"])

        // 3. 大文字小文字無視の名前・メーカー部分一致検索
        let byQuery = PluginCatalogBrowserModel.filterAndGroup(
            instruments: [instA],
            midiFX: [midiA],
            audioFX: [fxApple],
            filter: .all,
            query: "delay"
        )
        #expect(byQuery.count == 1)
        #expect(byQuery[0].manufacturer == "Apple")

        // 4. 挿入先解決: Bus / Master フォーカス中は Audio FX はそのストリップへ、音源 / MIDI FX は選択中 Track へ解決
        #expect(
            PluginCatalogBrowserModel.resolvedDestination(
                for: .audioFX,
                activeTarget: .bus(2),
                fallbackTrackIndex: 5
            ) == .bus(2)
        )
        #expect(
            PluginCatalogBrowserModel.resolvedDestination(
                for: .audioFX,
                activeTarget: .master,
                fallbackTrackIndex: 5
            ) == .master
        )
        #expect(
            PluginCatalogBrowserModel.resolvedDestination(
                for: .instrument,
                activeTarget: .bus(2),
                fallbackTrackIndex: 5
            ) == .track(5)
        )
        #expect(
            PluginCatalogBrowserModel.resolvedDestination(
                for: .midiFX,
                activeTarget: .master,
                fallbackTrackIndex: 3
            ) == .track(3)
        )
    }

    @Test("DraftShelfSummary: Draft の直列スタック構成 (MIDI FX / Inst / Audio FX) とノブ割当数を要約する")
    func draftShelfSummaryDescribesStackComposition() {
        let nodeSnap = PluginNodeSnapshot(
            id: UUID(),
            componentType: kAudioUnitType_Effect,
            componentSubType: 0x64656c79,
            componentManufacturer: 0x6170706c,
            name: "AUDelay",
            bypassed: false,
            state: nil
        )
        let midiSnap = PluginNodeSnapshot(
            id: UUID(),
            componentType: kAudioUnitType_MIDIProcessor,
            componentSubType: 0x43485244,
            componentManufacturer: 0x4348524e,
            name: "Chord",
            bypassed: false,
            state: nil
        )
        let draft = Draft(
            id: UUID(),
            componentType: kAudioUnitType_MusicDevice,
            componentSubType: 0x4c4d5045,
            componentManufacturer: 0x4348524e,
            name: "Lady MPE",
            gain: 0.8,
            state: nil,
            knobs: [
                FaceKnobMapping(knob: 0, address: 1, name: "Cutoff")
            ],
            savedAt: Date(),
            instrumentNodeID: UUID(),
            midiFX: [midiSnap],
            audioFX: [nodeSnap, nodeSnap]
        )

        let summary = DraftShelfSummary(draft: draft)
        #expect(summary.hasInstrument)
        #expect(summary.midiFXCount == 1)
        #expect(summary.audioFXCount == 2)
        #expect(summary.mappedKnobCount == 1)
        #expect(summary.chainBadgeText == "1 MIDI · Inst · 2 FX")
    }
}
