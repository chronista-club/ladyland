# 10. アプリと MIDI コントローラーをつなぐ共通契約

> **Status**: Draft — 共通サービス方式を採用（2026-11-27 `lnx-server` へ統合）
> **Related**: design 09、`mem_1CfnVkncPrmfdQet3bNSmx`、`mem_1ChTKAVaEY4JhcPwSuBqPc`
> **対象**: アプリ側 SDK（`LnxClient` / `lnx-client`）、機材 adapter（`lnx-gear`）、接続・使用権 coordinator（`lnx-server`）

機材別 ON/OFF と引き継ぎを、アプリ間の共通契約にする。さらに同じ契約上で、機材の能力・入力操作・画面や LED への出力を扱う。Ladyland と VP は対等な参加アプリであり、どちらかの UI やドメイン名をプロトコルの必須概念にしない。

## 責務

| 層 | 責務 |
|---|---|
| アプリ | 操作を Track / lane 等へ結び付ける。表示したい名前・値・色を渡す |
| 共通プロトコル | 機材の発見と能力、使用意思、使用権、引き継ぎ、入力イベント、出力状態の契約 |
| 機材 adapter | ポート識別、CC / SysEx / UMP の解釈、握手、機材ごとの表示更新・ペーシング |
| transport | 同一 Mac のプロセス間通信。Unison は既存の Swift / Rust 通信基盤として候補 |

## 共通の語彙（草案）

- `gear_id`（旧 `device_id`）: 物理個体の安定した識別子。`profile_id`（ROTO / LPD8 等の機種）と分離し、複数ポートを束ねる。
- `client_id`: アプリの識別子。再起動で変わらない。接続ごとの `session_id` と分離する。
- `capabilities`: `controls` の ID・kind（absolute / relative / button / note / touch）と、表示・色・motor 等の対応能力。持たない能力を偽装しない。
- `presence`: detected / absent。使用設定や使用権とは独立。
- `intent`: どのアプリで使うかの保存設定。機材が不在でも保持する。
- `lease`: 実行中セッションの制御権。世代 token を持ち、旧セッションの出力を拒否する。
- `input`: 操作子 ID、値（絶対値と差分を区別）、timestamp、sequence、lease token。Track や lane の意味は含めない。
- `presentation`: 操作子の名前・値表示・色・motor 値等。初回 / 引き継ぎ後は全状態、その後は差分を渡す。

## 操作とイベント（草案）

| 操作 | 結果 |
|---|---|
| `list` / `watch` | 現在の機材・能力・担当・接続状態を取得 / 購読 |
| `enable` | 未使用なら取得。不在なら接続待ち。他アプリ担当なら競合を返す |
| `disable` | 入力を止め、アプリが発音を整理し、出力を停止して解放 |
| `handoff` | 画面で確認した旧担当・revision を指定して引き継ぐ。確認後の変更は競合 |
| `quiesced` | 旧担当が入力処理・発音を整理したと通知。adapter の送信完了も確認する |
| `present` | 有効な lease token を持つ担当だけが実機表示を更新できる |
| `input` event | 担当アプリへ操作を配送 |
| `state_changed` event | 接続・担当・引き継ぎの状態変更を全 observer へ通知 |

## 引き継ぎ

`active(A) → releasing(A, B) → acquiring(B) → active(B)`

旧担当の新規入力配送を止める。旧担当はその入力が鳴らした音を整理し、adapter は遅延更新を破棄して送信中の更新を完了させる。解放完了後に新しい lease token を発行し、B の表示状態を投影する。エラーは `handoff_failed` として見せ、タイムアウトだけを根拠に実機へ二重送信しない。

アプリ終了・クラッシュ・機材の抜去・仲裁サービスの再起動を個別の遷移として定義する。通常終了と応答なしは区別し、サービス再起動後に旧 token を再利用しない。操作イベントの欠落時は押下状態の再同期 / 入力由来の note cleanup が必要。

## 初期スコープ

機材全体を使用権の単位とし、まず ROTO / LPD8 / nanoKONTROL の操作面を対象にする。鍵盤・FGDP も検出と使用設定の契約に含めるが、演奏イベントの追加 hop は timestamp と遅延の実測を通して導入する。音声ストリームをこのプロトコルで運ばない。

