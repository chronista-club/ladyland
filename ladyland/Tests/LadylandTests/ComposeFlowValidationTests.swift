// mem_1CiBaMXghJvwMPw4sFv6Qc — Step 2: Compose 演者コンテナ Node Flow × 職人直交配線 FlowCableRouter
//
// 幾何不変条件（design/20 §4）を、現実的な DAG × 出口アンカー 3 値 × 選択演者の全組み合わせで機械検証する。
// ⚠️ 検査は `ComposeFlowLayout` の内部モデルではなく、実際に描かれる **折れ線（cable.points）とカード矩形** に対して行う。
import CoreGraphics
import Foundation
import Testing
@testable import Ladyland

// MARK: - 現実的な DAG フィクスチャ

private enum Fixture {
    static func ids(_ count: Int) -> [UUID] { (0..<count).map { _ in UUID() } }

    static func performer(
        _ key: ComposePerformerKey, _ title: String,
        midi: Int = 0, instrument: Bool = true, fx: Int = 0,
        output: AudioOutputTarget = .master, sends: [Int] = []
    ) -> ComposePerformerInput {
        var modules: [ComposeModuleInput] = []
        for i in 0..<midi { modules.append(.init(id: UUID(), kind: .midiFX, title: "\(title) MIDI \(i + 1)")) }
        if instrument { modules.append(.init(id: UUID(), kind: .instrument, title: "\(title) Inst")) }
        for i in 0..<fx { modules.append(.init(id: UUID(), kind: .audioFX, title: "\(title) FX \(i + 1)")) }
        return ComposePerformerInput(key: key, title: title, output: output, sendBuses: sends, modules: modules)
    }

    static func bus(_ index: Int, fx: Int = 0, output: AudioOutputTarget = .master, sends: [Int] = []) -> ComposeBusInput {
        ComposeBusInput(
            index: index, title: "Bus \(index + 1)", output: output, sendBuses: sends,
            modules: (0..<fx).map { .init(id: UUID(), kind: .audioFX, title: "B\(index + 1) FX \($0 + 1)") })
    }

    static func emptyBuses() -> [ComposeBusInput] { (0..<8).map { bus($0) } }

    /// 名前付き DAG（演者・Bus の構成）。選択演者とアンカーは組み合わせ側で回す
    struct DAG {
        let name: String
        let performers: [ComposePerformerInput]
        let buses: [ComposeBusInput]
        var selectedBus: Int? = nil
    }

