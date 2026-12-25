//! **Finger Sampler 50 のモデル層**（design/16 §Finger Sampler 50）。
//!
//! AU（`LadyMultiSampler`）から切り離した純粋な値:
//! - `FgdpPadID` — FGDP-50 の 26 パッド（上部 `A1–A8` + 下部 18）と P01 既定ノート
//! - `MultiZone` — 永続化する Zone（スライスは**秒**で持つ。フレームはレートが決まってから導く）
//! - `MultiSamplerDocument` — `fullState` に入れる JSON
//! - `FgdpLocalControl` — `Bn 7A 00/7F` の純粋フレーム
//! - `MultiStarterKit` — 外部 WAV なしで鳴る、メモリ上で合成するドラムキット
//! - `MultiSamplerWAV` — 再サンプリング / Bounce の書き出し

import AVFoundation
import Foundation
import os

// MARK: - FGDP-50 の 26 パッド

/// FGDP-50 の論理パッド（docs/fgdp-50 §ug p.21）。並びは Pad Learn の順（上から）。
///
/// ⚠️ 下部は 18 個: `C1 H1 H2 H3 C2` / `R1 S1 R2` / `T1 T2 T3 S2 T4 T5 T6` / `M1 K M2`。
enum FgdpPadID: String, CaseIterable, Codable, Sendable, Identifiable {
    case a1 = "A1", a2 = "A2", a3 = "A3", a4 = "A4", a5 = "A5", a6 = "A6", a7 = "A7", a8 = "A8"
    case c1 = "C1", h1 = "H1", h2 = "H2", h3 = "H3", c2 = "C2"
    case r1 = "R1", s1 = "S1", r2 = "R2"
    case t1 = "T1", t2 = "T2", t3 = "T3", s2 = "S2", t4 = "T4", t5 = "T5", t6 = "T6"
    case m1 = "M1", k = "K", m2 = "M2"

    var id: String { rawValue }

    /// 上部スクエア `A1–A8`（FLOW モードでは SP-303 の操作子）
    var isTopRow: Bool { rawValue.hasPrefix("A") }

    static let topRow: [FgdpPadID] = [.a1, .a2, .a3, .a4, .a5, .a6, .a7, .a8]
    static let lowerPads: [FgdpPadID] = allCases.filter { !$0.isTopRow }

    /// トリガー **P07 Normal Rx**（26 パッド完全独立連番 `36...61`）の実測ノート。
    ///
    /// Ladyland の標準プロファイル（Kit = 素の `P01 Maple` + Trigger = `P07 Normal Rx`）。
    /// 2026-12-25 実機ログ（`debug.log`）で全 26 パッド採取済み。
    var defaultNote: UInt8 {
        switch self {
        case .m1: 36
        case .k: 37
        case .m2: 38
        case .t1: 39
        case .t2: 40
        case .t3: 41
        case .s2: 42
        case .t4: 43
        case .t5: 44
        case .t6: 45
        case .r1: 46
        case .s1: 47
        case .r2: 48
        case .c1: 49
        case .h1: 50
        case .h2: 51
        case .h3: 52
        case .c2: 53
        case .a1: 54
        case .a2: 55
        case .a3: 56
        case .a4: 57
        case .a5: 58
        case .a6: 59
        case .a7: 60
        case .a8: 61
        }
    }

    /// FLOW モードでの `A1–A8` の役割表示
    var flowTitle: String? {
        switch self {
        case .a1: "SOURCE"
        case .a2: "MARK"
        case .a3: "RESAMPLE"
        case .a4: "ORBIT REC"
        case .a5: "ERASE"
        case .a6: "QUANTIZE"
        case .a7: "CYCLE"
        case .a8: "PLAY"
        default: nil
        }
    }
}

/// パッド ↔ ノートの対応（Pad Learn で書き換わる）
struct FgdpPadMap: Equatable, Codable, Sendable {
    private(set) var notes: [FgdpPadID: UInt8]

    /// Ladyland 標準: **P07 Normal Rx**（26 パッド完全独立連番 `36...61`）
    static let p07 = FgdpPadMap(notes: Dictionary(uniqueKeysWithValues: FgdpPadID.allCases.map { ($0, $0.defaultNote) }))

