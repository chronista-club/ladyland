//! **下段 FocusGroup の AU custody 規則**（design/20 §6）— 純関数。
//!
//! AU の ViewController は 1 個体につき一度しか取れない（KORG AU 実機確定、design/06）。
//! 画面に AU GUI を貸し出せる場所は常に 1 つ（`AppState.focusPaneView`）なので、
//! 「いまどのノードを貸すか」をここで一意に決める。
//!
//! ⭐ Compose の下段は **`rack.selected`（鍵盤の演奏対象）を奪わない** —
//! 鍵盤は Kbd を弾いたまま、ピン留めした `Bus 1 Reverb` や `Master Limiter` の GUI を触れる。

import CreoUI
import Foundation

enum ComposeFocusCustody {
    enum Target: Equatable {
        /// Compose 下段のアクティブタブのノードを貸す
        case composeTab(UUID)
        /// Compose だが貸すノードが無い（タブ無し・死んだノード・折りたたみ中）— 何も借りない
        case composeEmpty
        /// Compose 以外のステージ = 従来どおり（選択ストリップのフォーカスノード）
        case legacy
    }

    static func resolve(
        workspaceTab: WorkspaceTab,
        focusGroupCollapsed: Bool,
        activeID: UUID?,
        isLive: (UUID) -> Bool
    ) -> Target {
        guard workspaceTab == .compose else { return .legacy }
        guard !focusGroupCollapsed, let activeID, isLive(activeID) else { return .composeEmpty }
        return .composeTab(activeID)
    }

    /// ラックから消えたノード（削除・アンロード・復元での差し替え）のタブを掃除する
    static func pruned(_ tabs: CUPinnableTabState<UUID>, liveIDs: Set<UUID>) -> CUPinnableTabState<UUID> {
        var next = tabs
        next.prune(keeping: liveIDs)
        return next
    }
}
