# 17. 直列プラグインスタックと Bus / Master ルーティング

> **Status**: Draft
> **Related**: [spec 05](../spec/05-persistence-ssot.md)、[design 06](06-ladyland-app.md)、[design 11](11-xtouch-surface.md)、`mem_1ChzJnkEHuTGzbit227pHK`（Step 1）、`mem_1ChzJp1bnZ3pUqavgcsAcR`（Step 2）
> **対象**: `ladyland/Sources/Ladyland/Audio/PluginCatalog.swift`, `Audio/PluginStack.swift`, `Audio/InstrumentRack.swift`, `Audio/RackStore.swift`, `Audio/RackDatabase.swift`, `Snapshot/LlDataSnapshot.swift`, `PluginEditorWindows.swift`, `FocusPane.swift`, `XTouch*`, `FaceKnobs.swift`, `TrackEditView.swift`

各 Track（T1〜T64・Drum）に **MIDI FX → 音源 → Audio FX** のシリアル・プラグインスタックを導入し、常設 **Bus 1〜Bus 8** と **Master** にも同じ Audio FX 直列スタックと Output / Post-Fader Aux Send ルーティングを備える。

## アーキテクチャ

```mermaid
flowchart LR
    MIDI["MIDI In"] --> MFX["MIDI FX Stack (aumi 0..N)"]
    MFX --> INST["Instrument (aumu 0..1)"]
    INST --> AFX["Track Audio FX Stack (aufx/aumf 0..N)"]
    AFX --> TSTRIP["Track Fader / Pan / M / S / Meter"]
    TSTRIP -->|"Output (Master or Bus 1-8)"| BSUM["Bus 1..8 Input Sum"]
    TSTRIP -->|"Aux Send (0..100%)"| BSUM
    TSTRIP -->|"Output (既定)"| MSUM["Main Mixer"]
    BSUM --> BFX["Bus Audio FX Stack (0..N)"]
    BFX --> BSTRIP["Bus Fader / Pan / M / S / Meter"]
    BSTRIP -->|"Output / Send (DAG 循環防止)"| BSUM
    BSTRIP -->|"Output (既定)"| MSUM
    MSUM --> MAFX["Master Audio FX Stack (初期: PeakLimiter)"]
    MAFX --> MOUT["Master Out / FloorBurst Tap"]
    MOUT --> DEV["Output Device"]
```

### 1. プラグイン種別とカタログ（`PluginCatalog`）

| 種別 | Component Type | 役割 |
|---|---|---|
| `midiFX` | `kAudioUnitType_MIDIProcessor` (`aumi`) | Track 前段で MIDI イベントを直列変換 |
| `instrument` | `kAudioUnitType_MusicDevice` (`aumu`) | Track 先頭音源（0..1 台） |
| `audioFX` | `kAudioUnitType_Effect` (`aufx`) / `kAudioUnitType_MusicEffect` (`aumf`) | Track 後段・Bus 1〜8・Master の直列エフェクト |

既存の `hostingDenyList`（Splice 等）と `AudioUnitLoading`（内蔵 AU の in-process 維持、MAS 環境での外部 AU out-of-process ロード）は全種別に共通適用する。

### 2. シリアル信号フローと RT 境界

- **MIDI FX チェーン（`aumi`）**:
  - `AVAudioEngine` はノード間の MIDI 配線を自動結線しないため、ホスト側で `AUAudioUnit` の `scheduleMIDIEventBlock` → `internalRenderBlock` → `midiOutputEventBlock` を直列に橋渡しする。
  - `midiOutputEventBlock` は必ず `allocateRenderResources()` より前に設定する。
  - 個別 Bypass（`shouldBypassEffect == true`）時は入力 MIDI バイト列を変換せず次段へ素通しする。
  - Track 切替や Bypass 切替の節目では下流へ All Notes Off（CC64=0 + CC123=0 × 16ch）を流し、ノート残りを防ぐ。
- **Audio FX チェーンとチャンネル終端**:
  - 各ストリップ（Track / Drum / Bus 1〜8 / Master）は終端に `AVAudioMixerNode` を持ち、**Post-FX の音量・Pan・Mute・Solo・レベルメーター Tap** を一箇所で担う。
  - `LadySampler` の既存固定 4 段 FX（CC パッド 1–4 連動）は既存セッション互換のため音源直後に維持し、その外側に汎用 Audio FX スタックを直列接続する。
  - 普段の ON/OFF は `auAudioUnit.shouldBypassEffect`（`AVAudioUnitEffect.bypass`）で無瞬断に切り替え、プラグインの前後挿入・削除・順序入替時のみグラフを再接続する。192kHz `BusFollowing` と停止窓つき fail-open はチェーン全段に通す。
