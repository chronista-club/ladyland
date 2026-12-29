// Action: mem_1CiWJxqxxhpNczrJwEixWU
//! R-Peek `インスペクタ` (`/strip`) — `Track (T1–T64)` 選択時の 3 セクション表示:
//! ① **土台：`トラック`（素材・席）** — `Lady Tape` の `Clip Gain / Norm / 頭合わせ ±ms / Ø` またはシンセ席の音源 `Trim`・鍵盤固定ピン
//! ② **上層：`チャンネル`（音作り・卓）** — `M / S`・`Volume (0.0 dB)`・真ん中 `C` の `Pan` ノブ・インサート FX・Aux Send・Output 先
//! ③ **機材橋渡し：`ノブ割当`（折りたたみ可）** — ROTO / Keystage 64 マス `InstMatrix`（`Lady Tape` ステム選択時は既定で畳む）

import AppKit
import CreoUI
import SwiftUI

struct TrackEditPanel: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var slot: InstrumentSlot

    let onColorChanged: (UInt8?) -> Void
    let onNameChanged: (String?) -> Void
    let onMuteToggled: () -> Void
    let onGainChanged: (Float) -> Void
    let cellColor: (Int) -> UInt8
    let explicitCellColor: (Int) -> UInt8?
    let setCellColor: (Int, UInt8?) -> Void
    let onMappingsChanged: () -> Void
    let hasPageDefault: Bool
    let onSavePageDefault: () -> Void
    let onLoadPageDefault: () -> Void
    let onExportDefaults: () -> Void
    let onImportDefaults: () -> Void
    var isPerformanceLocked: Bool = false

    @State private var nameDraft: String = ""
    @State private var showingSendsPopover = false
    @State private var isKnobMatrixExpanded = false
    @State private var didInitMatrixExpansion = false
    @State private var tapeTick: UInt64 = 0

    private var ladyTape: LadyTape? {
        slot.audioUnit?.auAudioUnit as? LadyTape
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
            targetTitleHeader

            trackFoundationSection

            channelConsoleSection

            knobMatrixSection
        }
        .onAppear {
            nameDraft = slot.customName ?? ""
            if !didInitMatrixExpansion {
                didInitMatrixExpansion = true
                isKnobMatrixExpanded = (ladyTape == nil)
            }
        }
        .onChange(of: slot.customName) { _, next in
            nameDraft = next ?? ""
        }
        .onChange(of: ladyTape != nil) { _, isTape in
            isKnobMatrixExpanded = !isTape
        }
        .onReceive(ProduceDeckTimers.playhead30Hz) { _ in
            guard let ladyTape else { return }
            let rev = ladyTape.snapshot().revision
            if rev != tapeTick {
                tapeTick = rev
            }
        }
    }

    // MARK: - 対象ヘッダ（T番号・カラー・名前・Peak/Clip）

    private var targetTitleHeader: some View {
        HStack(spacing: CreoUITokens.spacingS) {
            Text("T\(slot.index + 1)")
                .font(LadylandFont.badgeNumber)
                .foregroundColor(theme.brandPrimary)
            RotoColorChip(
                current: slot.rotoColor,
                onPick: { onColorChanged($0) },
                size: 16
            )
            if isPerformanceLocked {
                Text(slot.trackName ?? language.text("(Empty)", "（空き）", "(Leer)"))
                    .font(LadylandFont.bodyBold)
                    .foregroundColor(theme.textPrimary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField(
                    slot.displayName ?? language.text("Track Name", "トラック名", "Track-Name"),
                    text: $nameDraft,
                    onCommit: { onNameChanged(nameDraft) }
                )
                .textFieldStyle(.roundedBorder)
                .help(language.text(
                    "Track name. Leave blank to use the plug-in name.",
                    "トラック名（空 = プラグイン名）",
                    "Track-Name. Leer lassen für Plug-in-Name."
                ))
            }
            StripPeakHoldBadge(peakHold: slot.peakHold, clipped: slot.clipped) {
                slot.resetPeakHold()
            }
        }
    }

    // MARK: - ① 土台：トラック（素材・席）セクション

    private var trackFoundationSection: some View {
        let _ = tapeTick
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(language.text("TRACK", "トラック（素材・席）", "SPUR"))
                    .font(LadylandFont.chipHeading)
                    .foregroundColor(theme.textSecondary)
                Spacer()
                if ladyTape != nil {
                    Text("Lady Tape")
                        .font(LadylandFont.chipBold)
                        .foregroundColor(theme.brandPrimary)
                } else if let name = slot.instrumentNode?.name {
                    Text(name)
                        .font(LadylandFont.chip)
                        .foregroundColor(theme.textSecondary)
                        .lineLimit(1)
                } else {
                    Text(language.text("Empty Seat", "空き席", "Leer"))
                        .font(LadylandFont.chip)
                        .foregroundColor(theme.textTertiary)
                }
            }

            if let tape = ladyTape {
                let snap = tape.snapshot()
                HStack(spacing: 5) {
                    Text("Clip")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(abs(snap.clipGainDB) >= 0.05 ? theme.brandPrimary : theme.textTertiary)
                        .frame(width: 28, alignment: .leading)

                    Slider(
                        value: Binding(
                            get: { Double(snap.clipGainDB) },
                            set: { newVal in
                                tape.clipGainDB = Float(newVal)
                                tapeTick &+= 1
                                appState.scheduleAutosave()
                            }
                        ),
                        in: Double(LadyTape.clipGainRangeDB.lowerBound)...Double(LadyTape.clipGainRangeDB.upperBound)
                    )
                    .controlSize(.mini)

                    Button {
                        tape.clipGainDB = 0
                        tapeTick &+= 1
                        appState.scheduleAutosave()
                    } label: {
                        Text(AudioGainMath.dbText(snap.clipGainDB))
                            .font(LadylandFont.captionNumber)
                            .monospacedDigit()
                            .foregroundColor(abs(snap.clipGainDB) >= 0.05 ? theme.brandPrimary : theme.textTertiary)
                            .frame(width: 54, alignment: .trailing)
                    }
                    .buttonStyle(.plain)

                    Button {
                        _ = tape.normalizeClipGain(targetPeakDB: -6.0)
                        tapeTick &+= 1
                        appState.scheduleAutosave()
                    } label: {
                        Text("Norm")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(theme.brandPrimary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 3).fill(theme.brandPrimarySubtle))
                    }
                    .buttonStyle(.plain)
                    .disabled(!snap.hasWaveform)
                }

                HStack(spacing: 4) {
                    Text(language.text("Offset", "頭合わせ", "Offset"))
                        .font(LadylandFont.caption)
                        .foregroundColor(theme.textTertiary)
                    Button {
                        tape.startOffsetSeconds = 0
                        tapeTick &+= 1
                    } label: {
                        let ms = snap.startOffsetSeconds * 1000.0
                        Text(abs(ms) < 0.05 ? "0.0 ms" : String(format: "%+.1f ms", ms))
                            .font(LadylandFont.captionNumber)
                            .monospacedDigit()
                            .foregroundColor(abs(ms) >= 0.05 ? theme.brandPrimary : theme.textSecondary)
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 2)

                    Button("-1ms") {
                        tape.nudgeOffset(byMilliseconds: NSEvent.modifierFlags.contains(.option) ? -0.1 : -1.0)
                        tapeTick &+= 1
                    }
                    .controlSize(.mini)

                    Button("+1ms") {
                        tape.nudgeOffset(byMilliseconds: NSEvent.modifierFlags.contains(.option) ? 0.1 : 1.0)
                        tapeTick &+= 1
                    }
                    .controlSize(.mini)

                    Button {
                        tape.phaseInverted.toggle()
                        tapeTick &+= 1
                    } label: {
                        Text("Ø")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(snap.phaseInverted ? theme.brandPrimary : theme.textTertiary)
                            .frame(width: 20, height: 18)
                            .background(
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(snap.phaseInverted ? theme.brandPrimarySubtle : theme.surfaceBgBase)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(language.text("Phase Invert (Ø)", "位相反転 (Ø)", "Phasenumkehr (Ø)"))
                }
            } else {
                let pins: [String] = [
                    appState.synthInput1Slot == slot.index ? language.text("Keys 1", "鍵1", "Keys 1") : nil,
                    appState.secondKeyboardSlot == slot.index ? language.text("Keys 2", "鍵2", "Keys 2") : nil,
                    appState.miniLabSlot == slot.index ? "MiniLab" : nil,
                ].compactMap { $0 }
                if !pins.isEmpty {
                    HStack(spacing: 4) {
                        Text(language.text("Pinned Input:", "固定入力:", "Eingang:"))
                            .font(LadylandFont.caption)
                            .foregroundColor(theme.textTertiary)
                        ForEach(pins, id: \.self) { badge in
                            CreoBadge(badge, variant: .brand, size: .s, shape: .square)
                        }
                    }
                }
                if slot.instrumentNode != nil {
                    TrimControl(slot: slot, width: 110)
                        .id(slot.index)
                }
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .fill(theme.surfaceBgSubtle)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .strokeBorder(theme.surfaceBorderSubtle, lineWidth: 1)
        )
    }

    // MARK: - ② 上層：チャンネル（音作り・卓）セクション

    private var channelConsoleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(language.text("CHANNEL", "チャンネル（音作り・卓）", "KANAL"))
                    .font(LadylandFont.chipHeading)
                    .foregroundColor(theme.brandPrimary)
                Spacer()
                if let xtChannel = appState.xtouch.assignedChannel(forSlotIndex: slot.index) {
                    Text("XT\(xtChannel + 1)")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundColor(appState.xtouch.connected ? theme.brandPrimary : theme.textTertiary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceBgBase))
                }
            }

            // M / S + Volume (0.0 dB 基準) + 真ん中 C の Pan ロータリーノブ
            HStack(spacing: 5) {
                Button(action: onMuteToggled) {
                    Text("M")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(slot.mute ? theme.semanticErrorText : theme.textTertiary)
                        .frame(width: 20, height: 19)
                        .background(
                            RoundedRectangle(cornerRadius: 3)
                                .fill(slot.mute ? theme.semanticErrorSubtle : theme.surfaceBgBase)
                        )
                }
                .buttonStyle(.plain)
                .help(language.text("Mute", "ミュート", "Mute"))

                Button {
                    appState.toggleSolo(slot)
                } label: {
                    Text("S")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(slot.solo ? theme.semanticWarningText : theme.textTertiary)
                        .frame(width: 20, height: 19)
                        .background(
                            RoundedRectangle(cornerRadius: 3)
                                .fill(slot.solo ? theme.semanticWarningSubtle : theme.surfaceBgBase)
                        )
                }
                .buttonStyle(.plain)
                .help(language.text("Solo", "ソロ", "Solo"))

                Slider(
                    value: Binding(
                        get: { slot.gain },
                        set: { onGainChanged($0) }
                    ),
                    in: 0...1
                )
                .controlSize(.mini)

                Button {
                    onGainChanged(AudioGainMath.unityFader)
                } label: {
                    Text(AudioGainMath.faderDBText(slot.gain))
                        .font(LadylandFont.captionNumber)
                        .monospacedDigit()
                        .foregroundColor(abs(slot.gain - AudioGainMath.unityFader) < 0.005 ? theme.textSecondary : theme.textPrimary)
                        .frame(width: 50, alignment: .trailing)
                }
                .buttonStyle(.plain)
                .help(language.text("Click to reset to 0.0 dB", "クリックで 0.0 dB にリセット", "Klicken für 0,0 dB"))

                PanRotaryKnob(
                    pan: slot.pan,
                    trackLabel: "T\(slot.index + 1)",
                    diameter: 21,
                    onChange: { appState.setPan(slot, to: $0) },
                    onReset: { appState.setPan(slot, to: 0) }
                )
            }

            // インサート FX 一覧 + 追加メニュー
            VStack(alignment: .leading, spacing: 4) {
                Text(language.text("INSERTS", "インサート FX", "INSERTS"))
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundColor(theme.textTertiary)

                ForEach(slot.midiFXNodes) { node in
                    inspectorPluginRow(prefix: "MIDI", node: node, canBypass: true)
                }
                if let inst = slot.instrumentNode, ladyTape == nil {
                    inspectorPluginRow(prefix: "INST", node: inst, canBypass: false)
                }
                ForEach(slot.audioFXNodes) { node in
                    inspectorPluginRow(prefix: "FX", node: node, canBypass: true)
                }

                if !isPerformanceLocked {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 9, weight: .bold))
                        Text(language.text("Add / Edit Plug-ins…", "プラグインを追加・編集…", "Plug-ins hinzufügen / bearbeiten …"))
                            .font(LadylandFont.caption)
                        Spacer()
                        PopUpMenuIndicator()
                    }
                    .foregroundColor(theme.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 4).fill(theme.surfaceBgBase))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.surfaceBorderSubtle, lineWidth: 1))
                    .popUpMenu { [slot, appState, language, isPerformanceLocked] in
                        InsertsMenu.track(slot: slot, appState: appState, language: language, isPerformanceLocked: isPerformanceLocked)
                    }
                }
            }

            Divider()

            // Aux Send & Output 先
            HStack {
                Text("Aux Send")
                    .font(LadylandFont.caption)
                    .foregroundColor(theme.textSecondary)
                Spacer()
                let activeSends = slot.sends.filter { $0.value > 0.001 }.sorted { $0.key < $1.key }
                Button {
                    showingSendsPopover.toggle()
                } label: {
                    let summaryText: String = {
                        guard let first = activeSends.first else {
                            return language.text("None", "なし", "Keine")
                        }
                        let extra = activeSends.count > 1 ? " +\(activeSends.count - 1)" : ""
                        return "B\(first.key + 1) \(AudioGainMath.faderDBText(first.value))\(extra)"
                    }()
                    Text(summaryText)
                        .font(LadylandFont.captionNumber)
                        .foregroundColor(activeSends.isEmpty ? theme.textTertiary : theme.brandPrimary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(theme.surfaceBgBase))
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showingSendsPopover) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("T\(slot.index + 1) Aux Sends").font(LadylandFont.deskHeading)
                        ForEach(appState.rack.buses) { bus in
                            HStack(spacing: 6) {
                                Text("B\(bus.index + 1)").font(LadylandFont.captionNumber).frame(width: 24, alignment: .leading)
                                Slider(
                                    value: Binding(
                                        get: { slot.sends[bus.index] ?? 0 },
                                        set: { appState.setTrackSend(slot, busIndex: bus.index, level: $0) }
                                    ),
                                    in: 0...1
                                )
                                .frame(width: 110)
                                Text(AudioGainMath.faderDBText(slot.sends[bus.index] ?? 0))
                                    .font(LadylandFont.captionNumber)
                                    .monospacedDigit()
                                    .frame(width: 52, alignment: .trailing)
                            }
                        }
                    }
                    .padding(CreoUITokens.spacingM)
                }
            }

            HStack {
                Text(language.text("Output", "Output 先", "Ausgang"))
                    .font(LadylandFont.caption)
                    .foregroundColor(theme.textSecondary)
                Spacer()
                let outLabel: String = {
                    switch slot.outputTarget {
                    case .master: return "Master"
                    case .bus(let idx):
                        let bName = appState.rack.buses.indices.contains(idx) ? appState.rack.buses[idx].busName : "Bus \(idx + 1)"
                        return "B\(idx + 1): \(bName)"
                    }
                }()
                if isPerformanceLocked {
                    Text(outLabel)
                        .font(LadylandFont.captionNumber)
                        .foregroundColor(theme.textTertiary)
                } else {
                    Menu {
                        Button("Master") { appState.setTrackOutput(slot, to: .master) }
                        Divider()
                        ForEach(appState.rack.buses) { bus in
                            Button("B\(bus.index + 1): \(bus.busName)") {
                                appState.setTrackOutput(slot, to: .bus(bus.index))
                            }
                        }
                    } label: {
                        Text(outLabel)
                            .font(LadylandFont.captionNumber)
                            .foregroundColor(theme.textPrimary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .fill(theme.surfaceBgSubtle)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .strokeBorder(theme.brandPrimary.opacity(0.35), lineWidth: 1)
        )
    }

    private func inspectorPluginRow(prefix: String, node: PluginNode, canBypass: Bool) -> some View {
        HStack(spacing: 6) {
            if canBypass {
                Button {
                    appState.togglePluginBypass(node, in: slot)
                } label: {
                    Circle()
                        .fill(node.bypassed ? theme.textTertiary.opacity(0.35) : theme.live)
                        .frame(width: 7, height: 7)
                }
                .buttonStyle(.plain)
                .help(node.bypassed ? language.text("Enable", "有効化", "Aktivieren") : language.text("Bypass", "バイパス", "Bypass"))
            } else {
                Circle()
                    .fill(theme.brandPrimary)
                    .frame(width: 7, height: 7)
            }

            Text(prefix)
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundColor(theme.textTertiary)

            Button {
                appState.openEditor(for: node, slotIndex: slot.index)
            } label: {
                Text(node.name)
                    .font(LadylandFont.caption.bold())
                    .foregroundColor(node.bypassed ? theme.textTertiary : theme.textPrimary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)

            Button {
                appState.openEditor(for: node, slotIndex: slot.index)
            } label: {
                Image(systemName: "macwindow")
                    .font(.system(size: 10))
                    .foregroundColor(theme.textSecondary)
            }
            .buttonStyle(.borderless)
            .help(language.text("Open Plug-in Window", "プラグイン画面を開く", "Plug-in-Fenster öffnen"))
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 4).fill(theme.surfaceBgBase))
    }

    // MARK: - ③ 物理機材橋渡し：ノブ割当 (ROTO / Keystage 8×8、折りたたみ可)

    private var knobMatrixSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button {
                    isKnobMatrixExpanded.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isKnobMatrixExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                        Text(language.text("KNOB ASSIGN (8×8)", "ノブ割当 (ROTO / KS 8×8)", "REGLER-ZUWEISUNG (8×8)"))
                            .font(LadylandFont.chipHeading)
                        if !slot.knobMappings.isEmpty {
                            Text("(\(slot.knobMappings.count))")
                                .font(LadylandFont.captionNumber)
                                .foregroundColor(theme.brandPrimary)
                        }
                    }
                    .foregroundColor(theme.textSecondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer()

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
                    Button(language.text("Export Defaults…", "default 一式を書き出す…", "Standards exportieren …"), action: onExportDefaults)
                    Button(language.text("Import Defaults…", "default 一式を読み込む…", "Standards importieren …"), action: onImportDefaults)
                } label: {
                    Image(systemName: "square.on.square.dashed")
                        .font(.system(size: 11))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(language.text(
                    "Save, load and transfer page layouts as plug-in defaults.",
                    "Page 配置をプラグインの default として保存 / ロード / 持ち運び",
                    "Seitenbelegungen als Plug-in-Standards speichern, laden und übertragen."
                ))
            }

            if isKnobMatrixExpanded {
                InstMatrix(
                    slot: slot,
                    cellColor: cellColor,
                    explicitCellColor: explicitCellColor,
                    setCellColor: setCellColor,
                    onChanged: onMappingsChanged
                )
                .padding(.top, 2)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .fill(theme.surfaceBgSubtle)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .strokeBorder(theme.surfaceBorderSubtle, lineWidth: 1)
        )
    }
}
