# 21. FGDP-50 Orbit × Finger Sampler 50 — Calm Hardware Orbit と SP-303 ハンズオン・フロー

> **Status**: Implemented（Slice A = Finger Sampler 50、Slice B = Drum Pad Orbits。FGDP-50 実機での打鍵・刻印・ERASE・周期切替は実機確認待ち）
> **Related**: [design 14](14-pattern-story.md)（Story）、[design 16](16-builtin-instruments.md)（Finger Sampler 50 の核）、[design 20](20-compose-performer-flow.md)（Compose 下段 FocusGroup）、[docs/fgdp-50](../docs/fgdp-50/midi-implementation.md)、Blueprint `mem_1CiF7JLK7NsyHCUnp4woMU`（VP Board `43c37806-c4e5-41e5-84db-4368ce0837d0` v3.1 Calm Tone）、Epic `mem_1CiEzzctp3U1b8dHvtSjwq`、Slice B `mem_1CiF7S6oEZWspkEhyvgKro`
> **対象**: `ladyland/Sources/Ladyland/Audio/`（`DrumOrbitModel` / `DrumOrbitController` / `LadyMultiSampler` / `MultiSamplerFlow`）、`Compose/`（`DrumPadOrbitsFocusView` / `FocusGroupView` / `ComposeFocusCustody`）、`MIDI/MIDIInput.swift`（Drum 打鍵の観測口）、`StoryKit`（Drum 席）

YAMAHA FGDP-50 を物理コントローラにして、**音を止めずに**「パッド別周期で円周が回る → 叩いて刻む → `A5` を押しながら叩いて抜く → `A7` で周期を替えてポリリズム → Story へ書き出す」までを一気通貫で回す。

```
 Session / Bounces WAV ─▶ Finger Sampler 50（Chop・Zone Bounce）─▶ FGDP-50 × Drum Pad Orbits ─▶ Produce Master WAV Bounce
        ▲                                                                                              │
        └──────────────────────────────── 再サンプリング循環（~/Music/Ladyland/Bounces）◀───────────────┘
```

## 1. 2 段の出荷

| Slice | 中身 | 主なファイル |
|---|---|---|
| A | 汎用マルチサンプラー `Finger Sampler 50`（`'ldms'`）。C++ 核、26 パッドのスターターキット、SP-303 FLOW / PLAY、Live Chop・Resample・Zone Bounce、FGDP-50 Local Control | design/16 §Finger Sampler 50 |
| B | `◎ Drum Pad Orbits` — Compose 下段のタブ。パッド別独立周期の円周シーケンサー、Overdub / ERASE、`A4–A7` 直結、Story の Drum 席 | 本書 §3–§7 |

## 2. 視覚・UX の拘束（Calm Hardware Orbit）

