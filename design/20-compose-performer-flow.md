# 20. Compose 演者コンテナ Node Flow × 職人直交配線 `FlowCableRouter` × 下段 FocusGroup

> **Status**: Implemented（Step 2 + 4 パート束ね × FIELD 合流。実機での視覚体験・ノブ連動・検聴は実機確認待ち）
> **Related**: [design 17](17-plugin-stack-and-bus.md)、[design 18](18-shin-main-window.md)、[design 19](19-signal-probe-and-cue.md)、Creo Action `mem_1CiBaMXghJvwMPw4sFv6Qc`、決定 `mem_1CiBaGpJBeVLzyFGfeKGPG`、図面 `mem_1CiBYtK7mrRWm8KReK9ZnS`、4 パート束ね `mem_1CiCXg58D7Hu5SnMr6tEDh`（裁定 `mem_1CiCXQBCda1Bm4EcTt3V2a`）
> **対象**: `ladyland/Sources/Ladyland/Compose/`（`ComposeFlowLayoutMath` / `FlowCableRouter` / `ComposeFocusCustody` / 7 View）、`AppState.swift`（custody）、`WindowPlacement.swift`（`window.kdl`）、`SettingsView.swift`（`設定 > 操作画面`）

左レール `Compose` ステージの Center Pane を、**上段 = 4 パート演者コンテナ起点の自動レイヤード Node Flow**（Ladyland の sound と DarkNight の vision が右端の `◈ FIELD` に集まる）、**下段 = ピン留め対応 FocusGroup** に分ける。`Play` / `Produce` の中央は従来の `playStageContent` のまま（Play ロック時の体験は一切変えない）。

```
┌ Compose Center Pane（直角 0pt の区画）────────────────────────────────────────┐
│ 4 パート       ║║  Bus 1–8（DAG 深さ順）║║ ◉ MASTER (top/middle/bottom) ║║ ◈ FIELD   │
│ [Guitar 1 · Guitar Rig]──────────────────┘  │ 🎥 vision.camera (DarkNight) ─┤ #studio   │
│ [Bass 2 · Madrid]────────[BUS 1 · Space]────┘ 💡 vision.light  (DarkNight) ─┘ GTR/BASS/ │
│ [Drums 5 · Recife]──────────────────────────┘                               DRUM/KBD  │
│ [Kbd ▾ 28 [T1 Salzburg][● T24 Dublin]… + Track]                                       │
│  [Dublin  Part▸ +MIDI FX +音源 +Audio FX   → Bus 1  Send  M S]                         │
│  [▶P]→[Arp]→[Dublin +Z]→[Comp]─────── 束ね: Kbd → Master / → Bus 1 の 2 本だけ          │
├───────────── 拍で脈打つ水平スプリッタ（0pt 折りたたみ可）──────────────────────┤
│ [Focus] 📌 Kbd·Serum 2 │ 📌 B1·VintageVerb │ ◉ Kbd·Comp [📌]      [別窓] [畳む] │
│ FocusPaneNodeView（AU GUI。直角 0pt のホスト枠）                                │
└────────────────────────────────────────────────────────────────────────────────┘
```

## 1. 空間と角の規律

| 種別 | 角 | 例 |
|---|---|---|
| **区画**（構造ペイン・外枠・上下分割面・スプリッタ・タブバー外帯・AU ホスト枠・キャンバス背景・ダクト） | 直角 `0pt`（`Rectangle` / `radiusNone`） | `ComposeStageView`、`FocusGroupView`、`FocusPaneNodeView(cornerRadius: 0)` |
| **アイテム個体**（クリックできるもの） | 同心角丸（`radiusM` / `radiusS` / `radiusXs`） | 4 パートコンテナ、トラックピル、モジュールカード、`[▶P]`、Bus、MASTER、Vision ピアカード、FIELD SSOT カード、Probe、Cue トグル、タブチップ |

