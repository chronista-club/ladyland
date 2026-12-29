//! アプリ全体の状態 — Rack と MIDI 入力の結線点。
//!
//! UI からの操作（選択・ロード・音量）はすべてここを通す。
//! 選択やロードが変わるたびに MIDIRouter の送り先を更新することで、
//! RT スレッドの受信経路（MIDIInput）と MainActor の状態（InstrumentRack）を
//! 安全に橋渡しする。

import AVFoundation
import Combine
import CreoUI
import KeystageKit
import Lpd8Kit
import RotoKit
import StoryKit
import SwiftUI
import UniformTypeIdentifiers
import notify

@MainActor
final class AppState: ObservableObject {
    let rack = InstrumentRack()
    let router = MIDIRouter()
    let editors = PluginEditorWindows()
    @Published var metaFocus = MetaFocusState()
    @Published private(set) var recededFocusSnapshot: RecededFocusSnapshot?
    @Published private(set) var isFocusPaneReceded = false
    private var focusRestoreGeneration: UInt64 = 0
    let faceKnobs = FaceKnobController()
    let storyController: PatternStoryController
    /// Drum Pad Orbits（design/21）— パッド別周期の円周シーケンサー
    let drumOrbits = DrumOrbitController()
    /// 最後に選んだ `Drums` パートの席（`DrumTargetResolver` の規則 2）。
    /// ⭐ `Drums` 以外の席を選んでも**書き換えない** — 鍵盤の持ち替えでドラムの演奏先を奪わない
    private(set) var lastDrumTrackIndex: Int?
    /// Compose で Drum 席（64）のピルを選んでいる（Drum 席は `rack.selected` に乗らないのでここで覚える）。
    /// 通常トラックの選択（`select`）で解ける
    @Published private(set) var drumSeatFocused = false {
        didSet { if drumSeatFocused != oldValue { roto.refreshVcm() } }
    }
    private let storyAudio = StoryAudioOutput()
    private let automaticallyLoadsStarterSet: Bool
    private let starterKitDirectory: URL
    /// Application Support（Story の置き場 `stories/<slug>.kdl` の親 — design/22）
    private let supportDirectory: URL

    // MARK: Workspace（design/22）
    /// 全 Workspace（アーカイブ済み含む、並び順）
    @Published private(set) var workspaces: [WorkspaceRecord] = []
    /// いま開いている Workspace（DB が開けないときは nil）
    @Published private(set) var activeWorkspace: WorkspaceRecord?
    /// 切替・新規・複製の最中（UI の二重押し防止）
    @Published private(set) var isSwitchingWorkspace = false
    /// アクティブ Workspace の Finger Sampler 50 書き出し先（`~/Music/Ladyland/Workspaces/<slug>/Samples/`）
    private(set) var workspaceSamplesDirectory: URL?
    private(set) var workspaceSessionsDirectory: URL?
    /// Workspace の世代（切替・セッション復元のたびに進む）。`await` を挟むラック変更は開始時の世代を控え、
    /// 復帰時に変わっていたらラックにも保存にも触れずに戻る（Santa R1 F2）
    private(set) var workspaceGeneration: UInt64 = 0
    /// Workspace 配下の Produce マルチセッション帳（`Session 1` / `Session 2` … — design/24）
    @Published private(set) var produceSessions = ProduceSessionBook()
    /// Produce ステージ中央の表示モード（X-Touch の Stems 直結バンク切替と連動）
    @Published private(set) var produceCenterMode: ProduceCenterMode = .stems
    private var pendingProduceSessionsBootstrap = false
    /// `applyProduceSessionToLiveRack` が非同期マウント中のトラック集合（`×` 削除席と区別して温存するため）
    private var pendingProduceMountTracks: Set<Int> = []
    /// `.lldata` の部分ロードを適用中（その間は Workspace を切り替えさせない — Santa R2-3）
    @Published private(set) var isApplyingSnapshot = false
    /// ユーザーが空席を明示的に選んだか。false の間、選択中の空席は Compose の演者 / 左リストに出さない
    /// （クリーンな Workspace が本当に 0 トラックで開く・外した席が選択のせいで残らない — Santa R2-4）
    @Published private(set) var hasExplicitEmptySelection = false
    @Published private(set) var isLoadingStarterSet = false
    @Published private(set) var canLoadStarterSet = false
    /// LPD8 ノブ → ドラムスロットの顔つまみ（Keystage 側と独立のピックアップ）
    let drumFaceKnobs = FaceKnobController()
    /// 鍵盤 2（NCXse）→ 担当スロットの顔つまみ（ModWheel 席の駆動先。
    /// 固定先が選択と割れても正しい席の割当を見る — `drumFaceKnobs` と同じ作法）
    let secondFaceKnobs = FaceKnobController()
    let miniLabFaceKnobs = FaceKnobController()
    @Published var studioSelection = StudioTrackSelection()
    @Published var miniLabSlot: Int? {
        didSet {
            guard miniLabSlot != oldValue else { return }
            updateRouting()
            scheduleAutosave()
        }
    }
    /// 操作面（nanoKONTROL2）のフェーダー → 音量のピックアップ（席ごと。
    /// バンクを替えた直後に実機のフェーダー位置で音量が跳ばないように）
    private var surfaceGainPickup = KnobPickup(knobCount: InstrumentRack.trackCount + 1)
    let thumbnails = PluginThumbnailStore()
    let midiUse = MIDIUseSession()
    lazy var rotoSetupSync = RotoSetupSync(session: midiUse)
    lazy var xtouch: XTouchController = {
        let isDefaultSupportDir = supportDirectory.standardizedFileURL
            == StoryStore.defaultURL.deletingLastPathComponent().standardizedFileURL
        let controller = XTouchController(
            rack: rack,
            onSelect: { [weak self] in self?.select($0) },
            onSelectBus: { [weak self] in self?.selectBus($0) },
            onChange: { [weak self] in
                self?.objectWillChange.send()
                self?.scheduleAutosave()
            },
            userDefaults: isDefaultSupportDir ? .standard : nil
        )
        controller.transportStateProvider = { [weak self] in
            guard let self else { return (false, false) }
            let playing = self.isTransportPlaying
            let cycle = self.rack.stemTransport.loopEnabled && self.rack.stemTransport.loopRange != nil
            return (playing, cycle)
        }
        controller.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        return controller
    }()
    lazy var ledBus = LedBus(sender: LnxLedSender(session: midiUse))
    /// ROTO-CONTROL projector 常駐（push 型。docs/roto-control/protocol.md）
    let roto = RotoService()
    /// Keystage の ARP / CHORD 設定を送り込む常駐（push 型。docs/keystage/README.md）
    let keystage = KeystageService()
    /// club-field への Slave 同期（design/07 — club-field が未起動でも音は無関係）
    let fieldLink = FieldLink()
    let floorBurst = FloorBurstLink()
    let lpd8Editor = Lpd8EditorModel()
    /// FGDP-50 へ **自動** Local Control Off を送信・完了済みか（手動トグルとは分離する）
    private(set) var fgdpAutoLocalOffApplied = false
    /// 自動 Local Control Off の送信を開始済みか（途中中断時の終了復帰漏れを防ぐ）
    private(set) var fgdpAutoLocalOffAttempted = false
    /// 終了処理に入ったら `true`（以後の `onSnapshot` / `onAcquired` からの自動 Off 再送を封鎖）
    private(set) var fgdpTerminating = false
    /// 進行中の自動 Local Control Off タスク（終了・無効化・手動 On 割り込み時に完了待ちして直列化）
    private var fgdpAutoLocalOffTask: Task<Void, Never>?
    /// `onWillDisable` 中〜解放完了までの `onSnapshot` 再送を抑止する gearID 集合
    private var fgdpDisabling: Set<String> = []
    /// 送信失敗した接続世代（同一接続での 200ms ポーリング連打を抑止）
    private var fgdpAutoLocalOffFailedGeneration: UInt64?
    /// FGDP-50 の現在 UI 表示状態（全 `LadyMultiSampler` で共有）
    private(set) var fgdpLocalControlOn = true
    /// ユーザーが手動で Local On に戻した間は `onSnapshot` で自動 Off を再送しない
    private var fgdpManualLocalOnOverride = false
    /// 手動 Local Control On/Off 操作の単調増加世代（await 復帰後に古いトグルを打ち切る）
    private var fgdpManualToggleRevision: UInt64 = 0
    private var fgdpConnectionGeneration: UInt64 = 0
    /// 直近の snapshot で FGDP-50 が見えていたか（再接続時の自動送信リセット用）
    private var wasFgdpConnected = false
    /// テスト差し替え用の FGDP-50 単一メッセージ列送信口
    var fgdpControlSender: (([[UInt8]]) async -> Bool)?
    /// テスト差し替え用の FGDP-50 接続状態プローブ
    var fgdpIsConnectedForTest: (() -> Bool)?
    let debugLog = DebugLog()
    let debugWindow = DebugWindowController()
    /// 起動時のウィンドウ配置 + 以後の追従保存（mako 裁定 2026-08-01）
    let windowPlacement: WindowPlacementController
    /// サイドバーから切り離した面（ポップアウト。置き場は window.json）
    let panes = PaneWindowController()
    private var midi: MIDIInput?
    /// ラック復元中の Task。起動経路が重なっても古い復元を放置しない。
    private var restoreTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    /// 起動時エラー（GUI に表示）
    @Published var startupError: AppCopy?

    /// Keystage の ARP / CHORD 設定（**ラック全体で 1 セット** — mako 裁定 2026-08-04）。
    ///
    /// ladyland が SSOT。本体の操作はホストから読めない（Dump は保存済みしか
    /// 返さない）ので、こちらが持って変更のたびに送り込む。
    /// 起動時に実機から一度読んで初期値にする
    @Published var keystageSettings = KeystageSettings() {
        didSet {
            guard keystageSettings != oldValue else { return }
            keystageSettingsAdopted = true
            keystage.apply(keystageSettings)
            scheduleAutosave()  // [常時保存 21] Keystage の ARP / CHORD 設定
        }
    }

    /// 保存用の符号化（JSON 1 列。列を 12 個生やさない）。
    /// 実機との握手前・未変更の間は**保存済みの値**を書く — 未接続のまま保存しても初期値で潰さない（Santa R1 F3）
    private var encodedKeystageSettings: String? {
        let value = keystageSettingsAdopted ? keystageSettings : (restoredKeystageSettings ?? keystageSettings)
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// `keystageSettings` が実機の握手か設定変更で確定したか（false の間は保存済みの値が正）
    private var keystageSettingsAdopted = false

    /// DB から復元した設定。**実機の Dump より優先する** — ladyland が SSOT
    /// なので、前回送った設定を握手後に送り直す（nil = 保存なし = 実機に従う）
    private var restoredKeystageSettings: KeystageSettings?

    /// Gadget つまみ配置の spec（spec/06-gadget-knob-map.kdl）。
    /// **起動時に一度だけ読む** — 機種名 → P1 に出すパラメータの対応。
    /// spec に無い機種は従来どおり AU の並び順で自動配置される
    private lazy var gadgetKnobMaps = GadgetKnobMapLoader.loadDefault()

    /// ROTO がいま出している SMART ページ（0 始まり。画面の表示用）
    @Published private(set) var rotoPage = 0

    /// **シンセ入力 1（Keystage / PC-KB）の担当スロット**（nil = 選択に追従 =
    /// 従来挙動。spec/09 Jack — mako 裁定 2026-08-25「Keystage は A Track、
    /// MiniLab は B Track、別々にコントロールしたい」。鍵盤 2 の一般化）。
    /// ⚠️ Keystage のノブ帯（顔つまみ）の主語は当面「選択」のまま —
    /// Track 面の編集対象と揃えておく（design/08 §2）
    @Published var synthInput1Slot: Int? {
        didSet {
            guard synthInput1Slot != oldValue else { return }
            updateRouting()
            scheduleAutosave()  // [常時保存 25] シンセ入力 1 の担当スロット
        }
    }

    /// **LPD8 ノブ 8 の刺し先**（spec/09 Jack。mako 裁定 2026-09-26「Keystage の
    /// つまみで出来ていたことを LPD8 で代用したい」）。drums = ドラム席の顔つまみ
    /// （従来）、face = 選択 Track の顔つまみ（位置 → 現ページの席）
    @Published var lpd8KnobJack: Lpd8KnobJack = .drums {
        didSet {
            guard lpd8KnobJack != oldValue else { return }
            updateRouting()
            scheduleAutosave()  // [常時保存 26] LPD8 ノブの刺し先
        }
    }

    /// 鍵盤 2（NCXse）= シンセ入力 2 の担当スロット（**nil = 選択に
    /// 追従**。指定 = その席に固定。2nd キーボード計画 ②、mako 裁定 2026-08-10
    /// 「別々の二つの音源同時に弾きたい」）。タイルの右クリックで固定する
    @Published var secondKeyboardSlot: Int? {
        didSet {
            guard secondKeyboardSlot != oldValue else { return }
            updateRouting()
            scheduleAutosave()  // [常時保存 24] 鍵盤 2 の担当スロット
        }
    }

    /// **Keystage が送っている Tempo**（MIDI Clock から算出。nil = 受信なし）。
    /// 実機で BPM を設定すると LED が点滅し、その拍で Clock が飛んでくる。
    ///
    /// 実測 2026-08-05: `Keystage KBD/CTRL` が 24 tick/拍 で送っていて、
    /// 実機の BPM を変えると追従する（80 → 102 で 32/s → 40/s）。
    /// **SysEx では取れない** — BPM を変えても Push は 1 通も飛ばない
    @Published private(set) var clockBPM: Double? {
        didSet { applyTempoToInstruments() }
    }

    static let internalBPMRange = 20.0...300.0
    @Published private(set) var internalBPM = 120.0
    var playbackBPM: Double { clockBPM ?? internalBPM }

    func setInternalBPM(_ bpm: Double) {
        guard clockBPM == nil, bpm.isFinite else { return }
        storyController.tempoWillChange()
        drumOrbits.tempoWillChange()
        let clamped = min(max(bpm, Self.internalBPMRange.lowerBound), Self.internalBPMRange.upperBound)
        guard clamped != internalBPM else { return }
        internalBPM = clamped
        applyTempoToInstruments()
        refreshTransportReadout()
        scheduleAutosave()  // [常時保存 28] 内部 BPM（Workspace ごと — design/22）
    }

    /// **テンポ同期**（mako 裁定 2026-08-05「テンポ同期を切ることもできる」）。
    /// 切ると口が「分からない」と答える = プラグインが自前の既定
    /// （たいてい 120 BPM）で動く。**これがずっと続いていた状態**
    @Published var tempoSyncEnabled = true {
        didSet {
            guard tempoSyncEnabled != oldValue else { return }
            applyTempoToInstruments()
            scheduleAutosave()  // [常時保存 23] テンポ同期の入切
        }
    }

    /// いま AU へ渡しているテンポ（外部 Clock 受信中に同期オフなら nil、それ以外は playbackBPM）
    private func applyTempoToInstruments() {
        let tempo = clockBPM != nil && !tempoSyncEnabled ? nil : playbackBPM
        rack.setMusicalTempo(tempo)
    }

    /// **セルの色を変える**（割当パネルの行から。mako 要望 2026-08-05
    /// 「小さい色のアイコンをおいて、コンテクストメニューでパレットを開いて、
    /// 即時更新できるように」）。nil = その席のページ既定へ戻す。
    ///
    /// 色は**いま選んでいる席のもの**として持つ（mako 裁定 2026-08-05
    /// 「Page 毎の配色を Track の Page 毎に」）。ROTO の SMART 面が映すのも
    /// 選択中の席なので、**見えている色と保存先が必ず一致する**
    func setCellColor(_ cc: Int, to color: UInt8?) {
        // 割当がある席は**パラメータ色**として書く（mako 要望 2026-08-15 —
        // 色は割当について回る。nil で未設定へ戻すと下位の 席色 > トラック
        // カラー > ページ色 に落ちる）。空きセルだけ従来の席色（trackCells）
        let strip = rack.activeKnobStrip
        if let index = strip.knobMappings.firstIndex(where: { $0.knob == cc }) {
            strip.knobMappings[index].color = color
            knobMappingsChanged()  // 常時保存
        } else {
            // didSet で実機へ即時反映 + 保存
            rotoColors.setCellColor(track: strip.rotoTrackKey, cell: cc, to: color)
        }
    }

    /// そのセルに実機で出ている色（割当パネルの表示用）。
    /// **セル指定 > 席のページ色 > 席ごとの既定** の順で決まる
    func cellColor(_ cc: Int) -> UInt8 {
        rotoColors.lcdColor(
            track: rack.activeKnobStrip.rotoTrackKey,
            page: FaceKnobAssignment.inferredPage(cc: cc) ?? 0,
            cell: cc)
    }

    // MARK: - Editor Mode（creo-ui editor-mode.md の Swift 最小 runtime。
    // EditorMode.swift 参照 — 実験、育ったら CreoUI へ昇格）

    /// D-7: 手動 toggle のみ（footer のボタン / ⌘E。自動 ON はしない）
    @Published var editorModeOn = false

    /// 編集できる field（D-5 のカスタムルート — bind 先は全部 @Published なので
    /// 変更は即 Content と実機に出る）。ROTO の役割色 6 つは UI に出していない
    /// 4 つも含めて全部並べる — 「UI が無い定数を live で触る」が mode の本領
    private(set) lazy var editorFields: [EditorField] = {
        let colorField: (String, AppCopy, WritableKeyPath<Roto.Colors, UInt8>) -> EditorField = {
            [unowned self] id, label, keyPath in
            EditorField(
                id: id, label: label, group: .rotoColors,
                kind: .rotoColor(
                    get: { self.rotoColors[keyPath: keyPath] },
                    set: { self.rotoColors[keyPath: keyPath] = $0 ?? Roto.Colors()[keyPath: keyPath] }))
        }
        return [
            colorField("roto.assigned", AppCopy("Assigned Slot", "割当席", "Zugewiesener Slot"), \.assigned),
            colorField("roto.empty", AppCopy("Empty Slot", "空席", "Leerer Slot"), \.empty),
            colorField("roto.trackSelected", AppCopy("Selected Track", "選択トラック", "Ausgewählter Track"), \.trackSelected),
            colorField("roto.track", AppCopy("Track", "トラック", "Track"), \.track),
            colorField("roto.menu", AppCopy("MAIN LCD Default", "MAIN LCD 既定", "MAIN-LCD-Standard"), \.menu),
            colorField("roto.selectButton", AppCopy("Select Button", "選択ボタン", "Select-Taste"), \.selectButton),
            EditorField(
                id: "play.tempoSync", label: AppCopy("Tempo Sync", "テンポ同期", "Tempo-Sync"), group: .play,
                kind: .toggle(
                    get: { [unowned self] in self.tempoSyncEnabled },
                    set: { [unowned self] in self.tempoSyncEnabled = $0 })),
        ]
    }()

    /// ROTO の配色（設定画面から。83 色の固定パレットから選ぶ）
    @Published var rotoColors = Roto.Colors() {
        didSet {
            guard rotoColors != oldValue else { return }
            roto.colors = rotoColors
            scheduleAutosave()  // [常時保存 22] ROTO の配色
            scheduleRotoLiveBurn()
        }
    }

    /// Keystage の Global Dump（**User Chord Set 32 個**）。
    /// Preset は機器内蔵で Dump に含まれないため読めない
    @Published var keystageGlobalDump: [UInt8]?

    /// いま指が乗っている鍵（キープ中の音は含まない）。
    /// 和音の表示と「弾いて登録」に使う
    @Published var heldNotes: [UInt8] = []

    /// いま押さえている和音（判定できなければ nil）
    var heldChord: Chord? {
        ChordDetector.detect(
            notes: heldNotes, keyRoot: keyScale.root, scale: keyScale.scale)
    }

    /// 出力可能デバイスの一覧（設定ウィンドウの Picker 用。挿抜で自動更新）
    @Published var outputDevices: [AudioOutputDeviceInfo] = []

    /// ダンパーペダルの役割（mako 裁定 2026-08-03「ペダルを繋いだので既存機能と
    /// 切り替えながらプラグインにも流す道が欲しい」）。
    /// keep = ノート保持 / assign = マトリクスの一級市民として割当可能
    @Published var pedalMode: PedalMode = .keep {
        didSet {
            guard pedalMode != oldValue else { return }
            router.setPedalMode(pedalMode)
            updateRouting()  // 予約 CC が変わる = 横取り集合と一覧が変わる
            scheduleAutosave()  // [常時保存 20] ペダルの役割
        }
    }

    /// ダンパーペダルの極性反転（mako 報告 2026-08-14「キープが逆」— 踏むと
    /// 閉じる/開くの 2 種があるペダルの逆極性個体対応。入口 1 箇所で反転する
    /// ので、キープ・素通しのネイティブ sustain・assign の割当が全部揃う）
    @Published var pedalInverted = false {
        didSet {
            guard pedalInverted != oldValue else { return }
            router.setPedalInverted(pedalInverted)
            scheduleAutosave()  // [常時保存 23] ペダルの極性
        }
    }

    /// キー/スケール（LED 基本色の源。design/06 §8）
    @Published var keyScale = KeyScale(root: 0, scale: .major) {
        didSet {
            pushBaseColors()
            scheduleAutosave()  // [常時保存 10] キー/スケール変更（設定 UI）
        }
    }

    /// パッド → ノート対応（実機プログラム 1 の観測値。エディタ PR で GET に追従）
    var padNotes: [UInt8] = Lpd8DefaultPadNotes.program1

    /// LPD8 ノブの CC（実機ゴールデンの既定 K1-K8 = CC79-86。GET で追従）
    @Published var lpd8KnobCCs: [UInt8] = Lpd8DefaultKnobCCs.program1

    /// ノートのキープ（ダンパーペダル CC64）— 踏んでいる間と、いま何音
    /// 鳴らし続けているか。**見えないと踏みっぱなしに気づけない**ので GUI に出す
    /// いま繋がっている MIDI ソース（Jack 結線図の接続表示用。
    /// `connectSources` の記録をそのまま映す — 挿抜で更新）
    @Published private(set) var midiConnectedSources: [String] = []

    /// 同じものを結線先つきで（Jack 結線図の行 — 汎用鍵盤は名前で行になる）
    @Published private(set) var midiConnected: [MIDIConnectedSource] = []

    @Published private(set) var latchEngaged = false
    @Published private(set) var latchSustaining = 0

    /// Keystage ノブのページ（0-based、nil = 未確定）。ページ = CC ÷ 8 が正典
    /// （FaceKnobAssignment.inferredPage）— Page +/- 自体は MIDI 無音なので、
    /// 最初のノブ 1 動きまでは未確定のまま。
    /// 機器の電源再投入も検知できないので、セッション内のみ・保存しない
    @Published private(set) var activeKnobPage: Int?

    /// focus pane（画面中央の常設プラグイン view。mako 裁定 2026-08-01）へ
    /// 貸し出されている view。nil = プレースホルダ表示。custody は
    /// PluginEditorWindows（borrow/reclaim）— VC は 1 ユニット 1 回の制約
    @Published private(set) var focusPaneView: NSView?

    /// Play / Right Inspector で Master ストリップをフォーカス中か（Track / Bus 選択で自動解除）
    @Published var isMasterStripFocused: Bool = false
    /// Master WAV Bounce の形式（upEdge バーと Produce L-Peek で共有する単一の選択）
    @Published var masterBounceBitDepth: MasterBounceBitDepth = .pcm24Bit

    /// focus pane が担当中のプラグイン個体 ID（切替時に前の借用を返す）
    private(set) var focusPaneNodeID: UUID?

    /// 選択スクラブ（VALUE エンコーダー連打）中に VC 取得を蹴りまくらない
    /// ためのデバウンス
    private var focusPaneTask: Task<Void, Never>?

    /// VALUE エンコーダーの連打を歩数に落とすスロットル
    private var trackNav = TrackNavThrottle()

    init(
        languageStore: LanguageStore? = nil,
        shortcutDisplayStore: ShortcutDisplayStore? = nil,
        automaticallyLoadsStarterSet: Bool = false,
        supportDirectory: URL = StoryStore.defaultURL.deletingLastPathComponent()
    ) {
        self.automaticallyLoadsStarterSet = automaticallyLoadsStarterSet
        self.supportDirectory = supportDirectory
        starterKitDirectory = supportDirectory.appendingPathComponent(
            StarterDrumKit.defaultDirectory.lastPathComponent,
            isDirectory: true)
        storyController = PatternStoryController(store: StoryStore(
            url: supportDirectory.appendingPathComponent(StoryStore.defaultURL.lastPathComponent)))
        windowPlacement = WindowPlacementController(
            storeURL: supportDirectory.appendingPathComponent(WindowStore.url.lastPathComponent),
            languageStore: languageStore,
            shortcutDisplayStore: shortcutDisplayStore)
        applyTempoToInstruments()
        bindSignalProbe()
        bindComposeFocus()
        storyController.loop = storyController.document == StarterSet.story
        configureStory()
        configureDrumOrbits()
        // 入れ子 ObservableObject の変更転送: rack.selected 等の変更を
        // AppState の変更として View に届ける（SwiftUI は nested な
        // @Published の変更を自動では観測しない）
        rack.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        rack.stemTransport.onChange = { [weak self] in
            Task { @MainActor in self?.objectWillChange.send() }
        }

        // サムネ撮影先の注入 + 変更転送（撮れたらタイルに即反映）
        editors.thumbnails = thumbnails
        // [常時保存 12] プラグイン画面を閉じた（隠した）= 音色エディットの節目。
        // プラグイン UI 内の操作はホストに通知が来ないため、この節目で
        // fullState を再取得する（重い保存 — 数少ない「AU に触ってよい」瞬間）。
        // focus pane はウィンドウが閉じた瞬間に view を借り直す
        editors.onEditorHidden = { [weak self] in
            self?.saveRack(refresh: .all)
            self?.refreshFocusPane(afterDebounce: false)
        }
        // [常時保存 24] **画面を閉じない楽器**の音色エディット（Lady Sampler）。
        // サンプルの差し替えは `onEditorHidden` と同じ「音の節目」だが、
        // focus pane に常設される画面は閉じないので、その節目が永久に来ない。
        // **楽器側から言ってもらう**（実測 2026-08-06: 割り当てが保存されず消えた）
        rack.onInstrumentStateChanged = { [weak self] in
            self?.saveRack(refresh: .all)
        }
        rack.onInstrumentProjected = { [weak self] unit in
            guard let self else { return }
            for knobs in [faceKnobs, drumFaceKnobs, secondFaceKnobs, miniLabFaceKnobs] { knobs.restartPickup(for: unit) }
        }
        // VC が届いたら focus pane が借りに行く（現在フォーカス中のノードのみ）
        editors.onNodeViewReady = { [weak self] nodeID in
            guard let self, self.activeFocusedPluginNode()?.id == nodeID else { return }
            self.refreshFocusPane(afterDebounce: false)
        }
        thumbnails.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // 表示モードの変化（設定 UI / 緑ボタン / ⌃⌘F）を設定画面へ届ける
        windowPlacement.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        panes.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        // 終了時: LED を消灯してからラック構成 + 音色 blob を保存（design/06 §2・§8。
        // fullState 再取得 + 同期書き込み — プロセスが死ぬ前に書き切る）。
        // ⚠️ FGDP-50 の自動 Local On 復帰は `prepareForTermination()` で `midiUse.stop()` より前に完了済み
        NotificationCenter.default
            .publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.ledBus.shutdown()
                self?.saveRack(refresh: .all, synchronous: true)
                // ウィンドウ配置も書き切る（trailing 予約がプロセスの死で
                // 消えて「最後の移動だけ覚えていない」を作らない）
                self?.windowPlacement.flush()
            }
            .store(in: &cancellables)

        installAgentTriggers()
    }

