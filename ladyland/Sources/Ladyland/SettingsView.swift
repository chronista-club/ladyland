//! 設定ウィンドウの中身（design/06 §8）。
//!
//! ⚠️ **ROTO は L sidebar のタブへ移した**（mako 要望 2026-08-06
//! 「Keystage / LPD8 / ROTO のタブにしよう」）。ここには置かない —
//! 同じものが 2 か所にあると、どちらを直したか分からなくなる
//! （`Colors.assigned` を「効かない設定を並べておく方が害が大きい」で
//! 設定 UI から外した前例と同じ判断）。
//!
//! タブ構成:
//!   オーディオ出力 — 出力デバイスの一覧と切替（PR: audio-output-switch で実装）
//!   LPD8          — LED フィードバック設定とプログラムエディタ（後続 PR で実装）

import CreoUI
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable, Sendable {
    case midiGear, audioOutput, lpd8, keyScale, appearance, workspace, window, snapshots

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .midiGear: return "pianokeys"
        case .audioOutput: return "speaker.wave.2"
        case .lpd8: return "square.grid.3x2.fill"
        case .keyScale: return "music.note"
        case .appearance: return "paintpalette"
        case .workspace: return "rectangle.3.group"
        case .window: return "macwindow"
        case .snapshots: return "square.and.arrow.up.on.square"
        }
    }

    func title(in language: AppLanguage) -> String {
        switch self {
        case .midiGear: language.text("MIDI Gear", "MIDI 機材", "MIDI-Geräte")
        case .audioOutput: language.text("Audio Output", "オーディオ出力", "Audio-Ausgang")
        case .lpd8: language.text("LPD8", "LPD8", "LPD8")
        case .keyScale: language.text("Key & Scale", "キー・スケール", "Tonart & Skala")
        case .appearance: language.text("Appearance", "外観", "Darstellung")
        case .workspace: language.text("Workspace", "操作画面", "Arbeitsbereich")
        case .window: language.text("Window", "ウィンドウ", "Fenster")
        case .snapshots: language.text("Snapshots", "スナップショット", "Snapshots")
        }
    }
}

