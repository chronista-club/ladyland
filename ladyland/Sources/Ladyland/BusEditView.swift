//! Right Inspector (`/strip`) 用の `BusEditPanel` (`Bus 1–8` 編集 + 64席 `InstMatrix`) と
//! `MasterEditPanel` (`Master` スタック + `Produce` WAV バウンス概要) (`design/18`)。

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

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
            // ── 名前 + ROTO カラー + Peak Hold ──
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
                        .font(LadylandFont.body)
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

            // ── 出音（Mute / Solo / Gain）──
            HStack(spacing: CreoUITokens.spacingS) {
                Button {
                    appState.toggleBusMute(bus)
                } label: {
                    Image(systemName: bus.mute ? "speaker.slash.fill" : "speaker.wave.2")
                        .foregroundColor(bus.mute ? theme.semanticError : theme.textSecondary)
                }
                .buttonStyle(.borderless)

                Button {
                    bus.solo.toggle()
                    appState.xtouch.onChange()
                } label: {
                    Text("S")
                        .font(LadylandFont.caption.bold())
                        .foregroundColor(bus.solo ? theme.semanticWarningText : theme.textTertiary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            RoundedRectangle(cornerRadius: 3)
                                .fill(bus.solo ? theme.semanticWarningSubtle : theme.surfaceBgSubtle)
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

                Text(String(format: "%.0f", bus.gain * 100))
                    .font(LadylandFont.captionNumber)
                    .foregroundColor(theme.textTertiary)
                    .frame(width: 26, alignment: .trailing)
                    .monospacedDigit()
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { appState.setBusGain(bus, to: AudioGainMath.unityFader) }
                    .help(language.text(
                        "\(AudioGainMath.faderDBText(bus.gain)) — double-click for 0.0 dB",
                        "\(AudioGainMath.faderDBText(bus.gain)) — ダブルクリックで 0.0 dB",
                        "\(AudioGainMath.faderDBText(bus.gain)) — Doppelklick für 0,0 dB"))
            }

            // ── Bus Audio FX 横断マクロノブ配置図 (InstMatrix) ──
            GroupBox {
                InstMatrix(
                    slot: bus,
                    cellColor: cellColor,
                    explicitCellColor: explicitCellColor,
                    setCellColor: setCellColor,
                    onChanged: onMappingsChanged
                )
                .padding(CreoUITokens.spacingS)
            } label: {
                HStack {
                    Text(language.text("Bus Macro Knobs (INST)", "Bus マクロノブ (INST)", "Bus-Makro-Regler (INST)"))
                    Spacer()
                    Text("\(bus.audioFXNodes.count) FX")
                        .font(LadylandFont.captionNumber)
                        .foregroundColor(theme.textTertiary)
                }
            }

            Spacer(minLength: 0)
        }
        .onAppear { nameDraft = bus.customName ?? "" }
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
        VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
            HStack {
                Text("MASTER")
                    .font(LadylandFont.deskHeading)
                    .foregroundColor(theme.brandSecondary)
                Spacer()
                StripPeakHoldBadge(peakHold: master.peakHold, clipped: master.clipped) {
                    master.resetPeakHold()
                }
            }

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
                Text(String(format: "%.0f%%", rack.masterGain * 100))
                    .font(LadylandFont.captionNumber)
                    .foregroundColor(theme.textTertiary)
                    .monospacedDigit()
                    .frame(width: 34, alignment: .trailing)
            }

            GroupBox(language.text("Master FX Chain", "Master FX チェーン", "Master-FX-Kette")) {
                VStack(alignment: .leading, spacing: 6) {
                    if master.audioFXNodes.isEmpty {
                        Text(language.text("No Master FX", "Master FX なし", "Keine Master-FX"))
                            .font(LadylandFont.caption)
                            .foregroundColor(theme.textTertiary)
                    } else {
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
                                        .font(LadylandFont.body)
                                        .foregroundColor(node.bypassed ? theme.textTertiary : theme.textPrimary)
                                        .lineLimit(1)
                                }
                                .buttonStyle(.plain)

                                Spacer()

                                Button {
                                    appState.openEditor(for: node, slotIndex: nil)
                                } label: {
                                    Image(systemName: "macwindow")
                                        .font(.system(size: 11))
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }
                .padding(CreoUITokens.spacingXs)
            }

            GroupBox(language.text("Master WAV Bounce", "Master WAV バウンス", "Master-WAV-Bounce")) {
                VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
                    HStack {
                        if recorder.isRecording {
                            Button(language.text("Stop & Save WAV", "録音停止・保存", "Stopp & Speichern")) {
                                appState.stopMasterBounce(revealInFinder: false)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(theme.semanticError)
                        } else {
                            Button(language.text("Start 24-bit WAV", "24-bit WAV 録音開始", "24-Bit WAV starten")) {
                                _ = appState.startMasterBounce(bitDepth: .pcm24Bit)
                            }
                            .buttonStyle(.borderedProminent)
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
                .padding(CreoUITokens.spacingXs)
            }

            Spacer(minLength: 0)
        }
    }
}
