//! **FGDP-50 純正 CAD 26 パッド輪郭**（公式 PDF `fgdp50_ja_om_a0.pdf` p.1 から抽出）。
//!
//! `Drum Pad Orbits` と `Finger Sampler 50` の両方がこの単一の Bezier データを共有し、
//! 実機どおりの同心円扇形（`◡` スマイルカーブ）シルエットと正確なヒットテストを実現する。
//!
//! - 座標は正規化 `[0, 1]`（左上原点、Y 下向き）
//! - `aspectRatio` = 実機 CAD 外接矩形 `164.189 / 113.300 = 1.4492`
//! - `inradius` は**盤面の高さ基準の等方単位**（`r_pt = inradius * rect.height`）
//! - `mirrored == true` は Yamaha 実機仕様（ug p.21 NOTE）どおり下部 18 パッドのみ `x -> 1 - x` で反転し、
//!   上部 `A1–A8`（`pad.isTopRow`）は固定する

import CoreGraphics
import SwiftUI

enum Fgdp50Silhouette {
    /// 楽器盤面テキスト表示トグルの共有キー（`Finger Sampler 50` / `Drum Pad Orbits` 共通）
    static let showLabelsStorageKey = "ladyland.padSurface.showLabels"

    /// 実機 CAD 外接矩形のアスペクト比（幅 / 高さ = `164.189 / 113.300`）
    static let aspectRatio: CGFloat = 1.4492

    /// パッド右下単一ラベルスロットの表示優先順（`Finger Sampler 50` / `Drum Pad Orbits` 共通）:
    /// 1. `FLOW` モード上段 `A1–A8` → `pad.flowTitle`（`SOURCE` 等）
    /// 2. サンプル割当済み（`sourceName` 非空）→ `sourceName`（`K` → `Kick` 等）
    /// 3. 未割当 → 公式 Pad 名（`A1`〜`K` / `P1`〜`P16` / `PAD 1`〜`8`）
    enum PadLabelKind: Equatable, Sendable {
        case flowRole
        case sample
        case padID
    }

