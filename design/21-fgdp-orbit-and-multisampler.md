# 21. FGDP-50 Orbit × Lady MultiSampler — Calm Hardware Orbit と SP-303 ハンズオン・フロー

> **Status**: Implemented（Slice A = Lady MultiSampler、Slice B = Drum Pad Orbits。FGDP-50 実機での打鍵・刻印・ERASE・周期切替は実機確認待ち）
> **Related**: [design 14](14-pattern-story.md)（Story）、[design 16](16-builtin-instruments.md)（Lady MultiSampler の核）、[design 20](20-compose-performer-flow.md)（Compose 下段 FocusGroup）、[docs/fgdp-50](../docs/fgdp-50/midi-implementation.md)、Blueprint `mem_1CiF7JLK7NsyHCUnp4woMU`（VP Board `43c37806-c4e5-41e5-84db-4368ce0837d0` v3.1 Calm Tone）、Epic `mem_1CiEzzctp3U1b8dHvtSjwq`、Slice B `mem_1CiF7S6oEZWspkEhyvgKro`
> **対象**: `ladyland/Sources/Ladyland/Audio/`（`DrumOrbitModel` / `DrumOrbitController` / `LadyMultiSampler` / `MultiSamplerFlow`）、`Compose/`（`DrumPadOrbitsFocusView` / `FocusGroupView` / `ComposeFocusCustody`）、`MIDI/MIDIInput.swift`（Drum 打鍵の観測口）、`StoryKit`（Drum 席）

YAMAHA FGDP-50 を物理コントローラにして、**音を止めずに**「パッド別周期で円周が回る → 叩いて刻む → `A5` を押しながら叩いて抜く → `A7` で周期を替えてポリリズム → Story へ書き出す」までを一気通貫で回す。

```
 Session / Bounces WAV ─▶ Lady MultiSampler（Chop・Zone Bounce）─▶ FGDP-50 × Drum Pad Orbits ─▶ Produce Master WAV Bounce
        ▲                                                                                              │
        └──────────────────────────────── 再サンプリング循環（~/Music/Ladyland/Bounces）◀───────────────┘
```

## 1. 2 段の出荷

| Slice | 中身 | 主なファイル |
|---|---|---|
| A | 汎用マルチサンプラー `Lady MultiSampler`（`'ldms'`）。C++ 核、26 パッドのスターターキット、SP-303 FLOW / PLAY、Live Chop・Resample・Zone Bounce、FGDP-50 Local Control | design/16 §Lady MultiSampler |
| B | `◎ Drum Pad Orbits` — Compose 下段のタブ。パッド別独立周期の円周シーケンサー、Overdub / ERASE、`A4–A7` 直結、Story の Drum 席 | 本書 §3–§7 |

## 2. 視覚・UX の拘束（Calm Hardware Orbit）

1. **物理配置と 1:1**: 盤面は `FGDP-50`（上部 `A1–A8` + アーチ 18：`C1 H1 H2 H3 C2` / `R1 S1 R2` / `T1 T2 T3 S2 T4 T5 T6` / `M1 K M2`。`S1` と `K` は弓形のワイド）、`4×4`（36–51、MPC 流で左下 = 36）、`4×2`（LPD8 PROG 1：上段 44–47 / 下段 40–43）。`Right / Left` 反転は下部 18 だけ（`A1–A8` は固定）。
2. **自動選択**: 接続中の MIDI ソースに `"Finger Drum Pad"` が居れば `FGDP-50`、`LPD8` だけなら `4×2`。手で選んだら文書に保存され、以後はそれを守る（`DrumOrbitDocument.layout == nil` の間だけ自動）。
3. **静謐トーン（必須）**:
   - パッドの面・外枠は発音で**点滅させない**。寸法（scale = 1.0）も色も静止。選択は外枠の色、ERASE の対象は赤い破線で**静的に**示すだけ。
   - 打点 0 のパッドは**針を出さず**、細いリングと 12 時マーカーだけ。
   - 打点のあるパッドだけ細針 `θ = ((beat / cycle.beats) mod 1) × 2π`（12 時起点・時計回り）。発音した**打点ドット自身の輝度だけ**が 180ms で減衰点灯（`DrumOrbitController.flashLevel`）。
4. **角**: ツールバー帯・左右ペイン境界・FocusGroup 外枠は直角 `0pt`。角丸はクリックできるボタン・パッド・周期ピルだけ（design/20 §1 と同じ規律）。

