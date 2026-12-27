//! シン・Main Window `leftEdge` `CURail` 上段 5 動詞の L-Peek（VP 方式: 押したアイコンが自分の L-Peek を開く）。
//! 共通ヘッダ（アイコン・ステージ名・役割説明・畳むボタン）＋ステージ専用の目次・ナビ (`design/18` §左 L-Peek)。
//!
//! 角の規律: 区画（L-Peek 外枠・ヘッダ区切り線）= 直角 0pt、クリックできる個体 = 角丸（`radiusS` / `radiusXs`）。
//! 集計は `LeftStageNavModel` の純粋導出を使い、ここは並べるだけ。

import AppKit
import CreoUI
import StoryKit
import SwiftUI

struct LeftVerbStagePeekView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState

    let stage: WorkspaceTab
    let isPerformanceLocked: Bool
    /// L-Peek を畳む（`setLeftPeekOpen(false)`）
    let onCollapse: () -> Void
    /// 下段ツール（Catalog / Drafts）へ切り替える（`navigateLeftRail(route:)`）
    let onOpenTool: (LeftPeekKind) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Rectangle()
                .fill(theme.surfaceBorder)
                .frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
                    switch stage {
                    case .compose:
                        ComposeStageNavPeek(isPerformanceLocked: isPerformanceLocked, onOpenTool: onOpenTool)
                    case .play:
                        PlayStageNavPeek(onCollapse: onCollapse)
                    case .mix:
                        MixStageNavPeek()
                    case .edit:
                        EditStageNavPeek(story: appState.storyController)
                    case .produce:
                        ProduceStageNavPeek(recorder: appState.masterRecorder)
                    }
                }
                .padding(.horizontal, CreoUITokens.spacingM)
                .padding(.vertical, CreoUITokens.spacingS)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: CreoUITokens.spacingXs) {
                Image(systemName: stage.icon)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(theme.brandPrimary)
                Text(stage.localizedTitle(in: language))
                    .font(LadylandFont.deskHeading)
                    .foregroundColor(theme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(action: onCollapse) {
                    Image(systemName: "sidebar.leading")
                        .font(.system(size: 11))
                        .foregroundColor(theme.textSecondary)
                        .frame(width: 22, height: 22)
                        .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgSubtle))
                        .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
                }
                .buttonStyle(.plain)
                .help(language.text("Collapse L-Peek", "L-Peek を畳む", "L-Peek einklappen"))
            }
            Text(stage.localizedTooltip(in: language))
                .font(LadylandFont.caption)
                .foregroundColor(theme.textTertiary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, CreoUITokens.spacingM)
        .padding(.top, CreoUITokens.spacingM)
        .padding(.bottom, CreoUITokens.spacingS)
    }
}

// MARK: - 共通の個体（角丸の行・ボタン）

private struct NavSectionTitle: View {
    @Environment(\.creoTheme) private var theme
    let title: String

    var body: some View {
        Text(title)
            .font(LadylandFont.chipHeading)
            .foregroundColor(theme.textTertiary)
            .textCase(.uppercase)
            .padding(.top, 2)
    }
}

private struct NavActionButton: View {
    @Environment(\.creoTheme) private var theme
    let title: String
    let systemImage: String
    var prominent = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(LadylandFont.caption.weight(.semibold))
                .foregroundColor(prominent ? theme.brandPrimary : theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                    .fill(prominent ? theme.brandPrimarySubtle : theme.surfaceBgSubtle))
                .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusS))
        }
        .buttonStyle(.plain)
    }
}

