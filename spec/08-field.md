# 08. Field — `club-field` への参加と双方向状態同期

> **Status**: Active（Phase 1 ローカル開通・`club-field` 一本化）
> **Related**: `mem_1Ci8fi2Qxccmv5pxCt61hn`（Epic / 裁定）、`mem_1Ci8fp2w8X3KR1aG2bWehK`（Step 3 アクション）、`mem_1CdXiVM8pgKHpQRD9JbDGG`（原風景）、[design/07-field-architecture.md](../design/07-field-architecture.md)
> **対象**: `ladyland/Sources/Ladyland/Field/`, `ladyland/Sources/Ladyland/AppState.swift`

## Abstract

Ladyland は独自 Field サーバ（旧 `fieldd`）を同梱・自動起動せず、中立な常駐 Field 基盤 **`club-field`**（`club.chronista.field`）へ純粋な Slave クライアントとして参加する。正規アドレス **`#<name>`**（手元省略形）または **`@<owner>#<name>`**（個人・団体名義、例: `@anycreative#anycreative-hq`）で指定された同じ Field に `DarkNight` や `Lnx`、Vision Pro と同格で入り、トラックの姿と音の気配（`.pulse` / `.energy` / `.cue`）を変動駆動で同期する。

## Motivation

- 2026-08 の v0 試作では `Ladyland.app/Contents/Helpers/fieldd` を同梱し、30Hz 固定の `FieldTick` を独自プロトコル（`ladyland.field`）で配信していた。
- 2026-11 に Quint 形式検証付きの汎用同期基盤 **`club-field`**（`unison::sync` による Origin ↔ Slave 自動同期・変動駆動・多段 Relay）が本家として独立し、さらに `Chronista Hub` 側にも `kind = "club-field"` と個人／団体オーナー（`@anycreative` 等）・`visibility` / `audience` 認可の土台が整った。
- Field の常駐管理を Ladyland から切り離して `club-field` に一本化することで、`floor-burst` を立ち上げていないローカル制作・練習時でも `Ladyland`（音の楽器）と `DarkNight`（空間の楽器）が同じ Field の Slave として双方向に共鳴でき、将来そのままクラウド常駐・Hub 認可へ接続できる。

## Scope

### In（Phase 1: ローカル開通）

- 旧 `field/`（独自 `fieldd` および `Helpers/fieldd` 同梱・自動 `spawn`）の廃止
- Field 指定アドレス **`#<name>`** / **`@<owner>#<name>`**（`@local` 等の予約語は置かない）
- ローカル `club-field`（既定 `[::1]:7879`、対象既定 `#studio`）への `UnisonClient` Slave 参加
- 変動駆動での slot 送出（`ladyland.tracks`、`.pulse`、`.energy`、`.cue`）および手元 Slave からの他メンバー slot 参照
- `club-field` 不在時の無音影響ゼロ・5 秒間隔の静かな再接続、`LADYLAND_FIELD=0` 退避路の維持

### Out（Phase 2 以降 / 別コンポーネント）

- `Chronista Hub` ロビー投影および `unison.auth` / Creo ID 入場認可ゲート（Phase 2）
- 24-bit / 48kHz 生 PCM 音声ストリームの配信（引き続き [design/15-floor-burst-link.md](../design/15-floor-burst-link.md) の `FloorBurstLink` が担当）

## Requirements

### REQ-FIELD-001: 正規 Field アドレス（`#<name>` / `@<owner>#<name>`）

- `@<owner>#<name>` は `owner = "<owner>"`, `name = "<name>"` に解決する（例: `@anycreative#anycreative-hq`）。
- `#<name>` は手元の owner 省略形として `owner = ""`, `name = "<name>"` に解決する（例: `#studio`）。
- `@local` のような偽オーナー予約語は設けない（ローカルかクラウドかは `club-field` 側の `place = local | cloud` が担う）。
- `#` を含まない文字列、空の `<name>`、`@` 付きで `<owner>` が空の文字列（`@#studio` 等）、空白を含む文字列は不正入力として拒否する。

### REQ-FIELD-002: 純粋クライアント動作と退避路

- Ladyland は `fieldd` プロセスを起動・終了させない。
- 接続先 Field が未起動または切断された場合もオーディオ処理には一切影響を与えず、約 5 秒間隔で静かに再接続を試みる。
- `LADYLAND_FIELD=0` 指定時は接続試行を行わない。

### REQ-FIELD-003: 変動駆動の Slot 同期

- 固定 30Hz で無変化の配列を送り続けず、値が変化した slot のみを `Set` で送出する（連続レベル変動は適度な間隔でコアレスする）。
- 送出 slot は `ladyland.tracks`（64 トラックの ID・名前・色・選択・ピーク）および `DarkNight` と共通の `.pulse`・`.energy`・`.cue` とし、手元の `Slave` に合流した他クライアントの slot（`camera` 等）も参照可能にする。

## Status log

- 2026-08-14: v0 起工（同梱 `fieldd` + `ladyland.field` 30Hz `FieldTick`）。
- 2026-12-18: `club-field` 一本化（同梱 `fieldd` 廃止、`#<name>` / `@<owner>#<name>` アドレス、Ladyland & DarkNight ローカル Slave 双方向同期）へ改訂（Draft、`mem_1Ci8fi2Qxccmv5pxCt61hn`）。
