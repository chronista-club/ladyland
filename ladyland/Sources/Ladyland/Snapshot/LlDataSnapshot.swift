//! lldata スナップショット — 状態の書き出しと部分ロード（design/06 §8・design/17 スタック/Bus 拡張）。

import AVFoundation
import CryptoKit
import Foundation

struct LlDataSnapshot {
    static let formatVersion = 1

    struct Globals: Equatable {
        var trackCount: Int?
        var selected: Int?
        var outputDeviceUID: String?
        var masterGain: Float? = nil
        var keyRoot: Int?
        var keyScale: String?
        var ledFeedback: Bool?
        var theme: String?
        var pedalMode: String? = nil
        var pedalInverted: Bool? = nil
        var synthInput1Slot: Int? = nil
        var secondKeyboardSlot: Int? = nil
        var miniLabSlot: Int? = nil
        var keystage: String? = nil
        var rotoColors: String? = nil
        var tempoSync: Bool? = nil
        var lpd8KnobJack: String? = nil
        var drumOrbits: String? = nil
        var produceSessions: String? = nil
    }

    var globals = Globals()
    var slots: [SlotSnapshot] = []
    var buses: [BusSnapshot] = []
    var masterFX: [PluginNodeSnapshot]? = nil
    var exportedAt: Date = Date(timeIntervalSince1970: 0)

    // MARK: - 書き出し

