//! シン・Main Window `downEdge` — 3モード (`Tiles Deck` ⇄ `Mini Mixer & Sends Dock` ⇄ `Collapsed 0pt`)・
//! `Tracks (T1–T64) ⇄ Buses (B1–B8)` 1-tap 切替・`Produce` Finalize Bar (`design/18`)。

import AppKit
import CreoUI
import SwiftUI

struct BottomStageDockView<TrackTilesContent: View>: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState

    let mode: DownEdgeMode
    let lens: CUStageLens
    let isPerformanceLocked: Bool
    @ObservedObject var xtouch: XTouchController
    @ObservedObject var recorder: MasterAudioRecorder
    let onSelectMode: (DownEdgeMode) -> Void
    @ViewBuilder let trackTilesContent: () -> TrackTilesContent

    @State private var selectedBitDepth: MasterBounceBitDepth = .pcm24Bit
    @State private var showingSnapshotImportSheet = false
    @State private var snapshotToast: String?

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(theme.surfaceBorder)
                .frame(height: 1)

            headerBar

            switch mode {
            case .tiles:
                if xtouch.layer == .buses {
                    BusTilesDeckView(
                        rack: appState.rack,
                        isPerformanceLocked: isPerformanceLocked
                    )
                    .padding(.horizontal, CreoUITokens.spacingM)
                    .padding(.vertical, CreoUITokens.spacingXs)
                    .background(theme.surfaceBgBase)
                } else {
                    trackTilesContent()
                        .padding(.horizontal, CreoUITokens.spacingM)
                        .padding(.vertical, CreoUITokens.spacingXs)
                        .background(theme.surfaceBgBase)
                }
            case .miniMixer:
                MiniMixerSendsDockView(
                    rack: appState.rack,
                    xtouch: xtouch,
                    isPerformanceLocked: isPerformanceLocked
                )
                .padding(.horizontal, CreoUITokens.spacingM)
                .padding(.vertical, CreoUITokens.spacingXs)
                .background(theme.surfaceSurface)
            case .collapsed:
                EmptyView()
            }
        }
        .onChange(of: isPerformanceLocked) { _, locked in
            if locked {
                showingSnapshotImportSheet = false
            }
        }
        .sheet(isPresented: $showingSnapshotImportSheet) {
            VStack(alignment: .leading, spacing: CreoUITokens.spacingM) {
                HStack {
                    Text(language.text("Snapshot (.lldata)", "スナップショット (.lldata)", "Snapshot (.lldata)"))
                        .font(LadylandFont.deskHeading)
                    Spacer()
                    Button(language.text("Done", "閉じる", "Fertig")) {
                        showingSnapshotImportSheet = false
                    }
                    .keyboardShortcut(.cancelAction)
                }
                SnapshotSettingsView()
            }
            .padding(CreoUITokens.spacingL)
            .frame(minWidth: 620, minHeight: 460)
        }
    }

    // MARK: - Header Bar (3-Mode Switcher + Tracks⇄Buses Toggle + Produce Finalize Bar)

    private var headerBar: some View {
        HStack(spacing: CreoUITokens.spacingXs) {
            // 1. 3 モード切替 (Tiles | Mini Mixer | Collapse)
            ForEach(DownEdgeMode.allCases, id: \.self) { candidate in
                let isSelected = mode == candidate
                Button {
                    onSelectMode(candidate)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: candidate.icon)
                            .font(.system(size: 10))
                        Text(candidate.localizedTitle(in: language))
                            .font(LadylandFont.caption)
                    }
                    .foregroundColor(isSelected ? theme.brandPrimary : theme.textTertiary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                            .fill(isSelected ? theme.brandPrimarySubtle : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
                }
                .buttonStyle(.plain)
            }

            if mode != .collapsed {
                Divider().frame(height: 14)

                // 2. Tracks (T1–T64) ⇄ Buses (B1–B8) 1-tap レイヤー切替（X-Touch 実機 BUSES ボタンと双方向同期）
                layerTogglePill

                if mode == .miniMixer && xtouch.layer == .tracks {
                    bankStepper
                }
            }

            Spacer(minLength: 4)

            if let snapshotToast {
                Text(snapshotToast)
                    .font(LadylandFont.caption)
                    .foregroundColor(theme.semanticSuccessText)
            }

            // 3. Produce Finalize Bar (WAV Bounce / Peak Reset / Track Default / .lldata Snapshot)
            if lens == .produce || recorder.isRecording {
                produceFinalizeBar
            }
        }
        .padding(.horizontal, CreoUITokens.spacingM)
        .padding(.vertical, 3)
        .background(theme.surfaceBgSubtle)
    }

    private var layerTogglePill: some View {
        let isBuses = xtouch.layer == .buses
        return HStack(spacing: 2) {
            Button {
                xtouch.setLayer(.tracks)
            } label: {
                Text(language.text("Tracks", "Tracks", "Tracks"))
                    .font(!isBuses ? LadylandFont.caption.bold() : LadylandFont.caption)
                    .foregroundColor(!isBuses ? theme.brandPrimary : theme.textTertiary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                            .fill(!isBuses ? theme.brandPrimarySubtle : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
            }
            .buttonStyle(.plain)

            Button {
                xtouch.setLayer(.buses)
            } label: {
                Text(language.text("Buses (1–8)", "Buses (1–8)", "Busse (1–8)"))
                    .font(isBuses ? LadylandFont.caption.bold() : LadylandFont.caption)
                    .foregroundColor(isBuses ? theme.brandPrimary : theme.textTertiary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                            .fill(isBuses ? theme.brandPrimarySubtle : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
            }
            .buttonStyle(.plain)
        }
        .padding(1)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                .fill(theme.surfaceSurface)
        )
        .help(language.text(
            "1-tap switch between Tracks (T1–T64) and Buses (B1–B8), synced with X-Touch BUSES button",
            "Tracks (T1–T64) ⇄ Buses (B1–B8) を 1 タップ切替（実機 X-Touch BUSES ボタンと連動）",
            "1-Tap-Wechsel zwischen Tracks (T1–T64) und Bussen (B1–B8), synchron mit X-Touch BUSES"
        ))
    }

    private var bankStepper: some View {
        let start = xtouch.bank.start
        let end = min(start + 8, appState.rack.slots.count)
        return HStack(spacing: 3) {
            Button {
                xtouch.move(-8)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(start == 0)

            Text("T\(start + 1)–T\(end)")
                .font(LadylandFont.captionNumber)
                .foregroundColor(theme.textSecondary)
                .monospacedDigit()

            Button {
                xtouch.move(+8)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(end >= appState.rack.slots.count)
        }
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceSurface))
    }

    private var produceFinalizeBar: some View {
        HStack(spacing: 6) {
            if recorder.isRecording {
                Button {
                    appState.stopMasterBounce(revealInFinder: false)
                } label: {
                    HStack(spacing: 4) {
                        Circle().fill(theme.semanticError).frame(width: 6, height: 6)
                        Text(String(format: "REC %.1fs", recorder.elapsedSeconds))
                            .font(LadylandFont.captionNumber.bold())
                            .monospacedDigit()
                        Image(systemName: "stop.fill").font(.system(size: 8))
                    }
                    .foregroundColor(theme.semanticErrorText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(theme.semanticErrorSubtle))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            } else {
                Button {
                    _ = appState.startMasterBounce(bitDepth: selectedBitDepth)
                } label: {
                    Label(
                        language.text("Bounce WAV", "WAV 録音", "WAV-Bounce"),
                        systemImage: "waveform.badge.mic"
                    )
                    .font(LadylandFont.caption.bold())
                    .foregroundColor(theme.brandSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(theme.brandSecondarySubtle))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)

                Menu {
                    ForEach(MasterBounceBitDepth.allCases, id: \.self) { depth in
                        Button {
                            selectedBitDepth = depth
                        } label: {
                            if selectedBitDepth == depth {
                                Label(depth.localizedTitle(in: language), systemImage: "checkmark")
                            } else {
                                Text(depth.localizedTitle(in: language))
                            }
                        }
                    }
                    if let saved = recorder.lastSavedURL {
                        Divider()
                        Button(language.text("Reveal Last Bounce in Finder", "直近の WAV を Finder で開く", "Letzten Bounce im Finder zeigen")) {
                            NSWorkspace.shared.activateFileViewerSelecting([saved])
                        }
                    }
                } label: {
                    Text(selectedBitDepth == .pcm24Bit ? "24bit" : "32f")
                        .font(LadylandFont.captionNumber)
                        .foregroundColor(theme.textTertiary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }

            Button {
                appState.resetAllPeakHolds()
            } label: {
                Text(language.text("Reset Peaks", "ピーククリア", "Peaks löschen"))
                    .font(LadylandFont.caption)
                    .foregroundColor(theme.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceSurface))
                    .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
            }
            .buttonStyle(.plain)

            if !isPerformanceLocked {
                ProduceFinalizeMenu(
                    slot: appState.rack.selectedSlot,
                    onExportSnapshot: quickExportSnapshot,
                    onOpenSelectiveImport: { showingSnapshotImportSheet = true }
                )
            }
        }
    }

    private func quickExportSnapshot() {
        let panel = NSSavePanel()
        panel.prompt = language.text("Export", "書き出す", "Exportieren")
        panel.nameFieldStringValue = LlDataSnapshot.fileName(for: Date())
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try appState.exportSnapshot(to: url, includeBlobs: true)
            snapshotToast = language.text(
                "Saved \(url.lastPathComponent)",
                "保存: \(url.lastPathComponent)",
                "Gespeichert: \(url.lastPathComponent)"
            )
        } catch {
            snapshotToast = error.localizedDescription
        }
    }
}

/// 選択中 `InstrumentSlot` の `defaultSnapshot` / `allNodes` 変化を局所的に `@ObservedObject` 購読し、
/// ドック全体を 60fps メーター更新に巻き込まずに `Finalize` メニューの活性状態を即時追従させる。
private struct ProduceFinalizeMenu: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var slot: InstrumentSlot
    let onExportSnapshot: () -> Void
    let onOpenSelectiveImport: () -> Void

    var body: some View {
        Menu {
            Button(language.text(
                "Remember T\(slot.index + 1) as Track Default",
                "T\(slot.index + 1) の現在構成を既定として記憶",
                "T\(slot.index + 1) als Track-Standard merken"
            )) {
                appState.rememberDefault(on: slot)
            }
            .disabled(slot.allNodes.isEmpty)

            Button(language.text(
                "Restore T\(slot.index + 1) Default",
                "T\(slot.index + 1) を既定へ戻す",
                "T\(slot.index + 1)-Standard laden"
            )) {
                appState.loadDefault(on: slot)
            }
            .disabled(slot.defaultSnapshot == nil)

            Divider()

            Button(language.text("Export Snapshot (.kdl)…", "スナップショットを書き出す (.kdl)…", "Snapshot exportieren (.kdl) …")) {
                onExportSnapshot()
            }
            Button(language.text("Selective Snapshot Import…", "スナップショット部分読み込み…", "Selektiver Snapshot-Import …")) {
                onOpenSelectiveImport()
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "archivebox")
                    .font(.system(size: 10))
                Text(language.text("Finalize", "仕上げ保存", "Finalisieren"))
                    .font(LadylandFont.caption)
            }
            .foregroundColor(theme.textSecondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceSurface))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }
}

// MARK: - Tiles Deck (Buses B1–B8 + Master)

private struct BusTilesDeckView: View {
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var rack: InstrumentRack
    let isPerformanceLocked: Bool

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: CreoUITokens.spacingS) {
                ForEach(rack.buses) { bus in
                    BusTileCardView(
                        bus: bus,
                        isSelected: !appState.isMasterStripFocused && rack.activeStrip == .bus(bus.index),
                        isPerformanceLocked: isPerformanceLocked
                    )
                }
                Divider().frame(height: SlotView.compactHeight - 16)
                MasterTileCardView(
                    rack: rack,
                    master: rack.masterStrip,
                    isSelected: appState.isMasterStripFocused
                )
            }
        }
        .frame(height: SlotView.compactHeight)
    }
}