- 信号と時間は **左 → 右**。左列 = 4 パートコンテナ、中列 = アクティブ Bus、音出口列 = `MASTER` + DarkNight の Vision 2 枚、最右列 = `◈ FIELD`。
- 自由配置（手動ドラッグ座標）は持たない。**同じ入力からは常に同じ絵**（`ComposeFlowLayoutMath.layout` は純関数）。
- 物理ノブの割当があるモジュールは**常時** `+Z`（`zElevation = 1.0`）— サーフェス明度差・上端リム光・落ち影・重なり順だけで表す。ノブを回している間は固定ベゼル内のミニノブバーと値ピルだけが点灯し、**カードの幅・高さ・位置は 0.0pt も動かない**（scale = 1.0）。

## 2. `ComposeFlowLayoutMath` — 純粋レイアウト

入力 `ComposeFlowInput`（4 パート・Bus 1–8・選択パート・出口アンカー・ノブ割当）→ 出力 `ComposeFlowLayout`（カード矩形・ポート・直交ケーブル・ダクト・Probe 点）。

### 2.1 何を出すか

- **4 パートコンテナ**（常に `Guitar` / `Bass` / `Drums` / `Kbd` の 4 つ、上から順）: 所属トラックは、音源または FX を搭載済み・カスタム名付き・または選択中の `InstrumentSlot`（`0..<64`）と Drum（index 64）を `effectivePart` で振り分けたもの（design/07 §3）。`ComposeFlowLayoutMath.bundleParts` が束ねる。
- **束ね**: パート内の所属トラックの出力先（`.master` / `.bus(i)`）と Aux Send 先を**パート単位のユニーク集合**にして配線する。Kbd 30 本のうち 29 本が Master・1 本が Bus 1 なら、Kbd から出るケーブルは 2 本だけ。
- **選択パート**だけ展開する（既定は鍵盤の演奏対象トラックのパート。空パートを開いたときだけ Compose が上書きを覚える）。見出し 2 行 — ① パート名 ▾・voices・所属トラックの切替ピル帯（クリックで `appState.select`、Drum 席 64 は Compose が覚える）・`+ Track`（`appState.addTrack(in:)` = 空き席にパートを明示指定して選択）、② 選択トラックの操作バー（パート移動 / + MIDI FX / 音源の追加・差替 / + Audio FX / 出力先 / Send / M・S / ピーク）— の下に、選択トラックの `[▶P]` → `[MIDI FX 0..M]` → `[Instrument]` → `[Audio FX 0..K]` を直列に置く。空パートはモジュール行の代わりに「+ このパートにトラックを追加」。非選択は 1 行のカプセル（アクセント・パート名・voices・代表音源名・パート一括 Mute・ピーク）。
- **Bus**: 演者（または上流 Bus）から Output / Aux Send を受けている、FX を 1 つ以上積んでいる、選択中 — のいずれかと、そこから流れ込む下流 Bus。Bus → Bus は **DAG 深さ順の副列**に分ける（列 1..k）。選択中かつ FX ありの Bus はモジュールを展開表示。
- **`MASTER`**: 縦位置は `ComposeDestinationAnchor`（`top` / `middle`［既定］/ `bottom`）。`top` = 上端、`bottom` = 内容（パート・Bus）の下端揃え、`middle` = その中間（8pt 格子）。
- **Vision（DarkNight）**: `🎥 vision.camera` / `💡 vision.light` の 2 枚を MASTER と同じ列、MASTER の真下に重ならず積む。
- **`◈ FIELD`**: 最右列。MASTER〜Vision の縦の中心に寄せる。MASTER からの Sound 合流ハーネス（実線、出口 Probe `masterOutput` はこの線上）と Vision ハーネス（長破線）が最終ダクトで合流する。カードはアドレス・4 段階スコープバッジ・接続ランプ・4 ステムのミニレベル・BPM / Playing・CAM / LIGHT 受信・最新 `.cue`・クイック Cue（Drop / Build / Break / Pulse）を持ち、値はすべて `FieldLink.ssot`（Field 上の値）から読む。

### 2.2 縦位置の決め方

