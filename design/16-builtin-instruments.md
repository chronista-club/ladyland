# 16. 内蔵楽器 — Poly / MPE とスタータードラム

> **Status**: Draft（実機の聴感・UI・鍵盤確認待ち）
> **Related**: [design 06](06-ladyland-app.md)、`mem_1ChmJKa3ZTvpBFo4fE2drs`、`mem_1ChmKGw49LvSYi9ZR6XRfw`、`mem_1CiQFH5dWHDprpc1FD3PB2`、`mem_1CiQQk4c3CYnLqiS5hvMeZ`
> **対象**: `ladyland/Sources/BuiltinDSP/`、`Audio/BuiltinSynthAU.swift`、`Audio/SynthParameters.swift`、`Audio/LadySynth.swift`、`Audio/LadyFM.swift`、`Audio/StarterDrumKit.swift`、`Audio/LadySampler.swift`、`LadySynthView.swift`、`Audio/LadyRed.swift`、`LadyRedView.swift`、`ladyland/rust-dsp/`

外部 AU が無い環境でも、Lady MPE（減算）、Lady FM（FM）、Lady Sampler（ワンショット）でコード・エレピ・ベース・ビートを演奏する。Lady MPE の `ldys / CHRN` と表示名を維持し、Lady FM は `ldfm / CHRN` として独立登録する。両方ともプロセス内 AU で、Store の外部 AU 別プロセス設定から除外する。

## ボイスと表現

- 16 個の共有プール。ch1 は同一チャンネルの複数ノートを割り当てる。MPE の ch2–16 は各チャンネルに1つの現在ボイスを持つ。
- 空き → 最古のリリース中 → 最古の発音中の順で割り当てる。同音の重複 Note On は別ボイス、Note Off は最古の押下中ボイスを1つ離す。
- スチール時は位相とフィルター履歴を残し、前サンプルとの差を5ms時定数の残差で橋渡しする。ボイスの hard reset で段差を作らない。
- ch1 Pitch Bend は ±2 半音で全体に加算。MPE member はさらに独立した ±48 半音を加算する。Poly Key Pressure は channel + note の一致したボイスだけに効く。Channel Pressure / CC74 はそのチャンネルのボイス群に効く。
- CC64 は master と member を合成して保持し、両方のペダルが離れたノートから release。CC120 / CC123 はペダル保持も解除して全ボイスを安全 release する。
- モニタ行の SwiftUI identity は channel ID ではなく固定 slot ID。ch1 和音でも16行の位置と識別子が重複しない。行ラベルは、その声が受信した MIDI channel を表示する。

## 所有と RT 境界

`BuiltinSynthAU` が AU bus、parameters、presets、UI、永続状態を持つ。`BuiltinDSP` は固定配列の C++ カーネル（Apple のイベント型のため `.mm`）で、render がボイス・位相・フィルター・delay を単独所有する。

MIDI は1024件の固定キューへ送る。複数 producer の競合は atomic flag を1回だけ試し、待たない。競合／満杯と明示消音は atomic 世代番号を進める。render は旧世代を捨てて安全 release し、新世代の Note On は保持する。producer が公開前に中断されても、後から届く旧世代ノートは発音しない。連続時刻の予約は時刻順に enqueue する。1回の呼出しに複数の MIDI 1.0 message を渡せる。Immediate + offset は consumer が初めに絶対時刻へ変換して保持する。AU の render event list はサンプル位置で MIDI / parameter / parameter ramp を適用する。

パラメータと UI 用の meter は lock-free atomic。通常変更は10msで平滑化、AU ramp は指定フレーム数で補間する。Swift の render / MIDI closure は opaque pointer だけを捕捉する。カーネルの確保と解放は AU の init / deinit に限り、ホストは render block の使用終了まで AU を所有する。RT 経路で Array / Dictionary / String、Swift ARC、ロック、Task、ファイル操作を使わない。

出力はバスの sample rate を読む `EngineRateFollowing`、時間計測は `RenderMetered` を共有する。カットオフ上限は sample rate の0.4倍、オシレータ増分は Nyquist 未満に制限する。

## 音作り

