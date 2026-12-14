//! `Play` ステージ用のストリップフォーカス切替 (`Track T1–T64` ⇄ `Bus 1–8` ⇄ `Master`) と
//! Bus / Master 直列 Audio FX チェーンバー (`design/17`・`design/18`)。

import CreoUI
import SwiftUI

/// Peak Hold / Clip ラッチを表示し、クリックでリセットする共通バッジ。
struct StripPeakHoldBadge: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let peakHold: Float
    let clipped: Bool
    let onReset: () -> Void

    var body: some View {
        Button(action: onReset) {
            HStack(spacing: 3) {
                if clipped {
                    Text("CLIP")
                        .font(LadylandFont.captionNumber.bold())
                        .foregroundColor(theme.semanticErrorText)
                } else {
                    Text(peakHold > 0.0005 ? String(format: "%.0f%%", peakHold * 100) : "0%")
                        .font(LadylandFont.captionNumber)
                        .foregroundColor(peakHold > 0.85 ? theme.semanticWarningText : theme.textTertiary)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .fill(clipped ? theme.semanticErrorSubtle : theme.surfaceBgSubtle)
            )
            .overlay(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .stroke(clipped ? theme.semanticError : Color.clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
        }
        .buttonStyle(.plain)
        .help(language.text(
            "Peak Hold / Clip indicator — click to reset",
            "Peak Hold / Clip 表示（クリックでリセット）",
            "Peak-Hold- / Clip-Anzeige — Klicken zum Zurücksetzen"
        ))
    }
}

/// `Play` ステージ上部で Track / Bus 1–8 / Master のチェーン表示対象を切り替えるヘッダ。
struct PlayStripHeaderBar: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var rack: InstrumentRack
    let stage: WorkspaceTab

    private var isTrackActive: Bool {
        if appState.isMasterStripFocused { return false }
        if case .track = rack.activeStrip { return true }
        return false
    }

    private var activeBusIndex: Int? {
        if appState.isMasterStripFocused { return nil }
        if case .bus(let idx) = rack.activeStrip { return idx }
        return nil
    }

    var body: some View {
        HStack(spacing: CreoUITokens.spacingXs) {
            // 1. 鍵盤演奏中の Track ピル
            let slot = rack.selectedSlot
            Button {
                appState.select(rack.selected)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "pianokeys")
                        .font(.system(size: 10))
                    Text("T\(slot.index + 1): \(slot.trackName ?? language.text("Empty", "空き", "Leer"))")
                        .font(isTrackActive ? LadylandFont.chipBold : LadylandFont.chip)
                        .lineLimit(1)
                }
                .foregroundColor(isTrackActive ? theme.brandPrimary : theme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .fill(isTrackActive ? theme.brandPrimarySubtle : theme.surfaceBgSubtle)
                )
                .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
            }
            .buttonStyle(.plain)

            // 2. Bus 1–8 クイックフォーカス選択
            Menu {
                ForEach(rack.buses) { bus in
                    Button {
                        appState.selectBus(bus.index)
                    } label: {
                        let label = "B\(bus.index + 1): \(bus.busName) (\(bus.audioFXNodes.count) FX)"
                        if activeBusIndex == bus.index {
                            Label(label, systemImage: "checkmark")
                        } else {
                            Text(label)
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 10))
                    if let idx = activeBusIndex, rack.buses.indices.contains(idx) {
                        Text("B\(idx + 1): \(rack.buses[idx].busName)")
                            .font(LadylandFont.chipBold)
                    } else {
                        Text(language.text("Buses (1–8)", "Bus (1〜8)", "Busse (1–8)"))
                            .font(LadylandFont.chip)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8))
                }
                .foregroundColor(activeBusIndex != nil ? theme.brandPrimary : theme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .fill(activeBusIndex != nil ? theme.brandPrimarySubtle : theme.surfaceBgSubtle)
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            // 3. Master スタックフォーカス
            Button {
                appState.selectMasterStrip()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "waveform.path")
                        .font(.system(size: 10))
                    Text("Master")
                        .font(appState.isMasterStripFocused ? LadylandFont.chipBold : LadylandFont.chip)
                }
                .foregroundColor(appState.isMasterStripFocused ? theme.brandSecondary : theme.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .fill(appState.isMasterStripFocused ? theme.brandSecondarySubtle : theme.surfaceBgSubtle)
                )
                .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            // 現在フォーカス中のストリップ Peak Hold / Clip + Produce 全リセット
            activeStripPeakView

            if stage.isProduceStage {
                Button {
                    appState.resetAllPeakHolds()
                } label: {
                    Text(language.text("Reset All Peaks", "全ピーククリア", "Alle Peaks zurücksetzen"))
                        .font(LadylandFont.caption)
                        .foregroundColor(theme.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                                .fill(theme.surfaceBgSubtle)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var activeStripPeakView: some View {
        if appState.isMasterStripFocused {
            MasterPeakObserverView(master: rack.masterStrip)
        } else if let idx = activeBusIndex, rack.buses.indices.contains(idx) {
            BusPeakObserverView(bus: rack.buses[idx])
        } else {
            SlotPeakObserverView(slot: rack.selectedSlot)
        }
    }
}

private struct SlotPeakObserverView: View {
    @ObservedObject var slot: InstrumentSlot
    var body: some View {
        StripPeakHoldBadge(peakHold: slot.peakHold, clipped: slot.clipped) {
            slot.resetPeakHold()
        }
    }
}

private struct BusPeakObserverView: View {
    @ObservedObject var bus: BusStrip
    var body: some View {
        StripPeakHoldBadge(peakHold: bus.peakHold, clipped: bus.clipped) {
            bus.resetPeakHold()
        }
    }
}

private struct MasterPeakObserverView: View {
    @ObservedObject var master: MasterStrip
    var body: some View {
        StripPeakHoldBadge(peakHold: master.peakHold, clipped: master.clipped) {
            master.resetPeakHold()
        }
    }
}

/// `Bus 1–8` 用の直列 Audio FX チェーンバー (`[B1] -> [Audio FX...] -> [Output]`)。
struct BusChainBarView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var bus: BusStrip
    var isPerformanceLocked: Bool = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: CreoUITokens.spacingXs) {
                Text("B\(bus.index + 1) · \(bus.busName)")
                    .font(LadylandFont.badgeNumber)
                    .foregroundColor(theme.brandPrimary)
                    .padding(.trailing, 2)

                ForEach(Array(bus.audioFXNodes.enumerated()), id: \.element.id) { idx, node in
                    fxChip(node: node, index: idx)
                    flowArrow
                }

                if !isPerformanceLocked {
                    addFXMenu { comp in
                        appState.insertBusAudioFX(comp, into: bus)
                    }
                    flowArrow
                }

                busOutputControl
            }
            .padding(.horizontal, CreoUITokens.spacingS)
            .padding(.vertical, 6)
        }
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .fill(theme.surfaceSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .stroke(theme.surfaceBorderSubtle, lineWidth: 1)
        )
    }

    private var flowArrow: some View {
        Image(systemName: "arrow.right")
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(theme.textTertiary)
    }

    @ViewBuilder
    private func fxChip(node: PluginNode, index: Int) -> some View {
        let isFocused = !appState.isMasterStripFocused
            && appState.rack.activeStrip == .bus(bus.index)
            && bus.focusedNode?.id == node.id

        HStack(spacing: 4) {
            Button {
                appState.togglePluginBypass(node, in: bus)
            } label: {
                Circle()
                    .fill(node.bypassed ? theme.textTertiary.opacity(0.35) : theme.live)
                    .frame(width: 7, height: 7)
            }
            .buttonStyle(.plain)

            Text("FX")
                .font(LadylandFont.captionNumber)
                .foregroundColor(theme.textTertiary)

            Button {
                appState.selectFocusedPlugin(node.id, on: bus)
            } label: {
                Text(node.name)
                    .font(isFocused ? LadylandFont.chipBold : LadylandFont.chip)
                    .foregroundColor(node.bypassed ? theme.textTertiary : (isFocused ? theme.textPrimary : theme.textSecondary))
                    .strikethrough(node.bypassed)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)

            Button {
                appState.openEditor(for: node, slotIndex: nil)
            } label: {
                Image(systemName: "macwindow")
                    .font(.system(size: 10))
                    .foregroundColor(theme.textTertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                .fill(isFocused ? theme.surfaceBgEmphasis : theme.surfaceBgSubtle)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                .stroke(isFocused ? theme.brandPrimary : theme.surfaceBorderSubtle, lineWidth: 1)
        )
        .contextMenu {
            Button(language.text("Show in Center", "中央に表示", "Im Zentrum anzeigen")) {
                appState.selectFocusedPlugin(node.id, on: bus)
            }
            Button(language.text("Open in Separate Window", "別ウィンドウで開く", "In eigenem Fenster öffnen")) {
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
                    catalogMenuItems(appState.rack.audioFXCatalog) { comp in
                        appState.insertBusAudioFX(comp, into: bus, at: index)
                    }
                }
                Menu(language.text("Insert After…", "この後に挿入…", "Danach einfügen …")) {
                    catalogMenuItems(appState.rack.audioFXCatalog) { comp in
                        appState.insertBusAudioFX(comp, into: bus, at: index + 1)
                    }
                }
                if index > 0 {
                    Button(language.text("Move Earlier", "前へ移動", "Nach vorne")) {
                        appState.moveBusAudioFX(in: bus, from: index, to: index - 1)
                    }
                }
                if index < bus.audioFXNodes.count - 1 {
                    Button(language.text("Move Later", "後ろへ移動", "Nach hinten")) {
                        appState.moveBusAudioFX(in: bus, from: index, to: index + 1)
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

    @ViewBuilder
    private func addFXMenu(onPick: @escaping (InstrumentComponent) -> Void) -> some View {
        Menu {
            if appState.rack.audioFXCatalog.isEmpty {
                Text(language.text("No Audio FX Installed", "Audio FX なし", "Keine Audio-FX installiert"))
            } else {
                catalogMenuItems(appState.rack.audioFXCatalog, onPick: onPick)
            }
        } label: {
            Text(language.text("+ Audio FX", "+ Audio FX", "+ Audio-FX"))
                .font(LadylandFont.chip)
                .foregroundColor(theme.textSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .fill(theme.surfaceBgSubtle)
                )
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    @ViewBuilder
    private func catalogMenuItems(
        _ catalog: [InstrumentComponent],
        onPick: @escaping (InstrumentComponent) -> Void
    ) -> some View {
        let grouped = Dictionary(grouping: catalog, by: \.manufacturer)
        ForEach(grouped.keys.sorted(), id: \.self) { vendor in
            Menu(vendor) {
                ForEach(grouped[vendor] ?? []) { comp in
                    Button(comp.name) { onPick(comp) }
                }
            }
        }
    }

    private var outputTitle: String {
        switch bus.outputTarget {
        case .master: return "Master"
        case .bus(let idx):
            return appState.rack.buses.indices.contains(idx)
                ? appState.rack.buses[idx].busName
                : "Bus \(idx + 1)"
        }
    }

    @ViewBuilder
    private var busOutputControl: some View {
        if isPerformanceLocked {
            HStack(spacing: 3) {
                Image(systemName: "speaker.wave.2")
                    .font(.system(size: 10))
                Text(outputTitle)
                    .font(LadylandFont.chip)
            }
            .foregroundColor(theme.textTertiary)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .fill(theme.surfaceBgSubtle)
            )
        } else {
            Menu {
                Button {
                    _ = appState.setBusOutput(bus.index, to: .master)
                } label: {
                    if bus.outputTarget == .master {
                        Label("Master", systemImage: "checkmark")
                    } else {
                        Text("Master")
                    }
                }
                Divider()
                ForEach(appState.rack.buses) { target in
                    if target.index != bus.index {
                        let allowed = appState.rack.canRouteBusOutput(from: bus.index, to: target.index)
                        Button {
                            _ = appState.setBusOutput(bus.index, to: .bus(target.index))
                        } label: {
                            if bus.outputTarget == .bus(target.index) {
                                Label(target.busName, systemImage: "checkmark")
                            } else {
                                Text(target.busName)
                            }
                        }
                        .disabled(!allowed)
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "speaker.wave.2")
                        .font(.system(size: 10))
                    Text(outputTitle)
                        .font(LadylandFont.chip)
                }
                .foregroundColor(theme.textSecondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .fill(theme.surfaceBgSubtle)
                )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }
}

/// `Master` ストリップ用の直列 Audio FX チェーンバー (`[MASTER] -> [Audio FX...] -> [Hardware Out]`)。
struct MasterChainBarView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var master: MasterStrip
    var isPerformanceLocked: Bool = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: CreoUITokens.spacingXs) {
                Text("MASTER")
                    .font(LadylandFont.badgeNumber)
                    .foregroundColor(theme.brandSecondary)
                    .padding(.trailing, 2)

                ForEach(Array(master.audioFXNodes.enumerated()), id: \.element.id) { idx, node in
                    fxChip(node: node, index: idx)
                    flowArrow
                }

                if !isPerformanceLocked {
                    Menu {
                        let grouped = Dictionary(grouping: appState.rack.audioFXCatalog, by: \.manufacturer)
                        ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                            Menu(vendor) {
                                ForEach(grouped[vendor] ?? []) { comp in
                                    Button(comp.name) {
                                        appState.insertMasterAudioFX(comp)
                                    }
                                }
                            }
                        }
                    } label: {
                        Text(language.text("+ Master FX", "+ Master FX", "+ Master-FX"))
                            .font(LadylandFont.chip)
                            .foregroundColor(theme.textSecondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                                    .fill(theme.surfaceBgSubtle)
                            )
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    flowArrow
                }

                HStack(spacing: 3) {
                    Image(systemName: "hifispeaker.2.fill")
                        .font(.system(size: 10))
                    Text(appState.currentOutputInfo?.name ?? "Audio Out")
                        .font(LadylandFont.chip)
                        .lineLimit(1)
                }
                .foregroundColor(theme.textTertiary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .fill(theme.surfaceBgSubtle)
                )
            }
            .padding(.horizontal, CreoUITokens.spacingS)
            .padding(.vertical, 6)
        }
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .fill(theme.surfaceSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .stroke(theme.surfaceBorderSubtle, lineWidth: 1)
        )
    }

    private var flowArrow: some View {
        Image(systemName: "arrow.right")
            .font(.system(size: 10, weight: .semibold))
            .foregroundColor(theme.textTertiary)
    }

    @ViewBuilder
    private func fxChip(node: PluginNode, index: Int) -> some View {
        let isFocused = appState.isMasterStripFocused && master.focusedNode?.id == node.id
        HStack(spacing: 4) {
            Button {
                appState.toggleMasterPluginBypass(node)
            } label: {
                Circle()
                    .fill(node.bypassed ? theme.textTertiary.opacity(0.35) : theme.live)
                    .frame(width: 7, height: 7)
            }
            .buttonStyle(.plain)

            Text("MST")
                .font(LadylandFont.captionNumber)
                .foregroundColor(theme.textTertiary)

            Button {
                appState.selectFocusedMasterPlugin(node.id)
            } label: {
                Text(node.name)
                    .font(isFocused ? LadylandFont.chipBold : LadylandFont.chip)
                    .foregroundColor(node.bypassed ? theme.textTertiary : (isFocused ? theme.textPrimary : theme.textSecondary))
                    .strikethrough(node.bypassed)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)

            Button {
                appState.openEditor(for: node, slotIndex: nil)
            } label: {
                Image(systemName: "macwindow")
                    .font(.system(size: 10))
                    .foregroundColor(theme.textTertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                .fill(isFocused ? theme.surfaceBgEmphasis : theme.surfaceBgSubtle)
        )
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                .stroke(isFocused ? theme.brandSecondary : theme.surfaceBorderSubtle, lineWidth: 1)
        )
        .contextMenu {
            Button(language.text("Show in Center", "中央に表示", "Im Zentrum anzeigen")) {
                appState.selectFocusedMasterPlugin(node.id)
            }
            Button(language.text("Open in Separate Window", "別ウィンドウで開く", "In eigenem Fenster öffnen")) {
                appState.openEditor(for: node, slotIndex: nil)
            }
            Button(node.bypassed
                ? language.text("Enable", "有効化", "Aktivieren")
                : language.text("Bypass", "バイパス", "Bypass")) {
                appState.toggleMasterPluginBypass(node)
            }
            if !isPerformanceLocked {
                Divider()
                let grouped = Dictionary(grouping: appState.rack.audioFXCatalog, by: \.manufacturer)
                Menu(language.text("Insert Before…", "この前に挿入…", "Davor einfügen …")) {
                    ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                        Menu(vendor) {
                            ForEach(grouped[vendor] ?? []) { comp in
                                Button(comp.name) {
                                    appState.insertMasterAudioFX(comp, at: index)
                                }
                            }
                        }
                    }
                }
                Menu(language.text("Insert After…", "この後に挿入…", "Danach einfügen …")) {
                    ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                        Menu(vendor) {
                            ForEach(grouped[vendor] ?? []) { comp in
                                Button(comp.name) {
                                    appState.insertMasterAudioFX(comp, at: index + 1)
                                }
                            }
                        }
                    }
                }
                if index > 0 {
                    Button(language.text("Move Earlier", "前へ移動", "Nach vorne")) {
                        appState.moveMasterAudioFX(from: index, to: index - 1)
                    }
                }
                if index < master.audioFXNodes.count - 1 {
                    Button(language.text("Move Later", "後ろへ移動", "Nach hinten")) {
                        appState.moveMasterAudioFX(from: index, to: index + 1)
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
}
