//! 起動時のウィンドウ配置（mako 裁定 2026-08-01「フルスクリーンか、
//! ウィンドウモード（スクリーン、位置、フォールバックあり）」）。
//!
//! 従来は内蔵ディスプレイへ問答無用でフルスクリーンだった。これを
//! **モード + 画面 + 位置の記憶**に置き換える。既定は従来どおり
//! 内蔵フルスクリーン（保存が無い = 初回起動は今までと同じ絵）。
//!
//! 保存先を rack.json と分ける理由: rack.json は「セット一式の持ち運び =
//! このファイル 1 個」（docs/live-setup §0）。**ウィンドウ配置はマシン固有**で、
//! 別の Mac へラックを持って行ったときに付いて来てはいけない。加えて
//! rack.json は 10MB 級で、起動直後に配置だけのために復号したくない。
//!
//! 画面が消えている（外部モニタを外した / 解像度が変わった）ときの
//! フォールバックは fail-open（design/05 原則 1）: 保存画面 → 内蔵 → 先頭。
//! 枠が画面外に落ちていたら押し戻す — 「起動したのに窓が見えない」を作らない。

import AppKit
import Combine
import CreoUI

enum WindowMode: String, Codable, CaseIterable {
    case fullscreen
    case windowed
}

/// 左レール 1 軸の 5 動詞ステージ (`Compose / Play / Mix / Edit / Produce`、`1 = B` 裁定)。
/// 旧 `window.json` / `window.kdl` の `"mixer"`, `"story"`, `"studio"` や旧 `stageLens` 付き設定も後方互換で読み替える。
enum WorkspaceTab: String, CaseIterable, Sendable {
    case compose, play, mix, edit, produce

    var title: String {
        switch self {
        case .compose: "Compose"
        case .play: "Play"
        case .mix: "Mix"
        case .edit: "Edit"
        case .produce: "Produce"
        }
    }

    var icon: String {
        switch self {
        case .compose: "square.stack.3d.up"
        case .play: "pianokeys.inverse"
        case .mix: "slider.vertical.3"
        case .edit: "waveform.path.ecg"
        case .produce: "waveform.badge.mic"
        }
    }

    func localizedTitle(in language: AppLanguage) -> String {
        switch self {
        case .compose: language.text("Compose", "Compose", "Compose")
        case .play: language.text("Play", "Play", "Play")
        case .mix: language.text("Mix", "Mix", "Mix")
        case .edit: language.text("Edit", "Edit", "Edit")
        case .produce: language.text("Produce", "Produce", "Produce")
        }
    }

    func localizedTooltip(in language: AppLanguage) -> String {
        switch self {
        case .compose:
            return language.text(
                "Compose — Build chains, load plug-ins & map macros",
                "Compose — 直列チェーン構築・音源ロード・マクロ割当",
                "Compose — Ketten aufbauen, Plug-ins laden & Makros zuweisen"
            )
        case .play:
            return language.text(
                "Play — Maximized live stage (destructive edits & text fields locked)",
                "Play — 最大化ステージ（破壊的編集・テキスト入力をロック）",
                "Play — Maximierte Live-Bühne (destruktive Änderungen & Textfelder gesperrt)"
            )
        case .mix:
            return language.text(
                "Mix — 64-Track ⇄ Bus 1–8 + Master mixer",
                "Mix — 64 Track ⇄ Bus 1–8 + Master フルミキサー",
                "Mix — 64-Track ⇄ Bus 1–8 + Master-Mixer"
            )
        case .edit:
            return language.text(
                "Edit — Story pattern & timeline editor",
                "Edit — パターン・タイムライン編集",
                "Edit — Story-Pattern- & Timeline-Editor"
            )
        case .produce:
            return language.text(
                "Produce — Master WAV Bounce, Mini Mixer & Snapshot finalize",
                "Produce — Master WAV バウンス・Mini Mixer・スナップショット確定",
                "Produce — Master-WAV-Bounce, Mini-Mixer & Snapshot-Finalisierung"
            )
        }
    }

    var paneID: PaneID? {
        switch self {
        case .compose, .play, .produce: nil
        case .mix: .xtouch
        case .edit: .story
        }
    }

    var isPerformanceLocked: Bool {
        self == .play
    }

    var isProduceStage: Bool {
        self == .produce
    }
}

extension WorkspaceTab: Codable {
    static func fromSavedRawValue(_ raw: String) -> WorkspaceTab? {
        if let direct = WorkspaceTab(rawValue: raw) {
            return direct
        }
        switch raw {
        case "mixer": return .mix
        case "story": return .edit
        case "studio": return .compose
        case "perform": return .play
        default: return nil
        }
    }

    /// 旧 3×4 構成 (`stageLens` + `workspaceTab`) からの起動復元マイグレーションを含む解決。
    static func resolveFromPreferences(
        workspaceTab: WorkspaceTab?,
        legacyStageLens: CUStageLens?
    ) -> WorkspaceTab {
        if let lens = legacyStageLens {
            // 旧設定で workspaceTab が未設定、または旧既定 "play"（チェーン画面）で保存されていた場合は、
            // 実際の作業モードを表していた stageLens (compose / perform / produce) を対応する動詞へ引き継ぐ
            if workspaceTab == nil || workspaceTab == .play {
                switch lens {
                case .compose: return .compose
                case .perform: return .play
                case .produce: return .produce
                }
            }
        }
        return workspaceTab ?? .compose
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let value = Self.fromSavedRawValue(raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unknown WorkspaceTab: \(raw)"
            )
        }
        self = value
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// ワークスペース上部タブバー右側に統合する演奏状態バッジの純粋導出。
struct WorkspaceHUD: Equatable {
    var clockBPM: Double?
    var internalBPM: Double = 120.0
    var tempoSyncEnabled: Bool = true
    var transport: TransportReadout?
    var latchEngaged: Bool = false
    var latchSustaining: Int = 0

    var bpmText: String? {
        clockBPM.map { String(format: "%.1f", $0) }
    }

    var effectiveBPMText: String {
        String(format: "%.1f", clockBPM ?? internalBPM)
    }

    var transportText: String? {
        guard let transport else { return nil }
        return transport.barBeatText ?? transport.elapsedText
    }


    var latchText: String? { latchText(in: .ja) }

    func latchText(in language: AppLanguage) -> String? {
        guard latchEngaged else { return nil }
        switch latchSustaining {
        case ...0: return language.text("Holding", "キープ中", "Halten")
        case 1: return language.text("Holding 1 note", "キープ中 1 音", "Hält 1 Note")
        default:
            return language.text("Holding \(latchSustaining) notes", "キープ中 \(latchSustaining) 音",
                                 "Hält \(latchSustaining) Noten")
        }
    }
}

/// window.json と Pane が参照する面（mako 裁定 2026-08-06 → `Surface` の doc）。
///
/// ⚠️ **raw 値は `window.json` に保存される**。変えると保存済みの設定が
/// 読めなくなり、画面配置ごと既定へ落ちる（`WindowStore.load` は decode 失敗で
/// ファイルを捨てる）。**追加は安全・削除と改名は危険** — テストで固定してある。
///
/// 面ごとに出るものは違う（Keystage / LPD8 は物理像と割り当て、ROTO は
/// デバイスの設定）。**それは面という枠組みでは自然なこと**なので、
/// 見出しで性格を出し分ける必要は無い — タブが機材名を出している
enum SurfaceTab: String, Codable, CaseIterable {
    case track, mixer, xtouch, roto, keystage, lpd8, jack, story

