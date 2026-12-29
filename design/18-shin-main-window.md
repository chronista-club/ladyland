# 18. シン・Main Window（CreoUI Swift Principal Layout × 5 動詞左レール × Meta Focus 2 面）

> **Status**: Implemented
> **Related**: [design 06](06-ladyland-app.md)、[design 11](11-xtouch-surface.md)、[design 17](17-plugin-stack-and-bus.md)、[guide](../docs/guide/plugin-stack-and-bus.md)、4兄弟共有骨格裁定 `mem_1ChzaEt6HkJdF7Zik1JyNT`、Epic Thread `mem_1ChzaGGqJ6BHEJSkD9UjrM`、`mem_1ChzXhBNELcyw3j3pKRCM7`（S5）、`mem_1ChzXhMaeBDEY7Geg9ZjKD`（S6）、`mem_1Ci19PKAURdVA6WDue6DWB`（Meta Focus）、`mem_1Ci1D1hVWYZKt5yeYFYC8g`（Meta Margin & `window.kdl`）、`mem_1Ci285K7dtwxvvjPUQrbcq`（5動詞左レール一本化 & `Studio` Meta Focus 昇格）
> **対象**: `ladyland/Sources/Ladyland/Meta/` (`MetaFocusModel.swift`, `MetaLayerContainer.swift`, `StudioMetaView.swift`, `SettingsMetaView.swift`), `ShinMainWindowModel.swift`, `GlobalStageBarView.swift`, `LeftStagePeeksView.swift`, `LeftVerbStagePeeksView.swift`, `LeftStageNavModel.swift`, `BottomStageDockView.swift`, `BusMasterChainBarView.swift`, `BusEditView.swift`, `PluginChainBarView.swift`, `FocusPane.swift`, `XTouchSurfaceView.swift`, `TrackEditView.swift`, `ContentView.swift`, `WindowPlacement.swift`

`Ladyland` のメイン画面を SwiftUI + AppKit Native × `CreoUI`（`creo-ui/packages/swift`）の **Principal Layout (`CUEdgeShell` + 左右 `CURail`)** と、**左レール 1 軸の 5 動詞ステージ (`Compose / Play / Mix / Edit / Produce`)**、および **`Meta Focus` 2 サーフェス (`🔌 Studio` / `⚙️ Settings`)** の上に構築する。

## 1. 空間骨格（Edge Ring + 左右 Rail System）

```mermaid
flowchart TB
    UP["upEdge: GlobalStageBarView<br/>(Play Locked Pill) · Transport (▶ ■ ●) · BPM + Stepper / Key·Scale / Keep · (Produce WAV Bounce REC) · Tab Play · Gear Pills · 🔌 Studio (⌘J) · ⚙️ Settings (⌘,)"]
    subgraph MID["Middle Stage Row"]
        direction LR
        LEFT["leftEdge: CURail (.leftEdge)<br/>Top 5 Verbs: /compose /play /mix /edit /produce<br/>Bottom Peeks: /catalog /drafts"]
        CENTER["center: MainStageView ⇄ MetaLayerContainer<br/>Compose / Play / Produce (Track/Bus/Master Chain + FocusPane AU NSView)<br/>Mix (Tracks T1-64 ⇄ Buses B1-8 + Master)<br/>Edit (Story Pattern & Timeline)<br/>Meta Focus (Z=+1): 🔌 Studio (Jack / 3D Desk) · ⚙️ Settings"]
        RIGHT["rightEdge: Splitter + CURail (.rightEdge)<br/>[←Peek | Icon列]<br/>/strip (Track/Bus/Master + InstMatrix) /roto /keystage /lpd8 · bottom: /log"]
    end
    DOWN["downEdge (center span, 3-mode)<br/>Tiles Deck ⇄ Mini Mixer & Sends Dock ⇄ Collapsed (0pt)"]
    UP --> MID --> DOWN
```

- **位置語彙 SSOT (`PL-2`)**: 「sidebar」等の語を廃し、`upEdge` / `leftEdge` / `center` / `rightEdge` / `downEdge` の位置で呼ぶ。
- **Route SSOT (`PL-4`)**: ルーターを持たない macOS ネイティブアプリとして、状態を pseudo-route（`/compose`, `/play`, `/mix`, `/edit`, `/produce`, `/catalog`, `/strip`, `/log` 等）へ単射し、`CreoUI.selectRailId(pathname:registry:)` で選択中アイコンと Peek 展開を一意に導出する。
- **ネイティブ AU ホスティング維持**: `center` の `FocusPaneContainerView` (`NSViewRepresentable`) はサードパーティ AudioUnit の `NSView`（および out-of-process XPC RemoteView）を WebView 障壁ゼロで直接抱える。既存の `PaneWindows` / `PluginEditorWindows` 切り離しと `EditorOverlay` (`⌘E`) もそのまま継承する。

