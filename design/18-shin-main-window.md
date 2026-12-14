# 18. シン・Main Window（CreoUI Swift Principal Layout × 3 時間視点レンズ）

> **Status**: Implemented
> **Related**: [design 06](06-ladyland-app.md)、[design 11](11-xtouch-surface.md)、[design 17](17-plugin-stack-and-bus.md)、[guide](../docs/guide/plugin-stack-and-bus.md)、4兄弟共有骨格裁定 `mem_1ChzaEt6HkJdF7Zik1JyNT`、Epic Thread `mem_1ChzaGGqJ6BHEJSkD9UjrM`、`mem_1ChzXhBNELcyw3j3pKRCM7`（S5）、`mem_1ChzXhMaeBDEY7Geg9ZjKD`（S6）、`mem_1Ci19PKAURdVA6WDue6DWB`（Meta Focus）、`mem_1Ci1D1hVWYZKt5yeYFYC8g`（Meta Margin & `window.kdl`）
> **対象**: `ladyland/Sources/Ladyland/Meta/` (`MetaFocusModel.swift`, `MetaLayerContainer.swift`, `SettingsMetaView.swift`), `ShinMainWindowModel.swift`, `GlobalStageBarView.swift`, `LeftStagePeeksView.swift`, `BottomStageDockView.swift`, `BusMasterChainBarView.swift`, `BusEditView.swift`, `PluginChainBarView.swift`, `FocusPane.swift`, `XTouchSurfaceView.swift`, `TrackEditView.swift`, `ContentView.swift`, `WindowPlacement.swift`

`Ladyland` のメイン画面を SwiftUI + AppKit Native × `CreoUI`（`creo-ui/packages/swift`）の **Principal Layout (`CUEdgeShell` + 左右 `CURail`)** と、4兄弟（`Ladyland` / `DarkNight` / `FloorBurst` / `lnx`）共有の **3 時間視点レンズ (`CUStageLens`: `Compose → Perform → Produce`)** の上に再構築する。

## 1. 空間骨格（Edge Ring + 左右 Rail System）

```mermaid
flowchart TB
    UP["upEdge: GlobalStageBarView<br/>CUStageLensPicker (Compose|Perform|Produce) · Transport (▶ ■ ●) · BPM / Key·Scale / Keep · WAV Bounce REC · Tab Play · Gear Pills"]
    subgraph MID["Middle Stage Row"]
        direction LR
        LEFT["leftEdge: CURail (.leftEdge)<br/>Stage: /play /mixer /story /studio<br/>Peek: /catalog /drafts"]
        CENTER["center: MainStageView<br/>Play (Track/Bus/Master Chain + FocusPane AU NSView)<br/>Mixer (Tracks T1-64 ⇄ Buses B1-8 + Master)<br/>Story · Studio (Jack / 3D Desk)"]
        RIGHT["rightEdge: Splitter + CURail (.rightEdge)<br/>[←Peek | Icon列]<br/>/strip (Track/Bus/Master + InstMatrix) /roto /keystage /lpd8 · bottom: /log"]
    end
    DOWN["downEdge (center span, 3-mode)<br/>Tiles Deck ⇄ Mini Mixer & Sends Dock ⇄ Collapsed (0pt)"]
    UP --> MID --> DOWN
```

- **位置語彙 SSOT (`PL-2`)**: 「sidebar」等の語を廃し、`upEdge` / `leftEdge` / `center` / `rightEdge` / `downEdge` の位置で呼ぶ。
- **Route SSOT (`PL-4`)**: ルーターを持たない macOS ネイティブアプリとして、状態を pseudo-route（`/play`, `/catalog`, `/strip`, `/log` 等）へ単射し、`CreoUI.selectRailId(pathname:registry:)` で選択中アイコンと Peek 展開を一意に導出する。
- **ネイティブ AU ホスティング維持**: `center` の `FocusPaneContainerView` (`NSViewRepresentable`) はサードパーティ AudioUnit の `NSView`（および out-of-process XPC RemoteView）を WebView 障壁ゼロで直接抱える。既存の `PaneWindows` / `PluginEditorWindows` 切り離しと `EditorOverlay` (`⌘E`) もそのまま継承する。

## 2. 3 時間視点レンズ（`Compose → Perform → Produce`）

「同じデータ・同じ楽器群を、制作の時間軸 (`pre → now → post`) に応じて異なる姿勢で見る」UX を `CUStageLens` で表現する。

