# AGENTS.md — `ladyland` 常駐ガイド

LPD8 / ROTO-CONTROL / Keystage などの MIDI 機材を束ねる、ライブ向け音・映像・機材統合アプリ。
**現役の本体は `ladyland/`（Swift アプリ）**。設計の正本は [design/06](design/06-ladyland-app.md)。

> **Ladyland** = バンド Bikeboy Experience と、その楽器たち（electric ladies）が住むスタジオ。
> 命名は『Electric Ladyland』へのオマージュ（旧称 `bikeboy` → `bikeboy-ladyland` → `Ladyland`）。
> 2026-09-11 に公開リポジトリ `chronista-club/ladyland` として OSS 化（Apache-2.0、履歴なしで移設）。
> 旧 Rust `cortex`（`src/`・`crates/`）と `bikeboy-*`・`conductor/` は**ツリーにそのまま残置**（削除しない・触らない）。

## 1. メモリ運用

- **正典（SSOT）= Creo Memories の `Ladyland` atlas**（path `/chronista-club/ladyland`）。設計判断・命名・到達点・仕様など「バンドで共有すべき事実」は Creo に `remember` する。
- `atlasId: "bokeboy"` は作成時のタイポ由来の内部 id。**不変**（表示名・path は `Ladyland`）。
- ローカルのファイルメモリ（`~/.claude/projects/<パス>/memory/`）は、このマシン/パス依存の tips に限る。迷ったら Creo。

## 2. ブランチ・CI・レーン運用

```
feature/* ──PR──→ nightly（開発の先端）──マージ──→ main（＝リリース）
```

- 開発の先端は **`nightly`**。ブランチは nightly から切り、**PR は nightly に向ける**。main へのマージ = リリース。
- CI は makomac の **self-hosted runner**（[docs/ci.md](docs/ci.md)）。PR（→ nightly）と nightly push で `scripts/test-matrix.sh` のフルマトリクスを回す。check が pending のまま = runner が寝ているだけ（required ではないのでマージは詰まらない）。
- ⚠️ **ライブ当日は runner を止める**: `cd ~/actions-runner && ./svc.sh stop`（再開は `start`）。
- **レーン運用**: 作業中は nightly を追わず**最後に 1 回だけ rebase**。ローカルは開発中 `swift test --filter`、push 前に `scripts/test-matrix.sh --quick`（フル検証は CI）。push / PR 作成 / complete の直前に `git fetch` と wire inbox を確認する。lead はマージごとに wire event で「nightly → SHA、含む PR」を一報する。

## 3. パッケージ構成（`ladyland/Package.swift`、swift-tools 6.0 / macOS 15+）

| Target | 役割 |
|---|---|
| `Ladyland` | 本体（SwiftUI + AppKit）。`CreoUI` の `CUEdgeShell` + 左右 `CURail`（5 動詞 `Compose / Play / Mix / Edit / Produce`）+ `MetaFocus` 2 面（`Studio / Settings`） |
| `BuiltinDSP` | C++17 の内蔵音源 / FX（[design/16](design/16-builtin-instruments.md)）。Lady Red の核だけは Rust（`ladyland/rust-dsp/`、直下の `cortex` workspace とは独立） |
| `StoryKit` | KDL パターン・タイムライン `story.kdl`（[design/14](design/14-pattern-story.md)） |
| `Lpd8Kit` / `RotoKit` / `KeystageKit` | 各機材の SysEx 純粋層（本体と RigBench が共有） |
| `RigBench` | 機材測定ベンチ集（本体とは独立、本番には不使用） |

依存: `CreoUI`（`../../creo-ui/packages/swift`、path 依存）／ `UnisonClient`（`club-unison`。`club-field` の `#studio` と双方向共鳴する `FieldLink`）／ `LnxClient`（`lnx`）／ `GRDB.swift`（SQLite SSOT `ladyland.sqlite` + `.lldata` KDL スナップショット、[spec/05](spec/05-persistence-ssot.md)）／ `Sparkle`（`LADYLAND_APP_STORE=1` の MAS ビルドでは除外）。

⚠️ **Package.swift にパス依存を足したら CI workflow（`.github/workflows/ci.yml`）の symlink 節にも足す**（[docs/ci.md](docs/ci.md)）。

## 4. 開発・検証・配布コマンド

