//! Finger Sampler 50（'ldms'）— C++ 核・SP-303 FLOW ステートマシン・AU の結線・永続化。
//!
//! 核は render を手で回して数値で確かめる（エンジンは起こさない）。
//! FLOW は純粋な `SP303Flow` で遷移を、AU では MIDI → 制御リング → 効果の一巡を見る。

import AppKit
import AVFoundation
import BuiltinDSP
import Foundation
import LnxClient
import SwiftUI
import Testing

@testable import Ladyland

// MARK: - 共通の道具

private let rate = 44100.0

/// 核を 1 ブロック回して L/R を返す
private func render(_ kernel: OpaquePointer, frames: Int) -> (left: [Float], right: [Float]) {
    var left = [Float](repeating: 0, count: frames)
    var right = [Float](repeating: 0, count: frames)
    left.withUnsafeMutableBufferPointer { l in
        right.withUnsafeMutableBufferPointer { r in
            let list = AudioBufferList.allocate(maximumBuffers: 2)
            defer { free(list.unsafeMutablePointer) }
            list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: l.baseAddress)
            list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: r.baseAddress)
            _ = LLMSRender(kernel, UInt32(frames), list.unsafeMutablePointer, 0, nil, 0)
        }
    }
    return (left, right)
}

private func send(_ kernel: OpaquePointer, _ bytes: [UInt8], gated: Bool = true) {
    var bytes = bytes
    if gated {
        LLMSMIDI(kernel, AUEventSampleTimeImmediate, UInt32(bytes.count), &bytes)
    } else {
        LLMSMIDIDirect(kernel, AUEventSampleTimeImmediate, UInt32(bytes.count), &bytes)
    }
}

/// 立ち上がり・端のフェードを消した「素の」ゾーン（値をそのまま読めるように）
private func plainZone(note: Int, sourceID: Int32 = 0, start: Int64 = 0, end: Int64 = 0,
                       mode: MultiTriggerMode = .oneShot, choke: Int32 = 0,
                       at: PolyATTarget = .off) -> LLMSZone {
    var zone = MultiZone.pad(.k, note: UInt8(note), sourceKey: nil)
    zone.attack = 1e-9
    zone.fadeMs = 0
    zone.release = 0.01
    zone.triggerMode = mode
    zone.atTarget = at
    var core = zone.coreZone(sourceID: sourceID, rate: rate)
    core.sliceStartFrame = start
    core.sliceEndFrame = end
    core.chokeGroup = choke
    return core
}

private func setZones(_ kernel: OpaquePointer, _ zones: [LLMSZone]) {
    var zones = zones
    LLMSSetZones(kernel, &zones, Int32(zones.count))
}

/// 値 = 添字 × scale の直線（Hermite は直線上で厳密に一致する）
private func ramp(_ frames: Int, scale: Float = 1e-5) -> MultiSourceBuffer {
    MultiSourceBuffer(left: (0..<frames).map { Float($0) * scale }, right: nil, rate: rate)
}

private func constant(_ frames: Int, _ value: Float) -> MultiSourceBuffer {
    MultiSourceBuffer(left: [Float](repeating: value, count: frames), right: nil, rate: rate)
}

private final class Kernel {
    let pointer: OpaquePointer
    var keep: [MultiSourceBuffer] = []
    init() {
        pointer = LLMSCreate()!
        LLMSSetRate(pointer, rate)
    }
    func source(_ slot: Int32, _ buffer: MultiSourceBuffer) {
        keep.append(buffer)
        LLMSSetSource(pointer, slot, buffer.descriptor)
    }
    deinit { LLMSDestroy(pointer) }
}

private func makeSampler(samples: URL? = nil) throws -> LadyMultiSampler {
    let sampler = try LadyMultiSampler(componentDescription: LadyMultiSampler.registeredDescription)
    sampler.samplesDirectory = samples ?? FileManager.default.temporaryDirectory
        .appendingPathComponent("ldms-\(UUID().uuidString)", isDirectory: true)
    sampler.fgdpOutput = { _ in false }
    return sampler
}

/// 長尺セッションの代わり（1 秒、値は位置の直線）を temp に書く
private func makeSessionFile(seconds: Double = 1, stereo: Bool = false) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ldms-session-\(UUID().uuidString).wav")
    let channels: AVAudioChannelCount = stereo ? 2 : 1
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
    let frames = Int(seconds * rate)
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
    buffer.frameLength = AVAudioFrameCount(frames)
    for channel in 0..<Int(channels) {
        for frame in 0..<frames { buffer.floatChannelData![channel][frame] = 0.2 + Float(frame) / Float(frames) * 0.6 }
    }
    try file.write(from: buffer)
    return url
}

private func midi(_ sampler: LadyMultiSampler, _ bytes: [UInt8]) {
    var bytes = bytes
    sampler.scheduleMIDIEventBlock!(AUEventSampleTimeImmediate, 0, bytes.count, &bytes)
}

private func note(_ pad: FgdpPadID) -> UInt8 { FgdpPadMap.p07.note(for: pad) }
private func peak(_ values: [Float]) -> Float { values.reduce(0) { max($0, abs($1)) } }

// MARK: - C++ 核

