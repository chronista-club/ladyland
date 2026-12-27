// mem_1CiQQk4c3CYnLqiS5hvMeZ（v2: Rust 核・Wavetable・静寂計器）/ mem_1CiQFH5dWHDprpc1FD3PB2
//! Lady Red（`'ldrd'`、design/16 §Lady Red）— 核・4 Slot・Morph・保存・画面。

import AVFoundation
import AppKit
import BuiltinDSP
import SwiftUI
import Testing

@testable import Ladyland

/// L/R の 1 本。測るのはここだけ
private struct Take {
    var left: [Float] = [], right: [Float] = []
    var peak: Float { (left + right).reduce(0) { max($0, abs($1)) } }
    var peakDB: Float { 20 * log10(max(peak, 1e-9)) }
    var isFinite: Bool { (left + right).allSatisfy(\.isFinite) }
    static func rms(_ x: some Collection<Float>) -> Float {
        x.isEmpty ? 0 : sqrt(x.reduce(0) { $0 + $1 * $1 } / Float(x.count))
    }
    var rms: Float { Self.rms(left) }
    /// 相手との差を自分の大きさで割ったもの（0 = 同じ波形）
    func difference(_ other: Take) -> Float {
        Self.rms(zip(left, other.left).map { $0 - $1 }) / max(rms, 1e-9)
    }
    /// 1 サンプル差分 / 全体 — 高域の量のものさし
    var brightness: Float { Self.rms(zip(left.dropFirst(), left).map { $0 - $1 }) / max(rms, 1e-9) }
    /// 周波数 1 本ぶんの振幅（Hann 窓。後半だけを見る）
    func amplitude(at hz: Double, rate: Double) -> Double {
        let x = left.suffix(left.count / 2)
        var re = 0.0, im = 0.0
        for (i, v) in x.enumerated() {
            let window = 0.5 - 0.5 * cos(2 * .pi * Double(i) / Double(x.count))
            re += Double(v) * window * cos(2 * .pi * hz * Double(i) / rate)
            im += Double(v) * window * sin(2 * .pi * hz * Double(i) / rate)
        }
        return hypot(re, im) * 4 / Double(x.count)
    }
    /// 上向きゼロ交差から基本周波数（正弦波用）
    func frequency(rate: Double) -> Double {
        let ups = (1..<left.count).filter { left[$0 - 1] < 0 && left[$0] >= 0 }
        guard let first = ups.first, let last = ups.last, last > first else { return 0 }
        return Double(ups.count - 1) * rate / Double(last - first)
    }
}

private final class Rig {
    let red: LadyRed
    private var time = 0.0
    var rate: Double { red.outputBusses[0].format.sampleRate }

    init(rate: Double = 48000) throws {
        red = try LadyRed(componentDescription: LadyRed.registeredDescription)
        try setRate(rate)
    }
    /// Slot A だけ・Morph なし・全部初期値に、指定だけ足した素の音
    static func bare(rate: Double = 48000, _ values: [LadyRedParameter: Float] = [:]) throws -> Rig {
        let rig = try Rig(rate: rate)
        for slot in 1..<LadyRed.slotCount { rig.red.setSlotEnabled(slot, false) }
        rig.red.clearMorph()
        let clean: [LadyRedParameter: Float] = [.bite95: 0, .osc2Fine: 0]
        for id in LadyRedParameter.allCases { rig.red.setValue(id, values[id] ?? clean[id] ?? id.initial) }
        return rig
    }
    /// 正弦波 1 本（フィルターは開けきる）
    static let sine: [LadyRedParameter: Float] = [
        .osc1Wave: 3, .oscMix: 0, .cutoff: 18500, .filterEnvAmt: 0, .resonance: 0, .filterMode: 0,
        .aSustain: 1, .aAttack: 0.0005,
    ]
    func setRate(_ rate: Double) throws {
        try red.outputBusses[0].setFormat(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!)
        red.refreshEngineRate()
    }
    func midi(_ bytes: UInt8..., at when: AUEventSampleTime = AUEventSampleTimeImmediate) {
        bytes.withUnsafeBufferPointer { red.scheduleMIDIEventBlock?(when, 0, bytes.count, $0.baseAddress!) }
    }
    func chord(_ notes: [UInt8] = [60, 64, 67], velocity: UInt8 = 100) { for n in notes { midi(0x90, n, velocity) } }
    @discardableResult
    func render(_ seconds: Double = 0.25, block: Int = 512, event: UnsafePointer<AURenderEvent>? = nil) -> Take {
        var take = Take(), left = Int(seconds * rate), event = event
        let buffer = AVAudioPCMBuffer(pcmFormat: red.outputBusses[0].format, frameCapacity: UInt32(block))!
        while left > 0 {
            let n = min(block, left)
            buffer.frameLength = UInt32(n)
            var flags = AudioUnitRenderActionFlags(), stamp = AudioTimeStamp()
            stamp.mSampleTime = time
            let status = red.internalRenderBlock(&flags, &stamp, UInt32(n), 0, buffer.mutableAudioBufferList, event, nil)
            #expect(status == noErr)
            take.left += UnsafeBufferPointer(start: buffer.floatChannelData![0], count: n)
            take.right += UnsafeBufferPointer(start: buffer.floatChannelData![1], count: n)
            time += Double(n); left -= n; event = nil
        }
        return take
    }
    var on: [LadyRed.VoiceState] { red.voiceStates().filter(\.isOn) }
}

/// 同じ音を設定だけ変えて録る
private func take(_ values: [LadyRedParameter: Float], note: UInt8 = 48, seconds: Double = 0.4) throws -> Take {
    let rig = try Rig.bare(values)
    rig.midi(0x90, note, 100)
    return rig.render(seconds)
}