- **Bus 1〜8・Aux Send・DAG 循環防止**:
  - Bus は `Bus 1`〜`Bus 8` の固定 8 本を常設する（X-Touch の 8ch バンク単位と 1:1 対応）。
  - Track と Bus は `outputTarget`（`.master` [既定] または `.bus(0..<8)`）と Post-Fader `sends`（`[Int: Float]`、各 Bus への送出量 `0...1`）を持つ。
  - Bus → 別 Bus の Output / Send 変更は純粋計算 `BusRoutingGraph.canRoute` で有向閉路を検査し、自己ループおよび多段サイクルを拒否する。
  - Solo 解決（純粋計算 `SoloResolution`）は、Solo 中のストリップから Output または有効 Send（`> 0`）で到達する下流 Bus を開いたまま保ち、Solo 中の Track が Bus 経由でも無音にならないことを保証する。
- **Master スタックと WAV バウンス (`MasterAudioRecorder`)**:
  - `mainMixerNode` 後段を固定 `masterLimiter` 1 台から汎用 Audio FX スタックへ一般化し、未設定の初期状態では Apple `PeakLimiter` 1 台を積む。
  - Master スタック終端の常設 `masterStrip.outputMixer` (bus 0) には単一の出力 Tap を張り、① `OSAllocatedUnfairLock` 越しに動的差し替え可能な `FloorBurstLink.Tap` 送出（`floor-burst` 再接続時も稼働中 tap を剥がさず無瞬断維持）、② `MasterAudioRecorder`（`Synchronization.Atomic` ロックフリー SPSC リングバッファ + `DispatchSourceUserDataAdd` ゼロ確保起床 + 専用 `writerQueue` による 24-bit PCM / 32-bit Float WAV 書き出し・サンプルレート変化時の破損防止停止）、③ `MasterStrip` のレベル / `peakHold` / `clipped` 計測の 3 消費者を多重化する（二重 `installTap` 例外を構造的に防ぐ）。手動オフライン描画 (`renderOffline`) 時は `masterStrip` 計測と `MasterAudioRecorder` へ確定的にバッファを供給する。
  - Track / Drum / Bus 1〜8 / Master 全ストリップが共通の純粋計算 `AudioMeterMath` に基づく `peakHold` と `clipped`（`>= 0.999` ラッチ）および一括リセット `resetAllPeakHolds()` を持つ。

### 2.5 ゲインステージング（`0.0 dB` 基準、`AudioGainMath`）

ポリフォニック AU は内部ヘッドルームのため素の出力が小さい（KORG Montreal の実測で 3 和音 -16 dBFS）。減衰だけのフェーダーでは揃えられないので、音源出口とフェーダーの 2 か所で持ち上げられるようにする。

- **INST Trim**（`InstrumentSlot.trimDB`、-12…+18 dB、既定 0）: 音源に付く値。席の入替・昇格・draft / default に付いて回り、音源を外す・別の音源へ差し替えると 0 dB に戻る（前の音源の持ち上げを持ち越さない）。操作は `TrimControl`（Compose の音源カード / チェーンバー / Track 面。横ドラッグ、ダブルクリックで 0.0 dB）。
- **Track / Bus フェーダー**: 保存値・機材投影は正規化 `0...1` のまま、音へ掛ける直前に `faderLinearGain` を通す。`0` = 無音、`0.8`（既定）= 0.0 dB、`1.0` = +6.0 dB。`0.8` 以下は `(x / 0.8)^1.5`、以上は dB 線形。`gain` / `effectiveGain` は正規化値、音・メーター・Probe は `effectiveLinearGain` を使う。
- **Master は据え置き**: `masterGain` は `1.0 = 0.0 dB`（既存 Workspace が 1.0 で保存されているため）。

```
FX 無し: INST ─(trim × fader, pan)→ outputMixer
FX 有り: INST ─(trim)→ trimMixer → [LadySampler 4 段] → [Audio FX…] → faderMixer ─(fader, pan)→ outputMixer
Bus:     inputMixer → [Bus FX… → faderMixer] ─(fader, pan)→ outputMixer
```

`trimMixer` / `faderMixer` は後段 FX があるときだけグラフに居る。`AVAudioUnitEffect` は `AVAudioMixing` に適合せず自分では音量・Pan を持てないので、直後の `faderMixer` の接続で掛ける。`upstreamBeforeOutputMixer()` は Probe（render notify）用に最後の `AVAudioUnit` を返し続ける。