    /// 実機 **P01 Normal Tx**（22 音 GM Drum Map、左右対称 4 組が同一ノートを共有）。
    /// 2026-12-25 実機ログ採取済み: `H1=H3=42`, `T1=T6=43`, `T2=T5=47`, `T3=T4=48`。
    static let p01NormalTx = FgdpPadMap(notes: [
        .a1: 60, .a2: 61, .a3: 62, .a4: 63, .a5: 64, .a6: 65, .a7: 66, .a8: 67,
        .c1: 57, .h1: 42, .h2: 46, .h3: 42, .c2: 49,
        .r1: 53, .s1: 38, .r2: 51,
        .t1: 43, .t2: 47, .t3: 48, .s2: 40, .t4: 48, .t5: 47, .t6: 43,
        .m1: 37, .k: 36, .m2: 55,
    ])

    /// PR #113 以前（実機測定前）の旧既定推定ノート表（実機のどの Trigger にも存在しない `A1..A8 = 64..71`）。
    /// 旧 Workspace / スナップショット復元時に一致した場合は自動で `p07` へマイグレーションする。
    static let legacyPre113Guessed = FgdpPadMap(notes: [
        .a1: 64, .a2: 65, .a3: 66, .a4: 67, .a5: 68, .a6: 69, .a7: 70, .a8: 71,
        .c1: 49, .h1: 42, .h2: 46, .h3: 44, .c2: 57,
        .r1: 51, .s1: 38, .r2: 53,
        .t1: 50, .t2: 48, .t3: 47, .s2: 40, .t4: 45, .t5: 43, .t6: 41,
        .m1: 37, .k: 36, .m2: 39,
    ])

    func note(for pad: FgdpPadID) -> UInt8 { notes[pad] ?? pad.defaultNote }

    func pad(forNote note: UInt8) -> FgdpPadID? {
        // 並び順で引く（同じノートが重複した場合も結果が決まる）
        FgdpPadID.allCases.first { notes[$0] == note }
    }

    /// 学習: このパッドにノートを割り当てる。同じノートを持っていた別パッドとは
    /// **入れ替える**（途中でやめても、同じノートのパッドが 2 つにならない）
    mutating func learn(_ pad: FgdpPadID, note: UInt8) {
        let previous = self.note(for: pad)
        for other in FgdpPadID.allCases where other != pad && self.note(for: other) == note {
            notes[other] = previous
        }
        notes[pad] = note
    }

    func encodedNotes() -> [String: Int] {
        Dictionary(uniqueKeysWithValues: notes.map { ($0.key.rawValue, Int($0.value)) })
    }

    init(notes: [FgdpPadID: UInt8]) { self.notes = notes }

    init(encoded: [String: Int]) {
        var notes: [FgdpPadID: UInt8] = [:]
        for (key, value) in encoded {
            guard let pad = FgdpPadID(rawValue: key), (0...127).contains(value) else { continue }
            notes[pad] = UInt8(value)
        }
        self.notes = notes
    }
}

/// FGDP-50 素の `P01 Maple` が持つ `LinkGroup`（`A1→H1`, `A4→S1`, `A7→A2`）の同時送信ゴースト抑止フィルタ。
/// `MIDIRouter.routeFingerDrum`（FGDP-50 専用入口）で `FLOW` / `PLAY` 共通に適用し、
/// 上段 `A1–A8` 打鍵直後 8ms 以内・同一ベロシティで届いた別ノート（と対の Note Off）だけを除外する。
/// 下部 18 パッド同士の同時和音（`K + S1` 等）や他機材（Keystage / LPD8）は一切抑止しない。
struct FgdpLinkGroupFilter: Sendable {
    static let windowSeconds: TimeInterval = 0.008

    private var lastTopRowHit: (note: UInt8, time: TimeInterval, velocity: UInt8)?
    private var suppressedNoteOns: [Int: Int] = [:]

    mutating func reset() {
        lastTopRowHit = nil
        suppressedNoteOns.removeAll()
    }