@Suite("Lady Red — 核")
struct LadyRedKernelTests {
    @Test("P1 の顔つまみは番地 0–7 で固定")
    func faceAddresses() throws {
        #expect(LadyRedParameter.allCases.prefix(8).map(\.id) == [
            "cutoff", "resonance", "filterEnvAmt", "fmAmount", "osc2Pitch", "modAmount", "bite95", "fDecay",
        ])
        let red = try Rig().red
        #expect(red.parameterTree?.allParameters.map(\.address) == LadyRedParameter.allCases.map(\.address))
        let filled = FaceKnobAssignment.fillingDefaults(
            [], parameters: red.parameterTree!.allParameters.map { ($0.address, $0.displayName) })
        #expect(filled.prefix(8).map(\.address) == Array(0..<8))
        #expect(filled.prefix(8).map(\.knob) == Array(0..<8))
    }

    @Test("正規化は往復し、対数パラメータは対数で割れる")
    func normalization() {
        for id in LadyRedParameter.allCases {
            #expect(id.range.contains(id.initial))
            for n in [0, 0.25, 0.5, 1] { #expect(abs(id.normalized(id.physical(n)) - n) < 1e-4, "\(id)") }
        }
        #expect(abs(LadyRedParameter.cutoff.physical(0.5) - sqrt(35 * 18500)) < 1)
    }

    @Test("初期音色の 3 和音は 0 dB 基準で -8…-2 dBFS、Note Off と CC123 で無音に落ちる")
    func levelAndSilence() throws {
        for stop in [0, 1, 2] {
            let rig = try Rig()
            #expect(rig.render(0.1).peak == 0)
            rig.chord()
            let sound = rig.render(1)
            #expect(sound.isFinite)
            #expect((-8 ... -2).contains(sound.peakDB), "\(sound.peakDB) dBFS")
            switch stop {
            case 0: for n: UInt8 in [60, 64, 67] { rig.midi(0x80, n, 0) }
            case 1: for n: UInt8 in [60, 64, 67] { rig.midi(0x90, n, 0) }
            default: rig.midi(0xB0, 123, 0)
            }
            rig.render(4)
            #expect(rig.render(0.1).peak == 0)
            #expect(rig.red.live.activeVoices == 0)
        }
    }

    @Test("CC120 は長いリリースも切る")
    func allSoundOff() throws {
        let rig = try Rig.bare([.aRelease: 5])
        rig.chord()
        rig.render(0.2)
        rig.midi(0xB0, 120, 0)
        rig.render(0.1)
        #expect(rig.render(0.05).peak < 1e-4)
    }

    @Test("全プリセットの 3 和音が実用音量で、最悪の演奏でも ±1 を超えない")
    func presets() throws {
        let rig = try Rig()
        let presets = try #require(rig.red.factoryPresets)
        #expect(presets.count == 16)
        for preset in presets {
            rig.red.currentPreset = preset
            rig.chord()
            let sound = rig.render(1.5)
            print(String(format: "Lady Red %@: %.1f dBFS", preset.name, sound.peakDB))
            #expect(sound.isFinite)
            #expect((-10 ... -1).contains(sound.peakDB), "\(preset.name): \(sound.peakDB) dBFS")
            rig.midi(0xB0, 1, 127); rig.midi(0xD0, 127)
            rig.chord(Array(36..<60), velocity: 127)
            let worst = rig.render(0.5)
            #expect(worst.isFinite && worst.peak <= 1)
            rig.midi(0xB0, 1, 0); rig.midi(0xD0, 0); rig.midi(0xB0, 120, 0)
            rig.render(1)
        }
    }

    @Test("全チャンネル（ch1〜16、Keystage ch10 含む）で 16 音ポリフォニック・ペダル・スチール順")
    func allocation() throws {
        for ch: UInt8 in [0, 9] {  // ch1 (0x90) でも Keystage 実機の ch10 (0x99) でも 16 音ポリ
            let rig = try Rig.bare([.aRelease: 5])
            for n in UInt8(40)..<56 { rig.midi(0x90 | ch, n, 100) }
            rig.render(0.05)
            #expect(rig.on.count == 16, "ch\(ch + 1) で 16 音同時に鳴る")
            rig.midi(0x80 | ch, 47, 0)
            rig.render(0.01)
            rig.midi(0x90 | ch, 80, 100)  // リリース中の 47 を使う
            rig.render(0.01)
            #expect(Set(rig.on.map(\.note)) == Set((40..<56).filter { $0 != 47 } + [80]))
            rig.midi(0x90 | ch, 81, 100)  // 空きなし → 最古の 40
            rig.render(0.01)
            #expect(!rig.on.contains { $0.note == 40 } && rig.on.contains { $0.note == 81 })

            // 同チャンネルのペダルでも ch1 ペダルでもホールドされる
            rig.midi(0xB0 | ch, 64, 127)
            for n in rig.on.map(\.note) { rig.midi(0x80 | ch, n, 0) }
            rig.render(0.01)
            #expect(rig.on.count == 16 && rig.on.allSatisfy(\.sustained))
            rig.midi(0xB0 | ch, 64, 0)
            rig.render(0.01)
            #expect(rig.on.allSatisfy { !$0.isOn && !$0.sustained })
        }
    }

    @Test("16 ボイス満席からのスチールは段差を作らない")
    func stealingBridges() throws {
        var values = Rig.sine
        values[.aAttack] = 0.05
        let rig = try Rig.bare(values)
        rig.midi(0x99, 48, 127)  // 最古（次に奪われるボイス）
        rig.render(0.01)
        for n in UInt8(60)..<75 { rig.midi(0x99, n, 1) }  // 残り 15 ボイスを極小音量で埋める
        let steady = rig.render(0.3)
        let limit = zip(steady.left.dropFirst(), steady.left).map { abs($0 - $1) }.max()!
        rig.midi(0x99, 48, 20)  // 17 音目で最古の 48 を奪う → 段差があればここに出る
        let after = rig.render(0.05)
        let joined = [steady.left.last!] + after.left
        #expect(zip(joined.dropFirst(), joined).map { abs($0 - $1) }.max()! < limit * 2)
    }

    @Test("Pitch Bend はどのチャンネル（ch1 / ch10）でも標準 ±2 半音")
    func bend() throws {
        for channel: UInt8 in [0, 9] {
            let rig = try Rig.bare(Rig.sine)
            rig.midi(0xE0 | channel, 0, 0)
            rig.midi(0x90 | channel, 100, 100)
            rig.render(0.1)
            let expected = 440 * exp2((100 - 2.0 - 69) / 12)
            #expect(abs(rig.render(0.5).frequency(rate: rig.rate) / expected - 1) < 0.003)
        }
    }

    @Test("MIDI は 1 チャンクに複数・サンプル位置どおり・溢れても音が残らない")
    func midiTiming() throws {
        let rig = try Rig()
        rig.render(1024 / rig.rate)
        rig.midi(0x90, 60, 100, 0x90, 64, 100, 0x90, 67, 100, at: AUEventSampleTimeImmediate + 200)
        let sound = rig.render(512 / rig.rate)
        #expect(sound.left.prefix(200).allSatisfy { $0 == 0 })
        #expect(sound.left[200..<264].contains { $0 != 0 })
        #expect(Set(rig.on.map(\.note)) == [60, 64, 67])
        rig.midi(0x90, 72, 100, at: 1536 + 100)  // 絶対時刻
        rig.render(100 / rig.rate)
        #expect(!rig.on.contains { $0.note == 72 })
        rig.render(16 / rig.rate)
        #expect(rig.on.contains { $0.note == 72 })
        for _ in 0..<1200 { rig.midi(0xD0, 80) }
        rig.render(0.01)
        #expect(rig.on.isEmpty)
        // 取り消しの後のノートは生きる
        rig.midi(0x90, 50, 100); rig.red.silenceForRateChange(); rig.midi(0x90, 52, 100)
        rig.render(0.01)
        #expect(rig.on.allSatisfy { $0.note == 52 } && !rig.on.isEmpty)
    }

    @Test("render イベントのパラメータはサンプル位置で効き、フォーカス中の Slot だけを動かす")
    func parameterEvents() throws {
        let rig = try Rig.bare()
        rig.midi(0x90, 60, 100)
        rig.render(0.1)
        var event = AURenderEvent()
        event.parameter = AUParameterEvent(
            next: nil, eventSampleTime: AUEventSampleTimeImmediate + 100, eventType: .parameterRamp,
            reserved: (0, 0, 0), rampDurationSampleFrames: 300,
            parameterAddress: LadyRedParameter.cutoff.address, value: 9000)
        // 16 サンプルずつ描いて、ボイスの実効カットオフで時刻とランプを追う
        rig.red.setValue(.filterEnvAmt, 0)
        rig.red.setValue(.keyTrack, 0)
        rig.render(0.2)
        let start = rig.on[0].cutoff
        func after(_ frames: Int, _ event: UnsafePointer<AURenderEvent>? = nil) -> Double {
            rig.render(Double(frames) / rig.rate, block: frames, event: event)
            return rig.on[0].cutoff
        }
        #expect(abs(withUnsafePointer(to: &event) { after(100, $0) } - start) < 1)
        event.parameter.eventSampleTime = AUEventSampleTimeImmediate
        let half = withUnsafePointer(to: &event) { after(150, $0) }
        #expect(abs(half / sqrt(start * 9000) - 1) < 0.05, "ランプの半分 = 対数の真ん中")
        #expect(abs(after(160) / 9000 - 1) < 0.01)
        #expect(rig.red.value(.cutoff) == 9000)
        #expect(rig.red.value(.cutoff, slot: 1) != 9000)
    }

    @Test("小数の sampleTime でも頼まれた長さの外へ書かない", arguments: [48000.0, 192000])
    func fractionalSampleTime(rate: Double) throws {
        let rig = try Rig(rate: rate)
        rig.chord()
        let buffer = AVAudioPCMBuffer(pcmFormat: rig.red.outputBusses[0].format, frameCapacity: 1024)!
        buffer.frameLength = 1024
        for block in 0..<200 {
            for c in 0..<2 { for i in 512..<1024 { buffer.floatChannelData![c][i] = 7 } }
            var flags = AudioUnitRenderActionFlags(), stamp = AudioTimeStamp()
            stamp.mSampleTime = 0.3 + Double(block) * 512
            #expect(rig.red.internalRenderBlock(&flags, &stamp, 512, 0, buffer.mutableAudioBufferList, nil, nil) == noErr)
            #expect((0..<2).allSatisfy { c in (512..<1024).allSatisfy { buffer.floatChannelData![c][$0] == 7 } })
        }
    }

    @Test("押したまま Unison・フィルター種別・波形を替えても段差が出ない", arguments: [
        (LadyRedParameter.unison, Float(2)), (.filterMode, 1), (.osc1Wave, 2),
    ])
    func rewiringBridges(id: LadyRedParameter, value: Float) throws {
        let rig = try Rig.bare(Rig.sine)
        rig.midi(0x90, 60, 100)
        let steady = rig.render(0.3)
        func step(_ x: [Float]) -> Float { zip(x.dropFirst(), x).map { abs($0 - $1) }.max()! }
        rig.red.setValue(id, value)
        let after = rig.render(0.05).left
        let ratio = step([steady.left.last!] + after) / step(steady.left)
        #expect(ratio < 2.5, "\(ratio) 倍（落ち着いた後は \(step(Array(after.suffix(1000))) / step(steady.left)) 倍）")
    }

    @Test("44.1k → 96k → 192k でもピッチは同じ、極端な値でも有限")
    func rates() throws {
        let rig = try Rig.bare(rate: 44100, Rig.sine)
        for rate: Double in [44100, 96000, 192000] {
            rig.red.silenceForRateChange()
            try rig.setRate(rate)
            #expect(rig.red.engineRate == rate)
            rig.render(1)
            rig.midi(0x90, 69, 100)
            rig.render(0.05)
            #expect(abs(rig.render(0.5).frequency(rate: rate) - 440) < 1)
            rig.midi(0x80, 69, 0)
        }
        for edge in [\ClosedRange<Float>.lowerBound, \.upperBound] {
            for rate: Double in [44100, 192000] {
                let extreme = try Rig(rate: rate)
                for id in LadyRedParameter.allCases { extreme.red.setValue(id, id.range[keyPath: edge]) }
                for source in LadyRedMorphSource.allCases {
                    for id in LadyRedParameter.allCases { extreme.red.setMorph(source, id, 1) }
                }
                extreme.midi(0xE0, 127, 127); extreme.midi(0xD0, 127); extreme.midi(0xB0, 1, 127)
                extreme.chord([0, 24, 60, 100, 127], velocity: 127)
                let sound = extreme.render(0.3)
                #expect(sound.isFinite && sound.peak <= 1)
                extreme.red.setValue(.cutoff, .nan)
                #expect(extreme.red.value(.cutoff).isFinite)
            }
        }
    }
}