/// トラック 1 行（パート色ドット・番号・名前・M チップ・ピーク）。クリックで演奏対象を切り替える
private struct NavTrackRow: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var slot: InstrumentSlot
    var highContrast = false
    /// Compose（Play ロック外）だけ右クリックの整理メニューを出す
    var allowsEditing = false
    /// Compose L-Peek: クリックで下段 FocusGroup にもその席のプラグインを映す（Drum 席 D も選択可能）
    var focusesInCompose = false

    private var isDrum: Bool { slot.index == InstrumentRack.trackCount }
    private var isSelected: Bool {
        if focusesInCompose && appState.drumSeatFocused { return isDrum }
        return !isDrum && appState.rack.selected == slot.index
    }

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(slot.effectivePart.accentColor)
                .frame(width: 6, height: 6)
            Text(LeftStageNavModel.trackLabel(slot.index))
                .font(LadylandFont.captionNumber.bold())
                .foregroundColor(isSelected ? theme.brandPrimary : theme.textSecondary)
                .frame(minWidth: 26, alignment: .leading)
            Text(PerformerContainerCardView.trackTitle(slot))
                .font(highContrast ? LadylandFont.deskHeading : LadylandFont.deskBody)
                .foregroundColor(theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 2)
            Button { appState.toggleMute(slot) } label: {
                Text("M")
                    .font(LadylandFont.chipBold)
                    .foregroundColor(slot.mute ? theme.surfaceBgBase : theme.textTertiary)
                    .frame(width: 14, height: 14)
                    .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .fill(slot.mute ? theme.semanticWarningText : theme.surfaceBgBase))
            }
            .buttonStyle(.plain)
            .help(language.text("Mute", "ミュート", "Stumm"))
            PartPeakMeter(slots: [slot])
        }
        .padding(.horizontal, 6)
        .padding(.vertical, highContrast ? 6 : 3)
        .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
            .fill(isSelected ? theme.brandPrimarySubtle : (highContrast ? theme.surfaceSurface : Color.clear)))
        .overlay(RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
            .strokeBorder(isSelected ? theme.brandPrimary : (highContrast ? theme.surfaceBorder : Color.clear), lineWidth: 1)
            .allowsHitTesting(false))
        .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusS))
        .onTapGesture {
            if focusesInCompose {
                appState.selectTrackInCompose(slot)
            } else if !isDrum {
                // Drum 席 (64) の演奏対象切替は Compose の中だけで扱う
                appState.select(slot.index)
            }
        }
        .opacity(slot.mute ? 0.55 : 1)
        .contextMenu {
            if allowsEditing {
                if slot.allNodes.isEmpty {
                    Button(language.text("Remove Empty Track", "空トラックを外す", "Leere Spur entfernen")) {
                        appState.removeEmptyTrack(slot)
                    }
                } else {
                    Button(language.text("Save to Drafts Shelf", "ドラフト棚へ保存", "Im Entwurfsregal sichern")) {
                        appState.saveToDraftShelf(slot)
                    }
                    Button(language.text("Clear Track (Remove)", "トラックを空にする（外す）", "Spur leeren (entfernen)")) {
                        appState.clearTrack(slot)
                    }
                }
            }
        }
    }
}

// MARK: - Compose（仕込み）: 4 パート目次ツリー

private struct ComposeStageNavPeek: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    let isPerformanceLocked: Bool
    let onOpenTool: (LeftPeekKind) -> Void
    /// 折りたたんだパート（初期 = すべて展開。`+` で足したパートは自動で開く）
    @State private var collapsedParts: Set<BandPart> = []

    var body: some View {
        let slots = appState.composeNavSlots()
        let byIndex = Dictionary(uniqueKeysWithValues: slots.map { ($0.index, $0) })
        let outline = appState.composeNavOutline()

        NavSectionTitle(title: language.text("Parts & Tracks", "パート & トラック", "Parts & Spuren"))
        ForEach(outline) { section in
            let collapsed = collapsedParts.contains(section.part)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Button {
                        if collapsed { collapsedParts.remove(section.part) } else { collapsedParts.insert(section.part) }
                    } label: {
                        Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(theme.textTertiary)
                            .frame(width: 12, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(collapsed
                          ? language.text("Expand part", "パートを展開", "Part ausklappen")
                          : language.text("Collapse part", "パートを折りたたむ", "Part einklappen"))
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(section.part.accentColor)
                        .frame(width: 3, height: 14)
                    Text(section.part.title)
                        .font(LadylandFont.deskHeading)
                        .foregroundColor(theme.textPrimary)
                    Text("\(section.voices)")
                        .font(LadylandFont.chipBold)
                        .foregroundColor(section.voices > 0 ? theme.textSecondary : theme.textTertiary)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 16, minHeight: 14)
                        .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgSubtle))
                    Spacer(minLength: 0)
                    if !isPerformanceLocked {
                        Button {
                            collapsedParts.remove(section.part)
                            appState.addTrack(in: section.part)
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(theme.textSecondary)
                                .frame(width: 18, height: 18)
                                .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgSubtle))
                                .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
                        }
                        .buttonStyle(.plain)
                        .help(language.text("Add a track to this part", "このパートに空き席を追加", "Spur zu diesem Part hinzufügen"))
                    }
                }
                .padding(.horizontal, 4)
                if !collapsed {
                    ForEach(section.trackIndices.compactMap { byIndex[$0] }) { slot in
                        NavTrackRow(slot: slot, allowsEditing: !isPerformanceLocked, focusesInCompose: true)
                    }
                }
                if !collapsed && section.trackIndices.isEmpty {
                    Text(language.text("(No tracks)", "（トラックなし）", "(Keine Spuren)"))
                        .font(LadylandFont.caption)
                        .foregroundColor(theme.textTertiary)
                        .padding(.leading, 13)
                }
            }
        }

        NavSectionTitle(title: language.text("Shelves", "棚", "Regale"))
        NavActionButton(
            title: language.text("Open Plug-in Catalog", "プラグインカタログを開く", "Plug-in-Katalog öffnen"),
            systemImage: LeftPeekKind.catalog.icon
        ) { onOpenTool(.catalog) }
        NavActionButton(
            title: language.text("Open Drafts Shelf", "ドラフト棚を開く", "Entwürfe öffnen"),
            systemImage: LeftPeekKind.drafts.icon
        ) { onOpenTool(.drafts) }
    }
}

