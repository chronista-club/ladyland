//! **全アプリ拍同期 `LadylandRhythm`**（`mem_1CiBaMB5TUERsNyDXACFBM` Step 1、design/19）。
//!
//! UI の遷移も音声のクロスフェードも、いま鳴っているテンポ（`AppState.playbackBPM` /
//! render スレッドなら `HostTempo.bpm`）× `CreoUI.CreoRhythm` の **拍数** で決める。
//! 秒数を直接書かない — テンポが変われば画面の呼吸も一緒に変わる。
//!
//! ⚠️ テンポが分からない（nil / 0 以下 / 非有限）ときは CreoUI の既定テンポ
//! `CreoUITokens.rhythmTempoBpm`（82.7 BPM）に落とす。

import CreoUI
import SwiftUI

struct LadylandRhythm: Equatable, Sendable {
    /// 拍プリセット（入り / 抜けの拍数の組）
    enum Preset: CaseIterable, Sendable {
        /// Meta Focus など「場が入れ替わる」大きな遷移
        case presence
        /// 選択・着地など手で触った応答（入力は遅らせない）
        case interaction
        /// タイル掴みなど微細な応答
        case micro
    }

    /// micro の入り = 16 分音符（0.25 拍）
    static let microEnterBeats = 0.25
    /// micro の抜け = 32 分音符（0.125 拍）
    static let microExitBeats = 0.125
    /// 音声クロスフェードの長さ（拍）= 1/32 拍
    static let audioCrossfadeBeats = 1.0 / 32.0
    /// 超低 BPM でも操作がモタつかない上限（秒）
    static let audioCrossfadeMaxSeconds = 0.06

    /// 解決済みテンポ（常に正の有限値）
    let bpm: Double

    init(bpm: Double?) {
        self.bpm = Self.resolvedBPM(bpm)
    }

    static let `default` = LadylandRhythm(bpm: nil)

    static func resolvedBPM(_ bpm: Double?) -> Double {
        guard let bpm, bpm.isFinite, bpm > 0 else { return CreoUITokens.rhythmTempoBpm }
        return bpm
    }

    func rhythm(_ preset: Preset) -> CreoRhythm {
        switch preset {
        case .presence:
            return CreoRhythm(
                bpm: bpm,
                enterBeats: CreoUITokens.rhythmPresenceEnterBeats,
                exitBeats: CreoUITokens.rhythmPresenceExitBeats)
        case .interaction:
            return CreoRhythm(
                bpm: bpm,
                enterBeats: CreoUITokens.rhythmInteractionEnterBeats,
                exitBeats: CreoUITokens.rhythmInteractionExitBeats)
        case .micro:
            return CreoRhythm(bpm: bpm, enterBeats: Self.microEnterBeats, exitBeats: Self.microExitBeats)
        }
    }

    func duration(_ preset: Preset, entering: Bool = true) -> Double {
        rhythm(preset).duration(entering: entering)
    }

    /// Reduce Motion では nil（アニメーションしない）
    func animation(_ preset: Preset, entering: Bool = true, reduceMotion: Bool) -> Animation? {
        rhythm(preset).animation(entering: entering, reduceMotion: reduceMotion)
    }

    /// 音声クロスフェードの秒数。render スレッドから呼んでよい（確保・ロックなし）。
    /// 下限は `CreoRhythm.duration` 内蔵の 10ms、上限は `audioCrossfadeMaxSeconds`
    static func audioCrossfadeSeconds(bpm: Double?) -> Double {
        let rhythm = CreoRhythm(
            bpm: resolvedBPM(bpm), enterBeats: audioCrossfadeBeats, exitBeats: audioCrossfadeBeats)
        return min(audioCrossfadeMaxSeconds, rhythm.duration(entering: true))
    }

    /// 音声クロスフェードの補間曲線（0...1 → 0...1、単調）
    @inline(__always)
    static func crossfadeCurve(_ progress: Double) -> Double {
        CreoRhythm.smoothPresence(progress)
    }
}

private struct LadylandRhythmKey: EnvironmentKey {
    static let defaultValue = LadylandRhythm.default
}

extension EnvironmentValues {
    /// ルート（`ContentView` / 別窓 Pane）で `appState.playbackBPM` から注入される拍
    var ladylandRhythm: LadylandRhythm {
        get { self[LadylandRhythmKey.self] }
        set { self[LadylandRhythmKey.self] = newValue }
    }
}