## 2. 左レール 1 軸の 5 動詞ステージ（`Compose / Play / Mix / Edit / Produce`）

当初の「上部 3 レンズ × 左 4 タブ」の 2 軸分割を廃止し（`1 = B` 裁定）、ユーザーが「今なにをするか」を迷わず 1 クリックで切り替えられるよう、左 `CURail` 上段を **5 つの動詞ステージ** に一本化する（下段アンカーには `/catalog` と `/drafts` の 2 つの Peek 棚を配置）。

| 動詞ステージ | 主な役割 | 既定の空間姿勢（ステージごとに独立記憶・復元） | 操作ガード・専用導線 |
|---|---|---|---|
| **`Compose`** | 仕込み・音作り | 右 Peek 開（`/strip`: Track/Bus & `InstMatrix`）、`downEdge` = `Tiles Deck` | 全編集解放（`+ MIDI FX` / `+ Instrument` / `+ Audio FX`、順序入替、削除、Output / Aux Send 配線、`TextField` 命名） |
| **`Play`** | 本番ライブ演奏 | 右 Peek 閉じ。左 Rail から入ると Play の L-Peek（ライブパッチ切替）が開き、`L-Peek を畳んでステージ最大化` / Play アイコン再押下で `center` 最大化（§2.1）、`downEdge` = `Tiles Deck` | **誤操作ロック (`isPerformanceLocked == true`)**: `upEdge` に `Locked` バッジを表示し、プラグイン追加・削除・入替・Output 再配線・スターターセット置換をロック。メイン画面内 `TextField` のフォーカス奪取を遮断し、音量・Pan・Mute/Solo・Bypass・マクロノブ・`Esc` Panic を即応させる。Mac キーボード演奏（`Tab` Play Mode）は独立トグルのまま維持 |
| **`Mix`** | フルミキサー | 右 Peek 閉じ（ワイド表示。左 Rail から入るとステージ L-Peek が開く — §2.1）、`downEdge` = `Tiles Deck` | `XTouchSurfaceView`（`Tracks T1–T64 ⇄ Buses B1–B8` 1-tap 切替 + 常設右端 `MASTER`）を中央いっぱいに展開 |
| **`Edit`** | パターン・構成編集 | 右 Peek 閉じ（ワイド表示。左 Rail から入るとステージ L-Peek が開く — §2.1）、`downEdge` = `Tiles Deck` | `StoryPatternView`（旧 `Story`、永続ファイルは `story.kdl` を維持）のパターン・クリップ・テイク編集 |
| **`Produce`** | 録音・マルチトラックミックス仕上げ | 右 Peek 開（`/strip`）、`downEdge` = `Mini Mixer & Sends Dock` | 中央に **マルチトラック波形デッキ (`ProduceStemDeckView`、`[マルチトラック波形 ⇄ プラグイン画面]`、[design/24](24-produce-stem-deck.md))** を展開（パート別 WAV / Air 録り一括ドロップ・サンプル同期再生・頭合わせ・その場でのヴォリューム調整）＋ **Master WAV Bounce (`MasterAudioRecorder`)** 録音開始/停止・全ストリップ Peak Hold / Clip ラッチ確認・`.lldata` スナップショット確定 |

### 2.1 左 L-Peek の VP 方式開閉（全 Rail アイコンが自分の L-Peek を開く）

実機確認で「rail のアイコンがそれぞれ何なのか、テキスト情報がなくて分からない」ため（`mem_1CiDPXxuVcMNF2bhV4LNeF`、Action `mem_1CiDToyLhdxBghHR99uxqd`）、上段 5 動詞も下段ツール棚・右 Rail と同じく **押したアイコンが自分の L-Peek（見出し＋役割説明＋専用目次ナビ）を開く** 一貫モデルにする（`A1`）。ホバー時は `CURailDef.labelKey`（`WorkspaceTab.localizedTitle`、例 `Compose（仕込み）`）が `CURail` のピルラベルに出る。

