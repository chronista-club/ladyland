//! Workspace 切替（design/22）— Engine の丸ごと入れ替え・共有棚・Story / BPM の分離・安全柵・置き場。

import AVFoundation
import Foundation
import GRDB
import KeystageKit
import StoryKit
import Testing

@testable import Ladyland

@MainActor
@Suite("Workspace 切替", .serialized)
struct WorkspaceSwitchTests {
    private func withSession(_ test: @MainActor (AppState, RackDatabase, URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppState(automaticallyLoadsStarterSet: false, supportDirectory: directory)
        let database = try RackDatabase.inMemory()
        await (try app.restoreSession(from: database))?.value
        try await test(app, database, directory)
    }

    @Test("切替で旧 Workspace の AU は engine から外れ、戻ると席・BPM・Story が戻る")
    func switchTearsDownAndRestores() async throws {
        try await withSession { app, _, directory in
            #expect(app.activeWorkspace?.slug == "hq")
            #expect(app.activeWorkspaces.map(\.slug) == ["hq", "studio"])
            let seat = app.rack.slots[0]
            try await app.rack.load(LadySynth.catalogEntry, into: seat)
            let hqUnit = try #require(seat.audioUnit)
            seat.customName = "HQ Keys"
            app.setInternalBPM(96)
            app.storyController.edit { $0 = StoryDocument() }
            #expect(app.storyController.storyURL == WorkspacePaths.storyURL(slug: "hq", supportDirectory: directory))

            #expect(await app.switchWorkspace(to: "studio"))
            #expect(app.activeWorkspace?.slug == "studio")
            #expect(seat.audioUnit == nil, "studio は 0 トラック")
            #expect(hqUnit.engine == nil, "hq の AU は engine の裏で動き続けない")
            #expect(seat.customName == nil)
            #expect(app.internalBPM == 120, "BPM は Workspace ごと")
            #expect(app.storyController.storyURL == WorkspacePaths.storyURL(slug: "studio", supportDirectory: directory))
            #expect(app.storyController.document == StoryDocument.starter, "studio はクリーンな初期 Story")
            #expect(app.rack.bounceDirectory == WorkspacePaths.bouncesDirectory(slug: "studio"))
            #expect(app.workspaceSamplesDirectory == WorkspacePaths.samplesDirectory(slug: "studio"))

            #expect(await app.switchWorkspace(to: "hq"))
            #expect(app.rack.slots[0].audioUnit?.auAudioUnit is LadySynth)
            #expect(app.rack.slots[0].customName == "HQ Keys")
            #expect(app.internalBPM == 96)
            #expect(app.storyController.document == StoryDocument())
        }
    }

    @Test("棚は全 Workspace 共有 — hq で棚に入れた音色が studio の同じ席の棚に見える")
    func draftsAreSharedAfterSwitch() async throws {
        try await withSession { app, _, _ in
            let seat = app.rack.slots[3]
            try await app.rack.load(LadySynth.catalogEntry, into: seat)
            app.rack.unload(seat)
            #expect(seat.drafts.count == 1)
            #expect(await app.switchWorkspace(to: "studio"))
            #expect(app.rack.slots[3].drafts.count == 1, "共有棚")
            #expect(app.rack.slots[3].audioUnit == nil)
            #expect(await app.switchWorkspace(to: "hq"))
            #expect(app.rack.slots[3].drafts.count == 1, "往復しても棚は 1 着のまま（重複しない）")
        }
    }

    @Test("Play ロック中・録音中は切替・新規・複製・アーカイブを拒否する")
    func lockedStateRefusesChanges() async throws {
        try await withSession { app, _, _ in
            app.windowPlacement.stageShell.selectStage(.play)
            #expect(app.windowPlacement.stageShell.isDestructiveEditLocked)
            #expect(!app.canChangeWorkspace)
            #expect(await app.switchWorkspace(to: "studio") == false)
            #expect(await app.createWorkspace(named: "x") == false)
            #expect(await app.duplicateActiveWorkspace(named: "y") == false)
            #expect(await app.archiveWorkspace("studio") == false)
            #expect(app.activeWorkspace?.slug == "hq")
            #expect(app.workspaces.count == 2)
        }
    }

    @Test("新規は 0 トラックで切替、複製は席と Story を丸ごとコピーして切替")
    func createAndDuplicate() async throws {
        try await withSession { app, _, directory in
            try await app.rack.load(LadySynth.catalogEntry, into: app.rack.slots[1])
            app.rack.slots[1].customName = "Pad"
            app.storyController.edit { $0 = StoryDocument() }

            #expect(await app.duplicateActiveWorkspace(named: "hq Copy"))
            #expect(app.activeWorkspace?.slug == "hq-copy")
            #expect(app.rack.slots[1].customName == "Pad")
            #expect(app.rack.slots[1].audioUnit?.auAudioUnit is LadySynth)
            let copied = WorkspacePaths.storyURL(slug: "hq-copy", supportDirectory: directory)
            #expect(FileManager.default.fileExists(atPath: copied.path), "Story も複製")
            #expect(app.storyController.document == StoryDocument())

            #expect(await app.createWorkspace(named: "Session"))
            #expect(app.activeWorkspace?.slug == "session")
            #expect(app.rack.slots.allSatisfy { $0.audioUnit == nil })
            #expect(app.rack.slots[1].customName == nil)
        }
    }

    @Test("アーカイブ: 開いている Workspace をアーカイブすると先頭の非アーカイブへ移る・最後の 1 つは不可")
    func archiveMovesToRemaining() async throws {
        try await withSession { app, _, _ in
            #expect(await app.switchWorkspace(to: "studio"))
            #expect(app.canArchiveActiveWorkspace)
            #expect(await app.archiveWorkspace("studio"))
            #expect(app.activeWorkspace?.slug == "hq")
            #expect(app.archivedWorkspaces.map(\.slug) == ["studio"])
            #expect(!app.canArchiveActiveWorkspace, "最後の非アーカイブ")
            #expect(await app.archiveWorkspace("hq") == false)
            // アーカイブ済みも開ける → 解除で一覧へ戻る
            #expect(await app.switchWorkspace(to: "studio"))
            #expect(app.activeWorkspace?.isArchived == true)
            app.unarchiveWorkspace("studio")
            #expect(app.activeWorkspaces.map(\.slug) == ["hq", "studio"])
        }
    }

    @Test("名前変更は表示名だけ — slug・Story のパスは不変")
    func renameKeepsPaths() async throws {
        try await withSession { app, _, directory in
            app.renameWorkspace("hq", to: "Headquarters")
            #expect(app.activeWorkspace?.name == "Headquarters")
            #expect(app.activeWorkspace?.slug == "hq")
            #expect(app.storyController.storyURL == WorkspacePaths.storyURL(slug: "hq", supportDirectory: directory))
        }
    }

    @Test("ロード済みの Finger Sampler 50 には切替先 Workspace の Samples が注入される")
    func multiSamplerGetsWorkspaceSamples() async throws {
        try await withSession { app, _, _ in
            #expect(await app.switchWorkspace(to: "studio"))
            #expect(await app.loadInstrument(LadyMultiSampler.catalogEntry, into: app.rack.slots[2]))
            let sampler = try #require(app.rack.slots[2].audioUnit?.auAudioUnit as? LadyMultiSampler)
            #expect(sampler.samplesDirectory == WorkspacePaths.samplesDirectory(slug: "studio"))
            #expect(sampler.sessionsDirectory == WorkspacePaths.sessionsDirectory(slug: "studio"))
            #expect(await app.switchWorkspace(to: "hq"))
            #expect(await app.switchWorkspace(to: "studio"))
            let restored = try #require(app.rack.slots[2].audioUnit?.auAudioUnit as? LadyMultiSampler)
            #expect(restored.samplesDirectory == WorkspacePaths.samplesDirectory(slug: "studio"))
            #expect(restored.sessionsDirectory == WorkspacePaths.sessionsDirectory(slug: "studio"))
        }
    }
}

@Suite("音源フォルダ規約（design/22）")
struct WorkspaceFolderTests {
    @Test("Bounces は直下 + 全 Workspace サブフォルダを横断し、新しい順・Workspace ラベル付き")
    func bounceScanCrossesWorkspaces() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bounces-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("studio"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("hq"), withIntermediateDirectories: true)
        func touch(_ path: String, _ seconds: TimeInterval) throws {
            let url = root.appendingPathComponent(path)
            try Data([0]).write(to: url)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: seconds)], ofItemAtPath: url.path)
        }
        try touch("old-root.wav", 100)
        try touch("studio/Ladyland-Bounce-1.wav", 300)
        try touch("hq/Ladyland-Bounce-2.wav", 200)
        try touch("studio/notes.txt", 400)

        let entries = BounceScanner.scan(root)
        #expect(entries.map(\.title) == [
            "[studio] Ladyland-Bounce-1", "[hq] Ladyland-Bounce-2", "old-root",
        ])
        #expect(entries.first?.workspace == "studio")
    }

    @Test("Samples / Bounces / Story は不変 slug で分かれる")
    func pathsAreKeyedBySlug() {
        let root = URL(fileURLWithPath: "/tmp/music")
        #expect(WorkspacePaths.samplesDirectory(slug: "studio", root: root).path == "/tmp/music/Workspaces/studio/Samples")
        #expect(WorkspacePaths.sessionsDirectory(slug: "studio", root: root).path == "/tmp/music/Workspaces/studio/Sessions")
        #expect(WorkspacePaths.bouncesDirectory(slug: "hq", root: root).path == "/tmp/music/Bounces/hq")
        #expect(WorkspacePaths.storyURL(slug: "hq", supportDirectory: URL(fileURLWithPath: "/tmp/support")).path
                == "/tmp/support/stories/hq.kdl")
    }

    @Test("旧 story.kdl は archived-studio の Story へ 1 度だけ引き継ぐ（元は残す）")
    func legacyStoryMigratesOnce() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("story-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let legacy = dir.appendingPathComponent("story.kdl")
        try "legacy".write(to: legacy, atomically: true, encoding: .utf8)
        #expect(WorkspacePaths.migrateLegacyStory(supportDirectory: dir, archivedSlug: "archived-studio"))
        let target = WorkspacePaths.storyURL(slug: "archived-studio", supportDirectory: dir)
        #expect(try String(contentsOf: target, encoding: .utf8) == "legacy")
        #expect(FileManager.default.fileExists(atPath: legacy.path))
        #expect(!WorkspacePaths.migrateLegacyStory(supportDirectory: dir, archivedSlug: "archived-studio"))
    }
}

