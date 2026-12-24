# 22. マルチ Workspace — `hq` / `studio` / `archived-studio` × 音源フォルダ規約 × Compose 左リスト整理

> **Status**: Implemented（2026-12-22。実機での Workspace 切替・出力デバイス追従・Bounces 横断の手触りは実機確認待ち）
> **Related**: [spec/05 永続化 SSOT](../spec/05-persistence-ssot.md)（v18 スキーマ）、[design 14](14-pattern-story.md)（Story）、[design 17](17-plugin-stack-and-bus.md)（スタック / Bus）、[design 18](18-shin-main-window.md)（upEdge）、[design 20](20-compose-performer-flow.md)（Compose）、[design 21](21-fgdp-orbit-and-multisampler.md)（Finger Sampler 50）、Creo Action `mem_1CiGP8Q5QyTk8btJPNMj5o`
> **対象**: `Audio/RackDatabase.swift`（v18）、`AppState.swift`（Workspace 拡張）、`Audio/InstrumentRack.swift`（`restore(replacingAllSlots:)`・`useSystemDefaultOutput`）、`PatternStoryController.swift`（`rebind`）、`WorkspacePaths.swift`、`GlobalStageBarView.swift`（Workspace ピル）、`LeftVerbStagePeeksView.swift`（Compose 左リスト）

`ladyland.sqlite`（`rackState id=1`）と `story.kdl` がアプリ全体で 1 つだったため、ライブ用 37 トラックの Gadget パレット・
セッションミックス・FGDP-50 デモ制作が 1 つの作業場に同居し、裏で 37 個の AU が常時稼働、`Compose` 左リストも肥大化していた。
**同じ DB の中で作業場（Workspace）を分け**、切り替えるとラックごと入れ替わるようにした。

```
 ┌ 共有（切り替えても維持）────────────────────────────────┐
 │ appSettings: activeWorkspaceID・LED・ペダル・Keystage・ROTO 配色・テーマ │
 │ blob（音色の実体・sha256 重複排除）   draft（Track Drafts 棚）          │
 └──────────────────────────────────────────────────────┘
 ┌ hq ───────────┐ ┌ studio ────────┐ ┌ archived-studio（アーカイブ済み）┐
 │ workspaceState │ │ workspaceState │ │ 旧 37 トラック環境を無傷で退避     │
 │ slot / bus / FX│ │ slot / bus / FX│ │ slot / bus / FX                  │
 │ stories/hq.kdl │ │ stories/studio │ │ stories/archived-studio.kdl      │
 └───────────────┘ └────────────────┘ └──────────────────────────────────┘
```

## 1. 共有と分離の境界

| | 共有（Global） | Workspace ごと |
|---|---|---|
| 状態 | `activeWorkspaceID`、`ledFeedback` / `pedalMode` / `pedalInverted` / `keystage` / `rotoColors` / `theme` | `trackCount` / `selected` / `outputDeviceUID` / `masterGain` / `masterFXConfigured`、`internalBPM`（v18 で初めて永続化・既定 120）/ `tempoSync` / `keyRoot` / `keyScale`、Jack（`synthInput1Slot` / `secondKeyboardSlot` / `miniLabSlot` / `lpd8KnobJack`）、`drumOrbits` |
| 席・FX | `draft`（棚）と draft の FX チェーン（`pluginNode.workspaceID = ''`） | `slot` / `bus` / `pluginNode`（slot・default・bus・master） |
| 実体 | `blob` | — |
| ファイル | — | `stories/<slug>.kdl`、`~/Music/Ladyland/Bounces/<slug>/`、`~/Music/Ladyland/Workspaces/<slug>/Samples/`、`~/Music/Ladyland/Workspaces/<slug>/Sessions/` |

- **棚は全 Workspace で共有**: `hq` で棚に入れた音色を `studio` の同じ席の棚から引き出せる（`archived-studio` の棚も見える）。
  Workspace に席の行が無い index の棚は「棚だけの空席」として載る（`load()`）。
- **id = 不変 slug**（`[a-z0-9-]+`、重複は `-2` で採番）。表示名を変えても Story・Bounces・Samples・Sessions のパスは動かない。

## 2. 移行（`v18-workspaces`）

- **アップグレード起動**（`rackState` に行あり）: 旧 `rackState` / `slot` / `bus` / `pluginNode` を丸ごと **`archived-studio`**（アーカイブ済み）へ。
  **`hq`**（アクティブ）と **`studio`** は 0 トラックのクリーン状態行で作る — 行があるのでスターターセットの自動投入は走らない。
  旧ルートの `story.kdl` は `stories/archived-studio.kdl` へ 1 度だけコピー（元は残す）。`hq` / `studio` の Story はファイルが無い = 初期 Story から始まる。
- **空 DB**: `hq`（アクティブ）/ `studio` を作るが状態行は作らない — `load()` は nil のまま = 従来どおり初回起動でスターターセットが `hq` に入る。
- `save(_:includeBlobs:)` / `load()` の API は不変。**常にアクティブ Workspace に向く**。

## 3. Engine 切替の契約（`AppState.switchWorkspace(to:)`）