// MARK: - Play（本番演奏）: ロック表示 + ライブパッチ切替

private struct PlayStageNavPeek: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    let onCollapse: () -> Void

    var body: some View {
        NavActionButton(
            title: language.text("Collapse L-Peek & maximize stage", "L-Peek を畳んでステージ最大化", "L-Peek einklappen & Bühne maximieren"),
            systemImage: "arrow.left.to.line",
            prominent: true,
            action: onCollapse
        )

        VStack(alignment: .leading, spacing: 4) {
            Label(language.text("Locked", "ロック中", "Gesperrt"), systemImage: "lock.fill")
                .font(LadylandFont.caption.bold())
                .foregroundColor(theme.semanticSuccessText)
            Text(language.text(
                "Play locks plug-in add/remove, rewiring and text input to prevent accidents.",
                "Play 中は誤操作防止のためプラグイン追加・削除・再配線・テキスト入力をロックしています",
                "Play sperrt Plug-in-Hinzufügen/-Entfernen, Routing und Texteingabe."
            ))
            .font(LadylandFont.caption)
            .foregroundColor(theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Rectangle().fill(theme.semanticSuccessSubtle))  // 押せない区画 = 直角

        NavSectionTitle(title: language.text("Live Patches", "ライブパッチ", "Live-Patches"))
        let patches = appState.rack.slots.filter { $0.instrumentNode != nil }
        if patches.isEmpty {
            Text(language.text("No instrument tracks yet.", "音源を積んだトラックがまだありません", "Noch keine Instrument-Spuren."))
                .font(LadylandFont.caption)
                .foregroundColor(theme.textTertiary)
        }
        ForEach(patches) { slot in
            NavTrackRow(slot: slot, highContrast: true)
        }
    }
}

// MARK: - Mix（ミキサー）: バンク・Bus・Master ジャンプ

