//! Compose 右列の **`MASTER`（音の最終到達ノード）** と中列の **Bus** カード（design/20 §2）。
//!
//! どちらも角丸アイテム個体。左端の入力ポートは上流 Y 順に整列済み（ポートはキャンバスが描く）。
//! Master は Audio FX チェーン・ピーク・現在の出力デバイス・club-field `#studio` 共鳴を 1 枚に収める。

import CreoUI
import SwiftUI

struct DestinationNodeCardView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var master: MasterStrip
    @ObservedObject var fieldLink: FieldLink
    @ObservedObject var probe: SignalProbeController
    let size: CGSize
    let anchor: ComposeDestinationAnchor
    let focusedNodeID: UUID?
    let pinnedIDs: Set<UUID>
    let isPerformanceLocked: Bool

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: CreoUITokens.radiusM) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("◉ MASTER")
                    .font(LadylandFont.chipBold)
                    .foregroundColor(theme.brandPrimary)
                Text("(\(anchor.title(in: language)))")
                    .font(LadylandFont.chip)
                    .foregroundColor(theme.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                StripPeakHoldBadge(peakHold: master.peakHold, clipped: master.clipped) { master.resetPeakHold() }
            }
            Text(appState.currentOutputInfo?.name ?? language.text("Main Out", "メイン出力", "Hauptausgang"))
                .font(LadylandFont.deskBody.weight(.semibold))
                .foregroundColor(theme.textPrimary)
                .lineLimit(1)
            if fieldLink.connected {
                Text("⇄ club-field #studio")
                    .font(LadylandFont.chip)
                    .foregroundColor(theme.brandPrimary)
                    .lineLimit(1)
            }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(master.audioFXNodes) { node in
                        ComposeFXChip(
                            node: node,
                            isFocused: focusedNodeID == node.id,
                            isPinned: pinnedIDs.contains(node.id),
                            isProbed: probe.activePoint == .masterAudioFXOutput(node: node.id),
                            onFocus: { appState.composeFocus(node.id) },
                            onPin: { appState.composePin(node.id) },
                            onTogglePin: { appState.composeTogglePin(node.id) },
                            onProbe: { toggleProbe(.masterAudioFXOutput(node: node.id)) },
                            onToggleBypass: { appState.toggleMasterPluginBypass(node) },
                            onOpenWindow: { appState.openEditor(for: node, slotIndex: nil) },
                            onRemove: isPerformanceLocked ? nil : { appState.removeMasterPlugin(node) })
                    }
                    if !isPerformanceLocked {
                        ComposeAddFXMenu(catalog: appState.rack.audioFXCatalog) { appState.insertMasterAudioFX($0) }
                    }
                }
            }
        }
        .padding(8)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(shape.fill(theme.surfaceSurface))
        .overlay(shape.strokeBorder(theme.brandPrimary, lineWidth: 2).allowsHitTesting(false))
        .compositingGroup()
        .shadow(color: .black.opacity(0.28), radius: 3, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Master")
    }

    private func toggleProbe(_ point: SignalProbePoint) {
        probe.select(probe.activePoint == point ? nil : point)
    }
}