    static var dags: [DAG] {
        var list: [DAG] = []

        // 1. 全員 Master 直結（Bus なし — 最小構成）
        list.append(DAG(
            name: "all-direct",
            performers: [
                performer(.track(0), "Guitar", fx: 2),
                performer(.track(1), "Bass", fx: 1),
                performer(.track(2), "Kbd", midi: 1, fx: 2),
                performer(.drum, "Drum", fx: 1),
            ],
            buses: emptyBuses()))

        // 2. 複数演者の Bus 合流（Bus 1 に 3 人、Bus 2 に 1 人）+ 1 人は Bus 素通しで Master 直結
        var merge = emptyBuses()
        merge[0] = bus(0, fx: 2)
        merge[1] = bus(1, fx: 1)
        list.append(DAG(
            name: "bus-merge-with-bypass",
            performers: [
                performer(.track(0), "Guitar", fx: 2, output: .master),
                performer(.track(1), "Bass", fx: 1, output: .bus(0)),
                performer(.track(2), "Kbd", midi: 2, fx: 2, output: .bus(0)),
                performer(.track(3), "Synth", output: .bus(1)),
                performer(.drum, "Drum", fx: 3, output: .bus(0)),
            ],
            buses: merge))

        // 3. Aux Send 併用（全員 Space Bus へ Send、出力は Master / Glue Bus 混在）
        var aux = emptyBuses()
        aux[0] = bus(0, fx: 1)  // Space（リバーブ）
        aux[1] = bus(1, fx: 1)  // Glue
        list.append(DAG(
            name: "aux-sends",
            performers: [
                performer(.track(0), "Guitar", fx: 1, output: .master, sends: [0]),
                performer(.track(1), "Bass", output: .bus(1), sends: [0]),
                performer(.track(2), "Kbd", midi: 1, fx: 1, output: .bus(1), sends: [0]),
                performer(.track(5), "Pad", output: .master, sends: [0]),
                performer(.drum, "Drum", fx: 2, output: .bus(1), sends: [0]),
            ],
            buses: aux))

        // 4. Bus → Bus の 2 段（Bus 1 → Bus 3 → Master、Bus 2 → Master、Bus 4 は FX だけ積んだ空き Bus）
        //    + Bus 素通しで Master 直結する演者を上・中・下に散らす
        var chain = emptyBuses()
        chain[0] = bus(0, fx: 1, output: .bus(2))
        chain[1] = bus(1, fx: 2, output: .master, sends: [2])
        chain[2] = bus(2, fx: 1, output: .master)
        chain[3] = bus(3, fx: 1)
        list.append(DAG(
            name: "bus-chain-two-levels",
            performers: [
                performer(.track(0), "Lead", fx: 1, output: .master),
                performer(.track(1), "Bass", output: .bus(0)),
                performer(.track(2), "Kbd", midi: 1, fx: 1, output: .bus(1), sends: [0]),
                performer(.track(3), "Vox", fx: 2, output: .master, sends: [1]),
                performer(.track(4), "Perc", output: .bus(2)),
                performer(.drum, "Drum", fx: 1, output: .master),
            ],
            buses: chain,
            selectedBus: 1))

        // 5. 交差を誘う並び（上の演者ほど下の Bus へ、下の演者ほど上の Bus へ）
        var cross = emptyBuses()
        cross[0] = bus(0, fx: 1)
        cross[1] = bus(1, fx: 1)
        cross[2] = bus(2, fx: 1)
        list.append(DAG(
            name: "inverted-fan",
            performers: [
                performer(.track(0), "A", output: .bus(2)),
                performer(.track(1), "B", output: .bus(1), sends: [2]),
                performer(.track(2), "C", output: .bus(0), sends: [1]),
                performer(.track(3), "D", output: .master, sends: [0]),
            ],
            buses: cross,
            selectedBus: 2))
        // 6. 端: 演者 0 人（+ Track だけ）
        list.append(DAG(name: "empty", performers: [], buses: emptyBuses()))

        // 7. 端: Bus 8 本の直列チェーン + 後段すべてへの Send
        var chained = emptyBuses()
        for i in 0..<8 {
            chained[i] = bus(i, fx: 1, output: i < 7 ? .bus(i + 1) : .master,
                             sends: i < 6 ? Array((i + 2)..<8) : [])
        }
        list.append(DAG(
            name: "eight-bus-chain",
            performers: [
                performer(.track(0), "Lead", output: .bus(0)),
                performer(.track(1), "Bass", output: .master, sends: [3]),
                performer(.drum, "Drum", output: .bus(4)),
            ],
            buses: chained))

        // 8. 端: 65 人（Track 64 + Drum）の出力・Send 混在
        var crowd = emptyBuses()
        crowd[0] = bus(0, fx: 1)
        crowd[1] = bus(1, fx: 1)
        let many = (0..<64).map { i in
            performer(.track(i), "T\(i + 1)", output: i % 3 == 0 ? .master : .bus(i % 2), sends: i % 5 == 0 ? [1] : [])
        } + [performer(.drum, "Drum", output: .bus(0))]
        list.append(DAG(name: "sixty-five-performers", performers: many, buses: crowd))

        // 9. 端: 不正データ（Bus の閉路・自己参照・範囲外 index）— 落ちずに描けること
        var bad = emptyBuses()
        bad[0] = bus(0, fx: 1, output: .bus(1))
        bad[1] = bus(1, fx: 1, output: .bus(0), sends: [1, 42])
        bad[2] = bus(2, output: .bus(99))
        list.append(DAG(
            name: "corrupt-cycles",
            performers: [
                performer(.track(0), "A", output: .bus(0)),
                performer(.track(1), "B", output: .bus(2), sends: [-1, 9]),
            ],
            buses: bad))
        return list
    }

