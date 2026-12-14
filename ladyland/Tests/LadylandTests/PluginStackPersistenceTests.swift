// mem_1ChzJnkEHuTGzbit227pHK — Step 1: 直列スタック・Bus 1-8・Aux Send・Master スタックの永続化（SQLite / KDL Snapshot）テスト
import AVFoundation
import Foundation
import Testing
@testable import Ladyland

@Suite("直列スタック & Bus / Master 永続化（SQLite / lldata KDL）")
struct PluginStackPersistenceTests {
    private func nodeSnap(
        id: UUID = UUID(),
        type: UInt32 = kAudioUnitType_Effect,
        subType: UInt32,
        name: String,
        bypassed: Bool? = nil,
        state: Data? = nil
    ) -> PluginNodeSnapshot {
        PluginNodeSnapshot(
            id: id,
            componentType: type,
            componentSubType: subType,
            componentManufacturer: 0x4C4C5453,
            name: name,
            bypassed: bypassed,
            state: state)
    }

    @Test("SQLite ラウンドトリップ — Track スタック・棚/既定スタック・Bus 1-8・Send・Master スタックが完全復元される")
    func sqliteFullStackAndBusRoundTrip() throws {
        let db = try RackDatabase.inMemory()
        let instID = UUID()
        let mfx1 = nodeSnap(type: kAudioUnitType_MIDIProcessor, subType: 0x6d667831, name: "Arp", state: Data("arp-state".utf8))
        let afx1 = nodeSnap(subType: 0x61667831, name: "Chorus", bypassed: true, state: Data("chorus-state".utf8))
        let afx2 = nodeSnap(subType: 0x61667832, name: "Reverb", state: Data("reverb-state".utf8))

        let draftFX = nodeSnap(subType: 0x61667833, name: "DraftDelay", state: Data("draft-delay".utf8))
        let draft = Draft(
            id: UUID(),
            componentType: kAudioUnitType_MusicDevice,
            componentSubType: 0x73796e31,
            componentManufacturer: 0x4C4C5453,
            name: "DraftSynth",
            gain: 0.7,
            state: Data("draft-synth".utf8),
            knobs: nil,
            savedAt: Date(timeIntervalSince1970: 1_800_000_000),
            instrumentNodeID: UUID(),
            midiFX: [mfx1],
            audioFX: [draftFX])

        let defFX = nodeSnap(subType: 0x61667834, name: "DefaultEQ", state: Data("default-eq".utf8))
        let defSnap = Draft(
            id: UUID(),
            componentType: kAudioUnitType_MusicDevice,
            componentSubType: 0x73796e31,
            componentManufacturer: 0x4C4C5453,
            name: "DefaultSynth",
            gain: 0.85,
            state: Data("default-synth".utf8),
            knobs: nil,
            savedAt: Date(timeIntervalSince1970: 1_800_000_100),
            instrumentNodeID: UUID(),
            midiFX: nil,
            audioFX: [defFX])

        var slot = SlotSnapshot(
            index: 0,
            componentType: kAudioUnitType_MusicDevice,
            componentSubType: 0x73796e31,
            componentManufacturer: 0x4C4C5453,
            name: "LeadSynth",
            gain: 0.75,
            state: Data("lead-synth".utf8),
            knobs: nil,
            drafts: [draft],
            defaultSnapshot: defSnap)
        slot.instrumentNodeID = instID
        slot.midiFX = [mfx1]
        slot.audioFX = [afx1, afx2]
        slot.outputTarget = .bus(2)
        slot.sends = [1: 0.45, 5: 0.2]

        let busFX = nodeSnap(subType: 0x62667831, name: "BusComp", state: Data("bus-comp".utf8))
        let bus2 = BusSnapshot(
            index: 2,
            customName: "Drum Bus",
            rotoColor: 14,
            gain: 0.9,
            pan: -0.25,
            mute: false,
            solo: true,
            audioFX: [busFX],
            outputTarget: .bus(3),
            sends: [4: 0.3],
            knobs: [FaceKnobMapping(knob: 0, address: 10, name: "Threshold")])

        let masterEQ = nodeSnap(subType: 0x6d657131, name: "MasterEQ", state: Data("master-eq".utf8))
        var snap = RackSnapshot(slots: [slot], selected: 0)
        snap.trackCount = 64
        snap.buses = [bus2]
        snap.masterFX = [masterEQ]

        try db.save(snap, includeBlobs: true)
        let loaded = try #require(try db.load())

        let rSlot = try #require(loaded.slots.first)
        #expect(rSlot.instrumentNodeID == instID)
        #expect(rSlot.outputTarget == .bus(2))
        #expect(rSlot.sends?[1] == 0.45)
        #expect(rSlot.sends?[5] == 0.2)
        #expect(rSlot.midiFX?.map(\.name) == ["Arp"])
        #expect(rSlot.midiFX?.first?.state == Data("arp-state".utf8))
        #expect(rSlot.audioFX?.map(\.name) == ["Chorus", "Reverb"])
        #expect(rSlot.audioFX?[0].bypassed == true)
        #expect(rSlot.audioFX?[0].state == Data("chorus-state".utf8))
        #expect(rSlot.audioFX?[1].state == Data("reverb-state".utf8))

        let rDraft = try #require(rSlot.drafts?.first)
        #expect(rDraft.midiFX?.first?.state == Data("arp-state".utf8))
        #expect(rDraft.audioFX?.first?.state == Data("draft-delay".utf8))
        #expect(rSlot.defaultSnapshot?.audioFX?.first?.state == Data("default-eq".utf8))

        let rBus = try #require(loaded.buses?.first { $0.index == 2 })
        #expect(rBus.customName == "Drum Bus")
        #expect(rBus.rotoColor == 14)
        #expect(abs(rBus.gain - 0.9) < 0.0001)
        #expect(abs((rBus.pan ?? 0) - (-0.25)) < 0.0001)
        #expect(rBus.solo == true)
        #expect(rBus.outputTarget == .bus(3))
        #expect(rBus.sends?[4] == 0.3)
        #expect(rBus.audioFX?.first?.state == Data("bus-comp".utf8))

        #expect(loaded.masterFX?.map(\.name) == ["MasterEQ"])
        #expect(loaded.masterFX?.first?.state == Data("master-eq".utf8))
    }