    static func resolvePadLabel(
        pad: FgdpPadID?,
        fallbackLabel: String,
        flowMode: Bool,
        sourceName: String?
    ) -> (text: String, kind: PadLabelKind) {
        if flowMode, let pad, pad.isTopRow, let role = pad.flowTitle {
            return (role, .flowRole)
        }
        if let name = sourceName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return (name, .sample)
        }
        return (fallbackLabel, .padID)
    }

    /// `Drum Pad Orbits` のパッド内レイアウト（**テキスト OFF 基準の重心ど真ん中・フル半径、0.0pt シフト不変**）
    struct PadOrbitGeometry: Equatable, Sendable {
        let orbitCenter: CGPoint
        let orbitRadius: CGFloat
        let labelFontSize: CGFloat
        let labelBottomRight: CGPoint
        let labelMaxWidth: CGFloat
    }

    static func orbitGeometry(
        center: CGPoint,
        bottomRight: CGPoint,
        bottomRightMaxWidth: CGFloat,
        padHeight: CGFloat,
        baseRadius: CGFloat
    ) -> PadOrbitGeometry {
        let h = max(1, padHeight)
        let labelFontSize = max(6.0, min(9.0, h * 0.145))
        return PadOrbitGeometry(
            orbitCenter: center,
            orbitRadius: max(4, baseRadius),
            labelFontSize: labelFontSize,
            labelBottomRight: bottomRight,
            labelMaxWidth: max(12, bottomRightMaxWidth)
        )
    }

    /// `Finger Sampler 50` のパッド内レイアウト（ローカル座標系、**テキスト OFF 基準・0.0pt シフト不変**）。
    /// - 緑の発音レベル LED ドット: 内側左上隅 `topLeftAnchor`
    /// - 単一ラベルスロット（役割名 > サンプル名 > Pad ID）: 内側右下隅 `bottomRightAnchor`
    struct SamplerPadGeometry: Equatable, Sendable {
        let ledDiameter: CGFloat
        let ledCenter: CGPoint
        let labelFontSize: CGFloat
        let labelBottomRight: CGPoint
        let labelMaxWidth: CGFloat
    }

    static func samplerPadGeometry(
        for pad: FgdpPadID,
        bounds: CGRect,
        topLeft: CGPoint,
        bottomRight: CGPoint,
        bottomRightMaxWidth: CGFloat
    ) -> SamplerPadGeometry {
        let localTopLeft = CGPoint(x: topLeft.x - bounds.minX, y: topLeft.y - bounds.minY)
        let localBottomRight = CGPoint(x: bottomRight.x - bounds.minX, y: bottomRight.y - bounds.minY)
        let isNarrow = pad == .t2 || pad == .t3 || pad == .t4 || pad == .t5
        let ledDiameter: CGFloat = 5.0
        let labelFontSize: CGFloat = pad.isTopRow ? 6.5 : (isNarrow ? 6.5 : 7.5)
        return SamplerPadGeometry(
            ledDiameter: ledDiameter,
            ledCenter: CGPoint(x: localTopLeft.x + ledDiameter * 0.5, y: localTopLeft.y + ledDiameter * 0.5),
            labelFontSize: labelFontSize,
            labelBottomRight: localBottomRight,
            labelMaxWidth: max(14, bottomRightMaxWidth)
        )
    }

    enum Segment: Equatable, Sendable {
        case m(CGFloat, CGFloat)
        case l(CGFloat, CGFloat)
        case c(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)
        case z
    }

    struct Contour: Equatable, Sendable {
        /// 面積重心（Green の定理、正規化 `[0, 1]`。左右対称パッドは厳密に対称）
        let center: CGPoint
        /// 内接円半径（盤面高さ基準の等方単位）
        let inradius: CGFloat
        /// 正規化 Bezier セグメント（`M / L / C / Z`）
        let segments: [Segment]
        /// 正規化 `[0, 1]` の外接矩形
        let boundingBox: CGRect
        /// `center.x` における実際の上縁 Y / 下縁 Y（異形パッドでの高さ基準用）
        let topY: CGFloat
        let bottomY: CGFloat
        /// 異形 Bezier 輪郭の内側四隅アンカー（水平スキャン線で輪郭内部に収めた点）
        let topLeft: CGPoint
        let topRight: CGPoint
        let bottomLeft: CGPoint
        let bottomRight: CGPoint
        /// 右下／左下アンカーの `y` 位置における輪郭内の有効ラベル幅（正規化幅）
        let bottomRightMaxWidth: CGFloat
        let bottomLeftMaxWidth: CGFloat

        init(inradius: CGFloat, segments: [Segment]) {
            self.inradius = inradius
            self.segments = segments
            let box = Self.computeBoundingBox(segments)
            self.boundingBox = box
            let centroid = Self.computeAreaCentroid(segments) ?? CGPoint(x: box.midX, y: box.midY)
            self.center = centroid
            let span = Self.computeVerticalSpan(segments, atX: centroid.x)
            self.topY = span?.top ?? box.minY
            self.bottomY = span?.bottom ?? box.maxY
            let corners = Self.computeInnerCorners(segments, boundingBox: box)
            self.topLeft = corners.topLeft
            self.topRight = corners.topRight
            self.bottomLeft = corners.bottomLeft
            self.bottomRight = corners.bottomRight
            self.bottomRightMaxWidth = corners.bottomRightMaxWidth
            self.bottomLeftMaxWidth = corners.bottomLeftMaxWidth
        }

        private static func xSpan(_ points: [CGPoint], atY y: CGFloat) -> (left: CGFloat, right: CGFloat)? {
            var hits: [CGFloat] = []
            for idx in 0..<max(0, points.count - 1) {
                let a = points[idx]
                let b = points[idx + 1]
                let dy = b.y - a.y
                guard abs(dy) > 1e-9 else { continue }
                let t = (y - a.y) / dy
                if t >= 0, t <= 1 {
                    hits.append(a.x + t * (b.x - a.x))
                }
            }
            guard let left = hits.min(), let right = hits.max(), right > left else { return nil }
            return (left, right)
        }

        /// 水平スキャン線で異形輪郭の内側四隅と右下／左下有効幅を算出する。
        /// 下端は「半文字＋枠線マージン分（`minBottomMargin = 0.016`）」浮かせる。
        private static func computeInnerCorners(
            _ segments: [Segment],
            boundingBox box: CGRect
        ) -> (
            topLeft: CGPoint, topRight: CGPoint,
            bottomLeft: CGPoint, bottomRight: CGPoint,
            bottomRightMaxWidth: CGFloat, bottomLeftMaxWidth: CGFloat
        ) {
            let points = flatten(segments, stepsPerCurve: 32)
            let h = box.height
            let xInset: CGFloat = 0.011
            let dy: CGFloat = 0.021
            let bottomPad: CGFloat = 0.008
            let minBottomMargin: CGFloat = 0.016
            let ybStart = box.minY + 0.45 * h
            let ybEnd = max(ybStart, box.maxY - minBottomMargin)
            let fallbackWidth = max(0.02, box.width - 2 * xInset)

            var bestBR = CGPoint(x: box.maxX - xInset, y: ybEnd)
            var bestBRScore = -CGFloat.greatestFiniteMagnitude
            var bestBRWidth = fallbackWidth
            var bestBL = CGPoint(x: box.minX + xInset, y: ybEnd)
            var bestBLScore = -CGFloat.greatestFiniteMagnitude
            var bestBLWidth = fallbackWidth
            var bestBRWide: (point: CGPoint, score: CGFloat, width: CGFloat)?
            var bestBLWide: (point: CGPoint, score: CGFloat, width: CGFloat)?
            var bestTL = CGPoint(x: box.minX + xInset, y: box.minY + xInset)
            var bestTLScore = -CGFloat.greatestFiniteMagnitude
            var bestTR = CGPoint(x: box.maxX - xInset, y: box.minY + xInset)
            var bestTRScore = -CGFloat.greatestFiniteMagnitude

            for step in 0...48 {
                let yb = ybStart + (ybEnd - ybStart) * CGFloat(step) / 48.0
                if let sLo = xSpan(points, atY: yb + bottomPad),
                   let s0 = xSpan(points, atY: yb),
                   let s1 = xSpan(points, atY: yb - dy) {
                    let xr = min(sLo.right, s0.right, s1.right) - xInset
                    let xl = max(sLo.left, s0.left, s1.left) + xInset
                    // ラベル文字高さ帯 `[yb - dy, yb]` の有効幅（下端コーナー曲線で右端を先に縛った値）
                    let textLeftForR = max(s0.left, s1.left) + xInset
                    let textRightForL = min(s0.right, s1.right) - xInset
                    if xr > textLeftForR {
                        let wR = xr - textLeftForR
                        let scoreR = xr + 1.4 * yb
                        if scoreR > bestBRScore {
                            bestBRScore = scoreR; bestBR = CGPoint(x: xr, y: yb); bestBRWidth = wR
                        }
                        if wR >= 0.055 && (bestBRWide == nil || scoreR > bestBRWide!.score) {
                            bestBRWide = (CGPoint(x: xr, y: yb), scoreR, wR)
                        }
                    }
                    if textRightForL > xl {
                        let wL = textRightForL - xl
                        let scoreL = (1 - xl) + 1.4 * yb
                        if scoreL > bestBLScore {
                            bestBLScore = scoreL; bestBL = CGPoint(x: xl, y: yb); bestBLWidth = wL
                        }
                        if wL >= 0.055 && (bestBLWide == nil || scoreL > bestBLWide!.score) {
                            bestBLWide = (CGPoint(x: xl, y: yb), scoreL, wL)
                        }
                    }
                }
                let yt = box.minY + (0.04 + 0.46 * CGFloat(step) / 48.0) * h
                if let s0 = xSpan(points, atY: yt), let s1 = xSpan(points, atY: yt + dy) {
                    let xl = max(s0.left, s1.left) + 0.008
                    let xr = min(s0.right, s1.right) - 0.008
                    if xr > xl {
                        let scoreL = (1 - xl) + 1.4 * (1 - yt)
                        if scoreL > bestTLScore { bestTLScore = scoreL; bestTL = CGPoint(x: xl, y: yt) }
                        let scoreR = xr + 1.4 * (1 - yt)
                        if scoreR > bestTRScore { bestTRScore = scoreR; bestTR = CGPoint(x: xr, y: yt) }
                    }
                }
            }
            if let wide = bestBRWide { bestBR = wide.point; bestBRWidth = wide.width }
            if let wide = bestBLWide { bestBL = wide.point; bestBLWidth = wide.width }
            return (bestTL, bestTR, bestBL, bestBR, bestBRWidth, bestBLWidth)
        }

        /// Bezier 輪郭を 256 分割ポリゴン化し、Green の定理で面積重心を厳密に算出する（誤差 < 1e-8）
        static func computeAreaCentroid(_ segments: [Segment]) -> CGPoint? {
            let points = flatten(segments, stepsPerCurve: 256)
            guard points.count >= 3 else { return nil }
            var doubleArea: CGFloat = 0
            var cxAcc: CGFloat = 0
            var cyAcc: CGFloat = 0
            for idx in 0..<(points.count - 1) {
                let p0 = points[idx]
                let p1 = points[idx + 1]
                let cross = p0.x * p1.y - p1.x * p0.y
                doubleArea += cross
                cxAcc += (p0.x + p1.x) * cross
                cyAcc += (p0.y + p1.y) * cross
            }
            guard abs(doubleArea) > 1e-12 else { return nil }
            return CGPoint(x: cxAcc / (3 * doubleArea), y: cyAcc / (3 * doubleArea))
        }

        private static func flatten(_ segments: [Segment], stepsPerCurve: Int) -> [CGPoint] {
            var points: [CGPoint] = []
            var current = CGPoint.zero
            var start = CGPoint.zero
            for segment in segments {
                switch segment {
                case let .m(px, py):
                    current = CGPoint(x: px, y: py)
                    start = current
                    points.append(current)
                case let .l(px, py):
                    current = CGPoint(x: px, y: py)
                    points.append(current)
                case let .c(x1, y1, x2, y2, px, py):
                    let p0 = current
                    for step in 1...stepsPerCurve {
                        let t = CGFloat(step) / CGFloat(stepsPerCurve)
                        let mt = 1 - t
                        let bx = mt * mt * mt * p0.x
                            + 3 * mt * mt * t * x1
                            + 3 * mt * t * t * x2
                            + t * t * t * px
                        let by = mt * mt * mt * p0.y
                            + 3 * mt * mt * t * y1
                            + 3 * mt * t * t * y2
                            + t * t * t * py
                        points.append(CGPoint(x: bx, y: by))
                    }
                    current = CGPoint(x: px, y: py)
                case .z:
                    if points.last != start { points.append(start) }
                    current = start
                }
            }
            return points
        }

        private static func computeVerticalSpan(_ segments: [Segment], atX x: CGFloat) -> (top: CGFloat, bottom: CGFloat)? {
            let points = flatten(segments, stepsPerCurve: 32)
            var hits: [CGFloat] = []
            for idx in 0..<max(0, points.count - 1) {
                let a = points[idx]
                let b = points[idx + 1]
                let dx = b.x - a.x
                guard abs(dx) > 1e-9 else { continue }
                let t = (x - a.x) / dx
                if t >= 0, t <= 1 {
                    hits.append(a.y + t * (b.y - a.y))
                }
            }
            guard let top = hits.min(), let bottom = hits.max(), bottom >= top else { return nil }
            return (top, bottom)
        }

        private static func computeBoundingBox(_ segments: [Segment]) -> CGRect {
            var minX = CGFloat.greatestFiniteMagnitude
            var minY = CGFloat.greatestFiniteMagnitude
            var maxX = -CGFloat.greatestFiniteMagnitude
            var maxY = -CGFloat.greatestFiniteMagnitude
            var current = CGPoint.zero

            func include(_ x: CGFloat, _ y: CGFloat) {
                minX = min(minX, x)
                minY = min(minY, y)
                maxX = max(maxX, x)
                maxY = max(maxY, y)
            }

            for segment in segments {
                switch segment {
                case let .m(x, y):
                    current = CGPoint(x: x, y: y)
                    include(x, y)
                case let .l(x, y):
                    current = CGPoint(x: x, y: y)
                    include(x, y)
                case let .c(x1, y1, x2, y2, x, y):
                    let p0 = current
                    // 3 次 Bezier 曲線を等間隔サンプルして厳密寄りの外接矩形を求める
                    for step in 1...16 {
                        let t = CGFloat(step) / 16
                        let mt = 1 - t
                        let bx = mt * mt * mt * p0.x
                            + 3 * mt * mt * t * x1
                            + 3 * mt * t * t * x2
                            + t * t * t * x
                        let by = mt * mt * mt * p0.y
                            + 3 * mt * mt * t * y1
                            + 3 * mt * t * t * y2
                            + t * t * t * y
                        include(bx, by)
                    }
                    current = CGPoint(x: x, y: y)
                case .z:
                    break
                }
            }
            guard minX <= maxX, minY <= maxY else { return .zero }
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
    }

    static let contours: [FgdpPadID: Contour] = [
        .a1: Contour(inradius: 0.0601, segments: [.m(0.0937, 0.1201), .l(0.0136, 0.1201), .c(0.0079, 0.1201, 0.0032, 0.1134, 0.0032, 0.1051), .l(0.0032, 0.0150), .c(0.0032, 0.0067, 0.0079, 0.0000, 0.0136, 0.0000), .l(0.0937, 0.0000), .c(0.0994, 0.0000, 0.1041, 0.0067, 0.1041, 0.0150), .l(0.1041, 0.1051), .c(0.1041, 0.1134, 0.0994, 0.1201, 0.0937, 0.1201), .z]),
        .a2: Contour(inradius: 0.0601, segments: [.m(0.2216, 0.1201), .l(0.1415, 0.1201), .c(0.1357, 0.1201, 0.1311, 0.1134, 0.1311, 0.1051), .l(0.1311, 0.0150), .c(0.1311, 0.0067, 0.1357, 0.0000, 0.1415, 0.0000), .l(0.2216, 0.0000), .c(0.2273, 0.0000, 0.2319, 0.0067, 0.2319, 0.0150), .l(0.2319, 0.1051), .c(0.2319, 0.1134, 0.2273, 0.1201, 0.2216, 0.1201), .z]),
        .a3: Contour(inradius: 0.0601, segments: [.m(0.3495, 0.1201), .l(0.2693, 0.1201), .c(0.2636, 0.1201, 0.2590, 0.1134, 0.2590, 0.1051), .l(0.2590, 0.0150), .c(0.2590, 0.0067, 0.2636, 0.0000, 0.2693, 0.0000), .l(0.3495, 0.0000), .c(0.3552, 0.0000, 0.3598, 0.0067, 0.3598, 0.0150), .l(0.3598, 0.1051), .c(0.3598, 0.1134, 0.3552, 0.1201, 0.3495, 0.1201), .z]),
        .a4: Contour(inradius: 0.0601, segments: [.m(0.4773, 0.1201), .l(0.3972, 0.1201), .c(0.3915, 0.1201, 0.3869, 0.1134, 0.3869, 0.1051), .l(0.3869, 0.0150), .c(0.3869, 0.0067, 0.3915, 0.0000, 0.3972, 0.0000), .l(0.4773, 0.0000), .c(0.4831, 0.0000, 0.4877, 0.0067, 0.4877, 0.0150), .l(0.4877, 0.1051), .c(0.4877, 0.1134, 0.4831, 0.1201, 0.4773, 0.1201), .z]),
        .a5: Contour(inradius: 0.0601, segments: [.m(0.6052, 0.1201), .l(0.5251, 0.1201), .c(0.5194, 0.1201, 0.5147, 0.1134, 0.5147, 0.1051), .l(0.5147, 0.0150), .c(0.5147, 0.0067, 0.5194, 0.0000, 0.5251, 0.0000), .l(0.6052, 0.0000), .c(0.6109, 0.0000, 0.6156, 0.0067, 0.6156, 0.0150), .l(0.6156, 0.1051), .c(0.6156, 0.1134, 0.6109, 0.1201, 0.6052, 0.1201), .z]),
        .a6: Contour(inradius: 0.0601, segments: [.m(0.7331, 0.1201), .l(0.6530, 0.1201), .c(0.6473, 0.1201, 0.6426, 0.1134, 0.6426, 0.1051), .l(0.6426, 0.0150), .c(0.6426, 0.0067, 0.6473, 0.0000, 0.6530, 0.0000), .l(0.7331, 0.0000), .c(0.7388, 0.0000, 0.7434, 0.0067, 0.7434, 0.0150), .l(0.7434, 0.1051), .c(0.7434, 0.1134, 0.7388, 0.1201, 0.7331, 0.1201), .z]),
        .a7: Contour(inradius: 0.0601, segments: [.m(0.8610, 0.1201), .l(0.7809, 0.1201), .c(0.7751, 0.1201, 0.7705, 0.1134, 0.7705, 0.1051), .l(0.7705, 0.0150), .c(0.7705, 0.0067, 0.7751, 0.0000, 0.7809, 0.0000), .l(0.8610, 0.0000), .c(0.8667, 0.0000, 0.8713, 0.0067, 0.8713, 0.0150), .l(0.8713, 0.1051), .c(0.8713, 0.1134, 0.8667, 0.1201, 0.8610, 0.1201), .z]),
        .a8: Contour(inradius: 0.0601, segments: [.m(0.9888, 0.1201), .l(0.9087, 0.1201), .c(0.9030, 0.1201, 0.8984, 0.1134, 0.8984, 0.1051), .l(0.8984, 0.0150), .c(0.8984, 0.0067, 0.9030, 0.0000, 0.9087, 0.0000), .l(0.9888, 0.0000), .c(0.9946, 0.0000, 0.9992, 0.0067, 0.9992, 0.0150), .l(0.9992, 0.1051), .c(0.9992, 0.1134, 0.9946, 0.1201, 0.9888, 0.1201), .z]),
        .c1: Contour(inradius: 0.0707, segments: [.m(0.0186, 0.1895), .c(0.0083, 0.1895, 0.0000, 0.2016, 0.0000, 0.2166), .l(0.0000, 0.2821), .c(0.0000, 0.2963, 0.0068, 0.3086, 0.0163, 0.3115), .c(0.0644, 0.3264, 0.1129, 0.3390, 0.1616, 0.3495), .c(0.1714, 0.3516, 0.1807, 0.3420, 0.1826, 0.3279), .l(0.1970, 0.2218), .c(0.1992, 0.2051, 0.1904, 0.1895, 0.1787, 0.1895), .l(0.0186, 0.1895), .z]),
        .h1: Contour(inradius: 0.0910, segments: [.m(0.2232, 0.2122), .l(0.2069, 0.3327), .c(0.2050, 0.3463, 0.2115, 0.3594, 0.2211, 0.3611), .c(0.2702, 0.3698, 0.3196, 0.3762, 0.3693, 0.3803), .c(0.3784, 0.3810, 0.3862, 0.3710, 0.3868, 0.3579), .l(0.3930, 0.2216), .c(0.3938, 0.2043, 0.3843, 0.1896, 0.3724, 0.1896), .l(0.2421, 0.1896), .c(0.2329, 0.1896, 0.2249, 0.1990, 0.2232, 0.2122), .z]),
        .h2: Contour(inradius: 0.0966, segments: [.m(0.4180, 0.2174), .l(0.4109, 0.3583), .c(0.4102, 0.3718, 0.4175, 0.3836, 0.4269, 0.3840), .c(0.4513, 0.3851, 0.4759, 0.3857, 0.5005, 0.3857), .c(0.5254, 0.3857, 0.5503, 0.3851, 0.5751, 0.3840), .c(0.5845, 0.3835, 0.5917, 0.3719, 0.5911, 0.3584), .l(0.5850, 0.2177), .c(0.5843, 0.2019, 0.5752, 0.1896, 0.5643, 0.1896), .l(0.4387, 0.1896), .c(0.4278, 0.1896, 0.4188, 0.2017, 0.4180, 0.2174), .z]),
        .h3: Contour(inradius: 0.0910, segments: [.m(0.7915, 0.3330), .l(0.7747, 0.2121), .c(0.7729, 0.1990, 0.7650, 0.1896, 0.7558, 0.1896), .l(0.6292, 0.1896), .c(0.6173, 0.1896, 0.6078, 0.2042, 0.6086, 0.2215), .l(0.6169, 0.3578), .c(0.6174, 0.3709, 0.6252, 0.3810, 0.6343, 0.3803), .c(0.6831, 0.3762, 0.7291, 0.3700, 0.7773, 0.3615), .c(0.7869, 0.3599, 0.7934, 0.3467, 0.7915, 0.3330), .z]),
        .c2: Contour(inradius: 0.0707, segments: [.m(0.9837, 0.3118), .c(0.9932, 0.3089, 1.0000, 0.2966, 1.0000, 0.2824), .l(1.0000, 0.2166), .c(1.0000, 0.2016, 0.9916, 0.1896, 0.9814, 0.1896), .l(0.8215, 0.1896), .c(0.8098, 0.1896, 0.8010, 0.2051, 0.8032, 0.2218), .l(0.8176, 0.3281), .c(0.8195, 0.3422, 0.8287, 0.3517, 0.8386, 0.3496), .c(0.8872, 0.3392, 0.9356, 0.3266, 0.9837, 0.3118), .z]),
        .r1: Contour(inradius: 0.0825, segments: [.m(0.0233, 0.3464), .c(0.0113, 0.3428, 0.0000, 0.3561, 0.0000, 0.3739), .l(0.0000, 0.4889), .c(0.0000, 0.5021, 0.0063, 0.5136, 0.0153, 0.5164), .c(0.0554, 0.5288, 0.0958, 0.5396, 0.1363, 0.5490), .c(0.1451, 0.5510, 0.1535, 0.5425, 0.1552, 0.5299), .l(0.1709, 0.4139), .c(0.1730, 0.3983, 0.1658, 0.3832, 0.1549, 0.3808), .c(0.1108, 0.3712, 0.0669, 0.3597, 0.0233, 0.3464), .z]),
        .s1: Contour(inradius: 0.0771, segments: [.m(0.5005, 0.4185), .c(0.4054, 0.4185, 0.3113, 0.4100, 0.2182, 0.3934), .c(0.2074, 0.3915, 0.1975, 0.4020, 0.1954, 0.4175), .l(0.1798, 0.5328), .c(0.1780, 0.5463, 0.1844, 0.5594, 0.1938, 0.5612), .c(0.2949, 0.5808, 0.3971, 0.5909, 0.5005, 0.5909), .c(0.6032, 0.5909, 0.7049, 0.5809, 0.8053, 0.5616), .c(0.8148, 0.5597, 0.8212, 0.5466, 0.8193, 0.5330), .l(0.8033, 0.4177), .c(0.8012, 0.4024, 0.7913, 0.3919, 0.7806, 0.3938), .c(0.6882, 0.4101, 0.5948, 0.4185, 0.5005, 0.4185), .z]),
        .r2: Contour(inradius: 0.0825, segments: [.m(0.9847, 0.5166), .c(0.9937, 0.5139, 1.0000, 0.5024, 1.0000, 0.4892), .l(1.0000, 0.3741), .c(1.0000, 0.3564, 0.9887, 0.3431, 0.9767, 0.3467), .c(0.9332, 0.3599, 0.8893, 0.3714, 0.8453, 0.3810), .c(0.8344, 0.3834, 0.8271, 0.3985, 0.8292, 0.4141), .l(0.8449, 0.5301), .c(0.8466, 0.5427, 0.8550, 0.5512, 0.8637, 0.5492), .c(0.9043, 0.5399, 0.9446, 0.5290, 0.9847, 0.5166), .z]),
        .t1: Contour(inradius: 0.0741, segments: [.m(0.0250, 0.5511), .c(0.0121, 0.5471, 0.0000, 0.5614, 0.0000, 0.5804), .l(0.0000, 0.6757), .c(0.0000, 0.6896, 0.0066, 0.7017, 0.0159, 0.7049), .c(0.0447, 0.7148, 0.0751, 0.7240, 0.1069, 0.7323), .c(0.1180, 0.7352, 0.1287, 0.7247, 0.1309, 0.7086), .l(0.1437, 0.6141), .c(0.1460, 0.5975, 0.1384, 0.5815, 0.1268, 0.5787), .c(0.0927, 0.5706, 0.0588, 0.5614, 0.0250, 0.5511), .z]),
        .t2: Contour(inradius: 0.0665, segments: [.m(0.1688, 0.6141), .l(0.1551, 0.7155), .c(0.1531, 0.7307, 0.1602, 0.7452, 0.1707, 0.7474), .c(0.1897, 0.7515, 0.2091, 0.7552, 0.2288, 0.7586), .c(0.2391, 0.7603, 0.2483, 0.7498, 0.2496, 0.7349), .l(0.2581, 0.6319), .c(0.2593, 0.6171, 0.2520, 0.6036, 0.2417, 0.6019), .c(0.2243, 0.5990, 0.2070, 0.5959, 0.1897, 0.5925), .c(0.1799, 0.5906, 0.1707, 0.6000, 0.1688, 0.6141), .z]),
        .t3: Contour(inradius: 0.0664, segments: [.m(0.3541, 0.6164), .c(0.3373, 0.6148, 0.3205, 0.6130, 0.3037, 0.6109), .c(0.2938, 0.6096, 0.2850, 0.6200, 0.2837, 0.6343), .l(0.2743, 0.7375), .c(0.2729, 0.7528, 0.2806, 0.7666, 0.2911, 0.7680), .c(0.3101, 0.7705, 0.3294, 0.7726, 0.3489, 0.7745), .c(0.3592, 0.7754, 0.3681, 0.7642, 0.3687, 0.7493), .l(0.3734, 0.6484), .c(0.3742, 0.6318, 0.3655, 0.6175, 0.3541, 0.6164), .z]),
        .s2: Contour(inradius: 0.0789, segments: [.m(0.5031, 0.6234), .c(0.4745, 0.6234, 0.4461, 0.6226, 0.4177, 0.6211), .c(0.4066, 0.6205, 0.3971, 0.6328, 0.3963, 0.6489), .l(0.3912, 0.7500), .c(0.3905, 0.7653, 0.3986, 0.7784, 0.4092, 0.7790), .c(0.4384, 0.7806, 0.4681, 0.7815, 0.4982, 0.7815), .c(0.5293, 0.7815, 0.5600, 0.7805, 0.5901, 0.7788), .c(0.6006, 0.7782, 0.6087, 0.7653, 0.6080, 0.7501), .l(0.6037, 0.6495), .c(0.6030, 0.6334, 0.5936, 0.6209, 0.5824, 0.6214), .c(0.5560, 0.6227, 0.5296, 0.6234, 0.5031, 0.6234), .z]),
        .t4: Contour(inradius: 0.0664, segments: [.m(0.6270, 0.6488), .l(0.6313, 0.7489), .c(0.6320, 0.7638, 0.6409, 0.7751, 0.6512, 0.7742), .c(0.6711, 0.7722, 0.6907, 0.7700, 0.7101, 0.7674), .c(0.7206, 0.7660, 0.7283, 0.7522, 0.7269, 0.7369), .l(0.7177, 0.6349), .c(0.7164, 0.6205, 0.7075, 0.6103, 0.6975, 0.6115), .c(0.6805, 0.6136, 0.6634, 0.6154, 0.6463, 0.6170), .c(0.6349, 0.6180, 0.6263, 0.6323, 0.6270, 0.6488), .z]),
        .t5: Contour(inradius: 0.0665, segments: [.m(0.8446, 0.7147), .l(0.8307, 0.6151), .c(0.8288, 0.6012, 0.8197, 0.5918, 0.8100, 0.5937), .c(0.7930, 0.5970, 0.7760, 0.6000, 0.7590, 0.6028), .c(0.7487, 0.6044, 0.7414, 0.6179, 0.7426, 0.6328), .l(0.7509, 0.7343), .c(0.7521, 0.7491, 0.7614, 0.7597, 0.7717, 0.7579), .c(0.7912, 0.7545, 0.8103, 0.7508, 0.8290, 0.7468), .c(0.8396, 0.7445, 0.8467, 0.7299, 0.8446, 0.7147), .z]),
        .t6: Contour(inradius: 0.0741, segments: [.m(0.9841, 0.7037), .c(0.9935, 0.7005, 1.0000, 0.6884, 1.0000, 0.6745), .l(1.0000, 0.5823), .c(1.0000, 0.5632, 0.9879, 0.5490, 0.9751, 0.5529), .c(0.9414, 0.5630, 0.9075, 0.5721, 0.8734, 0.5801), .c(0.8619, 0.5828, 0.8542, 0.5989, 0.8565, 0.6155), .l(0.8690, 0.7077), .c(0.8711, 0.7238, 0.8819, 0.7344, 0.8930, 0.7314), .c(0.9249, 0.7230, 0.9553, 0.7137, 0.9841, 0.7037), .z]),
        .m1: Contour(inradius: 0.0768, segments: [.m(0.0230, 0.7402), .c(0.0113, 0.7362, 0.0000, 0.7490, 0.0000, 0.7664), .l(0.0000, 0.9730), .c(0.0000, 0.9879, 0.0084, 1.0000, 0.0186, 1.0000), .l(0.0800, 1.0000), .c(0.0866, 1.0000, 0.0923, 0.9932, 0.0936, 0.9838), .l(0.1190, 0.7966), .c(0.1210, 0.7818, 0.1143, 0.7675, 0.1040, 0.7648), .c(0.0759, 0.7574, 0.0488, 0.7492, 0.0230, 0.7402), .z]),
        .k: Contour(inradius: 0.0882, segments: [.m(0.4982, 0.8130), .c(0.3790, 0.8130, 0.2659, 0.8009, 0.1646, 0.7792), .c(0.1547, 0.7771, 0.1455, 0.7866, 0.1436, 0.8007), .l(0.1209, 0.9690), .c(0.1187, 0.9850, 0.1272, 1.0000, 0.1385, 1.0000), .l(0.8623, 1.0000), .c(0.8736, 1.0000, 0.8821, 0.9849, 0.8799, 0.9688), .l(0.8564, 0.7998), .c(0.8544, 0.7858, 0.8452, 0.7763, 0.8354, 0.7785), .c(0.7332, 0.8006, 0.6189, 0.8130, 0.4982, 0.8130), .z]),
        .m2: Contour(inradius: 0.0768, segments: [.m(0.9814, 1.0000), .c(0.9916, 1.0000, 1.0000, 0.9879, 1.0000, 0.9730), .l(1.0000, 0.7653), .c(1.0000, 0.7478, 0.9887, 0.7349, 0.9770, 0.7390), .c(0.9512, 0.7481, 0.9240, 0.7564, 0.8958, 0.7639), .c(0.8856, 0.7666, 0.8789, 0.7809, 0.8809, 0.7957), .l(0.9063, 0.9838), .c(0.9076, 0.9932, 0.9133, 1.0000, 0.9199, 1.0000), .l(0.9814, 1.0000), .z]),
    ]

    static func contour(for pad: FgdpPadID) -> Contour {
        contours[pad]!
    }

    /// 盤面 `rect` 内の正規化 Bezier パス（`mirrored == true` は下部 18 パッドのみ水平反転）
    static func path(for pad: FgdpPadID, in rect: CGRect, mirrored: Bool = false) -> Path {
        let contour = contour(for: pad)
        let flip = mirrored && !pad.isTopRow
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(
                x: rect.minX + (flip ? 1 - x : x) * rect.width,
                y: rect.minY + y * rect.height
            )
        }
        var path = Path()
        for segment in contour.segments {
            switch segment {
            case let .m(x, y):
                path.move(to: point(x, y))
            case let .l(x, y):
                path.addLine(to: point(x, y))
            case let .c(x1, y1, x2, y2, x, y):
                path.addCurve(to: point(x, y), control1: point(x1, y1), control2: point(x2, y2))
            case .z:
                path.closeSubpath()
            }
        }
        return path
    }

    /// パッドの正規化外接矩形（`mirrored == true` は下部 18 パッドのみ水平反転）
    static func normalizedBounds(for pad: FgdpPadID, mirrored: Bool = false) -> CGRect {
        let box = contour(for: pad).boundingBox
        let flip = mirrored && !pad.isTopRow
        guard flip else { return box }
        return CGRect(x: 1 - box.maxX, y: box.minY, width: box.width, height: box.height)
    }

    /// 盤面 `rect` 内のパッド外接矩形
    static func bounds(for pad: FgdpPadID, in rect: CGRect, mirrored: Bool = false) -> CGRect {
        let box = normalizedBounds(for: pad, mirrored: mirrored)
        return CGRect(
            x: rect.minX + box.minX * rect.width,
            y: rect.minY + box.minY * rect.height,
            width: box.width * rect.width,
            height: box.height * rect.height
        )
    }

    /// パッドの面積重心（正規化 `[0, 1]`）
    static func normalizedCenter(for pad: FgdpPadID, mirrored: Bool = false) -> CGPoint {
        let center = contour(for: pad).center
        let flip = mirrored && !pad.isTopRow
        return CGPoint(x: flip ? 1 - center.x : center.x, y: center.y)
    }

    /// 盤面 `rect` 内の面積重心
    static func center(for pad: FgdpPadID, in rect: CGRect, mirrored: Bool = false) -> CGPoint {
        let center = normalizedCenter(for: pad, mirrored: mirrored)
        return CGPoint(x: rect.minX + center.x * rect.width, y: rect.minY + center.y * rect.height)
    }

    /// 盤面 `rect` 内の内側右下隅アンカー（`mirrored == true` は下部 18 パッドで `bottomLeft` を反転）
    static func bottomRightAnchor(for pad: FgdpPadID, in rect: CGRect, mirrored: Bool = false) -> CGPoint {
        let contour = contour(for: pad)
        let flip = mirrored && !pad.isTopRow
        let normalized = flip
            ? CGPoint(x: 1 - contour.bottomLeft.x, y: contour.bottomLeft.y)
            : contour.bottomRight
        return CGPoint(x: rect.minX + normalized.x * rect.width, y: rect.minY + normalized.y * rect.height)
    }

    /// 盤面 `rect` 内の右下隅ラベル有効幅（`mirrored == true` は下部 18 パッドで `bottomLeftMaxWidth` を返す）
    static func bottomRightMaxWidth(for pad: FgdpPadID, in rect: CGRect, mirrored: Bool = false) -> CGFloat {
        let contour = contour(for: pad)
        let flip = mirrored && !pad.isTopRow
        return (flip ? contour.bottomLeftMaxWidth : contour.bottomRightMaxWidth) * rect.width
    }

    /// 盤面 `rect` 内の内側左上隅アンカー（`mirrored == true` は下部 18 パッドで `topRight` を反転）
    static func topLeftAnchor(for pad: FgdpPadID, in rect: CGRect, mirrored: Bool = false) -> CGPoint {
        let contour = contour(for: pad)
        let flip = mirrored && !pad.isTopRow
        let normalized = flip
            ? CGPoint(x: 1 - contour.topRight.x, y: contour.topRight.y)
            : contour.topLeft
        return CGPoint(x: rect.minX + normalized.x * rect.width, y: rect.minY + normalized.y * rect.height)
    }

    /// 盤面 `rect` 内の `center.x` における実際の上縁 Y / 下縁 Y
    static func verticalSpan(for pad: FgdpPadID, in rect: CGRect) -> (top: CGFloat, bottom: CGFloat) {
        let contour = contour(for: pad)
        return (
            top: rect.minY + contour.topY * rect.height,
            bottom: rect.minY + contour.bottomY * rect.height
        )
    }

    /// 盤面 `rect` 内の内接円半径（高さ基準の等方単位）
    static func inradius(for pad: FgdpPadID, in rect: CGRect) -> CGFloat {
        contour(for: pad).inradius * rect.height
    }

    /// `size` 内に `aspectRatio` を保って中央に収まる盤面矩形
    static func fittedRect(in size: CGSize) -> CGRect {
        var width = size.width
        var height = width / aspectRatio
        if height > size.height {
            height = size.height
            width = height * aspectRatio
        }
        return CGRect(
            x: (size.width - width) / 2,
            y: (size.height - height) / 2,
            width: width,
            height: height
        )
    }
}
