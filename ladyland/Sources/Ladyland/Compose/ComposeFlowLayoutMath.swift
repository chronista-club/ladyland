//! **Compose Center Pane の純粋レイアウト計算**（design/20、`mem_1CiBaGpJBeVLzyFGfeKGPG`）。
//!
//! 入力（演者・Bus・Master の構成と選択）から、カード矩形・ポート・`zElevation`・直交ケーブルを
//! **一意に** 導出する。自由配置（手動ドラッグ座標）は持たない — 同じ入力からは常に同じ絵になる。
//!
//! ## 空間（左 → 右 = 信号と時間の向き）
//!
//! ```
//! 列 0                  列 1..k（Bus の DAG 深さ順）   列 k+1                         列 k+2
//! 4 パートコンテナ ║║║  Bus 1–8                ║║║  ◉ MASTER（top / middle / bottom） ║║║  ◈ FIELD（club-field SSOT）
//! Guitar/Bass/Drums/Kbd                                🎥 vision.camera ┐ DarkNight
//!                                                      💡 vision.light  ┘
//! ```
//!
//! - 左列は**常に 4 つの演者パートコンテナ**（mako 裁定 2026-12-20「Guitar/Bass/Drums/Kbd の括りでノードに」）。
//!   パート内の所属トラック群の出力先・Aux Send 先は**パート単位のユニーク集合に束ねて**配線する
//!   （Kbd 30 本のうち 29 本が Master、1 本が Bus 1 → Kbd から出るケーブルは 2 本だけ）。
//! - Ladyland からの sound（MASTER）と DarkNight からの vision（camera / light）が右端の FIELD に集まる。
//!
//! - 列をまたぐケーブル（Bus 素通しの Master 直結、深い Bus への直行）は、Bus 列の上に確保した
//!   **迂回路（bypass corridor）** を水平に走り、Bus カードと衝突しない。
//! - 全カードの原点・高さは 8pt 格子。出力ポートは格子 +0、入力ポートは +4、迂回路は +6 の系列に置き、
//!   別のケーブルの水平線分が同じ Y で重ならない。
//! - 物理ノブの `+Z` 浮上・ノブ操作中の点灯は `zElevation` / `isKnobActive` だけを変え、
//!   **矩形は一切変えない**（scale = 1.0。テストで寸法変化 0.0pt を検証）。

import CoreGraphics
import Foundation

// MARK: - 入力

/// 右列 `MASTER`（音の出口）の縦位置（`設定 > 操作画面 > Style`）
enum ComposeDestinationAnchor: String, CaseIterable, Codable, Sendable {
    case top, middle, bottom

    /// AppIcon 4×3 の中段右を思考ガイドにした既定
    static let `default` = ComposeDestinationAnchor.middle

    func title(in language: AppLanguage) -> String {
        switch self {
        case .top: language.text("Top", "上端", "Oben")
        case .middle: language.text("Middle (Default)", "中段（既定）", "Mitte (Standard)")
        case .bottom: language.text("Bottom", "下端", "Unten")
        }
    }
}

enum ComposeModuleKind: Sendable, Equatable {
    case midiFX, instrument, audioFX
}

struct ComposeModuleInput: Equatable, Sendable {
    let id: UUID
    let kind: ComposeModuleKind
    let title: String
}

/// 1 トラック（Track 0..<64 / Drum = 64）の構成。`bundleParts` がパート単位に束ねる
struct ComposeTrackInput: Equatable, Sendable {
    let index: Int
    let title: String
    let part: BandPart
    let output: AudioOutputTarget
    /// Aux Send 先の Bus index（送出量 > 0 のもの）
    let sendBuses: [Int]
    /// 直列順（MIDI FX → Instrument → Audio FX）
    let modules: [ComposeModuleInput]
}

/// 演者パートコンテナ 1 つ（Guitar / Bass / Drums / Kbd）
struct ComposePerformerInput: Equatable, Sendable {
    let part: BandPart
    let title: String
    /// 所属トラック群の出力先のユニーク集合（束ね済み）
    let outputs: [AudioOutputTarget]
    /// 所属トラック群の Aux Send 先のユニーク集合（束ね済み）
    let sendBuses: [Int]
    /// 展開時に中身を見せ、Probe を 1:1 で束縛するトラック（nil = 所属 0 = 空パート）
    let focusTrack: Int?
    /// `focusTrack` の出力先 — パート代表出力ケーブルのうちこれと一致する 1 本だけが Post-Fader Probe を持つ
    let focusOutput: AudioOutputTarget?
    /// `focusTrack` の直列モジュール
    let modules: [ComposeModuleInput]
}

struct ComposeBusInput: Equatable, Sendable {
    let index: Int
    let title: String
    let output: AudioOutputTarget
    let sendBuses: [Int]
    let modules: [ComposeModuleInput]
}

struct ComposeFlowInput: Equatable, Sendable {
    /// 4 パートコンテナ（`bundleParts` の出力。並びがそのまま上から下）
    var performers: [ComposePerformerInput]
    /// Bus 1–8 全部（中列に出すかはレイアウトが決める）
    var buses: [ComposeBusInput]
    var masterTitle: String
    /// 展開中のパート（nil = 全部畳む）
    var selectedPart: BandPart?
    var selectedBus: Int?
    var anchor: ComposeDestinationAnchor
    /// 現在の物理操作面（ROTO / Keystage のページ）に割り当てのあるモジュール — 常時 `+Z`
    var knobElevatedNodeIDs: Set<UUID> = []
    /// いまノブが回っているモジュール — 枠内のゲージだけ点灯
    var knobActiveNodeIDs: Set<UUID> = []
}

// MARK: - 出力