    static let gearTabs: [Self] = [.roto, .keystage, .lpd8]

    /// 旧設定で中央に移った面が選ばれていた場合も Inspector は開ける。
    var inspectorTab: Self {
        Self.gearTabs.contains(self) ? self : .track
    }

    /// タブに出す機材名（Track だけ機材ではなく**選択中の席そのもの**）
    var title: String {
        switch self {
        case .keystage: return "Keystage"
        case .lpd8: return "LPD8"
        case .roto: return "ROTO"
        case .track: return "Track"
        case .mixer: return "Mixer"
        case .xtouch: return "X-Touch"
        case .jack: return "Jack"
        case .story: return "Story"
        }
    }

    func localizedTitle(in language: AppLanguage) -> String {
        switch self {
        case .track: language.text("Track", "トラック", "Track")
        case .mixer: language.text("Mixer", "ミキサー", "Mixer")
        case .jack: language.text("Jack", "結線", "Verkabelung")
        case .story: language.text("Story", "ストーリー", "Story")
        case .keystage, .lpd8, .roto, .xtouch: title
        }
    }

    /// **機材の姿を出すアイコン**（mako 要望 2026-08-07
    /// 「GUI の "面" → FontIcon みたいなところからアイコン選んで」）。
    ///
    /// ⚠️ **文字は消さない。** 機材名は演奏中に**確信を持って選ぶ**ための情報で、
    /// アイコンは**探す速さ**のためのもの — 役割が違うので片方では代わりにならない。
    ///
    /// 選定は実寸 13pt でラスタライズして目視（2026-08-07）:
    ///
    /// | | 選んだもの | なぜ |
    /// |---|---|---|
    /// | Keystage | `pianokeys` | **鍵盤そのもの**。13pt でも黒鍵が判別できる。⚠️ `keyboard` は PC のキーボードで、意味も形も違う（点の集合になって潰れる） |
    /// | LPD8 | `square.grid.3x2.fill` | **8 パッドは 4 列 × 2 段**。SF Symbols に 4x2 は無いので、**横長 2 段**という形が一致する 3x2 を採る。`2x2` は正方形で「パッドの列」に見えず、`4x3` は縦長で向きが違う。⚠️ `circle.grid.2x2` は丸なので**ノブに見えて ROTO と紛れる** |
    /// | ROTO | `dial.medium.fill` | **ノブ**。指針と目盛りが 13pt でも残る。⚠️ `dial.low` / `dial.high` は指針が端を向くので「ある値に設定された状態」に見える。中央なら中立。`circle.dotted` は指針が無く、ノブに見えない |
    /// | Track | `tag.fill` | **名札** — 名前と色を付ける面。機材アイコン 3 つ（形の再現）とは役割が違うので、形ではなく行為（ラベリング）で選ぶ。⚠️ `paintpalette` は色専用に見える（名前・gain も編集する） |
    var icon: String {
        switch self {
        case .keystage: return "pianokeys"
        case .lpd8: return "square.grid.3x2.fill"
        case .roto: return "dial.medium.fill"
        case .track: return "tag.fill"
        // Mixer = 縦フェーダーの列（DAW のミキサーの形）
        case .mixer: return "slider.vertical.3"
        case .xtouch: return "slider.horizontal.3"
        // Jack = 結線 — ケーブルの差込口そのもの
        case .jack: return "cable.connector"
        case .story: return "waveform.path.ecg"
        }
    }
}

/// window.json の中身 = **マシン固有の画面状態**（すべて optional 相当の
/// 緩い読み — 壊れていたら既定へ）。「再起動後も同じ状態」（mako 裁定
/// 2026-08-01）の対象は、ウィンドウ配置に加えて R Area の開閉・タブまで
struct WindowPreferences: Codable, Equatable {
    var mode: WindowMode
    /// ウィンドウ枠 [x, y, width, height]（グローバル座標）。nil = 画面いっぱい
    var frame: [Double]?
    /// 最後にいた画面の UUID（CGDisplayCreateUUIDFromDisplayID）
    var screenUUID: String?
    /// R Area が sidebar か rail か（nil = 開いている）
    var assignSidebarExpanded: Bool?
    /// R Area のタブ（nil = Keystage）
    var assignTab: SurfaceTab?
    /// 中央ワークスペースのタブ（nil = Play）
    var workspaceTab: WorkspaceTab?
    /// Machine-local UI language. Missing values default to English.
    var language: AppLanguage?
    /// R Area 下部のログペインが開いているか（nil = 閉じている）
    var debugLogExpanded: Bool?
    /// 旧 window.json の Main 右列設定。
    var drumPaneExpanded: Bool?

    /// R Area の幅（mako 要望 2026-08-06「R sidebar と Main の表示領域を
    /// ドラッグして、比率を変えて、それを離したときに永続化したい」）
    var assignSidebarWidth: Double?

    /// 左 Peek（Plug-in Catalog / Drafts Shelf）の幅（nil = 272）
    var leftPeekWidth: Double?

    /// `Meta Focus` カード外周のマージン（0〜32 pt、nil = 8 pt）
    var metaFocusMargin: Double?

    /// UI 上にキーボードショートカット刻印を表示するか（nil = true）
    var showKeyboardShortcuts: Bool?

    /// Cue 出力先（nil = In-Place。マシン固有 = 会場の IF 構成ごと。design/19）
    var cueOutput: CueOutputDestination?

    /// `設定 > 操作画面 > Style`: Compose の音の出口（MASTER）の縦位置（nil = middle。design/20）
    var composeDestination: ComposeDestinationAnchor?

    /// Compose の上下分割比率（上段 Node Flow の高さ / 全体。nil = 既定）
    var composeSplit: Double?

    /// Compose 上段 Map（Node Flow）の 0pt 折りたたみ（nil = 展開）
    var composeMapCollapsed: Bool?

    /// Compose 下段 FocusGroup の 0pt 折りたたみ（nil = 展開）
    var composeFocusCollapsed: Bool?

    /// Compose 下段 FocusGroup のピン留めタブ（`PluginNode.id`。nil = タブなし）
    var composeFocusTabs: CUPinnableTabState<ComposeFocusTabID>?

    /// シン・Main Window の最後に選んでいた時間視点レンズ（nil = Compose）
    var stageLens: CUStageLens?

    /// シン・Main Window の全レンズ別カスタム空間姿勢（キーは `CUStageLens.rawValue`）
    var stagePostures: [String: StageLensPosture]?

    /// 切り離した面（ポップアウト）の置き場。キーは `PaneID.rawValue`。
    /// optional なので導入前の window.json もそのまま読める（2026-09-12）
    var panes: [String: PanePlacement]?

    /// 机の上の機材の置き場（`DeskGear.rawValue` → 0-1 の机座標。2026-10-01）。
    /// マシン固有 = 会場ごとの配置。無ければ既定の並び（奥 Mixer / 中 LPD8 / 手前 鍵盤）
    var desk: [String: DeskPlacement]?

    /// 机で載せた仮想の部品（`VirtualComponent.rawValue` → セクション id。
    /// 2026-10-04）。機材の組み合わせは会場ごとなのでマシン固有に置く
    var docks: [String: String]?

