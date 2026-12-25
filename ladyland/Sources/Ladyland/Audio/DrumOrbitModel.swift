//! **Drum Pad Orbits の純粋モデル**（design/21 §3）。
//!
//! パッドごとに独立した周期（`FlowCycle`）を持つ円周シーケンサー。1 周 = `cycle.beats` 拍、
//! 打点は 1 周に対する正規化位相（`0 ..< 1`）で持つ。音・時計・スレッドには触れないので、
//! 位相・クオンタイズ・ERASE（ラップアラウンド含む）・ポリリズム展開をすべて単体テストできる。
//!
//! - `DrumOrbitMath` — 位相・角度・クオンタイズ・区間判定の純関数
//! - `PadOrbit` — 1 パッドぶんの周期と打点
//! - `DrumOrbitDocument` — 1 トラックぶん（既定は Drum 席 = index 64）。永続化と Story 投影
//! - `DrumOrbitLayout` — 盤面（FGDP-50 / 4×4 / 4×2）の物理配置

import CoreGraphics
import Foundation
import StoryKit

// MARK: - 純関数

enum DrumOrbitMath {
    /// 1/16 Swing で奇数ステップを後ろへずらす量（ステップ幅に対する比。0.25 ≈ 62.5% スイング）
    static let swingOffset = 0.25

    /// `0 ..< 1` へ畳む（負の値・1 以上もラップする）。非有限は 0
    static func normalized(_ phase: Double) -> Double {
        guard phase.isFinite else { return 0 }
        let wrapped = phase - floor(phase)
        return wrapped >= 1 ? 0 : wrapped
    }

    /// 拍 → 1 周に対する位相（12 時 = 0、時計回り）
    static func phase(atBeat beat: Double, cycleBeats: Double) -> Double {
        guard cycleBeats > 0 else { return 0 }
        return normalized(beat / cycleBeats)
    }

    /// 針の角度（ラジアン。12 時起点・時計回り）= `((beat / cycleBeats) mod 1) × 2π`
    static func angle(atBeat beat: Double, cycleBeats: Double) -> Double {
        phase(atBeat: beat, cycleBeats: cycleBeats) * 2 * .pi
    }

    /// 打鍵した生の位相を入力クオンタイズで整える。
    /// - `.off`: 生の位相そのまま（マイクロタイミングを保持）
    /// - `.sixteenth`: `steps` 等分の最寄りへスナップ
    /// - `.sixteenthSwing`: スナップした上で奇数ステップだけ `swingOffset` ぶん後ろへ
    static func quantizedPhase(rawPhase: Double, steps: Int, quantize: FlowQuantize) -> Double {
        let raw = normalized(rawPhase)
        let steps = max(1, steps)
        switch quantize {
        case .off:
            return raw
        case .sixteenth:
            return normalized((raw * Double(steps)).rounded() / Double(steps))
        case .sixteenthSwing:
            // スイング後の格子（偶数 = 等分、奇数 = 後ろへずらした位置）の最寄りへ吸わせる
            let grid = (0..<steps).map { swungStepPhase($0, steps: steps) }
            var best = grid[0]
            var bestDistance = Double.infinity
            for candidate in grid {
                let distance = abs(signedDistance(from: candidate, to: raw))
                if distance < bestDistance { bestDistance = distance; best = candidate }
            }
            return best
        }
    }

    /// スイング格子上のステップ位置
    static func swungStepPhase(_ step: Int, steps: Int) -> Double {
        let steps = max(1, steps)
        let offset = step % 2 == 1 ? swingOffset : 0
        return normalized((Double(step) + offset) / Double(steps))
    }

    /// `from` から `to` への最短の符号付き位相差（`-0.5 ..< 0.5`）
    static func signedDistance(from: Double, to: Double) -> Double {
        var delta = normalized(to) - normalized(from)
        if delta >= 0.5 { delta -= 1 }
        if delta < -0.5 { delta += 1 }
        return delta
    }

    /// 針が `from` → `to` へ時計回りに進んだ区間（前後に `window` の許容窓）に `phase` が入るか。
    /// `0.98 → 0.02` のようなラップアラウンドも 1 本の連続区間として扱う
    static func swept(_ phase: Double, from: Double, to: Double, window: Double) -> Bool {
        let window = max(0, window)
        let travel = normalized(to - from)
        let span = travel + 2 * window
        guard span < 1 else { return true }
        let start = from - window
        return normalized(phase - start) <= span
    }
}