    /// DAG × アンカー × 選択演者（各演者 + 未選択）の全組み合わせ
    static func allInputs(knobElevated: Bool = false) -> [(label: String, input: ComposeFlowInput)] {
        var result: [(String, ComposeFlowInput)] = []
        for dag in dags {
            let keys = dag.performers.map(\.key)
            let selections: [ComposePerformerKey?] = (keys.count > 8 ? [keys[0], keys[keys.count / 2], keys[keys.count - 1]] : keys) + [nil]
            for anchor in ComposeDestinationAnchor.allCases {
                for selected in selections {
                    let elevated: Set<UUID> = knobElevated
                        ? Set(dag.performers.flatMap(\.modules).prefix(3).map(\.id))
                        : []
                    let input = ComposeFlowInput(
                        performers: dag.performers,
                        buses: dag.buses,
                        masterTitle: "Master",
                        selectedPerformer: selected,
                        selectedBus: dag.selectedBus,
                        anchor: anchor,
                        showsAddTrack: true,
                        knobElevatedNodeIDs: elevated,
                        knobActiveNodeIDs: knobElevated ? Set(elevated.prefix(1)) : [])
                    result.append(("\(dag.name)/\(anchor.rawValue)/\(selected.map { "\($0)" } ?? "none")", input))
                }
            }
        }
        return result
    }
}

// MARK: - 幾何ヘルパー（テスト側の独立オラクル）

private struct Segment {
    let a: CGPoint
    let b: CGPoint
    var isVertical: Bool { abs(a.x - b.x) < 1e-6 && abs(a.y - b.y) > 1e-6 }
    var isHorizontal: Bool { abs(a.y - b.y) < 1e-6 && abs(a.x - b.x) > 1e-6 }
    var minX: CGFloat { min(a.x, b.x) }
    var maxX: CGFloat { max(a.x, b.x) }
    var minY: CGFloat { min(a.y, b.y) }
    var maxY: CGFloat { max(a.y, b.y) }
}

private func segments(_ points: [CGPoint]) -> [Segment] {
    guard points.count >= 2 else { return [] }
    return (1..<points.count).map { Segment(a: points[$0 - 1], b: points[$0]) }
}

/// 水平と垂直の「真の」交差（端点同士の接触は除く）
private func properlyCross(_ h: Segment, _ v: Segment) -> Bool {
    guard h.isHorizontal, v.isVertical else { return false }
    let eps: CGFloat = 1e-6
    return v.a.x > h.minX + eps && v.a.x < h.maxX - eps
        && h.a.y > v.minY + eps && h.a.y < v.maxY - eps
}

/// 線分が矩形の内部（境界を除く）を通るか
private func segment(_ s: Segment, entersInteriorOf rect: CGRect) -> Bool {
    let inner = rect.insetBy(dx: 0.5, dy: 0.5)
    guard inner.width > 0, inner.height > 0 else { return false }
    if s.isHorizontal {
        return s.a.y > inner.minY && s.a.y < inner.maxY && s.maxX > inner.minX && s.minX < inner.maxX
    }
    if s.isVertical {
        return s.a.x > inner.minX && s.a.x < inner.maxX && s.maxY > inner.minY && s.minY < inner.maxY
    }
    return false
}

// MARK: - 不変条件 1〜4 ＋ 補助不変条件

@Suite("ComposeFlowLayoutMath × FlowCableRouter — 幾何学 Validation")
struct ComposeFlowValidationTests {
    @Test("全組み合わせの入力が十分な数ある（DAG 9 × アンカー 3 × 選択演者）")
    func fixtureCoverage() {
        let inputs = Fixture.allInputs()
        #expect(inputs.count >= 9 * 3 * 2)
        #expect(Set(inputs.map(\.input.anchor)) == Set(ComposeDestinationAnchor.allCases))
    }

    @Test("不変条件 1: 兄弟カード同士の bounding box は一切重ならない（子は親の内側に完全に収まる）")
    func cardsNeverOverlap() {
        for (label, input) in Fixture.allInputs() {
            let layout = ComposeFlowLayoutMath.layout(input)
            let cards = layout.cards
            #expect(!cards.isEmpty, "\(label)")
            for (i, a) in cards.enumerated() {
                #expect(a.rect.width > 0 && a.rect.height > 0, "\(label): \(a.id) が潰れている")
                if let parent = a.parent, let p = cards.first(where: { $0.id == parent }) {
                    #expect(p.rect.contains(a.rect), "\(label): \(a.id) が親 \(parent) からはみ出す")
                }
                for b in cards[(i + 1)...] {
                    let related = a.parent == b.id || b.parent == a.id
                    guard !related else { continue }
                    let overlap = a.rect.intersection(b.rect)
                    let area = overlap.isNull ? 0 : overlap.width * overlap.height
                    #expect(area == 0, "\(label): \(a.id) と \(b.id) が \(area)pt² 重なる")
                }
            }
        }
    }

