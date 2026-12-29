//! シン・Main Window の空間骨格・3時間視点レンズ (`CUStageLens`)・Pseudo-Route 導出の純粋モデル (`design/18`)。

import CreoUI
import Foundation

/// `downEdge`（画面下部ドック）の 3 モード (`Q3 = C`)。
enum DownEdgeMode: String, Codable, CaseIterable, Sendable {
    case tiles
    case miniMixer
    case collapsed

    var icon: String {
        switch self {
        case .tiles: return "square.grid.2x2"
        case .miniMixer: return "slider.vertical.3"
        case .collapsed: return "rectangle.bottomhalf.inset.filled"
        }
    }

    func localizedTitle(in language: AppLanguage) -> String {
        switch self {
        case .tiles:
            return language.text("Tiles", "タイル", "Kacheln")
        case .miniMixer:
            return language.text("Mini Mixer", "ミニミキサー", "Mini-Mixer")
        case .collapsed:
            return language.text("Collapse", "畳む", "Einklappen")
        }
    }
}

/// `leftEdge` `CURail` の Peek 種別（ステージ直行 4 種とは別にドロワーを開く項目）。
enum LeftPeekKind: String, Codable, CaseIterable, Sendable {
    case catalog
    case drafts

    var route: String { "/\(rawValue)" }

    var icon: String {
        switch self {
        case .catalog: return "plus.square.on.square"
        case .drafts: return "tray.full"
        }
    }

    func localizedTitle(in language: AppLanguage) -> String {
        switch self {
        case .catalog:
            return language.text("Plug-in Catalog", "プラグインカタログ", "Plug-in-Katalog")
        case .drafts:
            return language.text("Drafts Shelf", "ドラフト棚", "Entwürfe")
        }
    }
}

/// `rightEdge` `CURail`（インスペクタ・機材面・ログ）の選択項目。
enum RightRailTab: String, Codable, CaseIterable, Sendable {
    case strip
    case roto
    case keystage
    case lpd8
    case log

    var route: String { "/\(rawValue)" }

    var anchor: CURailAnchor {
        self == .log ? .bottom : .top
    }

    var icon: String {
        switch self {
        case .strip: return SurfaceTab.track.icon
        case .roto: return SurfaceTab.roto.icon
        case .keystage: return SurfaceTab.keystage.icon
        case .lpd8: return SurfaceTab.lpd8.icon
        case .log: return "text.alignleft"
        }
    }

    func localizedTitle(in language: AppLanguage) -> String {
        switch self {
        case .strip:
            return language.text("Inspector", "インスペクタ", "Inspektor")
        case .roto:
            return SurfaceTab.roto.localizedTitle(in: language)
        case .keystage:
            return SurfaceTab.keystage.localizedTitle(in: language)
        case .lpd8:
            return SurfaceTab.lpd8.localizedTitle(in: language)
        case .log:
            return language.text("Log", "ログ", "Protokoll")
        }
    }

    init(surfaceTab: SurfaceTab) {
        switch surfaceTab.inspectorTab {
        case .track: self = .strip
        case .roto: self = .roto
        case .keystage: self = .keystage
        case .lpd8: self = .lpd8
        default: self = .strip
        }
    }

    var surfaceTab: SurfaceTab? {
        switch self {
        case .strip: return .track
        case .roto: return .roto
        case .keystage: return .keystage
        case .lpd8: return .lpd8
        case .log: return nil
        }
    }

    var paneID: PaneID? {
        surfaceTab.flatMap(PaneID.init(surface:))
    }
}

/// 左 L-Peek に「いま何を出しているか」(VP 方式: 全 Rail アイコンが自分の L-Peek を開く)。
/// - `.stage`: 現ステージ自身の見出し・説明・専用目次ナビ
/// - `.tool`: 下段ツール棚（Plug-in Catalog / Drafts Shelf）
enum LeftPeekTarget: Equatable, Sendable {
    case stage
    case tool(LeftPeekKind)

    /// `window.kdl` の `left-target` 値（`stage` / `catalog` / `drafts`）
    var savedRawValue: String {
        switch self {
        case .stage: return "stage"
        case .tool(let kind): return kind.rawValue
        }
    }

    init?(savedRawValue raw: String) {
        if raw == "stage" {
            self = .stage
        } else if let kind = LeftPeekKind(rawValue: raw) {
            self = .tool(kind)
        } else {
            return nil
        }
    }
}

