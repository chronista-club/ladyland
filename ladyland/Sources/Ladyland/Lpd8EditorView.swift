//! LPD8 mk2 プログラムエディタ UI（design/06 §8、設定ウィンドウ LPD8 タブ内）。
//!
//! 実機の物理配置に合わせたパッドグリッド（上段 = Pad 5-8 / 下段 = Pad 1-4）、
//! ノブ 8 行、グローバル設定、プリセット保存/適用。
//! 「読み込み → 目視 → 編集 → 書き込み（確認 + GET-back 照合）」の一方向フロー。

import AppKit
import CreoUI
import Lpd8Kit
import SwiftUI

struct Lpd8EditorView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    /// 4 プログラム一括書き込みの確認ダイアログ
    @State private var burnAll = false

    @ObservedObject var editor: Lpd8EditorModel
    @State private var presetName = ""
    @State private var selectedPreset = ""
    @State private var confirmWrite = false

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
            header

            if editor.program != nil {
                padGrid
                knobRows
                globalRow
                presetRow
                writeRow
            } else {
                Text(language.text(
                    "Choose Read to retrieve the current settings from the device.",
                    "「読み込み」で実機の今の設定を取得（実機バイトが正）",
                    "Mit „Lesen“ die aktuellen Geräteeinstellungen abrufen."
                ))
                    .font(LadylandFont.deskCaption)
                    .foregroundColor(theme.textTertiary)
            }
        }
    }

    private var header: some View {
        HStack(spacing: CreoUITokens.spacingM) {
            Text(language.text("Program Editor", "プログラムエディタ", "Programm-Editor"))
                .font(LadylandFont.deskHeading)
                .foregroundColor(theme.textPrimary)

            Picker(language.text("Program", "プログラム", "Programm"), selection: $editor.selectedProgram) {
                ForEach(1...4, id: \.self) { Text("\($0)").tag($0) }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 160)
            .labelsHidden()

            Button(language.text("Read", "読み込み", "Lesen")) { editor.read() }

            // **プログラムごとに番号をばらす**（mako 裁定 2026-08-04）。
            // LPD8 は切替を MIDI で通知しないので、番号が重なっていると
            // どのプログラムから来たか分からない。当てた後に書き込む
            Button(language.text("Apply Ladyland Numbers", "ladyland の番号を当てる", "Ladyland-Nummern anwenden")) { editor.applyLadylandNumbers() }
                .disabled(editor.program == nil)
                .help(language.text(
                    "Replace CC and note numbers for PROG \(editor.selectedProgram)",
                    "PROG \(editor.selectedProgram) 用の CC / ノートに差し替える",
                    "CC- und Notennummern für PROG \(editor.selectedProgram) ersetzen"
                )
                    + language.text(" (use Write to send to the device)", "（書き込みは別ボタン）", " (mit „Schreiben“ ans Gerät senden)"))

            // **4 プログラムまとめて焼く** — GET → 当てる → SET を 1-4 で回す
            Button(language.text("Write All 4 Programs", "4 プログラムに焼く", "Alle 4 Programme schreiben"), role: .destructive) { burnAll = true }
                .confirmationDialog(
                    language.text(
                        "Overwrite PROG 1–4?",
                        "PROG 1-4 をまとめて書き換える",
                        "PROG 1–4 überschreiben?"
                    ), isPresented: $burnAll, titleVisibility: .visible
                ) {
                    Button(language.text("Write", "焼く", "Schreiben"), role: .destructive) { editor.burnAllPrograms() }
                    Button(language.text("Cancel", "やめる", "Abbrechen"), role: .cancel) {}
                } message: {
                    Text(language.text(
                        "Ladyland will overwrite the note and CC numbers for every program.",
                        "各プログラムのノート番号と CC が ladyland の規約で上書きされます。",
                        "Ladyland überschreibt die Noten- und CC-Nummern aller Programme."
                    )
                        + language.text(
                            " Device colors and channels are retained.\n",
                            "色やチャンネルは実機の設定を引き継ぎます。\n",
                            " Farben und Kanäle des Geräts bleiben erhalten.\n"
                        )
                        + language.text(
                            "PROG1 knobs CC79–86 / PROG2 87–94 / PROG3 102–109 / PROG4 110–117",
                            "PROG1 ノブ CC79-86 / PROG2 87-94 / PROG3 102-109 / PROG4 110-117",
                            "PROG1 Regler CC79–86 / PROG2 87–94 / PROG3 102–109 / PROG4 110–117"
                        ))
                }

            phaseLabel
            Spacer()
        }
    }

    @ViewBuilder
    private var phaseLabel: some View {
        switch editor.phase {
        case .idle:
            if editor.isDirty, editor.program != nil {
                Text(language.text("Unwritten Changes", "未書き込みの変更あり", "Ungeschriebene Änderungen"))
                    .font(LadylandFont.deskCaption)
                    .foregroundColor(theme.semanticWarningText)
            }
        case .reading: Text(language.text("Reading…", "読み込み中…", "Wird gelesen …")).font(LadylandFont.deskCaption)
        case .writing: Text(language.text("Writing…", "書き込み中…", "Wird geschrieben …")).font(LadylandFont.deskCaption)
        case .verifying: Text(language.text("Verifying…", "照合中…", "Wird überprüft …")).font(LadylandFont.deskCaption)
        case .verified:
            Text(language.text("✓ Write Verified", "✓ 書き込み照合 OK", "✓ Schreibvorgang bestätigt"))
                .font(LadylandFont.deskCaption)
                .foregroundColor(theme.textSecondary)
        case .error(let message):
            Text(editor.failureCopy?.resolve(in: language) ?? message)
                .font(LadylandFont.deskCaption)
                .foregroundColor(theme.semanticWarningText)
        }
    }

    /// 実機の物理配置: 上段 = Pad 5-8（entry 4-7）、下段 = Pad 1-4（entry 0-3）
    private var padGrid: some View {
        VStack(spacing: CreoUITokens.spacingS) {
            HStack(spacing: CreoUITokens.spacingS) {
                ForEach(4..<8, id: \.self) { padCell($0) }
            }
            HStack(spacing: CreoUITokens.spacingS) {
                ForEach(0..<4, id: \.self) { padCell($0) }
            }
        }
    }

    private func padCell(_ index: Int) -> some View {
        let pad = padBinding(index)
        return VStack(spacing: 2) {
            Text("Pad \(index + 1)")
                .font(LadylandFont.deskCaption.bold())
                .foregroundColor(theme.textSecondary)
            stepper("note", value: pad.note, in: 0...127)
            stepper("CC", value: pad.cc, in: 0...127)
            stepper("PC", value: pad.programChange, in: 0...127)
            channelStepper(value: pad.channel)
            HStack(spacing: CreoUITokens.spacingS) {
                colorWell("off", value: pad.offColor)
                colorWell("on", value: pad.onColor)
            }
        }
        .padding(CreoUITokens.spacingS)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                .fill(theme.surfaceSurface)
        )
    }

    private var knobRows: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(0..<8, id: \.self) { index in
                let knob = knobBinding(index)
                HStack(spacing: CreoUITokens.spacingM) {
                    Text("K\(index + 1)")
                        .font(LadylandFont.deskNumber.bold())
                        .frame(width: 24, alignment: .leading)
                    stepper("CC", value: knob.cc, in: 0...127)
                    channelStepper(value: knob.channel)
                    stepper("min", value: knob.min, in: 0...127)
                    stepper("max", value: knob.max, in: 0...127)
                }
            }
        }
        .foregroundColor(theme.textSecondary)
    }

    private var globalRow: some View {
        HStack(spacing: CreoUITokens.spacingM) {
            if let program = editor.program {
                Stepper(
                    language.text(
                        "Global Channel \(Int(program.globalChannel) + 1)",
                        "グローバル ch \(Int(program.globalChannel) + 1)",
                        "Globaler Kanal \(Int(program.globalChannel) + 1)"
                    ),
                    value: Binding(
                        get: { Int(editor.program?.globalChannel ?? 0) },
                        set: { editor.program?.globalChannel = UInt8($0) }
                    ), in: 0...15
                )
                Picker(language.text("Pressure", "プレッシャー", "Druck"), selection: Binding(
                    get: { Int(editor.program?.pressureMessage ?? 0) },
                    set: { editor.program?.pressureMessage = UInt8($0) }
                )) {
                    Text(language.text("Off", "オフ", "Aus")).tag(0)
                    Text(language.text("Channel", "チャンネル", "Kanal")).tag(1)
                    Text(language.text("Poly", "ポリ", "Poly")).tag(2)
                }
                .frame(maxWidth: 180)
                Toggle(language.text("Full Level", "フルレベル", "Voller Pegel"), isOn: Binding(
                    get: { editor.program?.fullLevel ?? false },
                    set: { editor.program?.fullLevel = $0 }
                ))
                Toggle(language.text("Toggle", "トグル", "Umschalten"), isOn: Binding(
                    get: { editor.program?.toggle ?? false },
                    set: { editor.program?.toggle = $0 }
                ))
            }
        }
        .font(LadylandFont.deskCaption)
    }

    private var presetRow: some View {
        HStack(spacing: CreoUITokens.spacingM) {
            TextField(language.text("Preset Name", "プリセット名", "Preset-Name"), text: $presetName)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 160)
            Button(language.text("Save", "保存", "Speichern")) {
                editor.savePreset(name: presetName)
                presetName = ""
            }
            .disabled(presetName.isEmpty || editor.program == nil)

            if !editor.presets.isEmpty {
                Picker(language.text("Preset", "プリセット", "Preset"), selection: $selectedPreset) {
                    Text(language.text("(Preset)", "(プリセット)", "(Preset)")).tag("")
                    ForEach(editor.presets, id: \.self) { Text($0).tag($0) }
                }
                .frame(maxWidth: 180)
                .labelsHidden()
                Button(language.text("Apply", "適用", "Anwenden")) { editor.applyPreset(name: selectedPreset) }
                    .disabled(selectedPreset.isEmpty)
                    .help(language.text(
                        "Load into the working copy. Choose Write to update the device.",
                        "working copy に読み込む（実機には「書き込み」で反映）",
                        "In die Arbeitskopie laden. Mit „Schreiben“ das Gerät aktualisieren."
                    ))
            }
        }
    }

    private var writeRow: some View {
        HStack {
            Spacer()
            Button(language.text(
                "Write Program \(editor.selectedProgram)",
                "プログラム \(editor.selectedProgram) へ書き込み",
                "Programm \(editor.selectedProgram) schreiben"
            ), role: .destructive) {
                confirmWrite = true
            }
            .disabled(!editor.isDirty)
            .confirmationDialog(
                language.text(
                    "This will overwrite Program \(editor.selectedProgram) on the device.",
                    "プログラム \(editor.selectedProgram) を本体に書き込みます。実機側の設定は上書きされます。",
                    "Programm \(editor.selectedProgram) wird auf dem Gerät überschrieben."
                ),
                isPresented: $confirmWrite, titleVisibility: .visible
            ) {
                Button(language.text("Write", "書き込む", "Schreiben"), role: .destructive) { editor.write() }
                Button(language.text("Cancel", "やめる", "Abbrechen"), role: .cancel) {}
            }
        }
    }

    // MARK: - Binding ヘルパー

    private func padBinding(_ index: Int) -> Binding<Lpd8Pad> {
        Binding(
            get: {
                editor.program?.pads[index]
                    ?? Lpd8Pad(note: 0, cc: 0, programChange: 0, channel: 0x10,
                               offColor: .off, onColor: .off)
            },
            set: { editor.program?.pads[index] = $0 }
        )
    }

    private func knobBinding(_ index: Int) -> Binding<Lpd8Knob> {
        Binding(
            get: { editor.knobs(index) },
            set: { editor.program?.knobs[index] = $0 }
        )
    }

    private func stepper(_ label: String, value: Binding<UInt8>, in range: ClosedRange<Int>)
        -> some View {
        Stepper(
            "\(label) \(value.wrappedValue)",
            value: Binding(get: { Int(value.wrappedValue) }, set: { value.wrappedValue = UInt8($0) }),
            in: range
        )
        .font(LadylandFont.deskNumber)
    }

    /// チャンネル: ワイヤ 0-15 = ch1-16、0x10 = グローバルに従う（GL）
    private func channelStepper(value: Binding<UInt8>) -> some View {
        Stepper(
            "ch \(value.wrappedValue == 0x10 ? "GL" : String(value.wrappedValue + 1))",
            value: Binding(get: { Int(value.wrappedValue) }, set: { value.wrappedValue = UInt8($0) }),
            in: 0...16
        )
        .font(LadylandFont.deskNumber)
    }

    private func colorWell(_ label: String, value: Binding<Rgb8>) -> some View {
        ColorPicker(label, selection: Binding(
            get: { Color(rgb8: value.wrappedValue) },
            set: { value.wrappedValue = Rgb8(color: $0) }
        ), supportsOpacity: false)
        .font(LadylandFont.deskCaption)
    }
}

extension Lpd8EditorModel {
    /// View 用の安全な knob アクセス
    func knobs(_ index: Int) -> Lpd8Knob {
        program?.knobs[index] ?? Lpd8Knob(cc: 0, channel: 0x10, min: 0, max: 127)
    }
}

// MARK: - Rgb8 ⇄ SwiftUI Color

extension Color {
    init(rgb8: Rgb8) {
        self.init(
            red: Double(rgb8.r) / 255,
            green: Double(rgb8.g) / 255,
            blue: Double(rgb8.b) / 255
        )
    }
}

extension Rgb8 {
    init(color: Color) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? .black
        self.init(
            UInt8(max(0, min(255, ns.redComponent * 255))),
            UInt8(max(0, min(255, ns.greenComponent * 255))),
            UInt8(max(0, min(255, ns.blueComponent * 255)))
        )
    }
}
