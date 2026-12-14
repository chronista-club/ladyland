# 16. 内蔵楽器 — Poly / MPE とスタータードラム

> **Status**: Draft（実機の聴感・UI・鍵盤確認待ち）
> **Related**: [design 06](06-ladyland-app.md)、`mem_1ChmJKa3ZTvpBFo4fE2drs`、`mem_1ChmKGw49LvSYi9ZR6XRfw`
> **対象**: `ladyland/Sources/BuiltinDSP/`、`Audio/BuiltinSynthAU.swift`、`Audio/SynthParameters.swift`、`Audio/LadySynth.swift`、`Audio/LadyFM.swift`、`Audio/StarterDrumKit.swift`、`Audio/LadySampler.swift`、`LadySynthView.swift`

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

## 検証と制限

`BuiltinInstrumentsTests` は和音、MPE/Poly AT の分離、ペダルとスチール、全プリセットの有限な出力と state 往復、in-process load、保存通知、レート追従、MIDI予約・溢れ、キット生成・再読込・発音・連打を検証する。既存 `RenderBenchTests` に FM を加え、release / 16 voices のコストを測る。

インストール版の FocusPane 表示、Keystage / Numa / MiniLab の演奏、音色の聴感とライブ負荷は lead の実機確認。lane から `build-app.sh --install / --reinstall / --run` を実行しない。

## やってはいけない

- MPE の channel index を全ボイスの配列 index とみなすこと（ch1 が単音になる）。
- FM をカタログだけに追加し、in-process 除外や engine rate 追従を忘れること。
- AU observer から保存・Task・Swift の参照所有を RT に持ち込むこと。
- ドラムの連打を既存の長尺クリップの Play/Pause と同一扱いすること。

## Status log

- 2026-12-07: 共有16ボイスの Poly/MPE、2系統のシンセ、AU保存・UI、決定論的スターターキットを追加。実機確認は lead に分離。
- 2026-12-15: 初回スターターセット自動配置・メニュー再読込・内部 BPM ステッパー & MIDI Clock 自動フォールバックをシン・Main Window (`GlobalStageBarView` / 直列プラグインスタック) へ統合（`mem_1ChmKGw49LvSYi9ZR6XRfw`）。