    static let `default` = WindowPreferences(mode: .fullscreen, frame: nil, screenUUID: nil)
}

/// **サイドバーから切り離せる面**（mako 火花 2026-09-12「別ウィンドウに分けたい
/// Pane あるんだよな。一枚の広い画面で設定したいやつ。機材の繋げる Editor とか」）。
///
/// Track は選択に張り付く面なので対象外。⚠️ raw 値は `window.json` に入る —
/// `SurfaceTab` と同じく**追加は安全・改名は危険**（テストで固定）
enum PaneID: String, Codable, CaseIterable {
    case jack, keystage, lpd8, roto, mixer, xtouch, story

    init?(surface: SurfaceTab) {
        switch surface {
        case .jack: self = .jack
        case .story: self = .story
        case .keystage: self = .keystage
        case .lpd8: self = .lpd8
        case .roto: self = .roto
        case .mixer: self = .mixer
        case .xtouch: self = .xtouch
        case .track: return nil
        }
    }

    var surface: SurfaceTab {
        switch self {
        case .jack: return .jack
        case .story: return .story
        case .keystage: return .keystage
        case .lpd8: return .lpd8
        case .roto: return .roto
        case .mixer: return .mixer
        case .xtouch: return .xtouch
        }
    }

    var title: String { surface.title }

    func localizedTitle(in language: AppLanguage) -> String { surface.localizedTitle(in: language) }

    /// 初回に開くときの寸法（Jack は 3 列の結線図が収まる幅）
    var defaultSize: CGSize {
        switch self {
        // Jack は結線図 + 机（2.5D）が縦に並ぶ
        case .jack: return CGSize(width: 960, height: 900)
        case .story: return CGSize(width: 940, height: 700)
        case .keystage, .lpd8, .roto: return CGSize(width: 720, height: 640)
        // 8 本のストリップ（64pt + 間隔）が横に収まる幅
        case .mixer: return CGSize(width: 640, height: 360)
        case .xtouch: return CGSize(width: 900, height: 560)
        }
    }

    var minimumSize: CGSize {
        switch self {
        case .jack: return CGSize(width: 720, height: 400)
        case .story: return CGSize(width: 720, height: 420)
        case .keystage, .lpd8, .roto: return CGSize(width: 480, height: 400)
        case .mixer: return CGSize(width: 600, height: 280)
        case .xtouch: return CGSize(width: 600, height: 500)
        }
    }
}

/// 切り離した面 1 枚の置き場（主ウィンドウの frame / screenUUID と同じ流儀）
struct PanePlacement: Codable, Equatable {
    var frame: [Double]?
    var screenUUID: String?
    /// 終了時に開いていたか（次回起動で開き直す）
    var open: Bool
}

enum PaneWindowPlacement {
    /// 保存 → 画面の fail-open（保存画面 → 内蔵 → 先頭）→ 枠の押し戻し。
    /// 保存が無ければ面の既定サイズで画面中央
    static func resolve(_ saved: PanePlacement?, pane: PaneID, screens: [ScreenInfo])
        -> WindowLanding?
    {
        guard let screen = WindowPlacement.targetScreen(saved?.screenUUID, screens: screens)
        else { return nil }
        let visible = screen.visibleFrame
        let frame: CGRect
        if let values = saved?.frame, values.count == 4, values[2] > 0, values[3] > 0 {
            frame = fitting(
                CGRect(x: values[0], y: values[1], width: values[2], height: values[3]),
                into: visible, minimum: pane.minimumSize)
        } else {
            let size = pane.defaultSize
            frame = CGRect(
                x: visible.midX - size.width / 2, y: visible.midY - size.height / 2,
                width: size.width, height: size.height)
        }
        return WindowLanding(screenUUID: screen.uuid, frame: frame, fullscreen: false)
    }

    /// `WindowPlacement.fitting` の最小サイズ可変版
    static func fitting(_ frame: CGRect, into visible: CGRect, minimum: CGSize) -> CGRect {
        let size = CGSize(
            width: min(max(frame.width, minimum.width), visible.width),
            height: min(max(frame.height, minimum.height), visible.height))
        let x = min(max(frame.minX, visible.minX), visible.maxX - size.width)
        let y = min(max(frame.minY, visible.minY), visible.maxY - size.height)
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }
}

/// 画面 1 枚の素性（純関数に渡すための値型 — AppKit 非依存でテストできる）
struct ScreenInfo: Equatable {
    let uuid: String
    let isBuiltin: Bool
    let visibleFrame: CGRect
}

/// 着地先（純関数の答え）
struct WindowLanding: Equatable {
    let screenUUID: String
    let frame: CGRect
    let fullscreen: Bool
}

/// 配置の決定 — 純関数（テスト対象）
enum WindowPlacement {
    /// ウィンドウの最小サイズ（ContentView の minWidth/minHeight と対）
    static let minimumSize = CGSize(width: 1280, height: 420)

    /// 保存値 + 現在の画面構成 → 着地先。画面が 1 枚も無ければ nil（fail-open）
    static func resolve(_ prefs: WindowPreferences?, screens: [ScreenInfo]) -> WindowLanding? {
        guard let screen = targetScreen(prefs?.screenUUID, screens: screens) else { return nil }
        let prefs = prefs ?? .default
        guard prefs.mode == .windowed else {
            // フルスクリーンは画面の選択だけが問題 — 枠は画面が決める
            return WindowLanding(
                screenUUID: screen.uuid, frame: screen.visibleFrame, fullscreen: true)
        }
        return WindowLanding(
            screenUUID: screen.uuid,
            frame: fitting(savedFrame(prefs.frame), into: screen.visibleFrame),
            fullscreen: false)
    }

    /// 保存画面 → 内蔵 → 先頭（fail-open の 3 段）
    static func targetScreen(_ uuid: String?, screens: [ScreenInfo]) -> ScreenInfo? {
        if let uuid, let saved = screens.first(where: { $0.uuid == uuid }) { return saved }
        return screens.first(where: \.isBuiltin) ?? screens.first
    }

    private static func savedFrame(_ values: [Double]?) -> CGRect? {
        guard let values, values.count == 4, values[2] > 0, values[3] > 0 else { return nil }
        return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
    }

    /// 枠を画面に収める。保存が無ければ画面いっぱい（= Air 画面で最大化）。
    /// 画面より大きい / はみ出しているときは縮めて押し戻す —
    /// 外部モニタを外した後に「窓が画面外にいて見えない」を作らないため
    static func fitting(_ frame: CGRect?, into visible: CGRect) -> CGRect {
        guard let frame else { return visible }
        let size = CGSize(
            width: min(max(frame.width, minimumSize.width), visible.width),
            height: min(max(frame.height, minimumSize.height), visible.height))
        let x = min(max(frame.minX, visible.minX), visible.maxX - size.width)
        let y = min(max(frame.minY, visible.minY), visible.maxY - size.height)
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }
}

/// window.kdl の読み書き（旧 window.json からの自動移行フォールバック付き。
/// 小さいので同期で読む — 起動直後に必要）
enum WindowStore {
    static var url: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        )[0]
        return base.appendingPathComponent("ladyland/window.kdl")
    }

    static func load(from source: URL = url) -> WindowPreferences? {
        if let data = try? Data(contentsOf: source) {
            if source.pathExtension.lowercased() == "json" {
                return try? JSONDecoder().decode(WindowPreferences.self, from: data)
            }
            guard let text = String(data: data, encoding: .utf8),
                  let nodes = try? KDLMini.parse(text)
            else { return nil }
            return WindowPreferences.decodeKDL(nodes)
        }
        // window.kdl がまだ無い場合は、同階層の旧 window.json から自動フォールバック読み込みする
        if source.pathExtension.lowercased() == "kdl" {
            let legacyJSON = source.deletingPathExtension().appendingPathExtension("json")
            if let data = try? Data(contentsOf: legacyJSON) {
                return try? JSONDecoder().decode(WindowPreferences.self, from: data)
            }
        }
        return nil
    }

    static func save(_ prefs: WindowPreferences, to destination: URL = url) throws {
        let dir = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if destination.pathExtension.lowercased() == "json" {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            let data = try encoder.encode(prefs)
            try data.write(to: destination, options: .atomic)
            return
        }
        let text = "// ladyland window state (machine-local)\n" + KDLMini.emit([prefs.kdlNode()])
        try Data(text.utf8).write(to: destination, options: .atomic)
    }
}

