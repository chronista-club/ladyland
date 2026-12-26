//! シン・Main Window `leftEdge` `CURail` Peek — AU プラグインカタログブラウザ（種別フィルタ・検索・ワンクリック挿入）と
//! 選択トラックの Draft 棚（直列スタック構成バッジ・試奏・`⌘⏎` 昇格・Track Default 保存/復元） (`design/18`)。

import CreoUI
import SwiftUI

struct LeftCatalogPeekView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState
    @ObservedObject var rack: InstrumentRack

    let isPerformanceLocked: Bool

    @State private var selectedFilter: CatalogKindFilter = .all
    @State private var searchQuery: String = ""

    private var activeTarget: CatalogInsertionTarget {
        if appState.isMasterStripFocused {
            return .master
        }
        switch rack.activeStrip {
        case .track(let idx):
            return .track(idx)
        case .bus(let idx):
            return .bus(idx)
        }
    }

    private var sections: [CatalogVendorSection] {
        PluginCatalogBrowserModel.filterAndGroup(
            instruments: rack.catalog,
            midiFX: rack.midiFXCatalog,
            audioFX: rack.audioFXCatalog,
            filter: selectedFilter,
            query: searchQuery
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
            HStack(spacing: CreoUITokens.spacingXs) {
                Text(LeftPeekKind.catalog.localizedTitle(in: language))
                    .font(LadylandFont.deskHeading)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !isPerformanceLocked {
                    Button {
                        rack.refreshCatalog()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(theme.textSecondary)
                            .frame(width: 20, height: 20)
                            .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgSubtle))
                            .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
                    }
                    .buttonStyle(.plain)
                    .help(language.text(
                        "Rescan installed Audio Units",
                        "インストール済みプラグインを再スキャン",
                        "Installierte Audio Units neu scannen"
                    ))
                }
                Text("→ \(activeTarget.shortLabel)")
                    .font(LadylandFont.captionNumber)
                    .foregroundColor(theme.brandPrimary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(theme.brandPrimarySubtle))
                    .help(language.text(
                        "Current focused insertion target strip",
                        "現在のワンクリック挿入対象ストリップ",
                        "Aktueller Ziel-Kanalzug zum Einfügen"
                    ))
            }

            if isPerformanceLocked {
                VStack(alignment: .leading, spacing: CreoUITokens.spacingXs) {
                    Label(
                        language.text("Locked in Play", "Play 中はロック中", "In Play gesperrt"),
                        systemImage: "lock.fill"
                    )
                    .font(LadylandFont.caption.bold())
                    .foregroundColor(theme.semanticSuccessText)

                    Text(language.text(
                        "Switch to Compose or Produce to search and insert plug-ins.",
                        "誤操作防止のためロードと検索入力をロックしています（Compose / Produce で追加）",
                        "Zum Suchen und Laden auf Compose oder Produce wechseln."
                    ))
                    .font(LadylandFont.caption)
                    .foregroundColor(theme.textTertiary)
                }
                .padding(.top, CreoUITokens.spacingXs)
                Spacer()
            } else {
                // ── 検索ボックス ──
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundColor(theme.textTertiary)
                    TextField(
                        language.text("Search plug-in or vendor…", "プラグイン名・メーカーを検索…", "Plug-in oder Hersteller suchen …"),
                        text: $searchQuery
                    )
                    .textFieldStyle(.plain)
                    .font(LadylandFont.body)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundColor(theme.textTertiary)
                                .frame(width: 18, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(language.text("Clear search", "検索をクリア", "Suche löschen"))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .fill(theme.surfaceBgSubtle)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .stroke(theme.surfaceBorderSubtle, lineWidth: 1)
                )

                // ── 種別フィルタピル (All / Inst / MIDI / FX) ──
                HStack(spacing: 4) {
                    ForEach(CatalogKindFilter.allCases, id: \.self) { filter in
                        let selected = selectedFilter == filter
                        Button {
                            selectedFilter = filter
                        } label: {
                            Text(filter.localizedTitle(in: language))
                                .font(selected ? LadylandFont.chipBold : LadylandFont.chip)
                                .foregroundColor(selected ? theme.brandPrimary : theme.textSecondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 3)
                                .background(
                                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                                        .fill(selected ? theme.brandPrimarySubtle : theme.surfaceBgSubtle)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
                        }
                        .buttonStyle(.plain)
                    }
                }

                // ── メーカー別一覧 ──
                if sections.isEmpty {
                    Text(language.text(
                        "No matching Audio Units found.",
                        "一致するプラグインが見つかりません",
                        "Keine passenden Audio Units gefunden."
                    ))
                    .font(LadylandFont.caption)
                    .foregroundColor(theme.textTertiary)
                    .padding(.top, CreoUITokens.spacingS)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
                            ForEach(sections) { section in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(section.manufacturer)
                                        .font(LadylandFont.caption.bold())
                                        .foregroundColor(theme.textTertiary)
                                        .padding(.horizontal, 4)

                                    ForEach(section.items) { comp in
                                        catalogRow(for: comp)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .padding(CreoUITokens.spacingM)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func catalogRow(for comp: InstrumentComponent) -> some View {
        let dest = PluginCatalogBrowserModel.resolvedDestination(
            for: comp.kind,
            activeTarget: activeTarget,
            fallbackTrackIndex: appState.rack.selected
        )
        return Button {
            insertComponent(comp, into: dest)
        } label: {
            HStack(spacing: 6) {
                kindBadge(comp.kind)
                Text(comp.name)
                    .font(LadylandFont.body)
                    .foregroundColor(theme.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if dest != activeTarget {
                    Text("→ \(dest.shortLabel)")
                        .font(LadylandFont.captionNumber)
                        .foregroundColor(theme.textTertiary)
                }
                Image(systemName: "plus.circle")
                    .font(.system(size: 11))
                    .foregroundColor(theme.textTertiary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .fill(theme.surfaceSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .stroke(theme.surfaceBorderSubtle, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
        }
        .buttonStyle(.plain)
        .help(language.text(
            "Insert \(comp.name) into \(dest.shortLabel)",
            "\(comp.name) を \(dest.shortLabel) へ挿入",
            "\(comp.name) in \(dest.shortLabel) einfügen"
        ))
    }

    private func kindBadge(_ kind: PluginKind) -> some View {
        let (label, fg, bg): (String, Color, Color) = switch kind {
        case .instrument: ("INST", theme.brandPrimary, theme.brandPrimarySubtle)
        case .midiFX: ("MIDI", theme.semanticWarningText, theme.semanticWarningSubtle)
        case .audioFX: ("FX", theme.brandSecondary, theme.brandSecondarySubtle)
        }
        return Text(label)
            .font(LadylandFont.captionNumber.bold())
            .foregroundColor(fg)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 3).fill(bg))
    }

    private func insertComponent(_ comp: InstrumentComponent, into destination: CatalogInsertionTarget) {
        switch comp.kind {
        case .instrument:
            if case .track(let idx) = destination, appState.rack.slots.indices.contains(idx) {
                appState.load(comp, into: appState.rack.slots[idx])
            }
        case .midiFX:
            if case .track(let idx) = destination, appState.rack.slots.indices.contains(idx) {
                appState.insertMIDIFX(comp, into: appState.rack.slots[idx])
            }
        case .audioFX:
            switch destination {
            case .track(let idx):
                if appState.rack.slots.indices.contains(idx) {
                    appState.insertAudioFX(comp, into: appState.rack.slots[idx])
                }
            case .bus(let idx):
                if appState.rack.buses.indices.contains(idx) {
                    appState.insertBusAudioFX(comp, into: appState.rack.buses[idx])
                }
            case .master:
                appState.insertMasterAudioFX(comp)
            }
        }
    }
}

/// 左 Peek: 選択中 Track の Draft 棚（直列スタック構成バッジ・試奏・空き席昇格・既定音色保存/復元）。
struct LeftDraftsPeekView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState

    @ObservedObject var slot: InstrumentSlot
    let isPerformanceLocked: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: CreoUITokens.spacingS) {
            HStack(spacing: CreoUITokens.spacingXs) {
                Text("T\(slot.index + 1) · \(LeftPeekKind.drafts.localizedTitle(in: language))")
                    .font(LadylandFont.deskHeading)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !slot.drafts.isEmpty && !isPerformanceLocked {
                    Button {
                        appState.promoteDraft()
                    } label: {
                        HStack(spacing: 4) {
                            Text(language.text("Promote", "昇格", "Hochstufen"))
                            ShortcutHint("⌘⏎")
                        }
                    }
                    .controlSize(.small)
                    .help(language.text(
                        "Move current Track sound to the next empty Track and recall the latest draft (⌘⏎)",
                        "現在の音色を空きトラックへ昇格し、最新のドラフトを呼び戻す（⌘⏎）",
                        "Aktuellen Sound auf einen freien Track verschieben (⌘⏎)"
                    ))
                }
            }

            // ── Track Default 保存 / 復元バー ──
            if !isPerformanceLocked {
                HStack(spacing: 6) {
                    Button {
                        appState.rememberDefault(on: slot)
                    } label: {
                        Label(
                            language.text("Set Default", "既定を記憶", "Als Standard"),
                            systemImage: "bookmark"
                        )
                        .font(LadylandFont.caption)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgSubtle))
                        .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
                    }
                    .buttonStyle(.plain)
                    .disabled(slot.allNodes.isEmpty)
                    .help(language.text(
                        "Remember current serial stack & macro knobs as this Track's default",
                        "いまの直列スタック・音色・ノブ割当をこの席の既定として記憶",
                        "Aktuelle Kette & Makro-Regler als Standard für diesen Track merken"
                    ))

                    Button {
                        appState.loadDefault(on: slot)
                    } label: {
                        Label(
                            language.text("Load Default", "既定へ戻す", "Standard laden"),
                            systemImage: "arrow.uturn.backward"
                        )
                        .font(LadylandFont.caption)
                        .foregroundColor(slot.defaultSnapshot != nil ? theme.brandPrimary : theme.textTertiary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs).fill(theme.surfaceBgSubtle))
                        .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
                    }
                    .buttonStyle(.plain)
                    .disabled(slot.defaultSnapshot == nil)
                    .help(language.text(
                        "Restore this Track's remembered default stack",
                        "記憶したこの席の既定スタック・音色へ戻す",
                        "Gespeicherten Standard dieses Tracks wiederherstellen"
                    ))
                }
            }

            Divider()

            if slot.drafts.isEmpty {
                Text(language.text(
                    "No drafts on this Track yet. Replacing an instrument automatically archives the previous stack here.",
                    "このトラックのドラフトはまだありません（音源を差し替えると直前のスタックが自動でここに残ります）",
                    "Noch keine Entwürfe auf diesem Track. Beim Wechsel wird der vorherige Zustand hier abgelegt."
                ))
                .font(LadylandFont.caption)
                .foregroundColor(theme.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(slot.drafts.reversed()) { draft in
                            draftCard(draft)
                        }
                    }
                }
            }
        }
        .padding(CreoUITokens.spacingM)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func draftCard(_ draft: Draft) -> some View {
        let summary = DraftShelfSummary(draft: draft)
        return Button {
            appState.activateDraft(draft, on: slot)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(draft.name)
                        .font(LadylandFont.body.weight(.medium))
                        .foregroundColor(theme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(draft.savedAt, style: .time)
                        .font(LadylandFont.captionNumber)
                        .foregroundColor(theme.textTertiary)
                }

                HStack(spacing: 5) {
                    Text(summary.chainBadgeText)
                        .font(LadylandFont.captionNumber)
                        .foregroundColor(theme.brandPrimary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(theme.brandPrimarySubtle))

                    if summary.mappedKnobCount > 0 {
                        Text(language.text(
                            "\(summary.mappedKnobCount) knobs",
                            "ノブ \(summary.mappedKnobCount)",
                            "\(summary.mappedKnobCount) Regler"
                        ))
                        .font(LadylandFont.captionNumber)
                        .foregroundColor(theme.textSecondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(theme.surfaceBgSubtle))
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .fill(theme.surfaceSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                    .stroke(theme.surfaceBorderSubtle, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
        }
        .buttonStyle(.plain)
        .disabled(isPerformanceLocked)
    }
}