`lnx-gear`（旧 `midistage-profiles`）には `GearInput::parse` と `GearProfile` の純粋変換がある。これらを共有し、Ladyland の ROTO 実機知見・送信ペーシングを失わない。

## 配置の分岐

共通サービス（`lnx-server`、旧 `midistaged`）が実機接続と adapter を持ち、アプリはプロトコル client（`LnxClient` / `lnx-client`）になる方式を採用。正本は `lnx` repository の `schemas/gear.kdl` と `docs/design/` に置く。design 09 の各アプリ直接接続 + flock 案は採用しない。

## Status log

- 2026-10-07: 「これprotocolとして纏まってると良くない？」「アプリ<->MIDIコン間連携が楽になる」を受け、使用権に加えて能力・操作・表示を共通契約として整理。配置の選択に依存する実装は保留し、既存変換層を調査。
- 2026-10-07: 「それでいこう」、repo / crate 分割への「OK」で共通サービス方式を承認。midistage を正本、Ladyland / VP を利用側として実装開始。
- 2026-11-27: `midistage`・`maru`・`lnx` を統合し、`lnx-server` を唯一の Signal Hub + Router にする 6 Steps を完遂（PR #62, #63）。語彙を `Gear`（`gear_id` / `GearView` / `Lnx/…` 仮想ポート）に統一し、接続先を `~/Library/Application Support/tech.anycreative.lnx-server/endpoint.json` に切り替え。

### 利用側の実装（2026-10-07 / 2026-11-27 更新）

設定の「MIDI 機材」で機材ごとに使用 ON/OFF を保存し、別アプリの担当機材は確認後に切り替える。
`MIDIUseSession` が `lnx-server` の lease を受け取り、`MIDIInput` / SysEx / LED は所有中の仮想ポート（`Lnx/<client>/<lease>/<uid> | <port>`）だけを使う。
サービス未接続時に物理ポートへフォールバックしない。Jack の結線、楽器、編集中の LPD8 プログラムは保持する。
解放時は機材ごとの保持音・sustain を整理し、LPD8 GET/SET の再試行、遅延 MIDI、ROTO serial 作業、Keystage 作業を止めて終了を待つ。
Keystage の途中の接続モードは共通サービスが物理送信完了を追跡して解除する。

関連テストと、音声/MIDIを起動しない SwiftUI 描画で確認済み。物理機材の入力・音・LED・画面とアプリ間の往復は実機確認待ち。
Field と `LnxClient` が使う Unison は同じ GitHub package（`club-unison` 2.3.0+）に統一し、local/remote の package identity 衝突を避ける。

### 終了・再起動（2026-10-08）

通常終了でSDKのcloseが呼ばれず、再起動したLadylandが旧セッションのQUICタイムアウトまで約27秒待つ事象を確認。
NSApplicationDelegateのterminateLaterでMIDIUseSession.stopを待ち、投影タスクとSDK接続が閉じてから終了を許可する。
既存のwillTerminateによるラック保存は維持する。重複した終了要求でも切断処理は一度だけ。

## ROTO: VCM × DAW/MIX 動的投影（2026-12-27）

ROTO-CONTROL の 8 列へ、選択中の Track の面を演奏中に何度でも描き替える。
MIDI モードの冊（4 SETUP）は中身を変えるたびに Serial Flash へ書くため実機が 1〜2 秒止まる。
DAW/MIX モードの `02 0A 07` は表示だけを更新し、Flash に触らない（0-Flash）。

バイト列の正本は creo-ui `packages/inspector/src/vcm.rs`（FW 3.3.0 で実機確認済み）。
Ladyland 側の投影・操作は自動テストまでで、**実機での確認は未実施**。

| 層 | 置き場 | 役割 |
|---|---|---|
| プロトコル | `RotoKit/RotoMixVcm.swift` | 握手、`04→05→07×8→08`、14bit CC、差分投影、Tap / DoubleTap / Hold |
| 面 | `MIDI/Roto/RotoVcm.swift` | Controls / Pages / Tracks の状態機械 → `RotoSurfaceSnapshot` |
| 材料 | `MIDI/Roto/RotoVcmSource.swift` | ラックの割当・色・名前・値を読む |
| 接続 | `RotoService` | 受信、`RotoSendQueue` への送信、AU への書き込み |
| 画面 | `RotoVirtualSurfaceView` | 同じ snapshot を 2 枚のカードで描く |

