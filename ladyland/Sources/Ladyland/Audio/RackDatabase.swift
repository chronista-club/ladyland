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

        return migrator
    }

    // MARK: - 保存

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

    private func write(
        _ snapshot: RackSnapshot, includeBlobs: Bool, to db: Database
    ) throws {
        try RackStateRow(snapshot: snapshot).save(db)

        // 軽い保存では (ownerKind, ownerID, chain, nodeID) を第一キーにして既存 stateHash を引き、
        // オーナー間（slot / draft / default）の衝突を構造的に防ぐ。slot 間の移動（swap / promote）のみ
        // 旧 slot オーナーからのフォールバックを許す。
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
                sql: "SELECT ownerKind, ownerID, chain, nodeID, stateHash FROM pluginNode WHERE stateHash IS NOT NULL")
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

            try SlotRow(snapshot: strippedSlot, stateHash: hash)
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
            try BusRow(snapshot: bus).save(db)
            try collectNodes(bus.audioFX, ownerKind: "bus", ownerID: String(bus.index), chain: "audioFX")
        }
        try Bus_deleteMissing(db, keeping: liveBusIndices)

        // Master FX
        if let masterFX = snapshot.masterFX {
            try collectNodes(masterFX, ownerKind: "master", ownerID: "master", chain: "audioFX")
        }

        // pluginNode を現在のスナップショット集合で一括置換
        try db.execute(sql: "DELETE FROM pluginNode")
        for pRow in pluginRows {
            try pRow.insert(db)
        }

        try Slot_deleteMissing(db, keeping: liveSlotIndices)
        try Draft_deleteMissing(db, keeping: liveDraftIDs)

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

    // MARK: - 読み込み（起動時の 1 回だけ）

    func load() throws -> RackSnapshot? {
        try dbQueue.read { db in
            guard let state = try RackStateRow.fetchOne(db) else { return nil }
            let draftRows = try DraftRow.order(Column("savedAt")).fetchAll(db)
            let draftsBySlot = Dictionary(grouping: draftRows, by: \.slotIndex)

            let allPluginRows = try PluginNodeRow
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

            var slots: [SlotSnapshot] = []
            for row in try SlotRow.order(Column("slotIndex")).fetchAll(db) {
                let slotOwnerID = String(row.slotIndex)
                let drafts = try (draftsBySlot[row.slotIndex] ?? []).map { dRow -> Draft in
                    var d = dRow.draft(state: try self.blob(dRow.stateHash, in: db))
                    d.midiFX = try loadChain(ownerKind: "draft", ownerID: dRow.id, chain: "midiFX")
                    d.audioFX = try loadChain(ownerKind: "draft", ownerID: dRow.id, chain: "audioFX")
                    return d
                }
                var snap = row.snapshot(
                    state: try self.blob(row.stateHash, in: db),
                    drafts: drafts.isEmpty ? nil : drafts)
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

            let busRows = try BusRow.order(Column("busIndex")).fetchAll(db)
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

            return state.snapshot(
                slots: slots,
                buses: buses.isEmpty ? nil : buses,
                masterFX: masterFX)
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
            try RackStateRow.fetchCount(db) == 0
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
}

// MARK: - 行の型（DB 表現 ⇄ RackSnapshot）

private struct RackStateRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "rackState"

    var id: Int = 1
    var trackCount: Int
    var selected: Int
    var outputDeviceUID: String?
    var masterGain: Float?
    var keyRoot: Int?
    var keyScale: String?
    var ledFeedback: Bool?
    var pedalMode: String?
    var pedalInverted: Bool?
    var synthInput1Slot: Int?
    var secondKeyboardSlot: Int?
    var miniLabSlot: Int?
    var keystage: String?
    var rotoColors: String?
    var theme: String?
    var tempoSync: Bool?
    var lpd8KnobJack: String?
    var masterFXConfigured: Bool?
    var drumOrbits: String?

    static let legacyTrackCount = 8

    init(snapshot: RackSnapshot) {
        trackCount = snapshot.trackCount ?? Self.legacyTrackCount
        selected = snapshot.selected
        outputDeviceUID = snapshot.outputDeviceUID
        masterGain = snapshot.masterGain
        keyRoot = snapshot.keyRoot
        keyScale = snapshot.keyScale
        ledFeedback = snapshot.ledFeedback
        pedalMode = snapshot.pedalMode
        pedalInverted = snapshot.pedalInverted
        synthInput1Slot = snapshot.synthInput1Slot
        secondKeyboardSlot = snapshot.secondKeyboardSlot
        miniLabSlot = snapshot.miniLabSlot
        keystage = snapshot.keystage
        rotoColors = snapshot.rotoColors
        theme = snapshot.theme
        tempoSync = snapshot.tempoSync
        lpd8KnobJack = snapshot.lpd8KnobJack
        masterFXConfigured = snapshot.masterFX != nil ? true : nil
        drumOrbits = snapshot.drumOrbits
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
        snapshot.keyRoot = keyRoot
        snapshot.keyScale = keyScale
        snapshot.ledFeedback = ledFeedback
        snapshot.pedalMode = pedalMode
        snapshot.pedalInverted = pedalInverted
        snapshot.synthInput1Slot = synthInput1Slot
        snapshot.secondKeyboardSlot = secondKeyboardSlot
        snapshot.miniLabSlot = miniLabSlot
        snapshot.keystage = keystage
        snapshot.rotoColors = rotoColors
        snapshot.theme = theme
        snapshot.tempoSync = tempoSync
        snapshot.lpd8KnobJack = lpd8KnobJack
        snapshot.drumOrbits = drumOrbits
        return snapshot
    }
}

private struct SlotRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "slot"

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

    init(snapshot: SlotSnapshot, stateHash: String?) {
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
                    (slotIndex, componentType, componentSubType, componentManufacturer,
                     name, gain, mute, pan, solo, rotoColor, customName, stateHash, knobs,
                     defaultSnapshot, instrumentNodeID, outputTarget, sends, part)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(slotIndex) DO UPDATE SET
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
                    part = excluded.part
                """,
            arguments: [
                slotIndex, componentType, componentSubType, componentManufacturer,
                name, gain, mute, pan, solo, rotoColor, customName, knobs,
                defaultSnapshot, instrumentNodeID, outputTarget, sends, part,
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
            instrumentNodeID: instrumentNodeID.flatMap(UUID.init(uuidString:)))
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
                     name, gain, stateHash, knobs, savedAt, instrumentNodeID)
                VALUES (?, ?, ?, ?, ?, ?, ?, NULL, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    slotIndex = excluded.slotIndex,
                    name = excluded.name,
                    gain = excluded.gain,
                    knobs = excluded.knobs,
                    savedAt = excluded.savedAt,
                    instrumentNodeID = excluded.instrumentNodeID
                """,
            arguments: [
                id, slotIndex, componentType, componentSubType, componentManufacturer,
                name, gain, knobs, savedAt, instrumentNodeID,
            ])
    }
}