extension WindowPreferences {
    func kdlNode() -> KDLNode {
        var props: [String: KDLValue] = [
            "mode": .string(mode.rawValue)
        ]
        if let screenUUID { props["screen-uuid"] = .string(screenUUID) }
        if let assignSidebarExpanded { props["assign-sidebar-expanded"] = .bool(assignSidebarExpanded) }
        if let assignTab { props["assign-tab"] = .string(assignTab.rawValue) }
        if let workspaceTab { props["workspace-tab"] = .string(workspaceTab.rawValue) }
        if let language { props["language"] = .string(language.rawValue) }
        if let debugLogExpanded { props["debug-log-expanded"] = .bool(debugLogExpanded) }
        if let drumPaneExpanded { props["drum-pane-expanded"] = .bool(drumPaneExpanded) }
        if let assignSidebarWidth, assignSidebarWidth.isFinite {
            props["assign-sidebar-width"] = .double(assignSidebarWidth)
        }
        if let leftPeekWidth, leftPeekWidth.isFinite {
            props["left-peek-width"] = .double(leftPeekWidth)
        }
        if let metaFocusMargin, metaFocusMargin.isFinite {
            props["meta-focus-margin"] = .double(metaFocusMargin)
        }
        if let showKeyboardShortcuts {
            props["show-keyboard-shortcuts"] = .bool(showKeyboardShortcuts)
        }
        if let cueOutput {
            props["cue-output"] = .string(cueOutput.persistedString)
        }
        if let stageLens { props["stage-lens"] = .string(stageLens.rawValue) }

        var children: [KDLNode] = []
        // 操作画面の Style 属性群（design/20）。属性を足すときは style ノードの prop を増やす
        if let composeDestination {
            children.append(KDLNode(name: "style", props: ["compose-destination": .string(composeDestination.rawValue)]))
        }
        if composeSplit != nil || composeMapCollapsed != nil || composeFocusCollapsed != nil || composeFocusTabs != nil {
            var composeProps: [String: KDLValue] = [:]
            if let composeSplit, composeSplit.isFinite { composeProps["split"] = .double(composeSplit) }
            if let composeMapCollapsed { composeProps["map-collapsed"] = .bool(composeMapCollapsed) }
            if let composeFocusCollapsed { composeProps["focus-collapsed"] = .bool(composeFocusCollapsed) }
            var composeChildren: [KDLNode] = []
            if let tabs = composeFocusTabs, !tabs.orderedIDs.isEmpty {
                var tabProps: [String: KDLValue] = [:]
                if let active = tabs.activeID { tabProps["active"] = .string(active.persistedString) }
                if let preview = tabs.previewID { tabProps["preview"] = .string(preview.persistedString) }
                composeChildren.append(KDLNode(
                    name: "focus-tabs", props: tabProps,
                    children: tabs.pinnedIDs.map { KDLNode(name: "pin", args: [.string($0.persistedString)]) }))
            }
            children.append(KDLNode(name: "compose", props: composeProps, children: composeChildren))
        }
        if let frame, frame.allSatisfy(\.isFinite) {
            children.append(KDLNode(name: "frame", args: frame.map(KDLValue.double)))
        }
        if let stagePostures {
            let postureNodes = stagePostures.keys.sorted().compactMap { key -> KDLNode? in
                guard let posture = stagePostures[key] else { return nil }
                return KDLNode(
                    name: "posture",
                    args: [.string(key)],
                    props: [
                        "left-open": .bool(posture.leftPeekOpen),
                        "left-kind": .string(posture.leftPeekKind.rawValue),
                        "left-target": .string(posture.leftPeekTarget.savedRawValue),
                        "right-open": .bool(posture.rightPeekOpen),
                        "right-tab": .string(posture.rightTab.rawValue),
                        "down-edge": .string(posture.downEdgeMode.rawValue),
                    ]
                )
            }
            children.append(KDLNode(name: "postures", children: postureNodes))
        }
        if let panes {
            let paneNodes = panes.keys.sorted().compactMap { key -> KDLNode? in
                guard let pane = panes[key] else { return nil }
                var paneProps: [String: KDLValue] = ["open": .bool(pane.open)]
                if let screenUUID = pane.screenUUID {
                    paneProps["screen-uuid"] = .string(screenUUID)
                }
                var paneChildren: [KDLNode] = []
                if let frame = pane.frame, frame.allSatisfy(\.isFinite) {
                    paneChildren.append(KDLNode(name: "frame", args: frame.map(KDLValue.double)))
                }
                return KDLNode(
                    name: "pane",
                    args: [.string(key)],
                    props: paneProps,
                    children: paneChildren
                )
            }
            children.append(KDLNode(name: "panes", children: paneNodes))
        }
        if let desk {
            let gearNodes = desk.keys.sorted().compactMap { key -> KDLNode? in
                guard let placement = desk[key],
                      placement.x.isFinite,
                      placement.depth.isFinite
                else { return nil }
                return KDLNode(
                    name: "gear",
                    args: [.string(key)],
                    props: [
                        "x": .double(placement.x),
                        "depth": .double(placement.depth),
                    ]
                )
            }
            children.append(KDLNode(name: "desk", children: gearNodes))
        }
        if let docks {
            let dockNodes = docks.keys.sorted().compactMap { key -> KDLNode? in
                guard let section = docks[key] else { return nil }
                return KDLNode(
                    name: "dock",
                    args: [.string(key)],
                    props: ["on": .string(section)]
                )
            }
            children.append(KDLNode(name: "docks", children: dockNodes))
        }
        return KDLNode(name: "window", props: props, children: children)
    }