    // MARK: - ROTO の冊焼き（UI ボタンと外部トリガーの共通入口）

    /// サービスが確認した冊書き込みの結果（ボタン・自動追従・通知で共通）。
    var rotoBurnResult: String? { rotoSetupSync.message }

    /// notify_register_dispatch の登録 token（保持しないと解除できない）
    private var agentTriggerTokens: [Int32] = []

    /// MIXER 冊の席名 = 焼き時点のスロット名（**トラック名 > プラグイン名**、
    /// 空席は T 番号）。
    /// 番号の遍歴（2026-08-13）: 「{n} {name}」を試したが、下段ボタンが
    /// 番号の最小表現「T{n}」になったので**上段の数字は抜いた**（mako
    /// 「そうすると、１行目の数字を抜いてください」— 上下で番号と名前の分業）
    func rotoMixerSlotNames() -> [String] {
        (0..<RotoMidiSetupExport.mixerTotalSlots).map { index in
            rack.slots.indices.contains(index)
                ? (rack.slots[index].trackName ?? "T\(index + 1)")
                : "T\(index + 1)"
        }
    }

    /// MIXER 冊の席色 = トラックカラー（nil = バンク色の既定に落ちる）
    func rotoMixerSlotColors() -> [UInt8?] {
        (0..<RotoMidiSetupExport.mixerTotalSlots).map { index in
            rack.slots.indices.contains(index) ? rack.slots[index].rotoColor : nil
        }
    }

    /// INST 冊の席色の上書き（焼きと UI の共通材料）。優先順は
    /// **パラメータ色（mapping.color）> 席色（trackCells）> トラックカラー >
    /// ページ色** — パラメータ色は割当の属性なので配置換えについて回る
    /// （mako 要望 2026-08-15。nil なら下位に落ちる）
    func rotoSeatCellColors() -> [Int: UInt8] {
        let strip = rack.activeKnobStrip
        var colors = rotoColors.trackCells[strip.rotoTrackKey] ?? [:]
        for mapping in strip.knobMappings {
            if let color = mapping.color { colors[mapping.knob] = color }
        }
        return colors
    }

    /// INST マトリクスのセル表示色 — **焼きと同じ解決**（seatColor）。
    /// ⚠️ `cellColor(_:)`（DAW モードの lcdColor 解決）はトラックカラーを
    /// 知らない — あちらを使うと画面と実機の色がズレる
    func instSeatColor(_ cc: Int) -> UInt8 {
        RotoMidiSetupExport.seatColor(
            cc: cc, cellColors: rotoSeatCellColors(),
            trackColor: rack.activeKnobStrip.rotoColor)
    }

    /// INST 冊のライブラベル — 選択ストリップの割当（CC → 表示名）。
    /// 優先順は SMART 面と同じ: **別名 > AU の現在名 > 控えた名前**
    func rotoSeatLabels() -> [Int: String] {
        let strip = rack.activeKnobStrip
        var labels: [Int: String] = [:]
        for mapping in strip.knobMappings {
            let live = strip.parameter(for: mapping)?.displayName
            if let label = KnobLabel.resolve(
                alias: mapping.alias, live: live, remembered: mapping.name) {
                labels[mapping.knob] = label
            }
        }
        return labels
    }

    private func rotoSetupPayloads() throws -> [RotoSetupPayload] {
        let strip = rack.activeKnobStrip
        return try RotoMidiSetupExport.books(
            slotNames: rotoMixerSlotNames(), slotColors: rotoMixerSlotColors(),
            seatLabels: rotoSeatLabels(), seatColor: strip.rotoColor,
            seatCellColors: rotoSeatCellColors(), assignedSeatsOnly: true,
            selectedTrack: rack.selected + 1, selectButtonColor: rotoColors.selectButton
        ).map(RotoMidiSetupExport.servicePayload)
    }

    /// ボタンと旧 Darwin 通知の共通入口。4 冊ともサービスで読み戻し・差分適用する。
    func burnRotoSetups() {
        do { rotoSetupSync.submit(try rotoSetupPayloads(), force: true) }
        catch { rotoSetupSync.reject(error) }
    }

    /// 希望値を渡すだけ。デバウンス・排他・完了待ちはサービスへの窓口に集約する。
    ///
    /// VCM では走らせない — 名前も色も動的投影で出るので、Flash へ焼いて
    /// 演奏中の実機を 1〜2 秒止める理由が無い。冊が要るときは「全冊を焼く」
    func scheduleRotoLiveBurn() {
        guard !RotoService.vcmEnabled else { return }
        do { rotoSetupSync.submit(try rotoSetupPayloads()) }
        catch { rotoSetupSync.reject(error) }
    }

    /// 外部トリガーも UI と同じ Apply 経路を使う。
    private func installAgentTriggers() {
        var token: Int32 = 0
        notify_register_dispatch(
            "club.chronista.ladyland.roto.burn", &token, DispatchQueue.main
        ) { [weak self] _ in
            NSLog("roto: 外部トリガー受信 — 冊をサービス経由で焼く")
            self?.burnRotoSetups()
        }
        agentTriggerTokens.append(token)
    }

    // MARK: - 常時保存（design/06 §2 の常時版 — mako 裁定 2026-08-01
    // 「変更があったら、すぐ永続化」。TERM 落ち・クラッシュでも状態が残る）

    /// 復元完了前は自動保存しない — 復元中の中途半端なラック
    /// （スロットがまだ載っていない）を書いて構成を壊さないためのガード
    private var autosaveReady = false

    /// 永続化の SSOT（SQLite / GRDB。mako 裁定 2026-08-02）。
    /// nil = 開けなかった = 保存なしで演奏だけ続ける（fail-open）
    private var database: RackDatabase?

    /// 直近の保存試行時刻（連続ストリームの間引き判定）
    private var lastSaveAttempt: Date = .distantPast

    /// 間引き中に予約された trailing 保存（発火時に最新状態を読むので
    /// 予約は 1 本あれば足りる — 途中の変更も最終値に含まれる）
    private var autosaveTask: Task<Void, Never>?