enum ComposeCardID: Hashable, Sendable, CustomStringConvertible {
    case performer(BandPart)
    case patternPill(BandPart)
    case module(UUID)
    case bus(Int)
    case master
    /// DarkNight からの Vision 流入（`vision.camera` / `vision.light`）
    case vision(ClubFieldVisionKind)
    /// 最終到達の club-field SSOT ノード
    case field

    var description: String {
        switch self {
        case .performer(let part): return "performer(\(part.rawValue))"
        case .patternPill(let part): return "pill(\(part.rawValue))"
        case .module(let id): return "module(\(id.uuidString.prefix(8)))"
        case .bus(let index): return "bus(\(index + 1))"
        case .master: return "master"
        case .vision(let kind): return "vision(\(kind.rawValue))"
        case .field: return "field"
        }
    }
}

struct ComposeCardFrame: Equatable, Sendable {
    let id: ComposeCardID
    let rect: CGRect
    /// 子カード（展開コンテナ内のモジュール・パターンピル）の親
    let parent: ComposeCardID?
    /// 0.0 = 盤面、1.0 = 物理ノブ割当で手前に浮上（光学表現のみ。寸法は不変）
    let zElevation: Double
    let isKnobActive: Bool
    let isExpanded: Bool
}

struct ComposeCableID: Hashable, Sendable, CustomStringConvertible {
    let raw: String
    var description: String { raw }
}

enum ComposeSignalKind: Sendable, Equatable {
    /// メイン Audio 出力 = 実線ハーネス
    case audio
    /// Aux Send = 控えめな破線ハーネス
    case auxSend
    /// コンテナ内 MIDI（Pattern / MIDI FX → Inst）= リズムドット
    case midi
    /// DarkNight → FIELD の Vision ハーネス
    case vision
}

struct ComposeCable: Equatable, Sendable {
    let id: ComposeCableID
    let kind: ComposeSignalKind
    let from: ComposeCardID
    let to: ComposeCardID
    /// 直交折れ線の角点（描画は `FlowCableRouter.path(for:)` が円弧ベンドを付ける）
    let points: [CGPoint]
    /// 列間ダクトを通るケーブル（false = コンテナ内エッジ）
    let isExternal: Bool
    /// Step 1 `SignalProbeController` の観測点（Aux Send / Bus 入口は観測点を持たない）
    let probe: SignalProbePoint?
    let probeAnchor: CGPoint?
}

struct ComposeDuct: Equatable, Sendable {
    let index: Int
    let minX: CGFloat
    let maxX: CGFloat
}

/// ケーブル 1 本がダクト 1 本を通る区間（入口水平 → 縦レーン → 出口水平）
struct ComposeDuctPassage: Equatable, Sendable {
    enum Direction: Sendable, Equatable { case down, up, straight }

    let ductIndex: Int
    let cableID: ComposeCableID
    /// 縦レーン X（直進は nil）
    let laneX: CGFloat?
    let entryY: CGFloat
    let exitY: CGFloat
    /// 着地先カードの手前のダクト（= 入力ポートへ挿さる区間）
    let isFinalLeg: Bool

    var direction: Direction {
        if abs(exitY - entryY) < 1e-6 { return .straight }
        return exitY > entryY ? .down : .up
    }
}

struct ComposeFlowLayout: Equatable, Sendable {
    let cards: [ComposeCardFrame]
    let cables: [ComposeCable]
    let ducts: [ComposeDuct]
    let passages: [ComposeDuctPassage]
    /// 入力ポート（左端）の座標。並びは上流 Y 昇順
    let inputPorts: [ComposeCardID: [CGPoint]]
    let outputPorts: [ComposeCardID: [CGPoint]]
    /// Master 出口の Probe 点（`.masterOutput`）— MASTER → FIELD の Sound 合流ハーネス上
    let masterOutputAnchor: CGPoint?
    let canvasSize: CGSize

    func card(_ id: ComposeCardID) -> ComposeCardFrame? { cards.first { $0.id == id } }
}

// MARK: - 計算

enum ComposeFlowLayoutMath {
    /// `SignalProbePoint` / `InstrumentRack` の Drum 席番号
    static let drumTrackIndex = 64

    enum Metrics {
        static let grid: CGFloat = 8
        static let padding: CGFloat = 16
        static let rowGap: CGFloat = 8
        static let busGap: CGFloat = 16
        static let collapsedPerformerWidth: CGFloat = 224
        static let collapsedPerformerMinHeight: CGFloat = 32
        /// 展開パートの最小幅（見出し 2 行: トラック切替ピル帯 / 操作バー が収まる幅）
        static let expandedPerformerMinWidth: CGFloat = 560
        static let headerHeight: CGFloat = 24
        static let innerPadding: CGFloat = 8
        static let moduleSize = CGSize(width: 136, height: 80)
        static let pillSize = CGSize(width: 40, height: 24)
        static let itemGap: CGFloat = 24
        static let trailingGap: CGFloat = 16
        static let busWidth: CGFloat = 168
        static let busMinHeight: CGFloat = 56
        static let masterWidth: CGFloat = 184
        static let masterMinHeight: CGFloat = 112
        static let visionSize = CGSize(width: 184, height: 48)
        static let visionGap: CGFloat = 16
        static let fieldSize = CGSize(width: 248, height: 232)
        static let portPitch: CGFloat = 8
        /// 入力ポート（格子 +4 系列）の上端からのずれ
        static let inputPortInset: CGFloat = 12
        /// 出力ポート（格子 +0 系列）の上端からのずれ
        static let outputPortInset: CGFloat = 16
        /// 迂回路のピッチと格子からのずれ（+6 系列）
        static let corridorPitch: CGFloat = 8
        static let corridorOffset: CGFloat = 6