@Suite("Lady Red — 音作り")
struct LadyRedSoundTests {
    @Test("相互変調・Bite・Unison がそれぞれ波形を変える", arguments: [
        ("Hard Sync", [.oscMix: 1, .osc2Pitch: 7], [.hardSync: 1]),
        ("FM", [.osc1Wave: 3, .osc2Wave: 3, .oscMix: 0], [.fmAmount: 0.5]),
        ("Noise FM", [.osc1Wave: 3, .osc2Wave: 4, .oscMix: 0], [.fmAmount: 0.5]),
        ("Noise 色", [.osc2Wave: 4, .oscMix: 1], [.osc2Fine: 40]),
        ("Ring", [.osc2Pitch: 7], [.ringMod: 1]),
        ("DAC Bite", [.cutoff: 18500], [.bite95: 1]),
        ("Distortion", [:], [.distortion: 1]),
        ("Ratio Mode", [.oscMix: 1], [.ratioMode: 1]),
        ("鍵盤追従", [.oscMix: 1], [.osc2KbdTrack: 0]),
        ("Mod Env → Pitch", [.oscMix: 1], [.modAmount: 0.5]),
        ("Mod Env → FM", [.modDest: 1], [.modAmount: 0.5]),
        ("Mod Env → PW", [.modDest: 2, .osc1Wave: 1], [.modAmount: 0.5]),
        ("LFO → Pitch", [:], [.lfoAmount: 0.5]),
        ("LFO → Filter", [.lfoDest: 1], [.lfoAmount: 0.5]),
        ("LFO → PW", [.lfoDest: 2, .osc1Wave: 1], [.lfoAmount: 0.5]),
        ("LFO → FM", [.lfoDest: 3], [.lfoAmount: 0.5]),
    ] as [(String, [LadyRedParameter: Float], [LadyRedParameter: Float])])
    func circuits(name: String, base: [LadyRedParameter: Float], change: [LadyRedParameter: Float]) throws {
        let before = try take(base), after = try take(base.merging(change) { $1 })
        #expect(before.rms > 0.003 && after.rms > 0.003, "\(name) は鳴っている")
        #expect(before.difference(after) > 0.05, "\(name): \(before.difference(after))")
        #expect(try take(base).difference(before) == 0, "同じ設定は同じ音（決定的）")
    }

