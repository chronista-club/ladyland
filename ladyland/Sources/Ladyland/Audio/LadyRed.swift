//! Lady Red（`'ldrd'`）— 4 Slot の 2-Osc 相互変調シンセ（design/16 §Lady Red）。
//!
//! 音は Rust 核（`ladyland/rust-dsp/`、C ABI は `LLRed.h`）、ここは AU の器・保存・Slot の投影を持つ。
//! パラメータの範囲と初期値は核が唯一の正（`LLRedInfo`）。

import AppKit
import AVFoundation
import BuiltinDSP
import CoreAudioKit
import SwiftUI

/// AU address（保存契約）。**番地は不変** — 足すときは末尾へ。0–7 が P1 の顔つまみ
enum LadyRedParameter: Int, CaseIterable, Sendable {
    case cutoff, resonance, filterEnvAmt, fmAmount, osc2Pitch, modAmount, bite95, fDecay
    case osc1Wave, osc1PW
    case osc2Wave, ratioMode, osc2Fine, osc2KbdTrack, oscMix, hardSync, ringMod, unison
    case modAttack, modDecay, modDest
    case lfoWave, lfoRate, lfoAmount, lfoDest
    case filterMode, keyTrack, velToFilter, distortion
    case fAttack, fSustain, fRelease
    case aAttack, aDecay, aSustain, aRelease
    case slotOctave, slotPan, slotLevel
    case wtTable, wtPos

    /// 保存キー（`fullState`）と AU identifier を兼ねる
    var id: String { String(describing: self) }
    var address: AUParameterAddress { AUParameterAddress(rawValue) }
    var isFace: Bool { rawValue < 8 }

    private static let infos = allCases.map { LLRedInfo(UInt32($0.rawValue)) }
    private var info: LLRedParameterInfo { Self.infos[rawValue] }
    var range: ClosedRange<Float> { info.minimum...info.maximum }
    var initial: Float { info.initial }
    var isLogarithmic: Bool { info.logarithmic != 0 }
    /// 段つき（Morph の対象外）
    var isDiscrete: Bool { info.discrete != 0 }
    /// 中央が 0 の両極パラメータ
    var isBipolar: Bool { range.lowerBound < 0 }

    func normalized(_ value: Float) -> Double { LLRedNormalize(UInt32(rawValue), Double(value)) }
    func physical(_ normalized: Double) -> Float { Float(LLRedDenormalize(UInt32(rawValue), normalized)) }

    var choices: [String]? {
        switch self {
        case .osc1Wave: ["Saw", "Pulse", "Triangle", "Sine", "Wavetable"]
        case .osc2Wave: ["Saw", "Pulse", "Triangle", "Sine", "Noise", "Wavetable"]
        case .ratioMode: ["Semitone", "Ratio"]
        case .osc2KbdTrack, .hardSync, .ringMod, .velToFilter: ["Off", "On"]
        case .unison: ["Off", "×2", "×4"]
        case .modDest: ["Osc 2 Pitch", "FM", "PW"]
        case .lfoWave: ["Triangle", "Saw", "Pulse", "S&H"]
        case .lfoDest: ["Pitch", "Filter", "PW", "FM"]
        case .filterMode: ["12dB LP", "24dB LP", "BP", "HP", "Notch"]
        case .slotOctave: ["-2", "-1", "0", "+1", "+2"]
        case .wtTable: ["Harmonic", "Formant", "Glass", "Bell", "Organ", "Fold", "Pulse Sweep", "Vocal"]
        default: nil
        }
    }
    var unit: AudioUnitParameterUnit {
        switch self {
        case _ where isDiscrete: .indexed
        case .cutoff, .lfoRate: .hertz
        case .fDecay, .modAttack, .modDecay, .fAttack, .fRelease, .aAttack, .aDecay, .aRelease: .seconds
        case .osc2Pitch: .relativeSemiTones
        case .osc2Fine: .cents
        case .slotPan: .pan
        case .slotLevel: .linearGain
        default: .generic
        }
    }
    var english: String { label(.en) }
    func label(_ language: AppLanguage) -> String {
        switch self {
        case .cutoff: language.text("Cutoff", "カットオフ", "Grenzfrequenz")
        case .resonance: language.text("Resonance", "レゾナンス", "Resonanz")
        case .filterEnvAmt: language.text("Filter Env", "フィルターEG", "Filterhüllkurve")
        case .fmAmount: language.text("FM Amt", "FM 量", "FM-Anteil")
        case .osc2Pitch: language.text("Osc 2 Pitch", "Osc 2 ピッチ", "Osz. 2 Tonhöhe")
        case .modAmount: language.text("Mod Env", "モジュレーションEG", "Mod-Hüllkurve")
        case .bite95: language.text("DAC Bite", "DAC バイト", "DAC-Biss")
        case .fDecay: language.text("Filter Decay", "フィルター減衰", "Filter-Abkling")
        case .osc1Wave: language.text("Osc 1 Wave", "Osc 1 波形", "Osz. 1 Welle")
        case .osc1PW: language.text("Osc 1 PW", "Osc 1 パルス幅", "Osz. 1 Pulsbreite")
        case .osc2Wave: language.text("Osc 2 Wave", "Osc 2 波形", "Osz. 2 Welle")
        case .ratioMode: language.text("Ratio Mode", "倍音比モード", "Verhältnis-Modus")
        case .osc2Fine: language.text("Osc 2 Fine", "Osc 2 微調整", "Osz. 2 Fein")
        case .osc2KbdTrack: language.text("Osc 2 Key Track", "Osc 2 鍵盤追従", "Osz. 2 Tastatur")
        case .oscMix: language.text("Osc Mix", "Osc ミックス", "Osz.-Mix")
        case .hardSync: language.text("Hard Sync", "ハードシンク", "Hard Sync")
        case .ringMod: language.text("Ring Mod", "リングモジュレーション", "Ringmodulation")
        case .unison: language.text("Unison", "ユニゾン", "Unisono")
        case .modAttack: language.text("Mod Attack", "Mod アタック", "Mod-Einschwing")
        case .modDecay: language.text("Mod Decay", "Mod 減衰", "Mod-Abkling")
        case .modDest: language.text("Mod Dest", "Mod 行き先", "Mod-Ziel")
        case .lfoWave: language.text("LFO Wave", "LFO 波形", "LFO-Welle")
        case .lfoRate: language.text("LFO Rate", "LFO 速度", "LFO-Tempo")
        case .lfoAmount: language.text("LFO Amount", "LFO 量", "LFO-Anteil")
        case .lfoDest: language.text("LFO Dest", "LFO 行き先", "LFO-Ziel")
        case .filterMode: language.text("Filter Mode", "フィルター種別", "Filtertyp")
        case .keyTrack: language.text("Key Track", "キートラック", "Tastaturtracking")
        case .velToFilter: language.text("Velo → Filter", "ベロシティ→フィルター", "Velocity → Filter")
        case .distortion: language.text("Distortion", "ディストーション", "Verzerrung")
        case .fAttack: language.text("Filter Attack", "フィルターアタック", "Filter-Einschwing")
        case .fSustain: language.text("Filter Sustain", "フィルターサステイン", "Filter-Haltepegel")
        case .fRelease: language.text("Filter Release", "フィルターリリース", "Filter-Ausklang")
        case .aAttack: language.text("Amp Attack", "アンプアタック", "Amp-Einschwing")
        case .aDecay: language.text("Amp Decay", "アンプ減衰", "Amp-Abkling")
        case .aSustain: language.text("Amp Sustain", "アンプサステイン", "Amp-Haltepegel")
        case .aRelease: language.text("Amp Release", "アンプリリース", "Amp-Ausklang")
        case .slotOctave: language.text("Slot Octave", "スロットオクターブ", "Slot-Oktave")
        case .slotPan: language.text("Slot Pan", "スロットパン", "Slot-Panorama")
        case .slotLevel: language.text("Slot Level", "スロット音量", "Slot-Pegel")
        case .wtTable: language.text("Wavetable", "ウェーブテーブル", "Wavetable")
        case .wtPos: language.text("Wavetable Position", "ウェーブテーブル位置", "Wavetable-Position")
        }
    }
}

