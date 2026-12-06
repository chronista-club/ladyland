import AVFoundation

enum SynthFlavor { case analog, fm }

/// Stable AU addresses shared with BuiltinDSP.h; never renumber persisted knobs.
enum SynthParameter: Int, CaseIterable {
    case wave, pulse, detune, sub, subWave, cutoff, resonance, filterEnv, keyTrack
    case attack, decay, sustain, release, drive, chorus, expression, vibrato, level
    case ratio, fine, depth, modDecay, modSustain, feedback, tine, brightness, tremolo, tremRate

    var spec: SynthParameterSpec {
        switch self {
        case .wave: return .init("wave", "Waveform", "波形", "Wellenform", 0...3, 3, choices: ["Saw", "Pulse", "Triangle", "SuperSaw"])
        case .pulse: return .init("pulse", "Pulse Width", "パルス幅", "Pulsbreite", 0.05...0.95, 0.5)
        case .detune: return .init("detune", "Detune", "デチューン", "Verstimmung", 0...40, 12, unit: .cents)
        case .sub: return .init("sub", "Sub Level", "サブ音量", "Sub-Pegel", 0...1, 0.15)
        case .subWave: return .init("subWave", "Sub Wave", "サブ波形", "Sub-Welle", 0...1, 0, choices: ["Sine", "Square"])
        case .cutoff: return .init("cutoff", "Cutoff", "カットオフ", "Grenzfrequenz", 20...20000, 1800, unit: .hertz, logarithmic: true)
        case .resonance: return .init("resonance", "Resonance", "レゾナンス", "Resonanz", 0...0.95, 0.2)
        case .filterEnv: return .init("filterEnv", "Filter Env", "フィルターEG", "Filterhüllkurve", -4...6, 1)
        case .keyTrack: return .init("keyTrack", "Key Tracking", "キートラック", "Tastaturtracking", 0...1, 0.3)
        case .attack: return .init("attack", "Attack", "アタック", "Einschwingzeit", 0.002...5, 0.08, unit: .seconds, logarithmic: true)
        case .decay: return .init("decay", "Decay", "ディケイ", "Abklingzeit", 0.01...5, 0.5, unit: .seconds, logarithmic: true)
        case .sustain: return .init("sustain", "Sustain", "サステイン", "Haltepegel", 0...1, 0.7)
        case .release: return .init("release", "Release", "リリース", "Ausklingzeit", 0.01...8, 0.5, unit: .seconds, logarithmic: true)
        case .drive: return .init("drive", "Drive", "ドライブ", "Sättigung", 0...2, 0.15)
        case .chorus: return .init("chorus", "Chorus", "コーラス", "Chorus", 0...1, 0.3)
        case .expression: return .init("expression", "Expression", "表現感度", "Ausdruck", 0...1, 0.7)
        case .vibrato: return .init("vibrato", "Vibrato", "ビブラート", "Vibrato", 0...0.5, 0.05)
        case .level: return .init("level", "Output", "出力", "Ausgang", 0...1, 0.65, unit: .linearGain)
        case .ratio: return .init("ratio", "Mod Ratio", "変調比", "Mod-Verhältnis", 0.25...12, 1)
        case .fine: return .init("fine", "Fine Detune", "微調整", "Feinstimmung", -30...30, 2, unit: .cents)
        case .depth: return .init("depth", "FM Depth", "FM 深度", "FM-Tiefe", 0...12, 2.8)
        case .modDecay: return .init("modDecay", "Mod Decay", "変調ディケイ", "Mod-Abklingzeit", 0.01...5, 0.8, unit: .seconds, logarithmic: true)
        case .modSustain: return .init("modSustain", "Mod Sustain", "変調サステイン", "Mod-Haltepegel", 0...1, 0.12)
        case .feedback: return .init("feedback", "Feedback", "フィードバック", "Rückkopplung", 0...0.9, 0.1)
        case .tine: return .init("tine", "Tine / Bell", "タイン／ベル", "Zunge / Glocke", 0...1, 0.3)
        case .brightness: return .init("brightness", "Brightness", "明るさ", "Helligkeit", 0...1, 0.65)
        case .tremolo: return .init("tremolo", "Stereo Tremolo", "ステレオトレモロ", "Stereo-Tremolo", 0...1, 0.25)
        case .tremRate: return .init("tremRate", "Tremolo Rate", "トレモロ速度", "Tremolo-Tempo", 0.1...12, 4.5, unit: .hertz)
        }
    }

    static func exposed(for flavor: SynthFlavor) -> [Self] {
        let envelope: [Self] = [.attack, .decay, .sustain, .release]
        let common: [Self] = [.drive, .chorus, .expression, .vibrato, .level]
        return flavor == .analog
            ? [.wave, .pulse, .detune, .sub, .subWave, .cutoff, .resonance, .filterEnv, .keyTrack] + envelope + common
            : [.ratio, .fine, .depth, .modDecay, .modSustain, .feedback, .tine, .brightness] + envelope + common + [.tremolo, .tremRate]
    }
}