private struct MixStageNavPeek: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState

    var body: some View {
        let rack = appState.rack
        let banks = LeftStageNavModel.mixBanks(
            activeTrackIndices: rack.slots.filter(AppState.isActiveTrack).map(\.index))
        let selectedTrack: Int? = {
            if appState.isMasterStripFocused { return nil }
            if case .track(let idx) = rack.activeStrip { return idx }
            return nil
        }()

        NavSectionTitle(title: language.text("Track Banks", "Track バンク", "Spur-Bänke"))
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4)], spacing: 4) {
            ForEach(banks) { bank in
                let current = selectedTrack.map(bank.contains) ?? false
                Button { appState.select(bank.jumpTarget) } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Bank \(bank.index + 1)")
                            .font(LadylandFont.caption.bold())
                            .foregroundColor(current ? theme.brandPrimary : theme.textPrimary)
                        Text("T\(bank.firstTrack + 1)–T\(bank.lastTrack + 1) · \(bank.activeTracks.count)")
                            .font(LadylandFont.chip)
                            .foregroundColor(bank.activeTracks.isEmpty ? theme.textTertiary : theme.textSecondary)
                            .monospacedDigit()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                        .fill(current ? theme.brandPrimarySubtle : theme.surfaceBgSubtle))
                    .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusS))
                }
                .buttonStyle(.plain)
                .help(bank.label)
            }
        }

        NavSectionTitle(title: language.text("Buses", "Bus", "Busse"))
        ForEach(rack.buses) { bus in
            MixBusRow(bus: bus)
        }

        NavSectionTitle(title: "Master")
        Button { appState.selectMasterStrip() } label: {
            HStack(spacing: 6) {
                Image(systemName: "speaker.wave.3.fill")
                    .font(.system(size: 10))
                Text("Master")
                    .font(LadylandFont.deskHeading)
                Spacer(minLength: 0)
                Text("\(rack.masterStrip.audioFXNodes.count) FX")
                    .font(LadylandFont.chip)
                    .foregroundColor(theme.textTertiary)
            }
            .foregroundColor(appState.isMasterStripFocused ? theme.brandPrimary : theme.textPrimary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .fill(appState.isMasterStripFocused ? theme.brandPrimarySubtle : theme.surfaceBgSubtle))
            .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusS))
        }
        .buttonStyle(.plain)

        NavActionButton(
            title: language.text("Reset all Peak / Clip", "全ストリップ Peak / Clip リセット", "Alle Peak/Clip zurücksetzen"),
            systemImage: "arrow.counterclockwise"
        ) { appState.resetAllPeakHolds() }
    }
}

private struct MixBusRow: View {
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var bus: BusStrip

    private var isSelected: Bool {
        guard !appState.isMasterStripFocused, case .bus(let idx) = appState.rack.activeStrip else { return false }
        return idx == bus.index
    }

    private var outputText: String {
        switch bus.outputTarget {
        case .master: return "→ Master"
        case .bus(let idx): return "→ B\(idx + 1)"
        }
    }

    var body: some View {
        Button { appState.selectBus(bus.index) } label: {
            HStack(spacing: 6) {
                Text("B\(bus.index + 1)")
                    .font(LadylandFont.captionNumber.bold())
                    .foregroundColor(isSelected ? theme.brandPrimary : theme.textSecondary)
                    .frame(minWidth: 22, alignment: .leading)
                Text(bus.busName)
                    .font(LadylandFont.deskBody)
                    .foregroundColor(theme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                Text("\(bus.audioFXNodes.count) FX")
                    .font(LadylandFont.chip)
                    .foregroundColor(theme.textTertiary)
                Text(outputText)
                    .font(LadylandFont.chip)
                    .foregroundColor(theme.textTertiary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                .fill(isSelected ? theme.brandPrimarySubtle : Color.clear))
            .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusS))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Edit（ストーリー）: パターン目次・Timeline 概要

private struct EditStageNavPeek: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @ObservedObject var story: PatternStoryController

    var body: some View {
        let rows = LeftStageNavModel.storyOutline(story.document.patterns)

        NavSectionTitle(title: language.text("Patterns (story.kdl)", "パターン（story.kdl）", "Patterns (story.kdl)"))
        if rows.isEmpty {
            Text(language.text("No patterns yet.", "パターンはまだありません", "Noch keine Patterns."))
                .font(LadylandFont.caption)
                .foregroundColor(theme.textTertiary)
        }
        ForEach(rows) { row in
            let selected = story.selectedPatternID == row.id
            Button { story.selectedPatternID = row.id } label: {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(row.trackLabel)
                            .font(LadylandFont.captionNumber.bold())
                            .foregroundColor(selected ? theme.brandPrimary : theme.textSecondary)
                            .frame(minWidth: 26, alignment: .leading)
                        Text(row.title)
                            .font(LadylandFont.deskBody)
                            .foregroundColor(theme.textPrimary)
                            .lineLimit(1)
                    }
                    Text(row.lengthText)
                        .font(LadylandFont.chip)
                        .foregroundColor(theme.textTertiary)
                        .padding(.leading, 32)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                    .fill(selected ? theme.brandPrimarySubtle : Color.clear))
                .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusS))
            }
            .buttonStyle(.plain)
        }

        NavSectionTitle(title: language.text("Timeline", "タイムライン", "Timeline"))
        VStack(alignment: .leading, spacing: 3) {
            overviewLine(language.text("Steps", "ステップ", "Schritte"), "\(story.document.steps.count)")
            overviewLine(language.text("Overrides", "オーバーライド", "Overrides"), "\(story.document.overrides.count)")
            overviewLine(
                language.text("Length", "全長", "Länge"),
                String(format: "%.0f beats", story.timeline.totalBeats))
        }
        .padding(.horizontal, 6)

        Toggle(isOn: $story.loop) {
            Label(language.text("Loop", "ループ", "Schleife"), systemImage: "repeat")
                .font(LadylandFont.caption)
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
        .padding(.horizontal, 6)
    }

    private func overviewLine(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .font(LadylandFont.caption)
                .foregroundColor(theme.textTertiary)
            Spacer()
            Text(value)
                .font(LadylandFont.captionNumber)
                .foregroundColor(theme.textSecondary)
        }
    }
}