1. **物理配置と 1:1（公式 PDF 純正 CAD ベクター輪郭）**: 盤面は `FGDP-50`（公式 PDF `fgdp50_ja_om_a0.pdf` p.1 の 26 パッド Bezier 輪郭を `Fgdp50Silhouette` に共通化。`aspectRatio = 1.4492`、同心円扇形のスマイルカーブ。`Drum Pad Orbits` と `Finger Sampler 50` の両方が同じベクター輪郭・面積重心・内接円半径を使う）、`4×4`（36–51、MPC 流で左下 = 36）、`4×2`（LPD8 PROG 1：上段 44–47 / 下段 40–43）。`Right / Left` 反転は下部 18 だけ（`A1–A8` は固定）。
2. **自動選択**: 接続中の MIDI ソースに `"Finger Drum Pad"` が居れば `FGDP-50`、`LPD8` だけなら `4×2`。手で選んだら文書に保存され、以後はそれを守る（`DrumOrbitDocument.layout == nil` の間だけ自動）。
3. **静謐トーン（必須）**:
   - パッドの面・外枠は発音で**点滅させない**。寸法（scale = 1.0）も色も静止。選択は外枠の色、ERASE の対象は赤い破線で**静的に**示すだけ。
   - **案 A（全レイアウト共通 — FGDP-50 / 4×4 / 4×2）**: 左盤面では **パターン（打点）が登録されているパッド（`!orbit.isIdle`、かつ `!(flowMode && cell.fgdpPad?.isTopRow == true)`）にだけ** **針なし静止オービット円**（細い静止リング・12 時小目盛・打点ドット。発音した打点ドットの輝度 `opacity` だけが 180ms で減衰点灯）を描画する。
   - **時計の針（`needle` 線）の廃止**: 左盤面は常時静止し、右インスペクタの拡大 `bigRing` も中心から伸びる針を描かず、再生中かつ `!orbit.isIdle` のときだけ円周上を滑る控えめな位相ビーズ（半径 `2.75pt`）を置く。
   - **単一右下ラベルスロット（半文字マージン上＋サンプル名への置換）**: パッド内テキストは**内側右下隅 `bottomRightAnchor` の 1 箇所のみ**（中央テキストは置かない）。優先順は ① `FLOW` 上段 `A1–A8` → 役割名（`SOURCE` 等）② サンプル割当済み → サンプル名（`K` → `Kick` 等。`Drum Pad Orbits` でも同トラックの `LadyMultiSampler` を参照）③ 未割当 → 公式 Pad 名（`A1–K`, `P1–P16`, `PAD 1–8`）。下端は半文字＋枠線マージン分（正規化 `0.016` 以上）内側へ浮かせ、右寄せでその `y` の有効幅 `bottomRightMaxWidth` に収めてクリップ／省略する。左利き反転 `mirrored == true` は下部 18 パッドで `bottomLeft` / `topRight` と幅を鏡像反転する。
   - **盤面テキスト表示トグル（再配置ゼロ不変条件）**: `@AppStorage("ladyland.padSurface.showLabels")`（既定 `true`）で両画面の単一右下ラベルの表示を一括切替できる。非テキスト要素（`Drum Pad Orbits` の面積重心フル半径オービット円 `inradius * 0.58` / 矩形 `min(w, h) * 0.34`、`Finger Sampler 50` の内側左上隅 LED ドット、パッド枠）は **0.0pt シフト**。ツールチップ・操作 UI の文字は維持する。
4. **角**: ツールバー帯・左右ペイン境界・FocusGroup 外枠は直角 `0pt`。角丸はクリックできるボタン・パッド・周期ピルだけ（design/20 §1 と同じ規律）。

## 3. 純粋モデル（`DrumOrbitModel.swift`）

| 型 | 役割 |
|---|---|
| `DrumOrbitMath` | 位相 / 角度 / `quantizedPhase(rawPhase:steps:quantize:)` / 再生位置の通過区間 `swept(_:from:to:window:)` |
| `OrbitHit` | `phase`（`0 ..< 1`）・`velocity`（1–127）・`durationBeats`（既定 0.2） |
| `PadOrbit` | `cycle: FlowCycle`・`steps`（4–32。既定 `1b→4 / 2b→8 / 3b→12 / 1Bar 以上→16`）・`hits`・`muted` |
| `DrumOrbitDocument` | 1 トラックぶん（MIDI ノート → `PadOrbit`、レイアウト・反転・クオンタイズ）。既定のトラック = Drum 席（64） |
| `DrumOrbitBank` | 全トラックぶん（永続化の単位） |
| `DrumOrbitLayout` / `OrbitPadCell` | 盤面の物理配置（単位座標） |

- **標準プロファイル**: Kit = 素の `P01 Maple` + Trigger = **`P07 Normal Rx`**（26 パッド完全独立連番 `36...61`）。`FgdpPadMap.p01NormalTx`（22 音 GM、対称 4 組共有）も定数として保持し、`SamplerTopBar` の `Pad Map` ▾ メニューからサンプル・音作りを保ったまま 1 クリックで張り替えられる（`LadyMultiSampler.applyPadMap`）。実機測定前の旧推定ノート表（`FgdpPadMap.legacyPre113Guessed`, `A1..A8 = 64..71`）で保存された既存スロットは `restore` 時に自動で `P07 Normal Rx` へマイグレーションし、Workspace 復元時は同じトラックの `DrumOrbitDocument` 打点・`StoryDocument` の `.midi` パターンノートも `p07` 番号へ同期変換した上でサンプラー `fullState` blob ごと即時同期保存する（`.lldata` 部分ロードでは現在の Workspace の Story や未読込の Orbits を書き換えない）。`Drum Pad Orbits` の打点は MIDI ノート番号で管理される。
  - ⚠️ `P01 Normal Tx` 選択時は左右対称 4 組（`H1=H3=42`, `T1=T6=43`, `T2=T5=47`, `T3=T4=48`）の共有ノートで両パッドの Zone が重なって鳴る仕様。
  - ⚠️ `Pad Learn` の 26 パッド独立学習は `P07 Normal Rx` 用。実機が `P01 Normal Tx`（22 音）のままだと重複ノートスキップにより完走しない。