### 2.6 メーター（ステレオ・dB カーブ・テンポ連動の残光）

- **計測**: `stereoPeakAmplitude` で L/R を別々に測り、Post-Fader / Post-Pan の `levelLeft` / `levelRight` にする（`level = max(L, R)`）。Tap 先が音源なら Trim も掛け、FX なら掛けない（FX の出力に既に乗っている）。`isStereo` は終端の出力チャンネル数。無音では `silenceFloor` で 0 に落とし切り publish しない。
- **表示**: `meterNormalized` が -48…0 dBFS を 0…1 へ dB 線形に写す。`AnalogMeter` がテーマの `levelSafe → levelHot → levelClip` を全長に敷いた連続グラデーション（スリット無し、消灯溝気配 `23%`）を下 / 左から灯す。`LevelBar` はステレオ 2 本 / モノラル 1 本（Mix ストリップは `barWidth: 7pt, gap: 2pt`、コンパクトタイルは `barWidth: 3pt, gap: 1.5pt`）、`◈ FIELD` のステムは `FieldLink.ssot` の値を同じ描画で出す（wire の `level` / `peak` はリニアのまま）。
- **残光**: 直近ピークが `2φ`（`1 + √5 ≈ 3.236` 拍、`afterglowSeconds`、40…240 BPM）のコサイン減衰ベール（濃度 `0.62` 相当）＋残滓キャップで溶ける。テンポは 1 BPM に丸めて `\.meterTempoBPM` で配る。残光が消えたら `TimelineView` を止める（無音静止中は描画更新 0）。

### 3. 画面管理と操作面（Step 1 → Step 2）

- **AU カタログの自動ホットリロード & 手動再スキャン（`InstrumentRack.refreshCatalog()`）**:
  - `InstrumentRack` は `AVAudioUnitComponentManager.registrationsChangedNotification` と `NSApplication.didBecomeActiveNotification` を購読し、起動中に外部インストーラ等で AU（`aumu` / `aumi` / `aufx` / `aumf`）が追加・削除された際に再起動なしで `@Published catalog / midiFXCatalog / audioFXCatalog` を差分更新する（変化がない再スキャンでは `objectWillChange` を発火させない）。左カタログ Peek ヘッダの再スキャン（`↻`）ボタンからも即時更新できる。
- **View Custody（`PluginEditorWindows` / `FocusPane`）**:
  - AU の `requestViewController` は 1 インスタンスにつき 1 度しか取得できない制約（design/06 §8）を守るため、管理キーを `slotIndex: Int` からプラグイン個体 **`nodeID: UUID`** に一般化する。
  - スロット入替（`swapSlots`）やスタック内の順序入替でも `nodeID` は不変なので、開いている別ウィンドウや保持中の VC を破棄せず維持できる。ノード削除・差し替え時のみ `close(for: nodeID)` で破棄する。
  - Play 面では選択ストリップの直列チェーンバーから `FocusPane` に映すプラグインを即座に切り替え、別ウィンドウ同時表示とも共存させる。
- **Mixer / X-Touch（Step 2 制御核 → シン・Main Window UI）**:
  - `XTouchMCU` の `BUSES` ボタン（Note `0x43`）デコードと LED 投影、`XTouchController` の `MixerLayerMode`（`.tracks` ⇄ `.buses` 1-tap 切替、チャンネルフェーダー touch 中の遅延切替保護、Master index 8 常設独立）、および `InstrumentRack.activeStrip`（鍵盤演奏先 `selected` を維持したまま編集・マクロノブ対象を Bus へ切り替え可能）をヘッドレス制御層として確立する。
  - 画面側の Mixer / Inspector / シグナルチェーン UI は、`creo-ui` Principal Layout（`CUEdgeShell` + `CURail`）に基づく「シン・Main Window」再構築（別アクション）で一気通貫に組む。
- **ストリップ横断マクロノブ（Step 2）**:
  - `FaceKnobMapping` に `nodeID: UUID?`（`nil` = 先頭音源/先頭 FX で旧データ互換）と `pluginName: String?` を持たせ、`KnobControllableStrip` 契約で Track と Bus の双方を統一する。
  - 同一ストリップ内の複数プラグインが同じ `AUParameter.address`（例: `0`）を持つ場合でも `(nodeID, address)` の組で衝突なく 1 つの `INST` マトリクスへ同居割り当てでき、`FaceKnobController`・`RotoService`（DAW 方言 & MIDI モード ch1 モーター）・Keystage OLED・`LlDataSnapshot` KDL・`PluginPageDefaults`・Draft 退避/復元 UUID 再マッピングのすべてで一貫して解決する。