@MainActor
@Suite("Compose 左 L-Peek の整理（design/22 §UI 2）", .serialized)
struct ComposeNavPeekTests {
    private func session() async throws -> AppState {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = AppState(automaticallyLoadsStarterSet: false, supportDirectory: directory)
        await (try app.restoreSession(from: try RackDatabase.inMemory()))?.value
        return app
    }

    @Test("`+` で足した空トラックは中央キャンバスと同じく左リストに即座に出て、選択を外しても残る")
    func addedEmptyTrackAppearsAndStays() async throws {
        let app = try await session()
        try await app.rack.load(LadySynth.catalogEntry, into: app.rack.slots[0])
        let added = try #require(app.addTrack(in: .bass))
        let navIndices = app.composeNavSlots().map(\.index)
        let canvasIndices = PerformerFlowCanvasView.memberSlots(appState: app, drumFocused: false).map(\.index)
        #expect(navIndices == canvasIndices, "左リストと中央キャンバスは同じ集合")
        #expect(navIndices.contains(added.index))

        app.select(0)  // 選択を外しても explicitPart の席は残る
        #expect(app.composeNavSlots().map(\.index).contains(added.index))
        let bass = try #require(app.composeNavOutline().first { $0.part == .bass })
        #expect(bass.trackIndices == [added.index])
        #expect(bass.voices == 0, "voice バッジは稼働トラック数（空席は数えない）")
    }

