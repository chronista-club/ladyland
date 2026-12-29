# 24. Produce マルチトラック波形デッキ & 内蔵ステム音源 `Lady Tape`

> **Status**: Active
> **Related**: [spec 05](../spec/05-persistence-ssot.md)、[design 11](11-host-transport.md)、[design 16](16-builtin-instruments.md)、[design 17](17-plugin-stack-and-bus.md)、[design 18](18-shin-main-window.md)、[design 21](21-fgdp-orbit-and-multisampler.md)、[design 22](22-workspaces.md)、Creo Action `mem_1CiSW2faGLtUneqfUTJT5x`、`mem_1CiTMcoSvyhK24JeLqGuis`、`mem_1CiTV9zjmFV2bvw22EqMFN`、`mem_1CiTdw3pz8iYYkboGbHKC5`、`mem_1CiThM3aNeFUND5qxdG7fS`、`mem_1CiW9YXFrmLngW4g3DEEsm`、`mem_1CiWBmjYPEDpPZZrWVEqo1`、`mem_1CiWF7Vpnnqh1hkKDSRTnx`、`mem_1CiWJxqxxhpNczrJwEixWU`
> **対象**: `ladyland/Sources/Ladyland/Audio/StemTransportClock.swift`, `Audio/LadyTape.swift`, `Audio/ProduceSessionModel.swift`, `ProduceStemDeckView.swift`, `PanRotaryKnob.swift`, `GlobalStageBarView.swift`, `TrackEditView.swift`, `BusEditView.swift`, `XTouchController.swift`, `XTouchMCU.swift`, `XTouchProjection.swift`, `Audio/InstrumentRack.swift`, `Audio/RackDatabase.swift`, `AppState.swift`, `ladyland/Tests/LadylandTests/ProduceStemDeckTests.swift`, `ProduceSessionAndXTouchTests.swift`

バンド演奏のパート別録音（マルチトラックレコーダーの頭揃い WAV 群、および iPhone / Mac 等の別デバイス Air 録り音声・動画）を **`Produce` ステージ中央**に一括で並べ、全トラック完全サンプル同期で同時再生・頭合わせをしながら、その場でヴォリューム・Pan・Mute/Solo（および既存の Audio FX チェーン・Bus・Master WAV バウンス）を使ってミックスできるようにする。

## アーキテクチャ

```mermaid
flowchart LR
    FILES["複数音声 / 動画ドロップ<br/>(.wav / .aiff / .m4a / .caf / .mov)"] --> IMPORT["StemBulkImporter<br/>空き T1..T64 へ自然順割当<br/>customName + BandPart 自動推論"]
    CLOCK["StemTransportClock<br/>(playGeneration + anchorSeconds + Loop)<br/>Lock-free Atomic"] -.->|"同一 render 周期で<br/>localOriginSample ラッチ"| TAPE1["T1: Lady Tape (Drums)"]
    CLOCK -.-> TAPE2["T2: Lady Tape (Bass)"]
    CLOCK -.-> TAPE3["T3: Lady Tape (Air Mic)<br/>Offset ±ms / Trim / Ø Phase"]
    TAPE1 --> CHAIN1["INST Trim → Audio FX → Fader (0.0dB) / Pan / M / S → Meter"]
    TAPE2 --> CHAIN2["INST Trim → Audio FX → Fader (0.0dB) / Pan / M / S → Meter"]
    TAPE3 --> CHAIN3["INST Trim → Audio FX → Fader (0.0dB) / Pan / M / S → Meter"]
    CHAIN1 --> BUS["Master / Bus 1–8 / Aux Sends"]
    CHAIN2 --> BUS
    CHAIN3 --> BUS
    BUS --> BOUNCE["Master FX → Output / MasterAudioRecorder (WAV Bounce)"]
```

### 1. 内蔵ステム音源 `Lady Tape`（`AUAudioUnit`, `'ldtp'` / `'CHRN'`）

`Story` の旧 `Raw Audio`（`mainMixerNode` 直結で FX・Bus・メーターをバイパスしていた経路）とは切り離し、各 Track の先頭音源席に載るプロセス内 `AUAudioUnit`（`EngineRateFollowing` 準拠）として実装する。

