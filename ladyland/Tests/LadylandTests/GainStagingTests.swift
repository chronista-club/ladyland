// Track 0.0 dB 基準ゲインステージング（INST Trim + フェーダー +6 dB）とステレオメーターの単体・統合テスト
import AVFoundation
import Combine
import Foundation
import Testing
@testable import Ladyland

@Suite("AudioGainMath")
struct AudioGainMathTests {
    @Test func trimConversion() {
        #expect(AudioGainMath.dbToLinear(0) == 1)
        #expect(abs(AudioGainMath.dbToLinear(6) - 1.99526) < 1e-4)
        #expect(abs(AudioGainMath.dbToLinear(-12) - 0.251189) < 1e-5)
        #expect(AudioGainMath.clampedTrimDB(40) == 18)
        #expect(AudioGainMath.clampedTrimDB(-40) == -12)
        #expect(AudioGainMath.clampedTrimDB(.nan) == 0)
        #expect(AudioGainMath.persistedTrimDB(0) == nil)
        #expect(AudioGainMath.dbText(0) == "0.0 dB")
        #expect(AudioGainMath.dbText(-0.04) == "0.0 dB")
        #expect(AudioGainMath.dbText(6) == "+6.0 dB")
    }

    @Test("フェーダー: 0 = 無音 / 0.8 = 0 dB / 1.0 = +6 dB、単調増加・連続")
    func faderTaper() {
        #expect(AudioGainMath.faderLinearGain(from: 0) == 0)
        #expect(AudioGainMath.faderLinearGain(from: -1) == 0)
        #expect(AudioGainMath.faderLinearGain(from: .nan) == 0)
        #expect(AudioGainMath.faderLinearGain(from: 0.8) == 1)
        #expect(abs(AudioGainMath.faderLinearGain(from: 1) - 1.99526) < 1e-4)
        #expect(AudioGainMath.faderLinearGain(from: 2) == AudioGainMath.faderLinearGain(from: 1))
        let curve = (0...1000).map { AudioGainMath.faderLinearGain(from: Float($0) / 1000) }
        for (a, b) in zip(curve, curve.dropFirst()) {
            #expect(b > a)
            #expect(b - a < 0.01)
        }
        #expect(AudioGainMath.faderDBText(0.8) == "0.0 dB")
        #expect(AudioGainMath.faderDBText(1) == "+6.0 dB")
        #expect(AudioGainMath.faderDBText(0) == "-∞ dB")
    }

    @Test @MainActor func trimDragClampsAndSnaps() {
        #expect(TrimControl.dragged(from: 0, translation: 30) == 6)
        #expect(TrimControl.dragged(from: 0, translation: 1000) == 18)
        #expect(TrimControl.dragged(from: 0, translation: -1000) == -12)
    }
}

@Suite("AudioMeterMath — dB 表示・ステレオ・残光")
struct AnalogMeterMathTests {
    @Test func normalizedMapping() {
        func at(_ db: Float) -> Float { AudioMeterMath.meterNormalized(linearPeak: AudioGainMath.dbToLinear(db)) }
        #expect(AudioMeterMath.meterNormalized(linearPeak: 0) == 0)
        #expect(at(-60) == 0)
        #expect(at(0) == 1)
        #expect(at(6) == 1)
        #expect(abs(at(-16) - 0.6667) < 1e-3)
        #expect(abs(at(-12) - 0.75) < 1e-3)
        #expect(abs(at(-3) - 0.9375) < 1e-3)
    }

