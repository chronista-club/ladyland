// Action: mem_1CiTMcoSvyhK24JeLqGuis（Design: design/24-produce-stem-deck.md）
//! Workspace 配下のマルチセッション（`Session 1` / `Session 2` …）データモデル。
//!
//! 卓の配線（各トラックの Audio FX チェーン・INST Trim・出力先・Bus 1〜8 / Aux Send）は Workspace で共有し、
//! セッションごとに「各トラックの音声リール（ファイルパス・頭合わせ Offset・Trim・位相反転 Ø）＋
//! ミックスバランス（Gain / Pan / Mute / Solo）＋ 再生位置・Loop 区間」を切り替える。

import Foundation

/// 1 トラック分のセッション固有リール・ミックス状態
struct ProduceStemTake: Codable, Equatable, Sendable {
    var trackIndex: Int
    /// `nil` = このセッションでは音声未装填の空リール卓チャンネル（FX・Bus Send 席だけ維持）
    var filePath: String?
    var customName: String?
    var explicitPart: BandPart?
    var startOffsetSeconds: Double
    var trimInSeconds: Double
    var trimOutSeconds: Double
    var phaseInverted: Bool
    var clipGainDB: Float = 0
    var gain: Float
    var pan: Float
    var mute: Bool
    var solo: Bool

    init(
        trackIndex: Int,
        filePath: String?,
        customName: String? = nil,
        explicitPart: BandPart? = nil,
        startOffsetSeconds: Double = 0,
        trimInSeconds: Double = 0,
        trimOutSeconds: Double = 0,
        phaseInverted: Bool = false,
        clipGainDB: Float = 0,
        gain: Float = AudioGainMath.unityFader,
        pan: Float = 0,
        mute: Bool = false,
        solo: Bool = false
    ) {
        self.trackIndex = trackIndex
        self.filePath = filePath
        self.customName = customName
        self.explicitPart = explicitPart
        self.startOffsetSeconds = startOffsetSeconds
        self.trimInSeconds = trimInSeconds
        self.trimOutSeconds = trimOutSeconds
        self.phaseInverted = phaseInverted
        self.clipGainDB = LadyTape.clampClipGainDB(clipGainDB)
        self.gain = gain
        self.pan = pan
        self.mute = mute
        self.solo = solo
    }

    private enum CodingKeys: String, CodingKey {
        case trackIndex
        case filePath
        case customName
        case explicitPart
        case startOffsetSeconds
        case trimInSeconds
        case trimOutSeconds
        case phaseInverted
        case clipGainDB
        case gain
        case pan
        case mute
        case solo
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        trackIndex = try c.decode(Int.self, forKey: .trackIndex)
        filePath = try c.decodeIfPresent(String.self, forKey: .filePath)
        customName = try c.decodeIfPresent(String.self, forKey: .customName)
        explicitPart = try c.decodeIfPresent(BandPart.self, forKey: .explicitPart)
        startOffsetSeconds = try c.decodeIfPresent(Double.self, forKey: .startOffsetSeconds) ?? 0
        trimInSeconds = try c.decodeIfPresent(Double.self, forKey: .trimInSeconds) ?? 0
        trimOutSeconds = try c.decodeIfPresent(Double.self, forKey: .trimOutSeconds) ?? 0
        phaseInverted = try c.decodeIfPresent(Bool.self, forKey: .phaseInverted) ?? false
        clipGainDB = LadyTape.clampClipGainDB(try c.decodeIfPresent(Float.self, forKey: .clipGainDB) ?? 0)
        gain = try c.decodeIfPresent(Float.self, forKey: .gain) ?? AudioGainMath.unityFader
        pan = try c.decodeIfPresent(Float.self, forKey: .pan) ?? 0
        mute = try c.decodeIfPresent(Bool.self, forKey: .mute) ?? false
        solo = try c.decodeIfPresent(Bool.self, forKey: .solo) ?? false
    }
}

/// Workspace 配下の 1 セッション（録音テイク一式 + トランスポート状態）
struct ProduceSessionRecord: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var takes: [ProduceStemTake]
    var playheadSeconds: Double
    var loopEnabled: Bool
    var loopStartSeconds: Double?
    var loopEndSeconds: Double?

    init(
        id: UUID = UUID(),
        name: String,
        takes: [ProduceStemTake] = [],
        playheadSeconds: Double = 0,
        loopEnabled: Bool = false,
        loopStartSeconds: Double? = nil,
        loopEndSeconds: Double? = nil
    ) {
        self.id = id
        self.name = name
        self.takes = takes.sorted { $0.trackIndex < $1.trackIndex }
        self.playheadSeconds = max(0, playheadSeconds)
        self.loopEnabled = loopEnabled
        self.loopStartSeconds = loopStartSeconds
        self.loopEndSeconds = loopEndSeconds
    }

    var loadedStemCount: Int {
        takes.filter { ($0.filePath?.isEmpty == false) }.count
    }

    var takesByTrack: [Int: ProduceStemTake] {
        Dictionary(uniqueKeysWithValues: takes.map { ($0.trackIndex, $0) })
    }
}