struct SynthParameterSpec {
    let id: String
    let english: String
    let japanese: String
    let german: String
    let range: ClosedRange<Float>
    let initial: Float
    var unit: AudioUnitParameterUnit = .generic
    var logarithmic = false
    var choices: [String]? = nil

    init(_ id: String, _ english: String, _ japanese: String, _ german: String,
         _ range: ClosedRange<Float>, _ initial: Float,
         unit: AudioUnitParameterUnit = .generic, logarithmic: Bool = false, choices: [String]? = nil) {
        self.id = id; self.english = english; self.japanese = japanese; self.german = german
        self.range = range; self.initial = initial; self.unit = unit
        self.logarithmic = logarithmic; self.choices = choices
    }
    func label(_ language: AppLanguage) -> String { language.text(english, japanese, german) }
}

struct SynthPreset {
    let name: String
    let changes: [SynthParameter: Float]
    func value(_ parameter: SynthParameter) -> Float { changes[parameter] ?? parameter.spec.initial }

    static func factory(_ flavor: SynthFlavor) -> [Self] {
        if flavor == .analog {
            return [
                .init(name: "Warm Pad", changes: [:]),
                .init(name: "Fat Sub Bass", changes: [.wave: 1, .sub: 0.8, .subWave: 1, .cutoff: 320, .resonance: 0.3, .filterEnv: 2, .attack: 0.003, .decay: 0.2, .sustain: 0.65, .release: 0.12, .chorus: 0, .drive: 0.4]),
                .init(name: "Poly Brass", changes: [.wave: 0, .cutoff: 950, .resonance: 0.35, .filterEnv: 2.5, .attack: 0.025, .decay: 0.3, .sustain: 0.65, .release: 0.2, .chorus: 0.15]),
                .init(name: "Saw Lead", changes: [.wave: 3, .detune: 7, .cutoff: 3200, .filterEnv: 0.5, .attack: 0.004, .decay: 0.25, .sustain: 0.85, .release: 0.15, .vibrato: 0.15, .drive: 0.35]),
                .init(name: "Soft Pluck", changes: [.wave: 2, .cutoff: 2400, .filterEnv: 2, .attack: 0.002, .decay: 0.25, .sustain: 0.08, .release: 0.2, .chorus: 0.2]),
                .init(name: "CS-80 Expressive", changes: [.wave: 1, .pulse: 0.38, .cutoff: 1000, .resonance: 0.4, .filterEnv: 1.5, .attack: 0.06, .decay: 0.6, .sustain: 0.7, .release: 0.65, .expression: 1, .vibrato: 0.22, .chorus: 0.45])
            ]
        }
        return [
            .init(name: "Stage E.Piano", changes: [.attack: 0.003, .decay: 1.4, .sustain: 0.18, .release: 0.35, .chorus: 0.3, .drive: 0.08]),
            .init(name: "Crystal Bell", changes: [.ratio: 3.5, .depth: 5, .tine: 0.7, .modDecay: 1.7, .modSustain: 0.05, .attack: 0.002, .decay: 2.5, .sustain: 0, .release: 1.6, .tremolo: 0, .chorus: 0.4]),
            .init(name: "DX Solid Bass", changes: [.ratio: 1, .depth: 6, .feedback: 0.3, .modDecay: 0.15, .modSustain: 0.15, .tine: 0, .brightness: 0.45, .attack: 0.002, .decay: 0.25, .sustain: 0.5, .release: 0.1, .chorus: 0, .tremolo: 0]),
            .init(name: "Glass Choir Pad", changes: [.ratio: 2.01, .depth: 1.8, .modDecay: 3, .modSustain: 0.6, .tine: 0.1, .attack: 0.8, .decay: 1, .sustain: 0.8, .release: 1.8, .chorus: 0.7, .tremolo: 0.15, .tremRate: 0.5]),
            .init(name: "FM Funk Clav", changes: [.ratio: 3, .depth: 7, .feedback: 0.45, .modDecay: 0.12, .modSustain: 0.1, .tine: 0.2, .attack: 0.002, .decay: 0.18, .sustain: 0.12, .release: 0.08, .drive: 0.35, .chorus: 0.1, .tremolo: 0]),
            .init(name: "Expressive Mallet", changes: [.ratio: 2.76, .depth: 3.5, .modDecay: 0.4, .modSustain: 0.05, .tine: 0.6, .attack: 0.002, .decay: 0.7, .sustain: 0.05, .release: 0.6, .expression: 1, .chorus: 0.25, .tremolo: 0.1])
        ]
    }
}