/// 左レール 5 動詞ステージ (`Compose / Play / Mix / Edit / Produce`) ごとに独立して記憶・復元される空間姿勢。
struct StageLensPosture: Codable, Equatable, Sendable {
    var leftPeekOpen: Bool
    /// 最後に使った下段ツール（`left-kind`。旧版との往復のため `.stage` 表示中も保持する）
    var leftPeekKind: LeftPeekKind
    /// L-Peek が現ステージ自身のナビを出しているか（`false` = `leftPeekKind` のツール）
    var leftPeekShowsStage: Bool
    var rightPeekOpen: Bool
    var rightTab: RightRailTab
    var downEdgeMode: DownEdgeMode

    init(
        leftPeekOpen: Bool,
        leftPeekKind: LeftPeekKind,
        leftPeekShowsStage: Bool = false,
        rightPeekOpen: Bool,
        rightTab: RightRailTab,
        downEdgeMode: DownEdgeMode
    ) {
        self.leftPeekOpen = leftPeekOpen
        self.leftPeekKind = leftPeekKind
        self.leftPeekShowsStage = leftPeekShowsStage
        self.rightPeekOpen = rightPeekOpen
        self.rightTab = rightTab
        self.downEdgeMode = downEdgeMode
    }

    private enum CodingKeys: String, CodingKey {
        case leftPeekOpen, leftPeekKind, leftPeekShowsStage, rightPeekOpen, rightTab, downEdgeMode
    }

    /// 旧 JSON（`leftPeekShowsStage` 欠落）は「ツール表示」として読む（当時の L-Peek はツール専用）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        leftPeekOpen = try c.decode(Bool.self, forKey: .leftPeekOpen)
        leftPeekKind = try c.decode(LeftPeekKind.self, forKey: .leftPeekKind)
        leftPeekShowsStage = try c.decodeIfPresent(Bool.self, forKey: .leftPeekShowsStage) ?? false
        rightPeekOpen = try c.decode(Bool.self, forKey: .rightPeekOpen)
        rightTab = try c.decode(RightRailTab.self, forKey: .rightTab)
        downEdgeMode = try c.decode(DownEdgeMode.self, forKey: .downEdgeMode)
    }

    var leftPeekTarget: LeftPeekTarget {
        get { leftPeekShowsStage ? .stage : .tool(leftPeekKind) }
        set {
            switch newValue {
            case .stage:
                leftPeekShowsStage = true
            case .tool(let kind):
                leftPeekShowsStage = false
                leftPeekKind = kind
            }
        }
    }

    static func defaultPosture(for stage: WorkspaceTab) -> StageLensPosture {
        switch stage {
        case .compose:
            return StageLensPosture(
                leftPeekOpen: false,
                leftPeekKind: .catalog,
                leftPeekShowsStage: true,
                rightPeekOpen: true,
                rightTab: .strip,
                downEdgeMode: .tiles
            )
        case .play, .mix, .edit:
            return StageLensPosture(
                leftPeekOpen: false,
                leftPeekKind: .catalog,
                leftPeekShowsStage: true,
                rightPeekOpen: false,
                rightTab: .strip,
                downEdgeMode: .tiles
            )
        case .produce:
            return StageLensPosture(
                leftPeekOpen: false,
                leftPeekKind: .catalog,
                leftPeekShowsStage: true,
                rightPeekOpen: true,
                rightTab: .strip,
                downEdgeMode: .miniMixer
            )
        }
    }
}

/// シン・Main Window 全体の 1 軸 5 動詞ステージ状態機械 (`data` + `calculations`)。
struct ShinStageShellState: Codable, Equatable, Sendable {
    var workspaceTab: WorkspaceTab
    var postures: [String: StageLensPosture]

    init(
        workspaceTab: WorkspaceTab = .compose,
        postures: [String: StageLensPosture] = [:]
    ) {
        self.workspaceTab = workspaceTab
        var normalized = postures
        if let legacyPerform = normalized["perform"], normalized[WorkspaceTab.play.rawValue] == nil {
            normalized[WorkspaceTab.play.rawValue] = legacyPerform
        }
        normalized.removeValue(forKey: "perform")
        if normalized[workspaceTab.rawValue] == nil {
            normalized[workspaceTab.rawValue] = StageLensPosture.defaultPosture(for: workspaceTab)
        }
        self.postures = normalized
    }

    var currentPosture: StageLensPosture {
        get {
            postures[workspaceTab.rawValue] ?? StageLensPosture.defaultPosture(for: workspaceTab)
        }
        set {
            postures[workspaceTab.rawValue] = newValue
        }
    }

    /// `Play` ステージ中の破壊的編集ロック (`+FX` / 削除 / 再配線 / スターターセット置換)。
    var isDestructiveEditLocked: Bool {
        workspaceTab.isPerformanceLocked
    }