1. 列 0（4 パート）は上から順に積む。
2. Bus 列はカードを**上流カード中心の重心順**に並べ、各カードを重心の高さへ寄せる（前のカードとは重ねない）。縦移動が短くなり、交差が生まれにくい。
3. **迂回路（bypass corridor）**: 列をまたぐケーブル（Bus 素通しの Master 直結、深い Bus への直行）は、Bus カードの無い Y 帯（上端・隙間・下端）のうち**出発カードに最も近い帯**にトラックを差し込み、その帯より下の Bus を押し下げる。迂回ケーブルは Bus カードと決して衝突しない。
4. **8pt 格子の 3 系列**: カード原点・高さは 8 の倍数。出力ポートは格子 +0、入力ポートは +4、迂回トラックは +6。別のケーブルの水平線分が同じ Y で重なって走らない。

### 2.3 ポート整列（トポロジカル・ポート整列）

- **入力ポート**（カード左端）は、着地先手前のダクトへ**進入する Y**（直行 = 出発ポート Y、迂回 = トラック Y）の昇順。ダクトに入る前のねじれを根絶する。
- **出力ポート**（カード右端）は、ケーブルが**向かう Y**（迂回 = 差し込んだ帯、直行 = 着地先カード中心）の昇順。同じ着地先ならメイン出力が先、Aux Send が後。

## 3. `FlowCableRouter` — データセンター職人の直交ハーネス

- **斜め線・自由 Bezier は描かない**。水平引き出し → 半径 6pt の円弧ベンド（`CGPath.addArc(tangent1End:tangent2End:radius:)`）→ 縦レーン → 円弧 → 水平挿入。短い区間では半径を区間の半分まで縮める。
- **レーン割当（nested-bracket `(( ))` + Left-Edge）**: ダクトごとに、曲がるケーブルを「下りが先（入口 Y が下ほど左）・上りが後（入口 Y が上ほど左）」の全順序で並べ、Y 区間が重なる既設ケーブルの最大レーン + 1 を与える。重ならないケーブルはレーンを再利用してダクトを細く保つ。レーンピッチ 6pt、ダクト左右の余白 12pt。
- **信号種別**: メイン Audio = 実線、Aux Send = 控えめな破線、コンテナ内 MIDI（Pattern / MIDI FX → Inst）= リズムドット、DarkNight → FIELD の Vision = 長破線。
- **Probe 点**: 各エッジは Step 1 の `SignalProbePoint` と 1:1（Aux Send・Bus 入口は観測点を持たない）。クリックで `signalProbe.select(_:)`。Probe 中の 1 本だけが点灯する。

| エッジ | 観測点 |
|---|---|
| `[▶P]` → 最初の MIDI FX / 音源 | `trackMIDIInput` |
| MIDI FX → 次の MIDI FX | `trackMIDIFXOutput(node)` |
| 最後の MIDI FX → 音源 | `trackInstrumentMIDIInput` |
| 音源 → 次 / 出口 | `trackInstrumentOutput` |
| Audio FX → 次 / 出口 | `trackAudioFXOutput(node)` |
| パート代表出力ケーブル（選択トラックの出力先と一致する 1 本だけ） | `trackPostFader`（選択パートは選択トラック、非選択パートは代表トラック） |
| Bus FX → 次 / 出口 | `busAudioFXOutput(bus, node)` |
| Bus のメイン出力ケーブル | `busPostFader` |
| MASTER の FX チップ ● / MASTER → FIELD 線上の出口点 | `masterAudioFXOutput(node)` / `masterOutput` |

### 3.1 幾何不変条件（`ComposeFlowValidationTests` が機械検証）

10 の DAG（全員直結 / Bus 合流 + 素通し / Aux Send 併用 / Bus → Bus 2 段 / 交差を誘う逆向き fan / 空 / Bus 8 段直列 / 実機 36 トラック相当 / 65 トラック / 不正データ）× アンカー 3 値 × 選択パート（4 パート + 未選択）の全組み合わせで（すべて MASTER + vision.camera + vision.light → FIELD の合流を含む）:

