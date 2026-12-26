# 19. 全アプリ拍同期 `LadylandRhythm` ＋ 3 モード独立 Cue ＋ 単一 Roving Signal Probe

> **Status**: Implemented（Step 1。実機の聴感は実機確認待ち）
> **Related**: [design 17](17-plugin-stack-and-bus.md)、[design 18](18-shin-main-window.md)、Creo Action `mem_1CiBaMB5TUERsNyDXACFBM`、起票元決定 `mem_1CiBaGpJBeVLzyFGfeKGPG`、ブループリント `mem_1CiBYtK7mrRWm8KReK9ZnS`、Step 2（Compose Node Flow）`mem_1CiBaMXghJvwMPw4sFv6Qc`
> **対象**: `ladyland/Sources/Ladyland/LadylandRhythm.swift`, `Audio/SignalProbe.swift`, `Audio/CueOutput.swift`, `Audio/OutputDevice.swift`, `Audio/InstrumentRack.swift`, `Audio/PluginStack.swift`, `SettingsView.swift`, `WindowPlacement.swift`, `ContentView.swift`, `Meta/MetaLayerContainer.swift`

Compose ステージの演者コンテナ Node Flow（Step 2）が「エッジを選ぶとその場の音が聴ける・見える」ための音声核と、画面と音の呼吸をテンポに揃える基盤。Step 1 は**核だけ**を出す — Probe を選ぶ UI（Node Flow のエッジ・Focus Group）は Step 2 のスコープ。

## 1. `LadylandRhythm` — 秒数を書かない

UI 遷移も音声クロスフェードも、いま鳴っているテンポ × `CreoUI.CreoRhythm` の**拍数**で決める。

| プリセット | 入り / 抜け（拍） | 用途 |
|---|---|---|
| `presence` | `rhythmPresenceEnterBeats` 3.25 / `rhythmPresenceExitBeats` 2.1 | 場面転換（大きな遷移） |
| `interaction` | 0.5 / 0.25 | 選択・着地・Meta Focus の開閉 |
| `micro` | 0.25 / 0.125 | タイル掴みなど微細応答 |
| `audioCrossfadeSeconds(bpm:)` | 1/32 拍、上限 60ms・下限 10ms | Cue の Main ⇄ Probe 切替、Probe 先の付け替え |

- テンポ: UI は `AppState.playbackBPM`（`ContentView` / 別窓 Pane のルートで `\.ladylandRhythm` に注入）、render スレッドは `HostTempo.bpm`（64bit 1 語のロックフリー読み）。nil / 0 以下 / 非有限は `CreoUITokens.rhythmTempoBpm`（82.7）。
- 補間曲線は `CreoRhythm.smoothPresence`。Reduce Motion では全プリセットが `nil`（アニメーションしない）。
- Meta Focus（`MetaLayerContainer`）は `interaction` を使う。`presence` は 82.7 BPM で 2.4 秒になり、手で開閉する応答としては重い（旧 `spring(response: 0.34)` とほぼ同じ体感になるのが `interaction`）。

## 2. 単一 Roving Signal Probe（`SignalProbeController`）

`SignalProbePoint`（`Hashable` / `Sendable`）は Step 2 の Node Flow エッジがそのまま束縛するモデル。ノードは `PluginNode.id`（UUID）で指すので、並べ替え・席移動でも束縛が切れない。

```mermaid
flowchart LR
    subgraph Track["Track (0..<64, Drum = 64)"]
        MIN["trackMIDIInput"] --> MFX["trackMIDIFXOutput(node)"] --> IMIN["trackInstrumentMIDIInput"]
        IMIN -.-> INST["trackInstrumentOutput"] --> AFX["trackAudioFXOutput(node)"] --> TPF["trackPostFader"]
    end
    TPF --> BFX["busAudioFXOutput(bus,node)"] --> BPF["busPostFader"]
    TPF --> MFXO["masterAudioFXOutput(node)"]
    BPF --> MFXO --> MOUT["masterOutput"]
```

