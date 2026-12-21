# Ladyland MIDI 機材 — 送受信・SysEx・外部コントロール能力台帳

スタジオ・ライブで使用する全 MIDI 機材（electric ladies）について、**「機材から何が送られてくるか（Tx）」「ホスト（Ladyland）からどこまで外部制御できるか（Rx / SysEx / Serial）」** を横断整理したマスターリファレンス。

個別機材の一次資料ノート:
- **ROTO-CONTROL**: [docs/roto-control/protocol.md](roto-control/protocol.md) ／ [admin-port.md](roto-control/admin-port.md)
- **Keystage**: [docs/keystage/README.md](keystage/README.md)
- **X-Touch**: [docs/xtouch/README.md](xtouch/README.md) ／ [design/11-xtouch-surface.md](../design/11-xtouch-surface.md)
- **FGDP-50**: [docs/fgdp-50/README.md](fgdp-50/README.md) ／ [midi-implementation.md](fgdp-50/midi-implementation.md)
- **ZOOM L6max**: [docs/l6max/README.md](l6max/README.md)
- **LPD8 mk2**: `ladyland/Sources/Lpd8Kit/Lpd8SysEx.swift` ／ `Lpd8Program.swift`

---

## 1. 全機材横断マトリクス

| 機材 (`gearID`) | CoreMIDI ポート名 | 入力 Tx (機材 → Ladyland) | 外部出力・表示制御 Rx (Ladyland → 機材) | SysEx / 特殊プロトコル | 現在の統合状態 |
|---|---|---|---|---|---|
| **Melbourne Instruments ROTO-CONTROL** (`roto`) | `Roto-Control` | 14bit ノブ CC (12–19 + 44–51)・スイッチ (20–27)・Transport (28–35)・タッチ (52–59)・モード/スクロール SysEx | **モーターノブ位置・各ノブ LCD 名(13B)/色/一時値(`0A 18`)・MIX VU メーター(ch16 CC65–80)** | **SysEx `F0 00 22 03 02`** (`0A` GENERAL / `0B` PLUGIN / `0C` MIXER) ＋ **USB CDC Serial**（setup JSON 読み書き） | **フル稼働**（`RotoKit` / `RotoService`） |
| **BEHRINGER X-Touch** (`xtouch`) | `X-Touch INT`（`EXT` は非接続） | フェーダー PB (ch1–9)・タッチ (Note `68–70H`)・V-Pot (CC `10–17H`)・Solo/Mute/Select/Bank Note | **モーターフェーダー×9・7字×2行 LCD (`12H`)・8色背景 (`72H`)・LED リング (`30–37H`)・各ボタン LED** | Mackie Control (MC/USB) SysEx `F0 00 00 66 14 ... F7` | **稼働中**（タッチ中モーター抑制・64tr/Bus 対応） |
| **KORG Keystage** (`keystage`) | `Keystage KBD/CTRL`, `Keystage CTRL`（＋`DAW IN/OUT`） | Note On・Note Off(Release Vel `1–64`)・**Poly AT (`An`)**・PB・Mod・固定位置ノブ CC (8×16p = `0–127`)・Clock (`F8`) | **OLED 9面文字表示 (`Func 28` ※FW制約で一時フラッシュのみ)**・DAW Mode LED | **SysEx `F0 42 4g 00 01 69 mm`**（`Func 40` Current Scene 即時非破壊 Push・`2B/41` BPM・`49/6F` 接続/解放）＋ MIDI-CI PE | **稼働中**（`KeystageKit`、握手後 `0x6F` 解放で本体 PAGE 維持） |
| **AKAI LPD8 mk2** (`lpd8`) | `LPD8 mk2` | パッド Note / CC / PC（PROG 切替通知なし → PROG 1–4 で番号を分散）・ノブ CC (`79–86` 等) | **艦隊唯一の 24-bit フル RGB パッド LED 一括制御 (`0x06`, 56B, 実測上限 ≈9–10fps)** | **SysEx `F0 47 7F 4C`**（`0x06` LED・`0x03` PROG GET・`0x01` PROG SET） | **フル稼働**（`Lpd8Kit` / `LedBus` completion-gated + `swapPadRows`） |
| **KORG nanoKONTROL2** (`nanokontrol`) | `nanoKONTROL2 SLIDER/KNOB`, `CTRL` | フェーダー CC (0–7)・ノブ CC (16–23)・S/M/R ボタン CC・Transport CC | **全ボタン単色 LED 点灯/消灯可**（※本体 Scene を `LED Mode = External` に設定し、同 CC `127`/`0` を `CTRL` へ送信） | SysEx `F0 42 4g 00 01 13`（KONTROL Editor Scene Dump / Native Mode） | **入力稼働中**（External LED 出力は未配線・拡張可能） |
| **YAMAHA FGDP-50** (`fgdp`) | `Finger Drum Pad` | `9n`（**Note Off は `9n kk 00` 固定、`8n` 非送信**）・**Poly AT (`An`)**・Ch AT (`Dn`)・Function CC・Ch10 Kit Bank/PC・Clock (`F8`)・`FE` | **RGB パッド LED の外部制御不可**。内蔵音源トリガー (`9n`/`8n`/`An`)・パニック消音 (CC 120/123) は受信可 | **CC 122 (`Bn 7A 00/7F`) で Local Control Off/On 遠隔切替可**。Ch10 Bank+PC で Kit 切替可。SysEx は Identity のみ (`6B 06` 実測済) | **P1 ルーティング実装済**（`.fgdp` → `routeFingerDrum`） |
| **ZOOM LiveTrak L6max** (`l6max`) | `L6max Mixer Control Port`（`Editor Port` は開かない） | エンコーダ CC・Sound Pad Note (`60/62/64/65`)・Scene PC (`0–3`) | **Level (CC81–88)・Pan (73–80)・EQ・Send・Mute・`USB 1/2, 3/4` 点灯 (CC113/114)・EFX (117)・Comp (119)・Scene A–D (PC 0–3)** | 公式 SysEx なし（双方向 CC / PC）。`Editor Port` に非公式 `F0 52` あり（触らない原則） | **USB 音声稼働中**（MIDI 卓制御は仕様確定済・拡張可能） |
| **Arturia MiniLab mkII** (`minilab`) | `Arturia MiniLab mkII` | 25 鍵 Note・PB・Mod (CC1)・16 エンコーダ CC・16 パッド Note/CC | **16 パッド LED カラー（8色）をリアルタイム変更可** | **SysEx `F0 00 20 6B 7F 42 02 00 10 7n cc F7`**（`n`=`0..F` Pad 1–16, `cc`=`00`消/`01`赤/`04`緑/`05`黄/`10`青/`11`紫/`14`水/`7F`白） | **鍵盤 2・ノブ稼働中**（パッド LED は拡張可能） |
| **Numa Compact X SE / MARU01** (`numa` / `generic`) | `NCXse keyboard`（`-controller` は遮断）/ `MARU01` | 鍵盤 Note・AT・PB・Mod (CC1)・Damper (CC64) | なし（演奏入力専任） | Numa `-controller` は ch1/2 重複と CC7/121/123 バースト防止のため意図的に非接続 | **稼働中**（`secondKeyboard` / `genericKeyboard`） |