- **表示対象**: `StageLensPosture.leftPeekTarget` = `.stage`（現ステージ自身のナビ）| `.tool(.catalog / .drafts)`。保存は `leftPeekShowsStage` + 最後に使ったツール `leftPeekKind` の 2 値。
- **遷移規則 `navigateLeftRail(route:)`**:

| 押したもの | 状態 | 結果 |
|---|---|---|
| 別ステージの動詞 | 何でも | `selectStage` → 移動先の L-Peek を `.stage` で **必ず開く** |
| 現ステージの動詞 | ツール表示中 | 畳まずに `.stage` へ切替 |
| 現ステージの動詞 | `.stage` 表示中 | 畳む（`leftPeekOpen = false`） |
| 現ステージの動詞 | 畳み中 | `.stage` で開く |
| `/catalog` / `/drafts` | 同じツール表示中 | 畳む（ステージは不変） |
| `/catalog` / `/drafts` | それ以外 | そのツールを開く（ステージは不変） |

- **プログラム的な遷移**（`selectStage(_:)`、`showWorkspace(_:)` / Compose の `[▶P]` → Edit 等）は L-Peek を勝手に開かない。`showWorkspace` は従来どおり L-Peek を畳んでステージへフォーカスする。
- **`leftPathname`（`PL-4` / `PL-5`）**: ツール表示中だけツールの route、それ以外（ステージ L-Peek 展開中・畳み中）は `/<stage>`。畳み中も現ステージのアイコンは点灯し、`CURailState.isExpanded(…, peekOpen: false)` で L-Peek が 0pt に畳まれる。
- **`window.kdl`**: `posture` に `left-target="stage" | "catalog" | "drafts"` を足す（旧版が読む `left-kind` も書き続ける）。`left-target` 欠落 = 旧データ（L-Peek はツール専用だった）→ `left-kind` のツール。未知の値は姿勢を捨てず `.stage` として読む（fail-open）。旧 JSON も `leftPeekShowsStage` 欠落を `false` として読む。
- **5 ステージ専用目次（`A2`、`LeftVerbStagePeeksView.swift`、集計は純粋導出 `LeftStageNavModel.swift`）**:
  - `Compose`: 4 パート（Guitar / Bass / Drums / Kbd）目次ツリー（パート色・`voices`・`+` 空き席追加）＋所属稼働トラック行（クリックで `appState.select`、`M` チップ・ピーク）。下部に Catalog / Drafts への切替ボタン。
  - `Play`: `L-Peek を畳んでステージ最大化` ボタン、`Locked` 保護バナー、音源搭載トラックのワンタップ切替リスト（高コントラスト角丸行）。
  - `Mix`: `Bank 1 (T1–T8)` … `Bank 8 (T57–T64)` ジャンプ（稼働数付き・稼働トラック先頭へ）、`Bus 1–8`（FX 数・出力先）、`Master`、全ストリップ Peak / Clip リセット。
  - `Edit`: `story.kdl` パターン目次（名前・対象トラック・拍数／小節数、クリックで `selectedPatternID`）、Steps / Overrides / 全長、ループトグル。
  - `Produce`: Master WAV Bounce（24-bit PCM / 32-bit Float・開始 / 停止・経過）、Clip 集計（`✓ Clip なし` / 警告リスト＋一括リセット）、`Settings > Snapshots` への直行。
- **角の規律**: 区画（L-Peek 外枠・ヘッダ区切り線）= 直角 0pt、クリックできる個体（トラック行・バンク・パターン行・アクション）= 角丸 `radiusS` / `radiusXs`。
- **`upEdge` ステージ名ピル**: `GlobalStageBarView` 左端（`Locked` の左隣）に現ステージのアイコン＋名前ピルを常設し、L-Peek を畳んでいても「いまどのステージか」をテキストで見せる。クリックは左 Rail の現ステージアイコン押下と同じ遷移（L-Peek の開閉トグル）。ステージ L-Peek 展開中は brand 色で点灯する。

- **姿勢の独立記憶と `window.kdl` 後方互換マイグレーション**: 各ステージ滞在中に開閉した左 Peek・右 Peek・`downEdge` モードは `ShinStageShellState.postures[stage]` に記憶され、`window.kdl` へ自動保存される。旧 `window.json` / `window.kdl` の `"mixer" -> .mix`・`"story" -> .edit`・`"studio" -> .compose`、および旧 `stage-lens`（`compose / perform / produce`）付き設定もデータ消失なく自動読み替えされる。