- **自動 Local Control Off**: 接続検出時（`midiUse.onAcquired` で `profileID == "fgdp"`、および起動レース対策として `midiConnected` に `.fgdp` が現れた節目）に CC 122 = 0 を `lnx` の 3-byte 単一メッセージ制約に従い **16 通順次** 自動送信し、全通完走・接続維持時のみ完了扱いとする。終了時（`prepareForTermination`）および Ladyland 内で FGDP-50 を無効化する直前（`setEnabled(false)` 前、`Active` lease 中の `onWillDisable`）に CC 122 = 127 で復帰する（他アプリからの強制 takeover や USB 抜去時は `lnx` が先に `Active` 権限を閉じるため送信対象外）。退避路 `LADYLAND_FGDP_LOCAL_OFF=0`（手動トグルの Off は自動復帰対象に混ぜない）。
- **シーケンサー発音の `LLMSMIDIDirect` 分離**: `DrumOrbitController` と `PatternStoryController` の発音は `InstrumentSlot.sendMIDI(..., fromSequencer: true)` → `LadyMultiSampler.sendDirectMIDI`（`LLMSMIDIDirect`）でゲート非経由にし、時間駆動 `aumi` の非同期クロック排出（`PreRender` / `tickRenderQuantum`）も `LadyMultiSampler` では常に `LLMSMIDIDirect`（発音専用）へ流す。`Pad Learn`・割当待機・`FLOW` 操作子は物理パッドの即時入力のみが駆動する。
- **`Pad Learn` 防御と `LinkGroup` 同時ゴースト抑止**: `SP303Flow` の学習中は (a) 直前打鍵から 80ms 未満の同時バーストと (b) 同一セッションで既割当のノートを無視する。`P01 Maple` 工場 ROM の `LinkGroup`（`A1→H1`, `A4→S1`, `A7→A2`）に対しては、機材が確定している FGDP-50 入口 `MIDIRouter.routeFingerDrum` の 1 か所（`FgdpLinkGroupFilter`、対称 Note Off カウンタ付き）で `FLOW` / `PLAY` 両モード（非学習時）共通に「上段 `A1–A8` 打鍵から 8ms 以内・完全同一ベロシティの別ノート」を発音・`DrumOrbitController`・Story 録音の手前で除外する（下部 18 パッド同士の同時和音、および PLAY モードでの Keystage / 鍵盤 2 / MiniLab / LPD8 からの同時和音は発音・録音ともに一切抑止しない。直接 `LLMSMIDI` を叩く `FLOW` モード用に `LLMultiSampler.mm` の `FLOW` 操作子ガードも併置する）。
- **パッドの鍵はノート番号**。盤面を切り替えても同じノートの周期はそのまま残る。FGDP-50 のノートは `Finger Sampler 50` の `padMap`（既定 `P07 Normal Rx`、または `Pad Learn` 済み）に従う。
- **クオンタイズ**: `.off` = 生の位相（マイクロタイミング保持）、`.sixteenth` = `steps` 等分へスナップ、`.sixteenthSwing` = 奇数ステップを 0.25 ステップ後ろへ（≈ 62.5% スイング）ずらした格子へスナップ。
- **重複防止**: 刻む位置の ±`0.25 / steps` に既存の打点があればベロシティを上書きする（二重に刻まない）。
- **周期の切替**: 打点は正規化位相なので新しい周期へ伸び縮みする。分割数は既定のままなら新しい周期の既定へ追従し、手で変えていたら保つ。

## 4. 再生・Overdub・ERASE（`DrumOrbitController.swift`）