    @Test("不変条件 2: 同一ダクト内の同方向ケーブル同士は交差しない（避けられない入れ子反転の対を除き 0）")
    func sameDirectionCablesNeverCrossInDuct() {
        var forcedByDAG: [String: Int] = [:]
        for (label, input) in Fixture.allInputs() {
            let dagName = String(label.split(separator: "/").first ?? "")
            let layout = ComposeFlowLayoutMath.layout(input)
            for duct in layout.ducts {
                let passages = layout.passages.filter { $0.ductIndex == duct.index && $0.laneX != nil }
                for (i, p) in passages.enumerated() {
                    for q in passages[(i + 1)...] {
                        guard p.direction == q.direction, p.direction != .straight else { continue }
                        let crossing = ductCrossing(p, q, duct: duct)
                        guard crossing else { continue }
                        // 入れ子反転（a1 < b1 < b2 < a2 の向き違い）は位相的に避けられない — それ以外は 0
                        if FlowCableRouter.isForcedCrossing(p, q) {
                            forcedByDAG[dagName, default: 0] += 1
                        } else {
                            Issue.record("\(label): duct \(duct.index) で \(p.cableID) と \(q.cableID) がねじれ交差")
                        }
                    }
                }
            }
        }
        // 入れ子反転が残るのは「Bus への合流が上下に入り組む（interleaved fan-in）」DAG だけ。
        // 合流が入り組まない DAG では、ポート整列 + Bus の重心配置 + 最寄り帯への迂回で交差そのものが 0
        for clean in ["all-direct", "bus-chain-two-levels", "inverted-fan"] {
            #expect(forcedByDAG[clean, default: 0] == 0, "\(clean): 避けられたはずの入れ子反転 \(forcedByDAG[clean, default: 0]) 件")
        }
    }

    @Test("不変条件 2'（実描画）: ダクト内の同方向ケーブルの折れ線同士が真に交差しない")
    func renderedPolylinesRespectInvariant() {
        for (label, input) in Fixture.allInputs() {
            let layout = ComposeFlowLayoutMath.layout(input)
            for duct in layout.ducts {
                let inDuct = layout.passages.filter { $0.ductIndex == duct.index && $0.laneX != nil }
                for (i, p) in inDuct.enumerated() {
                    for q in inDuct[(i + 1)...] where p.direction == q.direction && p.direction != .straight {
                        guard !FlowCableRouter.isForcedCrossing(p, q),
                              let cp = layout.cables.first(where: { $0.id == p.cableID }),
                              let cq = layout.cables.first(where: { $0.id == q.cableID })
                        else { continue }
                        let sp = segments(cp.points).filter { clipsDuct($0, duct) }
                        let sq = segments(cq.points).filter { clipsDuct($0, duct) }
                        for s in sp {
                            for t in sq where properlyCross(s, t) || properlyCross(t, s) {
                                Issue.record("\(label): \(p.cableID) × \(q.cableID) が duct \(duct.index) で交差 (\(s.a)→\(s.b) / \(t.a)→\(t.b))")
                            }
                        }
                    }
                }
            }
        }
    }