    /// 変更があったら、すぐ永続化する（leading）。ただし直近 1 秒以内に
    /// 保存済みなら trailing 予約に畳む — ↑↓ 押しっぱなし・ノブ回し中に
    /// fullState 取得 + 書き込みを毎イベント連発しないための間引き。
    /// ⚠️ 30 秒の定期保険は廃止した（mako 裁定 2026-08-03 — main が固まるため）。
    /// **呼び忘れると保存されない**ので、状態を変える経路は必ずここを通すこと
    func scheduleAutosave() {
        guard autosaveReady else { return }
        if Date().timeIntervalSince(lastSaveAttempt) >= 1.0 {
            saveRack()
        } else if autosaveTask == nil {
            autosaveTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.autosaveTask = nil
                self?.saveRack()
            }
        }
    }

    /// 音色（fullState）を聞き直すか。**AU への問い合わせが main コストの
    /// 主役**（実測 2026-08-03: 24 席で 575ms、1 席 ~21ms とほぼ均等）なので、
    /// 聞く/聞かないをここで分ける
    enum StateRefresh {
        /// 聞かない（軽い保存 — 目録の行だけ。AU にも blob にも触らない）
        case none
        /// 全席に聞く（終了時 / プラグイン画面を閉じた時 / 書き出し）
        case all
    }

    /// ラックの現在状態を保存する（永続化の SSOT = SQLite。mako 裁定 2026-08-02）。
    ///
    /// **二層保存は維持**（2026-08-01「パツパツいう」の解剖から）— fullState を
    /// AU に問い合わせるコストは保存層を変えても安くならないため、聞く/聞かないを
    /// `refresh` で分ける。旧 JSON 時代の回避策（バイト列 dedup / 世代ガード /
    /// detached エンコード）は不要になった: 行単位の upsert は変更点しか触らず、
    /// DatabaseQueue が書き込みを直列化して順序を保証する。
    ///
    /// **main を塞がない 2 つの手当て**（2026-08-03 実測で 30 秒ごとに 575ms
    /// 固まっていた）:
    /// 1. SQLite 書き込みはキューへ預けて即戻る（順序は GRDB が保証）。
    ///    ただし `synchronous` — **終了時だけは書き切ってから死ぬ**（プロセスが
    ///    消えたら預けた書き込みも消える）
    /// 2. AU への問い合わせは main に残すしかない（AU は main 前提の相手）ので、
    ///    **定期保険そのものを廃止**した（mako 裁定 2026-08-03）— 重い保存は
    ///    節目だけになり、定期的に固まることが無くなった
    func saveRack(refresh: StateRefresh = .none, synchronous: Bool = false) {
        // **関数に入った瞬間から測る** — 重い保存の main コストは
        // fullState の問い合わせが主役なので、そこを含めないと意味がない
        let enter = DispatchTime.now().uptimeNanoseconds
        lastSaveAttempt = Date()
        guard autosaveReady, let database else { return }
        syncActiveProduceSessionFromLiveRack()
        switch refresh {
        case .none: break
        case .all: rack.refreshAllStateCaches()
        }
        // 控えを取り直したなら blob も書く（書かないと聞いた意味がない）
        let refreshState: Bool
        if case .none = refresh { refreshState = false } else { refreshState = true }
        var snapshot = rack.snapshot()
        snapshot.ledFeedback = ledBus.enabled
        snapshot.keyRoot = keyScale.root
        snapshot.keyScale = keyScale.scale.rawValue
        snapshot.pedalMode = pedalMode.rawValue
        snapshot.pedalInverted = pedalInverted
        snapshot.synthInput1Slot = synthInput1Slot
        snapshot.secondKeyboardSlot = secondKeyboardSlot
        snapshot.miniLabSlot = miniLabSlot
        snapshot.lpd8KnobJack = lpd8KnobJack.rawValue
        snapshot.theme = ThemeStore.shared.persistedValue
        snapshot.keystage = encodedKeystageSettings
        snapshot.rotoColors = (try? JSONEncoder().encode(rotoColors))
            .map { String(decoding: $0, as: UTF8.self) }
        snapshot.tempoSync = tempoSyncEnabled
        snapshot.drumOrbits = drumOrbits.bank.persistedJSON
        snapshot.internalBPM = internalBPM
        snapshot.produceSessions = produceSessions.persistedJSON

        let slotCount = snapshot.slots.count
        let start = enter

        // **main を何 ms 使ったか**（= 実際の UI の固まり時間）。
        // 非同期化後は総時間にキュー待ちが混ざるので、総時間だけ見ていると
        // 「直ったのか」が判定できない — 分けて出す
        let mainMs = Double(DispatchTime.now().uptimeNanoseconds - enter) / 1_000_000

        // 書き込みキューのスレッドから呼ばれる — 捕まえるのは値型だけにして
        // MainActor を持ち出さない（NSLog はどのスレッドからでも安全）
        let report: @Sendable (Result<Void, Error>) -> Void = { result in
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            switch result {
            case .success:
                if refreshState || ms > 5 {
                    NSLog(
                        "rack saved: %d slots%@ (%.1fms, main %.1fms)", slotCount,
                        refreshState ? " + blobs" : "", ms, mainMs)
                }
            case .failure(let error):
                NSLog("rack save failed: %@", String(describing: error))
            }
        }

        guard !synchronous else {
            do {
                try database.save(snapshot, includeBlobs: refreshState)
                report(.success(()))
            } catch {
                report(.failure(error))
            }
            return
        }
        database.saveAsync(snapshot, includeBlobs: refreshState, completion: report)
    }

    private var started = false

    func start() {
        guard !started else { return }
        started = true
        bindMIDIUseSession()
        startCoreRuntime()
        startFieldProjection()
        startFloorBurst()
        observeOutputDevices()
        bindMIDIRouter()
        startLedFeedback()
        startRotoService()
        startKeystageService()
        bindLpd8Editor()
        restoreSession()
        midiUse.start()
        observeThemeChanges()
        startSelfTestIfRequested()
    }

    func bindMIDIUseSession() {
        let access = midiUse.access
        rotoSetupSync.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        roto.onSelectSetup = { [weak self] setup in
            guard let self else { throw MIDIUseError.unavailable }
            try await self.midiUse.selectRotoSetup(setup)
        }
        MIDISysExSender.setEndpointAccess(input: { access.allowsInput($0) },
                                         output: { access.allowsOutput($0) })
        ledBus.setDeviceAvailable(false)
        midiUse.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        midiUse.onWillDisable = { [weak self] device in
            guard let self, device.profileID == "fgdp" else { return }
            self.fgdpDisabling.insert(device.gearID)
            if let task = self.fgdpAutoLocalOffTask {
                await task.value
            }
            await self.restoreFGDPAutoLocalControlOnIfNeeded()
        }
        midiUse.onDisableFailed = { [weak self] gear in
            guard let self, gear.profileID == "fgdp" else { return }
            self.fgdpDisabling.remove(gear.gearID)
            self.scheduleFGDPAutoLocalOffIfNeeded()
        }
        midiUse.onReleased = { [weak self] device in
            guard let self else { return }
            self.midi?.refresh()
            self.router.releaseDevice(device.gearID)
            switch device.profileID {
            case "lpd8":
                self.ledBus.setDeviceAvailable(false)
                self.lpd8Editor.releaseDevice()
            case "roto":
                await self.roto.releaseDevice()
            case "keystage": await self.keystage.releaseDevice()
            case "xtouch": await self.xtouch.stop()
            case "nanokontrol": self.surfaceGainPickup.reset()
            case "fgdp":
                self.fgdpDisabling.remove(device.gearID)
                self.resetFGDPConnectionState()
            default: break
            }
        }
        midiUse.onAcquired = { [weak self] device in
            guard let self else { return }
            switch device.profileID {
            case "lpd8": self.ledBus.setDeviceAvailable(true)
            case "roto":
                self.roto.acquireDevice()
                // 前に手で焼いた冊を、掴み直しただけで焼き直さない
                if RotoService.vcmEnabled { self.rotoSetupSync.withdraw() }
                self.scheduleRotoLiveBurn()
            case "keystage": self.keystage.acquireDevice()
            case "xtouch":
                guard let lease = device.lease?.token else { return }
                self.xtouch.start(ready: { [weak self] in await self?.restoreTask?.value }) { [weak self] bytes in
                    guard let self else { throw MIDIUseError.unavailable }
                    try await self.midiUse.sendXTouch(bytes, lease: lease)
                }
            case "fgdp":
                self.scheduleFGDPAutoLocalOffIfNeeded()
            default: break
            }
        }
        midiUse.onSnapshot = { [weak self] snapshot in
            guard let self else { return }
            self.rotoSetupSync.refresh()
            self.midi?.updateDevices(snapshot)
            self.midiConnectedSources = self.midi?.connectedSources ?? []
            self.midiConnected = self.midi?.connected ?? []
            let fgdpConnected = self.midiConnected.contains { $0.route == .fgdp }
            self.wasFgdpConnected = fgdpConnected
            if fgdpConnected {
                self.scheduleFGDPAutoLocalOffIfNeeded()
            } else if !self.fgdpLocalControlOn || self.fgdpAutoLocalOffApplied || self.fgdpAutoLocalOffAttempted || self.fgdpManualLocalOnOverride {
                self.resetFGDPConnectionState()
            }
        }
    }

    /// ログを開いてから Audio / MIDI を起動する。ログの取りこぼしを防ぐため、
    /// `start()` の最初に呼ぶ。
    private func startCoreRuntime() {
        // NSLog の出口（stderr）を横取りして Debug ウィンドウに映す（最初に —
        // 以降の起動ログも全部乗る）
        debugLog.startCapture()
        debugLog.startFileLog()
        NSLog("fgdp flags: LOCAL_OFF=%@", FgdpLocalControl.isAutoOffEnabled() ? "on" : "off")

        // ⚠️ **rack の init は捕捉より前に走る**ので、そこで出したログは
        // ファイルに残らない。自作シンセが列挙に出たかはここで確かめる
        let hasLadySynth = rack.catalog.contains { $0.name == LadySynth.displayName }
        NSLog(
            "synth: %@ — カタログに%@（全 %d 機種）",
            LadySynth.displayName, hasLadySynth ? "出た" : "**出なかった**", rack.catalog.count)

        // 保存されたウィンドウ配置を適用（既定は従来どおり内蔵フルスクリーン）。
        // ここ = ContentView.onAppear はウィンドウが立った後で、生成の
        // タイミング揺れはコントローラ側のリトライが吸収する
        windowPlacement.applyAtLaunch()
        // 前回開いていた切り離し面は、主ウィンドウの配置（リトライ込み）の後に
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.panes.restoreAtLaunch(appState: self)
        }

        do {
            try rack.start()
            let input = MIDIInput(router: router, access: midiUse.access)
            input.onXTouch = { [weak self] status, a, b in
                guard let event = XTouchMCU.decode(status, a, b) else { return }
                self?.handleXTouch(event)
            }
            try input.start()
            midi = input
            updateRouting()
        } catch {
            let detail = String(describing: error)
            startupError = AppCopy(detail, detail, detail)
        }
    }

    private func startFieldProjection() {
        // club-field への Slave 参加を開始（未起動なら静かに再試行 — design/07）。
        // 送るのは 4 パート束ねの sound.{guitar,bass,drums,kbd} と .pulse だけ（spec/08）
        fieldLink.startSupply { [weak self] in
            guard let self else {
                return .init(stems: [:], pulse: .init(bpm: nil, playing: false, storyBeat: nil))
            }
            let storyPlaying = self.storyController.isPlaying
            let pulse = FloorBurstPulse(
                bpm: self.rack.hostTempo.bpm ?? (storyPlaying ? (self.clockBPM ?? FloorBurstTimeline.defaultBPM) : nil),
                playing: storyPlaying || (self.rack.hostTempo.running && self.rack.hostTempo.positionSeconds != nil),
                storyBeat: storyPlaying ? self.storyController.currentBeat : nil
            )
            return .init(stems: self.fieldSoundStems(), pulse: pulse)
        }
    }

    /// 「稼働トラック」= 音源 / FX 搭載またはカスタム名付きの席（Compose の演者・`voices` の数え方）
    static func isActiveTrack(_ slot: InstrumentSlot) -> Bool {
        !slot.allNodes.isEmpty || slot.customName != nil
    }

    /// 4 パートの所属稼働トラック（Track 1–64 → Drum の順）
    func partMembers() -> [BandPart: [InstrumentSlot]] {
        var members: [BandPart: [InstrumentSlot]] = [:]
        for slot in rack.slots + [rack.drumSlot] where Self.isActiveTrack(slot) {
            members[slot.effectivePart, default: []].append(slot)
        }
        return members
    }

    /// 4 パート束ねの club-field ステム（量子化前。量子化は `ClubFieldOutboundPlanner` が行う）
    func fieldSoundStems() -> [BandPart: ClubFieldSoundStemPayload] {
        let members = partMembers()
        var stems: [BandPart: ClubFieldSoundStemPayload] = [:]
        for part in BandPart.allCases {
            let tracks = (members[part] ?? []).map { slot in
                ClubFieldStemTrack(
                    name: slot.trackName ?? (slot.index == InstrumentRack.trackCount ? "Drum" : "T\(slot.index + 1)"),
                    level: slot.level,
                    peakHold: slot.peakHold,
                    silenced: slot.mute || slot.effectiveGain == 0,
                    isSelected: slot.index == rack.selected)
            }
            stems[part] = .aggregate(tracks)
        }
        return stems
    }

    /// トラックのパートを明示指定する（nil = 名前からの推論へ戻す）
    func setTrackPart(_ slot: InstrumentSlot, to part: BandPart?) {
        slot.explicitPart = part
        // パートが変わればドラムの演奏先の解決も変わる（Drums から外した席へ鳴らし続けない）
        updateRouting()
        objectWillChange.send()
        scheduleAutosave()  // [常時保存] パート
    }

    /// 指定パートに空き席を割り当てて選択する（空き席が無ければ nil）
    @discardableResult
    func addTrack(in part: BandPart) -> InstrumentSlot? {
        guard let empty = rack.slots.first(where: { !Self.isActiveTrack($0) && $0.explicitPart == nil })
            ?? rack.slots.first(where: { !Self.isActiveTrack($0) })
        else { return nil }
        empty.explicitPart = part
        select(empty.index)
        objectWillChange.send()
        return empty
    }

    private func startFloorBurst() {
        floorBurst.start(setTap: { [weak rack] in rack?.setFloorBurstTap($0) }) { [weak self] includeTracks in
            guard let self else {
                return .init(pulse: .init(bpm: nil, playing: false, storyBeat: nil),
                             selectedTrack: 1, activeTracks: [])
            }
            let storyPlaying = storyController.isPlaying
            let pulse = FloorBurstPulse(
                bpm: rack.hostTempo.bpm ?? (storyPlaying ? (clockBPM ?? FloorBurstTimeline.defaultBPM) : nil),
                playing: storyPlaying || (rack.hostTempo.running && rack.hostTempo.positionSeconds != nil),
                storyBeat: storyPlaying ? storyController.currentBeat : nil)
            let tracks: [FloorBurstEnergy.Track] = includeTracks
                ? (rack.slots + [rack.drumSlot]).compactMap { slot in
                    guard slot.audioUnit != nil, slot.effectiveGain > 0 else { return nil }
                    return .init(
                        track: slot.index + 1, name: slot.trackName ?? "T\(slot.index + 1)",
                        level: Double(max(0, min(1, slot.level))),
                        color: slot.rotoColor.map { index in
                            String(format: "#%06X", Roto.Color.palette[Int(index) % Roto.Color.palette.count])
                        })
                }
                : []
            return .init(pulse: pulse, selectedTrack: rack.selected + 1, activeTracks: tracks)
        }
    }

    func sendFloorBurstCue(_ kind: String, label: String? = nil) {
        floorBurst.sendCue(kind, label: label)
        fieldLink.sendCue(kind, label: label ?? ClubFieldCueEvent.defaultLabel)
    }

    private func observeOutputDevices() {
        // 出力デバイス一覧の初期化 + 挿抜監視（design/06 §8）
        outputDevices = OutputDevice.all()
        OutputDevice.observeChanges { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.outputDevices = OutputDevice.all()
                // 独立 Cue の行き先が抜き差しされた → 開き直す（不在なら無音で fail-open）
                if self.rack.signalProbe.destination != .inPlaceMain {
                    self.rack.signalProbe.revalidateRoute()
                }
                // 保存していた出力デバイスが**後から現れたら**切り替える
                // （AirPods 等 — 起動時に不在で「現状維持」になった分の回収。
                // wanted は復元/切替の失敗時にだけ立つので、平時の挿抜で
                // 勝手に切り替わることはない）
                if let wanted = self.rack.wantedOutputUID,
                    self.outputDevices.contains(where: { $0.uid == wanted }),
                    self.rack.switchOutput(toUID: wanted) {
                    NSLog("output: 保存していたデバイスが現れた — 切り替えた")
                }
            }
        }
    }

    private func bindMIDIRouter() {
        // Keystage VALUE エンコーダー → トラック順移動（docs/keystage §6。
        // 連打で送られてくるためスロットルで歩数化。CC はレイテンシ非敏感なので
        // main へホップしてから適用 — 顔つまみと同じ作法）
        // ノートのキープ（ダンパーペダル）の状態を GUI へ
        router.setLatchHandler { [weak self] engaged, sustaining in
            DispatchQueue.main.async {
                guard let self else { return }
                if self.latchEngaged != engaged { self.latchEngaged = engaged }
                if self.latchSustaining != sustaining { self.latchSustaining = sustaining }
            }
        }

        // Program Change 由来のトラック移動（実機の VALUE エンコーダー、
        // 2026-08-02 確定）。差分がそのまま歩数なので**スロットルを噛ませない** —
        // 1 メッセージ = 1 クリックで、速く回せばその分まとめて動く
        // **VALUE エンコーダーの回転 → トラック移動**。
        //
        // ⚠️ 一度 CC117/118 へ移そうとしたが**外れた**（実測 2026-08-05）。
        // KONTROL EDITOR の `Encoder`（REW / FF）は VALUE エンコーダーとは
        // **別のコントロール**で、焼いても VALUE は PC を送り続ける。
        //
        // ⚠️ **2026-08-07 に「同じコントロールだった」と書き換えたが、
        // それが誤りだった** — 実機で **ch1 の Program Change が出続けている**
        // ことを確認して戻した。EDITOR で `Encoder` を選ぶと VALUE が光る、を
        // 根拠にしたのが早合点で、**表示より「実際に何が飛んでいるか」が強い**。
        //
        // ⚠️ **受け口を外してはいけない** — 外すと PC が楽器へ素通しになり、
        // 回すたびにプラグインのプリセットが変わる（以前踏んだ事故）。
        //
        // 速く回すと連続で来るので、スロットルを噛ませる
        router.setNavHandler { [weak self] direction, throttled in
            DispatchQueue.main.async {
                guard let self else { return }
                // ⚠️ **連打しうる経路だけ間引く**（実測 2026-08-07）。
                // Program Change は 1 メッセージ = 1 クリックで差分が歩数なので、
                // 間引くと**速く回したぶんが丸ごと消えて「動かない」**ように見える
                if throttled,
                    !self.trackNav.shouldStep(nowNs: DispatchTime.now().uptimeNanoseconds)
                {
                    return
                }
                self.selectOffset(direction)
            }
        }

        // **PROG 4 のパッド = プラグイン選択**（mako 裁定 2026-08-04）。
        // 数字キー 1-8 と同じ対応 — いる行（バンク）の 8 つを直接選ぶ。
        // LPD8 は 4 プログラム持てるので、1 つを操作面に充てる運用
        router.setPadSelectHandler { [weak self] pad in
            DispatchQueue.main.async {
                guard let self else { return }
                self.select(self.rack.bankStart + pad)
            }
        }

        // **Keystage の Tempo（MIDI Clock）→ BPM**（mako 相談 2026-08-05）。
        // 変化通知に加え、Clock が途切れたときに内部テンポへ戻す。
        router.setTempoHandler { [weak self] _ in
            DispatchQueue.main.async { self?.refreshExternalTempo() }
        }
        let clockTimer = Timer(timeInterval: 0.5, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.refreshExternalTempo()
            }
        }
        RunLoop.main.add(clockTimer, forMode: .common)

        // **CC120 = All Sound Off → パニック**（mako 裁定 2026-08-05）。
        // Keystage の EXIT が送る。外の音源は仕様どおり止まるので、
        // ladyland だけ無視するのは筋が通らない
        router.setPanicHandler { [weak self] in
            DispatchQueue.main.async { self?.panic() }
        }

        // **Rec / Loop → ROTO のページ送り**（`KeystageControls.pageStep` が
        // 正典。ボタンは Track Up/Down → Play/Stop → Rec/Loop と渡り歩いた）。
        // ROTO の ← → はホストに届かないので、鍵盤の手元から繰れるようにする
        router.setPageStepHandler { [weak self] direction in
            DispatchQueue.main.async {
                self?.roto.stepSmartPage(direction)
            }
        }

        // 操作面（nanoKONTROL2）→ 机で載せた部品の操作（mako 2026-10-04
        // 「ナノコントロール 2 の上にミキサーを置く」）
        router.setSurfaceHandler { [weak self] cc, value in
            DispatchQueue.main.async { self?.handleSurface(cc: cc, value: value) }
        }

        // MIDI ルーティングトレース → Debug ウィンドウ（design/06 §8 追補）。
        // RT スレッドで MidiRoute 値型が発行され、ここ（main）で名前を足して
        // 整形する。連続ストリームは collapse key で 1 行に畳まれる
        router.setTraceHandler { [weak self] route in
            DispatchQueue.main.async {
                guard let self else { return }
                let selected =
                    "slot \(self.rack.selected + 1) (\(self.rack.selectedSlot.displayName ?? "empty"))"
                let drumSlot = self.activeDrumSlot
                let drums = DrumTargetResolver.label(index: drumSlot.index, displayName: drumSlot.displayName)
                let secondIndex = self.secondKeyboardSlot ?? self.rack.selected
                let secondName =
                    "slot \(secondIndex + 1) (\(self.rack.slots.indices.contains(secondIndex) ? (self.rack.slots[secondIndex].displayName ?? "empty") : "?"))"
                let line = MidiTraceFormat.line(
                    route, selectedSlot: selected, drumSlot: drums, secondSlot: secondName,
                    miniLabSlot: "slot \((self.miniLabSlot ?? self.rack.selected) + 1)",
                    fingerDrumName: self.midi?.fingerDrumTitle ?? "FGDP-50")
                self.debugLog.append(line.text, collapseKey: line.key, kind: .midi)

                // ノブページの追従（ノブストリップの見出し）。トレースは
                // keyboard 経路の唯一の main 観測点 — 帯（CC0-63）は割当の
                // 有無に関わらず `.knob` trace を出す（監査 2026-08-08 の B-7）
                // ので、未割当ノブでもページが追従する。値が変わる時だけ
                // publish（ノブ回し中の再描画嵐を避ける）
                if let cc = route.keystageCC,
                   let page = FaceKnobAssignment.inferredPage(cc: cc),
                   page != self.activeKnobPage {
                    self.activeKnobPage = page
                    // ⭐ **ROTO の SMART 面も同じページへ**（mako 依頼 2026-08-08）。
                    // **PAGE +/- キーは MIDI 無音**（実測 2026-08-01）だが、
                    // `base = 0` の今は **CC 番号がページを自己申告する**ので、
                    // **ノブを 1 つ動かせば実機の LCD 8 枚も付いてくる**。
                    self.roto.followKnobPage(page)
                    // Keystage 自身の OLED も新しいページの内容へ
                    self.refreshKeystageDisplay()
                }
            }
        }
    }

    private func startLedFeedback() {
        // LED フィードバック常駐開始（design/06 §8。データ源はドラムスロット =
        // パッドが実際に鳴らす声部のレベル）
        ledBus.configure(levelProvider: { [weak self] in self?.activeDrumSlot.level ?? 0 })
        // **実機のパッド LED に再生状態を出す**（mako 要望 2026-08-06
        // 「再生中か再生中じゃないかは、Pad の色も合わせたい」）。
        //
        // ⚠️ サンプラーが載っていなければ**空を返す** — LedBus 側が
        // 基本色のまま出すので、今までどおりの見た目になる。
        // ⚠️ 読みは `padStates()` **1 回**（LED の tick は約 9Hz）
        ledBus.configure(playStateProvider: { [weak self] in
            guard let sampler = self?.activeDrumSlot.audioUnit?.auAudioUnit as? LadySampler
            else { return [] }
            return sampler.padStates().map { state in
                if state.isPlaying { return .playing }
                // 位置が残っている = 一時停止（頭で止まっているのは idle）
                return state.loaded && state.position > 0 ? .paused : .idle
            }
        })
        midi?.onSetupChanged = { [weak self] in
            // Jack 結線図の接続表示（挿抜で線の色が変わる）
            self?.midiConnectedSources = self?.midi?.connectedSources ?? []
            self?.midiConnected = self?.midi?.connected ?? []
        }
        midiConnectedSources = midi?.connectedSources ?? []
        midiConnected = midi?.connected ?? []
        ledBus.start()
        pushBaseColors()
    }

    private func startRotoService() {
        connectRotoCallbacks()
        roto.start()
    }

    /// 接続はしない（テストは実機に触れずに配線だけを使う）
    func connectRotoCallbacks() {
        // ROTO projector 常駐開始（push 型 — 接続できたら握手して投影。
        // 実機が無ければ何もしない。挿されたら onSetupChanged で再接続）
        roto.attach(rack: rack)
        // ROTO の SMART ページ（画面に出す。**繰れるのは ladyland 側だけ** —
        // ROTO のボタンは MIDI を送っていない。実測 2026-08-04）
        roto.onPageChanged = { [weak self] in
            self?.rotoPage = self?.roto.smartPage ?? 0
        }
        roto.onParamChanged = { [weak self] in
            // [常時保存 19] ROTO knob = AU パラメータ変更（回し中はデバウンスが畳む）
            self?.scheduleAutosave()
        }
        roto.onSelectTrack = { [weak self] index in
            // MIXER 冊のボタン = Track の直接選択（mako 裁定 2026-08-13）。
            // select がルーティング / LED / 差分焼き / 保存まで運ぶ
            guard let self else { return }
            guard index == rack.drumSlot.index else { return select(index) }
            // Drum 席は `rack.selected` に載らない。Bus を見ていたら Track 側へ戻してから移す
            if case .bus = rack.activeStrip { select(rack.selected) }
            focusDrumSlot()
        }
        roto.isDrumSeatFocused = { [weak self] in self?.drumSeatFocused ?? false }
    }

    private func startKeystageService() {
        // Keystage の ARP / CHORD（push 型）。握手で現在の Scene Dump を読み、
        // それを初期値にする — **実機とズレた状態から始めない**ため。
        // 以後は GUI の変更が didSet 経由で送られる
        // 押さえている鍵を GUI へ（和音表示 + 「弾いて登録」の入力）
        router.onHeldNotesChanged { [weak self] notes in
            Task { @MainActor in self?.heldNotes = notes }
        }
        keystage.onGlobalLoaded = { [weak self] dump in
            self?.keystageGlobalDump = dump
        }
        keystage.onSettingsLoaded = { [weak self] loaded in
            guard let self else { return }
            // **保存があればそちらが正**（ladyland が SSOT）。実機の Dump は
            // 保存済みシーンしか返さないので、前回 ladyland が送った設定は
            // そこに現れない — 復元した値で上書きして送り直す
            self.keystageSettingsAdopted = true
            if let restored = self.restoredKeystageSettings {
                self.keystageSettings = restored
            } else {
                // 保存が無い初回だけ実機に従う。didSet で apply が走るが、
                // サービス側が「最後に送った値と同じ」と判断して送り返さない
                self.keystageSettings = loaded
            }
            // ⭐ **握手のたびにノブ OLED を書き直す**（mako 実測 2026-08-09:
            // 表示は切断後も残るが、**Keystage は USB 給電なので挿し直し =
            // 電源断 = 白紙**。影は reconnect で捨ててあるので全行が飛ぶ）
            self.refreshKeystageDisplay()
        }
        keystage.start()
    }

    private func bindLpd8Editor() {
        // LPD8 エディタの配線（design/06 §8）: 送信口 / SysEx 受信 /
        // LedBus の suspend 窓 / GET でパッド → ノート対応を実機に追従
        lpd8Editor.send = { [weak self] frame in
            self?.midiUse.send(profileID: "lpd8", bytes: frame, completion: {}) ?? false
        }
        lpd8Editor.onBeginSysEx = { [weak self] in self?.ledBus.suspend() }
        lpd8Editor.onEndSysEx = { [weak self] in self?.ledBus.resume() }
        lpd8Editor.onProgramRead = { [weak self] program in
            self?.padNotes = program.pads.map(\.note)
            self?.lpd8KnobCCs = program.knobs.map(\.cc)
            self?.pushBaseColors()
            self?.updateRouting()  // ノブ CC が変われば横取り集合も変わる
        }
        midi?.sysexRelay.setHandler { [weak self] frame in
            MainActor.assumeIsolated { self?.lpd8Editor.handleSysEx(frame) }
        }
    }

    private func refreshExternalTempo() {
        let bpm = router.activeClockBPM
        guard clockBPM != bpm else { return }
        storyController.tempoWillChange()
        drumOrbits.tempoWillChange()
        clockBPM = bpm
        refreshTransportReadout()
    }

    private func restoreSession() {
        // 永続化の SSOT を開く（mako 裁定 2026-08-02）。初回は rack.json から
        // 取り込む（**rack.json は消さない** — 後戻りできる状態を残す）。
        // DB が開けなければ startupError を出して**保存なしで演奏は続行**
        // させる（fail-open — 音を止めない方が本番では正しい）
        do {
            let db = try RackDatabase()
            try db.importLegacyIfNeeded()
            try db.collectGarbage()  // 参照されない blob の掃除は起動時だけ
            try restoreSession(from: db)
        } catch {
            let detail = error.localizedDescription
            startupError = AppCopy("Could not open storage. Continuing without saving: \(detail)",
                                   "永続化を開けませんでした（保存なしで続行）: \(detail)",
                                   "Speicher konnte nicht geöffnet werden. Fortsetzung ohne Speichern: \(detail)")
            NSLog("rack database open failed: %@", String(describing: error))
            canLoadStarterSet = true
        }
    }

    @discardableResult
    func restoreSession(from database: RackDatabase) throws -> Task<Void, Never>? {
        let snapshot = try database.load()
        self.database = database
        workspaceGeneration &+= 1
        pendingProduceMountTracks.removeAll()
        autosaveReady = false
        canLoadStarterSet = false
        // Workspace の置き場（Story / Bounces / Samples）をアクティブ Workspace へ向ける（design/22）
        if (try? database.workspaces().contains { $0.id == RackDatabase.SeedWorkspace.archivedStudio }) == true {
            WorkspacePaths.migrateLegacyStory(
                supportDirectory: supportDirectory, archivedSlug: RackDatabase.SeedWorkspace.archivedStudio)
        }
        refreshWorkspaces()
        bindWorkspaceResources()
        // 前回のラック構成を復元（design/06 §2「再起動しても並んでいる」）
        if let snapshot {
            applyGlobalSettings(from: snapshot)
            applyWorkspaceSettings(from: snapshot)
            restoreTask?.cancel()
            restoreTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                await rack.restore(from: snapshot, replacingAllSlots: true)
                guard !Task.isCancelled else { return }
                finalizeRestoredProduceSessions()
                applyWorkspaceSamplerDirectories()
                updateRouting()
                // 復元が終わってから常時保存を解禁 — 復元途中の
                // 中途半端なラックを書いて構成を壊さない
                autosaveReady = true
                migrateLegacyPre113SamplerTracksIfNeeded()
                canLoadStarterSet = true
                hasExplicitEmptySelection = false
                pruneComposeFocusTabs()
                refreshFocusPane(afterDebounce: false)
                refreshXTouchProduceFocus()
            }
            return restoreTask
        } else if automaticallyLoadsStarterSet {
            produceSessions = ProduceSessionBook()
            pendingProduceSessionsBootstrap = false
            isLoadingStarterSet = true
            restoreTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await applyStarterSet(replacingStory: false)
                canLoadStarterSet = true
                refreshXTouchProduceFocus()
            }
            return restoreTask
        } else {
            produceSessions = ProduceSessionBook()
            pendingProduceSessionsBootstrap = false
            autosaveReady = true
            canLoadStarterSet = true
            refreshXTouchProduceFocus()
            return nil
        }
    }

    /// アプリ共通の設定（Workspace を切り替えても維持 — 起動時だけ適用する）
    private func applyGlobalSettings(from snapshot: RackSnapshot) {
        ledBus.enabled = snapshot.ledFeedback ?? true
        // 画面のテーマ（読めない値は既定へ倒れる — ThemeStore.restore）
        ThemeStore.shared.restore(from: snapshot.theme)
        if let json = snapshot.rotoColors,
           var decoded = try? JSONDecoder().decode(
               Roto.Colors.self, from: Data(json.utf8)) {
            // 既定を白→青に変えた分の読み替え（mako 2026-08-04
            // 「白じゃなくて別の青系に」）。**保存が既定より優先される**
            // 仕組みなので、既定だけ変えても白のままだった
            if decoded.assigned == Roto.Color.white {
                decoded.assigned = Roto.Color.azure
            }
            rotoColors = decoded
        }
        // Keystage の ARP / CHORD（**保存があれば実機の値より優先**）。
        // ladyland が SSOT なので、前回送った設定を復元して送り直す
        if let json = snapshot.keystage,
           let decoded = try? JSONDecoder().decode(
               KeystageSettings.self, from: Data(json.utf8)) {
            restoredKeystageSettings = decoded
        }
        // nil = keep（ペダル導入前のデータは従来の挙動のまま）
        pedalMode = snapshot.pedalMode.flatMap(PedalMode.init(rawValue:)) ?? .keep
        // nil = 標準極性（反転導入前のデータはそのまま）
        pedalInverted = snapshot.pedalInverted ?? false
    }

    /// Workspace ごとの音楽コンテキストと機材スロット割当。**nil は既定へ戻す**（切替で前の Workspace の値を居座らせない）
    private func applyWorkspaceSettings(from snapshot: RackSnapshot) {
        if let root = snapshot.keyRoot,
           let scale = snapshot.keyScale.flatMap(ScaleKind.init(rawValue:)) {
            keyScale = KeyScale(root: root, scale: scale)
        } else if keyScale != KeyScale(root: 0, scale: .major) {
            keyScale = KeyScale(root: 0, scale: .major)
        }
        tempoSyncEnabled = snapshot.tempoSync ?? true
        drumOrbits.restore(DrumOrbitBank.decode(json: snapshot.drumOrbits) ?? DrumOrbitBank())
        if let restoredSessions = ProduceSessionBook.decode(json: snapshot.produceSessions) {
            produceSessions = restoredSessions
            pendingProduceSessionsBootstrap = false
        } else {
            produceSessions = ProduceSessionBook()
            pendingProduceSessionsBootstrap = true
        }
        // 鍵盤 2 / MiniLab / シンセ入力 1 の固定（nil = 選択に追従）
        secondKeyboardSlot = snapshot.secondKeyboardSlot
        miniLabSlot = snapshot.miniLabSlot
        synthInput1Slot = snapshot.synthInput1Slot
        // LPD8 ノブの刺し先（nil = drums = 導入前の挙動）
        lpd8KnobJack = snapshot.lpd8KnobJack.flatMap(Lpd8KnobJack.init(rawValue:)) ?? .drums
        let bpm = snapshot.internalBPM.flatMap { $0.isFinite ? $0 : nil } ?? RackDatabase.defaultBPM
        let clamped = min(max(bpm, Self.internalBPMRange.lowerBound), Self.internalBPMRange.upperBound)
        if clamped != internalBPM {
            storyController.tempoWillChange()
            drumOrbits.tempoWillChange()
            internalBPM = clamped
            applyTempoToInstruments()
            refreshTransportReadout()
        }
    }

    func loadStarterSet() async {
        guard canLoadStarterSet, !isLoadingStarterSet,
              !windowPlacement.stageShell.isDestructiveEditLocked else { return }
        isLoadingStarterSet = true
        await applyStarterSet(replacingStory: true)
    }

    private func applyStarterSet(replacingStory: Bool) async {
        defer { isLoadingStarterSet = false }
        let generation = workspaceGeneration
        do {
            // Prepare every AU and the kit before displacing any live instrument.
            var prepared: [(node: PluginNode, format: AVAudioFormat?)] = []
            for track in StarterSet.tracks {
                let node = try await rack.instantiateInstrumentNode(
                    description: track.component.description,
                    name: track.component.name)
                var format: AVAudioFormat?
                if let preset = track.preset, let synth = node.auAudioUnit as? BuiltinSynthAU {
                    synth.applyPreset(preset)
                } else if let unit = node.avAudioUnit, let sampler = unit.auAudioUnit as? LadySampler {
                    format = rack.alignedBusFormat(unit)
                    sampler.refreshEngineRate()
                    try sampler.loadStarterKit(in: starterKitDirectory)
                }
                prepared.append((node, format))
            }
            try Task.checkCancellation()
            // 準備中に Workspace が切り替わったら、用意した AU（未装着）は捨てて何もしない
            guard workspaceGeneration == generation else { return }
            transport(.stop)
            try storyController.loadStarterStory(StarterSet.story, replacingExisting: replacingStory)

            focusPaneView = nil
            focusPaneNodeID = nil
            for (index, track) in StarterSet.tracks.enumerated() {
                let slot = rack.slots[index]
                editors.closeAll(for: slot)
                rack.unload(slot)  // stashes an occupied track stack as a draft
                let instNode = prepared[index].node
                rack.installPreparedInstrument(
                    instNode,
                    into: slot,
                    stashingPrevious: false,
                    preparedFormat: prepared[index].format)
                slot.customName = track.name
                slot.rotoColor = track.color
                slot.gain = track.gain
                slot.mute = false
                slot.solo = false
                slot.pan = 0
                let parameters = slot.parameterList.map { ($0.address, $0.displayName) }
                let cutoff = FaceKnobMapping(
                    knob: StarterSet.padCutoffKnob,
                    address: UInt64(SynthParameter.cutoff.rawValue),
                    name: "Cutoff",
                    nodeID: instNode.id,
                    pluginName: track.component.name)
                slot.knobMappings = FaceKnobAssignment.fillingDefaults(
                    index == 1 ? [cutoff] : [],
                    parameters: parameters,
                    defaultNodeID: instNode.id)
            }
            windowPlacement.workspaceTab = .compose
            select(StarterSet.selectedTrack)
            updateRouting()
            autosaveReady = true
            saveRack(refresh: .all, synchronous: true)
            pruneComposeFocusTabs()
        } catch is CancellationError {
            return
        } catch {
            let detail = error.localizedDescription
            startupError = AppCopy(
                "Could not load the starter set: \(detail)",
                "スターターセットを読み込めませんでした。\(detail)",
                "Starter-Set konnte nicht geladen werden. \(detail)")
            NSLog("starter set load failed: %@", detail)
        }
    }

    private func observeThemeChanges() {
        // ⚠️ **復元し終えてから購読する**（初回起動でも通るよう if の外）。
        // 先に繋ぐと復元そのものが保存を呼び、起動のたびに書き込みが 1 回増える。
        // テーマは設営中に決めるもので頻繁には動かないので、変わった瞬間に保存する
        ThemeStore.shared.onChange = { [weak self] in
            // 音色は取り直さない（テーマは音に関係ない）— `.none` で軽く済む
            self?.saveRack(refresh: .none)
        }

        // ⚠️ **定期保険（30 秒タイマー）は廃止**（mako 裁定 2026-08-03）。
        //
        // 全席に fullState を聞くコストが main を 512-590ms 占有しており、
        // 30 秒ごとに UI が固まっていた（実測）。AU は main 前提の相手なので
        // 逃がせず、巡回で薄めても最大 153ms 残る上にカーソル状態という
        // 複雑さを抱える。**定期的に固まらないこと**を取った。
        //
        // 重い保存は節目だけ: プラグイン画面を閉じた時 / 終了時 / 書き出し。
        // 失うのは「プラグイン画面を開けっぱなしでクラッシュ」した場合の
        // 音色エディットだけ（正常終了なら willTerminate が全部書き切る）
    }

    private func startSelfTestIfRequested() {
        // P1 デバッグ: LADYLAND_SELFTEST=1 で MIDI 入力なしの音声グラフ検証。
        // Memphis をスロット 0 にロード → C4 を 2 秒発音。RMS ログが出れば
        // グラフは正常 = 問題は MIDI 入力側、と切り分けられる。
        if ProcessInfo.processInfo.environment["LADYLAND_SELFTEST"] == "1" {
            rack.installDebugRMSTap()
            Task {
                let component = rack.catalog.first { $0.name.contains("Memphis") }
                    ?? rack.catalog.first { $0.manufacturer.contains("KORG") }
                guard let component else {
                    NSLog("selftest: no KORG instrument found")
                    return
                }
                do {
                    try await rack.load(component, into: rack.slots[0])
                    updateRouting()
                    NSLog("selftest: loaded %@ into slot 0", component.name)
                    try await Task.sleep(for: .seconds(2))
                    NSLog("selftest: note on C4")
                    rack.slots[0].sendMIDI([0x90, 60, 100])
                    try await Task.sleep(for: .seconds(2))
                    rack.slots[0].sendMIDI([0x80, 60, 0])
                    NSLog("selftest: note off")
                    saveRack()  // 保存→次回起動の復元でラウンドトリップ検証
                } catch {
                    NSLog("selftest: %@", String(describing: error))
                }
            }
        }
    }

    // MARK: - UI からの操作（すべてここを通す）

    func select(_ index: Int) {
        hasExplicitEmptySelection = true
        isMasterStripFocused = false
        if studioSelection.pending?.slot != index { studioSelection.cancel() }
        rack.select(index)
        drumSeatFocused = false
        if rack.slots.indices.contains(index), rack.slots[index].effectivePart == .drums {
            lastDrumTrackIndex = index
        }
        updateRouting()
        flashSelectionLed()
        scheduleAutosave()  // [常時保存 1] 選択（クリック / 数字キー 1-8）
    }

    func selectBus(_ busIndex: Int) {
        isMasterStripFocused = false
        studioSelection.cancel()
        rack.selectBus(busIndex)
        updateRouting()
        refreshFocusPane(afterDebounce: false)
        objectWillChange.send()
    }

    func selectMasterStrip() {
        isMasterStripFocused = true
        refreshFocusPane(afterDebounce: false)
        objectWillChange.send()
    }

    func selectFocusedMasterPlugin(_ nodeID: UUID) {
        rack.masterStrip.focusedNodeID = nodeID
        isMasterStripFocused = true
        refreshFocusPane(afterDebounce: false)
        objectWillChange.send()
    }

    func selectNext() {
        isMasterStripFocused = false
        studioSelection.cancel()
        rack.selectNext()
        drumSeatFocused = false
        updateRouting()
        flashSelectionLed()
        scheduleAutosave()  // [常時保存 2] 順送り（→ / VALUE エンコーダー）
    }

    func selectPrevious() {
        isMasterStripFocused = false
        studioSelection.cancel()
        rack.selectPrevious()
        drumSeatFocused = false
        updateRouting()
        flashSelectionLed()
        scheduleAutosave()  // [常時保存 3] 戻し（← / VALUE エンコーダー）
    }

    /// 選択カーソルの相対移動（Cmd+矢印: ±1 = 左右、±8 = 行ジャンプ）
    func selectOffset(_ delta: Int) {
        isMasterStripFocused = false
        studioSelection.cancel()
        rack.selectOffset(delta)
        drumSeatFocused = false
        updateRouting()
        flashSelectionLed()
        scheduleAutosave()  // [常時保存 15] カーソル移動（Cmd+矢印）
    }

    /// LED は物理パッド 8 個 = アクティブバンク（選択のいる行）に対応
    private func flashSelectionLed() {
        ledBus.flashSelection(rack.selected - rack.bankStart)
    }

    func load(_ component: InstrumentComponent, into slot: InstrumentSlot) {
        Task { _ = await loadInstrument(component, into: slot) }
    }

    /// `load` の本体（完了を待てる版）。戻り値 = 載ったか
    @discardableResult
    func loadInstrument(_ component: InstrumentComponent, into slot: InstrumentSlot) async -> Bool {
        let generation = workspaceGeneration
        let rackGeneration = rack.contentGeneration
        do {
            // 差し替え前に旧音源ノードの画面だけを閉じる（同トラック上の FX 窓は維持）
            if let oldInstID = slot.instrumentNode?.id {
                if focusPaneNodeID == oldInstID {
                    focusPaneView = nil
                    focusPaneNodeID = nil
                }
                editors.close(for: oldInstID)
            }
            let preservedFXMappings: [FaceKnobMapping] = slot.knobMappings.filter { mapping in
                guard let nid = mapping.nodeID else { return false }
                return slot.midiFXNodes.contains(where: { $0.id == nid })
                    || slot.audioFXNodes.contains(where: { $0.id == nid })
            }
            try await rack.load(component, into: slot, expectingGeneration: rackGeneration)
            guard workspaceGeneration == generation else { return false }  // 切替をまたいだロードは捨てる
            // プラグイン変更時は全パラメータを既定配置する（mako 裁定
            // 2026-08-01 — マトリクスは配置図。draft は自分の配置を持って
            // 旅をするので、着替え・復元はそれぞれの保存済み配置が戻る）。
            // 前後スタック FX に既に割り当てられている横断マクロノブは温存する。
            // ドラムスロットは LPD8 の K1-K8（現在プログラムの CC）へ
            let parameters = slot.parameterList.map { ($0.address, $0.displayName) }
            if slot === rack.drumSlot {
                let freeLpd8 = lpd8KnobCCs.map(Int.init).filter { cc in
                    !preservedFXMappings.contains(where: { $0.knob == cc })
                }
                slot.knobMappings = preservedFXMappings
                    + FaceKnobAssignment.fillingDefaults(onto: freeLpd8, parameters: parameters)
            } else if let entry = pluginPageDefaults.entry(for: component.name) {
                let resolvedEntryKnobs = resolvePageDefaultKnobs(entry.knobs, on: slot)
                let usedByEntry = Set(resolvedEntryKnobs.map(\.knob))
                slot.knobMappings = resolvedEntryKnobs
                    + preservedFXMappings.filter { !usedByEntry.contains($0.knob) }
                rotoColors.trackCells[slot.index] =
                    entry.cellColors.isEmpty ? nil : entry.cellColors
                NSLog("assign: %@ は自分の Page 既定を使う", component.name)
            } else if let map = gadgetKnobMaps[component.name] {
                let headKnobs = FaceKnobAssignment.applying(map, to: parameters)
                let usedByFX = Set(preservedFXMappings.map(\.knob))
                slot.knobMappings = preservedFXMappings
                    + headKnobs.filter { !usedByFX.contains($0.knob) }
                NSLog("assign: %@ は spec/06 の配置を使う", component.name)
            } else {
                slot.knobMappings = FaceKnobAssignment.fillingDefaults(
                    preservedFXMappings,
                    parameters: parameters,
                    defaultNodeID: slot.defaultMacroNodeID
                )
            }
            updateRouting()
            pruneComposeFocusTabs()  // 差し替えで消えた旧音源のタブを掃除
            if let newInst = slot.instrumentNode {
                slot.focusedNodeID = newInst.id
                editors.refreshThumbnail(for: newInst, slotIndex: slot.index)
                let isSelectedInCompose = (slot === rack.drumSlot || slot.index == InstrumentRack.trackCount)
                    ? drumSeatFocused
                    : (!drumSeatFocused && slot.index == rack.selected)
                if windowPlacement.workspaceTab == .compose && isSelectedInCompose {
                    previewStripNodeInCompose(newInst)
                }
            }
            if slot.index == rack.selected {
                refreshFocusPane(afterDebounce: false)
            }
            scheduleAutosave()  // [常時保存 4] 楽器のロード / 差し替え
            return true
        } catch is CancellationError {
            return false  // Workspace 切替をまたいだ（装着していない）
        } catch {
            let detail = "\(component.name) — \(error.localizedDescription)"
            startupError = AppCopy("Could not load: \(detail)", "ロード失敗: \(detail)", "Laden fehlgeschlagen: \(detail)")
            return false
        }
    }

    /// 席を空にする（タイルの右クリック。mako 要望 2026-09-23）。
    /// 今の姿は draft として棚に残るので、タイルメニューから着せ直せる。
    /// 席の属性（色・名前・既定・席色）は席に残る
    func unload(_ slot: InstrumentSlot) {
        pendingProduceMountTracks.remove(slot.index)
        guard !slot.allNodes.isEmpty else { return }
        // 差し替えと同じ作法: 死んだ view を残さない
        for node in slot.allNodes {
            if focusPaneNodeID == node.id {
                focusPaneView = nil
                focusPaneNodeID = nil
            }
            editors.close(for: node.id)
        }
        rack.unload(slot)
        updateRouting()  // 割当が消える = 横取り集合も変わる
        pruneComposeFocusTabs()
        scheduleAutosave()  // [常時保存 29] 席を空にする
    }

    // MARK: Compose 左リスト（design/22 §UI 2）

    /// Compose 左 L-Peek に並べる席 = 中央キャンバスの演者と**同じ集合**
    /// （稼働トラック + `+` で足した空席 + いま見ている席）。並べ替えはせず Track 1–64 → Drum の順
    func composeNavSlots() -> [InstrumentSlot] {
        PerformerFlowCanvasView.memberSlots(appState: self, drumFocused: drumSeatFocused)
    }

    /// 左 L-Peek のパート目次（voice バッジ = 稼働トラック数、中央の演者カードと同じ意味）
    func composeNavOutline() -> [PartOutlineSection] {
        LeftStageNavModel.partOutline(composeNavSlots().map {
            PartTrackEntry(index: $0.index, part: $0.effectivePart, isActive: Self.isActiveTrack($0))
        })
    }

    /// 今の音色（スタック一式）を棚へ写す。席はそのまま鳴り続ける。fullState を取るので重い保存の節目
    func saveToDraftShelf(_ slot: InstrumentSlot) {
        guard slot.keepCopyOnShelf() else { return }
        objectWillChange.send()
        saveRack(refresh: .all)
    }

    /// トラックを空にしてリストから外す（スタックは棚に残る・パート指定と名前も外す）
    func clearTrack(_ slot: InstrumentSlot) {
        pendingProduceMountTracks.remove(slot.index)
        unload(slot)
        slot.explicitPart = nil
        slot.customName = nil
        if lastDrumTrackIndex == slot.index { lastDrumTrackIndex = nil }
        moveFocus(awayFrom: slot)
        updateRouting()  // ドラムの演奏先・横取り集合を外した席から外す
        syncActiveProduceSessionFromLiveRack()
        refreshXTouchProduceFocus()
        objectWillChange.send()
        scheduleAutosave()
    }

    /// 外した席が選択 / Drum フォーカスのせいでリストに残らないよう、残っている可視トラックへ選択を移す。
    /// 1 つも無ければ「空席の明示選択」を解く（Santa R2-4）
    private func moveFocus(awayFrom slot: InstrumentSlot) {
        if slot === rack.drumSlot {
            drumSeatFocused = false
        } else if slot.index == rack.selected,
                  let next = rack.slots.first(where: { $0 !== slot && (Self.isActiveTrack($0) || $0.explicitPart != nil) }) {
            select(next.index)
        }
        let focus = drumSeatFocused ? rack.drumSlot : rack.selectedSlot
        if !Self.isActiveTrack(focus) && focus.explicitPart == nil {
            hasExplicitEmptySelection = false
        }
    }

    /// `+` で足しただけの空席（名前付きでも）をリストから外す
    func removeEmptyTrack(_ slot: InstrumentSlot) {
        guard slot.allNodes.isEmpty else { return }
        slot.explicitPart = nil
        slot.customName = nil
        if lastDrumTrackIndex == slot.index { lastDrumTrackIndex = nil }
        moveFocus(awayFrom: slot)
        updateRouting()
        objectWillChange.send()
        scheduleAutosave()
    }

    /// タイル並び替え（番号バッジのドラッグ&ドロップ）: スロット中身の交換 →
    /// エディタウィンドウの担当替え → ルーティング同期。選択は楽器に追従する
    /// ため keyboard target の AU は変わらず、音は切れない
    func swapTiles(_ a: Int, _ b: Int) {
        rack.swapSlots(a, b)
        editors.swap(a, b)
        // 最後に選んだ Drums の席は中身ごと動く（並び替えでドラムの演奏先を取り違えない）
        if lastDrumTrackIndex == a { lastDrumTrackIndex = b } else if lastDrumTrackIndex == b { lastDrumTrackIndex = a }
        updateRouting()
        scheduleAutosave()  // [常時保存 5] タイル並び替え（TERM 落ちで配置消失の実例あり）
    }

    /// 棚の draft を着る（タイルメニューから。design/06 §8 Drafts）
    /// **この席の既定を覚える**（mako 要望 2026-08-06「set default / load default が欲しい」）。
    /// 音色（fullState）と割当をまとめて捕まえるので、**保存の節目**でもある
    func rememberDefault(on slot: InstrumentSlot) {
        slot.rememberAsDefault()
        saveRack(refresh: .all)  // 覚えた瞬間に SSOT へ書く（次の起動でも戻れる）
        NSLog("default: %@ を既定として覚えた", slot.displayName ?? "(empty)")
    }

    /// **この席の既定へ戻す**。draft と違って何度でも戻れる
    func loadDefault(on slot: InstrumentSlot) {
        Task { @MainActor in
            for node in slot.allNodes {
                if focusPaneNodeID == node.id {
                    focusPaneView = nil
                    focusPaneNodeID = nil
                }
                editors.close(for: node.id)
            }
            let generation = workspaceGeneration
            await rack.loadDefault(on: slot)
            guard workspaceGeneration == generation else { return }  // 切替をまたいだ（Santa R2-2）
            updateRouting()  // 割当が変わる = 横取り集合も変わる
            pruneComposeFocusTabs()
            editors.refreshThumbnail(for: slot)
            if slot.index == rack.selected {
                refreshFocusPane(afterDebounce: false)
            }
            saveRack(refresh: .all)
        }
    }

    func activateDraft(_ draft: Draft, on slot: InstrumentSlot) {
        Task {
            // 差し替えと同じ作法: 旧プラグイン群の画面を閉じてから
            for node in slot.allNodes {
                if focusPaneNodeID == node.id {
                    focusPaneView = nil
                    focusPaneNodeID = nil
                }
                editors.close(for: node.id)
            }
            let generation = workspaceGeneration
            await rack.activateDraft(withID: draft.id, on: slot)
            guard workspaceGeneration == generation else { return }  // 切替をまたいだ（Santa R2-2）
            updateRouting()
            pruneComposeFocusTabs()
            editors.refreshThumbnail(for: slot)
            if slot.index == rack.selected {
                refreshFocusPane(afterDebounce: false)
            }
            scheduleAutosave()  // [常時保存 16] draft 切替
        }
    }

    /// Cmd+Return: アクティブ draft を空きトラックへ昇格して focus 移動。
    /// 音は切れない（AU を席ごと移す）。工房は棚の最新を着せ直す
    func promoteDraft() {
        isMasterStripFocused = false
        Task {
            let sourceIndex = rack.selected
            let generation = workspaceGeneration
            guard let target = await rack.promoteActiveDraft(),
                  workspaceGeneration == generation else { return }  // 切替をまたいだ（Santa R2-2）
            // プラグイン画面の担当替え（昇格先は空席だったので実質 move）
            editors.swap(sourceIndex, target)
            updateRouting()
            flashSelectionLed()
            // 着せ直した工房の顔を撮り直す（空のままなら no-op）
            if rack.slots[sourceIndex].audioUnit != nil {
                editors.refreshThumbnail(for: rack.slots[sourceIndex])
            }
            scheduleAutosave()  // [常時保存 17] 昇格（Cmd+Return）
        }
    }

    /// 選択中スロットの音量を増減（↑↓ キー）
    func adjustSelectedGain(_ delta: Float) {
        let slot = rack.selectedSlot
        slot.gain = min(1.0, max(0.0, slot.gain + delta))
        scheduleAutosave()  // [常時保存 6] 音量（押しっぱなしはデバウンスが畳む）
    }

    /// スロットのミュートを切り替える（タイルの音量値クリック / Track 面。
    /// ROTO MIXER 冊のボタンからの変更は RotoService 側で保存まで走る）
    func toggleMute(_ slot: InstrumentSlot) {
        slot.mute.toggle()
        xtouch.onChange()
        scheduleAutosave()  // [常時保存 25] ミュート（UI から）
    }

    /// トラックカラーを設定する（Track 面。nil = 未設定へ戻す）
    func setTrackColor(_ slot: InstrumentSlot, to color: UInt8?) {
        slot.rotoColor = color
        scheduleAutosave()  // [常時保存 26] トラックカラー
        roto.refreshVcm()
        scheduleRotoLiveBurn()
    }

    /// トラック名を設定する（Track 面。空・空白だけは nil = プラグイン名へ戻す）
    func setTrackName(_ slot: InstrumentSlot, to name: String?) {
        let trimmed = name?.trimmingCharacters(in: .whitespaces)
        slot.customName = (trimmed?.isEmpty ?? true) ? nil : trimmed
        // 名前はパート推論と「稼働席」の判定に効く — ドラムの演奏先を解決し直す
        updateRouting()
        scheduleAutosave()  // [常時保存 27] トラック名
        scheduleRotoLiveBurn()
    }

    func toggleBusMute(_ bus: BusStrip) {
        bus.mute.toggle()
        objectWillChange.send()
        scheduleAutosave()
    }

    func setBusGain(_ bus: BusStrip, to value: Float) {
        bus.gain = min(1, max(0, value))
        if let ch = xtouch.assignedChannel(forBusIndex: bus.index) {
            xtouch.noteHostGainEdited(channel: ch)
        }
        xtouch.onChange()
        scheduleAutosave()
    }

    func setBusPan(_ bus: BusStrip, to value: Float) {
        bus.pan = min(1, max(-1, value))
        xtouch.onChange()
        scheduleAutosave()
    }

    func setBusColor(_ bus: BusStrip, to color: UInt8?) {
        bus.rotoColor = color
        objectWillChange.send()
        scheduleAutosave()
        roto.refreshVcm()
        scheduleRotoLiveBurn()
    }

    func setBusName(_ bus: BusStrip, to name: String?) {
        let trimmed = name?.trimmingCharacters(in: .whitespaces)
        bus.customName = (trimmed?.isEmpty ?? true) ? nil : trimmed
        objectWillChange.send()
        scheduleAutosave()
        roto.refreshVcm()
        scheduleRotoLiveBurn()
    }

    func clearMasterAudioFX() {
        for node in rack.masterStrip.audioFXNodes {
            if focusPaneNodeID == node.id {
                focusPaneView = nil
                focusPaneNodeID = nil
            }
            editors.close(for: node.id)
        }
        rack.clearMasterAudioFX()
        objectWillChange.send()
        pruneComposeFocusTabs()
        scheduleAutosave()
    }

    /// 操作面の CC 1 つ — 机で載せた部品が意味を決める（`SurfaceMapping`）
    func handleSurface(cc: UInt8, value: UInt8) {
        // トランスポート列は机の部品ではない — 部品より先に見る（design/11）
        if let action = Transport.action(nanoKontrolCC: cc, value: value) {
            transport(action)
            return
        }
        let bank = MixerModel.bankIndices(selected: rack.selected, trackCount: rack.slots.count)
        if windowPlacement.docks?["mixer"] == "nanokontrol.faders" {
            if (cc == 58 || cc == 59), value > 0 {
                stepStudioBank(cc == 58 ? -1 : 1)
                return
            }
            if (16..<24).contains(cc), let pending = studioSelection.pending {
                let column = Int(cc - 16)
                if bank.indices.contains(column), bank[column] == pending.slot {
                    studioSelection.turn(slot: pending.slot, value: value)
                    return
                }
            }
        }
        guard
            let action = SurfaceMapping.action(
                cc: cc, value: value, docks: windowPlacement.docks ?? [:], bank: bank,
                page: activeKnobPage ?? rotoPage)
        else { return }
        switch action {
        case .selectInput(let index):
            pressStudioSelect(index)
        case .gain(let index, let gain):
            guard rack.slots.indices.contains(index) else { return }
            let slot = rack.slots[index]
            // ピックアップ — 実機のフェーダーが今の音量を通るまで掴まない
            guard surfaceGainPickup.accept(knob: index, value: Double(gain), target: Double(slot.gain))
            else { return }
            setGain(slot, to: gain)
        case .toggleMute(let index):
            guard rack.slots.indices.contains(index) else { return }
            toggleMute(rack.slots[index])
        case .trackKnob(let seat, let value):
            faceKnobs.handle(knob: seat, value127: Int(value))
            scheduleAutosave()  // [常時保存 29] 操作面 → Track ノブ
        }
    }

    func studioKeyboardSlot(_ keyboard: StudioKeyboard) -> Int? {
        switch keyboard {
        case .numa: secondKeyboardSlot
        case .keystage: synthInput1Slot
        case .miniLab: miniLabSlot
        }
    }

    func studioInputs(for index: Int) -> [StudioKeyboard] {
        StudioKeyboard.allCases.filter { (studioKeyboardSlot($0) ?? rack.selected) == index }
    }

    func setStudioKeyboard(_ keyboard: StudioKeyboard, slot: Int?) {
        switch keyboard {
        case .numa: secondKeyboardSlot = slot
        case .keystage: synthInput1Slot = slot
        case .miniLab: miniLabSlot = slot
        }
    }

    func pressStudioSelect(_ index: Int) {
        guard rack.slots.indices.contains(index) else { return }
        // Read the current source before selecting: unbound keyboards follow selection.
        let current = studioInputs(for: index).first
        let commit = studioSelection.press(slot: index, current: current)
        select(index)
        if let commit {
            setStudioKeyboard(commit.keyboard, slot: commit.slot)
        }
    }

    /// Compose の `Drums` で Drum 席（64）のピルを選んだ: ドラムの演奏先を Drum 席へ（鍵盤の選択は動かさない）
    func focusDrumSlot() {
        hasExplicitEmptySelection = true
        drumSeatFocused = true
        if rack.drumSlot.effectivePart == .drums { lastDrumTrackIndex = rack.drumSlot.index }
        updateRouting()
        objectWillChange.send()
    }

    /// ドラムの演奏先のトラック番号（FGDP-50 / LPD8 の発音・Orbits の Overdub・`[◎ P]` が共有する 1 席）
    var activeDrumTrackIndex: Int {
        DrumTargetResolver.resolve(
            selected: drumSeatFocused ? rack.drumSlot.index : rack.selected,
            lastDrumTrack: lastDrumTrackIndex,
            candidates: (rack.slots + [rack.drumSlot]).map { slot in
                DrumTargetResolver.Candidate(
                    index: slot.index, part: slot.effectivePart, isActive: Self.isActiveTrack(slot),
                    isExplicitPart: slot.explicitPart != nil,
                    hasMultiSampler: slot.audioUnit?.auAudioUnit is LadyMultiSampler)
            })
    }

    /// ドラムの演奏先の席（`activeDrumTrackIndex`）
    var activeDrumSlot: InstrumentSlot { storySlot(activeDrumTrackIndex) ?? rack.drumSlot }

    /// Story / Drum Pad Orbits のトラック番号 → 席。`0..<64` は通常トラック、`64`（= トラック総数）は Drum 席
    func storySlot(_ track: Int) -> InstrumentSlot? {
        if track == StoryDocument.drumTrackIndex { return rack.drumSlot }
        return rack.slots.indices.contains(track) ? rack.slots[track] : nil
    }

    /// Drum Pad Orbits の配線（design/21 §4）
    private func configureDrumOrbits() {
        drumOrbits.tempo = { [weak self] in self?.playbackBPM ?? 120 }
        drumOrbits.startBeat = { [weak self] in
            guard let story = self?.storyController, story.isPlaying else { return 0 }
            return story.currentBeat
        }
        drumOrbits.send = { [weak self] track, bytes in
            self?.storySlot(track)?.sendMIDI(bytes, fromSequencer: true)
        }
        drumOrbits.isControlNote = { [weak self] track, note in
            self?.isSamplerControlNote(track: track, note: note) ?? false
        }
        // Story がこのトラックの投影（Sync to Story）を再生している間は Orbits から同じ打点を鳴らさない
        drumOrbits.isTrackSuppressed = { [weak self] track in
            guard let story = self?.storyController, story.isPlaying else { return false }
            return story.document.referencesDrumOrbitProjection(track: track)
        }
        drumOrbits.onChange = { [weak self] in self?.scheduleAutosave() }
        drumOrbits.onSamplerSync = { [weak self] track, sync in
            self?.multiSampler(on: track)?.syncOrbitState(
                recording: sync.recording, quantize: sync.quantize, cycle: sync.cycle)
        }
        // 実機の打鍵（Overdub / ERASE / Last-Hit）。FGDP-50 / LPD8 はどちらもドラムの演奏先
        // （`activeDrumTrackIndex`）へ届く — 鳴った席と刻む席を割らないよう、router が発音と
        // 同じロックの内側で読んだトラック番号をそのまま使う
        router.observeDrumHits { [weak self] track, status, note, velocity, time in
            DispatchQueue.main.async {
                self?.drumOrbits.padInput(
                    track: track, status: status, note: note, velocity: velocity, time: time)
            }
        }
    }

    /// Story の送出判定: 操作子への Note On だけ止め、Note Off（velocity 0）は常に通す
    nonisolated static func storyNoteShouldSend(velocity: UInt8, isControl: Bool) -> Bool {
        velocity == 0 || !isControl
    }

    /// FLOW モードの `A1–A8`（SP-303 の操作子）か — 鳴らす・録る経路から外す
    func isSamplerControlNote(track: Int, note: UInt8) -> Bool {
        guard let flow = multiSampler(on: track)?.flowState else { return false }
        return flow.padMap.pad(forNote: note).map(flow.isControl) ?? false
    }

    /// 席に載っている `Finger Sampler 50`（無ければ nil）
    func multiSampler(on track: Int) -> LadyMultiSampler? {
        storySlot(track)?.audioUnit?.auAudioUnit as? LadyMultiSampler
    }

    /// `Finger Sampler 50` の `A4–A7` を Drum Pad Orbits へ（ロード・差し替えの節目で張り直す）
    private func wireDrumOrbitTransport() {
        for slot in rack.slots + [rack.drumSlot] {
            guard let sampler = slot.audioUnit?.auAudioUnit as? LadyMultiSampler else { continue }
            let track = slot.index
            sampler.syncLocalControlFlag(on: fgdpLocalControlOn)
            sampler.onTransport = { [weak self, weak sampler] action in
                Task { @MainActor in
                    guard let self, let sampler else { return }
                    let resolved: FlowTransportAction
                    if case .eraseHeld = action {
                        resolved = .eraseHeld(sampler.isEraseHeld)
                    } else {
                        resolved = action
                    }
                    self.drumOrbits.handleTransport(resolved, track: track)
                }
            }
            sampler.onLocalControlChanged = { [weak self] localOn in
                Task { @MainActor in
                    guard let self else { return }
                    self.fgdpManualToggleRevision &+= 1
                    let rev = self.fgdpManualToggleRevision
                    self.fgdpLocalControlOn = localOn
                    if localOn {
                        self.fgdpManualLocalOnOverride = true
                        if let task = self.fgdpAutoLocalOffTask {
                            await task.value
                            guard self.fgdpManualToggleRevision == rev, self.fgdpManualLocalOnOverride else { return }
                            if self.fgdpAutoLocalOffApplied || self.fgdpAutoLocalOffAttempted {
                                await self.restoreFGDPAutoLocalControlOnIfNeeded()
                            }
                        } else {
                            self.fgdpAutoLocalOffApplied = false
                            self.fgdpAutoLocalOffAttempted = false
                        }
                    } else {
                        self.fgdpManualLocalOnOverride = false
                    }
                    self.syncSamplerLocalControlFlags(on: localOn)
                }
            }
        }
    }

    private func syncSamplerLocalControlFlags(on localOn: Bool) {
        for slot in rack.slots + [rack.drumSlot] {
            guard let sampler = slot.audioUnit?.auAudioUnit as? LadyMultiSampler else { continue }
            sampler.syncLocalControlFlag(on: localOn)
        }
    }

    private var isFgdpCurrentlyConnected: Bool {
        if let testProbe = fgdpIsConnectedForTest { return testProbe() }
        return wasFgdpConnected
            || midiConnected.contains { $0.route == .fgdp }
            || midiUse.devices.contains { $0.profileID == "fgdp" && midiUse.owns($0) }
    }

    private func resetFGDPConnectionState() {
        fgdpConnectionGeneration &+= 1
        fgdpAutoLocalOffApplied = false
        fgdpAutoLocalOffAttempted = false
        fgdpAutoLocalOffFailedGeneration = nil
        fgdpManualLocalOnOverride = false
        fgdpLocalControlOn = true
        syncSamplerLocalControlFlags(on: true)
    }

    /// 接続通知（`onAcquired` / `onSnapshot`）から自動 Local Off を 1 本だけ起動する。
    /// 終了中・失敗済み世代では起動しない（200ms ポーリングでの無限リトライ・終了レースを抑止）。
    func scheduleFGDPAutoLocalOffIfNeeded(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard !fgdpTerminating,
              fgdpDisabling.isEmpty,
              !fgdpAutoLocalOffApplied,
              !fgdpManualLocalOnOverride,
              fgdpAutoLocalOffTask == nil,
              fgdpAutoLocalOffFailedGeneration != fgdpConnectionGeneration else { return }
        fgdpAutoLocalOffTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.applyFGDPAutoLocalControlOffIfNeeded(environment: environment)
        }
    }

    /// FGDP-50 接続時の自動 `Local Control Off`（退避路 `LADYLAND_FGDP_LOCAL_OFF=0`）。
    /// `lnx` の 3-byte 単一メッセージ制約に従い 16 通を順次送り、全通完走・接続維持・非終了時のみ完了扱いとする。
    func applyFGDPAutoLocalControlOffIfNeeded(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async {
        defer { fgdpAutoLocalOffTask = nil }
        guard FgdpLocalControl.isAutoOffEnabled(environment: environment),
              !fgdpTerminating,
              fgdpDisabling.isEmpty,
              !fgdpAutoLocalOffApplied,
              !fgdpManualLocalOnOverride,
              fgdpAutoLocalOffFailedGeneration != fgdpConnectionGeneration else { return }
        let generation = fgdpConnectionGeneration
        // 1 通でも送られる可能性があるため、送信開始直前に attempted を立てて終了復帰漏れを防ぐ
        fgdpAutoLocalOffAttempted = true
        let messages = FgdpLocalControl.frames(localOn: false)
        let shouldContinue: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            return !self.fgdpTerminating && self.fgdpDisabling.isEmpty && !self.fgdpManualLocalOnOverride
        }
        let sent: Bool
        if let sender = fgdpControlSender {
            sent = await sender(messages)
        } else if await midiUse.sendMessages(profileID: "fgdp", messages: messages, shouldContinue: shouldContinue) {
            sent = true
        } else if shouldContinue(), fgdpConnectionGeneration == generation, isFgdpCurrentlyConnected {
            sent = LadyMultiSampler.sendMessagesToFingerDrumPad(messages)
        } else {
            sent = false
        }
        guard sent else {
            if !fgdpTerminating, fgdpDisabling.isEmpty, fgdpConnectionGeneration == generation, !fgdpManualLocalOnOverride {
                fgdpAutoLocalOffFailedGeneration = generation
            }
            return
        }
        guard !fgdpTerminating,
              fgdpDisabling.isEmpty,
              fgdpConnectionGeneration == generation,
              isFgdpCurrentlyConnected,
              !fgdpManualLocalOnOverride else { return }
        fgdpAutoLocalOffFailedGeneration = nil
        fgdpAutoLocalOffApplied = true
        fgdpLocalControlOn = false
        syncSamplerLocalControlFlags(on: false)
        NSLog("fgdp: Local Control Off を送信（16ch × 3byte）")
    }

    /// 自動適用済み（または送信開始済み）の `Local Control Off` を `Local On` へ戻す（`midiUse.stop()` や `setEnabled(false)` より前に呼ぶ）。
    /// `sent == true` のときだけ成功状態へ更新し、失敗を成功へ偽装しない。
    @discardableResult
    func restoreFGDPAutoLocalControlOnIfNeeded(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> Bool {
        guard FgdpLocalControl.isAutoOffEnabled(environment: environment),
              fgdpAutoLocalOffApplied || fgdpAutoLocalOffAttempted else { return false }
        let messages = FgdpLocalControl.frames(localOn: true)
        let sent: Bool
        if let sender = fgdpControlSender {
            sent = await sender(messages)
        } else if await midiUse.sendMessages(profileID: "fgdp", messages: messages) {
            sent = true
        } else {
            sent = LadyMultiSampler.sendMessagesToFingerDrumPad(messages)
        }
        if sent {
            fgdpAutoLocalOffApplied = false
            fgdpAutoLocalOffAttempted = false
            fgdpLocalControlOn = true
            syncSamplerLocalControlFlags(on: true)
        }
        NSLog("fgdp: Local Control On 復帰送信（%@）", sent ? "完了" : "失敗/未接続")
        return sent
    }

    /// 終了時の非同期後片付け。最初に `fgdpTerminating` を立てて進行中の自動 Off を待ち切り、
    /// `midiUse.stop()` で `access.clear()` する**前に** FGDP-50 を復帰させる
    func prepareForTermination(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) async {
        fgdpTerminating = true
        storyController.stop()
        if let task = fgdpAutoLocalOffTask {
            await task.value
        }
        await restoreFGDPAutoLocalControlOnIfNeeded(environment: environment)
        await fieldLink.stop()
        await floorBurst.stop()
        await midiUse.stop()
    }

    /// オービットの打点群を Story の Drum トラックへ書き出す（`[Sync to Story]`）
    func syncDrumOrbitsToStory(track: Int) {
        let document = drumOrbits.document(for: track)
        storyController.edit { $0.upsertDrumOrbitProjection(document) }
    }

    /// 空の席に `Finger Sampler 50` を載せ、内蔵スターターキットで即鳴る状態にする
    func loadMultiSamplerStarterKit(track: Int) async {
        guard let slot = storySlot(track),
              let component = rack.catalog.first(where: { $0.name == LadyMultiSampler.displayName }),
              await loadInstrument(component, into: slot) else { return }
        multiSampler(on: track)?.loadStarterKit()
    }

    private func configureStory() {
        storyController.tempo = { [weak self] in self?.playbackBPM ?? 120 }
        storyController.sendNote = { [weak self] track, note, velocity in
            guard let self, let slot = storySlot(track) else { return }
            // ⚠️ FLOW の A1–A8 は操作子 — Story から Note On を送るとサンプラーが押下と解釈する（design/21 §5）。
            // Note Off は必ず通す: PLAY で鳴らし始めた Gate / Loop が FLOW へ戻した後も解放されるように
            guard Self.storyNoteShouldSend(
                velocity: velocity, isControl: isSamplerControlNote(track: track, note: note)) else { return }
            slot.sendMIDI([velocity == 0 ? 0x80 : 0x90, note, velocity], fromSequencer: true)
        }
        storyController.setParameter = { [weak self] track, knob, value in
            guard let slot = self?.storySlot(track) else { return }
            FaceKnobController.applyStoryValue(value, knob: knob, in: slot)
        }
        storyController.updateAudio = { [weak self] clips, bpm in
            guard let self else { return }
            storyAudio.update(clips, bpm: bpm, rack: rack)
        }
        storyController.recordingChanged = { [weak self] recording in
            guard let self else { return }
            rack.hostTempo.recordArmed = recording
            refreshTransportReadout()
            if recording {
                router.observeNotes { [weak self] track, status, note, velocity, source, time in
                    DispatchQueue.main.async {
                        // FLOW の A1–A8（ORBIT REC / ERASE …）はテイクに入れない
                        // （FGDP-50 の LinkGroup 8ms 同時ゴーストは `MIDIRouter.routeFingerDrum` の入口で除外済み）
                        guard let self, !self.isSamplerControlNote(track: track, note: note) else { return }
                        self.storyController.captureNote(track: track, status: status, note: note,
                            velocity: velocity, source: source, time: time)
                    }
                }
            } else {
                router.observeNotes(nil)
            }
        }
        let knobInput: (Int, Int, Float) -> Bool = { [weak self] track, seat, value in
            guard let self, let position = KnobPages.index(forCC: seat) else { return false }
            return storyController.knobInput(track: track, seat: seat, position: position, value: value)
        }
        faceKnobs.onInput = knobInput
        secondFaceKnobs.onInput = knobInput
        miniLabFaceKnobs.onInput = knobInput
        roto.onStoryKnob = knobInput
        Publishers.CombineLatest3(storyController.$sculptsWithKnobs, storyController.$selectedPatternID,
                                  storyController.$document)
            .map { enabled, id, document -> [Double] in
                guard enabled, let id, let pattern = document.pattern(id),
                      case let .parametric(rule, _) = pattern.kind else { return [] }
                return rule.knobPositions
            }
            .removeDuplicates()
            .sink { [weak self] values in self?.roto.storyKnobValues = values }
            .store(in: &cancellables)
        storyController.beginMonitoring()
    }

    // MARK: - トランスポート（design/11。mako 裁定 2026-10-09「Aで進めよう」）

    /// 機材・Story Pane が共有するトランスポート。PLAY は AU に小節の頭を宣言し、
    /// Story を再生する。STOP は拍を戻して発音を解放し、REC はテイクを開始／確定する。
    func transport(_ action: TransportAction) {
        switch action {
        case .play:
            guard autosaveReady || !isLoadingStarterSet else { return }
            rack.hostTempo.declareDownbeat()
            storyController.start()
            if rack.hasLoadedStems {
                rack.stemTransport.play()
            }
            floorBurst.declareDownbeat()
            fieldLink.sendCue("downbeat", label: "Downbeat")
            NSLog("transport: PLAY — 小節の頭を宣言")
        case .stop:
            rack.hostTempo.resetBeat()
            rack.stemTransport.pause()
            panic()
        case .record:
            storyController.toggleRecord()
            NSLog("transport: REC %@", rack.hostTempo.recordArmed ? "on" : "off")
        case .rewind:
            rack.hostTempo.shiftDownbeat(bars: -1)
            storyController.seek(to: storyController.currentBeat - StoryDocument.beatsPerBar)
            if rack.hasLoadedStems {
                rack.stemTransport.seek(to: max(0, rack.stemTransport.currentPositionSeconds - 2.0))
            }
        case .fastForward:
            rack.hostTempo.shiftDownbeat(bars: 1)
            storyController.seek(to: storyController.currentBeat + StoryDocument.beatsPerBar)
            if rack.hasLoadedStems {
                rack.stemTransport.seek(to: rack.stemTransport.currentPositionSeconds + 2.0)
            }
        }
        refreshTransportReadout()
    }

    /// 画面用の読み出し（小節.拍 / 経過 / REC）。頭がある間だけ 10Hz で更新し、
    /// 値が変わった時だけ publish（ノブストリップの再描画嵐を避ける）
    @Published private(set) var transportReadout: TransportReadout?
    var isTransportPlaying: Bool {
        storyController.isPlaying || rack.stemTransport.isPlaying || transportReadout != nil
    }

    func toggleTransport() {
        transport(isTransportPlaying ? .stop : .play)
    }

    private var transportTicker: Timer?

    private func refreshTransportReadout() {
        let next = TransportReadout.make(
            positionSeconds: rack.hostTempo.positionSeconds,
            bpm: playbackBPM,
            recordArmed: rack.hostTempo.recordArmed,
            positionBeats: storyController.isPlaying ? storyController.currentBeat : rack.hostTempo.positionBeats)
        if next != transportReadout { transportReadout = next }
        if next == nil {
            transportTicker?.invalidate()
            transportTicker = nil
        } else if transportTicker == nil {
            transportTicker = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refreshTransportReadout() }
            }
        }
    }

    func stepStudioBank(_ direction: Int) {
        let target = StudioTrackSelection.bankTarget(
            selected: rack.selected, trackCount: rack.slots.count, direction: direction)
        guard target != rack.selected else { return }
        studioSelection.cancel()
        surfaceGainPickup.reset()
        select(target)
    }

    /// トラックの gain を直接設定する（Track 面のスライダー）
    func setGain(_ slot: InstrumentSlot, to value: Float) {
        slot.gain = min(1.0, max(0.0, value))
        if let ch = xtouch.assignedChannel(forSlotIndex: slot.index) {
            xtouch.noteHostGainEdited(channel: ch)
        }
        xtouch.onChange()
        scheduleAutosave()  // [常時保存 28] 音量（ドラッグはデバウンスが畳む）
    }

    func setPan(_ slot: InstrumentSlot, to value: Float) {
        slot.pan = min(1.0, max(-1.0, value))
        xtouch.onChange()
        scheduleAutosave()
    }

    func toggleSolo(_ slot: InstrumentSlot) {
        slot.solo.toggle()
        xtouch.onChange()
        scheduleAutosave()
    }

    /// 複数音声 / 動画ファイル（またはフォルダ）を空リール `Lady Tape` 卓席 → 空きトラックの順へ一括装填する（design/24）
    @discardableResult
    func importStems(urls: [URL]) async -> [Int] {
        let wsGen = workspaceGeneration
        let rackGen = rack.contentGeneration
        let collected = StemBulkImporter.collectSupportedURLs(from: urls)
        guard !collected.isEmpty else { return [] }
        let reusableTapeIndices = rack.slots.compactMap { slot -> Int? in
            guard let tape = slot.audioUnit?.auAudioUnit as? LadyTape else { return nil }
            let snap = tape.snapshot()
            return (snap.sourceURL == nil && !snap.isLoading) ? slot.index : nil
        }
        let occupied = Set(rack.slots.filter(Self.isActiveTrack).map(\.index))
        let assignments = StemBulkImporter.plan(
            urls: collected,
            occupiedTrackIndices: occupied,
            reusableTapeTrackIndices: reusableTapeIndices,
            maxTracks: InstrumentRack.trackCount
        )
        guard !assignments.isEmpty else { return [] }

        struct MountedStemTarget {
            let item: StemImportAssignment
            let tape: LadyTape
            let reusedExistingTape: Bool
        }

        var mountedTargets: [MountedStemTarget] = []
        for item in assignments {
            guard workspaceGeneration == wsGen, rack.contentGeneration == rackGen else {
                return []
            }
            let slot = rack.slots[item.trackIndex]
            let reusedExistingTape = (slot.audioUnit?.auAudioUnit is LadyTape)
            if !reusedExistingTape {
                guard await loadInstrument(LadyTape.catalogEntry, into: slot) else { continue }
            }
            guard workspaceGeneration == wsGen, rack.contentGeneration == rackGen,
                  let tape = slot.audioUnit?.auAudioUnit as? LadyTape
            else {
                return []
            }
            slot.customName = item.trackName
            slot.explicitPart = item.part
            mountedTargets.append(
                MountedStemTarget(item: item, tape: tape, reusedExistingTape: reusedExistingTape)
            )
        }
        guard !mountedTargets.isEmpty else { return [] }

        // 全トラックの音声読み込みと波形ピーク集計を並列実行する
        let decodeOutcomes = await withTaskGroup(of: (Int, Bool).self, returning: [Int: Bool].self) { group in
            for target in mountedTargets {
                let trackIdx = target.item.trackIndex
                let url = target.item.url
                let tape = target.tape
                group.addTask {
                    do {
                        try await tape.loadFileAsync(at: url)
                        return (trackIdx, true)
                    } catch {
                        NSLog("tape: ⚠️ %@ の読み込みに失敗 — %@", url.lastPathComponent, error.localizedDescription)
                        return (trackIdx, false)
                    }
                }
            }
            var map: [Int: Bool] = [:]
            for await (trackIdx, succeeded) in group {
                map[trackIdx] = succeeded
            }
            return map
        }

        guard workspaceGeneration == wsGen, rack.contentGeneration == rackGen else {
            return []
        }

        var loadedIndices: [Int] = []
        for target in mountedTargets {
            let slot = rack.slots[target.item.trackIndex]
            if decodeOutcomes[target.item.trackIndex] == true {
                slot.customName = target.item.trackName
                slot.explicitPart = target.item.part
                slot.instrumentNode?.refreshStateCache()
                loadedIndices.append(target.item.trackIndex)
            } else if target.reusedExistingTape {
                target.tape.unloadFile()
                slot.customName = nil
            } else {
                clearTrack(slot)
            }
        }
        if let first = loadedIndices.first {
            select(first)
        }
        syncActiveProduceSessionFromLiveRack()
        refreshXTouchProduceFocus()
        objectWillChange.send()
        saveRack(refresh: .all)
        return loadedIndices
    }

    // MARK: - Produce マルチセッション & X-Touch 連動（design/24）

    func setProduceCenterMode(_ mode: ProduceCenterMode) {
        guard produceCenterMode != mode else {
            refreshXTouchProduceFocus()
            return
        }
        produceCenterMode = mode
        refreshXTouchProduceFocus()
    }

    /// `Produce`（`Stems` 面）に居て装填済みステムが 1 本以上ある間、X-Touch の Ch 1〜8 をステム列へ 1:1 直結する
    func refreshXTouchProduceFocus() {
        let shouldFocus = windowPlacement.stageShell.workspaceTab == .produce
            && produceCenterMode == .stems
            && !rack.loadedStemSlots.isEmpty
        xtouch.setProduceStemsActive(shouldFocus)
    }

    /// Produce ステージ統合トランスポート（TopEdge・Space キー・X-Touch CYCLE 共有）
    func toggleProduceStemPlayback() {
        guard autosaveReady || !isLoadingStarterSet else { return }
        if rack.stemTransport.isPlaying {
            rack.stemTransport.pause()
        } else {
            let maxEnd = rack.maxStemTimelineSeconds
            if maxEnd > 0.05, rack.stemTransport.currentPositionSeconds >= maxEnd {
                rack.stemTransport.rewindToStart()
            }
            rack.stemTransport.play()
        }
        refreshTransportReadout()
        objectWillChange.send()
        scheduleAutosave()
    }

    func rewindProduceStemToStart() {
        rack.stemTransport.rewindToStart()
        refreshTransportReadout()
        objectWillChange.send()
        scheduleAutosave()
    }

    func stopProduceStemPlayback() {
        rack.stemTransport.pause()
        panic()
        refreshTransportReadout()
        objectWillChange.send()
        scheduleAutosave()
    }

    func toggleProduceStemLoop() {
        if rack.stemTransport.loopRange == nil {
            let end = max(4.0, rack.maxStemTimelineSeconds)
            rack.stemTransport.setLoop(start: 0, end: end, enabled: true)
        } else {
            rack.stemTransport.setLoopEnabled(!rack.stemTransport.loopEnabled)
        }
        objectWillChange.send()
        scheduleAutosave()
    }

    func clearProduceStemLoop() {
        rack.stemTransport.clearLoop()
        objectWillChange.send()
        scheduleAutosave()
    }

    @discardableResult
    func handleProduceSpaceKey(stage: WorkspaceTab) -> Bool {
        guard stage == .produce, !editorModeOn, rack.hasLoadedStems else { return false }
        toggleProduceStemPlayback()
        return true
    }

    /// X-Touch（Mackie Control）からの受信イベントを統合処理する（Transport / Cycle / Jog / ミキサーストリップ）
    func handleXTouch(_ event: XTouchMCU.Event) {
        switch event {
        case let .fader(ch, val):
            xtouch.handle(event)
            debugLog.append(String(format: "xtouch: fader ch=%d val=%.2f", ch + 1, val), collapseKey: "xtouch.fader.\(ch)", kind: .midi)
        case let .pan(ch, delta):
            debugLog.append("xtouch: pan ch=\(ch + 1) delta=\(delta)", collapseKey: "xtouch.pan.\(ch)", kind: .midi)
            xtouch.handle(event)
        case let .jog(delta):
            debugLog.append("xtouch: jog delta=\(delta)", collapseKey: "xtouch.jog", kind: .midi)
            let maxTimeline = max(30.0, rack.maxStemTimelineSeconds + 2.0)
            let next = min(maxTimeline, max(0.0, rack.stemTransport.currentPositionSeconds + Double(delta) * 0.25))
            rack.stemTransport.seek(to: next)
            objectWillChange.send()
            scheduleAutosave()
        case .toggleCycle:
            debugLog.append("xtouch: CYCLE toggle", kind: .midi)
            toggleProduceStemLoop()
        case let .transport(action):
            debugLog.append("xtouch: transport \(action)", kind: .midi)
            transport(action)
        default:
            debugLog.append("xtouch: \(event)", kind: .midi)
            xtouch.handle(event)
        }
    }

    /// 現在のラック上の `LadyTape` 席と `stemTransport` をアクティブ `ProduceSessionRecord` へ書き戻す
    func syncActiveProduceSessionFromLiveRack() {
        var record = produceSessions.activeSession
        let previousByTrack = record.takesByTrack
        var updatedTakes: [ProduceStemTake] = []
        var visited: Set<Int> = []

        for slot in rack.stemSlots {
            guard let tape = slot.audioUnit?.auAudioUnit as? LadyTape else { continue }
            let snap = tape.snapshot()
            visited.insert(slot.index)
            updatedTakes.append(
                ProduceStemTake(
                    trackIndex: slot.index,
                    filePath: snap.sourceURL?.path,
                    customName: slot.customName,
                    explicitPart: slot.explicitPart,
                    startOffsetSeconds: snap.startOffsetSeconds,
                    trimInSeconds: snap.trimInSeconds,
                    trimOutSeconds: snap.trimOutSeconds,
                    phaseInverted: snap.phaseInverted,
                    clipGainDB: snap.clipGainDB,
                    gain: slot.gain,
                    pan: slot.pan,
                    mute: slot.mute,
                    solo: slot.solo
                )
            )
        }

        // applyProduceSessionToLiveRack が現在非同期マウント中の席だけを温存する（× 削除や unload で空にした席を復活させない）
        for (trackIndex, oldTake) in previousByTrack where !visited.contains(trackIndex) {
            if pendingProduceMountTracks.contains(trackIndex), oldTake.filePath != nil {
                updatedTakes.append(oldTake)
            }
        }

        record.takes = updatedTakes.sorted { $0.trackIndex < $1.trackIndex }
        record.playheadSeconds = rack.stemTransport.currentPositionSeconds
        record.loopEnabled = rack.stemTransport.loopEnabled
        if let range = rack.stemTransport.loopRange {
            record.loopStartSeconds = range.start
            record.loopEndSeconds = range.end
        } else {
            record.loopStartSeconds = nil
            record.loopEndSeconds = nil
        }
        if produceSessions.activeSession != record {
            produceSessions.activeSession = record
        }
    }

    /// 指定した `ProduceSessionRecord` のリール・ミックス値・トランスポートを現在の卓へ即時適用する
    private func applyProduceSessionToLiveRack(_ record: ProduceSessionRecord, pausePlayback: Bool = true) {
        if pausePlayback {
            rack.stemTransport.pause()
        }
        let byTrack = record.takesByTrack
        for slot in rack.stemSlots {
            guard let tape = slot.audioUnit?.auAudioUnit as? LadyTape else { continue }
            if let take = byTrack[slot.index] {
                let fileURL = take.filePath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
                tape.applyTake(
                    url: fileURL,
                    startOffsetSeconds: take.startOffsetSeconds,
                    trimInSeconds: take.trimInSeconds,
                    trimOutSeconds: take.trimOutSeconds,
                    phaseInverted: take.phaseInverted,
                    clipGainDB: take.clipGainDB
                )
                slot.customName = fileURL == nil ? nil : take.customName
                if let part = take.explicitPart {
                    slot.explicitPart = part
                }
                slot.gain = min(1.0, max(0.0, take.gain))
                slot.pan = min(1.0, max(-1.0, take.pan))
                slot.mute = take.mute
                slot.solo = take.solo
            } else {
                tape.unloadFile()
                slot.customName = nil
                slot.mute = false
                slot.solo = false
            }
            slot.instrumentNode?.refreshStateCache()
        }

        // 未マウント空席にファイル付きテイクがある場合のみ非同期マウントで補完する
        let unmountedTakes = record.takes.filter { take in
            guard let path = take.filePath, !path.isEmpty, rack.slots.indices.contains(take.trackIndex) else {
                return false
            }
            let slot = rack.slots[take.trackIndex]
            return !(slot.audioUnit?.auAudioUnit is LadyTape) && !Self.isActiveTrack(slot)
        }
        if !unmountedTakes.isEmpty {
            let trackSet = Set(unmountedTakes.map(\.trackIndex))
            pendingProduceMountTracks.formUnion(trackSet)
            let wsGen = workspaceGeneration
            let rackGen = rack.contentGeneration
            let expectedSessionID = record.id
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.pendingProduceMountTracks.subtract(trackSet)
                }
                var mountedAny = false
                for take in unmountedTakes {
                    guard self.workspaceGeneration == wsGen,
                          self.rack.contentGeneration == rackGen,
                          self.produceSessions.activeSessionID == expectedSessionID,
                          self.pendingProduceMountTracks.contains(take.trackIndex),
                          let path = take.filePath
                    else { continue }
                    let slot = self.rack.slots[take.trackIndex]
                    guard await self.loadInstrument(LadyTape.catalogEntry, into: slot),
                          self.workspaceGeneration == wsGen,
                          self.rack.contentGeneration == rackGen,
                          self.produceSessions.activeSessionID == expectedSessionID,
                          let tape = slot.audioUnit?.auAudioUnit as? LadyTape
                    else { continue }
                    tape.applyTake(
                        url: URL(fileURLWithPath: path),
                        startOffsetSeconds: take.startOffsetSeconds,
                        trimInSeconds: take.trimInSeconds,
                        trimOutSeconds: take.trimOutSeconds,
                        phaseInverted: take.phaseInverted,
                        clipGainDB: take.clipGainDB
                    )
                    slot.customName = take.customName
                    slot.explicitPart = take.explicitPart
                    slot.gain = min(1.0, max(0.0, take.gain))
                    slot.pan = min(1.0, max(-1.0, take.pan))
                    slot.mute = take.mute
                    slot.solo = take.solo
                    slot.instrumentNode?.refreshStateCache()
                    mountedAny = true
                }
                guard self.workspaceGeneration == wsGen, self.rack.contentGeneration == rackGen else { return }
                self.pendingProduceMountTracks.subtract(trackSet)
                if mountedAny {
                    self.syncActiveProduceSessionFromLiveRack()
                    self.saveRack(refresh: .all)
                }
                self.refreshXTouchProduceFocus()
                self.xtouch.invalidateFaderCacheForHostSwitch()
                self.objectWillChange.send()
            }
        }

        if let start = record.loopStartSeconds, let end = record.loopEndSeconds, end > start {
            rack.stemTransport.setLoop(start: start, end: end, enabled: record.loopEnabled)
        } else {
            rack.stemTransport.clearLoop()
        }
        rack.stemTransport.seek(to: max(0, record.playheadSeconds))
        refreshXTouchProduceFocus()
        xtouch.invalidateFaderCacheForHostSwitch()
    }

    private func finalizeRestoredProduceSessions() {
        if pendingProduceSessionsBootstrap {
            pendingProduceSessionsBootstrap = false
            syncActiveProduceSessionFromLiveRack()
        } else {
            applyProduceSessionToLiveRack(produceSessions.activeSession, pausePlayback: true)
        }
        xtouch.invalidateFaderCacheForHostSwitch(includeMaster: true)
    }

    /// 現セッションの状態を保存し、卓（FX・Bus Send・基準 Gain/Pan）を共有した空リールの新規セッションを作って切り替える
    @discardableResult
    func createProduceSession(named name: String? = nil) -> ProduceSessionRecord {
        syncActiveProduceSessionFromLiveRack()
        let created = produceSessions.appendBlankSession(named: name)
        applyProduceSessionToLiveRack(created, pausePlayback: true)
        objectWillChange.send()
        saveRack(refresh: .all)
        return created
    }

    /// 指定したセッションへ即座に切り替える（Audio FX / Bus Send 等の卓設定はそのまま共有）
    func switchProduceSession(to id: UUID) {
        guard produceSessions.sessions.contains(where: { $0.id == id }) else { return }
        syncActiveProduceSessionFromLiveRack()
        guard produceSessions.activeSessionID != id else { return }
        produceSessions.activeSessionID = id
        applyProduceSessionToLiveRack(produceSessions.activeSession, pausePlayback: true)
        if let firstLoaded = rack.loadedStemSlots.first {
            select(firstLoaded.index)
        }
        objectWillChange.send()
        saveRack(refresh: .all)
    }

    /// 現セッションを複製して別ミックス案セッションを作り、そこへ切り替える
    @discardableResult
    func duplicateProduceSession(named name: String? = nil) -> ProduceSessionRecord {
        syncActiveProduceSessionFromLiveRack()
        let duplicated = produceSessions.duplicateActiveSession(named: name)
        objectWillChange.send()
        saveRack(refresh: .all)
        return duplicated
    }

    func renameProduceSession(_ id: UUID, to name: String) {
        produceSessions.renameSession(id, to: name)
        objectWillChange.send()
        scheduleAutosave()
    }

    /// 指定したセッションを削除する（2 件以上あるときのみ）
    @discardableResult
    func deleteProduceSession(_ id: UUID) -> Bool {
        syncActiveProduceSessionFromLiveRack()
        let previousActiveID = produceSessions.activeSessionID
        guard produceSessions.deleteSession(id) else { return false }
        if produceSessions.activeSessionID != previousActiveID {
            applyProduceSessionToLiveRack(produceSessions.activeSession, pausePlayback: true)
        }
        objectWillChange.send()
        saveRack(refresh: .all)
        return true
    }

    /// 装填済みの全 Produce ステムの非破壊 Clip Gain を一括 Normalize（既定 `-6.0 dBFS`、等倍スケーリングで音潰れなし）し、任意でフェーダーも `0.0 dB` 基準へ揃える
    func normalizeAllProduceStems(
        targetPeakDB: Float = LadyTape.defaultNormalizeTargetPeakDB,
        resetFadersToUnity: Bool = true
    ) {
        var didResetAnyFader = false
        for slot in rack.loadedStemSlots {
            guard let tape = slot.audioUnit?.auAudioUnit as? LadyTape else { continue }
            let outcome = tape.requestNormalizeClipGain(targetPeakDB: targetPeakDB)
            switch outcome {
            case .applied, .deferredUntilLoaded:
                if resetFadersToUnity {
                    slot.gain = AudioGainMath.unityFader
                    didResetAnyFader = true
                }
                slot.instrumentNode?.refreshStateCache()
            case .unavailable:
                break
            }
        }
        syncActiveProduceSessionFromLiveRack()
        if didResetAnyFader {
            xtouch.invalidateFaderCacheForHostSwitch()
        }
        objectWillChange.send()
        saveRack(refresh: .all)
    }

    func resetAllProduceClipGains() {
        for slot in rack.loadedStemSlots {
            if let tape = slot.audioUnit?.auAudioUnit as? LadyTape {
                tape.clipGainDB = 0
            }
            slot.instrumentNode?.refreshStateCache()
        }
        syncActiveProduceSessionFromLiveRack()
        objectWillChange.send()
        saveRack(refresh: .all)
    }

    func removeProduceStem(on slot: InstrumentSlot) {
        if produceSessions.otherSessionsReferenceFile(on: slot.index),
           let tape = slot.audioUnit?.auAudioUnit as? LadyTape
        {
            tape.unloadFile()
            slot.customName = nil
            slot.mute = false
            slot.solo = false
            slot.instrumentNode?.refreshStateCache()
            syncActiveProduceSessionFromLiveRack()
            refreshXTouchProduceFocus()
            objectWillChange.send()
            saveRack(refresh: .all)
        } else {
            clearTrack(slot)
        }
    }

    /// INST 出口の Trim（dB）を設定する（Compose カード / チェーンバー / Track 面）
    func setTrim(_ slot: InstrumentSlot, to db: Float) {
        let next = AudioGainMath.clampedTrimDB(db)
        guard next != slot.trimDB else { return }
        slot.trimDB = next
        scheduleAutosave()  // [常時保存] INST Trim（ドラッグはデバウンスが畳む）
    }

    /// 顔つまみ割当の変更を反映する（割当 UI から呼ぶ）
    func knobMappingsChanged() {
        updateRouting()
        scheduleAutosave()  // [常時保存 7] 顔つまみ割当の編集
    }

    // MARK: - プラグインの Page 既定（mako 要望 2026-08-14「Track の Page の
    // set / load default。プラグイン自体の default として保存」）

    /// プラグイン名 → Page 既定（起動時に読み、保存のたび書き戻す）。
    /// @Published なのはロードボタンの活性が保存直後に追従するため
    @Published private var pluginPageDefaults = PluginPageDefaults.load()

    /// 選択ストリップのプラグインに default があるか（Track / Bus 面のロードの活性）
    var selectedPluginHasPageDefault: Bool {
        guard let plugin = activePageDefaultKey else { return false }
        return pluginPageDefaults.entry(for: plugin) != nil
    }

    private var activePageDefaultKey: String? {
        switch rack.activeStrip {
        case .track(let index):
            guard rack.slots.indices.contains(index) else { return nil }
            let slot = rack.slots[index]
            return slot.displayName ?? slot.allNodes.first?.name
        case .bus(let busIndex):
            guard rack.buses.indices.contains(busIndex) else { return nil }
            return rack.buses[busIndex].audioFXNodes.first?.name
        }
    }

    private func normalizeKnobsForPageDefault(
        _ knobs: [FaceKnobMapping],
        on strip: any KnobControllableStrip
    ) -> [FaceKnobMapping] {
        let headID = strip.defaultMacroNodeID
        return knobs.map { mapping in
            var copy = mapping
            let effectiveID = copy.nodeID ?? headID
            if effectiveID == headID {
                copy.nodeID = nil
                copy.pluginName = nil
            } else {
                copy.pluginName = copy.pluginName
                    ?? strip.stackPluginNodes.first(where: { $0.id == effectiveID })?.name
                copy.nodeID = nil
            }
            return copy
        }
    }

    private func resolvePageDefaultKnobs(
        _ knobs: [FaceKnobMapping],
        on strip: any KnobControllableStrip
    ) -> [FaceKnobMapping] {
        knobs.compactMap { mapping in
            var copy = mapping
            if let pName = copy.pluginName, !pName.isEmpty {
                guard let matchedID = strip.stackPluginNodes.first(where: { $0.name == pName })?.id else {
                    return nil
                }
                copy.nodeID = matchedID
            } else {
                copy.nodeID = nil
            }
            return copy
        }
    }

    /// いまの Page 設計（割当 + 席色）を選択ストリップのプラグイン既定として保存
    func savePluginPageDefault() {
        let strip = rack.activeKnobStrip
        guard let plugin = activePageDefaultKey else { return }
        pluginPageDefaults.set(
            .init(
                knobs: normalizeKnobsForPageDefault(strip.knobMappings, on: strip),
                cellColors: rotoColors.trackCells[strip.rotoTrackKey] ?? [:]),
            for: plugin)
        pluginPageDefaults.save()
    }

    /// プラグイン既定を選択ストリップへロード（**上書き**）
    func loadPluginPageDefault() {
        let strip = rack.activeKnobStrip
        guard let plugin = activePageDefaultKey,
            let entry = pluginPageDefaults.entry(for: plugin) else { return }
        strip.knobMappings = resolvePageDefaultKnobs(entry.knobs, on: strip)
        rotoColors.trackCells[strip.rotoTrackKey] = entry.cellColors.isEmpty ? nil : entry.cellColors
        knobMappingsChanged()  // ルーティング + 常時保存
    }

    /// default 一式（page-defaults.kdl）を書き出す（mako 要望 2026-08-14
    /// 「default の load/set が出来れば、環境をコピーできる」— 別マシンへ
    /// このファイルを持っていけば同じ Paging 環境で始められる）
    func exportPluginPageDefaults() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "page-defaults.kdl"
        panel.prompt = windowPlacement.language.text("Export", "書き出す", "Exportieren")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pluginPageDefaults.save(to: url)
    }

    /// default 一式を読み込む — **丸ごと置き換え**（環境のコピーが目的なので
    /// マージはしない。取り込んだ内容は正規の場所へ写す = 次回起動もこの環境）。
    /// 旧 JSON（2026-08-14 初版）も受ける — 拡張子で読み分ける
    func importPluginPageDefaults() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType(filenameExtension: "kdl") ?? .data, .json]
        panel.prompt = windowPlacement.language.text("Import", "読み込む", "Importieren")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        pluginPageDefaults = PluginPageDefaults.load(from: url)
        pluginPageDefaults.save()
    }

    /// **全スロットの未割当パラメータを空きセルへ敷き詰める**
    /// （mako 要望 2026-08-04「全部埋めよう」）。
    ///
    /// 既存の割当は動かさない — 位置を覚えている演奏を壊さないため。
    /// 差し替え時の自動割当（`fillingDefaults`）と同じ規則で、後から
    /// 増えたぶんだけを空きへ足す。
    ///
    /// ⚠️ 実測 2026-08-04 で **8 スロットに漏れ**があった（Lisbon は 3/65 しか
    /// 載っていなかった）。プラグイン差し替え時の自動割当より前に組んだ席や、
    /// 途中で外した割当が残っていたのが原因。
    /// - Returns: (埋めた席数, 足した割当の総数)
    /// - SeeAlso: `applySpecLayout()` — 位置ごと組み直す方
    @discardableResult
    func fillMissingAssignments() -> (slots: Int, added: Int) {
        var filledSlots = 0
        var added = 0
        for slot in rack.slots + [rack.drumSlot] {
            let parameters = slot.parameterList.map { ($0.address, $0.displayName) }
            guard !parameters.isEmpty else { continue }
            let before = slot.knobMappings.count
            // ⚠️ **既存の割当は動かさない**（位置を覚えている演奏を壊さない）。
            // spec の配置を適用し直したいときは `applySpecLayout` を使う —
            // ここは「足りないものを足す」だけに徹する
            let filled = FaceKnobAssignment.fillingDefaults(
                slot.knobMappings,
                parameters: parameters,
                defaultNodeID: slot.defaultMacroNodeID
            )
            guard filled.count > before else { continue }
            slot.knobMappings = filled
            filledSlots += 1
            added += filled.count - before
            NSLog(
                "assign: %@ に %d 個追加（%d → %d）",
                slot.displayName ?? "slot \(slot.index)", filled.count - before,
                before, filled.count)
        }
        if added > 0 {
            updateRouting()
            scheduleAutosave()  // [常時保存 23] 未割当パラメータの一括補完
        }
        return (filledSlots, added)
    }

    /// **spec/06 の配置を適用し直す**（mako 要望 2026-08-04 の KDL spec）。
    ///
    /// `fillMissingAssignments()` が「足りないものを足す」だけなのに対し、
    /// こちらは **位置ごと組み直す**。spec に載っている機種だけが対象で、
    /// 手で付けた**別名は引き継ぐ**（付け直しはライブ前の時間を溶かす）。
    /// - Returns: (組み直した席数, 配置した割当の総数)
    @discardableResult
    func applySpecLayout() -> (slots: Int, placed: Int) {
        var slots = 0
        var placed = 0
        for slot in rack.slots {
            guard let name = slot.displayName, let map = gadgetKnobMaps[name] else { continue }
            let parameters = slot.parameterList.map { ($0.address, $0.displayName) }
            guard !parameters.isEmpty else { continue }
            slot.knobMappings = FaceKnobAssignment.applying(
                map, to: parameters, keeping: slot.knobMappings)
            slots += 1
            placed += slot.knobMappings.count
            NSLog("assign: %@ に spec/06 の配置を適用（%d 個）", name, slot.knobMappings.count)
        }
        if slots > 0 {
            updateRouting()
            scheduleAutosave()  // [常時保存 24] spec 配置の適用
        }
        return (slots, placed)
    }

    /// スロットのプラグイン画面を開く（音色を作る場所。design/06 §2）。
    /// focus pane が同じスロットの view を借りていたら先に手放す
    /// （editors.open 内の reclaim がウィンドウへ戻す）
    func openEditor(for slot: InstrumentSlot) {
        guard let node = slot.focusedNode else { return }
        openEditor(for: node, slotIndex: slot.index)
    }

    func openEditor(for node: PluginNode, slotIndex: Int? = nil) {
        if focusPaneNodeID == node.id {
            focusPaneView = nil
            focusPaneNodeID = nil
        }
        editors.open(for: node, slotIndex: slotIndex)
        objectWillChange.send()
    }

    // MARK: - 直列プラグインスタック & Bus / Send 操作（design/17）

    func selectFocusedPlugin(_ nodeID: UUID, on slot: InstrumentSlot) {
        isMasterStripFocused = false
        slot.focusedNodeID = nodeID
        objectWillChange.send()
        if slot.index == rack.selected && rack.activeStrip == .track(slot.index) {
            refreshFocusPane(afterDebounce: false)
        } else if slot.index == rack.selected {
            rack.select(slot.index)
            updateRouting()
        }
    }

    func insertMIDIFX(_ component: InstrumentComponent, into slot: InstrumentSlot, at index: Int? = nil) {
        let generation = workspaceGeneration
        let rackGeneration = rack.contentGeneration
        Task {
            do {
                let node = try await rack.insertMIDIFX(component, into: slot, at: index, expectingGeneration: rackGeneration)
                guard workspaceGeneration == generation else { return }
                updateRouting()
                editors.refreshThumbnail(for: node, slotIndex: slot.index)
                if slot.index == rack.selected {
                    refreshFocusPane(afterDebounce: false)
                }
                objectWillChange.send()
                scheduleAutosave()
            } catch is CancellationError {
                return  // Workspace 切替をまたいだ（装着していない）
            } catch {
                let detail = "\(component.name) — \(error.localizedDescription)"
                startupError = AppCopy("Could not load: \(detail)", "ロード失敗: \(detail)", "Laden fehlgeschlagen: \(detail)")
            }
        }
    }

    func moveMIDIFX(in slot: InstrumentSlot, from source: Int, to destination: Int) {
        rack.moveMIDIFX(in: slot, from: source, to: destination)
        updateRouting()
        objectWillChange.send()
        scheduleAutosave()
    }

    func insertAudioFX(_ component: InstrumentComponent, into slot: InstrumentSlot, at index: Int? = nil) {
        let generation = workspaceGeneration
        let rackGeneration = rack.contentGeneration
        Task {
            do {
                let node = try await rack.insertAudioFX(component, into: slot, at: index, expectingGeneration: rackGeneration)
                guard workspaceGeneration == generation else { return }
                updateRouting()
                editors.refreshThumbnail(for: node, slotIndex: slot.index)
                if slot.index == rack.selected {
                    refreshFocusPane(afterDebounce: false)
                }
                objectWillChange.send()
                scheduleAutosave()
            } catch is CancellationError {
                return  // Workspace 切替をまたいだ（装着していない）
            } catch {
                let detail = "\(component.name) — \(error.localizedDescription)"
                startupError = AppCopy("Could not load: \(detail)", "ロード失敗: \(detail)", "Laden fehlgeschlagen: \(detail)")
            }
        }
    }

    func moveAudioFX(in slot: InstrumentSlot, from source: Int, to destination: Int) {
        rack.moveAudioFX(in: slot, from: source, to: destination)
        updateRouting()
        objectWillChange.send()
        scheduleAutosave()
    }

    func insertBusAudioFX(_ component: InstrumentComponent, into bus: BusStrip, at index: Int? = nil) {
        let generation = workspaceGeneration
        let rackGeneration = rack.contentGeneration
        Task {
            do {
                let node = try await rack.insertAudioFX(component, into: bus, at: index, expectingGeneration: rackGeneration)
                guard workspaceGeneration == generation else { return }
                updateRouting()
                editors.refreshThumbnail(for: node)
                if rack.activeStrip == .bus(bus.index) {
                    refreshFocusPane(afterDebounce: false)
                }
                objectWillChange.send()
                scheduleAutosave()
            } catch is CancellationError {
                return  // Workspace 切替をまたいだ（装着していない）
            } catch {
                let detail = "\(component.name) — \(error.localizedDescription)"
                startupError = AppCopy("Could not load: \(detail)", "ロード失敗: \(detail)", "Laden fehlgeschlagen: \(detail)")
            }
        }
    }

    func moveBusAudioFX(in bus: BusStrip, from source: Int, to destination: Int) {
        rack.moveAudioFX(in: bus, from: source, to: destination)
        updateRouting()
        objectWillChange.send()
        scheduleAutosave()
    }

    func insertMasterAudioFX(_ component: InstrumentComponent, at index: Int? = nil) {
        let generation = workspaceGeneration
        let rackGeneration = rack.contentGeneration
        Task {
            do {
                let node = try await rack.insertMasterAudioFX(component, at: index, expectingGeneration: rackGeneration)
                guard workspaceGeneration == generation else { return }
                editors.refreshThumbnail(for: node)
                if isMasterStripFocused {
                    rack.masterStrip.focusedNodeID = node.id
                    refreshFocusPane(afterDebounce: false)
                }
                objectWillChange.send()
                scheduleAutosave()
            } catch is CancellationError {
                return  // Workspace 切替をまたいだ（装着していない）
            } catch {
                let detail = "\(component.name) — \(error.localizedDescription)"
                startupError = AppCopy("Could not load: \(detail)", "ロード失敗: \(detail)", "Laden fehlgeschlagen: \(detail)")
            }
        }
    }

    func moveMasterAudioFX(from source: Int, to destination: Int) {
        rack.moveMasterAudioFX(from: source, to: destination)
        objectWillChange.send()
        scheduleAutosave()
    }

    // MARK: - Produce: Master WAV Bounce & Peak Hold Reset

    var masterRecorder: MasterAudioRecorder { rack.masterRecorder }

    func resetAllPeakHolds() {
        rack.resetAllPeakHolds()
        objectWillChange.send()
    }

    @discardableResult
    func startMasterBounce(
        to url: URL? = nil,
        bitDepth: MasterBounceBitDepth = .pcm24Bit
    ) -> URL? {
        do {
            let destination = try rack.startMasterBounce(to: url, bitDepth: bitDepth)
            objectWillChange.send()
            return destination
        } catch {
            let detail = error.localizedDescription
            startupError = AppCopy(
                "Could not start WAV bounce: \(detail)",
                "WAV バウンスを開始できません: \(detail)",
                "WAV-Bounce konnte nicht gestartet werden: \(detail)"
            )
            return nil
        }
    }

    func stopMasterBounce(revealInFinder: Bool = false) {
        Task {
            let saved = await rack.stopMasterBounce()
            objectWillChange.send()
            if revealInFinder, let saved {
                NSWorkspace.shared.activateFileViewerSelecting([saved])
            }
        }
    }

    func togglePluginBypass(_ node: PluginNode, in slot: InstrumentSlot) {
        rack.setPluginBypassed(node.id, !node.bypassed, in: slot)
        updateRouting()
        objectWillChange.send()
        scheduleAutosave()
    }

    func togglePluginBypass(_ node: PluginNode, in bus: BusStrip) {
        rack.setPluginBypassed(node.id, !node.bypassed, in: bus)
        objectWillChange.send()
        scheduleAutosave()
    }

    func toggleMasterPluginBypass(_ node: PluginNode) {
        rack.setMasterPluginBypassed(node.id, !node.bypassed)
        objectWillChange.send()
        scheduleAutosave()
    }

    func removePlugin(_ node: PluginNode, from slot: InstrumentSlot) {
        if focusPaneNodeID == node.id {
            focusPaneView = nil
            focusPaneNodeID = nil
        }
        editors.close(for: node.id)
        rack.removePluginNode(node.id, from: slot)
        updateRouting()
        if slot.index == rack.selected {
            refreshFocusPane(afterDebounce: false)
        }
        objectWillChange.send()
        pruneComposeFocusTabs()
        scheduleAutosave()
    }

    func removePlugin(_ node: PluginNode, from bus: BusStrip) {
        if focusPaneNodeID == node.id {
            focusPaneView = nil
            focusPaneNodeID = nil
        }
        editors.close(for: node.id)
        rack.removePluginNode(node.id, from: bus)
        updateRouting()
        if rack.activeStrip == .bus(bus.index) {
            refreshFocusPane(afterDebounce: false)
        }
        objectWillChange.send()
        pruneComposeFocusTabs()
        scheduleAutosave()
    }

    func removeMasterPlugin(_ node: PluginNode) {
        if focusPaneNodeID == node.id {
            focusPaneView = nil
            focusPaneNodeID = nil
        }
        editors.close(for: node.id)
        rack.removeMasterPluginNode(node.id)
        if isMasterStripFocused {
            refreshFocusPane(afterDebounce: false)
        }
        objectWillChange.send()
        pruneComposeFocusTabs()
        scheduleAutosave()
    }

    func setTrackOutput(_ slot: InstrumentSlot, to target: AudioOutputTarget) {
        rack.setTrackOutput(slot, to: target)
        objectWillChange.send()
        scheduleAutosave()
    }

    @discardableResult
    func setBusOutput(_ busIndex: Int, to target: AudioOutputTarget) -> Bool {
        let ok = rack.setBusOutput(busIndex, to: target)
        if ok {
            objectWillChange.send()
            scheduleAutosave()
        }
        return ok
    }

    func setTrackSend(_ slot: InstrumentSlot, busIndex: Int, level: Float) {
        rack.setTrackSend(slot, busIndex: busIndex, level: level)
        objectWillChange.send()
        scheduleAutosave()
    }

    @discardableResult
    func setBusSend(_ sourceBusIndex: Int, toBus targetBusIndex: Int, level: Float) -> Bool {
        let ok = rack.setBusSend(sourceBusIndex, toBus: targetBusIndex, level: level)
        if ok {
            objectWillChange.send()
            scheduleAutosave()
        }
        return ok
    }

    // MARK: - focus pane（画面中央の常設プラグイン view）

    /// 選択が落ち着いてから借りる。スクラブ中（VALUE エンコーダー連打）に
    /// 未取得スロットの VC 要求を連発しないためのデバウンス
    func refreshFocusPane(afterDebounce: Bool = true) {
        focusPaneTask?.cancel()
        guard afterDebounce else {
            applyFocusPane()
            return
        }
        focusPaneTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.applyFocusPane()
        }
    }

    func selectFocusedPlugin(_ nodeID: UUID, on bus: BusStrip) {
        isMasterStripFocused = false
        bus.focusedNodeID = nodeID
        if rack.activeStrip != .bus(bus.index) {
            rack.selectBus(bus.index)
            updateRouting()
        }
        refreshFocusPane(afterDebounce: false)
        objectWillChange.send()
    }

    private func activeFocusedPluginNode() -> PluginNode? {
        if let resolved = composeCustodyNode() { return resolved }
        if isMasterStripFocused {
            return rack.masterStrip.focusedNode
        }
        switch rack.activeStrip {
        case .track(let index):
            return rack.slots.indices.contains(index) ? rack.slots[index].focusedNode : rack.selectedSlot.focusedNode
        case .bus(let busIndex):
            return rack.buses.indices.contains(busIndex) ? rack.buses[busIndex].focusedNode : nil
        }
    }

    private func applyFocusPane() {
        let targetNode = activeFocusedPluginNode()
        let slotIndex: Int? = {
            if case .composeTab(let id) = composeFocusCustody {
                return rack.slots.first { slot in slot.allNodes.contains { $0.id == id } }?.index
            }
            if !isMasterStripFocused, case .track(let index) = rack.activeStrip { return index }
            return nil
        }()
        if let oldID = focusPaneNodeID, oldID != targetNode?.id {
            focusPaneView = nil
            editors.reclaimFocusPaneView(oldID)
        }
        focusPaneNodeID = targetNode?.id
        guard let targetNode else {
            focusPaneView = nil
            return
        }
        let view = editors.borrowFocusPaneView(for: targetNode, slotIndex: slotIndex)
        if view !== focusPaneView {
            focusPaneView = view
        }
    }

    // MARK: - Compose 下段 FocusGroup（design/20 §6）

    /// いま AU GUI を貸すノードの決定（Compose 下段は `rack.selected` を奪わない）
    var composeFocusCustody: ComposeFocusCustody.Target {
        let tabs = windowPlacement.composeFocusTabs
        return ComposeFocusCustody.resolve(
            workspaceTab: incomingWorkspaceTab ?? windowPlacement.workspaceTab,
            focusGroupCollapsed: windowPlacement.composeFocusCollapsed,
            activeID: tabs.activeID,
            isLive: { [weak self] in self?.pluginNode(withID: $0) != nil })
    }

    var composeFocusTabState: CUPinnableTabState<ComposeFocusTabID> { windowPlacement.composeFocusTabs }

    /// ステージ切替の通知中だけ立つ「切替先」— `$stageShell` は値の格納前に流れるため、
    /// 切替先で custody を解決して同期的に付け替える（1 フレームでも旧ノードの view を別ステージに映さない）
    private var incomingWorkspaceTab: WorkspaceTab?

    /// Compose の custody を通した上での「いま AU GUI を貸すノード」。nil = Compose 以外（従来の解決へ）
    private func composeCustodyNode() -> PluginNode?? {
        switch composeFocusCustody {
        case .composeTab(let id): return .some(pluginNode(withID: id))
        case .composeEmpty: return .some(nil)
        case .legacy: return nil
        }
    }

    /// ラック全体（Track 0..<64 / Drum / Bus 1–8 / Master）から個体を引く
    func pluginNode(withID id: UUID) -> PluginNode? {
        for slot in rack.slots + [rack.drumSlot] {
            if let node = slot.allNodes.first(where: { $0.id == id }) { return node }
        }
        for bus in rack.buses {
            if let node = bus.audioFXNodes.first(where: { $0.id == id }) { return node }
        }
        return rack.masterStrip.audioFXNodes.first { $0.id == id }
    }

    /// ノードの所属（タブの subtitle 用: パート名 / Bus 名 / Master）
    func composeOwnerTitle(of id: UUID) -> String? {
        for slot in rack.slots where slot.allNodes.contains(where: { $0.id == id }) {
            return slot.customName ?? "T\(slot.index + 1)"
        }
        if rack.drumSlot.allNodes.contains(where: { $0.id == id }) {
            return rack.drumSlot.customName ?? "Drum"
        }
        if let bus = rack.buses.first(where: { $0.audioFXNodes.contains { $0.id == id } }) {
            return bus.busName
        }
        if rack.masterStrip.audioFXNodes.contains(where: { $0.id == id }) { return "Master" }
        return nil
    }

    var liveComposeNodeIDs: Set<UUID> {
        var ids = Set<UUID>()
        for slot in rack.slots + [rack.drumSlot] { ids.formUnion(slot.allNodes.map(\.id)) }
        for bus in rack.buses { ids.formUnion(bus.audioFXNodes.map(\.id)) }
        ids.formUnion(rack.masterStrip.audioFXNodes.map(\.id))
        return ids
    }

    private func updateComposeFocusTabs(_ change: (inout CUPinnableTabState<ComposeFocusTabID>) -> Void) {
        var tabs = windowPlacement.composeFocusTabs
        change(&tabs)
        guard tabs != windowPlacement.composeFocusTabs else { return }
        windowPlacement.composeFocusTabs = tabs
        refreshFocusPane(afterDebounce: false)
    }

    /// シングルクリック: 下段のプレビュー枠へ追従（ピン留め済みならそのタブを表示）
    func composeFocus(_ id: UUID) { composeFocus(tab: .plugin(id)) }

    /// ダブルクリック / ピンアイコン: 下段にピン留め
    func composePin(_ id: UUID) { composePin(tab: .plugin(id)) }

    func composeTogglePin(_ id: UUID) { composeTogglePin(tab: .plugin(id)) }

    func composeCloseTab(_ id: UUID) { composeCloseTab(tab: .plugin(id)) }

    func composeFocus(tab: ComposeFocusTabID) {
        updateComposeFocusTabs { $0.focus(tab) }
    }

    /// Compose の L-Peek / トラックピル / 折りたたみパートから席をクリックしたとき:
    /// 演奏対象を切り替えた上で、ピン留めタブを保ったままその席のプラグインを下段 Focus に映す
    func selectTrackInCompose(_ slot: InstrumentSlot) {
        if slot === rack.drumSlot || slot.index == InstrumentRack.trackCount {
            focusDrumSlot()
        } else {
            select(slot.index)
        }
        previewStripNodeInCompose(slot.focusedNode)
    }

    /// Compose の Bus カードをクリックしたとき:
    /// アクティブストリップを Bus に切り替え、ピン留めタブを保ったままその Bus の FX を下段 Focus に映す
    func selectBusInCompose(_ busIndex: Int) {
        selectBus(busIndex)
        let node = rack.buses.indices.contains(busIndex) ? rack.buses[busIndex].focusedNode : nil
        previewStripNodeInCompose(node)
    }

    private func previewStripNodeInCompose(_ node: PluginNode?) {
        if let node {
            if windowPlacement.composeFocusCollapsed { setComposeFocusCollapsed(false) }
            composeFocus(node.id)
        } else if let preview = composeFocusTabState.previewID,
                  composeFocusTabState.activeID == preview
        {
            composeCloseTab(tab: preview)
        }
    }

    /// 上段 `Drums` のパターンピルから: Compose に留まったまま下段に `◎ Drum Pad Orbits` を出す。
    /// 畳んでいたら開く（呼び出した面が見えないままにしない）
    func openDrumPadOrbits(track: Int, pin: Bool = false) {
        guard StoryDocument.trackIndices.contains(track) else { return }
        if windowPlacement.composeFocusCollapsed { setComposeFocusCollapsed(false) }
        let tab = ComposeFocusTabID.drumOrbits(trackIndex: track)
        if pin { composePin(tab: tab) } else { composeFocus(tab: tab) }
    }

    /// Drum Pad Orbits から隣に `🎛 Finger Sampler 50`（席の音源ノード）を開いてピン留めする
    func openSamplerTab(forDrumTrack track: Int) {
        guard let node = storySlot(track)?.instrumentNode else { return }
        composePin(tab: .plugin(node.id))
    }

    func composePin(tab: ComposeFocusTabID) {
        updateComposeFocusTabs { $0.pin(tab) }
    }

    func composeTogglePin(tab: ComposeFocusTabID) {
        updateComposeFocusTabs { $0.togglePin(tab) }
    }

    func composeCloseTab(tab: ComposeFocusTabID) {
        updateComposeFocusTabs { $0.close(tab) }
    }

    func setComposeFocusCollapsed(_ collapsed: Bool) {
        guard windowPlacement.composeFocusCollapsed != collapsed else { return }
        windowPlacement.composeFocusCollapsed = collapsed
        refreshFocusPane(afterDebounce: false)
    }

    func setComposeMapCollapsed(_ collapsed: Bool) {
        guard windowPlacement.composeMapCollapsed != collapsed else { return }
        let wasFocusCollapsed = windowPlacement.composeFocusCollapsed
        windowPlacement.composeMapCollapsed = collapsed
        if wasFocusCollapsed != windowPlacement.composeFocusCollapsed {
            refreshFocusPane(afterDebounce: false)
        }
    }

    /// 削除・アンロード・復元で消えたノードのタブを掃除する。
    /// ⚠️ 復元が終わるまでは呼ばない（途中のラックで全部消してしまう）
    func pruneComposeFocusTabs() {
        guard autosaveReady else { return }
        let next = ComposeFocusCustody.pruned(windowPlacement.composeFocusTabs, liveIDs: liveComposeNodeIDs)
        guard next != windowPlacement.composeFocusTabs else { return }
        windowPlacement.composeFocusTabs = next
        // 表示中のタブが消えて隣へ寄った — 新しい activeID のノードを借り直す
        refreshFocusPane(afterDebounce: false)
    }

    /// 現在の物理操作面（ROTO / Keystage の現ページ）に割り当てのあるノード → その席。
    /// Compose のモジュールカードはこれで常時 `+Z` に浮上する（寸法は不変）
    func composeKnobBindings() -> [UUID: [ComposeKnobBinding]] {
        let page = activeKnobPage ?? rotoPage
        let seats = KnobPages.page(page)
        let strip = rack.activeKnobStrip
        var result: [UUID: [ComposeKnobBinding]] = [:]
        for mapping in strip.knobMappings where seats.contains(mapping.knob) {
            guard let nodeID = mapping.nodeID ?? strip.defaultMacroNodeID else { continue }
            let parameter = strip.parameter(for: mapping)
            let label = KnobLabel.resolve(
                alias: mapping.alias, live: parameter?.displayName, remembered: mapping.name)
                ?? FaceKnobAssignment.ctrlLabel(mapping.knob)
            result[nodeID, default: []].append(ComposeKnobBinding(
                position: KnobPages.index(forCC: mapping.knob) ?? 0, address: mapping.address,
                label: label, parameter: parameter))
        }
        return result.mapValues { $0.sorted { $0.position < $1.position } }
    }

    // MARK: - lldata スナップショット（持ち出す姿。mako 要望 2026-08-02）

    /// いまの状態を KDL で書き出す。**AU から fullState を取り直してから**
    /// 書く（重い保存と同じ節目 — 書き出したのに音色が古い、を作らない）
    func exportSnapshot(to url: URL, includeBlobs: Bool = true) throws {
        syncActiveProduceSessionFromLiveRack()
        rack.refreshAllStateCaches()
        var snapshot = rack.snapshot()
        snapshot.ledFeedback = ledBus.enabled
        snapshot.keyRoot = keyScale.root
        snapshot.keyScale = keyScale.scale.rawValue
        snapshot.pedalMode = pedalMode.rawValue
        snapshot.pedalInverted = pedalInverted
        snapshot.synthInput1Slot = synthInput1Slot
        snapshot.secondKeyboardSlot = secondKeyboardSlot
        snapshot.miniLabSlot = miniLabSlot
        snapshot.lpd8KnobJack = lpd8KnobJack.rawValue
        snapshot.theme = ThemeStore.shared.persistedValue
        snapshot.keystage = encodedKeystageSettings
        snapshot.rotoColors = (try? JSONEncoder().encode(rotoColors))
            .map { String(decoding: $0, as: UTF8.self) }
        snapshot.tempoSync = tempoSyncEnabled
        snapshot.drumOrbits = drumOrbits.bank.persistedJSON
        snapshot.internalBPM = internalBPM
        snapshot.produceSessions = produceSessions.persistedJSON
        let text = LlDataSnapshot.export(snapshot, at: Date(), includeBlobs: includeBlobs)
        try text.write(to: url, atomically: true, encoding: .utf8)
        NSLog("lldata exported: %@ (%dKB)", url.lastPathComponent, text.utf8.count / 1024)
    }

    /// スナップショットを読む（適用はまだしない — 何を入れるか選ばせる）
    func readSnapshot(at url: URL) throws -> LlDataSnapshot {
        try LlDataSnapshot.import(String(contentsOf: url, encoding: .utf8))
    }

    /// 選んだ席だけを現在のラックへ流し込む（部分ロード）。
    /// 既存の復元経路をそのまま使うので、AU が消えていても fail-open で続く
    func applySnapshot(
        _ snapshot: LlDataSnapshot, slotIndices: Set<Int>, includeGlobals: Bool
    ) {
        let partial = snapshot.partial(slotIndices: slotIndices, includeGlobals: includeGlobals)
        isApplyingSnapshot = true
        let generation = workspaceGeneration
        let rackGeneration = rack.contentGeneration
        Task {
            defer { isApplyingSnapshot = false }
            // 差し替える席のプラグイン画面は先に閉じる（死んだ view を残さない）
            let savedCount = partial.trackCount ?? 8
            for slot in partial.slots {
                focusPaneView = nil
                focusPaneNodeID = nil
                switch InstrumentRack.restoreTarget(snapIndex: slot.index, savedTrackCount: savedCount) {
                case .track(let idx):
                    editors.closeAll(for: rack.slots[idx])
                case .drum:
                    editors.closeAll(for: rack.drumSlot)
                case .invalid:
                    break
                }
            }
            if includeGlobals {
                focusPaneView = nil
                focusPaneNodeID = nil
                for bus in rack.buses {
                    for node in bus.audioFXNodes { editors.close(for: node.id) }
                }
                for node in rack.masterStrip.audioFXNodes { editors.close(for: node.id) }
            }
            await rack.restore(from: partial, resetGlobals: includeGlobals, expectingGeneration: rackGeneration)
            // 二重防護: 適用中に Workspace が替わっていたら、グローバル反映も保存もしない（Santa R2-3）
            guard workspaceGeneration == generation, rack.contentGeneration == rackGeneration else { return }
            var restoredOrbitsFromSnapshot = false
            if includeGlobals {
                ledBus.enabled = partial.ledFeedback ?? ledBus.enabled
                ThemeStore.shared.restore(from: partial.theme)
                if let root = partial.keyRoot,
                   let scale = partial.keyScale.flatMap(ScaleKind.init(rawValue:))
                {
                    keyScale = KeyScale(root: root, scale: scale)
                }
                if let mode = partial.pedalMode.flatMap(PedalMode.init(rawValue:)) {
                    pedalMode = mode
                }
                if let inverted = partial.pedalInverted {
                    pedalInverted = inverted
                }
                if let synth = partial.synthInput1Slot { synthInput1Slot = synth }
                if let second = partial.secondKeyboardSlot { secondKeyboardSlot = second }
                if let mini = partial.miniLabSlot { miniLabSlot = mini }
                if let jack = partial.lpd8KnobJack.flatMap(Lpd8KnobJack.init(rawValue:)) {
                    lpd8KnobJack = jack
                }
                if let keystage = partial.keystage,
                   let decoded = try? JSONDecoder().decode(
                       KeystageSettings.self, from: Data(keystage.utf8)) {
                    self.keystageSettings = decoded
                }
                if let colors = partial.rotoColors,
                   let decoded = try? JSONDecoder().decode(
                       Roto.Colors.self, from: Data(colors.utf8)) {
                    rotoColors = decoded
                }
                if let tempo = partial.tempoSync { tempoSyncEnabled = tempo }
                if let bank = DrumOrbitBank.decode(json: partial.drumOrbits) {
                    drumOrbits.restore(bank)
                    restoredOrbitsFromSnapshot = true
                }
                if let restoredSessions = ProduceSessionBook.decode(json: partial.produceSessions) {
                    produceSessions = restoredSessions
                    applyProduceSessionToLiveRack(restoredSessions.activeSession, pausePlayback: true)
                } else {
                    syncActiveProduceSessionFromLiveRack()
                }
            } else {
                syncActiveProduceSessionFromLiveRack()
            }
            refreshXTouchProduceFocus()
            updateRouting()
            // `.lldata` に Story は含まれないため Story は触らず、Orbits も `.lldata` から実際に復元したときだけ変換する
            let migratedLegacy = migrateLegacyPre113SamplerTracksIfNeeded(
                remapOrbits: restoredOrbitsFromSnapshot, remapStory: false, saveSynchronously: false)
            pushBaseColors()
            saveRack(refresh: .all, synchronous: migratedLegacy)  // 入れた音色を SSOT にも書く
            pruneComposeFocusTabs()
            NSLog("lldata applied: %d slots", partial.slots.count)
        }
    }

    /// パニック（Esc）— 全スロットへ All Notes Off + キープの解除。
    /// **ライブの最後の砦**。原因が何であれ、音が残ったらこれで止められる
    /// エディタモード中の Esc = エディタモードを閉じる（閉じたら true）。
    /// Meta Focus と同じ作法 — 手前に出ている層を先に畳み、パニックは次の Esc で届く
    func closeEditorModeOnEscape() -> Bool {
        guard editorModeOn else { return false }
        editorModeOn = false
        return true
    }

    func panic() {
        storyController.stop()
        drumOrbits.stop()  // STOP / パニックは Drum Pad Orbits も止める（音を残さない）
        router.panic()
        for slot in rack.slots where slot.audioUnit != nil {
            slot.allNotesOff()
        }
        rack.drumSlot.allNotesOff()
        NSLog("panic: all notes off")
    }

    private func engageMetaFocusRecession() {
        focusRestoreGeneration &+= 1
        if !isFocusPaneReceded {
            recededFocusSnapshot = captureFocusPaneSnapshot()
        }
        isFocusPaneReceded = true
    }

    /// `MetaFocus` の `Studio`（結線・3D 機材机）レイヤをトグル開閉する（`Settings` 展開中なら閉じずに `Studio` へ切り替える）
    func toggleStudio(animated: Bool = true) {
        if metaFocus.activeSurface == .studio {
            closeMetaFocus(animated: animated)
        } else {
            openStudio()
        }
    }

    /// `MetaFocus` で `Studio`（結線・3D 機材机）レイヤを前面展開する
    func openStudio() {
        engageMetaFocusRecession()
        metaFocus.openStudio()
    }

    /// `MetaFocus` の設定レイヤをトグル開閉する（`Studio` 展開中なら閉じずに `Settings` へ切り替える）
    func toggleSettings(animated: Bool = true) {
        if metaFocus.activeSurface == .settings {
            closeMetaFocus(animated: animated)
        } else {
            openSettings(tab: nil)
        }
    }

    /// `MetaFocus` で設定レイヤを前面展開する（タブ指定で文脈直行オープン可）
    func openSettings(tab: SettingsTab? = nil) {
        engageMetaFocusRecession()
        metaFocus.openSettings(tab: tab)
    }

    /// `MetaFocus`（`Studio` / `Settings`）を閉じて奥で待機していた直前の Stage を手前へ復帰させる。
    /// カード退場アニメーション完了まで `isFocusPaneReceded` を保持し、AppKit `NSView` が退場中のメタカードを貫通しないようにする。
    func closeMetaFocus(animated: Bool = true) {
        guard metaFocus.isFocused else { return }
        if let window = NSApp?.keyWindow, window.firstResponder is NSTextView {
            window.makeFirstResponder(nil)
        }
        focusRestoreGeneration &+= 1
        let generation = focusRestoreGeneration
        metaFocus.dismiss()

        if !animated {
            isFocusPaneReceded = false
            recededFocusSnapshot = nil
            return
        }

        let settleMs = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 140 : 360
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(settleMs))
            guard let self,
                  self.focusRestoreGeneration == generation,
                  !self.metaFocus.isFocused else { return }
            self.isFocusPaneReceded = false
            self.recededFocusSnapshot = nil
        }
    }

    func closeSettings(animated: Bool = true) {
        closeMetaFocus(animated: animated)
    }

    /// 現在表示対象の `PluginNode` に一致する場合のみ退避スナップショットを返す（別ストリップへ切り替えた場合は新ノードの thumbnail へ自動フォールバック）。
    func recededSnapshotImage(for node: PluginNode?) -> NSImage? {
        guard let node,
              let snapshot = recededFocusSnapshot,
              snapshot.nodeID == node.id else {
            return nil
        }
        return snapshot.image
    }

    private var currentFocusedPluginNode: PluginNode? {
        if let resolved = composeCustodyNode() { return resolved }
        if isMasterStripFocused {
            return rack.masterStrip.focusedNode
        }
        if case .bus(let idx) = rack.activeStrip, rack.buses.indices.contains(idx) {
            return rack.buses[idx].focusedNode
        }
        return rack.selectedSlot.focusedNode
    }

    /// `MetaFocus` 展開中に AppKit `NSView` が手前の SwiftUI レイヤを貫通しないよう、
    /// 現在の `focusPaneView` から個体 `nodeID` 付きの静止画スナップショットを採取する（Metal/未描画黒画面は `isBlank` で自動フォールバック）。
    private func captureFocusPaneSnapshot() -> RecededFocusSnapshot? {
        guard let targetNode = currentFocusedPluginNode else { return nil }
        if let view = focusPaneView, focusPaneNodeID == targetNode.id {
            let bounds = view.bounds
            if bounds.width > 32, bounds.height > 32,
               let rep = view.bitmapImageRepForCachingDisplay(in: bounds) {
                view.cacheDisplay(in: bounds, to: rep)
                if !PluginThumbnailStore.isBlank(rep) {
                    let image = NSImage(size: bounds.size)
                    image.addRepresentation(rep)
                    return RecededFocusSnapshot(nodeID: targetNode.id, image: image)
                }
            }
        }
        if let thumb = thumbnails.image(for: targetNode) {
            return RecededFocusSnapshot(nodeID: targetNode.id, image: thumb)
        }
        return nil
    }

    /// Debug ウィンドウを開く（ログをアプリ内で直接見る）
    func openDebug() {
        debugWindow.open(appState: self)
    }

    /// LED フィードバックの有効/無効（設定 UI から。ステージの非常口）
    func setLedFeedback(_ on: Bool) {
        ledBus.enabled = on
        objectWillChange.send()
        scheduleAutosave()  // [常時保存 9] LED キルスイッチ
    }

    /// キー/スケールの色を LedBus の基本色レイヤに流す
    private func pushBaseColors() {
        ledBus.setBase(keyScale.baseColors(padNotes: padNotes))
    }

    /// エンジンが実際に出力しているデバイス（footer の誤ルート警告用）。
    /// 再描画は outputDevices（挿抜）と rack.outputDeviceUID（切替）の
    /// @Published が引き金になる
    var currentOutputInfo: AudioOutputDeviceInfo? {
        OutputDevice.currentInfo(engine: rack.engine)
    }

    /// Cue 出力先を選ぶ（設定 UI から）。`window.kdl` に保存し、Probe へ即反映（design/19）
    func setCueOutputDestination(_ destination: CueOutputDestination) {
        windowPlacement.cueOutputDestination = destination
        rack.signalProbe.setDestination(destination)
    }

    /// Compose ⇄ 他ステージの切替で、AU GUI の貸出先（下段 FocusGroup / 従来の focus pane）を付け替える
    private func bindComposeFocus() {
        windowPlacement.$stageShell
            .map(\.workspaceTab)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] tab in
                guard let self else { return }
                incomingWorkspaceTab = tab
                refreshFocusPane(afterDebounce: false)
                incomingWorkspaceTab = nil
                refreshXTouchProduceFocus()
            }
            .store(in: &cancellables)
    }

    /// Roving Probe の配線: 保存済み Cue 出力先の復元と、Play ステージの自動解除ガード
    private func bindSignalProbe() {
        let probe = rack.signalProbe
        probe.setDestination(windowPlacement.cueOutputDestination)
        windowPlacement.$stageShell
            .map(\.isDestructiveEditLocked)
            .removeDuplicates()
            .sink { [weak probe] locked in probe?.setPerformanceLocked(locked) }
            .store(in: &cancellables)
        probe.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    /// 出力デバイスを切り替える（空 UID = 既定へ戻す）。設定 UI から呼ばれる
    func switchOutput(uid: String) {
        if uid.isEmpty {
            rack.resetOutputToDefault()
        } else {
            rack.switchOutput(toUID: uid)
        }
        scheduleAutosave()  // [常時保存 8] 出力デバイス切替 / 既定へ戻す
    }

    // MARK: - PC キーボード演奏モード（機材ゼロのデモ用。`KeyPlay`）

    /// Tab で切替。⚠️ **実機ノートと同じ `routeKeyboard` を通す** — latch の
    /// 帳簿（和音表示・スロット切替時の orphan 掃除）と trace が全部生きる。
    /// `rack.selectedSlot.sendMIDI` 直叩きだと音が残る（監査 2026-08-09 §2-1）
    @Published private(set) var playModeOn = false

    /// キー → ノートの状態機械（オクターブと押下中ノートを持つ）
    @Published private(set) var keyPlay = KeyPlay()

    func togglePlayMode() {
        if playModeOn {
            // ⚠️ 抜けるときは押しっぱなしを全部消音（cortex と同じ作法）
            for note in keyPlay.releaseAll() { router.routeKeyboard(0x80, note, 0) }
        }
        playModeOn.toggle()
    }

    /// 演奏モードのキー押下。**演奏キーとして飲んだら true**（他の役割へ回さない）
    func playKeyDown(_ keyCode: UInt16) -> Bool {
        guard playModeOn else { return false }
        if keyCode == KeyPlay.octaveDownKey { keyPlay.shiftOctave(-1); return true }
        if keyCode == KeyPlay.octaveUpKey { keyPlay.shiftOctave(+1); return true }
        guard let note = keyPlay.keyDown(keyCode) else {
            // 二重押下（リピートの取りこぼし等）も演奏キーなら飲む — 素通しさせない
            return KeyPlay.semitoneOffsets[keyCode] != nil
        }
        router.routeKeyboard(0x90, note, 100)
        return true
    }

    func playKeyUp(_ keyCode: UInt16) -> Bool {
        guard playModeOn, let note = keyPlay.keyUp(keyCode) else { return false }
        router.routeKeyboard(0x80, note, 0)
        return true
    }

    /// Keystage のノブ OLED を現在ページの内容で書き直す（`KeystageOled`、
    /// mako 依頼 2026-08-09「LCD の更新できたらお願い」）。
    ///
    /// 材料は ROTO の投影と同じ: 名前 = **別名 > AU の現在名 > 控えた名前 >
    /// 座標名**（`KnobLabel.resolve`）、値 = `ParameterFormat`
    /// （⚠️ `AUParameter.string(fromValue:)` は KORG プラグインで落ちる —
    /// `AssignList` の注意書き参照）。
    /// ⚠️ 値は**この瞬間のスナップショット** — ノブを回している間は追わない
    /// （書くたびに接続の往復が要るので、ページ・楽器・割当の変化だけで書く）
    private func refreshKeystageDisplay(force: Bool = false) {
        let page = activeKnobPage ?? rotoPage
        let strip = rack.activeKnobStrip
        let faces = KnobPages.page(page).map { cc -> KeystageOled.KnobFace in
            let mapping = strip.knobMappings.first { $0.knob == cc }
            let param = mapping.flatMap { strip.parameter(for: $0) }
            let name =
                KnobLabel.resolve(
                    alias: mapping?.alias, live: param?.displayName, remembered: mapping?.name)
                ?? FaceKnobAssignment.ctrlLabel(cc)
            let value = param.map { ParameterFormat.text(value: $0.value, unit: $0.unit) } ?? "-"
            return KeystageOled.KnobFace(name: name, value: value)
        }
        keystage.pushOled(page: page, faces: faces, force: force)
    }

    // 「実機の描き直しを追いかけて書き直す」機構（0.8 秒デバウンス → 2 発撃ち）
    // は 2026-08-10 に撤去した — ⚠️ **勝てない勝負だった**。実測で確定した
    // ファームウェア制約: 0x28 は接続中のみ有効 / 切断の約 1 秒後に実機自身が
    // CCn 表示へ描き直す / 接続しっぱなしは PAGE が死ぬ。追いかけるほど
    // 「点いて消える」のチラつきが増えるだけ（mako「２回表示されて、再度
    // 戻るような状況」）。OLED は既定 off、`=1` なら切替時 1 回のフラッシュ

    /// MIDIRouter の送り先を現在の状態に同期する
    private func updateRouting() {
        applyWorkspaceSamplerDirectories()  // Finger Sampler 50 の Samples / Sessions = アクティブ Workspace（design/22）
        let slot = rack.selectedSlot
        // シンセ入力 1（Keystage）: **固定があればその席、無ければ選択に追従**
        // （spec/09 Jack。鍵盤 2 と同じ束縛の形）
        let synth1Slot =
            synthInput1Slot.flatMap { rack.slots.indices.contains($0) ? rack.slots[$0] : nil }
            ?? slot
        router.setKeyboardTarget(delivery: synth1Slot.midiDeliveryTarget(), track: synth1Slot.index)
        // ドラムの演奏先（FGDP-50 / LPD8）: 固定の Drum 席ではなく `Drums` パートで見えている席
        let drumSlot = activeDrumSlot
        router.setDrumsTarget(
            delivery: drumSlot.midiDeliveryTarget(),
            track: drumSlot.index,
            multiSampler: drumSlot.audioUnit?.auAudioUnit as? LadyMultiSampler
        )
        wireDrumOrbitTransport()

        // ROTO の面も塗り直す（選択・ロード・割当の変更はすべてここを通る）
        roto.refresh()
        scheduleRotoLiveBurn()
        // Keystage のノブ OLED も同じ内容で（mako 依頼 2026-08-09）
        refreshKeystageDisplay()

        // 鍵盤 2（NCXse）の送り先（②）: **固定があればその席、無ければ選択に追従**。
        // 固定 + 選択の 2 本で「別々の二つの音源同時に弾く」が成立する
        let secondSlot =
            secondKeyboardSlot.flatMap { rack.slots.indices.contains($0) ? rack.slots[$0] : nil }
            ?? slot
        router.setSecondKeyboardTarget(delivery: secondSlot.midiDeliveryTarget(), track: secondSlot.index)
        // ModWheel 席などの駆動先も**担当スロットの割当**を見る（選択と割れて
        // いても正しい席へ。`drumFaceKnobs` と同じ作法）
        secondFaceKnobs.focus(secondSlot)
        let secondReachable: Set<UInt8> = [64, 74, UInt8(FaceKnobAssignment.modWheelCC)]
        let secondCCs = Set(secondSlot.knobMappings.compactMap { UInt8(exactly: $0.knob) })
            .intersection(secondReachable)
        let secondController = secondFaceKnobs
        router.setSecondKnobRouting(ccs: secondCCs) { [weak self] cc, value in
            DispatchQueue.main.async {
                secondController.handle(knob: Int(cc), value127: Int(value))
                self?.scheduleAutosave()  // [常時保存 25] 鍵盤 2 の顔つまみ
            }
        }

        let miniSlot = miniLabSlot.flatMap { rack.slots.indices.contains($0) ? rack.slots[$0] : nil } ?? slot
        router.setSecondKeyboardTarget(delivery: miniSlot.midiDeliveryTarget(), input: .miniLab, track: miniSlot.index)
        miniLabFaceKnobs.focus(miniSlot)
        let miniCCs = Set(miniSlot.knobMappings.compactMap { UInt8(exactly: $0.knob) })
            .intersection(secondReachable)
        let miniController = miniLabFaceKnobs
        router.setSecondKnobRouting(input: .miniLab, ccs: miniCCs) { [weak self] cc, value in
            DispatchQueue.main.async {
                miniController.handle(knob: Int(cc), value127: Int(value))
                self?.scheduleAutosave()
            }
        }

        // 顔つまみ: アクティブ編集ストリップ（Track または Bus）で割当のある CC だけを横取り対象にし、受け口を main へホップ。
        // focus はピックアップを仕切り直す（切替時のノブ段差吸収）
        let activeStrip = rack.activeKnobStrip
        faceKnobs.focus(activeStrip)
        let ccs = Set(activeStrip.knobMappings.compactMap { UInt8(exactly: $0.knob) })
        let controller = faceKnobs
        router.setKnobRouting(ccs: ccs) { [weak self] cc, value in
            DispatchQueue.main.async {
                controller.handle(knob: Int(cc), value127: Int(value))
                // [常時保存 11] 顔つまみ = AU パラメータ変更 = fullState が変わる
                // （回し中の連発はデバウンスが畳む）
                self?.scheduleAutosave()
            }
        }

        // LPD8 ノブ → ドラムスロットの顔つまみ（keyboard 側と同じ作法）
        drumFaceKnobs.focus(drumSlot)
        // LPD8 のノブが実際に送る CC（現在のプログラム）だけを横取りする。演奏先が通常トラック
        // （Keystage / ROTO のページ割当を持つ）でも、LPD8 と関係のない番号を飲み込まない
        let drumCCs = Set(drumSlot.knobMappings.compactMap { UInt8(exactly: $0.knob) })
            .intersection(lpd8KnobCCs)
        let drumController = drumFaceKnobs
        router.setDrumKnobRouting(ccs: drumCCs) { [weak self] cc, value in
            DispatchQueue.main.async {
                drumController.handle(knob: Int(cc), value127: Int(value))
                self?.scheduleAutosave()  // [常時保存 18] LPD8 顔つまみ
            }
        }
        // LPD8 ノブ → **選択 Track の顔つまみ**（`Lpd8KnobJack.face`。Keystage の
        // ノブ帯の代役 — 位置 i → 現ページの席 i、席は `faceKnobs` と共有なので
        // ピックアップも同じ帳簿）。drums なら空集合 = 上の従来経路だけが効く
        let faceCCs = lpd8KnobJack == .face ? Lpd8FaceKnobs.interceptedCCs(current: lpd8KnobCCs) : []
        let currentKnobCCs = lpd8KnobCCs
        router.setLpd8FaceRouting(ccs: faceCCs) { [weak self] cc, value in
            DispatchQueue.main.async {
                guard let self else { return }
                let page = self.activeKnobPage ?? self.rotoPage
                guard let seat = Lpd8FaceKnobs.seat(forCC: cc, current: currentKnobCCs, page: page)
                else { return }
                controller.handle(knob: seat, value127: Int(value))
                self.scheduleAutosave()  // [常時保存 27] LPD8 → 顔つまみ
            }
        }

        NSLog(
            "routing: keyboard → slot %d (%@), drums → %@, knobs: %d mapped",
            rack.selected + 1,
            slot.displayName ?? "empty",
            DrumTargetResolver.label(index: drumSlot.index, displayName: drumSlot.displayName),
            slot.knobMappings.count
        )

        // focus pane を選択に追従させる（選択・ロード・入替の全経路がここを通る）
        refreshFocusPane()

    }
}