- **既存ミキサー基盤との 100% 統合**:
  - Track 先頭音源であるため、`INST Trim (-12…+18 dB)`、直列 `Audio FX`（AU EQ / Comp / Reverb 等）、`0.0 dB` 基準フェーダー（`+6 dB`）、`Pan`、`Mute / Solo`（`SoloResolution` による Bus 連動）、ステレオ残光メーター、Roving Cue Probe、`Bus 1〜8` & Post-Fader Aux Send、X-Touch モーターフェーダー、ROTO `MIX` / `PLUGIN`、`MasterAudioRecorder` が特別扱いなしでそのまま動作する。
  - 空きトラックに `Lady Red` 等のシンセを載せれば、バンド録音ステムを再生しながらリアルタイム演奏を重ねるハイブリッド構成もそのまま成立する。
- **ネイティブサンプルレート保持・高速並列デコード・波形ピークキャッシュ**:
  - 長尺（30 分超）の `24kHz / 44.1kHz / 48kHz` WAV 群を `96kHz / 192kHz` 出力環境で開いた際のオフライン SRC 遅延とメモリ倍増を防ぐため、`LadyTape` はソースを**元ファイルのネイティブサンプルレートのまま** `MultiSourceBuffer(uninitializedCapacity:)` へ 1MB チャンク（`262,144` フレーム）で直接読み込み、`internalRenderBlock` 側の **4 点エルミート（Catmull-Rom）補間** でエンジン出力レートへ合わせる。
  - これにより出力デバイス切替や起動時のバスレート追従（`44.1k → 96k`）でも `silenceForRateChange()` / `refreshEngineRate()` は `engineRateBits` を原子更新するだけで**バッファ破棄・再デコードを一切発生させない**。
  - `SourcePeakPyramid` はマルチコア `vDSP`（`DispatchQueue.concurrentPerform`）で集計し、`~/Library/Caches/com.chronista.ladyland/WaveformPeaks/`（`WaveformPeakDiskCache`、`.llpeaks`）へ永続キャッシュする。2 回目以降の起動・再読込では数ミリ秒でプレビュー波形を即描画し、16MB 超ファイルの `fullState` / `applyTake` 裏並列ロードおよび `importStems` の全トラック並列デコード（`LadyTapeBufferCache.loadOrJoin` single-flight 合流、上限約 2.5GB）と合わせて待ち時間を最小化する。
- **RT スレッド安全性（ゼロロック・ゼロ ARC 解放）**:
  - スカラー設定（`startOffsetSeconds`, `trimInSeconds`, `trimOutSeconds`, `phaseInverted`）は `Synchronization.Atomic<UInt64>` で保持し、ドラッグ中もヒープ確保なしで即時反映する。
  - `MultiSourceBuffer` の差し替えは `Unmanaged.passUnretained` ポインタ＋書き込み世代番号 `writeGen` と RT 側応答世代 `rtAckGen` の退役キューで行い、RT スレッド上でロック取得も Swift ARC の `release` / `deinit` も一切発生させない。

### 2. ロックフリー・サンプル同期クロック（`StemTransportClock`）

- `InstrumentRack` が 1 つの `StemTransportClock` を所有し、ラックに載るすべての `LadyTape` に注入する。
- `play()` / `seek()` / `setLoop()` のたびに `playGeneration` を原子的に進め、次のオーディオレンダー周期で全トラックの `LadyTape` が一斉に自身の `timestamp.pointee.mSampleTime` を `localOriginSample` としてラッチする。これによりライブ出力でも `renderOffline` でも全ステム間のサンプルずれは **厳密に 0 サンプル** となる（再生途中に追加装填されたトラックは `currentElapsedSamples` から途中合流する）。
- Loop 有効時（`loopEnabled && loopEnd > loopStart`）は再生位置が `loopEnd` に達したサンプルで `loopStart + (pos - loopStart) % loopSpan` へサンプル単位で折り返す。

### 3. Air 録り頭合わせモデル（非破壊オフセット・トリム・位相反転 `Ø`）

タイムライン時刻 `t`（秒）に対するファイル内再生時刻 `fileTime` を単一式で定義する:

```
fileTime = t - startOffsetSeconds
```

