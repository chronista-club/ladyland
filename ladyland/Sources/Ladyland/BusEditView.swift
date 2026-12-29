// Action: mem_1CiWJxqxxhpNczrJwEixWU
//! R-Peek `インスペクタ` (`/strip`) 用の `BusEditPanel` (`Bus 1–8`：土台トラック層を持たず `チャンネル` セクション＋折りたたみ `ノブ割当` を表示) と
//! `MasterEditPanel` (`Master`：`チャンネル` セクション＋WAV バウンス概要) (`design/18`)。

import AppKit
import CreoUI
import SwiftUI

struct BusEditPanel: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var bus: BusStrip

    let cellColor: (Int) -> UInt8
    let explicitCellColor: (Int) -> UInt8?
    let setCellColor: (Int, UInt8?) -> Void
    let onMappingsChanged: () -> Void
    var isPerformanceLocked: Bool = false

    @State private var nameDraft: String = ""
    @State private var showingSendsPopover = false
    @State private var isKnobMatrixExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
            busTitleHeader
            busChannelSection
            busKnobMatrixSection
        }
        .onAppear { nameDraft = bus.customName ?? "" }
        .onChange(of: bus.customName) { _, next in nameDraft = next ?? "" }
    }

    private var busTitleHeader: some View {
        HStack(spacing: CreoUITokens.spacingS) {
            Text("B\(bus.index + 1)")
                .font(LadylandFont.badgeNumber)
                .foregroundColor(theme.brandPrimary)
            RotoColorChip(
                current: bus.rotoColor,
                onPick: { appState.setBusColor(bus, to: $0) },
                size: 16
            )
            if isPerformanceLocked {
                Text(bus.busName)
                    .font(LadylandFont.bodyBold)
                    .foregroundColor(theme.textPrimary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField(
                    "Bus \(bus.index + 1)",
                    text: $nameDraft,
                    onCommit: { appState.setBusName(bus, to: nameDraft) }
                )
                .textFieldStyle(.roundedBorder)
            }
            StripPeakHoldBadge(peakHold: bus.peakHold, clipped: bus.clipped) {
                bus.resetPeakHold()
            }
        }
    }

    private var busOutputLabel: String {
        switch bus.outputTarget {
        case .master:
            return "Master"
        case .bus(let idx):
            let bName = appState.rack.buses.indices.contains(idx) ? appState.rack.buses[idx].busName : "Bus \(idx + 1)"
            return "B\(idx + 1): \(bName)"
        }
    }

    private var busSendSummaryText: String {
        let activeSends = bus.sends.filter { $0.value > 0.001 }.sorted { $0.key < $1.key }
        guard let first = activeSends.first else {
            return language.text("None", "なし", "Keine")
        }
        let extra = activeSends.count > 1 ? " +\(activeSends.count - 1)" : ""
        return "B\(first.key + 1) \(AudioGainMath.faderDBText(first.value))\(extra)"
    }

    private var busChannelSection: some View {
        VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(language.text("CHANNEL (BUS)", "チャンネル（Bus 卓）", "KANAL (BUS)"))
                        .font(LadylandFont.chipHeading)
                        .foregroundColor(theme.brandPrimary)
                    Spacer()
                    if let xtChannel = appState.xtouch.assignedChannel(forBusIndex: bus.index) {
                        Text("XT\(xtChannel + 1)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(appState.xtouch.connected ? theme.brandPrimary : theme.textTertiary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceBgBase))
                    }
                }

                // M / S + Volume (0.0 dB 基準) + 真ん中 C の Pan ノブ
                HStack(spacing: 5) {
                    Button {
                        appState.toggleBusMute(bus)
                    } label: {
                        Text("M")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(bus.mute ? theme.semanticErrorText : theme.textTertiary)
                            .frame(width: 20, height: 19)
                            .background(
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(bus.mute ? theme.semanticErrorSubtle : theme.surfaceBgBase)
                            )
                    }
                    .buttonStyle(.plain)

                    Button {
                        bus.solo.toggle()
                        appState.xtouch.onChange()
                        appState.scheduleAutosave()
                    } label: {
                        Text("S")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundColor(bus.solo ? theme.semanticWarningText : theme.textTertiary)
                            .frame(width: 20, height: 19)
                            .background(
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(bus.solo ? theme.semanticWarningSubtle : theme.surfaceBgBase)
                            )
                    }
                    .buttonStyle(.plain)

                    Slider(
                        value: Binding(
                            get: { bus.gain },
                            set: { appState.setBusGain(bus, to: $0) }
                        ),
                        in: 0...1
                    )
                    .controlSize(.mini)

                    Button {
                        appState.setBusGain(bus, to: AudioGainMath.unityFader)
                    } label: {
                        Text(AudioGainMath.faderDBText(bus.gain))
                            .font(LadylandFont.captionNumber)
                            .monospacedDigit()
                            .foregroundColor(abs(bus.gain - AudioGainMath.unityFader) < 0.005 ? theme.textSecondary : theme.textPrimary)
                            .frame(width: 50, alignment: .trailing)
                    }
                    .buttonStyle(.plain)

                    PanRotaryKnob(
                        pan: bus.pan,
                        trackLabel: "B\(bus.index + 1)",
                        diameter: 21,
                        onChange: { appState.setBusPan(bus, to: $0) },
                        onReset: { appState.setBusPan(bus, to: 0) }
                    )
                }

                // Bus Audio FX インサート一覧 + 追加
                VStack(alignment: .leading, spacing: 4) {
                    Text(language.text("INSERTS (AUDIO FX)", "インサート FX", "INSERTS (AUDIO-FX)"))
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundColor(theme.textTertiary)

                    ForEach(bus.audioFXNodes) { node in
                        HStack(spacing: 6) {
                            Button {
                                appState.togglePluginBypass(node, in: bus)
                            } label: {
                                Circle()
                                    .fill(node.bypassed ? theme.textTertiary.opacity(0.35) : theme.live)
                                    .frame(width: 7, height: 7)
                            }
                            .buttonStyle(.plain)

                            Button {
                                appState.openEditor(for: node, slotIndex: nil)
                            } label: {
                                Text(node.name)
                                    .font(LadylandFont.caption.bold())
                                    .foregroundColor(node.bypassed ? theme.textTertiary : theme.textPrimary)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)

                            Button {
                                appState.openEditor(for: node, slotIndex: nil)
                            } label: {
                                Image(systemName: "macwindow")
                                    .font(.system(size: 10))
                                    .foregroundColor(theme.textSecondary)
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 4).fill(theme.surfaceBgBase))
                    }

                    if !isPerformanceLocked {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 9, weight: .bold))
                            Text(language.text("Add / Edit Bus FX…", "Bus FX を追加・編集…", "Bus-FX hinzufügen / bearbeiten …"))
                                .font(LadylandFont.caption)
                            Spacer()
                            PopUpMenuIndicator()
                        }
                        .foregroundColor(theme.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 4).fill(theme.surfaceBgBase))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.surfaceBorderSubtle, lineWidth: 1))
                        .popUpMenu { [bus, appState, language, isPerformanceLocked] in
                            InsertsMenu.bus(bus: bus, appState: appState, language: language, isPerformanceLocked: isPerformanceLocked)
                        }
                    }
                }

                Divider()

                // Bus Aux Send & Output 先
                busRoutingControls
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

    private var busRoutingControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            let hasActiveSend = bus.sends.values.contains { $0 > 0.001 }
            HStack {
                Text("Aux Send")
                    .font(LadylandFont.caption)
                    .foregroundColor(theme.textSecondary)
                Spacer()
                Button {
                    showingSendsPopover.toggle()
                } label: {
                    Text(busSendSummaryText)
                        .font(LadylandFont.captionNumber)
                        .foregroundColor(hasActiveSend ? theme.brandPrimary : theme.textTertiary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(theme.surfaceBgBase))
                }
                .buttonStyle(.plain)
                .popover(isPresented: $showingSendsPopover) {
                    busSendsPopoverContent
                }
            }

            HStack {
                Text(language.text("Output", "Output 先", "Ausgang"))
                    .font(LadylandFont.caption)
                    .foregroundColor(theme.textSecondary)
                Spacer()
                if isPerformanceLocked {
                    Text(busOutputLabel)
                        .font(LadylandFont.captionNumber)
                        .foregroundColor(theme.textTertiary)
                } else {
                    Menu {
                        Button("Master") { _ = appState.setBusOutput(bus.index, to: .master) }
                        Divider()
                        ForEach(appState.rack.buses) { target in
                            if target.index != bus.index {
                                Button("B\(target.index + 1): \(target.busName)") {
                                    _ = appState.setBusOutput(bus.index, to: .bus(target.index))
                                }
                                .disabled(!appState.rack.canRouteBusOutput(from: bus.index, to: target.index))
                            }
                        }
                    } label: {
                        Text(busOutputLabel)
                            .font(LadylandFont.captionNumber)
                            .foregroundColor(theme.textPrimary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
        }
    }

    private var busSendsPopoverContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("B\(bus.index + 1) Aux Sends").font(LadylandFont.deskHeading)
            ForEach(appState.rack.buses) { target in
                if target.index != bus.index {
                    let allowed = appState.rack.canRouteBusSend(from: bus.index, to: target.index)
                    HStack(spacing: 6) {
                        Text("B\(target.index + 1)").font(LadylandFont.captionNumber).frame(width: 24, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { bus.sends[target.index] ?? 0 },
                                set: { _ = appState.setBusSend(bus.index, toBus: target.index, level: $0) }
                            ),
                            in: 0...1
                        )
                        .frame(width: 110)
                        .disabled(!allowed)
                        Text(AudioGainMath.faderDBText(bus.sends[target.index] ?? 0))
                            .font(LadylandFont.captionNumber)
                            .monospacedDigit()
                            .frame(width: 52, alignment: .trailing)
                    }
                }
            }
        }
        .padding(CreoUITokens.spacingM)
    }

    private var busKnobMatrixSection: some View {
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
                        if !bus.knobMappings.isEmpty {
                            Text("(\(bus.knobMappings.count))")
                                .font(LadylandFont.captionNumber)
                                .foregroundColor(theme.brandPrimary)
                        }
                    }
                    .foregroundColor(theme.textSecondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
            }

            if isKnobMatrixExpanded {
                InstMatrix(
                    slot: bus,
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

struct MasterEditPanel: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var rack: InstrumentRack
    @ObservedObject var master: MasterStrip
    @ObservedObject var recorder: MasterAudioRecorder
    var isPerformanceLocked: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
            HStack {
                Text("MASTER")
                    .font(LadylandFont.deskHeading)
                    .foregroundColor(theme.brandSecondary)
                Spacer()
                StripPeakHoldBadge(peakHold: master.peakHold, clipped: master.clipped) {
                    master.resetPeakHold()
                }
            }

            // ── チャンネル（Master 最終出力）セクション ──
            VStack(alignment: .leading, spacing: 8) {
                Text(language.text("CHANNEL (MASTER)", "チャンネル（Master 最終出力）", "KANAL (MASTER)"))
                    .font(LadylandFont.chipHeading)
                    .foregroundColor(theme.brandSecondary)

                HStack(spacing: CreoUITokens.spacingS) {
                    Image(systemName: "hifispeaker.2.fill")
                        .foregroundColor(theme.textSecondary)
                    Slider(
                        value: Binding(
                            get: { rack.masterGain },
                            set: { appState.xtouch.setMaster($0) }
                        ),
                        in: 0...1
                    )
                    .controlSize(.mini)
                    Button {
                        appState.xtouch.setMaster(1.0)
                    } label: {
                        Text(AudioGainMath.linearGainDBText(rack.masterGain))
                            .font(LadylandFont.captionNumber)
                            .monospacedDigit()
                            .foregroundColor(abs(rack.masterGain - 1.0) < 0.005 ? theme.textSecondary : theme.textPrimary)
                            .frame(width: 52, alignment: .trailing)
                    }
                    .buttonStyle(.plain)
                    .help(language.text("Click to reset Master to 0.0 dB (100%)", "クリックで Master を 0.0 dB (100%) にリセット", "Master auf 0,0 dB (100%) zurücksetzen"))
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(language.text("MASTER INSERTS", "Master インサート FX", "MASTER-INSERTS"))
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundColor(theme.textTertiary)

                    ForEach(master.audioFXNodes) { node in
                        HStack(spacing: 6) {
                            Button {
                                appState.toggleMasterPluginBypass(node)
                            } label: {
                                Circle()
                                    .fill(node.bypassed ? theme.textTertiary.opacity(0.35) : theme.live)
                                    .frame(width: 7, height: 7)
                            }
                            .buttonStyle(.plain)

                            Button {
                                appState.selectFocusedMasterPlugin(node.id)
                            } label: {
                                Text(node.name)
                                    .font(LadylandFont.caption.bold())
                                    .foregroundColor(node.bypassed ? theme.textTertiary : theme.textPrimary)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)

                            Button {
                                appState.openEditor(for: node, slotIndex: nil)
                            } label: {
                                Image(systemName: "macwindow")
                                    .font(.system(size: 10))
                                    .foregroundColor(theme.textSecondary)
                            }
                            .buttonStyle(.borderless)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 4).fill(theme.surfaceBgBase))
                    }

                    if !isPerformanceLocked {
                        HStack(spacing: 4) {
                            Image(systemName: "plus")
                                .font(.system(size: 9, weight: .bold))
                            Text(language.text("Add / Edit Master FX…", "Master FX を追加・編集…", "Master-FX hinzufügen / bearbeiten …"))
                                .font(LadylandFont.caption)
                            Spacer()
                            PopUpMenuIndicator()
                        }
                        .foregroundColor(theme.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 4).fill(theme.surfaceBgBase))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.surfaceBorderSubtle, lineWidth: 1))
                        .popUpMenu { [master, appState, language, isPerformanceLocked] in
                            InsertsMenu.master(master: master, appState: appState, language: language, isPerformanceLocked: isPerformanceLocked)
                        }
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
                    .strokeBorder(theme.brandSecondary.opacity(0.35), lineWidth: 1)
            )

            // ── Master WAV バウンス ──
            VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
                Text(language.text("MASTER WAV BOUNCE", "Master WAV バウンス", "MASTER-WAV-BOUNCE"))
                    .font(LadylandFont.chipHeading)
                    .foregroundColor(theme.textSecondary)

                HStack {
                    if recorder.isRecording {
                        Button(language.text("Stop & Save WAV", "録音停止・保存", "Stopp & Speichern")) {
                            appState.stopMasterBounce(revealInFinder: false)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(theme.semanticError)
                        .controlSize(.small)
                    } else {
                        Button(language.text("Start WAV Bounce", "WAV 録音開始", "WAV-Bounce starten")) {
                            _ = appState.startMasterBounce(bitDepth: appState.masterBounceBitDepth)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    Spacer()
                    Text(String(format: "%.1fs", recorder.elapsedSeconds))
                        .font(LadylandFont.captionNumber)
                        .monospacedDigit()
                }
                if let saved = recorder.lastSavedURL {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([saved])
                    } label: {
                        Label(saved.lastPathComponent, systemImage: "folder")
                            .font(LadylandFont.caption)
                            .lineLimit(1)
                    }
                    .buttonStyle(.borderless)
                }
                if let err = recorder.lastError {
                    Text(err)
                        .font(LadylandFont.caption)
                        .foregroundColor(theme.semanticErrorText)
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
}