// MARK: - Workspace（design/22 — hq / studio / archived-studio）

extension AppState {
    /// 非アーカイブ（メニューの一覧）
    var activeWorkspaces: [WorkspaceRecord] { workspaces.filter { !$0.isArchived } }
    /// アーカイブ済み（サブメニュー）
    var archivedWorkspaces: [WorkspaceRecord] { workspaces.filter(\.isArchived) }

    /// 切替・新規・複製・アーカイブを受け付けるか。
    /// `Play` ロック中・録音中・切替中・DB なしは拒否する（誤切替と録音の分断を防ぐ）
    var canChangeWorkspace: Bool {
        database != nil && !isSwitchingWorkspace && !isApplyingSnapshot
            && !windowPlacement.stageShell.isDestructiveEditLocked
            && !masterRecorder.isRecording
    }

    /// アーカイブできるか（非アーカイブが 2 つ以上あるときだけ）
    var canArchiveActiveWorkspace: Bool {
        canChangeWorkspace && activeWorkspace?.isArchived == false && activeWorkspaces.count >= 2
    }

    private func refreshWorkspaces() {
        guard let database else {
            workspaces = []
            activeWorkspace = nil
            return
        }
        workspaces = (try? database.workspaces()) ?? []
        activeWorkspace = (try? database.activeWorkspace()) ?? nil
    }

