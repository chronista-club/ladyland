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
import StoryKit

/// 下段 FocusGroup のタブ。プラグインノード（AU GUI を借りる）と、SwiftUI ネイティブの面
/// （`Drum Pad Orbits`）が同じピン留めタブ列に同居する（design/21 §5）。
///
/// 永続化（window.kdl の `pin` / `active` / `preview`）は文字列 1 つ:
/// プラグイン = UUID 文字列（導入前のファイルと同一）、Drum Pad Orbits = `drum-orbits:<track>`
enum ComposeFocusTabID: Hashable, Sendable {
    case plugin(UUID)
    case drumOrbits(trackIndex: Int)

    static let drumOrbitsPrefix = "drum-orbits:"

    var pluginID: UUID? {
        if case .plugin(let id) = self { return id }
        return nil
    }

    var drumOrbitsTrack: Int? {
        if case .drumOrbits(let track) = self { return track }
        return nil
    }

    var persistedString: String {
        switch self {
        case .plugin(let id): id.uuidString
        case .drumOrbits(let track): Self.drumOrbitsPrefix + String(track)
        }
    }

    /// 読めない文字列は nil（fail-open: 呼び出し側で捨てる）
    init?(persistedString raw: String) {
        if raw.hasPrefix(Self.drumOrbitsPrefix) {
            guard let track = Int(raw.dropFirst(Self.drumOrbitsPrefix.count)), track >= 0 else { return nil }
            self = .drumOrbits(trackIndex: track)
        } else if let id = UUID(uuidString: raw) {
            self = .plugin(id)
        } else {
            return nil
        }
    }
}

extension ComposeFocusTabID: Codable {
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let id = ComposeFocusTabID(persistedString: raw) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath, debugDescription: "Unknown compose focus tab \(raw)"))
        }
        self = id
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(persistedString)
    }
}

enum ComposeFocusCustody {
    enum Target: Equatable {
        /// Compose 下段のアクティブタブのノードを貸す
        case composeTab(UUID)
        /// Compose だが貸すノードが無い（タブ無し・死んだノード・折りたたみ中・
        /// SwiftUI ネイティブの `Drum Pad Orbits` 表示中）— 何も借りない
        case composeEmpty
        /// Compose 以外のステージ = 従来どおり（選択ストリップのフォーカスノード）
        case legacy
    }

    /// ⚠️ AU VC を貸すのはアクティブタブが `.plugin` のときだけ。`.drumOrbits` は誰にも貸さない
    static func resolve(
        workspaceTab: WorkspaceTab,
        focusGroupCollapsed: Bool,
        activeID: ComposeFocusTabID?,
        isLive: (UUID) -> Bool
    ) -> Target {
        guard workspaceTab == .compose else { return .legacy }
        guard !focusGroupCollapsed, case .plugin(let nodeID)? = activeID, isLive(nodeID) else {
            return .composeEmpty
        }
        return .composeTab(nodeID)
    }

    /// ラックから消えたノード（削除・アンロード・復元での差し替え）のタブを掃除する。
    /// `Drum Pad Orbits` はノードに依らないので、席の範囲内なら残す
    static func pruned(
        _ tabs: CUPinnableTabState<ComposeFocusTabID>, liveIDs: Set<UUID>
    ) -> CUPinnableTabState<ComposeFocusTabID> {
        var keep = Set(liveIDs.map(ComposeFocusTabID.plugin))
        for tab in tabs.orderedIDs {
            if let track = tab.drumOrbitsTrack, StoryDocument.trackIndices.contains(track) { keep.insert(tab) }
        }
        var next = tabs
        next.prune(keeping: keep)
        return next
    }
}