1. **カード非重複**: 兄弟カードの bounding box の交差面積 = 0（子は親の内側に完全に収まる）。
2. **ダクト内のねじれ交差 0**: 同一ダクト内の同方向ケーブル同士は交差しない。唯一の例外は**入れ子反転**（同方向で入口と出口の上下が逆転した 2 本 `a1 < b1 < b2 < a2`）— 位相的に避けられない 1 交差で、`FlowCableRouter.isForcedCrossing` で判定する。入れ子反転は「Bus への合流が上下に入り組む（interleaved fan-in）」DAG でしか生じず、それ以外の DAG では交差そのものが 0 であることも検証する。
3. **平行クリアランス**: 同一ダクト内で Y 区間が重なる任意の 2 本の垂直線分は `abs(x1 - x2) >= 6.0 - 1e-4`。
4. **寸法不変**: `zElevation`（0.0 ⇄ 1.0）・ノブ操作状態を変えても、全カードの幅・高さ・位置の変化は厳密に 0.0pt、配線も同一。

補助: 外部ケーブルはどのカードの内部も通らない／全線分が水平・垂直／同一 Y で重なって走る水平線分なし／入力ポートは上流 Y 昇順／Probe 点は自分の線上で重複なし／決定論。

## 4. 8 つの View

| View | 役割 |
|---|---|
| `ComposeStageView` | 直角外枠。上段 Node Flow（Map）と下段 FocusGroup を水平スプリッタで分割（ドラッグ中は `playbackBPM` で拍パルス、離したとき比率を保存、スプリッタの `▲ / ▼` または下段タブバーの `Map` / `畳む` で上下それぞれ排他的に 0pt 折りたたみ） |
| `PerformerFlowCanvasView` | 入力の組み立て（AppState → 純粋入力）。**全ケーブル・ポート・Probe 点は背景の単一 `Canvas` 1 枚**、その上に角丸カードを座標配置（縦横スクロール）。展開・アンカー変更は `LadylandRhythm.interaction` |
| `PerformerContainerCardView` | 4 パートのカプセル ⇄ 展開コンテナ（見出し 2 行: トラック切替ピル帯 `TrackSwitchPill` + `+ Track` / 選択トラックの操作バー `TrackOperationsBar`）。`[▶P]`（`PatternSeedPillView`）とパートピーク `PartPeakMeter` も同ファイル |
| `FlowModuleCardView` | サイズ固定のモジュールカード。種別アクセント・Bypass・ピン・常時 `+Z`・ベゼル内ミニノブバー / 値ピル。シングルクリック = `focus`、ダブルクリック / ピン = `pin` |
| `DestinationNodeCardView` | MASTER（FX チェーン・`StripPeakHoldBadge`・出力デバイス名）。Bus カード `BusNodeCardView` も同ファイル |
| `FieldConfluenceCardsView` | DarkNight の Vision ピアカード `VisionPeerCardView` と `◈ FIELD` SSOT カード `FieldSSOTCardView` |
| `EdgeSignalProbeCardView` | `signalProbe` に束縛された**高々 1 個**のポップオーバー。Audio = L/R オシロ、MIDI = ノート粒。`🎧 Cue` トグル・出力先バッジ（`In-Place` / `Out 3–4` / デバイス名）・`.unavailable`・Play ロック / 録音中ガード |
| `FocusGroupView` | `CUPinnableTabBar`（帯は直角、チップは角丸）＋ 既存 `FocusPaneNodeView`（直角ホスト枠）。trailing に Map 開閉・別窓・畳む |

## 5. `設定 > 操作画面`（Style 属性）と `window.kdl`

- `SettingsTab.workspace`（EN `Workspace` / JA `操作画面` / DE `Arbeitsbereich`）。`Style` セクションの第 1 属性が **Compose 音の出口位置**（上端 / 中段（既定）/ 下端）。
- `window.kdl`（マシン固有）。未知値・欠落・壊れた UUID は捨てて読み続ける（fail-open）。既定値は書かない。

```kdl
window mode="fullscreen" workspace-tab="compose" {
    style compose-destination="top"           // 省略 = middle
    compose split=0.58 map-collapsed=#true {    // 上段の高さ比率（0.2〜0.85）/ 上段または下段（focus-collapsed）の排他 0pt 折りたたみ
        focus-tabs active="…uuid…" preview="…uuid…" {
            pin "…uuid…"                          // ピン留め（PluginNode.id）
            pin "drum-orbits:64"                  // Drum Pad Orbits（design/21 §6）
        }
    }
}
```