    @Test func stereoPeaks() throws {
        func buffer(channels: AVAudioChannelCount, interleaved: Bool, _ values: [Float]) throws -> AVAudioPCMBuffer {
            let format = try #require(AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: channels, interleaved: interleaved))
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8))
            buffer.frameLength = 8
            for ch in 0..<Int(channels) {
                for i in 0..<8 { buffer.floatChannelData![ch][i * buffer.stride] = i == 7 ? values[ch] : 0 }
            }
            return buffer
        }
        let mono = AudioMeterMath.stereoPeakAmplitude(of: try buffer(channels: 1, interleaved: false, [-0.4]))
        #expect(mono.left == 0.4 && mono.right == 0.4)
        for interleaved in [false, true] {
            let stereo = AudioMeterMath.stereoPeakAmplitude(
                of: try buffer(channels: 2, interleaved: interleaved, [0.3, -0.7]))
            #expect(stereo.left == 0.3 && stereo.right == 0.7, "interleaved: \(interleaved)")
        }
    }

    @Test("残光はテンポ由来の 2φ（≈ 3.236）拍で 0 に収束し、低い入力では打ち直されない")
    func afterglow() {
        #expect(abs(AudioMeterMath.afterglowBeats - 3.2360679775) < 1e-9)
        #expect(abs(AudioMeterMath.afterglowSeconds(bpm: 70) - 2.7738) < 0.001)
        #expect(abs(AudioMeterMath.afterglowSeconds(bpm: 120) - 1.6180) < 0.001)
        #expect(abs(AudioMeterMath.afterglowSeconds(bpm: 140) - 1.3869) < 0.001)
        #expect(abs(AudioMeterMath.afterglowSeconds(bpm: 1) - (AudioMeterMath.afterglowBeats * 1.5)) < 1e-9)
        #expect(abs(AudioMeterMath.afterglowSeconds(bpm: 999) - (AudioMeterMath.afterglowBeats * 0.25)) < 1e-9)
        #expect(AudioMeterMath.meterTempo(70.3) == AudioMeterMath.meterTempo(70.0))
        #expect(MeterCanvas.unlitTintOpacity == 0.23)
        #expect(abs(MeterCanvas.residueOpacityScale - (0.62 / 0.38)) < 1e-9)

        let start = Date(timeIntervalSinceReferenceDate: 1000)
        var glow = MeterAfterglow()
        glow.strike(0, at: start, duration: 1)
        #expect(glow == MeterAfterglow(), "無音では打たれない")
        glow.strike(0.8, at: start, duration: 1)
        #expect(glow.value(at: start) == 0.8)
        let decay = stride(from: 0.0, through: 1.0, by: 0.05).map { glow.value(at: start.addingTimeInterval($0)) }
        for (a, b) in zip(decay, decay.dropFirst()) { #expect(b <= a) }
        #expect(glow.value(at: start.addingTimeInterval(1)) == 0)
        let before = glow
        glow.strike(0.1, at: start.addingTimeInterval(0.2), duration: 1)
        #expect(glow == before)
        glow.strike(0.7, at: start.addingTimeInterval(0.6), duration: 1)
        #expect(glow.value(at: start.addingTimeInterval(0.6)) == 0.7)
    }

    @Test("L/R は独立に減衰し、level = max(L, R)。無音へ落ち切った後は発火しない")
    @MainActor func stereoIngest() {
        let rack = InstrumentRack()
        let slot = rack.slots[0], bus = rack.buses[0], master = rack.masterStrip
        slot.ingestSampledPeak(left: 0.2, right: 0.6)
        bus.ingestSampledPeak(left: 0.6, right: 0.2)
        master.ingestSampledPeak(left: 0.5, right: 0)
        #expect(slot.levelLeft == 0.2 && slot.levelRight == 0.6 && slot.level == 0.6 && slot.peakHold == 0.6)
        #expect(bus.levelLeft == 0.6 && bus.levelRight == 0.2 && bus.level == 0.6)
        #expect(master.levelLeft == 0.5 && master.levelRight == 0 && master.level == 0.5)
        for _ in 0..<60 { slot.ingestSampledPeak(left: 0, right: 0) }
        #expect(slot.levelLeft == 0 && slot.levelRight == 0)
        var count = 0
        let watch = slot.objectWillChange.sink { count += 1 }
        for _ in 0..<100 { slot.ingestSampledPeak(left: 0, right: 0) }
        watch.cancel()
        #expect(count == 0)
        #expect(!slot.isStereo && bus.isStereo && master.isStereo)
    }
}

@Suite("ゲインステージング（実レンダリング）", .serialized)
@MainActor
struct GainStagingTests {
    init() {
        TestSteadyToneAU.register()
        TestAudioFXAU.register()
    }

    private func makeRack() async throws -> (InstrumentRack, InstrumentSlot) {
        let rack = InstrumentRack()
        rack.clearMasterAudioFX()
        try rack.startOffline(sampleRate: 48_000, maximumFrames: 512)
        let slot = rack.slots[0]
        try await rack.load(TestSteadyToneAU.component, into: slot)
        slot.sendMIDI([0x90, 60, 100])  // DC 0.10
        return (rack, slot)
    }

    private func output(_ rack: InstrumentRack) throws -> (left: Float, right: Float) {
        // mixer の音量補間は一定速度（+18 dB で約 0.35 秒）なので、収束まで回す
        for _ in 0..<96 { _ = try rack.renderOffline(frames: 256) }
        let buffer = try rack.renderOffline(frames: 256)
        let last = Int(buffer.frameLength) - 1
        return (buffer.floatChannelData![0][last], buffer.floatChannelData![1][last])
    }

    private func probe(_ rack: InstrumentRack, _ point: SignalProbePoint) throws -> Float {
        rack.signalProbe.select(point)
        defer { rack.signalProbe.select(nil) }
        for _ in 0..<8 { _ = try rack.renderOffline(frames: 256) }
        return rack.signalProbe.readWaveformSnapshot(frames: 256).left.map { abs($0) }.max() ?? 0
    }