- **時計**: `AppState.playbackBPM` で拍を積分する（250Hz の main タイマー。毎 tick 錨を打ち直すのでテンポ変化でも拍は連続）。`▶ Play` は Story 再生中ならその拍から回り始める。
- **tick の順序**: `[前回の拍, 今の拍)` について ① 期限の来た Note Off → ② ERASE → ③ 発音。消した打点を鳴らさない。
- **送り先**: `send(track, bytes)` → `AppState.storySlot(track)?.sendMIDI`。シーケンサー自身の発音は router を通らないので、**Overdub に自分の音が混ざらない**。
- **Overdub**: `MIDIRouter.observeDrumHits`（`routeDrums` / `routeFingerDrum` の Note On / Off をロック下で観測）→ main。**router が受けた時刻**の拍から位相を出して刻む。
  - ⚠️ **二重発音防止（`justRecorded`）**: 刻んだ打点の「打鍵に最も近い 1 回」を `events` と同じ式で拍に直して記録し、その 1 回だけ飛ばす。実機の打鍵ですでに鳴っているため。次の周回からは鳴る。
  - FLOW モードの `A1–A8`（操作子）は**刻まない・鳴らさない・Story にも録らない・Story からも送らない**（`AppState.isSamplerControlNote` = サンプラーの `SP303Flow.isControl`）。鳴らすとサンプラーが「押された」と解釈し、`A4` で Rec が切り替わる等の誤発火になる。PLAY モードでは 26 パッドすべて通常どおり。
- **STOP / パニック**: `AppState.panic()` は Orbits も止める（保留中の Note Off を即送る）。
- **ERASE**: `A5` を押している間（`9n kk 00` / `8n` で解除）または画面の `⌫ Erase` が入っている間に**叩いた / 選んだパッド**へ消しゴムが掛かり、再生位置が通過した区間（± `0.25 / steps`）の打点を消す。区間はラップアラウンド（`0.98 → 0.02`）を 1 本の連続区間として扱う。1 tick で周期を超えたら全消し。
  - 設計判断: 指ドラムの Note Off は叩いた直後に来るので、「パッドを押している間」ではなく **ERASE を離すまでラッチ**する。
- **Last-Hit**: 叩いた / クリックしたパッドがそのトラックの選択パッドになる（右ペインと `A7` の対象）。

## 5. `Finger Sampler 50` との双方向同期（`A4–A7`）

| 操作 | サンプラー → Orbit（`onTransport`） | Orbit → サンプラー（`syncOrbitState`） |
|---|---|---|
| `A4` ORBIT REC | `.orbitRecord(on)` → Rec 入切。入れたとき止まっていれば回り出す | 画面の `● Overdub` → `recording` |
| `A5` ERASE | `.eraseHeld(held)` | — |
| `A6` QUANTIZE | `.quantize(q)` → 文書のクオンタイズ | 画面の Quantize → `quantize` |
| `A7` CYCLE | `.cycle(c)` → **選択パッド**の周期を `c` に | パッド選択 / 周期変更 → `cycle`（次の `A7` がそのパッドの周期の次へ進む） |

- `onTransport` は制御スレッドから来るので `Task { @MainActor }` で渡す。ロード・差し替えの節目（`updateRouting`）で張り直す。
- Slice A の C++ 核には触れていない（Swift 側に `SP303Flow.syncOrbit` / `LadyMultiSampler.syncOrbitState` を足しただけ）。

### 5.1 長尺セッション（30〜42 分）の波形スライサー

`SessionSlicerView`（画面）/ `SessionWaveform.swift`（純粋モデル）/ `SessionLibrary.swift`（一覧・取り込み）。音源の置き場は [design 22 §4](22-workspaces.md)。

- **2 段**: 上 = 全体ミニマップ（22pt。クリック / ドラッグで可視窓を移動、全体表示中のクリックはシーク）、下 = `ZoomViewport`（最小 0.25 秒）のズーム波形。
- **操作**: クリック（3pt 未満）= シーク、ドラッグ = 選択、選択の端 ±7pt = その端だけ微調整（どちらも `Snap` を通る）。ズームは `−` / `+` / `Fit` / `Zoom Sel`・ピンチ・`⌥ + 縦スクロール`（カーソル中心）、移動はミニマップ・`◀ ▶`・横スクロール。
- **A1 の開始位置**: 選択があればその頭、無ければシーク位置（`seekSeconds`。保存しない・読み込みで 0）。実機の `A1` も同じ。試聴中のシークはその場で移る（頭は核の 5ms フェードイン。C++ 核は変えていない）。
- **追従**: 試聴カーソルが窓の右端を超えたら次のページへ。自分でカーソルの見えない所へ窓を動かしたら追うのをやめ、カーソルが見える所へ戻れば再開する。
- **ピーク**: `MultiSourceBuffer.commit` で 64 / 1024 フレームの min/max の段を 1 回だけ作り、1 列 256 フレーム未満は生サンプル、それ以上は段から集計する（間引かないのでアタックを取りこぼさない。可視区間の両端は端数を生サンプルで読み、区間外のピークを混ぜない。内側の列境界はブロック境界に揃える = ずれは 1/8 列以下）。`lock` の中ではバッファの参照を取るだけで、集計はロックの外。窓・幅・素材が変わらない tick では描き直さない。