    mutating func shouldSuppress(
        status: UInt8,
        note: UInt8,
        velocity: UInt8,
        time: TimeInterval,
        isTopRow: Bool,
        pairNoteOffs: Bool = true
    ) -> Bool {
        guard note < 128 else { return false }
        let kind = status & 0xF0
        if kind == 0xB0 && (note == 120 || note == 123) {
            reset()
            return false
        }
        let isNoteOn = kind == 0x90 && velocity > 0
        let isNoteOff = kind == 0x80 || (kind == 0x90 && velocity == 0)
        let key = (Int(status & 0x0F) << 8) | Int(note)
        if isNoteOn {
            if let last = lastTopRowHit,
               last.note != note,
               last.velocity == velocity,
               time >= last.time,
               time - last.time <= Self.windowSeconds {
                if pairNoteOffs {
                    suppressedNoteOns[key, default: 0] += 1
                }
                return true
            }
            if isTopRow {
                lastTopRowHit = (note: note, time: time, velocity: velocity)
            }
            return false
        }
        if pairNoteOffs, isNoteOff, let count = suppressedNoteOns[key], count > 0 {
            if count == 1 {
                suppressedNoteOns.removeValue(forKey: key)
            } else {
                suppressedNoteOns[key] = count - 1
            }
            return true
        }
        return false
    }
}

// MARK: - Zone

enum MultiTriggerMode: Int, Codable, CaseIterable, Sendable {
    case oneShot = 0, gate = 1, loop = 2

    var title: String {
        switch self {
        case .oneShot: "One Shot"
        case .gate: "Gate"
        case .loop: "Loop"
        }
    }
}

enum PolyATTarget: Int, Codable, CaseIterable, Sendable {
    case off = 0, cymbalDamp = 1, filterCutoff = 2, pitchBend = 3

    var title: String {
        switch self {
        case .off: "Off"
        case .cymbalDamp: "Cymbal Damp"
        case .filterCutoff: "Filter"
        case .pitchBend: "Pitch"
        }
    }
}

/// 永続化する 1 ゾーン。スライス位置は**秒**（エンジンレートに依らない）
struct MultiZone: Equatable, Codable, Sendable {
    var pad: FgdpPadID?
    var keyLow = 60, keyHigh = 60, rootKey = 60
    var velLow = 1, velHigh = 127
    /// 0 = 固定ピッチ（ドラム）、1 = クロマチック
    var pitchKeyTrack = 0.0
    /// 共有ソースのキー（`MultiSourceKey`）。nil = 無音
    var sourceKey: String?
    var sliceStart = 0.0
    /// nil = ソースの終わりまで
    var sliceEnd: Double?
    var loopStart: Double?
    var loopEnd: Double?
    var fadeMs = 3.0
    var startFineMs = 0.0
    var endFineMs = 0.0
    var triggerMode: MultiTriggerMode = .oneShot
    var chokeGroup = 0
    var gain = 1.0
    var pan = 0.0
    var pitchSemitones = 0.0
    var fineCents = 0.0
    var attack = 0.0005
    /// OneShot では Decay = 全体の減衰時間。`decayOff` 以上で「減衰なし」
    var decay = MultiZone.decayOff
    var sustain = 1.0
    var release = 0.08
    var cutoff = 20000.0
    var resonance = 0.0
    var drive = 0.0
    var atTarget: PolyATTarget = .off
    /// 将来の Time-Stretch 枠（Hermite 経路では保持のみ）
    var stretchRatio = 1.0

    static let decayOff = 10.0

    /// パッド 1 つぶんのゾーン（固定ピッチ・そのパッドのノートだけで鳴る）
    static func pad(_ pad: FgdpPadID, note: UInt8, sourceKey: String?) -> MultiZone {
        var zone = MultiZone()
        zone.pad = pad
        zone.keyLow = Int(note); zone.keyHigh = Int(note); zone.rootKey = Int(note)
        zone.sourceKey = sourceKey
        return zone
    }

    /// 音作りを中立へ戻す（Bounce で焼き込んだ後に二重がけしないため）
    mutating func resetToneToNeutral() {
        sliceStart = 0; sliceEnd = nil; loopStart = nil; loopEnd = nil
        startFineMs = 0; endFineMs = 0
        pitchSemitones = 0; fineCents = 0; pitchKeyTrack = 0
        cutoff = 20000; resonance = 0; drive = 0
        attack = 0.0005; decay = Self.decayOff; sustain = 1; release = 0.08
        gain = 1; pan = 0; stretchRatio = 1
        triggerMode = .oneShot
    }

    // MARK: CTRL つまみ 8 本（AUParameterTree のアドレス順 = LLMSFocus*）