```bash
# 本番は必ず .app から（CLI 直起動は ⌘Q が効かず、終了時保存 willTerminate が走らない）
# ⭐ 実機確認の既定は --reinstall（/Applications 版との二重起動を避ける）
scripts/build-app.sh --reinstall # ビルド → 検証 → 終了 → /Applications 差し替え → 起動
scripts/build-app.sh --run       # dist/Ladyland.app を組んで起動
scripts/build-app.sh --install   # さらに /Applications へ
scripts/build-app.sh --dist      # 他の Mac へ配る（公証 + staple + DMG。docs/distribute.md）
# VP R-Peek Chains（slot app-build で直列）: app:build（止めずに dist を組む）／
#   app:swap（= --reinstall。裏でビルド・検証が通ってから数秒だけ止めて差し替え）／app:dist（公証 + DMG）
#   段単体は scripts/build-app.sh --phase <build|verify|swap|launch|preflight-dist|dist>

scripts/build-rust-dsp.sh        # Lady Red の Rust 核 → .a（素の swift build / test の前に 1 回。Rust を触ったら毎回）
cd ladyland
swift build
swift run Ladyland               # ※ターゲット名必須（RigBench と曖昧になる）
swift run -c release Ladyland    # 実音確認・クリップ検証は release で
swift run RigBench               # 機材測定ベンチ一覧
swift test

scripts/test-matrix.sh           # フルマトリクス（3 モード + release ビルド。CI と同一）
scripts/test-matrix.sh --quick   # push 前チェック（Rust 核の cargo test + 既定 env の swift test）
python3 scripts/test-app-bundle.py   # .app の Sparkle 同梱・rpath・更新ポリシー
python3 scripts/test-mas-build.py    # MAS ビルド契約（Sparkle 除外など）

# render コストの計測（192kHz の締切に対する占有率。既定の swift test では skip）
LADYLAND_BENCH=1 swift test -c release --filter RenderBenchTests
```

## 5. 🚨 会場での退避路（何かが壊れたとき）

**すべて既定 on。`=0` で切る。** 当日フラグを探し回らずに済むようここへ集約している。

⭐ **本番の `.app` にフラグを渡すには `launchctl setenv`**（Finder / Spotlight 起動はシェルの環境変数を継承しない）:

```bash
launchctl setenv LADYLAND_MAIN_LCD 0 && open -a Ladyland   # 付けて起動
launchctl unsetenv LADYLAND_MAIN_LCD                       # 戻す（次回起動から）
```

⚠️ `=0` 系の退避路を足したら **`scripts/test-matrix.sh` の `ESCAPE_HATCHES` にも足す**（マトリクスのモード 2 = 退避路すべて 0 の検証がズレる）。

```bash
# 音が間延びする / 音程がおかしい → 44.1kHz で一貫させる（確実に鳴る）
LADYLAND_BUS_FOLLOW=0 swift run -c release Ladyland

# ROTO の表示・ノブ・ボタンが変 → VCM（DAW/MIX の動的投影）をやめ、旧 Logic SMART 経路 + 自動焼き込みへ戻す
# ⚠️ 下の MAIN_LCD / FILL_EMPTY / PARK_EMPTY_KNOBS は旧経路だけに効く（VCM が on の間は無関係）
LADYLAND_ROTO_VCM=0 swift run -c release Ladyland

# ROTO の knob が死んだ / 面が殴られる → MAIN LCD の投影を止める
LADYLAND_MAIN_LCD=0 swift run -c release Ladyland

# ROTO の knob が活性を失う → 空セルへの表示送信を止める（残像は戻る）
LADYLAND_FILL_EMPTY=0 swift run -c release Ladyland

# 空きノブを触りたい / 挙動が変 → 空きノブにも値を送る（従来の挙動）
LADYLAND_PARK_EMPTY_KNOBS=0 swift run -c release Ladyland

# Keystage の PAGE -/+ が効かない / VALUE エンコーダーが反応しない → 接続手順を 1 つずつ止めて切り分ける
# ⚠️ 切り分けには USB の差し直しが要る（Controller Mode はアプリ終了後も機材に居座る）
LADYLAND_KEYSTAGE_CONNECT=0 swift run -c release Ladyland     # 0x6F 接続を送らない
LADYLAND_KEYSTAGE_ASSIGNABLE=0 swift run -c release Ladyland  # Assignable 固定を送らない

# ⭐ PAGE が生きたまま設定も読める（既定 on）: 握手（Dump 取得）後に切断（0x6F payload 00）を送る。
#   書き戻しの間だけ繋ぎ直す。OLED 表示（0x28）や Clock → BPM が変ならまずここを切って切り分ける
LADYLAND_KEYSTAGE_RELEASE=0 swift run -c release Ladyland     # 切断を送らない（繋ぎっぱなし）

# Keystage の OLED 表示は既定 off（恒久表示はファームウェア制約で不可）。=1 で切替時 1 回のフラッシュ表示
LADYLAND_KEYSTAGE_OLED=1 swift run -c release Ladyland

# render の実測そのものを切る（ログを黙らせる目的では不要。平時は静かで、レート/ブロック長変化・締切危険時のみ出る）
LADYLAND_RENDER_STATS=0 swift run -c release Ladyland
# 逆に実測値を毎回見たい（リハで数字を残す）
LADYLAND_RENDER_STATS_ALL=1 swift run -c release Ladyland

# Floor Burst 連携を切る（design/15）。接続先の変更は LADYLAND_FLOOR_BURST_ADDR
LADYLAND_FLOOR_BURST=0 swift run -c release Ladyland

# Field（club-field）連携を切る → field 接続ごと切る（音は field と無関係に鳴る）
# 接続先・入場先の変更は LADYLAND_FIELD_ADDR=[::1]:7879 LADYLAND_FIELD_TARGET=#studio（または @owner#name）
LADYLAND_FIELD=0 swift run -c release Ladyland

# FGDP-50 接続時の自動 Local Control Off（CC 122 = 0）を切る（手動トグルは引き続き使える）
LADYLAND_FGDP_LOCAL_OFF=0 swift run -c release Ladyland
```