    @Test("不変条件 3: 同一ダクト内で Y 区間が重なる 2 本の垂直線分は水平距離 6pt 以上離れる")
    func parallelClearanceAtLeastSixPoints() {
        for (label, input) in Fixture.allInputs() {
            let layout = ComposeFlowLayoutMath.layout(input)
            for duct in layout.ducts {
                // 実描画の垂直線分をダクト単位で集める
                var verticals: [(cable: ComposeCableID, seg: Segment)] = []
                for cable in layout.cables where cable.isExternal {
                    for s in segments(cable.points) where s.isVertical && s.a.x >= duct.minX - 1e-6 && s.a.x <= duct.maxX + 1e-6 {
                        verticals.append((cable.id, s))
                    }
                }
                for (i, v) in verticals.enumerated() {
                    for w in verticals[(i + 1)...] where v.cable != w.cable {
                        let overlap = min(v.seg.maxY, w.seg.maxY) - max(v.seg.minY, w.seg.minY)
                        guard overlap > 0 else { continue }
                        #expect(
                            abs(v.seg.a.x - w.seg.a.x) >= 6.0 - 1e-4,
                            "\(label): duct \(duct.index) で \(v.cable) と \(w.cable) の間隔 \(abs(v.seg.a.x - w.seg.a.x))pt")
                    }
                }
            }
        }
    }

    @Test("不変条件 4: zElevation やノブ操作状態が変わってもカード寸法・位置の変化は厳密に 0.0pt（scale = 1.0）")
    func elevationNeverChangesCardGeometry() {
        let calm = Fixture.allInputs(knobElevated: false)
        for (label, var input) in calm {
            let base = ComposeFlowLayoutMath.layout(input)
            let modules = input.performers.flatMap(\.modules) + input.buses.flatMap(\.modules)
            input.knobElevatedNodeIDs = Set(modules.map(\.id))
            input.knobActiveNodeIDs = Set(modules.prefix(2).map(\.id))
            let lifted = ComposeFlowLayoutMath.layout(input)
            #expect(base.cards.count == lifted.cards.count, "\(label)")
            for card in base.cards {
                guard let twin = lifted.cards.first(where: { $0.id == card.id }) else {
                    Issue.record("\(label): \(card.id) が消えた")
                    continue
                }
                #expect(twin.rect.width - card.rect.width == 0, "\(label): \(card.id) の幅が変化")
                #expect(twin.rect.height - card.rect.height == 0, "\(label): \(card.id) の高さが変化")
                #expect(twin.rect.origin == card.rect.origin, "\(label): \(card.id) が動いた")
            }
            #expect(base.cables.map(\.points) == lifted.cables.map(\.points), "\(label): 配線が変化")
            // 浮上は z だけで表現される
            let liftedModules = lifted.cards.filter {
                if case .module = $0.id { return true } else { return false }
            }
            #expect(liftedModules.allSatisfy { $0.zElevation == 1.0 }, "\(label)")
            #expect(base.cards.allSatisfy { $0.zElevation == 0.0 }, "\(label)")
        }
    }

    @Test("補助: 外部ケーブルはどのカードの内部も通らない（Bus 素通し・Master 直結の迂回を含む）")
    func externalCablesAvoidCards() {
        for (label, input) in Fixture.allInputs() {
            let layout = ComposeFlowLayoutMath.layout(input)
            for cable in layout.cables where cable.isExternal {
                for s in segments(cable.points) {
                    for card in layout.cards where card.id != cable.from && card.id != cable.to {
                        // 発着カードの子（展開コンテナ内のモジュール）も発着の一部とみなさない — 通過は禁止
                        #expect(
                            !segment(s, entersInteriorOf: card.rect),
                            "\(label): \(cable.id) が \(card.id) を貫通 (\(s.a)→\(s.b))")
                    }
                }
            }
        }
    }

    @Test("補助: すべての折れ線は水平・垂直線分だけで構成される（斜め線・Bezier 禁止）")
    func cablesAreOrthogonal() {
        for (label, input) in Fixture.allInputs() {
            for cable in ComposeFlowLayoutMath.layout(input).cables {
                #expect(cable.points.count >= 2, "\(label): \(cable.id)")
                for s in segments(cable.points) {
                    #expect(s.isHorizontal || s.isVertical, "\(label): \(cable.id) に斜め線分 \(s.a)→\(s.b)")
                }
            }
        }
    }

    @Test("補助: 同一 Y 上で重なって走る水平線分は無い（ポート・迂回路は格子の別系列）")
    func noColinearHorizontalOverlap() {
        for (label, input) in Fixture.allInputs() {
            let layout = ComposeFlowLayoutMath.layout(input)
            let external = layout.cables.filter(\.isExternal)
            for (i, c) in external.enumerated() {
                for d in external[(i + 1)...] {
                    for s in segments(c.points) where s.isHorizontal {
                        for t in segments(d.points) where t.isHorizontal && abs(s.a.y - t.a.y) < 1e-6 {
                            let overlap = min(s.maxX, t.maxX) - max(s.minX, t.minX)
                            #expect(overlap <= 1e-6, "\(label): \(c.id) と \(d.id) が y=\(s.a.y) で重なる")
                        }
                    }
                }
            }
        }
    }

    @Test("補助: 入力ポートは上流の Y（ダクト進入 Y）昇順に並ぶ — トポロジカル・ポート整列")
    func inputPortsSortedByUpstreamY() {
        for (label, input) in Fixture.allInputs() {
            let layout = ComposeFlowLayoutMath.layout(input)
            let targets = Set(layout.cables.filter(\.isExternal).map(\.to))
            for target in targets {
                let incoming = layout.passages
                    .filter { p in
                        p.isFinalLeg && layout.cables.first(where: { $0.id == p.cableID })?.to == target
                    }
                    .sorted { $0.exitY < $1.exitY }
                let entries = incoming.map(\.entryY)
                #expect(entries == entries.sorted(), "\(label): \(target) のポート順がねじれている")
            }
        }
    }

    @Test("補助: 曲げ半径 6pt の円弧ベンドを持つ描画パスが組める（極短区間は半径を縮める）")
    func bendRadiusGeometry() {
        #expect(FlowCableRouter.bendRadius == 6)
        let pts = [CGPoint(x: 0, y: 0), CGPoint(x: 40, y: 0), CGPoint(x: 40, y: 40), CGPoint(x: 80, y: 40)]
        let path = FlowCableRouter.path(for: pts)
        #expect(!path.isEmpty)
        #expect(path.boundingBoxOfPath.insetBy(dx: -0.01, dy: -0.01).contains(CGRect(x: 0, y: 0, width: 80, height: 40)))
        #expect(FlowCableRouter.cornerRadius(previous: 40, next: 4) == 2)
        #expect(FlowCableRouter.cornerRadius(previous: 40, next: 40) == 6)
    }

    @Test("出口アンカー: top は上端揃え、bottom は内容の下端揃え、middle はその中間")
    func destinationAnchorPositions() {
        guard let dag = Fixture.dags.first(where: { $0.name == "bus-merge-with-bypass" }) else { return }
        func masterRect(_ anchor: ComposeDestinationAnchor) -> (CGRect, CGFloat) {
            let layout = ComposeFlowLayoutMath.layout(ComposeFlowInput(
                performers: dag.performers, buses: dag.buses, masterTitle: "Master",
                selectedPerformer: .track(2), selectedBus: nil, anchor: anchor, showsAddTrack: true))
            let master = layout.cards.first { $0.id == .master }!.rect
            let contentBottom = layout.cards.filter { $0.id != .master }.map(\.rect.maxY).max() ?? 0
            return (master, contentBottom)
        }
        let (top, _) = masterRect(.top)
        let (mid, _) = masterRect(.middle)
        let (bottom, contentBottom) = masterRect(.bottom)
        #expect(top.minY == ComposeFlowLayoutMath.Metrics.padding)
        #expect(bottom.maxY == contentBottom)
        #expect(mid.minY > top.minY && mid.minY < bottom.minY)
        #expect(top.height == mid.height && mid.height == bottom.height)
    }

    @Test("決定論: 同じ入力からは同じレイアウト・同じ配線（自由配置なし）")
    func deterministic() {
        for (label, input) in Fixture.allInputs().prefix(20) {
            let a = ComposeFlowLayoutMath.layout(input)
            let b = ComposeFlowLayoutMath.layout(input)
            #expect(a == b, "\(label)")
        }
    }
}