    static func decodeKDL(_ nodes: [KDLNode]) -> WindowPreferences? {
        guard nodes.count == 1,
              nodes[0].name == "window",
              let modeRaw = nodes[0]["mode"]?.stringValue,
              let mode = WindowMode(rawValue: modeRaw)
        else { return nil }

        let root = nodes[0]
        var prefs = WindowPreferences(mode: mode)
        prefs.screenUUID = root["screen-uuid"]?.stringValue
        prefs.assignSidebarExpanded = root["assign-sidebar-expanded"]?.boolValue
        if let raw = root["assign-tab"]?.stringValue {
            prefs.assignTab = SurfaceTab(rawValue: raw)
        }
        if let raw = root["workspace-tab"]?.stringValue {
            prefs.workspaceTab = WorkspaceTab.fromSavedRawValue(raw)
        }
        if let raw = root["language"]?.stringValue {
            prefs.language = AppLanguage(rawValue: raw)
        }
        prefs.debugLogExpanded = root["debug-log-expanded"]?.boolValue
        prefs.drumPaneExpanded = root["drum-pane-expanded"]?.boolValue
        prefs.assignSidebarWidth = root["assign-sidebar-width"]?.doubleValue
        prefs.leftPeekWidth = root["left-peek-width"]?.doubleValue
        prefs.metaFocusMargin = root["meta-focus-margin"]?.doubleValue
        prefs.showKeyboardShortcuts = root["show-keyboard-shortcuts"]?.boolValue
        prefs.cueOutput = CueOutputDestination(persistedString: root["cue-output"]?.stringValue)
        if let raw = root["stage-lens"]?.stringValue {
            prefs.stageLens = CUStageLens(rawValue: raw)
        }

        // 操作画面（design/20）— 未知の値・壊れた UUID は捨てて読み続ける（fail-open）
        if let style = root.child(named: "style"), let raw = style["compose-destination"]?.stringValue {
            prefs.composeDestination = ComposeDestinationAnchor(rawValue: raw)
        }
        if let compose = root.child(named: "compose") {
            prefs.composeSplit = compose["split"]?.doubleValue.flatMap { $0.isFinite ? $0 : nil }
            prefs.composeMapCollapsed = compose["map-collapsed"]?.boolValue
            prefs.composeFocusCollapsed = compose["focus-collapsed"]?.boolValue
            // 上下同時 0pt（真っ白）は fail-open で回避する（Map を開いて復旧）
            if prefs.composeMapCollapsed == true && prefs.composeFocusCollapsed == true {
                prefs.composeMapCollapsed = nil
            }
            if let tabsNode = compose.child(named: "focus-tabs") {
                let pinned = tabsNode.children(named: "pin").compactMap {
                    $0.args.first?.stringValue.flatMap(ComposeFocusTabID.init(persistedString:))
                }
                let preview = tabsNode["preview"]?.stringValue.flatMap(ComposeFocusTabID.init(persistedString:))
                let active = tabsNode["active"]?.stringValue.flatMap(ComposeFocusTabID.init(persistedString:))
                let tabs = CUPinnableTabState(pinnedIDs: pinned, previewID: preview, activeID: active)
                prefs.composeFocusTabs = tabs.orderedIDs.isEmpty ? nil : tabs
            }
        }

        if let frameNode = root.child(named: "frame") {
            let values = frameNode.args.compactMap(\.doubleValue)
            if values.count == frameNode.args.count {
                prefs.frame = values
            }
        }
        if let posturesNode = root.child(named: "postures") {
            var map: [String: StageLensPosture] = [:]
            for child in posturesNode.children(named: "posture") {
                guard let key = child.args.first?.stringValue,
                      let leftOpen = child["left-open"]?.boolValue,
                      let leftKindRaw = child["left-kind"]?.stringValue,
                      let leftKind = LeftPeekKind(rawValue: leftKindRaw),
                      let rightOpen = child["right-open"]?.boolValue,
                      let rightTabRaw = child["right-tab"]?.stringValue,
                      let rightTab = RightRailTab(rawValue: rightTabRaw),
                      let downEdgeRaw = child["down-edge"]?.stringValue,
                      let downEdge = DownEdgeMode(rawValue: downEdgeRaw)
                else { continue }
                var posture = StageLensPosture(
                    leftPeekOpen: leftOpen,
                    leftPeekKind: leftKind,
                    rightPeekOpen: rightOpen,
                    rightTab: rightTab,
                    downEdgeMode: downEdge
                )
                // left-target: 欠落 = 旧版（L-Peek はツール専用）→ left-kind のツール。
                // 未知の値は姿勢を捨てずステージ L-Peek として読む（fail-open）
                if let targetRaw = child["left-target"]?.stringValue {
                    posture.leftPeekTarget = LeftPeekTarget(savedRawValue: targetRaw) ?? .stage
                }
                map[key] = posture
            }
            prefs.stagePostures = map
        }
        if let panesNode = root.child(named: "panes") {
            var map: [String: PanePlacement] = [:]
            for child in panesNode.children(named: "pane") {
                guard let key = child.args.first?.stringValue,
                      let open = child["open"]?.boolValue
                else { continue }
                var paneFrame: [Double]?
                if let frameNode = child.child(named: "frame") {
                    let values = frameNode.args.compactMap(\.doubleValue)
                    if values.count == frameNode.args.count {
                        paneFrame = values
                    }
                }
                map[key] = PanePlacement(
                    frame: paneFrame,
                    screenUUID: child["screen-uuid"]?.stringValue,
                    open: open
                )
            }
            prefs.panes = map
        }
        if let deskNode = root.child(named: "desk") {
            var map: [String: DeskPlacement] = [:]
            for child in deskNode.children(named: "gear") {
                guard let key = child.args.first?.stringValue,
                      let x = child["x"]?.doubleValue,
                      let depth = child["depth"]?.doubleValue
                else { continue }
                map[key] = DeskPlacement(x: x, depth: depth)
            }
            prefs.desk = map
        }
        if let docksNode = root.child(named: "docks") {
            var map: [String: String] = [:]
            for child in docksNode.children(named: "dock") {
                guard let key = child.args.first?.stringValue,
                      let section = child["on"]?.stringValue
                else { continue }
                map[key] = section
            }
            prefs.docks = map
        }
        return prefs
    }
}

/// AppKit 側 — 起動時の適用と、以後の追従保存
///
/// **モードは「最後にそうしていた状態」を映す**: 設定 UI で切り替えても、
/// 緑ボタン / Ctrl+Cmd+F で切り替えても同じように記憶される。
@MainActor
final class WindowPlacementController: ObservableObject {
    /// 現在のモード（設定 UI の Picker が読む）
    @Published private(set) var mode: WindowMode

    /// シン・Main Window の空間骨格・3時間視点レンズ状態（`window.json` の全レンズ姿勢および旧フィールドと双方向同期）
    @Published var stageShell: ShinStageShellState = ShinStageShellState() {
        didSet {
            guard stageShell != oldValue else { return }
            syncStageShellToPrefs()
        }
    }

    /// R Area が開いているか（ContentView が読み書き。変更即保存）
    var assignSidebarExpanded: Bool {
        get { prefs.assignSidebarExpanded ?? true }
        set {
            guard newValue != prefs.assignSidebarExpanded else { return }
            objectWillChange.send()
            prefs.assignSidebarExpanded = newValue
            stageShell.setRightPeekOpen(newValue)
            scheduleSave()
        }
    }

    /// R Area のタブ（同上）
    var assignTab: SurfaceTab {
        get { prefs.assignTab ?? .keystage }
        set {
            let targetTab = RightRailTab(surfaceTab: newValue)
            guard newValue != prefs.assignTab || stageShell.currentPosture.rightTab != targetTab else { return }
            objectWillChange.send()
            prefs.assignTab = newValue
            var posture = stageShell.currentPosture
            posture.rightTab = targetTab
            stageShell.currentPosture = posture
            scheduleSave()
        }
    }

    var workspaceTab: WorkspaceTab {
        get { stageShell.workspaceTab }
        set {
            let needsShellUpdate = stageShell.workspaceTab != newValue || stageShell.currentPosture.leftPeekOpen
            let needsPrefsUpdate = prefs.workspaceTab != newValue
            guard needsShellUpdate || needsPrefsUpdate else { return }
            objectWillChange.send()
            var updated = stageShell
            updated.selectStage(newValue)
            updated.setLeftPeekOpen(false)
            if updated != stageShell {
                stageShell = updated
            } else {
                prefs.workspaceTab = newValue
                scheduleSave()
            }
        }
    }

