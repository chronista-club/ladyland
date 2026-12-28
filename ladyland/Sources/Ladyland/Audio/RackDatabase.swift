//! 永続化の SSOT（mako 裁定 2026-08-02「GRDB 導入しよう。ここが SSOT」・design/17 スタック/Bus 拡張）。

import AVFoundation
import CryptoKit
import GRDB

/// ラック状態を SQLite に保持する。DB に触れる唯一の場所
final class RackDatabase: @unchecked Sendable {
    static var url: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0]
        return base.appendingPathComponent("ladyland/ladyland.sqlite")
    }

    private let dbQueue: DatabaseQueue

    init(path: URL = RackDatabase.url) throws {
        let dir = path.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dbQueue = try DatabaseQueue(path: path.path)
        try Self.migrator.migrate(dbQueue)
    }

    static func inMemory() throws -> RackDatabase {
        try RackDatabase(queue: DatabaseQueue())
    }

    private init(queue: DatabaseQueue) throws {
        dbQueue = queue
        try Self.migrator.migrate(dbQueue)
    }

    // MARK: - スキーマ

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1-rack") { db in
            try db.create(table: "rackState") { t in
                t.primaryKey("id", .integer).check { $0 == 1 }
                t.column("trackCount", .integer).notNull()
                t.column("selected", .integer).notNull()
                t.column("outputDeviceUID", .text)
                t.column("keyRoot", .integer)
                t.column("keyScale", .text)
                t.column("ledFeedback", .boolean)
            }

            try db.create(table: "blob") { t in
                t.primaryKey("hash", .text)
                t.column("data", .blob).notNull()
                t.column("byteCount", .integer).notNull()
            }

            try db.create(table: "slot") { t in
                t.primaryKey("slotIndex", .integer)
                t.column("componentType", .integer).notNull()
                t.column("componentSubType", .integer).notNull()
                t.column("componentManufacturer", .integer).notNull()
                t.column("name", .text).notNull()
                t.column("gain", .double).notNull()
                t.column("stateHash", .text).references("blob")
                t.column("knobs", .text)
            }

            try db.create(table: "draft") { t in
                t.primaryKey("id", .text)
                t.column("slotIndex", .integer).notNull().indexed()
                t.column("componentType", .integer).notNull()
                t.column("componentSubType", .integer).notNull()
                t.column("componentManufacturer", .integer).notNull()
                t.column("name", .text).notNull()
                t.column("gain", .double).notNull()
                t.column("stateHash", .text).references("blob")
                t.column("knobs", .text)
                t.column("savedAt", .datetime).notNull()
            }
        }

        migrator.registerMigration("v2-pedal-mode") { db in
            try db.alter(table: "rackState") { t in
                t.add(column: "pedalMode", .text)
            }
        }

        migrator.registerMigration("v3-keystage") { db in
            try db.alter(table: "rackState") { t in
                t.add(column: "keystage", .text)
            }
        }

        migrator.registerMigration("v4-roto-colors") { db in
            try db.alter(table: "rackState") { t in
                t.add(column: "rotoColors", .text)
            }
        }

        migrator.registerMigration("v5-slot-default") { db in
            try db.alter(table: "slot") { t in
                t.add(column: "defaultSnapshot", .text)
            }
        }

        migrator.registerMigration("v6-theme") { db in
            try db.alter(table: "rackState") { t in
                t.add(column: "theme", .text)
            }
        }

        migrator.registerMigration("v7-slot-mute") { db in
            try db.alter(table: "slot") { t in
                t.add(column: "mute", .boolean)
            }
        }

        migrator.registerMigration("v8-track-identity") { db in
            try db.alter(table: "slot") { t in
                t.add(column: "rotoColor", .integer)
                t.add(column: "customName", .text)
            }
        }

        migrator.registerMigration("v9-pedal-inverted") { db in
            try db.alter(table: "rackState") { t in
                t.add(column: "pedalInverted", .boolean)
            }
        }

        migrator.registerMigration("v10-jack-synth-slots") { db in
            try db.alter(table: "rackState") { t in
                t.add(column: "synthInput1Slot", .integer)
                t.add(column: "secondKeyboardSlot", .integer)
            }
        }

        migrator.registerMigration("v11-tempo-sync") { db in
            try db.alter(table: "rackState") { t in
                t.add(column: "tempoSync", .boolean)
            }
        }

        migrator.registerMigration("v12-lpd8-knob-jack") { db in
            try db.alter(table: "rackState") { t in
                t.add(column: "lpd8KnobJack", .text)
            }
        }

        migrator.registerMigration("v13-minilab-slot") { db in
            try db.alter(table: "rackState") { t in
                t.add(column: "miniLabSlot", .integer)
            }
            try db.execute(sql: "UPDATE rackState SET miniLabSlot = secondKeyboardSlot")
        }

        migrator.registerMigration("v14-xtouch-mix") { db in
            try db.alter(table: "slot") { t in
                t.add(column: "pan", .double)
                t.add(column: "solo", .boolean)
            }
            try db.alter(table: "rackState") { t in
                t.add(column: "masterGain", .double)
            }
        }

        // design/17: 直列プラグインスタック（MIDI FX / Audio FX）・Bus 1〜8・Aux Send・Master スタック
        migrator.registerMigration("v15-plugin-stack-and-bus") { db in
            try db.create(table: "pluginNode") { t in
                t.column("ownerKind", .text).notNull()
                t.column("ownerID", .text).notNull()
                t.column("chain", .text).notNull()
                t.column("position", .integer).notNull()
                t.column("nodeID", .text).notNull().indexed()
                t.column("componentType", .integer).notNull()
                t.column("componentSubType", .integer).notNull()
                t.column("componentManufacturer", .integer).notNull()
                t.column("name", .text).notNull()
                t.column("bypassed", .boolean)
                t.column("stateHash", .text).references("blob")
                t.primaryKey(["ownerKind", "ownerID", "chain", "position"])
            }

            try db.create(table: "bus") { t in
                t.primaryKey("busIndex", .integer)
                t.column("customName", .text)
                t.column("rotoColor", .integer)
                t.column("gain", .double).notNull()
                t.column("pan", .double)
                t.column("mute", .boolean)
                t.column("solo", .boolean)
                t.column("outputTarget", .text)
                t.column("sends", .text)
                t.column("knobs", .text)
            }

            try db.alter(table: "slot") { t in
                t.add(column: "instrumentNodeID", .text)
                t.add(column: "outputTarget", .text)
                t.add(column: "sends", .text)
            }

            try db.alter(table: "draft") { t in
                t.add(column: "instrumentNodeID", .text)
            }

            try db.alter(table: "rackState") { t in
                t.add(column: "masterFXConfigured", .boolean)
            }
        }

        // Compose 4 パート束ね × club-field sound.* ステム（nullable — 既存の席は推論で従来どおり）
        migrator.registerMigration("v16-band-part") { db in
            try db.alter(table: "slot") { t in
                t.add(column: "part", .text)
            }
        }

        // Drum Pad Orbits（design/21）— パッド別周期の円周シーケンサー（JSON 1 列）
        migrator.registerMigration("v17-drum-orbits") { db in
            try db.alter(table: "rackState") { t in
                t.add(column: "drumOrbits", .text)
            }
        }

        // design/22: マルチ Workspace（hq / studio / archived-studio）。
        // 共有層 = appSettings（activeWorkspaceID・機材/UI 共通設定）/ blob / draft（+ draft の pluginNode は workspaceID ''）。
        // 分離層 = workspaceState / slot / bus / pluginNode（draft 以外）。既存の 1 作業場は archived-studio へ無傷で退避する
        migrator.registerMigration("v18-workspaces") { db in
            try Self.migrateToWorkspaces(db)
        }

        // INST 出口 Trim（design/17。NULL = 0 dB — 既存の席・棚は従来どおりの音量）
        migrator.registerMigration("v19-inst-trim") { db in
            for table in ["slot", "draft"] {
                try db.alter(table: table) { t in
                    t.add(column: "trimDB", .double)
                }
            }
        }

        // Produce Workspace 配下マルチセッション（design/24。NULL = 既存の LadyTape 席を Session 1 として自動引き継ぎ）
        migrator.registerMigration("v20-produce-sessions") { db in
            try db.alter(table: "workspaceState") { t in
                t.add(column: "produceSessions", .text)
            }
        }

        return migrator
    }

    /// 初期 Workspace の安定 ID（= slug。ファイル名・フォルダ名の鍵になるので不変）
    enum SeedWorkspace {
        static let hq = "hq"
        static let studio = "studio"
        static let archivedStudio = "archived-studio"
    }

    /// 0 トラックのクリーン状態のトラック総数（`InstrumentRack.trackCount` と同値。DB 層は MainActor に触れない）
    static let cleanTrackCount = 64
    static let defaultBPM = 120.0
    /// draft の pluginNode が属する共有スコープ（全 Workspace から見える棚）
    static let sharedScope = ""

    private static func migrateToWorkspaces(_ db: Database) throws {
        let hasLegacy = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM rackState") ?? 0 > 0

        try db.create(table: "workspace") { t in
            t.primaryKey("id", .text)
            t.column("slug", .text).notNull().unique()
            t.column("name", .text).notNull()
            t.column("isArchived", .boolean).notNull().defaults(to: false)
            t.column("sortOrder", .integer).notNull()
            t.column("createdAt", .datetime).notNull()
            t.column("updatedAt", .datetime).notNull()
        }

        try db.create(table: "appSettings") { t in
            t.primaryKey("id", .integer).check { $0 == 1 }
            t.column("activeWorkspaceID", .text).notNull()
            t.column("ledFeedback", .boolean)
            t.column("pedalMode", .text)
            t.column("pedalInverted", .boolean)
            t.column("keystage", .text)
            t.column("rotoColors", .text)
            t.column("theme", .text)
        }

        try db.create(table: "workspaceState") { t in
            t.primaryKey("workspaceID", .text).references("workspace", onDelete: .cascade)
            t.column("trackCount", .integer).notNull()
            t.column("selected", .integer).notNull()
            t.column("outputDeviceUID", .text)
            t.column("masterGain", .double)
            t.column("masterFXConfigured", .boolean)
            t.column("internalBPM", .double)
            t.column("tempoSync", .boolean)
            t.column("keyRoot", .integer)
            t.column("keyScale", .text)
            t.column("synthInput1Slot", .integer)
            t.column("secondKeyboardSlot", .integer)
            t.column("miniLabSlot", .integer)
            t.column("lpd8KnobJack", .text)
            t.column("drumOrbits", .text)
        }

        // slot / bus / pluginNode は主キーが変わるので作り直す（SQLite は PK を ALTER できない）
        try db.rename(table: "slot", to: "slot_v17")
        try db.rename(table: "bus", to: "bus_v17")
        try db.rename(table: "pluginNode", to: "pluginNode_v17")
        // インデックス名は rename に追従しないので、作り直す前に旧名を外す
        try db.execute(sql: "DROP INDEX IF EXISTS pluginNode_on_nodeID")

        try db.create(table: "slot") { t in
            t.column("workspaceID", .text).notNull()
            t.column("slotIndex", .integer).notNull()
            t.column("componentType", .integer).notNull()
            t.column("componentSubType", .integer).notNull()
            t.column("componentManufacturer", .integer).notNull()
            t.column("name", .text).notNull()
            t.column("gain", .double).notNull()
            t.column("stateHash", .text).references("blob")
            t.column("knobs", .text)
            t.column("defaultSnapshot", .text)
            t.column("mute", .boolean)
            t.column("rotoColor", .integer)
            t.column("customName", .text)
            t.column("pan", .double)
            t.column("solo", .boolean)
            t.column("instrumentNodeID", .text)
            t.column("outputTarget", .text)
            t.column("sends", .text)
            t.column("part", .text)
            t.primaryKey(["workspaceID", "slotIndex"])
        }

        try db.create(table: "bus") { t in
            t.column("workspaceID", .text).notNull()
            t.column("busIndex", .integer).notNull()
            t.column("customName", .text)
            t.column("rotoColor", .integer)
            t.column("gain", .double).notNull()
            t.column("pan", .double)
            t.column("mute", .boolean)
            t.column("solo", .boolean)
            t.column("outputTarget", .text)
            t.column("sends", .text)
            t.column("knobs", .text)
            t.primaryKey(["workspaceID", "busIndex"])
        }

        try db.create(table: "pluginNode") { t in
            t.column("workspaceID", .text).notNull()
            t.column("ownerKind", .text).notNull()
            t.column("ownerID", .text).notNull()
            t.column("chain", .text).notNull()
            t.column("position", .integer).notNull()
            t.column("nodeID", .text).notNull().indexed()
            t.column("componentType", .integer).notNull()
            t.column("componentSubType", .integer).notNull()
            t.column("componentManufacturer", .integer).notNull()
            t.column("name", .text).notNull()
            t.column("bypassed", .boolean)
            t.column("stateHash", .text).references("blob")
            t.primaryKey(["workspaceID", "ownerKind", "ownerID", "chain", "position"])
        }

        let now = Date()
        func insertWorkspace(_ id: String, archived: Bool, order: Int) throws {
            try db.execute(
                sql: """
                    INSERT INTO workspace (id, slug, name, isArchived, sortOrder, createdAt, updatedAt)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [id, id, id, archived, order, now, now])
        }
        try insertWorkspace(SeedWorkspace.hq, archived: false, order: 0)
        try insertWorkspace(SeedWorkspace.studio, archived: false, order: 1)

        if hasLegacy {
            let archived = SeedWorkspace.archivedStudio
            try insertWorkspace(archived, archived: true, order: 2)
            // 既存の 1 作業場（rackState / slot / bus / pluginNode）を丸ごと archived-studio へ
            try db.execute(
                sql: """
                    INSERT INTO workspaceState
                        (workspaceID, trackCount, selected, outputDeviceUID, masterGain, masterFXConfigured,
                         internalBPM, tempoSync, keyRoot, keyScale, synthInput1Slot, secondKeyboardSlot,
                         miniLabSlot, lpd8KnobJack, drumOrbits)
                    SELECT ?, trackCount, selected, outputDeviceUID, masterGain, masterFXConfigured,
                           NULL, tempoSync, keyRoot, keyScale, synthInput1Slot, secondKeyboardSlot,
                           miniLabSlot, lpd8KnobJack, drumOrbits
                    FROM rackState WHERE id = 1
                    """,
                arguments: [archived])
            try db.execute(
                sql: """
                    INSERT INTO appSettings
                        (id, activeWorkspaceID, ledFeedback, pedalMode, pedalInverted, keystage, rotoColors, theme)
                    SELECT 1, ?, ledFeedback, pedalMode, pedalInverted, keystage, rotoColors, theme
                    FROM rackState WHERE id = 1
                    """,
                arguments: [SeedWorkspace.hq])
            try db.execute(
                sql: """
                    INSERT INTO slot
                        (workspaceID, slotIndex, componentType, componentSubType, componentManufacturer, name, gain,
                         stateHash, knobs, defaultSnapshot, mute, rotoColor, customName, pan, solo,
                         instrumentNodeID, outputTarget, sends, part)
                    SELECT ?, slotIndex, componentType, componentSubType, componentManufacturer, name, gain,
                           stateHash, knobs, defaultSnapshot, mute, rotoColor, customName, pan, solo,
                           instrumentNodeID, outputTarget, sends, part
                    FROM slot_v17
                    """,
                arguments: [archived])
            try db.execute(
                sql: """
                    INSERT INTO bus
                        (workspaceID, busIndex, customName, rotoColor, gain, pan, mute, solo, outputTarget, sends, knobs)
                    SELECT ?, busIndex, customName, rotoColor, gain, pan, mute, solo, outputTarget, sends, knobs
                    FROM bus_v17
                    """,
                arguments: [archived])
            // draft の FX チェーンは共有棚（workspaceID ''）、それ以外は archived-studio
            try db.execute(
                sql: """
                    INSERT INTO pluginNode
                        (workspaceID, ownerKind, ownerID, chain, position, nodeID, componentType, componentSubType,
                         componentManufacturer, name, bypassed, stateHash)
                    SELECT CASE ownerKind WHEN 'draft' THEN ? ELSE ? END,
                           ownerKind, ownerID, chain, position, nodeID, componentType, componentSubType,
                           componentManufacturer, name, bypassed, stateHash
                    FROM pluginNode_v17
                    """,
                arguments: [sharedScope, archived])
            // 旧トラック総数 < 64 の Drum 席（index = 旧総数）を正規の 64 へ寄せる — 共有棚と席の座標系を 0...64 に統一
            // （寄せないと restore が高 index の棚を捨て、次の保存で全 Workspace から消える — Santa R1 F1）
            let legacyTrackCount = try Int.fetchOne(db, sql: "SELECT trackCount FROM rackState WHERE id = 1")
                ?? WorkspaceStateRow.legacyTrackCount
            if legacyTrackCount < cleanTrackCount {
                try db.execute(
                    sql: "DELETE FROM slot WHERE workspaceID = ? AND slotIndex = ?",
                    arguments: [archived, cleanTrackCount])
                try db.execute(
                    sql: "UPDATE slot SET slotIndex = ? WHERE workspaceID = ? AND slotIndex = ?",
                    arguments: [cleanTrackCount, archived, legacyTrackCount])
                try db.execute(
                    sql: """
                        UPDATE pluginNode SET ownerID = ?
                        WHERE workspaceID = ? AND ownerKind IN ('slot', 'default') AND ownerID = ?
                        """,
                    arguments: [String(cleanTrackCount), archived, String(legacyTrackCount)])
                try db.execute(
                    sql: "UPDATE draft SET slotIndex = ? WHERE slotIndex = ?",
                    arguments: [cleanTrackCount, legacyTrackCount])
                try db.execute(
                    sql: "UPDATE workspaceState SET trackCount = ? WHERE workspaceID = ?",
                    arguments: [cleanTrackCount, archived])
            }
            // hq / studio は 0 トラックのクリーン状態（行があるので load() は nil を返さない = スターター自動投入もしない）。
            // ⚠️ v18 時点の列だけを明示 SQL で入れる（後続 v20+ で増える WorkspaceStateRow の列を ALTER 前に参照しない）
            for id in [SeedWorkspace.hq, SeedWorkspace.studio] {
                try db.execute(
                    sql: """
                        INSERT INTO workspaceState (workspaceID, trackCount, selected, internalBPM)
                        VALUES (?, ?, 0, ?)
                        """,
                    arguments: [id, cleanTrackCount, defaultBPM])
            }
        } else {
            // 空 DB: hq（アクティブ）と studio。状態行はまだ無い = load() は nil（初回起動のスターター投入の合図）
            try db.execute(
                sql: "INSERT INTO appSettings (id, activeWorkspaceID) VALUES (1, ?)",
                arguments: [SeedWorkspace.hq])
        }

        try db.drop(table: "slot_v17")
        try db.drop(table: "bus_v17")
        try db.drop(table: "pluginNode_v17")
        try db.drop(table: "rackState")
    }

    // MARK: - 保存（現在のアクティブ Workspace に対して）

    func save(_ snapshot: RackSnapshot, includeBlobs: Bool) throws {
        try dbQueue.write { db in
            try self.write(snapshot, includeBlobs: includeBlobs, to: db)
        }
    }

    func saveAsync(
        _ snapshot: RackSnapshot, includeBlobs: Bool,
        completion: @escaping @Sendable (Result<Void, Error>) -> Void
    ) {
        dbQueue.asyncWrite({ db in
            try self.write(snapshot, includeBlobs: includeBlobs, to: db)
        }, completion: { _, result in
            completion(result)
        })
    }

    private static func activeWorkspaceID(_ db: Database) throws -> String {
        try String.fetchOne(db, sql: "SELECT activeWorkspaceID FROM appSettings WHERE id = 1")
            ?? SeedWorkspace.hq
    }

    /// 席の座標系を正規の 0...64（Drum = 64）へ寄せる。旧トラック総数（< 64）の snapshot は Drum 席（index = 旧総数）を 64 へ。
    /// - Returns: 正規化した snapshot と、その snapshot が「覆う」席（棚の削除はこの範囲だけ）
    static func canonicalSeats(_ snapshot: RackSnapshot) -> (snapshot: RackSnapshot, covered: [ClosedRange<Int>]) {
        let total = snapshot.trackCount ?? WorkspaceStateRow.legacyTrackCount
        guard total < cleanTrackCount else { return (snapshot, [0...max(0, total)]) }
        var out = snapshot
        let hasLegacyDrum = snapshot.slots.contains { $0.index == total }
        out.slots = snapshot.slots.compactMap { slot in
            var seat = slot
            if slot.index == total {
                seat.index = cleanTrackCount
            } else if slot.index == cleanTrackCount, hasLegacyDrum {
                return nil  // 旧 Drum 席を優先（旧総数の世界で 64 は無効席だった）
            }
            return seat
        }
        out.trackCount = cleanTrackCount
        let tracks: [ClosedRange<Int>] = total > 0 ? [0...(total - 1)] : []
        return (out, tracks + [cleanTrackCount...cleanTrackCount])
    }

    private func write(
        _ incoming: RackSnapshot, includeBlobs: Bool, to db: Database
    ) throws {
        let (snapshot, coveredSeats) = Self.canonicalSeats(incoming)
        let workspaceID = try Self.activeWorkspaceID(db)
        let shared = Self.sharedScope
        try WorkspaceStateRow(workspaceID: workspaceID, snapshot: snapshot).save(db)
        try AppSettingsRow.saveGlobals(of: snapshot, activeWorkspaceID: workspaceID, in: db)

        // 軽い保存では (ownerKind, ownerID, chain, nodeID) を第一キーにして既存 stateHash を引き、
        // オーナー間（slot / draft / default）の衝突を構造的に防ぐ。slot 間の移動（swap / promote）のみ
        // 旧 slot オーナーからのフォールバックを許す。
        // ⚠️ 読む・消すのは「この Workspace の行」と「共有棚（draft）の行」だけ — 他 Workspace の行には触れない
        struct ScopedNodeKey: Hashable {
            let ownerKind: String
            let ownerID: String
            let chain: String
            let nodeID: String
        }
        var previousScopedHashes: [ScopedNodeKey: String] = [:]
        var previousSlotHashes: [String: String] = [:]
        if !includeBlobs {
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT ownerKind, ownerID, chain, nodeID, stateHash FROM pluginNode
                    WHERE stateHash IS NOT NULL AND workspaceID IN (?, ?)
                    """,
                arguments: [workspaceID, shared])
            for row in rows {
                if let ownerKind: String = row["ownerKind"],
                   let ownerID: String = row["ownerID"],
                   let chain: String = row["chain"],
                   let nodeID: String = row["nodeID"],
                   let hash: String = row["stateHash"]
                {
                    let key = ScopedNodeKey(ownerKind: ownerKind, ownerID: ownerID, chain: chain, nodeID: nodeID)
                    previousScopedHashes[key] = hash
                    if ownerKind == "slot" {
                        previousSlotHashes["\(chain):\(nodeID)"] = hash
                    }
                }
            }
        }

        var pluginRows: [PluginNodeRow] = []
        func collectNodes(
            _ list: [PluginNodeSnapshot]?,
            ownerKind: String,
            ownerID: String,
            chain: String
        ) throws {
            for (pos, item) in (list ?? []).enumerated() {
                let hash: String?
                if includeBlobs {
                    hash = try self.storeBlob(item.state, in: db, when: true)
                } else {
                    let key = ScopedNodeKey(
                        ownerKind: ownerKind, ownerID: ownerID,
                        chain: chain, nodeID: item.id.uuidString)
                    hash = previousScopedHashes[key]
                        ?? (ownerKind == "slot" ? previousSlotHashes["\(chain):\(item.id.uuidString)"] : nil)
                }
                pluginRows.append(
                    PluginNodeRow(
                        workspaceID: ownerKind == "draft" ? shared : workspaceID,
                        ownerKind: ownerKind,
                        ownerID: ownerID,
                        chain: chain,
                        position: pos,
                        snapshot: item,
                        stateHash: hash))
            }
        }

        var liveSlotIndices: Set<Int> = []
        var liveDraftIDs: Set<String> = []

        for slot in snapshot.slots {
            liveSlotIndices.insert(slot.index)
            let slotOwnerID = String(slot.index)
            let hash = try self.storeBlob(slot.state, in: db, when: includeBlobs)

            // defaultSnapshot 内の midiFX / audioFX の blob は pluginNode 表へ逃がし、JSON 列の肥大化を防ぐ
            var strippedSlot = slot
            if var def = strippedSlot.defaultSnapshot {
                try collectNodes(def.midiFX, ownerKind: "default", ownerID: slotOwnerID, chain: "midiFX")
                try collectNodes(def.audioFX, ownerKind: "default", ownerID: slotOwnerID, chain: "audioFX")
                def.midiFX = def.midiFX?.map { var c = $0; c.state = nil; return c }
                def.audioFX = def.audioFX?.map { var c = $0; c.state = nil; return c }
                strippedSlot.defaultSnapshot = def
            }

            try SlotRow(workspaceID: workspaceID, snapshot: strippedSlot, stateHash: hash)
                .upsertPreservingState(db, hasNewState: includeBlobs)

            try collectNodes(slot.midiFX, ownerKind: "slot", ownerID: slotOwnerID, chain: "midiFX")
            try collectNodes(slot.audioFX, ownerKind: "slot", ownerID: slotOwnerID, chain: "audioFX")

            for draft in slot.drafts ?? [] {
                let draftID = draft.id.uuidString
                liveDraftIDs.insert(draftID)
                let draftHash = try self.storeBlob(draft.state, in: db, when: includeBlobs)
                try DraftRow(draft: draft, slotIndex: slot.index, stateHash: draftHash)
                    .upsertPreservingState(db, hasNewState: includeBlobs)
                try collectNodes(draft.midiFX, ownerKind: "draft", ownerID: draftID, chain: "midiFX")
                try collectNodes(draft.audioFX, ownerKind: "draft", ownerID: draftID, chain: "audioFX")
            }
        }

        // Bus 1〜8
        var liveBusIndices: Set<Int> = []
        for bus in snapshot.buses ?? [] {
            liveBusIndices.insert(bus.index)
            try BusRow(workspaceID: workspaceID, snapshot: bus).save(db)
            try collectNodes(bus.audioFX, ownerKind: "bus", ownerID: String(bus.index), chain: "audioFX")
        }
        try deleteMissing(db, table: "bus", column: "busIndex", workspaceID: workspaceID, keeping: liveBusIndices)

        // Master FX
        if let masterFX = snapshot.masterFX {
            try collectNodes(masterFX, ownerKind: "master", ownerID: "master", chain: "audioFX")
        }

        // 共有棚: この snapshot が覆う席の棚だけを置換する。覆わない index の棚には触れない
        try Draft_deleteMissing(db, seats: coveredSeats, keeping: liveDraftIDs)

        // pluginNode の置換: この Workspace の行は一括置換、共有棚の行は「書き直す draft」と「消えた draft」の分だけ
        try db.execute(sql: "DELETE FROM pluginNode WHERE workspaceID = ?", arguments: [workspaceID])
        let liveDraftList = Array(liveDraftIDs)
        let livePlaceholders = liveDraftList.map { _ in "?" }.joined(separator: ",")
        let rewriteClause = liveDraftList.isEmpty ? "" : "ownerID IN (\(livePlaceholders)) OR "
        try db.execute(
            sql: """
                DELETE FROM pluginNode WHERE workspaceID = ? AND ownerKind = 'draft'
                AND (\(rewriteClause)ownerID NOT IN (SELECT id FROM draft))
                """,
            arguments: StatementArguments([shared] + liveDraftList))
        for pRow in pluginRows {
            try pRow.insert(db)
        }

        try deleteMissing(db, table: "slot", column: "slotIndex", workspaceID: workspaceID, keeping: liveSlotIndices)

        if includeBlobs {
            try Self.deleteOrphanBlobs(db)
        }
    }

    private func storeBlob(_ data: Data?, in db: Database, when include: Bool) throws -> String? {
        guard include, let data, !data.isEmpty else { return nil }
        let hash = Self.hash(data)
        let exists =
            try Bool.fetchOne(
                db, sql: "SELECT EXISTS(SELECT 1 FROM blob WHERE hash = ?)", arguments: [hash])
            ?? false
        if !exists {
            try db.execute(
                sql: "INSERT OR IGNORE INTO blob (hash, data, byteCount) VALUES (?, ?, ?)",
                arguments: [hash, data, data.count])
        }
        return hash
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 読み込み（起動時・Workspace 切替時。現在のアクティブ Workspace）

    func load() throws -> RackSnapshot? {
        try dbQueue.read { db in
            let workspaceID = try Self.activeWorkspaceID(db)
            guard let state = try WorkspaceStateRow.fetchOne(db, key: workspaceID) else { return nil }
            let settings = try AppSettingsRow.fetchOne(db, key: 1)
            let draftRows = try DraftRow.order(Column("savedAt")).fetchAll(db)
            let draftsBySlot = Dictionary(grouping: draftRows, by: \.slotIndex)

            let allPluginRows = try PluginNodeRow
                .filter([workspaceID, Self.sharedScope].contains(Column("workspaceID")))
                .order(Column("position"))
                .fetchAll(db)

            struct OwnerChainKey: Hashable {
                let ownerKind: String
                let ownerID: String
                let chain: String
            }
            let groupedNodes = Dictionary(grouping: allPluginRows) {
                OwnerChainKey(ownerKind: $0.ownerKind, ownerID: $0.ownerID, chain: $0.chain)
            }

            func loadChain(ownerKind: String, ownerID: String, chain: String) throws -> [PluginNodeSnapshot]? {
                let key = OwnerChainKey(ownerKind: ownerKind, ownerID: ownerID, chain: chain)
                guard let rows = groupedNodes[key], !rows.isEmpty else { return nil }
                return try rows.sorted(by: { $0.position < $1.position }).map { row in
                    row.snapshot(state: try self.blob(row.stateHash, in: db))
                }
            }

            func drafts(for slotIndex: Int) throws -> [Draft]? {
                let list = try (draftsBySlot[slotIndex] ?? []).map { dRow -> Draft in
                    var d = dRow.draft(state: try self.blob(dRow.stateHash, in: db))
                    d.midiFX = try loadChain(ownerKind: "draft", ownerID: dRow.id, chain: "midiFX")
                    d.audioFX = try loadChain(ownerKind: "draft", ownerID: dRow.id, chain: "audioFX")
                    return d
                }
                return list.isEmpty ? nil : list
            }

            // 旧トラック総数（< 64）の Workspace は Drum 席（index = 旧総数）を正規の 64 へ寄せて返す（共有棚と同じ座標系）
            let legacyDrumIndex: Int? = state.trackCount < Self.cleanTrackCount ? state.trackCount : nil
            let rows = try SlotRow.filter(Column("workspaceID") == workspaceID)
                .order(Column("slotIndex")).fetchAll(db)
                .filter { legacyDrumIndex == nil || $0.slotIndex != Self.cleanTrackCount }
            var slots: [SlotSnapshot] = []
            for row in rows {
                let slotOwnerID = String(row.slotIndex)  // pluginNode は保存時の index で引く
                let seatIndex = row.slotIndex == legacyDrumIndex ? Self.cleanTrackCount : row.slotIndex
                var snap = row.snapshot(
                    state: try self.blob(row.stateHash, in: db),
                    drafts: try drafts(for: seatIndex))
                snap.index = seatIndex
                snap.midiFX = try loadChain(ownerKind: "slot", ownerID: slotOwnerID, chain: "midiFX")
                snap.audioFX = try loadChain(ownerKind: "slot", ownerID: slotOwnerID, chain: "audioFX")
                if var def = snap.defaultSnapshot {
                    if let defMIDI = try loadChain(ownerKind: "default", ownerID: slotOwnerID, chain: "midiFX") {
                        def.midiFX = defMIDI
                    }
                    if let defAudio = try loadChain(ownerKind: "default", ownerID: slotOwnerID, chain: "audioFX") {
                        def.audioFX = defAudio
                    }
                    snap.defaultSnapshot = def
                }
                slots.append(snap)
            }
            // 共有棚: この Workspace に席の行が無い index の棚は「棚だけの空席」として載せる（どの Workspace でも同じ棚が見える）
            let seated = Set(slots.map(\.index))
            for slotIndex in draftsBySlot.keys.sorted() where !seated.contains(slotIndex) {
                var empty = SlotSnapshot(
                    index: slotIndex, componentType: 0, componentSubType: 0, componentManufacturer: 0,
                    name: "", gain: 0.8, state: nil, knobs: nil)
                empty.drafts = try drafts(for: slotIndex)
                slots.append(empty)
            }
            slots.sort { $0.index < $1.index }

            let busRows = try BusRow.filter(Column("workspaceID") == workspaceID)
                .order(Column("busIndex")).fetchAll(db)
            let buses: [BusSnapshot] = try busRows.map { bRow in
                let fx = try loadChain(ownerKind: "bus", ownerID: String(bRow.busIndex), chain: "audioFX")
                return bRow.snapshot(audioFX: fx)
            }

            let masterFX: [PluginNodeSnapshot]?
            if state.masterFXConfigured == true {
                masterFX = try loadChain(ownerKind: "master", ownerID: "master", chain: "audioFX") ?? []
            } else {
                masterFX = try loadChain(ownerKind: "master", ownerID: "master", chain: "audioFX")
            }

            var snapshot = state.snapshot(
                slots: slots,
                buses: buses.isEmpty ? nil : buses,
                masterFX: masterFX)
            if legacyDrumIndex != nil { snapshot.trackCount = Self.cleanTrackCount }
            settings?.apply(to: &snapshot)
            return snapshot
        }
    }

    private func blob(_ hash: String?, in db: Database) throws -> Data? {
        guard let hash else { return nil }
        return try Data.fetchOne(db, sql: "SELECT data FROM blob WHERE hash = ?", arguments: [hash])
    }

    // MARK: - 掃除

    @discardableResult
    func collectGarbage() throws -> Int {
        let removed = try dbQueue.write { db -> Int in
            try Self.deleteOrphanBlobs(db)
            return db.changesCount
        }
        if removed > 0 {
            try dbQueue.writeWithoutTransaction { db in
                try db.execute(sql: "VACUUM")
            }
        }
        return removed
    }

    /// 孤児 blob の回収。参照集合は**全 Workspace（アーカイブ済み含む）+ 共有棚**の和集合 —
    /// アクティブでない Workspace の音色を絶対に誤回収しない（workspaceID で絞らないこと）
    private static func deleteOrphanBlobs(_ db: Database) throws {
        try db.execute(
            sql: """
                DELETE FROM blob WHERE hash NOT IN (
                    SELECT stateHash FROM slot WHERE stateHash IS NOT NULL
                    UNION SELECT stateHash FROM draft WHERE stateHash IS NOT NULL
                    UNION SELECT stateHash FROM pluginNode WHERE stateHash IS NOT NULL
                )
                """)
    }

    // MARK: - rack.json からの移行

    @discardableResult
    func importLegacyIfNeeded(from source: URL = RackStore.url) throws -> Bool {
        let isEmpty = try dbQueue.read { db in
            try WorkspaceStateRow.fetchCount(db) == 0
        }
        guard isEmpty, let legacy = RackStore.load(from: source) else { return false }
        try save(legacy, includeBlobs: true)
        NSLog("rack.json → SQLite に移行しました（%d スロット）", legacy.slots.count)
        return true
    }

    func fileSize() -> Int {
        (try? dbQueue.read { db in
            try Int.fetchOne(db, sql: "SELECT SUM(byteCount) FROM blob") ?? 0
        }) ?? 0
    }

    // MARK: - Workspace（design/22）

    enum WorkspaceError: Error, Equatable {
        case notFound
        case lastActiveWorkspace
    }

    func activeWorkspaceID() throws -> String {
        try dbQueue.read { try Self.activeWorkspaceID($0) }
    }

    func activeWorkspace() throws -> WorkspaceRecord? {
        try dbQueue.read { db in
            try WorkspaceRecord.fetchOne(db, key: try Self.activeWorkspaceID(db))
        }
    }

    /// 全 Workspace（並び順）。`archived` で絞り込める
    func workspaces(archived: Bool? = nil) throws -> [WorkspaceRecord] {
        try dbQueue.read { db in
            var request = WorkspaceRecord.order(Column("sortOrder"), Column("createdAt"))
            if let archived {
                request = request.filter(Column("isArchived") == archived)
            }
            return try request.fetchAll(db)
        }
    }

    /// アクティブを切り替える。切替先に状態行が無ければクリーン行を作る —
    /// 「load() が nil = 棚が載らないラック」を保存して共有棚を消す事故を構造的に起こさない
    func setActiveWorkspace(_ id: String) throws {
        try dbQueue.write { db in
            guard try WorkspaceRecord.exists(db, key: id) else { throw WorkspaceError.notFound }
            if try !WorkspaceStateRow.exists(db, key: id) {
                try WorkspaceStateRow.clean(workspaceID: id).insert(db)
            }
            try db.execute(
                sql: """
                    INSERT INTO appSettings (id, activeWorkspaceID) VALUES (1, ?)
                    ON CONFLICT(id) DO UPDATE SET activeWorkspaceID = excluded.activeWorkspaceID
                    """,
                arguments: [id])
        }
    }

    /// 0 トラックのクリーン Workspace を作る（切替はしない — 呼び手が `setActiveWorkspace` する）
    @discardableResult
    func createWorkspace(name: String) throws -> WorkspaceRecord {
        try dbQueue.write { db in
            let record = try Self.insertWorkspace(name: name, in: db)
            try WorkspaceStateRow.clean(workspaceID: record.id).insert(db)
            return record
        }
    }

    /// `sourceID` の状態・席・Bus・FX を丸ごとコピーした新 Workspace を作る。
    /// blob は同じ stateHash を参照するだけ（容量増ゼロ）。共有棚（draft）は元から共有なので複製しない
    @discardableResult
    func duplicateWorkspace(_ sourceID: String, name: String) throws -> WorkspaceRecord {
        try dbQueue.write { db in
            guard try WorkspaceRecord.exists(db, key: sourceID) else { throw WorkspaceError.notFound }
            let record = try Self.insertWorkspace(name: name, in: db)
            let id = record.id
            if var state = try WorkspaceStateRow.fetchOne(db, key: sourceID) {
                state.workspaceID = id
                try state.insert(db)
            } else {
                try WorkspaceStateRow.clean(workspaceID: id).insert(db)
            }
            try db.execute(
                sql: """
                    INSERT INTO slot
                        (workspaceID, slotIndex, componentType, componentSubType, componentManufacturer, name, gain,
                         stateHash, knobs, defaultSnapshot, mute, rotoColor, customName, pan, solo,
                         instrumentNodeID, outputTarget, sends, part, trimDB)
                    SELECT ?, slotIndex, componentType, componentSubType, componentManufacturer, name, gain,
                           stateHash, knobs, defaultSnapshot, mute, rotoColor, customName, pan, solo,
                           instrumentNodeID, outputTarget, sends, part, trimDB
                    FROM slot WHERE workspaceID = ?
                    """,
                arguments: [id, sourceID])
            try db.execute(
                sql: """
                    INSERT INTO bus
                        (workspaceID, busIndex, customName, rotoColor, gain, pan, mute, solo, outputTarget, sends, knobs)
                    SELECT ?, busIndex, customName, rotoColor, gain, pan, mute, solo, outputTarget, sends, knobs
                    FROM bus WHERE workspaceID = ?
                    """,
                arguments: [id, sourceID])
            try db.execute(
                sql: """
                    INSERT INTO pluginNode
                        (workspaceID, ownerKind, ownerID, chain, position, nodeID, componentType, componentSubType,
                         componentManufacturer, name, bypassed, stateHash)
                    SELECT ?, ownerKind, ownerID, chain, position, nodeID, componentType, componentSubType,
                           componentManufacturer, name, bypassed, stateHash
                    FROM pluginNode WHERE workspaceID = ?
                    """,
                arguments: [id, sourceID])
            return record
        }
    }

    /// 表示名だけを変える。**id / slug は不変** — Story・Bounces・Samples のフォルダが迷子にならない
    func renameWorkspace(_ id: String, to name: String) throws {
        try dbQueue.write { db in
            guard var record = try WorkspaceRecord.fetchOne(db, key: id) else { throw WorkspaceError.notFound }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            record.name = trimmed
            record.updatedAt = Date()
            try record.update(db)
        }
    }

    /// アーカイブ / 解除。**最後の 1 つの非アーカイブ Workspace はアーカイブできない**
    func setArchived(_ id: String, _ archived: Bool) throws {
        try dbQueue.write { db in
            guard var record = try WorkspaceRecord.fetchOne(db, key: id) else { throw WorkspaceError.notFound }
            guard record.isArchived != archived else { return }
            if archived {
                let remaining = try WorkspaceRecord
                    .filter(Column("isArchived") == false && Column("id") != id)
                    .fetchCount(db)
                guard remaining > 0 else { throw WorkspaceError.lastActiveWorkspace }
            }
            record.isArchived = archived
            record.updatedAt = Date()
            try record.update(db)
        }
    }

    private static func insertWorkspace(name: String, in db: Database) throws -> WorkspaceRecord {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = trimmed.isEmpty ? "workspace" : trimmed
        let taken = Set(try String.fetchAll(db, sql: "SELECT slug FROM workspace"))
        let slug = WorkspaceRecord.uniqueSlug(for: display, taken: taken)
        let order = (try Int.fetchOne(db, sql: "SELECT MAX(sortOrder) FROM workspace") ?? -1) + 1
        let now = Date()
        let record = WorkspaceRecord(
            id: slug, slug: slug, name: display, isArchived: false, sortOrder: order,
            createdAt: now, updatedAt: now)
        try record.insert(db)
        return record
    }
}

