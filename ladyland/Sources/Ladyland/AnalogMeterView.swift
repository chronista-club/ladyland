//! アナログメーター — スリット無しの連続グラデーション ＋ テンポ連動の残光（design/17「メーター」）。
//!
//! 縦（`LevelBar`）も横（`◈ FIELD` のステム）も同じ 1 枚の Canvas で描く。
//! 無音で静止している間は `TimelineView` を止める（アイドル CPU 0%）。

import CreoUI
import SwiftUI

/// 残光の包絡。打たれた高さから `duration` 秒で滑らかに 0 へ溶ける（表示位置 0...1）
struct MeterAfterglow: Equatable {
    /// これ以下は消えたとみなす
    static let floor: Float = 0.002

    private(set) var peak: Float = 0
    private(set) var struckAt = Date.distantPast
    private(set) var duration: Double = 1

    func value(at date: Date) -> Float {
        guard peak > 0 else { return 0 }
        let t = max(0, date.timeIntervalSince(struckAt)) / duration
        guard t < 1 else { return 0 }
        let value = peak * Float(0.5 * (1 + cos(.pi * t)))
        return value > Self.floor ? value : 0
    }

    /// 現在の残光以上の高さが来たときだけ打ち直す
    mutating func strike(_ level: Float, at date: Date, duration: Double) {
        guard level > Self.floor, level >= value(at: date) else { return }
        peak = level
        struckAt = date
        self.duration = max(duration, 0.01)
    }

    var endsAt: Date { peak > 0 ? struckAt.addingTimeInterval(duration) : .distantPast }
}

/// 並列 1〜2 本のメーター本体。`levels` は表示位置 0...1（`AudioMeterMath.meterNormalized` 済み）
struct AnalogMeter: View {
    @Environment(\.meterTempoBPM) private var tempo

    let levels: [Float]
    let axis: Axis
    let gradient: Gradient
    let track: Color
    let cap: Color
    let thickness: CGFloat
    var gap: CGFloat = 1.5

    @State private var glows = [MeterAfterglow(), MeterAfterglow()]
    /// 残光が残っている間だけ true（= TimelineView が回る）
    @State private var glowing = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !glowing)) { context in
            MeterCanvas(
                first: levels.first ?? 0, second: levels.count > 1 ? levels[1] : 0, count: levels.count,
                residues: glowing ? glows.map { $0.value(at: context.date) } : [0, 0],
                axis: axis, gradient: gradient, track: track, cap: cap, thickness: thickness, gap: gap)
                .animation(.linear(duration: 0.05), value: levels)
        }
        .onChange(of: levels, initial: true) { _, next in strike(next) }
        .task(id: glowing) {
            // 打ち直しで終わりが延びていれば眠り直し、全部溶けたら TimelineView を止める
            while glowing, let end = glows.map(\.endsAt).max() {
                let remaining = end.timeIntervalSinceNow
                guard remaining > 0 else { break }
                try? await Task.sleep(for: .seconds(remaining))
                if Task.isCancelled { return }
            }
            if glowing { glowing = false }
        }
    }

    private func strike(_ next: [Float]) {
        let now = Date()
        var updated = glows
        for (index, level) in next.prefix(2).enumerated() {
            updated[index].strike(level, at: now, duration: AudioMeterMath.afterglowSeconds(bpm: tempo))
        }
        guard updated != glows else { return }
        glows = updated
        if !glowing { glowing = true }
    }
}

/// 1 フレーム分の描画（実体バーの高さだけ SwiftUI に補間させる）
struct MeterCanvas: View, Animatable {
    /// 消灯溝に残すグラデーション気配（23%）
    static let unlitTintOpacity: Double = 0.23
    /// コサイン残光ベールの濃度スケール（Board 実測 0.62 / 基準 0.38）
    static let residueOpacityScale: CGFloat = 0.62 / 0.38

    var first: Float
    var second: Float
    let count: Int
    let residues: [Float]
    let axis: Axis
    let gradient: Gradient
    let track: Color
    let cap: Color
    let thickness: CGFloat
    let gap: CGFloat

    var animatableData: AnimatablePair<Float, Float> {
        get { AnimatablePair(first, second) }
        set { (first, second) = (newValue.first, newValue.second) }
    }

    var body: some View {
        Canvas { context, size in
            let across = axis == .vertical ? size.width : size.height
            let total = CGFloat(count) * thickness + CGFloat(max(0, count - 1)) * gap
            for index in 0..<count {
                let offset = (across - total) / 2 + CGFloat(index) * (thickness + gap)
                draw(context, size: size, offset: offset,
                     level: CGFloat(index == 0 ? first : second), residue: CGFloat(residues[index]))
            }
        }
    }

