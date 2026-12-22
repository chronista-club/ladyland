//! マルチ Workspace（design/22・v18-workspaces）の永続化テスト。
//!
//! 守りたい不変条件:
//!   - v17 → v18: 既存の 1 作業場は archived-studio へ無傷で退避し、hq / studio は 0 トラック、アクティブは hq
//!   - 空 DB: hq（アクティブ）/ studio が出来るが load() は nil のまま（初回起動のスターター投入の合図を壊さない）
//!   - blob GC は全 Workspace（アーカイブ済み含む）+ 共有棚の参照和集合 — 非アクティブの音色を誤回収しない
//!   - 棚（draft）は全 Workspace 共有。軽い保存の pluginNode 置換が他 Workspace・共有棚の FX チェーンを消さない
//!   - 複製は blob を共有（容量増ゼロ）、名前変更は id / slug 不変、最後の非アーカイブはアーカイブ不可

import Foundation
import GRDB
import Testing

@testable import Ladyland

@Suite("マルチ Workspace（v18）")
struct WorkspaceDatabaseTests {
    private func slot(index: Int, name: String, state: Data? = nil, drafts: [Draft]? = nil) -> SlotSnapshot {
        SlotSnapshot(
            index: index, componentType: 1635085685, componentSubType: 100,
            componentManufacturer: 1263553842, name: name, gain: 0.7, state: state,
            knobs: nil, drafts: drafts)
    }

    private func node(_ name: String, state: Data?) -> PluginNodeSnapshot {
        PluginNodeSnapshot(
            id: UUID(), componentType: 1635083896, componentSubType: 200,
            componentManufacturer: 1263553842, name: name, bypassed: nil, state: state)
    }