    /// メインウィンドウ内の `TextField` 編集許可（`Play` 中はフォーカス奪取を防ぐため `false`）。
    var allowsTextFieldEditing: Bool {
        !workspaceTab.isPerformanceLocked
    }

    /// `Produce` ステージ固有の仕上げ・WAV バウンス導線を表示するか。
    var isProduceStage: Bool {
        workspaceTab.isProduceStage
    }

    /// `PL-4` / `PL-5`: 左 `CURail` の選択 SSOT となる pseudo-route。
    /// 下段ツールを出している間だけツールの route、それ以外（ステージ L-Peek 展開中・畳み中）は現ステージの route。
    /// 畳み中も現ステージのアイコンは点灯したまま、`peekOpen == false` で L-Peek が 0pt に畳まれる。
    var leftPathname: String {
        let posture = currentPosture
        if posture.leftPeekOpen, case .tool(let kind) = posture.leftPeekTarget {
            return kind.route
        }
        return "/\(workspaceTab.rawValue)"
    }

    /// `PL-4` / `PL-5`: 右 `CURail` の選択 SSOT となる pseudo-route。
    /// ドロワーが畳まれている間は空文字列を返し、閉じたドロワーのアイコンが点灯し続けないようにする。
    var rightPathname: String {
        let posture = currentPosture
        return posture.rightPeekOpen ? posture.rightTab.route : ""
    }

    /// 5 動詞ステージ (`Compose / Play / Mix / Edit / Produce`) を切り替える。
    /// 現在ステージの空間姿勢を保存し、移動先ステージの保存済み姿勢（未訪問なら既定姿勢）を復元する。
    mutating func selectStage(_ next: WorkspaceTab) {
        postures[workspaceTab.rawValue] = currentPosture
        workspaceTab = next
        if postures[next.rawValue] == nil {
            postures[next.rawValue] = StageLensPosture.defaultPosture(for: next)
        }
    }

    mutating func navigateLeftRail(route: String, dismissingMetaFocus meta: inout MetaFocusState) {
        meta.dismiss()
        navigateLeftRail(route: route)
    }

    /// 左 Rail クリックの遷移（VP 方式: 押したアイコンが自分の L-Peek を開き、同じアイコンの再押下で畳む）。
    /// - 別ステージ: ステージを切り替え、そのステージの L-Peek を必ず開く
    /// - 現ステージ: ツール表示中 → ステージ L-Peek へ切替 / ステージ表示中 → 畳む / 畳み中 → 開く
    /// - 下段ツール（`/catalog` / `/drafts`）: ステージは変えず、同じツール表示中なら畳む・それ以外はそのツールを開く
    mutating func navigateLeftRail(route: String) {
        let trimmed = route.hasPrefix("/") ? String(route.dropFirst()) : route
        if let stage = WorkspaceTab.fromSavedRawValue(trimmed) {
            if stage != workspaceTab {
                selectStage(stage)
                var posture = currentPosture
                posture.leftPeekTarget = .stage
                posture.leftPeekOpen = true
                currentPosture = posture
                return
            }
            var posture = currentPosture
            if posture.leftPeekOpen && posture.leftPeekTarget == .stage {
                posture.leftPeekOpen = false
            } else {
                posture.leftPeekTarget = .stage
                posture.leftPeekOpen = true
            }
            currentPosture = posture
            return
        }
        if let peek = LeftPeekKind(rawValue: trimmed) {
            var posture = currentPosture
            if posture.leftPeekOpen && posture.leftPeekTarget == .tool(peek) {
                posture.leftPeekOpen = false
            } else {
                posture.leftPeekTarget = .tool(peek)
                posture.leftPeekOpen = true
            }
            currentPosture = posture
        }
    }

    mutating func navigateRightRail(route: String) {
        let trimmed = route.hasPrefix("/") ? String(route.dropFirst()) : route
        guard let tab = RightRailTab(rawValue: trimmed) else { return }
        var posture = currentPosture
        if posture.rightPeekOpen && posture.rightTab == tab {
            posture.rightPeekOpen = false
        } else {
            posture.rightTab = tab
            posture.rightPeekOpen = true
        }
        currentPosture = posture
    }

    mutating func setDownEdgeMode(_ mode: DownEdgeMode) {
        var posture = currentPosture
        posture.downEdgeMode = mode
        currentPosture = posture
    }

    mutating func setRightPeekOpen(_ open: Bool) {
        var posture = currentPosture
        posture.rightPeekOpen = open
        currentPosture = posture
    }

    mutating func setLeftPeekOpen(_ open: Bool) {
        var posture = currentPosture
        posture.leftPeekOpen = open
        currentPosture = posture
    }
}