    private func draw(_ context: GraphicsContext, size: CGSize, offset: CGFloat, level: CGFloat, residue: CGFloat) {
        let vertical = axis == .vertical
        let length = vertical ? size.height : size.width
        /// 0...1 の区間 → 矩形（縦は下から、横は左から）
        func rect(_ from: CGFloat, _ to: CGFloat) -> CGRect {
            vertical
                ? CGRect(x: offset, y: length * (1 - to), width: thickness, height: length * (to - from))
                : CGRect(x: length * from, y: offset, width: length * (to - from), height: thickness)
        }
        let start = vertical ? CGPoint(x: 0, y: length) : .zero
        let end = vertical ? CGPoint.zero : CGPoint(x: length, y: 0)
        let shading = GraphicsContext.Shading.linearGradient(gradient, startPoint: start, endPoint: end)

        var lane = context
        lane.clip(to: Path(roundedRect: rect(0, 1), cornerRadius: min(2, thickness / 2)))
        lane.fill(Path(rect(0, 1)), with: .color(track))
        lane.opacity = Self.unlitTintOpacity
        lane.fill(Path(rect(0, 1)), with: shading)
        lane.opacity = 1
        if level > 0 { lane.fill(Path(rect(0, min(level, 1))), with: shading) }

        guard residue > level else { return }
        lane.opacity = min(1, Double((0.15 + 0.35 * residue) * Self.residueOpacityScale))
        lane.fill(Path(rect(level, residue)), with: shading)
        lane.opacity = 0.7 * min(1, residue * 4)
        lane.fill(Path(rect(max(level, residue - 1.5 / max(length, 1)), residue)), with: .color(cap))
    }
}

/// リアルタイム出力レベルメーター（縦）。ステレオは L | R の並列 2 本、モノラルは 1 本。
///
/// 選択中でないスロットの余韻（切替後のリリース）も見える — ミキサーの実像がそのまま画面にある
struct LevelBar: View {
    @Environment(\.creoTheme) private var theme
    private let levels: [Float]
    private let height: CGFloat
    private let width: CGFloat
    private let thickness: CGFloat
    private let gap: CGFloat

    /// 単一バー
    init(level: Float, height: CGFloat = 44) {
        levels = [level]
        self.height = height
        width = 4
        thickness = 4
        gap = 1.5
    }

    /// ステレオ対応。幅は本数によらず一定（音源の差し替えでレイアウトを動かさない）
    init(
        levelLeft: Float,
        levelRight: Float,
        isStereo: Bool,
        height: CGFloat = 44,
        barWidth: CGFloat = 3,
        gap: CGFloat = 1.5
    ) {
        levels = isStereo ? [levelLeft, levelRight] : [max(levelLeft, levelRight)]
        self.height = height
        self.gap = gap
        width = barWidth * 2 + gap
        thickness = isStereo ? barWidth : barWidth * 1.5
    }

    var body: some View {
        AnalogMeter(
            levels: levels.map { AudioMeterMath.meterNormalized(linearPeak: $0) },
            axis: .vertical, gradient: theme.meterGradient(from: theme.levelSafe),
            track: theme.levelTrack, cap: theme.textPrimary, thickness: thickness, gap: gap)
            .frame(width: width, height: height)
    }
}

extension CreoTheme {
    /// メーター全長に敷く連続グラデーション（境界は `AVSemantic` の dB 位置: ≈0.75 / ≈0.94）
    func meterGradient(from base: Color) -> Gradient {
        Gradient(stops: [
            .init(color: base, location: 0),
            .init(color: levelHot, location: CGFloat(AudioMeterMath.meterNormalized(linearPeak: AVSemantic.hotThreshold))),
            .init(color: levelClip, location: CGFloat(AudioMeterMath.meterNormalized(linearPeak: AVSemantic.clipThreshold))),
            .init(color: levelClip, location: 1),
        ])
    }
}

private struct MeterTempoBPMKey: EnvironmentKey {
    static let defaultValue: Double = 120
}

extension EnvironmentValues {
    /// メーターの残光が使うテンポ（1 BPM 単位に丸めて注入する — `AudioMeterMath.meterTempo`）
    var meterTempoBPM: Double {
        get { self[MeterTempoBPMKey.self] }
        set { self[MeterTempoBPMKey.self] = newValue }
    }
}