    /// アクティブ Workspace の置き場（Story / Master Bounce / Samples / Sessions）へ付け替える
    private func bindWorkspaceResources() {
        guard let slug = activeWorkspace?.slug else { return }
        storyController.rebind(to: WorkspacePaths.storyURL(slug: slug, supportDirectory: supportDirectory))
        storyController.loop = storyController.document == StarterSet.story
        rack.bounceDirectory = WorkspacePaths.bouncesDirectory(slug: slug)
        let samples = WorkspacePaths.samplesDirectory(slug: slug)
        workspaceSamplesDirectory = samples
        // 新しく生まれる個体の既定（プロセスに AppState は 1 つ）。ロード済み / ロード直後の個体は下で直接注入する
        MultiSamplerWAV.setWorkspaceSamplesDirectory(samples)
        let sessions = WorkspacePaths.sessionsDirectory(slug: slug)
        workspaceSessionsDirectory = sessions
        MultiSamplerWAV.setWorkspaceSessionsDirectory(sessions)
        applyWorkspaceSamplerDirectories()
    }

    /// ラック内にロード済みの Finger Sampler 50 へアクティブ Workspace の Samples / Sessions を注入する
    /// 選択・ロード・入替の全経路（`updateRouting`）からも呼ばれるので、後からロードした個体にも効く
    private func applyWorkspaceSamplerDirectories() {
        guard let samples = workspaceSamplesDirectory, let sessions = workspaceSessionsDirectory else { return }
        for slot in rack.slots + [rack.drumSlot] {
            guard let sampler = slot.audioUnit?.auAudioUnit as? LadyMultiSampler else { continue }
            if sampler.samplesDirectory != samples { sampler.samplesDirectory = samples }
            if sampler.sessionsDirectory != sessions { sampler.sessionsDirectory = sessions }
        }
    }