**まとめて切る**（原因が絞れないときは全部切って素の状態へ。`ESCAPE_HATCHES` と同一の集合）:

```bash
LADYLAND_BUS_FOLLOW=0 LADYLAND_MAIN_LCD=0 LADYLAND_FILL_EMPTY=0 LADYLAND_PARK_EMPTY_KNOBS=0 \
LADYLAND_RENDER_STATS=0 LADYLAND_KEYSTAGE_CONNECT=0 LADYLAND_KEYSTAGE_ASSIGNABLE=0 \
LADYLAND_KEYSTAGE_RELEASE=0 LADYLAND_FLOOR_BURST=0 LADYLAND_FIELD=0 LADYLAND_FGDP_LOCAL_OFF=0 \
LADYLAND_ROTO_VCM=0 \
  swift run -c release Ladyland
```

起動ログの `bus-follow: …` と `roto flags: …` の 2 行で、いまのモードを確認できる。

**`=1` で入れる opt-in（既定 off。マトリクスの対象外）**: `LADYLAND_SELFTEST`（MIDI なしの音声グラフ検証）、`LADYLAND_ROTO_QUIET` / `LADYLAND_ROTO_FULL` / `LADYLAND_ROTO_MIX`（ROTO の切り分け）、`LADYLAND_AU_OUT_OF_PROCESS`（外部 AU を別プロセスで読む）、`LADYLAND_BENCH`（render ベンチ）。

## 6. ドキュメント索引

- 設計: [design/06 アプリ本体](design/06-ladyland-app.md) ／ [07 field](design/07-field-architecture.md) ／ [11 host transport](design/11-host-transport.md) ／ [13 アプリ更新](design/13-app-updates.md) ／ [17 プラグインスタックと Bus](design/17-plugin-stack-and-bus.md) ／ [18 シン・Main Window](design/18-shin-main-window.md) ／ [19 拍同期・Roving Probe・3 モード Cue](design/19-signal-probe-and-cue.md) ／ [21 FGDP Orbit & MultiSampler](design/21-fgdp-orbit-and-multisampler.md) ／ [22 マルチ Workspace](design/22-workspaces.md)（全一覧は `design/`）
- 仕様: `spec/`（[05 永続化 SSOT](spec/05-persistence-ssot.md)・[08 field](spec/08-field.md)・[09 jack](spec/09-jack.md) など）
- 運用: [docs/ci.md](docs/ci.md) ／ [docs/distribute.md](docs/distribute.md) ／ [docs/live-setup-2026-08-08.md](docs/live-setup-2026-08-08.md) ／ 機材: [全機材外部制御台帳](docs/midi-gear-capabilities.md)・`docs/roto-control/`・`docs/keystage/`・`docs/xtouch/`・`docs/fgdp-50/`・`docs/l6max/`
- 利用者向け: [docs/guide/](docs/guide/) ／ [README.md](README.md)
