# シン・Main Window・直列プラグインスタック・Bus / Master ガイド

Ladyland のメイン画面は `CreoUI` Principal Layout（5 領域 `upEdge` / `leftEdge` / `center` / `rightEdge` / `downEdge`）と、制作の時間軸に沿った **3 つの時間視点レンズ（`Compose` → `Perform` → `Produce`）** で構成されています。

## 1. 3 つの時間視点レンズ（`upEdge` 左端）

同じ 64 トラック・Bus 1–8・Master のラックを、作業フェーズに応じた空間姿勢と保護ルールで覗き替えます。各レンズで開閉した左右ドロワー（Peek）や下段ドックのモードは**レンズごとに独立して記憶**され、`window.json` に自動保存されます。

- **`Compose`（仕込み）**: 右 `/strip` インスペクタと下段 `Tiles` を開いた既定姿勢。プラグインの前後挿入・削除・順序入替、Output / Aux Send 配線、トラック名編集、64 席マクロノブ割当のすべてを解放します。
- **`Perform`（本番演奏）**: 左右 Peek を自動で畳んで中央のプラグイン画面・ステージを最大化します。**誤操作ロック（`Locked`）** が有効になり、`+FX`・削除・再配線・`⌘⏎` ドラフト昇格を隠すとともに、メイン画面内テキスト欄へのフォーカス奪取を遮断して `Esc`（全消音 Panic）・`1–8`・矢印・`⌥←/→` を確実に通します。Mac キーボードで弾く `Tab` 演奏モードは独立トグルのまま使えます。
- **`Produce`（録音・仕上げ）**: 右 `/strip` と下段 `Mini Mixer` を開き、`upEdge` および下段ヘッダに **Master WAV Bounce 録音**・**全ピーク一括リセット**・**Track Default 保存/復元**・**`.lldata` スナップショット書き出し/部分読み込み** を表示します。

## 2. 5 領域の操作（`leftEdge` / `center` / `rightEdge` / `downEdge`）

- **`leftEdge`（左レール）**:
  - 上段アイコンで中央ステージを **`Play`**（演奏・チェーン編集）/ **`Mixer`**（フルミキサー）/ **`Story`**（タイムライン）/ **`Studio`**（Jack 結線・3D デスク）へ直行切替します。
  - 下段アイコンで **プラグインカタログ Peek**（`All / Inst / MIDI / FX` フィルタ＋メーカー/名前インクリメンタル検索＋ワンクリック挿入）と、選択トラックの **ドラフト棚 Peek**（直列スタック構成バッジ確認・ワンクリック試奏・`⌘⏎` 空き席昇格・既定音色の保存/復元）を開閉します。境界線のドラッグで幅を変えられます。
- **`center`（中央ステージ — `Play`）**:
  - 上部ストリップ切替バーから **選択中 Track (`T1–T64`)**・**`Buses (1–8)`**・**`Master`** のいずれにもフォーカスできます（Bus や Master を編集中も、外部 MIDI 鍵盤の演奏先は選択 Track のまま維持されます）。
  - 直下のシグナルチェーンバー（`[+ MIDI FX] → [Instrument] → [+ Audio FX] → [Output]`）では、チップのクリックでその AU プラグイン画面を中央 `FocusPane` に表示し、左端ランプで Bypass、窓アイコンで別ウィンドウ展開、右クリックメニューから **`この前に挿入…` / `この後に挿入…`**・前後の順序移動・削除を行えます。
- **`rightEdge`（右レール）**:
  - **`/strip`**: フォーカス中の Track / Bus / Master に応じたインスペクタと **`INST` 64 席マクロノブ割当マトリクス** を表示します。1 つの Track または Bus 内の複数プラグイン（MIDI FX・音源・複数の Audio FX）のパラメータを同じ 64 席へ横断割り当てでき、ROTO CONTROL（モーター・カラー・LCD）と Keystage OLED にそのまま投影されます。
  - **`/roto`・`/keystage`・`/lpd8`**: 各ハードウェアの物理面・設定（右上の窓アイコンで別ウィンドウへ切り離し可）。
  - **`/log`（下端）**: Debug ログのリアルタイム確認。
- **`downEdge`（下段ドック — 3 モード切替）**:
  - **`Tiles`（タイルデッキ）**: **`Tracks ⇄ Buses` 1-tap トグル** で 64 トラックのタイル列（番号ハンドルのドラッグで席入替）と、`B1–B8` + `Master` のバスタイル列を切り替えて素早く選択・レベル監視できます。
  - **`Mini Mixer`（ミニミキサー & Sends Dock）**: 中央で大きな AU プラグイン画面を見ながら、足元で 8ch（`Tracks` バンク送り ⇄ `Buses B1–B8`）＋常設 `Master` のフェーダー、Mute/Solo、Inserts (`FX`)、Aux Sends (`Snd`)、Output 先、Peak Hold / `CLIP` リセットを同時操作できます。
  - **`Collapse`（畳む）**: 本体を高さ 0pt に畳み、中央ステージの縦幅を最大化します。

## 3. Bus 1–8・Post-Fader Aux Sends・実機 X-Touch 連動

- 各 Track の Output は既定の **`Master`** のほか任意の **`Bus 1–8`** へ直結でき、さらにフェーダー通過後の **Post-Fader Aux Sends（`Bus 1–8`）** でリバーブやディレイ等の空間系バスへ並列送出できます。
- Bus どうしのカスケード接続（`Bus A → Bus B → Master` や Bus 間 Aux Send）もサポートしており、循環（DAG 閉路）になる接続先はメニューおよびスライダー上で自動的に無効化されます。
- 実機 Behringer X-Touch の **`BUSES` ボタン**（および画面上の `Tracks ⇄ Buses` ボタン）を 1 タップすると、左 8 本のモーターフェーダー・ロータリー・Select/Mute/Solo・スクリブルストリップが `T1–T64` バンクと `B1–B8` へ双方向切替します（右端 Master フェーダーは常設固定、フェーダーに触れている最中のレイヤー切替は指を離すまで自動保護されます）。

## 4. `Produce` での Master WAV バウンス録音

1. `upEdge` で **`Produce`** レンズを選び、必要に応じて右隣のメニューから **`24-bit PCM`** または **`32-bit Float`** を選択します。
2. **`WAV 録音`（`Bounce WAV`）** を押すと、`Master` ストリップ最終段（Master Audio FX 通過後）の出力をオーディオスレッド非ブロッキングで `~/Music/Ladyland/Bounces/Ladyland-Bounce-{日時}.wav` へ直接録音します。
3. もう一度ボタンを押して停止すると WAV ファイルが確定し、メニューの **`直近の WAV を Finder で開く`** からすぐに確認・書き出しできます。各ストリップの **`CLIP` / Peak Hold バッジ**（または `全ピーククリア`）で過大入力がないか合わせて確認できます。
