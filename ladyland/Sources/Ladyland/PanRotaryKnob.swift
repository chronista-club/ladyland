// Action: mem_1CiWJxqxxhpNczrJwEixWU
//! 真ん中 `C`（12時＝真上 270°）基準の 270° バイポーラ Pan ロータリーノブ（`Produce` トラック左ヘッダ & R-Peek `インスペクタ` チャンネルセクション共有）。

import AppKit
import CreoUI
import SwiftUI

enum PanKnobMath {
    /// `-1.0 ... +1.0`（端から端まで）のドラッグ移動量（pt）。中央 `C` から片側最大までは半分の `70pt`。
    static let fullTravelPoints: Double = 140.0

    static func clamp(_ pan: Float) -> Float {
        pan.isFinite ? min(1.0, max(-1.0, pan)) : 0.0
    }

    /// `-1.0 -> 135°`（7時半・左最大）、`0.0 -> 270°`（12時・真上センター `C`）、`+1.0 -> 405°`（4時半・右最大）
    static func angleDegrees(for pan: Float) -> Double {
        270.0 + Double(clamp(pan)) * 135.0
    }

    /// `C` / `L1..L50` / `R1..R50` 表示文字列
    static func readoutText(_ pan: Float) -> String {
        let pct = Int((clamp(pan) * 50.0).rounded())
        if pct == 0 { return "C" }
        return pct < 0 ? "L\(-pct)" : "R\(pct)"
    }

    /// 上下・左右どちらのドラッグでも自然に回るバイポーラ値計算（右/上＝R、左/下＝L、`Shift` で `0.2x` 微調整）
    static func dragged(from startPan: Float, deltaX: Double, deltaY: Double, fine: Bool) -> Float {
        let deltaPoints = deltaX - deltaY
        let halfTravel = fullTravelPoints * 0.5
        let scale = fine ? 0.2 : 1.0
        let next = Double(clamp(startPan)) + (deltaPoints / halfTravel) * scale
        return Float(min(1.0, max(-1.0, next)))
    }
}

struct PanRotaryKnob: View {
    @Environment(\.appLanguage) private var language
    @Environment(\.creoTheme) private var theme

    let pan: Float
    var trackLabel: String = ""
    var diameter: CGFloat = 22
    let onChange: (Float) -> Void
    let onReset: () -> Void

    @State private var dragStart: (origin: CGPoint, pan: Float)?

    private var clampedPan: Float { PanKnobMath.clamp(pan) }
    private var readout: String { PanKnobMath.readoutText(clampedPan) }
    private var isCentered: Bool { readout == "C" }

    var body: some View {
        HStack(spacing: 4) {
            Canvas { context, size in
                drawKnob(&context, size: size)
            }
            .frame(width: diameter + 2, height: diameter + 3)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { move in
                        if dragStart?.origin != move.startLocation {
                            dragStart = (move.startLocation, clampedPan)
                        }
                        guard let start = dragStart else { return }
                        let next = PanKnobMath.dragged(
                            from: start.pan,
                            deltaX: Double(move.translation.width),
                            deltaY: Double(move.translation.height),
                            fine: NSEvent.modifierFlags.contains(.shift)
                        )
                        onChange(next)
                    }
                    .onEnded { _ in
                        dragStart = nil
                    }
            )
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    dragStart = nil
                    onReset()
                }
            )

            Button(action: onReset) {
                Text(readout)
                    .font(LadylandFont.captionNumber)
                    .monospacedDigit()
                    .foregroundColor(isCentered ? theme.textSecondary : theme.brandPrimary)
                    .frame(width: 26, alignment: .leading)
            }
            .buttonStyle(.plain)
        }
        .help(language.text(
            "Pan (\(readout)) — drag to pan L/R, Shift for fine, double-click or click label to center (C)",
            "Pan（\(readout)）— ドラッグで左右定位、Shift で微調整、ダブルクリックまたは文字クリックで中央 (C)",
            "Pan (\(readout)) — ziehen für L/R, Shift für fein, Doppelklick/Textklick für Mitte (C)"
        ))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(trackLabel.isEmpty ? "Pan" : "\(trackLabel) Pan")
        .accessibilityValue(readout)
        .accessibilityAdjustableAction { direction in
            let step: Float = direction == .increment ? 0.04 : -0.04
            onChange(PanKnobMath.clamp(clampedPan + step))
        }
    }

    private func drawKnob(_ context: inout GraphicsContext, size: CGSize) {
        let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5 + 1.0)
        let ringRadius = diameter * 0.5 - 2.2
        let faceRadius = ringRadius - 2.6

        func point(degrees: Double, radius: CGFloat) -> CGPoint {
            let rad = degrees * .pi / 180.0
            return CGPoint(
                x: center.x + radius * CGFloat(cos(rad)),
                y: center.y + radius * CGFloat(sin(rad))
            )
        }

        // 1. 12時方向（真上 = 270°）のセンター C 刻み目
        let tickInner = point(degrees: 270.0, radius: ringRadius + 1.4)
        let tickOuter = point(degrees: 270.0, radius: ringRadius + 3.1)
        var centerTick = Path()
        centerTick.move(to: tickInner)
        centerTick.addLine(to: tickOuter)
        context.stroke(
            centerTick,
            with: .color(isCentered ? theme.brandPrimary : theme.textTertiary),
            style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
        )

        // 2. 270° 背景トラックアーク（135° .. 405°）
        var bgArc = Path()
        bgArc.addArc(
            center: center,
            radius: ringRadius,
            startAngle: .degrees(135.0),
            endAngle: .degrees(405.0),
            clockwise: false
        )
        context.stroke(
            bgArc,
            with: .color(theme.surfaceBorder),
            style: StrokeStyle(lineWidth: 2.1, lineCap: .round)
        )

        // 3. 真上センター (270°) から左右へ伸びるバイポーラ点灯アーク
        let currentDeg = PanKnobMath.angleDegrees(for: clampedPan)
        if abs(currentDeg - 270.0) >= 1.5 {
            var activeArc = Path()
            activeArc.addArc(
                center: center,
                radius: ringRadius,
                startAngle: .degrees(min(270.0, currentDeg)),
                endAngle: .degrees(max(270.0, currentDeg)),
                clockwise: false
            )
            context.stroke(
                activeArc,
                with: .color(theme.brandPrimary),
                style: StrokeStyle(lineWidth: 2.3, lineCap: .round)
            )
        }

        // 4. ノブ本体キャップ円盤
        let capRect = CGRect(
            x: center.x - faceRadius,
            y: center.y - faceRadius,
            width: faceRadius * 2.0,
            height: faceRadius * 2.0
        )
        let capPath = Path(ellipseIn: capRect)
        context.fill(capPath, with: .color(theme.surfaceBgEmphasis))
        context.stroke(capPath, with: .color(theme.surfaceBorderSubtle), lineWidth: 1.0)

        // 5. 指針（C のとき真上 12 時を指す）
        var needle = Path()
        needle.move(to: point(degrees: currentDeg, radius: faceRadius * 0.25))
        needle.addLine(to: point(degrees: currentDeg, radius: max(1.5, faceRadius - 0.8)))
        context.stroke(
            needle,
            with: .color(isCentered ? theme.textSecondary : theme.textPrimary),
            style: StrokeStyle(lineWidth: 1.8, lineCap: .round)
        )
    }
}