### 拾い方 — **Probe は `installTap` を一度も呼ばない**

| 観測点 | 拾い方 |
|---|---|
| `AVAudioUnit` の出力（Instrument / 各 Audio FX / Track Post-Fader / Bus FX / Master FX） | `AudioUnitAddRenderNotify` の PostRender（RT スレッド、確保・ロックなし） |
| Tap 済みミキサー（Master 出口 = `masterStrip.outputMixer`、FX 無し Bus の `inputMixer`） | 既存メーター Tap クロージャからのロックフリー分岐 `ProbeTapBranch`（`renderOffline` でも同じ分岐を通す） |
| MIDI エッジ | 席ごとの `MIDIProbeTap`。`slot.sendMIDI`・`MIDIDeliveryTarget`（CoreMIDI スレッド）・PreRender の時間駆動 aumi の 3 経路で、監視中の段だけノート On/Off を 64bit 1 語のリングへ記録 |

- `trackInstrumentOutput` は INST Trim（`InstrumentSlot.probeTrimGain`）を掛ける — render notify は音源の素の出力を拾うので、Trim 後の波形と Cue 音をここで再現する。
- Post-Fader は実効フェーダー倍率（`probeGain`、`applyGain` / `applyMix` が更新）を掛けて再現する（Pan は掛けない）。FX 無し Track は `trim × fader`、FX 有りは FX の出力に Trim が乗っているので `fader` だけ。
- 平時（`activePoint == nil`）は render notify を外し、分岐と MIDI 監視を解除する — 追加 Tap も波形コピーもゼロ（配送経路の負荷は原子読み 1 回）。
- 世代番号（`SignalProbeSink.beginGeneration`）と `producerBusy` CAS で、切替の瞬間に並走した旧 Producer の書き込みを待たずに捨てる。外した render notify の refCon は 1 秒生かしてから解放する。
- グラフ変更（`withEngineGraphMutation`・レート追従・席の入替・昇格・MIDI FX の挿抜/並べ替え・復元・出力切替）の後に `refresh()` で同じ観測点を付け直す。
- UI 読み出し: `readWaveformSnapshot(frames:)`（直近 4096 フレームの上書きリング）、`readMIDISnapshot()`（直近 256 粒）。Probe 先を選び直すと以前の粒・波形は見せない。

## 3. 3 モード独立 Cue（`CueOutputDestination`）

| モード | 耳元 | Main への影響 | 実装 |
|---|---|---|---|
| `.inPlaceMain`（既定） | いまのモニター 1 系統 | 出力境界で Main ⇄ Probe を拍クロスフェード | `engine.outputNode.audioUnit` の render notify（PostRender）で in-place 加工。手動レンダリングでは `renderOffline` の戻りに同じ加工 |
| `.sameDevicePair(startChannel:)` | 同一 IF の Out 3–4 … | なし | 同じデバイスに **2 本目の AUHAL** を立て、`kAudioOutputUnitProperty_ChannelMap` で 3–4 へ |
| `.separateDevice(uid:)` | 別 IF / ヘッドフォンの Out 1–2 | なし | 別 `AudioDeviceID` に独立した AUHAL（OS の機器セット不要） |

- 内部の Track / Bus / Master の AU チェーンは **2ch ステレオのまま**。マルチ ch を扱うのは最終ハードウェア境界（CoreAudio）だけなので、192kHz `BusFollowing` と `renderOffline` の 2ch 経路・`AVAudioEngine` のグラフには一切触れない。
- Producer → `CueStereoRing`（`Synchronization.Atomic` の SPSC、容量 65536 フレーム）→ Consumer の `AdaptiveResampler`（4 点 Hermite ＋ リング残量に比例した ±0.5% の比補正。目標残量 20ms か書き込みブロックの 2 倍）で 192k→48k などの異レートと水晶の微差を吸収する。枯れたらゼロ埋めして再プライミング。
- ガード（純関数 `CueMonitorGate`）: In-Place は **Play ステージ（`isDestructiveEditLocked`）と WAV 録音中は Cue Monitor を即自動解除**し、立て直しも拒む。独立出力は Main に触らないので常に可。
- fail-open: 同一デバイスの ch が `startChannel + 1` に満たない・UID が無い・HAL を開けない → Cue は無音（`cueRouteStatus == .unavailable`）、Main の `AVAudioEngine` は止めない。デバイスの挿抜で `revalidateRoute()`。
- 永続化: `window.kdl` の `cue-output`（`in-place` / `same-device:3` / `device:<UID>`、未保存 = In-Place）。マシン固有 = 会場の IF 構成ごと。設定 UI は `Settings > オーディオ出力 > Cue 出力先`。