    /// R Area 下部のログペイン（同上）。**既定は閉じ** — 常設だが、
    /// 開いていると割り当てパネルが狭くなるので開くかは都度の判断
    var debugLogExpanded: Bool {
        get { prefs.debugLogExpanded ?? false }
        set {
            let isShowingLog = stageShell.currentPosture.rightPeekOpen && stageShell.currentPosture.rightTab == .log
            guard newValue != prefs.debugLogExpanded || isShowingLog != newValue else { return }
            objectWillChange.send()
            prefs.debugLogExpanded = newValue
            var posture = stageShell.currentPosture
            if newValue {
                posture.rightTab = .log
                posture.rightPeekOpen = true
            } else if posture.rightTab == .log {
                posture.rightTab = RightRailTab(surfaceTab: prefs.assignTab ?? .track)
            }
            stageShell.currentPosture = posture
            scheduleSave()
        }
    }

    /// **Main の右列に LPD8（ドラム席）の楽器を並べる**
    /// （mako 要望 2026-08-06「Main の領域を縦分割して、左に既存ビュー。
    /// 右に LPD8 のビュー（まずはサンプラ）のプラグインを並列で表示したい」）。
    ///
    /// 既定は開き。**両手で弾く**（鍵盤 = 左 / LPD8 = 右）のが本番の形なので、
    /// 両方が同時に見えているのが既定であるべき。畳めるのは横幅が足りない
    /// 画面のため（ステージのモニタは選べない）
    var drumPaneExpanded: Bool {
        get { prefs.drumPaneExpanded ?? true }
        set {
            guard newValue != prefs.drumPaneExpanded else { return }
            objectWillChange.send()
            prefs.drumPaneExpanded = newValue
            scheduleSave()
        }
    }

    /// **R Area の幅**（mako 要望 2026-08-06）。
    ///
    /// ⚠️ **離したときだけ保存する** — ドラッグ中は毎フレーム値が変わるので、
    /// そのたびに書くと 1 回のドラッグで数百回のファイル書き込みになる。
    /// ContentView は表示用の `@State` を持ち、**離した瞬間にここへ流す**
    var assignSidebarWidth: CGFloat {
        get { CGFloat(prefs.assignSidebarWidth ?? Self.defaultSidebarWidth) }
        set {
            let clamped = min(max(newValue, Self.minSidebarWidth), Self.maxSidebarWidth)
            guard Double(clamped) != prefs.assignSidebarWidth else { return }
            objectWillChange.send()
            prefs.assignSidebarWidth = Double(clamped)
            scheduleSave()
        }
    }

    /// 既定 356（実装当初の固定値）。狭すぎると割当一覧が読めず、
    /// 広すぎるとトラック列が潰れる
    static let defaultSidebarWidth: Double = 356
    static let minSidebarWidth: CGFloat = 260
    static let maxSidebarWidth: CGFloat = 720

    /// 左 Peek（Catalog / Drafts）の幅（離したときだけ保存）
    var leftPeekWidth: CGFloat {
        get { CGFloat(prefs.leftPeekWidth ?? Self.defaultLeftPeekWidth) }
        set {
            let clamped = min(max(newValue, Self.minLeftPeekWidth), Self.maxLeftPeekWidth)
            guard Double(clamped) != prefs.leftPeekWidth else { return }
            objectWillChange.send()
            prefs.leftPeekWidth = Double(clamped)
            scheduleSave()
        }
    }

    static let defaultLeftPeekWidth: Double = 272
    static let minLeftPeekWidth: CGFloat = 220
    static let maxLeftPeekWidth: CGFloat = 460

    /// `Meta Focus` カード外周のマージン（`0...32 pt`、1pt 刻み、既定 `8 pt`）。
    /// `Settings > ウィンドウ` からライブ変更でき、`window.kdl` へ保存される。
    var metaFocusMargin: CGFloat {
        get {
            guard let saved = prefs.metaFocusMargin else {
                return Self.defaultMetaFocusMargin
            }
            return MetaFocusState.clampedMargin(CGFloat(saved))
        }
        set {
            let clamped = MetaFocusState.clampedMargin(newValue)
            guard Double(clamped) != prefs.metaFocusMargin else { return }
            objectWillChange.send()
            prefs.metaFocusMargin = Double(clamped)
            scheduleSave()
        }
    }

    static let defaultMetaFocusMargin: CGFloat = MetaFocusState.defaultMargin
    static let minMetaFocusMargin: CGFloat = MetaFocusState.minMargin
    static let maxMetaFocusMargin: CGFloat = MetaFocusState.maxMargin

    private var observers: [NSObjectProtocol] = []
    private var saveTask: Task<Void, Never>?
    private var prefs: WindowPreferences
    private let languageStore: LanguageStore
    private var languageObservation: AnyCancellable?
    private let shortcutDisplayStore: ShortcutDisplayStore
    private var shortcutObservation: AnyCancellable?

    var language: AppLanguage {
        get { prefs.language ?? .en }
        set { languageStore.language = newValue }
    }

    /// UI 上のキーボードショートカット刻印表示（未保存時の既定は ON = `true`、`window.kdl` に永続化）
    var showKeyboardShortcuts: Bool {
        get { prefs.showKeyboardShortcuts ?? true }
        set {
            if prefs.showKeyboardShortcuts != newValue {
                objectWillChange.send()
                prefs.showKeyboardShortcuts = newValue
                flush()
            }
            if shortcutDisplayStore.showKeyboardShortcuts != newValue {
                shortcutDisplayStore.showKeyboardShortcuts = newValue
            }
        }
    }
    /// Cue 出力先（`Settings > オーディオ出力`、`window.kdl` の `cue-output`。未保存は In-Place）
    var cueOutputDestination: CueOutputDestination {
        get { prefs.cueOutput ?? .default }
        set {
            let stored: CueOutputDestination? = newValue == .default ? nil : newValue
            guard stored != prefs.cueOutput else { return }
            objectWillChange.send()
            prefs.cueOutput = stored
            scheduleSave()
        }
    }

    // MARK: - Compose（design/20。すべて window.kdl = マシン固有）

    /// `設定 > 操作画面 > Style`: Compose の音の出口（MASTER）の縦位置。既定 middle は書かない
    var composeDestinationAnchor: ComposeDestinationAnchor {
        get { prefs.composeDestination ?? .default }
        set {
            let stored: ComposeDestinationAnchor? = newValue == .default ? nil : newValue
            guard stored != prefs.composeDestination else { return }
            objectWillChange.send()
            prefs.composeDestination = stored
            scheduleSave()
        }
    }

    static let defaultComposeSplit: Double = 0.58
    static let minComposeSplit: Double = 0.2
    static let maxComposeSplit: Double = 0.85

    /// Compose 上段（Node Flow）の高さの比率。ドラッグを**離したとき**だけ書く（sidebar 幅と同じ作法）
    var composeSplitRatio: Double {
        get { Self.clampComposeSplit(prefs.composeSplit ?? Self.defaultComposeSplit) }
        set {
            let clamped = Self.clampComposeSplit(newValue)
            let stored: Double? = clamped == Self.defaultComposeSplit ? nil : clamped  // 既定は書かない
            guard stored != prefs.composeSplit else { return }
            objectWillChange.send()
            prefs.composeSplit = stored
            scheduleSave()
        }
    }

