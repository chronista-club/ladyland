# 18. シン・Main Window（CreoUI Swift Principal Layout × 5 動詞左レール × Meta Focus 2 面）

> **Status**: Implemented
> **Related**: [design 06](06-ladyland-app.md)、[design 11](11-xtouch-surface.md)、[design 17](17-plugin-stack-and-bus.md)、[guide](../docs/guide/plugin-stack-and-bus.md)、4兄弟共有骨格裁定 `mem_1ChzaEt6HkJdF7Zik1JyNT`、Epic Thread `mem_1ChzaGGqJ6BHEJSkD9UjrM`、`mem_1ChzXhBNELcyw3j3pKRCM7`（S5）、`mem_1ChzXhMaeBDEY7Geg9ZjKD`（S6）、`mem_1Ci19PKAURdVA6WDue6DWB`（Meta Focus）、`mem_1Ci1D1hVWYZKt5yeYFYC8g`（Meta Margin & `window.kdl`）、`mem_1Ci285K7dtwxvvjPUQrbcq`（5動詞左レール一本化 & `Studio` Meta Focus 昇格）
> **対象**: `ladyland/Sources/Ladyland/Meta/` (`MetaFocusModel.swift`, `MetaLayerContainer.swift`, `StudioMetaView.swift`, `SettingsMetaView.swift`), `ShinMainWindowModel.swift`, `GlobalStageBarView.swift`, `LeftStagePeeksView.swift`, `BottomStageDockView.swift`, `BusMasterChainBarView.swift`, `BusEditView.swift`, `PluginChainBarView.swift`, `FocusPane.swift`, `XTouchSurfaceView.swift`, `TrackEditView.swift`, `ContentView.swift`, `WindowPlacement.swift`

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
| **`Play`** | 本番ライブ演奏 | 左右 Peek 自動折りたたみ（`center` 最大化）、`downEdge` = `Tiles Deck` | **誤操作ロック (`isPerformanceLocked == true`)**: `upEdge` に `Locked` バッジを表示し、プラグイン追加・削除・入替・Output 再配線・スターターセット置換をロック。メイン画面内 `TextField` のフォーカス奪取を遮断し、音量・Pan・Mute/Solo・Bypass・マクロノブ・`Esc` Panic を即応させる。Mac キーボード演奏（`Tab` Play Mode）は独立トグルのまま維持 |
| **`Mix`** | フルミキサー | 左右 Peek 閉じ（ワイド表示）、`downEdge` = `Tiles Deck` | `XTouchSurfaceView`（`Tracks T1–T64 ⇄ Buses B1–B8` 1-tap 切替 + 常設右端 `MASTER`）を中央いっぱいに展開 |
| **`Edit`** | パターン・構成編集 | 左右 Peek 閉じ（ワイド表示）、`downEdge` = `Tiles Deck` | `StoryPatternView`（旧 `Story`、永続ファイルは `story.kdl` を維持）のパターン・クリップ・テイク編集 |
| **`Produce`** | 録音・マスタリング仕上げ | 右 Peek 開（`/strip`）、`downEdge` = `Mini Mixer & Sends Dock` | **Master WAV Bounce (`MasterAudioRecorder`)** 録音開始/停止・フォーマット選択（24-bit PCM / 32-bit Float）、全ストリップ Peak Hold / Clip ラッチ確認と一括リセット、Bus / Master FX 追い込み、`.lldata` スナップショット確定 |

- **姿勢の独立記憶と `window.kdl` 後方互換マイグレーション**: 各ステージ滞在中に開閉した左 Peek・右 Peek・`downEdge` モードは `ShinStageShellState.postures[stage]` に記憶され、`window.kdl` へ自動保存される。旧 `window.json` / `window.kdl` の `"mixer" -> .mix`・`"story" -> .edit`・`"studio" -> .compose`、および旧 `stage-lens`（`compose / perform / produce`）付き設定もデータ消失なく自動読み替えされる。

## 3. Track / Bus 1–8 / Master 横断のシリアルチェーン & Mix 操作

- **`Compose` / `Play` / `Produce` ステージ**:
  - 上部ストリップ切替バーから **選択 Track (`T1–T64`)**・**Bus (`Bus 1–8`)**・**`Master`** のいずれにもフォーカスでき、それぞれの直列プラグインスタックと AU プラグイン GUI（`FocusPane`）を画面中央で直接操作できる。
- **`Mix` ステージ (`XTouchSurfaceView`)**:
  - 実機 X-Touch の `BUSES` ボタン (`0x43`) と双方向同期する **`Tracks (T1–T64) ⇄ Buses (B1–B8)` 1-tap トグル** と常設右端 **`MASTER`** を備える。
  - 各ストリップから Inserts（Bypass / 画面表示 / 前後挿入 / 削除）、Post-Fader Aux Sends（Bus 間は `rack.canRouteBusSend` で閉路先を自動無効化）、Output 先（`rack.canRouteBusOutput` 閉路防止）、および Peak Hold / Clip バッジリセットを操作できる。