## 3. Track / Bus 1–8 / Master 横断のシリアルチェーン & Mix 操作

- **`Compose` / `Play` / `Produce` ステージ**:
  - 上部ストリップ切替バーから **選択 Track (`T1–T64`)**・**Bus (`Bus 1–8`)**・**`Master`** のいずれにもフォーカスでき、それぞれの直列プラグインスタックと AU プラグイン GUI（`FocusPane`）を画面中央で直接操作できる。
- **`Mix` ステージ (`XTouchSurfaceView`)**:
  - 実機 X-Touch の `BUSES` ボタン (`0x43`) と双方向同期する **`Tracks (T1–T64) ⇄ Buses (B1–B8)` 1-tap トグル** と常設右端 **`MASTER`** を備える。
  - 各ストリップから Inserts（Bypass / 画面表示 / 前後挿入 / 削除）、Post-Fader Aux Sends（Bus 間は `rack.canRouteBusSend` で閉路先を自動無効化）、Output 先（`rack.canRouteBusOutput` 閉路防止）、および Peak Hold / Clip バッジリセットを操作できる。
- **右 Inspector (`/strip`、表示名 `インスペクタ` / `Inspector`)**:
  - 旧称「ストリップ (`Strip`)」を廃止して **`インスペクタ` (`Inspector`)** に統一（`window.kdl` 後方互換のため内部 route `/strip` は維持）。
  - 「土台＝トラック層（`T1–T64` のみが持つ素材・席属性）、その上に載る卓の層＝`チャンネル` セクション（`Track` / `Bus 1–8` / `Master` 共通）」の 2 層モデルを採用する。上部の `[Track | Bus 1–8 | Master]` スイッチャーと `rack.activeStrip` に連動し、Track 選択時は **① トラック（`Lady Tape` の `Clip / Offset / Ø` または音源 `Trim`・鍵盤固定）＋ ② チャンネル（`M/S`・`0.0 dB` Volume・真ん中 `C` の `PanRotaryKnob`・インサート FX・Aux Send・Output 先）＋ ③ 折りたたみ `ノブ割当 (8×8)`** を表示し、Bus / Master 選択時は土台を持たず **チャンネルセクション（＋ Bus は折りたたみ `ノブ割当`）** を表示する。

## 4. `Meta` モジュール（`MetaLayer` × `MetaFocus` — `Studio` + `Settings` 2 サーフェス）

- **構造とピント遷移（`2 = 1` 裁定）**:
  - 4辺の額縁（`upEdge` / `leftEdge` / `rightEdge` / `downEdge`）と音声・メーターを動かさず、`center` の現在の `Stage`（`Compose` / `Play` / `Mix` / `Edit` / `Produce`）を Z 軸奥（`Z = -1`: `scale 0.935` + 浅い被写界深度ブラー + 減光）へ退かせ、手前（`Z = +1`）の **`MetaLayer`** へピントを移す体験を **`MetaFocus`** と呼ぶ。
  - 「制作の動詞」ではなく「機材・環境のメタ視点」である旧 `Studio`（Jack 結線図 + 3D 機材机 `JackBoardView`）を **`StudioMetaView`**（`upEdge` 右上 `🔌` ボタン / `⌘J`、別ウィンドウ切り離しボタン付き）として第 2 サーフェスへ昇格し、**`SettingsMetaView`**（右上 `⚙️` ボタン / `⌘,`）と並べてどのステージからでも即座に呼び出し・相互切替・直前ステージ復帰できる構造とする。
  - **外周 `margin` パラメータ（`0〜32 pt`、既定 `8 pt`）**: `MetaLayerContainer` は固定最大幅キャップを持たず、`center` 領域全体に対して外周 `margin`（1pt 刻み `0...32 pt`、既定 `8 pt`）だけ内側に控えて展開する。`Settings > ウィンドウ` タブ内のスライダーに一本化してリアルタイム伸縮・`window.kdl` 保存を行う。
  - **AU `NSView` 貫通防止**: `MetaFocus` 展開の瞬間に `focusPaneView` から静止画スナップショット（`PluginThumbnailStore.isBlank` による Metal 黒画面フォールバックつき）を採取して `FocusPaneMode.recededForMetaFocus` へ切り替え、`Studio` ⇄ `Settings` の相互切替中も退避状態を維持し、閉じた瞬間に本物の `FocusPaneHost` を復帰させる。
  - **復帰導線**: 右上 `🔌` / `⚙️` トグル、`⌘J` / `⌘,`、カード `[✕]`、`Esc`、奥のステージ外周余白クリック、左 Rail の 5 動詞ステージ押下のいずれでも直前の `Stage` がそのまま手前へ復帰する。