/// オーディオ出力タブ — デバイス一覧から選んで即切替（design/06 §8）
struct AudioOutputSettingsView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
            Text(language.text("Output Device", "出力デバイス", "Ausgabegerät"))
                .font(LadylandFont.deskHeading)
                .foregroundColor(theme.textPrimary)

            Picker(language.text("Output Device", "出力デバイス", "Ausgabegerät"), selection: Binding(
                get: { appState.rack.outputDeviceUID ?? "" },
                set: { appState.switchOutput(uid: $0) }
            )) {
                Text(language.text(
                    "Default (prefer L6max, then system default)",
                    "既定（L6max 優先 → OS 既定）",
                    "Standard (bevorzugt L6max, sonst Systemstandard)"
                )).tag("")
                ForEach(appState.outputDevices) { device in
                    Text(device.name).tag(device.uid)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            Text(language.text(
                "Switching briefly interrupts audio. Your choice is restored at launch, with the default used if the device is unavailable.",
                "切替時に音が一瞬途切れます。選択は保存され、次回起動時に再適用（デバイス不在時は既定へフォールバック）。",
                "Beim Umschalten wird der Ton kurz unterbrochen. Beim Start wird die Auswahl wiederhergestellt. Fehlt das Gerät, greift der Standard."
            ))
                .font(LadylandFont.deskCaption)
                .foregroundColor(theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()

            CueOutputSettingsSection()

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Cue 出力先（design/19）— Roving Probe の検聴を耳元のどこへ出すか。
/// 選択肢: ① 現在のモニター（In-Place・既定）② 現在の出力デバイスが 4ch 以上なら同一デバイスの
/// Out 3–4 … ③ 他に接続されている出力デバイス。選択は `window.kdl` に保存（マシン固有）
struct CueOutputSettingsSection: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState

    private var options: [(CueOutputDestination, String)] {
        let current = appState.currentOutputInfo
        var list: [(CueOutputDestination, String)] = [
            (.inPlaceMain, CueOutputDestination.inPlaceMain.localizedTitle(in: language))
        ]
        for start in current?.cueStereoPairStarts ?? [] {
            let dest = CueOutputDestination.sameDevicePair(startChannel: start)
            list.append((dest, dest.localizedTitle(in: language)))
        }
        for device in appState.outputDevices where device.uid != current?.uid {
            let dest = CueOutputDestination.separateDevice(uid: device.uid)
            list.append((dest, dest.localizedTitle(in: language, deviceName: device.name)))
        }
        // 保存済みの行き先が今は無い（デバイス不在・ch 不足）ときも、選択として残して見せる
        let saved = appState.rack.signalProbe.destination
        if !list.contains(where: { $0.0 == saved }) {
            let unavailable = language.text("unavailable", "接続なし", "nicht verfügbar")
            list.append((saved, saved.localizedTitle(in: language) + " (\(unavailable))"))
        }
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
            Text(language.text("Cue Output", "Cue 出力先", "Cue-Ausgang"))
                .font(LadylandFont.deskHeading)
                .foregroundColor(theme.textPrimary)

            Picker(language.text("Cue Output", "Cue 出力先", "Cue-Ausgang"), selection: Binding(
                get: { appState.rack.signalProbe.destination },
                set: { appState.setCueOutputDestination($0) }
            )) {
                ForEach(options, id: \.0) { option in
                    Text(option.1).tag(option.0)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            if appState.rack.signalProbe.cueRouteStatus == .unavailable {
                Label(
                    language.text(
                        "Cue output is unavailable — the probe stays silent while the main output keeps playing.",
                        "Cue 出力先を開けません — 検聴は無音のまま、メイン出力はそのまま鳴り続けます。",
                        "Cue-Ausgang nicht verfügbar — die Probe bleibt stumm, der Hauptausgang spielt weiter."
                    ),
                    systemImage: "exclamationmark.triangle"
                )
                .font(LadylandFont.deskCaption)
                .foregroundColor(theme.semanticWarningText)
            }

            Text(language.text(
                "In-Place briefly crossfades your current monitors to the probed signal, and turns off automatically on the Play stage or while bouncing. Out 3–4 on the same interface, or a separate device, keeps the main mix untouched. Saved in window.kdl.",
                "In-Place は現在のモニターを拍クロスフェードで検聴信号へ切り替えます（Play ステージ・WAV バウンス中は自動解除）。同一 IF の Out 3–4 や別デバイスを選ぶと、メインミックスに一切触れずに検聴できます（window.kdl に保存）。",
                "In-Place blendet die aktuellen Monitore im Takt auf das geprobte Signal über und schaltet sich auf der Play-Bühne oder beim Bouncen automatisch ab. Out 3–4 desselben Interfaces oder ein separates Gerät lassen den Hauptmix unberührt (gespeichert in window.kdl)."
            ))
                .font(LadylandFont.deskCaption)
                .foregroundColor(theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 外観タブ — 色の系統と明暗（mako 要望 2026-08-06「画面の UI テーマを作成しよう」）。
///
/// creo-ui の 8 テーマ（4 系統 × light/dark）から選ぶ。選択は `rack.json` に
/// 残り、次回起動で戻る。
///
/// ⚠️ **フォントサイズはここに出さない**。`LadylandFont` の 4 つの役割
/// （stage / desk / chip / log）は**視距離と役割で決まっていて好みではない** —
/// ステージから読めるかどうかは調整で壊せてはいけない。
struct AppearanceSettingsView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @ObservedObject private var store = ThemeStore.shared
    @ObservedObject private var languageStore = LanguageStore.shared
    @ObservedObject private var shortcutDisplayStore = ShortcutDisplayStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
            Text(language.text("Language", "言語", "Sprache"))
                .font(LadylandFont.deskHeading)
                .foregroundColor(theme.textPrimary)
            Picker(language.text("Language", "言語", "Sprache"), selection: $languageStore.language) {
                ForEach(AppLanguage.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .frame(maxWidth: 220)

            Divider()

            Text(language.text("Color Theme", "色の系統", "Farbthema"))
                .font(LadylandFont.deskHeading)
                .foregroundColor(theme.textPrimary)

            // **色そのものを見て選ぶ** — 名前で選ぶより速い
            VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
                ForEach(CreoThemeFamily.allCases, id: \.self) { family in
                    HStack(spacing: CreoUITokens.spacingS) {
                        Image(
                            systemName: store.family == family
                                ? "largecircle.fill.circle" : "circle"
                        )
                        .foregroundColor(
                            store.family == family ? theme.brandPrimary : theme.textTertiary)
                        Text(family.localizedLabel(in: language))
                            .font(LadylandFont.deskBody)
                            .foregroundColor(theme.textPrimary)
                        Spacer(minLength: CreoUITokens.spacingS)
                        ForEach(Array(family.swatch.enumerated()), id: \.offset) { _, color in
                            RoundedRectangle(cornerRadius: 3)
                                .fill(color)
                                .frame(width: 22, height: 14)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { store.family = family }
                }
            }

            Divider()

            Text(language.text("Appearance Mode", "明暗", "Hell / Dunkel"))
                .font(LadylandFont.deskHeading)
                .foregroundColor(theme.textPrimary)

            Picker(language.text("Appearance Mode", "明暗", "Hell / Dunkel"), selection: Binding(
                get: { store.appearance }, set: { store.appearance = $0 }
            )) {
                ForEach(ThemeAppearance.allCases) { appearance in
                    Text(appearance.localizedLabel(in: language)).tag(appearance)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            Text(language.text(
                "Theme changes apply immediately and are restored at launch. Dark is the default for stage use. Meter colors follow the theme, with the same dB thresholds.",
                "テーマは即座に切り替わり、次回起動時に復元されます。舞台向けの既定はダークです。メーターの色はテーマに従い、dB のしきい値は共通です。",
                "Das Thema wechselt sofort und wird beim Start wiederhergestellt. Dunkel ist der Standard für die Bühne. Die Pegelfarben folgen dem Thema bei gleichen dB-Schwellen."
            ))
            .font(LadylandFont.deskCaption)
            .foregroundColor(theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)

            Divider()

            Text(language.text(
                "Keyboard Shortcuts",
                "キーボードショートカット",
                "Tastaturkurzbefehle"
            ))
            .font(LadylandFont.deskHeading)
            .foregroundColor(theme.textPrimary)

            Toggle(
                language.text(
                    "Show Keyboard Shortcuts",
                    "キーボードショートカットを表示する",
                    "Tastaturkurzbefehle anzeigen"
                ),
                isOn: $shortcutDisplayStore.showKeyboardShortcuts
            )
            .toggleStyle(.switch)

            Text(language.text(
                "Subtly displays shortcut hints alongside controls that have keyboard shortcuts (such as Esc, Tab, 1–8, ⌥←/→, ⌘J, and ⌘,). Saved in window.kdl.",
                "ショートカットがある UI の傍らに、キー刻印（Esc・Tab・1–8・⌥←/→・⌘J・⌘, など）を控えめに添えて表示します（window.kdl に保存）。",
                "Blendet dezente Tastenkürzel-Hinweise neben Bedienelementen mit Kurzbefehlen ein (z. B. Esc, Tab, 1–8, ⌥←/→, ⌘J und ⌘,; gespeichert in window.kdl)."
            ))
            .font(LadylandFont.deskCaption)
            .foregroundColor(theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// ウィンドウタブ — 起動時の表示モード（mako 裁定 2026-08-01）。
/// 切替は即座に効き、そのまま次回起動の既定になる
struct WindowSettingsView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
            Text(language.text("Window Mode", "表示モード", "Fenstermodus"))
                .font(LadylandFont.deskHeading)
                .foregroundColor(theme.textPrimary)

            Picker(language.text("Window Mode", "表示モード", "Fenstermodus"), selection: Binding(
                get: { appState.windowPlacement.mode },
                set: { appState.windowPlacement.setMode($0) }
            )) {
                Text(language.text("Full Screen", "フルスクリーン", "Vollbild")).tag(WindowMode.fullscreen)
                Text(language.text("Window", "ウィンドウ", "Fenster")).tag(WindowMode.windowed)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            Text(language.text(
                "Changes apply immediately and are restored at launch, including changes made with the green button or ⌃⌘F. Window mode remembers the display and position. If the saved display is missing, Ladyland uses the built-in display or the first available display and keeps the window visible.",
                "今すぐ切り替わり、緑ボタンや ⌃⌘F による変更も次回起動時に復元されます。ウィンドウモードでは画面と位置を記憶します。保存した画面がなければ、内蔵または利用可能な最初の画面にウィンドウを表示します。",
                "Änderungen gelten sofort und werden beim Start wiederhergestellt, auch nach Wechseln per grüner Taste oder ⌃⌘F. Der Fenstermodus merkt sich Bildschirm und Position. Fehlt der gespeicherte Bildschirm, bleibt das Fenster auf dem eingebauten oder dem ersten verfügbaren Bildschirm sichtbar."
            ))
            .font(LadylandFont.deskCaption)
            .foregroundColor(theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)

            Divider()

            HStack(spacing: CreoUITokens.spacingS) {
                Text(language.text(
                    "Meta Focus Margin",
                    "Meta Focus 外周マージン",
                    "Meta-Focus-Außenabstand"
                ))
                .font(LadylandFont.deskHeading)
                .foregroundColor(theme.textPrimary)

                Text("\(Int(appState.windowPlacement.metaFocusMargin)) pt")
                    .font(LadylandFont.captionNumber)
                    .foregroundColor(theme.brandPrimary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(theme.brandPrimarySubtle))

                Spacer()

                if appState.windowPlacement.metaFocusMargin != MetaFocusState.defaultMargin {
                    Button(language.text(
                        "Reset (\(Int(MetaFocusState.defaultMargin)) pt)",
                        "既定に戻す (\(Int(MetaFocusState.defaultMargin)) pt)",
                        "Zurücksetzen (\(Int(MetaFocusState.defaultMargin)) pt)"
                    )) {
                        appState.windowPlacement.metaFocusMargin = MetaFocusState.defaultMargin
                    }
                    .controlSize(.small)
                }
            }

            HStack(spacing: CreoUITokens.spacingS) {
                Text("\(Int(MetaFocusState.minMargin)) pt")
                    .font(LadylandFont.captionNumber)
                    .foregroundColor(theme.textTertiary)

                Slider(
                    value: Binding(
                        get: { Double(appState.windowPlacement.metaFocusMargin) },
                        set: { appState.windowPlacement.metaFocusMargin = CGFloat($0) }
                    ),
                    in: Double(MetaFocusState.minMargin)...Double(MetaFocusState.maxMargin),
                    step: 1
                )
                .frame(maxWidth: 320)

                Text("\(Int(MetaFocusState.maxMargin)) pt")
                    .font(LadylandFont.captionNumber)
                    .foregroundColor(theme.textTertiary)
            }

            Text(language.text(
                "Adjusts the outer margin (0–32 pt) around the Meta Focus card inside the center stage. At 0 pt the card fills the center frame edge-to-edge; at 1–32 pt the blurred stage rim stays clickable to return (saved in window.kdl).",
                "中央ステージ枠と手前の Meta Focus カードの間の外周マージン（0〜32 pt）を調整します。0 pt では中央枠いっぱいに密着し、1〜32 pt では奥にボケたステージの縁が覗いてクリックでも復帰できます（window.kdl に保存）。",
                "Passt den Außenabstand (0–32 pt) rund um die Meta-Focus-Karte im mittleren Bühnenbereich an. Bei 0 pt füllt die Karte den Rahmen randlos aus; bei 1–32 pt bleibt der unscharfe Bühnenrand zum Zurückkehren per Klick sichtbar (gespeichert in window.kdl)."
            ))
            .font(LadylandFont.deskCaption)
            .foregroundColor(theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// LPD8 タブ — LED フィードバック設定 + プログラムエディタ
struct Lpd8SettingsView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    var isPerformanceLocked: Bool = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
                Text(language.text("LED Feedback", "LED フィードバック", "LED-Feedback"))
                    .font(LadylandFont.deskHeading)
                    .foregroundColor(theme.textPrimary)

                Toggle(language.text("Pad LED Feedback", "パッド LED フィードバック", "Pad-LED-Feedback"), isOn: Binding(
                    get: { appState.ledBus.enabled },
                    set: { appState.setLedFeedback($0) }
                ))

                Text(language.text(
                    "Pads flash for the selected Slot and reflect its volume through brightness. Turning this off clears all LEDs immediately. Reconnect the LPD8 to restore its own colors.",
                    "選択スロットの flash と音量連動の輝度をパッドに表示します。オフで即全消灯（ステージの非常口）。LED の上書きは LPD8 を挿し直すと本体設定の色に戻ります。",
                    "Die Pads blinken für den gewählten Slot und zeigen seine Lautstärke durch Helligkeit an. Ausschalten löscht alle LEDs sofort. Erneutes Anschließen stellt die Gerätefarben wieder her."
                ))
                    .font(LadylandFont.deskCaption)
                    .foregroundColor(theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                // ダンパーペダルの役割（mako 裁定 2026-08-03）。
                // ペダルは 1 本しかないのに用途が 2 つある — 曲ごとに選ぶ
                Text(language.text("Sustain Pedal", "ダンパーペダル", "Sustain-Pedal"))
                    .font(LadylandFont.deskHeading)
                    .foregroundColor(theme.textPrimary)

                Picker(language.text("Pedal Function", "ペダルの役割", "Pedalfunktion"), selection: Binding(
                    get: { appState.pedalMode },
                    set: { appState.pedalMode = $0 }
                )) {
                    ForEach(PedalMode.allCases, id: \.self) { mode in
                        Text(mode.localizedLabel(in: language)).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)

                // 逆極性のペダル対応（mako 報告 2026-08-14「キープが逆」—
                // 踏むと閉じる/開くの 2 種がある。入口で反転するので
                // キープもネイティブ sustain も割当も全部揃う）
                Toggle(language.text("Invert Pedal Polarity", "極性を反転（踏むと離すが逆のペダル）", "Pedalpolarität umkehren"), isOn: Binding(
                    get: { appState.pedalInverted },
                    set: { appState.pedalInverted = $0 }
                ))
                .toggleStyle(.switch)

                Text(
                    language.text(
                        "Hold keeps the notes sounding while the pedal is down. CC64 also reaches the instrument, so plug-in sustain still works.\n",
                        "キープ = 踏んでいる間ノートを保持（両手が空く）。CC64 は楽器へも素通しするのでプラグイン側のサスティンも効きます。\n",
                        "Halten lässt die Noten bei gedrücktem Pedal weiterklingen. CC64 erreicht auch das Instrument, damit Sustain im Plug-in funktioniert.\n"
                    )
                        + language.text(
                            "Assign lets the pedal control a parameter via CC64 with Hold disabled. Unassigned CC64 goes straight to the instrument.",
                            "割当 = CC64 を割当一覧の一級市民にして、ペダルで好きなパラメータを動かします（キープはしません）。未割当ならこれまでどおり楽器へ素通し。",
                            "Zuweisen steuert per CC64 einen Parameter und deaktiviert Halten. Ohne Zuweisung geht CC64 direkt an das Instrument."
                        )
                )
                .font(LadylandFont.deskCaption)
                .foregroundColor(theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

                Divider()

                if isPerformanceLocked {
                    Label(
                        language.text(
                            "LPD8 program editing and flash writes are locked in Play stage.",
                            "Play 中は誤操作防止のため LPD8 プログラム編集・本体書込をロックしています",
                            "LPD8-Programmbearbeitung ist auf der Play-Bühne gesperrt."
                        ),
                        systemImage: "lock.fill"
                    )
                    .font(LadylandFont.deskCaption)
                    .foregroundColor(theme.semanticSuccessText)
                }
                Lpd8EditorView(editor: appState.lpd8Editor)
                    .disabled(isPerformanceLocked)
            }
            .padding(CreoUITokens.spacingL)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// キー・スケールタブ — LED 基本色の源（ルート = 暖色 / 内 = 淡 / 外 = 消灯）
struct KeyScaleSettingsView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
            Text(language.text("Key & Scale", "キー・スケール", "Tonart & Skala"))
                .font(LadylandFont.deskHeading)
                .foregroundColor(theme.textPrimary)

            HStack(spacing: CreoUITokens.spacingM) {
                Picker(language.text("Root Note", "ルート", "Grundton"), selection: Binding(
                    get: { appState.keyScale.root },
                    set: { appState.keyScale.root = $0 }
                )) {
                    ForEach(0..<12, id: \.self) { pc in
                        Text(KeyScale.noteNames[pc]).tag(pc)
                    }
                }
                .frame(maxWidth: 120)

                Picker(language.text("Scale", "スケール", "Skala"), selection: Binding(
                    get: { appState.keyScale.scale },
                    set: { appState.keyScale.scale = $0 }
                )) {
                    ForEach(ScaleKind.allCases, id: \.self) { kind in
                        Text(kind.localizedName(in: language)).tag(kind)
                    }
                }
                .frame(maxWidth: 240)
            }

            Text(language.text(
                "Pad LEDs guide you when playing the LPD8 as a second keyboard: orange for the root note, blue for notes in the scale, and off for other notes.",
                "パッド LED の基本色に反映: ルート音 = オレンジ / スケール内 = 青 / 外 = 消灯。LPD8 をセカンドキーボードとして弾くときの道しるべ。",
                "Die Pad-LEDs helfen beim Spielen des LPD8 als Zweittastatur: Orange für den Grundton, Blau für Töne der Skala, aus für andere Töne."
            ))
                .font(LadylandFont.deskCaption)
                .foregroundColor(theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// `設定 > 操作画面`（design/20）— 操作画面の Style 属性群。
/// 第 1 属性 = Compose の音の出口（右列 MASTER）の縦位置。`window.kdl`（マシン固有）に保存
struct WorkspaceSettingsView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
            Text("Style")
                .font(LadylandFont.deskHeading)
                .foregroundColor(theme.textPrimary)

            Text(language.text(
                "Compose: Sound Exit Position",
                "Compose 音の出口位置",
                "Compose: Position des Klangausgangs"
            ))
            .font(LadylandFont.deskBody.weight(.semibold))
            .foregroundColor(theme.textSecondary)

            Picker(
                language.text("Compose: Sound Exit Position", "Compose 音の出口位置", "Compose: Position des Klangausgangs"),
                selection: Binding(
                    get: { appState.windowPlacement.composeDestinationAnchor },
                    set: { appState.windowPlacement.composeDestinationAnchor = $0 }
                )
            ) {
                ForEach(ComposeDestinationAnchor.allCases, id: \.self) { anchor in
                    Text(anchor.title(in: language)).tag(anchor)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            Text(language.text(
                "Where MASTER sits in the right column of the Compose node flow. Signals always flow left to right; only the vertical position of the exit changes. Saved per machine.",
                "Compose の Node Flow 右列で MASTER（音の出口）を置く高さ。信号は常に左 → 右へ流れ、変わるのは出口の縦位置だけです。マシンごとに保存されます。",
                "Wo MASTER in der rechten Spalte des Compose-Knotenflusses sitzt. Signale fließen immer von links nach rechts; nur die vertikale Position des Ausgangs ändert sich. Wird pro Rechner gespeichert."
            ))
            .font(LadylandFont.deskCaption)
            .foregroundColor(theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