    @Test("全波形・全 LFO・全フィルターが有限で鳴る")
    func everyChoice() throws {
        for id: LadyRedParameter in [.osc1Wave, .osc2Wave, .lfoWave, .filterMode, .unison, .slotOctave] {
            for step in Int(id.range.lowerBound)...Int(id.range.upperBound) {
                let sound = try take([id: Float(step), .lfoAmount: 0.4, .cutoff: 900], seconds: 0.2)
                #expect(sound.isFinite && sound.rms > 0.002, "\(id) \(step)")
            }
        }
    }

    @Test("24dB LP は 12dB より暗く、HP は低域を切る")
    func filterSlopes() throws {
        let base: [LadyRedParameter: Float] = [.cutoff: 500, .filterEnvAmt: 0, .resonance: 0.2, .keyTrack: 0]
        let modes = try (0...4).map { mode in try take(base.merging([.filterMode: Float(mode)]) { $1 }) }
// カットオフの 2 オクターブ上（C3 の 16 倍音）で、24dB は 12dB より 10dB 以上低い
        let high = modes.map { $0.amplitude(at: 130.8128 * 16, rate: 48000) }
        #expect(high[1] < high[0] * 0.32, "\(20 * log10(high[1] / high[0])) dB")
        #expect(modes[3].brightness > modes[0].brightness * 2)
    }

    @Test("Filter EG と Amp EG は独立")
    func independentEnvelopes() throws {
        // Filter は速く閉じ、Amp は保つ → 音量は残って暗くなる
        let pluck = try take([.cutoff: 200, .filterEnvAmt: 0.8, .fDecay: 0.05, .fSustain: 0, .aSustain: 1, .keyTrack: 0],
                             seconds: 0.6)
        let head = Take(left: Array(pluck.left.prefix(1500))), tail = Take(left: Array(pluck.left.suffix(6000)))
        #expect(tail.rms > 0.005 && tail.brightness < head.brightness * 0.5)
        // Amp だけ短く
        let short = try take([.aDecay: 0.03, .aSustain: 0, .fSustain: 1], seconds: 0.6)
        #expect(Take.rms(short.left.suffix(4000)) < short.rms * 0.01)
    }

    @Test("最短アタックは 0.5ms で立ち上がる")
    func snapAttack() throws {
        let rig = try Rig.bare([.aAttack: 0.0005, .aSustain: 1])
        rig.midi(0x90, 60, 127)
        rig.render(0.0008)
        #expect(rig.on.first!.envelope > 0.99)
    }

    @Test("Unison は左右に広がり、ポリ数も音量も食わない")
    func unison() throws {
        let one = try take([:]), four = try take([.unison: 2])
        #expect(one.left == one.right)
        #expect(Take.rms(zip(four.left, four.right).map { $0 - $1 }) > four.rms * 0.2)
        #expect((0.5...2).contains(four.rms / one.rms))
        let rig = try Rig.bare([.unison: 2])
        rig.chord(Array(40..<56))
        rig.render(0.02)
        #expect(rig.on.count == 16)
    }

    @Test("Bite の折り返しは、どのサンプルレートでも同じ周波数に出る")
    func biteRate() throws {
        // C7 の正弦波を約 28kHz で刻むと 28000 - 2093 Hz に像が出る
        let images = try [96000.0, 192000].map { rate in
            let levels = try [Float(0), 1].map { bite in
                let rig = try Rig.bare(rate: rate, Rig.sine.merging([.bite95: bite]) { $1 })
                rig.midi(0x90, 96, 127)
                let sound = rig.render(0.3)
                return sound.amplitude(at: 28000 - 2093, rate: rate) / sound.amplitude(at: 2093, rate: rate)
            }
            #expect(levels[0] < 1e-4 && levels[1] > 0.01, "\(levels)")
            return levels[1]
        }
        #expect((0.5...2).contains(images[0] / images[1]), "\(images)")
    }

    @Test("Bite・狭いパルス・Ring は DC を残さない", arguments: [
        [.bite95: 1], [.osc1Wave: 1, .osc1PW: 0.06, .oscMix: 0], [.ringMod: 1],
    ] as [[LadyRedParameter: Float]])
    func noDC(values: [LadyRedParameter: Float]) throws {
        let sound = try take(values.merging([.aSustain: 1]) { $1 }, seconds: 2).left.suffix(48000)
        #expect(abs(sound.reduce(0, +) / Float(sound.count)) < Take.rms(sound) * 0.05)
    }
}

@Suite("Lady Red — Wavetable")
struct LadyRedWavetableTests {
    /// OSC 1 だけの Wavetable（フィルターは開けきる）
    private static let solo: [LadyRedParameter: Float] = [
        .osc1Wave: 4, .oscMix: 0, .cutoff: 18500, .filterEnvAmt: 0, .resonance: 0, .filterMode: 0, .aSustain: 1,
    ]

    @Test("C の構造体と番地は Rust 核と一致する")
    func contract() {
        #expect(MemoryLayout<LLRedParameterInfo>.size == 20)
        #expect(MemoryLayout<LLRedVoiceState>.size == 48)
        #expect(MemoryLayout<LLRedLive>.stride == 32)
        #expect(MemoryLayout<LLRedMeter>.stride == 48)
        #expect(LadyRedParameter.wtTable.rawValue == LLRedWtTable && LadyRedParameter.wtTable.rawValue == 39)
        #expect(LadyRedParameter.wtPos.rawValue == LLRedWtPos && LadyRedParameter.wtPos.rawValue == 40)
        #expect(LadyRedParameter.allCases.count == LLRedParameterCount)
        #expect(LadyRedParameter.osc1Wave.range == 0...4 && LadyRedParameter.osc2Wave.range == 0...5)
        #expect(LadyRedParameter.wtTable.range == 0...7 && LadyRedParameter.wtTable.isDiscrete)
        #expect(LadyRedParameter.wtPos.range == 0...1 && !LadyRedParameter.wtPos.isDiscrete)
        for id in LadyRedParameter.allCases where id.choices != nil {
            #expect(id.choices!.count == Int(id.range.upperBound - id.range.lowerBound) + 1, "\(id)")
        }
    }

