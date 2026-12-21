//! Compose の**演者パートコンテナ**（Guitar / Bass / Drums / Kbd、design/20 §2）。
//!
//! 左列は常にこの 4 つ。所属トラックが何本あっても 1 パート = 1 ノード
//! （mako 裁定 2026-12-20「Guitar/Bass/Drums/Kbd の括りでノードになってて欲しい」）。
//!
//! - 非選択 = 1 行のコンパクト角丸カプセル（パートアクセント・パート名・voices 数・代表音源名・パート一括 Mute・ピーク）
//! - 選択 = 見出し 2 行の角丸コンテナ
//!   - 行 1: パート名 ▾・voices・所属トラック切替ピル帯（クリックで鍵盤の演奏対象と下段チェーンを切替）・`+ Track`
//!   - 行 2: 選択中トラックの操作バー（パート移動・プラグイン追加・出力先・Send・M/S・ピーク）
//!   - モジュール行（`[▶P]` → MIDI FX → Instrument → Audio FX）はレイアウトが置く別カード。
//!     空パートはここに「+ このパートにトラックを追加」を出す
//! - Play ロック（`isPerformanceLocked`）中は構成を変える操作を出さない

import CreoUI
import StoryKit
import SwiftUI

extension BandPart {
    var accentColor: Color {
        let rgb = accentRGB
        return Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
    }
}

struct PerformerContainerCardView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    let part: BandPart
    /// 所属トラック（稼働トラック + 選択中の席）
    let members: [InstrumentSlot]
    /// 稼働トラック数
    let voices: Int
    /// 展開時に操作バー・モジュール行が見せるトラック
    let focusSlot: InstrumentSlot?
    let size: CGSize
    let isExpanded: Bool
    let isPerformanceLocked: Bool
    let onSelectPart: () -> Void
    let onSelectTrack: (InstrumentSlot) -> Void
    let onAddTrack: () -> Void

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: isExpanded ? CreoUITokens.radiusM : CreoUITokens.radiusS)
    }

    var body: some View {
        Group {
            if isExpanded {
                expandedBody
                    .frame(width: size.width, height: size.height, alignment: .topLeading)
                    .background(shape.fill(theme.surfaceBgSubtle))
                    .overlay(shape.strokeBorder(part.accentColor, lineWidth: 1.5).allowsHitTesting(false))
            } else {
                collapsedCapsule
                    .frame(width: size.width, height: size.height, alignment: .leading)
                    .background(shape.fill(theme.surfaceSurface))
                    .overlay(shape.strokeBorder(theme.surfaceBorder, lineWidth: 1).allowsHitTesting(false))
                    .contentShape(shape)
                    .onTapGesture(perform: onSelectPart)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(part.title)
    }

    private var accentBar: some View {
        RoundedRectangle(cornerRadius: 1.5)
            .fill(part.accentColor)
            .frame(width: 3, height: 14)
    }

    private var voicesBadge: some View {
        Text("\(voices)")
            .font(LadylandFont.chipBold)
            .foregroundColor(voices > 0 ? theme.textSecondary : theme.textTertiary)
            .padding(.horizontal, 4)
            .frame(minWidth: 16, minHeight: 14)
            .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgBase))
            .help(language.text("\(voices) track(s) in this part", "このパートのトラック \(voices) 本", "\(voices) Spur(en) in diesem Part"))
    }

    // MARK: - 畳んだカプセル

    private var collapsedCapsule: some View {
        HStack(spacing: 6) {
            accentBar
            Text(part.title)
                .font(LadylandFont.deskBody.weight(.semibold))
                .foregroundColor(theme.textPrimary)
                .lineLimit(1)
            voicesBadge
            Text(activeName ?? language.text("(Empty)", "（空）", "(Leer)"))
                .font(LadylandFont.chip)
                .foregroundColor(theme.textTertiary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if !members.isEmpty {
                partMuteChip
                PartPeakMeter(slots: members)
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, 8)
    }

    /// 代表音源名: 選択中トラックが所属していればその名前、無ければ先頭
    private var activeName: String? {
        let slot = members.first { $0.index == appState.rack.selected } ?? members.first
        return slot.map(Self.trackTitle)
    }

    static func trackTitle(_ slot: InstrumentSlot) -> String {
        slot.trackName ?? (slot.index == InstrumentRack.trackCount ? "Drum" : "T\(slot.index + 1)")
    }

    static func trackNumber(_ slot: InstrumentSlot) -> String {
        slot.index == InstrumentRack.trackCount ? "D" : "T\(slot.index + 1)"
    }

    /// パート一括 Mute（全員ミュート中なら全員解除、そうでなければ全員ミュート）
    private var partMuteChip: some View {
        let voicing = members.filter(AppState.isActiveTrack)
        let allMuted = !voicing.isEmpty && voicing.allSatisfy(\.mute)
        return Button {
            for slot in voicing where slot.mute == allMuted { appState.toggleMute(slot) }
        } label: {
            Text("M")
                .font(LadylandFont.chipBold)
                .foregroundColor(allMuted ? theme.surfaceBgBase : theme.textTertiary)
                .frame(width: 14, height: 14)
                .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .fill(allMuted ? theme.semanticWarningText : theme.surfaceBgSubtle))
        }
        .buttonStyle(.plain)
        .help(language.text("Mute the whole part", "パートを一括ミュート", "Ganzen Part stummschalten"))
    }

    // MARK: - 展開コンテナ

    private var expandedBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            partHeader
            if let focusSlot {
                TrackOperationsBar(slot: focusSlot, isPerformanceLocked: isPerformanceLocked)
            } else {
                Spacer(minLength: 0)
                HStack {
                    Spacer(minLength: 0)
                    Button(action: onAddTrack) {
                        Text(language.text("+ Add a track to this part", "+ このパートにトラックを追加", "+ Spur zu diesem Part hinzufügen"))
                            .font(LadylandFont.chip)
                            .foregroundColor(isPerformanceLocked ? theme.textTertiary : theme.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                                    .strokeBorder(theme.surfaceBorder, style: StrokeStyle(lineWidth: 1, dash: [3, 2])))
                    }
                    .buttonStyle(.plain)
                    .disabled(isPerformanceLocked)
                    Spacer(minLength: 0)
                }
                Spacer(minLength: 0)
            }
        }
    }

    /// 行 1: パート名 ▾・voices・トラック切替ピル帯・`+ Track`
    private var partHeader: some View {
        HStack(spacing: 6) {
            accentBar
            Text("\(part.title) ▾")
                .font(LadylandFont.deskBody.weight(.semibold))
                .foregroundColor(part.accentColor)
                .lineLimit(1)
                .fixedSize()
            voicesBadge
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(members) { slot in
                        TrackSwitchPill(
                            slot: slot, number: Self.trackNumber(slot),
                            isFocused: slot.index == focusSlot?.index, accent: part.accentColor
                        ) { onSelectTrack(slot) }
                    }
                }
            }
            if !isPerformanceLocked {
                Button(action: onAddTrack) {
                    Text(language.text("+ Track", "+ トラック", "+ Spur"))
                        .font(LadylandFont.chip)
                        .foregroundColor(theme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgBase))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help(language.text("Add an empty track to this part", "このパートに空き席を追加", "Leere Spur zu diesem Part hinzufügen"))
            }
        }
        .padding(.horizontal, 8)
        .frame(height: ComposeFlowLayoutMath.Metrics.headerHeight)
    }
}