enum LadyRedMorphSource: Int, CaseIterable, Sendable {
    case wheel, aftertouch, velocity
    /// 保存キー
    var id: String { String(describing: self) }
}

/// Slot 1 枚ぶんの音色（ファクトリープリセットと `fullState` の共通の形）
struct LadyRedPatch: Equatable {
    var enabled = true
    var label: String
    var values: [LadyRedParameter: Float] = [:]
    var morph: [LadyRedMorphSource: [LadyRedParameter: Float]] = [:]

    static func empty(_ slot: Int) -> Self { .init(enabled: false, label: "Slot \(["A", "B", "C", "D"][slot])") }
}

struct LadyRedPreset {
    let name: String
    let slots: [LadyRedPatch]

    /// 足りない Slot は無効の初期音色で埋める
    func patch(_ slot: Int) -> LadyRedPatch { slots.indices.contains(slot) ? slots[slot] : .empty(slot) }

    static let factory: [Self] = [
        .init(name: "Crimson Brass Stack", slots: [
            .init(label: "Saw Brass", values: [
                .cutoff: 900, .resonance: 0.22, .filterEnvAmt: 0.4, .bite95: 0.35, .fDecay: 0.42, .osc2Fine: 9,
                .unison: 1, .fAttack: 0.018, .fSustain: 0.45, .fRelease: 0.22, .aAttack: 0.004, .aDecay: 0.6,
                .aSustain: 0.85, .aRelease: 0.2, .distortion: 0.12, .slotLevel: 0.82,
            ], morph: [.wheel: [.cutoff: 0.28, .resonance: 0.12, .bite95: 0.3], .aftertouch: [.cutoff: 0.16],
                       .velocity: [.filterEnvAmt: 0.08]]),
            .init(label: "3.0× FM Attack", values: [
                .cutoff: 5200, .resonance: 0.08, .filterEnvAmt: 0.1, .fmAmount: 0.3, .osc2Pitch: -3.4, .modAmount: 0.45,
                .bite95: 0.2, .osc1Wave: 3, .osc2Wave: 3, .ratioMode: 1, .osc2Fine: 2, .oscMix: 0.12, .modDecay: 0.14,
                .modDest: 1, .filterMode: 0, .aAttack: 0.0008, .aDecay: 0.32, .aSustain: 0.12, .aRelease: 0.16, .slotLevel: 0.6,
            ], morph: [.wheel: [.fmAmount: 0.35], .velocity: [.modAmount: 0.15]]),
            .init(label: "Sub Pulse", values: [
                .cutoff: 520, .resonance: 0.1, .filterEnvAmt: 0.15, .bite95: 0.1, .osc1Wave: 1, .osc1PW: 0.5, .oscMix: 0,
                .aAttack: 0.004, .aSustain: 0.85, .aRelease: 0.18, .slotOctave: -1, .slotLevel: 0.6,
            ], morph: [.wheel: [.cutoff: 0.12]]),
        ]),
        .init(name: "Screaming Hard Sync Lead", slots: [
            .init(label: "Sync Lead", values: [
                .cutoff: 4200, .resonance: 0.3, .filterEnvAmt: 0.18, .osc2Pitch: 7, .modAmount: 0.42, .bite95: 0.3,
                .fDecay: 0.5, .oscMix: 0.85, .hardSync: 1, .unison: 2, .modDecay: 0.45, .lfoRate: 5.6, .distortion: 0.3,
                .fSustain: 0.6, .aAttack: 0.001, .aSustain: 0.9, .aRelease: 0.16, .slotLevel: 0.9,
            ], morph: [.wheel: [.osc2Pitch: 0.32, .resonance: 0.35], .aftertouch: [.lfoAmount: 0.22, .cutoff: 0.12]]),
        ]),
        .init(name: "Dirty Colored-Noise FM Brass", slots: [
            .init(label: "Noise FM Brass", values: [
                .cutoff: 1100, .resonance: 0.25, .filterEnvAmt: 0.34, .fmAmount: 0.16, .modAmount: 0.3, .bite95: 0.6,
                .fDecay: 0.38, .osc2Wave: 4, .osc2Fine: -14, .oscMix: 0.06, .unison: 1, .modDecay: 0.16, .modDest: 1,
                .fAttack: 0.012, .fSustain: 0.5, .aAttack: 0.003, .aSustain: 0.85, .aRelease: 0.18, .distortion: 0.35,
                .slotLevel: 0.9,
            ], morph: [.wheel: [.fmAmount: 0.4, .cutoff: 0.3], .aftertouch: [.fmAmount: 0.25]]),
        ]),
        .init(name: "Glass Ratio Bell & Pad", slots: [
            .init(label: "3.5× FM Bell", values: [
                .cutoff: 9000, .resonance: 0.05, .filterEnvAmt: 0, .fmAmount: 0.12, .osc2Pitch: 0, .modAmount: 0.42,
                .bite95: 0.05, .osc1Wave: 3, .osc2Wave: 3, .ratioMode: 1, .osc2Fine: 3, .oscMix: 0.1, .unison: 1,
                .modDecay: 0.9, .modDest: 1, .filterMode: 0, .aAttack: 0.0008, .aDecay: 2.4, .aSustain: 0, .aRelease: 1.4,
                .slotLevel: 0.92,
            ], morph: [.aftertouch: [.fmAmount: 0.4, .slotLevel: 0.08], .velocity: [.modAmount: 0.12]]),
            .init(label: "Warm Fifth Pad", values: [
                .cutoff: 750, .resonance: 0.15, .filterEnvAmt: 0.16, .osc2Pitch: 7, .bite95: 0, .fDecay: 1.8, .osc1Wave: 0,
                .osc2Wave: 1, .osc2Fine: 5, .oscMix: 0.38, .unison: 2, .lfoRate: 0.35, .lfoAmount: 0.12, .lfoDest: 1,
                .fAttack: 0.5, .fSustain: 0.6, .fRelease: 1.2, .aAttack: 0.35, .aSustain: 0.85, .aRelease: 1.3, .slotLevel: 0.66,
            ], morph: [.wheel: [.cutoff: 0.25], .aftertouch: [.cutoff: 0.3]]),
        ]),
        .init(name: "Razor 24dB Acid Pluck Bass", slots: [
            .init(label: "Acid Pluck", values: [
                .cutoff: 190, .resonance: 0.78, .filterEnvAmt: 0.62, .bite95: 0.3, .fDecay: 0.2, .osc1Wave: 0, .osc2Wave: 1,
                .osc2Fine: 4, .oscMix: 0.35, .filterMode: 1, .velToFilter: 1, .distortion: 0.5, .fAttack: 0.0005,
                .fSustain: 0.05, .fRelease: 0.1, .aAttack: 0.0005, .aDecay: 0.5, .aSustain: 0.45, .aRelease: 0.08,
                .slotOctave: -1, .slotLevel: 0.88,
            ], morph: [.wheel: [.cutoff: 0.25, .fDecay: 0.2, .distortion: 0.3], .aftertouch: [.cutoff: 0.2]]),
        ]),
        .init(name: "Four-Layer Super Stack", slots: [
            .init(label: "Super Saw", values: [
                .cutoff: 3600, .resonance: 0.12, .filterEnvAmt: 0.2, .bite95: 0.2, .osc2Fine: 11, .unison: 2, .fDecay: 0.7,
                .fSustain: 0.6, .aAttack: 0.006, .aSustain: 0.9, .aRelease: 0.45, .slotLevel: 0.76,
            ], morph: [.wheel: [.cutoff: 0.22], .aftertouch: [.cutoff: 0.1]]),
            .init(label: "Octave Pulse", values: [
                .cutoff: 4200, .resonance: 0.15, .filterEnvAmt: 0.15, .bite95: 0.25, .osc1Wave: 1, .osc1PW: 0.32, .osc2Fine: -8,
                .unison: 1, .lfoRate: 0.6, .lfoAmount: 0.35, .lfoDest: 2, .aAttack: 0.01, .aRelease: 0.5, .slotOctave: 1,
                .slotPan: 0.25, .slotLevel: 0.5,
            ], morph: [.wheel: [.slotLevel: 0.2]]),
            .init(label: "Sub", values: [
                .cutoff: 420, .resonance: 0.05, .filterEnvAmt: 0.1, .bite95: 0, .osc1Wave: 1, .osc2Wave: 3, .osc2Fine: 0,
                .oscMix: 0.5, .aAttack: 0.004, .aSustain: 0.9, .aRelease: 0.3, .slotOctave: -1, .slotLevel: 0.55,
            ]),
            .init(label: "Glass Air", values: [
                .cutoff: 6500, .resonance: 0.1, .filterEnvAmt: 0, .fmAmount: 0.2, .osc2Pitch: 3.4, .bite95: 0.1, .osc1Wave: 3,
                .osc2Wave: 3, .ratioMode: 1, .osc2Fine: 4, .oscMix: 0.2, .unison: 1, .filterMode: 0, .aAttack: 0.12,
                .aSustain: 0.75, .aRelease: 0.9, .slotPan: -0.25, .slotLevel: 0.5,
            ], morph: [.wheel: [.fmAmount: 0.3], .aftertouch: [.fmAmount: 0.3]]),
        ]),
        .init(name: "Formant Choir Stack", slots: [
            .init(label: "Vowel Choir", values: [
                .cutoff: 7500, .resonance: 0.05, .filterEnvAmt: 0.06, .bite95: 0.05, .osc1Wave: 4, .osc2Wave: 5, .osc2Fine: 8,
                .wtTable: 7, .wtPos: 0.08, .unison: 2, .lfoRate: 0.3, .lfoAmount: 0.14, .lfoDest: 2, .filterMode: 0,
                .aAttack: 0.09, .aSustain: 0.9, .aRelease: 0.7, .slotLevel: 0.86,
            ], morph: [.wheel: [.wtPos: 0.85], .aftertouch: [.cutoff: 0.12]]),
            .init(label: "Warm Saw Bed", values: [
                .cutoff: 950, .resonance: 0.1, .filterEnvAmt: 0.12, .bite95: 0, .osc2Fine: 10, .unison: 1, .fDecay: 1.2,
                .fSustain: 0.6, .aAttack: 0.12, .aSustain: 0.85, .aRelease: 0.8, .slotLevel: 0.62,
            ], morph: [.wheel: [.cutoff: 0.2]]),
            .init(label: "Formant Air", values: [
                .cutoff: 9000, .resonance: 0.05, .filterEnvAmt: 0, .bite95: 0, .osc1Wave: 4, .oscMix: 0, .wtTable: 1,
                .wtPos: 0.3, .unison: 1, .filterMode: 0, .aAttack: 0.2, .aSustain: 0.8, .aRelease: 0.9, .slotOctave: 1,
                .slotLevel: 0.42,
            ], morph: [.wheel: [.wtPos: 0.5]]),
        ]),
        .init(name: "Glass Wave Horizon", slots: [
            .init(label: "Glass Ratio FM", values: [
                .cutoff: 11000, .resonance: 0.05, .filterEnvAmt: 0, .fmAmount: 0.06, .osc2Pitch: -3.4, .modAmount: 0.2,
                .bite95: 0, .osc1Wave: 4, .osc2Wave: 3, .ratioMode: 1, .osc2Fine: 3, .oscMix: 0.12, .wtTable: 2, .wtPos: 0.12,
                .unison: 1, .modDecay: 0.7, .modDest: 1, .filterMode: 0, .aAttack: 0.002, .aDecay: 2.6, .aSustain: 0.35,
                .aRelease: 1.4, .slotLevel: 0.86,
            ], morph: [.aftertouch: [.wtPos: 0.7], .velocity: [.modAmount: 0.1]]),
            .init(label: "Bell Horizon", values: [
                .cutoff: 5200, .resonance: 0.08, .filterEnvAmt: 0.05, .bite95: 0, .osc1Wave: 4, .osc2Wave: 5, .osc2Fine: 7,
                .wtTable: 3, .wtPos: 0.1, .unison: 2, .lfoRate: 0.22, .lfoAmount: 0.2, .lfoDest: 2, .filterMode: 0,
                .aAttack: 0.35, .aSustain: 0.85, .aRelease: 1.6, .slotLevel: 0.66,
            ], morph: [.wheel: [.wtPos: 0.6], .aftertouch: [.wtPos: 0.4]]),
        ]),
        // Jazz / Hip-Hop / Indie / Rock — 生音バンドに馴染む 8 音色（計 16）
        .init(name: "Suitcase Tine EP", slots: [
            .init(label: "Bell Tine", values: [
                .cutoff: 4800, .resonance: 0.06, .filterEnvAmt: 0.14, .fmAmount: 0.14, .osc2Pitch: 3.4, .modAmount: 0.36,
                .bite95: 0.08, .fDecay: 0.55, .osc1Wave: 3, .osc2Wave: 3, .ratioMode: 1, .osc2Fine: 2, .oscMix: 0.08,
                .modDecay: 0.22, .modDest: 1, .filterMode: 0, .velToFilter: 1, .fAttack: 0.001, .fSustain: 0.25,
                .aAttack: 0.001, .aDecay: 2.2, .aSustain: 0.12, .aRelease: 0.38, .slotLevel: 0.9,
            ], morph: [.wheel: [.distortion: 0.28, .cutoff: 0.18], .aftertouch: [.fmAmount: 0.2],
                       .velocity: [.modAmount: 0.2]]),
            .init(label: "Warm Body", values: [
                .cutoff: 1200, .resonance: 0.08, .filterEnvAmt: 0.12, .bite95: 0.05, .fDecay: 0.9, .osc1Wave: 2,
                .osc2Wave: 3, .osc2Fine: 3, .oscMix: 0.45, .lfoRate: 4.2, .lfoAmount: 0.05, .lfoDest: 1,
                .filterMode: 0, .aAttack: 0.003, .aDecay: 2.4, .aSustain: 0.22, .aRelease: 0.42, .slotLevel: 0.68,
            ], morph: [.wheel: [.lfoAmount: 0.22, .cutoff: 0.15]]),
        ]),
        .init(name: "Dusty Boom-Bap Keys", slots: [
            .init(label: "Lo-Fi Felt", values: [
                .cutoff: 1350, .resonance: 0.12, .filterEnvAmt: 0.2, .bite95: 0.55, .fDecay: 0.45, .osc1Wave: 4,
                .osc2Wave: 2, .osc2Fine: 9, .oscMix: 0.42, .wtTable: 4, .wtPos: 0.24, .unison: 1, .lfoRate: 0.45,
                .lfoAmount: 0.025, .lfoDest: 0, .filterMode: 1, .velToFilter: 1, .distortion: 0.18, .fAttack: 0.004,
                .fSustain: 0.35, .aAttack: 0.008, .aDecay: 1.5, .aSustain: 0.38, .aRelease: 0.48, .slotLevel: 0.88,
            ], morph: [.wheel: [.wtPos: 0.45, .bite95: 0.3, .cutoff: 0.24], .aftertouch: [.lfoAmount: 0.08]]),
            .init(label: "Tape Sub", values: [
                .cutoff: 520, .resonance: 0.06, .filterEnvAmt: 0.08, .bite95: 0.25, .osc1Wave: 2, .osc2Wave: 3,
                .oscMix: 0.5, .filterMode: 0, .aAttack: 0.014, .aDecay: 1.8, .aSustain: 0.4, .aRelease: 0.55,
                .slotOctave: -1, .slotLevel: 0.52,
            ]),
        ]),
        .init(name: "Funky Clav Bite", slots: [
            .init(label: "Clav Snap", values: [
                .cutoff: 950, .resonance: 0.32, .filterEnvAmt: 0.52, .bite95: 0.25, .fDecay: 0.19, .osc1Wave: 1,
                .osc1PW: 0.14, .osc2Wave: 5, .osc2Fine: 3, .oscMix: 0.42, .wtTable: 5, .wtPos: 0.35, .filterMode: 0,
                .velToFilter: 1, .distortion: 0.28, .fAttack: 0.0005, .fSustain: 0.08, .fRelease: 0.08,
                .aAttack: 0.0005, .aDecay: 0.55, .aSustain: 0.12, .aRelease: 0.08, .slotLevel: 0.92,
            ], morph: [.wheel: [.cutoff: 0.36, .resonance: 0.3, .wtPos: 0.4], .velocity: [.filterEnvAmt: 0.15]]),
            .init(label: "Pick Transient", values: [
                .cutoff: 5400, .resonance: 0.1, .filterEnvAmt: 0, .fmAmount: 0.24, .osc2Pitch: -3.4, .modAmount: 0.4,
                .bite95: 0.2, .osc1Wave: 3, .osc2Wave: 3, .ratioMode: 1, .oscMix: 0.15, .modDecay: 0.06, .modDest: 1,
                .aAttack: 0.0005, .aDecay: 0.14, .aSustain: 0, .aRelease: 0.06, .slotLevel: 0.55,
            ]),
        ]),
        .init(name: "Drawbar Soul Organ", slots: [
            .init(label: "Drawbar 888", values: [
                .cutoff: 4400, .resonance: 0.08, .filterEnvAmt: 0, .bite95: 0.12, .osc1Wave: 4, .osc2Wave: 5,
                .osc2Fine: 5, .oscMix: 0.48, .wtTable: 4, .wtPos: 0.42, .unison: 1, .lfoRate: 1.4, .lfoAmount: 0.06,
                .lfoDest: 1, .filterMode: 0, .distortion: 0.22, .aAttack: 0.002, .aDecay: 0.2, .aSustain: 0.96,
                .aRelease: 0.07, .slotLevel: 0.86,
            ], morph: [.wheel: [.wtPos: 0.52, .distortion: 0.36, .lfoRate: 0.35, .lfoAmount: 0.14],
                       .aftertouch: [.cutoff: 0.18]]),
            .init(label: "3rd Perc Click", values: [
                .cutoff: 6800, .resonance: 0.05, .filterEnvAmt: 0, .fmAmount: 0.18, .osc2Pitch: -3.4, .bite95: 0.1,
                .osc1Wave: 3, .osc2Wave: 3, .ratioMode: 1, .oscMix: 0.15, .aAttack: 0.0005, .aDecay: 0.11,
                .aSustain: 0, .aRelease: 0.04, .slotOctave: 1, .slotLevel: 0.5,
            ]),
        ]),
        .init(name: "Velvet Jazz Lead", slots: [
            .init(label: "Warm Horn-Flute", values: [
                .cutoff: 1650, .resonance: 0.18, .filterEnvAmt: 0.22, .bite95: 0.08, .fDecay: 0.4, .osc1Wave: 2,
                .osc2Wave: 3, .osc2Fine: 4, .oscMix: 0.36, .lfoRate: 5.2, .lfoAmount: 0.02, .lfoDest: 0,
                .filterMode: 1, .velToFilter: 1, .distortion: 0.1, .fAttack: 0.018, .fSustain: 0.58,
                .aAttack: 0.014, .aDecay: 0.5, .aSustain: 0.88, .aRelease: 0.24, .slotLevel: 0.9,
            ], morph: [.wheel: [.cutoff: 0.28, .distortion: 0.2], .aftertouch: [.lfoAmount: 0.14, .cutoff: 0.16]]),
            .init(label: "Woody Harmonic", values: [
                .cutoff: 2400, .resonance: 0.1, .filterEnvAmt: 0.12, .bite95: 0.05, .osc1Wave: 4, .osc2Wave: 2,
                .osc2Fine: -4, .oscMix: 0.3, .wtTable: 0, .wtPos: 0.22, .filterMode: 0, .aAttack: 0.025,
                .aSustain: 0.78, .aRelease: 0.28, .slotLevel: 0.52,
            ], morph: [.wheel: [.wtPos: 0.4]]),
        ]),
        .init(name: "Indie Tape Poly Synth", slots: [
            .init(label: "Detuned J-Poly", values: [
                .cutoff: 2100, .resonance: 0.14, .filterEnvAmt: 0.2, .bite95: 0.16, .fDecay: 0.65, .osc1Wave: 0,
                .osc1PW: 0.38, .osc2Wave: 1, .osc2Fine: 12, .oscMix: 0.48, .unison: 1, .lfoRate: 0.75,
                .lfoAmount: 0.32, .lfoDest: 2, .filterMode: 0, .fAttack: 0.02, .fSustain: 0.52, .fRelease: 0.55,
                .aAttack: 0.016, .aDecay: 0.9, .aSustain: 0.82, .aRelease: 0.55, .slotLevel: 0.82,
            ], morph: [.wheel: [.cutoff: 0.3, .bite95: 0.25], .aftertouch: [.cutoff: 0.2]]),
            .init(label: "Dream Octave", values: [
                .cutoff: 3200, .resonance: 0.08, .filterEnvAmt: 0.1, .bite95: 0.05, .osc1Wave: 4, .osc2Wave: 2,
                .osc2Fine: -7, .oscMix: 0.4, .wtTable: 0, .wtPos: 0.28, .unison: 1, .filterMode: 0,
                .aAttack: 0.08, .aSustain: 0.72, .aRelease: 0.75, .slotOctave: 1, .slotPan: 0.18, .slotLevel: 0.44,
            ], morph: [.wheel: [.wtPos: 0.45]]),
        ]),
        .init(name: "Sub-Grit Hip-Hop Bass", slots: [
            .init(label: "Analog Grit", values: [
                .cutoff: 320, .resonance: 0.22, .filterEnvAmt: 0.38, .bite95: 0.25, .fDecay: 0.26, .osc1Wave: 0,
                .osc2Wave: 2, .osc2Fine: 5, .oscMix: 0.45, .filterMode: 1, .velToFilter: 1, .distortion: 0.26,
                .fAttack: 0.001, .fSustain: 0.2, .fRelease: 0.14, .aAttack: 0.002, .aDecay: 0.65, .aSustain: 0.78,
                .aRelease: 0.14, .slotOctave: -1, .slotLevel: 0.82,
            ], morph: [.wheel: [.cutoff: 0.28, .distortion: 0.35, .bite95: 0.35], .aftertouch: [.cutoff: 0.18]]),
            .init(label: "Clean Sub Weight", values: [
                .cutoff: 420, .resonance: 0.04, .filterEnvAmt: 0, .bite95: 0, .osc1Wave: 3, .oscMix: 0,
                .filterMode: 0, .aAttack: 0.003, .aSustain: 0.92, .aRelease: 0.14, .slotOctave: -1, .slotLevel: 0.68,
            ]),
        ]),
        .init(name: "Garage Fuzz Rock Keys", slots: [
            .init(label: "Combo Fuzz", values: [
                .cutoff: 2800, .resonance: 0.24, .filterEnvAmt: 0.22, .bite95: 0.45, .fDecay: 0.32, .osc1Wave: 4,
                .osc2Wave: 0, .osc2Fine: 7, .oscMix: 0.5, .wtTable: 6, .wtPos: 0.32, .unison: 1, .filterMode: 0,
                .distortion: 0.62, .fAttack: 0.002, .fSustain: 0.62, .aAttack: 0.002, .aDecay: 0.45, .aSustain: 0.88,
                .aRelease: 0.16, .slotLevel: 0.84,
            ], morph: [.wheel: [.cutoff: 0.3, .distortion: 0.3, .wtPos: 0.55], .aftertouch: [.resonance: 0.3]]),
            .init(label: "Fifth Grit", values: [
                .cutoff: 3400, .resonance: 0.18, .filterEnvAmt: 0.15, .osc2Pitch: 7, .bite95: 0.3, .osc1Wave: 1,
                .osc1PW: 0.35, .osc2Wave: 0, .oscMix: 0.65, .distortion: 0.48, .aAttack: 0.003, .aSustain: 0.85,
                .aRelease: 0.16, .slotLevel: 0.5,
            ], morph: [.wheel: [.slotLevel: 0.22]]),
        ]),
    ]
}