    @Test("8 バンクはどれも鳴り、互いに違い、位置で音色が変わる")
    func banks() throws {
        let takes = try (0..<8).map { bank in
            try [Float(0.1), 0.9].map { try take(Self.solo.merging([.wtTable: Float(bank), .wtPos: $0]) { $1 }, seconds: 0.2) }
        }
        for (bank, ends) in takes.enumerated() {
            #expect(ends.allSatisfy { $0.isFinite && $0.rms > 0.01 }, "\(bank)")
            #expect(ends[0].difference(ends[1]) > 0.1, "バンク \(bank) は位置で変わる")
            for other in takes[..<bank] { #expect(ends[1].difference(other[1]) > 0.1) }
        }
    }

    @Test("押したまま位置を掃いても段差が出ない")
    func positionSweep() throws {
        let rig = try Rig.bare(Self.solo.merging([.wtTable: 0, .wtPos: 0]) { $1 })
        func step(_ x: [Float]) -> Float { zip(x.dropFirst(), x).map { abs($0 - $1) }.max()! }
        rig.midi(0x90, 36, 100)
        rig.render(0.1)
        var sweep: [Float] = []
        for i in 0...40 { rig.red.setValue(.wtPos, Float(i) / 40 * 0.5); sweep += rig.render(0.01).left }
        let settled = step(rig.render(0.2).left)
        #expect(step(sweep) < settled * 1.5, "\(step(sweep)) / \(settled)")
    }

    @Test("C7〜C8 でも折り返しが PolyBLEP のノコギリ波より少ない", arguments: [UInt8(96), 101, 108])
    func highNotes(note: UInt8) throws {
        // 折り返しが落ちる場所を、全体の大きさと比べる。歪み段が作る倍音も折り返すので、
        // フィルターで小さくして歪み段をまっすぐに保つ（低い方の折り返しはむしろ目立つ）
        func dirt(_ values: [LadyRedParameter: Float]) throws -> Double {
            let quiet: [LadyRedParameter: Float] = [.cutoff: 300, .keyTrack: 0]
            let sound = try take(Self.solo.merging(quiet) { $1 }.merging(values) { $1 }, note: note, seconds: 0.5)
            let f0 = 440 * exp2((Double(note) - 69) / 12)
            let folded = 48000.truncatingRemainder(dividingBy: f0)
            let probes = (0..<8).map { Double($0) * f0 + folded }.filter { $0 < 20000 }
            return probes.map { sound.amplitude(at: $0, rate: 48000) }.max()! / Double(Take.rms(sound.left.suffix(12000)))
        }
        let saw = try dirt([.osc1Wave: 0])
        for bank in 0..<8 {
            let wavetable = try dirt([.wtTable: Float(bank), .wtPos: 0.8])
            #expect(wavetable < saw / 5, "バンク \(bank): \(wavetable) / ノコギリ波 \(saw)")
        }
    }

    @Test("Wavetable も FM・Hard Sync・Ring に参加する", arguments: [
        [.osc1Wave: 4], [.osc2Wave: 5], [.osc1Wave: 4, .osc2Wave: 5],
    ] as [[LadyRedParameter: Float]])
    func intermodulation(waves: [LadyRedParameter: Float]) throws {
        let base = waves.merging([.wtTable: 1, .osc2Pitch: 7]) { $1 }
        let plain = try take(base)
        for change: [LadyRedParameter: Float] in [[.fmAmount: 0.6], [.hardSync: 1], [.ringMod: 1]] {
            let sound = try take(base.merging(change) { $1 })
            #expect(sound.isFinite && sound.rms > 0.003)
            #expect(plain.difference(sound) > 0.05, "\(change)")
        }
    }

    @Test("39 個だった頃の保存を読むと、元の値はそのまま、新しい 2 つは初期値になる")
    func legacyState() throws {
        let red = try Rig().red
        red.applyPreset(7)
        red.setValue(.cutoff, 777)
        var state = try #require(red.fullState)
        let slots = try #require(state["ladyRedSlots"] as? [[String: Any]])
        state["ladyRedSlots"] = slots.map { slot -> [String: Any] in
            var slot = slot
            var values = slot["parameters"] as? [String: Any] ?? [:]
            values["wtTable"] = nil; values["wtPos"] = nil
            #expect(values.count == 39)
            slot["parameters"] = values
            return slot
        }
        let restored = try Rig().red
        restored.fullState = state
        #expect(restored.value(.cutoff) == 777)
        for id in LadyRedParameter.allCases.prefix(39) { #expect(restored.value(id) == red.value(id), "\(id)") }
        #expect(restored.value(.wtTable) == 0 && restored.value(.wtPos) == LadyRedParameter.wtPos.initial)
        #expect(restored.parameterTree?.parameter(withAddress: 40)?.value == LadyRedParameter.wtPos.initial)
    }
}

@Suite("Lady Red — Slot と Morph")
struct LadyRedSlotMorphTests {
    @Test("Slot を重ねると音が変わり、1 鍵で Slot の数だけ鳴る")
    func layering() throws {
        let solo = try Rig.bare(), pair = try Rig.bare()
        pair.red.setSlotEnabled(1, true)
        solo.midi(0x90, 60, 100); pair.midi(0x90, 60, 100)
        #expect(solo.render().difference(pair.render()) > 0.1)
        #expect(solo.on.count == 1 && Set(pair.on.map(\.slot)) == [0, 1])
        // 鳴っている最中に切った Slot は離れ、最後の 1 枚は切れない
        pair.red.setSlotEnabled(1, false)
        pair.render(0.01)
        #expect(pair.on.map(\.slot) == [0])
        pair.red.setSlotEnabled(0, false)
        #expect(pair.red.isSlotEnabled(0))
    }

    @Test("A⇄B のフォーカス切替で値が混ざらず、observer に新しい Slot の値が届く")
    func focusProjection() async throws {
        let red = try Rig().red
        let cutoff = try #require(red.parameterTree?.parameter(withAddress: LadyRedParameter.cutoff.address))
        cutoff.value = 400
        red.setFocusedSlot(1)
        cutoff.value = 7000
        let before = (0..<LadyRed.slotCount).map { slot in LadyRedParameter.allCases.map { red.value($0, slot: slot) } }

        final class Seen: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Float] = []
            func add(_ v: Float) { lock.withLock { values.append(v) } }
            var last: Float? { lock.withLock { values.last } }
        }
        let seen = Seen()
        let token = cutoff.token(byAddingParameterObserver: { _, value in seen.add(value) })
        defer { cutoff.removeParameterObserver(token) }
        for (slot, expected): (Int, Float) in [(0, 400), (1, 7000), (0, 400)] {
            red.setFocusedSlot(slot)
            #expect(cutoff.value == expected)
            for _ in 0..<200 where seen.last != expected { try await Task.sleep(for: .milliseconds(5)) }
            #expect(seen.last == expected)
        }
        for i in 0..<200 { red.setFocusedSlot(i % LadyRed.slotCount) }
        try await Task.sleep(for: .milliseconds(100))
        let after = (0..<LadyRed.slotCount).map { slot in LadyRedParameter.allCases.map { red.value($0, slot: slot) } }
        #expect(before == after)
    }