    static func clampComposeSplit(_ value: Double) -> Double {
        guard value.isFinite else { return minComposeSplit }
        return min(max(value, minComposeSplit), maxComposeSplit)
    }

    /// Compose 上段 Map（Node Flow）の 0pt 折りたたみ（下段とは排他）
    var composeMapCollapsed: Bool {
        get { prefs.composeMapCollapsed ?? false }
        set {
            let stored: Bool? = newValue ? true : nil
            let nextFocus: Bool? = newValue ? nil : prefs.composeFocusCollapsed
            guard stored != prefs.composeMapCollapsed || nextFocus != prefs.composeFocusCollapsed else { return }
            objectWillChange.send()
            prefs.composeMapCollapsed = stored
            prefs.composeFocusCollapsed = nextFocus
            scheduleSave()
        }
    }

    /// Compose 下段 FocusGroup の 0pt 折りたたみ（上段とは排他）
    var composeFocusCollapsed: Bool {
        get { prefs.composeFocusCollapsed ?? false }
        set {
            let stored: Bool? = newValue ? true : nil
            let nextMap: Bool? = newValue ? nil : prefs.composeMapCollapsed
            guard stored != prefs.composeFocusCollapsed || nextMap != prefs.composeMapCollapsed else { return }
            objectWillChange.send()
            prefs.composeFocusCollapsed = stored
            prefs.composeMapCollapsed = nextMap
            scheduleSave()
        }
    }

    /// Compose 下段 FocusGroup のピン留めタブ
    var composeFocusTabs: CUPinnableTabState<ComposeFocusTabID> {
        get { prefs.composeFocusTabs ?? CUPinnableTabState() }
        set {
            let stored: CUPinnableTabState<ComposeFocusTabID>? = newValue.orderedIDs.isEmpty ? nil : newValue
            guard stored != prefs.composeFocusTabs else { return }
            objectWillChange.send()
            prefs.composeFocusTabs = stored
            scheduleSave()
        }
    }

    private let storeURL: URL

    /// 直近に書いた内容（変化が無ければ書かない — rack 側の dedup と同じ作法）
    private var lastSaved: WindowPreferences?

    /// 直近の書き込み時刻（連続ストリームの間引き判定）
    private var lastSaveAttempt: Date = .distantPast

    /// ウィンドウのタイトル（WindowGroup("ladyland") と対）
    private let windowTitle = "ladyland"

    init(
        storeURL: URL = WindowStore.url,
        languageStore: LanguageStore? = nil,
        shortcutDisplayStore: ShortcutDisplayStore? = nil
    ) {
        self.languageStore = languageStore ?? LanguageStore()
        self.shortcutDisplayStore = shortcutDisplayStore ?? ShortcutDisplayStore()
        self.storeURL = storeURL
        let existsAtTarget = FileManager.default.fileExists(atPath: storeURL.path)
        let loaded = WindowStore.load(from: storeURL)
        prefs = loaded ?? .default
        // storeURL 自体が既にあるなら読んだ直後は書く必要がない。
        // 旧 window.json からの移行フォールバック時は nil にして初回 flush で window.kdl を生成する
        lastSaved = existsAtTarget ? loaded : nil
        mode = prefs.mode

        let resolvedStage = WorkspaceTab.resolveFromPreferences(
            workspaceTab: prefs.workspaceTab,
            legacyStageLens: prefs.stageLens
        )
        if let savedPostures = prefs.stagePostures {
            self.stageShell = ShinStageShellState(
                workspaceTab: resolvedStage,
                postures: savedPostures
            )
        } else {
            var initialShell = ShinStageShellState(
                workspaceTab: resolvedStage
            )
            var initialPosture = initialShell.currentPosture
            if let expanded = prefs.assignSidebarExpanded {
                initialPosture.rightPeekOpen = expanded
            }
            if prefs.debugLogExpanded == true {
                initialPosture.rightTab = .log
            } else if let savedTab = prefs.assignTab {
                initialPosture.rightTab = RightRailTab(surfaceTab: savedTab)
            }
            initialShell.currentPosture = initialPosture
            self.stageShell = initialShell
        }

        self.languageStore.language = language
        languageObservation = self.languageStore.$language.dropFirst().sink { [weak self] language in
            guard let self, self.prefs.language != language else { return }
            self.objectWillChange.send()
            self.prefs.language = language
            self.flush()
        }

        self.shortcutDisplayStore.showKeyboardShortcuts = showKeyboardShortcuts
        shortcutObservation = self.shortcutDisplayStore.$showKeyboardShortcuts.dropFirst().sink { [weak self] show in
            guard let self, self.prefs.showKeyboardShortcuts != show else { return }
            self.objectWillChange.send()
            self.prefs.showKeyboardShortcuts = show
            self.flush()
        }
    }

    /// 現在の画面構成を値型で拾う（内蔵判定はロケール非依存の
    /// CGDisplayIsBuiltin — 「内蔵Retinaディスプレイ」等の文字列比較はしない）
    static func currentScreens() -> [ScreenInfo] {
        NSScreen.screens.compactMap { screen in
            guard
                let number = screen.deviceDescription[
                    NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return nil }
            let id = CGDirectDisplayID(number.uint32Value)
            return ScreenInfo(
                uuid: Self.uuid(of: id),
                isBuiltin: CGDisplayIsBuiltin(id) != 0,
                visibleFrame: screen.visibleFrame)
        }
    }

    private static func uuid(of id: CGDirectDisplayID) -> String {
        guard let cf = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else {
            // UUID が取れない環境では display ID を代用（同一機なら安定）
            return "display-\(id)"
        }
        return CFUUIDCreateString(nil, cf) as String
    }

    private func screen(for uuid: String) -> NSScreen? {
        NSScreen.screens.first { screen in
            guard
                let number = screen.deviceDescription[
                    NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            else { return false }
            return Self.uuid(of: CGDirectDisplayID(number.uint32Value)) == uuid
        }
    }

    private var mainWindow: NSWindow? {
        NSApp?.windows.first { $0.title == windowTitle && $0.isVisible }
    }

    func showWorkspace(_ tab: WorkspaceTab) {
        workspaceTab = tab
        mainWindow?.makeKeyAndOrderFront(nil)
    }

    private func syncStageShellToPrefs() {
        var next = prefs
        next.stageLens = nil
        next.stagePostures = stageShell.postures
        next.workspaceTab = stageShell.workspaceTab
        let posture = stageShell.currentPosture
        next.assignSidebarExpanded = posture.rightPeekOpen
        next.debugLogExpanded = (posture.rightPeekOpen && posture.rightTab == .log)
        if let surface = posture.rightTab.surfaceTab {
            if surface == .track,
               let existing = prefs.assignTab,
               existing.inspectorTab == .track {
                // 旧 window.json の中央移設面 (.jack / .mixer / .xtouch / .story) は .strip 相当として保持し上書きしない
            } else {
                next.assignTab = surface
            }
        }
        guard next != prefs else { return }
        prefs = next
        scheduleSave()
    }

    // MARK: - 起動時の適用

    /// 保存された配置を適用する。ウィンドウ生成のタイミング揺れは
    /// リトライで吸収する（didFinishLaunching 同期文脈の toggleFullScreen は
    /// 黙って無視される — 実機で確認済み。design/06 §8）
    func applyAtLaunch(retriesLeft: Int = 10) {
        guard retriesLeft > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            guard let window = self.mainWindow else {
                self.applyAtLaunch(retriesLeft: retriesLeft - 1)
                return
            }
            guard let landing = WindowPlacement.resolve(self.prefs, screens: Self.currentScreens())
            else {
                self.settle(window)  // 画面が拾えなくても追従保存だけは繋ぐ
                return
            }

            if landing.fullscreen {
                // 効いたかを次の周回で検証して再試行（styleMask に .fullScreen が
                // 付けば成功 — 遷移アニメ開始時点で付く）
                if window.styleMask.contains(.fullScreen) {
                    self.settle(window)
                    return
                }
                if let target = self.screen(for: landing.screenUUID), window.screen !== target {
                    window.setFrame(target.visibleFrame, display: true)
                }
                window.toggleFullScreen(nil)
                self.applyAtLaunch(retriesLeft: retriesLeft - 1)
                return
            }

            if window.styleMask.contains(.fullScreen) {
                window.toggleFullScreen(nil)  // 前回フルスクリーンで終わった場合
                self.applyAtLaunch(retriesLeft: retriesLeft - 1)
                return
            }
            window.setFrame(landing.frame, display: true)
            self.settle(window)
        }
    }