/// RT の 2 つのブロックは核のポインタだけを捕まえる（寿命は AU と同じ）
final class LadyRed: AUAudioUnit, EngineRateFollowing, RenderMetered, @unchecked Sendable {
    static let componentSubType: OSType = 0x6C64_7264  // ldrd
    static let componentManufacturer: OSType = 0x4348_524E  // CHRN
    static let displayName = "Lady Red"
    static let slotCount = LLRedSlots
    static let editorSize = NSSize(width: 860, height: 520)

    static var registeredDescription: AudioComponentDescription {
        AudioComponentDescription(
            componentType: kAudioUnitType_MusicDevice, componentSubType: componentSubType,
            componentManufacturer: componentManufacturer, componentFlags: 0, componentFlagsMask: 0)
    }
    static var catalogEntry: InstrumentComponent {
        InstrumentComponent(name: displayName, manufacturer: "", description: registeredDescription)
    }
    static func register() {
        AUAudioUnit.registerSubclass(LadyRed.self, as: registeredDescription, name: displayName, version: 1)
    }

    private let kernel: OpaquePointer
    private let bus: AUAudioUnitBus
    private var buses: AUAudioUnitBusArray!
    private var parameters: AUParameterTree!
    private var changeTimer: DispatchSourceTimer?
    private var observedRevision: UInt64 = 0
    private var drainedAt: UInt64 = 0
    private var selectedPreset = 0
    private var labels = (0..<slotCount).map { LadyRedPatch.empty($0).label }
    /// 投影（Slot → AUParameter）は同時に 1 本。RT は触らない
    private let projection = NSLock()
    var onStateChanged: (() -> Void)?
    /// Slot 切替・プリセット・復元で `AUParameter` の中身が入れ替わった
    var onProjected: (() -> Void)?
    /// ノブのドラッグと自動化は、止まってから 1 回だけ保存を頼む（保存は全席の `fullState` を読む重い仕事）
    private var polledRevision: UInt64 = 0
    /// 値が動き続けている長さ（100ms 単位）。30 秒続いたら途中でも 1 回保存する
    private var restlessPolls = 0

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        bus = try AUAudioUnitBus(format: AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!)
        kernel = LLRedCreate()
        try super.init(componentDescription: componentDescription, options: options)
        buses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [bus])
        parameters = AUParameterTree.createTree(withChildren: LadyRedParameter.allCases.map { id in
            var flags: AudioUnitParameterOptions = [.flag_IsReadable, .flag_IsWritable]
            if !id.isDiscrete { flags.insert(.flag_CanRamp) }
            if id.isLogarithmic { flags.insert(.flag_DisplayLogarithmic) }
            return AUParameterTree.createParameter(
                withIdentifier: id.id, name: id.english, address: id.address,
                min: id.range.lowerBound, max: id.range.upperBound, unit: id.unit, unitName: nil,
                flags: flags, valueStrings: id.choices, dependentParameters: nil)
        })
        let pointer = kernel
        parameters.implementorValueObserver = { LLRedSetFocusedParameter(pointer, UInt32($0.address), $1) }
        parameters.implementorValueProvider = { LLRedFocusedParameter(pointer, UInt32($0.address)) }
        applyPreset(0)
        // ホストのオートメーションは RT から値を書く。保存の知らせは main で間引く
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.pollStateChanges() }
        timer.resume()
        changeTimer = timer
    }

    deinit {
        changeTimer?.cancel()
        LLRedDestroy(kernel)
    }

    // MARK: - AU の器

    override var outputBusses: AUAudioUnitBusArray { buses }
    override var parameterTree: AUParameterTree? {
        get { parameters }
        set { /* 番地は楽器が持つ */ }
    }
    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        refreshEngineRate()
    }
    func refreshEngineRate() { LLRedSetRate(kernel, bus.format.sampleRate) }
    func silenceForRateChange() { LLRedSilence(kernel) }
    var engineRate: Double { LLRedRate(kernel) }

    override var scheduleMIDIEventBlock: AUScheduleMIDIEventBlock? {
        let pointer = kernel
        return { time, _, count, bytes in LLRedMIDI(pointer, time, UInt32(clamping: count), bytes) }
    }
    override var internalRenderBlock: AUInternalRenderBlock {
        let pointer = kernel
        let metering: Int32 = RenderMetering.enabled ? 1 : 0
        return { _, timestamp, frames, _, output, events, _ in
            LLRedRender(pointer, frames, output, timestamp.pointee.mSampleTime, events, metering)
        }
    }

    var meteredName: String { "red" }
    func drainRenderStats() -> RenderStats? {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        let stats = LLRedDrainMeter(kernel)
        let since = drainedAt
        drainedAt = now
        guard stats.calls > 0 else { return nil }
        return RenderStats(
            calls: stats.calls, totalNs: stats.totalNs, maxNs: stats.maxNs, frameCount: stats.frameCount,
            sampleRate: engineRate, frames: stats.frames, elapsedNs: since > 0 ? now - since : 0)
    }

    /// `LadyRedView` 自身が `GeometryReader` + `.scaleEffect` で任意サイズへ比例拡縮する。
    /// `FocusPaneContainerView` 側で親 `NSView.bounds` の座標拡縮を重ねると、`NSHostingView` の
    /// SwiftUI マウスヒット座標が等倍のまま扱われて拡大・縮小時にクリック位置がズレる（Slot A を押して D が反応する等）ため、
    /// responsive AU として fitted size を直接 `NSHostingView.frame` で受け取る。
    override func supportedViewConfigurations(
        _ availableViewConfigurations: [AUAudioUnitViewConfiguration]
    ) -> IndexSet {
        IndexSet(integersIn: availableViewConfigurations.indices)
    }

    override func requestViewController(completionHandler: @escaping (NSViewController?) -> Void) {
        Task { @MainActor in
            let host = NSHostingController(rootView: ThemedRoot { LadyRedView(synth: self) })
            host.sizingOptions = []
            host.preferredContentSize = Self.editorSize
            completionHandler(host)
        }
    }

    // MARK: - 値と Morph

    /// Osc 2 ピッチのノブが Ratio モードで指す倍率
    static func harmonicRatio(_ pitch: Float) -> Double { LLRedHarmonicRatio(Double(pitch)) }

    func value(_ id: LadyRedParameter, slot: Int? = nil) -> Float {
        LLRedParameter(kernel, UInt32(slot ?? focusedSlot), UInt32(id.rawValue))
    }
    /// フォーカス中の Slot を編集する（ROTO・Story と同じ AUParameter を通す）
    func setValue(_ id: LadyRedParameter, _ value: Float) {
        guard value.isFinite else { return }
        parameters.parameter(withAddress: id.address)?.value = value
    }
    func morph(_ source: LadyRedMorphSource, _ id: LadyRedParameter, slot: Int? = nil) -> Float {
        LLRedMorph(kernel, UInt32(slot ?? focusedSlot), UInt32(source.rawValue), UInt32(id.rawValue))
    }
    func setMorph(_ source: LadyRedMorphSource, _ id: LadyRedParameter, _ delta: Float) {
        LLRedSetMorph(kernel, UInt32(focusedSlot), UInt32(source.rawValue), UInt32(id.rawValue), delta)
    }
    /// フォーカス中の Slot の Morph をすべて消す
    func clearMorph() {
        for source in LadyRedMorphSource.allCases {
            for id in LadyRedParameter.allCases {
                LLRedSetMorph(kernel, UInt32(focusedSlot), UInt32(source.rawValue), UInt32(id.rawValue), 0)
            }
        }
        flushStateChanges()
    }
    /// 画面の Wheel。CC 1 / CC 116 と同じ値を共有する（最後に動いた方が勝つ）
    func setWheel(_ value: Double) { LLRedSetWheel(kernel, Float(value)) }

    struct Live: Equatable {
        var wheel = 0.0, aftertouch = 0.0, velocity = 0.0
        var activeVoices = 0
        func amount(_ source: LadyRedMorphSource) -> Double {
            switch source {
            case .wheel: wheel
            case .aftertouch: aftertouch
            case .velocity: velocity
            }
        }
    }
    var live: Live {
        let state = LLRedLiveState(kernel)
        return Live(wheel: state.wheel, aftertouch: state.aftertouch, velocity: state.velocity,
                    activeVoices: Int(state.activeVoices))
    }

    struct VoiceState: Equatable {
        let slot: Int, channel: Int, note: UInt8
        let velocity: Double, aftertouch: Double, envelope: Double, cutoff: Double
        let isOn: Bool, sustained: Bool
    }
    func voiceStates() -> [VoiceState] {
        (0..<Self.slotCount).flatMap { slot in
            (0..<LLRedVoicesPerSlot).map { index in
                let v = LLRedVoice(kernel, UInt32(slot), UInt32(index))
                return VoiceState(
                    slot: slot, channel: Int(v.channel) + 1, note: UInt8(clamping: v.note), velocity: v.velocity,
                    aftertouch: v.aftertouch, envelope: v.envelope, cutoff: v.cutoff,
                    isOn: v.on != 0, sustained: v.sustained != 0)
            }
        }
    }

    // MARK: - Slot

    var focusedSlot: Int { Int(LLRedFocus(kernel)) }
    func isSlotEnabled(_ slot: Int) -> Bool { LLRedSlotEnabled(kernel, UInt32(slot)) != 0 }
    func slotLabel(_ slot: Int) -> String { labels.indices.contains(slot) ? labels[slot] : "" }

    /// 重ね発音の on / off。**最後の 1 枚は切れない**（無音の楽器を作らない）
    func setSlotEnabled(_ slot: Int, _ enabled: Bool) {
        guard (0..<Self.slotCount).contains(slot) else { return }
        guard enabled || (0..<Self.slotCount).contains(where: { $0 != slot && isSlotEnabled($0) }) else { return }
        LLRedSetSlotEnabled(kernel, UInt32(slot), enabled ? 1 : 0)
        flushStateChanges()
    }

    /// `AUParameterTree` が指す Slot を替え、ROTO などの observer へ新しい値を知らせる
    func setFocusedSlot(_ index: Int) {
        guard (0..<Self.slotCount).contains(index), index != focusedSlot else { return }
        projection.withLock {
            LLRedSetFocus(kernel, UInt32(index))
            projectFocusedSlot()
        }
        onProjected?()
        flushStateChanges()
    }

    /// 核の値を `AUParameter` へ写す。この区間の observer は核へ書き戻さないので、
    /// 投影中に前後の Slot の値が混ざらない。`projection` を持って呼ぶ
    private func projectFocusedSlot() {
        LLRedBeginProjection(kernel)
        defer { LLRedEndProjection(kernel) }
        for id in LadyRedParameter.allCases {
            parameters.parameter(withAddress: id.address)?.value = value(id)
        }
    }

    // MARK: - プリセットと保存

    private func patch(_ slot: Int) -> LadyRedPatch {
        LadyRedPatch(
            enabled: isSlotEnabled(slot), label: slotLabel(slot),
            values: Dictionary(uniqueKeysWithValues: LadyRedParameter.allCases.map { ($0, value($0, slot: slot)) }),
            morph: Dictionary(uniqueKeysWithValues: LadyRedMorphSource.allCases.map { source in
                (source, Dictionary(uniqueKeysWithValues: LadyRedParameter.allCases.compactMap { id in
                    let delta = morph(source, id, slot: slot)
                    return delta == 0 ? nil : (id, delta)
                }))
            }))
    }
    /// 4 Slot を丸ごと差し替える。書いていない値は初期値・Morph なしになる
    private func load(_ patches: [LadyRedPatch], focus: Int) {
        projection.withLock {
            for (index, patch) in patches.enumerated() {
                let slot = UInt32(index)
                labels[index] = patch.label
                LLRedSetSlotEnabled(kernel, slot, patch.enabled ? 1 : 0)
                for id in LadyRedParameter.allCases {
                    LLRedSetParameter(kernel, slot, UInt32(id.rawValue), patch.values[id] ?? id.initial)
                    for source in LadyRedMorphSource.allCases {
                        LLRedSetMorph(kernel, slot, UInt32(source.rawValue), UInt32(id.rawValue),
                                      patch.morph[source]?[id] ?? 0)
                    }
                }
            }
            LLRedSetFocus(kernel, UInt32(focus))
            projectFocusedSlot()
        }
        onProjected?()
    }

    private func pollStateChanges() {
        let revision = LLRedRevision(kernel)
        restlessPolls = revision == polledRevision ? 0 : restlessPolls + 1
        polledRevision = revision
        guard restlessPolls == 0 || restlessPolls >= 300 else { return }
        restlessPolls = 0
        flushStateChanges()
    }
    private func flushStateChanges() {
        let revision = LLRedRevision(kernel)
        guard revision != observedRevision else { return }
        observedRevision = revision
        onStateChanged?()
    }
    override var factoryPresets: [AUAudioUnitPreset]? {
        LadyRedPreset.factory.enumerated().map { index, definition in
            let preset = AUAudioUnitPreset()
            preset.number = index
            preset.name = definition.name
            return preset
        }
    }
    override var currentPreset: AUAudioUnitPreset? {
        get { factoryPresets?.first { $0.number == selectedPreset } }
        set { if let number = newValue?.number { applyPreset(number) } }
    }
    func applyPreset(_ number: Int) {
        guard LadyRedPreset.factory.indices.contains(number) else { return }
        selectedPreset = number
        load((0..<Self.slotCount).map(LadyRedPreset.factory[number].patch), focus: 0)
        observedRevision = LLRedRevision(kernel)
        onStateChanged?()
    }

    override var fullState: [String: Any]? {
        get {
            var state = super.fullState ?? [:]
            state["ladyRedVersion"] = 1
            state["selectedPreset"] = selectedPreset
            state["focusedSlot"] = focusedSlot
            state["ladyRedSlots"] = (0..<Self.slotCount).map { slot -> [String: Any] in
                let patch = patch(slot)
                return [
                    "enabled": patch.enabled, "label": patch.label,
                    "parameters": Dictionary(uniqueKeysWithValues: patch.values.map { ($0.key.id, $0.value) }),
                    "morph": Dictionary(uniqueKeysWithValues: patch.morph.map { source, deltas in
                        (source.id, Dictionary(uniqueKeysWithValues: deltas.map { ($0.key.id, $0.value) }))
                    }),
                ]
            }
            return state
        }
        set {
            // AU 標準の塊は「フォーカス中の Slot」しか知らない。先に通して、4 Slot ぶんで上書きする
            super.fullState = newValue
            guard let state = newValue, let saved = state["ladyRedSlots"] as? [Any] else { return }
            func floats(_ any: Any?) -> [LadyRedParameter: Float] {
                // 1 個壊れていても残りは救う
                let values = any as? [String: Any] ?? [:]
                return Dictionary(uniqueKeysWithValues: LadyRedParameter.allCases.compactMap { id in
                    (values[id.id] as? NSNumber).flatMap { $0.floatValue.isFinite ? (id, $0.floatValue) : nil }
                })
            }
            var patches = (0..<Self.slotCount).map { slot -> LadyRedPatch in
                guard saved.indices.contains(slot), let entry = saved[slot] as? [String: Any] else { return .empty(slot) }
                let morph = entry["morph"] as? [String: Any] ?? [:]
                return LadyRedPatch(
                    enabled: entry["enabled"] as? Bool ?? false,
                    label: entry["label"] as? String ?? LadyRedPatch.empty(slot).label,
                    values: floats(entry["parameters"]),
                    morph: Dictionary(uniqueKeysWithValues: LadyRedMorphSource.allCases.map { ($0, floats(morph[$0.id])) }))
            }
            if !patches.contains(where: \.enabled) { patches[0].enabled = true }
            if let preset = state["selectedPreset"] as? Int, LadyRedPreset.factory.indices.contains(preset) {
                selectedPreset = preset
            }
            let focus = state["focusedSlot"] as? Int ?? 0
            load(patches, focus: (0..<Self.slotCount).contains(focus) ? focus : 0)
            observedRevision = LLRedRevision(kernel)
        }
    }
}
