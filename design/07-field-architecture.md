# 07. Field アーキテクチャ — `club-field` Slave 接続と Slot 差分送出

> **Status**: Draft（Phase 1: `club-field` Slave クライアント移行）
> **Related**: [spec/08-field.md](../spec/08-field.md)、`mem_1Ci8fi2Qxccmv5pxCt61hn`（Epic）、`mem_1Ci8fp2w8X3KR1aG2bWehK`（Step 3 アクション）、`mem_1Ci8fosNue4Byi8ZyTqdqq`（Step 1 Swift `UnisonClient` Slave）
> **対象**: `ladyland/Sources/Ladyland/Field/ClubFieldModel.swift`, `ladyland/Sources/Ladyland/Field/FieldLink.swift`, `scripts/build-app.sh`

## Abstract

旧 `ladyland/field/`（同梱 `Helpers/fieldd` と `ladyland.field` 独自プロトコル）を撤去し、Ladyland を **`club-field`（`club.chronista.field`）の純粋な Slave クライアント** に刷新する。`Ladyland` と `DarkNight` が同じローカル `club-field`（既定 `[::1]:7879`、対象 `#studio` または `@<owner>#<name>`）に同格の Slave として入り、変動駆動で状態を共有する。

## Architecture

```mermaid
flowchart LR
    subgraph ClubField["club-field Daemon (QUIC :7879)"]
        Origin["Origin (#studio / @anycreative#anycreative-hq)<br/>place: local | cloud"]
    end

    subgraph Ladyland["Ladyland (Swift)"]
        Planner["ClubFieldOutboundPlanner<br/>(Pure Diff & Coalesce)"]
        Link["FieldLink<br/>(UnisonClient ConnectedSlave)"]
    end

    subgraph DarkNight["DarkNight (Rust)"]
        DNSlave["FieldSlave<br/>(camera / ceiling / floor / .cue)"]
    end

    Planner -->|"Changed slots only"| Link
    Link <-->|"presence (Join/Set) + feed (Update)"| Origin
    DNSlave <-->|"presence (Join/Set) + feed (Update)"| Origin
```

## Data Model

### 1. 接続設定と正規アドレス (`ClubFieldTarget` / `ClubFieldEndpoint`)

- **環境変数**:
  - `LADYLAND_FIELD`: `"0"` で無効化（既定 ON）。旧 `LADYLAND_FIELD_SPAWN` は同梱 `fieldd` 廃止に伴い撤去。
  - `LADYLAND_FIELD_ADDR`: 接続先 `host:port` または `[IPv6]:port`（既定 `[::1]:7879` — `floor-burst` の `127.0.0.1:7880` と非衝突、Lnx の `localhost:7879` と整合）。
  - `LADYLAND_FIELD_TARGET`: 入場先 Field アドレス（既定 `#studio`）。
- **アドレス構文 (`ClubFieldTarget`)**:
  - `#<name>` → `owner = ""`, `name = "<name>"`（未ログイン・手元既定）
  - `@<owner>#<name>` → `owner = "<owner>"`, `name = "<name>"`（例: `@anycreative#anycreative-hq`）

### 2. 同期 Slot と変動駆動プランナ (`ClubFieldOutboundPlanner`)

`club-field` は tick を持たず「要素が置き換えられたときだけ同期する」（`club-field` D9）。Ladyland 側も 100ms 周期のサンプリングで前回送出値と突き合わせ、**実質的な変化がある slot だけ** `Set` を発行する：

| Slot 名 | 型（詰めた JSON） | 送出条件 |
|---|---|---|
| `ladyland.tracks` | `[FieldEntity]`（64 スロット: `id`, `name`, `color`, `selected`, `level`） | 名前・色・選択の変化、または `level` が量子化閾値（`0.005`）以上変化（無音静止時は再送ゼロ） |
| `.pulse` | `FloorBurstPulse`（`bpm`, `playing`, `story_beat`） | 再生状態・BPM・拍の変化時 |
| `.energy` | `FloorBurstEnergy`（`rms`, `peak`, `selected_track`, `active_tracks`） | アクティブトラックまたはメーターが閾値以上変化時 |
| `.cue` | `ClubFieldCueEvent`（`seq`, `kind`, `label`） | 演者が Cue（Drop / Break / Blackout / Downbeat）を発火した瞬間（即時送出） |

> **D18 準拠**: `club-field` の `presence`（`Join` / `Set`）は JSON 経路を通るため、送出値は整形空白を含まない compact JSON としてエンコードする。

## やってはいけない

- **Ladyland から `fieldd` を `Process.run()` で勝手に spawn / `Shutdown` しない**: 常駐ライフサイクルは外部（`club-field` / `launchd` / Hub）の責務であり、App Sandbox 境界を汚さない。
- **無音・無操作時に毎回 64 トラック JSON を `Set` し続けない**: `Origin` の `rev` が毎秒 10 回無駄に進み、全購読者（DarkNight / Vision Pro / Relay）へ不要な `Update` が流れる。必ず `ClubFieldOutboundPlanner` で差分判定とレベル量子化を通す。
- **`@local` を特別扱いして `owner = "local"` に書き換えない**: `local` / `cloud` は `FieldSnapshot.place` の責務。`@local` を入れると実ハンドル名空間と衝突する。手元省略形は必ず `#<name>`（`owner = ""`）で表す。
- **`Join` を送ってから `feed` チャネル受け口を登録しない**: `club-field` は `Join` 応答より先にサーバ側から `feed` stream を開くため、必ず `FeedAcceptor` 相当を接続・`Join` 前に登録する。

## Status log

- 2026-08-14: v0 設計作成（同梱 `fieldd` + 2 クライアント構成）。
- 2026-12-18: `club-field` 一本化に伴い、同梱 `fieldd` 廃止・`#<name>` / `@<owner>#<name>` 正規アドレス・変動駆動 `ClubFieldOutboundPlanner` 設計へ刷新（Draft、`mem_1Ci8fp2w8X3KR1aG2bWehK`）。