## 6. Compose 下段への統合（`ComposeFocusTabID`）

- 下段のタブは `CUPinnableTabState<ComposeFocusTabID>`。`ComposeFocusTabID = .plugin(UUID) | .drumOrbits(trackIndex:)`。
- ⚠️ **AU VC 貸出の不変条件**: `ComposeFocusCustody.resolve` はアクティブが `.plugin` のときだけ `.composeTab(nodeID)`。`.drumOrbits` は `.composeEmpty`（誰も AU VC を借りない。中身は SwiftUI ネイティブの `DrumPadOrbitsFocusView`）。0ms 貸出の機構は変えていない。
- `prune` はノードのタブだけを掃除し、`Drum Pad Orbits` タブ（席の範囲内）は残す。
- **永続化**（`window.kdl` の `focus-tabs`）: プラグイン = UUID 文字列（導入前と同一 → 旧ファイルはそのまま読める）、Orbits = `drum-orbits:<track>`。読めない値は捨てる（fail-open）。
- **入口**: 上段 `Drums` のパターンピル（`◎`）をクリック → Compose に留まったまま下段のプレビュー枠に **`Drums` コンテナが見せている席（= ドラムの演奏先 `activeDrumSlot`、§6.1）の** Orbits を表示（畳んでいたら開く）。ダブルクリックでピン留め、右クリックで `Edit ステージで開く`。他のパートのピルは従来どおり Edit へ。
- **別窓**: 下段の `別窓` で `DrumOrbitWindows`（NSWindow 直接管理）に同じ View を開く。
- **空の席**: 音源が無ければ `[Load Finger Sampler 50 + Starter Kit]` 1 つで即鳴る状態にする。
- **隣のタブ**: `[サンプラー]` / `[Edit Sample / Chop]` で、その席の音源ノード（`🎛 Finger Sampler 50`）を下段にピン留めする。

### 6.1 ドラムの演奏先 `activeDrumSlot`（実機確認 2026-12-22 の根治）

以前は FGDP-50 / LPD8 の発音先・Overdub 先・`[◎ P]` が **Drum 席（64）固定**で、`Drums` パートに通常トラック（T27 / T33 …）が居るラックでは「見えている席」と「鳴る席」が割れていた（64 は空で画面にも出ない）。いまは 1 席に束ねる（`Audio/DrumTarget.swift` の純関数 `DrumTargetResolver.resolve`）:

1. 選択中の席が `Drums`（稼働中か、`+ トラック` で明示的に `Drums` にした空席）→ その席。Compose で Drum 席のピルを選んでいる間（`AppState.drumSeatFocused`）は Drum 席
2. 最後に選んだ `Drums` の席（`AppState.lastDrumTrackIndex`、セッション保持）が今も `Drums` → その席。⭐ **Kbd / Bass / Guitar の席を選んでも書き換えない** — 鍵盤の持ち替えでドラムの演奏先を奪わない
3. `Drums` の稼働席のうち `Finger Sampler 50` を積んだ最初の席（Drum 席 → T1… の順）— LPD8 用の `Lady Sampler` 席と並んでいても FGDP-50 専用のサンプラーを選ぶ
4. Drum 席（64）が稼働中 → Drum 席
5. `Drums` の最初の稼働席
6. どれも無ければ Drum 席（64）

同じ 1 席を見る経路: `MIDIRouter.setDrumsTarget(delivery:track:)`（FGDP-50 / LPD8 の発音と、Story 録音・`observeDrumHits` が受けるトラック番号 — 発音と同じロックの内側で読むので、鳴った席と刻む席が割れない）、`drumFaceKnobs`（LPD8 ノブ）、`LedBus`（レベル・パッドの再生状態）、MIDI トレースの送り先名（`T33 (Finger Sampler 50)`）、Compose `Drums` コンテナのフォーカス（`bundleParts(drumFocusTrack:)`）→ `[◎ P]` が開く Orbits。

### 6.2 FGDP-50 の一級機材化