// MARK: - 抽出・展開・プローブ束縛

@Suite("ComposeFlowLayoutMath — 抽出・展開・Probe 束縛")
struct ComposeFlowModelTests {
    @Test("演者の表示条件: 音源/FX 搭載・カスタム名・選択中のいずれか")
    func performerVisibility() {
        #expect(ComposeFlowLayoutMath.isPerformerVisible(hasNodes: true, hasCustomName: false, isSelected: false))
        #expect(ComposeFlowLayoutMath.isPerformerVisible(hasNodes: false, hasCustomName: true, isSelected: false))
        #expect(ComposeFlowLayoutMath.isPerformerVisible(hasNodes: false, hasCustomName: false, isSelected: true))
        #expect(!ComposeFlowLayoutMath.isPerformerVisible(hasNodes: false, hasCustomName: false, isSelected: false))
    }

    @Test("中列の Bus 抽出: 受信・FX 搭載・選択中と、その下流 Bus だけが並ぶ")
    func activeBusExtraction() {
        var buses = Fixture.emptyBuses()
        buses[2] = Fixture.bus(2, output: .bus(5))  // 受信あり → 下流の Bus 6 も出る
        buses[4] = Fixture.bus(4, fx: 1)            // FX あり
        let input = ComposeFlowInput(
            performers: [Fixture.performer(.track(0), "A", output: .bus(2))],
            buses: buses, masterTitle: "Master",
            selectedPerformer: nil, selectedBus: 7, anchor: .middle, showsAddTrack: false)
        #expect(ComposeFlowLayoutMath.activeBusIndices(input) == [2, 4, 5, 7])
        let layout = ComposeFlowLayoutMath.layout(input)
        let busCards = layout.cards.compactMap { card -> Int? in
            if case .bus(let i) = card.id { return i } else { return nil }
        }
        #expect(Set(busCards) == [2, 4, 5, 7])
    }

