# 07. Field アーキテクチャ — `club-field` Slave 接続と Slot 差分送出

> **Status**: Active（Phase 1: `club-field` Slave クライアント移行）
> **Related**: [spec/08-field.md](../spec/08-field.md)、`mem_1Ci8fi2Qxccmv5pxCt61hn`（Epic）、`mem_1Ci8fp2w8X3KR1aG2bWehK`（Step 3 アクション）、`mem_1Ci8fosNue4Byi8ZyTqdqq`（Step 1 Swift `UnisonClient` Slave）
> **対象**: `ladyland/Sources/Ladyland/Audio/BandPart.swift`, `ladyland/Sources/Ladyland/Field/ClubFieldModel.swift`, `ladyland/Sources/Ladyland/Field/FieldProtocol.swift`, `ladyland/Sources/Ladyland/Field/FieldLink.swift`, `scripts/build-app.sh`, `.vp.kdl`, `scripts/chains/`

## Abstract

リポジトリ直下の旧 `field/`（同梱 `Helpers/fieldd` と `ladyland.field` 独自プロトコル）を撤去し、Ladyland を **`club-field`（`club.chronista.field`）の純粋な Slave クライアント** に刷新する。`Ladyland` と `DarkNight` が同じローカル `club-field`（既定 `[::1]:7879`）に同格の Slave として入り、変動駆動で状態を共有する。

## Architecture

```mermaid
flowchart LR
    subgraph ClubField["club-field Daemon (QUIC :7879)"]
        Origin["Origin (#hq / @anycreative#anycreative-hq)<br/>place: local | cloud"]
    end

    subgraph Ladyland["Ladyland (Swift)"]
        Planner["ClubFieldOutboundPlanner<br/>(Pure Diff & Coalesce)"]
        Link["FieldLink<br/>(UnisonClient ConnectedSlave)"]
    end

    subgraph DarkNight["DarkNight (Rust)"]
        DNSlave["FieldSlave<br/>(vision.camera / vision.light / .cue)"]
    end

    Stems["AppState.fieldSoundStems()<br/>(4 パート束ね)"] --> Planner
    Planner -->|"sound.{guitar,bass,drums,kbd} / .pulse / .cue<br/>(changed only)"| Link
    Link -->|"ssot: ClubFieldSSOTSnapshot"| Compose["Compose ◈ FIELD / Vision カード"]
    Link <-->|"presence (List/Join/Set) + feed (Update)"| Origin
    DNSlave <-->|"presence (Join/Set) + feed (Update)"| Origin
```

## Data Model

### 1. 接続設定と正規アドレス (`ClubFieldTarget` / `ClubFieldAddress`)

- **環境変数**:
  - `LADYLAND_FIELD`: `"0"` で無効化（既定 ON）。旧 `LADYLAND_FIELD_SPAWN` は同梱 `fieldd` 廃止に伴い撤去。
  - `LADYLAND_FIELD_ADDR`: 接続先 `host:port` または `[IPv6]:port`（既定 `[::1]:7879` — `floor-burst` の `127.0.0.1:7880` と非衝突、かつ `lnx-server.toml` の `[[servers]]` が参照する Field エンドポイント `localhost:7879` と一致）。不正値はログ警告の上で既定値へフォールバック。
  - `LADYLAND_FIELD_TARGET`: 入場先 Field アドレス。有効な明示指定があれば `List` を呼ばずに入場する。未指定・空文字は自動検出。不正値は警告を記録して自動検出する。
  - 自動検出では接続先の `presence.List` に `{}` を送ってから `Join` する。応答の `fields` から空の `name` を除き、手元 Field（`owner == ""`）の先頭を優先する。手元 Field がなければ有効な先頭を使う。候補がないか `List` が失敗したら互換用の `#studio` に入る。リクエスト自体が失敗した場合は `presence` を開き直す。
- **アドレス構文 (`ClubFieldTarget`)**:
  - `#<name>` → `owner = ""`, `name = "<name>"`（未ログイン・手元既定）
  - `@<owner>#<name>` → `owner = "<owner>"`, `name = "<name>"`（例: `@anycreative#anycreative-hq`）
  - `ClubFieldTarget.scope`（`ClubFieldScope`: `loopback` / `lan` / `hub_shared` / `hub_public`）と `isHubPublishable` は lnx `FieldAddress.scope` と同じ判定（spec/08 REQ-FIELD-001 の表）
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
| `sound.guitar` / `sound.bass` / `sound.drums` / `sound.kbd` | `ClubFieldSoundStemPayload`（`active`, `level`, `muted`, `peak`, `voices`） | 初回は 4 本とも確定送出。以降は量子化（`0.005` 刻み）後の値が変わったステムだけ（無音静止時は再送ゼロ） |
| `.pulse` | `FloorBurstPulse`（`bpm`, `playing`, `story_beat`） | Story 再生中は `story_beat` 進行に伴い約 10Hz、停止中は再生状態・BPM が変化したときのみ（無変化時は再送ゼロ） |
| `.cue` | `ClubFieldCueEvent`（`seq`, `kind`, `label`） | 演者が Cue（Stage Bar の Drop / Break / Blackout / Downbeat、Compose FIELD カードの Drop / Build / Break / Pulse）または PLAY 頭出しを発火した瞬間（即時送出）。`seq = max(Field 上の .cue の seq, 手元の採番) + 1` |