    @Test("投影の間は、投影しているスレッドの書き戻しだけを捨てる")
    func projectionGuard() {
        let kernel = LLRedCreate()!
        defer { LLRedDestroy(kernel) }
        let resonance = UInt32(LadyRedParameter.resonance.rawValue)
        func writeFromOtherThread(_ value: Float) {
            let done = DispatchSemaphore(value: 0)
            let address = UInt(bitPattern: kernel)
            Thread { LLRedSetFocusedParameter(OpaquePointer(bitPattern: address)!, resonance, value); done.signal() }.start()
            done.wait()
        }
        LLRedSetFocusedParameter(kernel, resonance, 0.1)
        LLRedBeginProjection(kernel)
        LLRedSetFocusedParameter(kernel, resonance, 0.9)
        #expect(LLRedFocusedParameter(kernel, resonance) == 0.1)
        writeFromOtherThread(0.5)
        #expect(LLRedFocusedParameter(kernel, resonance) == 0.5)
        LLRedEndProjection(kernel)
        LLRedSetFocusedParameter(kernel, resonance, 0.7)
        #expect(LLRedFocusedParameter(kernel, resonance) == 0.7)
    }

    @MainActor @Test("Slot を替えたら、掴んでいた絶対値ノブは仕切り直す")
    func pickupRestarts() async throws {
        let rack = InstrumentRack()
        let slot = rack.slots[0]
        try await rack.load(try #require(rack.catalog.first { $0.name == LadyRed.displayName }), into: slot)
        let red = try #require(slot.audioUnit?.auAudioUnit as? LadyRed)
        slot.knobMappings = [FaceKnobMapping(knob: 0, address: 1, name: "Resonance")]
        red.setValue(.resonance, 0.1)
        red.setFocusedSlot(1)
        red.setValue(.resonance, 0.9)
        red.setFocusedSlot(0)
        let knobs = FaceKnobController()
        knobs.focus(slot)
        var projected = 0
        rack.onInstrumentProjected = { knobs.restartPickup(for: $0); projected += 1 }
        knobs.handle(knob: 0, value127: 13)
        #expect(knobs.pickupState(cc: 0).engaged)
        red.setFocusedSlot(1)
        #expect(projected == 1, "切替と同時に知らせる（次の CC より先）")
        knobs.handle(knob: 0, value127: 14)
        #expect(abs(red.value(.resonance) - 0.9) < 1e-5, "ノブの物理位置へ飛ばない")
    }

    @Test("Wheel は CC1 でも Keystage の CC116 でも効く", arguments: [UInt8(1), 116])
    func wheel(cc: UInt8) throws {
        let rig = try Rig.bare([.cutoff: 300, .filterEnvAmt: 0, .keyTrack: 0])
        rig.red.setMorph(.wheel, .cutoff, 0.5)
        rig.midi(0x90, 48, 100)
        let closed = rig.render()
        #expect(abs(rig.on[0].cutoff - 300) < 1)
        rig.midi(0xB0, cc, 127)
        rig.render(0.2)
        #expect(rig.red.live.wheel == 1)
        // 対数空間で +0.5
        let expected = LadyRedParameter.cutoff.physical(LadyRedParameter.cutoff.normalized(300) + 0.5)
        #expect(abs(rig.on[0].cutoff / Double(expected) - 1) < 0.01)
        #expect(rig.render().brightness > closed.brightness * 1.5)
        rig.red.setWheel(0)  // 画面のスライダーも同じ値を動かす
        rig.render(0.2)
        #expect(abs(rig.on[0].cutoff - 300) < 1)
    }

    @Test("Poly AT は押した鍵だけ、Channel AT は全体、Velocity はノートごと")
    func perNoteMorph() throws {
        let rig = try Rig.bare([.cutoff: 300, .filterEnvAmt: 0, .keyTrack: 0])
        rig.red.setMorph(.aftertouch, .cutoff, 0.5)
        rig.chord()
        rig.render(0.05)
        rig.midi(0xA0, 64, 127)
        rig.render(0.2)
        #expect(rig.on.filter { $0.cutoff > 1000 }.map(\.note) == [64])
        #expect(rig.red.live.aftertouch > 0.99)
        rig.midi(0xA0, 64, 0); rig.midi(0xD0, 127)
        rig.render(0.2)
        #expect(rig.on.allSatisfy { $0.cutoff > 1000 })

        rig.midi(0xD0, 0); rig.midi(0xB0, 120, 0)
        rig.render(0.2)
        rig.red.clearMorph()
        rig.red.setMorph(.velocity, .cutoff, 0.5)
        rig.midi(0x90, 50, 127); rig.midi(0x90, 57, 1)
        rig.render(0.05)
        let cutoffs = Dictionary(uniqueKeysWithValues: rig.on.map { ($0.note, $0.cutoff) })
        #expect(cutoffs[50]! > cutoffs[57]! * 4)
    }

    @Test("段つきのパラメータには Morph が付かない")
    func discreteHasNoMorph() throws {
        let red = try Rig().red
        red.setMorph(.wheel, .osc1Wave, 1)
        #expect(red.morph(.wheel, .osc1Wave) == 0)
    }
}

@Suite("Lady Red — 保存と結線", .serialized)
struct LadyRedHostingTests {
    private func roundTrip(_ red: LadyRed) throws -> LadyRed {
        let data = try PropertyListSerialization.data(
            fromPropertyList: try #require(red.fullState), format: .binary, options: 0)
        let restored = try Rig().red
        restored.fullState = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        return restored
    }
    private func expectSame(_ a: LadyRed, _ b: LadyRed) {
        #expect(a.focusedSlot == b.focusedSlot)
        #expect(a.currentPreset?.number == b.currentPreset?.number)
        for slot in 0..<LadyRed.slotCount {
            #expect(a.isSlotEnabled(slot) == b.isSlotEnabled(slot))
            #expect(a.slotLabel(slot) == b.slotLabel(slot))
            for id in LadyRedParameter.allCases {
                #expect(a.value(id, slot: slot) == b.value(id, slot: slot), "\(slot) \(id)")
                for source in LadyRedMorphSource.allCases {
                    #expect(a.morph(source, id, slot: slot) == b.morph(source, id, slot: slot))
                }
            }
        }
    }

    @Test("4 Slot・Morph・フォーカス・プリセットが無損失で往復する")
    func stateRoundTrip() throws {
        let red = try Rig().red
        for preset in try #require(red.factoryPresets) {
            red.currentPreset = preset
            for slot in 0..<LadyRed.slotCount {
                red.setFocusedSlot(slot)
                red.setValue(.cutoff, 333 + Float(slot) * 1111.1)
                red.setMorph(.aftertouch, .slotPan, -0.3 - Float(slot) * 0.1)
            }
            red.setSlotEnabled(3, true)
            red.setSlotEnabled(0, false)
            red.setFocusedSlot(2)
            expectSame(red, try roundTrip(red))
        }
    }

