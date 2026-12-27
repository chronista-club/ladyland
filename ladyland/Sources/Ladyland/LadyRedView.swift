//! Lady Red のパネル（design/16 §Lady Red）。
//!
//! 860×520 の 1 枚を設計サイズとして描き、窓の大きさには比率を保って合わせる。
//! 核の値は 20Hz で写し、変わったときだけ描き直す（止まっていれば再描画しない）。

import Combine
import CreoUI
import SwiftUI

private enum RedInk {
    static let crimson = Color(red: 0xD4 / 255, green: 0x26 / 255, blue: 0x32 / 255)
    static let bright = Color(red: 0xFF / 255, green: 0x47 / 255, blue: 0x54 / 255)
    static func source(_ source: LadyRedMorphSource) -> Color {
        switch source {
        case .wheel: Color(red: 1, green: 0.70, blue: 0.16)
        case .aftertouch: Color(red: 0.16, green: 0.76, blue: 0.88)
        case .velocity: Color(red: 0.30, green: 0.79, blue: 0.42)
        }
    }
}

/// 画面が見ている 1 コマ。等しければ描き直さない
struct LadyRedSnapshot: Equatable {
    var values: [Float] = LadyRedParameter.allCases.map(\.initial)
    var morph: [[Float]] = LadyRedMorphSource.allCases.map { _ in LadyRedParameter.allCases.map { _ in 0 } }
    var live = LadyRed.Live()
    var focus = 0
    var enabled = Array(repeating: false, count: LadyRed.slotCount)
    var labels = Array(repeating: "", count: LadyRed.slotCount)
    var preset = 0
    var rate = 44100.0

    init() {}
    init(_ synth: LadyRed) {
        let slot = synth.focusedSlot
        values = LadyRedParameter.allCases.map { synth.value($0, slot: slot) }
        morph = LadyRedMorphSource.allCases.map { source in
            LadyRedParameter.allCases.map { synth.morph(source, $0, slot: slot) }
        }
        live = synth.live
        focus = slot
        enabled = (0..<LadyRed.slotCount).map(synth.isSlotEnabled)
        labels = (0..<LadyRed.slotCount).map(synth.slotLabel)
        preset = synth.currentPreset?.number ?? 0
        rate = synth.engineRate
    }

    func value(_ id: LadyRedParameter) -> Float { values[id.rawValue] }
    func choice(_ id: LadyRedParameter) -> Int { Int((value(id) - id.range.lowerBound).rounded()) }
    func base(_ id: LadyRedParameter) -> Double { id.normalized(value(id)) }
    func delta(_ source: LadyRedMorphSource, _ id: LadyRedParameter) -> Double {
        Double(morph[source.rawValue][id.rawValue])
    }
    /// どちらかの OSC が Wavetable を鳴らしている（表と位置が音に効く）
    var usesWavetable: Bool { choice(.osc1Wave) == 4 || choice(.osc2Wave) == 5 }
    var hasMorph: Bool { morph.contains { $0.contains { $0 != 0 } } }
    /// いま動いている実効位置。Morph が効いていなければ nil（白いドットを出さない）
    func moving(_ id: LadyRedParameter) -> Double? {
        let base = base(id)
        let sum = LadyRedMorphSource.allCases.reduce(base) { $0 + delta($1, id) * live.amount($1) }
        let effective = min(1, max(0, sum))
        return abs(effective - base) > 0.002 ? effective : nil
    }

    func display(_ id: LadyRedParameter) -> String {
        let v = value(id)
        switch id {
        case .osc2Pitch where choice(.ratioMode) == 1: return Self.ratio(v)
        case .osc2Pitch: return String(format: "%+.0f st", v.rounded() + 0)
        case .slotPan where abs(v) < 0.005: return "C"
        case .slotPan: return String(format: "%@%.0f", v < 0 ? "L" : "R", abs(v) * 100)
        default: break
        }
        switch id.unit {
        case .hertz: return v >= 1000 ? String(format: "%.1fk", v / 1000) : String(format: v < 30 ? "%.1f Hz" : "%.0f Hz", v)
        case .seconds:
            return v < 0.01 ? String(format: "%.1f ms", v * 1000)
                : v < 1 ? String(format: "%.0f ms", v * 1000) : String(format: "%.2f s", v)
        case .cents: return String(format: "%+.0f ct", v)
        default: return String(format: id.isBipolar ? "%+.0f%%" : "%.0f%%", v * 100)
        }
    }
    static func ratio(_ pitch: Float) -> String {
        let ratio = LadyRed.harmonicRatio(pitch)
        return String(format: ratio.truncatingRemainder(dividingBy: 0.5) == 0 ? "%.1f×" : "%.2f×", ratio)
    }
}