## データモデルと永続化

`ladyland.sqlite`（spec 05）の「二層保存（軽い保存は AU に触らず `stateHash` を維持、重い保存は内容アドレス `blob` 追記 + 孤児 GC）」をスタック全体に拡張する。

- **SQLite マイグレーション `v15-plugin-stack-and-bus`**:
  - `pluginNode` 表: `(ownerKind, ownerID, chain, position)` を主キーとし、`nodeID`、AU 識別 3 要素、`name`、`bypassed`、`stateHash REFERENCES blob(hash)` を保持する。軽い保存では `nodeID` に紐づく既存 `stateHash` を引き継ぎ、スタック順序入替だけで `fullState` が消えないようにする。
  - `bus` 表: `busIndex` (`0..<8`)、`customName`、`rotoColor`、`gain`、`pan`、`mute`、`solo`、`outputTarget`、`sends`、`knobs` を保持する。
  - `slot` 表へ `instrumentNodeID`・`outputTarget`・`sends`・`defaultInstrumentNodeID`、`draft` 表へ `instrumentNodeID`、`rackState` 表へ `masterFXConfigured` を追加する。
  - `deleteOrphanBlobs` の参照集合に `pluginNode.stateHash` を加える。
- **後方互換（旧 SQLite / `rack.json` / `lldata` KDL）**:
  - 追加列・追加ノードが不在の旧データは「MIDI FX 空・先頭音源 1 台・Audio FX 空・Output = Master・Sends 空・Bus 1〜8 初期値・Master = PeakLimiter 1 台」として無損失で復元する。
  - `LlDataSnapshot`（KDL）は `slot` 内の `midiFX` / `audioFX` / `routing`、`draft` / `default` 内のスタック子ノード、およびトップレベルの `bus` / `master` ノードで同じ内容アドレス `blob` を参照し、席単位の部分ロードを維持する。

## 検証の境界

- **自動テストで保証する範囲**:
  - カタログの種別列挙と deny list、MIDI FX 直列変換・Bypass、Audio FX 前後挿入・順序入替・削除・Bypass のオフラインレンダー信号検証。
  - Output 切替（Master / Bus 1〜8）、Post-Fader Aux Send、DAG 循環防止、Bus 経由の Solo 解決、Master スタックのオフラインレンダー検証。
  - SQLite（軽い保存での順序入替 `stateHash` 保持・重い保存・孤児 blob GC・旧スキーマ移行）、`RackStore` JSON、`LlDataSnapshot` KDL 往復と部分ロード。
  - `PluginEditorWindows` の `UUID` 単位 VC 保持・`FocusPane` 貸出返却、X-Touch `Tracks ⇄ Buses` 切替と横断マクロノブ解決（Step 2）。
- **実機確認待ちとする範囲**:
  - `/Applications/Ladyland.app`（`--reinstall`）でのサードパーティ AU（Serum / KORG / Valhalla 等）の GUI 表示・192kHz 実オーディオ I/O（Zenith 2 / L6max）での聴感、X-Touch モーターフェーダー / LCD、ROTO / Keystage 実機ノブ操作。

## やってはいけない

