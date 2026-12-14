// mem_1ChzJnkEHuTGzbit227pHK — Step 1: PluginCatalog 種別列挙・DAG 循環防止・Bus Solo 解決の純粋計算テスト
import AVFoundation
import Testing
@testable import Ladyland

@Suite("PluginCatalog Kind & Bus Routing Calculations")
struct PluginStackRoutingCalcTests {
    @Test("PluginKind classifies MIDI FX, Instrument, Effect, and MusicEffect")
    func pluginKindClassification() {
        let midiDesc = AudioComponentDescription(
            componentType: kAudioUnitType_MIDIProcessor,
            componentSubType: 0x6d667831,
            componentManufacturer: 0x4348524e,
            componentFlags: 0, componentFlagsMask: 0)
        let instDesc = AudioComponentDescription(
            componentType: kAudioUnitType_MusicDevice,
            componentSubType: 0x696e7331,
            componentManufacturer: 0x4348524e,
            componentFlags: 0, componentFlagsMask: 0)
        let fxDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: 0x61667831,
            componentManufacturer: 0x4348524e,
            componentFlags: 0, componentFlagsMask: 0)
        let musicFxDesc = AudioComponentDescription(
            componentType: kAudioUnitType_MusicEffect,
            componentSubType: 0x6d756631,
            componentManufacturer: 0x4348524e,
            componentFlags: 0, componentFlagsMask: 0)

        #expect(InstrumentComponent(name: "Arp", manufacturer: "Chronista", description: midiDesc).kind == .midiFX)
        #expect(InstrumentComponent(name: "Synth", manufacturer: "Chronista", description: instDesc).kind == .instrument)
        #expect(InstrumentComponent(name: "Delay", manufacturer: "Chronista", description: fxDesc).kind == .audioFX)
        #expect(InstrumentComponent(name: "Vocoder", manufacturer: "Chronista", description: musicFxDesc).kind == .audioFX)

        let audioFX = PluginCatalog.audioEffects()
        #expect(!audioFX.isEmpty)
        #expect(audioFX.allSatisfy { $0.kind == .audioFX && !isDenyListed($0.name) })
    }

    @Test("BusRoutingGraph rejects self-loops and multi-hop cycles across outputs and sends, while allowing DAGs")
    func busRoutingDAGValidation() {
        var outputs = Array(repeating: AudioOutputTarget.master, count: 8)
        var sends = Array(repeating: [Int: Float](), count: 8)

        // 自己ループ不可
        #expect(!BusRoutingGraph.canRoute(fromBus: 0, toBus: 0, outputs: outputs, sends: sends))
        // 範囲外不可
        #expect(!BusRoutingGraph.canRoute(fromBus: 0, toBus: 8, outputs: outputs, sends: sends))
        #expect(!BusRoutingGraph.canRoute(fromBus: -1, toBus: 0, outputs: outputs, sends: sends))

        // B0 -> B1 -> B2 は有効な多段カスケード
        #expect(BusRoutingGraph.canRoute(fromBus: 0, toBus: 1, outputs: outputs, sends: sends))
        outputs[0] = .bus(1)
        #expect(BusRoutingGraph.canRoute(fromBus: 1, toBus: 2, outputs: outputs, sends: sends))
        outputs[1] = .bus(2)

        // B2 -> B0 は 3-hop 閉路を作るため拒否
        #expect(!BusRoutingGraph.canRoute(fromBus: 2, toBus: 0, outputs: outputs, sends: sends))
        // B1 -> B0 も 2-hop 閉路を作るため拒否
        #expect(!BusRoutingGraph.canRoute(fromBus: 1, toBus: 0, outputs: outputs, sends: sends))
        // ダイヤモンド DAG: B0 -> B2 (Send) は閉路を作らないので許可
        #expect(BusRoutingGraph.canRoute(fromBus: 0, toBus: 2, outputs: outputs, sends: sends))

        // Send 経由の閉路も拒否: B2 から B3 へ Send > 0 があるとき、B3 -> B0 は B0->B1->B2->B3->B0 で閉路
        sends[2][3] = 0.4
        #expect(!BusRoutingGraph.canRoute(fromBus: 3, toBus: 0, outputs: outputs, sends: sends))
        // Send 量が 0 ならエッジ無しとして許可
        sends[2][3] = 0
        #expect(BusRoutingGraph.canRoute(fromBus: 3, toBus: 0, outputs: outputs, sends: sends))
    }

    @Test("SoloResolution keeps downstream Buses open for soloed Tracks and upstream feeders open for soloed Buses")
    func soloResolutionAcrossTracksAndBuses() {
        // Track 0 outputs to Bus 0, sends to Bus 2; Bus 0 outputs to Bus 1 -> Master.
        // Track 1 outputs to Bus 3 -> Master.
        let tracks: [SoloResolution.Strip] = [
            .init(solo: true, output: .bus(0), activeSends: [2]),
            .init(solo: false, output: .bus(3), activeSends: []),
        ]
        let buses: [SoloResolution.Strip] = [
            .init(solo: false, output: .bus(1), activeSends: []), // Bus 0
            .init(solo: false, output: .master, activeSends: []), // Bus 1
            .init(solo: false, output: .master, activeSends: []), // Bus 2
            .init(solo: false, output: .master, activeSends: []), // Bus 3
        ]

        let trackSoloed = SoloResolution.resolve(tracks: tracks, buses: buses)
        #expect(trackSoloed.trackSuppressed == [false, true])
        // Bus 0, 1 (cascade) and Bus 2 (send) must stay open; Bus 3 is suppressed
        #expect(trackSoloed.busSuppressed == [false, false, false, true])

        // Now solo Bus 3 only: Track 1 feeds Bus 3 so Track 1 and Bus 3 stay open, Track 0 and Bus 0..2 are suppressed
        let tracks2: [SoloResolution.Strip] = [
            .init(solo: false, output: .bus(0), activeSends: [2]),
            .init(solo: false, output: .bus(3), activeSends: []),
        ]
        let buses2: [SoloResolution.Strip] = [
            .init(solo: false, output: .bus(1), activeSends: []),
            .init(solo: false, output: .master, activeSends: []),
            .init(solo: false, output: .master, activeSends: []),
            .init(solo: true, output: .master, activeSends: []),
        ]
        let busSoloed = SoloResolution.resolve(tracks: tracks2, buses: buses2)
        #expect(busSoloed.trackSuppressed == [true, false])
        #expect(busSoloed.busSuppressed == [true, true, true, false])
    }
}