    @Test("Bus の縦段: Bus → Bus は右の副列へ（DAG の深さ順）")
    func busLayering() {
        var buses = Fixture.emptyBuses()
        buses[0] = Fixture.bus(0, output: .bus(1))
        buses[1] = Fixture.bus(1, output: .bus(2))
        buses[2] = Fixture.bus(2)
        let input = ComposeFlowInput(
            performers: [Fixture.performer(.track(0), "A", output: .bus(0))],
            buses: buses, masterTitle: "Master",
            selectedPerformer: nil, selectedBus: nil, anchor: .middle, showsAddTrack: false)
        let layout = ComposeFlowLayoutMath.layout(input)
        let x = { (i: Int) in layout.cards.first { $0.id == .bus(i) }!.rect.minX }
        #expect(x(0) < x(1) && x(1) < x(2))
        #expect(layout.cards.first { $0.id == .master }!.rect.minX > x(2))
    }

    @Test("選択演者だけが展開し、[▶P] → MIDI FX → Instrument → Audio FX を左から右へ直列に並べる")
    func selectedPerformerExpands() {
        let kbd = Fixture.performer(.track(2), "Kbd", midi: 2, fx: 2)
        let bass = Fixture.performer(.track(1), "Bass", fx: 1)
        let input = ComposeFlowInput(
            performers: [bass, kbd], buses: Fixture.emptyBuses(), masterTitle: "Master",
            selectedPerformer: .track(2), selectedBus: nil, anchor: .middle, showsAddTrack: true)
        let layout = ComposeFlowLayoutMath.layout(input)
        // 非選択は畳まれてモジュールが出ない
        #expect(!layout.cards.contains { $0.id == .module(bass.modules[0].id) })
        #expect(layout.cards.first { $0.id == .performer(.track(1)) }?.isExpanded == false)
        // 選択は展開
        #expect(layout.cards.first { $0.id == .performer(.track(2)) }?.isExpanded == true)
        let pill = layout.cards.first { $0.id == .patternPill(.track(2)) }!.rect
        let xs = kbd.modules.map { m in layout.cards.first { $0.id == .module(m.id) }!.rect.minX }
        #expect(pill.maxX < xs[0])
        #expect(xs == xs.sorted())
        #expect(layout.cards.contains { $0.id == .addTrack })
        // コンテナ内エッジ: Pattern / MIDI FX → Inst は MIDI、それ以降は Audio
        let inner = layout.cables.filter { !$0.isExternal && $0.from != .master }
        #expect(inner.filter { $0.kind == .midi }.count == 3)  // pill→M1, M1→M2, M2→Inst
        #expect(inner.filter { $0.kind == .audio }.count >= 2)  // Inst→FX1, FX1→FX2（+ FX2→出口）
    }

