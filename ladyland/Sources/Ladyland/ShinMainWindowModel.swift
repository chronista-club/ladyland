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
            return language.text("Strip", "ストリップ", "Kanalzug")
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

/// 各時間視点レンズ (`Compose` / `Perform` / `Produce`) ごとに独立して記憶・復元される空間姿勢。
struct StageLensPosture: Codable, Equatable, Sendable {
    var leftPeekOpen: Bool
    var leftPeekKind: LeftPeekKind
    var rightPeekOpen: Bool
    var rightTab: RightRailTab
    var downEdgeMode: DownEdgeMode

    static func defaultPosture(for lens: CUStageLens) -> StageLensPosture {
        switch lens {
        case .compose:
            return StageLensPosture(
                leftPeekOpen: false,
                leftPeekKind: .catalog,
                rightPeekOpen: true,
                rightTab: .strip,
                downEdgeMode: .tiles
            )
        case .perform:
            return StageLensPosture(
                leftPeekOpen: false,
                leftPeekKind: .catalog,
                rightPeekOpen: false,
                rightTab: .strip,
                downEdgeMode: .tiles
            )
        case .produce:
            return StageLensPosture(
                leftPeekOpen: false,
                leftPeekKind: .catalog,
                rightPeekOpen: true,
                rightTab: .strip,
                downEdgeMode: .miniMixer
            )
        }
    }
}

/// シン・Main Window 全体の純粋レイアウト・レンズ状態機械 (`data` + `calculations`)。
struct ShinStageShellState: Codable, Equatable, Sendable {
    var lens: CUStageLens
    var workspaceTab: WorkspaceTab
    var postures: [String: StageLensPosture]

    init(
        lens: CUStageLens = .compose,
        workspaceTab: WorkspaceTab = .play,
        postures: [String: StageLensPosture] = [:]
    ) {
        self.lens = lens
        self.workspaceTab = workspaceTab
        self.postures = postures
        if self.postures[lens.rawValue] == nil {
            self.postures[lens.rawValue] = StageLensPosture.defaultPosture(for: lens)
        }
    }

    var currentPosture: StageLensPosture {
        get {
            postures[lens.rawValue] ?? StageLensPosture.defaultPosture(for: lens)
        }
        set {
            postures[lens.rawValue] = newValue
        }
    }

    /// `Perform` レンズ中の破壊的編集ロック (`+FX` / 削除 / 再配線)。
    var isDestructiveEditLocked: Bool {
        lens.isPerformanceLocked
    }

    /// メインウィンドウ内の `TextField` 編集許可（`Perform` 中はフォーカス奪取を防ぐため `false`）。
    var allowsTextFieldEditing: Bool {
        !lens.isPerformanceLocked
    }

    /// `PL-4`: 左 `CURail` の選択 SSOT となる pseudo-route。
    var leftPathname: String {
        let posture = currentPosture
        if posture.leftPeekOpen {
            return posture.leftPeekKind.route
        }
        return "/\(workspaceTab.rawValue)"
    }

    /// `PL-4` / `PL-5`: 右 `CURail` の選択 SSOT となる pseudo-route。
    /// ドロワーが畳まれている間は空文字列を返し、閉じたドロワーのアイコンが点灯し続けないようにする。
    var rightPathname: String {
        let posture = currentPosture
        return posture.rightPeekOpen ? posture.rightTab.route : ""
    }

    mutating func selectLens(_ next: CUStageLens) {
        // 現在のレンズの姿勢を確実に確定させた上で次レンズの保存済み姿勢（未訪問なら既定姿勢）へ移る
        postures[lens.rawValue] = currentPosture
        lens = next
        if postures[next.rawValue] == nil {
            postures[next.rawValue] = StageLensPosture.defaultPosture(for: next)
        }
    }

    mutating func navigateLeftRail(route: String) {
        let trimmed = route.hasPrefix("/") ? String(route.dropFirst()) : route
        if let stage = WorkspaceTab(rawValue: trimmed) {
            workspaceTab = stage
            var posture = currentPosture
            posture.leftPeekOpen = false
            currentPosture = posture
            return
        }
        if let peek = LeftPeekKind(rawValue: trimmed) {
            var posture = currentPosture
            if posture.leftPeekOpen && posture.leftPeekKind == peek {
                posture.leftPeekOpen = false
            } else {
                posture.leftPeekKind = peek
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

extension CUStageLens {
    func localizedSubtitle(in language: AppLanguage) -> String {
        switch self {
        case .compose:
            return language.text(
                "Build patches, chains & macro mappings",
                "仕込み・チェーン構築・マクロ割当",
                "Patches, Ketten & Makro-Zuweisungen aufbauen"
            )
        case .perform:
            return language.text(
                "Live stage — destructive edits & text fields locked",
                "本番演奏 — 破壊的編集とテキスト入力をロック",
                "Live-Bühne — destruktive Änderungen & Textfelder gesperrt"
            )
        case .produce:
            return language.text(
                "Mix balance, Master WAV bounce & snapshot finalize",
                "ミックス調整・Master WAV バウンス・スナップショット確定",
                "Mix-Balance, Master-WAV-Bounce & Snapshot-Finalisierung"
            )
        }
    }
}
