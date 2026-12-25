# YAMAHA FGDP-50 — MIDI 送受信・SysEx・外部コントロール仕様

> **出典**:
> - Yamaha `FGDP-50 / FGDP-30 Data List`（`FGDP_50_30_DL_En_B0_Web.pdf` p.56–58: MIDI Channel Message / Realtime Message / System Exclusive Message / MIDI Implementation Chart）
> - `fgdp50_ja_ug_a0.pdf`（p.76–83 トリガー・MIDI 設定、p.101–102 LED・LocalControl、p.109–113 パッド機能割当）
> - **実機検証**: 2026-12-21 USB 接続（macOS CoreMIDI + Lnx + Universal Identity Request/Reply 実測）

---

## 1. デバイス識別情報（実機実測済）

| 項目 | 値 |
|---|---|
| CoreMIDI Source / Destination 名 | `Finger Drum Pad`（※文字列 `"FGDP"` は含まれない） |
| Manufacturer / Model プロパティ | `Yamaha Corporation` / `Finger Drum Pad` |
| Lnx `gearID` | `fgdp`（旧 `fgdp50` は `GearAssets.canonical` で `fgdp` へ読み替え） |
| Universal Identity Request (Rx) | `F0 7E 7F 06 01 F7`（`7F` = Broadcast / Device Number `xx` も可） |
| Universal Identity Reply (Tx 実測) | `F0 7E 7F 06 02 43 00 41 6B 06 00 00 00 7F F7` |

Identity Reply の内訳:
- `43` = Yamaha Manufacturer ID
- `00 41` = Family Code
- `6B 06` = **FGDP-50**（`6C 06` = FGDP-30）
- `00 00 00 7F` = リビジョン / 固定フィールド

---

## 2. MIDI 送受信（Tx / Rx）完全一覧

MIDI 基本モードは **Mode 3（OMNI OFF, POLY）**。送受信チャンネルは各パッドの Trigger 設定（`MIDICh` = 1–16）に従う。ただし **Kit 切替（Bank Select / Program Change）のみ Ch 10（`9H`）固定**。

| 分類 | ステータス / バイト列 | Tx (FGDP→Host) | Rx (Host→FGDP) | 仕様詳細・注意点 |
|---|---|:---:|:---:|---|
| **Note Off** | `8n kk vv` | **×** | **✓** | **送信時は `8n` を使わない**。外部からの受信は Note Off として処理する |
| **Note On / Off** | `9n kk vv` | **✓** | **✓** | `vv = 01..7F`: Note On / **`vv = 00`: Note Off**。ノート範囲は `0..127`（本体 Trigger 設定画面は `1..127`） |
| **Polyphonic AT** | `An kk vv` | **✓** | **✓** | `ATOut=On` かつ `ATType=Poly` のパッドで送信。外部からの受信にも対応 |
| **Channel AT** | `Dn vv` | **✓** | **×** | `ATOut=On` かつ `ATType=Channel` のパッドで送信。**外部からの受信は非対応** |
| **Pitch Bend** | `En ll mm` | **×** | **×** | 送受信とも非対応 |
| **Bank Select MSB** | `B9 00 7D` | **✓ (Ch10)** | **✓ (Ch10)** | Ch 10 固定。`7DH` (125) = Kit Select |
| **Bank Select LSB** | `B9 20 bb` | **✓ (Ch10)** | **✓ (Ch10)** | Ch 10 固定。`00H` = Preset Kit、`01H` = User Kit |
| **Program Change** | `C9 pp` | **✓ (Ch10)** | **✓ (Ch10)** | Ch 10 固定。`00H..31H` (0–49 = Kit 1–50: Preset 1–48 / User 1–50) |
| **Pad Function CC** | `Bn cc vv` | **✓ (0–127)** | **×** | パッドの `NoteFunc=ControlChange`（値は打鍵 Velocity）または `ATFunc=ControlChange`（値は押下 AT）設定時のみ送信。**一般 CC の受信は不可** |
| **All Sound Off** | `Bn 78 00` | **×** | **✓** | CC 120: 受信チャンネルの発音を即時停止 |
| **Local Control** | `Bn 7A vv` | **×** | **✓** | CC 122: **`vv = 00H` で Local Control Off、`7FH` で On** |
| **All Note Off** | `Bn 7B 00` | **×** | **✓** | CC 123（および Mode Message CC 124–127 受信時も All Note/Sound Off 相当で動作） |
| **MIDI Clock** | `F8` | **✓** | **✓** | テンポ同期（双方向） |
| **Start** | `FA` | **×** | **✓** | 受信のみ。内蔵クリック / セッションを先頭小節から開始（`FB` Continue / `FC` Stop は非対応） |
| **Active Sensing** | `FE` | **✓** | **✓** | 約 300ms 間隔で送受信。約 400ms 途絶時の安全処理用 |
| **System Exclusive** | `F0 ... F7` | **✓ (Identity)** | **✓ (Identity)** | Universal Device Inquiry のみ。独自パラメータ SysEx は非搭載 |

