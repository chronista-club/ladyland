// mem_1ChzJp1bnZ3pUqavgcsAcR — Step 2: ストリップ横断マクロノブ（FaceKnobMapping.nodeID / Bus マクロ / Draft & KDL 往復）
import AVFoundation
import Foundation
import Testing
@testable import Ladyland

@Suite("ストリップ横断マクロノブ（Track & Bus スタック同居割当）")
struct MacroKnobStackTests {
    init() {
        TestInstrumentAU.register()
        TestSteadyToneAU.register()
        TestAudioFXAU.register()
        TestMIDIFXAU.register()
    }

    @MainActor
    @Test("同一 Track スタック内の複数プラグインが同じ address=0 を持っても別ノブに同居割当でき、FaceKnobController が各自を独立駆動する")
    func trackStackMultiPluginSameAddressCoexistence() async throws {
        let rack = InstrumentRack()
        let slot = rack.slots[0]

        // MIDI FX (address 0 = Semitones), Instrument (TestInstrumentAU, address 0 = Level), Audio FX (address 0 = Gain / Limit)
        let midiNode = try await rack.insertMIDIFX(TestMIDIFXAU.transposeComponent, into: slot)
        let synthComp = InstrumentComponent(
            name: "Ladyland Test Tone 1",
            manufacturer: "LLTS",
            description: AudioComponentDescription(
                componentType: kAudioUnitType_MusicDevice,
                componentSubType: TestInstrumentAU.subtypes[0],
                componentManufacturer: TestInstrumentAU.manufacturer,
                componentFlags: 0, componentFlagsMask: 0))
        try await rack.load(synthComp, into: slot)
        let instNode = try #require(slot.instrumentNode)
        let fxGainNode = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: slot)
        let fxClampNode = try await rack.insertAudioFX(TestAudioFXAU.clampComponent, into: slot)

        // ParameterInfo.list が全スタックノードのパラメータを直列順で列挙する
        let infos = ParameterInfo.list(of: slot)
        #expect(infos.contains { $0.nodeID == midiNode.id && $0.address == 0 })
        #expect(infos.contains { $0.nodeID == instNode.id })
        #expect(infos.contains { $0.nodeID == fxGainNode.id && $0.address == 0 })
        #expect(infos.contains { $0.nodeID == fxClampNode.id && $0.address == 0 })

        // 複数プラグイン時はグループ名にプラグイン名が含まれメニューで識別できる
        let grouped = ParameterInfo.grouped(infos)
        #expect(grouped.contains { $0.title.contains(midiNode.name) })
        #expect(grouped.contains { $0.title.contains(fxGainNode.name) })

        // 同じ address=0 を持つ 3 つの別プラグイン + 旧データ互換 (nodeID == nil -> 先頭音源) を同一マトリクスへ同居割当
        let instFirstAddress = try #require(slot.parameterList.first?.address)
        var mappings: [FaceKnobMapping] = [
            // 旧形式 (nodeID == nil) は先頭音源として解決される
            FaceKnobMapping(knob: 0, address: instFirstAddress, name: "LegacyHead")
        ]
        mappings = FaceKnobAssignment.assigning(
            mappings, knob: 1, address: 0, name: "Semitones",
            nodeID: midiNode.id, pluginName: midiNode.name, defaultNodeID: instNode.id)
        mappings = FaceKnobAssignment.assigning(
            mappings, knob: 2, address: 0, name: "Gain",
            nodeID: fxGainNode.id, pluginName: fxGainNode.name, defaultNodeID: instNode.id)
        mappings = FaceKnobAssignment.assigning(
            mappings, knob: 3, address: 0, name: "Limit",
            nodeID: fxClampNode.id, pluginName: fxClampNode.name, defaultNodeID: instNode.id)

        // 4 つ全てが衝突せず同居している
        #expect(mappings.count == 4)