private struct BusTileCardView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var bus: BusStrip
    let isSelected: Bool
    let isPerformanceLocked: Bool

    private var outputShortLabel: String {
        switch bus.outputTarget {
        case .master: return "→ MST"
        case .bus(let idx): return "→ B\(idx + 1)"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text("B\(bus.index + 1)")
                    .font(LadylandFont.badgeNumber)
                    .foregroundColor(isSelected ? theme.brandPrimary : theme.textSecondary)
                Spacer(minLength: 2)
                StripPeakHoldBadge(peakHold: bus.peakHold, clipped: bus.clipped) {
                    bus.resetPeakHold()
                }
            }

            Text(bus.busName)
                .font(LadylandFont.body)
                .foregroundColor(theme.textPrimary)
                .lineLimit(1)

            HStack(spacing: 5) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("FX \(bus.audioFXNodes.count)  \(outputShortLabel)")
                        .font(LadylandFont.captionNumber)
                        .foregroundColor(theme.textTertiary)
                        .lineLimit(1)

                    HStack(spacing: 4) {
                        Button {
                            appState.toggleBusMute(bus)
                        } label: {
                            Text("M")
                                .font(LadylandFont.captionNumber.bold())
                                .foregroundColor(bus.mute ? theme.semanticErrorText : theme.textTertiary)
                                .frame(width: 20, height: 18)
                                .background(
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(bus.mute ? theme.semanticErrorSubtle : theme.surfaceBgSubtle)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 3))
                        }
                        .buttonStyle(.plain)

                        Button {
                            bus.solo.toggle()
                            appState.xtouch.onChange()
                        } label: {
                            Text("S")
                                .font(LadylandFont.captionNumber.bold())
                                .foregroundColor(bus.solo ? theme.semanticWarningText : theme.textTertiary)
                                .frame(width: 20, height: 18)
                                .background(
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(bus.solo ? theme.semanticWarningSubtle : theme.surfaceBgSubtle)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 3))
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer(minLength: 0)

                GainBar(gain: bus.gain, isSelected: isSelected, height: 42)
                LevelBar(level: bus.level, height: 42)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 6)
        .frame(width: 118, height: SlotView.compactHeight)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                .fill(isSelected ? theme.brandPrimarySubtle : theme.surfaceSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                .stroke(isSelected ? theme.brandPrimary : theme.surfaceBorderSubtle, lineWidth: isSelected ? 2 : 1)
        )
        .overlay(alignment: .leading) {
            if let color = bus.rotoColor {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(RotoPaletteMap.color(color))
                    .frame(width: 3)
                    .padding(.vertical, 8)
                    .padding(.leading, 1.5)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusM))
        .onTapGesture {
            appState.selectBus(bus.index)
        }
    }
}