// MARK: - 1 パッドの周期

struct OrbitHit: Codable, Equatable, Sendable {
    /// 1 周に対する正規化位相（`0 ..< 1`）
    var phase: Double
    var velocity: UInt8
    var durationBeats: Double = OrbitHit.defaultDuration

    static let defaultDuration = 0.2

    init(phase: Double, velocity: UInt8, durationBeats: Double = OrbitHit.defaultDuration) {
        self.phase = DrumOrbitMath.normalized(phase)
        self.velocity = min(max(velocity, 1), 127)
        self.durationBeats = durationBeats.isFinite && durationBeats > 0 ? durationBeats : Self.defaultDuration
    }
}

/// 周期内の 1 回の発音（`events(from:to:)` の結果）
struct OrbitOccurrence: Equatable, Sendable {
    let beat: Double
    let hitIndex: Int
    let velocity: UInt8
    let durationBeats: Double
}

struct PadOrbit: Codable, Equatable, Sendable {
    var cycle: FlowCycle
    /// 1 周あたりのグリッド分割数（`stepRange`）
    var steps: Int
    var hits: [OrbitHit]
    var muted: Bool

    static let stepRange = 4...32

    static func defaultSteps(for cycle: FlowCycle) -> Int {
        switch cycle {
        case .beat1: 4
        case .beats2: 8
        case .beats3: 12
        case .bar1, .bars2, .bars4: 16
        }
    }

    init(cycle: FlowCycle = .bar1, steps: Int? = nil, hits: [OrbitHit] = [], muted: Bool = false) {
        self.cycle = cycle
        self.steps = Self.clampSteps(steps ?? Self.defaultSteps(for: cycle))
        self.hits = hits
        self.muted = muted
    }

    static func clampSteps(_ steps: Int) -> Int {
        min(max(steps, stepRange.lowerBound), stepRange.upperBound)
    }

    var cycleBeats: Double { Double(cycle.beats) }

    /// 打点が無い（= オービット円を出さず静止させる）
    var isIdle: Bool { hits.isEmpty }

    func phase(atBeat beat: Double) -> Double {
        DrumOrbitMath.phase(atBeat: beat, cycleBeats: cycleBeats)
    }

    /// 周期を替える。分割数が既定のままなら新しい周期の既定へ追従し、手で変えていたら保つ。
    /// 打点は正規化位相なので、そのまま新しい周期へ伸び縮みする
    mutating func setCycle(_ newCycle: FlowCycle) {
        guard newCycle != cycle else { return }
        if steps == Self.defaultSteps(for: cycle) { steps = Self.defaultSteps(for: newCycle) }
        cycle = newCycle
    }

    mutating func setSteps(_ newSteps: Int) { steps = Self.clampSteps(newSteps) }

    /// 「極近傍」とみなす位相差（重ね録りで二重に刻まない幅）
    var nearTolerance: Double { 0.25 / Double(max(1, steps)) }

    /// 打鍵を刻む。極近傍に既存の打点があればベロシティを上書きして重複させない。
    /// 戻り値 = 刻んだ（または上書きした）打点
    @discardableResult
    mutating func record(rawPhase: Double, velocity: UInt8, quantize: FlowQuantize) -> OrbitHit {
        let phase = DrumOrbitMath.quantizedPhase(rawPhase: rawPhase, steps: steps, quantize: quantize)
        if let index = hits.firstIndex(where: {
            abs(DrumOrbitMath.signedDistance(from: $0.phase, to: phase)) <= nearTolerance
        }) {
            hits[index].velocity = min(max(velocity, 1), 127)
            return hits[index]
        }
        let hit = OrbitHit(phase: phase, velocity: velocity)
        hits.append(hit)
        hits.sort { $0.phase < $1.phase }
        return hit
    }

    /// ステップの打点（ステップ格子の極近傍にある打点）
    func hitIndex(atStep step: Int) -> Int? {
        let phase = DrumOrbitMath.normalized(Double(step) / Double(max(1, steps)))
        let tolerance = 0.5 / Double(max(1, steps))
        return hits.firstIndex { abs(DrumOrbitMath.signedDistance(from: phase, to: $0.phase)) < tolerance - 1e-9 }
    }