    enum Knob: Int, CaseIterable, Sendable {
        case startFine = 0, endFine, pitch, cutoff, resonance, drive, decay, level

        var identifier: String {
            switch self {
            case .startFine: "startFine"
            case .endFine: "endFine"
            case .pitch: "pitch"
            case .cutoff: "cutoff"
            case .resonance: "resonance"
            case .drive: "drive"
            case .decay: "decay"
            case .level: "level"
            }
        }

        var title: String {
            switch self {
            case .startFine: "Start Fine"
            case .endFine: "End Fine"
            case .pitch: "Pitch"
            case .cutoff: "Filter Cutoff"
            case .resonance: "Resonance"
            case .drive: "Drive"
            case .decay: "Decay"
            case .level: "Level"
            }
        }

        var range: ClosedRange<Float> {
            switch self {
            case .startFine, .endFine: -250...250
            case .pitch: -24...24
            case .cutoff: 20...20000
            case .resonance, .drive: 0...1
            case .decay: 0.01...Float(MultiZone.decayOff)
            case .level: 0...2
            }
        }

        var unit: AudioUnitParameterUnit {
            switch self {
            case .startFine, .endFine: .milliseconds
            case .pitch: .relativeSemiTones
            case .cutoff: .hertz
            case .resonance, .drive: .generic
            case .decay: .seconds
            case .level: .linearGain
            }
        }
    }

    func value(_ knob: Knob) -> Double {
        switch knob {
        case .startFine: startFineMs
        case .endFine: endFineMs
        case .pitch: pitchSemitones
        case .cutoff: cutoff
        case .resonance: resonance
        case .drive: drive
        case .decay: decay
        case .level: gain
        }
    }

    mutating func set(_ knob: Knob, _ value: Double) {
        let range = knob.range
        let clamped = min(max(value, Double(range.lowerBound)), Double(range.upperBound))
        switch knob {
        case .startFine: startFineMs = clamped
        case .endFine: endFineMs = clamped
        case .pitch: pitchSemitones = clamped
        case .cutoff: cutoff = clamped
        case .resonance: resonance = clamped
        case .drive: drive = clamped
        case .decay: decay = clamped
        case .level: gain = clamped
        }
    }
}

/// 共有ソースのキー。URL は `absoluteString`、内蔵キットは `starter:<名前>`
enum MultiSourceKey {
    static let starterPrefix = "starter:"
    static func starter(_ name: String) -> String { starterPrefix + name }
    static func file(_ url: URL) -> String { url.absoluteString }
    static func starterName(_ key: String) -> String? {
        key.hasPrefix(starterPrefix) ? String(key.dropFirst(starterPrefix.count)) : nil
    }
}

// MARK: - FLOW の補助状態（Slice B の Drum Pad Orbits が読む）

enum FlowQuantize: String, Codable, CaseIterable, Sendable {
    case off, sixteenth, sixteenthSwing

    var title: String {
        switch self {
        case .off: "Off"
        case .sixteenth: "1/16"
        case .sixteenthSwing: "1/16 Swing"
        }
    }

