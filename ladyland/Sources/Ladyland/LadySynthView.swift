// Shared editor and stable 16-slot live monitor for both built-in synths.
import Combine
import CreoUI
import SwiftUI

struct SynthVoiceMonitor: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let synth: BuiltinSynthAU

    /// Atomic meter snapshots, polled at 20Hz on main.
    /// 20Hz — MPE の表情は速いが、目で追えるのはこの程度。
    /// 上げても読み取りが増えるだけで、見え方は変わらない
    @State private var voices: [BuiltinSynthAU.VoiceState] = []
    @State private var rate: Double = 0
    private let poll = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
            ForEach(voices) { voice in
                voiceRow(voice)
            }
        }
        .background(theme.surfaceBgBase)
        .onAppear { refresh() }
        .onReceive(poll) { _ in refresh() }
    }

    private func refresh() {
        let next = synth.voiceStates()
        if next != voices { voices = next }
        let nextRate = synth.engineRate
        if nextRate != rate { rate = nextRate }
    }

    // MARK: - 1 ボイス

    /// ⚠️ **空きも同じ高さで置く** — 詰めると押すたびに行が動いて目で追えない
    private func voiceRow(_ voice: BuiltinSynthAU.VoiceState) -> some View {
        let live = voice.isAudible
        return HStack(spacing: CreoUITokens.spacingS) {
            // ch は MPE の鍵の識別子。⚠️ **ch1 は Master だが ladyland は
            // ここでも鳴らす**（非 MPE 鍵盤が全部 ch1 に来るため。LadySynth の doc）
            Text("ch\(voice.channel)")
                .font(LadylandFont.deskNumber)
                .foregroundColor(theme.textTertiary)
                .frame(width: 30, alignment: .trailing)
                .accessibilityLabel(language.text("Channel \(voice.channel)", "チャンネル \(voice.channel)", "Kanal \(voice.channel)"))

            // 音名 — ⚠️ **番号だけでは読めない**
            Text(live ? Self.noteName(voice.note) : "‐")
                .font(LadylandFont.deskNumber)
                .foregroundColor(live ? theme.textPrimary : theme.textTertiary)
                .frame(width: 34, alignment: .leading)

            // ⚠️ **半音で出す** — 0...1 では「どれだけ曲がったか」が
            // 演奏の言葉にならない（±48 半音は 4 オクターブ）
            value(live ? String(format: "%+.1f", voice.bendSemitones) : "")
            bar(abs(voice.bend), live: live)
                .help(language.text("Pitch Bend", "ピッチベンド", "Pitch Bend"))

            value(live ? String(format: "%.2f", voice.pressure) : "")
            bar(voice.pressure, live: live)
                .help(language.text("Pressure", "プレッシャー", "Druck"))

            value(live ? String(format: "%.2f", voice.timbre) : "")
            bar(voice.timbre, live: live)
                .help(language.text("Timbre", "音色", "Klangfarbe"))

            // ⚠️ **鳴り終わりも見せる** — `isOn` が折れても減衰中は音が出ている
            Text(live ? String(format: "%3.0f%%", voice.envelope * 100) : "")
                .font(LadylandFont.chip)
                .foregroundColor(voice.isOn ? theme.textSecondary : theme.textTertiary)
                .frame(width: 34, alignment: .trailing)
                .monospacedDigit()
                .help(language.text("Envelope", "エンベロープ", "Hüllkurve"))
        }
        .opacity(live ? 1 : 0.32)  // 空きは沈める（場所は空けたまま）
    }

    private func value(_ text: String) -> some View {
        Text(text)
            .font(LadylandFont.chip)
            .foregroundColor(theme.textSecondary)
            .frame(width: 34, alignment: .trailing)
            .monospacedDigit()
    }

    /// 0...1 の短いバー
    private func bar(_ value: Double, live: Bool) -> some View {
        ZStack(alignment: .leading) {
            Rectangle()
                .fill(theme.surfaceBgEmphasis)
            Rectangle()
                .fill(live ? theme.brandPrimary : theme.textTertiary)
                .frame(width: 28 * min(1, max(0, value)))
        }
        .frame(width: 28, height: 5)
    }

    // MARK: - 音名

    /// MIDI ノート番号 → 音名（`C4` = 60。Yamaha 式）。
    /// ⚠️ **番号のままでは演奏の言葉にならない** — 60 と書かれても鍵が分からない
    static func noteName(_ note: UInt8) -> String {
        let names = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
        let octave = Int(note) / 12 - 1
        return "\(names[Int(note) % 12])\(octave)"
    }
}


struct LadySynthView: View {
    let synth: LadySynth
    var body: some View { BuiltinSynthView(synth: synth) }
    static func noteName(_ note: UInt8) -> String { SynthVoiceMonitor.noteName(note) }
}

struct LadyFMView: View {
    let synth: LadyFM
    var body: some View { BuiltinSynthView(synth: synth) }
}