private struct MasterTileCardView: View {
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var rack: InstrumentRack
    @ObservedObject var master: MasterStrip
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text("MASTER")
                    .font(LadylandFont.badgeNumber)
                    .foregroundColor(isSelected ? theme.brandSecondary : theme.textSecondary)
                Spacer(minLength: 2)
                StripPeakHoldBadge(peakHold: master.peakHold, clipped: master.clipped) {
                    master.resetPeakHold()
                }
            }

            Text(appState.currentOutputInfo?.name ?? "Audio Out")
                .font(LadylandFont.caption)
                .foregroundColor(theme.textSecondary)
                .lineLimit(1)

            HStack(spacing: 5) {
                Text("FX \(master.audioFXNodes.count)")
                    .font(LadylandFont.captionNumber)
                    .foregroundColor(theme.textTertiary)
                Spacer(minLength: 0)
                GainBar(gain: rack.masterGain, isSelected: isSelected, height: 42)
                LevelBar(level: master.level, height: 42)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: 118, height: SlotView.compactHeight)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                .fill(isSelected ? theme.brandSecondarySubtle : theme.surfaceSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusM)
                .stroke(isSelected ? theme.brandSecondary : theme.surfaceBorderSubtle, lineWidth: isSelected ? 2 : 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusM))
        .onTapGesture {
            appState.selectMasterStrip()
        }
    }
}