- 軽い保存（音量変更・スタック順序入替・Bypass 切替）のたびに AU の `fullState` を問い合わせたり、既存の `stateHash` を `NULL` で潰すこと。また `pluginNode` の軽い保存引き継ぎで `nodeID` 単独キーにして `slot` / `draft` / `default` 間の `stateHash` を混ぜること（オーナー境界を含むキーで隔離し、Draft 控え時にも新規 `UUID` を採番する）。
- `MIDIRouter`（実演奏の CoreMIDI / PC キーボード経路）から先頭音源 `AVAudioUnitMIDIInstrument` を直叩きして前段 `MIDI FX` や後段 `aumf` をバイパスすること（必ず `MIDIDeliveryTarget` を経由させる）。
- `allocateRenderResources()` 後に `musicalContextBlock` / `transportStateBlock` / `midiOutputEventBlock` を差し替えたり、`allocateRenderResources()` より後で初めて `renderBlock` / `scheduleMIDIEventBlock` を取得すること。
- RT `PreRender` Observer 内でブロッキングロック（`os_unfair_lock_lock`）を取ること（全段 `trylock` で非ブロッキング駆動する）。
- Bus → Bus の Output または Aux Send で有向サイクルを許すこと。特に Send 量を `0` に下げて無瞬断維持している休眠 `sendMixer` を残したまま逆方向の Bus 接続を張り、`AVAudioEngine` 内部グラフで閉路例外を起こすこと（Bus 間トポロジ変更時に休眠 `sendMixer` を先に刈り取る）。
- Track を Solo にしたとき、その Track の出力先・Send 先 Bus まで `soloSuppressed` で閉じて無音にしてしまうこと。
- 複数 `AVAudioConnectionPoint`（Output + Aux Send）へ Fan-out する `outputMixer` の `outputVolume` でフェーダー/Mute/Solo を掛けようとすること（`AVAudioMixerNode.outputVolume` は多点 Fan-out 先に一様適用されないため、`outputMixer` に入る単一上流接続側の `AVAudioMixing.volume` / `pan` で適用する）。また Audio FX 挿抜で上流終端ノードが切り替わった際、旧終端（`inputMixer` や `instrumentNode`）に旧フェーダー値の `volume` / `pan` を残して二重に掛けること（FX 有りの `instrumentNode` は `volume = trim, pan = 0`、`inputMixer` は `volume = 1.0, pan = 0`）。
- `AVAudioUnitEffect` を `as? AVAudioMixing` で掴んで音量を掛けたつもりになること（適合せず黙って空振りする。`faderMixer` を通す）。
- `masterStrip.outputMixer` bus 0 に対して `FloorBurst` と録音・メーター用で別々に `installTap(onBus: 0)` を呼び、`AVAudioNode` の単一 tap 制約違反（ObjC `NSException`）を起こすこと。
- 外部 AU（iZotope `PluginHooksAU` → `*Core.bundle` のようなシェル遅延初期化型 AUv2 を含む）に対して、`allocateRenderResources()`（`AudioUnitInitialize`）が一度も走る前の未割当状態で `auAudioUnit.fullState` を直接読み書きすること（Core 未初期化のまま `PluginCoreCallback` が NULL 参照 SIGSEGV で落ちるか、未初期化スタブ辞書を掴む）。また一時的に `allocateRenderResources()` したまま `deallocateRenderResources()` で戻さずに `AVAudioEngine.connect` へ渡し、96kHz 等のバス形式変更で `-10865`（`kAudioUnitErr_PropertyNotWritable`）例外を起こすこと（`PluginNode.withInitializedExternalAU` で未割当の間だけ一時割当→処理→解放する）。

## Status log

- 2026-12-14: Conception 合意（2 Step で GO）に基づき Draft 作成。
- 2026-12-14: Step 1 実装（`PluginCatalog` 3 種別列挙、`PluginNode` / `MIDIFXStageBox` / `MIDIDeliveryTarget` / `BusStrip` / `MasterStrip`、DAG 閉路検査・Solo 解決、SQLite `v15-plugin-stack-and-bus` & `LlDataSnapshot` KDL、`PluginEditorWindows` UUID 管理と `PluginChainBarView`）。
- 2026-12-14: Step 2 制御核実装（`XTouchMCU` `BUSES` 0x43 デコード・LED 投影、`XTouchController` `Tracks ⇄ Buses` 1-tap 切替・タッチ保護、`InstrumentRack.activeStrip`、`KnobControllableStrip` と `FaceKnobMapping.nodeID` による Track/Bus スタック横断マクロノブ、Draft/Default UUID 再マッピング、`RotoService` / Keystage OLED / KDL / `PluginPageDefaults` 対応）。Main Window 画面側の Mixer / Inspector UI は `creo-ui` Principal Layout ベースの「シン・Main Window」エピック（`mem_1ChzXhBNELcyw3j3pKRCM7` / `mem_1ChzXhMaeBDEY7Geg9ZjKD`）へ統合。
- 2026-12-14: S4 Produce 録音・計測核実装（`MasterAudioRecorder` による RT 非ブロッキング WAV バウンス 24-bit PCM / 32-bit Float、`masterStrip.outputMixer` 単一 tap 多重化、全ストリップ `peakHold` / `clipped` ラッチと一括リセット、Audio FX 挿抜時の非終端ノード二重減衰修正）。
- 2026-12-26: `0.0 dB` 基準ゲインステージング（INST Trim、フェーダー +6 dB、`v19-inst-trim`）とステレオ・アナログ残光メーター。FX 付き Track / Bus のフェーダー・Pan・Mute が実音に効かなかった不具合を `faderMixer` で修正。
- 2026-12-30: 外部シェル遅延ロード型 AU（iZotope Ozone 11 等）の起動時 `restore` SIGSEGV（`mem_1CiX5JqV8QVpVunbcAJfBx`）を修正。未割当の外部 AU に対する `fullState` 読み書きを `PluginNode.withInitializedExternalAU`（一時 `allocateRenderResources()` → 処理 → `deallocateRenderResources()`）で保護。