    /// 拡大リングのステップドット: 打点があれば消し、無ければ置く
    mutating func toggleStep(_ step: Int, velocity: UInt8 = 100) {
        if let index = hitIndex(atStep: step) {
            hits.remove(at: index)
        } else {
            hits.append(OrbitHit(phase: Double(step) / Double(max(1, steps)), velocity: velocity))
            hits.sort { $0.phase < $1.phase }
        }
    }

    /// ERASE: 針が `from` → `to` を通過した区間（± `window`）の打点を消す。戻り値 = 消した数
    @discardableResult
    mutating func erase(sweptFrom from: Double, to: Double, window: Double? = nil) -> Int {
        let window = window ?? eraseWindow
        let before = hits.count
        hits.removeAll { DrumOrbitMath.swept($0.phase, from: from, to: to, window: window) }
        return before - hits.count
    }

    /// ERASE の許容窓（隣のステップには届かない幅）
    var eraseWindow: Double { 0.25 / Double(max(1, steps)) }

    /// `[start, end)` 拍に入る発音（ミュート中は空）
    func events(from start: Double, to end: Double) -> [OrbitOccurrence] {
        guard !muted, !hits.isEmpty, end > start, start.isFinite, end.isFinite else { return [] }
        let length = cycleBeats
        var result: [OrbitOccurrence] = []
        let firstCycle = Int(floor(start / length)) - 1
        let lastCycle = Int(floor(end / length))
        for cycleIndex in firstCycle...lastCycle {
            for (index, hit) in hits.enumerated() {
                let beat = (Double(cycleIndex) + hit.phase) * length
                if beat >= start && beat < end {
                    result.append(OrbitOccurrence(
                        beat: beat, hitIndex: index, velocity: hit.velocity, durationBeats: hit.durationBeats))
                }
            }
        }
        return result.sorted { ($0.beat, $0.hitIndex) < ($1.beat, $1.hitIndex) }
    }
}

// MARK: - 1 トラックぶんの文書

struct DrumOrbitDocument: Equatable, Sendable {
    static let currentVersion = 1
    /// Story 投影の上限（16 小節）
    static let maxProjectionBeats = 64.0

    var version = DrumOrbitDocument.currentVersion
    /// 送り先のトラック（既定 = Drum 席）
    var trackIndex: Int
    /// nil = 接続中の MIDI ソースから自動選択
    var layout: DrumOrbitLayout?
    /// 利き手の左右反転（`A1–A8` は対象外）
    var mirrored = false
    var quantize: FlowQuantize = .sixteenth
    /// MIDI ノート → 周期
    private(set) var orbits: [UInt8: PadOrbit] = [:]

    init(trackIndex: Int = StoryDocument.drumTrackIndex) {
        self.trackIndex = trackIndex
    }

    func orbit(for note: UInt8) -> PadOrbit { orbits[note] ?? PadOrbit() }

    /// 周期を書き換える。既定と同じ（打点なし・1 Bar・既定分割・ミュートなし）に戻ったら捨てる
    mutating func update(_ note: UInt8, _ change: (inout PadOrbit) -> Void) {
        var orbit = orbit(for: note)
        change(&orbit)
        orbits[note] = orbit == PadOrbit() ? nil : orbit
    }

    var notes: [UInt8] { orbits.keys.sorted() }
    var hasHits: Bool { orbits.values.contains { !$0.hits.isEmpty } }

    mutating func clearAll() {
        for note in orbits.keys { update(note) { $0.hits.removeAll() } }
    }

    /// パッドマップ移行（`legacyPre113Guessed → p07` 等）に合わせて保存済みオービットのノート番号を張り替える
    mutating func remapNotes(from oldMap: FgdpPadMap, to newMap: FgdpPadMap) {
        guard !orbits.isEmpty, oldMap != newMap else { return }
        var remapped: [UInt8: PadOrbit] = [:]
        for (note, orbit) in orbits where oldMap.pad(forNote: note) == nil {
            remapped[note] = orbit
        }
        for note in notes {
            guard let pad = oldMap.pad(forNote: note), let moved = orbits[note] else { continue }
            let target = newMap.note(for: pad)
            if let existing = remapped[target] {
                var merged = moved
                for hit in existing.hits where !merged.hits.contains(where: {
                    abs(DrumOrbitMath.signedDistance(from: $0.phase, to: hit.phase)) <= merged.nearTolerance
                }) {
                    merged.hits.append(hit)
                }
                merged.hits.sort { $0.phase < $1.phase }
                remapped[target] = merged == PadOrbit() ? nil : merged
            } else {
                remapped[target] = moved == PadOrbit() ? nil : moved
            }
        }
        orbits = remapped
    }