- **`startOffsetSeconds`**（正負対応、既定 `0.0`）:
  - `+1.250s`: タイムライン `1.250s` からファイル先頭が鳴り始める（レコーダーより遅れて録音開始した Air 素材）。
  - `-2.400s`: タイムライン `0.000s` 時点でファイルの `2.400s` 地点が鳴る（レコーダーより先に回し始めた Air 素材）。
  - サブサンプル端数は 4 点エルミート（Catmull-Rom）補間で読むため、`±0.1ms / ±1ms` の位相追い込みおよび異サンプルレート再生が滑らかに効く。
- **`trimInSeconds` / `trimOutSeconds`**（非破壊前後トリム）:
  - `fileTime < trimInSeconds` または `fileTime >= trimOutSeconds` の区間は無音化し、境界の内側 `3ms`（`0.003s`）にコサイン／線形マイクロフェードを掛けてクリックノイズを防ぐ。
  - 左端 `trimInSeconds` を動かしても `startOffsetSeconds` は不変なため、**一度合わせたスネア等の同期タイミングを崩さずにカウント前の雑音だけを切り落とせる**。
  - タイムライン上の可視クリップ区間は `[startOffsetSeconds + trimInSeconds, startOffsetSeconds + trimOutSeconds]` となる。
- **`phaseInverted`（位相反転 `Ø`）**:
  - 出力サンプルに `-1.0` を掛ける。Air マイクとライン／近接マイクの位相干渉解消に使う。
- **`clipGainDB`（非破壊素材ゲイン `-60…+36 dB` ＆ ワンクリック Normalize `-6.0 dBFS`）**:
  - 32-bit Float レコーダーの `+0 dBFS` 超え記録（例: `+20〜+40 dBFS`）や小音量 Air 録り（`-30 dBFS` 等）を、元ファイル不変かつダイナミクス圧縮（音潰れ）ゼロの単一定数倍率 `clipGainLinear` として Audio FX・フェーダー・メーターの最前段で適用する（波形描画 `LadyTape.waveformPeaks` も同倍率に連動）。
  - `SourcePeakPyramid.maxAbsPeak`（`coarse` 段の `vDSP` 集計、30 分超でも `< 0.05ms`）から素材ピークを即座に求め、新規読込時に `> 0 dBFS` の 32-bit Float 素材は自動で `-6.0 dBFS` へ初期設定するほか、個別 `Norm` ボタンおよび上部 `適正音量 (-6dB)` メニューで既存セッションも一括正規化（＋フェーダー `0.0 dB` 基準リセット）できる。

### 4. `Produce` マルチトラック波形デッキ UI（`ProduceStemDeckView`）

`Produce` ステージの中央を **`[ Stems（波形デッキ） ⇄ Plug-in（個別 AU 画面） ]`**（既定 `Stems`）とし、既存の `downEdge`（`Mini Mixer`）および `upEdge` / 左 Peek（`Master WAV Bounce`・`Clip` 監視）と 1 画面で連携させる。

- **一括ドロップ (`StemBulkImporter`)**:
  - 複数ファイルまたはフォルダのドロップ／ファイル選択で、自然順ソートしたファイルを空きトラック `T1..T64` へ順番に装填し、拡張子を除いたファイル名を `slot.customName` に設定、`BandPart` を自動推論する（既存の使用中トラックは上書きしない）。巨大 WAV 群の待ち時間と容量消費を避けるためファイルはその場で参照する。
- **誤爆しないジェスチャ分離**:
  - **上部タイムルーラー**: クリックで即シーク、横ドラッグで Loop 区間設定。
  - **波形クリップ上部グリップ帯**: 横ドラッグで `startOffsetSeconds` を移動（通常の波形クリックで揃っているトラックが誤ってズレる事故を防ぐ）。
  - **クリップ左右端ハンドル**: `trimInSeconds` / `trimOutSeconds` の非破壊トリム。
  - **波形本体クリック**: トラックを選択しつつその位置へシーク。
