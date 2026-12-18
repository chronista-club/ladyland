// Action: mem_1Ci8fp2w8X3KR1aG2bWehK (Epic: mem_1Ci8fi2Qxccmv5pxCt61hn)
// club-field (club.chronista.field) 接続設定・正規アドレス (#<name> / @<owner>#<name>)・変動駆動 Slot 差分プランナ

import Foundation
import UnisonClient

/// Field を指す正規アドレス（spec/08 REQ-FIELD-001）。
/// - 手元省略形: `#<name>` → `owner = ""`, `name = "<name>"`
/// - 名義付き: `@<owner>#<name>` → `owner = "<owner>"`, `name = "<name>"`
struct ClubFieldTarget: Equatable, Sendable {
    static let defaultStudio = ClubFieldTarget(owner: "", name: "studio")

    let owner: String
    let name: String

    init(owner: String, name: String) {
        self.owner = owner
        self.name = name
    }

    init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }

        let parts = trimmed.split(separator: "#", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }

        let ownerPart = parts[0]
        let namePart = parts[1]
        guard !namePart.isEmpty, !namePart.contains("@") else { return nil }

        if ownerPart.isEmpty {
            self.owner = ""
        } else if ownerPart.hasPrefix("@") {
            let handle = ownerPart.dropFirst()
            guard !handle.isEmpty, !handle.contains("@") else { return nil }
            self.owner = String(handle)
        } else {
            return nil
        }
        self.name = String(namePart)
    }

    var canonical: String {
        owner.isEmpty ? "#\(name)" : "@\(owner)#\(name)"
    }
}

/// club-field の接続先エンドポイント（既定 `[::1]:7879`）。
struct ClubFieldAddress: Equatable, Sendable {
    static let defaultValue = ClubFieldAddress(host: "::1", port: 7879)

    let host: String
    let port: UInt16

    init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.lastIndex(of: ":"),
              let port = UInt16(trimmed[trimmed.index(after: colon)...]),
              port > 0
        else { return nil }

        let hostPart = trimmed[..<colon]
        if hostPart.hasPrefix("["), hostPart.hasSuffix("]"), hostPart.count > 2 {
            self.host = String(hostPart.dropFirst().dropLast())
        } else {
            guard !hostPart.isEmpty, !hostPart.contains(":"), !hostPart.contains(where: \.isWhitespace) else {
                return nil
            }
            self.host = String(hostPart)
        }
        self.port = port
    }

    var unison: Endpoint { .host(host, port: port) }
}

/// 環境変数からの club-field 接続設定解決。
struct ClubFieldConfig: Equatable, Sendable {
    let enabled: Bool
    let address: ClubFieldAddress
    let target: ClubFieldTarget

    static func resolve(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ClubFieldConfig {
        let enabled = environment["LADYLAND_FIELD"] != "0"

        let address: ClubFieldAddress
        if let rawAddr = environment["LADYLAND_FIELD_ADDR"], !rawAddr.isEmpty {
            if let parsed = ClubFieldAddress(rawAddr) {
                address = parsed
            } else {
                NSLog("field: LADYLAND_FIELD_ADDR が不正（%@）— 既定 [::1]:7879 を使用", rawAddr)
                address = .defaultValue
            }
        } else {
            address = .defaultValue
        }

        let target: ClubFieldTarget
        if let rawTarget = environment["LADYLAND_FIELD_TARGET"], !rawTarget.isEmpty {
            if let parsed = ClubFieldTarget(rawTarget) {
                target = parsed
            } else {
                NSLog("field: LADYLAND_FIELD_TARGET が不正（%@）— 既定 #studio を使用", rawTarget)
                target = .defaultStudio
            }
        } else {
            target = .defaultStudio
        }

        return ClubFieldConfig(enabled: enabled, address: address, target: target)
    }
}

/// club-field へ Set する 1 slot ぶんの確定済み compact JSON ペイロード（club-field D18 準拠）。
struct ClubFieldSlotItem: Equatable, Sendable {
    let slot: String
    let json: Data
}

/// Field 上で共有する離散 Cue イベント。
struct ClubFieldCueEvent: Codable, Equatable, Sendable {
    let seq: UInt64
    let kind: String
    let label: String?
}

/// 無変化・微小ノイズ時の無駄な Set を抑止する変動駆動プランナ（design/07 §2）。
struct ClubFieldOutboundPlanner: Sendable {
    static let tracksSlot = "ladyland.tracks"
    static let pulseSlot = ".pulse"
    static let energySlot = ".energy"
    static let cueSlot = ".cue"

    /// ピークレベルの量子化刻み（0.5% 未満の揺れでは再送しない）
    let levelQuantum: Float

    private var lastTracks: [FieldEntity]?
    private var lastPulse: FloorBurstPulse?
    private var lastEnergyJSON: Data?
    private var nextCueSeq: UInt64 = 0

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    init(levelQuantum: Float = 0.005) {
        self.levelQuantum = max(0.0001, levelQuantum)
    }

    mutating func reset() {
        lastTracks = nil
        lastPulse = nil
        lastEnergyJSON = nil
    }

    mutating func plan(
        tracks: [FieldEntity],
        pulse: FloorBurstPulse,
        energy: FloorBurstEnergy? = nil
    ) -> [ClubFieldSlotItem] {
        var items: [ClubFieldSlotItem] = []

        let quantizedTracks = tracks.map { entity in
            var copy = entity
            let clamped = min(max(entity.level, 0), 1)
            copy.level = (clamped / levelQuantum).rounded() * levelQuantum
            return copy
        }
        if quantizedTracks != lastTracks,
           let encoded = try? Self.encoder.encode(quantizedTracks)
        {
            lastTracks = quantizedTracks
            items.append(ClubFieldSlotItem(slot: Self.tracksSlot, json: encoded))
        }

        if pulse != lastPulse,
           let encoded = try? Self.encoder.encode(pulse)
        {
            lastPulse = pulse
            items.append(ClubFieldSlotItem(slot: Self.pulseSlot, json: encoded))
        }

        if let energy,
           let encoded = try? Self.encoder.encode(energy),
           encoded != lastEnergyJSON
        {
            lastEnergyJSON = encoded
            items.append(ClubFieldSlotItem(slot: Self.energySlot, json: encoded))
        }

        return items
    }

    mutating func planCue(kind: String, label: String? = nil) -> ClubFieldSlotItem {
        nextCueSeq &+= 1
        let event = ClubFieldCueEvent(seq: nextCueSeq, kind: kind, label: label)
        let encoded = (try? Self.encoder.encode(event)) ?? Data("{}".utf8)
        return ClubFieldSlotItem(slot: Self.cueSlot, json: encoded)
    }
}