/// ノブのドラッグの計算（純関数）
enum LadyRedKnobMath {
    /// 端から端までの距離（pt）
    static let travel = 160.0
    static func dragged(from start: Double, by points: Double, fine: Bool, in range: ClosedRange<Double>) -> Double {
        let next = start + points / travel * (fine ? 0.2 : 1)
        return min(range.upperBound, max(range.lowerBound, next))
    }
}

/// SLOTS [●|A] の 2 ボタン操作（左 LED = 重ね発音トグル、右 文字 = 編集切替・再クリックで発音トグル）
enum LadyRedSlotAction: Equatable {
    case toggleLayer(Int)
    case selectOrToggle(Int)

    static func apply(_ action: Self, to synth: LadyRed) {
        switch action {
        case .toggleLayer(let slot):
            synth.setSlotEnabled(slot, !synth.isSlotEnabled(slot))
        case .selectOrToggle(let slot):
            if synth.focusedSlot == slot {
                synth.setSlotEnabled(slot, !synth.isSlotEnabled(slot))
            } else {
                synth.setFocusedSlot(slot)
            }
        }
    }
}

struct LadyRedView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let synth: LadyRed
    @State private var snap = LadyRedSnapshot()
    /// アーム中の Morph ソース。ノブのドラッグが Δ の編集になる
    @State private var armed: LadyRedMorphSource?
    private let poll = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    init(synth: LadyRed, armed: LadyRedMorphSource? = nil) {
        self.synth = synth
        _armed = State(initialValue: armed)
        _snap = State(initialValue: LadyRedSnapshot(synth))
    }

    var body: some View {
        GeometryReader { space in
            let size = LadyRed.editorSize
            let scale = max(0.1, min(space.size.width / size.width, space.size.height / size.height))
            panel
                .frame(width: size.width, height: size.height)
                .scaleEffect(scale)
                .frame(width: space.size.width, height: space.size.height)
        }
        .background(theme.surfaceBgBase)
        .onReceive(poll) { _ in refresh() }
    }

    private func refresh() {
        let next = LadyRedSnapshot(synth)
        if next != snap { snap = next }
    }
    private func edit(_ change: () -> Void) { change(); refresh() }

    private var panel: some View {
        VStack(spacing: 8) {
            topBar
            morphBar
            HStack(spacing: 8) { modEnv; osc1; osc2; lfo }
            HStack(spacing: 8) { filter; filterEnv; ampAndSlot }
        }
        .padding(.horizontal, 12)
        .padding(.top, 11)
        .padding(.bottom, 10)
        .overlay(alignment: .top) {
            LinearGradient(colors: [RedInk.crimson, RedInk.bright, RedInk.crimson], startPoint: .leading, endPoint: .trailing)
                .frame(height: 3)
        }
    }

    // MARK: - 上の 2 段

    private var topBar: some View {
        HStack(spacing: 10) {
            Capsule().fill(RedInk.crimson).frame(width: 5, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text("LADY RED").font(.system(size: 17, weight: .heavy)).tracking(1.5).foregroundColor(theme.textPrimary)
                Text("4-SLOT ANALOG · FM · WAVETABLE").font(LadylandFont.chip).foregroundColor(theme.textTertiary)
            }
            .fixedSize()
            Text(LadyRedPreset.factory[snap.preset].name).font(LadylandFont.deskCaption).lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .withPopUpMenuIndicator()
                .padding(.horizontal, 8)
                .frame(width: 200, height: 26)
                .background(theme.surfaceBgEmphasis, in: RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
                .popUpMenu(help: language.text("Preset", "プリセット", "Klangprogramm")) {
                    LadyRedPreset.factory.enumerated().map { index, preset in
                        .action(preset.name, checked: index == snap.preset) { edit { synth.applyPreset(index) } }
                    }
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(String(format: "%.1f kHz", snap.rate / 1000))
                Text(language.text("\(snap.live.activeVoices) voices", "\(snap.live.activeVoices) ボイス",
                                   "\(snap.live.activeVoices) Stimmen"))
            }
            .font(LadylandFont.chip.monospacedDigit())
            .foregroundColor(theme.textSecondary)
            .frame(width: 58, alignment: .leading)
            Spacer(minLength: 0)
            Text("SLOTS").font(LadylandFont.chipBold).foregroundColor(theme.textTertiary).fixedSize()
            HStack(spacing: 5) { ForEach(0..<LadyRed.slotCount, id: \.self, content: slotButton) }
        }
        .frame(height: 36)
    }

    private func slotButton(_ slot: Int) -> some View {
        let focused = snap.focus == slot, on = snap.enabled[slot], name = Self.slotNames[slot]
        let onlyActive = on && snap.enabled.filter { $0 }.count == 1
        let shape = RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
        return HStack(spacing: 0) {
            Button { edit { LadyRedSlotAction.apply(.toggleLayer(slot), to: synth) } } label: {
                ZStack {
                    focused && on ? RedInk.crimson.opacity(0.65) : theme.surfaceBgEmphasis
                    Circle()
                        .fill(on ? RedInk.bright : theme.surfaceBgBase)
                        .overlay(Circle().strokeBorder(on ? .white.opacity(0.85) : theme.textTertiary, lineWidth: 1.2))
                        .shadow(color: on ? RedInk.bright.opacity(0.75) : .clear, radius: 3)
                        .frame(width: 10, height: 10)
                }
                .frame(width: 26, height: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .help(onlyActive
                ? language.text("Slot \(name) stays on (turn on another slot first to mute it)",
                                "Slot \(name) は最後の 1 枚のため ON 固定（他の Slot を ON にすると外せます）",
                                "Slot \(name) bleibt aktiv (zuerst anderen Slot einschalten)")
                : language.text("Layer slot \(name) on / off",
                                "Slot \(name) の重ね発音 ON / OFF",
                                "Slot \(name) Ebene ein / aus"))
            .accessibilityLabel(language.text("Slot \(name) layer", "Slot \(name) の発音", "Slot \(name) Ebene"))
            .accessibilityAddTraits(on ? .isSelected : [])

            Rectangle()
                .fill(focused ? RedInk.bright.opacity(0.45) : theme.surfaceBorderSubtle)
                .frame(width: 1, height: 30)
                .allowsHitTesting(false)

            Button { edit { LadyRedSlotAction.apply(.selectOrToggle(slot), to: synth) } } label: {
                ZStack {
                    focused
                        ? (on ? RedInk.crimson.opacity(0.9) : RedInk.crimson.opacity(0.22))
                        : (on ? theme.surfaceSurface : theme.surfaceBgEmphasis)
                    Text(name)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(focused ? .white : (on ? theme.textPrimary : theme.textTertiary))
                }
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .help(focused
                ? language.text("Slot \(name) (\(snap.labels[slot])) — click again to toggle layer on / off",
                                "Slot \(name)（\(snap.labels[slot])）編集中 — もう一度押すと発音 ON / OFF",
                                "Slot \(name) (\(snap.labels[slot])) — erneut klicken für Ebene ein / aus")
                : language.text("Edit slot \(name): \(snap.labels[slot])",
                                "Slot \(name) を編集: \(snap.labels[slot])",
                                "Slot \(name) bearbeiten: \(snap.labels[slot])"))
            .accessibilityLabel(language.text("Edit slot \(name)", "Slot \(name) を編集", "Slot \(name) bearbeiten"))
            .accessibilityAddTraits(focused ? .isSelected : [])
        }
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                focused ? RedInk.bright : (on ? RedInk.crimson.opacity(0.5) : theme.surfaceBorderSubtle),
                lineWidth: focused ? 1.5 : 1)
                .allowsHitTesting(false)
        )
    }
    private static let slotNames = ["A", "B", "C", "D"]

    private func sourceName(_ source: LadyRedMorphSource) -> String {
        switch source {
        case .wheel: "WHEEL"
        case .aftertouch: "POLY AT"
        case .velocity: "VELOCITY"
        }
    }

    private var morphBar: some View {
        HStack(spacing: 6) {
            Text("MORPH ASSIGN:").font(LadylandFont.chipBold).foregroundColor(theme.textTertiary)
            ForEach(LadyRedMorphSource.allCases, id: \.self) { source in
                let active = armed == source, ink = RedInk.source(source)
                Button { armed = active ? nil : source } label: {
                    HStack(spacing: 5) {
                        Circle().fill(ink).frame(width: 6, height: 6)
                        Text(sourceName(source)).font(LadylandFont.chipBold)
                    }
                    .foregroundColor(active ? .black : theme.textPrimary)
                    .padding(.horizontal, 9)
                    .frame(height: 20)
                    .background(active ? ink : theme.surfaceBgEmphasis, in: RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
            Text(armed.map { source in
                language.text("Drag a knob to set its \(sourceName(source)) range · double-click clears",
                              "ノブを回すと \(sourceName(source)) の変化幅になる・ダブルクリックで消す",
                              "Regler ziehen: \(sourceName(source))-Bereich · Doppelklick löscht")
            } ?? "")
            .font(LadylandFont.chip).foregroundColor(theme.textSecondary).lineLimit(1)
            Spacer(minLength: 0)
            Text("Wheel").font(LadylandFont.chip).foregroundColor(theme.textSecondary)
            Slider(value: Binding(get: { snap.live.wheel }, set: { value in edit { synth.setWheel(value) } }), in: 0...1)
                .controlSize(.mini)
                .tint(RedInk.source(.wheel))
                .frame(width: 110)
                .accessibilityLabel("Mod Wheel")
            Button { edit { synth.clearMorph() } } label: {
                Text(language.text("Clear Morph", "Morph を消去", "Morph löschen"))
                    .font(LadylandFont.chipHeading)
                    .foregroundColor(snap.hasMorph ? theme.textPrimary : theme.textDisabled)
                    .padding(.horizontal, 8)
                    .frame(height: 20)
                    .background(theme.surfaceBgEmphasis, in: RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
            }
            .buttonStyle(.plain)
            .disabled(!snap.hasMorph)
            .help(language.text("Clear every morph of this slot", "この Slot の Morph をすべて消す", "Alle Morphs dieses Slots löschen"))
        }
        .frame(height: 24)
    }

    // MARK: - 8 モジュール

    private var modEnv: some View {
        module("MOD ENV (AD)", width: 152) {
            HStack(spacing: 2) { knob(.modAttack, "Attack"); knob(.modDecay, "Decay"); knob(.modAmount, "Amount") }
            Spacer(minLength: 0)
            chips(.modDest, ["OSC2", "FM", "PW"])
        }
    }
    private var osc1: some View {
        module("OSCILLATOR 1", width: 142) {
            HStack(spacing: 0) {
                knob(.osc1PW, "PW", size: 48)
                knob(.wtPos, "WT Pos", size: 48).opacity(snap.usesWavetable ? 1 : 0.4)
            }
            Spacer(minLength: 0)
            tablePicker
            glyphChips(.osc1Wave)
        }
    }
    /// 両 OSC が共有する表。どちらも Wavetable でなければ押せない
    private var tablePicker: some View {
        let names = LadyRedParameter.wtTable.choices ?? [], selected = snap.choice(.wtTable)
        return HStack(spacing: 5) {
            LadyRedGlyph.wavetable.stroke(theme.textSecondary, lineWidth: 1).frame(width: 14, height: 11)
            Text(names[selected]).font(LadylandFont.chipHeading).foregroundColor(theme.textPrimary).lineLimit(1)
            Spacer(minLength: 0)
        }
        .withPopUpMenuIndicator()
        .padding(.horizontal, 6)
        .frame(height: 20)
        .background(theme.surfaceBgEmphasis, in: RoundedRectangle(cornerRadius: 3))
        .popUpMenu(help: LadyRedParameter.wtTable.label(language)) {
            names.enumerated().map { index, name in
                .action(name, checked: index == selected) { edit { synth.setValue(.wtTable, Float(index)) } }
            }
        }
        .disabled(!snap.usesWavetable)
        .opacity(snap.usesWavetable ? 1 : 0.4)
    }
    private var osc2: some View {
        module("OSCILLATOR 2 & INTERMOD", width: 350) {
            HStack(spacing: 0) {
                knob(.osc2Pitch, snap.choice(.ratioMode) == 1 ? "Ratio" : "Pitch", size: 48)
                knob(.osc2Fine, snap.choice(.osc2Wave) == 4 ? "Color" : "Fine")
                knob(.oscMix, "Mix")
                knob(.fmAmount, "FM", size: 48)
                knob(.bite95, "DAC Bite", size: 48)
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                glyphChips(.osc2Wave)
                chips(.unison, ["Uni ×1", "×2", "×4"]).frame(width: 118)
            }
            HStack(spacing: 4) {
                toggle(.ratioMode, "RATIO")
                toggle(.hardSync, "SYNC 1→2")
                toggle(.ringMod, "RING")
                toggle(.osc2KbdTrack, "KBD")
            }
        }
    }
    private var lfo: some View {
        module("LFO 1", width: nil) {
            HStack { Spacer(minLength: 0); knob(.lfoRate, "Rate"); knob(.lfoAmount, "Amount"); Spacer(minLength: 0) }
            Spacer(minLength: 0)
            glyphChips(.lfoWave)
            chips(.lfoDest, ["PITCH", "FILT", "PW", "FM"])
        }
    }
    private var filter: some View {
        module("GLASS SVF FILTER & DISTORTION", width: 338) {
            HStack(alignment: .bottom, spacing: 0) {
                knob(.cutoff, "Cutoff", size: 74)
                knob(.resonance, "Reso", size: 48)
                knob(.filterEnvAmt, "Env Amt", size: 48)
                knob(.keyTrack, "Key Trk")
                knob(.distortion, "Dist")
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                glyphChips(.filterMode)
                toggle(.velToFilter, "VEL→F").frame(width: 58)
            }
        }
    }
    private var filterEnv: some View {
        module("FILTER ENV (SNAP)", width: 206) {
            HStack(spacing: 0) {
                knob(.fAttack, "A"); knob(.fDecay, "D", size: 46); knob(.fSustain, "S"); knob(.fRelease, "R")
            }
            Spacer(minLength: 0)
            EnvelopeShape(a: snap.base(.fAttack), d: snap.base(.fDecay), s: snap.base(.fSustain), r: snap.base(.fRelease))
                .stroke(RedInk.bright, lineWidth: 1.5).frame(height: 40)
        }
    }
    private var ampAndSlot: some View {
        module("AMP ENV & SLOT \(Self.slotNames[snap.focus])", trailing: snap.labels[snap.focus], width: nil) {
            HStack(spacing: 0) {
                knob(.aAttack, "A"); knob(.aDecay, "D"); knob(.aSustain, "S"); knob(.aRelease, "R")
                Divider().padding(.vertical, 6)
                knob(.slotPan, "Pan"); knob(.slotLevel, "Level")
            }
            Spacer(minLength: 0)
            EnvelopeShape(a: snap.base(.aAttack), d: snap.base(.aDecay), s: snap.base(.aSustain), r: snap.base(.aRelease))
                .stroke(RedInk.bright, lineWidth: 1.5).frame(height: 24)
            HStack(spacing: 6) {
                Text(language.text("OCTAVE", "オクターブ", "OKTAVE")).font(LadylandFont.chip).foregroundColor(theme.textTertiary)
                chips(.slotOctave, ["-2", "-1", "0", "+1", "+2"])
            }
        }
    }

    private func module(_ title: String, trailing: String = "", width: CGFloat?,
                        @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).foregroundColor(theme.textSecondary)
                Spacer(minLength: 4)
                Text(trailing).foregroundColor(RedInk.bright)
            }
            .font(LadylandFont.chipBold).lineLimit(1)
            content()
        }
        .padding(9)
        .frame(width: width)
        .frame(maxWidth: width == nil ? .infinity : nil, maxHeight: .infinity, alignment: .top)
        .background(theme.surfaceBgSubtle)
        .overlay(alignment: .top) { RedInk.crimson.opacity(0.55).frame(height: 1.5) }
        .clipShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
    }

    // MARK: - 部品

    private func knob(_ id: LadyRedParameter, _ title: String, size: CGFloat = 38) -> some View {
        LadyRedKnob(id: id, title: title, size: size, snap: snap, armed: armed) { value in
            edit {
                if let armed { synth.setMorph(armed, id, Float(value)) } else { synth.setValue(id, id.physical(value)) }
            }
        } reset: {
            edit { if let armed { synth.setMorph(armed, id, 0) } else { synth.setValue(id, id.initial) } }
        }
    }

    private func chips(_ id: LadyRedParameter, _ names: [String]) -> some View {
        let selected = snap.choice(id)
        return HStack(spacing: 2) {
            ForEach(names.indices, id: \.self) { index in
                chip(on: index == selected) { synth.setValue(id, id.range.lowerBound + Float(index)) } label: { Text(names[index]) }
                    .accessibilityLabel("\(id.label(language)) \(id.choices?[index] ?? names[index])")
            }
        }
        .help(id.label(language))
    }
    /// 線アイコンの選択肢。名前はヘルプと読み上げが持つ
    private func glyphChips(_ id: LadyRedParameter) -> some View {
        let selected = snap.choice(id), glyphs = LadyRedGlyph.glyphs(for: id)
        return HStack(spacing: 2) {
            ForEach(glyphs.indices, id: \.self) { index in
                let glyph = glyphs[index], name = "\(id.label(language)): \(glyph.name(language))"
                chip(on: index == selected) { synth.setValue(id, Float(index)) } label: {
                    HStack(spacing: 2) {
                        glyph.stroke(style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
                            .frame(width: 16, height: 10)
                        if let badge = glyph.badge { Text(badge).font(.system(size: 7, weight: .bold)) }
                    }
                }
                .help(name)
                .accessibilityLabel(name)
            }
        }
    }
    private func toggle(_ id: LadyRedParameter, _ name: String) -> some View {
        let on = snap.choice(id) == 1
        return chip(on: on) { synth.setValue(id, on ? 0 : 1) } label: { Text(name) }
            .help(id.label(language))
            .accessibilityLabel(id.label(language))
    }
    private func chip(on: Bool, action: @escaping () -> Void, @ViewBuilder label: () -> some View) -> some View {
        Button { edit(action) } label: {
            label()
                .font(LadylandFont.chipHeading).lineLimit(1).minimumScaleFactor(0.8)
                .foregroundColor(on ? .white : theme.textSecondary)
                .frame(maxWidth: .infinity).frame(height: 20)
                .background(on ? RedInk.crimson : theme.surfaceBgEmphasis, in: RoundedRectangle(cornerRadius: 3))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// 270° のノブ。内側 = ベース値、外周 = Morph の行き先、白い点 = いまの実効位置
private struct LadyRedKnob: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let id: LadyRedParameter
    let title: String
    let size: CGFloat
    let snap: LadyRedSnapshot
    let armed: LadyRedMorphSource?
    /// 通常は正規化値（0…1）、アーム中は Δ（-1…+1）
    let change: (Double) -> Void
    let reset: () -> Void
    /// 掴んだ位置・そのときの値・そのときのアーム
    @State private var drag: (origin: CGPoint, start: Double)?

    private var current: Double { armed.map { snap.delta($0, id) } ?? snap.base(id) }
    private var range: ClosedRange<Double> { armed == nil ? 0...1 : -1...1 }
    private var readout: String {
        guard let armed else { return snap.display(id) }
        let delta = snap.delta(armed, id)
        return delta == 0 ? "–" : String(format: "Δ%+.0f%%", delta * 100)
    }

    var body: some View {
        VStack(spacing: 1) {
            HStack(spacing: 3) {
                if id.isFace { Text("P1").font(.system(size: 7, weight: .bold)).foregroundColor(RedInk.bright.opacity(0.8)) }
                Text(title).font(LadylandFont.chipHeading).foregroundColor(theme.textSecondary)
            }
            .lineLimit(1).fixedSize()
            Canvas { context, area in draw(&context, area) }
                .frame(width: size + 10, height: size + 6)
            Text(readout)
                .font(LadylandFont.chip.monospacedDigit())
                .foregroundColor(armed.map { snap.delta($0, id) == 0 ? theme.textTertiary : RedInk.source($0) } ?? theme.textPrimary)
                .lineLimit(1).fixedSize()
        }
        .frame(minWidth: 0, maxWidth: .infinity)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 1)
            .onChanged { move in
                if drag?.origin != move.startLocation { drag = (move.startLocation, current) }
                guard let start = drag?.start else { return }
                change(LadyRedKnobMath.dragged(
                    from: start, by: Double(move.translation.width - move.translation.height),
                    fine: NSEvent.modifierFlags.contains(.shift), in: range))
            }
            .onEnded { _ in drag = nil })
        .simultaneousGesture(TapGesture(count: 2).onEnded(reset))
        .help(language.text("\(id.label(language)) — drag, Shift for fine, double-click to reset",
                            "\(id.label(language)) — ドラッグで調整、Shift で微調整、ダブルクリックで初期値",
                            "\(id.label(language)) — ziehen, Shift für fein, Doppelklick setzt zurück"))
        .accessibilityElement()
        .accessibilityLabel(id.label(language))
        .accessibilityValue(readout)
        .accessibilityAdjustableAction { direction in
            change(min(range.upperBound, max(range.lowerBound, current + (direction == .increment ? 0.05 : -0.05))))
        }
    }

    private func draw(_ context: inout GraphicsContext, _ area: CGSize) {
        let center = CGPoint(x: area.width / 2, y: area.height / 2 + 1)
        let outer = size / 2 + 1, ring = outer - 5.5, face = ring - 4
        func angle(_ n: Double) -> Angle { .degrees(135 + 270 * min(1, max(0, n))) }
        func point(_ n: Double, _ radius: CGFloat) -> CGPoint {
            CGPoint(x: center.x + radius * cos(angle(n).radians), y: center.y + radius * sin(angle(n).radians))
        }
        func arc(_ from: Double, _ to: Double, _ radius: CGFloat) -> Path {
            Path { $0.addArc(center: center, radius: radius, startAngle: angle(min(from, to)),
                             endAngle: angle(max(from, to)), clockwise: false) }
        }
        let base = snap.base(id)
        context.stroke(arc(0, 1, ring), with: .color(theme.surfaceBorder), lineWidth: 3)
        context.stroke(arc(id.isBipolar ? 0.5 : 0, base, ring), with: .color(RedInk.crimson), lineWidth: 3)
        // 3 本の Morph は半径をずらし、同じ向きでも重なって消えないようにする
        for source in LadyRedMorphSource.allCases {
            let delta = snap.delta(source, id)
            guard delta != 0 else { continue }
            let dimmed = armed != nil && armed != source
            context.stroke(arc(base, base + delta, outer - 2 + CGFloat(source.rawValue) * 2),
                           with: .color(RedInk.source(source).opacity(dimmed ? 0.35 : 1)), lineWidth: 1.6)
        }
        let disc = CGRect(x: center.x - face, y: center.y - face, width: face * 2, height: face * 2)
        context.fill(Path(ellipseIn: disc), with: .color(theme.surfaceBgEmphasis))
        context.stroke(Path(ellipseIn: disc), with: .color(armed.map(RedInk.source)?.opacity(0.6) ?? theme.surfaceBorderSubtle), lineWidth: 1)
        context.stroke(Path { $0.move(to: point(base, face * 0.35)); $0.addLine(to: point(base, face - 1)) },
                       with: .color(theme.textPrimary), style: StrokeStyle(lineWidth: 2, lineCap: .round))
        if let live = snap.moving(id) {
            let p = point(live, ring)
            let dot = Path(ellipseIn: CGRect(x: p.x - 2.75, y: p.y - 2.75, width: 5.5, height: 5.5))
            context.fill(dot, with: .color(.white))
            context.stroke(dot, with: .color(.black.opacity(0.5)), lineWidth: 0.5)
        }
    }
}

/// ADSR の形（時間は対数の正規化値で並べる）
private struct EnvelopeShape: Shape {
    let a: Double, d: Double, s: Double, r: Double
    func path(in rect: CGRect) -> Path {
        let unit = rect.width / 4
        func at(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: rect.minX + x * unit, y: rect.maxY - y * rect.height) }
        return Path { path in
            path.move(to: at(0, 0))
            path.addLine(to: at(a, 1))
            path.addQuadCurve(to: at(a + d, s), control: at(a + d * 0.3, s))
            path.addLine(to: at(3, s))
            path.addQuadCurve(to: at(3 + r, 0), control: at(3 + r * 0.3, 0))
        }
    }
}