- **その場でのヴォリューム・270° Pan ロータリーノブ・2段コンパクト左ヘッダ**:
  - トランスポート（先頭／Loop頭戻し・`▶/⏸` 再生/一時停止トグル `Space` キー・停止 `Esc`・時刻カウンタ・`Loop` トグル）は **`upEdge` (`GlobalStageBarView`) に一本化**し、`Produce` 中央上部バーはモード切替・セッション選択・`適正音量 (-6dB)`・`− Fit +`・`音源追加…` のみに凝縮する。
  - 各レーン左ヘッダは通常時 **2 段コンパクト（`76pt` 高）** とし、1段目に **パート色・トラック名・Mute `M`・Solo `S`・FX・`[調整▾]` トグル**（閉じていても `Ø` / オフセット適用中は状態バッジを表示）、2段目に **`0.0 dB` 基準の広ストローク Volume スライダー・12時センター刻み付き 270° バイポーラ `PanRotaryKnob`（真ん中 `C`、ドラッグ回転・`Shift` 微調整・ダブルクリック/`C`クリックで中央リセット）・ステレオ残光メーター** を置く。`[調整▾]`（またはルーラー左の `[全調整▾]`）を開いた行のみ `Clip / Norm` 段と `Offset ±ms / Ø / 頭揃え / 削除` 段（`118pt` 高）を展開する。

## データモデルと永続化

- **単体トラック状態 (`LadyTape.fullState`)**:
  - `LadyTape` は `AUAudioUnit.fullState`（`"ladyTapeVersion": 1`, `"filePath"`, `"startOffsetSeconds"`, `"trimInSeconds"`, `"trimOutSeconds"`, `"phaseInverted"`, `"clipGainDB"`）に状態を保持し、既存の `blob`・ドラフト棚と往復する。
- **Workspace 配下マルチセッション (`ProduceSessionBook` / SQLite `v20-produce-sessions`)**:
  - 同一バンド／同一編成で録音した複数セッション（`Session 1` / `Session 2` …）を **1 Workspace 内でミキサー卓（各トラックの Audio FX チェーン・INST Trim・出力先・Bus 1〜8 / Aux Send）を共有したまま切り替えられる**よう、`workspaceState.produceSessions`（および `.lldata` の `produceSessions` ノード）に `ProduceSessionBook` JSON を保持する。
  - 各 `ProduceSessionRecord` はトラックごとの音声リール（`filePath`, `customName`, `explicitPart`, `startOffsetSeconds`, `trimInSeconds`, `trimOutSeconds`, `phaseInverted`, `clipGainDB`）とミックスバランス（`gain`, `pan`, `mute`, `solo`）、および `playheadSeconds` / Loop 区間を持つ（旧フォーマット JSON で `clipGainDB` が欠落している場合は `0.0 dB` で後方互換復元する）。
  - **既存データのゼロロス自動引き継ぎ**: `produceSessions == NULL` の既存 Workspace を開いた際は、その時点で載っている `LadyTape` スロット群から自動的に `Session 1` を生成する。
  - **卓共有と高速切替**: `+ 新規セッション` は `LadyTape.unloadFile()` で音声リールのみを外して `LadyTape` ノード・Audio FX・Bus Send・基準 Gain/Pan を卓に残し、次のファイル一括ドロップ（`StemBulkImporter`）では空リールの `LadyTape` 席を最優先で再利用する。デコード済み `MultiSourceBuffer` はプロセス内 LRU キャッシュ（`LadyTapeBufferCache`、上限 32 本 / 約 2.5 GB、レート非依存の `(path, size, mtime)` キー）に保持され、`Session 1 ⇄ Session 2` を `< 1ms` で切り替える。

### 5. X-Touch × `Produce` 双方向ミキサー連動