        /// 展開 Bus: 見出し 1 行 + モジュール行
        static var expandedHeight: CGFloat { headerHeight + innerPadding + moduleSize.height + innerPadding }
        /// 展開 Bus のモジュール行の中心（上端から）
        static var rowCenterOffset: CGFloat { headerHeight + innerPadding + moduleSize.height / 2 }
        /// 展開パート: 見出し 2 行（パートヘッダ / 選択トラックの操作バー）+ モジュール行
        static var expandedPerformerHeight: CGFloat { headerHeight * 2 + innerPadding + moduleSize.height + innerPadding }
        static var performerRowCenterOffset: CGFloat { headerHeight * 2 + innerPadding + moduleSize.height / 2 }
    }

    /// トラックをパートの所属に数えるか: 音源または FX を搭載済み、カスタム名付き、または現在選択中
    /// `hasExplicitPart` = `+ トラック` でパートに足した空席（選択を外しても演者に見え続ける — design/22 §UI 2）
    static func isPerformerVisible(
        hasNodes: Bool, hasCustomName: Bool, hasExplicitPart: Bool = false, isSelected: Bool
    ) -> Bool {
        hasNodes || hasCustomName || hasExplicitPart || isSelected
    }

    /// トラック群を**常に 4 つ**の演者パートコンテナへ束ねる（`BandPart.allCases` 順）。
    /// 出力先・Aux Send 先はパート単位のユニーク集合になり、重複ケーブルは消える。
    /// `focusTrack` が所属するパートはそのトラックを、それ以外は先頭の所属トラックを代表にする
    /// `drumFocusTrack` = ドラムの演奏先（`AppState.activeDrumTrackIndex`）。選択中の席が `Drums` に
    /// 居ないとき、`Drums` コンテナは先頭ではなくこの席を見せる — `[◎ P]` が開く席・FGDP-50 が鳴らす席と揃える
    static func bundleParts(
        _ tracks: [ComposeTrackInput], focusTrack: Int?, drumFocusTrack: Int? = nil
    ) -> [ComposePerformerInput] {
        BandPart.allCases.map { part in
            let members = tracks.filter { $0.part == part }
            let focus = members.first { $0.index == focusTrack }
                ?? (part == .drums ? members.first { $0.index == drumFocusTrack } : nil)
                ?? members.first
            var outputs: [AudioOutputTarget] = []
            for member in members where !outputs.contains(member.output) { outputs.append(member.output) }
            return ComposePerformerInput(
                part: part, title: part.title,
                outputs: outputs,
                sendBuses: Array(Set(members.flatMap(\.sendBuses))).sorted(),
                focusTrack: focus?.index,
                focusOutput: focus?.output,
                modules: focus?.modules ?? [])
        }
    }

    /// 中列に出す Bus: 受信あり・FX 搭載・選択中、とそこから流れ込む下流 Bus（昇順）
    static func activeBusIndices(_ input: ComposeFlowInput) -> [Int] {
        let valid = Set(input.buses.map(\.index))
        var active = Set<Int>()
        for performer in input.performers {
            for output in performer.outputs {
                if case .bus(let index) = output, valid.contains(index) { active.insert(index) }
            }
            for send in performer.sendBuses where valid.contains(send) { active.insert(send) }
        }
        for bus in input.buses where !bus.modules.isEmpty { active.insert(bus.index) }
        if let selected = input.selectedBus, valid.contains(selected) { active.insert(selected) }
        var changed = true
        while changed {
            changed = false
            for bus in input.buses where active.contains(bus.index) {
                var targets = bus.sendBuses
                if case .bus(let index) = bus.output { targets.append(index) }
                for target in targets where valid.contains(target) && target != bus.index {
                    if active.insert(target).inserted { changed = true }
                }
            }
        }
        return active.sorted()
    }

    // MARK: 本体

    private enum Source: Hashable {
        case performer(BandPart)
        case bus(Int)
        case master
        case vision(ClubFieldVisionKind)

        var cardID: ComposeCardID {
            switch self {
            case .performer(let part): return .performer(part)
            case .bus(let index): return .bus(index)
            case .master: return .master
            case .vision(let kind): return .vision(kind)
            }
        }
    }

    private struct Edge {
        let id: ComposeCableID
        let kind: ComposeSignalKind
        let source: Source
        let target: ComposeCardID
        let probe: SignalProbePoint?
        var sourceColumn = 0
        var targetColumn = 0
        var sourcePortY: CGFloat = 0
        var targetPortY: CGFloat = 0
        var corridorY: CGFloat?

        /// 着地先手前のダクトに入る Y（ポート整列の鍵）
        var entryYIntoFinalDuct: CGFloat { corridorY ?? sourcePortY }
    }

