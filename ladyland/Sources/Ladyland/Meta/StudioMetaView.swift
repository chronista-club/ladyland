//! Meta Module — `StudioMetaView` (`design/18`)。
//!
//! `MetaLayer` の第 2 サーフェスとして `center` 手前に浮かぶ機材結線・3D デスク (`JackBoardView`) コンソール。
//! 制作の 5 動詞ステージ (`Compose / Play / Mix / Edit / Produce`) のどこからでも `🔌` (`⌘J`) で手前に呼び出し、
//! 結線確認や仮想ドック配置を終えたら直前のステージへそのまま復帰できる。

import CreoUI
import SwiftUI

struct StudioMetaView: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme
    @EnvironmentObject private var appState: AppState

    var isPerformanceLocked: Bool = false
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(theme.surfaceBorder)
                .frame(height: 1)

            studioBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.surfaceBgBase)
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: CreoUITokens.spacingS) {
            Image(systemName: "cable.connector")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(theme.brandPrimary)

            Text(language.text("Studio — Wiring & Desk", "Studio — 結線・機材机", "Studio — Verkabelung & Tisch"))
                .font(LadylandFont.deskHeading)
                .foregroundColor(theme.textPrimary)

            Text("Meta Focus")
                .font(LadylandFont.captionNumber)
                .foregroundColor(theme.brandPrimary)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(theme.brandPrimarySubtle))

            if isPerformanceLocked {
                Label(
                    language.text("Locked in Play", "Play 中は結線変更ロック", "In Play gesperrt"),
                    systemImage: "lock.fill"
                )
                .font(LadylandFont.caption.bold())
                .foregroundColor(theme.semanticSuccessText)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule().fill(theme.semanticSuccessSubtle))
            }

            Spacer()

            Button {
                appState.panes.open(.jack, appState: appState)
            } label: {
                Image(systemName: "macwindow.badge.plus")
                    .font(.system(size: 12, weight: .medium))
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
                "Open Studio in Separate Window",
                "Studio を別ウィンドウで開く",
                "Studio in eigenem Fenster öffnen"
            ))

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
                "Close Studio and return to Stage (Esc / ⌘J)",
                "Studio を閉じてステージへ戻る（Esc / ⌘J）",
                "Studio schließen und zur Bühne zurückkehren (Esc / ⌘J)"
            ))
        }
        .padding(.horizontal, CreoUITokens.spacingM)
        .padding(.vertical, 10)
        .background(theme.surfaceSurface)
    }

    // MARK: - Studio Body

    @ViewBuilder
    private var studioBody: some View {
        if appState.panes.isOpen(.jack) {
            DetachedPaneStub(pane: .jack)
                .padding(CreoUITokens.spacingL)
        } else {
            GeometryReader { geometry in
                if geometry.size.width < JackBoardView.wideThreshold {
                    ScrollView(.horizontal) {
                        JackBoardView()
                            .frame(width: JackBoardView.wideThreshold)
                            .disabled(isPerformanceLocked)
                    }
                } else {
                    JackBoardView()
                        .disabled(isPerformanceLocked)
                }
            }
        }
    }
}
