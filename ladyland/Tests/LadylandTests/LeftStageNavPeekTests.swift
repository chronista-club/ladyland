// mem_1CiDToyLhdxBghHR99uxqd — 左 Rail 5 動詞 L-Peek（ステージ専用目次・ナビ）の純粋導出テスト
import Foundation
import StoryKit
import Testing
@testable import Ladyland

@Suite("左 Rail 5 動詞 L-Peek の目次導出")
struct LeftStageNavPeekTests {
    // MARK: - Compose: 4 パート目次

    @Test("パート目次は 4 パートを常に Guitar → Bass → Drums → Kbd の順で並べ、所属トラックを入力順で束ねる")
    func partOutlineGroupsTracksInFixedPartOrder() {
        let outline = LeftStageNavModel.partOutline([
            .init(index: 23, part: .kbd),
            .init(index: 0, part: .guitar),
            .init(index: 4, part: .kbd),
            .init(index: 64, part: .drums),
        ])
        #expect(outline.map(\.part) == [.guitar, .bass, .drums, .kbd])
        #expect(outline.map(\.trackIndices) == [[0], [], [64], [23, 4]])
        #expect(outline.map(\.voices) == [1, 0, 1, 2])
    }

    @Test("voice バッジは稼働トラックだけを数え、`+` で足した空席は並べるが数えない")
    func partOutlineVoicesCountActiveOnly() {
        let outline = LeftStageNavModel.partOutline([
            .init(index: 2, part: .bass),
            .init(index: 42, part: .bass, isActive: false),
        ])
        let bass = outline[1]
        #expect(bass.trackIndices == [2, 42])
        #expect(bass.voices == 1)
    }

    @Test("パート目次は空入力でも 4 パートを空のまま返す")
    func partOutlineEmpty() {
        let outline = LeftStageNavModel.partOutline([])
        #expect(outline.count == 4)
        #expect(outline.allSatisfy { $0.trackIndices.isEmpty && $0.voices == 0 })
    }

    @Test("トラック番号ラベル: 0–63 は T1–T64、Drum 席 (64) は D")
    func trackLabels() {
        #expect(LeftStageNavModel.trackLabel(0) == "T1")
        #expect(LeftStageNavModel.trackLabel(63) == "T64")
        #expect(LeftStageNavModel.trackLabel(InstrumentRack.trackCount) == "D")
    }

    // MARK: - Mix: 8ch バンク

    @Test("Mix バンクは 64 Track を 8 本ずつ 8 バンクに割り、稼働トラック数とジャンプ先を数える")
    func mixBanks() {
        let banks = LeftStageNavModel.mixBanks(activeTrackIndices: [9, 3, 12, 63, 64, -1])
        #expect(banks.count == 8)
        #expect(banks[0].label == "Bank 1 (T1–T8)")
        #expect(banks[7].label == "Bank 8 (T57–T64)")
        #expect(banks[0].activeTracks == [3])
        #expect(banks[1].activeTracks == [9, 12])
        #expect(banks[7].activeTracks == [63])
        // 範囲外（Drum 席 64・負数）は数えない
        #expect(banks.map(\.activeTracks.count).reduce(0, +) == 4)
        // ジャンプ先: 稼働トラックの先頭、無ければバンク先頭
        #expect(banks[1].jumpTarget == 9)
        #expect(banks[2].jumpTarget == 16)
    }

    @Test("Mix バンク: 選択中トラックがどのバンクに居るか")
    func mixBankContainsSelection() {
        let banks = LeftStageNavModel.mixBanks(activeTrackIndices: [])
        #expect(banks[0].contains(0))
        #expect(banks[0].contains(7))
        #expect(!banks[0].contains(8))
        #expect(banks[7].contains(63))
    }

    // MARK: - Produce: Clip 健全性

    @Test("Clip 集計: 0 件なら clean、あれば Track / Bus / Master の順でラベルを並べる")
    func clipHealth() {
        let clean = ClipHealthSummary(clippedTracks: [], clippedBuses: [], masterClipped: false)
        #expect(clean.isClean)
        #expect(clean.count == 0)
        #expect(clean.labels.isEmpty)

        let dirty = ClipHealthSummary(clippedTracks: [5, 0], clippedBuses: [2], masterClipped: true)
        #expect(!dirty.isClean)
        #expect(dirty.count == 4)
        #expect(dirty.labels == ["T1", "T6", "B3", "Master"])
    }

    // MARK: - Edit: パターン目次

    @Test("パターン目次: 名前・対象トラック・拍数・小節数を導出し、名前が空なら id を出す")
    func storyOutline() {
        let patterns = [
            Pattern(id: "p1", name: "Opening", trackIndex: 0, lengthBeats: 8, kind: .midi(notes: [])),
            Pattern(id: "p2", name: "", trackIndex: 63, lengthBeats: 6, kind: .midi(notes: [])),
        ]
        let rows = LeftStageNavModel.storyOutline(patterns)
        #expect(rows.map(\.id) == ["p1", "p2"])
        #expect(rows.map(\.title) == ["Opening", "p2"])
        #expect(rows.map(\.trackLabel) == ["T1", "T64"])
        #expect(rows[0].lengthText == "8 beats · 2 bars")
        #expect(rows[1].lengthText == "6 beats · 1.5 bars")
    }
}