---

## 3. ホスト（Ladyland）からの外部コントロール境界

### 外部から制御できること

1. **Local Control のリモート切替（`Bn 7A 00` / `7F`）**
   - 自前サンプラーを鳴らす際、本体メニュー `[MENU] → Utility → LocalControl` を手動変更しなくても、ホストから CC 122 (`00H`) を送ることでパッドと内蔵音源を切り離せる。セッション終了時に `7FH` を送れば単体演奏へ復帰できる。
2. **内蔵キットの双方向切替（Ch 10: `B9 00 7D` → `B9 20 00|01` → `C9 pp`）**
   - ホストから任意の Preset Kit (`00..2F`) / User Kit (`00..31`) を呼び出せる。本体ボタンでキットを変えた際も同じ 3 メッセージが Ch 10 でホストに届く。
3. **クロック同期と頭出し（`F8` / `FA`）**
   - `LadylandRhythm` から `F8` を送れば、FGDP-50 側のノートリピート刻みやクリックをホスト BPM に同期できる。
4. **外部からの内蔵音源トリガー（`9n` / `8n` / `An`）**
   - Trigger 側で `MIDIRcvPad = On` になっているパッドは、一致する Ch + Note を受信するとそのパッドを叩いたものとして発音する（受信用プリセット `P07–P12 Rx` は連番ノート設定）。

### 外部から制御できないこと（仕様上の非対応領域）

1. **上部 RGB スクエアパッド 8 個（`A1–A8`）の「任意色指定」**
   - 本体最上段にフルカラー LED 内蔵の **RGB スクエアパッド 8 個（左から `A1`..`A8`）** を備える（下段の演奏パッド 18 個 `C1/H1/H2/H3/C2`, `R1/S1/R2`, `T1/T2/T3/S2/T4/T5/T6`, `M1/K/M2` と合わせて計 26 パッド、ug p.21）。
   - Kit モード時は `A1–A8` も通常のパッドとして Note / Velocity / Poly AT / Function CC を送出でき（`[SESS]` 点灯時のみ `DRUM MUTE`, `INTRO/ENDING`, `MAIN A–D`, `START/STOP`, `DRUM SOLO` の本体セッションボタンに変化）、LED は本体内蔵の `LEDPattern (1–8)`・`LEDPatAutoBar`・`LEDVisualizer`（ug p.101）に従って点灯する。
   - ただし LPD8 mk2 (`0x06`) のように **外部 MIDI / SysEx からパッドごとの RGB カラー値を直接指定して任意の色に塗り替えるコマンドは公開されていない**。
   - ※間接連動: `F8` Clock 送信による `LEDPatAutoBar` のテンポ同期や、`MIDIRcvPad=On` + `LEDVisualizer=On` での受信ノート連動リアクションは本体機能の範囲で動作する（ただし MIDI IN からのノート受信は `LocalControl=Off` でも内蔵音源が発音する点に注意）。
2. **Trigger / Kit / Pad Function 設定の SysEx 読み書き**
   - パッドごとのノート番号・カーブ・機能割当を SysEx ダンプで取得・書き換えする手段はない（USB フラッシュメモリへのファイル保存/読込のみ）。
3. **内蔵音源エフェクト・ミキサー・フィルターの外部 CC 操作**
   - Bank Select と Channel Mode (CC 120, 122–127) 以外の CC は受信しない。

---

## 4. 実機実測ノートマップ・`LinkGroup`（2026-12-25 USB 実測）

Ladyland の標準プロファイルは **Kit = 素の `P01 Maple`** ＋ **Trigger = `P07 Normal Rx`（26 パッド完全独立連番 `36...61`）**。