/// パート内のトラック切替ピル `[● T24 Dublin]`（角丸チップ）
struct TrackSwitchPill: View {
    @Environment(\.creoTheme) private var theme
    @ObservedObject var slot: InstrumentSlot
    let number: String
    let isFocused: Bool
    let accent: Color
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 3) {
                if isFocused {
                    Circle().fill(accent).frame(width: 5, height: 5)
                }
                Text(number)
                    .font(LadylandFont.chipBold)
                    .foregroundColor(isFocused ? theme.textPrimary : theme.textTertiary)
                Text(slot.trackName ?? "")
                    .font(LadylandFont.chip)
                    .foregroundColor(isFocused ? theme.textPrimary : theme.textSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 6)
            .frame(height: 18)
            .background(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .fill(isFocused ? theme.surfaceSurface : theme.surfaceBgBase))
            .overlay(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .strokeBorder(isFocused ? accent : Color.clear, lineWidth: 1)
                    .allowsHitTesting(false))
        }
        .buttonStyle(.plain)
        .opacity(slot.mute ? 0.55 : 1)
    }
}

/// パート全体のピーク（所属トラックの peakHold の最大）。複数の ObservableObject を跨ぐので 10 Hz で読む
struct PartPeakMeter: View {
    let slots: [InstrumentSlot]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            StripPeakHoldBadge(
                peakHold: slots.map(\.peakHold).max() ?? 0,
                clipped: slots.contains(where: \.clipped)
            ) {
                for slot in slots { slot.resetPeakHold() }
            }
        }
    }
}