/// 中列の Bus カード。選択中かつ FX ありなら、モジュールはレイアウトが中に並べる（ここは枠と見出し）
struct BusNodeCardView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var bus: BusStrip
    let size: CGSize
    let isExpanded: Bool
    let isSelected: Bool
    let isPerformanceLocked: Bool

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: isExpanded ? CreoUITokens.radiusM : CreoUITokens.radiusS)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(bus.busName)
                    .font(LadylandFont.chipBold)
                    .foregroundColor(isSelected ? theme.brandPrimary : theme.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button { appState.toggleBusMute(bus) } label: {
                    Text("M")
                        .font(LadylandFont.chipBold)
                        .foregroundColor(bus.mute ? theme.surfaceBgBase : theme.textTertiary)
                        .frame(width: 14, height: 14)
                        .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                            .fill(bus.mute ? theme.semanticWarningText : theme.surfaceBgSubtle))
                }
                .buttonStyle(.plain)
                StripPeakHoldBadge(peakHold: bus.peakHold, clipped: bus.clipped) { bus.resetPeakHold() }
            }
            if !isExpanded {
                Text(summary)
                    .font(LadylandFont.chip)
                    .foregroundColor(theme.textTertiary)
                    .lineLimit(1)
                if !isPerformanceLocked {
                    ComposeAddFXMenu(catalog: appState.rack.audioFXCatalog) { appState.insertBusAudioFX($0, into: bus) }
                }
            } else if !isPerformanceLocked {
                HStack {
                    Spacer(minLength: 0)
                    ComposeAddFXMenu(catalog: appState.rack.audioFXCatalog) { appState.insertBusAudioFX($0, into: bus) }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(shape.fill(isExpanded ? theme.surfaceBgSubtle : theme.surfaceSurface))
        .overlay(shape.strokeBorder(isSelected ? theme.brandPrimary : theme.surfaceBorder, lineWidth: isSelected ? 1.5 : 1)
            .allowsHitTesting(false))
        .contentShape(shape)
        .onTapGesture { appState.selectBus(bus.index) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(bus.busName)
    }

    private var summary: String {
        let names = bus.audioFXNodes.map(\.name)
        return names.isEmpty ? language.text("(No FX)", "（FX なし）", "(Keine FX)") : names.joined(separator: " → ")
    }
}

/// Master の FX 1 行（角丸チップ）。クリック = 下段へ追従、ダブルクリック = ピン、● = Probe
struct ComposeFXChip: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @ObservedObject var node: PluginNode
    let isFocused: Bool
    let isPinned: Bool
    let isProbed: Bool
    let onFocus: () -> Void
    let onPin: () -> Void
    let onTogglePin: () -> Void
    let onProbe: () -> Void
    let onToggleBypass: () -> Void
    let onOpenWindow: () -> Void
    let onRemove: (() -> Void)?

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onProbe) {
                Circle()
                    .fill(isProbed ? theme.brandPrimary : theme.textTertiary.opacity(0.6))
                    .frame(width: 6, height: 6)
            }
            .buttonStyle(.plain)
            .help(language.text("Probe this signal", "この信号をプローブ", "Dieses Signal abhören"))
            Text(node.name)
                .font(LadylandFont.chip)
                .foregroundColor(node.bypassed ? theme.textTertiary : theme.textPrimary)
                .strikethrough(node.bypassed)
                .lineLimit(1)
            Spacer(minLength: 0)
            Button(action: onTogglePin) {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 8))
                    .foregroundColor(isPinned ? theme.brandPrimary : theme.textTertiary)
            }
            .buttonStyle(.plain)
            Button(action: onToggleBypass) {
                Image(systemName: "power")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundColor(node.bypassed ? theme.textTertiary : theme.brandPrimary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 5)
        .frame(height: 18)
        .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgBase))
        .overlay(
            RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                .strokeBorder(isFocused ? theme.brandPrimary : Color.clear, lineWidth: 1)
                .allowsHitTesting(false))
        .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
        .gesture(
            TapGesture(count: 2).onEnded { onPin() }
                .exclusively(before: TapGesture().onEnded { onFocus() }))
        .contextMenu {
            Button(language.text("Open in Separate Window", "別ウィンドウで開く", "In eigenem Fenster öffnen"), action: onOpenWindow)
            if let onRemove {
                Divider()
                Button(language.text("Remove", "削除", "Entfernen"), role: .destructive, action: onRemove)
            }
        }
    }
}

/// `+ FX` のカタログメニュー（Bus / Master 共通）
struct ComposeAddFXMenu: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let catalog: [InstrumentComponent]
    let onPick: (InstrumentComponent) -> Void

    var body: some View {
        Menu {
            if catalog.isEmpty {
                Text(language.text("No Audio FX Installed", "Audio FX なし", "Keine Audio-FX installiert"))
            }
            let grouped = Dictionary(grouping: catalog, by: \.manufacturer)
            ForEach(grouped.keys.sorted(), id: \.self) { vendor in
                Menu(vendor) {
                    ForEach(grouped[vendor] ?? []) { comp in
                        Button(comp.name) { onPick(comp) }
                    }
                }
            }
        } label: {
            Text(language.text("+ FX", "+ FX", "+ FX"))
                .font(LadylandFont.chip)
                .foregroundColor(theme.textSecondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }
}