// MARK: - Produce（仕上げ）: WAV バウンス・レベル健全性・スナップショット

private struct ProduceStageNavPeek: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var recorder: MasterAudioRecorder

    var body: some View {
        NavSectionTitle(title: language.text("Master WAV Bounce", "Master WAV バウンス", "Master-WAV-Bounce"))
        Picker(selection: $appState.masterBounceBitDepth) {
            ForEach(MasterBounceBitDepth.allCases, id: \.self) { depth in
                Text(depth.localizedTitle(in: language)).tag(depth)
            }
        } label: {
            EmptyView()
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .controlSize(.small)
        .disabled(recorder.isRecording)

        if recorder.isRecording {
            NavActionButton(
                title: String(format: language.text("Stop & save (%.1fs)", "停止して保存（%.1fs）", "Stoppen & speichern (%.1fs)"),
                              recorder.elapsedSeconds),
                systemImage: "stop.fill",
                prominent: true
            ) { appState.stopMasterBounce(revealInFinder: false) }
        } else {
            NavActionButton(
                title: language.text("Start WAV Bounce", "WAV 録音を開始", "WAV-Bounce starten"),
                systemImage: "record.circle",
                prominent: true
            ) { _ = appState.startMasterBounce(bitDepth: appState.masterBounceBitDepth) }
            if let saved = recorder.lastSavedURL {
                NavActionButton(
                    title: language.text("Reveal last bounce", "直近の WAV を Finder で開く", "Letzten Bounce zeigen"),
                    systemImage: "folder"
                ) { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
            }
        }

        NavSectionTitle(title: language.text("Level Health", "レベル健全性", "Pegel-Check"))
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let summary = StageNavActions.clipSummary(appState.rack)
            if summary.isClean {
                Label(language.text("No clips", "Clip なし", "Keine Clips"), systemImage: "checkmark.circle.fill")
                    .font(LadylandFont.caption.bold())
                    .foregroundColor(theme.semanticSuccessText)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Label(
                        language.text("\(summary.count) strip(s) clipped", "Clip \(summary.count) 件", "\(summary.count) Kanal/Kanäle clippen"),
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(LadylandFont.caption.bold())
                    .foregroundColor(theme.semanticWarningText)
                    Text(summary.labels.joined(separator: " · "))
                        .font(LadylandFont.captionNumber)
                        .foregroundColor(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    NavActionButton(
                        title: language.text("Reset all Peak / Clip", "全ストリップ Peak / Clip リセット", "Alle Peak/Clip zurücksetzen"),
                        systemImage: "arrow.counterclockwise"
                    ) { appState.resetAllPeakHolds() }
                }
            }
        }

        NavSectionTitle(title: language.text("Snapshots", "スナップショット", "Snapshots"))
        NavActionButton(
            title: language.text("Export / import .lldata…", ".lldata の書き出し・読み込み…", ".lldata exportieren / importieren …"),
            systemImage: SettingsTab.snapshots.icon
        ) { appState.openSettings(tab: .snapshots) }
    }
}

// MARK: - ストリップ横断の Clip 集計（Produce）

@MainActor
enum StageNavActions {
    static func clipSummary(_ rack: InstrumentRack) -> ClipHealthSummary {
        ClipHealthSummary(
            clippedTracks: (rack.slots + [rack.drumSlot]).filter(\.clipped).map(\.index),
            clippedBuses: rack.buses.filter(\.clipped).map(\.index),
            masterClipped: rack.masterStrip.clipped)
    }
}