    @Test("壊れた保存・知らない保存でも鳴る楽器に戻る")
    func damagedState() throws {
        let red = try Rig().red
        let original = try roundTrip(red)
        red.fullState = ["unrelated": 1]
        expectSame(red, original)
        var state = try #require(red.fullState)
        state["focusedSlot"] = 99
        state["selectedPreset"] = -4
        state["ladyRedSlots"] = [
            ["enabled": false, "parameters": ["cutoff": Float.nan, "bogus": 1, "fmAmount": "x", "bite95": 0.75], "morph": 3],
            "broken", ["enabled": true, "parameters": ["resonance": 0.5]],
        ]
        red.fullState = state
        #expect(red.value(.bite95) == 0.75, "壊れた値の隣は残る")
        #expect(red.isSlotEnabled(2) && red.value(.resonance, slot: 2) == 0.5, "壊れた Slot の隣は残る")
        red.fullState = ["ladyRedSlots": [["enabled": false]]]
        #expect(red.focusedSlot == 0 && red.isSlotEnabled(0))
        #expect(red.value(.cutoff) == LadyRedParameter.cutoff.initial)
    }

    @MainActor @Test("カタログ・in-process ロード・自動保存の知らせ")
    func hosting() async throws {
        let rack = InstrumentRack()
        let component = try #require(rack.catalog.first { $0.name == LadyRed.displayName })
        #expect(AudioUnitLoading.options(
            for: LadyRed.registeredDescription, environment: ["LADYLAND_AU_OUT_OF_PROCESS": "1"],
            outOfProcessRequired: true).isEmpty)
        try await rack.load(component, into: rack.slots[0])
        let red = try #require(rack.slots[0].audioUnit?.auAudioUnit as? LadyRed)
        #expect((red as AUAudioUnit) is any EngineRateFollowing)
        #expect(red.meteredName == "red")
        #expect(red.engineRate == red.outputBusses[0].format.sampleRate)
        var changes = 0
        rack.onInstrumentStateChanged = { changes += 1 }
        let edits: [(String, () -> Void)] = [
            ("画面", { red.setValue(.cutoff, 1234) }),
            ("Morph", { red.setMorph(.wheel, .resonance, 0.4) }),
            ("Slot on/off", { red.setSlotEnabled(3, true) }),
            ("フォーカス", { red.setFocusedSlot(1) }),
            ("プリセット", { red.applyPreset(2) }),
            ("ホスト", { red.parameterTree?.parameter(withAddress: 0)?.value = 555 }),
        ]
        for (name, edit) in edits {
            changes = 0
            edit()
            for _ in 0..<100 where changes == 0 { try await Task.sleep(for: .milliseconds(20)) }
            #expect(changes > 0, "\(name) の変更は保存される")
        }
    }
}

@Suite("Lady Red — 画面", .serialized)
@MainActor
struct LadyRedEditorTests {
    @Test("ノブのドラッグは端で止まり、Shift で 1/5 になる")
    func knobMath() {
        #expect(LadyRedKnobMath.dragged(from: 0.5, by: 80, fine: false, in: 0...1) == 1)
        #expect(LadyRedKnobMath.dragged(from: 0.5, by: 999, fine: false, in: 0...1) == 1)
        #expect(LadyRedKnobMath.dragged(from: 0, by: -999, fine: false, in: -1...1) == -1)
        #expect(abs(LadyRedKnobMath.dragged(from: 0.5, by: 80, fine: true, in: 0...1) - 0.6) < 1e-9)
    }

    @Test("画面の 1 コマはフォーカス中の Slot を写し、Morph が動いたときだけドットが出る")
    func snapshot() throws {
        let rig = try Rig.bare([.cutoff: 300, .osc2Pitch: 7])
        rig.red.setMorph(.wheel, .cutoff, 0.5)
        var snap = LadyRedSnapshot(rig.red)
        #expect(snap.display(.osc2Pitch) == "+7 st")
        #expect(snap.moving(.cutoff) == nil)
        rig.red.setWheel(1)
        rig.red.setValue(.ratioMode, 1)
        rig.red.setValue(.osc2Pitch, 0)
        snap = LadyRedSnapshot(rig.red)
        #expect(snap.display(.osc2Pitch) == "3.5×")
        #expect(abs(try #require(snap.moving(.cutoff)) - snap.base(.cutoff) - 0.5) < 1e-6)
        rig.red.setFocusedSlot(1)
        #expect(LadyRedSnapshot(rig.red).moving(.cutoff) == nil)
    }

    @Test("文字を隠した画面では、直近 1.2 秒に動いたノブだけが浮かぶ")
    func touchGlow() throws {
        let red = try Rig.bare().red
        var glow = LadyRedTouchGlow(), last = LadyRedSnapshot(red)
        func tick(_ now: Double, _ change: () -> Void = {}) {
            change()
            let next = LadyRedSnapshot(red)
            glow.observe(from: last, to: next, at: now)
            last = next
        }
        func lit() -> [LadyRedParameter] { LadyRedParameter.allCases.filter(glow.isLit) }
        tick(0)
        #expect(lit().isEmpty)
        tick(1) { red.setValue(.cutoff, 500) }
        #expect(lit() == [.cutoff])
        tick(1.5) { red.setValue(.wtPos, 0.2) }
        #expect(lit() == [.cutoff, .wtPos])
        tick(2.19)
        #expect(lit() == [.cutoff, .wtPos])
        tick(2.21)
        #expect(lit() == [.wtPos], "最後に動いてから 1.2 秒で消える")
        tick(2.6) { red.setValue(.wtPos, 0.3) }
        tick(3.7)
        #expect(lit() == [.wtPos], "動き続ける間は点いたまま")
        tick(3.9)
        #expect(lit().isEmpty)
        tick(4) { red.setMorph(.wheel, .cutoff, 0.3) }
        #expect(lit() == [.cutoff], "Morph の幅だけを動かしても浮かぶ")
        tick(5.21)
        #expect(lit().isEmpty)
        // 段つきの選択・Slot 切替・音色の入れ替えでは点かない
        tick(6) { red.setValue(.osc1Wave, 2) }
        #expect(lit().isEmpty)
        tick(6.1) { red.setFocusedSlot(1) }
        tick(6.2) { red.applyPreset(3) }
        #expect(lit().isEmpty)
    }