// MARK: - Left Peek AU Catalog Browser & Drafts Shelf Pure Models (S6)

/// 左 Peek カタログブラウザの種別フィルタ。
enum CatalogKindFilter: String, Codable, CaseIterable, Sendable {
    case all
    case instruments
    case midiFX
    case audioFX

    func localizedTitle(in language: AppLanguage) -> String {
        switch self {
        case .all:
            return language.text("All", "すべて", "Alle")
        case .instruments:
            return language.text("Inst", "音源", "Inst")
        case .midiFX:
            return "MIDI"
        case .audioFX:
            return "FX"
        }
    }

    func matches(_ kind: PluginKind) -> Bool {
        switch self {
        case .all: return true
        case .instruments: return kind == .instrument
        case .midiFX: return kind == .midiFX
        case .audioFX: return kind == .audioFX
        }
    }
}

/// カタログからのワンクリック挿入先。
enum CatalogInsertionTarget: Equatable, Sendable {
    case track(Int)
    case bus(Int)
    case master

    var shortLabel: String {
        switch self {
        case .track(let idx): return "T\(idx + 1)"
        case .bus(let idx): return "B\(idx + 1)"
        case .master: return "Master"
        }
    }
}

/// メーカー別に整理されたカタログセクション。
struct CatalogVendorSection: Equatable, Identifiable {
    let manufacturer: String
    let items: [InstrumentComponent]

    var id: String { manufacturer }
}

/// 左 Peek AU カタログブラウザの純粋検索・グルーピング・挿入先解決ロジック。
enum PluginCatalogBrowserModel {
    static func filterAndGroup(
        instruments: [InstrumentComponent],
        midiFX: [InstrumentComponent],
        audioFX: [InstrumentComponent],
        filter: CatalogKindFilter,
        query: String
    ) -> [CatalogVendorSection] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var combined: [InstrumentComponent] = []
        if filter == .all || filter == .instruments {
            combined.append(contentsOf: instruments)
        }
        if filter == .all || filter == .midiFX {
            combined.append(contentsOf: midiFX)
        }
        if filter == .all || filter == .audioFX {
            combined.append(contentsOf: audioFX)
        }

        let filtered: [InstrumentComponent]
        if trimmed.isEmpty {
            filtered = combined
        } else {
            filtered = combined.filter { comp in
                comp.name.localizedCaseInsensitiveContains(trimmed)
                    || comp.manufacturer.localizedCaseInsensitiveContains(trimmed)
            }
        }

        let grouped = Dictionary(grouping: filtered, by: \.manufacturer)
        return grouped.keys.sorted().map { vendor in
            let sortedItems = (grouped[vendor] ?? []).sorted { lhs, rhs in
                if lhs.name != rhs.name {
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
                return lhs.kind.rawValue < rhs.kind.rawValue
            }
            return CatalogVendorSection(manufacturer: vendor, items: sortedItems)
        }
    }

    /// 選択中ストリップ（Track / Bus / Master）とプラグイン種別から実際の挿入先を解決する。
    /// Bus / Master は Audio FX 専用のため、Instrument / MIDI FX は現在の鍵盤選択 Track へ安全にフォールバックする。
    static func resolvedDestination(
        for kind: PluginKind,
        activeTarget: CatalogInsertionTarget,
        fallbackTrackIndex: Int
    ) -> CatalogInsertionTarget {
        switch kind {
        case .audioFX:
            return activeTarget
        case .instrument, .midiFX:
            switch activeTarget {
            case .track(let idx):
                return .track(idx)
            case .bus, .master:
                return .track(fallbackTrackIndex)
            }
        }
    }
}

/// Draft 1 着分の直列スタック構成サマリ（左 Peek Draft 棚の表示用純粋導出）。
struct DraftShelfSummary: Equatable, Sendable {
    let hasInstrument: Bool
    let midiFXCount: Int
    let audioFXCount: Int
    let mappedKnobCount: Int

    init(draft: Draft) {
        self.hasInstrument = draft.componentType != 0
        self.midiFXCount = draft.midiFX?.count ?? 0
        self.audioFXCount = draft.audioFX?.count ?? 0
        self.mappedKnobCount = draft.knobs?.count ?? 0
    }

    var chainBadgeText: String {
        var parts: [String] = []
        if midiFXCount > 0 {
            parts.append("\(midiFXCount) MIDI")
        }
        if hasInstrument {
            parts.append("Inst")
        }
        if audioFXCount > 0 {
            parts.append("\(audioFXCount) FX")
        }
        return parts.isEmpty ? "Empty" : parts.joined(separator: " · ")
    }
}
