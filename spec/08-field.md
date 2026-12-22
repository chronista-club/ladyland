# 08. Field — `club-field` への参加と双方向状態同期

> **Status**: Active（Phase 1 ローカル開通・`club-field` 一本化）
> **Related**: `mem_1Ci8fi2Qxccmv5pxCt61hn`（Epic / 裁定）、`mem_1CiCXQBCda1Bm4EcTt3V2a`（統一 SSOT 直行スキーマ裁定）、`mem_1CiCXg58D7Hu5SnMr6tEDh`（4 パート束ねアクション）、`mem_1Ci8fp2w8X3KR1aG2bWehK`（Step 3 アクション）、`mem_1CdXiVM8pgKHpQRD9JbDGG`（原風景）、[design/07-field-architecture.md](../design/07-field-architecture.md)
> **対象**: `ladyland/Sources/Ladyland/Field/`, `ladyland/Sources/Ladyland/AppState.swift`

## Abstract

Ladyland は独自 Field サーバ（旧 `fieldd`）を同梱・自動起動せず、中立な常駐 Field 基盤 **`club-field`**（`club.chronista.field`）へ純粋な Slave クライアントとして参加する。正規アドレス **`#<name>`**（手元省略形）または **`@<owner>#<name>`**（個人・団体名義、例: `@anycreative#anycreative-hq`）で指定された同じ Field に `DarkNight` や `Lnx`、Vision Pro と同格で入る。**Field そのものが SSOT** で、Ladyland は音を 4 パート（Guitar / Bass / Drums / Kbd）に束ねた `sound.{guitar,bass,drums,kbd}` と `.pulse` / `.cue` を変動駆動で書き、`DarkNight` が書く `vision.{camera,light}` を読む（`lnx` `FieldModels.swift` の `FieldSSOTProjection` と同じ統一スキーマ）。

## Motivation

- 2026-08 の v0 試作では `Ladyland.app/Contents/Helpers/fieldd` を同梱し、30Hz 固定の `FieldTick` を独自プロトコル（`ladyland.field`）で配信していた。
- 2026-11 に Quint 形式検証付きの汎用同期基盤 **`club-field`**（`unison::sync` による Origin ↔ Slave 自動同期・変動駆動・多段 Relay）が本家として独立し、さらに `Chronista Hub` 側にも `kind = "club-field"` と個人／団体オーナー（`@anycreative` 等）・`visibility` / `audience` 認可の土台が整った。
- Field の常駐管理を Ladyland から切り離して `club-field` に一本化することで、`floor-burst` を立ち上げていないローカル制作・練習時でも `Ladyland`（音の楽器）と `DarkNight`（空間の楽器）が同じ Field の Slave として双方向に共鳴でき、将来そのままクラウド常駐・Hub 認可へ接続できる。

## Scope

### In（Phase 1: ローカル開通）

- 旧 `field/`（独自 `fieldd` および `Helpers/fieldd` 同梱・自動 `spawn`）の廃止
- Field 指定アドレス **`#<name>`** / **`@<owner>#<name>`**（`@local` 等の予約語は置かない）
- ローカル `club-field`（既定 `[::1]:7879`）への `UnisonClient` Slave 参加。入場先は明示指定または `presence.List` で決める
- 変動駆動での slot 送出（`sound.{guitar,bass,drums,kbd}`、`.pulse`、`.cue`）および手元 Slave からの他メンバー slot（`vision.camera` / `vision.light` / 他ピアの `.cue`）参照
- 4 段階スコープ（Loopback / LAN / Hub Shared / Hub Public）の判定と表示
- `club-field` 不在時の無音影響ゼロ・5 秒間隔の静かな再接続、`LADYLAND_FIELD=0` 退避路の維持

### Out（Phase 2 以降 / 別コンポーネント）

- `Chronista Hub` ロビー投影および `unison.auth` / Creo ID 入場認可ゲート（Phase 2）
- 24-bit / 48kHz 生 PCM 音声ストリームの配信（引き続き [design/15-floor-burst-link.md](../design/15-floor-burst-link.md) の `FloorBurstLink` が担当。`FloorBurstEnergy` はそちらの別プロトコル）
- 旧 `ladyland.tracks` / club-field 向け `.energy` の互換送出（deprecate 期間ゼロで廃止 — mako 裁定 2026-12-20「deprecate 期間は考えなくて OK」）

## Requirements

### REQ-FIELD-001: 正規 Field アドレス（`#<name>` / `@<owner>#<name>`）

- `@<owner>#<name>` は `owner = "<owner>"`, `name = "<name>"` に解決する（例: `@anycreative#anycreative-hq`）。
- `#<name>` は手元の owner 省略形として `owner = ""`, `name = "<name>"` に解決する（例: `#studio`）。
- `@local` のような偽オーナー予約語は設けない（ローカルかクラウドかは `club-field` 側の `place = local | cloud` が担う）。
- `#` を含まない文字列、空の `<name>`、`@` 付きで `<owner>` が空の文字列（`@#studio` 等）、空白を含む文字列は不正入力として拒否する。
- スコープは 4 段階（wire 表記は lnx `FieldScope` と一致）:

