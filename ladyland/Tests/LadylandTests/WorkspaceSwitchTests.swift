//! Workspace 切替（design/22）— Engine の丸ごと入れ替え・共有棚・Story / BPM の分離・安全柵・置き場。

import AVFoundation
import Foundation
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
            #expect(MultiSamplerWAV.defaultSamplesDirectory == WorkspacePaths.samplesDirectory(slug: "studio"))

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
            try await app.rack.load(LadyMultiSampler.catalogEntry, into: app.rack.slots[2])
            let sampler = try #require(app.rack.slots[2].audioUnit?.auAudioUnit as? LadyMultiSampler)
            #expect(sampler.samplesDirectory == WorkspacePaths.samplesDirectory(slug: "studio"))
            #expect(await app.switchWorkspace(to: "hq"))
            #expect(await app.switchWorkspace(to: "studio"))
            let restored = try #require(app.rack.slots[2].audioUnit?.auAudioUnit as? LadyMultiSampler)
            #expect(restored.samplesDirectory == WorkspacePaths.samplesDirectory(slug: "studio"))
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