    var next: FlowQuantize {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

enum FlowCycle: String, Codable, CaseIterable, Sendable {
    case beat1, beats2, beats3, bar1, bars2, bars4

    var beats: Int {
        switch self {
        case .beat1: 1
        case .beats2: 2
        case .beats3: 3
        case .bar1: 4
        case .bars2: 8
        case .bars4: 16
        }
    }

    var title: String {
        switch self {
        case .beat1: "1b"
        case .beats2: "2b"
        case .beats3: "3b (Poly)"
        case .bar1: "1 Bar"
        case .bars2: "2 Bars"
        case .bars4: "4 Bars"
        }
    }

    var next: FlowCycle {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

enum SamplerSurfaceMode: String, Codable, Sendable {
    /// 下部 18 = 発音、上部 A1–A8 = SP-303 の操作子
    case flow
    /// 26 パッドすべて発音
    case play
}

// MARK: - 永続化

struct MultiSamplerDocument: Equatable, Codable, Sendable {
    var version = 1
    /// 共有ソースのキー（URL / starter:）。Zone はキーで参照する
    var sources: [String] = []
    var zones: [MultiZone] = []
    var padNotes: [String: Int] = FgdpPadMap.p07.encodedNotes()
    var mode: SamplerSurfaceMode = .flow
    /// 波形スライサーで見ているソース
    var sessionSource: String?
    /// 波形上の選択（秒）
    var selectionStart: Double?
    var selectionEnd: Double?
    var quantize: FlowQuantize = .off
    var cycle: FlowCycle = .bar1
    var focusedPad: FgdpPadID?
}

// MARK: - FGDP-50 Local Control

/// `Bn 7A vv`（CC 122）: `00` = Local Control Off（パッドと内蔵音源を切り離す）、`7F` = On。
///
/// 接続検出時に自動で Off を送り、アプリ終了時（`prepareForTermination()` の `midiUse.stop()` による lease 解放前）に On へ戻す。
/// 会場の退避路: `LADYLAND_FGDP_LOCAL_OFF=0` で自動送信を止める（手動トグルは常に有効）。
enum FgdpLocalControl {
    /// CoreMIDI の Destination 名（docs/fgdp-50 §1。`"FGDP"` は含まれない）
    static let destinationName = "Finger Drum Pad"
    /// 単一チャンネルで送るときの既定（0 始まり、Ch 10）
    static let defaultChannel: UInt8 = 9

    /// 自動 Local Control Off の退避路（既定 on。`LADYLAND_FGDP_LOCAL_OFF=0` で切る）
    static func isAutoOffEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment["LADYLAND_FGDP_LOCAL_OFF"] != "0"
    }

    static func frame(localOn: Bool, channel: UInt8 = defaultChannel) -> [UInt8] {
        [0xB0 | (channel & 0x0F), 0x7A, localOn ? 0x7F : 0x00]
    }

    /// Ch 1–16 それぞれの 3 バイト単一メッセージ列（`lnx` は 1 回の `sendMIDI` で 1 完全メッセージのみ受理）
    static func frames(localOn: Bool) -> [[UInt8]] {
        (0..<16).map { frame(localOn: localOn, channel: UInt8($0)) }
    }

    /// Ch 1–16 すべてへ（3 byte × 16 連結）。Mode Message は各パッドの Basic Ch で受けるので、
    /// 実機のチャンネル設定に依らず確実に効かせる（Ch 10 固定なのは Bank / PC だけ）
    static func allChannels(localOn: Bool) -> [UInt8] {
        frames(localOn: localOn).flatMap { $0 }
    }
}

// MARK: - 内蔵スターターキット（メモリ上で合成）

/// 外部 WAV なしで 26 パッドが鳴るドラムキット。**エンジンのレートで直接合成する**
/// （SRC を通さないので不変条件「バッファは常にエンジンレート」をそのまま満たす）。
/// 第三者のサンプルは一切使わない（`StarterDrumKit` と同じ方針）
enum MultiStarterKit {
    enum Voice: String, CaseIterable, Sendable {
        case kick, snare, snare2, rim, clap, closedHat, pedalHat, openHat
        case crash, crash2, ride, rideBell
        case tomHigh, tomHighMid, tomMid, tomLowMid, tomLow, tomFloor
        case cowbell, shaker, congaHigh, congaLow, tambourine, zap, sub, clap2

        var duration: Double {
            switch self {
            case .kick, .sub: 0.7
            case .snare, .snare2: 0.45
            case .rim: 0.15
            case .clap, .clap2: 0.4
            case .closedHat, .pedalHat: 0.12
            case .openHat: 0.8
            case .crash, .crash2: 2.2
            case .ride: 1.8
            case .rideBell: 1.2
            case .tomHigh, .tomHighMid, .tomMid, .tomLowMid, .tomLow, .tomFloor: 0.7
            case .cowbell: 0.35
            case .shaker, .tambourine: 0.25
            case .congaHigh, .congaLow: 0.4
            case .zap: 0.3
            }
        }
    }

    /// パッド → 音色・チョークグループ（Closed / Pedal / Open HH は 1 で互いに切る）
    static let layout: [(pad: FgdpPadID, voice: Voice, choke: Int)] = [
        (.a1, .cowbell, 0), (.a2, .clap2, 0), (.a3, .shaker, 0), (.a4, .tambourine, 0),
        (.a5, .congaHigh, 0), (.a6, .congaLow, 0), (.a7, .zap, 0), (.a8, .sub, 0),
        (.c1, .crash, 0), (.h1, .closedHat, 1), (.h2, .openHat, 1), (.h3, .pedalHat, 1), (.c2, .crash2, 0),
        (.r1, .ride, 0), (.s1, .snare, 0), (.r2, .rideBell, 0),
        (.t1, .tomHigh, 0), (.t2, .tomHighMid, 0), (.t3, .tomMid, 0), (.s2, .snare2, 0),
        (.t4, .tomLowMid, 0), (.t5, .tomLow, 0), (.t6, .tomFloor, 0),
        (.m1, .rim, 0), (.k, .kick, 0), (.m2, .clap, 0),
    ]

    static func render(_ voice: Voice, rate: Double) -> [Float] {
        let count = max(1, Int(voice.duration * rate))
        var out = [Float](repeating: 0, count: count)
        var seed = UInt32(0x4C444D53) &+ UInt32(Voice.allCases.firstIndex(of: voice)!) &* 7919
        var phase = 0.0, phase2 = 0.0
        var low = 0.0, band = 0.0
        let metal = [331.0, 487.0, 683.0, 937.0, 1237.0, 1711.0]
        func tom(_ base: Double, _ t: Double) -> Double {
            phase += 2 * .pi * (base + base * 0.8 * exp(-t * 30)) / rate
            return sin(phase) * exp(-t * 7)
        }
        func metallic(_ t: Double, scale: Double) -> Double {
            var sum = 0.0
            for f in metal { sum += sin(2 * .pi * f * scale * t) >= 0 ? 1 : -1 }
            return sum / Double(metal.count)
        }
        for i in 0..<count {
            let t = Double(i) / rate
            seed = 1664525 &* seed &+ 1013904223
            let noise = Double(seed) / Double(UInt32.max) * 2 - 1
            low += 0.12 * (noise - low)
            let high = noise - low
            band += 0.45 * (high - band)
            var value = 0.0
            switch voice {
            case .kick:
                phase += 2 * .pi * (46 + 125 * exp(-t * 42)) / rate
                value = sin(phase) * exp(-t * 7) + high * exp(-t * 250) * 0.15
            case .sub:
                phase += 2 * .pi * (38 + 40 * exp(-t * 20)) / rate
                value = sin(phase) * exp(-t * 4)
            case .snare, .snare2:
                let tight = voice == .snare2
                phase += 2 * .pi * ((tight ? 210 : 175) + 60 * exp(-t * 40)) / rate
                value = sin(phase) * exp(-t * 20) * 0.5 + band * exp(-t * (tight ? 24 : 14)) * 1.4
            case .rim:
                value = (sin(2 * .pi * 1780 * t) + 0.65 * sin(2 * .pi * 2970 * t)) * exp(-t * 65)
                    + band * exp(-t * 130) * 0.3
            case .clap, .clap2:
                var envelope = 0.0
                let onsets = voice == .clap ? [0.0, 0.011, 0.023, 0.036] : [0.0, 0.008, 0.017]
                for onset in onsets where t >= onset {
                    envelope += exp(-(t - onset) * (onset < onsets.last! ? 180 : 18))
                }
                value = band * envelope
            case .closedHat, .pedalHat, .openHat:
                let decay = voice == .closedHat ? 45.0 : (voice == .pedalHat ? 30.0 : 7.0)
                value = (high * 0.8 + metallic(t, scale: 1) * 0.35) * exp(-t * decay)
            case .crash, .crash2:
                value = (high * 0.7 + metallic(t, scale: voice == .crash ? 1.0 : 1.18) * 0.3) * exp(-t * 2.2)
                    + band * exp(-t * 15) * 0.4
            case .ride:
                value = (metallic(t, scale: 1.5) * 0.45 + high * 0.25) * exp(-t * 2.6)
            case .rideBell:
                value = (sin(2 * .pi * 1180 * t) + 0.6 * sin(2 * .pi * 1770 * t) + metallic(t, scale: 2) * 0.2)
                    * exp(-t * 4) * 0.6
            case .tomHigh: value = tom(220, t)
            case .tomHighMid: value = tom(180, t)
            case .tomMid: value = tom(150, t)
            case .tomLowMid: value = tom(120, t)
            case .tomLow: value = tom(98, t)
            case .tomFloor: value = tom(78, t)
            case .cowbell:
                phase += 2 * .pi * 587 / rate; phase2 += 2 * .pi * 845 / rate
                value = ((sin(phase) >= 0 ? 1 : -1) + (sin(phase2) >= 0 ? 1 : -1)) * 0.3 * exp(-t * 12)
            case .shaker:
                value = high * min(1, t / 0.02) * exp(-t * 22)
            case .tambourine:
                value = (high * 0.6 + metallic(t, scale: 3) * 0.4) * exp(-t * 16)
            case .congaHigh:
                phase += 2 * .pi * (330 + 40 * exp(-t * 60)) / rate
                value = sin(phase) * exp(-t * 11)
            case .congaLow:
                phase += 2 * .pi * (215 + 40 * exp(-t * 60)) / rate
                value = sin(phase) * exp(-t * 9)
            case .zap:
                phase += 2 * .pi * (120 + 2400 * exp(-t * 35)) / rate
                value = sin(phase) * exp(-t * 10)
            }
            let attack = min(1, t / 0.0004)
            let tail = min(1, (voice.duration - t) / 0.012)
            out[i] = Float(tanh(value * 1.2) * attack * tail)
        }
        let peak = max(0.001, out.reduce(0) { max($0, abs($1)) })
        let scale = 0.88 / peak
        for i in out.indices { out[i] *= scale }
        return out
    }
}

// MARK: - WAV

enum MultiSamplerWAV {
    enum Failure: Error { case format, buffer }

    /// `~/Music/Ladyland/Samples`（Workspace 導入前の Bounce / Resample の書き出し先）
    static var legacySamplesDirectory: URL {
        FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ladyland", isDirectory: true)
            .appendingPathComponent("Samples", isDirectory: true)
    }

    private static let workspaceSamples = OSAllocatedUnfairLock<URL?>(initialState: nil)

    /// 新しく生まれる Finger Sampler 50 の書き出し先 = アクティブ Workspace の
    /// `~/Music/Ladyland/Workspaces/<slug>/Samples/`（未設定なら旧 `Samples/`）。design/22
    static var defaultSamplesDirectory: URL {
        workspaceSamples.withLock { $0 } ?? legacySamplesDirectory
    }

    /// AppState が Workspace の切替ごとに差し込む（既にロード済みの個体は AppState が直接更新する）
    static func setWorkspaceSamplesDirectory(_ url: URL?) {
        workspaceSamples.withLock { $0 = url }
    }

    private static let workspaceSessions = OSAllocatedUnfairLock<URL?>(initialState: nil)

    /// 新しく生まれる Finger Sampler 50 のセッション置き場 = アクティブ Workspace の
    /// `~/Music/Ladyland/Workspaces/<slug>/Sessions/`（未設定なら `~/Music/Ladyland/Sessions`）。design/22
    static var defaultSessionsDirectory: URL {
        workspaceSessions.withLock { $0 }
            ?? WorkspacePaths.musicRoot.appendingPathComponent("Sessions", isDirectory: true)
    }

    static func setWorkspaceSessionsDirectory(_ url: URL?) {
        workspaceSessions.withLock { $0 = url }
    }

    /// `~/Music/Ladyland/Bounces`（Master WAV Bounce の保存先 = セッション録音の置き場）
    static var bouncesDirectory: URL {
        FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ladyland", isDirectory: true)
            .appendingPathComponent("Bounces", isDirectory: true)
    }

    /// 32bit float ステレオ WAV を書く
    static func write(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frames: Int,
                      rate: Double, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2) else {
            throw Failure.format
        }
        let file = try AVAudioFile(forWriting: url, settings: settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunk = 16384
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunk)),
              let channels = buffer.floatChannelData else { throw Failure.buffer }
        var offset = 0
        while offset < frames {
            let count = min(chunk, frames - offset)
            channels[0].update(from: left + offset, count: count)
            channels[1].update(from: right + offset, count: count)
            buffer.frameLength = AVAudioFrameCount(count)
            try file.write(from: buffer)
            offset += count
        }
    }

    /// 書き出し名（`<prefix> 2026-12-22 21.04.05.wav`）。同名があれば連番を付ける
    static func uniqueURL(in directory: URL, prefix: String, date: Date = Date()) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let base = "\(prefix) \(formatter.string(from: date))"
        var url = directory.appendingPathComponent(base).appendingPathExtension("wav")
        var index = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(base) \(index)").appendingPathExtension("wav")
            index += 1
        }
        return url
    }
}