        // fxGainNode (address 0) に別名を付けてから knob 2 → knob 5 へ移動すると、他プラグインの address 0 を巻き込まず別名を引き継いで移動する
        mappings = FaceKnobAssignment.aliasing(mappings, knob: 2, alias: "Drive")
        mappings = FaceKnobAssignment.assigning(
            mappings, knob: 5, address: 0, name: "Gain",
            nodeID: fxGainNode.id, pluginName: fxGainNode.name, defaultNodeID: instNode.id)
        #expect(mappings.count == 4)
        #expect(!mappings.contains { $0.knob == 2 })
        #expect(mappings.first { $0.knob == 5 }?.alias == "Drive")
        #expect(mappings.first { $0.knob == 1 }?.nodeID == midiNode.id)
        #expect(mappings.first { $0.knob == 3 }?.nodeID == fxClampNode.id)

        slot.knobMappings = mappings

        // AssignList でも plugin 個体単位で未割当を判定する
        let sections = AssignList.sections(
            mappings: slot.knobMappings,
            parameters: infos,
            surface: .keystage,
            defaultNodeID: instNode.id
        )
        let p1 = try #require(sections.first { $0.title == "P1" })
        #expect(p1.rows[1].name == "Semitones")
        #expect(p1.rows[5].name == "Drive")

        // FaceKnobController がピックアップ通過後に各プラグインの AUParameter を独立に動かす
        let controller = FaceKnobController()
        controller.focus(slot)

        let gainParam = try #require(fxGainNode.avAudioUnit?.auAudioUnit.parameterTree?.parameter(withAddress: 0))
        let clampParam = try #require(fxClampNode.avAudioUnit?.auAudioUnit.parameterTree?.parameter(withAddress: 0))
        gainParam.value = 4.005 // 正規化 ≒ 0.50
        clampParam.value = 0.15

        // knob 5 (fxGainNode) を 0 → 127 と振ってクロス通過させると fxGainNode だけが最大値 (8.0) になり、clampParam は不変
        controller.handle(knob: 5, value127: 0)
        controller.handle(knob: 5, value127: 127)
        #expect(abs(gainParam.value - 8.0) < 0.01)
        #expect(abs(clampParam.value - 0.15) < 0.001)