/// 行 2: 選択中トラックの操作バー（トラック名・パート移動・+ MIDI FX / 音源 / Audio FX・出力先・Send・M/S・ピーク）
struct TrackOperationsBar: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var slot: InstrumentSlot
    let isPerformanceLocked: Bool

    var body: some View {
        HStack(spacing: 6) {
            Text(PerformerContainerCardView.trackTitle(slot))
                .font(LadylandFont.chipBold)
                .foregroundColor(theme.textPrimary)
                .lineLimit(1)
            if !isPerformanceLocked {
                partMenu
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

    /// パート移動（明示指定。「自動」で名前からの推論へ戻す）
    private var partMenu: some View {
        Menu {
            ForEach(BandPart.allCases) { part in
                Button {
                    appState.setTrackPart(slot, to: part)
                } label: {
                    if slot.explicitPart == part { Label(part.title, systemImage: "checkmark") } else { Text(part.title) }
                }
            }
            Divider()
            Button {
                appState.setTrackPart(slot, to: nil)
            } label: {
                let inferred = BandPart.infer(
                    customName: slot.customName, instrumentName: slot.instrumentNode?.name,
                    isDrumSlot: slot.index == InstrumentRack.trackCount).title
                let title = language.text("Auto (\(inferred))", "自動（\(inferred)）", "Auto (\(inferred))")
                if slot.explicitPart == nil { Label(title, systemImage: "checkmark") } else { Text(title) }
            }
        } label: {
            Text(language.text("Part ▸", "パート ▸", "Part ▸"))
                .font(LadylandFont.chip)
                .foregroundColor(theme.textSecondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(language.text("Move this track to another part", "このトラックを別のパートへ移す", "Spur in einen anderen Part verschieben"))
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
    var part: BandPart? = nil
    let size: CGSize

    /// `Drums` は Edit へ飛ばさず、Compose の下段に `◎ Drum Pad Orbits` を出す（design/21 §6）
    private var opensDrumOrbits: Bool { part == .drums }

    /// Orbits は常に Drum 席（64）— FGDP-50 / LPD8 の打鍵が届く席と一致させる
    /// （パートのフォーカスが名前推論の通常トラックでも、Overdub / ERASE が見えている面に入る）
    private var orbitsTrack: Int { StoryDocument.drumTrackIndex }

    private func openInEdit() {
        if let first = patterns.first { story.selectedPatternID = first.id }
        appState.windowPlacement.workspaceTab = .edit
    }

    private var patterns: [StoryKit.Pattern] {
        // Drums は Drum 席（Orbits の投影先）の件数を見せる
        let track = opensDrumOrbits ? orbitsTrack : trackIndex
        return story.document.patterns.filter { $0.trackIndex == track }
    }

    var body: some View {
        let count = patterns.count
        let playing = story.isPlaying && count > 0
        Button {
            if opensDrumOrbits {
                appState.openDrumPadOrbits(track: orbitsTrack)
            } else {
                openInEdit()
            }
        } label: {
            HStack(spacing: 2) {
                Image(systemName: opensDrumOrbits ? "circle.circle" : (playing ? "play.fill" : "play"))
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
        // ダブルクリックでピン留め（シングルクリックはプレビュー枠）
        .simultaneousGesture(TapGesture(count: 2).onEnded {
            if opensDrumOrbits { appState.openDrumPadOrbits(track: orbitsTrack, pin: true) }
        })
        .contextMenu {
            if opensDrumOrbits {
                Button(language.text("Open Drum Pad Orbits", "Drum Pad Orbits を開く", "Drum Pad Orbits öffnen")) {
                    appState.openDrumPadOrbits(track: orbitsTrack)
                }
                Button(language.text("Pin Drum Pad Orbits", "Drum Pad Orbits をピン留め", "Drum Pad Orbits anheften")) {
                    appState.openDrumPadOrbits(track: orbitsTrack, pin: true)
                }
            }
            Button(language.text("Open in Edit Stage", "Edit ステージで開く", "In der Edit-Bühne öffnen")) { openInEdit() }
        }
        .help(opensDrumOrbits
            ? language.text("Drum Pad Orbits — open below (double-click to pin)",
                            "Drum Pad Orbits — 下段に表示（ダブルクリックでピン留め）",
                            "Drum Pad Orbits — unten öffnen (Doppelklick zum Anheften)")
            : count > 0
            ? language.text("\(count) pattern(s) — edit in the Edit stage", "パターン \(count) 件 — Edit ステージで編集", "\(count) Pattern(s) — in der Edit-Bühne bearbeiten")
            : language.text("No patterns yet — create one in the Edit stage", "パターンなし — Edit ステージで作成", "Noch keine Pattern — in der Edit-Bühne anlegen"))
    }
}