    /// PR #113 以前の旧推定 `padNotes`（`legacyPre113Guessed`）から `p07` へ自動移行したトラックについて、
    /// 同じトラックの `DrumOrbitDocument` 打点と `StoryDocument` の `.midi` パターンノートを一括で `p07` へ張り替える。
    /// 移行発生時は `saveRack(refresh: .all, synchronous: true)` でサンプラーの `fullState` blob と `drumOrbits` を
    /// 即座に同期コミットし、クラッシュ・強制終了後の次回起動で二重移行が起きないことを保証する。
    @discardableResult
    func migrateLegacyPre113SamplerTracksIfNeeded(
        remapOrbits: Bool = true,
        remapStory: Bool = true,
        saveSynchronously: Bool = true
    ) -> Bool {
        var migratedTracks: [Int] = []
        let allTracks = Array(0..<InstrumentRack.trackCount) + [StoryDocument.drumTrackIndex]
        for track in allTracks {
            guard multiSampler(on: track)?.consumePendingLegacyPre113MapMigration() == true else { continue }
            migratedTracks.append(track)
            if remapOrbits {
                drumOrbits.remapNotes(track: track, from: .legacyPre113Guessed, to: .p07)
            }
        }
        guard !migratedTracks.isEmpty else { return false }
        if saveSynchronously {
            autosaveTask?.cancel()
            autosaveTask = nil
            saveRack(refresh: .all, synchronous: true)
        }
        if remapStory {
            for track in migratedTracks where storyController.document.patterns.contains(where: { $0.trackIndex == track }) {
                _ = storyController.edit { doc in
                    doc.remapTrackNotes(track: track, from: .legacyPre113Guessed, to: .p07)
                }
            }
        }
        return true
    }