Lady MPE は PolyBLEP saw / DC 平均補正した variable pulse、帯域制限した三角波近似、3本の detuned saw、1 oct 下の sine / square sub。ADSR に連動する2-pole TPT SVF に resonance、filter envelope、key tracking、velocity / pressure / CC74 を入れる。フィルターは [Cytomic の trapezoidal SVF の解析](https://cytomic.com/files/dsp/SvfLinearTrapOptimised2.pdf)を参照し、double 精度と係数範囲の制限で扱う。

Lady FM は carrier + ratio/fine 可変 modulator + 7.01倍 tine の3 operator 構成。modulator に decay / sustain / feedback を持ち、velocity とノート別表現が index と tine を開く。高音域では index を抑制する。両音源に drive、固定 delay buffer のステレオ chorus、expression / vibrato、FM に stereo tremolo を備える。

それぞれ6個の factory preset。AUParameter の address と identifier は保存契約であり変更しない。`fullState` は全パラメータ、選択プリセット番号、形式バージョンを property list として保存する。UI の編集とプリセット切替は即通知、ホスト automation の変更は main queue の100ms poll で通知をまとめ、`InstrumentRack.onInstrumentStateChanged` から既存の SQLite 保存へ流す。

## スターターキット

`StarterDrumKit` が固定 seed の noise、pitch envelope、金属倍音を合成して48kHz mono PCM16 WAVを作る。Kick / Rim / Snare / Clap / Closed Hat / Open Hat / Low Tom / Cymbal の順。保存先は Application Support の `ladyland/starter-kit/`、テストでは任意ディレクトリを指定する。生成内容が一致すればファイルを再利用し、不一致なら atomic write で修復する。

8ファイルをすべて準備してからパッドへ入れ、最後に1回だけ保存通知する。キットのパッドは連打で頭出しする one-shot として保存する。通常の `loadSample` は従来の Play/Pause に戻す。URL と one-shot flag を `fullState` で保持し、PCM はセッションDBに入れない。

## 初回起動とトランスポート

`StarterSet` は内蔵 AU 4台と4小節の Story を組にする。Story は E.Piano を軸にパッド、ベース、ドラム、パッドの Cutoff を同一範囲に重ねる。Drums は Lady Sampler のノート割当に従う。各 Sampler が独自の FX チェーンを持ち、Track 4 のキットと既存の Sampler が同時に出力できる。

アプリの起動経路だけが自動配置を有効にする。SQLite に保存済みのラックがあれば、空のラックもそのまま復元する。初回配置では AU とキットを準備してから席を更新し、Story は既存ファイルがなければ書き込む。確認済みの手動読込では Track 1〜4 の元の楽器を Draft に保管し、Story を置き換える。

ワークスペース共通の再生・停止は Story Pane や機材と同じトランスポートを使う。Clock が途切れると、Story とホストのテンポは内部 BPM に戻る。Keystage のテンポ同期を切っている場合は、外部 BPM の表示と Story への反映は続き、AU への外部テンポ通知を止める。

## Finger Sampler 50（`'ldms'`）— SP-303 流ハンズオンサンプリング

Blueprint: Creo `mem_1CiF7JLK7NsyHCUnp4woMU`（Slice A）。8 パッドの `Lady Sampler`（`'ldsp'`、LPD8）は別物として温存し、FGDP-50 を物理コントローラにした汎用マルチサンプラーを足す。過去のセッション録音（`~/Music/Ladyland/Bounces`）から、音を止めずに **聴く → チョップ → 味付け・焼き出し → 叩く** を回す土台。Slice B（Drum Pad Orbits）はこの上に乗る。

### 層と RT 境界

| 層 | 場所 | 持ち物 |
|---|---|---|
| C++ 核 `LLMultiSampler` | `BuiltinDSP/LLMultiSampler.mm` | 64 ボイス・固定長 MIDI キュー・制御リング・三重バッファの Zone 表（最大 128）・試聴・キャプチャ |
| AU `LadyMultiSampler` | `Audio/LadyMultiSampler.swift` | ソースプール（最大 64 本）・Zone（秒で保持）・制御スレッド・Resample / Bounce・永続化 |
| `SP303Flow` | `Audio/MultiSamplerFlow.swift` | FLOW / PLAY と A1–A8 の純粋ステートマシン（音・ファイル・スレッドに触れない） |
| モデル | `Audio/MultiSamplerModel.swift` | `FgdpPadID`（26）・`MultiZone`・`MultiSamplerDocument`・Local Control フレーム・スターターキット合成・WAV |

- render / CoreMIDI は核だけを触る。確保・ロック・ログ・ファイル I/O なし。ソースはホスト所有の記述子ポインタを atomic で差し替え、解放は render の柵（`LLMSFence`）が通ってから。Zone 表は三重バッファで RT が破れた表を見ない。
- `scheduleMIDIEventBlock` は核のゲートを通る: FLOW の A1–A8 は発音せず制御リングへ、割当待機中は下部パッドの発音を止めて制御リングへ。制御スレッドが `SP303Flow` を回し、割当後に核へ直接鳴らし直す（試聴確認）。
- Note Off は `8n` と FGDP の `9n kk 00` を核の入口で一度だけ正規化する（ボイス・制御リングの両方）。
- ソースは常にエンジンレートの Float32（mono / stereo）。レートが変わったら外して作り直す（`EngineRateFollowing`）。Zone のスライスは**秒**で持ち、核へ渡すときにフレームへ直す。同じソースを複数 Zone が区間で共有する（ゼロコピー）。

### 核のボイス

`Zone` = key / velocity 範囲・`pitchKeyTrack`（0 = ドラム、1 = クロマチック）・共有ソース区間（slice / loop / デクリック fade）・`OneShot / Gate / Loop`・`chokeGroup`（1–8、3ms 直線減衰）・gain / pan / pitch / fine・ADSR（OneShot は AD、Decay 最大で減衰なし）・TPT SVF LPF・drive（tanh + 軽い量子化）・Poly AT ターゲット（Cymbal Damp / Filter / Pitch）。読み出しは 4 点 Hermite で、`pitchRatio` と `stretchRatio` をボイスに分けて持つ（Time-Stretch / Warp の差し込み枠。現状は stretch = 1 のみ）。スチールはリリース中で最小 → 最古を 2.5ms で消してから始める。

### FGDP-50 の二面（案 A）

FLOW では下部 18 パッドが発音 + Last-Hit Auto-Focus、上部が操作子:
`A1` SOURCE 試聴 / `A2` MARK（試聴中は Start → End、停止中は波形の選択。ゼロクロス / トランジェント補正）→ 次に叩いた下部パッドへ割当 / `A3` RESAMPLE（最初の発音でオートスタート、2 回目で `~/Music/Ladyland/Samples` へ WAV → 次の下部パッドへ割当）/ `A4` ORBIT REC・`A5` ERASE（押下中のみ）・`A6` QUANTIZE・`A7` CYCLE は `onTransport` で Slice B へ / `A8` PLAY。PLAY では 26 パッドすべて発音し、`A8` の Poly AT `>= 100` を約 1 秒保つか画面のトグルで FLOW に戻る。

パッドのノートは実測 **P07 Normal Rx**（26 パッド完全独立連番 `36...61`）が既定で、`SamplerTopBar` の `Pad Map` ▾ から `P01 Normal Tx`（22 音 GM、対称 4 組共有）へ切替・`Pad Learn`（A1 → M2 の順に叩く、80ms デバウンス + 既割当重複スキップ付き）で上書きできる（`fullState` に残る）。

### その他

- CTRL つまみ 8 本（Start Fine / End Fine / Pitch / Cutoff / Resonance / Drive / Decay / Level）は `AUParameterTree` で公開し、フォーカス中の Zone を指す。ホスト自動化は核の atomic に書くだけで、制御スレッドがモデルへ畳み込む。
- `bounceZoneToWAV` は別の核インスタンスで 1 Zone をオフラインレンダリングし、書き出した WAV へソースを差し替えて音作りを中立へ戻す（二重がけしない）。
- `[FGDP Local Off]` は `Bn 7A 00 / 7F`（全 16ch × 3byte 単一メッセージ）を接続検出時に自動 Off・終了時（`prepareForTermination` の `midiUse.stop()` より前）に自動 On 復帰させる（退避路 `LADYLAND_FGDP_LOCAL_OFF=0`。手動トグルは常に有効）。
- スターターキットは 26 パッドぶんをエンジンレートで直接合成する（HH 3 枚はチョーク 1、シンバルは Cymbal Damp）。
- 画面は非チカチカ: 発音で動くのはパッドの小さなドットの輝度だけ。区画は直角、押せるものだけ角丸。
- 保存（`onStateChanged`）は永続状態が変わる効果のときだけ。叩くたびのフォーカス移動では呼ばない。

検証は `LadyMultiSamplerTests`（核の発音・Hermite・ゼロコピースライス・チョーク・Note Off 正規化・Poly AT・ゲート・スチール・FLOW の全遷移・AU 経由の Live Chop / Resample / Erase / PLAY 復帰・Bounce・fullState 往復・CTRL つまみ・Local Control・レート追従）。実機（FGDP-50 の実ノート番号、Poly AT の出方、Local Control の受信チャンネル、聴感と負荷）は lead の確認。

## Lady Red（`'ldrd'`）— 4 Slot の 2-Osc 相互変調 + Morph

Blueprint: Creo `mem_1CiQFH5dWHDprpc1FD3PB2`。硬い 2-Osc 相互変調バーチャルアナログと、倍音 Ratio・リング Morph を 1 台にした純数式の楽器。`Lady MPE` / `Lady FM` とは核から別（`LLRed`）で、互いの番地と保存に触れない。Wavetable は数式から自前で作り、PCM と外部の波形ファイルは持たない（v2 は Creo `mem_1CiQQk4c3CYnLqiS5hvMeZ`）。

### 層と所有

| 層 | 場所 | 持ち物 |
|---|---|---|
| Rust 核 `lady_red_dsp` | `ladyland/rust-dsp/`（C ABI は `BuiltinDSP/include/LLRed.h`） | 4 Slot × 16 ボイス、MIDI キュー、パラメータ・Morph Δ・Slot on/off・フォーカスの atomic、画面用ミラー |
| 殻 `LLRedShim.mm` | `BuiltinDSP/` | `AURenderEvent` と `AudioBufferList` をほどいて核へ渡すだけ |
| AU `LadyRed` | `Audio/LadyRed.swift` | パラメータ木（フォーカス中の Slot）、投影、プリセット、保存 |
| 画面 | `LadyRedView.swift` | 860×520 の 1 枚。20Hz で核を写し、変わったときだけ描く |

- 核は依存クレート 0 の独立した `staticlib`（直下の旧 `cortex` workspace には入らない）。`scripts/build-rust-dsp.sh` が `.a` を作り、`Package.swift` が絶対パスでリンクする。SwiftPM は `.a` の更新に気づかないので、スクリプトがシムの時刻を進めてリンクし直させる。
- `Shared`（どのスレッドからでも。atomic と、producer フラグと Release / Acquire の番号で受け渡す MIDI キュー）と `Engine`（render 専有）を型で分ける。render 中の確保ゼロは、確保を数えるアロケータで `cargo test` が固定する。`panic = "abort"`。
- C++ 版からの移植は、240 通りの乱数音色・約 1,480 万サンプルを両方に流して最大差 7.5e-9 を確認した（2026-12-26、旧波形の範囲）。
- パラメータの範囲・初期値・対数・段つきの別は核の表（`LLRedInfo`）が唯一の正。Swift は写しを持たない。
- MIDI キューの規律（1 回だけ試す producer、世代番号での取り消し、相対時刻の固定）は上の「所有と RT 境界」と同じ。ボイス割当は **`ch1〜16` の全チャンネルで Slot あたり 16 音フルポリフォニック**（MPE の 1ch=1声は `Lady MPE` の領分であり、Keystage 等が `ch10` 等で送っても 16 音和音が鳴る）。Pitch Bend は全チャンネル標準 `±2` 半音、Poly AT は `(channel, note)` 一致のボイスごとに独立変調する。CC120 だけはボイスを約 6ms で切る（リリースを待たない。Ring Mod が DC を作っていた場合は DC 除去の戻りが数十 ms 残る）。
- 押している間に波形・種別・Unison を替えたときの段差も、スチールと同じ 5ms の残差で橋渡しする。
- 制御値（EG・LFO・Morph・係数）は 16 サンプル（100kHz 超は 32）ごとに計算し、間を直線で繋ぐ。Amp EG はサンプルごと。イベントは区間を切ってサンプル位置で適用する。

### 音

`OSC 2 →(FM / Sync / Ring)→ OSC 1 → Mix → '95 Bite → SVF → Distortion → Amp → Slot`

- OSC は PolyBLEP / PolyBLAMP。Hard Sync の段差は高さを測って前後 2 サンプルで丸めるので、OSC 段に 1 サンプルの遅れがある。Nyquist に届くオシレーターは折り返さず消す。FM 中は変調で速くなった位相の幅で丸める。
- `osc2Pitch` は半音モードでは**ノブが半音刻み、Morph と Mod Env は連続**。Ratio モードでは Morph も含めて 15 個の倍率にスナップする。OSC 2 が Noise のとき `osc2Fine` は色になる。
- `'95 Bite` は約 28kHz のサンプルホールド + 粗い量子化 + BLEP の軽減。刻みは秒で持つので、96kHz でも 192kHz でも同じ周波数に像が出る（テストで固定）。
- Unison は 1 ボイスの中で 1 / 2 / 4 組を回す。ポリ数は減らない。
- 24dB LP は共振を 1 段目だけに持たせる（2 段とも持たせると山が二重になって暴れる）。
- Wavetable は 8 バンク × 32 フレーム × 10 段のミップマップ。倍音の振幅と位相を式で書き、上半分に Lanczos σ を掛けて Radix-2 の逆 FFT で 1 周期にする。フレームごとにピークを 1 に揃え、DC は持たない。プロセスで 1 回だけ（最初の Lady Red を作るときに）生成し、全ボイスで読む。
- 段 k の倍音は `512 >> k` 本。位相の増分から**折り返さない段だけ**を選び、上限の手前 15% で次の段へ渡す。FM 中は変調で速くなった幅で選ぶ。読みは Catmull-Rom、フレーム間は直線。
- 表（`wtTable`）と位置（`wtPos`）は 2 つの OSC で共有する。`wtPos` は Morph の対象で、Mod Env / LFO の `PW` 行きも効く。
- LFO は Slot ごとに回り続け、ノートはその位相を引き継ぐ。以後はボイスが持つので、LFO Rate も鍵ごとに Morph できる。
- 音量: 全プリセットの 3 和音が 0 dB 基準で -10…-1 dBFS（実測値は `LadyRedTests` が印字する）。合算後に 6Hz の DC 除去と、±0.6 から先だけを丸めるソフトクリップ。

### Morph

`実効値 = clamp(ベース + ΔWheel·wheel + ΔAT·aftertouch + ΔVel·velocity)` を**正規化空間**（対数パラメータは対数）で足す。Δ は Slot × ソース × パラメータ。段つきのパラメータには付かない。

- Wheel は CC 1 と CC 116（Keystage の退避先）と画面のスライダーが 1 つの値を共有し、最後に動いた方が勝つ。演奏位置なので保存しない。
- Aftertouch はノートごとに `max(channel pressure, poly pressure)`。

### フォーカスと投影

`AUParameterTree` はフォーカス中の Slot を指す 41 個の固定番地（39 = `wtTable`、40 = `wtPos` は v2 で末尾に追加）。0–7 が P1（Cutoff / Resonance / Filter Env / FM / Osc 2 Pitch / Mod Env / '95 Bite / Filter Decay）。番地と `fullState` のキー（case 名）は保存契約で、足すときは末尾へ。

`setFocusedSlot` は核のフォーカスを替えてから 41 個へ新しい Slot の値を書き、observer（ROTO のモーターなど）へ知らせる。この区間、**投影しているスレッドからの**書き戻しだけを核が捨てる。別スレッドの本物の編集は通る。続けて `onProjected` が、この楽器を指す Keystage などの絶対値ノブのピックアップを仕切り直す（掴んだままだと新しい値がノブの物理位置へ飛ぶ）。

保存の知らせは、ノブと自動化では値が止まってから 1 回だけ出す（動き続ける間は 30 秒に 1 回）。Slot・プリセットの操作は即時。

`fullState` は `ladyRedVersion` / `selectedPreset` / `focusedSlot` / `ladyRedSlots`（4 枚ぶんの on/off・ラベル・全値・0 でない Δ）。欠けた値は初期値で埋め、全 Slot が off の保存は A を点ける。

### 画面と静寂計器モード

波形とフィルター種別は線アイコン（`LadyRedGlyph`）で、名前はヘルプと読み上げが 3 言語で持つ。右上の `Aa`（`ladyland.ladyRed.showLabels`）を切ると見出しとノブの名前・数値が消える。

- 隠すのは `opacity` だけで、枠は残す。残るものが 1 画素も動かないことを画素比較で固定する。
- 浮かぶのは、ホバー中・ドラッグ中のノブと、直近 1.2 秒に値か Morph の幅が動いたノブ（`LadyRedTouchGlow`。20Hz の写しの差分なので ROTO / Keystage / 自動化でも出る）。Slot・プリセットの切替や、1 コマで 9 個以上動く入れ替えでは点けない。
- 選択肢のメニューは `.popUpMenu`。SwiftUI の `Menu` は拡大縮小した別窓でクリックを取りこぼす。

## 検証と制限

`BuiltinInstrumentsTests` は和音、MPE/Poly AT の分離、ペダルとスチール、全プリセットの有限な出力と state 往復、in-process load、保存通知、レート追従、MIDI予約・溢れ、キット生成・再読込・発音・連打を検証する。既存 `RenderBenchTests` に FM を加え、release / 16 voices のコストを測る。Lady Red は `LadyRedTests` と核の `cargo test`、Slot を重ねた `RenderBenchTests`。

インストール版の FocusPane 表示、Keystage / Numa / MiniLab の演奏、音色の聴感とライブ負荷は lead の実機確認。lane から `build-app.sh --install / --reinstall / --run` を実行しない。

## やってはいけない

- MPE の channel index を全ボイスの配列 index とみなすこと（ch1 が単音になる）。
- FM をカタログだけに追加し、in-process 除外や engine rate 追従を忘れること。
- AU observer から保存・Task・Swift の参照所有を RT に持ち込むこと。
- ドラムの連打を既存の長尺クリップの Play/Pause と同一扱いすること。
- Finger Sampler 50 の render / MIDI 経路で Swift の状態（Zone 配列・ソース表）を直接読むこと。渡すのは核の三重バッファと記述子ポインタだけ。
- `9n kk 00` を Note On として扱うこと（FGDP-50 は `8n` を送らない）。
- Lady Red のパラメータ範囲を Swift に写すこと、Slot の値を `AUParameter` 側に覚えさせること（正は核の 4 Slot）。

## Status log

- 2026-12-07: 共有16ボイスの Poly/MPE、2系統のシンセ、AU保存・UI、決定論的スターターキットを追加。実機確認は lead に分離。
- 2026-12-15: 初回スターターセット自動配置・メニュー再読込・内部 BPM ステッパー & MIDI Clock 自動フォールバックをシン・Main Window (`GlobalStageBarView` / 直列プラグインスタック) へ統合（`mem_1ChmKGw49LvSYi9ZR6XRfw`）。
- 2026-12-22: Finger Sampler 50（`'ldms'`）を追加 — C++ 核 `LLMultiSampler`、SP-303 FLOW / PLAY、Live Chop・Resample・Zone Bounce、FGDP-50 Local Control、26 パッドのスターターキット（Slice A、`mem_1CiF7RrdgupFudJ2YCqG1g`）。
- 2026-12-22: `Lady MultiSampler` を **`Finger Sampler 50`** に改名（FGDP-50 専用。`'ldms'` / `LadyMultiSampler` クラスは据え置き）。LPD8 用 `Lady Sampler`（`'ldsp'`）とは別楽器として住み分ける（design/21 §6.1）。
- 2026-12-26: Lady Red（`'ldrd'`）を追加 — C++ 核 `LLRed`、4 Slot 重ね発音、リング Morph、専用パネル（`mem_1CiQFH5dWHDprpc1FD3PB2`）。実機試奏は lead に分離。
- 2026-12-26: Lady Red v2 — 核を C++ から Rust（`ladyland/rust-dsp/`）へ移植、自前 Wavetable 8 バンク、プリセット 2 種追加（計 8）、線アイコンと静寂計器モード（`mem_1CiQQk4c3CYnLqiS5hvMeZ`）。実機試奏は lead に分離。
- 2026-12-27: Lady Red のファクトリープリセットを 8 → 16 音色へ拡充（Jazz / Hip-Hop / Indie / Rock の生音バンド向け 8 音色を追加）。