private struct PluginNodeRow: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "pluginNode"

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
        ownerKind: String,
        ownerID: String,
        chain: String,
        position: Int,
        snapshot: PluginNodeSnapshot,
        stateHash: String?
    ) {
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

    init(snapshot: BusSnapshot) {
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

private func Slot_deleteMissing(_ db: Database, keeping indices: Set<Int>) throws {
    if indices.isEmpty {
        try db.execute(sql: "DELETE FROM slot")
    } else {
        let list = indices.map(String.init).joined(separator: ",")
        try db.execute(sql: "DELETE FROM slot WHERE slotIndex NOT IN (\(list))")
    }
}

private func Bus_deleteMissing(_ db: Database, keeping indices: Set<Int>) throws {
    if indices.isEmpty {
        try db.execute(sql: "DELETE FROM bus")
    } else {
        let list = indices.map(String.init).joined(separator: ",")
        try db.execute(sql: "DELETE FROM bus WHERE busIndex NOT IN (\(list))")
    }
}

private func Draft_deleteMissing(_ db: Database, keeping ids: Set<String>) throws {
    if ids.isEmpty {
        try db.execute(sql: "DELETE FROM draft")
    } else {
        let placeholders = ids.map { _ in "?" }.joined(separator: ",")
        try db.execute(
            sql: "DELETE FROM draft WHERE id NOT IN (\(placeholders))",
            arguments: StatementArguments(Array(ids)))
    }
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