    @Test("波形とフィルターのアイコンは選択肢と同じ数・別々の形・枠の中")
    func glyphs() {
        let frame = CGRect(x: 0, y: 0, width: 16, height: 10)
        for id: LadyRedParameter in [.osc1Wave, .osc2Wave, .lfoWave, .filterMode] {
            let glyphs = LadyRedGlyph.glyphs(for: id)
            #expect(glyphs.count == id.choices?.count)
            #expect(Set(glyphs.map { $0.path(in: frame).description }).count == glyphs.count)
        }
        for glyph in LadyRedGlyph.allCases {
            #expect(frame.insetBy(dx: -0.01, dy: -0.01).contains(glyph.path(in: frame).boundingRect), "\(glyph)")
        }
        #expect(LadyRedGlyph.lowpass12.badge == "12" && LadyRedGlyph.lowpass24.badge == "24")
    }

    /// 1 枚描いて画素を取る
    private func draw(_ red: LadyRed, labels: Bool, size: NSSize = LadyRed.editorSize) async throws -> (NSBitmapImageRep, NSWindow) {
        let suite = "ladyred-test-\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        store.set(labels, forKey: LadyRedView.showLabelsStorageKey)
        let host = NSHostingController(rootView: ThemedRoot {
            LadyRedView(synth: red).environment(\.appLanguage, .en).defaultAppStorage(store)
        })
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = host
        window.setContentSize(size)
        host.view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(80))
        let bitmap = try #require(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
        host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
        return (bitmap, window)
    }

    @Test("文字を隠しても、残るものは 1 画素も動かない")
    func quietKeepsLayout() async throws {
        let red = try Rig().red
        let (loud, first) = try await draw(red, labels: true)
        let (quiet, second) = try await draw(red, labels: false)
        defer { for w in [first, second] { w.contentViewController = nil; w.close() } }
        try #require(loud.pixelsWide == quiet.pixelsWide && loud.pixelsHigh == quiet.pixelsHigh)
        let scale = Double(loud.pixelsWide) / LadyRed.editorSize.width
        var pixel = [Int](repeating: 0, count: 5), other = pixel
        var backgrounds: [[Int]: Int] = [:], changed = 0
        for y in 0..<loud.pixelsHigh {
            for x in 0..<loud.pixelsWide {
                // トグル自身は押し込みの見た目が変わる
                if Double(y) < 50 * scale, Double(x) > 740 * scale { continue }
                loud.getPixel(&pixel, atX: x, y: y)
                quiet.getPixel(&other, atX: x, y: y)
                if pixel != other { changed += 1; backgrounds[other, default: 0] += 1 }
            }
        }
        #expect(changed > 2000, "文字は実際に消えている")
        // 消えた場所に現れてよいのは地の色だけ。ノブや線が動いていれば、その色がここに混ざる
        let flat = backgrounds.values.sorted(by: >).prefix(3).reduce(0, +)
        #expect(flat == changed, "地の色以外が \(changed - flat) 画素")
    }

    @Test("プリセットと表のメニューは、拡大した別窓でもクリックを受けて音色を替える")
    func menusHit() async throws {
        let red = try Rig().red
        red.applyPreset(7)
        let (_, window) = try await draw(red, labels: true, size: NSSize(width: 1290, height: 780))
        defer { window.contentViewController = nil; window.close() }
        let root = try #require(window.contentView)
        func anchors(_ view: NSView) -> [PopUpMenuAnchorView] {
            ((view as? PopUpMenuAnchorView).map { [$0] } ?? []) + view.subviews.flatMap(anchors)
        }
        let found = anchors(root)
        #expect(found.count == 2)
        for anchor in found {
            let center = anchor.convert(NSPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), to: root.superview)
            #expect(root.hitTest(center) === anchor)
        }
        func menu(_ count: Int, _ title: String) throws -> NSMenu {
            try #require(found.lazy.compactMap { $0.builtMenu() }.first { $0.item(withTitle: title) != nil && $0.items.count == count })
        }
        func pick(_ menu: NSMenu, _ title: String) throws {
            let item = try #require(menu.item(withTitle: title))
            _ = (item.target as? NSObject)?.perform(item.action, with: item)
        }
        try pick(try menu(8, "Vocal"), "Vocal")
        #expect(red.value(.wtTable) == 7)
        let presets = try menu(LadyRedPreset.factory.count, "Formant Choir Stack")
        #expect(presets.item(withTitle: "Glass Wave Horizon")?.state == .on)
        try pick(presets, "Formant Choir Stack")
        #expect(red.currentPreset?.number == 6)
    }

    @Test("別ウィンドウでも FocusPane でも収まる")
    func editorFits() async throws {
        let red = try Rig().red
        let editor = try #require(await withCheckedContinuation { done in
            red.requestViewController { done.resume(returning: $0) }
        })
        #expect(editor.preferredContentSize == LadyRed.editorSize)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: LadyRed.editorSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentViewController = nil; window.close() }
        let container = FocusPaneContainerView(frame: NSRect(x: 0, y: 0, width: 860, height: 520))
        window.contentView = container
        editor.view.setFrameSize(editor.preferredContentSize)
        container.host(editor.view, audioUnit: red)
        for size in [NSSize(width: 440, height: 620), NSSize(width: 1200, height: 560), NSSize(width: 860, height: 520)] {
            container.setFrameSize(size)
            container.needsLayout = true
            container.layoutSubtreeIfNeeded()
            let fitted = editor.view.convert(editor.view.bounds, to: container)
            #expect(fitted.width > 0 && container.bounds.insetBy(dx: -1, dy: -1).contains(fitted))
        }
        container.host(nil)

        // 見た目の証拠（任意）。アプリは起動しない
        guard let path = ProcessInfo.processInfo.environment["LADYLAND_SYNTH_PREVIEWS"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        red.setWheel(0.6)
        for (name, language, armed): (String, AppLanguage, LadyRedMorphSource?) in [
            ("en", .en, nil), ("ja-wheel", .ja, .wheel), ("de-at", .de, .aftertouch), ("en-quiet", .en, nil),
        ] {
            let store = try #require(UserDefaults(suiteName: "ladyred-preview"))
            store.set(!name.hasSuffix("quiet"), forKey: LadyRedView.showLabelsStorageKey)
            let host = NSHostingController(rootView: ThemedRoot {
                LadyRedView(synth: red, armed: armed).environment(\.appLanguage, language).defaultAppStorage(store)
            })
            host.sizingOptions = []
            window.contentViewController = host
            window.setContentSize(LadyRed.editorSize)
            host.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(80))
            let bitmap = try #require(host.view.bitmapImageRepForCachingDisplay(in: host.view.bounds))
            host.view.cacheDisplay(in: host.view.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("red-\(name).png"))
        }
    }
}