    @Test("軽い保存（includeBlobs=false）でスタック順序入替・Bypass 変更しても各ノードの fullState が消えない")
    func lightSavePreservesReorderedPluginNodeBlobs() throws {
        let db = try RackDatabase.inMemory()
        let idA = UUID()
        let idB = UUID()
        let blobA = Data("blob-A-1024".utf8)
        let blobB = Data("blob-B-2048".utf8)

        var slot = SlotSnapshot(
            index: 0, componentType: kAudioUnitType_MusicDevice, componentSubType: 1,
            componentManufacturer: 2, name: "Synth", gain: 0.8, state: Data("synth".utf8))
        slot.audioFX = [
            nodeSnap(id: idA, subType: 10, name: "FX-A", bypassed: false, state: blobA),
            nodeSnap(id: idB, subType: 20, name: "FX-B", bypassed: false, state: blobB),
        ]
        try db.save(RackSnapshot(slots: [slot], selected: 0), includeBlobs: true)

        // 軽い保存: 順序を [B, A] に入れ替え、B を Bypass にし、state は nil で渡す
        var lightSlot = slot
        lightSlot.state = nil
        lightSlot.audioFX = [
            nodeSnap(id: idB, subType: 20, name: "FX-B", bypassed: true, state: nil),
            nodeSnap(id: idA, subType: 10, name: "FX-A", bypassed: false, state: nil),
        ]
        try db.save(RackSnapshot(slots: [lightSlot], selected: 0), includeBlobs: false)

        let loaded = try #require(try db.load())
        let fx = try #require(loaded.slots.first?.audioFX)
        #expect(fx.map(\.id) == [idB, idA])
        #expect(fx[0].bypassed == true)
        #expect(fx[0].state == blobB)
        #expect(fx[1].state == blobA)
    }