- `lnx` を Plug & Identify 入りの commit（`47c429d`）へ。`MIDIInput.updateDevices` が所有機材の `nativeInputs` ごとに `(gearID, profileID, displayName)` を持ち、結線は lnx の `profileID`（`fgdp` / `lpd8` / `keystage` / `minilab` / `numa` / `nanokontrol` / `xtouch`）を名前より優先する（ポートを選別する X-Touch・NCXse だけは名前の規則が残る）。
- 機材名は `MIDIInput.canonicalGearTitle`: lnx の `model ?? name` を優先し、生ポート名 `"Finger Drum Pad"` は `"FGDP-50"` に直す。
- MIDI トレースは FGDP-50 を `MidiRoute.fingerDrum` で出し、`FGDP-50 note on 36 vel 110 (ch10) → T33 (Finger Sampler 50)` と整形する（LPD8 は従来どおり `LPD8 note on …`）。
- Jack 結線図に `FGDP-50 / 26 パッド → Drums`（`fgdp.pads`）の行。机では棚に並ぶ。

## 7. Story の Drum 席（index 64）と永続化

- `StoryDocument.drumTrackIndex = 64`（= `InstrumentRack.trackCount`、Drum 席）、`trackIndices = 0...64`。検証・`StoryCapture` はこの範囲を受ける。
- KDL は `track="drum"`。`track=65` も Drum 席として読む。既存の `track=1..64` は**1 バイトも変わらない**。StoryCLI の `--track` は従来どおり 1–64（Drum 席は対象外）。
- `AppState.storySlot(track)`: `64` → `rack.drumSlot`。Story の `sendNote` / `setParameter` は Drum 席にも届く。Drum 経路の打鍵は Story 録音にも Drum 席として入る。
- **`[Sync to Story]`**: オービットを `pattern "drum-orbits-<track>"`（`.midi`、Drum トラック）へ展開し、Story の頭から全長を覆う **layer Override**（`drum-orbits-<track>-layer`）で重ねる。Step の後ろに並べない（並べると Story の最後に単独で鳴る）ので、他のトラックと同時に鳴る。
  - 長さ = 鳴る周期の最小公倍数（小節へ切り上げ、**16 小節で頭打ち**）と Story 全長の長い方（上限 1024 拍）。周期は全長へ敷き詰める。空の Story ではこの組が Story の長さになる。
  - 何度押しても 1 組（古いパターンと参照を消してから入れ直す）。打点が無ければパターンと参照を取り除く。
  - **二重発音防止**: Story が再生中かつこのトラックの投影を参照している間、Orbits はそのトラックを鳴らさない（`isTrackSuppressed`。再生位置・ERASE・刻印は動く）。
  - ⚠️ 投影は**押した時点のスナップショット**。Story 再生中に Overdub / ERASE した打点や、後から伸ばした Story の尾は、もう一度 `[Sync to Story]` を押すまで Story 側に反映されない（その間 Orbits 側は抑止されているので聴こえない）。周期の最小公倍数が Story より長いと、Sync で Story がその長さまで伸びる。
  - Edit の `story.kdl` / Produce の Master WAV Bounce はこの Override を通常どおり再生する。Story Pane のトラック表記は Drum 席を `Drum` と出し、Track ピッカーでも選べる。
- **永続化**: `RackSnapshot.drumOrbits`（`DrumOrbitBank` の正準 JSON。キー順・ノート順固定で常時保存の dedup を壊さない）→ SQLite `rackState.drumOrbits`（migration `v17-drum-orbits`）/ `.lldata` の `rack { drumOrbits json=… }`。

## 8. やらないこと（Non-goals）

- FGDP-50 本体への SysEx による Trigger / Kit 設定書き換え（ハード仕様上できない）。
- FGDP-50 への RGB LED 色送信（ハード仕様上できない）。
- Orbit の発音のサンプル精度スケジューリング（main タイマー 250Hz。ジッタが問題になれば AU のレンダースレッド側へ移す）。

## 9. 実機確認待ち

