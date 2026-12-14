//! Meta Module — `MetaLayer` & `MetaFocus` 純粋状態機械 (`design/18`)。
//!
//! 4辺の額縁 (`upEdge` / `leftEdge` / `rightEdge` / `downEdge`) と音声エンジンを維持したまま、
//! `center` の現在の Stage (`Play` / `Mixer` / `Story` / `Studio`) を Z 軸奥へ退かせてボカし、
//! 手前のメタ視点レイヤ (`MetaLayer`) へピント (`MetaFocus`) を移す汎用モデル。
//! 将来 `creo-ui/packages/swift/Sources/CreoUI/Meta/` へ 1:1 昇格可能な純粋値型として設計。

import AppKit
import CoreGraphics
import Foundation

/// `MetaFocus` 展開時に特定の `PluginNode` 個体と紐づけて保持する退避スナップショット。
struct RecededFocusSnapshot {
    let nodeID: UUID
    let image: NSImage
}

/// `MetaLayer` 上に展開できるメタ視点サーフェスの種別。
enum MetaSurfaceKind: String, Codable, Equatable, Sendable {
    case studio
    case settings
}

/// `Stage` (`Z = 0`) と手前の `MetaLayer` (`Z = +1`) の間のピント・Z軸デプス状態を管理する純粋状態機械。
struct MetaFocusState: Equatable, Sendable {
    static let recededStageScale: CGFloat = 0.935
    static let recededStageOpacity: Double = 0.40
    static let recededStageBlurRadius: CGFloat = 3.5
    static let recededStageSaturation: Double = 0.78

    /// `center` 枠から手前の `MetaLayer` カードまでの外周 `margin`（単位 `pt`、1pt 刻み `0...32 pt`、既定 `8 pt`）。
    static let defaultMargin: CGFloat = 8
    static let minMargin: CGFloat = 0
    static let maxMargin: CGFloat = 32
    static let marginRange: ClosedRange<CGFloat> = minMargin...maxMargin

    static func clampedMargin(_ raw: CGFloat) -> CGFloat {
        guard raw.isFinite else { return defaultMargin }
        return min(max(raw.rounded(), minMargin), maxMargin)
    }

    /// `margin == 0 pt`（`center` 4辺へ完全密着）のときは角丸を `0 pt` とし、`> 0 pt` のときは浮遊カードの角丸を返す。
    static func cardCornerRadius(forMargin margin: CGFloat, defaultRadius: CGFloat) -> CGFloat {
        clampedMargin(margin) <= 0 ? 0 : defaultRadius
    }

    /// 現在ピントが合っているメタ面（`nil` = 通常どおり `Stage` にピントがある）
    var activeSurface: MetaSurfaceKind?
    /// `Settings` メタ面で選択中のカテゴリ（一度閉じても次回展開時に直近タブを復元）
    var selectedSettingsTab: SettingsTab

    init(
        activeSurface: MetaSurfaceKind? = nil,
        selectedSettingsTab: SettingsTab = .midiGear
    ) {
        self.activeSurface = activeSurface
        self.selectedSettingsTab = selectedSettingsTab
    }

    var isFocused: Bool {
        activeSurface != nil
    }

    var stageScale: CGFloat {
        isFocused ? Self.recededStageScale : 1.0
    }

    var stageOpacity: Double {
        isFocused ? Self.recededStageOpacity : 1.0
    }

    var stageBlurRadius: CGFloat {
        isFocused ? Self.recededStageBlurRadius : 0
    }

    var stageSaturation: Double {
        isFocused ? Self.recededStageSaturation : 1.0
    }

    mutating func focus(_ surface: MetaSurfaceKind) {
        activeSurface = surface
    }

    mutating func toggle(_ surface: MetaSurfaceKind) {
        if activeSurface == surface {
            activeSurface = nil
        } else {
            activeSurface = surface
        }
    }

    mutating func toggleStudio() {
        toggle(.studio)
    }

    mutating func openStudio() {
        activeSurface = .studio
    }

    mutating func toggleSettings() {
        toggle(.settings)
    }

    /// 特定の `SettingsTab` を指定して文脈直行オープンする（既に開いている場合も閉じずにタブだけ切り替える）。
    mutating func openSettings(tab: SettingsTab? = nil) {
        if let tab {
            selectedSettingsTab = tab
        }
        activeSurface = .settings
    }

    /// `MetaFocus` を解除し、奥で待機していた直前の `Stage` を手前へ復帰させる。
    mutating func dismiss() {
        activeSurface = nil
    }
}
