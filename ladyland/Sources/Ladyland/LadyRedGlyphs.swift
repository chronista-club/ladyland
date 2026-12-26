//! Lady Red の線アイコン（波形・フィルター）と、文字を隠したときに浮かぶ表示の規則。

import SwiftUI

/// 波形とフィルター特性を 1 本の線で描く。`LadyRedParameter.choices` と同じ順に並べて使う
enum LadyRedGlyph: Shape, CaseIterable {
    case saw, pulse, triangle, sine, noise, wavetable, sampleHold
    case lowpass12, lowpass24, bandpass, highpass, notch

    static func glyphs(for id: LadyRedParameter) -> [Self] {
        switch id {
        case .osc1Wave: [.saw, .pulse, .triangle, .sine, .wavetable]
        case .osc2Wave: [.saw, .pulse, .triangle, .sine, .noise, .wavetable]
        case .lfoWave: [.triangle, .saw, .pulse, .sampleHold]
        case .filterMode: [.lowpass12, .lowpass24, .bandpass, .highpass, .notch]
        default: []
        }
    }

    /// 傾きだけでは見分けにくい 2 つの LP に添える数字
    var badge: String? {
        switch self {
        case .lowpass12: "12"
        case .lowpass24: "24"
        default: nil
        }
    }

    func name(_ language: AppLanguage) -> String {
        switch self {
        case .saw: language.text("Saw", "ノコギリ波", "Sägezahn")
        case .pulse: language.text("Pulse", "パルス波", "Puls")
        case .triangle: language.text("Triangle", "三角波", "Dreieck")
        case .sine: language.text("Sine", "サイン波", "Sinus")
        case .noise: language.text("Noise", "ノイズ", "Rauschen")
        case .wavetable: language.text("Wavetable", "ウェーブテーブル", "Wavetable")
        case .sampleHold: language.text("Sample & Hold", "サンプル＆ホールド", "Sample & Hold")
        case .lowpass12: language.text("Low-pass 12 dB", "ローパス 12dB", "Tiefpass 12 dB")
        case .lowpass24: language.text("Low-pass 24 dB", "ローパス 24dB", "Tiefpass 24 dB")
        case .bandpass: language.text("Band-pass", "バンドパス", "Bandpass")
        case .highpass: language.text("High-pass", "ハイパス", "Hochpass")
        case .notch: language.text("Notch", "ノッチ", "Kerbfilter")
        }
    }

    func path(in rect: CGRect) -> Path {
        // 0…1 の枠（y は上が 1）に描いて引き伸ばす
        func at(_ x: Double, _ y: Double) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.maxY - y * rect.height)
        }
        func line(_ points: [(Double, Double)]) -> Path {
            Path { $0.addLines(points.map { at($0.0, $0.1) }) }
        }
        func curve(_ y: (Double) -> Double) -> Path {
            line((0...24).map { (Double($0) / 24, y(Double($0) / 24)) })
        }
        func bump(_ x: Double) -> Double { exp(-pow((x - 0.5) / 0.17, 2)) }
        switch self {
        case .saw: return line([(0, 0), (0.5, 1), (0.5, 0), (1, 1), (1, 0)])
        case .pulse: return line([(0, 0), (0, 1), (0.5, 1), (0.5, 0), (1, 0), (1, 1)])
        case .triangle: return line([(0, 0), (0.25, 1), (0.75, 0), (1, 1)])
        case .sine: return curve { 0.5 + 0.5 * sin(2 * .pi * $0) }
        case .noise:
            let heights = [0.45, 0.8, 0.2, 0.95, 0.35, 0.65, 0.05, 0.75, 0.3, 1, 0.15, 0.6]
            return line(heights.enumerated().map { (Double($0.offset) / Double(heights.count - 1), $0.element) })
        case .sampleHold:
            return line([(0, 0.35), (0.25, 0.35), (0.25, 0.9), (0.5, 0.9), (0.5, 0.1), (0.75, 0.1), (0.75, 0.6), (1, 0.6)])
        case .wavetable:
            // 奥へ重なる 3 枚の波
            var path = Path()
            for layer in 0..<3 {
                let shift = Double(layer)
                path.addPath(line((0...16).map { step in
                    let x = Double(step) / 16
                    return (shift * 0.12 + x * 0.76, shift * 0.27 + 0.23 + 0.22 * sin(2 * .pi * x) * (1 - shift * 0.3))
                }))
            }
            return path
        case .lowpass12: return line([(0, 0.8), (0.42, 0.8), (1, 0.1)])
        case .lowpass24: return line([(0, 0.8), (0.5, 0.8), (0.74, 0)])
        case .highpass: return line([(0, 0.1), (0.58, 0.8), (1, 0.8)])
        case .bandpass: return curve { 0.05 + 0.9 * bump($0) }
        case .notch: return curve { 0.85 - 0.85 * bump($0) }
        }
    }
}

/// 文字を隠した画面で、いま動いたノブの名前と値だけを浮かべる（純関数。時刻は呼び手が渡す）
struct LadyRedTouchGlow: Equatable {
    /// 最後に動いてから消えるまで（秒）
    static let hold = 1.2
    /// 1 コマでこれより多く動いたら、演奏ではなく音色の入れ替え（ROTO の 1 面 = 8 本）
    static let handful = 8
    private var movedAt: [LadyRedParameter: Double] = [:]

    func isLit(_ id: LadyRedParameter) -> Bool { movedAt[id] != nil }

    mutating func observe(from old: LadyRedSnapshot, to new: LadyRedSnapshot, at now: Double) {
        movedAt = movedAt.filter { now - $0.value < Self.hold }
        // Slot・プリセットの切替は全部の値が入れ替わるだけで、誰もノブを触っていない
        guard old.focus == new.focus, old.preset == new.preset else { movedAt = [:]; return }
        let moved = LadyRedParameter.allCases.filter { id in
            !id.isDiscrete && (old.value(id) != new.value(id)
                || LadyRedMorphSource.allCases.contains { old.delta($0, id) != new.delta($0, id) })
        }
        guard moved.count <= Self.handful else { return }
        for id in moved { movedAt[id] = now }
    }
}