    @Test("右クリック: 空トラックを外す / 棚へ保存 / トラックを空にする")
    func contextMenuActions() async throws {
        let app = try await session()
        let empty = try #require(app.addTrack(in: .guitar))
        app.select(1)
        app.removeEmptyTrack(empty)
        #expect(empty.explicitPart == nil)
        #expect(!app.composeNavSlots().map(\.index).contains(empty.index))

        let seat = app.rack.slots[5]
        try await app.rack.load(LadySynth.catalogEntry, into: seat)
        seat.customName = "Lead"
        seat.explicitPart = .kbd
        app.saveToDraftShelf(seat)
        #expect(seat.drafts.count == 1)
        #expect(seat.audioUnit != nil, "棚へ保存しても席は鳴り続ける")

        app.clearTrack(seat)
        #expect(seat.audioUnit == nil)
        #expect(seat.customName == nil)
        #expect(seat.explicitPart == nil)
        #expect(seat.drafts.count == 2, "外したスタックも棚に残る")
        app.select(0)
        #expect(!app.composeNavSlots().map(\.index).contains(seat.index))
    }

    @Test(".lldata の既定ファイル名に Workspace の slug が入る")
    func lldataFileNameIncludesWorkspace() {
        let date = Date(timeIntervalSince1970: 0)
        #expect(LlDataSnapshot.fileName(for: date, workspace: "studio").hasPrefix("lldata-snapshot-studio-"))
        #expect(LlDataSnapshot.fileName(for: date).hasPrefix("lldata-snapshot-19"))
    }
}