### 握手

`02 0A 01` を接続ごとに 1 回送る。`02 0A 02` には `02 0A 03 02`（DAW Type 2）と `02 0C 0B 2F 73`、
`02 0A 0C` には `02 0A 0D`、`02 0A 0A`（TRANSPORT 状態要求）には `02 0A 0B`（8 byte 0）を返す。
`02 0A 0E` / `02 0C 01` / `02 0C 02` で準備完了とし、送信済みの記録を捨てて全体を描き直す。
2 秒たっても完了しなければ 1 回だけ投影を試みる。

### 操作（すべて ch16 + MIX SysEx）

| 操作子 | 信号 | Controls | Pages / Tracks |
|---|---|---|---|
| ノブ | CC 12–19 + 44–51 | 割当パラメータ（14bit） | 効かない（選択中だけモーターが右端） |
| 8 ボタン（RK1–8） | CC 20–27（実機は押下 `7F` 単発、`00` 解放なし） | 1 押し = 段つきの次の値、260 ms 以内の 2 連打 = 初期値 | 1 押し = 選んで Controls へ（空枠でも Controls へ帰還） |
| ◀ ▶ 単押し | `02 0A 06`（MIX 面）/ CC 36・37 | 直接ページ送り | 8 枠の窓送り |
| ◀ + ▶ 同時押し | `02 0C 05`（MIX 面のまま維持） | `Controls → Tracks → Pages → Controls` 巡回 | 同左 |
| Transport 1 / 2 | CC 28 / 29 | Pages / Tracks を開く | もう一度押すと Controls へ |
| Transport 3 | CC 30 | Lady Red の Slot A→B→C→D | 同左 |

- **実機 FW 3.3.0 での確定事項（2026-12-27 実測）**:
  - MIX 8 ボタン（CC 20–27）は押下 `7F` のみを送出し、離した `00` を送らない。`00` 待ちや長押しタイマーを置くと 1 打目で `Pages` に飛び、以後デッドロックするため、押下エッジ即発火とする。
  - MIX モードで物理 `FUNC` を押すと本体が単一トラック Focus 面（`02 0C 02`）へ入り、8 枚の LCD を `VOLUME / PAN / SEND…` で固定描画するため階層切替には使わない（もう一度 `FUNC` を押すと `02 0C 01` に復帰）。
  - `NUM_TRACKS = 8` 固定だと本体が `◀ / ▶` を無効化するため、`canPrev / canNext` に応じて前後に 8 枠の仮想余白を添えて `0A 04 / 0A 05 / 0A 07` を送る。
  - 画面の仮想 ROTO 盤面（右ペイン `ROTO` / 上部バー `ROTO` ピルのポップオーバー / 別窓）に VCM の階層・実機側の面・直近の RX/TX イベントを表示する。
- 連続値のパラメータは 1 押しで動かさない。演奏中に触れただけで音が飛ぶのを避ける。
- 初期値は AUv2 の `ParameterInfo` か内蔵音源の定義から引く。
  AUv3 には問い合わせ口が無いので中央（段つきは切り下げた段）へ置く。
- 触れている間と、離して（または最後に回して）300 ms の間はモーターを動かさない。
- 値の変化は 1/30 秒に 1 回へまとめる。VCM のタイマーは長押しとモーター復帰の予約があるときだけ張る。
- MIDI モードの冊のための同期（ch1 / ch2 へ 0.1 秒ごとの差分、25 秒ごとの全値）は VCM 中も従来どおり動く。
- 画面のノブは、Pages / Tracks を開いている間も効く（上段が見えたままのため）。

### 退避路

`LADYLAND_ROTO_VCM=0` で旧 Logic 方言（SMART）の経路と、割当変更ごとの自動焼き込みへ戻る。
VCM では自動焼き込みを止めているので、MIDI モードの冊の名前と色は「全冊を焼く」を押すまで更新されない。