struct BuiltinSynthView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let synth: BuiltinSynthAU
    @State private var values: [SynthParameter: Float] = [:]
    @State private var preset = 0
    @State private var monitor = false
    @State private var rate: Double = 44100
    private let poll = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
                HStack {
                    Text(synth.title).font(LadylandFont.bodyBold).foregroundColor(theme.textPrimary)
                    Spacer(minLength: 0)
                    CreoBadge(String(format: "%.0f Hz", rate), variant: .neutral, size: .s)
                    CreoBadge("Poly / MPE", variant: .neutral, size: .s)
                }
                Picker(language.text("Preset", "プリセット", "Klangprogramm"), selection: Binding(
                    get: { preset }, set: { synth.applyPreset($0); refresh() })) {
                    ForEach(Array(synth.presets.enumerated()), id: \.offset) { index, item in
                        Text(item.name).tag(index)
                    }
                }
                .pickerStyle(.menu)
                if synth.synthFlavor == .analog {
                    group(language.text("Oscillator", "オシレーター", "Oszillator"), [.wave, .pulse, .detune, .sub, .subWave])
                    group(language.text("Filter", "フィルター", "Filter"), [.cutoff, .resonance, .filterEnv, .keyTrack])
                } else {
                    group(language.text("FM Operators", "FM オペレーター", "FM-Operatoren"), [.ratio, .fine, .depth, .feedback, .tine, .brightness, .modDecay, .modSustain])
                }
                group(language.text("Envelope", "エンベロープ", "Hüllkurve"), [.attack, .decay, .sustain, .release])
                group(language.text("FX & Expression", "エフェクトと表現", "Effekte & Ausdruck"),
                      synth.synthFlavor == .fm
                      ? [.chorus, .drive, .expression, .vibrato, .tremolo, .tremRate, .level]
                      : [.chorus, .drive, .expression, .vibrato, .level])
                DisclosureGroup(language.text("16 Voices · Live", "16 ボイス・ライブ", "16 Stimmen · Live"), isExpanded: $monitor) {
                    SynthVoiceMonitor(synth: synth)
                }
                .font(LadylandFont.caption)
            }
            .padding(CreoUITokens.spacingM)
        }
        .background(theme.surfaceBgBase)
        .onAppear { refresh() }
        .onReceive(poll) { _ in refresh() }
    }

    private func refresh() {
        for id in synth.parameterIDs { values[id] = synth.value(id) }
        preset = synth.currentPreset?.number ?? 0
        rate = synth.engineRate
    }

    private func group(_ title: String, _ ids: [SynthParameter]) -> some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
            Text(title).font(LadylandFont.caption.weight(.semibold)).foregroundColor(theme.textSecondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: CreoUITokens.spacingM)], spacing: CreoUITokens.spacingS) {
                ForEach(ids, id: \.self) { id in control(id) }
            }
        }
        .padding(CreoUITokens.spacingS)
        .background(theme.surfaceBgSubtle)
        .clipShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusM))
    }

    @ViewBuilder private func control(_ id: SynthParameter) -> some View {
        let spec = id.spec
        if let choices = spec.choices {
            Picker(spec.label(language), selection: Binding(
                get: { Int((values[id] ?? spec.initial).rounded()) },
                set: { synth.setValue(id, Float($0)); refresh() })) {
                ForEach(choices.indices, id: \.self) { i in
                    Text(waveLabel(choices[i])).tag(i)
                }
            }.pickerStyle(.menu).font(LadylandFont.caption)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(spec.label(language)).lineLimit(1)
                    Spacer(minLength: 2)
                    Text(display(id)).monospacedDigit().foregroundColor(theme.textSecondary)
                }.font(LadylandFont.chip)
                Slider(value: Binding(
                    get: {
                        let value = Double(values[id] ?? spec.initial)
                        return spec.logarithmic ? log(value) : value
                    },
                    set: { synth.setValue(id, Float(spec.logarithmic ? exp($0) : $0)); refresh() }),
                    in: spec.logarithmic
                        ? log(Double(spec.range.lowerBound))...log(Double(spec.range.upperBound))
                        : Double(spec.range.lowerBound)...Double(spec.range.upperBound))
                    .accessibilityLabel(spec.label(language))
                    .tint(theme.brandPrimary)
            }
        }
    }
    private func display(_ id: SynthParameter) -> String {
        let value = values[id] ?? id.spec.initial
        switch id.spec.unit {
        case .hertz: return value >= 1000 ? String(format: "%.1f kHz", value / 1000) : String(format: "%.1f Hz", value)
        case .seconds: return value < 1 ? String(format: "%.0f ms", value * 1000) : String(format: "%.2f s", value)
        case .cents: return String(format: "%+.0f ct", value)
        default: return String(format: "%.2f", value)
        }
    }
    private func waveLabel(_ name: String) -> String {
        switch name {
        case "Saw": return language.text("Saw", "ノコギリ", "Sägezahn")
        case "Pulse": return language.text("Pulse", "パルス", "Puls")
        case "Triangle": return language.text("Triangle", "三角波", "Dreieck")
        case "Square": return language.text("Square", "矩形波", "Rechteck")
        case "Sine": return language.text("Sine", "正弦波", "Sinus")
        default: return name
        }
    }
}