    private func draft(_ name: String, state: Data?, audioFX: [PluginNodeSnapshot]? = nil) -> Draft {
        var d = Draft(
            id: UUID(), componentType: 1635085685, componentSubType: 100,
            componentManufacturer: 1263553842, name: name, gain: 0.5, state: state,
            knobs: nil, savedAt: Date(timeIntervalSince1970: 1_800_000_000))
        d.audioFX = audioFX
        return d
    }

    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-ws-\(UUID().uuidString)/ladyland.sqlite")
    }

    // MARK: - 移行

    @Test("v17 → v18: 既存の作業場は archived-studio へ無傷で退避、hq / studio は 0 トラック、アクティブは hq")
    func upgradeMovesLegacyRackToArchivedStudio() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        // v17 までのスキーマに旧データ（37 トラック環境の縮図）を直接書く
        do {
            let queue = try DatabaseQueue(path: url.path)
            try RackDatabase.migrator.migrate(queue, upTo: "v17-drum-orbits")
            try queue.write { db in
                try db.execute(sql: "INSERT INTO blob (hash, data, byteCount) VALUES ('h-slot', x'01', 1), ('h-fx', x'02', 1), ('h-draft', x'03', 1), ('h-dfx', x'04', 1)")
                try db.execute(sql: """
                    INSERT INTO rackState (id, trackCount, selected, outputDeviceUID, keyRoot, keyScale, ledFeedback,
                                           theme, tempoSync, masterGain, drumOrbits, pedalMode)
                    VALUES (1, 64, 5, 'l6max-uid', 7, 'minor', 0, 'sora/light', 0, 0.9, '{"documents":[]}', 'hold')
                    """)
                try db.execute(sql: """
                    INSERT INTO slot (slotIndex, componentType, componentSubType, componentManufacturer, name, gain,
                                      stateHash, customName, part)
                    VALUES (5, 1, 2, 3, 'Gadget', 0.6, 'h-slot', 'Lead', 'kbd')
                    """)
                try db.execute(sql: "INSERT INTO bus (busIndex, customName, gain) VALUES (2, 'Verb', 0.5)")
                try db.execute(sql: """
                    INSERT INTO draft (id, slotIndex, componentType, componentSubType, componentManufacturer, name, gain,
                                       stateHash, savedAt)
                    VALUES ('D1', 5, 1, 2, 3, 'Old tone', 0.4, 'h-draft', '2026-01-01 00:00:00.000')
                    """)
                try db.execute(sql: """
                    INSERT INTO pluginNode (ownerKind, ownerID, chain, position, nodeID, componentType, componentSubType,
                                            componentManufacturer, name, stateHash)
                    VALUES ('slot', '5', 'audioFX', 0, 'N1', 1, 2, 3, 'Delay', 'h-fx'),
                           ('draft', 'D1', 'audioFX', 0, 'N2', 1, 2, 3, 'Chorus', 'h-dfx')
                    """)
            }
        }

        let db = try RackDatabase(path: url)
        #expect(try db.activeWorkspaceID() == "hq")
        #expect(try db.workspaces(archived: false).map(\.slug) == ["hq", "studio"])
        let archived = try db.workspaces(archived: true)
        #expect(archived.map(\.slug) == ["archived-studio"])
        #expect(archived.first?.name == "archived-studio")

        // hq: 0 トラック（棚だけは共有で見える）・グローバル設定は引き継ぐ・Workspace 値はクリーン
        let hq = try #require(try db.load(), "hq は状態行を持つ = スターター自動投入の対象にならない")
        #expect(hq.slots.allSatisfy { $0.componentType == 0 }, "hq に音源は無い")
        #expect(hq.slots.map(\.index) == [5], "共有棚の席だけが空席として現れる")
        #expect(hq.slots.first?.drafts?.first?.name == "Old tone")
        #expect(hq.slots.first?.drafts?.first?.audioFX?.first?.state == Data([0x04]), "棚の FX チェーンも共有")
        #expect(hq.buses == nil)
        #expect(hq.outputDeviceUID == nil)
        #expect(hq.keyRoot == nil)
        #expect(hq.internalBPM == 120)
        #expect(hq.trackCount == 64)
        #expect(hq.theme == "sora/light", "テーマはアプリ共通")
        #expect(hq.ledFeedback == false, "LED はアプリ共通")
        #expect(hq.pedalMode == "hold", "ペダルはアプリ共通")

        try db.setActiveWorkspace("studio")
        let studio = try #require(try db.load())
        #expect(studio.slots.allSatisfy { $0.componentType == 0 })

        // archived-studio: 旧データが丸ごと
        try db.setActiveWorkspace("archived-studio")
        let old = try #require(try db.load())
        #expect(old.selected == 5)
        #expect(old.outputDeviceUID == "l6max-uid")
        #expect(old.keyRoot == 7)
        #expect(old.keyScale == "minor")
        #expect(old.tempoSync == false)
        #expect(old.masterGain == 0.9)
        #expect(old.drumOrbits == "{\"documents\":[]}")
        let seat = try #require(old.slots.first { $0.index == 5 })
        #expect(seat.name == "Gadget")
        #expect(seat.customName == "Lead")
        #expect(seat.part == .kbd)
        #expect(seat.state == Data([0x01]))
        #expect(seat.audioFX?.first?.state == Data([0x02]))
        #expect(seat.drafts?.first?.name == "Old tone")
        #expect(old.buses?.first?.customName == "Verb")
        #expect(try db.collectGarbage() == 0, "移行で参照が切れた blob は無い")
    }

    @Test("空 DB: hq（アクティブ）と studio が出来るが load() は nil（初回起動の合図を保つ）")
    func freshDatabaseSeedsTwoWorkspaces() throws {
        let db = try RackDatabase.inMemory()
        #expect(try db.load() == nil)
        #expect(try db.activeWorkspaceID() == "hq")
        #expect(try db.workspaces().map(\.slug) == ["hq", "studio"])
        #expect(try db.workspaces(archived: true).isEmpty)
    }

    // MARK: - 分離と共有

    @Test("save / load は現在のアクティブ Workspace に透過的に向く — 他 Workspace の席は混ざらない")
    func saveAndLoadAreScopedToActiveWorkspace() throws {
        let db = try RackDatabase.inMemory()
        var hq = RackSnapshot(slots: [slot(index: 0, name: "Piano", state: Data("p".utf8))], selected: 0)
        hq.trackCount = 64
        hq.internalBPM = 92
        hq.buses = [BusSnapshot(index: 1, customName: "HQ bus", gain: 0.5)]
        try db.save(hq, includeBlobs: true)

        try db.setActiveWorkspace("studio")
        #expect(try db.load()?.slots.isEmpty == true, "切替先はクリーン状態行から始まる")
        var studio = RackSnapshot(slots: [slot(index: 3, name: "Bass", state: Data("b".utf8))], selected: 3)
        studio.trackCount = 64
        try db.save(studio, includeBlobs: true)

        let loadedStudio = try #require(try db.load())
        #expect(loadedStudio.slots.map(\.name) == ["Bass"])
        #expect(loadedStudio.internalBPM == nil)
        #expect(loadedStudio.buses == nil)

        try db.setActiveWorkspace("hq")
        let loadedHQ = try #require(try db.load())
        #expect(loadedHQ.slots.map(\.name) == ["Piano"])
        #expect(loadedHQ.slots.first?.state == Data("p".utf8))
        #expect(loadedHQ.internalBPM == 92)
        #expect(loadedHQ.buses?.first?.customName == "HQ bus")
    }

    @Test("blob GC は全 Workspace（アーカイブ済み含む）を見る — 非アクティブの音色を誤回収しない")
    func garbageCollectionKeepsInactiveWorkspaceBlobs() throws {
        let db = try RackDatabase.inMemory()
        let archivedTone = Data("archived-tone".utf8)
        let archivedFX = Data("archived-fx".utf8)
        var old = RackSnapshot(slots: [slot(index: 2, name: "Old", state: archivedTone)], selected: 2)
        old.slots[0].audioFX = [node("Old FX", state: archivedFX)]
        old.trackCount = 64
        try db.save(old, includeBlobs: true)
        // hq をアーカイブ（非アクティブ化）してから別 Workspace で重い保存を繰り返す
        try db.setArchived("hq", true)

        // 別 Workspace を開いて重い保存を何度も（GC が毎回走る）
        try db.setActiveWorkspace("studio")
        for generation in 0..<3 {
            var snap = RackSnapshot(
                slots: [slot(index: 0, name: "New", state: Data("new-\(generation)".utf8))], selected: 0)
            snap.trackCount = 64
            try db.save(snap, includeBlobs: true)
        }
        #expect(try db.collectGarbage() == 0)

        try db.setActiveWorkspace("hq")
        let restored = try #require(try db.load())
        #expect(restored.slots.first { $0.index == 2 }?.state == archivedTone, "アーカイブ済みの音色が残る")
        #expect(restored.slots.first { $0.index == 2 }?.audioFX?.first?.state == archivedFX, "アーカイブ済みの FX も残る")
    }

    @Test("棚は全 Workspace 共有 — hq で入れた音色（FX チェーン込み）を studio で引き出せ、軽い保存でも消えない")
    func draftsAreSharedAcrossWorkspaces() throws {
        let db = try RackDatabase.inMemory()
        let shelved = draft("Shelved", state: Data("d".utf8), audioFX: [node("Shelf FX", state: Data("dfx".utf8))])
        var hq = RackSnapshot(
            slots: [slot(index: 4, name: "Synth", state: Data("s".utf8), drafts: [shelved])], selected: 4)
        hq.trackCount = 64
        try db.save(hq, includeBlobs: true)

        try db.setActiveWorkspace("studio")
        let studio = try #require(try db.load())
        let seat = try #require(studio.slots.first { $0.index == 4 })
        #expect(seat.componentType == 0, "studio の席 5 は空席")
        #expect(seat.drafts?.first?.name == "Shelved")
        #expect(seat.drafts?.first?.audioFX?.first?.state == Data("dfx".utf8))

        // studio で軽い保存（棚を含む snapshot・state は nil）— 共有棚の FX の音色参照は維持される
        var light = studio
        light.slots = light.slots.map { s in
            var c = s
            c.drafts = c.drafts?.map { d in
                var dd = d
                dd.state = nil
                dd.audioFX = dd.audioFX?.map { var n = $0; n.state = nil; return n }
                return dd
            }
            return c
        }
        try db.save(light, includeBlobs: false)
        try db.setActiveWorkspace("hq")
        let back = try #require(try db.load())
        let hqSeat = try #require(back.slots.first { $0.index == 4 })
        #expect(hqSeat.state == Data("s".utf8), "hq の席は無傷")
        #expect(hqSeat.drafts?.first?.audioFX?.first?.state == Data("dfx".utf8), "共有棚の FX 音色が消えない")
    }

    @Test("軽い保存の pluginNode 置換は他 Workspace の FX チェーンを消さない")
    func lightSaveDoesNotTouchOtherWorkspaceNodes() throws {
        let db = try RackDatabase.inMemory()
        var hq = RackSnapshot(slots: [slot(index: 0, name: "HQ", state: Data("h".utf8))], selected: 0)
        hq.slots[0].audioFX = [node("HQ Delay", state: Data("hfx".utf8))]
        hq.masterFX = [node("HQ Limiter", state: Data("hm".utf8))]
        hq.trackCount = 64
        try db.save(hq, includeBlobs: true)

        try db.setActiveWorkspace("studio")
        var studio = RackSnapshot(slots: [slot(index: 0, name: "Studio", state: nil)], selected: 0)
        studio.trackCount = 64
        try db.save(studio, includeBlobs: false)
        try db.save(studio, includeBlobs: true)

        try db.setActiveWorkspace("hq")
        let back = try #require(try db.load())
        #expect(back.slots.first?.audioFX?.first?.state == Data("hfx".utf8))
        #expect(back.masterFX?.first?.state == Data("hm".utf8))
    }

    // MARK: - CRUD

    @Test("新規作成: 0 トラックのクリーン Workspace・slug は一意（[a-z0-9-]+）")
    func createWorkspaceAssignsUniqueSlug() throws {
        let db = try RackDatabase.inMemory()
        let a = try db.createWorkspace(name: "Live Set!")
        let b = try db.createWorkspace(name: "live set")
        let c = try db.createWorkspace(name: "ホーム")
        #expect(a.slug == "live-set")
        #expect(b.slug == "live-set-2")
        #expect(c.slug == "workspace")
        #expect(a.name == "Live Set!")
        try db.setActiveWorkspace(a.id)
        let loaded = try #require(try db.load(), "新規 Workspace はクリーン状態行を持つ")
        #expect(loaded.slots.isEmpty)
        #expect(loaded.internalBPM == 120)
        #expect(loaded.trackCount == 64)
        #expect(try db.workspaces(archived: false).map(\.slug) == ["hq", "studio", "live-set", "live-set-2", "workspace"])
    }

    @Test("複製: 席・Bus・FX・BPM・Key を丸ごとコピーし、blob は共有（容量増ゼロ）")
    func duplicateSharesBlobs() throws {
        let db = try RackDatabase.inMemory()
        var hq = RackSnapshot(slots: [slot(index: 1, name: "Keys", state: Data(repeating: 7, count: 100))], selected: 1)
        hq.slots[0].audioFX = [node("Verb", state: Data(repeating: 8, count: 50))]
        hq.buses = [BusSnapshot(index: 0, customName: "Bus A", gain: 0.6)]
        hq.trackCount = 64
        hq.internalBPM = 133
        hq.keyRoot = 2
        hq.keyScale = "dorian"
        hq.drumOrbits = "{\"documents\":[]}"
        try db.save(hq, includeBlobs: true)
        let before = db.fileSize()

        let copy = try db.duplicateWorkspace("hq", name: "hq Copy")
        #expect(copy.slug == "hq-copy")
        #expect(db.fileSize() == before, "blob は同じ stateHash を参照するだけ")
        try db.setActiveWorkspace(copy.id)
        let loaded = try #require(try db.load())
        #expect(loaded.slots.first?.name == "Keys")
        #expect(loaded.slots.first?.state == Data(repeating: 7, count: 100))
        #expect(loaded.slots.first?.audioFX?.first?.state == Data(repeating: 8, count: 50))
        #expect(loaded.buses?.first?.customName == "Bus A")
        #expect(loaded.internalBPM == 133)
        #expect(loaded.keyRoot == 2)
        #expect(loaded.keyScale == "dorian")
        #expect(loaded.drumOrbits == "{\"documents\":[]}")

        // 複製先を書き換えても元は変わらない
        var edited = loaded
        edited.slots[0].name = "Edited"
        try db.save(edited, includeBlobs: false)
        try db.setActiveWorkspace("hq")
        #expect(try db.load()?.slots.first?.name == "Keys")
    }

    @Test("名前変更は表示名だけ — id / slug は不変（フォルダ・Story が迷子にならない）")
    func renameKeepsSlug() throws {
        let db = try RackDatabase.inMemory()
        try db.renameWorkspace("studio", to: "Rehearsal Room")
        let studio = try #require(try db.workspaces().first { $0.id == "studio" })
        #expect(studio.name == "Rehearsal Room")
        #expect(studio.slug == "studio")
    }

    @Test("アーカイブ: 最後の非アーカイブは不可・解除で戻る・アーカイブ済みも開ける")
    func archiveGuardsLastActiveWorkspace() throws {
        let db = try RackDatabase.inMemory()
        try db.setArchived("studio", true)
        #expect(try db.workspaces(archived: false).map(\.id) == ["hq"])
        #expect(throws: RackDatabase.WorkspaceError.lastActiveWorkspace) {
            try db.setArchived("hq", true)
        }
        try db.setActiveWorkspace("studio")
        #expect(try db.activeWorkspace()?.isArchived == true, "アーカイブ済みも一時的に開ける")
        try db.setArchived("studio", false)
        #expect(try db.workspaces(archived: false).map(\.id) == ["hq", "studio"])
    }

    @Test("rack.json の取り込みはアクティブ Workspace（hq）へ")
    func legacyImportGoesToActiveWorkspace() throws {
        let legacyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-legacy-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: legacyURL) }
        var legacy = RackSnapshot(slots: [slot(index: 0, name: "Legacy", state: Data("l".utf8))], selected: 0)
        legacy.trackCount = 64
        try RackStore.save(legacy, to: legacyURL)
        let db = try RackDatabase.inMemory()
        #expect(try db.importLegacyIfNeeded(from: legacyURL))
        #expect(try db.load()?.slots.first?.name == "Legacy")
        try db.setActiveWorkspace("studio")
        #expect(try db.load()?.slots.isEmpty == true)
    }
}