/// Santa R1 F1: 旧 `trackCount < 64` の Workspace を開いても、高 index 席の共有棚（draft・FX・blob）が消えない
@MainActor
@Suite("旧トラック総数の Workspace と共有棚（Santa R1 F1）", .serialized)
struct LegacyTrackCountWorkspaceTests {
    @Test("trackCount = 8 の v17 DB → v18: 旧 Drum 席は archived-studio の drumSlot、hq の slot 20 / 64 の共有棚は往復しても無傷")
    func legacyTrackCountKeepsSharedDrafts() async throws {
        TestAudioFXAU.register()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("ladyland.sqlite")
        do {
            let queue = try DatabaseQueue(path: url.path)
            try RackDatabase.migrator.migrate(queue, upTo: "v17-drum-orbits")
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO rackState (id, trackCount, selected) VALUES (1, 8, 0)")
                // 旧 Drum 席 = index 8（= 旧トラック総数）。空席 + 名前 + 棚 1 着
                try db.execute(sql: """
                    INSERT INTO slot (slotIndex, componentType, componentSubType, componentManufacturer, name, gain, customName)
                    VALUES (8, 0, 0, 0, '', 0.8, 'Old Drums')
                    """)
                try db.execute(sql: "INSERT INTO blob (hash, data, byteCount) VALUES ('h-old', x'0A', 1)")
                try db.execute(sql: """
                    INSERT INTO draft (id, slotIndex, componentType, componentSubType, componentManufacturer, name, gain,
                                       stateHash, savedAt)
                    VALUES ('OLD-DRUM-DRAFT', 8, 0, 0, 0, 'Old kit', 0.5, 'h-old', '2026-01-01 00:00:00.000')
                    """)
            }
        }

        let db = try RackDatabase(path: url)
        let app = AppState(automaticallyLoadsStarterSet: false, supportDirectory: directory)
        await (try app.restoreSession(from: db))?.value
        #expect(app.activeWorkspace?.slug == "hq")
        #expect(app.rack.drumSlot.drafts.map(\.name) == ["Old kit"], "旧 Drum 席の棚は正規の Drum 席（64）へ")

        // hq の slot 20 と Drum 席に、FX 付きスタックを棚へ入れる
        for seat in [app.rack.slots[20], app.rack.drumSlot] {
            try await app.rack.load(LadySynth.catalogEntry, into: seat)
            _ = try await app.rack.insertAudioFX(TestAudioFXAU.gainComponent, into: seat)
            app.rack.unload(seat)
        }
        #expect(app.rack.slots[20].drafts.count == 1)
        #expect(app.rack.drumSlot.drafts.count == 2)

        #expect(await app.switchWorkspace(to: "archived-studio"))
        #expect(app.rack.drumSlot.customName == "Old Drums", "旧 Drum 席は archived-studio の drumSlot として戻る")
        #expect(app.rack.slots[8].customName == nil, "旧 Drum 席が Track 9 に化けない")
        #expect(app.rack.slots[20].drafts.count == 1, "高 index 席の共有棚も見える")

        #expect(await app.switchWorkspace(to: "hq"))
        let seat20 = try #require(app.rack.slots[20].drafts.first)
        #expect(seat20.audioFX?.count == 1, "共有棚の FX チェーンが残る")
        #expect(seat20.state != nil, "共有棚の音色 blob が残る")
        #expect(app.rack.drumSlot.drafts.count == 2)
        #expect(app.rack.drumSlot.drafts.allSatisfy { $0.state != nil })
        #expect(try db.collectGarbage() == 0)
    }

    @Test("load は trackCount < 64 の Workspace の Drum 席を正規の 64 へ寄せ、trackCount = 64 で返す")
    func loadNormalizesLegacyDrumSeat() throws {
        let db = try RackDatabase.inMemory()
        var legacy = RackSnapshot(slots: [
            SlotSnapshot(index: 2, componentType: 0, componentSubType: 0, componentManufacturer: 0,
                         name: "", gain: 0.8, state: nil, knobs: nil),
            SlotSnapshot(index: 8, componentType: 0, componentSubType: 0, componentManufacturer: 0,
                         name: "", gain: 0.6, state: nil, knobs: nil),
        ], selected: 2)
        legacy.slots[0].customName = "Keys"
        legacy.slots[1].customName = "Drums"
        legacy.trackCount = 8
        try db.save(legacy, includeBlobs: false)
        let loaded = try #require(try db.load())
        #expect(loaded.trackCount == 64)
        #expect(loaded.slots.first { $0.index == 64 }?.customName == "Drums")
        #expect(loaded.slots.first { $0.index == 2 }?.customName == "Keys")
        #expect(!loaded.slots.contains { $0.index == 8 })
    }

    @Test("rack.json（trackCount 8）の取り込みも Drum 席と棚を正規座標へ寄せる")
    func legacyImportNormalizesDrumSeat() throws {
        let legacyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-legacy-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: legacyURL) }
        var drum = SlotSnapshot(index: 8, componentType: 0, componentSubType: 0, componentManufacturer: 0,
                                name: "", gain: 0.8, state: nil, knobs: nil)
        drum.drafts = [Draft(id: UUID(), componentType: 1, componentSubType: 2, componentManufacturer: 3,
                             name: "Kit", gain: 0.5, state: Data("k".utf8), knobs: nil,
                             savedAt: Date(timeIntervalSince1970: 1_800_000_000))]
        var legacy = RackSnapshot(slots: [drum], selected: 0)
        legacy.trackCount = 8
        try RackStore.save(legacy, to: legacyURL)
        let db = try RackDatabase.inMemory()
        #expect(try db.importLegacyIfNeeded(from: legacyURL))
        let loaded = try #require(try db.load())
        #expect(loaded.trackCount == 64)
        #expect(loaded.slots.first { $0.index == 64 }?.drafts?.first?.name == "Kit")
    }
}