## 3. 純粋モデル（`DrumOrbitModel.swift`）

| 型 | 役割 |
|---|---|
| `DrumOrbitMath` | 位相 / 角度 / `quantizedPhase(rawPhase:steps:quantize:)` / 針の通過区間 `swept(_:from:to:window:)` |
| `OrbitHit` | `phase`（`0 ..< 1`）・`velocity`（1–127）・`durationBeats`（既定 0.2） |
| `PadOrbit` | `cycle: FlowCycle`・`steps`（4–32。既定 `1b→4 / 2b→8 / 3b→12 / 1Bar 以上→16`）・`hits`・`muted` |
| `DrumOrbitDocument` | 1 トラックぶん（MIDI ノート → `PadOrbit`、レイアウト・反転・クオンタイズ）。既定のトラック = Drum 席（64） |
| `DrumOrbitBank` | 全トラックぶん（永続化の単位） |
| `DrumOrbitLayout` / `OrbitPadCell` | 盤面の物理配置（単位座標） |

- **パッドの鍵はノート番号**。盤面を切り替えても同じノートの周期はそのまま残る。FGDP-50 のノートは `Lady MultiSampler` の `padMap`（Pad Learn 済み）に従う。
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
- **ERASE**: `A5` を押している間（`9n kk 00` / `8n` で解除）または画面の `⌫ Erase` が入っている間に**叩いた / 選んだパッド**へ消しゴムが掛かり、針が通過した区間（± `0.25 / steps`）の打点を消す。区間はラップアラウンド（`0.98 → 0.02`）を 1 本の連続区間として扱う。1 tick で周期を超えたら全消し。
  - 設計判断: 指ドラムの Note Off は叩いた直後に来るので、「パッドを押している間」ではなく **ERASE を離すまでラッチ**する。
- **Last-Hit**: 叩いた / クリックしたパッドがそのトラックの選択パッドになる（右ペインと `A7` の対象）。

## 5. `Lady MultiSampler` との双方向同期（`A4–A7`）

| 操作 | サンプラー → Orbit（`onTransport`） | Orbit → サンプラー（`syncOrbitState`） |
|---|---|---|
| `A4` ORBIT REC | `.orbitRecord(on)` → Rec 入切。入れたとき止まっていれば回り出す | 画面の `● Overdub` → `recording` |
| `A5` ERASE | `.eraseHeld(held)` | — |
| `A6` QUANTIZE | `.quantize(q)` → 文書のクオンタイズ | 画面の Quantize → `quantize` |
| `A7` CYCLE | `.cycle(c)` → **選択パッド**の周期を `c` に | パッド選択 / 周期変更 → `cycle`（次の `A7` がそのパッドの周期の次へ進む） |

- `onTransport` は制御スレッドから来るので `Task { @MainActor }` で渡す。ロード・差し替えの節目（`updateRouting`）で張り直す。
- Slice A の C++ 核には触れていない（Swift 側に `SP303Flow.syncOrbit` / `LadyMultiSampler.syncOrbitState` を足しただけ）。

## 6. Compose 下段への統合（`ComposeFocusTabID`）

- 下段のタブは `CUPinnableTabState<ComposeFocusTabID>`。`ComposeFocusTabID = .plugin(UUID) | .drumOrbits(trackIndex:)`。
- ⚠️ **AU VC 貸出の不変条件**: `ComposeFocusCustody.resolve` はアクティブが `.plugin` のときだけ `.composeTab(nodeID)`。`.drumOrbits` は `.composeEmpty`（誰も AU VC を借りない。中身は SwiftUI ネイティブの `DrumPadOrbitsFocusView`）。0ms 貸出の機構は変えていない。
- `prune` はノードのタブだけを掃除し、`Drum Pad Orbits` タブ（席の範囲内）は残す。
- **永続化**（`window.kdl` の `focus-tabs`）: プラグイン = UUID 文字列（導入前と同一 → 旧ファイルはそのまま読める）、Orbits = `drum-orbits:<track>`。読めない値は捨てる（fail-open）。
- **入口**: 上段 `Drums` のパターンピル（`◎`）をクリック → Compose に留まったまま下段のプレビュー枠に **Drum 席（64）の** Orbits を表示（畳んでいたら開く）。パートのフォーカスが名前推論で Drums に入った通常トラック（例: スターターセットの T4 `Drums`）でも Drum 席を開く — FGDP-50 / LPD8 の打鍵が届くのは Drum 席なので、Overdub / ERASE / Last-Hit が見えている面に入ることを優先した。ダブルクリックでピン留め、右クリックで `Edit ステージで開く`。他のパートのピルは従来どおり Edit へ。
- **別窓**: 下段の `別窓` で `DrumOrbitWindows`（NSWindow 直接管理）に同じ View を開く。
- **空の席**: 音源が無ければ `[Load Lady MultiSampler + Starter Kit]` 1 つで即鳴る状態にする。
- **隣のタブ**: `[サンプラー]` / `[Edit Sample / Chop]` で、その席の音源ノード（`🎛 Lady MultiSampler`）を下段にピン留めする。