    /// 適用が済んだ状態を記録して以後の追従に入る。
    /// **ここで一度書くのが要**: 観測を張るのは自前の setFrame の後なので、
    /// その通知は拾えない — 窓を一度も動かさないまま終了すると
    /// 画面・位置が空のままになる（実機で確認、2026-08-01）
    private func settle(_ window: NSWindow) {
        observe(window)
        capture(window, mode: nil)
    }

    // MARK: - 追従保存

    /// 移動・リサイズ・フルスクリーン切替を拾って記憶する（1 回だけ登録）
    private func observe(_ window: NSWindow) {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let events: [(Notification.Name, WindowMode?)] = [
            (NSWindow.didMoveNotification, nil),
            (NSWindow.didResizeNotification, nil),
            (NSWindow.didEnterFullScreenNotification, .fullscreen),
            (NSWindow.didExitFullScreenNotification, .windowed),
        ]
        for (name, newMode) in events {
            observers.append(
                center.addObserver(forName: name, object: window, queue: .main) {
                    [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.capture(window, mode: newMode)
                    }
                })
        }
    }

    /// 現在の姿を prefs に取り込み、静止後に書く（ドラッグ中の連続 I/O を畳む）
    private func capture(_ window: NSWindow, mode newMode: WindowMode?) {
        if let newMode {
            prefs.mode = newMode
            mode = newMode
        }
        // フルスクリーン中の frame は画面全体 — ウィンドウ位置として覚えない
        if !window.styleMask.contains(.fullScreen) {
            let frame = window.frame
            prefs.frame = [frame.minX, frame.minY, frame.width, frame.height]
        }
        if let screen = window.screen,
           let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
            as? NSNumber
        {
            prefs.screenUUID = Self.uuid(of: CGDirectDisplayID(number.uint32Value))
        }
        scheduleSave()
    }

    /// 変更があったら、すぐ永続化する（rack 常時保存と同じ leading + trailing。
    /// mako 裁定 2026-08-01「これを変更のたび、永続記憶して」）。
    /// ドラッグ中は didMove が毎フレーム飛ぶので、直近 1 秒以内なら
    /// trailing 予約に畳む — 最終位置は必ず書かれる
    private func scheduleSave() {
        if Date().timeIntervalSince(lastSaveAttempt) >= 1.0 {
            flush()
        } else if saveTask == nil {
            saveTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else { return }
                self.saveTask = nil
                self.flush()
            }
        }
    }

    /// 今の内容を書き切る（終了時にも呼ぶ — 保留中の trailing 予約が
    /// プロセスの死で消えて「最後の移動だけ覚えていない」を作らないため）
    func flush() {
        lastSaveAttempt = Date()
        guard prefs != lastSaved else { return }
        do {
            try WindowStore.save(prefs, to: storeURL)
            lastSaved = prefs
        } catch {
            NSLog("window prefs save failed: %@", String(describing: error))
        }
    }

    // MARK: - 切り離した面

    func panePlacement(_ pane: PaneID) -> PanePlacement? {
        prefs.panes?[pane.rawValue]
    }

    /// 面のウィンドウの姿を取り込む（移動・リサイズ・開閉）。主ウィンドウと同じく
    /// 静止後に書く
    func capturePane(_ pane: PaneID, window: NSWindow, open: Bool) {
        var placement = prefs.panes?[pane.rawValue] ?? PanePlacement(frame: nil, screenUUID: nil, open: open)
        let frame = window.frame
        placement.frame = [frame.minX, frame.minY, frame.width, frame.height]
        if let screen = window.screen,
           let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
            as? NSNumber
        {
            placement.screenUUID = Self.uuid(of: CGDirectDisplayID(number.uint32Value))
        }
        placement.open = open
        setPane(pane, placement)
    }

    func setPaneOpen(_ pane: PaneID, _ open: Bool) {
        var placement = prefs.panes?[pane.rawValue] ?? PanePlacement(frame: nil, screenUUID: nil, open: open)
        placement.open = open
        setPane(pane, placement)
    }

    private func setPane(_ pane: PaneID, _ placement: PanePlacement) {
        var panes = prefs.panes ?? [:]
        guard panes[pane.rawValue] != placement else { return }
        panes[pane.rawValue] = placement
        prefs.panes = panes
        scheduleSave()
    }

    // MARK: - 机（2.5D の Jack）

    var deskPlacements: [String: DeskPlacement]? { prefs.desk }

    /// 机で載せた部品（3D の机）
    var docks: [String: String]? { prefs.docks }

    /// 載せる / 外す（nil = 外す）。1 つのセクションに部品は 1 つ
    func setDock(_ component: VirtualComponent, on section: String?) {
        let next = DockModel.docking(component, on: section, in: prefs.docks ?? [:])
        guard next != (prefs.docks ?? [:]) else { return }
        objectWillChange.send()
        prefs.docks = next
        scheduleSave()
    }

    /// 機材を置き直す（ドラッグを**離したとき**だけ呼ぶ — sidebar 幅と同じ作法）
    func setDeskPlacement(_ gear: DeskGear, _ placement: DeskPlacement) {
        var desk = prefs.desk ?? [:]
        let clamped = DeskModel.clamp(placement)
        guard desk[gear.rawValue] != clamped else { return }
        objectWillChange.send()
        desk[gear.rawValue] = clamped
        prefs.desk = desk
        scheduleSave()
    }

    // MARK: - 設定 UI から

    /// モードを切り替えて即座に適用する（次回起動にも効く）
    func setMode(_ newMode: WindowMode) {
        guard newMode != mode else { return }
        mode = newMode
        prefs.mode = newMode
        scheduleSave()
        guard let window = mainWindow else { return }
        let isFullScreen = window.styleMask.contains(.fullScreen)
        if newMode == .fullscreen, !isFullScreen {
            // ウィンドウ位置は既に prefs に入っている（戻るときに使う）
            window.toggleFullScreen(nil)
        } else if newMode == .windowed, isFullScreen {
            window.toggleFullScreen(nil)
        }
    }
}