    @Test("pluginNode の blob も重複排除と孤児 GC の対象になる")
    func pluginNodeBlobsDeduplicateAndGC() throws {
        let db = try RackDatabase.inMemory()
        let shared = Data(repeating: 0x5A, count: 2048)
        var slot = SlotSnapshot(
            index: 0, componentType: kAudioUnitType_MusicDevice, componentSubType: 1,
            componentManufacturer: 2, name: "Synth", gain: 0.8, state: shared)
        slot.audioFX = [nodeSnap(subType: 10, name: "FX", state: shared)]
        var snap = RackSnapshot(slots: [slot], selected: 0)
        snap.buses = [BusSnapshot(index: 0, gain: 0.8, audioFX: [nodeSnap(subType: 11, name: "BusFX", state: shared)])]
        snap.masterFX = [nodeSnap(subType: 12, name: "MasterFX", state: shared)]

        try db.save(snap, includeBlobs: true)
        #expect(db.fileSize() == 2048)

        // すべて空にして重い保存すると孤児 blob が 0 バイトまで回収される
        var empty = RackSnapshot(slots: [], selected: 0)
        empty.masterFX = []
        try db.save(empty, includeBlobs: true)
        #expect(db.fileSize() == 0)
        let loadedEmpty = try #require(try db.load())
        #expect(loadedEmpty.masterFX == [])
    }

    @Test("lldata KDL スナップショットの書き出し・読み込み・席単位部分ロードでスタックと Bus が往復する")
    func kdlSnapshotRoundTripAndPartialLoad() throws {
        let fxState = Data("kdl-fx-blob".utf8)
        let instID = UUID()
        var slot0 = SlotSnapshot(
            index: 0, componentType: kAudioUnitType_MusicDevice, componentSubType: 100,
            componentManufacturer: 200, name: "Synth0", gain: 0.7, state: Data("s0".utf8))
        slot0.instrumentNodeID = instID
        slot0.midiFX = [nodeSnap(type: kAudioUnitType_MIDIProcessor, subType: 301, name: "Chord", state: fxState)]
        slot0.audioFX = [nodeSnap(subType: 401, name: "Tape", bypassed: true, state: fxState)]
        slot0.outputTarget = .bus(1)
        slot0.sends = [3: 0.6]

        var rackSnap = RackSnapshot(slots: [slot0], selected: 0)
        rackSnap.trackCount = 64
        rackSnap.buses = [
            BusSnapshot(
                index: 1, customName: "Music Bus", rotoColor: 9, gain: 0.85, pan: 0.1,
                mute: nil, solo: nil,
                audioFX: [nodeSnap(subType: 501, name: "BusGlue", state: fxState)],
                outputTarget: .master, sends: [3: 0.25], knobs: nil)
        ]
        rackSnap.masterFX = [nodeSnap(subType: 601, name: "MasterLimiter", state: fxState)]

        let kdl = LlDataSnapshot.export(rackSnap, at: Date(timeIntervalSince1970: 1_800_000_000), includeBlobs: true)
        let imported = try LlDataSnapshot.import(kdl)
        let partialAll = imported.partial(slotIndices: [0], includeGlobals: true)

        let rSlot = try #require(partialAll.slots.first)
        #expect(rSlot.instrumentNodeID == instID)
        #expect(rSlot.outputTarget == .bus(1))
        #expect(rSlot.sends?[3] == 0.6)
        #expect(rSlot.midiFX?.first?.name == "Chord")
        #expect(rSlot.midiFX?.first?.state == fxState)
        #expect(rSlot.audioFX?.first?.name == "Tape")
        #expect(rSlot.audioFX?.first?.bypassed == true)
        #expect(rSlot.audioFX?.first?.state == fxState)

        let rBus = try #require(partialAll.buses?.first { $0.index == 1 })
        #expect(rBus.customName == "Music Bus")
        #expect(rBus.audioFX?.first?.state == fxState)
        #expect(rBus.sends?[3] == 0.25)
        #expect(partialAll.masterFX?.first?.name == "MasterLimiter")
        #expect(partialAll.masterFX?.first?.state == fxState)
    }
}
