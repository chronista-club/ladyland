# Ladyland → FloorBurst ライブ送出

Ladyland はマスター音声と `.energy`、`.pulse`、`.cue` を送る。空間演奏は DarkNight が担う。FloorBurst の `schemas/floor_burst.kdl` と `src/audio.rs`、`src/transport.rs`、`src/macos_audio.rs` を wire 仕様の正本とする。

## 演奏中の動作

フッターに FloorBurst の LIVE・待機・OFF を表示する。クリックで送出の切替と Drop、Break、Blackout、Downbeat の Cue を操作できる。PLAY の頭出しでも Downbeat を送る。Cue の時刻には操作時点の音声ホライズン（生成済み音声の末尾）を使う。まだ音声が届いていない、またはホライズンを過ぎているときは現在時刻に 25 ms を足した値を使う。

接続先は既定で `127.0.0.1:7880`。`LADYLAND_FLOOR_BURST_ADDR` に `host:port` または `[IPv6]:port` を指定できる。送出は既定 ON で、サーバーに届かない間は約 5 秒間隔で静かに再試行する。フッターの切替は実行中のセッションに効く。`LADYLAND_FLOOR_BURST=0` は起動時から送出を止める。両 QUIC 接続とも ALPN は `unison` で、開発用証明書を許容する。

## 音声と共通時計

`mainMixer → masterLimiter → outputNode` の master limiter の bus 0 を、送信チャネルの準備ができた間だけタップする。既存の出力デバイス切替・グラフ変更の前後でタップを取り外し、出力が再開したら取り付ける。タップは事前確保した固定長リングに最初の 2 チャンネルをコピーする。モノは左右に複製し、リングが満杯ならその場で収録を打ち切る。

ワーカーは 48 kHz への帯域制限付き sinc 補間、メーター集計、10 ms 単位の切り出しを行う。48 kHz の入力は補間なしで通す。初回の先頭時刻は Mach 時計の現在値に 25 ms 足した値で、以降は累積出力フレーム数から算出する。現時刻より 250 ms を超えて遅れたら端数を捨て、現在時刻に 25 ms を足した位置から再開する。送出待ちは新しい 32 チャンクを優先し、Raw ACK の未着分は最大 16 チャンクに制限する。1 チャンクは 32 バイトの LE ヘッダと 480 フレームのステレオ S24LE で合計 2,912 バイト。

`burst.control` は Swift Unison SDK で開く。接続時、2 BPM 以上の変化時、PLAY 時に `SetTimeline` を送り、トラック情報とマスターメーターを約 10 Hz で `.energy` に送る。`.pulse` は再生状態・テンポ・Story の拍を、`.cue` は演者の操作を運ぶ。`burst.audio.ingest` は Network.framework で開き、Unison の open 応答を確認してから Raw フレームと ACK をやりとりする。

25 ms は完全な音声バッファを受け取った後に確保する先行量。検証時の macOS 27.2.1 / 96 kHz では、512 フレームを要求した AVAudioEngine のタップから 9,600 フレームずつ届いた。音声の採取から Viewer までの遅延には、このタップのバッファリングと Viewer 側の遅延も含まれる。同一マシンでは Mach の時刻基準を共有する。別マシンで同期再生する際は Viewer 側で時計差の補正が必要。

## 検証

`./scripts/test-matrix.sh --quick` でバイト列、リサンプル、端数保持、再アンカー、タップのコピーを検証する。Rust の `floor-burst server --listen 127.0.0.1:17880` を起動してから、以下で実通信を含めて実行できる。

```sh
cd ladyland
LADYLAND_TEST_FLOOR_BURST_ADDR=127.0.0.1:17880 swift test --filter FloorBurstTests
```