    @Test("Probe 束縛: 各エッジの SignalProbePoint は重複せず、Step 1 の観測点と 1:1")
    func probePointsAreUnique() {
        for (label, input) in Fixture.allInputs() {
            let layout = ComposeFlowLayoutMath.layout(input)
            let points = layout.cables.compactMap(\.probe)
            #expect(Set(points).count == points.count, "\(label): Probe 観測点が重複")
            // アンカー座標は自分の折れ線上
            for cable in layout.cables {
                guard let anchor = cable.probeAnchor else { continue }
                let onLine = segments(cable.points).contains { s in
                    anchor.x >= s.minX - 1e-6 && anchor.x <= s.maxX + 1e-6
                        && anchor.y >= s.minY - 1e-6 && anchor.y <= s.maxY + 1e-6
                }
                #expect(onLine, "\(label): \(cable.id) の Probe 点が線から外れている")
            }
            // Master 出口は常に観測可能
            #expect(layout.masterOutputAnchor != nil)
        }
        // 選択 Kbd の内部エッジは MIDI / Audio の観測点に束縛される
        let kbd = Fixture.performer(.track(2), "Kbd", midi: 1, fx: 1)
        let layout = ComposeFlowLayoutMath.layout(ComposeFlowInput(
            performers: [kbd], buses: Fixture.emptyBuses(), masterTitle: "Master",
            selectedPerformer: .track(2), selectedBus: nil, anchor: .middle, showsAddTrack: false))
        let probes = Set(layout.cables.compactMap(\.probe))
        #expect(probes.contains(.trackMIDIInput(track: 2)))
        #expect(probes.contains(.trackInstrumentMIDIInput(track: 2)))
        #expect(probes.contains(.trackInstrumentOutput(track: 2)))
        #expect(probes.contains(.trackAudioFXOutput(track: 2, node: kbd.modules[2].id)))
        #expect(probes.contains(.trackPostFader(track: 2)))
    }

    @Test("Aux Send は破線（auxSend）、メイン出力は実線（audio）")
    func signalKinds() {
        var buses = Fixture.emptyBuses()
        buses[0] = Fixture.bus(0, fx: 1)
        let layout = ComposeFlowLayoutMath.layout(ComposeFlowInput(
            performers: [Fixture.performer(.track(0), "A", output: .master, sends: [0])],
            buses: buses, masterTitle: "Master",
            selectedPerformer: nil, selectedBus: nil, anchor: .middle, showsAddTrack: false))
        let external = layout.cables.filter(\.isExternal)
        #expect(external.contains { $0.kind == .auxSend && $0.to == .bus(0) && $0.probe == nil })
        #expect(external.contains { $0.kind == .audio && $0.to == .master && $0.probe == .trackPostFader(track: 0) })
    }

    @Test("ComposeDestinationAnchor: 永続化文字列の往復と既定（middle）、未知値は nil")
    func anchorPersistence() {
        for anchor in ComposeDestinationAnchor.allCases {
            #expect(ComposeDestinationAnchor(rawValue: anchor.rawValue) == anchor)
        }
        #expect(ComposeDestinationAnchor.default == .middle)
        #expect(ComposeDestinationAnchor.allCases.map(\.rawValue) == ["top", "middle", "bottom"])
        #expect(ComposeDestinationAnchor(rawValue: "left") == nil)
    }
}

// MARK: - ダクト内交差のオラクル

/// ダクト内の 2 本（入口水平 → 垂直 → 出口水平）の折れ線が真に交差するか
private func ductCrossing(_ p: ComposeDuctPassage, _ q: ComposeDuctPassage, duct: ComposeDuct) -> Bool {
    func legs(_ r: ComposeDuctPassage) -> [Segment] {
        guard let x = r.laneX else { return [] }
        return [
            Segment(a: CGPoint(x: duct.minX, y: r.entryY), b: CGPoint(x: x, y: r.entryY)),
            Segment(a: CGPoint(x: x, y: r.entryY), b: CGPoint(x: x, y: r.exitY)),
            Segment(a: CGPoint(x: x, y: r.exitY), b: CGPoint(x: duct.maxX, y: r.exitY)),
        ]
    }
    let a = legs(p)
    let b = legs(q)
    for s in a {
        for t in b where properlyCross(s, t) || properlyCross(t, s) { return true }
    }
    return false
}

private func clipsDuct(_ s: Segment, _ duct: ComposeDuct) -> Bool {
    s.maxX > duct.minX + 1e-6 && s.minX < duct.maxX - 1e-6
}