- **`loadedStemSlots` への 1:1 直結バンク (`stemBankStart`) & チャンネル個別スキップ (`disabledChannels`)**:
  - `T1〜T9` に既存のライブ用シンセが居て、インポートしたステムが `T10〜T21` に並んでいる Workspace でも、`Produce`（`Stems` 面）表示中は X-Touch の有効物理チャンネル（既定 `Ch 1〜8`）が自動的に **`rack.loadedStemSlots` の先頭から詰めて**直結する（次ページは `FADER BANK ◀/▶` で有効チャンネル数単位で移動、`BUSES (0x43)` で `Bus 1〜8` と 1-tap 往復）。
  - 物理モーターフェーダーの一部（例: `Ch 1〜3`）が渋い／故障している個体のための機材退避設定として、`Settings → MIDI 機材`・`X-Touch / Mixer Surface`・`Produce` 上部 X-Touch ピルのポップオーバーから `Ch 1`〜`Ch 8` を個別に ON/OFF（スキップ）できる。設定は曲データ（SQLite / `.lldata`）を汚さず **この Mac ローカルの `UserDefaults`（`ladyland.xtouch.disabledChannels`）のみに保存**され、OFF にした物理チャンネルは常時パーク（`-∞` 待機・LCD/LED 消灯・入力無視）される。
  - 各波形レーン左ヘッダに現在割り当たっている **`XT1`〜`XT8`** バッジ（例: `Ch 1〜3` スキップ時は `XT4`〜`XT8`）を表示し、実機フェーダー操作中（静電タッチ中およびタッチレス移動後 350ms 窓の `isChannelActive`）はハイライトする。LCD 背景色は `rotoColor` 未設定時に `BandPart` アクセント色へ自動フォールバックする。
- **双方向同期・タッチレスフェーダー耐性・トランスポート拡張**:
  - 画面 ⇄ X-Touch 間でモーターフェーダー・V-Pot Pan リング＆プッシュ中央リセット・Mute・Solo・Select・Master フェーダーに加え、`PLAY (0x5E)` / `STOP (0x5D)` / **`CYCLE (0x56)`（Loop トグル＋LED 連動）** / **`Jog Wheel (CC 0x3C)`（再生カーソル前後スクラブ）** が双方向に同期する。
  - Behringer X-Touch 実機では導電キャップ感度・接地・ESD 保護素子個体差により静電タッチ Note (`0x90 0x68..0x70`) が出ないまま 14-bit Pitch Bend (`0xE0..0xE8`) だけが届くチャンネル（および `touch` より数発先行する `.fader`）が存在し、また本体ファームウェアはタッチ無し移動が約 0.5 秒続くと内部モーターサーボを強制 ON にする。そのため `XTouchController` は **ホスト起点モーター送信直後 `200ms`（`hostMotorEchoSuppressionWindow`）の間だけ未タッチ `.fader` を抑止**し、通常時のタッチレス移動では ① 15-byte `lcd.<ch>.1` SysEx 更新を `120ms` 保留して **3-byte `XTouchMCU.fader` エコーだけを最優先即送（`urgentFaderChannels`）** し、② 連続移動中（2 発目以降・前回目標追い越しまたは反転時のみ）はアプリ内音量を実位置に保ったままモーター目標値だけを進行方向へ `35ms` 予測分（`0.6%〜2.2%`）先行アシストさせ、停止 `120ms` 後に実位置と最終 LCD `%` へピタッと収束させることで、引き戻し・ブレーキ感・自走ループを同時に防ぐ。

## やってはいけない

