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

    /// 4 段階スコープ（lnx `FieldAddress.scope` / `crates/lnx-server/src/field_hub.rs` と同じ判定）
    var scope: ClubFieldScope {
        if owner.isEmpty { return .loopback }
        if owner == "world" { return .hubPublic }
        if owner.lowercased().hasSuffix(".local") || !Self.matchesHubHandle(owner) { return .lan }
        return .hubShared
    }

    /// Hub に載り得るか（loopback / LAN は手元・スタジオ内だけ）
    var isHubPublishable: Bool { scope.isHubPublishable }

    /// Hub ハンドル `^[a-z0-9][a-z0-9-]{0,30}$`
    private static func matchesHubHandle(_ owner: String) -> Bool {
        let bytes = Array(owner.utf8)
        guard (1...31).contains(bytes.count) else { return false }
        let isLowerOrDigit = { (b: UInt8) in (b >= 97 && b <= 122) || (b >= 48 && b <= 57) }
        guard isLowerOrDigit(bytes[0]) else { return false }
        return bytes.dropFirst().allSatisfy { isLowerOrDigit($0) || $0 == 45 }
    }
}

/// Field アドレスの 4 段階スコープ（rawValue は lnx `FieldScope` の wire 表記と一致）
enum ClubFieldScope: String, CaseIterable, Codable, Sendable {
    case loopback
    case lan
    case hubShared = "hub_shared"
    case hubPublic = "hub_public"

    var isHubPublishable: Bool {
        switch self {
        case .loopback, .lan: false
        case .hubShared, .hubPublic: true
        }
    }

