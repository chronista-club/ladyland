//! 地側（Ground-side）キーボードショートカット刻印 — `ShortcutHint` & `ShortcutDisplayStore` (`mem_1Ci285Y9U8acNWe52b7PFF`)。
//!
//! 「図と地（Figure / Ground）」の原則に基づき、主役となるラベルやアイコン（図）の邪魔をせず、
//! 枠線やピル背景を持たないシルクスクリーン印刷のような控えめな等幅刻印（地）としてショートカット情報を添える。
//! `設定 > 外観 > キーボードショートカットを表示する` トグル（`window.kdl` の `show-keyboard-shortcuts`、既定 ON）から一括制御される。

import CreoUI
import SwiftUI

/// 全 SwiftUI ルート（主ウィンドウ・別窓 Pane・Debug ウィンドウ等）へキーボードショートカット表示設定を配信するストア。
@MainActor
final class ShortcutDisplayStore: ObservableObject {
    static let shared = ShortcutDisplayStore()
    @Published var showKeyboardShortcuts: Bool = true
}

private struct ShowKeyboardShortcutsKey: EnvironmentKey {
    static let defaultValue: Bool = true
}

extension EnvironmentValues {
    var showKeyboardShortcuts: Bool {
        get { self[ShowKeyboardShortcutsKey.self] }
        set { self[ShowKeyboardShortcutsKey.self] = newValue }
    }
}

/// ショートカット刻印に関する純粋導出ロジック。
enum ShortcutHintModel {
    /// `downEdge` `Tiles` の 64 トラックのうち、現在アクティブな 8 トラックバンク
    /// (`bankStart ..< bankStart + visibleCount`) に属するスロットのみダイレクト選択キー `"1"`〜`"8"` を返す。
    static func activeBankDigitKey(
        slotIndex: Int,
        bankStart: Int,
        visibleCount: Int = 8
    ) -> String? {
        let offset = slotIndex - bankStart
        guard (0..<visibleCount).contains(offset) else { return nil }
        return "\(offset + 1)"
    }
}

/// 枠線・背景を持たない地側（シルク印刷調）のキーボードショートカット刻印ビュー。
/// `@Environment(\.showKeyboardShortcuts)` が `false` のときは `EmptyView` となりレイアウト面積もゼロになる。
struct ShortcutHint: View {
    @Environment(\.showKeyboardShortcuts) private var showKeyboardShortcuts
    @Environment(\.creoTheme) private var theme

    let keys: String
    var leadingSystemImage: String? = nil
    var colorOverride: Color? = nil

    init(
        _ keys: String,
        leadingSystemImage: String? = nil,
        colorOverride: Color? = nil
    ) {
        self.keys = keys
        self.leadingSystemImage = leadingSystemImage
        self.colorOverride = colorOverride
    }

    var body: some View {
        if showKeyboardShortcuts, !keys.isEmpty {
            let color = colorOverride ?? theme.textTertiary.opacity(0.68)
            HStack(spacing: 1.5) {
                if let leadingSystemImage {
                    Image(systemName: leadingSystemImage)
                        .font(.system(size: 8, weight: .regular))
                }
                Text(keys)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
            }
            .foregroundColor(color)
            .lineLimit(1)
            .fixedSize()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
