//! Compose の**演者コンテナ**（Guitar / Bass / Drum / Kbd …、design/20 §2）。
//!
//! - 非選択 = 1 行のコンパクト角丸カプセル（パート名・色アクセント・Mute/Solo・ピーク・右端の出力ポート）
//! - 選択 = 横に展開した角丸コンテナ。中身（`[▶P]` → MIDI FX → Instrument → Audio FX）は
//!   レイアウトが置く別カードで、このビューは枠と見出し（プラグイン追加・出力先・Aux Send）を受け持つ
//! - Play ロック（`isPerformanceLocked`）中は構成を変える操作を出さない

import CreoUI
import StoryKit
import SwiftUI

struct PerformerContainerCardView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var slot: InstrumentSlot
    let key: ComposePerformerKey
    let title: String
    let size: CGSize
    let isExpanded: Bool
    let isPerformanceLocked: Bool
    let onSelect: () -> Void

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: isExpanded ? CreoUITokens.radiusM : CreoUITokens.radiusS)
    }

    private var accent: Color {
        slot.rotoColor.map(RotoPaletteMap.color) ?? theme.textTertiary
    }

    var body: some View {
        Group {
            if isExpanded {
                expandedHeader
                    .frame(width: size.width, height: size.height, alignment: .topLeading)
                    .background(shape.fill(theme.surfaceBgSubtle))
                    .overlay(shape.strokeBorder(theme.brandPrimary, lineWidth: 1.5).allowsHitTesting(false))
            } else {
                collapsedCapsule
                    .frame(width: size.width, height: size.height, alignment: .leading)
                    .background(shape.fill(theme.surfaceSurface))
                    .overlay(shape.strokeBorder(theme.surfaceBorder, lineWidth: 1).allowsHitTesting(false))
                    .contentShape(shape)
                    .onTapGesture(perform: onSelect)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    // MARK: - 畳んだカプセル

    private var collapsedCapsule: some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(accent)
                .frame(width: 3)
                .padding(.vertical, 6)
            Text(title)
                .font(LadylandFont.deskBody.weight(.semibold))
                .foregroundColor(theme.textPrimary)
                .lineLimit(1)
            Text(chainSummary)
                .font(LadylandFont.chip)
                .foregroundColor(theme.textTertiary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            muteSolo
            StripPeakHoldBadge(peakHold: slot.peakHold, clipped: slot.clipped) { slot.resetPeakHold() }
        }
        .padding(.leading, 6)
        .padding(.trailing, 8)
    }

    private var chainSummary: String {
        var parts: [String] = []
        if let inst = slot.instrumentNode { parts.append(inst.name) }
        if !slot.audioFXNodes.isEmpty { parts.append("\(slot.audioFXNodes.count)FX") }
        if !slot.midiFXNodes.isEmpty { parts.insert("\(slot.midiFXNodes.count)MIDI", at: 0) }
        return parts.isEmpty ? language.text("(Empty)", "（空）", "(Leer)") : "▸ " + parts.joined(separator: " · ")
    }

    private var muteSolo: some View {
        HStack(spacing: 2) {
            toggleChip("M", active: slot.mute, tint: theme.semanticWarningText) { appState.toggleMute(slot) }
                .help(language.text("Mute", "ミュート", "Stumm"))
            toggleChip("S", active: slot.solo, tint: theme.brandPrimary) { slot.solo.toggle() }
                .help(language.text("Solo", "ソロ", "Solo"))
        }
    }

    private func toggleChip(_ label: String, active: Bool, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(LadylandFont.chipBold)
                .foregroundColor(active ? theme.surfaceBgBase : theme.textTertiary)
                .frame(width: 14, height: 14)
                .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(active ? tint : theme.surfaceBgSubtle))
        }
        .buttonStyle(.plain)
    }

    // MARK: - 展開コンテナの見出し

    private var expandedHeader: some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(accent)
                .frame(width: 3, height: 12)
            Text("\(title) ▾")
                .font(LadylandFont.deskBody.weight(.semibold))
                .foregroundColor(theme.brandPrimary)
                .lineLimit(1)
            if !isPerformanceLocked {
                addMenu(
                    language.text("+ MIDI FX", "+ MIDI FX", "+ MIDI-FX"),
                    catalog: appState.rack.midiFXCatalog
                ) { appState.insertMIDIFX($0, into: slot) }
                addMenu(
                    slot.instrumentNode == nil
                        ? language.text("+ Instrument", "+ 音源", "+ Instrument")
                        : language.text("Swap Instrument", "音源を差替", "Instrument tauschen"),
                    catalog: appState.rack.catalog
                ) { appState.load($0, into: slot) }
                addMenu(
                    language.text("+ Audio FX", "+ Audio FX", "+ Audio-FX"),
                    catalog: appState.rack.audioFXCatalog
                ) { appState.insertAudioFX($0, into: slot) }
            }
            Spacer(minLength: 0)
            if isPerformanceLocked {
                Text(outputTitle)
                    .font(LadylandFont.chip)
                    .foregroundColor(theme.textTertiary)
            } else {
                outputMenu
                sendMenu
            }
            muteSolo
            StripPeakHoldBadge(peakHold: slot.peakHold, clipped: slot.clipped) { slot.resetPeakHold() }
        }
        .padding(.horizontal, 8)
        .frame(height: ComposeFlowLayoutMath.Metrics.headerHeight)
    }

    private func addMenu(
        _ title: String, catalog: [InstrumentComponent], onPick: @escaping (InstrumentComponent) -> Void
    ) -> some View {
        Menu {
            if catalog.isEmpty {
                Text(language.text("Nothing Installed", "インストールなし", "Nichts installiert"))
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
            Text(title)
                .font(LadylandFont.chip)
                .foregroundColor(theme.textSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgBase))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var outputTitle: String {
        switch slot.outputTarget {
        case .master: return "→ Master"
        case .bus(let index):
            return "→ " + (appState.rack.buses.indices.contains(index) ? appState.rack.buses[index].busName : "Bus \(index + 1)")
        }
    }

    private var outputMenu: some View {
        Menu {
            Button {
                appState.setTrackOutput(slot, to: .master)
            } label: {
                if slot.outputTarget == .master { Label("Master", systemImage: "checkmark") } else { Text("Master") }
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
            Text(outputTitle)
                .font(LadylandFont.chip)
                .foregroundColor(theme.textSecondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(language.text("Output (Master or Bus 1–8)", "出力先（Master または Bus 1〜8）", "Ausgang (Master oder Bus 1–8)"))
    }

    /// Aux Send の追加・解除（送出量はミキサー側で詰める。ここでは 0 ⇄ 既定量の切替）
    private var sendMenu: some View {
        Menu {
            ForEach(appState.rack.buses) { bus in
                let level = slot.sends[bus.index] ?? 0
                Button {
                    appState.setTrackSend(slot, busIndex: bus.index, level: level > 0 ? 0 : Self.defaultSendLevel)
                } label: {
                    if level > 0 {
                        Label("\(bus.busName)  \(Int(level * 100))%", systemImage: "checkmark")
                    } else {
                        Text(bus.busName)
                    }
                }
            }
        } label: {
            Text(language.text("Send", "Send", "Send"))
                .font(LadylandFont.chip)
                .foregroundColor(theme.textSecondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(language.text("Aux Send to a Bus", "Bus への Aux Send", "Aux-Send an einen Bus"))
    }

    /// Send を新しく立てたときの量（-12 dB 付近 — いきなり原音と同量で送らない）
    static let defaultSendLevel: Float = 0.25
}

/// `[▶P]` パターン種ピル — StoryKit 上のこのトラックのパターン有無・再生状態。クリックで Edit ステージへ
struct PatternSeedPillView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var story: PatternStoryController
    let trackIndex: Int
    let size: CGSize

    private var patterns: [StoryKit.Pattern] {
        story.document.patterns.filter { $0.trackIndex == trackIndex }
    }

    var body: some View {
        let count = patterns.count
        let playing = story.isPlaying && count > 0
        Button {
            if let first = patterns.first { story.selectedPatternID = first.id }
            appState.windowPlacement.workspaceTab = .edit
        } label: {
            HStack(spacing: 2) {
                Image(systemName: playing ? "play.fill" : "play")
                    .font(.system(size: 8, weight: .bold))
                Text(count > 0 ? "P\(count)" : "P")
                    .font(LadylandFont.chipBold)
            }
            .foregroundColor(playing ? theme.surfaceBgBase : (count > 0 ? theme.brandPrimary : theme.textTertiary))
            .frame(width: size.width, height: size.height)
            .background(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .fill(playing ? theme.brandPrimary : theme.surfaceBgBase))
            .overlay(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .strokeBorder(count > 0 ? theme.brandPrimary : theme.surfaceBorder, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(count > 0
            ? language.text("\(count) pattern(s) — edit in the Edit stage", "パターン \(count) 件 — Edit ステージで編集", "\(count) Pattern(s) — in der Edit-Bühne bearbeiten")
            : language.text("No patterns yet — create one in the Edit stage", "パターンなし — Edit ステージで作成", "Noch keine Pattern — in der Edit-Bühne anlegen"))
    }
}

/// `+ Track` — 空いている席を選んで演者コンテナとして出す（そこから音源を足す）
struct AddTrackCardView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    let size: CGSize
    let isEnabled: Bool
    let onAdd: () -> Void

    var body: some View {
        Button(action: onAdd) {
            Text(language.text("+ Track", "+ トラック", "+ Spur"))
                .font(LadylandFont.chip)
                .foregroundColor(isEnabled ? theme.textSecondary : theme.textTertiary)
                .frame(width: size.width, height: size.height)
                .background(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                        .strokeBorder(theme.surfaceBorder, style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
                .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusS))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
    }
}
