//! Meta Module — `SettingsMetaView` (`design/18`)。
//!
//! `MetaLayer` の第 1 号サーフェスとして `center` 手前に浮かぶ `CreoUI` 2カラム設定コンソール。
//! 左列の 7 カテゴリレールと右列の設定本体で構成され、終わればいつでも直前の Stage へ復帰できる。

import CreoUI
import SwiftUI

struct SettingsMetaView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState

    @Binding var selectedTab: SettingsTab
    var isPerformanceLocked: Bool = false
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(theme.surfaceBorder)
                .frame(height: 1)

            HStack(spacing: 0) {
                categorySidebar

                Rectangle()
                    .fill(theme.surfaceBorderSubtle)
                    .frame(width: 1)

                activeTabPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(theme.surfaceBgBase)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: CreoUITokens.spacingS) {
            Image(systemName: "gearshape.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(theme.brandPrimary)

            Text(language.text("Settings", "設定", "Einstellungen"))
                .font(LadylandFont.deskHeading)
                .foregroundColor(theme.textPrimary)

            Text("Meta Focus")
                .font(LadylandFont.captionNumber)
                .foregroundColor(theme.brandPrimary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(theme.brandPrimarySubtle))

            Spacer()

            Text("Esc")
                .font(LadylandFont.captionNumber)
                .foregroundColor(theme.textTertiary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                        .fill(theme.surfaceBgSubtle)
                )

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(theme.textSecondary)
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: CreoUITokens.radiusXs)
                            .fill(theme.surfaceBgSubtle)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusXs))
            }
            .buttonStyle(.plain)
            .help(language.text(
                "Close Settings and return to Stage (Esc / ⌘,)",
                "設定を閉じてステージへ戻る（Esc / ⌘,）",
                "Einstellungen schließen und zur Bühne zurückkehren (Esc / ⌘,)"
            ))
        }
        .padding(.horizontal, CreoUITokens.spacingM)
        .padding(.vertical, 10)
        .background(theme.surfaceSurface)
    }

    // MARK: - Left Category Sidebar

    private var categorySidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(SettingsTab.allCases) { tab in
                    let isSelected = selectedTab == tab
                    Button {
                        selectedTab = tab
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                .foregroundColor(isSelected ? theme.brandPrimary : theme.textSecondary)
                                .frame(width: 18, alignment: .center)

                            Text(tab.title(in: language))
                                .font(LadylandFont.deskBody.weight(isSelected ? .semibold : .regular))
                                .foregroundColor(isSelected ? theme.textPrimary : theme.textSecondary)
                                .lineLimit(1)

                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: CreoUITokens.radiusS)
                                .fill(isSelected ? theme.brandPrimarySubtle : Color.clear)
                        )
                        .overlay(alignment: .leading) {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(theme.brandPrimary)
                                    .frame(width: 3)
                                    .padding(.vertical, 5)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: CreoUITokens.radiusS))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(CreoUITokens.spacingS)
        }
        .frame(width: 192)
        .background(theme.surfaceSurface)
    }

    // MARK: - Right Active Settings Pane

    @ViewBuilder
    private var activeTabPane: some View {
        switch selectedTab {
        case .midiGear:
            MIDIUseSettingsView(session: appState.midiUse)
                .padding(CreoUITokens.spacingL)
        case .audioOutput:
            ScrollView {
                AudioOutputSettingsView()
                    .padding(CreoUITokens.spacingL)
            }
        case .lpd8:
            Lpd8SettingsView(isPerformanceLocked: isPerformanceLocked)
        case .keyScale:
            ScrollView {
                KeyScaleSettingsView()
                    .padding(CreoUITokens.spacingL)
            }
        case .appearance:
            ScrollView {
                AppearanceSettingsView()
                    .padding(CreoUITokens.spacingL)
            }
        case .window:
            ScrollView {
                WindowSettingsView()
                    .padding(CreoUITokens.spacingL)
            }
        case .snapshots:
            ViewThatFits(in: .vertical) {
                SnapshotSettingsView(isPerformanceLocked: isPerformanceLocked)
                    .padding(CreoUITokens.spacingL)
                ScrollView {
                    SnapshotSettingsView(isPerformanceLocked: isPerformanceLocked)
                        .frame(minHeight: 460)
                        .padding(CreoUITokens.spacingL)
                }
            }
        }
    }
}