    func badgeTitle(in language: AppLanguage) -> String {
        switch self {
        case .loopback: language.text("Loopback", "Loopback", "Loopback")
        case .lan: language.text("LAN", "LAN", "LAN")
        case .hubShared: language.text("Hub Shared", "Hub 共有", "Hub geteilt")
        case .hubPublic: language.text("Hub Public", "Hub 公開", "Hub öffentlich")
        }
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

/// Field 上で共有する離散 Cue イベント（`.cue`）。`seq` はピア横断で単調増加する。
struct ClubFieldCueEvent: Codable, Equatable, Sendable {
    static let defaultLabel = "ladyland"

    let seq: UInt64
    let kind: String
    let label: String?
}

/// `sound.{guitar,bass,drums,kbd}` の 1 ステム（lnx `FieldSSOTProjection` がそのまま読む形）。
/// `{"active":"Dublin","level":0.42,"muted":false,"peak":0.65,"voices":28}`（`active` は voices 0 のとき省略）
struct ClubFieldSoundStemPayload: Codable, Equatable, Sendable {
    var active: String?
    var level: Float
    var muted: Bool
    var peak: Float
    var voices: Int

    static let silent = ClubFieldSoundStemPayload(active: nil, level: 0, muted: false, peak: 0, voices: 0)

    /// 量子化（0...1 に丸めてから `quantum` 刻み。10 進で短く表せる値に寄せて JSON を安定させる）
    func quantized(_ quantum: Float) -> ClubFieldSoundStemPayload {
        var copy = self
        copy.level = Self.quantize(level, quantum)
        copy.peak = Self.quantize(peak, quantum)
        copy.voices = max(0, voices)
        if copy.voices == 0 { copy.active = nil }
        return copy
    }

    static func quantize(_ value: Float, _ quantum: Float) -> Float {
        guard value.isFinite else { return 0 }
        let clamped = Double(min(max(value, 0), 1))
        let steps = (1 / Double(quantum)).rounded()
        return Float((clamped * steps).rounded() / steps)
    }
}

/// 1 パートに属する 1 トラックの、ステム集計に必要な姿
struct ClubFieldStemTrack: Equatable, Sendable {
    var name: String
    var level: Float
    var peakHold: Float
    /// mute または effectiveGain == 0
    var silenced: Bool
    var isSelected: Bool
}

extension ClubFieldSoundStemPayload {
    /// パートに属する稼働トラック群から 1 ステムを集計する（量子化前）。
    /// - level: 鳴っている（silenced でない）トラックの最大現在レベル
    /// - peak: 全稼働トラックの max(peakHold, level)
    /// - muted: voices > 0 かつ全員 silenced
    /// - active: 選択中トラックがいればその名前、いなければ最大発音中（同値は先頭）
    static func aggregate(_ tracks: [ClubFieldStemTrack]) -> ClubFieldSoundStemPayload {
        guard !tracks.isEmpty else { return .silent }
        let audible = tracks.filter { !$0.silenced }
        let level = audible.map(\.level).max() ?? 0
        let peak = tracks.map { max($0.peakHold, $0.level) }.max() ?? 0
        let muted = audible.isEmpty
        let active: String
        if let selected = tracks.first(where: \.isSelected) {
            active = selected.name
        } else {
            var best = tracks[0]
            for track in tracks.dropFirst() where track.level > best.level { best = track }
            active = best.name
        }
        return ClubFieldSoundStemPayload(active: active, level: level, muted: muted, peak: peak, voices: tracks.count)
    }
}

/// 無変化・微小ノイズ時の無駄な Set を抑止する変動駆動プランナ（design/07 §2）。
/// 送るのは `sound.{guitar,bass,drums,kbd}` の 4 ステムと `.pulse`、離散の `.cue` だけ
/// （旧 `ladyland.tracks` / `.energy` は deprecate 期間ゼロで廃止）。
struct ClubFieldOutboundPlanner: Sendable {
    static let pulseSlot = ".pulse"
    static let cueSlot = ".cue"

    /// レベルの量子化刻み（0.5% 未満の揺れでは再送しない）
    let levelQuantum: Float

    private var lastStems: [BandPart: ClubFieldSoundStemPayload] = [:]
    private var lastPulse: FloorBurstPulse?
    private var lastCueSeq: UInt64 = 0

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    init(levelQuantum: Float = 0.005) {
        self.levelQuantum = max(0.0001, levelQuantum)
    }

    /// 再接続時: 次の `plan` で 4 ステム + `.pulse` を確定送出し直す（Cue の seq は巻き戻さない）
    mutating func reset() {
        lastStems = [:]
        lastPulse = nil
    }

    /// 量子化後の値が変わった slot だけを返す（初回は 4 ステム + `.pulse` 全部。欠けたパートは無音ステム）
    mutating func plan(
        stems: [BandPart: ClubFieldSoundStemPayload],
        pulse: FloorBurstPulse
    ) -> [ClubFieldSlotItem] {
        var items: [ClubFieldSlotItem] = []
        for part in BandPart.allCases {
            let stem = (stems[part] ?? .silent).quantized(levelQuantum)
            guard stem != lastStems[part], let encoded = try? Self.encoder.encode(stem) else { continue }
            lastStems[part] = stem
            items.append(ClubFieldSlotItem(slot: part.slotName, json: encoded))
        }
        if pulse != lastPulse, let encoded = try? Self.encoder.encode(pulse) {
            lastPulse = pulse
            items.append(ClubFieldSlotItem(slot: Self.pulseSlot, json: encoded))
        }
        return items
    }

    /// `.cue` を採番する。Field に他ピア（lnx / dark-night）が書いた `seq` があれば追い越す —
    /// `max(remoteSeq, localSeq) + 1` で決して逆行しない
    mutating func planCue(kind: String, label: String? = nil, remoteSeq: UInt64? = nil) -> ClubFieldSlotItem {
        let base = max(remoteSeq ?? 0, lastCueSeq)
        let seq = base == .max ? base : base + 1  // 飽和 — 折り返して 0 に戻らない
        lastCueSeq = seq
        let event = ClubFieldCueEvent(seq: seq, kind: kind, label: label ?? ClubFieldCueEvent.defaultLabel)
        let encoded = (try? Self.encoder.encode(event)) ?? Data("{}".utf8)
        return ClubFieldSlotItem(slot: Self.cueSlot, json: encoded)
    }
}

// MARK: - Field SSOT の投影（remoteSlots → UI）

/// DarkNight からの Vision 流入ノードの種別
enum ClubFieldVisionKind: String, CaseIterable, Sendable {
    case camera
    case light

    var slotName: String { "vision.\(rawValue)" }
}

/// `vision.camera`: `{"rig": String}`（単一文字列 JSON も許容）
struct ClubFieldVisionCamera: Equatable, Sendable {
    var rig: String
    var rev: UInt64?
}

/// `vision.light`: `{"ceiling": Double?, "floor": Double?, "blackout": Bool, "released": Bool}`
struct ClubFieldVisionLight: Equatable, Sendable {
    var ceiling: Double?
    var floor: Double?
    var blackout: Bool
    var released: Bool
    var rev: UInt64?
}

/// 手元 Slave に合流した Field 全 slot を、UI（Compose の Vision ノード・FIELD ノード）が
/// そのまま読める形にデコードした純粋投影。壊れた slot は nil（fail-open）
struct ClubFieldSSOTSnapshot: Equatable, Sendable {
    var stems: [BandPart: ClubFieldSoundStemPayload]
    var pulse: FloorBurstPulse?
    var camera: ClubFieldVisionCamera?
    var light: ClubFieldVisionLight?
    var cue: ClubFieldCueEvent?

    static let empty = ClubFieldSSOTSnapshot(stems: [:], pulse: nil, camera: nil, light: nil, cue: nil)

    static func extract(from slots: [String: SlotState]) -> ClubFieldSSOTSnapshot {
        let decoder = JSONDecoder()
        var stems: [BandPart: ClubFieldSoundStemPayload] = [:]
        for part in BandPart.allCases {
            if let payload = slots[part.slotName]?.payload,
               let stem = try? decoder.decode(LenientStem.self, from: payload)
            {
                stems[part] = stem.payload
            }
        }
        let pulse = slots[ClubFieldOutboundPlanner.pulseSlot].flatMap { try? decoder.decode(FloorBurstPulse.self, from: $0.payload) }

        var camera: ClubFieldVisionCamera?
        if let slot = slots[ClubFieldVisionKind.camera.slotName] {
            let rig = (try? decoder.decode(CameraObject.self, from: slot.payload))?.rig
                ?? (try? decoder.decode(String.self, from: slot.payload))
            camera = rig.map { ClubFieldVisionCamera(rig: $0, rev: slot.rev) }
        }

        // light / cue は lnx `FieldSSOTProjection.extract` と同じくキーごとに読む（1 キーの型違いで全体を捨てない）
        var light: ClubFieldVisionLight?
        if let slot = slots[ClubFieldVisionKind.light.slotName], let object = Self.object(slot.payload) {
            light = ClubFieldVisionLight(
                ceiling: Self.double(object["ceiling"]), floor: Self.double(object["floor"]),
                blackout: object["blackout"] as? Bool ?? false, released: object["released"] as? Bool ?? false,
                rev: slot.rev)
        }

        var cue: ClubFieldCueEvent?
        if let slot = slots[ClubFieldOutboundPlanner.cueSlot], let object = Self.object(slot.payload),
           let seq = Self.uint64(object["seq"])
        {
            cue = ClubFieldCueEvent(seq: seq, kind: object["kind"] as? String ?? "", label: object["label"] as? String)
        }
        return ClubFieldSSOTSnapshot(stems: stems, pulse: pulse, camera: camera, light: light, cue: cue)
    }

    private struct CameraObject: Decodable { let rig: String }

    private static func object(_ payload: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
    }

    /// 数値（Bool の NSNumber は除く）
    private static func double(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite ? double : nil
    }

    /// lnx `uint64Value` と同じく 0 以上の有限数を 0 方向へ切り捨てる
    private static func uint64(_ value: Any?) -> UInt64? {
        guard let double = double(value), double >= 0, double < 18_446_744_073_709_551_616 else { return nil }
        return UInt64(double.rounded(.towardZero))
    }

    /// 他ピアが書いたステムの欠損キーに寛容なデコード（lnx `FieldSSOTProjection.extract` と同じ既定）
    private struct LenientStem: Decodable {
        let payload: ClubFieldSoundStemPayload

        private enum CodingKeys: String, CodingKey { case active, level, muted, peak, voices }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let level = min(max((try? c.decode(Float.self, forKey: .level)) ?? 0, 0), 1)
            let peak = min(max((try? c.decode(Float.self, forKey: .peak)) ?? level, 0), 1)
            payload = ClubFieldSoundStemPayload(
                active: try? c.decode(String.self, forKey: .active),
                level: level,
                muted: (try? c.decode(Bool.self, forKey: .muted)) ?? false,
                peak: peak,
                // lnx と同じく小数は 0 方向へ切り捨て（28.7 → 28）
                voices: max(0, Int(((try? c.decode(Double.self, forKey: .voices)) ?? 0).rounded(.towardZero).clamped(to: 0...1e9))))
        }
    }
}

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        isFinite ? Swift.min(Swift.max(self, range.lowerBound), range.upperBound) : 0
    }
}