    /// 開いている AU エディタウィンドウと Compose 下段 FocusGroup のタブを全部閉じる
    private func closeAllPluginSurfaces() {
        focusPaneTask?.cancel()
        focusPaneTask = nil
        focusPaneView = nil
        focusPaneNodeID = nil
        for slot in rack.slots + [rack.drumSlot] { editors.closeAll(for: slot) }
        for bus in rack.buses {
            for node in bus.audioFXNodes { editors.close(for: node.id) }
        }
        for node in rack.masterStrip.audioFXNodes { editors.close(for: node.id) }
        windowPlacement.composeFocusTabs = CUPinnableTabState()
    }

    /// 切替元を書き切る: 保存予約と進行中の復元を整理 → トランスポート停止 → 重い保存（同期）→ 面を閉じる
    private func settleCurrentWorkspace() async {
        workspaceGeneration &+= 1
        autosaveTask?.cancel()
        autosaveTask = nil
        // 復元の途中（autosaveReady = false）なら半端なラックを書かない
        let canSave = autosaveReady
        if let task = restoreTask {
            task.cancel()
            await task.value
            restoreTask = nil
        }
        transport(.stop)
        if canSave {
            saveRack(refresh: .all, synchronous: true)
        }
        pendingProduceMountTracks.removeAll()
        rack.stemTransport.reset()
        autosaveReady = false
        closeAllPluginSurfaces()
    }