### 4.1 `P07 Normal Rx`（26 連番、Ladyland 標準）

| 段 | パッド → ノート番号（10 進） |
|---|---|
| 下段 3 | `M1=36`, `K=37`, `M2=38` |
| タム / S2 列 7 | `T1=39`, `T2=40`, `T3=41`, `S2=42`, `T4=43`, `T5=44`, `T6=45` |
| スネア / ライド 3 | `R1=46`, `S1=47`, `R2=48` |
| シンバル / HH 5 | `C1=49`, `H1=50`, `H2=51`, `H3=52`, `C2=53` |
| 上段 RGB 8 | `A1=54`, `A2=55`, `A3=56`, `A4=57`, `A5=58`, `A6=59`, `A7=60`, `A8=61` |

### 4.2 `P01 Normal Tx`（22 音 GM Drum Map、左右対称 4 組が同一ノート共有）

| 段 | パッド → ノート番号（10 進） |
|---|---|
| 上段 RGB 8 | `A1=60`, `A2=61`, `A3=62`, `A4=63`, `A5=64`, `A6=65`, `A7=66`, `A8=67` |
| シンバル / HH 5 | `C1=57`, `H1=42`, `H2=46`, `H3=42`, `C2=49` |
| スネア / ライド 3 | `R1=53`, `S1=38`, `R2=51` |
| タム / S2 列 7 | `T1=43`, `T2=47`, `T3=48`, `S2=40`, `T4=48`, `T5=47`, `T6=43` |
| 下段 3 | `M1=37`, `K=36`, `M2=55` |

共有ノート 4 組: `H1 = H3 = 42` / `T1 = T6 = 43` / `T2 = T5 = 47` / `T3 = T4 = 48`。

### 4.3 `P01 Maple` 工場 ROM の `LinkGroup` 同時送信

素の `P01 Maple`（工場 ROM）自体に、以下の `LinkGroup` が内蔵されていることを確認済み:

- `A1` → `H1`
- `A4` → `S1`
- `A7` → `A2`

該当パッドを叩くと **同一 USB パケット（< 2ms）・完全同一ベロシティ** で 2 音同時送信される。Ladyland 側では `Pad Learn`（80ms デバウンス + セッション内既割当ノート無視）と、FGDP-50 入口 `MIDIRouter.routeFingerDrum` での `FLOW` / `PLAY` 両モード共通の上段 `A1–A8` 起点ゴースト抑止（`FgdpLinkGroupFilter`: 8ms 同一ベロシティ別ノート + 対称 Note Off 抑止）で吸収し、他機材の和音演奏に影響を与えず素の `P01 Maple` のまま全 26 パッドを独立運用する。

---

## 5. Ladyland 実装上の不変条件チェックリスト

- **Note Off 正規化**: FGDP-50 は `9n kk 00` しか送らないため、サンプラー・レコーダー・ラッチ・Poly AT 終了処理のすべてで `(status & 0xF0 == 0x80) || (status & 0xF0 == 0x90 && data2 == 0)` を Note Off として扱う。
- **LPD8 横取りとの分離**: CoreMIDI 名 `"Finger Drum Pad"` は `MIDISourceRoute.fgdp` → `MIDIRouter.routeFingerDrum` を通し、LPD8 固有の PROG 4 パッド選択やノブ CC 横取りに巻き込まない。
- **Active Sensing (`0xFE`)**: USB 接続中も `0xFE` が常時届くため、UMP Word 1 (`mt == 1`) のハンドラで `0xF8` 以外のシステムリアルタイムメッセージをトレース汚染させない（既存の `MIDIInput` は `0xF8` のみ抽出するため安全）。
- **自動 Local Control Off**: 接続検出時に `Bn 7A 00`（全 16ch × 3 byte 単一メッセージ）を自動送信し、終了時（`prepareForTermination()`）および Ladyland 内で FGDP-50 を無効化する直前（`setEnabled(false)` 前、`Active` lease 中の `onWillDisable`）に `Bn 7A 7F`（全 16ch × 3 byte 単一メッセージ）で本体内蔵音源を復帰させる（他アプリからの強制 takeover や USB 抜去時は `lnx` が先に `Active` 権限を閉じるため送信対象外）。退避路 `LADYLAND_FGDP_LOCAL_OFF=0`。