/// Workspace 1 件のメタデータ（design/22）。`id` = 作成時の slug で以後不変
struct WorkspaceRecord: Codable, Equatable, Identifiable, Sendable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "workspace"

    var id: String
    /// ファイルパス用（`[a-z0-9-]+`・一意・不変）— `Bounces/<slug>/`・`Workspaces/<slug>/Samples/`・`stories/<slug>.kdl`
    var slug: String
    /// 表示名（変更可）
    var name: String
    var isArchived: Bool
    var sortOrder: Int
    var createdAt: Date
    var updatedAt: Date

    /// 表示名 → ファイルシステム安全な slug（`[a-z0-9-]+`）
    static func slugify(_ name: String) -> String {
        var out = ""
        var lastWasDash = false
        for scalar in name.lowercased().unicodeScalars {
            if (97...122).contains(scalar.value) || (48...57).contains(scalar.value) {
                out.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash, !out.isEmpty {
                out.append("-")
                lastWasDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "workspace" : out
    }

    static func uniqueSlug(for name: String, taken: Set<String>) -> String {
        let base = slugify(name)
        guard taken.contains(base) else { return base }
        var n = 2
        while taken.contains("\(base)-\(n)") { n += 1 }
        return "\(base)-\(n)"
    }
}

// MARK: - 行の型（DB 表現 ⇄ RackSnapshot）

/// Workspace ごとの状態（旧 rackState のうち Workspace 側の列 + internalBPM）
private struct WorkspaceStateRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "workspaceState"

    var workspaceID: String
    var trackCount: Int
    var selected: Int
    var outputDeviceUID: String?
    var masterGain: Float?
    var masterFXConfigured: Bool?
    var internalBPM: Double?
    var tempoSync: Bool?
    var keyRoot: Int?
    var keyScale: String?
    var synthInput1Slot: Int?
    var secondKeyboardSlot: Int?
    var miniLabSlot: Int?
    var lpd8KnobJack: String?
    var drumOrbits: String?
    var produceSessions: String?

    static let legacyTrackCount = 8

    /// 0 トラックのクリーン状態
    static func clean(workspaceID: String) -> WorkspaceStateRow {
        var snapshot = RackSnapshot(slots: [], selected: 0)
        snapshot.trackCount = RackDatabase.cleanTrackCount
        snapshot.internalBPM = RackDatabase.defaultBPM
        return WorkspaceStateRow(workspaceID: workspaceID, snapshot: snapshot)
    }

    init(workspaceID: String, snapshot: RackSnapshot) {
        self.workspaceID = workspaceID
        trackCount = snapshot.trackCount ?? Self.legacyTrackCount
        selected = snapshot.selected
        outputDeviceUID = snapshot.outputDeviceUID
        masterGain = snapshot.masterGain
        masterFXConfigured = snapshot.masterFX != nil ? true : nil
        internalBPM = snapshot.internalBPM
        tempoSync = snapshot.tempoSync
        keyRoot = snapshot.keyRoot
        keyScale = snapshot.keyScale
        synthInput1Slot = snapshot.synthInput1Slot
        secondKeyboardSlot = snapshot.secondKeyboardSlot
        miniLabSlot = snapshot.miniLabSlot
        lpd8KnobJack = snapshot.lpd8KnobJack
        drumOrbits = snapshot.drumOrbits
        produceSessions = snapshot.produceSessions
    }

    func snapshot(
        slots: [SlotSnapshot],
        buses: [BusSnapshot]?,
        masterFX: [PluginNodeSnapshot]?
    ) -> RackSnapshot {
        var snapshot = RackSnapshot(slots: slots, selected: selected)
        snapshot.trackCount = trackCount
        snapshot.outputDeviceUID = outputDeviceUID
        snapshot.masterGain = masterGain
        snapshot.buses = buses
        snapshot.masterFX = masterFX
        snapshot.internalBPM = internalBPM
        snapshot.keyRoot = keyRoot
        snapshot.keyScale = keyScale
        snapshot.synthInput1Slot = synthInput1Slot
        snapshot.secondKeyboardSlot = secondKeyboardSlot
        snapshot.miniLabSlot = miniLabSlot
        snapshot.tempoSync = tempoSync
        snapshot.lpd8KnobJack = lpd8KnobJack
        snapshot.drumOrbits = drumOrbits
        snapshot.produceSessions = produceSessions
        return snapshot
    }
}

/// アプリ共通（Workspace を切り替えても維持）— activeWorkspaceID と機材・UI 共通設定
private struct AppSettingsRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "appSettings"

    var id: Int = 1
    var activeWorkspaceID: String
    var ledFeedback: Bool?
    var pedalMode: String?
    var pedalInverted: Bool?
    var keystage: String?
    var rotoColors: String?
    var theme: String?

    /// snapshot 側で nil（未指定）の列は既存値を残す — NULL で潰さない（Santa R1 F3）
    static func saveGlobals(of snapshot: RackSnapshot, activeWorkspaceID: String, in db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO appSettings
                    (id, activeWorkspaceID, ledFeedback, pedalMode, pedalInverted, keystage, rotoColors, theme)
                VALUES (1, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    activeWorkspaceID = excluded.activeWorkspaceID,
                    ledFeedback = COALESCE(excluded.ledFeedback, appSettings.ledFeedback),
                    pedalMode = COALESCE(excluded.pedalMode, appSettings.pedalMode),
                    pedalInverted = COALESCE(excluded.pedalInverted, appSettings.pedalInverted),
                    keystage = COALESCE(excluded.keystage, appSettings.keystage),
                    rotoColors = COALESCE(excluded.rotoColors, appSettings.rotoColors),
                    theme = COALESCE(excluded.theme, appSettings.theme)
                """,
            arguments: [
                activeWorkspaceID, snapshot.ledFeedback, snapshot.pedalMode, snapshot.pedalInverted,
                snapshot.keystage, snapshot.rotoColors, snapshot.theme,
            ])
    }

    func apply(to snapshot: inout RackSnapshot) {
        snapshot.ledFeedback = ledFeedback
        snapshot.pedalMode = pedalMode
        snapshot.pedalInverted = pedalInverted
        snapshot.keystage = keystage
        snapshot.rotoColors = rotoColors
        snapshot.theme = theme
    }
}

private struct SlotRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "slot"

    var workspaceID: String
    var slotIndex: Int
    var componentType: UInt32
    var componentSubType: UInt32
    var componentManufacturer: UInt32
    var name: String
    var gain: Double
    var mute: Bool?
    var pan: Float?
    var solo: Bool?
    var rotoColor: Int?
    var customName: String?
    var stateHash: String?
    var knobs: String?
    var defaultSnapshot: String?
    var instrumentNodeID: String?
    var outputTarget: String?
    var sends: String?
    var part: String?
    var trimDB: Double?

    init(workspaceID: String, snapshot: SlotSnapshot, stateHash: String?) {
        self.workspaceID = workspaceID
        slotIndex = snapshot.index
        componentType = snapshot.componentType
        componentSubType = snapshot.componentSubType
        componentManufacturer = snapshot.componentManufacturer
        name = snapshot.name
        gain = Double(snapshot.gain)
        mute = snapshot.mute
        pan = snapshot.pan
        solo = snapshot.solo
        rotoColor = snapshot.rotoColor.map(Int.init)
        customName = snapshot.customName
        self.stateHash = stateHash
        knobs = JSONColumn.encode(snapshot.knobs)
        defaultSnapshot = JSONColumn.encode(snapshot.defaultSnapshot)
        instrumentNodeID = snapshot.instrumentNodeID?.uuidString
        outputTarget = snapshot.outputTarget?.persistedString
        sends = JSONColumn.encode(snapshot.sends)
        part = snapshot.part?.rawValue
        trimDB = snapshot.trimDB.map(Double.init)
    }

    func snapshot(state: Data?, drafts: [Draft]?) -> SlotSnapshot {
        var snap = SlotSnapshot(
            index: slotIndex,
            componentType: componentType,
            componentSubType: componentSubType,
            componentManufacturer: componentManufacturer,
            name: name,
            gain: Float(gain),
            mute: mute,
            pan: pan,
            solo: solo,
            rotoColor: rotoColor.map(UInt8.init),
            customName: customName,
            state: state,
            knobs: JSONColumn.decode(knobs, as: [FaceKnobMapping].self),
            drafts: drafts,
            defaultSnapshot: JSONColumn.decode(defaultSnapshot, as: Draft.self))
        snap.instrumentNodeID = instrumentNodeID.flatMap(UUID.init(uuidString:))
        snap.outputTarget = AudioOutputTarget(persistedString: outputTarget)
        snap.sends = JSONColumn.decode(sends, as: [Int: Float].self)
        snap.part = part.flatMap(BandPart.init(rawValue:))  // 未知値は nil（推論へ fail-open）
        snap.trimDB = trimDB.map(Float.init)
        return snap
    }

    func upsertPreservingState(_ db: Database, hasNewState: Bool) throws {
        if hasNewState {
            try save(db)
            return
        }
        try db.execute(
            sql: """
                INSERT INTO slot
                    (workspaceID, slotIndex, componentType, componentSubType, componentManufacturer,
                     name, gain, mute, pan, solo, rotoColor, customName, stateHash, knobs,
                     defaultSnapshot, instrumentNodeID, outputTarget, sends, part, trimDB)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(workspaceID, slotIndex) DO UPDATE SET
                    componentType = excluded.componentType,
                    componentSubType = excluded.componentSubType,
                    componentManufacturer = excluded.componentManufacturer,
                    name = excluded.name,
                    gain = excluded.gain,
                    mute = excluded.mute,
                    pan = excluded.pan,
                    solo = excluded.solo,
                    rotoColor = excluded.rotoColor,
                    customName = excluded.customName,
                    knobs = excluded.knobs,
                    defaultSnapshot = excluded.defaultSnapshot,
                    instrumentNodeID = excluded.instrumentNodeID,
                    outputTarget = excluded.outputTarget,
                    sends = excluded.sends,
                    part = excluded.part,
                    trimDB = excluded.trimDB
                """,
            arguments: [
                workspaceID, slotIndex, componentType, componentSubType, componentManufacturer,
                name, gain, mute, pan, solo, rotoColor, customName, knobs,
                defaultSnapshot, instrumentNodeID, outputTarget, sends, part, trimDB,
            ])
    }
}

private struct DraftRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "draft"

    var id: String
    var slotIndex: Int
    var componentType: UInt32
    var componentSubType: UInt32
    var componentManufacturer: UInt32
    var name: String
    var gain: Double
    var stateHash: String?
    var knobs: String?
    var savedAt: Date
    var instrumentNodeID: String?
    var trimDB: Double?

    init(draft: Draft, slotIndex: Int, stateHash: String?) {
        id = draft.id.uuidString
        self.slotIndex = slotIndex
        componentType = draft.componentType
        componentSubType = draft.componentSubType
        componentManufacturer = draft.componentManufacturer
        name = draft.name
        gain = Double(draft.gain)
        self.stateHash = stateHash
        knobs = JSONColumn.encode(draft.knobs)
        savedAt = draft.savedAt
        instrumentNodeID = draft.instrumentNodeID?.uuidString
        trimDB = draft.trimDB.map(Double.init)
    }

    func draft(state: Data?) -> Draft {
        Draft(
            id: UUID(uuidString: id) ?? UUID(),
            componentType: componentType,
            componentSubType: componentSubType,
            componentManufacturer: componentManufacturer,
            name: name,
            gain: Float(gain),
            state: state,
            knobs: JSONColumn.decode(knobs, as: [FaceKnobMapping].self),
            savedAt: savedAt,
            instrumentNodeID: instrumentNodeID.flatMap(UUID.init(uuidString:)),
            trimDB: trimDB.map(Float.init))
    }

    func upsertPreservingState(_ db: Database, hasNewState: Bool) throws {
        if hasNewState {
            try save(db)
            return
        }
        try db.execute(
            sql: """
                INSERT INTO draft
                    (id, slotIndex, componentType, componentSubType, componentManufacturer,
                     name, gain, stateHash, knobs, savedAt, instrumentNodeID, trimDB)
                VALUES (?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    slotIndex = excluded.slotIndex,
                    name = excluded.name,
                    gain = excluded.gain,
                    knobs = excluded.knobs,
                    savedAt = excluded.savedAt,
                    instrumentNodeID = excluded.instrumentNodeID,
                    trimDB = excluded.trimDB
                """,
            arguments: [
                id, slotIndex, componentType, componentSubType, componentManufacturer,
                name, gain, knobs, savedAt, instrumentNodeID, trimDB,
            ])
    }
}

private struct PluginNodeRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "pluginNode"

    var workspaceID: String
    var ownerKind: String
    var ownerID: String
    var chain: String
    var position: Int
    var nodeID: String
    var componentType: UInt32
    var componentSubType: UInt32
    var componentManufacturer: UInt32
    var name: String
    var bypassed: Bool?
    var stateHash: String?

    init(
        workspaceID: String,
        ownerKind: String,
        ownerID: String,
        chain: String,
        position: Int,
        snapshot: PluginNodeSnapshot,
        stateHash: String?
    ) {
        self.workspaceID = workspaceID
        self.ownerKind = ownerKind
        self.ownerID = ownerID
        self.chain = chain
        self.position = position
        self.nodeID = snapshot.id.uuidString
        self.componentType = snapshot.componentType
        self.componentSubType = snapshot.componentSubType
        self.componentManufacturer = snapshot.componentManufacturer
        self.name = snapshot.name
        self.bypassed = snapshot.bypassed
        self.stateHash = stateHash
    }

    func snapshot(state: Data?) -> PluginNodeSnapshot {
        PluginNodeSnapshot(
            id: UUID(uuidString: nodeID) ?? UUID(),
            componentType: componentType,
            componentSubType: componentSubType,
            componentManufacturer: componentManufacturer,
            name: name,
            bypassed: bypassed,
            state: state)
    }
}

private struct BusRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "bus"

    var workspaceID: String
    var busIndex: Int
    var customName: String?
    var rotoColor: Int?
    var gain: Double
    var pan: Float?
    var mute: Bool?
    var solo: Bool?
    var outputTarget: String?
    var sends: String?
    var knobs: String?

    init(workspaceID: String, snapshot: BusSnapshot) {
        self.workspaceID = workspaceID
        busIndex = snapshot.index
        customName = snapshot.customName
        rotoColor = snapshot.rotoColor.map(Int.init)
        gain = Double(snapshot.gain)
        pan = snapshot.pan
        mute = snapshot.mute
        solo = snapshot.solo
        outputTarget = snapshot.outputTarget?.persistedString
        sends = JSONColumn.encode(snapshot.sends)
        knobs = JSONColumn.encode(snapshot.knobs)
    }

    func snapshot(audioFX: [PluginNodeSnapshot]?) -> BusSnapshot {
        BusSnapshot(
            index: busIndex,
            customName: customName,
            rotoColor: rotoColor.map(UInt8.init),
            gain: Float(gain),
            pan: pan,
            mute: mute,
            solo: solo,
            audioFX: audioFX,
            outputTarget: AudioOutputTarget(persistedString: outputTarget),
            sends: JSONColumn.decode(sends, as: [Int: Float].self),
            knobs: JSONColumn.decode(knobs, as: [FaceKnobMapping].self))
    }
}

/// この Workspace の行のうち、snapshot に無い index を落とす（他 Workspace の行には触れない）
private func deleteMissing(
    _ db: Database, table: String, column: String, workspaceID: String, keeping indices: Set<Int>
) throws {
    if indices.isEmpty {
        try db.execute(sql: "DELETE FROM \(table) WHERE workspaceID = ?", arguments: [workspaceID])
    } else {
        let list = indices.map(String.init).joined(separator: ",")
        try db.execute(
            sql: "DELETE FROM \(table) WHERE workspaceID = ? AND \(column) NOT IN (\(list))",
            arguments: [workspaceID])
    }
}

/// 共有棚: snapshot が覆う席（`seats`）の棚のうち、snapshot に無い draft を落とす
private func Draft_deleteMissing(_ db: Database, seats: [ClosedRange<Int>], keeping ids: Set<String>) throws {
    guard !seats.isEmpty else { return }
    let rangeClause = seats.map { _ in "slotIndex BETWEEN ? AND ?" }.joined(separator: " OR ")
    let placeholders = ids.map { _ in "?" }.joined(separator: ",")
    let keepClause = ids.isEmpty ? "" : " AND id NOT IN (\(placeholders))"
    let bounds: [any DatabaseValueConvertible] = seats.flatMap { [$0.lowerBound, $0.upperBound] }
    try db.execute(
        sql: "DELETE FROM draft WHERE (\(rangeClause))\(keepClause)",
        arguments: StatementArguments(bounds + Array(ids)))
}

enum JSONColumn {
    static func encode<T: Encodable>(_ value: T?) -> String? {
        guard let value else { return nil }
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode<T: Decodable>(_ text: String?, as type: T.Type) -> T? {
        guard let text, let data = text.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