    static func layout(_ input: ComposeFlowInput) -> ComposeFlowLayout {
        typealias M = Metrics
        let activeBuses = activeBusIndices(input)
        let busByIndex = Dictionary(uniqueKeysWithValues: input.buses.map { ($0.index, $0) })
        let activeSet = Set(activeBuses)

        // ── 論理エッジ ──
        var edges: [Edge] = []
        func target(for output: AudioOutputTarget, from bus: Int? = nil) -> ComposeCardID {
            if case .bus(let index) = output, activeSet.contains(index), index != bus { return .bus(index) }
            return .master
        }
        for performer in input.performers {
            let source = Source.performer(performer.part)
            // 束ね: 所属トラックの出力先を着地カード単位でユニークにする（範囲外の Bus は Master に寄る）
            let focusTarget = performer.focusOutput.map { target(for: $0) }
            var mains: [ComposeCardID] = []
            for output in performer.outputs {
                let main = target(for: output)
                if !mains.contains(main) { mains.append(main) }
            }
            for main in mains {
                edges.append(Edge(
                    id: ComposeCableID(raw: "out:\(performer.part.rawValue)->\(main)"), kind: .audio, source: source,
                    target: main,
                    probe: main == focusTarget ? performer.focusTrack.map { .trackPostFader(track: $0) } : nil))
            }
            for send in Array(Set(performer.sendBuses)).sorted() where activeSet.contains(send) {
                edges.append(Edge(
                    id: ComposeCableID(raw: "send:\(performer.part.rawValue)->bus(\(send + 1))"), kind: .auxSend,
                    source: source, target: .bus(send), probe: nil))
            }
        }
        for index in activeBuses {
            guard let bus = busByIndex[index] else { continue }
            let main = target(for: bus.output, from: index)
            edges.append(Edge(
                id: ComposeCableID(raw: "out:bus(\(index + 1))->\(main)"), kind: .audio, source: .bus(index),
                target: main, probe: .busPostFader(bus: index)))
            for send in Array(Set(bus.sendBuses)).sorted() where activeSet.contains(send) && send != index {
                edges.append(Edge(
                    id: ComposeCableID(raw: "send:bus(\(index + 1))->bus(\(send + 1))"), kind: .auxSend,
                    source: .bus(index), target: .bus(send), probe: nil))
            }
        }

        // ── Bus の DAG 深さ（列）。閉路・不正データは深さ上限で打ち切り、逆向きエッジは捨てる ──
        var depth: [Int: Int] = Dictionary(uniqueKeysWithValues: activeBuses.map { ($0, 0) })
        for _ in 0..<(activeBuses.count + 1) {
            var changed = false
            for edge in edges {
                guard case .bus(let src) = edge.source, case .bus(let dst) = edge.target,
                      let ds = depth[src], let dd = depth[dst] else { continue }
                if dd < ds + 1, ds + 1 < activeBuses.count + 1 {
                    depth[dst] = ds + 1
                    changed = true
                }
            }
            if !changed { break }
        }
        let busColumnCount = activeBuses.isEmpty ? 0 : (depth.values.max() ?? 0) + 1
        let masterColumn = busColumnCount + 1
        let fieldColumn = masterColumn + 1
        func column(of card: ComposeCardID) -> Int {
            switch card {
            case .bus(let index): return (depth[index] ?? 0) + 1
            case .master, .vision: return masterColumn
            case .field: return fieldColumn
            default: return 0
            }
        }
        // ── 合流: Ladyland の sound（MASTER）と DarkNight の vision → FIELD ──
        edges.append(Edge(
            id: ComposeCableID(raw: "field:master->field"), kind: .audio, source: .master, target: .field, probe: nil))
        for kind in ClubFieldVisionKind.allCases {
            edges.append(Edge(
                id: ComposeCableID(raw: "field:\(kind.slotName)->field"), kind: .vision, source: .vision(kind),
                target: .field, probe: nil))
        }
        edges = edges.compactMap { edge in
            var edge = edge
            edge.sourceColumn = column(of: edge.source.cardID)
            edge.targetColumn = column(of: edge.target)
            return edge.targetColumn > edge.sourceColumn ? edge : nil
        }

        // ── 列 0: 演者コンテナ（相対 X、絶対 Y）──
        struct Placed {
            var id: ComposeCardID
            var size: CGSize
            var y: CGFloat
            var column: Int
            var expanded: Bool
        }
        var placed: [Placed] = []
        var outgoingCount: [ComposeCardID: Int] = [:]
        var incomingCount: [ComposeCardID: Int] = [:]
        for edge in edges {
            outgoingCount[edge.source.cardID, default: 0] += 1
            incomingCount[edge.target, default: 0] += 1
        }
        var y = M.padding
        for performer in input.performers {
            let id = ComposeCardID.performer(performer.part)
            let expanded = performer.part == input.selectedPart
            let outs = outgoingCount[id] ?? 0
            let size: CGSize
            if expanded {
                let items = performer.focusTrack == nil ? 0 : performer.modules.count
                let width = M.innerPadding + M.pillSize.width
                    + CGFloat(items) * (M.itemGap + M.moduleSize.width)
                    + M.trailingGap + M.innerPadding
                let neededOut = M.performerRowCenterOffset + CGFloat(outs) * M.portPitch + M.innerPadding
                size = CGSize(
                    width: max(M.expandedPerformerMinWidth, width),
                    height: max(M.expandedPerformerHeight, snapUp(neededOut)))
            } else {
                let needed = M.outputPortInset + CGFloat(max(outs - 1, 0)) * M.portPitch + M.outputPortInset
                size = CGSize(
                    width: M.collapsedPerformerWidth,
                    height: max(M.collapsedPerformerMinHeight, snapUp(needed)))
            }
            placed.append(Placed(id: id, size: size, y: y, column: 0, expanded: expanded))
            y += size.height + M.rowGap
        }

        func centerY(_ id: ComposeCardID) -> CGFloat? {
            placed.first { $0.id == id }.map { $0.y + $0.size.height / 2 }
        }

        // ── 列 1..k: Bus（上流カード中心の重心順に積む）──
        var columnBottoms: [CGFloat] = [y - M.rowGap]
        for col in stride(from: 1, through: busColumnCount, by: 1) {
            let members = activeBuses.filter { (depth[$0] ?? 0) + 1 == col }
            let keyed: [(index: Int, key: CGFloat)] = members.map { index in
                let sources = edges.filter { $0.target == .bus(index) }.compactMap { centerY($0.source.cardID) }
                let bary = sources.isEmpty ? CGFloat.greatestFiniteMagnitude : sources.reduce(0, +) / CGFloat(sources.count)
                return (index, bary)
            }
            let ordered = keyed.sorted { $0.key != $1.key ? $0.key < $1.key : $0.index < $1.index }
            var by = M.padding
            for entry in ordered {
                let id = ComposeCardID.bus(entry.index)
                let modules = busByIndex[entry.index]?.modules ?? []
                let expanded = input.selectedBus == entry.index && !modules.isEmpty
                let ins = incomingCount[id] ?? 0
                let outs = outgoingCount[id] ?? 0
                let neededIn = M.inputPortInset * 2 + CGFloat(max(ins - 1, 0)) * M.portPitch
                let neededOut = M.outputPortInset * 2 + CGFloat(max(outs - 1, 0)) * M.portPitch
                let base = expanded ? M.expandedHeight : M.busMinHeight
                let width: CGFloat = expanded
                    ? max(M.busWidth, M.itemGap * 2 + CGFloat(modules.count) * M.moduleSize.width
                        + CGFloat(max(modules.count - 1, 0)) * M.itemGap)
                    : M.busWidth
                let size = CGSize(width: width, height: max(base, snapUp(max(neededIn, neededOut))))
                // 上流の重心の高さへ寄せる（縦移動を短く — 迂回ケーブルと入れ子に交差しにくい）
                if entry.key < .greatestFiniteMagnitude {
                    by = max(by, snapDown(entry.key - size.height / 2))
                }
                placed.append(Placed(id: id, size: size, y: by, column: col, expanded: expanded))
                by += size.height + M.busGap
            }
            columnBottoms.append(by - M.busGap)
        }

        // ── 迂回路（列をまたぐケーブル = Bus 素通しの Master 直結・深い Bus への直行）──
        // Bus カードの無い Y 帯（上端・カードの隙間・下端）のうち、出発カードに最も近い帯へ
        // トラックを差し込み、その帯より下の Bus を押し下げる。迂回の縦移動が短くなり、
        // Bus 行きのケーブルと入れ子に交差しにくい
        let skipIndices = edges.indices.filter { edges[$0].targetColumn - edges[$0].sourceColumn > 1 }
        var corridorRegionStart: [Int: CGFloat] = [:]  // edge index → 差し込んだ帯の上端
        var corridorCut: [Int: Int] = [:]              // edge index → 帯の番号
        if !skipIndices.isEmpty {
            let busSpans = placed.filter { if case .bus = $0.id { return true } else { return false } }
                .map { (lo: $0.y, hi: $0.y + $0.size.height) }
                .sorted { $0.lo < $1.lo }
            var merged: [(lo: CGFloat, hi: CGFloat)] = []
            for span in busSpans {
                if let last = merged.last, span.lo <= last.hi {
                    merged[merged.count - 1].hi = max(last.hi, span.hi)
                } else {
                    merged.append(span)
                }
            }
            // 帯 = (切れ目の Y, 帯の上端, 帯の下端)。切れ目より下（y >= cut）の Bus が押し下がる
            var bands: [(cut: CGFloat, top: CGFloat, bottom: CGFloat)] = []
            bands.append((M.padding, -.greatestFiniteMagnitude, merged.first?.lo ?? M.padding))
            for i in 0..<max(merged.count - 1, 0) {
                bands.append((merged[i].hi, merged[i].hi, merged[i + 1].lo))
            }
            if let last = merged.last {
                bands.append((last.hi, last.hi, .greatestFiniteMagnitude))
            }
            var counts = Array(repeating: 0, count: bands.count)
            for index in skipIndices {
                let center = centerY(edges[index].source.cardID) ?? M.padding
                var best = 0
                var bestDistance = CGFloat.greatestFiniteMagnitude
                for (b, band) in bands.enumerated() {
                    let distance = center < band.top ? band.top - center : (center > band.bottom ? center - band.bottom : 0)
                    if distance < bestDistance {
                        bestDistance = distance
                        best = b
                    }
                }
                corridorCut[index] = best
                counts[best] += 1
            }
            let space = counts.map { $0 == 0 ? CGFloat(0) : CGFloat($0) * M.corridorPitch + M.grid }
            func shift(at y: CGFloat) -> CGFloat {
                zip(bands, space).reduce(0) { $0 + (y >= $1.0.cut ? $1.1 : 0) }
            }
            for i in placed.indices {
                if case .bus = placed[i].id { placed[i].y += shift(at: placed[i].y) }
            }
            for index in skipIndices {
                guard let b = corridorCut[index] else { continue }
                let cut = bands[b].cut
                let above = zip(bands, space).reduce(CGFloat(0)) { $0 + ($1.0.cut < cut ? $1.1 : 0) }
                corridorRegionStart[index] = cut + above
            }
            columnBottoms = [columnBottoms.first ?? M.padding] + (1...max(busColumnCount, 1)).map { col in
                placed.filter { $0.column == col }.map { $0.y + $0.size.height }.max() ?? M.padding
            }
        }

        // ── Master（出口アンカー）──
        let masterIns = incomingCount[.master] ?? 0
        let masterHeight = max(
            M.masterMinHeight,
            snapUp(M.inputPortInset * 2 + CGFloat(max(masterIns - 1, 0)) * M.portPitch))
        let contentBottom = columnBottoms.max() ?? M.padding
        let masterY: CGFloat
        switch input.anchor {
        case .top:
            masterY = M.padding
        case .middle:
            masterY = max(M.padding, snapDown(M.padding + (contentBottom - M.padding - masterHeight) / 2))
        case .bottom:
            masterY = max(M.padding, contentBottom - masterHeight)
        }
        placed.append(Placed(
            id: .master, size: CGSize(width: M.masterWidth, height: masterHeight), y: masterY,
            column: masterColumn, expanded: false))

        // ── Vision（DarkNight）: MASTER の真下に重ならず積む ──
        var visionY = masterY + masterHeight + M.visionGap
        for kind in ClubFieldVisionKind.allCases {
            placed.append(Placed(id: .vision(kind), size: M.visionSize, y: visionY, column: masterColumn, expanded: false))
            visionY += M.visionSize.height + M.visionGap
        }

        // ── FIELD: 合流元（MASTER〜Vision）の縦の中心に寄せる ──
        let fieldIns = incomingCount[.field] ?? 0
        let fieldHeight = max(
            M.fieldSize.height, snapUp(M.inputPortInset * 2 + CGFloat(max(fieldIns - 1, 0)) * M.portPitch))
        let mergeTop = masterY
        let mergeBottom = visionY - M.visionGap
        let fieldY = max(M.padding, snapDown(mergeTop + (mergeBottom - mergeTop - fieldHeight) / 2))
        placed.append(Placed(
            id: .field, size: CGSize(width: M.fieldSize.width, height: fieldHeight), y: fieldY,
            column: fieldColumn, expanded: false))

        func placedCard(_ id: ComposeCardID) -> Placed? { placed.first { $0.id == id } }

        // ── 出力ポート: 着地先カードの中心 Y 順（同じ着地先ならメインが先）──
        var outputPortYs: [ComposeCardID: [CGFloat]] = [:]
        let sourceIDs = orderedUnique(edges.map(\.source.cardID))
        for sourceID in sourceIDs {
            guard let card = placedCard(sourceID) else { continue }
            let indices = edges.indices.filter { edges[$0].source.cardID == sourceID }
            // 向かう先の Y: 迂回するケーブルは差し込んだ帯、直行は着地先カードの中心
            func heading(_ index: Int) -> CGFloat {
                corridorRegionStart[index] ?? centerY(edges[index].target) ?? 0
            }
            let sorted = indices.sorted { a, b in
                let ta = heading(a), tb = heading(b)
                if ta != tb { return ta < tb }
                if edges[a].kind != edges[b].kind { return edges[a].kind == .audio }
                return edges[a].id.raw < edges[b].id.raw
            }
            let start: CGFloat
            if card.expanded, case .performer = sourceID {
                start = card.y + M.performerRowCenterOffset - M.portPitch * CGFloat((sorted.count - 1) / 2)
            } else {
                start = card.y + M.outputPortInset
            }
            var ys: [CGFloat] = []
            for (k, index) in sorted.enumerated() {
                let portY = start + CGFloat(k) * M.portPitch
                edges[index].sourcePortY = portY
                ys.append(portY)
            }
            outputPortYs[sourceID] = ys
        }

        // ── 迂回路のトラック: 帯ごとに出発ポート Y の順（出発ダクトで括弧が入れ子になる）──
        for cut in Set(corridorCut.values) {
            let members = skipIndices.filter { corridorCut[$0] == cut }.sorted { a, b in
                if edges[a].sourcePortY != edges[b].sourcePortY { return edges[a].sourcePortY < edges[b].sourcePortY }
                if edges[a].sourceColumn != edges[b].sourceColumn { return edges[a].sourceColumn < edges[b].sourceColumn }
                return edges[a].id.raw < edges[b].id.raw
            }
            for (k, index) in members.enumerated() {
                guard let start = corridorRegionStart[index] else { continue }
                edges[index].corridorY = start + M.corridorOffset + CGFloat(k) * M.corridorPitch
            }
        }

        // ── 入力ポート: 上流 Y（着地ダクトへの進入 Y）昇順 = トポロジカル・ポート整列 ──
        var inputPortYs: [ComposeCardID: [CGFloat]] = [:]
        for targetID in orderedUnique(edges.map(\.target)) {
            guard let card = placedCard(targetID) else { continue }
            let indices = edges.indices.filter { edges[$0].target == targetID }
            let sorted = indices.sorted { a, b in
                let ea = edges[a].entryYIntoFinalDuct, eb = edges[b].entryYIntoFinalDuct
                if ea != eb { return ea < eb }
                return edges[a].id.raw < edges[b].id.raw
            }
            var ys: [CGFloat] = []
            for (k, index) in sorted.enumerated() {
                let portY = card.y + M.inputPortInset + CGFloat(k) * M.portPitch
                edges[index].targetPortY = portY
                ys.append(portY)
            }
            inputPortYs[targetID] = ys
        }

        // ── ダクトごとのレーン割当 ──
        let ductCount = fieldColumn
        var requestsByDuct: [[FlowCableRouter.LaneRequest]] = Array(repeating: [], count: ductCount)
        for edge in edges {
            let s = edge.sourceColumn, t = edge.targetColumn
            if let corridor = edge.corridorY {
                requestsByDuct[s].append(.init(id: edge.id, entryY: edge.sourcePortY, exitY: corridor))
                requestsByDuct[t - 1].append(.init(id: edge.id, entryY: corridor, exitY: edge.targetPortY))
            } else {
                requestsByDuct[s].append(.init(id: edge.id, entryY: edge.sourcePortY, exitY: edge.targetPortY))
            }
        }
        let laneTables = requestsByDuct.map(FlowCableRouter.assignLanes)

        // ── X: 列幅とダクト幅から左から順に確定 ──
        var columnX: [CGFloat] = []
        var columnRight: [CGFloat] = []
        var x = M.padding
        for col in 0...fieldColumn {
            let width = placed.filter { $0.column == col }.map(\.size.width).max() ?? 0
            columnX.append(x)
            columnRight.append(x + width)
            if col < ductCount {
                x += width + FlowCableRouter.ductWidth(laneCount: laneTables[col].laneCount)
            }
        }
        let ducts = (0..<ductCount).map { ComposeDuct(index: $0, minX: columnRight[$0], maxX: columnX[$0 + 1]) }

        // ── カード矩形（絶対）──
        var cards: [ComposeCardFrame] = []
        var rects: [ComposeCardID: CGRect] = [:]
        for card in placed {
            let rect = CGRect(x: columnX[card.column], y: card.y, width: card.size.width, height: card.size.height)
            rects[card.id] = rect
            cards.append(ComposeCardFrame(
                id: card.id, rect: rect, parent: nil, zElevation: 0, isKnobActive: false,
                isExpanded: card.expanded))
        }

        // ── 展開カードの中身（パターンピル・モジュール）とコンテナ内エッジ ──
        var cables: [ComposeCable] = []
        func moduleFrame(_ module: ComposeModuleInput, rect: CGRect, parent: ComposeCardID) -> ComposeCardFrame {
            let elevated = input.knobElevatedNodeIDs.contains(module.id)
            return ComposeCardFrame(
                id: .module(module.id), rect: rect, parent: parent,
                zElevation: elevated ? 1.0 : 0.0,
                isKnobActive: input.knobActiveNodeIDs.contains(module.id), isExpanded: false)
        }
        func innerCable(_ id: String, _ kind: ComposeSignalKind, from: ComposeCardID, to: ComposeCardID,
                        _ a: CGPoint, _ b: CGPoint, probe: SignalProbePoint?) -> ComposeCable {
            ComposeCable(
                id: ComposeCableID(raw: "in:\(id)"), kind: kind, from: from, to: to, points: [a, b],
                isExternal: false, probe: probe,
                probeAnchor: probe.map { _ in CGPoint(x: (a.x + b.x) / 2, y: a.y) })
        }

        for performer in input.performers where performer.part == input.selectedPart {
            let parent = ComposeCardID.performer(performer.part)
            // 空パート（所属 0）は中身を持たない — コンテナが「+ このパートにトラックを追加」を出す
            guard let container = rects[parent], let track = performer.focusTrack else { continue }
            let rowCenter = container.minY + M.performerRowCenterOffset
            let pillRect = CGRect(
                x: container.minX + M.innerPadding, y: rowCenter - M.pillSize.height / 2,
                width: M.pillSize.width, height: M.pillSize.height)
            cards.append(ComposeCardFrame(
                id: .patternPill(performer.part), rect: pillRect, parent: parent, zElevation: 0,
                isKnobActive: false, isExpanded: false))
            var previous: (id: ComposeCardID, right: CGFloat, kind: ComposeModuleKind?) =
                (.patternPill(performer.part), pillRect.maxX, nil)
            var moduleX = pillRect.maxX + M.itemGap
            for module in performer.modules {
                let rect = CGRect(
                    x: moduleX, y: rowCenter - M.moduleSize.height / 2,
                    width: M.moduleSize.width, height: M.moduleSize.height)
                cards.append(moduleFrame(module, rect: rect, parent: parent))
                let carriesMIDI = previous.kind == nil || previous.kind == .midiFX
                let link: (ComposeSignalKind, SignalProbePoint?)?
                switch (carriesMIDI, module.kind) {
                case (true, .midiFX), (true, .instrument):
                    let probe: SignalProbePoint
                    if case .module(let prevID) = previous.id, previous.kind == .midiFX {
                        probe = module.kind == .instrument
                            ? .trackInstrumentMIDIInput(track: track)
                            : .trackMIDIFXOutput(track: track, node: prevID)
                    } else {
                        probe = .trackMIDIInput(track: track)
                    }
                    link = (.midi, probe)
                case (false, .audioFX):
                    link = (.audio, audioProbe(after: previous, track: track))
                default:
                    link = nil  // MIDI は Audio FX に入らない / Audio は MIDI FX に戻らない
                }
                if let (kind, probe) = link {
                    cables.append(innerCable(
                        "\(previous.id)->\(ComposeCardID.module(module.id))", kind,
                        from: previous.id, to: .module(module.id),
                        CGPoint(x: previous.right, y: rowCenter), CGPoint(x: rect.minX, y: rowCenter),
                        probe: probe))
                }
                previous = (.module(module.id), rect.maxX, module.kind)
                moduleX = rect.maxX + M.itemGap
            }
            if previous.kind == .instrument || previous.kind == .audioFX {
                cables.append(innerCable(
                    "\(previous.id)->out(\(performer.part.rawValue))", .audio, from: previous.id, to: parent,
                    CGPoint(x: previous.right, y: rowCenter), CGPoint(x: container.maxX, y: rowCenter),
                    probe: audioProbe(after: previous, track: track)))
            }
        }

        for card in placed where card.expanded {
            guard case .bus(let index) = card.id, let bus = busByIndex[index], let rect = rects[card.id] else { continue }
            let rowCenter = rect.minY + M.rowCenterOffset
            var previous: (id: ComposeCardID, right: CGFloat) = (card.id, rect.minX)
            var moduleX = rect.minX + M.itemGap
            for (k, module) in bus.modules.enumerated() {
                let moduleRect = CGRect(
                    x: moduleX, y: rowCenter - M.moduleSize.height / 2,
                    width: M.moduleSize.width, height: M.moduleSize.height)
                cards.append(moduleFrame(module, rect: moduleRect, parent: card.id))
                let probe: SignalProbePoint? = k == 0 ? nil : {
                    if case .module(let prevID) = previous.id { return .busAudioFXOutput(bus: index, node: prevID) }
                    return nil
                }()
                cables.append(innerCable(
                    "\(previous.id)->\(ComposeCardID.module(module.id))", .audio,
                    from: previous.id, to: .module(module.id),
                    CGPoint(x: previous.right, y: rowCenter), CGPoint(x: moduleRect.minX, y: rowCenter),
                    probe: probe))
                previous = (.module(module.id), moduleRect.maxX)
                moduleX = moduleRect.maxX + M.itemGap
            }
            if case .module(let lastID) = previous.id {
                cables.append(innerCable(
                    "\(previous.id)->out(bus(\(index + 1)))", .audio, from: previous.id, to: card.id,
                    CGPoint(x: previous.right, y: rowCenter), CGPoint(x: rect.maxX, y: rowCenter),
                    probe: .busAudioFXOutput(bus: index, node: lastID)))
            }
        }

        // ── 外部ケーブル（直交ハーネス）──
        var passages: [ComposeDuctPassage] = []
        for edge in edges {
            guard let sourceRect = rects[edge.source.cardID], let targetRect = rects[edge.target] else { continue }
            let s = edge.sourceColumn, t = edge.targetColumn
            let start = CGPoint(x: sourceRect.maxX, y: edge.sourcePortY)
            let end = CGPoint(x: targetRect.minX, y: edge.targetPortY)
            var points = [start]
            func lane(_ duct: Int) -> CGFloat? {
                laneTables[duct].lanes[edge.id].map { FlowCableRouter.laneX(ductMinX: ducts[duct].minX, lane: $0) }
            }
            if let corridor = edge.corridorY {
                let firstLane = lane(s)
                let lastLane = lane(t - 1)
                if let firstLane {
                    points.append(CGPoint(x: firstLane, y: edge.sourcePortY))
                    points.append(CGPoint(x: firstLane, y: corridor))
                }
                if let lastLane {
                    points.append(CGPoint(x: lastLane, y: corridor))
                    points.append(CGPoint(x: lastLane, y: edge.targetPortY))
                }
                passages.append(ComposeDuctPassage(
                    ductIndex: s, cableID: edge.id, laneX: firstLane,
                    entryY: edge.sourcePortY, exitY: corridor, isFinalLeg: false))
                if t - 1 > s + 1 {
                    for duct in (s + 1)..<(t - 1) {
                        passages.append(ComposeDuctPassage(
                            ductIndex: duct, cableID: edge.id, laneX: nil,
                            entryY: corridor, exitY: corridor, isFinalLeg: false))
                    }
                }
                passages.append(ComposeDuctPassage(
                    ductIndex: t - 1, cableID: edge.id, laneX: lastLane,
                    entryY: corridor, exitY: edge.targetPortY, isFinalLeg: true))
            } else {
                let only = lane(s)
                if let only {
                    points.append(CGPoint(x: only, y: edge.sourcePortY))
                    points.append(CGPoint(x: only, y: edge.targetPortY))
                }
                passages.append(ComposeDuctPassage(
                    ductIndex: s, cableID: edge.id, laneX: only,
                    entryY: edge.sourcePortY, exitY: edge.targetPortY, isFinalLeg: true))
            }
            points.append(end)
            let simplified = simplify(points)
            let anchor = simplified.count >= 2
                ? CGPoint(x: (simplified[0].x + simplified[1].x) / 2, y: (simplified[0].y + simplified[1].y) / 2)
                : nil
            cables.append(ComposeCable(
                id: edge.id, kind: edge.kind, from: edge.source.cardID, to: edge.target,
                points: simplified, isExternal: true, probe: edge.probe,
                probeAnchor: edge.probe == nil ? nil : anchor))
        }

        // Master 出口の Probe 点 = MASTER → FIELD の Sound 合流ハーネスの最初の線分の中点
        let masterAnchor: CGPoint? = cables.first { $0.from == .master && $0.to == .field }.flatMap { cable in
            cable.points.count >= 2
                ? CGPoint(x: (cable.points[0].x + cable.points[1].x) / 2, y: (cable.points[0].y + cable.points[1].y) / 2)
                : nil
        }
        let maxRight = cards.map(\.rect.maxX).max() ?? 0
        let maxBottom = max(cards.map(\.rect.maxY).max() ?? 0, edges.compactMap(\.corridorY).max() ?? 0)
        let canvas = CGSize(width: maxRight + M.padding, height: maxBottom + M.padding)

        return ComposeFlowLayout(
            cards: cards,
            cables: cables,
            ducts: ducts,
            passages: passages,
            inputPorts: inputPortYs.reduce(into: [:]) { result, entry in
                let x = rects[entry.key]?.minX ?? 0
                result[entry.key] = entry.value.map { CGPoint(x: x, y: $0) }
            },
            outputPorts: outputPortYs.reduce(into: [:]) { result, entry in
                let x = rects[entry.key]?.maxX ?? 0
                result[entry.key] = entry.value.map { CGPoint(x: x, y: $0) }
            },
            masterOutputAnchor: masterAnchor,
            canvasSize: canvas)
    }