- **右 Inspector (`/strip`)**:
  - `rack.activeStrip`（および Master フォーカス）に連動して `TrackEditPanel` / `BusEditPanel` / `MasterEditPanel` を自動切替する。`BusEditPanel` も `InstMatrix` を内蔵し、Bus 上の複数 Audio FX パラメータを ROTO / Keystage 64 席へ横断割り当てできる。

## 4. `Meta` モジュール（`MetaLayer` × `MetaFocus` — `Studio` + `Settings` 2 サーフェス）

- **構造とピント遷移（`2 = 1` 裁定）**:
  - 4辺の額縁（`upEdge` / `leftEdge` / `rightEdge` / `downEdge`）と音声・メーターを動かさず、`center` の現在の `Stage`（`Compose` / `Play` / `Mix` / `Edit` / `Produce`）を Z 軸奥（`Z = -1`: `scale 0.935` + 浅い被写界深度ブラー + 減光）へ退かせ、手前（`Z = +1`）の **`MetaLayer`** へピントを移す体験を **`MetaFocus`** と呼ぶ。
  - 「制作の動詞」ではなく「機材・環境のメタ視点」である旧 `Studio`（Jack 結線図 + 3D 機材机 `JackBoardView`）を **`StudioMetaView`**（`upEdge` 右上 `🔌` ボタン / `⌘J`、別ウィンドウ切り離しボタン付き）として第 2 サーフェスへ昇格し、**`SettingsMetaView`**（右上 `⚙️` ボタン / `⌘,`）と並べてどのステージからでも即座に呼び出し・相互切替・直前ステージ復帰できる構造とする。
  - **外周 `margin` パラメータ（`0〜32 pt`、既定 `8 pt`）**: `MetaLayerContainer` は固定最大幅キャップを持たず、`center` 領域全体に対して外周 `margin`（1pt 刻み `0...32 pt`、既定 `8 pt`）だけ内側に控えて展開する。`Settings > ウィンドウ` タブ内のスライダーに一本化してリアルタイム伸縮・`window.kdl` 保存を行う。
  - **AU `NSView` 貫通防止**: `MetaFocus` 展開の瞬間に `focusPaneView` から静止画スナップショット（`PluginThumbnailStore.isBlank` による Metal 黒画面フォールバックつき）を採取して `FocusPaneMode.recededForMetaFocus` へ切り替え、`Studio` ⇄ `Settings` の相互切替中も退避状態を維持し、閉じた瞬間に本物の `FocusPaneHost` を復帰させる。
  - **復帰導線**: 右上 `🔌` / `⚙️` トグル、`⌘J` / `⌘,`、カード `[✕]`、`Esc`、奥のステージ外周余白クリック、左 Rail の 5 動詞ステージ押下のいずれでも直前の `Stage` がそのまま手前へ復帰する。

## 5. やってはいけない

- `CURail` の `pathname` とは別に「選択中アイコン index」を二重に持ち、`PL-4`（Route 唯一の SSOT）を破ること。
- `Play` ステージ中にメイン画面の `TextField` が firstResponder を握って数字キー `1–8`・矢印・`Tab`・`⌥←/→` のライブショートカットを飲み込むこと。
- `Play` ロックと `Tab` キーボード演奏モード (`playModeOn`) を強制連動させ、外部 MIDI 鍵盤（Keystage / Numa / MiniLab）だけで弾きたい時に Mac キーボードまで音符化してしまうこと。
- Bus → Bus の Output / Send メニューで `BusRoutingGraph` の閉路検査を通さず循環接続を許すこと。
- `MetaFocus` 展開中にライブ `FocusPaneHost` (`NSViewRepresentable`) をマウントしたまま上に SwiftUI カードを重ねて AppKit `NSView` 貫通を起こすこと、または非展開時 (`!isFocused`) に `FocusPane` 上へ透明 overlay を常設して AUv3 WebView 入力を妨げること。

## Status log

- 2026-12-14: Conception 合意に基づき `CUEdgeShell` × 左右 `CURail` 骨格（S5 `PR #84`）、`BottomStageDockView` & `LeftStagePeeksView`（S6 `PR #85`）を実装。
- 2026-12-14: `Meta` モジュール（`MetaFocusModel` / `MetaLayerContainer` / `SettingsMetaView`、`PR #86`）と外周 `margin` (`0〜32 pt`) + `window.kdl` 移行（`PR #87`）を実装。
- 2026-12-15: 上部 3 レンズ × 左 4 タブの 2 軸を廃止し、左 `CURail` を **`Compose / Play / Mix / Edit / Produce` の 5 動詞 1 軸** に一本化（`1 = B`）するとともに、旧 `Studio`（結線・3D 機材机）を **`Meta Focus` 第 2 サーフェス (`🔌` / `⌘J`)** へ昇格（`2 = 1`、`mem_1Ci285K7dtwxvvjPUQrbcq`）。
- 2026-12-15: `設定 > 外観 > キーボードショートカットを表示する` トグル（`window.kdl` `show-keyboard-shortcuts`、既定 ON）と、枠線・背景なしのシルク刻印 `ShortcutHint`（地側モノスペース刻印）をショートカット付き UI 一式へ統一実装（`mem_1Ci285Y9U8acNWe52b7PFF`）。