## 5. やってはいけない

- `CURail` の `pathname` とは別に「選択中アイコン index」を二重に持ち、`PL-4`（Route 唯一の SSOT）を破ること。
- 左 L-Peek の「何を出しているか」を `leftPathname` 以外（View の `@State` 等）で持ち、Rail 点灯と L-Peek 中身をずらすこと。
- `Play` ステージ中にメイン画面の `TextField` が firstResponder を握って数字キー `1–8`・矢印・`Tab`・`⌥←/→` のライブショートカットを飲み込むこと。
- `Play` ロックと `Tab` キーボード演奏モード (`playModeOn`) を強制連動させ、外部 MIDI 鍵盤（Keystage / Numa / MiniLab）だけで弾きたい時に Mac キーボードまで音符化してしまうこと。
- Bus → Bus の Output / Send メニューで `BusRoutingGraph` の閉路検査を通さず循環接続を許すこと。
- `MetaFocus` 展開中にライブ `FocusPaneHost` (`NSViewRepresentable`) をマウントしたまま上に SwiftUI カードを重ねて AppKit `NSView` 貫通を起こすこと、または非展開時 (`!isFocused`) に `FocusPane` 上へ透明 overlay を常設して AUv3 WebView 入力を妨げること。

## Status log

- 2026-12-14: Conception 合意に基づき `CUEdgeShell` × 左右 `CURail` 骨格（S5 `PR #84`）、`BottomStageDockView` & `LeftStagePeeksView`（S6 `PR #85`）を実装。
- 2026-12-14: `Meta` モジュール（`MetaFocusModel` / `MetaLayerContainer` / `SettingsMetaView`、`PR #86`）と外周 `margin` (`0〜32 pt`) + `window.kdl` 移行（`PR #87`）を実装。
- 2026-12-15: 上部 3 レンズ × 左 4 タブの 2 軸を廃止し、左 `CURail` を **`Compose / Play / Mix / Edit / Produce` の 5 動詞 1 軸** に一本化（`1 = B`）するとともに、旧 `Studio`（結線・3D 機材机）を **`Meta Focus` 第 2 サーフェス (`🔌` / `⌘J`)** へ昇格（`2 = 1`、`mem_1Ci285K7dtwxvvjPUQrbcq`）。
- 2026-12-15: `設定 > 外観 > キーボードショートカットを表示する` トグル（`window.kdl` `show-keyboard-shortcuts`、既定 ON）と、枠線・背景なしのシルク刻印 `ShortcutHint`（地側モノスペース刻印）をショートカット付き UI 一式へ統一実装（`mem_1Ci285Y9U8acNWe52b7PFF`）。
- 2026-12-21: 左 Rail 上段 5 動詞にも L-Peek を持たせ、全 Rail アイコンを VP 方式（クリックで自分の L-Peek を開き、再クリックで畳む）に統一。5 ステージ専用目次ナビと `upEdge` ステージ名ピル、`window.kdl` `left-target` を追加（§2.1、`mem_1CiDToyLhdxBghHR99uxqd`）。
- 2026-12-28: `Produce` ステージ中央にマルチトラック波形デッキ（`ProduceStemDeckView` & 内蔵ステム音源 `Lady Tape`、[design/24](24-produce-stem-deck.md)）を導入し、パート別録音の一括配置・サンプル同期再生・Air 頭合わせ・その場でのヴォリューム調整に対応（`mem_1CiSW2faGLtUneqfUTJT5x`）。
- 2026-12-30: `Produce` トランスポートを `upEdge` (`GlobalStageBarView`) に一本化（`Space` 再生/一時停止トグル・先頭/Loop頭戻し・時刻・Loop）し、右 Rail 先頭を「ストリップ」から **`インスペクタ` (`Inspector`)** へ改名のうえ「土台＝トラック層 ＋ 上層＝チャンネルセクション（`0.0 dB` Volume・真ん中 `C` の `PanRotaryKnob`・インサート FX・Send/Output）＋ 折りたたみ `ノブ割当`」構造に刷新（`mem_1CiWJxqxxhpNczrJwEixWU`）。