---

## 2. アーキテクチャ上の設計指針

### 2.1 SSOT と同期モデルの 3 分類

1. **Host Push 型（Ladyland が SSOT）**
   - **Keystage**: `Func 40` で `current scene data` を直接上書き（`Func 11` Write を送らない限り電源 OFF で元に戻る非破壊運用）。
   - **X-Touch / LPD8 LED**: ホスト状態から shadow 差分のみを送信。X-Touch はフェーダータッチ中のモーター送信を止める。LPD8 は ≈9–10fps 上限に合わせて completion-gated（in-flight 1 フレーム）で送る。
   - **FGDP-50 LocalControl**: 自前サンプラー使用時はホストから `Bn 7A 00`（Local Control Off）を送り、必要に応じて `7F` で戻す。
2. **Device Pull / Hash 照合型**
   - **ROTO-CONTROL (PLUGIN モード)**: ホストが `0B 08`（プラグイン選択）を送り、デバイスが保存済み割当に基づき `0B 0B`（CONTROL_MAPPED）を要求、ホストが SHA-1 先頭 6B (`& 0x7F`) で照合して `0B 0A`（LEARN_PARAM: 名前 + モーター初期位置）を返す。
3. **双方向 CC ミラー型**
   - **L6max**: CC 番号マッピング自体は卓側（L6 Editor 設定）が持つため、ホスト側は CC 番号をハードコードせず設定可能にする。
   - **nanoKONTROL2**: `External LED` 設定時のみ、ボタン押下 CC の受信に対してホスト側の実状態（Mute/Solo/Rec）を同じ CC で送り返して点灯状態を一致させる。

### 2.2 パッド機材の役割分担

- **FGDP-50**: 26 パッド人間工学配置 ＋ ベロシティカーブ 25 種 ＋ **Polyphonic AT** による**メイン打鍵・表現コントローラ**（外部からの RGB LED 点灯は不可）。
- **LPD8 mk2**: **フル 24-bit RGB LED 投影**が可能な 8 パッド＋8 ノブ（再生中スロット表示・スケール色表示・顔つまみ Jack 切替）。
- **MiniLab mkII**: サブ鍵盤（鍵盤 2）＋ 8 色 SysEx 対応 16 パッド。

### 2.3 Note Off / リアルタイム信号の正規化ルール

- **Keystage** は `8n kk XX`（リリースベロシティ `1–64`）、**FGDP-50** は `9n kk 00` のみ（`8n` 非送信）を送る。MIDI 処理層（サンプラー・ラッチ・`StoryCapture`）では必ず両者を同等に Note Off として扱う。
- **FGDP-50** は USB でも `0xFE`（Active Sensing）を約 300ms 周期で送出する（Keystage USB は非送出）。トレース・録音系に `0xFE` を混入させない。