## 6. FocusGroup の custody（AU ViewController は 1 個体につき 1 つ）

`AppState.activeFocusedPluginNode()` と MetaFocus 退避用の `currentFocusedPluginNode` は、同じ `ComposeFocusCustody.resolve` を通る:

| 条件 | 貸すノード |
|---|---|
| `workspaceTab == .compose` かつ下段展開中かつ `composeFocusTabState.activeID` がラック内の生存ノード（Track / Drum / Bus / Master） | **その activeID のノード**（`rack.selected` は変えない） |
| `.compose` だがタブ無し・死んだノード・折りたたみ中 | **何も借りない**（別窓エディタが custody を保つ） |
| `.compose` でアクティブが `.drumOrbits`（SwiftUI ネイティブの面。design/21 §6） | **何も借りない** |
| それ以外のステージ | 従来どおり（Master / 選択 Bus / 選択 Track のフォーカスノード） |

- 貸出・返却は従来の `PluginEditorWindows.borrowFocusPaneView` / `reclaimFocusPaneView`（0ms）。ステージ切替（`workspaceTab` の変化）とタブ操作のたびに `refreshFocusPane` で付け替える。
- Compose 上での明示的な席クリック（左 L-Peek `パート & トラック`・上段 `TrackSwitchPill`・折りたたみパートカプセル・`Bus` カード）は `selectTrackInCompose` / `selectBusInCompose` を通り、ピン留めタブを保ったままその席の `focusedNode` を下段プレビュー枠に映す（下段が畳まれていれば開き、空トラックを選んだときは前の未ピンプレビューを閉じる。物理面からの `select(_:)` や下段タブのクリックは互いを奪わない）。
- タブは `ComposeFocusTabID`（`.plugin(UUID)` / `.drumOrbits(trackIndex:)`）。AU を貸すのは `.plugin` だけ。
- タブの掃除（`prune(keeping:)`）はプラグイン削除・音源差替・起動時の復元完了・スナップショット適用・スターターセットの節目で行う。**復元が終わるまで掃除しない**（途中のラックで全タブを消さない）。

## 7. やってはいけない

- ❌ ノードの自由ドラッグ配置・手動ベジェ結線エディタを作る（Non-goal 1 — 自動レイアウト + 職人配線が仕様）
- ❌ 左列にトラックを 1 本 = 1 行で並べ直す（4 パート束ねが裁定。トラックはパート内のピル帯で切り替える）
- ❌ 浮上やノブ操作でカードを拡大・縮小する（scale = 1.0。テストが 0.0pt を検証）
- ❌ 斜め線・Bezier でケーブルを描く
- ❌ 未 Probe のエッジに波形を常時描く、Probe のために `installTap` を足す（Non-goal 4 — Step 1 の単一オンデマンド契約）
- ❌ Compose 下段の操作で `rack.selected`（鍵盤の演奏対象）を書き換える
- ❌ `.play` / `.mix` / `.edit` / `.produce` の中央・ロック挙動を変える（Non-goal 3）
- ❌ Audio FX 搭載 Track / Bus のフェーダーが実音に効かない既知の問題（Spark `mem_1CiBdUFzApEqRBQ179XVPP`）をこの層で回避する（Non-goal 2 — 別 PR）

## 8. 実機確認待ち

- 展開トランジション・アンカー切替の拍同期の体感、ダクトの見え方（ケーブル本数が多いセット）
- ROTO / Keystage のページ切替で `+Z` が追従すること、ノブ回転中の値ピル点灯
- 下段にピン留めした Bus / Master の AU GUI を、鍵盤で別 Track を弾きながら操作できること
- Probe ポップオーバーの波形・MIDI 粒・3 モード Cue の聴こえ方
- 実機 36 トラックでの 4 パート推論の当たり具合（外れたトラックは操作バーの「パート ▸」で移す）、FIELD カードの 4 ステム / Vision 受信表示が DarkNight・lnx と一致すること