// MARK: - Mini Mixer & Sends Dock (8ch Tracks ⇄ Buses + Pinned Master)

private struct MiniMixerSendsDockView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var rack: InstrumentRack
    @ObservedObject var xtouch: XTouchController
    let isPerformanceLocked: Bool

    var body: some View {
        HStack(spacing: CreoUITokens.spacingS) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if xtouch.layer == .buses {
                        ForEach(rack.buses) { bus in
                            MiniMixerBusCard(
                                bus: bus,
                                isSelected: !appState.isMasterStripFocused && rack.activeStrip == .bus(bus.index),
                                isPerformanceLocked: isPerformanceLocked
                            )
                        }
                    } else {
                        ForEach(xtouch.bank.indices(trackCount: rack.slots.count), id: \.self) { idx in
                            MiniMixerTrackCard(
                                slot: rack.slots[idx],
                                isSelected: !appState.isMasterStripFocused && rack.activeStrip == .track(idx),
                                isPerformanceLocked: isPerformanceLocked
                            )
                        }
                    }
                }
            }

            Divider().frame(height: 88)

            MiniMixerMasterCard(
                rack: rack,
                master: rack.masterStrip,
                xtouch: xtouch,
                isSelected: appState.isMasterStripFocused,
                isPerformanceLocked: isPerformanceLocked
            )
        }
        .frame(height: 100)
    }
}