/// Santa R1 F2: 非同期ロードの途中で Workspace を切り替えても、旧 Workspace 向けの AU が切替先の席に装着されない
@MainActor
@Suite("切替と非同期ロードの世代ガード（Santa R1 F2）", .serialized)
struct WorkspaceGenerationGuardTests {
    private func session() async throws -> AppState {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = AppState(automaticallyLoadsStarterSet: false, supportDirectory: directory)
        await (try app.restoreSession(from: try RackDatabase.inMemory()))?.value
        return app
    }

    @Test("切替は世代を進める")
    func switchBumpsGeneration() async throws {
        let app = try await session()
        let before = app.workspaceGeneration
        #expect(await app.switchWorkspace(to: "studio"))
        #expect(app.workspaceGeneration > before)
    }

    @Test("音源ロード中に切り替えると、ロードは捨てられ切替先の席は空のまま・保存もされない")
    func instrumentLoadAcrossSwitchIsDropped() async throws {
        let app = try await session()
        let seat = app.rack.slots[0]
        let loading = Task { await app.loadInstrument(LadySynth.catalogEntry, into: seat) }
        await Task.yield()
        #expect(await app.switchWorkspace(to: "studio"))
        let loaded = await loading.value
        // どの時点でロードが終わっても: studio の席には載らない
        #expect(seat.audioUnit == nil, "studio の席に hq 向けの AU が載らない")
        #expect(app.rack.snapshot().slots.allSatisfy { $0.componentType == 0 })
        // 切替前に終わったロードは hq のもの（hq に保存されて戻る）。切替をまたいだロードは捨てられる
        #expect(await app.switchWorkspace(to: "hq"))
        #expect((app.rack.slots[0].audioUnit != nil) == loaded)
    }

    @Test("ラック: 丸ごと入れ替えの最中に終わったロード / FX 挿入は装着せず CancellationError")
    func rackRefusesStaleInstall() async throws {
        TestAudioFXAU.register()
        let rack = InstrumentRack()
        let generation = rack.contentGeneration
        var clean = RackSnapshot(slots: [], selected: 0)
        clean.trackCount = 64
        await rack.restore(from: clean, replacingAllSlots: true)
        #expect(rack.contentGeneration != generation)
        await #expect(throws: CancellationError.self) {
            try await rack.load(LadySynth.catalogEntry, into: rack.slots[1], expectingGeneration: generation)
        }
        await #expect(throws: CancellationError.self) {
            _ = try await rack.insertAudioFX(
                TestAudioFXAU.gainComponent, into: rack.slots[1], at: nil, expectingGeneration: generation)
        }
        #expect(rack.slots[1].allNodes.isEmpty)
    }
}