@Suite("Finger Sampler 50 — C++ 核")
struct LLMultiSamplerCoreTests {
    @Test("Note On で素材がそのまま鳴る（ピッチ 0 / 整数位置 = 元のサンプル）")
    func rendersSourceSamples() {
        let k = Kernel()
        k.source(0, ramp(4096))
        setZones(k.pointer, [plainZone(note: 36)])
        send(k.pointer, [0x99, 36, 127])
        let out = render(k.pointer, frames: 64)
        for i in 1..<64 { #expect(abs(out.left[i] - Float(i) * 1e-5) < 1e-6) }
        #expect(out.left == out.right)
        #expect(LLMSActiveVoices(k.pointer) == 1)
    }

    @Test("1 本の長尺ソースを複数ゾーンが別区間で共有する（ゼロコピー）")
    func zonesShareOneSource() {
        let k = Kernel()
        let source = ramp(48000)
        k.source(3, source)
        setZones(k.pointer, [plainZone(note: 36, sourceID: 3, start: 1000, end: 2000),
                             plainZone(note: 38, sourceID: 3, start: 30000, end: 31000)])
        send(k.pointer, [0x99, 36, 127])
        let kick = render(k.pointer, frames: 8)
        #expect(abs(kick.left[1] - 1001 * 1e-5) < 1e-6)
        LLMSSilence(k.pointer); _ = render(k.pointer, frames: 512)
        send(k.pointer, [0x99, 38, 127])
        let snare = render(k.pointer, frames: 8)
        #expect(abs(snare.left[1] - 30001 * 1e-5) < 1e-6)
        // 区間の終わりで止まる（1000 フレーム）
        _ = render(k.pointer, frames: 1200)
        #expect(LLMSActiveVoices(k.pointer) == 0)
    }

    @Test("+12 半音は 4 点 Hermite で 2 倍速に読む（pitchRatio と stretchRatio は別）")
    func hermitePitchRatio() {
        let k = Kernel()
        k.source(0, ramp(8192))
        var zone = plainZone(note: 36)
        zone.pitchSemitones = 12
        zone.stretchRatio = 1
        setZones(k.pointer, [zone])
        send(k.pointer, [0x99, 36, 127])
        let out = render(k.pointer, frames: 32)
        for i in 2..<32 { #expect(abs(out.left[i] - Float(i * 2) * 1e-5) < 1e-5) }

        // 半端な比（+7 半音）でも直線上では Hermite は誤差なく補間する
        LLMSSilence(k.pointer); _ = render(k.pointer, frames: 512)
        zone.pitchSemitones = 7
        setZones(k.pointer, [zone])
        send(k.pointer, [0x99, 36, 127])
        let fifth = render(k.pointer, frames: 32)
        let ratio = pow(2, 7.0 / 12)
        for i in 4..<32 { #expect(abs(Double(fifth.left[i]) - Double(i) * ratio * 1e-5) < 1e-5) }
    }

    @Test("Choke Group: Closed HH が Open HH を約 3ms でクリックなく消す")
    func chokeGroupFadesOpenHat() {
        let k = Kernel()
        k.source(0, constant(44100, 0.5))  // Open HH（鳴り続ける）
        k.source(1, constant(44100, 0))  // Closed HH（無音にして Open の減衰だけを見る）
        setZones(k.pointer, [plainZone(note: 46, sourceID: 0, choke: 1),
                             plainZone(note: 42, sourceID: 1, choke: 1)])
        send(k.pointer, [0x99, 46, 127])
        let before = render(k.pointer, frames: 256)
        #expect(abs(before.left[255] - 0.5) < 1e-4)
        send(k.pointer, [0x99, 42, 127])
        let after = render(k.pointer, frames: 256)
        // 3ms = 132 フレーム。途中は単調に下がり、段差（クリック）が無い
        #expect(after.left[0] > 0.48)
        for i in 1..<140 { #expect(after.left[i] <= after.left[i - 1] + 1e-6 && after.left[i - 1] - after.left[i] < 0.01) }
        #expect(abs(after.left[100]) > 0.05)
        #expect(peak(Array(after.left[140...])) == 0)
    }

    @Test("Note Off は 8n と 9n kk 00（FGDP-50）の両方で Gate を離す", arguments: [[0x89, 36, 0], [0x99, 36, 0]] as [[UInt8]])
    func noteOffNormalisation(off: [UInt8]) {
        let k = Kernel()
        k.source(0, constant(44100, 0.5))
        setZones(k.pointer, [plainZone(note: 36, mode: .gate)])
        send(k.pointer, [0x99, 36, 100])
        _ = render(k.pointer, frames: 512)
        #expect(LLMSActiveVoices(k.pointer) == 1)
        send(k.pointer, off)
        _ = render(k.pointer, frames: Int(rate * 0.2))  // Release 10ms → 十分に消える
        #expect(LLMSActiveVoices(k.pointer) == 0)
        // 制御リングにも Note Off（kind 0）として届く
        var event = LLMSControlEvent()
        var kinds: [UInt8] = []
        while LLMSPopControl(k.pointer, &event) != 0 { kinds.append(event.kind) }
        #expect(kinds == [1, 0])
    }

    @Test("OneShot は Note Off を無視して最後まで鳴る")
    func oneShotIgnoresNoteOff() {
        let k = Kernel()
        k.source(0, constant(44100, 0.5))
        setZones(k.pointer, [plainZone(note: 36, start: 0, end: 4000)])
        send(k.pointer, [0x99, 36, 100])
        send(k.pointer, [0x99, 36, 0])
        let out = render(k.pointer, frames: 3000)
        #expect(out.left[2999] > 0.3)
    }

    @Test("Loop は押している間 loopStart..loopEnd を回る")
    func loopModeLoops() {
        let k = Kernel()
        k.source(0, constant(2000, 0.5))
        var zone = plainZone(note: 36, start: 0, end: 2000, mode: .loop)
        zone.loopStartFrame = 500; zone.loopEndFrame = 1500
        setZones(k.pointer, [zone])
        send(k.pointer, [0x99, 36, 127])
        let out = render(k.pointer, frames: 8000)  // 素材 4 本ぶん
        #expect(out.left[7999] > 0.4)
    }

    @Test("Poly AT（An）の Cymbal Damp は押し込みで急速に減衰する")
    func polyAftertouchDampsCymbal() {
        let k = Kernel()
        k.source(0, constant(Int(rate), 0.5))
        setZones(k.pointer, [plainZone(note: 49, at: .cymbalDamp), plainZone(note: 57)])
        send(k.pointer, [0x99, 49, 127])
        send(k.pointer, [0x99, 57, 127])
        _ = render(k.pointer, frames: 256)
        send(k.pointer, [0xA9, 49, 127])  // 49 だけを掴む
        _ = render(k.pointer, frames: Int(rate * 0.1))
        _ = render(k.pointer, frames: 64)  // レベルはブロック内の最大値 — 押し込み後のブロックで読む
        #expect(LLMSNoteLevel(k.pointer, 49) < 0.01)
        #expect(LLMSNoteLevel(k.pointer, 57) > 0.4)  // AT を受けていない別ノートは鳴り続ける
    }

    @Test("FLOW ゲート: A 列は制御へ、割当待機中は下部パッドの発音を止める")
    func gateRoutesNotes() {
        let k = Kernel()
        k.source(0, constant(44100, 0.5))
        setZones(k.pointer, [plainZone(note: 64), plainZone(note: 36)])
        LLMSSetNoteRole(k.pointer, 64, Int32(LLMSRoleFlowPad))
        LLMSSetNoteRole(k.pointer, 36, Int32(LLMSRolePad))
        LLMSSetGate(k.pointer, 1, 0, 0)
        send(k.pointer, [0x99, 64, 100])
        _ = render(k.pointer, frames: 64)
        #expect(LLMSActiveVoices(k.pointer) == 0)  // FLOW の A1 は鳴らない
        LLMSSetGate(k.pointer, 0, 0, 0)
        send(k.pointer, [0x99, 64, 100])
        _ = render(k.pointer, frames: 64)
        #expect(LLMSActiveVoices(k.pointer) == 1)  // PLAY では鳴る
        LLMSSilence(k.pointer); _ = render(k.pointer, frames: 512)
        LLMSSetGate(k.pointer, 1, 1, 0)
        send(k.pointer, [0x99, 36, 101])
        _ = render(k.pointer, frames: 64)
        #expect(LLMSActiveVoices(k.pointer) == 0)  // 割当待機中の下部パッド
        var event = LLMSControlEvent()
        var sounded: [UInt8] = []
        while LLMSPopControl(k.pointer, &event) != 0 { sounded.append(event.sounded) }
        #expect(sounded == [0, 1, 0])
    }

    @Test("64 ボイスを超えたらスチールする（上限を超えない）")
    func voiceStealing() {
        let k = Kernel()
        k.source(0, constant(44100, 0.1))
        var zone = plainZone(note: 0)
        zone.keyLow = 0; zone.keyHigh = 127
        setZones(k.pointer, [zone])
        for n in 0..<80 { send(k.pointer, [0x90, UInt8(n), 100]) }
        _ = render(k.pointer, frames: 512)
        #expect(LLMSActiveVoices(k.pointer) == Int32(LLMSMaxVoices))
    }

    @Test("スチール待ち（2.5ms のフェード中）に届いた 9n kk 00 も Loop を止める")
    func noteOffDuringStealFade() {
        let k = Kernel()
        k.source(0, constant(44100, 0.1))
        var zone = plainZone(note: 0, mode: .loop)
        zone.keyLow = 0; zone.keyHigh = 127
        setZones(k.pointer, [zone])
        for n in 0..<64 { send(k.pointer, [0x90, UInt8(n), 100]) }
        _ = render(k.pointer, frames: 512)
        #expect(LLMSActiveVoices(k.pointer) == Int32(LLMSMaxVoices))
        send(k.pointer, [0x99, 100, 100])  // スチールで予約される
        send(k.pointer, [0x99, 100, 0])  // フェードが終わる前に離す（FGDP の Note Off）
        _ = render(k.pointer, frames: Int(rate * 0.3))
        _ = render(k.pointer, frames: 64)
        #expect(LLMSNoteLevel(k.pointer, 100) == 0)
    }

    @Test("ベロシティレイヤー: 同じノートでも強さでゾーンが分かれる")
    func velocityLayers() {
        let k = Kernel()
        k.source(0, constant(44100, 0.2))
        k.source(1, constant(44100, 0.8))
        var soft = plainZone(note: 38, sourceID: 0); soft.velHigh = 63
        var hard = plainZone(note: 38, sourceID: 1); hard.velLow = 64
        setZones(k.pointer, [soft, hard])
        send(k.pointer, [0x99, 38, 127])
        let out = render(k.pointer, frames: 16)
        #expect(abs(out.left[8] - 0.8) < 1e-3)
        #expect(LLMSActiveVoices(k.pointer) == 1)
    }
}

// MARK: - SP-303 FLOW ステートマシン

@Suite("Finger Sampler 50 — SP-303 FLOW")
struct SP303FlowTests {
    @Test("A1 で試聴 → A2 で Start / End → 下部パッドで即スライス割当")
    func liveChop() {
        var flow = SP303Flow()
        #expect(flow.handle(.noteOn(note(.a1), velocity: 100)) == [.audition(play: true)])
        let at = { (frame: Int) in SP303Flow.Context(auditionPosition: frame) }
        #expect(flow.handle(.noteOn(note(.a2), velocity: 100), context: at(1000)) == [.marked(start: 1000, end: nil)])
        #expect(!flow.gate.armPads)
        #expect(flow.handle(.noteOn(note(.a2), velocity: 100), context: at(9000)) == [.marked(start: 1000, end: 9000)])
        #expect(flow.waitingPadForChop && flow.gate.armPads)
        let effects = flow.handle(.noteOn(note(.s1), velocity: 90))
        #expect(effects == [.assignSlice(.s1, start: 1000, end: 9000), .retrigger(.s1, velocity: 90), .focus(.s1)])
        #expect(!flow.waitingPadForChop && !flow.gate.armPads)
        #expect(flow.focusedPad == .s1)
        #expect(flow.handle(.noteOn(note(.a1), velocity: 100)) == [.audition(play: false)])
    }

    @Test("停止中の A2 は波形の選択範囲をそのまま割当待機にする")
    func markFromSelection() {
        var flow = SP303Flow()
        #expect(flow.handle(.noteOn(note(.a2), velocity: 1)).isEmpty)  // 選択なし = 何もしない
        let effects = flow.handle(.noteOn(note(.a2), velocity: 1),
                                  context: SP303Flow.Context(selection: (start: 200, end: 800)))
        #expect(effects == [.marked(start: 200, end: 800)])
        #expect(flow.handle(.noteOn(note(.k), velocity: 127)).first == .assignSlice(.k, start: 200, end: 800))
    }

    @Test("A2 の頭出し補正（snap）が Start / End に効く")
    func markUsesSnap() {
        var flow = SP303Flow()
        _ = flow.handle(.noteOn(note(.a1), velocity: 1))
        let snapped = SP303Flow.Context(auditionPosition: 1005, snap: { $0 - 5 })
        #expect(flow.handle(.noteOn(note(.a2), velocity: 1), context: snapped) == [.marked(start: 1000, end: nil)])
    }

    @Test("A3: 録音開始 → 書き出し → 下部パッドへ割当")
    func resampleFlow() {
        var flow = SP303Flow()
        #expect(flow.handle(.noteOn(note(.a3), velocity: 1)) == [.startResample])
        #expect(flow.resampling)
        #expect(flow.handle(.noteOn(note(.k), velocity: 100)) == [.focus(.k)])  // 録音中の演奏は普通に鳴らす
        #expect(flow.handle(.noteOn(note(.a3), velocity: 1)) == [.finishResample])
        flow.resampleReady()
        #expect(flow.gate.armPads)
        #expect(flow.handle(.noteOn(note(.t1), velocity: 64))
                == [.assignResample(.t1), .retrigger(.t1, velocity: 64), .focus(.t1)])
        #expect(!flow.waitingPadForResample)
    }

    @Test("A5 ERASE は押している間だけ（Note Off で離す）")
    func eraseHold() {
        var flow = SP303Flow()
        #expect(flow.handle(.noteOn(note(.a5), velocity: 100)) == [.transport(.eraseHeld(true))])
        #expect(flow.isEraseHeld)
        #expect(flow.handle(.noteOff(note(.a5))) == [.transport(.eraseHeld(false))])
        #expect(!flow.isEraseHeld)
    }

    @Test("A4 / A6 / A7 は Slice B 向けのトランスポートを出す")
    func transportHooks() {
        var flow = SP303Flow()
        #expect(flow.handle(.noteOn(note(.a4), velocity: 1)) == [.transport(.orbitRecord(true))])
        #expect(flow.handle(.noteOn(note(.a4), velocity: 1)) == [.transport(.orbitRecord(false))])
        #expect(flow.handle(.noteOn(note(.a6), velocity: 1)) == [.transport(.quantize(.sixteenth))])
        #expect(flow.handle(.noteOn(note(.a6), velocity: 1)) == [.transport(.quantize(.sixteenthSwing))])
        #expect(flow.handle(.noteOn(note(.a6), velocity: 1)) == [.transport(.quantize(.off))])
        #expect(flow.handle(.noteOn(note(.a7), velocity: 1)) == [.transport(.cycle(.bars2))])
        for _ in 0..<5 { _ = flow.handle(.noteOn(note(.a7), velocity: 1)) }
        #expect(flow.cycle == .bar1)  // 6 種で一巡
        #expect(FlowCycle.beats3.beats == 3)
    }

    @Test("A8 で PLAY、A8 の Poly AT >= 100 を約 1 秒保つと FLOW に戻る")
    func playAndReturn() {
        var flow = SP303Flow()
        #expect(flow.handle(.noteOn(note(.a8), velocity: 1)) == [.modeChanged(.play)])
        #expect(!flow.gate.flowMode)
        // PLAY では A 列も発音パッド（フォーカスだけ動く）
        #expect(flow.handle(.noteOn(note(.a1), velocity: 100)) == [.focus(.a1)])
        #expect(flow.handle(.pressure(note(.a8), value: 120, at: 10.0)).isEmpty)
        #expect(flow.handle(.tick(10.5)).isEmpty)
        #expect(flow.handle(.tick(11.0)) == [.modeChanged(.flow)])
        #expect(flow.mode == .flow)
    }

    @Test("A8 の強押しが途中で弱まる / 離れると戻らない")
    func pressureHoldCancels() {
        var flow = SP303Flow()
        _ = flow.setMode(.play)
        _ = flow.handle(.pressure(note(.a8), value: 110, at: 0))
        _ = flow.handle(.pressure(note(.a8), value: 60, at: 0.6))
        #expect(flow.handle(.tick(1.2)).isEmpty)
        _ = flow.handle(.pressure(note(.a8), value: 110, at: 2))
        _ = flow.handle(.noteOff(note(.a8)))
        #expect(flow.handle(.tick(3.5)).isEmpty)
        // 別のパッドの AT は無関係
        _ = flow.handle(.pressure(note(.k), value: 127, at: 4))
        #expect(flow.handle(.tick(6)).isEmpty)
        #expect(flow.mode == .play)
    }

    @Test("Pad Learn: 上から順に叩いたノートを覚える")
    func padLearn() {
        var flow = SP303Flow()
        flow.startLearn()
        #expect(flow.gate.learn)
        #expect(flow.handle(.noteOn(90, velocity: 1)) == [.learned(.a1, note: 90)])
        #expect(flow.learningPad == .a2)
        for (offset, _) in FgdpPadID.allCases.dropFirst().dropLast().enumerated() {
            _ = flow.handle(.noteOn(UInt8(91 + offset), velocity: 1))
        }
        #expect(flow.handle(.noteOn(20, velocity: 1)) == [.learned(.m2, note: 20), .learnFinished])
        #expect(flow.learningPad == nil && !flow.gate.learn)
        #expect(flow.padMap.note(for: .a1) == 90)
        #expect(flow.padMap.pad(forNote: 20) == .m2)
    }

    @Test("Pad Learn を途中でやめても、同じノートのパッドが 2 つにならない")
    func learnSwapsDisplacedNote() {
        var flow = SP303Flow()
        flow.startLearn()
        _ = flow.handle(.noteOn(37, velocity: 1))  // A1 に K の 37 (P07)
        flow.cancelLearn()
        #expect(flow.padMap.note(for: .a1) == 37)
        #expect(flow.padMap.note(for: .k) == FgdpPadID.a1.defaultNote)  // 入れ替わる
        let notes = FgdpPadID.allCases.map { flow.padMap.note(for: $0) }
        #expect(Set(notes).count == 26)
    }

    @Test("Pad Learn: 80ms 未満の同時バースト（LinkGroup）と既割当ノートの再打鍵を無視する")
    func padLearnDebounceAndDuplicateSuppression() {
        var flow = SP303Flow()
        flow.startLearn()
        #expect(flow.handle(.noteOn(54, velocity: 100), context: .init(now: 1.0)) == [.learned(.a1, note: 54)])
        #expect(flow.learningPad == .a2)
        // 2ms 後の LinkGroup ゴースト
        #expect(flow.handle(.noteOn(50, velocity: 100), context: .init(now: 1.002)).isEmpty)
        // 79ms 後もデバウンス窓内
        #expect(flow.handle(.noteOn(55, velocity: 100), context: .init(now: 1.079)).isEmpty)
        #expect(flow.learningPad == .a2)
        // 80ms 以上経過していても、同じセッションで既に割り当て済みのノートは無視
        #expect(flow.handle(.noteOn(54, velocity: 100), context: .init(now: 1.10)).isEmpty)
        #expect(flow.learningPad == .a2)
        // 80ms 以上経過 + 未割当ノートなら次へ進む
        #expect(flow.handle(.noteOn(55, velocity: 100), context: .init(now: 1.10)) == [.learned(.a2, note: 55)])
        #expect(flow.learningPad == .a3)
    }

    @Test("26 パッド: 上部 8 + 下部 18、P07 Normal Rx 実測連番 36...61 と P01 Normal Tx 22 音")
    func padTable() {
        #expect(FgdpPadID.allCases.count == 26)
        #expect(FgdpPadID.topRow.count == 8)
        #expect(FgdpPadID.lowerPads.count == 18)
        let p07Notes = FgdpPadID.allCases.map(\.defaultNote)
        #expect(Set(p07Notes) == Set(36...61))
        #expect(FgdpPadID.m1.defaultNote == 36 && FgdpPadID.k.defaultNote == 37 && FgdpPadID.m2.defaultNote == 38)
        #expect(FgdpPadID.t1.defaultNote == 39 && FgdpPadID.s2.defaultNote == 42 && FgdpPadID.t6.defaultNote == 45)
        #expect(FgdpPadID.r1.defaultNote == 46 && FgdpPadID.s1.defaultNote == 47 && FgdpPadID.r2.defaultNote == 48)
        #expect(FgdpPadID.c1.defaultNote == 49 && FgdpPadID.h1.defaultNote == 50 && FgdpPadID.c2.defaultNote == 53)
        #expect(FgdpPadID.a1.defaultNote == 54 && FgdpPadID.a8.defaultNote == 61)
        // P01 Normal Tx（22 音、左右対称 4 組共有）
        let p01 = FgdpPadMap.p01NormalTx
        #expect(Set(FgdpPadID.allCases.map { p01.note(for: $0) }).count == 22)
        #expect(p01.note(for: .h1) == 42 && p01.note(for: .h3) == 42)
        #expect(p01.note(for: .t1) == 43 && p01.note(for: .t6) == 43)
        #expect(p01.note(for: .t2) == 47 && p01.note(for: .t5) == 47)
        #expect(p01.note(for: .t3) == 48 && p01.note(for: .t4) == 48)
        #expect(p01.note(for: .k) == 36 && p01.note(for: .s1) == 38 && p01.note(for: .m2) == 55)
        #expect(p01.note(for: .a1) == 60 && p01.note(for: .a8) == 67)
    }
}

// MARK: - AU（MIDI → 制御スレッド → 効果）

@Suite("Finger Sampler 50 — AU の結線", .serialized)
struct LadyMultiSamplerAUTests {
    @Test("登録の識別子（'ldms' / 'CHRN' / MusicDevice）とカタログ")
    func registration() {
        #expect(LadyMultiSampler.componentSubType == 0x6C646D73)
        #expect(LadyMultiSampler.componentManufacturer == 0x4348524E)
        #expect(LadyMultiSampler.registeredDescription.componentType == kAudioUnitType_MusicDevice)
        #expect(LadyMultiSampler.catalogEntry.name == "Finger Sampler 50")
        #expect(AudioUnitLoading.options(for: LadyMultiSampler.registeredDescription,
                                         environment: ["LADYLAND_AU_OUT_OF_PROCESS": "1"]) == [])
        #expect(BandPart.classify(LadyMultiSampler.displayName) == .drums)
    }

    @Test("スターターキットで 26 パッドすべてが鳴る（HH 3 枚はチョーク 1）")
    func starterKit() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        let zones = sampler.allZones()
        #expect(Set(zones.compactMap(\.pad)) == Set(FgdpPadID.allCases))
        #expect(zones.filter { $0.chokeGroup == 1 }.compactMap(\.pad).sorted { $0.rawValue < $1.rawValue } == [.h1, .h2, .h3])
        sampler.setMode(.play)
        for pad in FgdpPadID.allCases {
            midi(sampler, [0x99, note(pad), 120])
            let out = render(sampler.kernel, frames: 1024)
            #expect(peak(out.left) > 0.05, "\(pad.rawValue) が鳴らない")
            LLMSSilence(sampler.kernel); _ = render(sampler.kernel, frames: 512)
        }
    }