    /// Story の Drum パターンへ展開する長さ: 鳴る周期の最小公倍数（拍）を 16 小節で頭打ち、
    /// 小節の整数倍へ切り上げる
    var projectionLengthBeats: Double {
        let cycles = orbits.values.filter { !$0.muted && !$0.hits.isEmpty }.map(\.cycle.beats)
        guard !cycles.isEmpty else { return StoryDocument.beatsPerBar }
        let lcm = cycles.reduce(1) { DrumOrbitDocument.lcm($0, $1) }
        let bar = Int(StoryDocument.beatsPerBar)
        let bars = Int((Double(lcm) / Double(bar)).rounded(.up))
        return min(Double(max(1, bars) * bar), Self.maxProjectionBeats)
    }

    /// 打点群を Story の `.midi` パターンのノート列へ展開する
    func projectedNotes(lengthBeats: Double? = nil) -> [MIDINoteEvent] {
        let length = lengthBeats ?? projectionLengthBeats
        var events: [MIDINoteEvent] = []
        for note in notes {
            let orbit = orbit(for: note)
            for occurrence in orbit.events(from: 0, to: length) {
                events.append(MIDINoteEvent(
                    beat: occurrence.beat,
                    durationBeats: min(occurrence.durationBeats, length - occurrence.beat),
                    note: note, velocity: occurrence.velocity))
            }
        }
        return events.sorted { ($0.beat, $0.note) < ($1.beat, $1.note) }
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int { b == 0 ? a : gcd(b, a % b) }
    private static func lcm(_ a: Int, _ b: Int) -> Int { a / gcd(a, b) * b }
}

extension DrumOrbitDocument: Codable {
    private struct Entry: Codable, Equatable {
        var note: UInt8
        var orbit: PadOrbit
    }

    private enum CodingKeys: String, CodingKey {
        case version, trackIndex, layout, mirrored, quantize, pads
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        trackIndex = try container.decodeIfPresent(Int.self, forKey: .trackIndex) ?? StoryDocument.drumTrackIndex
        // 未知のレイアウト・クオンタイズは既定へ倒す（fail-open）
        layout = (try? container.decodeIfPresent(DrumOrbitLayout.self, forKey: .layout)) ?? nil
        mirrored = (try? container.decodeIfPresent(Bool.self, forKey: .mirrored)) ?? false
        quantize = (try? container.decodeIfPresent(FlowQuantize.self, forKey: .quantize)) ?? .sixteenth
        let entries = (try? container.decodeIfPresent([Entry].self, forKey: .pads)) ?? []
        for entry in entries where entry.note < 128 {
            var orbit = entry.orbit
            orbit.steps = PadOrbit.clampSteps(orbit.steps)
            orbit.hits = orbit.hits.map { OrbitHit(phase: $0.phase, velocity: $0.velocity, durationBeats: $0.durationBeats) }
            orbits[entry.note] = orbit
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(trackIndex, forKey: .trackIndex)
        try container.encodeIfPresent(layout, forKey: .layout)
        try container.encode(mirrored, forKey: .mirrored)
        try container.encode(quantize, forKey: .quantize)
        // ノート順に並べる（常時保存の「前回と同じバイト列なら書かない」を壊さない）
        try container.encode(notes.map { Entry(note: $0, orbit: orbit(for: $0)) }, forKey: .pads)
    }
}

/// 全トラックぶん（永続化の単位。`RackSnapshot.drumOrbits` に JSON で入る）
struct DrumOrbitBank: Codable, Equatable, Sendable {
    var documents: [DrumOrbitDocument] = []

    func document(for track: Int) -> DrumOrbitDocument {
        documents.first { $0.trackIndex == track } ?? DrumOrbitDocument(trackIndex: track)
    }

    mutating func update(_ track: Int, _ change: (inout DrumOrbitDocument) -> Void) {
        var document = document(for: track)
        change(&document)
        documents.removeAll { $0.trackIndex == track }
        documents.append(document)
        documents.sort { $0.trackIndex < $1.trackIndex }
    }

