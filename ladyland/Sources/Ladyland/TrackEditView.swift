//! Track 面 — **選択中の席そのもの**を編集する（mako 要望 2026-08-12
//! 「Surface に Track surface 追加して、選択中のトラックと連動して、
//! トラックのエディットしたい」）。
//!
//! 機材 3 面（Keystage / LPD8 / ROTO）が「機材から見た席」なのに対し、
//! ここは席の**アイデンティティと出音**: 名前・カラー・ミュート・gain。
//!
//! カラーは ROTO の 83 色パレットから選ぶ（`RotoPaletteMap` — ROTO 設定と
//! 同じ面）。選んだ色はタイルのストライプに出て、ROTO の焼き色にも使う（次段）。
//! 名前は **トラック名 > プラグイン名** の順で表示に使われる（`trackName`）。

import CreoUI
import SwiftUI

struct TrackEditPanel: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @ObservedObject var slot: InstrumentSlot
    let onColorChanged: (UInt8?) -> Void
    let onNameChanged: (String?) -> Void
    let onMuteToggled: () -> Void
    let onGainChanged: (Float) -> Void
    /// INST マトリクス（席色 = trackCells。AppState.cellColor / setCellColor）
    let cellColor: (Int) -> UInt8
    /// 席の明示色（チップ用 — nil = 未設定の破線）
    let explicitCellColor: (Int) -> UInt8?
    let setCellColor: (Int, UInt8?) -> Void
    let onMappingsChanged: () -> Void
    /// プラグインの Page 既定（mako 要望 2026-08-14 — 配置をプラグイン自体の
    /// default として保存 / ロード。ロードは default があるときだけ活性）
    let hasPageDefault: Bool
    let onSavePageDefault: () -> Void
    let onLoadPageDefault: () -> Void
    /// default 一式の持ち運び（環境のコピー — 書き出し / 読み込み）
    let onExportDefaults: () -> Void
    let onImportDefaults: () -> Void
    var isPerformanceLocked: Bool = false

    /// 入力中の下書き（確定は submit / フォーカス外れ — 1 文字ごとに
    /// 保存 + MIXER 席名が揺れるのを避ける）
    @State private var nameDraft: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
            // ── 名前 + トラックカラー（丸チップ — 押すとパレットが出る）──
            HStack(spacing: CreoUITokens.spacingS) {
                Text("T\(slot.index + 1)")
                    .font(LadylandFont.badgeNumber)
                    .foregroundColor(theme.textSecondary)
                RotoColorChip(
                    current: slot.rotoColor, onPick: { onColorChanged($0) }, size: 16)
                if isPerformanceLocked {
                    Text(slot.trackName ?? language.text("(Empty)", "（空き）", "(Leer)"))
                        .font(LadylandFont.body)
                        .foregroundColor(theme.textPrimary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField(
                        slot.displayName ?? language.text("Track Name", "トラック名", "Track-Name"), text: $nameDraft,
                        onCommit: { onNameChanged(nameDraft) }
                    )
                    .textFieldStyle(.roundedBorder)
                    .help(language.text(
                        "Track name. Leave blank to use the plug-in name. Also shown on the ROTO MIXER setup.",
                        "トラック名（空 = プラグイン名。MIXER 冊の席名にも出る）",
                        "Track-Name. Leer lassen, um den Plug-in-Namen zu verwenden. Erscheint auch im ROTO-MIXER-Setup."
                    ))
                }
                StripPeakHoldBadge(peakHold: slot.peakHold, clipped: slot.clipped) {
                    slot.resetPeakHold()
                }
            }

            // ── 出音（gain + ミュート）──────────────────────
            HStack(spacing: CreoUITokens.spacingS) {
                Button(action: onMuteToggled) {
                    Image(systemName: slot.mute ? "speaker.slash.fill" : "speaker.wave.2")
                        .foregroundColor(slot.mute ? theme.semanticError : theme.textSecondary)
                }
                .buttonStyle(.borderless)
                .help(slot.mute ? language.text(
                    "Unmute",
                    "ミュート解除",
                    "Mute aufheben"
                ) : language.text(
                    "Mute (linked to the ROTO MIXER button)",
                    "ミュート（ROTO MIXER 冊のボタンと連動）",
                    "Mute (mit der ROTO-MIXER-Taste gekoppelt)"
                ))

                Slider(
                    value: Binding(
                        get: { slot.gain },
                        set: { onGainChanged($0) }),
                    in: 0...1)

                Text(String(format: "%.0f", slot.gain * 100))
                    .font(LadylandFont.captionNumber)
                    .foregroundColor(theme.textTertiary)
                    .frame(width: 26, alignment: .trailing)
                    .monospacedDigit()
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { onGainChanged(AudioGainMath.unityFader) }
                    .help(language.text(
                        "\(AudioGainMath.faderDBText(slot.gain)) — double-click for 0.0 dB",
                        "\(AudioGainMath.faderDBText(slot.gain)) — ダブルクリックで 0.0 dB",
                        "\(AudioGainMath.faderDBText(slot.gain)) — Doppelklick für 0,0 dB"))
            }

            // ── 音源出口の Trim（フェーダーの手前で音源ごとの素の音量差を揃える）──
            if slot.instrumentNode != nil {
                TrimControl(slot: slot, width: 110)
                    .id(slot.index)
            }

            // ── INST 冊の配置図（mako 要望 2026-08-12「マトリクスがあって、
            // drag & drop で割り当て変更、空いてるマスをクリックして選択」）──
            GroupBox {
                InstMatrix(
                    slot: slot, cellColor: cellColor,
                    explicitCellColor: explicitCellColor,
                    setCellColor: setCellColor,
                    onChanged: onMappingsChanged
                )
                .padding(CreoUITokens.spacingS)
            } label: {
                HStack {
                    Text("INST")
                    Spacer()
                    // Page 既定の保存 / ロード（プラグイン単位。空スロットでは出ない）
                    Menu {
                        if slot.displayName != nil {
                            Button(language.text(
                                "Save Current Page as Default",
                                "いまの Page を default に保存",
                                "Aktuelle Seite als Standard speichern"
                            ), action: onSavePageDefault)
                            Button(language.text(
                                "Load Default and Overwrite",
                                "default をロード（上書き）",
                                "Standard laden und überschreiben"
                            ), action: onLoadPageDefault)
                                .disabled(!hasPageDefault)
                            Divider()
                        }
                        // 環境のコピー（mako 要望 2026-08-14）— default 一式を
                        // ファイルで持ち運ぶ。読み込みは丸ごと置き換え
                        Button(language.text("Export Defaults…", "default 一式を書き出す…", "Standards exportieren …"), action: onExportDefaults)
                        Button(language.text("Import Defaults…", "default 一式を読み込む…", "Standards importieren …"), action: onImportDefaults)
                    } label: {
                        Image(systemName: "square.on.square.dashed")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help(language.text(
                        "Save, load and transfer page layouts as plug-in defaults.",
                        "Page 配置をプラグインの default として保存 / ロード / 持ち運び",
                        "Seitenbelegungen als Plug-in-Standards speichern, laden und übertragen."
                    ))
                }
            }

            Spacer(minLength: 0)
        }
        .onAppear { nameDraft = slot.customName ?? "" }
    }
}
