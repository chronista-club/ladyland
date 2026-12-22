//! 左 Rail 5 動詞 L-Peek（ステージ専用の目次・ナビ）の純粋導出 (`design/18` §左 L-Peek)。
//! View（`LeftVerbStagePeekView`）はここで束ねた値を並べるだけにする。

import Foundation
import StoryKit

/// `Compose` L-Peek: パート目次の入力 1 件（中央キャンバスの演者と同じ集合 — `PerformerFlowCanvasView.memberSlots`）。
struct PartTrackEntry: Equatable, Sendable {
    let index: Int
    let part: BandPart
    /// 稼働トラック（音源/FX・カスタム名）か。`+` で足しただけの空席は false
    var isActive: Bool = true
}

/// `Compose` L-Peek: パート 1 つ分の目次。
struct PartOutlineSection: Equatable, Identifiable, Sendable {
    let part: BandPart
    /// 並べる席（空の追加席も含む）
    let trackIndices: [Int]
    /// ヘッダの voice バッジ = 稼働トラック数（中央キャンバスの演者カードと同じ意味）
    let voices: Int

    var id: BandPart { part }
}

/// `Mix` L-Peek: 8ch バンク 1 つ分。
struct MixBankSummary: Equatable, Identifiable, Sendable {
    let index: Int
    let firstTrack: Int
    let lastTrack: Int
    let activeTracks: [Int]

    var id: Int { index }
    var label: String { "Bank \(index + 1) (T\(firstTrack + 1)–T\(lastTrack + 1))" }
    /// クリック時に選ぶトラック: 稼働トラックの先頭、無ければバンク先頭
    var jumpTarget: Int { activeTracks.first ?? firstTrack }

    func contains(_ track: Int) -> Bool { (firstTrack...lastTrack).contains(track) }
}

/// `Produce` L-Peek: レベル健全性（Clip 集計）。
struct ClipHealthSummary: Equatable, Sendable {
    let clippedTracks: [Int]
    let clippedBuses: [Int]
    let masterClipped: Bool

    init(clippedTracks: [Int], clippedBuses: [Int], masterClipped: Bool) {
        self.clippedTracks = clippedTracks.sorted()
        self.clippedBuses = clippedBuses.sorted()
        self.masterClipped = masterClipped
    }

    var count: Int { clippedTracks.count + clippedBuses.count + (masterClipped ? 1 : 0) }
    var isClean: Bool { count == 0 }

    /// Track → Bus → Master の順のストリップ名
    var labels: [String] {
        clippedTracks.map(LeftStageNavModel.trackLabel)
            + clippedBuses.map { "B\($0 + 1)" }
            + (masterClipped ? ["Master"] : [])
    }
}

/// `Edit` L-Peek: `story.kdl` パターン目次の 1 行。
struct StoryOutlineRow: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let trackLabel: String
    let lengthBeats: Double

    var lengthText: String {
        let bars = lengthBeats / StoryDocument.beatsPerBar
        return "\(Self.format(lengthBeats)) beats · \(Self.format(bars)) bars"
    }

    private static func format(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%g", value)
    }
}

enum LeftStageNavModel {
    static let bankSize = 8

    /// `T1`–`T64`、Drum 席（index 64）は `D`
    static func trackLabel(_ index: Int) -> String {
        index == InstrumentRack.trackCount ? "D" : "T\(index + 1)"
    }

    /// 4 パートを常に `BandPart.allCases` の順で返し、所属トラックは入力順で束ねる。
    static func partOutline(_ entries: [PartTrackEntry]) -> [PartOutlineSection] {
        BandPart.allCases.map { part in
            let members = entries.filter { $0.part == part }
            return PartOutlineSection(
                part: part, trackIndices: members.map(\.index), voices: members.filter(\.isActive).count)
        }
    }

    /// 64 Track を 8 本ずつのバンクに割る（Drum 席・範囲外は数えない）。
    static func mixBanks(
        activeTrackIndices: [Int],
        trackCount: Int = InstrumentRack.trackCount,
        bankSize: Int = bankSize
    ) -> [MixBankSummary] {
        let active = Set(activeTrackIndices.filter { (0..<trackCount).contains($0) })
        return stride(from: 0, to: trackCount, by: bankSize).enumerated().map { bank, first in
            let last = min(first + bankSize, trackCount) - 1
            return MixBankSummary(
                index: bank, firstTrack: first, lastTrack: last,
                activeTracks: (first...last).filter(active.contains))
        }
    }

    static func storyOutline(_ patterns: [Pattern]) -> [StoryOutlineRow] {
        patterns.map { pattern in
            StoryOutlineRow(
                id: pattern.id,
                title: pattern.name.isEmpty ? pattern.id : pattern.name,
                trackLabel: trackLabel(pattern.trackIndex),
                lengthBeats: pattern.lengthBeats)
        }
    }
}