## 検証の境界

- **自動テスト**（`LadylandRhythmTests`, `CueAndSignalProbeTests`）: 拍割り・テンポ解決・クロスフェード上下限・曲線単調性・Reduce Motion／永続化文字列と `window.kdl` 往復／ステレオペア列挙とチャンネルマップ／SPSC リングの順序・満杯・NaN／リサンプラの周波数維持（192k→48k、44.1k→48k、等倍）・アンダーラン・比補正／クロスフェード単調性／オフラインエンジンでの Roving Probe 段別レベル・200 回高速切替・グラフ変更中の付け直し／MIDI エッジの粒／In-Place の切替と Play・録音ガード／独立 Cue 時の Main 出力・WAV・Master メーターのビット一致（偽 HAL を注入）／ch 不足・存在しない UID・Main と同一 UID の fail-open／録音開始失敗時のガード復帰／遅延停止中の再オープン。
- **実機確認待ち**: AUHAL の `ChannelMap` による Zenith 2 / L6max の Out 3–4 出し分け、別デバイスでのクロック微差吸収の聴感、`outputNode` render notify による In-Place 切替の実時間挙動、サードパーティ AU（out-of-process 含む）への render notify。

## やってはいけない

- Probe のために `installTap(onBus: 0)` を呼ぶこと。メーター / 録音 Tap が張られたノードへの二重 `installTap` は ObjC `NSException` で即死する。Tap 済みミキサーは**既存 Tap クロージャから分岐**し、`AVAudioUnit` は render notify で拾う。
- Cue のためにグラフを `disconnect` / 再接続すること（音切れ）。
- 内部 AU チェーンや `outputNode` への接続形式をマルチ ch にすること（サードパーティ AU のマルチ ch 非対応地雷、`renderOffline` 2ch テストの破壊）。
- In-Place の差し替えを Master の Tap より**前**（`masterStrip.outputMixer` 以前）で行うこと。WAV バウンス・Master メーター・FloorBurst に Cue が混ざる。
- render notify / HAL render callback / Tap 分岐の中でヒープ確保・ロック・`@MainActor` への同期ホップをすること。
- 外した直後に render notify の refCon（`ProbeRenderContext` 等）を解放すること（render スレッドが握っている可能性がある）。
- Cue 出力デバイスを開けない・抜かれたときに Main の `AVAudioEngine` を止めたり再起動したりすること（fail-open）。
- `.separateDevice` の UID がいまの Main 出力デバイスと同じなのに Cue 用 AUHAL を開くこと。CoreAudio は同一デバイスのクライアントを加算するので、Out 1–2（= PA）に Cue が重なる（`resolveDeviceRoute` で拒み `.unavailable` に倒す）。
- 遅延停止中（フェード待ち）の旧 Cue 出力を残したまま新しい Cue 出力を開くこと（`CueStereoRing` の読み手が 2 つになる）。

## Status log

- 2026-12-20: Step 1 実装（`LadylandRhythm`・`SignalProbeController`・3 モード Cue・`Settings > オーディオ出力 > Cue 出力先`・`window.kdl` 永続化）。
- 2026-12-26: `trackInstrumentOutput` に `probeTrimGain` を反映。既知の課題だった「FX 付き Track / Bus のフェーダーが実音に効かない」を解消（design/17 §2.5）。