        // ノード削除時は該当 nodeID の割当が掃除され、誤って先頭音源の address=0 にフォールバックしない
        rack.removePluginNode(fxGainNode.id, from: slot)
        #expect(!slot.knobMappings.contains { $0.nodeID == fxGainNode.id })
        #expect(FaceKnobController.parameter(knob: 5, in: slot) == nil)
    }

    @MainActor
    @Test("Bus ストリップの複数 Audio FX にも横断マクロノブを割り当てでき、activeKnobStrip 切替で Bus を直接操作できる")
    func busStripMacroKnobControl() async throws {
        let rack = InstrumentRack()
        let bus = rack.buses[0]
        let fx1 = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: bus)
        let fx2 = try await rack.insertAudioFX(TestAudioFXAU.clampComponent, into: bus)

        bus.knobMappings = [
            FaceKnobMapping(knob: 0, address: 0, name: "BusGain", nodeID: fx1.id, pluginName: fx1.name),
            FaceKnobMapping(knob: 1, address: 0, name: "BusLimit", nodeID: fx2.id, pluginName: fx2.name),
        ]

        rack.selectBus(0)
        #expect(rack.activeStrip == .bus(0))
        #expect(rack.activeKnobStrip === bus)

        let controller = FaceKnobController()
        controller.focus(rack.activeKnobStrip)

        let p1 = try #require(fx1.avAudioUnit?.auAudioUnit.parameterTree?.parameter(withAddress: 0))
        let p2 = try #require(fx2.avAudioUnit?.auAudioUnit.parameterTree?.parameter(withAddress: 0))
        p1.value = 4.0
        p2.value = 4.0

        controller.handle(knob: 0, value127: 0)
        controller.handle(knob: 0, value127: 127)
        #expect(abs(p1.value - 8.0) < 0.01)
        #expect(abs(p2.value - 4.0) < 0.01)

        controller.handle(knob: 1, value127: 127)
        controller.handle(knob: 1, value127: 0)
        #expect(abs(p2.value - 0.01) < 0.01)
    }

    @MainActor
    @Test("Draft 退避・再アクティベート・Default 復元・KDL スナップショット往復でもスタック FX の nodeID マクロ割当が維持される")
    func draftDefaultAndKdlPreservesNodeIDMappings() async throws {
        let rack = InstrumentRack()
        let slot = rack.slots[0]

        let midi = try await rack.insertMIDIFX(TestMIDIFXAU.transposeComponent, into: slot)
        try await rack.load(TestSteadyToneAU.component, into: slot)
        let fx = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: slot)

        slot.knobMappings = [
            FaceKnobMapping(knob: 0, address: 0, name: "Semitones", alias: "Trans", nodeID: midi.id, pluginName: midi.name),
            FaceKnobMapping(knob: 1, address: 0, name: "Gain", alias: "Boost", color: 12, nodeID: fx.id, pluginName: fx.name),
        ]

        // 1. Default として控え、構成変更後に 2 回連続 loadDefault しても live ノードへ正しく再結線される
        slot.rememberAsDefault()
        rack.removePluginNode(fx.id, from: slot)
        #expect(slot.audioFXNodes.isEmpty)

        await rack.loadDefault(on: slot)
        #expect(slot.audioFXNodes.count == 1)
        #expect(FaceKnobController.parameter(knob: 0, in: slot)?.displayName == "Semitones")
        #expect(FaceKnobController.parameter(knob: 1, in: slot)?.displayName == "Gain")

        await rack.loadDefault(on: slot)
        #expect(FaceKnobController.parameter(knob: 0, in: slot)?.displayName == "Semitones")
        #expect(FaceKnobController.parameter(knob: 1, in: slot)?.displayName == "Gain")

        // 2. Draft へ退避し、再度 activateDraft したときも新規採番 UUID に追従して解決できる
        slot.rememberAsDefault() // stash 用に現在の状態を維持しつつ別 Draft を作る
        let stashed = try #require(slot.captureDraft())
        // captureDraft は別 UUID を採番するが、knobs の nodeID も同じ辞書で張り替えられている
        let draftMidiID = try #require(stashed.midiFX?.first?.id)
        let draftFxID = try #require(stashed.audioFX?.first?.id)
        #expect(draftMidiID != slot.midiFXNodes.first?.id)
        #expect(stashed.knobs?.first { $0.knob == 0 }?.nodeID == draftMidiID)
        #expect(stashed.knobs?.first { $0.knob == 1 }?.nodeID == draftFxID)

        // 別音源ロードで暗黙 Draft 退避 → activateDraft で戻す
        try await rack.load(TestSteadyToneAU.component, into: slot)
        let savedDraftID = try #require(slot.drafts.last?.id)
        await rack.activateDraft(withID: savedDraftID, on: slot)
        #expect(FaceKnobController.parameter(knob: 0, in: slot)?.displayName == "Semitones")
        #expect(FaceKnobController.parameter(knob: 1, in: slot)?.displayName == "Gain")

        // 3. Bus マクロも含めて KDL (LlDataSnapshot) 往復で nodeID と pluginName が欠落しない
        let busFX = try await rack.insertAudioFX(TestAudioFXAU.clampComponent, into: rack.buses[2])
        rack.buses[2].knobMappings = [
            FaceKnobMapping(knob: 4, address: 0, name: "Limit", alias: "Ceil", nodeID: busFX.id, pluginName: busFX.name)
        ]
        rack.refreshAllStateCaches()
        let kdl = LlDataSnapshot.export(rack.snapshot(), at: Date())
        let parsed = try LlDataSnapshot.import(kdl).partial(slotIndices: [0], includeGlobals: true)

        let parsedSlot0 = try #require(parsed.slots.first { $0.index == 0 })
        let liveMidiSnapID = try #require(parsedSlot0.midiFX?.first?.id)
        let liveFxSnapID = try #require(parsedSlot0.audioFX?.first?.id)
        #expect(parsedSlot0.knobs?.first { $0.knob == 0 }?.nodeID == liveMidiSnapID)
        #expect(parsedSlot0.knobs?.first { $0.knob == 1 }?.nodeID == liveFxSnapID)
        #expect(parsedSlot0.knobs?.first { $0.knob == 1 }?.pluginName == fx.name)

        let parsedBus2 = try #require(parsed.buses?.first { $0.index == 2 })
        #expect(parsedBus2.knobs?.first?.nodeID == busFX.id)
        #expect(parsedBus2.knobs?.first?.pluginName == busFX.name)
    }

    @MainActor
    @Test("Moody Blues 回帰: fillingDefaults が他プラグインの同 address=0 で新音源の address=0 を脱落させず、不在サブプラグインの PageDefault は先頭音源へ誤フォールバックしない")
    func moodyBluesMacroRegressions() async throws {
        let fxID = UUID()
        let headID = UUID()
        let preservedFX = [
            FaceKnobMapping(knob: 0, address: 0, name: "FXGain", nodeID: fxID, pluginName: "FX")
        ]
        // 先頭音源も address=0 ("OscMix") と address=1 ("Cutoff") を持つ
        let headParams: [(address: UInt64, name: String)] = [(0, "OscMix"), (1, "Cutoff")]
        let filled = FaceKnobAssignment.fillingDefaults(
            preservedFX,
            parameters: headParams,
            defaultNodeID: headID
        )
        // knob 0 の FXGain (address 0) は温存されつつ、新音源の address 0 ("OscMix") も knob 1 に割り当てられる
        #expect(filled.contains { $0.knob == 0 && $0.nodeID == fxID && $0.address == 0 })
        #expect(filled.contains { $0.knob == 1 && $0.nodeID == nil && $0.address == 0 && $0.name == "OscMix" })
        #expect(filled.contains { $0.knob == 2 && $0.nodeID == nil && $0.address == 1 && $0.name == "Cutoff" })

        // Bus が activeStrip の間に Story パラメータ再生が走っても Track 側のパラメータのみを更新し Bus 側を汚さない
        let rack = InstrumentRack()
        let synthComp = InstrumentComponent(
            name: "Ladyland Test Tone 1",
            manufacturer: "LLTS",
            description: AudioComponentDescription(
                componentType: kAudioUnitType_MusicDevice,
                componentSubType: TestInstrumentAU.subtypes[0],
                componentManufacturer: TestInstrumentAU.manufacturer,
                componentFlags: 0, componentFlagsMask: 0))
        try await rack.load(synthComp, into: rack.slots[0])
        rack.slots[0].knobMappings = [FaceKnobMapping(knob: 0, address: 0, name: "Level")]

        let busFX = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: rack.buses[0])
        rack.buses[0].knobMappings = [FaceKnobMapping(knob: 0, address: 0, name: "BusGain", nodeID: busFX.id)]
        let busParam = try #require(busFX.avAudioUnit?.auAudioUnit.parameterTree?.parameter(withAddress: 0))
        busParam.value = 3.5

        let appState = AppState()
        _ = appState // AppState 結線の型整合確認
        rack.selectBus(0)
        FaceKnobController.applyStoryValue(0.9, knob: 0, in: rack.slots[0])
        let trackParam = try #require(rack.slots[0].parameter(at: 0))
        #expect(abs(trackParam.value - 0.9) < 0.01)
        #expect(abs(busParam.value - 3.5) < 0.01)
    }
}