    /// DB のアクティブ Workspace を読み、ラックを丸ごと入れ替える
    private func loadActiveWorkspace() async {
        guard let database else { return }
        refreshWorkspaces()
        bindWorkspaceResources()
        var snapshot: RackSnapshot
        do {
            snapshot = try database.load() ?? RackSnapshot(slots: [], selected: 0)
        } catch {
            NSLog("workspace load failed: %@", String(describing: error))
            snapshot = RackSnapshot(slots: [], selected: 0)
        }
        if snapshot.trackCount == nil { snapshot.trackCount = InstrumentRack.trackCount }
        // 前の Workspace のドラム演奏先・Drum 席 / Master フォーカス・フェーダーのピックアップを持ち越さない
        lastDrumTrackIndex = nil
        drumSeatFocused = false
        isMasterStripFocused = false
        surfaceGainPickup.reset()
        pendingProduceMountTracks.removeAll()
        rack.stemTransport.reset()
        applyWorkspaceSettings(from: snapshot)
        // 出力デバイスは下で 1 度だけ切り替える（restore 内で切り替えると二度エンジンを止める）
        var restoring = snapshot
        restoring.outputDeviceUID = nil
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await rack.restore(from: restoring, replacingAllSlots: true)
            finalizeRestoredProduceSessions()
            // 出力デバイス: 保存先へ切り替えられればそれ、未接続 / 未指定ならシステム既定へ（前の Workspace のを居座らせない）。
            // 未接続の UID は wanted に残す = 保存し直しても消えない・挿されたら切り替わる（Santa R2-5）
            if let uid = snapshot.outputDeviceUID, rack.switchOutput(toUID: uid) {
                // 切替成功
            } else {
                rack.useSystemDefaultOutput(keepWanted: snapshot.outputDeviceUID)
            }
            applyWorkspaceSamplerDirectories()
            if rack.selected != snapshot.selected, (0..<InstrumentRack.trackCount).contains(snapshot.selected) {
                select(snapshot.selected)
            }
            hasExplicitEmptySelection = false  // 復元直後の空席選択は「明示」ではない（Santa R2-4）
            updateRouting()
            autosaveReady = true
            migrateLegacyPre113SamplerTracksIfNeeded()
            canLoadStarterSet = true
            pruneComposeFocusTabs()
            refreshFocusPane(afterDebounce: false)
            refreshXTouchProduceFocus()
            objectWillChange.send()
        }
        restoreTask = task
        await task.value
    }

    /// 切替の共通骨格: 切替元を書き切ってから `change` で DB 側を動かし（戻り値 = 次に開く id）、ラックを入れ替える
    @discardableResult
    private func performWorkspaceChange(_ change: (RackDatabase) throws -> String) async -> Bool {
        guard canChangeWorkspace, let database else { return false }
        isSwitchingWorkspace = true
        defer { isSwitchingWorkspace = false }
        await settleCurrentWorkspace()
        var succeeded = true
        do {
            let target = try change(database)
            try database.setActiveWorkspace(target)
        } catch {
            succeeded = false
            NSLog("workspace change failed: %@", String(describing: error))
            startupError = AppCopy(
                "Could not change workspace: \(error.localizedDescription)",
                "Workspace を切り替えられませんでした: \(error.localizedDescription)",
                "Workspace konnte nicht gewechselt werden: \(error.localizedDescription)")
        }
        // 失敗しても「今の DB のアクティブ」を読み直して、保存可能な状態へ戻す
        await loadActiveWorkspace()
        return succeeded
    }

    /// Workspace を切り替える（アーカイブ済みも「開く」で一時的に閲覧・編集できる）
    @discardableResult
    func switchWorkspace(to id: String) async -> Bool {
        guard id != activeWorkspace?.id else { return false }
        return await performWorkspaceChange { _ in id }
    }

    /// 0 トラックのクリーン Workspace を作って切り替える
    @discardableResult
    func createWorkspace(named name: String) async -> Bool {
        await performWorkspaceChange { database in
            try database.createWorkspace(name: name).id
        }
    }

    /// 現在の Workspace を（重い保存の後で）丸ごと複製して切り替える。Story も複製する。blob は共有
    @discardableResult
    func duplicateActiveWorkspace(named name: String) async -> Bool {
        guard let source = activeWorkspace else { return false }
        let supportDirectory = supportDirectory
        return await performWorkspaceChange { database in
            let copy = try database.duplicateWorkspace(source.id, name: name)
            let from = WorkspacePaths.storyURL(slug: source.slug, supportDirectory: supportDirectory)
            let to = WorkspacePaths.storyURL(slug: copy.slug, supportDirectory: supportDirectory)
            if FileManager.default.fileExists(atPath: from.path), !FileManager.default.fileExists(atPath: to.path) {
                try FileManager.default.createDirectory(
                    at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: from, to: to)
            }
            return copy.id
        }
    }

    /// 表示名だけを変える（slug / フォルダ / Story は不変）
    func renameWorkspace(_ id: String, to name: String) {
        guard let database else { return }
        do {
            try database.renameWorkspace(id, to: name)
        } catch {
            NSLog("workspace rename failed: %@", String(describing: error))
        }
        refreshWorkspaces()
    }

    /// アーカイブ。開いている Workspace なら残りの先頭の非アーカイブへ自動で移る。最後の 1 つは不可
    @discardableResult
    func archiveWorkspace(_ id: String) async -> Bool {
        guard canChangeWorkspace, let database else { return false }
        guard activeWorkspaces.contains(where: { $0.id == id }), activeWorkspaces.count >= 2 else { return false }
        if id == activeWorkspace?.id {
            return await performWorkspaceChange { database in
                try database.setArchived(id, true)
                guard let next = try database.workspaces(archived: false).first else {
                    throw RackDatabase.WorkspaceError.lastActiveWorkspace
                }
                return next.id
            }
        }
        do {
            try database.setArchived(id, true)
        } catch {
            NSLog("workspace archive failed: %@", String(describing: error))
            return false
        }
        refreshWorkspaces()
        return true
    }

    /// アーカイブ解除（一覧へ戻すだけ。切替はしない）
    func unarchiveWorkspace(_ id: String) {
        guard let database else { return }
        do {
            try database.setArchived(id, false)
        } catch {
            NSLog("workspace unarchive failed: %@", String(describing: error))
        }
        refreshWorkspaces()
    }
}
