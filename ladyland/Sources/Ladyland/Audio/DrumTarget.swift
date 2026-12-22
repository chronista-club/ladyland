//! **ドラムの演奏先**（`activeDrumSlot`）— FGDP-50 / LPD8 の発音先・Drum Pad Orbits の Overdub 先・
//! Compose `Drums` の `[◎ P]` が開く席を 1 つに束ねる（実機確認 2026-12-22 の根治）。
//!
//! 以前は 3 経路とも Drum 席（index 64）固定で、`Drums` パートに通常トラック（T27 / T33 …）が
//! 居るラックでは「見えている席」と「鳴る席」が割れていた。
//!
//! ⭐ 不変条件: **鍵盤の持ち替え（Kbd / Bass / Guitar のトラック選択）でドラムの演奏先は奪われない**。
//! 演奏先を動かすのは `Drums` パートの席を選んだときだけ（`AppState.lastDrumTrackIndex`）。

import StoryKit

enum DrumTargetResolver {
    /// 解決の材料（席 1 つ分）
    struct Candidate: Equatable, Sendable {
        let index: Int
        let part: BandPart
        /// 音源 / FX 搭載またはカスタム名付き（`AppState.isActiveTrack`）
        let isActive: Bool
        /// パートを明示指定している（`+ トラック` で作った空の Drums 席など）
        let isExplicitPart: Bool
        let hasMultiSampler: Bool
    }

    /// 解決規則（純関数 — テスト対象）:
    /// 1. 選択中の席が `Drums` で、稼働中か明示的に `Drums` の席 → その席
    /// 2. 最後に選んだ `Drums` の席（`lastDrumTrack`）が今も `Drums` → その席
    /// 3. `Drums` の稼働席のうち `Finger Sampler 50` を積んだ最初の席（Drum 席 64 → T1… の順）
    ///    — LPD8 用の `Lady Sampler` 席と並んでいても、FGDP-50 専用のサンプラーを迷わず選ぶ
    /// 4. Drum 席（64）が稼働中 → Drum 席
    /// 5. `Drums` の最初の稼働席（T27 / T33 …）
    /// 6. どれも無ければ Drum 席（64）
    static func resolve(
        selected: Int?, lastDrumTrack: Int?, candidates: [Candidate],
        drumSlotIndex: Int = StoryDocument.drumTrackIndex
    ) -> Int {
        func candidate(_ index: Int?) -> Candidate? {
            guard let index else { return nil }
            return candidates.first { $0.index == index }
        }
        if let current = candidate(selected), current.part == .drums, current.isActive || current.isExplicitPart {
            return current.index
        }
        if let last = candidate(lastDrumTrack), last.part == .drums {
            return last.index
        }
        let drum = candidate(drumSlotIndex)
        let tracks = candidates.filter { $0.index != drumSlotIndex && $0.part == .drums && $0.isActive }
        let active = (drum.map { $0.part == .drums && $0.isActive ? [$0] : [] } ?? []) + tracks
        if let sampler = active.first(where: \.hasMultiSampler) { return sampler.index }
        if let drum, drum.isActive { return drum.index }
        if let first = tracks.first { return first.index }
        return drumSlotIndex
    }

    /// ログ・トレースに出す席の名前（`T33 (Finger Sampler 50)` / `Drum (Recife)`）
    static func label(index: Int, displayName: String?, drumSlotIndex: Int = StoryDocument.drumTrackIndex) -> String {
        let seat = index == drumSlotIndex ? "Drum" : "T\(index + 1)"
        return "\(seat) (\(displayName ?? "empty"))"
    }
}