/// Santa R1 F3: グローバル設定（Keystage・appSettings 列）が切替・単体保存で初期値 / NULL に潰れない
@MainActor
@Suite("グローバル設定の保持（Santa R1 F3）", .serialized)
struct GlobalSettingsPreservationTests {
    @Test("Keystage 未接続のまま Workspace を切り替えても、保存済みの ARP / CHORD 設定が初期値で上書きされない")
    func keystageSurvivesSwitchWithoutDevice() async throws {
        let db = try RackDatabase.inMemory()
        var saved = KeystageSettings()
        saved.arpMode = 5
        saved.arpLatch = !saved.arpLatch
        let json = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        var seed = RackSnapshot(slots: [], selected: 0)
        seed.trackCount = 64
        seed.keystage = json
        try db.save(seed, includeBlobs: false)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = AppState(automaticallyLoadsStarterSet: false, supportDirectory: directory)
        await (try app.restoreSession(from: db))?.value
        #expect(await app.switchWorkspace(to: "studio"))
        let stored = try #require(try db.load()?.keystage)
        #expect(try JSONDecoder().decode(KeystageSettings.self, from: Data(stored.utf8)) == saved)

        // 設定を変えたら新しい値が保存される
        var changed = saved
        changed.arpMode = 1
        app.keystageSettings = changed
        app.saveRack(refresh: .none, synchronous: true)
        let after = try #require(try db.load()?.keystage)
        #expect(try JSONDecoder().decode(KeystageSettings.self, from: Data(after.utf8)) == changed)
    }

    @Test("RackDatabase 単体の保存で nil のグローバル列は既存の appSettings を NULL で潰さない")
    func nilGlobalsDoNotEraseAppSettings() throws {
        let db = try RackDatabase.inMemory()
        var first = RackSnapshot(slots: [], selected: 0)
        first.theme = "sora/light"
        first.ledFeedback = false
        first.pedalMode = "hold"
        first.pedalInverted = true
        first.keystage = "{\"k\":1}"
        first.rotoColors = "{\"c\":1}"
        try db.save(first, includeBlobs: false)
        try db.save(RackSnapshot(slots: [], selected: 0), includeBlobs: false)
        let loaded = try #require(try db.load())
        #expect(loaded.theme == "sora/light")
        #expect(loaded.ledFeedback == false)
        #expect(loaded.pedalMode == "hold")
        #expect(loaded.pedalInverted == true)
        #expect(loaded.keystage == "{\"k\":1}")
        #expect(loaded.rotoColors == "{\"c\":1}")
    }
}

/// Santa R1 F4: Compose 左リストの整理操作と切替境界の後始末
@MainActor
@Suite("Compose 整理操作と切替境界（Santa R1 F4）", .serialized)
struct ComposeCleanupAndBoundaryTests {
    private func session() async throws -> (AppState, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = AppState(automaticallyLoadsStarterSet: false, supportDirectory: directory)
        await (try app.restoreSession(from: try RackDatabase.inMemory()))?.value
        return (app, directory)
    }

    @Test("名前付きの空トラックも「空トラックを外す」でリストから消え、ドラムの演奏先も外れる")
    func removeEmptyNamedDrumTrack() async throws {
        let (app, _) = try await session()
        let seat = try #require(app.addTrack(in: .drums))
        seat.customName = "Kick"
        #expect(app.lastDrumTrackIndex == seat.index)
        app.select(seat.index == 0 ? 1 : 0)
        app.removeEmptyTrack(seat)
        #expect(seat.customName == nil)
        #expect(seat.explicitPart == nil)
        #expect(app.lastDrumTrackIndex == nil, "消した席をドラムの演奏先に残さない")
        #expect(!app.composeNavSlots().map(\.index).contains(seat.index))
    }

    @Test("トラックを空にするとドラムの演奏先からも外れる")
    func clearTrackForgetsDrumTarget() async throws {
        let (app, _) = try await session()
        let seat = try #require(app.addTrack(in: .drums))
        try await app.rack.load(LadySampler.catalogEntry, into: seat)
        #expect(app.lastDrumTrackIndex == seat.index)
        app.clearTrack(seat)
        #expect(app.lastDrumTrackIndex == nil)
    }

    @Test("存在しない Workspace への切替は false を返し、元の Workspace で続行できる")
    func failedChangeReturnsFalse() async throws {
        let (app, _) = try await session()
        #expect(await app.switchWorkspace(to: "no-such-workspace") == false)
        #expect(app.activeWorkspace?.slug == "hq")
    }

    @Test("切替で Master フォーカスを解く")
    func switchClearsMasterFocus() async throws {
        let (app, _) = try await session()
        app.isMasterStripFocused = true
        #expect(await app.switchWorkspace(to: "studio"))
        #expect(!app.isMasterStripFocused)
    }