```
 拒否: Play ロック / 録音中 / 切替中 / DB なし
   ↓
 ① 保存予約を捨て、進行中の復元を cancel して待つ（復元途中なら切替元は保存しない）
 ② transport(.stop) → 切替元を重い保存（refresh: .all・同期）
 ③ AU エディタウィンドウと Compose 下段 FocusGroup のタブを全部閉じる
 ④ DB の activeWorkspaceID を切替（状態行が無ければクリーン行を作る）
 ⑤ Story を stories/<slug>.kdl へ rebind、Bounces / Samples / Sessions の置き場を付け替え
 ⑥ Workspace 値（BPM・Key・Jack・Drum Orbits）を適用 — nil は既定へ戻す（前の値を居座らせない）
 ⑦ rack.restore(from:, replacingAllSlots: true)
 ⑧ 出力デバイス: 保存 UID へ切替成功ならそのまま、未接続 / 未指定ならシステム既定へ
 ⑨ ロード済み Finger Sampler 50 へ Samples / Sessions を注入 → routing 更新 → 常時保存を解禁
```

- **完全 teardown**（⑦）: `snapshot.slots` に**無い**稼働席（Track 0..<64 + Drum）も `tearDownSlotContentsWithoutStashing` で engine から外し、
  席の属性（`customName` / `explicitPart` / `rotoColor` / `gain` / `pan` / `mute` / `solo` / `knobMappings` / `defaultSnapshot` / `outputTarget` / `sends` / 棚）を初期状態へ戻す。
  非アクティブ Workspace の AU は AVAudioEngine の裏で一切動かない。`.lldata` の席単位部分ロードは `replacingAllSlots: false` のまま（他の席に触れない）。
- **出力デバイス**（⑧）: 前の Workspace のデバイスを居座らせない。保存デバイスが未接続ならシステム既定へ倒し、`wantedOutputUID` に残す（後から挿されたら切り替わる — 既存の挿抜監視）。
- **新規** = 0 トラックで作って切替。**複製** = 重い保存の後で `workspaceState` / `slot` / `bus` / `pluginNode` と Story ファイルを丸ごとコピー（blob は同じ stateHash を指すだけ = 容量増ゼロ）。
- **アーカイブ**: 最後の 1 つの非アーカイブは不可。開いている Workspace をアーカイブすると残りの先頭へ自動で移る。アーカイブ済みも「開く」で一時的に閲覧・編集できる。

## 4. 音源フォルダ規約

| 置き場 | パス | 振る舞い |
|---|---|---|
| Master WAV Bounce | `~/Music/Ladyland/Bounces/<slug>/` | Workspace 切替に追従（録音中は切替自体を拒否） |
| 音源メニューの `Bounces ▸`（Finger Sampler 50） | `Bounces/` 直下 + 1 階層下の全サブフォルダ | 横断スキャンして新しい順。サブフォルダ由来は `[studio] Ladyland-Bounce-…` のようにラベル付き — `studio` の録音を `hq` からワンクリックでサンプリング |
| Resample / Zone Bounce | `~/Music/Ladyland/Workspaces/<slug>/Samples/` | 新しく生まれる個体は `MultiSamplerWAV.defaultSamplesDirectory`、ロード済みの個体は切替時に注入。絶対パスで保存済みのサンプルはそのまま読める |
| セッション録音（Workspace 所持） | `~/Music/Ladyland/Workspaces/<slug>/Sessions/` 直下 + 1 階層下（`Sessions/sess_20260923/*.wav`） | 注入の経路は Samples と同じ（`sessionsDirectory`）。その Workspace の音源メニューにだけ出る |

**音源メニュー**（Finger Sampler 50 上段の `音源`）: この Workspace のセッション（フォルダは `sess_20260923 ▸` の 2 段、新しい 50 本）→ `Bounces ▸` → `セッションを Workspace に取り込む…`。
取り込みは `Sessions/` 直下への**コピー**（wav / aif / aiff / caf。同名は連番で上書きしない。既に `Sessions/` の中にあるファイルはコピーせずそのまま開く）。隠しファイルへ写し終えてから名前を付けるので、途中のファイルは一覧に出ない。
`開く…` はコピーせず、その場のファイルを参照する。

## 5. UI

- **upEdge の Workspace ピル** `[ ⌂ hq ▾ ] [ Compose ]`: 非アーカイブ一覧（チェック付き・クリックで切替）／新規…／複製…（既定名 `"<現在名> Copy"`）／名前を変更…／この Workspace をアーカイブ（非アーカイブ 2 つ以上のとき）／アーカイブ済み ▸（開く・アーカイブ解除）。
  `Play` ロック中・録音中は切替系を disable。名前入力は alert の TextField。
- **Compose 左 L-Peek**:
  - パート見出しの `▾ / ▸` でパート単位に折りたたみ（初期は全展開、`+` で足したパートは自動で開く）。
  - 並べる席 = **中央キャンバスの演者と同じ集合**（`PerformerFlowCanvasView.memberSlots` を共用）: 稼働トラック + `+` で足した空席（`explicitPart != nil`）+ いま見ている席。voice バッジは稼働トラック数（演者カードと同じ意味）。
  - 行の右クリック（`Play` ロック外）: 音源/FX のある席は「ドラフト棚へ保存」（席は鳴らしたまま写しを棚へ）・「トラックを空にする（外す）」（unload + パート指定と名前を外す）、空席は「空トラックを外す」。

## 6. 非対象（Non-goals）

- **Setlist / Field（club-field）**: Workspace をまたいだ曲順管理や Field への Workspace 名の投影はしない。Field は従来どおりアクティブなラックだけを見る。
- **StoryCLI / RigBench の Story**: CLI は従来どおりルートの `story.kdl`（`StoryStore.defaultURL`）を読み書きする。Workspace 単位の CLI は未対応。
- **ウィンドウ配置（`window.json`）・MIDI 機材の使用設定**: アプリ共通のまま。
- Workspace の削除（物理削除）は置かない — アーカイブで十分、blob GC が参照を見て片付ける。