/// Workspace 1 つが持つ Produce セッション帳（常に 1 件以上のセッションを保持）
struct ProduceSessionBook: Codable, Equatable, Sendable {
    static let formatVersion = 1

    var version: Int = Self.formatVersion
    var activeSessionID: UUID
    var sessions: [ProduceSessionRecord]

    init() {
        let initial = ProduceSessionRecord(name: "Session 1")
        self.version = Self.formatVersion
        self.activeSessionID = initial.id
        self.sessions = [initial]
    }

    init(activeSessionID: UUID, sessions: [ProduceSessionRecord]) {
        self.version = Self.formatVersion
        if sessions.isEmpty {
            let fallback = ProduceSessionRecord(name: "Session 1")
            self.sessions = [fallback]
            self.activeSessionID = fallback.id
        } else {
            self.sessions = sessions
            if sessions.contains(where: { $0.id == activeSessionID }) {
                self.activeSessionID = activeSessionID
            } else {
                self.activeSessionID = sessions[0].id
            }
        }
    }

    var activeSessionIndex: Int {
        sessions.firstIndex(where: { $0.id == activeSessionID }) ?? 0
    }

    var activeSession: ProduceSessionRecord {
        get { sessions[activeSessionIndex] }
        set { sessions[activeSessionIndex] = newValue }
    }

    /// 次の新規セッション既定名（`"Session 2"`, `"Session 3"` …）
    func nextDefaultSessionName() -> String {
        let existing = Set(sessions.map(\.name))
        var n = sessions.count + 1
        while existing.contains("Session \(n)") {
            n += 1
        }
        return "Session \(n)"
    }

    /// アクティブ以外のいずれかのセッションが `trackIndex` に音源ファイルを持っているか
    func otherSessionsReferenceFile(on trackIndex: Int) -> Bool {
        let currentID = activeSession.id
        return sessions.contains { session in
            guard session.id != currentID else { return false }
            return session.takes.contains { $0.trackIndex == trackIndex && ($0.filePath?.isEmpty == false) }
        }
    }

    /// 現セッションの卓チャンネル構成（Gain / Pan / Part）だけを引き継ぎ、音声リールを空にした新規セッションを追加してアクティブにする
    @discardableResult
    mutating func appendBlankSession(named requestedName: String? = nil) -> ProduceSessionRecord {
        let trimmed = requestedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedName = trimmed.isEmpty ? nextDefaultSessionName() : trimmed
        let blankTakes = activeSession.takes.map { take in
            ProduceStemTake(
                trackIndex: take.trackIndex,
                filePath: nil,
                customName: nil,
                explicitPart: take.explicitPart,
                startOffsetSeconds: 0,
                trimInSeconds: 0,
                trimOutSeconds: 0,
                phaseInverted: false,
                gain: take.gain,
                pan: take.pan,
                mute: false,
                solo: false
            )
        }
        let created = ProduceSessionRecord(
            name: resolvedName,
            takes: blankTakes,
            playheadSeconds: 0,
            loopEnabled: false,
            loopStartSeconds: nil,
            loopEndSeconds: nil
        )
        sessions.append(created)
        activeSessionID = created.id
        return created
    }

    /// 現セッションを丸ごと複製（別ミックスバランス案の比較用）してアクティブにする
    @discardableResult
    mutating func duplicateActiveSession(named requestedName: String? = nil) -> ProduceSessionRecord {
        let source = activeSession
        let trimmed = requestedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let baseName = trimmed.isEmpty ? "\(source.name) Copy" : trimmed
        var copy = source
        copy.id = UUID()
        copy.name = baseName
        let insertIndex = min(sessions.count, activeSessionIndex + 1)
        sessions.insert(copy, at: insertIndex)
        activeSessionID = copy.id
        return copy
    }

    mutating func renameSession(_ id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[idx].name = trimmed
    }

    /// セッションを削除（最後の 1 件は削除しない）。戻り値は削除後のアクティブセッション
    @discardableResult
    mutating func deleteSession(_ id: UUID) -> Bool {
        guard sessions.count > 1, let idx = sessions.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let wasActive = (sessions[idx].id == activeSessionID)
        sessions.remove(at: idx)
        if wasActive {
            let nextIdx = min(idx, sessions.count - 1)
            activeSessionID = sessions[nextIdx].id
        }
        return true
    }

    // MARK: - 永続化（正準 JSON — sortedKeys で常時保存 dedup を壊さない）

    var persistedJSON: String? {
        // ステムが 1 度も使われていない空の初期 1 セッション Workspace では NULL のまま保ち、余計な差分を出さない
        if sessions.count == 1,
           sessions[0].name == "Session 1",
           sessions[0].takes.isEmpty,
           sessions[0].playheadSeconds == 0,
           !sessions[0].loopEnabled,
           sessions[0].loopStartSeconds == nil,
           sessions[0].loopEndSeconds == nil
        {
            return nil
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func decode(json: String?) -> ProduceSessionBook? {
        guard let json, !json.isEmpty, let data = json.data(using: .utf8) else { return nil }
        guard let decoded = try? JSONDecoder().decode(ProduceSessionBook.self, from: data) else {
            return nil
        }
        return ProduceSessionBook(activeSessionID: decoded.activeSessionID, sessions: decoded.sessions)
    }
}