| レンズ | 時間軸 | 既定の空間姿勢（レンズごとに独立記憶・復元） | 操作ガード・専用導線 |
|---|---|---|---|
| **`Compose`** | `pre`（仕込み） | 右 Peek 開（`/strip`: Track/Bus & `InstMatrix`）、`downEdge` = `Tiles Deck` | 全編集解放（`+ MIDI FX` / `+ Instrument` / `+ Audio FX`、順序入替、削除、Output / Aux Send 配線、`TextField` 命名） |
| **`Perform`** | `now`（本番演奏） | 左右 Peek 自動折りたたみ（`center` 最大化）、`downEdge` = `Tiles Deck` | **誤操作ロック (`isPerformanceLocked == true`)**: プラグイン追加・削除・入替・Output 再配線を隠し、メイン画面内 `TextField` のフォーカス奪取を無効化。音量・Pan・Mute/Solo・Bypass・マクロノブ・`Esc` Panic は即応。Mac キーボード演奏（`Tab` Play Mode）は独立トグルのまま維持 |
| **`Produce`** | `post`（録音・仕上げ） | 右 Peek 開（`/strip`）、`downEdge` = `Mini Mixer & Sends Dock` | **Master WAV Bounce (`MasterAudioRecorder`)** 録音開始/停止・フォーマット選択（24-bit PCM / 32-bit Float）、全ストリップ Peak Hold / Clip ラッチ確認と一括リセット、Bus / Master FX 追い込み、`lldata` スナップショット確定 |

- **姿勢の独立記憶と `window.kdl` 永続化（旧 `window.json` 自動移行）**: ユーザーが各レンズ滞在中に開閉した左 Peek・右 Peek・`downEdge` モードは `ShinStageShellState.postures[lens]` に記憶され、`WindowPreferences` の `stageLens` / `stagePostures` / `leftPeekWidth` / `assignSidebarWidth` / `metaFocusMargin` として `window.kdl`（`KDLMini` KDL 2.0 形式、`window.kdl` 未作成時は同階層の旧 `window.json` から自動フォールバック読み込み）へ自動保存・次回起動時に復元される。

## 3. Track / Bus 1–8 / Master 横断のシリアルチェーン & Mixer 操作

- **`Play` ステージ**:
  - 上部ストリップ切替バーから **選択 Track (`T1–T64`)**・**Bus (`Bus 1–8`)**・**`Master`** のいずれにもフォーカスでき、それぞれの直列プラグインスタックと AU プラグイン GUI（`FocusPane`）を画面中央で直接操作できる。
- **`Mixer` ステージ (`XTouchSurfaceView`)**:
  - 実機 X-Touch の `BUSES` ボタン (`0x43`) と双方向同期する **`Tracks (T1–T64) ⇄ Buses (B1–B8)` 1-tap トグル** と常設右端 **`MASTER`** を備える。
  - 各ストリップから Inserts（Bypass / 画面表示 / 前後挿入 / 削除）、Post-Fader Aux Sends（Bus 間は `rack.canRouteBusSend` で閉路先を自動無効化）、Output 先（`rack.canRouteBusOutput` 閉路防止）、および Peak Hold / Clip バッジリセットを操作できる。
- **右 Inspector (`/strip`)**:
  - `rack.activeStrip`（および Master フォーカス）に連動して `TrackEditPanel` / `BusEditPanel` / `MasterEditPanel` を自動切替する。`BusEditPanel` も `InstMatrix` を内蔵し、Bus 上の複数 Audio FX パラメータを ROTO / Keystage 64 席へ横断割り当てできる。

## 4. `Meta` モジュール（`MetaLayer` × `MetaFocus` — Z 軸メタ視点レイヤ）