    @Test("Trim とフェーダーは FX の有無どちらでも 1 回ずつだけ掛かり、Probe・メーター倍率・実音が一致する", arguments: [false, true])
    func trimAndFaderApplyOnce(withFX: Bool) async throws {
        let (rack, slot) = try await makeRack()
        defer { rack.engine.stop() }
        var fxID: UUID?
        if withFX {
            let fx = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: slot)
            fx.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 1
            fxID = fx.id
        }
        #expect(slot.isStereo)
        for (trim, gain): (Float, Float) in [(0, 0.8), (6, 0.8), (0, 1), (12, 1), (-12, 0.8), (6, 0.4)] {
            slot.trimDB = trim
            slot.gain = gain
            let trimmed = 0.10 * AudioGainMath.dbToLinear(trim)
            let expected = trimmed * AudioGainMath.faderLinearGain(from: gain)
            let context: Comment = "trim \(trim) gain \(gain) fx \(withFX)"
            #expect(abs(try output(rack).left - expected) < 0.004, context)
            #expect(abs(try probe(rack, .trackInstrumentOutput(track: 0)) - trimmed) < 0.004, context)
            #expect(abs(try probe(rack, .trackPostFader(track: 0)) - expected) < 0.004, context)
            if let fxID {
                #expect(abs(try probe(rack, .trackAudioFXOutput(track: 0, node: fxID)) - trimmed) < 0.004, context)
            }
            // Tap の生ピークは FX 有りなら Trim 済み、無しなら素の 0.10
            #expect(abs((withFX ? trimmed : 0.10) * slot.meterTapGain.left - expected) < 0.004, context)
        }
    }

    @Test("FX 付き Track / Bus でもフェーダー・Pan・Mute が実音に効き、Aux Send も Post-Fader のまま")
    func stripControlsWorkBehindFX() async throws {
        let (rack, slot) = try await makeRack()
        defer { rack.engine.stop() }
        let fx = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: slot)
        fx.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 1
        slot.pan = -0.5
        var out = try output(rack)
        #expect(abs(out.left - 0.10) < 0.002 && abs(out.right - 0.05) < 0.002)
        #expect(slot.meterTapGain.left == 1 && slot.meterTapGain.right == 0.5)
        slot.pan = 0

        rack.setTrackSend(slot, busIndex: 1, level: 0.5)
        #expect(abs(try output(rack).left - 0.15) < 0.002)
        slot.gain = 1
        #expect(abs(try output(rack).left - 0.15 * 1.99526) < 0.004, "Send も直接出力も同じフェーダー倍率")
        slot.mute = true
        #expect(try output(rack).left < 0.001)
        slot.mute = false
        slot.gain = 0.8
        rack.setTrackSend(slot, busIndex: 1, level: 0)

        let bus = rack.buses[0]
        rack.setTrackOutput(slot, to: .bus(0))
        let busFX = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: bus)
        busFX.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 1
        bus.gain = 1
        bus.pan = 0.5
        out = try output(rack)
        #expect(abs(out.right - 0.1995) < 0.003 && abs(out.left - 0.0998) < 0.003)
        rack.removePluginNode(busFX.id, from: bus)
        out = try output(rack)
        #expect(abs(out.right - 0.1995) < 0.003 && abs(out.left - 0.0998) < 0.003, "FX を外しても同じ")
    }

    @Test("FX の抜き差し・席の入れ替えで Trim が付いて回り、外した席は 0 dB に戻る")
    func trimFollowsContents() async throws {
        let (rack, slot) = try await makeRack()
        defer { rack.engine.stop() }
        let base = rack.engine.attachedNodes.count
        slot.trimDB = 6
        let boosted: Float = 0.10 * 1.99526
        let fx = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: slot)
        fx.auAudioUnit.parameterTree?.parameter(withAddress: 0)?.value = 1
        #expect(abs(try output(rack).left - boosted) < 0.003)

        rack.swapSlots(0, 5)
        #expect(slot.trimDB == 0)
        let moved = rack.slots[5]
        #expect(moved.trimDB == 6 && moved.isStereo)
        #expect(abs(try output(rack).left - boosted) < 0.003)

        rack.removePluginNode(fx.id, from: moved)
        #expect(abs(try output(rack).left - boosted) < 0.003)
        #expect(rack.engine.attachedNodes.count == base, "trimMixer / faderMixer が残らない")

        _ = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: moved)
        rack.unload(moved)
        #expect(moved.trimDB == 0 && !moved.isStereo)
        #expect(rack.engine.attachedNodes.count == base - 2, "音源と outputMixer も外れる")
        let draft = try #require(moved.drafts.last)
        #expect(draft.trimDB == 6)
        await rack.activateDraft(withID: draft.id, on: moved)
        #expect(moved.trimDB == 6)

        try await rack.load(TestSteadyToneAU.component, into: moved)
        #expect(moved.trimDB == 0, "別の音源へ前の持ち上げを持ち越さない")
    }

    @Test("AU が見つからず Trim だけ残った席へ別の音源を載せても、前の持ち上げは掛からない")
    func failedRestoreDoesNotLeakTrim() async throws {
        let rack = InstrumentRack()
        var seat = SlotSnapshot(
            index: 0, componentType: kAudioUnitType_MusicDevice, componentSubType: 0x6E6F6E65,
            componentManufacturer: 0x6E6F6E65, name: "Missing", gain: 0.8, state: nil, knobs: nil)
        seat.trimDB = 18
        await rack.restore(from: RackSnapshot(slots: [seat], selected: 0))
        let slot = rack.slots[0]
        #expect(slot.audioUnit == nil && slot.trimDB == 18, "保存で失わないよう席には残す")
        try await rack.load(TestSteadyToneAU.component, into: slot)
        #expect(slot.trimDB == 0)
    }

    @Test("LadySampler（固定 4 段 FX）: Trim は入口で 1 回だけ、外せばノードが残らない")
    func samplerFixedEffects() async throws {
        let rack = InstrumentRack()
        try rack.startOffline(sampleRate: 48_000, maximumFrames: 512)
        defer { rack.engine.stop() }
        let base = rack.engine.attachedNodes.count
        let slot = rack.slots[0]
        try await rack.load(LadySampler.catalogEntry, into: slot)
        slot.trimDB = 6
        slot.gain = 1
        let mixing = try #require(slot.audioUnit as? AVAudioMixing)
        #expect(abs(mixing.volume - 1.99526) < 1e-3, "音源の接続は Trim だけ（フェーダーは faderMixer）")
        #expect(abs(slot.probeTrimGain.value - 1.99526) < 1e-3)
        #expect(abs(slot.probeGain.value - 1.99526) < 1e-3, "Post-Fader は FX 出力を拾うのでフェーダーだけ")
        #expect(abs(slot.meterTapGain.left - 3.98107) < 1e-2, "メーターは音源を直に拾うので Trim × フェーダー")
        rack.unload(slot)
        #expect(rack.engine.attachedNodes.count == base)
    }

    @Test("Trim は SQLite（重い保存・軽い保存）と .lldata を往復し、0 dB は書かない")
    func trimPersistence() async throws {
        let rack = InstrumentRack()
        let slot = rack.slots[0]
        try await rack.load(TestSteadyToneAU.component, into: slot)
        slot.trimDB = 4.5
        #expect(slot.keepCopyOnShelf())
        slot.rememberAsDefault()
        slot.trimDB = 9
        rack.slots[3].trimDB = -6  // 空席でも Trim だけで保存対象になる
        let db = try RackDatabase.inMemory()

        func check(_ snap: RackSnapshot, _ expected: Float) throws {
            let seat = try #require(snap.slots.first { $0.index == 0 })
            #expect(seat.trimDB == expected)
            #expect(seat.drafts?.first?.trimDB == 4.5)
            #expect(seat.defaultSnapshot?.trimDB == 4.5)
            #expect(snap.slots.first { $0.index == 3 }?.trimDB == -6)
        }
        try db.save(rack.snapshot(), includeBlobs: true)
        try check(try #require(try db.load()), 9)
        slot.trimDB = 3
        try db.save(rack.snapshot(), includeBlobs: false)
        let loaded = try #require(try db.load())
        try check(loaded, 3)

        let copy = try db.duplicateWorkspace(db.activeWorkspaceID(), name: "copy")
        try db.setActiveWorkspace(copy.id)
        #expect(try db.load()?.slots.first { $0.index == 0 }?.trimDB == 3, "Workspace 複製でも残る")

        let text = LlDataSnapshot.export(loaded, at: Date())
        let imported = try LlDataSnapshot.import(text)
        let seat = try #require(imported.slots.first { $0.index == 0 })
        #expect(seat.trimDB == 3 && seat.drafts?.first?.trimDB == 4.5 && seat.defaultSnapshot?.trimDB == 4.5)

        let other = InstrumentRack()
        await other.restore(from: loaded)
        #expect(other.slots[0].trimDB == 3 && other.slots[3].trimDB == -6)

        slot.trimDB = 0
        #expect(rack.snapshot().slots.first { $0.index == 0 }?.trimDB == nil)
    }
}