    @Test("A1 試聴 → A2 Mark ×2 → K を叩くとそのスライスが割り当たって鳴る")
    func liveChopThroughAU() throws {
        let sampler = try makeSampler()
        let key = try sampler.loadSessionSource(url: makeSessionFile())
        sampler.markSnap = .off
        midi(sampler, [0x99, note(.a1), 100])
        sampler.processControlEvents()
        let audition = render(sampler.kernel, frames: 4410)
        #expect(peak(audition.left) > 0.1)  // 試聴が出力に混ざる
        midi(sampler, [0x99, note(.a2), 101])
        sampler.processControlEvents()
        _ = render(sampler.kernel, frames: 4410)
        midi(sampler, [0x99, note(.a2), 102])
        sampler.processControlEvents()
        #expect(sampler.flowState.waitingPadForChop)
        sampler.stopAudition()
        _ = render(sampler.kernel, frames: 1024)
        midi(sampler, [0x99, note(.k), 110])  // ゲートで止まり、割当後に鳴らし直される
        sampler.processControlEvents()
        let zone = try #require(sampler.zone(for: .k))
        #expect(zone.sourceKey == key)
        #expect(abs(zone.sliceStart - 0.1) < 0.002)
        #expect(abs((zone.sliceEnd ?? 0) - 0.2) < 0.002)
        #expect(sampler.focusedPad == .k)
        let out = render(sampler.kernel, frames: 512)
        #expect(peak(out.left) > 0.1)
        #expect(sampler.document().sources == [key])  // 共有ソースは 1 本のまま
    }

