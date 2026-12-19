//! **データセンター職人の直交ハーネス配線**（design/20 §3、`mem_1CiBZiYewqxNkZtdaaQYcv`）。
//!
//! 列と列のあいだの縦ダクト（Trunk Duct）で、各ケーブルに独立した縦レーン X を決める純粋層。
//! 斜めの線・自由 Bezier は描かない — 水平 → 半径 6pt の円弧ベンド → 縦 → 円弧 → 水平だけで結ぶ。
//!
//! ## レーン割当（nested-bracket `(( ))` + Left-Edge パッキング）
//!
//! 同じ向きに曲がるケーブル同士は、**後から曲がり始める（入口が手前の）ものほど外側**に置くと
//! 括弧が入れ子になり、交差が生まれない:
//!
//! - 下りケーブル: 入口 Y が下のものほど左のレーン（`( ( ) )` の内側が右）
//! - 上りケーブル: 入口 Y が上のものほど左のレーン
//!
//! この全順序でケーブルを 1 本ずつ置き、Y 区間が重なる既設ケーブルの最大レーン + 1 を割り当てる
//! （Left-Edge 法 — 重ならないケーブルは同じレーンを再利用してダクトを細く保つ）。
//! 区間が重なる 2 本は必ず別レーン = 水平距離 `lanePitch`（6pt）以上。
//!
//! ⚠️ 入口と出口の上下関係が逆転した同方向の 2 本（`a1 < b1 < b2 < a2`）は、どのレーンに置いても
//! 1 回交差する（位相的に避けられない）。これは `isForcedCrossing` で判定でき、レイアウト側が
//! ポート整列と Bus の縦順（重心）でそもそも生まれにくくする。

import CoreGraphics
import Foundation

enum FlowCableRouter {
    /// 平行する縦レーンのピッチ（mako 図面: 6pt）
    static let lanePitch: CGFloat = 6
    /// 曲げ半径（`CGPath.addArc(tangent1End:tangent2End:radius:)`）
    static let bendRadius: CGFloat = 6
    /// ダクトの左右の余白（ここで水平からベンドに入る）
    static let ductMargin: CGFloat = 12
    /// レーンが 0〜1 本でも空けるダクト幅
    static let minDuctWidth: CGFloat = 32

    /// 1 本のケーブルがダクト内で曲がる要求（入口 Y → 出口 Y）
    struct LaneRequest: Equatable, Sendable {
        let id: ComposeCableID
        let entryY: CGFloat
        let exitY: CGFloat

        var direction: ComposeDuctPassage.Direction {
            if abs(exitY - entryY) < 1e-6 { return .straight }
            return exitY > entryY ? .down : .up
        }
        var minY: CGFloat { min(entryY, exitY) }
        var maxY: CGFloat { max(entryY, exitY) }
    }

    /// レーンを割り当てる。直進（入口 = 出口）のケーブルはレーンを持たない
    static func assignLanes(_ requests: [LaneRequest]) -> (lanes: [ComposeCableID: Int], laneCount: Int) {
        let turning = requests.filter { $0.direction != .straight }
        let ordered = turning.sorted(by: laneOrder)
        var placed: [(request: LaneRequest, lane: Int)] = []
        var lanes: [ComposeCableID: Int] = [:]
        for request in ordered {
            var lane = 0
            for other in placed where overlaps(request, other.request) {
                lane = max(lane, other.lane + 1)
            }
            placed.append((request, lane))
            lanes[request.id] = lane
        }
        let count = (placed.map(\.lane).max() ?? -1) + 1
        return (lanes, count)
    }

    /// 左 → 右の全順序（下りが先、上りが後。各群は括弧が入れ子になる順）
    private static func laneOrder(_ a: LaneRequest, _ b: LaneRequest) -> Bool {
        let da = a.direction, db = b.direction
        if da != db { return da == .down }
        if a.entryY != b.entryY {
            return da == .down ? a.entryY > b.entryY : a.entryY < b.entryY
        }
        if a.exitY != b.exitY {
            return da == .down ? a.exitY < b.exitY : a.exitY > b.exitY
        }
        return a.id.raw < b.id.raw
    }

    /// Y 区間が重なる（端点の接触も重なりとみなす — 6pt を必ず空ける側に倒す）
    private static func overlaps(_ a: LaneRequest, _ b: LaneRequest) -> Bool {
        min(a.maxY, b.maxY) - max(a.minY, b.minY) >= -1e-6
    }

    static func ductWidth(laneCount: Int) -> CGFloat {
        guard laneCount > 0 else { return minDuctWidth }
        return max(minDuctWidth, ductMargin * 2 + CGFloat(laneCount - 1) * lanePitch)
    }

    static func laneX(ductMinX: CGFloat, lane: Int) -> CGFloat {
        ductMinX + ductMargin + CGFloat(lane) * lanePitch
    }

    /// 同方向で入口と出口の上下が逆転した 2 本（入れ子反転）— どう置いても 1 回は交差する
    static func isForcedCrossing(_ p: ComposeDuctPassage, _ q: ComposeDuctPassage) -> Bool {
        guard p.direction == q.direction, p.direction != .straight else { return false }
        return (p.entryY < q.entryY) != (p.exitY < q.exitY)
    }

    // MARK: - 描画幾何（円弧ベンド付きの直交パス）

    /// 角の半径。短い区間では半分まで縮める（隣の角とぶつけない）
    static func cornerRadius(previous: CGFloat, next: CGFloat) -> CGFloat {
        max(0, min(bendRadius, previous / 2, next / 2))
    }

    /// 直交折れ線 → 円弧ベンド付きのパス（`Canvas` がそのまま stroke する）
    static func path(for points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 2 else {
            if let last = points.last, points.count == 2 { path.addLine(to: last) }
            return path
        }
        for i in 1..<(points.count - 1) {
            let prev = points[i - 1], corner = points[i], next = points[i + 1]
            let r = cornerRadius(previous: distance(prev, corner), next: distance(corner, next))
            if r > 0.01 {
                path.addArc(tangent1End: corner, tangent2End: next, radius: r)
            } else {
                path.addLine(to: corner)
            }
        }
        path.addLine(to: points[points.count - 1])
        return path
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(b.x - a.x, b.y - a.y)
    }
}