ステムの集計（`AppState.fieldSoundStems()` → `ClubFieldSoundStemPayload.aggregate`）は、64 トラック + Drum 席のうち稼働トラック（音源 / FX 搭載またはカスタム名付き）を `InstrumentSlot.effectivePart` で 4 パートに振り分けて行う。

### 3. 4 パート（`BandPart`）

- `InstrumentSlot.explicitPart`（SQLite `v16-band-part` の nullable `slot.part` 列、`.lldata` の slot ノード `part=` prop）が明示指定。nil のとき `effectivePart` は `BandPart.infer(customName:instrumentName:isDrumSlot:)` で推論する。
- 推論は小文字英数字トークンの**先頭一致**で行う（`Lady Sampler` の `amp` のような語中一致を拾わない）。優先順は Drums → `lead` 明示（Guitar 語があれば Guitar、無ければ Kbd）→ Bass → Guitar → Kbd。トラック名に手掛かりが無いときだけ音源名を見る。

### 4. SSOT 投影（`ClubFieldSSOTSnapshot`）

`FieldLink.remoteSlots` を `ClubFieldSSOTSnapshot.extract` で純粋にデコードし、`FieldLink.ssot` として Compose の Vision カード・FIELD カードへ渡す。壊れた slot・欠けたキーは lnx `FieldSSOTProjection.extract` と同じ既定値（`level` 0、`peak` は `level`、`blackout` / `released` は false）か nil に倒す。

Compose の `◈ FIELD` カードは実際に Join した正規アドレス（例 `#hq`）とスコープを表示する。切断中も直近の入場先を表示し、まだ入場していないときは明示指定または `#studio` を表示する。

> **D18 準拠**: `club-field` の `presence`（`Join` / `Set`）は JSON 経路を通るため、送出値は整形空白を含まない compact JSON としてエンコードする。

## やってはいけない

- **Ladyland から `fieldd` を `Process.run()` で勝手に spawn / `Shutdown` しない**: 常駐ライフサイクルは外部（`club-field` / `launchd` / Hub）の責務であり、App Sandbox 境界を汚さない。
- **`session()` の退室・切断を `defer { Task { ... } }` の非構造化 Task に投げっぱなしにしない**: `await fieldLink.stop()` が返った直後にアプリが終了すると、`ConnectedSlave.leave()` や QUIC close が送られないままプロセスが消え、`club-field` 側にゴースト在席が残る。必ず `watchTask.cancel()` → `await connectedSlave.leave()` → `await connection.disconnect()` の順で構造化 `await` する。
- **旧 `ladyland.tracks` / `.energy` を club-field に書き戻さない**: deprecate 期間ゼロの裁定（2026-12-20）。`FloorBurstEnergy` は `FloorBurstLink`（design/15）専用。
- **`.cue` の `seq` を手元の連番だけで振らない**: 他ピア（lnx / dark-night）の `.cue` を追い越せず、購読側が新しい Cue を古いものとして捨てる。必ず `remoteSeq` を渡す。
- **無音・無操作時に毎回ステムを `Set` し続けない**: `Origin` の `rev` が毎秒 10 回無駄に進み、全購読者（DarkNight / Vision Pro / Relay）へ不要な `Update` が流れる。必ず `ClubFieldOutboundPlanner` で差分判定とレベル量子化を通す。
- **`@local` を特別扱いして `owner = "local"` に書き換えない**: `local` / `cloud` は `FieldSnapshot.place` の責務。`@local` を入れると実ハンドル名空間と衝突する。手元省略形は必ず `#<name>`（`owner = ""`）で表す。
- **`Join` を送ってから `feed` チャネル受け口を登録しない**: `club-field` は `Join` 応答より先にサーバ側から `feed` stream を開くため、必ず `FeedAcceptor.register` を `Join` 前に完了させる。

## Status log

- 2026-08-14: v0 設計作成（同梱 `fieldd` + 2 クライアント構成）。
- 2026-12-18: `club-field` 一本化に伴い、リポジトリ直下の旧 `field/` 同梱廃止・`#<name>` / `@<owner>#<name>` 正規アドレス・変動駆動 `ClubFieldOutboundPlanner`・構造化退室待機設計へ刷新（Draft、`mem_1Ci8fp2w8X3KR1aG2bWehK`）。
- 2026-12-20: 統一 SSOT 直行スキーマ — 4 ステム `sound.*`・`vision.*` 投影・`.cue` ピア横断 seq・4 段階スコープ・`BandPart` 永続化（`mem_1CiCXg58D7Hu5SnMr6tEDh`）。
- 2026-12-20: ローカル `#studio` 常駐操作用のワンショット VP Chains（`field:up` / `field:ps` / `field:down` / `field:remove`）を追加（`mem_1CiBSrEA7kCo1p6HrqM4G8`）。