    @Test("A3 RESAMPLE: 演奏を録って WAV に書き出し、次に叩いたパッドへ割り当てる")
    func resampleThroughAU() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ldms-\(UUID().uuidString)")
        let sampler = try makeSampler(samples: directory)
        sampler.loadStarterKit()
        midi(sampler, [0x99, note(.a3), 100])
        sampler.processControlEvents()
        #expect(sampler.flowState.resampling)
        _ = render(sampler.kernel, frames: 2048)  // 無音 → オートスタートはまだ
        #expect(LLMSCaptureStarted(sampler.kernel) == 0)
        midi(sampler, [0x99, note(.k), 127])
        sampler.processControlEvents()
        _ = render(sampler.kernel, frames: Int(rate * 0.3))
        midi(sampler, [0x99, note(.a3), 100])
        sampler.processControlEvents()
        let url = try #require(sampler.pendingResampleURL)
        #expect(url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL)
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.channelCount == 2)
        #expect(abs(Double(file.length) - rate * 0.3) < 2048)  // 無音の頭は録っていない
        #expect(sampler.flowState.waitingPadForResample)
        midi(sampler, [0x99, note(.t2), 110])
        sampler.processControlEvents()
        #expect(sampler.zone(for: .t2)?.sourceKey == MultiSourceKey.file(url))
        #expect(!sampler.flowState.waitingPadForResample)
    }

    @Test("A5 ERASE は FGDP の 9n kk 00 で離れる / Slice B へ通知される")
    func eraseHoldThroughAU() throws {
        let sampler = try makeSampler()
        var actions: [FlowTransportAction] = []
        sampler.onTransport = { actions.append($0) }
        midi(sampler, [0x99, note(.a5), 100])
        sampler.processControlEvents()
        #expect(sampler.isEraseHeld)
        midi(sampler, [0x99, note(.a5), 0])
        sampler.processControlEvents()
        #expect(!sampler.isEraseHeld)
        #expect(actions == [.eraseHeld(true), .eraseHeld(false)])
    }

    @Test("PLAY 中の A8 を Poly AT で約 1 秒押し込むと FLOW に戻る")
    func pressureReturnThroughAU() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        midi(sampler, [0x99, note(.a8), 100])
        sampler.processControlEvents(now: 100)
        #expect(sampler.flowState.mode == .play)
        midi(sampler, [0xA9, note(.a8), 115])
        sampler.processControlEvents(now: 101)
        sampler.processControlEvents(now: 101.5)
        #expect(sampler.flowState.mode == .play)
        sampler.processControlEvents(now: 102.05)
        #expect(sampler.flowState.mode == .flow)
        // FLOW に戻れば A1 はまた鳴らない
        LLMSSilence(sampler.kernel); _ = render(sampler.kernel, frames: 512)
        midi(sampler, [0x99, note(.a1), 100])
        _ = render(sampler.kernel, frames: 256)
        #expect(LLMSActiveVoices(sampler.kernel) == 0)
    }

    @Test("Zone の WAV Bounce: 音作りを焼き込み、ソースを差し替えて中立へ戻す")
    func bounceZone() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ldms-\(UUID().uuidString)")
        let sampler = try makeSampler(samples: directory)
        sampler.loadStarterKit()
        sampler.updateZone(for: .k) {
            $0.pitchSemitones = 12
            $0.drive = 0.6
            $0.cutoff = 2000
            $0.decay = 0.1
        }
        let original = try #require(sampler.zone(for: .k)?.sourceKey)
        let url = try sampler.bounceZoneToWAV(pad: .k)
        #expect(FileManager.default.fileExists(atPath: url.path))
        let file = try AVAudioFile(forReading: url)
        #expect(file.length > 0 && Double(file.length) < rate * 0.7)  // +12 で半分の長さ + 減衰
        let zone = try #require(sampler.zone(for: .k))
        #expect(zone.sourceKey == MultiSourceKey.file(url) && zone.sourceKey != original)
        #expect(zone.pitchSemitones == 0 && zone.drive == 0 && zone.cutoff == 20000 && zone.decay == MultiZone.decayOff)
        sampler.setMode(.play)
        midi(sampler, [0x99, note(.k), 127])
        #expect(peak(render(sampler.kernel, frames: 2048).left) > 0.05)
    }

    @Test("fullState の保存と復元（ソース・Zone・パッド表・FLOW/PLAY・選択）")
    func fullStateRoundTrip() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        let session = try sampler.loadSessionSource(url: makeSessionFile())
        sampler.setSelection(start: 0.25, end: 0.5)
        sampler.startPadLearn()
        midi(sampler, [0x99, 99, 100])  // A1 を 99 に学習
        sampler.processControlEvents()
        sampler.cancelPadLearn()
        sampler.updateZone(for: .s1) { $0.triggerMode = .gate; $0.chokeGroup = 3; $0.atTarget = .filterCutoff }
        sampler.setMode(.play)
        sampler.focus(.s1)
        let saved = try #require(sampler.fullState)

        let restored = try makeSampler()
        restored.fullState = saved
        let a = sampler.document(), b = restored.document()
        #expect(b.zones == a.zones)
        #expect(Set(b.sources) == Set(a.sources))
        #expect(b.sources.contains(session))
        #expect(b.padNotes["A1"] == 99)
        #expect(b.mode == .play)
        #expect(b.selectionStart == 0.25 && b.selectionEnd == 0.5)
        #expect(b.focusedPad == .s1)
        // 復元後もそのまま鳴る
        midi(restored, [0x99, note(.k), 127])
        #expect(peak(render(restored.kernel, frames: 1024).left) > 0.05)
    }

    @Test("CTRL つまみ 8 本はフォーカス中の Zone に追従する（Last-Hit Auto-Focus）")
    func parameterTreeFollowsFocus() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        let tree = try #require(sampler.parameterTree)
        #expect(tree.allParameters.map(\.identifier)
                == ["startFine", "endFine", "pitch", "cutoff", "resonance", "drive", "decay", "level"])
        midi(sampler, [0x99, note(.s1), 100])  // 叩いた = フォーカス
        sampler.processControlEvents()
        #expect(sampler.focusedPad == .s1)
        tree.parameter(withAddress: AUParameterAddress(MultiZone.Knob.level.rawValue))?.value = 0.5
        tree.parameter(withAddress: AUParameterAddress(MultiZone.Knob.pitch.rawValue))?.value = -5
        sampler.processControlEvents()
        #expect(sampler.zone(for: .s1)?.gain == 0.5)
        #expect(sampler.zone(for: .s1)?.pitchSemitones == -5)
        #expect(sampler.zone(for: .k)?.gain == 1)
        // 別のパッドを叩くと、つまみはそのパッドの値を指す
        midi(sampler, [0x99, note(.k), 100])
        sampler.processControlEvents()
        #expect(tree.parameter(withAddress: AUParameterAddress(MultiZone.Knob.level.rawValue))?.value == 1)
        #expect(sampler.zone(for: .s1)?.gain == 0.5)  // 離れても畳み込み済み
    }

    @Test("1 ブロック（512）より短い Gate / Loop の Zone も Bounce で無音にならない", arguments: [MultiTriggerMode.gate, .loop])
    func shortGateBounce(mode: MultiTriggerMode) throws {
        let source = constant(44100, 0.5)
        var zone = MultiZone.pad(.k, note: 36, sourceKey: nil)
        zone.triggerMode = mode
        zone.attack = 0.002
        zone.sliceStart = 0.1
        zone.sliceEnd = 0.11  // 10ms = 441 フレーム
        let out = try LadyMultiSampler.renderOffline(zone: zone, source: source, rate: rate)
        let left = Array(UnsafeBufferPointer(start: out.left, count: out.frames))
        #expect(peak(left) > 0.3)
        #expect(out.frames >= 441)
    }

    @Test("フォーカス中のパッドを Bounce しても音作りが戻ってこない（二重がけしない）")
    func bounceFocusedPad() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        sampler.focus(.k)
        sampler.updateZone(for: .k) { $0.pitchSemitones = 12; $0.drive = 0.5; $0.gain = 0.7 }
        try sampler.bounceZoneToWAV(pad: .k)
        let zone = try #require(sampler.zone(for: .k))
        #expect(zone.pitchSemitones == 0 && zone.drive == 0 && zone.gain == 1)
        let tree = try #require(sampler.parameterTree)
        #expect(tree.parameter(withAddress: AUParameterAddress(MultiZone.Knob.pitch.rawValue))?.value == 0)
    }

    @Test("フォーカス B のまま A を消しても、並びがずれた C に B の値が書かれない")
    func clearKeepsOtherZones() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        sampler.focus(.c1)
        sampler.updateZone(for: .c1) { $0.gain = 0.3; $0.pitchSemitones = -7 }
        let before = try #require(sampler.zone(for: .h1))
        sampler.clearPad(.a1)  // .c1 より前の Zone が消える
        #expect(sampler.zone(for: .h1) == before)
        #expect(abs((sampler.zone(for: .c1)?.gain ?? 0) - 0.3) < 1e-6)  // つまみは Float 経由
        #expect(sampler.zone(for: .a1) == nil)
    }

    @Test("パッドを叩いてフォーカスが動くだけでは保存を求めない")
    func hitsDoNotRequestSave() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        var saves = 0
        sampler.onStateChanged = { saves += 1 }
        for pad in [FgdpPadID.k, .s1, .k, .h1] {
            midi(sampler, [0x99, note(pad), 100])
            midi(sampler, [0x99, note(pad), 0])
            sampler.processControlEvents()
            sampler.processControlEvents()
        }
        #expect(sampler.focusedPad == .h1)
        #expect(saves == 0)
    }

    @Test("割当待機中の素早いタップ: 再発音した Gate も後から届く Note Off で離れる")
    func retriggerReleasesLateNoteOff() throws {
        let sampler = try makeSampler()
        try sampler.loadSessionSource(url: makeSessionFile())
        sampler.updateZone(for: .k) { _ in }
        sampler.setSelection(start: 0.1, end: 0.9)
        midi(sampler, [0x99, note(.a2), 100])
        sampler.processControlEvents()
        midi(sampler, [0x99, note(.k), 110])
        sampler.processControlEvents()  // 割当 + 再発音（まだ押している）
        sampler.updateZone(for: .k) { $0.triggerMode = .gate; $0.release = 0.01 }
        LLMSSilence(sampler.kernel); _ = render(sampler.kernel, frames: 256)
        // 割当前に Note On だけ核をすり抜け、Note Off が再発音より先にボイスへ届いた状況を作る
        midi(sampler, [0x99, note(.k), 0])
        _ = render(sampler.kernel, frames: 64)
        var on: [UInt8] = [0x99, note(.k), 100]
        LLMSMIDIDirect(sampler.kernel, AUEventSampleTimeImmediate, 3, &on)
        _ = render(sampler.kernel, frames: 64)
        sampler.processControlEvents()  // 遅れて Note Off を読む
        _ = render(sampler.kernel, frames: Int(rate * 0.2))
        #expect(LLMSActiveVoices(sampler.kernel) == 0)
    }

    @Test("再発音した直後の打ち直し（フラム）: 遅れた Note Off が新しい Gate を切らない")
    func lateNoteOffSkipsFlam() throws {
        let sampler = try makeSampler()
        try sampler.loadSessionSource(url: makeSessionFile())
        sampler.setSelection(start: 0.1, end: 0.9)
        midi(sampler, [0x99, note(.a2), 100])
        sampler.processControlEvents()
        midi(sampler, [0x99, note(.k), 110])
        sampler.processControlEvents()  // 割当 + 再発音（押したまま）
        sampler.updateZone(for: .k) { $0.triggerMode = .gate; $0.release = 0.01 }
        LLMSSilence(sampler.kernel); _ = render(sampler.kernel, frames: 256)
        midi(sampler, [0x99, note(.k), 0])
        midi(sampler, [0x99, note(.k), 105])  // 同じ束で打ち直す
        sampler.processControlEvents()
        _ = render(sampler.kernel, frames: Int(rate * 0.1))
        #expect(LLMSActiveVoices(sampler.kernel) == 1)
    }

    @Test("FGDP Local Control: 自動 Off 退避路と手動トグルのフラグ")
    func localControl() throws {
        #expect(FgdpLocalControl.isAutoOffEnabled(environment: [:]))
        #expect(FgdpLocalControl.isAutoOffEnabled(environment: ["LADYLAND_FGDP_LOCAL_OFF": "1"]))
        #expect(!FgdpLocalControl.isAutoOffEnabled(environment: ["LADYLAND_FGDP_LOCAL_OFF": "0"]))
        #expect(FgdpLocalControl.frame(localOn: false) == [0xB9, 0x7A, 0x00])
        #expect(FgdpLocalControl.frame(localOn: true, channel: 0) == [0xB0, 0x7A, 0x7F])
        // パッドの受信チャンネルは 1–16 のどれでもあり得る — 全チャンネルへ 3-byte 単一メッセージで送る
        let frames = FgdpLocalControl.frames(localOn: false)
        #expect(frames.count == 16)
        #expect(frames.allSatisfy { $0.count == 3 })
        for channel in 0..<16 {
            #expect(frames[channel] == FgdpLocalControl.frame(localOn: false, channel: UInt8(channel)))
        }
        let all = FgdpLocalControl.allChannels(localOn: false)
        #expect(all.count == 48)
        for channel in 0..<16 {
            let frame: [UInt8] = Array(all[(channel * 3)..<(channel * 3 + 3)])
            #expect(frame == FgdpLocalControl.frame(localOn: false, channel: UInt8(channel)))
        }
        let sampler = try makeSampler()
        var sent: [[UInt8]] = []
        var observed: [Bool] = []
        sampler.fgdpOutput = { sent.append($0); return true }
        sampler.onLocalControlChanged = { observed.append($0) }
        #expect(sent.isEmpty)  // AU 生成単体では送らない（接続検出は AppState が担う）
        #expect(sampler.setFGDPLocalControl(on: false))
        #expect(!sampler.isFGDPLocalControlOn)
        sampler.setFGDPLocalControl(on: true)
        #expect(sent == [FgdpLocalControl.allChannels(localOn: false), FgdpLocalControl.allChannels(localOn: true)])
        #expect(observed == [false, true])
        sampler.fgdpOutput = { _ in false }  // 繋がっていない
        #expect(!sampler.setFGDPLocalControl(on: false))
        #expect(sampler.isFGDPLocalControlOn)
        #expect(observed == [false, true])
    }

    @Test("applyPadMap: サンプルや音作りを失わずゾーンのノートだけ張り替える")
    func applyPadMapUpdatesZonesWithoutLosingSamples() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        let kickSource = sampler.zone(for: .k)?.sourceKey
        sampler.updateZone(for: .k) { $0.cutoff = 1234 }
        sampler.startPadLearn()
        sampler.applyPadMap(.p01NormalTx)
        #expect(sampler.flowState.learningPad == nil)
        #expect(sampler.padMap == .p01NormalTx)
        #expect(sampler.zone(for: .k)?.sourceKey == kickSource)
        #expect(sampler.zone(for: .k)?.cutoff == 1234)
        #expect(sampler.zone(for: .k)?.keyLow == 36 && sampler.zone(for: .s1)?.keyLow == 38)
        sampler.applyPadMap(.p07)
        #expect(sampler.padMap == .p07)
        #expect(sampler.zone(for: .k)?.keyLow == 37 && sampler.zone(for: .s1)?.keyLow == 47)
    }

    @Test("sendDirectMIDI: ゲート・制御リングをバイパスし Pad Learn / FLOW を誤発火させない")
    func directMIDIBypassesLearnAndFlowGate() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        sampler.startPadLearn()
        sampler.sendDirectMIDI([0x99, note(.k), 110])
        sampler.processControlEvents()
        _ = render(sampler.kernel, frames: 256)
        #expect(LLMSActiveVoices(sampler.kernel) > 0)
        #expect(sampler.flowState.learningPad == .a1)
        sampler.cancelPadLearn()
        sampler.sendDirectMIDI([0x99, note(.a4), 110])
        sampler.processControlEvents()
        #expect(!sampler.flowState.orbitRecording)
    }

    @Test("FLOW: LinkGroup（A1→H1, A7→A2）の 8ms 以内・同一ベロシティのゴーストを発音も制御もしない")
    func flowLinkGroupGhostSuppressed() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        // A1 → H1 同一ベロシティ（同一パケット相当）
        midi(sampler, [0x99, note(.a1), 100, 0x99, note(.h1), 100])
        sampler.processControlEvents()
        let ghostOut = render(sampler.kernel, frames: 512)
        #expect(LLMSActiveVoices(sampler.kernel) == 0)
        #expect(peak(ghostOut.left) == 0)
        #expect(sampler.focusedPad != .h1)
        // A7 → A2 同一ベロシティ（事前に選択範囲を置き、非抑制なら本当に markStart が入る条件で検証する）
        try sampler.loadSessionSource(url: makeSessionFile())
        sampler.setSelection(start: 0.05, end: 0.25)
        midi(sampler, [0x99, note(.a7), 105, 0x99, note(.a2), 105])
        sampler.processControlEvents()
        #expect(sampler.flowState.cycle == .bars2)
        #expect(sampler.flowState.markStart == nil)
        // 単独の A2（非ゴースト）なら実際に markStart が入ることを確かめる（非空振り検証）
        midi(sampler, [0x99, note(.a2), 107])
        sampler.processControlEvents()
        #expect(sampler.flowState.markStart != nil)
        sampler.cancelWaiting()
        // 異なるベロシティなら 8ms 以内でも通常発音する
        midi(sampler, [0x99, note(.a1), 106, 0x99, note(.h1), 95])
        sampler.processControlEvents()
        _ = render(sampler.kernel, frames: 256)
        #expect(LLMSActiveVoices(sampler.kernel) > 0)
        // 8ms 超の同一ベロシティも通常発音する
        LLMSSilence(sampler.kernel); _ = render(sampler.kernel, frames: 256)
        midi(sampler, [0x99, note(.a1), 100])
        usleep(12_000)
        midi(sampler, [0x99, note(.h1), 100])
        sampler.processControlEvents()
        _ = render(sampler.kernel, frames: 256)
        #expect(LLMSActiveVoices(sampler.kernel) > 0)
    }

    @Test("PLAY: MIDIRouter.routeFingerDrum 入口で LinkGroup（A1→H1, A4→S1, A7→A2）を抑止し、Keystage / LPD8 の PLAY 和音は全音鳴る")
    func playModeSuppressesFgdpLinkGroupWhilePreservingKeyboardAndLpd8Chords() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        sampler.setMode(.play)

        let router = MIDIRouter()
        let delivery = MIDIDeliveryTarget(
            identityToken: AnyHashable("test-ldms"),
            midiStages: [],
            sinks: [.init(scheduleBlock: sampler.scheduleMIDIEventBlock, instrument: nil)],
            probe: nil,
            probeRanges: MIDIProbeTap.stageRanges(activeIndices: [], totalStages: 0)
        )
        router.setKeyboardTarget(delivery: delivery, track: 0)
        router.setDrumsTarget(delivery: delivery, track: 0, multiSampler: sampler)

        // 1) FGDP-50: A1 (54) + 同時 H1 (50) 同一ベロシティ → A1 のみ発音・フォーカス（H1 に奪われない）
        router.routeFingerDrum(0x99, note(.a1), 65, time: 1.000)
        router.routeFingerDrum(0x99, note(.h1), 65, time: 1.001)
        sampler.processControlEvents()
        _ = render(sampler.kernel, frames: 256)
        #expect(LLMSActiveVoices(sampler.kernel) == 1)
        #expect(sampler.focusedPad == .a1)
        router.routeFingerDrum(0x99, note(.a1), 0, time: 1.050)
        router.routeFingerDrum(0x99, note(.h1), 0, time: 1.050)

        // 2) FGDP-50: A4 (57) + 同時 S1 (47) 同一ベロシティ → A4 のみ発音・フォーカス
        LLMSSilence(sampler.kernel); _ = render(sampler.kernel, frames: 256)
        router.routeFingerDrum(0x99, note(.a4), 46, time: 2.000)
        router.routeFingerDrum(0x99, note(.s1), 46, time: 2.001)
        sampler.processControlEvents()
        _ = render(sampler.kernel, frames: 256)
        #expect(LLMSActiveVoices(sampler.kernel) == 1)
        #expect(sampler.focusedPad == .a4)

        // 3) FGDP-50: A7 (60) + 同時 A2 (55) 同一ベロシティ → A7 のみ発音・フォーカス
        LLMSSilence(sampler.kernel); _ = render(sampler.kernel, frames: 256)
        router.routeFingerDrum(0x99, note(.a7), 55, time: 3.000)
        router.routeFingerDrum(0x99, note(.a2), 55, time: 3.001)
        sampler.processControlEvents()
        _ = render(sampler.kernel, frames: 256)
        #expect(LLMSActiveVoices(sampler.kernel) == 1)
        #expect(sampler.focusedPad == .a7)

        // 4) FGDP-50: 下部 18 パッド同士（K + S1）の同時・同一ベロシティ打鍵は和音として 2 ボイスとも鳴る
        LLMSSilence(sampler.kernel); _ = render(sampler.kernel, frames: 256)
        router.routeFingerDrum(0x99, note(.k), 100, time: 4.000)
        router.routeFingerDrum(0x99, note(.s1), 100, time: 4.001)
        sampler.processControlEvents()
        _ = render(sampler.kernel, frames: 256)
        #expect(LLMSActiveVoices(sampler.kernel) == 2)

        // 5) Keystage（routeKeyboard）: G3(55 = A2) + C3(48 = S2) + E3(52 = R2) の同一ベロシティ 100 三和音が 3 ボイスとも鳴る
        LLMSSilence(sampler.kernel); _ = render(sampler.kernel, frames: 256)
        router.routeKeyboard(0x90, 55, 100, origin: .keystage, deviceID: "keystage")
        router.routeKeyboard(0x90, 48, 100, origin: .keystage, deviceID: "keystage")
        router.routeKeyboard(0x90, 52, 100, origin: .keystage, deviceID: "keystage")
        sampler.processControlEvents()
        _ = render(sampler.kernel, frames: 256)
        #expect(LLMSActiveVoices(sampler.kernel) == 3, "Keystage の同一ベロシティ三和音は抑止されず 3 音とも発音する")

        // 6) LPD8（routeDrums）: 上段ノート番号と重なる 54 + 50 の同一ベロシティ同時打鍵も 2 ボイスとも鳴る
        LLMSSilence(sampler.kernel); _ = render(sampler.kernel, frames: 256)
        router.routeDrums(0x99, 54, 100, deviceID: "lpd8")
        router.routeDrums(0x99, 50, 100, deviceID: "lpd8")
        sampler.processControlEvents()
        _ = render(sampler.kernel, frames: 256)
        #expect(LLMSActiveVoices(sampler.kernel) == 2, "LPD8 の同一ベロシティ同時打鍵も抑止されず 2 音とも発音する")
    }

    @Test("restore: PR #113 以前の旧推定ノート表（A1..A8 = 64..71）は自動で P07 Normal Rx（36...61）へマイグレーションする")
    func restoreAutoMigratesLegacyPre113GuessedPadMap() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        var legacyDoc = sampler.document()
        legacyDoc.padNotes = FgdpPadMap.legacyPre113Guessed.encodedNotes()
        for idx in legacyDoc.zones.indices {
            if let pad = legacyDoc.zones[idx].pad {
                let oldNote = Int(FgdpPadMap.legacyPre113Guessed.note(for: pad))
                legacyDoc.zones[idx].keyLow = oldNote
                legacyDoc.zones[idx].keyHigh = oldNote
                legacyDoc.zones[idx].rootKey = oldNote
            }
        }
        sampler.restore(legacyDoc)
        #expect(sampler.padMap == .p07)
        #expect(sampler.zone(for: .k)?.keyLow == 37)
        #expect(sampler.zone(for: .m1)?.keyLow == 36)
        #expect(sampler.zone(for: .a1)?.keyLow == 54)

        // P01 Normal Tx やカスタム学習マップは勝手に書き換えない
        var customDoc = sampler.document()
        customDoc.padNotes = FgdpPadMap.p01NormalTx.encodedNotes()
        sampler.restore(customDoc)
        #expect(sampler.padMap == .p01NormalTx)
    }

    @Test("Pad Learn: 同一バッチで drain しても LLMSControlEvent.timeNs で 100ms 間隔の 2 打を受理する")
    func padLearnBatchDrainUsesEventTimeNs() throws {
        let sampler = try makeSampler()
        sampler.startPadLearn()
        midi(sampler, [0x99, note(.a1), 100])
        usleep(100_000)
        midi(sampler, [0x99, note(.a2), 100])
        // 1 回の processControlEvents() で両方 drain
        sampler.processControlEvents()
        #expect(sampler.flowState.learningPad == .a3)
        #expect(sampler.padMap.note(for: .a1) == note(.a1))
        #expect(sampler.padMap.note(for: .a2) == note(.a2))
    }

    @Test("FLOW: 保持中の Gate ボイスがある状態で A1→H1 ゴースト On + Off が来ても既存ボイスが止まらない")
    func flowLinkGroupGhostNoteOffPreservesHeldVoice() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        sampler.updateZone(for: .h1) { $0.triggerMode = .gate; $0.release = 0.005 }
        midi(sampler, [0x99, note(.h1), 90])
        sampler.processControlEvents()
        _ = render(sampler.kernel, frames: 256)
        #expect(LLMSActiveVoices(sampler.kernel) == 1)
        // 保持中に A1→H1 のゴースト Note On + 対応する Note Off が同一ベロシティ 100 で届く
        midi(sampler, [0x99, note(.a1), 100, 0x99, note(.h1), 100])
        midi(sampler, [0x99, note(.a1), 0, 0x99, note(.h1), 0])
        sampler.processControlEvents()
        _ = render(sampler.kernel, frames: Int(rate * 0.05))
        #expect(LLMSActiveVoices(sampler.kernel) == 1)
        // 本物の Note Off では通常どおりリリースして消える
        midi(sampler, [0x99, note(.h1), 0])
        sampler.processControlEvents()
        _ = render(sampler.kernel, frames: Int(rate * 0.1))
        #expect(LLMSActiveVoices(sampler.kernel) == 0)
    }

    @Test("CC123（All Notes Off）後は suppressedNoteOns がクリアされ次の通常 Note Off がボイスを閉じる")
    func cc123ClearsSuppressedGhostNoteOffCounter() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        sampler.updateZone(for: .h1) { $0.triggerMode = .gate; $0.release = 0.005 }
        // ゴースト Note On だけ発生（対応する Note Off が届かない状況）
        midi(sampler, [0x99, note(.a1), 100, 0x99, note(.h1), 100])
        // CC123 で全消音 → suppressedNoteOns をリセット
        midi(sampler, [0xB9, 123, 0])
        _ = render(sampler.kernel, frames: Int(rate * 0.05))
        // 新しく H1 を保持して通常の Note Off を送ると、ゴースト扱いされず即座にリリースして閉じる
        midi(sampler, [0x99, note(.h1), 90])
        _ = render(sampler.kernel, frames: 256)
        #expect(LLMSActiveVoices(sampler.kernel) == 1)
        midi(sampler, [0x99, note(.h1), 0])
        _ = render(sampler.kernel, frames: Int(rate * 0.1))
        #expect(LLMSActiveVoices(sampler.kernel) == 0)
    }

    @Test("A5 ERASE 押下中の applyPadMap / startPadLearn は eraseHeld(false) を通知して張り付きを防ぐ")
    func eraseReleasedOnPadMapChangeAndLearn() throws {
        let sampler = try makeSampler()
        var actions: [FlowTransportAction] = []
        sampler.onTransport = { actions.append($0) }
        midi(sampler, [0x99, note(.a5), 100])
        sampler.processControlEvents()
        #expect(sampler.isEraseHeld)
        sampler.applyPadMap(.p01NormalTx)
        #expect(!sampler.isEraseHeld)
        #expect(actions == [.eraseHeld(true), .eraseHeld(false)])

        midi(sampler, [0x99, FgdpPadMap.p01NormalTx.note(for: .a5), 101])
        sampler.processControlEvents()
        #expect(sampler.isEraseHeld)
        sampler.startPadLearn()
        #expect(!sampler.isEraseHeld)
        #expect(actions == [.eraseHeld(true), .eraseHeld(false), .eraseHeld(true), .eraseHeld(false)])
    }

    @Test("自動 Local Control Off: 失敗時は未完了のまま同一世代のリトライ抑止、成功後は prepareForTermination で復帰、=0 で完全無効")
    @MainActor
    func autoLocalOffLifecycleContract() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-fgdp-auto-off-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = AppState(supportDirectory: dir)
        app.bindMIDIUseSession()
        var sentBatches: [[[UInt8]]] = []
        app.fgdpIsConnectedForTest = { true }
        app.fgdpControlSender = { messages in
            sentBatches.append(messages)
            return false
        }
        // 退避路 =0 のときは自動 Off も終了復帰も一切送らない
        await app.applyFGDPAutoLocalControlOffIfNeeded(environment: ["LADYLAND_FGDP_LOCAL_OFF": "0"])
        await app.prepareForTermination(environment: ["LADYLAND_FGDP_LOCAL_OFF": "0"])
        #expect(sentBatches.isEmpty)
        #expect(!app.fgdpAutoLocalOffApplied)

        // 送信失敗時は fgdpAutoLocalOffApplied = false のまま、同一接続世代でのポーリング連打を抑止
        let failDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-fgdp-fail-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: failDir) }
        let failApp = AppState(supportDirectory: failDir)
        var failSent: [[[UInt8]]] = []
        failApp.fgdpIsConnectedForTest = { true }
        failApp.fgdpControlSender = { messages in
            failSent.append(messages)
            return false
        }
        await failApp.applyFGDPAutoLocalControlOffIfNeeded(environment: [:])
        await failApp.applyFGDPAutoLocalControlOffIfNeeded(environment: [:])
        #expect(failSent.count == 1)
        #expect(failSent[0] == FgdpLocalControl.frames(localOn: false))
        #expect(!failApp.fgdpAutoLocalOffApplied)
        #expect(failApp.fgdpLocalControlOn)

        // 成功したらフラグが立ち、prepareForTermination で Local On 16 通を送り切り、以後再送されない
        let okDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-fgdp-ok-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: okDir) }
        let okApp = AppState(supportDirectory: okDir)
        var okSent: [[[UInt8]]] = []
        var restoreSucceeds = false
        okApp.fgdpIsConnectedForTest = { true }
        okApp.fgdpControlSender = { messages in
            okSent.append(messages)
            return messages == FgdpLocalControl.frames(localOn: false) ? true : restoreSucceeds
        }
        await okApp.applyFGDPAutoLocalControlOffIfNeeded(environment: [:])
        #expect(okApp.fgdpAutoLocalOffApplied)
        #expect(!okApp.fgdpLocalControlOn)
        // Local On 復帰が失敗したときは成功扱いへ偽装せずフラグを保持
        let failedRestore = await okApp.restoreFGDPAutoLocalControlOnIfNeeded(environment: [:])
        #expect(!failedRestore)
        #expect(okApp.fgdpAutoLocalOffApplied)
        #expect(!okApp.fgdpLocalControlOn)
        // 復帰成功時に初めてフラグと UI が戻る
        restoreSucceeds = true
        await okApp.prepareForTermination(environment: [:])
        #expect(okSent.count == 3)
        #expect(okSent[2] == FgdpLocalControl.frames(localOn: true))
        #expect(!okApp.fgdpAutoLocalOffApplied)
        #expect(okApp.fgdpLocalControlOn)
        #expect(okApp.fgdpTerminating)
        await okApp.applyFGDPAutoLocalControlOffIfNeeded(environment: [:])
        #expect(okSent.count == 3)
    }

    @Test("自動 Local Control Off: await 中に prepareForTermination が走っても完了待ち後に Local On が必ず送られ再送されない")
    @MainActor
    func autoLocalOffTerminationWaitsAndRestores() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-fgdp-race-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = AppState(supportDirectory: dir)
        app.bindMIDIUseSession()
        var sentBatches: [[[UInt8]]] = []
        var releaseOff: CheckedContinuation<Bool, Never>?
        var startedOff: CheckedContinuation<Void, Never>?
        app.fgdpIsConnectedForTest = { true }
        app.fgdpControlSender = { messages in
            sentBatches.append(messages)
            if messages == FgdpLocalControl.frames(localOn: false) {
                startedOff?.resume()
                startedOff = nil
                return await withCheckedContinuation { cont in
                    releaseOff = cont
                }
            }
            return true
        }
        app.scheduleFGDPAutoLocalOffIfNeeded(environment: [:])
        await withCheckedContinuation { cont in
            if !sentBatches.isEmpty { cont.resume() } else { startedOff = cont }
        }
        // Off 送信が await 中の状態で終了へ入る（fgdpAutoLocalOffTask の完了を待って必ず Local On を送る）
        let terminateTask = Task { @MainActor in
            await app.prepareForTermination(environment: [:])
        }
        await Task.yield()
        #expect(sentBatches.count == 1)
        releaseOff?.resume(returning: true)
        releaseOff = nil
        await terminateTask.value
        #expect(app.fgdpTerminating)
        #expect(sentBatches == [FgdpLocalControl.frames(localOn: false), FgdpLocalControl.frames(localOn: true)])
        #expect(!app.fgdpAutoLocalOffApplied)
        #expect(!app.fgdpAutoLocalOffAttempted)
        // 終了後は onSnapshot 相当で再呼び出ししても自動 Off は再送されない
        app.scheduleFGDPAutoLocalOffIfNeeded(environment: [:])
        await app.applyFGDPAutoLocalControlOffIfNeeded(environment: [:])
        #expect(sentBatches.count == 2)
    }

    @Test("onWillDisable / onDisableFailed: 無効化直前に Local On を送り、失敗時は fgdpDisabling を戻して再武装する")
    @MainActor
    func disableRollbackReArmsAutoLocalOff() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-fgdp-disable-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = AppState(supportDirectory: dir)
        app.bindMIDIUseSession()
        var sentBatches: [[[UInt8]]] = []
        app.fgdpIsConnectedForTest = { true }
        app.fgdpControlSender = { messages in
            sentBatches.append(messages)
            return true
        }
        await app.applyFGDPAutoLocalControlOffIfNeeded(environment: [:])
        #expect(app.fgdpAutoLocalOffApplied)
        let dummy = try JSONDecoder().decode(
            GearView.self,
            from: Data("""
            {
              "gear_id": "fgdp",
              "profile_id": "fgdp",
              "name": "FGDP-50",
              "present": true,
              "assignment": { "client_id": "ladyland", "revision": 1, "expected": false },
              "phase": "active",
              "controls": [],
              "native_ports": { "inputs": [], "outputs": [] }
            }
            """.utf8)
        )
        await app.midiUse.onWillDisable?(dummy)
        #expect(!app.fgdpAutoLocalOffApplied)
        #expect(sentBatches == [FgdpLocalControl.frames(localOn: false), FgdpLocalControl.frames(localOn: true)])
        // setEnabled(false) が失敗した想定で onDisableFailed → fgdpDisabling 解除 + 再武装
        app.midiUse.onDisableFailed?(dummy)
        try await Task.sleep(for: .milliseconds(30))
        #expect(app.fgdpAutoLocalOffApplied)
        #expect(sentBatches.count == 3)
        #expect(sentBatches[2] == FgdpLocalControl.frames(localOn: false))
    }

    @Test("PreRender 時間駆動 aumi の排出ノートは LadyMultiSampler で常に LLMSMIDIDirect へ流れ Pad Learn / FLOW を誤発火させない")
    @MainActor
    func preRenderClockedMIDIFXUsesDirectDelivery() async throws {
        TimeDrivenPulseMIDIFXAU.registerIfNeeded()
        let rack = InstrumentRack()
        try rack.start()
        defer { rack.engine.stop() }
        rack.engine.mainMixerNode.outputVolume = 0.0
        try await rack.load(LadyMultiSampler.catalogEntry, into: rack.slots[0])
        let sampler = try #require(rack.slots[0].audioUnit?.auAudioUnit as? LadyMultiSampler)
        sampler.loadStarterKit()
        sampler.startPadLearn()
        let mfxNode = try await rack.insertMIDIFX(TimeDrivenPulseMIDIFXAU.catalogEntry, into: rack.slots[0])
        guard let pulseAU = mfxNode.auAudioUnit as? TimeDrivenPulseMIDIFXAU else {
            Issue.record("expected TimeDrivenPulseMIDIFXAU")
            return
        }
        pulseAU.armNote(note(.k), velocity: 110)
        // 実エンジンが数ブロック render するのを待つ
        for _ in 0..<80 where !pulseAU.didEmit || LLMSActiveVoices(sampler.kernel) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        sampler.processControlEvents()
        #expect(pulseAU.didEmit)
        #expect(LLMSActiveVoices(sampler.kernel) > 0)
        #expect(sampler.flowState.learningPad == .a1)
    }

    @Test("PopUpMenuAnchorView: hitPath の内部だけヒットし、外接矩形内でも Bezier 外の角は nil")
    @MainActor
    func popUpMenuAnchorHitPathFiltersCorners() {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 120))
        let anchor = PopUpMenuAnchorView(frame: NSRect(x: 10, y: 10, width: 100, height: 100))
        anchor.trigger = .primaryClick
        anchor.isEnabled = true
        // 中央のひし形（角 (0, 0) は外接矩形内だがパス外、中央 (50, 50) はパス内）
        var diamond = Path()
        diamond.move(to: CGPoint(x: 50, y: 0))
        diamond.addLine(to: CGPoint(x: 100, y: 50))
        diamond.addLine(to: CGPoint(x: 50, y: 100))
        diamond.addLine(to: CGPoint(x: 0, y: 50))
        diamond.closeSubpath()
        anchor.hitPath = diamond.cgPath
        host.addSubview(anchor)
        // superview 座標で (60, 60) → local (50, 50) = ヒット
        #expect(anchor.hitTest(NSPoint(x: 60, y: 60)) === anchor)
        // superview 座標で (12, 12) → local (2, 2) = 外接矩形内だが Bezier 外 = nil
        #expect(anchor.hitTest(NSPoint(x: 12, y: 12)) == nil)
    }

    @Test("SamplerTopBar / 盤面テキスト表示トグル: サンプル名の有無に関わらず LED と単一右下ラベルの座標が不変（0.0pt シフト）")
    func samplerPadGeometryIsInvariantToLabelContent() {
        let area = Fgdp50Silhouette.fittedRect(in: CGSize(width: 404, height: 280))
        // 最も背が低い A1 と、最も幅が狭い T3 を含め全 26 パッドで境界内・四隅配置を確認
        for pad in FgdpPadID.allCases {
            let bounds = Fgdp50Silhouette.bounds(for: pad, in: area)
            let topLeft = Fgdp50Silhouette.topLeftAnchor(for: pad, in: area)
            let bottomRight = Fgdp50Silhouette.bottomRightAnchor(for: pad, in: area)
            let maxWidth = Fgdp50Silhouette.bottomRightMaxWidth(for: pad, in: area)
            let g = Fgdp50Silhouette.samplerPadGeometry(
                for: pad, bounds: bounds, topLeft: topLeft,
                bottomRight: bottomRight, bottomRightMaxWidth: maxWidth
            )
            #expect(g.ledCenter.x < g.labelBottomRight.x)
            #expect(g.ledCenter.y < g.labelBottomRight.y)
            #expect(g.labelBottomRight.x <= bounds.width && g.labelBottomRight.y <= bounds.height)
            #expect(g.labelMaxWidth > 0)
        }
    }

    @Test("エンジンレートが変わるとソースを作り直し、スライスは秒のまま保たれる")
    func rateChangeRebuildsSources() async throws {
        let sampler = try makeSampler()
        let key = try sampler.loadSessionSource(url: makeSessionFile())
        sampler.setSelection(start: 0.1, end: 0.2)
        midi(sampler, [0x99, note(.a2), 100])
        sampler.processControlEvents()
        midi(sampler, [0x99, note(.k), 110])
        sampler.processControlEvents()
        sampler.applyEngineRate(96000)
        #expect(LLMSRate(sampler.kernel) == 96000)
        for _ in 0..<200 where sampler.snapshot().sessionDuration == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let snap = sampler.snapshot()
        #expect(abs(snap.sessionDuration - 1) < 0.01)
        #expect(sampler.zone(for: .k)?.sourceKey == key)
        #expect(abs((sampler.zone(for: .k)?.sliceStart ?? 0) - 0.1) < 0.001)
    }

    @Test("長尺の読み込みはレート変換しても長さ（秒）が保たれる", arguments: [44100.0, 48000, 96000, 22050])
    func loadConvertsRate(target: Double) throws {
        let buffer = try LadyMultiSampler.load(url: makeSessionFile(stereo: true), rate: target)
        #expect(buffer.isStereo)
        #expect(abs(buffer.duration - 1) < 0.01, "\(buffer.frames) frames @ \(target)")
    }

    @Test("FgdpLinkGroupFilter: pairNoteOffs=true で抑制したゴースト Note On に対応する Note Off（80 / 90 vel=0）だけを対で捨てる")
    func linkGroupFilterPairsSuppressedNoteOffs() {
        var filter = FgdpLinkGroupFilter()
        func check(_ status: UInt8, _ note: UInt8, _ velocity: UInt8, _ time: TimeInterval, _ isTopRow: Bool) -> Bool {
            filter.shouldSuppress(
                status: status, note: note, velocity: velocity,
                time: time, isTopRow: isTopRow, pairNoteOffs: true
            )
        }
        // A1 (54, top row) + H1 (50, ghost) @ vel=65
        #expect(!check(0x99, 54, 65, 1.000, true))
        #expect(check(0x99, 50, 65, 1.001, false))
        // ゴースト H1 の Note Off（99 32 00）は対で抑制、A1 の Note Off は通す
        #expect(check(0x99, 50, 0, 1.050, false))
        #expect(!check(0x99, 54, 0, 1.050, true))
        // 続いて単独で叩いた H1 の Note On / Note Off は両方通る
        #expect(!check(0x99, 50, 65, 1.100, false))
        #expect(!check(0x89, 50, 0, 1.150, false))
    }

    @Test("MARK の頭出し: ゼロクロスへ寄せる")
    func zeroCrossSnap() {
        let frames = 4410
        let buffer = MultiSourceBuffer(
            left: (0..<frames).map { Float(sin(2 * Double.pi * 100 * Double($0) / rate)) }, right: nil, rate: rate)
        // 100Hz の正弦は 441 フレームごとにゼロを横切る
        let snapped = LadyMultiSampler.snap(445, in: buffer, mode: .zeroCross)
        #expect(abs(snapped - 441) <= 1)
        #expect(LadyMultiSampler.snap(445, in: buffer, mode: .off) == 445)
    }
}


