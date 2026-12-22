//! 席を空にする（mako 要望 2026-09-23「右クリックで空にできるようにしたい」）。
//!
//! 差し替え（load）と同じ外し方で、今の姿は暗黙 draft として棚に入る —
//! 「空にしてみたけどやっぱり戻す」が無損失で往復できることを固定する。
//! 楽器はプロセス内登録の LadySynth を使う（第三者プラグインに依存しない）。

import AVFoundation
import Testing

@testable import Ladyland

@Suite("席を空にする", .serialized)
@MainActor
struct UnloadTests {
    /// LadySynth を席 1 に載せたラック（音は極力小さく）
    private func rackWithSynth() async throws -> (InstrumentRack, InstrumentSlot) {
        let rack = InstrumentRack()
        try rack.start()
        rack.engine.mainMixerNode.outputVolume = 0.02
        let synth = try #require(rack.catalog.first { $0.name == LadySynth.displayName })
        let slot = rack.slots[0]
        try await rack.load(synth, into: slot)
        return (rack, slot)
    }

    @Test("外すと席が空になり、ノードもエンジンから外れる")
    func unloadEmptiesSlot() async throws {
        let (rack, slot) = try await rackWithSynth()
        let unit = try #require(slot.audioUnit)

        rack.unload(slot)

        #expect(slot.audioUnit == nil)
        #expect(slot.displayName == nil)
        #expect(slot.knobMappings.isEmpty)
        #expect(unit.engine == nil, "エンジンに残ったノードは鳴らないのに負荷だけ残る")
    }

    @Test("外した姿は draft として棚に残り、着せ直せば戻る")
    func unloadStashesDraft() async throws {
        let (rack, slot) = try await rackWithSynth()

        rack.unload(slot)

        let draft = try #require(slot.drafts.last)
        #expect(slot.drafts.count == 1)
        #expect(draft.name == LadySynth.displayName)

        await rack.activateDraft(withID: draft.id, on: slot)
        #expect(slot.displayName == LadySynth.displayName)
        #expect(slot.drafts.isEmpty, "着た draft は棚から消える")
    }

    @Test("差し替えも同じ外し方を通る — 旧楽器は棚に入り、新楽器が載る")
    func replaceStashesPrevious() async throws {
        let (rack, slot) = try await rackWithSynth()
        let old = try #require(slot.audioUnit)
        let sampler = try #require(rack.catalog.first { $0.name == LadySampler.displayName })

        try await rack.load(sampler, into: slot)

        #expect(slot.displayName == LadySampler.displayName)
        #expect(old.engine == nil)
        #expect(slot.drafts.map(\.name) == [LadySynth.displayName])
    }

    @Test("空の席を外しても何も起きない（棚も増えない）")
    func unloadEmptySlotIsNoop() async throws {
        let (rack, slot) = try await rackWithSynth()
        rack.unload(slot)

        rack.unload(slot)

        #expect(slot.drafts.count == 1)
    }

    @Test("席の属性（色・名前・既定）は外しても再起動をまたいで残る")
    func seatAttributesSurviveRestart() async throws {
        let (rack, slot) = try await rackWithSynth()
        slot.rotoColor = 12
        slot.customName = "Lead"
        slot.rememberAsDefault()

        rack.unload(slot)
        let saved = rack.snapshot()

        let restored = InstrumentRack()
        await restored.restore(from: saved)
        let seat = restored.slots[0]
        #expect(seat.audioUnit == nil, "空にした席は空のまま戻る")
        #expect(seat.rotoColor == 12)
        #expect(seat.customName == "Lead")
        #expect(seat.defaultSnapshot?.name == LadySynth.displayName)
        #expect(seat.drafts.count == 1)
    }
}

