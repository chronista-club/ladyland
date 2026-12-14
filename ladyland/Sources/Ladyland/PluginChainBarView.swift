//! Play ワークスペース上部のシリアル・シグナルチェーン・バー（design/17）。
//!
//! `[MIDI FX …] → [Instrument] → [Audio FX …] → [Output (Master / Bus 1–8)]`
//! の直列フローを一列に可視化し、前後への挿入・順序入替・Bypass・FocusPane 表示切替・
//! 別ウィンドウ展開をワンクリックで行う。

import CreoUI
import SwiftUI

struct PluginChainBarView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var slot: InstrumentSlot
    var isPerformanceLocked: Bool = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: CreoUITokens.spacingXs) {
                Text("T\(slot.index + 1)")
                    .font(LadylandFont.badgeNumber)
                    .foregroundColor(theme.textSecondary)
                    .padding(.trailing, 2)

                // ── 前段: MIDI FX スタック ──
                ForEach(Array(slot.midiFXNodes.enumerated()), id: \.element.id) { idx, node in
                    pluginChip(
                        node: node,
                        badge: "MIDI",
                        canMoveEarlier: idx > 0,
                        canMoveLater: idx < slot.midiFXNodes.count - 1,
                        onMoveEarlier: { appState.moveMIDIFX(in: slot, from: idx, to: idx - 1) },
                        onMoveLater: { appState.moveMIDIFX(in: slot, from: idx, to: idx + 1) },
                        insertCatalog: appState.rack.midiFXCatalog,
                        onInsertBefore: { comp in appState.insertMIDIFX(comp, into: slot, at: idx) },
                        onInsertAfter: { comp in appState.insertMIDIFX(comp, into: slot, at: idx + 1) }
                    )
                    flowArrow
                }

                if !isPerformanceLocked {
                    addPluginMenu(
                        title: language.text("+ MIDI FX", "+ MIDI FX", "+ MIDI-FX"),
                        catalog: appState.rack.midiFXCatalog,
                        emptyHint: language.text("No MIDI FX Installed", "MIDI FX なし", "Keine MIDI-FX installiert")
                    ) { comp in
                        appState.insertMIDIFX(comp, into: slot)
                    }

                    flowArrow
                }

                // ── 中核: Instrument（音源）──
                if let inst = slot.instrumentNode {
                    instrumentChip(inst)
                } else if !isPerformanceLocked {
                    addPluginMenu(
                        title: language.text("+ Instrument", "+ 音源", "+ Instrument"),
                        catalog: appState.rack.catalog,
                        emptyHint: language.text("No Instruments", "音源なし", "Keine Instrumente"),
                        emphasized: true
                    ) { comp in
                        appState.load(comp, into: slot)
                    }
                } else {
                    Text(language.text("(Empty)", "（空）", "(Leer)"))
                        .font(LadylandFont.chip)
                        .foregroundColor(theme.textTertiary)
                }

                flowArrow

                // ── 後段: Audio FX スタック ──
                ForEach(Array(slot.audioFXNodes.enumerated()), id: \.element.id) { idx, node in
                    pluginChip(
                        node: node,
                        badge: "FX",
                        canMoveEarlier: idx > 0,
                        canMoveLater: idx < slot.audioFXNodes.count - 1,
                        onMoveEarlier: { appState.moveAudioFX(in: slot, from: idx, to: idx - 1) },
                        onMoveLater: { appState.moveAudioFX(in: slot, from: idx, to: idx + 1) },
                        insertCatalog: appState.rack.audioFXCatalog,
                        onInsertBefore: { comp in appState.insertAudioFX(comp, into: slot, at: idx) },
                        onInsertAfter: { comp in appState.insertAudioFX(comp, into: slot, at: idx + 1) }
                    )
                    flowArrow
                }

                if !isPerformanceLocked {
                    addPluginMenu(
                        title: language.text("+ Audio FX", "+ Audio FX", "+ Audio-FX"),
                        catalog: appState.rack.audioFXCatalog,
                        emptyHint: language.text("No Audio FX Installed", "Audio FX なし", "Keine Audio-FX installiert")
                    ) { comp in
                        appState.insertAudioFX(comp, into: slot)
                    }

                    flowArrow
                }

                // ── 終端: Output 先（Master / Bus 1〜8）──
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
                    outputMenu
                }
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
    private func instrumentChip(_ node: PluginNode) -> some View {
        let isFocused = slot.focusedNode?.id == node.id
        HStack(spacing: 4) {
            Text("INST")
                .font(LadylandFont.captionNumber)
                .foregroundColor(isFocused ? theme.brandPrimary : theme.textTertiary)
            Button {
                appState.selectFocusedPlugin(node.id, on: slot)
            } label: {
                Text(node.name)
                    .font(isFocused ? LadylandFont.chipBold : LadylandFont.chip)
                    .foregroundColor(isFocused ? theme.textPrimary : theme.textSecondary)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)

            Button {
                appState.openEditor(for: node, slotIndex: slot.index)
            } label: {
                Image(systemName: "macwindow")
                    .font(.system(size: 10))
                    .foregroundColor(theme.textTertiary)
            }
            .buttonStyle(.plain)
            .help(language.text("Open in Separate Window", "別ウィンドウで開く", "In eigenem Fenster öffnen"))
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
                appState.selectFocusedPlugin(node.id, on: slot)
            }
            Button(language.text("Open in Separate Window", "別ウィンドウで開く", "In eigenem Fenster öffnen")) {
                appState.openEditor(for: node, slotIndex: slot.index)
            }
            if !isPerformanceLocked {
                Divider()
                Menu(language.text("Replace Instrument…", "音源を差し替え…", "Instrument ersetzen …")) {
                    catalogMenuItems(appState.rack.catalog) { comp in
                        appState.load(comp, into: slot)
                    }
                }
                Button(role: .destructive) {
                    appState.removePlugin(node, from: slot)
                } label: {
                    Text(language.text("Remove Instrument", "音源を外す", "Instrument entfernen"))
                }
            }
        }
    }

    @ViewBuilder
    private func pluginChip(
        node: PluginNode,
        badge: String,
        canMoveEarlier: Bool,
        canMoveLater: Bool,
        onMoveEarlier: @escaping () -> Void,
        onMoveLater: @escaping () -> Void,
        insertCatalog: [InstrumentComponent],
        onInsertBefore: @escaping (InstrumentComponent) -> Void,
        onInsertAfter: @escaping (InstrumentComponent) -> Void
    ) -> some View {
        let isFocused = slot.focusedNode?.id == node.id
        HStack(spacing: 4) {
            Button {
                appState.togglePluginBypass(node, in: slot)
            } label: {
                Circle()
                    .fill(node.bypassed ? theme.textTertiary.opacity(0.35) : theme.live)
                    .frame(width: 7, height: 7)
            }
            .buttonStyle(.plain)
            .help(node.bypassed
                ? language.text("Enable Plug-in", "バイパス解除", "Plug-in aktivieren")
                : language.text("Bypass Plug-in", "バイパス", "Plug-in umgehen"))

            Text(badge)
                .font(LadylandFont.captionNumber)
                .foregroundColor(theme.textTertiary)

            Button {
                appState.selectFocusedPlugin(node.id, on: slot)
            } label: {
                Text(node.name)
                    .font(isFocused ? LadylandFont.chipBold : LadylandFont.chip)
                    .foregroundColor(node.bypassed ? theme.textTertiary : (isFocused ? theme.textPrimary : theme.textSecondary))
                    .strikethrough(node.bypassed)
                    .lineLimit(1)
            }
            .buttonStyle(.plain)

            Button {
                appState.openEditor(for: node, slotIndex: slot.index)
            } label: {
                Image(systemName: "macwindow")
                    .font(.system(size: 10))
                    .foregroundColor(theme.textTertiary)
            }
            .buttonStyle(.plain)
            .help(language.text("Open in Separate Window", "別ウィンドウで開く", "In eigenem Fenster öffnen"))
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
                appState.selectFocusedPlugin(node.id, on: slot)
            }
            Button(language.text("Open in Separate Window", "別ウィンドウで開く", "In eigenem Fenster öffnen")) {
                appState.openEditor(for: node, slotIndex: slot.index)
            }
            Button(node.bypassed
                ? language.text("Enable", "有効化", "Aktivieren")
                : language.text("Bypass", "バイパス", "Bypass")) {
                appState.togglePluginBypass(node, in: slot)
            }
            if !isPerformanceLocked {
                Divider()
                Menu(language.text("Insert Before…", "この前に挿入…", "Davor einfügen …")) {
                    catalogMenuItems(insertCatalog, onPick: onInsertBefore)
                }
                Menu(language.text("Insert After…", "この後に挿入…", "Danach einfügen …")) {
                    catalogMenuItems(insertCatalog, onPick: onInsertAfter)
                }
                if canMoveEarlier {
                    Button(language.text("Move Earlier", "前へ移動", "Nach vorne")) { onMoveEarlier() }
                }
                if canMoveLater {
                    Button(language.text("Move Later", "後ろへ移動", "Nach hinten")) { onMoveLater() }
                }
                Divider()
                Button(role: .destructive) {
                    appState.removePlugin(node, from: slot)
                } label: {
                    Text(language.text("Remove", "削除", "Entfernen"))
                }
            }
        }
    }

    @ViewBuilder
    private func addPluginMenu(
        title: String,
        catalog: [InstrumentComponent],
        emptyHint: String,
        emphasized: Bool = false,
        onPick: @escaping (InstrumentComponent) -> Void
    ) -> some View {
        Menu {
            if catalog.isEmpty {
                Text(emptyHint)
            } else {
                catalogMenuItems(catalog, onPick: onPick)
            }
        } label: {
            Text(title)
                .font(LadylandFont.chip)
                .foregroundColor(emphasized ? theme.brandPrimary : theme.textSecondary)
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
        switch slot.outputTarget {
        case .master:
            return "Master"
        case .bus(let idx):
            return appState.rack.buses.indices.contains(idx)
                ? appState.rack.buses[idx].busName
                : "Bus \(idx + 1)"
        }
    }

    private var outputMenu: some View {
        Menu {
            Button {
                appState.setTrackOutput(slot, to: .master)
            } label: {
                if slot.outputTarget == .master {
                    Label("Master", systemImage: "checkmark")
                } else {
                    Text("Master")
                }
            }
            Divider()
            ForEach(appState.rack.buses) { bus in
                Button {
                    appState.setTrackOutput(slot, to: .bus(bus.index))
                } label: {
                    if slot.outputTarget == .bus(bus.index) {
                        Label(bus.busName, systemImage: "checkmark")
                    } else {
                        Text(bus.busName)
                    }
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
        .help(language.text(
            "Track Output Destination (Master or Bus 1–8)",
            "トラックの出力先（Master または Bus 1〜8）",
            "Track-Ausgangsziel (Master oder Bus 1–8)"
        ))
    }
}