    /// Audio の出口エッジの観測点（直前のモジュールの直後）
    private static func audioProbe(
        after previous: (id: ComposeCardID, right: CGFloat, kind: ComposeModuleKind?), track: Int
    ) -> SignalProbePoint? {
        guard case .module(let id) = previous.id else { return nil }
        switch previous.kind {
        case .instrument: return .trackInstrumentOutput(track: track)
        case .audioFX: return .trackAudioFXOutput(track: track, node: id)
        default: return nil
        }
    }

    // MARK: 小道具

    static func snapUp(_ value: CGFloat) -> CGFloat {
        (value / Metrics.grid).rounded(.up) * Metrics.grid
    }

    static func snapDown(_ value: CGFloat) -> CGFloat {
        (value / Metrics.grid).rounded(.down) * Metrics.grid
    }

    /// 連続する重複点・一直線上の中間点を取り除く（レーン = ポート Y の直進など）
    static func simplify(_ points: [CGPoint]) -> [CGPoint] {
        var result: [CGPoint] = []
        for point in points {
            if let last = result.last, abs(last.x - point.x) < 1e-6, abs(last.y - point.y) < 1e-6 { continue }
            if result.count >= 2 {
                let a = result[result.count - 2], b = result[result.count - 1]
                let colinearX = abs(a.x - b.x) < 1e-6 && abs(b.x - point.x) < 1e-6
                let colinearY = abs(a.y - b.y) < 1e-6 && abs(b.y - point.y) < 1e-6
                if colinearX || colinearY {
                    result[result.count - 1] = point
                    continue
                }
            }
            result.append(point)
        }
        return result
    }

    private static func orderedUnique<T: Hashable>(_ values: [T]) -> [T] {
        var seen = Set<T>()
        return values.filter { seen.insert($0).inserted }
    }
}