/// Workspace 切替（design/22）: 37 トラックの作業場 → 0 トラックの作業場で、旧 AU が engine の裏に残らない
@MainActor
@Suite("Workspace 切替のラック丸ごと入れ替え")
struct WorkspaceRackReplacementTests {
    @Test("replacingAllSlots: snapshot に無い稼働席（Track + Drum）を完全撤去し、席の属性を初期状態へ戻す")
    func replacingAllSlotsTearsDownUnlistedSeats() async throws {
        TestAudioFXAU.register()
        let rack = InstrumentRack()
        let seat = rack.slots[7]
        try await rack.load(LadySynth.catalogEntry, into: seat)
        let oldUnit = try #require(seat.audioUnit)
        let oldFX = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: seat)
        let oldFXUnit = try #require(oldFX.avAudioUnit)
        seat.customName = "Gadget"
        seat.explicitPart = .bass
        seat.rotoColor = 9
        seat.gain = 0.3
        seat.pan = -0.5
        seat.mute = true
        seat.solo = true
        seat.knobMappings = [FaceKnobMapping(knob: 16, address: 1, name: "Cut")]
        seat.rememberAsDefault()
        try await rack.load(LadySampler.catalogEntry, into: rack.drumSlot)
        let oldDrum = try #require(rack.drumSlot.audioUnit)

        var clean = RackSnapshot(slots: [], selected: 0)
        clean.trackCount = 64
        await rack.restore(from: clean, replacingAllSlots: true)

        #expect(seat.audioUnit == nil)
        #expect(seat.allNodes.isEmpty)
        #expect(oldUnit.engine == nil, "旧音源が engine から外れる")
        #expect(oldFXUnit.engine == nil, "旧 FX が engine から外れる")
        #expect(rack.drumSlot.audioUnit == nil)
        #expect(oldDrum.engine == nil, "Drum 席も撤去される")
        #expect(seat.customName == nil)
        #expect(seat.explicitPart == nil)
        #expect(seat.rotoColor == nil)
        #expect(seat.gain == 0.8)
        #expect(seat.pan == 0)
        #expect(!seat.mute)
        #expect(!seat.solo)
        #expect(seat.knobMappings.isEmpty)
        #expect(seat.defaultSnapshot == nil)
        #expect(seat.outputTarget == .master)
        #expect(seat.sends.isEmpty)
        #expect(rack.snapshot().slots.isEmpty, "保存すると 0 トラック")
    }

    @Test("replacingAllSlots: 共有棚は snapshot の空席として載り、どの Workspace でも同じ棚が見える")
    func sharedDraftsSurviveReplacement() async throws {
        let rack = InstrumentRack()
        try await rack.load(LadySynth.catalogEntry, into: rack.slots[2])
        rack.unload(rack.slots[2])  // 棚に 1 着
        let shelf = rack.snapshot().slots.first { $0.index == 2 }?.drafts
        #expect(shelf?.count == 1)

        var other = RackSnapshot(slots: [], selected: 0)
        other.trackCount = 64
        var shelfOnly = SlotSnapshot(
            index: 2, componentType: 0, componentSubType: 0, componentManufacturer: 0,
            name: "", gain: 0.8, state: nil, knobs: nil)
        shelfOnly.drafts = shelf
        other.slots = [shelfOnly]
        await rack.restore(from: other, replacingAllSlots: true)
        #expect(rack.slots[2].drafts.map(\.id) == shelf?.map(\.id))
        #expect(rack.slots[2].audioUnit == nil)
    }

    @Test("部分ロード（replacingAllSlots: false）は他の席に触れない")
    func partialRestoreKeepsOtherSeats() async throws {
        let rack = InstrumentRack()
        try await rack.load(LadySynth.catalogEntry, into: rack.slots[0])
        rack.slots[0].customName = "Keep"
        var partial = RackSnapshot(slots: [], selected: 0)
        partial.trackCount = 64
        await rack.restore(from: partial, resetGlobals: false)
        #expect(rack.slots[0].audioUnit != nil)
        #expect(rack.slots[0].customName == "Keep")
    }
}