private struct MiniMixerTrackCard: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var slot: InstrumentSlot
    let isSelected: Bool
    let isPerformanceLocked: Bool

    @State private var showingSends = false

    private var outputLabel: String {
        switch slot.outputTarget {
        case .master: return "→MST"
        case .bus(let idx): return "→B\(idx + 1)"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            // Row 1: Select + Peak Hold
            HStack(spacing: 4) {
                if let color = slot.rotoColor {
                    Circle().fill(RotoPaletteMap.color(color)).frame(width: 6, height: 6)
                }
                Button {
                    appState.select(slot.index)
                } label: {
                    Text("T\(slot.index + 1) \(slot.trackName ?? "—")")
                        .font(LadylandFont.caption.weight(isSelected ? .semibold : .regular))
                        .foregroundColor(isSelected ? theme.brandPrimary : theme.textPrimary)
                        .lineLimit(1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 2)

                StripPeakHoldBadge(peakHold: slot.peakHold, clipped: slot.clipped) {
                    slot.resetPeakHold()
                }
            }

            // Row 2: Fader + LevelBar + M / S
            HStack(spacing: 5) {
                Slider(
                    value: Binding(
                        get: { slot.gain },
                        set: { appState.setGain(slot, to: $0) }
                    ),
                    in: 0...1
                )
                .controlSize(.mini)

                LevelBar(level: slot.level, height: 18)

                miniToggle("M", active: slot.mute, activeFg: theme.semanticErrorText, activeBg: theme.semanticErrorSubtle) {
                    appState.toggleMute(slot)
                }
                miniToggle("S", active: slot.solo, activeFg: theme.semanticWarningText, activeBg: theme.semanticWarningSubtle) {
                    slot.solo.toggle()
                    appState.xtouch.onChange()
                }
            }

            // Row 3: Inserts (FX) · Aux Sends (Snd) · Output (→MST/B1..8)
            HStack(spacing: 4) {
                trackInsertsMenu
                trackSendsButton
                Spacer(minLength: 0)
                trackOutputControl
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: 148)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                .fill(isSelected ? theme.surfaceBgEmphasis : theme.surfaceBgSubtle)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                .stroke(isSelected ? theme.brandPrimary : theme.surfaceBorderSubtle, lineWidth: 1)
        )
    }

    private var trackInsertsMenu: some View {
        let nodes = slot.allNodes
        let audioGrouped = Dictionary(grouping: appState.rack.audioFXCatalog, by: \.manufacturer)
        let midiGrouped = Dictionary(grouping: appState.rack.midiFXCatalog, by: \.manufacturer)
        let instGrouped = Dictionary(grouping: appState.rack.catalog, by: \.manufacturer)

        return Menu {
            ForEach(nodes) { node in
                Menu("\(node.kind == .midiFX ? "[MIDI] " : (node.kind == .instrument ? "[Inst] " : "[FX] "))\(node.name)") {
                    Button(language.text("Open Plug-in Window", "画面を開く", "Fenster öffnen")) {
                        appState.openEditor(for: node, slotIndex: slot.index)
                    }
                    if node.kind != .instrument {
                        Button(node.bypassed
                            ? language.text("Enable", "有効化", "Aktivieren")
                            : language.text("Bypass", "バイパス", "Bypass")) {
                            appState.togglePluginBypass(node, in: slot)
                        }
                    }
                    if !isPerformanceLocked {
                        Divider()
                        Button(role: .destructive) {
                            appState.removePlugin(node, from: slot)
                        } label: {
                            Text(language.text("Remove", "削除", "Entfernen"))
                        }
                    }
                }
            }
            if !isPerformanceLocked {
                if !nodes.isEmpty { Divider() }
                Menu(language.text("+ MIDI FX", "+ MIDI FX", "+ MIDI-FX")) {
                    ForEach(midiGrouped.keys.sorted(), id: \.self) { vendor in
                        Menu(vendor) {
                            ForEach(midiGrouped[vendor] ?? []) { comp in
                                Button(comp.name) { appState.insertMIDIFX(comp, into: slot) }
                            }
                        }
                    }
                }
                Menu(language.text("+ Instrument", "+ 音源", "+ Instrument")) {
                    ForEach(instGrouped.keys.sorted(), id: \.self) { vendor in
                        Menu(vendor) {
                            ForEach(instGrouped[vendor] ?? []) { comp in
                                Button(comp.name) { appState.load(comp, into: slot) }
                            }
                        }
                    }
                }
                Menu(language.text("+ Audio FX", "+ Audio FX", "+ Audio-FX")) {
                    ForEach(audioGrouped.keys.sorted(), id: \.self) { vendor in
                        Menu(vendor) {
                            ForEach(audioGrouped[vendor] ?? []) { comp in
                                Button(comp.name) { appState.insertAudioFX(comp, into: slot) }
                            }
                        }
                    }
                }
            }
        } label: {
            Text("FX \(nodes.count)")
                .font(LadylandFont.captionNumber)
                .foregroundColor(nodes.isEmpty ? theme.textTertiary : theme.textSecondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceSurface))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var trackSendsButton: some View {
        let activeCount = slot.sends.values.filter { $0 > 0.001 }.count
        return Button {
            showingSends.toggle()
        } label: {
            Text("Snd \(activeCount)")
                .font(LadylandFont.captionNumber)
                .foregroundColor(activeCount > 0 ? theme.brandPrimary : theme.textTertiary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceSurface))
                .contentShape(RoundedRectangle(cornerRadius: 3))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingSends) {
            VStack(alignment: .leading, spacing: 6) {
                Text("T\(slot.index + 1) Aux Sends")
                    .font(LadylandFont.deskHeading)
                ForEach(appState.rack.buses) { bus in
                    HStack(spacing: 6) {
                        Text("B\(bus.index + 1)")
                            .font(LadylandFont.captionNumber)
                            .frame(width: 24, alignment: .leading)
                        Slider(
                            value: Binding(
                                get: { slot.sends[bus.index] ?? 0 },
                                set: { appState.setTrackSend(slot, busIndex: bus.index, level: $0) }
                            ),
                            in: 0...1
                        )
                        .frame(width: 110)
                        Text(String(format: "%.0f%%", (slot.sends[bus.index] ?? 0) * 100))
                            .font(LadylandFont.captionNumber)
                            .monospacedDigit()
                            .frame(width: 34, alignment: .trailing)
                    }
                }
            }
            .padding(CreoUITokens.spacingM)
        }
    }

    @ViewBuilder
    private var trackOutputControl: some View {
        if isPerformanceLocked {
            Text(outputLabel)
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
                Text(outputLabel)
                    .font(LadylandFont.captionNumber)
                    .foregroundColor(theme.textSecondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }
}

private struct MiniMixerBusCard: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var bus: BusStrip
    let isSelected: Bool
    let isPerformanceLocked: Bool

    @State private var showingSends = false

    private var outputLabel: String {
        switch bus.outputTarget {
        case .master: return "→MST"
        case .bus(let idx): return "→B\(idx + 1)"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                if let color = bus.rotoColor {
                    Circle().fill(RotoPaletteMap.color(color)).frame(width: 6, height: 6)
                }
                Button {
                    appState.selectBus(bus.index)
                } label: {
                    Text("B\(bus.index + 1) \(bus.busName)")
                        .font(LadylandFont.caption.weight(isSelected ? .semibold : .regular))
                        .foregroundColor(isSelected ? theme.brandPrimary : theme.textPrimary)
                        .lineLimit(1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 2)

                StripPeakHoldBadge(peakHold: bus.peakHold, clipped: bus.clipped) {
                    bus.resetPeakHold()
                }
            }

            HStack(spacing: 5) {
                Slider(
                    value: Binding(
                        get: { bus.gain },
                        set: { appState.setBusGain(bus, to: $0) }
                    ),
                    in: 0...1
                )
                .controlSize(.mini)

                LevelBar(level: bus.level, height: 18)

                miniToggle("M", active: bus.mute, activeFg: theme.semanticErrorText, activeBg: theme.semanticErrorSubtle) {
                    appState.toggleBusMute(bus)
                }
                miniToggle("S", active: bus.solo, activeFg: theme.semanticWarningText, activeBg: theme.semanticWarningSubtle) {
                    bus.solo.toggle()
                    appState.xtouch.onChange()
                }
            }

            HStack(spacing: 4) {
                busInsertsMenu
                busSendsButton
                Spacer(minLength: 0)
                busOutputControl
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: 148)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                .fill(isSelected ? theme.surfaceBgEmphasis : theme.surfaceBgSubtle)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                .stroke(isSelected ? theme.brandPrimary : theme.surfaceBorderSubtle, lineWidth: 1)
        )
    }

    private var busInsertsMenu: some View {
        let grouped = Dictionary(grouping: appState.rack.audioFXCatalog, by: \.manufacturer)
        return Menu {
            ForEach(Array(bus.audioFXNodes.enumerated()), id: \.element.id) { idx, node in
                Menu(node.name) {
                    Button(language.text("Open Plug-in Window", "画面を開く", "Fenster öffnen")) {
                        appState.openEditor(for: node, slotIndex: nil)
                    }
                    Button(node.bypassed
                        ? language.text("Enable", "有効化", "Aktivieren")
                        : language.text("Bypass", "バイパス", "Bypass")) {
                        appState.togglePluginBypass(node, in: bus)
                    }
                    if !isPerformanceLocked {
                        Divider()
                        Menu(language.text("Insert Before…", "この前に挿入…", "Davor einfügen …")) {
                            ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                                Menu(vendor) {
                                    ForEach(grouped[vendor] ?? []) { comp in
                                        Button(comp.name) { appState.insertBusAudioFX(comp, into: bus, at: idx) }
                                    }
                                }
                            }
                        }
                        Menu(language.text("Insert After…", "この後に挿入…", "Danach einfügen …")) {
                            ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                                Menu(vendor) {
                                    ForEach(grouped[vendor] ?? []) { comp in
                                        Button(comp.name) { appState.insertBusAudioFX(comp, into: bus, at: idx + 1) }
                                    }
                                }
                            }
                        }
                        Divider()
                        Button(role: .destructive) {
                            appState.removePlugin(node, from: bus)
                        } label: {
                            Text(language.text("Remove", "削除", "Entfernen"))
                        }
                    }
                }
            }
            if !isPerformanceLocked {
                if !bus.audioFXNodes.isEmpty { Divider() }
                Menu(language.text("+ Audio FX", "+ Audio FX", "+ Audio-FX")) {
                    ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                        Menu(vendor) {
                            ForEach(grouped[vendor] ?? []) { comp in
                                Button(comp.name) { appState.insertBusAudioFX(comp, into: bus) }
                            }
                        }
                    }
                }
            }
        } label: {
            Text("FX \(bus.audioFXNodes.count)")
                .font(LadylandFont.captionNumber)
                .foregroundColor(bus.audioFXNodes.isEmpty ? theme.textTertiary : theme.textSecondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceSurface))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var busSendsButton: some View {
        let activeCount = bus.sends.values.filter { $0 > 0.001 }.count
        return Button {
            showingSends.toggle()
        } label: {
            Text("Snd \(activeCount)")
                .font(LadylandFont.captionNumber)
                .foregroundColor(activeCount > 0 ? theme.brandPrimary : theme.textTertiary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceSurface))
                .contentShape(RoundedRectangle(cornerRadius: 3))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingSends) {
            VStack(alignment: .leading, spacing: 6) {
                Text("B\(bus.index + 1) Aux Sends")
                    .font(LadylandFont.deskHeading)
                ForEach(appState.rack.buses) { target in
                    if target.index != bus.index {
                        let allowed = appState.rack.canRouteBusSend(from: bus.index, to: target.index)
                        HStack(spacing: 6) {
                            Text("B\(target.index + 1)")
                                .font(LadylandFont.captionNumber)
                                .frame(width: 24, alignment: .leading)
                            Slider(
                                value: Binding(
                                    get: { bus.sends[target.index] ?? 0 },
                                    set: { _ = appState.setBusSend(bus.index, toBus: target.index, level: $0) }
                                ),
                                in: 0...1
                            )
                            .frame(width: 110)
                            .disabled(!allowed)
                            Text(String(format: "%.0f%%", (bus.sends[target.index] ?? 0) * 100))
                                .font(LadylandFont.captionNumber)
                                .monospacedDigit()
                                .frame(width: 34, alignment: .trailing)
                        }
                    }
                }
            }
            .padding(CreoUITokens.spacingM)
        }
    }

    @ViewBuilder
    private var busOutputControl: some View {
        if isPerformanceLocked {
            Text(outputLabel)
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
                Text(outputLabel)
                    .font(LadylandFont.captionNumber)
                    .foregroundColor(theme.textSecondary)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }
}