- `P07 Normal Rx` 標準プロファイルでの全 26 パッド発音・`FLOW` 操作子（`A1→H1`, `A4→S1`, `A7→A2` のゴースト無発火）
- 接続時の自動 `Local Control Off` と終了時の `Local On` 復帰
- `Fgdp50Silhouette` 26 パッド盤面の見た目・クリック / 右クリックの操作感（`Drum Pad Orbits` / `Finger Sampler 50`）
- FGDP-50 の打鍵 → Overdub 刻印（クオンタイズ Off / 1/16 / Swing の聴感）と二重発音が無いこと
- `A5` 押下中の打鍵 → 再生位置の通過で打点が消える／`A5` を離すと止まる
- `A7` で選択パッドの周期が巡回し、3 拍 × 4 拍のポリリズムが聴こえる
- 長尺セッションの波形: ピンチ / 横スクロール / `⌥ + スクロール` の手触り、試聴中のシークのつながり（§5.1）
- 盤面の自動選択（FGDP-50 / LPD8）と Right / Left 反転
- `[Sync to Story]` 後に Edit で `story.kdl` の Drum パターンが見え、Produce の Bounce に入る

## 改訂履歴

- **盤面レイアウト刷新（2026-12-26 追補）**: テキスト OFF 基準の面積重心ど真ん中レイアウト（オービット円は重心＋フル半径 `inradius * 0.58`、LED ドットは内側左上隅 `topLeftAnchor`）を常に維持し、テキスト ON 時はパッド識別名（`A1–K` / `P1–P16` / `PAD 1–8`）を水平スキャン線算出の内側右下隅 `bottomRightAnchor`（左利き反転対応）へ退避（0.0pt シフト不変）。
- **UI 仕上げ（2026-12-26）**: 盤面テキスト表示トグル（`@AppStorage("ladyland.padSurface.showLabels")`、`Finger Sampler 50` / `Drum Pad Orbits` 共有）を追加。`orbitGeometry` / `samplerPadGeometry` を純粋関数化し、LED ドット・オービット円・枠の座標が 0.0pt も動かない再配置ゼロ設計とした。
- **UI 追加裁定（2026-12-26）**: 左盤面の時計の針（`needle` 線）を廃止し、登録済みパッドに針なし静止オービット円（打点ドットの減衰点灯のみ、`bigRing` は再生中のみ小位相ビーズ）を採用。パッド記号（`A1–K` / `P1–P16` / `PAD 1–8`）を地側（Ground）の刻印として各パッド下縁内側中央（`Fgdp50Silhouette` の `center.x` 実測 `topY / bottomY` 基準）へ整理し、音楽コンテンツ（図＝Figure）を上側領域へ分離。
- **案 A（2026-12-26 ユーザー裁定）**: パターン登録済みパッドのみオービット円表示（全レイアウト共通）+ `Fgdp50Silhouette` 面積重心（Green の定理）整列。
- 2026-12-26: 標準プロファイルを `P01 Maple` + `P07 Normal Rx`（26 連番 `36...61`）に確定。自動 `Local Control Off`（`LADYLAND_FGDP_LOCAL_OFF=0`、3-byte 単一メッセージ 16 通・`prepareForTermination` 順序）・`LLMSMIDIDirect` シーケンサー分離（PreRender MIDI FX 引き継ぎ含む）・`Pad Learn` 80ms デバウンス（`LLMSControlEvent.timeNs`）・`FLOW` `LinkGroup` 8ms 抑止（Note Off 対称性・`isFlowMode` 限定）・公式 PDF CAD ベクター輪郭 `Fgdp50Silhouette`（`Drum Pad Orbits` / `Finger Sampler 50` 共通）・右クリック `hitPath` 絞り込みを追加。

- 2026-12-24: 長尺セッションの波形スライサー（§5.1）— ズーム窓・ミニマップ・シーク試聴・端の微調整。
- 2026-12-22: 実機確認の根治 — `activeDrumSlot`（§6.1）で FGDP-50 / LPD8・Overdub・`[◎ P]` を `Drums` で見えている席に束ねた。FGDP-50 の一級機材化（lnx Plug & Identify・トレース名・Jack 行、§6.2）。`Lady MultiSampler` を **`Finger Sampler 50`** に改名（mako 裁定「FGDP-50 専用くらいに考えてる」。AU の `'ldms'` とクラス名は内部識別子として据え置き — 保存済みラックは subtype で復元されるので無変換で読める）。LPD8 用 `Lady Sampler`（`'ldsp'`）とは別楽器として住み分け、変換導線は作らない。
- 2026-12-22: 新設。Slice B（Drum Pad Orbits、`mem_1CiF7S6oEZWspkEhyvgKro`）— 純粋モデル・再生 / Overdub / ERASE エンジン・`A4–A7` 双方向同期・`ComposeFocusTabID`・StoryKit Drum 席・永続化。