    @Test("切替先の Story が壊れていても、前の Workspace の Story を引きずらない")
    func brokenStoryDoesNotLeakPreviousDocument() async throws {
        let (app, directory) = try await session()
        app.storyController.edit { $0 = StoryDocument() }
        let broken = WorkspacePaths.storyURL(slug: "studio", supportDirectory: directory)
        try FileManager.default.createDirectory(at: broken.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "pattern {{{ not kdl".write(to: broken, atomically: true, encoding: .utf8)
        #expect(await app.switchWorkspace(to: "studio"))
        #expect(app.storyController.document != StoryDocument(), "hq の Story が残っていない")
        #expect(app.storyController.document == StoryDocument.starter)
    }
}

/// Santa R2: 共有棚の保全（生成失敗・draft 着替え中の切替）・.lldata 適用中の切替・Compose の選択・出力デバイス
@MainActor
@Suite("Santa R2 回帰", .serialized)
struct SantaRound2Tests {
    private func session(_ db: RackDatabase? = nil) async throws -> (AppState, RackDatabase) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = AppState(automaticallyLoadsStarterSet: false, supportDirectory: directory)
        let database = try db ?? RackDatabase.inMemory()
        await (try app.restoreSession(from: database))?.value
        return (app, database)
    }

    private static let missingAU = (type: UInt32(0x6175_6D75), sub: UInt32(0x7A7A_7A7A), mfr: UInt32(0x7A7A_7A7A))

