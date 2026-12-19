# 07. Field アーキテクチャ — `club-field` Slave 接続と Slot 差分送出

> **Status**: Active（Phase 1: `club-field` Slave クライアント移行）
> **Related**: [spec/08-field.md](../spec/08-field.md)、`mem_1Ci8fi2Qxccmv5pxCt61hn`（Epic）、`mem_1Ci8fp2w8X3KR1aG2bWehK`（Step 3 アクション）、`mem_1Ci8fosNue4Byi8ZyTqdqq`（Step 1 Swift `UnisonClient` Slave）
> **対象**: `ladyland/Sources/Ladyland/Field/ClubFieldModel.swift`, `ladyland/Sources/Ladyland/Field/FieldProtocol.swift`, `ladyland/Sources/Ladyland/Field/FieldLink.swift`, `scripts/build-app.sh`, `.vp.kdl`, `scripts/chains/`

## Abstract

リポジトリ直下の旧 `field/`（同梱 `Helpers/fieldd` と `ladyland.field` 独自プロトコル）を撤去し、Ladyland を **`club-field`（`club.chronista.field`）の純粋な Slave クライアント** に刷新する。`Ladyland` と `DarkNight` が同じローカル `club-field`（既定 `[::1]:7879`、対象 `#studio` または `@<owner>#<name>`）に同格の Slave として入り、変動駆動で状態を共有する。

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

### 1. 接続設定と正規アドレス (`ClubFieldTarget` / `ClubFieldAddress`)

- **環境変数**:
  - `LADYLAND_FIELD`: `"0"` で無効化（既定 ON）。旧 `LADYLAND_FIELD_SPAWN` は同梱 `fieldd` 廃止に伴い撤去。
  - `LADYLAND_FIELD_ADDR`: 接続先 `host:port` または `[IPv6]:port`（既定 `[::1]:7879` — `floor-burst` の `127.0.0.1:7880` と非衝突、かつ `lnx-server.toml` の `[[servers]]` が参照する Field エンドポイント `localhost:7879` と一致）。不正値はログ警告の上で既定値へフォールバック。
  - `LADYLAND_FIELD_TARGET`: 入場先 Field アドレス（既定 `#studio`）。不正値はログ警告の上で既定値へフォールバック。
- **アドレス構文 (`ClubFieldTarget`)**:
  - `#<name>` → `owner = ""`, `name = "<name>"`（未ログイン・手元既定）
  - `@<owner>#<name>` → `owner = "<owner>"`, `name = "<name>"`（例: `@anycreative#anycreative-hq`）
- **ローカル常駐操作（Compose 風 CLI & VP Chains）**:
  - `.vp.kdl` と `scripts/chains/field-{up,ps,down,remove}.luau`（すべて共通 `slot = "club-field"`、ワンショット実行で VP の常時 60fps 再描画負荷を起こさない）から `#studio` を操作する：
    - `field:up` (`field up -d`): `~/.local/share/club-field/bin/field`（初回不在時のみ `../club-field` から release ビルド）をユーザー `LaunchAgent` として起動し疎通確認して即 `Succeeded`
    - `field:ps` (`field ps`): 稼働状態・PID・`life`・ログパスを表示
    - `field:down` (`field down`): プロセス停止（退避バイナリは残すため次回 `field:up` が即復帰）
    - `field:remove` (`field remove`): 停止 ＋ `LaunchAgent` plist・退避バイナリ・ログの完全撤去

### 2. 同期 Slot と変動駆動プランナ (`ClubFieldOutboundPlanner`)

`club-field` は tick を持たず「要素が置き換えられたときだけ同期する」（`club-field` D9）。Ladyland 側も 100ms 周期のサンプリングで前回送出値と突き合わせ、**実質的な変化がある slot だけ** `Set` を発行する：

| Slot 名 | 型（詰めた JSON） | 送出条件 |
|---|---|---|
| `ladyland.tracks` | `[FieldEntity]`（64 スロット: `id`, `name`, `color`, `selected`, `level`） | 名前・色・選択の変化、または `level` が量子化閾値（`0.005`）以上変化（無音静止時は再送ゼロ） |
| `.pulse` | `FloorBurstPulse`（`bpm`, `playing`, `story_beat`） | Story 再生中は `story_beat` 進行に伴い約 10Hz、停止中は再生状態・BPM が変化したときのみ（無変化時は再送ゼロ） |
| `.energy` | `FloorBurstEnergy`（`rms`, `peak`, `selected_track`, `active_tracks`） | アクティブトラックまたは量子化済みメーター（`0.005` 刻み）が変化したときのみ |
| `.cue` | `ClubFieldCueEvent`（`seq`, `kind`, `label`） | 演者が Cue（Drop / Break / Blackout / Downbeat）または PLAY 頭出しを発火した瞬間（即時送出） |

> **D18 準拠**: `club-field` の `presence`（`Join` / `Set`）は JSON 経路を通るため、送出値は整形空白を含まない compact JSON としてエンコードする。

## やってはいけない

- **Ladyland から `fieldd` を `Process.run()` で勝手に spawn / `Shutdown` しない**: 常駐ライフサイクルは外部（`club-field` / `launchd` / Hub）の責務であり、App Sandbox 境界を汚さない。
- **`session()` の退室・切断を `defer { Task { ... } }` の非構造化 Task に投げっぱなしにしない**: `await fieldLink.stop()` が返った直後にアプリが終了すると、`ConnectedSlave.leave()` や QUIC close が送られないままプロセスが消え、`club-field` 側にゴースト在席が残る。必ず `watchTask.cancel()` → `await connectedSlave.leave()` → `await connection.disconnect()` の順で構造化 `await` する。
- **無音・無操作時に毎回 64 トラック JSON を `Set` し続けない**: `Origin` の `rev` が毎秒 10 回無駄に進み、全購読者（DarkNight / Vision Pro / Relay）へ不要な `Update` が流れる。必ず `ClubFieldOutboundPlanner` で差分判定とレベル量子化を通す。
- **`@local` を特別扱いして `owner = "local"` に書き換えない**: `local` / `cloud` は `FieldSnapshot.place` の責務。`@local` を入れると実ハンドル名空間と衝突する。手元省略形は必ず `#<name>`（`owner = ""`）で表す。
- **`Join` を送ってから `feed` チャネル受け口を登録しない**: `club-field` は `Join` 応答より先にサーバ側から `feed` stream を開くため、必ず `FeedAcceptor.register` を `Join` 前に完了させる。

## Status log

- 2026-08-14: v0 設計作成（同梱 `fieldd` + 2 クライアント構成）。
- 2026-12-18: `club-field` 一本化に伴い、リポジトリ直下の旧 `field/` 同梱廃止・`#<name>` / `@<owner>#<name>` 正規アドレス・変動駆動 `ClubFieldOutboundPlanner`・構造化退室待機設計へ刷新（Draft、`mem_1Ci8fp2w8X3KR1aG2bWehK`）。
- 2026-12-20: ローカル `#studio` 常駐操作用のワンショット VP Chains（`field:up` / `field:ps` / `field:down` / `field:remove`）を追加（`mem_1CiBSrEA7kCo1p6HrqM4G8`）。