    /// 保存する JSON（何も無ければ nil = 列を空のまま）
    var persistedJSON: String? {
        documents.isEmpty ? nil : encodedJSON()
    }

    /// 正準 JSON（キー順固定）
    func encodedJSON() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }

    static func decode(json: String?) -> DrumOrbitBank? {
        guard let json else { return nil }
        return try? JSONDecoder().decode(DrumOrbitBank.self, from: Data(json.utf8))
    }
}

// MARK: - 盤面（物理配置）

enum DrumOrbitLayout: String, Codable, CaseIterable, Sendable, Identifiable {
    case fgdp50
    case grid4x4
    case grid4x2

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fgdp50: "FGDP-50"
        case .grid4x4: "4×4"
        case .grid4x2: "4×2"
        }
    }

    /// 盤面の縦横比（幅 / 高さ）
    var aspectRatio: CGFloat {
        switch self {
        case .fgdp50: Fgdp50Silhouette.aspectRatio
        case .grid4x4: 1
        case .grid4x2: 2
        }
    }

    /// 接続中の MIDI ソースから既定を選ぶ。FGDP-50（`"Finger Drum Pad"`）優先、LPD8 だけなら 4×2
    static func autoSelect(connectedSources: [String]) -> DrumOrbitLayout {
        if connectedSources.contains(where: { $0.contains(FgdpLocalControl.destinationName) }) { return .fgdp50 }
        if connectedSources.contains(where: { $0.localizedCaseInsensitiveContains("LPD8") }) { return .grid4x2 }
        return .fgdp50
    }
}

/// 盤面上の 1 パッド。座標は盤面に対する単位座標（`0...1`）
struct OrbitPadCell: Identifiable, Equatable, Sendable {
    enum Shape: Equatable, Sendable {
        case square
        /// 弓形のワイドパッド（`S1` / `K`）
        case arc
    }

    var id: String { label }
    let label: String
    let note: UInt8
    let center: CGPoint
    let size: CGSize
    let shape: Shape
    let fgdpPad: FgdpPadID?

    var isTopRow: Bool { fgdpPad?.isTopRow ?? false }
}

extension DrumOrbitLayout {
    /// 盤面のパッド一覧。FGDP-50 は公式 PDF 純正 CAD 輪郭（`Fgdp50Silhouette`）を共有する。
    /// `mirrored` は下部 18 パッドだけ左右反転する（`A1–A8` は対象外）
    func cells(mirrored: Bool = false, padMap: FgdpPadMap = .p07) -> [OrbitPadCell] {
        switch self {
        case .fgdp50:
            return FgdpPadID.allCases.map { pad in
                let center = Fgdp50Silhouette.normalizedCenter(for: pad, mirrored: mirrored)
                let size = Fgdp50Silhouette.normalizedBounds(for: pad, mirrored: mirrored).size
                let shape: OrbitPadCell.Shape = (pad == .s1 || pad == .k) ? .arc : .square
                return OrbitPadCell(
                    label: pad.rawValue, note: padMap.note(for: pad),
                    center: center, size: size, shape: shape, fgdpPad: pad)
            }
        case .grid4x4:
            // MPC 流: 左下 = 36、右上 = 51
            return (0..<16).map { index in
                let row = index / 4, column = index % 4
                let note = UInt8(36 + (3 - row) * 4 + column)
                let x = mirrored ? 3 - column : column
                return OrbitPadCell(
                    label: "P\(Int(note) - 35)", note: note,
                    center: CGPoint(x: (Double(x) + 0.5) / 4, y: (Double(row) + 0.5) / 4),
                    size: CGSize(width: 0.21, height: 0.21), shape: .square, fgdpPad: nil)
            }
        case .grid4x2:
            // LPD8 PROG 1: 上段 44–47、下段 40–43
            let notes = Lpd8DefaultPadNotes.program1
            return notes.enumerated().map { index, note in
                let row = index / 4, column = index % 4
                let x = mirrored ? 3 - column : column
                let label = "PAD \((1 - row) * 4 + column + 1)"
                return OrbitPadCell(
                    label: label, note: note,
                    center: CGPoint(x: (Double(x) + 0.5) / 4, y: (Double(row) + 0.5) / 2),
                    size: CGSize(width: 0.21, height: 0.42), shape: .square, fgdpPad: nil)
            }
        }
    }
}