/// テスト用の最小時間駆動 `aumi`: PreRender 量子駆動時に 1 度だけ Note On を排出する
private final class TimeDrivenPulseMIDIFXAU: AUAudioUnit, @unchecked Sendable {
    static let component = AudioComponentDescription(
        componentType: kAudioUnitType_MIDIProcessor,
        componentSubType: 0x5444504D,  // 'TDPM'
        componentManufacturer: 0x4348524E,  // 'CHRN'
        componentFlags: 0,
        componentFlagsMask: 0
    )
    static let catalogEntry = InstrumentComponent(
        name: "TimeDrivenPulseMIDIFX", manufacturer: "", description: component
    )
    private static var registered = false
    static func registerIfNeeded() {
        guard !registered else { return }
        registered = true
        AUAudioUnit.registerSubclass(
            TimeDrivenPulseMIDIFXAU.self, as: component, name: "TimeDrivenPulseMIDIFX", version: 1
        )
    }

    private let lock = NSLock()
    private var armed: (note: UInt8, velocity: UInt8)?
    private var emittedFlag = false
    private var outBlock: AUMIDIOutputEventBlock?

    var didEmit: Bool {
        lock.lock(); defer { lock.unlock() }
        return emittedFlag
    }

    func armNote(_ note: UInt8, velocity: UInt8) {
        lock.lock()
        armed = (note, velocity)
        emittedFlag = false
        lock.unlock()
    }

    override var midiOutputEventBlock: AUMIDIOutputEventBlock? {
        get { outBlock }
        set { outBlock = newValue }
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        { [weak self] _, timestamp, _, _, _, _, _ in
            guard let self else { return noErr }
            self.lock.lock()
            let pending = self.armed
            self.armed = nil
            if pending != nil { self.emittedFlag = true }
            let output = self.outBlock
            self.lock.unlock()
            if let pending, let output {
                let bytes: [UInt8] = [0x99, pending.note, pending.velocity]
                _ = bytes.withUnsafeBufferPointer { ptr in
                    output(AUEventSampleTime(timestamp.pointee.mSampleTime), 0, 3, ptr.baseAddress!)
                }
            }
            return noErr
        }
    }
}