- **構造とピント遷移**:
  - 4辺の額縁（`upEdge` / `leftEdge` / `rightEdge` / `downEdge`）と音声・メーターを動かさず、`center` の現在の `Stage`（`Play` / `Mixer` / `Story` / `Studio`）を Z 軸奥（`Z = -1`: `scale 0.935` + 浅い被写界深度ブラー + 減光）へ退かせ、手前（`Z = +1`）の **`MetaLayer`** へピントを移す体験を **`MetaFocus`** と呼ぶ。
  - 第 1 号サーフェスとして 2 カラム `CreoUI` 構成の **`SettingsMetaView`** を搭載し、旧別窓 `SettingsWindow` を廃止して 1 ウィンドウ内に一本化する（フルスクリーン中も Space 遷移が起きない）。
  - **外周 `margin` パラメータ（`0〜32 pt`、既定 `8 pt`）**: `MetaLayerContainer` は固定最大幅キャップを持たず、`center` 領域全体に対して外周 `margin`（1pt 刻み `0...32 pt`、既定 `8 pt`）だけ内側に控えて展開する。`margin == 0 pt` では角丸も `0 pt` となって `center` 4辺へ密着し、`1〜32 pt` では奥にボケたステージの細い縁が覗く。同じ設定を 2 か所に置かない原則に従い、`Settings > ウィンドウ` タブ内のスライダーに一本化してリアルタイム伸縮・`window.kdl` 保存を行う。
  - **AU `NSView` 貫通防止**: `MetaFocus` 展開の瞬間に `focusPaneView` から静止画スナップショット（`PluginThumbnailStore.isBlank` による Metal 黒画面フォールバックつき）を採取して `FocusPaneMode.recededForMetaFocus` へ切り替え、閉じた瞬間に本物の `FocusPaneHost` を復帰させる。
  - **復帰導線**: 右上 `⚙️` トグル / `⌘,` / カード `[✕]` / `Esc` / 奥のステージ外周余白クリック / 左 Rail ステージ選択・レンズ切替のいずれでも直前の `Stage` がそのまま手前へ復帰する。
  - **文脈直行オープン**: 出力先警告ピル（`→ .audioOutput`）、ROTO 状態ピル（`→ .midiGear`）、`Produce` スナップショット部分読込（`→ .snapshots`）から該当カテゴリへ直接展開できる。

## 5. やってはいけない

- `CURail` の `pathname` とは別に「選択中アイコン index」を二重に持ち、`PL-4`（Route 唯一の SSOT）を破ること。
- `Perform` レンズ中にメイン画面の `TextField` が firstResponder を握って数字キー `1–8`・矢印・`Tab`・`⌥←/→` のライブショートカットを飲み込むこと。
- `Perform` ロックと `Tab` キーボード演奏モード (`playModeOn`) を強制連動させ、外部 MIDI 鍵盤（Keystage / Numa / MiniLab）だけで弾きたい時に Mac キーボードまで音符化してしまうこと。
- Bus → Bus の Output / Send メニューで `BusRoutingGraph` の閉路検査を通さず循環接続を許すこと。
- `MetaFocus` 展開中にライブ `FocusPaneHost` (`NSViewRepresentable`) をマウントしたまま上に SwiftUI カードを重ねて AppKit `NSView` 貫通を起こすこと、または非展開時 (`!isFocused`) に `FocusPane` 上へ透明 overlay を常設して AUv3 WebView 入力を妨げること。

## Status log

- 2026-12-14: Conception 合意（Q1 ネイティブ `CreoUI`、Q2 `creo-ui/packages/swift` Shells、Q3 `downEdge` 3 モード、3 レンズ `Compose → Perform → Produce`・姿勢独立記憶・`Perform` ロック・`Produce` WAV Bounce 範囲 B）に基づき Draft 作成。
- 2026-12-14: S5 (`PR #84`) で `CUEdgeShell` × 左右 `CURail` 骨格、`GlobalStageBarView`、`PlayStripHeaderBar` / `BusChainBarView` / `MasterChainBarView`、`BusEditPanel` / `MasterEditPanel`、`Perform` ロックを実装。
- 2026-12-14: S6 (`PR #85`) で `BottomStageDockView`（`Tiles Deck` `Tracks ⇄ Buses` 切替・本格 8ch + Master `Mini Mixer & Sends Dock`・`Produce` Finalize Bar）、`LeftStagePeeksView`（AU カタログ検索/種別フィルタ & 直列構成サマリ付き Draft 棚）、`window.json` への全レンズ姿勢・左 Peek 幅の完全永続化、および [操作ガイド](../docs/guide/plugin-stack-and-bus.md) を実装。
- 2026-12-14: `Meta` モジュール（`MetaFocusModel` / `MetaLayerContainer` / `SettingsMetaView`、`mem_1Ci19PKAURdVA6WDue6DWB`）を実装し、Center Z 軸デプス展開の `Meta Focus` 設定コンソールへ一本化（旧 `SettingsWindow` 廃止）。
- 2026-12-14: `MetaLayerContainer` の外周 `margin` を `0〜32 pt`（既定 `8 pt`）でパラメータ化して `Settings > ウィンドウ` タブからライブ調整可能にし、マシン固有画面設定の正本を `window.json` から `window.kdl`（旧 `window.json` 自動フォールバック読み込み付き）へ移行（`mem_1Ci1D1hVWYZKt5yeYFYC8g`）。