- 波形本体の単クリック／縦スクロール操作に `startOffsetSeconds` の横移動を割り当て、レコーダーで頭が揃っているトラックを誤クリックでズラしてしまうこと（移動はクリップ上部グリップまたは明示ナッジ／ドラッグに限定する）。
- 左端トリム（`trimInSeconds`）の変更時に `startOffsetSeconds` まで逆方向へ動かしてしまい、既に合わせた曲中の同期位置をズラすこと。
- `LadyTape` の `internalRenderBlock` 内で `NSLock` / `os_unfair_lock_lock` を取ったり、`MultiSourceBuffer` の最後の強参照を RT スレッド上で手放して `deallocate()` を走らせること。
- 同一レンダー周期内で先行トラックが書き込んだ経過サンプル数（`renderedElapsedSamples`）を後続トラックの `originSampleTime` から差し引き、トラックごとに `frameCount` サンプルずつの階段状ズレを作ること（各トラックはその世代の初回ブロック自身の `mSampleTime` を直接 `originSampleTime` にラッチする）。
- `AVAudioEngine.stop()`（FX 挿抜・トラック追加・サンプルレート追従）の際に `stemTransport.reanchorForEngineStop()` を呼ばずに `mSampleTime` のリセットを起こし、再生位置のスタッター固着やレート換算ずれを招くこと。
- `loadFromAVAsset` / `decodeNativeAudioAsync` の非同期デコードで Swift Concurrency 協調スレッドプール上から `DispatchSemaphore.wait()` や `AVAssetReaderTrackOutput.copyNextSampleBuffer()`（内部 `FigSemaphoreWaitRelative`）や長尺ブロッキング I/O を直接呼んで協調スレッドプールを枯渇・デッドロックさせること（ブロッキング PCM 読み出しは専用 `OperationQueue` に隔離する）。
- 一括インポート時に既存のシンセや装填済みトラックを上書きして消すこと、または非同期インポート中に Workspace が切り替わった後に旧タスクが新 Workspace のスロットを書き換えること（`workspaceGeneration` / `contentGeneration` で打ち切る）。
- `RackDatabase` の過去マイグレーション（`v18-workspaces` 等）内で現行スキーマの `PersistableRecord`（`WorkspaceStateRow.insert(db)` 等）を使い、後続マイグレーション（`v20-produce-sessions` 等）で追加される列を `ALTER TABLE` 前に `INSERT` して旧 DB 移行を壊すこと（マイグレーション内は必ずその版時点の列を明示した SQL で書く）。
- Workspace 切替・複製の `settleCurrentWorkspace()` で `saveRack(refresh: .all, synchronous: true)` より先に `stemTransport.reset()` を呼び、保存時の `syncActiveProduceSessionFromLiveRack()` でアクティブセッションの `playheadSeconds` / Loop 区間を `0 / nil` で潰すこと（`transport(.stop)` で pause → `saveRack` 完了 → `stemTransport.reset()` の順を守る）。
- `XTouchController` の `isUsingStemBank` 時に実機投影だけを `stemBankStart` に切り替え、下部 `Mini Mixer`（`BottomStageDockView`）や `XTouchSurfaceView` に旧 `bank` を読ませて画面のストリップ列と `move()` 操作先を乖離させること（`activeTrackIndices` / `canMoveBankBackward` / `canMoveBankForward` で 3 面すべてを単一バンク情報源に揃える）。

- `LadyTape` で 30 分超の長尺ステムを出力バスレート（`96kHz / 192kHz` 等）へ毎回オフライン `AVAudioConverter` リサンプリングしたり、`silenceForRateChange()` で `activeBuffer` を破棄して `44.1k → 96k` 接続時に二重デコードを引き起こすこと（ネイティブサンプルレート保持＋RT 補間とし、レート変更時は `engineRateBits` のみ更新する）。
- `XTouchController` で静電タッチ Note (`0x90 0x68..0x70`) を `.fader` 受理の必須条件にしてしまい、タッチセンサー未発火の X-Touch 実機チャンネルで音量と内部モーター目標レジスタが更新されず物理フェーダーが旧位置へ引き戻される状態にすること、または実機由来のエコー返信にまでホスト抑止窓（200ms）を掛けて連続フェーダー操作を詰まらせること（`hardwareDrivenFaderBytes` でホスト起点モーター移動と実機エコー返信を厳密に区別する）。

- X-Touch の物理フェーダー退避設定（`disabledChannels`）を Workspace SQLite や `.lldata` に保存して他環境や曲データへ混入させたり、テスト用サンドボックス `AppState` で実機の `UserDefaults.standard` を読んでテスト結果を実行マシン状態に依存させること。
- 30fps の `playheadSeconds` 等で毎フレーム再評価される SwiftUI `View.body` 内にインラインで `Timer.publish(...).autoconnect()` を書いたり、`LadyTape.Snapshot` を `@State` にキャッシュしたまま親からの一括更新時に古い値を描画し続けること（インライン `Timer.publish` は毎フレーム新規インスタンスが生成されて購読が張り直され、33ms より長いタイマーが再生中に永久発火不能になるため、共有 `static let` Publisher と `body` 直読み `tape.snapshot()` を使う）。

## Status log