private struct MiniMixerMasterCard: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var rack: InstrumentRack
    @ObservedObject var master: MasterStrip
    @ObservedObject var xtouch: XTouchController
    let isSelected: Bool
    let isPerformanceLocked: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Button {
                    appState.selectMasterStrip()
                } label: {
                    Text("MASTER")
                        .font(LadylandFont.caption.bold())
                        .foregroundColor(isSelected ? theme.brandSecondary : theme.textPrimary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 2)

                StripPeakHoldBadge(peakHold: master.peakHold, clipped: master.clipped) {
                    master.resetPeakHold()
                }
            }

            HStack(spacing: 5) {
                Slider(
                    value: Binding(
                        get: { rack.masterGain },
                        set: { xtouch.setMaster($0) }
                    ),
                    in: 0...1
                )
                .controlSize(.mini)

                LevelBar(level: master.level, height: 18)
            }

            HStack(spacing: 4) {
                masterInsertsMenu
                Spacer(minLength: 0)
                Text(appState.currentOutputInfo?.name ?? "Out")
                    .font(LadylandFont.caption)
                    .foregroundColor(theme.textTertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(width: 144)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                .fill(isSelected ? theme.surfaceBgEmphasis : theme.surfaceBgSubtle)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                .stroke(isSelected ? theme.brandSecondary : theme.surfaceBorderSubtle, lineWidth: 1)
        )
    }

    private var masterInsertsMenu: some View {
        let grouped = Dictionary(grouping: rack.audioFXCatalog, by: \.manufacturer)
        return Menu {
            ForEach(Array(master.audioFXNodes.enumerated()), id: \.element.id) { idx, node in
                Menu(node.name) {
                    Button(language.text("Open Plug-in Window", "画面を開く", "Fenster öffnen")) {
                        appState.openEditor(for: node, slotIndex: nil)
                    }
                    Button(node.bypassed
                        ? language.text("Enable", "有効化", "Aktivieren")
                        : language.text("Bypass", "バイパス", "Bypass")) {
                        appState.toggleMasterPluginBypass(node)
                    }
                    if !isPerformanceLocked {
                        Divider()
                        Menu(language.text("Insert Before…", "この前に挿入…", "Davor einfügen …")) {
                            ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                                Menu(vendor) {
                                    ForEach(grouped[vendor] ?? []) { comp in
                                        Button(comp.name) { appState.insertMasterAudioFX(comp, at: idx) }
                                    }
                                }
                            }
                        }
                        Menu(language.text("Insert After…", "この後に挿入…", "Danach einfügen …")) {
                            ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                                Menu(vendor) {
                                    ForEach(grouped[vendor] ?? []) { comp in
                                        Button(comp.name) { appState.insertMasterAudioFX(comp, at: idx + 1) }
                                    }
                                }
                            }
                        }
                        Divider()
                        Button(role: .destructive) {
                            appState.removeMasterPlugin(node)
                        } label: {
                            Text(language.text("Remove", "削除", "Entfernen"))
                        }
                    }
                }
            }
            if !isPerformanceLocked {
                if !master.audioFXNodes.isEmpty { Divider() }
                Menu(language.text("+ Master FX", "+ Master FX", "+ Master-FX")) {
                    ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                        Menu(vendor) {
                            ForEach(grouped[vendor] ?? []) { comp in
                                Button(comp.name) { appState.insertMasterAudioFX(comp) }
                            }
                        }
                    }
                }
            }
        } label: {
            Text("FX \(master.audioFXNodes.count)")
                .font(LadylandFont.captionNumber)
                .foregroundColor(master.audioFXNodes.isEmpty ? theme.textTertiary : theme.textSecondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceSurface))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }
}

@MainActor
private func miniToggle(
    _ label: String,
    active: Bool,
    activeFg: Color,
    activeBg: Color,
    action: @escaping () -> Void
) -> some View {
    Button(action: action) {
        Text(label)
            .font(LadylandFont.captionNumber.bold())
            .foregroundColor(active ? activeFg : .secondary)
            .frame(width: 18, height: 18)
            .background(
                RoundedRectangle(cornerRadius: 3)
                    .fill(active ? activeBg : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 3))
    }
    .buttonStyle(.plain)
}
