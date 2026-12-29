//! ゲインステージングの純粋計算 — INST Trim（dB）とフェーダーテーパー（`0.8 = 0.0 dB` / `1.0 = +6.0 dB`）。
//! design/17「ゲインステージング」。フェーダーの保存値・機材投影は正規化 0...1 のまま、音へ掛ける直前だけここを通す。

import Foundation

enum AudioGainMath {
    // MARK: INST Trim

    static let trimRange: ClosedRange<Float> = -12...18

    /// `0 dB = 1.0`
    static func dbToLinear(_ db: Float) -> Float { powf(10, db / 20) }

    /// 範囲外・非有限を安全側へ（壊れた保存値で爆音にしない）
    static func clampedTrimDB(_ db: Float) -> Float {
        guard db.isFinite else { return 0 }
        return min(max(db, trimRange.lowerBound), trimRange.upperBound)
    }

    /// 保存する Trim（0 dB は nil = 省略）
    static func persistedTrimDB(_ db: Float) -> Float? { abs(db) > 0.001 ? db : nil }

    static func dbText(_ db: Float) -> String {
        let rounded = (db * 10).rounded() / 10
        return rounded == 0 ? "0.0 dB" : String(format: "%+.1f dB", rounded)
    }

    // MARK: Track / Bus フェーダー

    /// `0.0 dB` のフェーダー位置（= 既定値）
    static let unityFader: Float = 0.8
    static let faderBoostDB: Float = 6

    /// 正規化フェーダー 0...1 → 実効リニア倍率（単調増加・連続）。Master は対象外（1.0 = 0 dB のまま）
    static func faderLinearGain(from normalized: Float) -> Float {
        guard normalized > 0 else { return 0 }  // NaN もここで無音
        if normalized <= unityFader { return powf(normalized / unityFader, 1.5) }
        let boost = (min(normalized, 1) - unityFader) / (1 - unityFader)
        return dbToLinear(faderBoostDB * boost)
    }

    static func faderDBText(_ normalized: Float) -> String {
        let linear = faderLinearGain(from: normalized)
        return linear > 0 ? dbText(20 * log10f(linear)) : "-∞ dB"
    }

    /// Master リニア音量（`1.0 = 0.0 dB`）用の dB 表示文字列
    static func linearGainDBText(_ linear: Float) -> String {
        guard linear.isFinite, linear > 0 else { return "-∞ dB" }
        return dbText(20 * log10f(linear))
    }

    // MARK: Pan

    /// `AVAudioMixing.pan` のステレオバランスと同じ左右倍率（実測: pan -0.5 → L 1.0 / R 0.5）
    static func panBalance(_ pan: Float) -> (left: Float, right: Float) {
        (min(1, max(0, 1 - pan)), min(1, max(0, 1 + pan)))
    }
}