- 2026-12-28: Conception 合意（`Produce` 本籍・Phase 1「並べて同時再生しながらヴォリューム調整＋Air 頭合わせ」で GO、`mem_1CiSW2faGLtUneqfUTJT5x`）に基づき Draft 作成。
- 2026-12-28: `StemTransportClock` / `LadyTape` / `ProduceStemDeckView` / [利用ガイド](../docs/guide/produce-stem-mix.md) を実装し、Moody Blues Round 2 `COMMIT READY` で Active 化。
- 2026-12-28: Workspace 配下マルチセッション切替（`ProduceSessionBook` / SQLite `v20-produce-sessions` / `LadyTapeBufferCache`）および X-Touch × `Produce` 双方向ミキサー直結（`loadedStemSlots` 1:1 バンク・`XT1–XT8` バッジ・`CYCLE`・`Jog Wheel`）を追加（`mem_1CiTMcoSvyhK24JeLqGuis`）。
- 2026-12-28: X-Touch 実機の静電タッチ未発火チャンネル（Ch 1〜3 等）でも引き戻しが起きないよう、タッチレス `.fader` 受理・即時モーター目標値エコー返信・ホスト起点モーター送信直後 200ms 逆流抑止・`isChannelActive` バッジ点灯を追加（`mem_1CiTV9zjmFV2bvw22EqMFN`）。
- 2026-12-28: タッチレス連続移動時の 0.5 秒以降のサーボ抵抗を軽減するため、3-byte フェーダーエコー最優先送信（`urgentFaderChannels`）・移動中 120ms の `lcd.<ch>.1` SysEx 保留・自走防止ガード付き進行方向先行アシスト（電動パワステ補償）を追加（`mem_1CiTdw3pz8iYYkboGbHKC5`）。
- 2026-12-28: 30 分超の長尺ステム群のロード高速化として、ネイティブサンプルレート保持＋RT 4点エルミート補間（オフライン 96kHz リサンプリングとレート変更時再デコードの撤廃）、マルチコア `vDSP` ピーク構築＋ディスクピークキャッシュ（`WaveformPeakDiskCache` `.llpeaks`）、全トラック並列インポート＆16MB超非同期 single-flight 復元を追加（`mem_1CiThM3aNeFUND5qxdG7fS`）。
- 2026-12-29: X-Touch 実機の特定フェーダー不調時に曲データを汚さず退避できるよう、`Ch 1`〜`Ch 8` のチャンネル個別スキップ（Mac ローカル `UserDefaults` 保存、OFF チャンネルの `-∞` パーク＆入力無視、有効チャンネルへの詰め割り当て＆有効本数単位の `FADER BANK` ページ送り）を追加（`mem_1CiW9YXFrmLngW4g3DEEsm`）。
- 2026-12-29: 32-bit Float の `+0 dBFS` 超え録音や小音量 Air 録音を音潰れゼロ（等倍スケーリング）でフェーダー `0.0 dB` 基準に整えられるよう、`LadyTape` 非破壊 `clipGainDB`（`-60…+36 dB`）・波形描画連動・`SourcePeakPyramid` 瞬時ピーク算出による単体/一括 `Normalize (-6.0 dBFS)`・旧 JSON 互換セッション永続化を追加（`mem_1CiWBmjYPEDpPZZrWVEqo1`）。
- 2026-12-30: 再生中（30fps 更新中）でも一括 `適正音量 (-6dB)` 実行と同一フレームで `Clip` dB 表示・スライダー・クリップ帯バッジが即時同期するよう `ProduceStemTrackRow` の `tape.snapshot()` 直読み＆共有 `TimerPublisher` 化を行い、上部ツールバー常時 1 行化（`ViewThatFits` + `fixedSize`）と `TRACK01_01`〜`TRACK07_ST_01` がフル表示される左ヘッダ幅拡張（`348pt`）を適用（`mem_1CiWF7Vpnnqh1hkKDSRTnx`）。
- 2026-12-30: 真ん中 `C`（12時＝270°）基準のバイポーラ `PanRotaryKnob` 導入、`Produce` トランスポートの `upEdge` (`GlobalStageBarView`) 一本化（`Space` キー再生/一時停止トグル・先頭/Loop頭戻し・時刻・`Loop` 集約）、トラック左ヘッダの 2 段コンパクト化（`76pt` ⇄ `[調整▾]` `118pt`）、および R-Peek「ストリップ → インスペクタ」改名（①土台トラック層＋②チャンネル層＋③折りたたみノブ割当）を適用（`mem_1CiWJxqxxhpNczrJwEixWU`）。