## 7. Story の Drum 席（index 64）と永続化

- `StoryDocument.drumTrackIndex = 64`（= `InstrumentRack.trackCount`、Drum 席）、`trackIndices = 0...64`。検証・`StoryCapture` はこの範囲を受ける。
- KDL は `track="drum"`。`track=65` も Drum 席として読む。既存の `track=1..64` は**1 バイトも変わらない**。StoryCLI の `--track` は従来どおり 1–64（Drum 席は対象外）。
- `AppState.storySlot(track)`: `64` → `rack.drumSlot`。Story の `sendNote` / `setParameter` は Drum 席にも届く。Drum 経路の打鍵は Story 録音にも Drum 席として入る。
- **`[Sync to Story]`**: オービットを `pattern "drum-orbits-<track>"`（`.midi`、Drum トラック）へ展開し、Story の頭から全長を覆う **layer Override**（`drum-orbits-<track>-layer`）で重ねる。Step の後ろに並べない（並べると Story の最後に単独で鳴る）ので、他のトラックと同時に鳴る。
  - 長さ = 鳴る周期の最小公倍数（小節へ切り上げ、**16 小節で頭打ち**）と Story 全長の長い方（上限 1024 拍）。周期は全長へ敷き詰める。空の Story ではこの組が Story の長さになる。
  - 何度押しても 1 組（古いパターンと参照を消してから入れ直す）。打点が無ければパターンと参照を取り除く。
  - **二重発音防止**: Story が再生中かつこのトラックの投影を参照している間、Orbits はそのトラックを鳴らさない（`isTrackSuppressed`。針・ERASE・刻印は動く）。
  - ⚠️ 投影は**押した時点のスナップショット**。Story 再生中に Overdub / ERASE した打点や、後から伸ばした Story の尾は、もう一度 `[Sync to Story]` を押すまで Story 側に反映されない（その間 Orbits 側は抑止されているので聴こえない）。周期の最小公倍数が Story より長いと、Sync で Story がその長さまで伸びる。
  - Edit の `story.kdl` / Produce の Master WAV Bounce はこの Override を通常どおり再生する。Story Pane のトラック表記は Drum 席を `Drum` と出し、Track ピッカーでも選べる。
- **永続化**: `RackSnapshot.drumOrbits`（`DrumOrbitBank` の正準 JSON。キー順・ノート順固定で常時保存の dedup を壊さない）→ SQLite `rackState.drumOrbits`（migration `v17-drum-orbits`）/ `.lldata` の `rack { drumOrbits json=… }`。

## 8. やらないこと（Non-goals）

- `LLMultiSampler` C++ 核への変更（公開フック以外）。
- FGDP-50 への RGB LED 色送信（ハード仕様上できない）。
- Orbit の発音のサンプル精度スケジューリング（main タイマー 250Hz。ジッタが問題になれば AU のレンダースレッド側へ移す）。

## 9. 実機確認待ち

- FGDP-50 の打鍵 → Overdub 刻印（クオンタイズ Off / 1/16 / Swing の聴感）と二重発音が無いこと
- `A5` 押下中の打鍵 → 針の通過で打点が消える／`A5` を離すと止まる
- `A7` で選択パッドの周期が巡回し、3 拍 × 4 拍のポリリズムが聴こえる
- 盤面の自動選択（FGDP-50 / LPD8）と Right / Left 反転
- `[Sync to Story]` 後に Edit で `story.kdl` の Drum パターンが見え、Produce の Bounce に入る

## 改訂履歴

- 2026-12-22: 新設。Slice B（Drum Pad Orbits、`mem_1CiF7S6oEZWspkEhyvgKro`）— 純粋モデル・再生 / Overdub / ERASE エンジン・`A4–A7` 双方向同期・`ComposeFocusTabID`・StoryKit Drum 席・永続化。