    private func shelfDraft(_ name: String) -> Draft {
        Draft(id: UUID(), componentType: 0, componentSubType: 0, componentManufacturer: 0,
              name: name, gain: 0.5, state: Data(name.utf8), knobs: nil,
              savedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    // MARK: R2-1

    @Test("R2-1: 生成に失敗する外部 AU の席でも、共有棚と席の属性は復元される（Track・Drum）")
    func failedInstrumentKeepsSharedDrafts() async throws {
        let rack = InstrumentRack()
        var seat = SlotSnapshot(index: 0, componentType: Self.missingAU.type, componentSubType: Self.missingAU.sub,
                                componentManufacturer: Self.missingAU.mfr, name: "Missing", gain: 0.4,
                                state: nil, knobs: nil)
        seat.customName = "Lead"
        seat.drafts = [shelfDraft("keep-track")]
        var drum = seat
        drum.index = 64
        drum.drafts = [shelfDraft("keep-drum")]
        var snapshot = RackSnapshot(slots: [seat, drum], selected: 0)
        snapshot.trackCount = 64
        await rack.restore(from: snapshot, replacingAllSlots: true)
        #expect(rack.slots[0].audioUnit == nil)
        #expect(rack.slots[0].drafts.map(\.name) == ["keep-track"])
        #expect(rack.slots[0].customName == "Lead")
        #expect(rack.drumSlot.drafts.map(\.name) == ["keep-drum"])
        #expect(rack.snapshot().slots.flatMap { $0.drafts ?? [] }.count == 2, "次の保存で共有棚を消さない")
    }

    // MARK: R2-2

    @Test("R2-2: 生成に失敗する draft を着ようとしても、棚と今の席は無傷（先に壊さない）")
    func failedDraftActivationKeepsShelfAndSeat() async throws {
        let rack = InstrumentRack()
        let seat = rack.slots[0]
        try await rack.load(LadySynth.catalogEntry, into: seat)
        let unit = try #require(seat.audioUnit)
        // 生成できない音源の draft を棚に置く（席を空にして棚だけ復元）
        var broken = shelfDraft("broken")
        broken.componentType = Self.missingAU.type
        broken.componentSubType = Self.missingAU.sub
        broken.componentManufacturer = Self.missingAU.mfr
        var shelfOnly = seat.snapshot()!
        shelfOnly.drafts = [broken]
        seat.applySnapshot(shelfOnly)
        await rack.activateDraft(withID: broken.id, on: seat)
        #expect(seat.audioUnit === unit, "今の席は壊されない")
        #expect(seat.drafts.map(\.id) == [broken.id], "棚から消えない")
    }

    @Test("R2-2: draft 着替え中に切り替えても、棚の音色は消えず切替先にも載らない")
    func draftActivationAcrossSwitch() async throws {
        let (app, _) = try await session()
        let seat = app.rack.slots[0]
        try await app.rack.load(LadySynth.catalogEntry, into: seat)
        app.rack.unload(seat)
        let draft = try #require(seat.drafts.first)
        app.activateDraft(draft, on: seat)
        await Task.yield()
        #expect(await app.switchWorkspace(to: "studio"))
        try await Task.sleep(for: .milliseconds(300))
        #expect(seat.audioUnit == nil, "studio の席に載らない")
        #expect(await app.switchWorkspace(to: "hq"))
        let worn = app.rack.slots[0].audioUnit != nil ? 1 : 0
        #expect(worn + app.rack.slots[0].drafts.count == 1, "音色は hq の席か棚のどちらかに必ず残る")
    }

    // MARK: R2-3

    @Test("R2-3: .lldata 適用中は Workspace を切り替えられない")
    func lldataApplyBlocksSwitch() async throws {
        let (app, _) = try await session()
        var seat = SlotSnapshot(index: 2, componentType: 0, componentSubType: 0, componentManufacturer: 0,
                                name: "", gain: 0.5, state: nil, knobs: nil)
        seat.customName = "From lldata"
        var rackSnap = RackSnapshot(slots: [seat], selected: 2)
        rackSnap.trackCount = 64
        let text = LlDataSnapshot.export(rackSnap, at: Date(), includeBlobs: false)
        let snapshot = try LlDataSnapshot.import(text)
        app.applySnapshot(snapshot, slotIndices: [2], includeGlobals: false)
        #expect(app.isApplyingSnapshot)
        #expect(!app.canChangeWorkspace)
        #expect(await app.switchWorkspace(to: "studio") == false)
        while app.isApplyingSnapshot { try await Task.sleep(for: .milliseconds(10)) }
        #expect(app.rack.slots[2].customName == "From lldata")
        #expect(app.activeWorkspace?.slug == "hq")
    }

    @Test("R2-3: 世代が変わった部分復元はラックに装着しない")
    func partialRestoreRespectsGeneration() async throws {
        let rack = InstrumentRack()
        let stale = rack.contentGeneration
        var clean = RackSnapshot(slots: [], selected: 0)
        clean.trackCount = 64
        await rack.restore(from: clean, replacingAllSlots: true)
        var seat = SlotSnapshot(index: 3, componentType: 0, componentSubType: 0, componentManufacturer: 0,
                                name: "", gain: 0.5, state: nil, knobs: nil)
        seat.customName = "stale"
        var partial = RackSnapshot(slots: [seat], selected: 3)
        partial.trackCount = 64
        await rack.restore(from: partial, resetGlobals: false, expectingGeneration: stale)
        #expect(rack.slots[3].customName == nil)
    }

    // MARK: R2-4

    @Test("R2-4: クリーンな Workspace は本当に 0 トラックで開く（空の T1 を出さない）")
    func cleanWorkspaceShowsNoTracks() async throws {
        let (app, _) = try await session()
        #expect(app.composeNavSlots().isEmpty)
        #expect(await app.switchWorkspace(to: "studio"))
        #expect(app.composeNavSlots().isEmpty)
    }

    @Test("R2-4: `+` 直後の選択のまま「空トラックを外す」→ リストから消える（0 トラック・残トラックあり）")
    func removeJustAddedTrack() async throws {
        let (app, _) = try await session()
        let only = try #require(app.addTrack(in: .guitar))
        app.removeEmptyTrack(only)
        #expect(app.composeNavSlots().isEmpty, "0 トラックへ戻る")

        let keep = try #require(app.addTrack(in: .bass))
        let added = try #require(app.addTrack(in: .guitar))
        app.removeEmptyTrack(added)
        #expect(app.composeNavSlots().map(\.index) == [keep.index], "残った可視トラックへ選択が移る")

        let drum = try #require(app.addTrack(in: .drums))
        app.removeEmptyTrack(drum)
        #expect(app.composeNavSlots().map(\.index) == [keep.index])
    }

    @Test("R2-4: `+` 直後の選択のまま「トラックを空にする」→ リストから消える")
    func clearJustAddedTrack() async throws {
        let (app, _) = try await session()
        let seat = try #require(app.addTrack(in: .kbd))
        #expect(await app.loadInstrument(LadySynth.catalogEntry, into: seat))
        app.clearTrack(seat)
        #expect(app.composeNavSlots().isEmpty)
    }

    // MARK: R2-5

    @Test("R2-5: 未接続の出力デバイスを保存した Workspace を開いて閉じても、保存 UID は消えない")
    func missingOutputDeviceUIDSurvives() async throws {
        let db = try RackDatabase.inMemory()
        var seed = RackSnapshot(slots: [], selected: 0)
        seed.trackCount = 64
        seed.outputDeviceUID = "ghost-interface-uid"
        try db.save(seed, includeBlobs: false)
        let (app, _) = try await session(db)
        #expect(app.rack.snapshot().outputDeviceUID == "ghost-interface-uid")
        #expect(await app.switchWorkspace(to: "studio"))
        #expect(await app.switchWorkspace(to: "hq"))
        #expect(try db.load()?.outputDeviceUID == "ghost-interface-uid")
        #expect(app.rack.snapshot().outputDeviceUID == "ghost-interface-uid")
    }
}