    /// 既定の書き出し名。`workspace` = アクティブ Workspace の slug（どの作業場の写しか分かる — design/22）
    static func fileName(for date: Date, workspace: String? = nil) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let scope = workspace.map { "\($0)-" } ?? ""
        return "lldata-snapshot-\(scope)\(formatter.string(from: date)).kdl"
    }

    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func export(_ snapshot: RackSnapshot, at date: Date, includeBlobs: Bool = true)
        -> String
    {
        var nodes: [KDLNode] = [schemaNode(includeBlobs: includeBlobs)]

        var rack = KDLNode(name: "rack")
        rack.props["exportedAt"] = .string(timestampFormatter.string(from: date))
        if let count = snapshot.trackCount { rack.props["trackCount"] = .int(count) }
        rack.props["selected"] = .int(snapshot.selected)
        if let masterGain = snapshot.masterGain {
            rack.props["masterGain"] = .double(Double(masterGain))
        }
        if let uid = snapshot.outputDeviceUID {
            rack.children.append(KDLNode(name: "output", props: ["uid": .string(uid)]))
        }
        if let root = snapshot.keyRoot, let scale = snapshot.keyScale {
            rack.children.append(
                KDLNode(name: "key", props: ["root": .int(root), "scale": .string(scale)]))
        }
        if let led = snapshot.ledFeedback {
            rack.children.append(KDLNode(name: "led", props: ["feedback": .bool(led)]))
        }
        if let theme = snapshot.theme {
            rack.children.append(KDLNode(name: "theme", props: ["value": .string(theme)]))
        }
        if let value = snapshot.pedalMode {
            rack.children.append(KDLNode(name: "pedal", props: ["mode": .string(value)]))
        }
        if let value = snapshot.pedalInverted {
            rack.children.append(KDLNode(name: "pedalInverted", props: ["value": .bool(value)]))
        }
        if let value = snapshot.synthInput1Slot {
            rack.children.append(KDLNode(name: "synthInput1", props: ["slot": .int(value)]))
        }
        if let value = snapshot.secondKeyboardSlot {
            rack.children.append(KDLNode(name: "secondKeyboard", props: ["slot": .int(value)]))
        }
        if let value = snapshot.miniLabSlot {
            rack.children.append(KDLNode(name: "miniLab", props: ["slot": .int(value)]))
        }
        if let value = snapshot.keystage {
            rack.children.append(KDLNode(name: "keystage", props: ["json": .string(value)]))
        }
        if let value = snapshot.rotoColors {
            rack.children.append(KDLNode(name: "rotoColors", props: ["json": .string(value)]))
        }
        if let value = snapshot.lpd8KnobJack {
            rack.children.append(KDLNode(name: "lpd8Knobs", props: ["jack": .string(value)]))
        }
        if let value = snapshot.tempoSync {
            rack.children.append(KDLNode(name: "tempoSync", props: ["enabled": .bool(value)]))
        }
        if let value = snapshot.drumOrbits {
            rack.children.append(KDLNode(name: "drumOrbits", props: ["json": .string(value)]))
        }
        if let value = snapshot.produceSessions {
            rack.children.append(KDLNode(name: "produceSessions", props: ["json": .string(value)]))
        }
        nodes.append(rack)

        var blobs: [String: Data] = [:]
        func reference(_ data: Data?) -> String? {
            guard includeBlobs, let data, !data.isEmpty else { return nil }
            let hash = RackDatabase.hash(data)
            blobs[hash] = data
            return hash
        }

        func emitPluginNodes(_ list: [PluginNodeSnapshot]?, tag: String) -> [KDLNode] {
            (list ?? []).map { fx in
                var child = KDLNode(name: tag)
                child.props["id"] = .string(fx.id.uuidString)
                child.props["name"] = .string(fx.name)
                child.props["type"] = .int(Int(fx.componentType))
                child.props["subType"] = .int(Int(fx.componentSubType))
                child.props["manufacturer"] = .int(Int(fx.componentManufacturer))
                if fx.bypassed == true { child.props["bypassed"] = .bool(true) }
                if let hash = reference(fx.state) { child.props["state"] = .string(hash) }
                return child
            }
        }

        func emitKnobs(_ list: [FaceKnobMapping]?) -> [KDLNode] {
            (list ?? []).map { knob in
                var props: [String: KDLValue] = [
                    "cc": .int(knob.knob),
                    "address": .int(Int(knob.address)),
                    "name": .string(knob.name),
                    "alias": knob.alias.map(KDLValue.string) ?? .string(""),
                    "color": knob.color.map { .int(Int($0)) } ?? .int(-1),
                ]
                if let nodeID = knob.nodeID {
                    props["nodeID"] = .string(nodeID.uuidString)
                }
                if let pluginName = knob.pluginName, !pluginName.isEmpty {
                    props["plugin"] = .string(pluginName)
                }
                return KDLNode(name: "knob", props: props)
            }
        }

        func emitSends(_ sends: [Int: Float]?) -> [KDLNode] {
            (sends ?? [:])
                .filter { $0.value > 0 }
                .sorted { $0.key < $1.key }
                .map { busIdx, level in
                    KDLNode(
                        name: "send",
                        props: ["bus": .int(busIdx), "level": .double(Double(level))])
                }
        }

        func emitDraftNode(_ draft: Draft, tag: String) -> KDLNode {
            var child = KDLNode(name: tag)
            child.props["id"] = .string(draft.id.uuidString)
            child.props["name"] = .string(draft.name)
            child.props["gain"] = .double(Double(draft.gain))
            if let trim = draft.trimDB.flatMap(AudioGainMath.persistedTrimDB) { child.props["trimDB"] = .double(Double(trim)) }
            child.props["type"] = .int(Int(draft.componentType))
            child.props["subType"] = .int(Int(draft.componentSubType))
            child.props["manufacturer"] = .int(Int(draft.componentManufacturer))
            child.props["savedAt"] = .string(timestampFormatter.string(from: draft.savedAt))
            if let instID = draft.instrumentNodeID {
                child.props["instrumentNodeID"] = .string(instID.uuidString)
            }
            if let hash = reference(draft.state) { child.props["state"] = .string(hash) }
            child.children.append(contentsOf: emitPluginNodes(draft.midiFX, tag: "midiFX"))
            child.children.append(contentsOf: emitPluginNodes(draft.audioFX, tag: "audioFX"))
            child.children.append(contentsOf: emitKnobs(draft.knobs))
            return child
        }

        for slot in snapshot.slots.sorted(by: { $0.index < $1.index }) {
            var node = KDLNode(name: "slot", args: [.int(slot.index)])
            node.props["name"] = .string(slot.name)
            node.props["gain"] = .double(Double(slot.gain))
            if let trim = slot.trimDB.flatMap(AudioGainMath.persistedTrimDB) { node.props["trimDB"] = .double(Double(trim)) }
            if slot.mute == true { node.props["mute"] = .bool(true) }
            if let pan = slot.pan, abs(pan) > 0.0001 { node.props["pan"] = .double(Double(pan)) }
            if slot.solo == true { node.props["solo"] = .bool(true) }
            if let color = slot.rotoColor { node.props["rotoColor"] = .int(Int(color)) }
            if let custom = slot.customName { node.props["customName"] = .string(custom) }
            if let part = slot.part { node.props["part"] = .string(part.rawValue) }
            node.props["type"] = .int(Int(slot.componentType))
            node.props["subType"] = .int(Int(slot.componentSubType))
            node.props["manufacturer"] = .int(Int(slot.componentManufacturer))
            if let instID = slot.instrumentNodeID {
                node.props["instrumentNodeID"] = .string(instID.uuidString)
            }
            if let output = slot.outputTarget, output != .master {
                node.props["output"] = .string(output.persistedString)
            }
            if let hash = reference(slot.state) { node.props["state"] = .string(hash) }

            node.children.append(contentsOf: emitPluginNodes(slot.midiFX, tag: "midiFX"))
            node.children.append(contentsOf: emitPluginNodes(slot.audioFX, tag: "audioFX"))
            node.children.append(contentsOf: emitSends(slot.sends))
            node.children.append(contentsOf: emitKnobs(slot.knobs))
            for draft in slot.drafts ?? [] {
                node.children.append(emitDraftNode(draft, tag: "draft"))
            }
            if let defaultSnapshot = slot.defaultSnapshot {
                node.children.append(emitDraftNode(defaultSnapshot, tag: "default"))
            }
            nodes.append(node)
        }

        for bus in (snapshot.buses ?? []).sorted(by: { $0.index < $1.index }) {
            var node = KDLNode(name: "bus", args: [.int(bus.index)])
            node.props["gain"] = .double(Double(bus.gain))
            if let custom = bus.customName { node.props["customName"] = .string(custom) }
            if let color = bus.rotoColor { node.props["rotoColor"] = .int(Int(color)) }
            if let pan = bus.pan, abs(pan) > 0.0001 { node.props["pan"] = .double(Double(pan)) }
            if bus.mute == true { node.props["mute"] = .bool(true) }
            if bus.solo == true { node.props["solo"] = .bool(true) }
            if let output = bus.outputTarget, output != .master {
                node.props["output"] = .string(output.persistedString)
            }
            node.children.append(contentsOf: emitPluginNodes(bus.audioFX, tag: "audioFX"))
            node.children.append(contentsOf: emitSends(bus.sends))
            node.children.append(contentsOf: emitKnobs(bus.knobs))
            nodes.append(node)
        }

        if let masterFX = snapshot.masterFX {
            var masterNode = KDLNode(name: "master")
            masterNode.props["configured"] = .bool(true)
            masterNode.children.append(contentsOf: emitPluginNodes(masterFX, tag: "audioFX"))
            nodes.append(masterNode)
        }

        for hash in blobs.keys.sorted() {
            let data = blobs[hash]!
            var node = KDLNode(name: "blob", args: [.string(hash)])
            node.props["bytes"] = .int(data.count)
            node.props["encoding"] = .string("base64")
            node.children.append(
                KDLNode(name: "data", args: [.string(data.base64EncodedString())]))
            nodes.append(node)
        }

        return header(at: date, includeBlobs: includeBlobs) + KDLMini.emit(nodes)
    }

    private static func header(at date: Date, includeBlobs: Bool) -> String {
        """
        // ladyland スナップショット（lldata）— \(timestampFormatter.string(from: date))
        //
        // 動いている状態の SSOT は ladyland.sqlite（spec/05）。これは**持ち出す姿**で、
        // 席ごとに部分ロードできる。schema ノードがこのファイルの読み方を持つ。
        \(includeBlobs ? "// 音色は内容アドレスの blob として同梱（base64）。" : "// 構造のみ（音色 blob なし）。")

        """
    }

    private static func schemaNode(includeBlobs: Bool) -> KDLNode {
        var schema = KDLNode(name: "schema", args: [.string("lldata-snapshot")])
        schema.props["version"] = .int(formatVersion)
        schema.props["blobs"] = .bool(includeBlobs)
        schema.children = [
            KDLNode(
                name: "node", args: [.string("rack")],
                props: ["doc": .string("ラック全体（総数・選択・出力・キー・LED）")]),
            KDLNode(
                name: "node", args: [.string("slot")],
                props: [
                    "doc": .string(
                        "席 1 つ = 部分ロードの単位。第 1 引数が席番号（0 起点、= トラック総数 はドラム席）")
                ]),
            KDLNode(
                name: "node", args: [.string("bus")],
                props: ["doc": .string("常設 Bus ストリップ（0-7 = Bus 1〜8）")]),
            KDLNode(
                name: "node", args: [.string("master")],
                props: ["doc": .string("Master Audio FX スタック")]),
            KDLNode(
                name: "node", args: [.string("knob")],
                props: ["doc": .string("Track ノブの割当（cc = Ctrl 番号 0-127 / 128 = PB）")]),
            KDLNode(
                name: "node", args: [.string("draft")],
                props: ["doc": .string("席の棚の 1 着（工房と舞台の分離。design/06 §8）")]),
            KDLNode(
                name: "node", args: [.string("blob")],
                props: ["doc": .string("音色（AU fullState）。sha256 の内容アドレスで席・棚・FX から参照")]),
        ]
        return schema
    }

    // MARK: - 読み込み

    enum ImportError: Error, CustomStringConvertible {
        case notLlData
        case unsupportedVersion(Int)
        case missingBlob(String)

        var description: String {
            switch self {
            case .notLlData: return "lldata スナップショットではありません"
            case .unsupportedVersion(let version):
                return "未対応の版です（version \(version)。このアプリは \(formatVersion) まで）"
            case .missingBlob(let hash): return "音色 blob が見つかりません（\(hash.prefix(8))…）"
            }
        }
    }

    static func `import`(_ text: String) throws -> LlDataSnapshot {
        let nodes = try KDLMini.parse(text)
        guard let schema = nodes.first(where: { $0.name == "schema" }),
              schema.args.first?.stringValue == "lldata-snapshot"
        else { throw ImportError.notLlData }
        let version = schema["version"]?.intValue ?? 0
        guard version <= formatVersion else { throw ImportError.unsupportedVersion(version) }

        var blobs: [String: Data] = [:]
        for node in nodes where node.name == "blob" {
            guard let hash = node.args.first?.stringValue,
                  let base64 = node.child(named: "data")?.args.first?.stringValue,
                  let data = Data(base64Encoded: base64)
            else { continue }
            blobs[hash] = data
        }

        func parsePluginNodes(in parent: KDLNode, tag: String) -> [PluginNodeSnapshot]? {
            let parsed = parent.children(named: tag).map { child in
                PluginNodeSnapshot(
                    id: child["id"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? UUID(),
                    componentType: UInt32(child["type"]?.intValue ?? 0),
                    componentSubType: UInt32(child["subType"]?.intValue ?? 0),
                    componentManufacturer: UInt32(child["manufacturer"]?.intValue ?? 0),
                    name: child["name"]?.stringValue ?? "",
                    bypassed: child["bypassed"]?.boolValue,
                    state: child["state"]?.stringValue.flatMap { blobs[$0] })
            }
            return parsed.isEmpty ? nil : parsed
        }

        func parseSends(in parent: KDLNode) -> [Int: Float]? {
            var dict: [Int: Float] = [:]
            for child in parent.children(named: "send") {
                if let busIdx = child["bus"]?.intValue,
                   let level = child["level"]?.doubleValue,
                   level > 0
                {
                    dict[busIdx] = Float(level)
                }
            }
            return dict.isEmpty ? nil : dict
        }

        func parseDraft(_ child: KDLNode) -> Draft {
            Draft(
                id: child["id"]?.stringValue.flatMap(UUID.init(uuidString:)) ?? UUID(),
                componentType: UInt32(child["type"]?.intValue ?? 0),
                componentSubType: UInt32(child["subType"]?.intValue ?? 0),
                componentManufacturer: UInt32(child["manufacturer"]?.intValue ?? 0),
                name: child["name"]?.stringValue ?? "",
                gain: Float(child["gain"]?.doubleValue ?? 0.8),
                state: child["state"]?.stringValue.flatMap { blobs[$0] },
                knobs: knobs(in: child),
                savedAt: child["savedAt"]?.stringValue.flatMap(timestampFormatter.date(from:))
                    ?? Date(timeIntervalSince1970: 0),
                instrumentNodeID: child["instrumentNodeID"]?.stringValue.flatMap(UUID.init(uuidString:)),
                midiFX: parsePluginNodes(in: child, tag: "midiFX"),
                audioFX: parsePluginNodes(in: child, tag: "audioFX"),
                trimDB: child["trimDB"]?.doubleValue.map(Float.init))
        }

        var snapshot = LlDataSnapshot()
        if let rack = nodes.first(where: { $0.name == "rack" }) {
            snapshot.globals = Globals(
                trackCount: rack["trackCount"]?.intValue,
                selected: rack["selected"]?.intValue,
                outputDeviceUID: rack.child(named: "output")?["uid"]?.stringValue,
                masterGain: rack["masterGain"]?.doubleValue.map(Float.init),
                keyRoot: rack.child(named: "key")?["root"]?.intValue,
                keyScale: rack.child(named: "key")?["scale"]?.stringValue,
                ledFeedback: rack.child(named: "led")?["feedback"]?.boolValue,
                theme: rack.child(named: "theme")?["value"]?.stringValue,
                pedalMode: rack.child(named: "pedal")?["mode"]?.stringValue,
                pedalInverted: rack.child(named: "pedalInverted")?["value"]?.boolValue,
                synthInput1Slot: rack.child(named: "synthInput1")?["slot"]?.intValue,
                secondKeyboardSlot: rack.child(named: "secondKeyboard")?["slot"]?.intValue,
                miniLabSlot: rack.child(named: "miniLab")?["slot"]?.intValue,
                keystage: rack.child(named: "keystage")?["json"]?.stringValue,
                rotoColors: rack.child(named: "rotoColors")?["json"]?.stringValue,
                tempoSync: rack.child(named: "tempoSync")?["enabled"]?.boolValue,
                lpd8KnobJack: rack.child(named: "lpd8Knobs")?["jack"]?.stringValue,
                drumOrbits: rack.child(named: "drumOrbits")?["json"]?.stringValue,
                produceSessions: rack.child(named: "produceSessions")?["json"]?.stringValue)
            if let stamp = rack["exportedAt"]?.stringValue,
               let date = timestampFormatter.date(from: stamp)
            {
                snapshot.exportedAt = date
            }
        }

        for node in nodes where node.name == "slot" {
            guard let index = node.args.first?.intValue else { continue }
            let drafts = node.children(named: "draft").map(parseDraft)
            let defaultSnapshot = node.child(named: "default").map(parseDraft)
            var slotSnap = SlotSnapshot(
                index: index,
                componentType: UInt32(node["type"]?.intValue ?? 0),
                componentSubType: UInt32(node["subType"]?.intValue ?? 0),
                componentManufacturer: UInt32(node["manufacturer"]?.intValue ?? 0),
                name: node["name"]?.stringValue ?? "",
                gain: Float(node["gain"]?.doubleValue ?? 0.8),
                mute: node["mute"]?.boolValue,
                pan: node["pan"]?.doubleValue.map(Float.init),
                solo: node["solo"]?.boolValue,
                rotoColor: node["rotoColor"]?.intValue.map(UInt8.init),
                customName: node["customName"]?.stringValue,
                state: node["state"]?.stringValue.flatMap { blobs[$0] },
                knobs: knobs(in: node),
                drafts: drafts.isEmpty ? nil : drafts,
                defaultSnapshot: defaultSnapshot)
            slotSnap.instrumentNodeID = node["instrumentNodeID"]?.stringValue.flatMap(UUID.init(uuidString:))
            slotSnap.midiFX = parsePluginNodes(in: node, tag: "midiFX")
            slotSnap.audioFX = parsePluginNodes(in: node, tag: "audioFX")
            slotSnap.outputTarget = AudioOutputTarget(persistedString: node["output"]?.stringValue)
            slotSnap.sends = parseSends(in: node)
            slotSnap.part = node["part"]?.stringValue.flatMap(BandPart.init(rawValue:))
            slotSnap.trimDB = node["trimDB"]?.doubleValue.map(Float.init)
            snapshot.slots.append(slotSnap)
        }

        for node in nodes where node.name == "bus" {
            guard let index = node.args.first?.intValue else { continue }
            snapshot.buses.append(
                BusSnapshot(
                    index: index,
                    customName: node["customName"]?.stringValue,
                    rotoColor: node["rotoColor"]?.intValue.map(UInt8.init),
                    gain: Float(node["gain"]?.doubleValue ?? 0.8),
                    pan: node["pan"]?.doubleValue.map(Float.init),
                    mute: node["mute"]?.boolValue,
                    solo: node["solo"]?.boolValue,
                    audioFX: parsePluginNodes(in: node, tag: "audioFX"),
                    outputTarget: AudioOutputTarget(persistedString: node["output"]?.stringValue),
                    sends: parseSends(in: node),
                    knobs: knobs(in: node)))
        }

        if let masterNode = nodes.first(where: { $0.name == "master" }) {
            snapshot.masterFX = parsePluginNodes(in: masterNode, tag: "audioFX") ?? []
        }

        return snapshot
    }

    private static func knobs(in node: KDLNode) -> [FaceKnobMapping]? {
        let mappings = node.children(named: "knob").compactMap { child -> FaceKnobMapping? in
            guard let cc = child["cc"]?.intValue, let address = child["address"]?.intValue
            else { return nil }
            return FaceKnobMapping(
                knob: cc, address: UInt64(address), name: child["name"]?.stringValue ?? "",
                alias: child["alias"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
                color: child["color"]?.intValue.flatMap { $0 >= 0 ? UInt8(exactly: $0) : nil },
                nodeID: child["nodeID"]?.stringValue.flatMap(UUID.init(uuidString:)),
                pluginName: child["plugin"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 })
        }
        return mappings.isEmpty ? nil : mappings
    }

    // MARK: - 部分ロード

    func partial(slotIndices: Set<Int>, includeGlobals: Bool) -> RackSnapshot {
        var snapshot = RackSnapshot(
            slots: slots.filter { slotIndices.contains($0.index) },
            selected: includeGlobals ? (globals.selected ?? 0) : 0)
        snapshot.trackCount = globals.trackCount
        if includeGlobals {
            snapshot.outputDeviceUID = globals.outputDeviceUID
            snapshot.masterGain = globals.masterGain
            snapshot.buses = buses.isEmpty ? nil : buses
            snapshot.masterFX = masterFX
            snapshot.keyRoot = globals.keyRoot
            snapshot.keyScale = globals.keyScale
            snapshot.ledFeedback = globals.ledFeedback
            snapshot.theme = globals.theme
            snapshot.pedalMode = globals.pedalMode
            snapshot.pedalInverted = globals.pedalInverted
            snapshot.synthInput1Slot = globals.synthInput1Slot
            snapshot.secondKeyboardSlot = globals.secondKeyboardSlot
            snapshot.miniLabSlot = globals.miniLabSlot
            snapshot.keystage = globals.keystage
            snapshot.rotoColors = globals.rotoColors
            snapshot.tempoSync = globals.tempoSync
            snapshot.lpd8KnobJack = globals.lpd8KnobJack
            snapshot.drumOrbits = globals.drumOrbits
            snapshot.produceSessions = globals.produceSessions
        }
        return snapshot
    }

    var contents: [(index: Int, name: String, hasState: Bool, drafts: Int)] {
        slots.sorted { $0.index < $1.index }.map {
            ($0.index, $0.name, $0.state != nil || $0.audioFX != nil || $0.midiFX != nil, $0.drafts?.count ?? 0)
        }
    }
}