| スコープ | 形 | Hub に載り得るか |
|---|---|---|
| `loopback` | `#<name>` | ✕ |
| `lan` | `@<host>.local#<name>`、または owner が Hub ハンドル `^[a-z0-9][a-z0-9-]{0,30}$` に合わない | ✕ |
| `hub_shared` | `@<owner>#<name>` | ○ |
| `hub_public` | `@world#<name>` | ○ |

### REQ-FIELD-002: 純粋クライアント動作と退避路

- Ladyland は `fieldd` プロセスを起動・終了させない。
- 接続先 Field が未起動または切断された場合もオーディオ処理には一切影響を与えず、約 5 秒間隔で静かに再接続を試みる。
- `LADYLAND_FIELD=0` 指定時は接続試行を行わない。
- 有効な `LADYLAND_FIELD_TARGET` を明示指定した場合はその Field に直接 Join する。未指定・空文字・不正値の場合は `Join` 前に `presence.List`（入力 `{}`）で自動検出する。不正値は警告を記録する。
- `List` の応答順に、`name` が空でない手元 Field（`owner == ""`）の先頭を選ぶ。手元 Field がなければ `name` が空でない先頭を選ぶ。候補がない、応答が不正、またはリクエストが失敗した場合は互換用の `#studio` に Join する。リクエストが失敗した場合は `presence` を開き直してから Join する。
- Compose の `◈ FIELD` カードは入場先の正規アドレスとスコープを表示し、切断中も直近の入場先を保持する。初回入場前は明示指定または `#studio` を表示する。

### REQ-FIELD-003: 変動駆動の Slot 同期

- 固定 30Hz で無変化の配列を送り続けず、値が変化した slot のみを `Set` で送出する（連続レベル変動は適度な間隔でコアレスする）。
- Ladyland が送出する slot は次の 6 つだけ（旧 `ladyland.tracks` / `.energy` は送らない）:
  - `sound.guitar` / `sound.bass` / `sound.drums` / `sound.kbd`: `{"active":"Dublin","level":0.42,"muted":false,"peak":0.65,"voices":28}`（compact・sortedKeys。`voices == 0` のとき `active` は省略）
    - `level` / `peak` は 0...1 を `0.005` 刻みに量子化。`level` はパート内の鳴っている稼働トラックの最大、`peak` は全稼働トラックの `max(peakHold, level)` の最大
    - `muted` は `voices > 0` かつ全稼働トラックが mute または実効ゲイン 0
    - `voices` はパートに属する稼働トラック（音源 / FX 搭載またはカスタム名付き）の数
    - `active` は選択中トラックがそのパートにいればその表示名、いなければ最大発音中トラックの表示名
  - `.pulse`: `{"bpm":…,"playing":…,"story_beat":…}`
  - `.cue`: `{"kind":"drop","label":"ladyland","seq":N}` — `seq` は Field 上の最新 `.cue`（lnx / dark-night が書いたものを含む）と手元の採番の大きい方 + 1。決して逆行しない。`label` 省略時の既定は `ladyland`
- 初回（接続・再接続直後）は 4 ステム + `.pulse` を必ず送り、以降は量子化後の値が変わった slot だけを送る（無音・無変化時は 0 件）。
- 手元の `Slave` に合流した `vision.camera`（`{"rig":…}` または単一文字列）・`vision.light`（`{"ceiling","floor","blackout","released"}`）・`.cue`・`sound.*`・`.pulse` は、壊れた slot を nil として読み飛ばす純粋投影（`ClubFieldSSOTSnapshot`）で UI へ渡す。

### REQ-FIELD-004: 4 パート（BandPart）

- トラックのパートは明示指定（SQLite `slot.part` / `.lldata` の `part=` prop、未知値は nil）を優先し、無ければ名前から推論する。
- 推論は Drum 席（index 64）を常に Drums とし、トラック名に手掛かりがあればそれを、無ければ音源名を見る。手掛かりが無ければ Kbd。

## Status log

- 2026-08-14: v0 起工（同梱 `fieldd` + `ladyland.field` 30Hz `FieldTick`）。
- 2026-12-20: 統一 SSOT 直行スキーマへ改訂 — `sound.{guitar,bass,drums,kbd}` 4 ステム・`vision.{camera,light}` 投影・`.cue` ピア横断単調 seq・4 段階スコープ。`ladyland.tracks` / `.energy` 送出を廃止（`mem_1CiCXg58D7Hu5SnMr6tEDh`）。
- 2026-12-18: `club-field` 一本化（同梱 `fieldd` 廃止、`#<name>` / `@<owner>#<name>` アドレス、Ladyland & DarkNight ローカル Slave 双方向同期）へ改訂（Draft、`mem_1Ci8fi2Qxccmv5pxCt61hn`）。
