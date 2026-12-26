# 内蔵楽器を使う

トラックの楽器一覧から **Lady MPE**、**Lady FM**、**Lady Red**、**Lady Sampler** を選ぶ。外部プラグインや音源ファイルの追加は不要。

## スターターセット

保存済みのラックがない初回起動では、Track 1〜4 に **E.Piano**（Lady FM）、**Warm Pad** と **Sub Bass**（Lady MPE）、**Drums**（Lady Sampler）が並ぶ。Track 1 が選ばれ、Story ファイルがまだなければ4小節のデモが入る。上部バー（`upEdge`）の **再生** を押すとデモがループする。

既存環境では、ファイルメニューの **スターターセットを読込…** から同じ構成を呼び出せる。確認すると Track 1〜4 と現在の Story が置き換わり、元の各トラックの直列スタック一式はそれぞれのトラックの Draft 棚に残る。

外部 MIDI Clock が届いていないときは、上部バーの BPM ステッパーで 20〜300 BPM の内部テンポを変更できる。上部バーの鍵盤アイコンと **Tab** キーで Mac のキーボード演奏を切り替え、**Z / X** でオクターブを動かす。

## キーボード

通常の MIDI ch1 は最大16音の和音に対応する。Pitch Bend は ±2 半音。Polyphonic Aftertouch は押し込んだ鍵だけに効く。MPE 鍵盤では ch2–16 の member を使い、各鍵の Pitch Bend は ±48 半音。サスティンペダルも使える。

Lady MPE は Warm Pad が初期音色。ベース、ブラス、リード、プラック、CS-80 Expressive をプリセットから選べる。Lady FM は Stage E.Piano が初期音色で、ベル、ベース、パッド、クラビ、マレットを選べる。FM Depth と Tine / Bell を上げるほど倍音が増え、Expression は velocity / pressure / CC74 の効き具合を調整する。

各楽器の画面でプリセットとスライダーを操作する。画面下の「16 ボイス・ライブ」を開くとノート、ベンド、圧力、音色、エンベロープが見える。公開パラメータは既存の ROTO ノブ割当と Story からも操作できる。音色と変更値は既存セッション保存に含まれる。

## Lady Red

硬くて前に出るバーチャルアナログ。**A / B / C / D** の 4 つの Slot を重ねて鳴らす。Slot ボタンの赤い点で重ねる / 外す、文字の方で編集する Slot を選ぶ。ROTO や Keystage のノブは、選んだ Slot に付いてくる。

**Morph**: `WHEEL` / `POLY AT` / `VELOCITY` のどれかを押してからノブを回すと、その操作でノブがどこまで動くかを決められる（ダブルクリックで消す）。Mod Wheel 1 本で明るさと歪みを同時に動かしたり、Poly AT で和音の 1 音だけを開いたりできる。

**Wavetable**: OSC 1 / OSC 2 の波形で、波が 3 枚重なったアイコンを選ぶ。表（Harmonic / Formant / Glass / Bell / Organ / Fold / Pulse Sweep / Vocal）は OSC 1 の下のメニューで選び、`WT Pos` で表の中を移動する。両方の OSC を Wavetable にしたときは、表と位置を共有する。`WT Pos` には Morph が付き、Mod Env と LFO の行き先を `PW` にすると位置も動く。

**文字を隠す**: 右上の `Aa` を切ると、見出しとノブの名前・数値が消える。位置は動かない。触ったノブ（画面でも、ROTO や Keystage でも）だけ、名前と値が 1 秒ほど浮かぶ。

ノブは Shift を押しながらで微調整、ダブルクリックで初期値。OSC 2 をノイズ（ギザギザのアイコン）にすると Fine が雑音の色に、`RATIO` を点けると Pitch が倍音比になる。

## ドラム

Lady Sampler の **Load Starter Kit / スターターキットを読込 / Starter-Kit laden** を押すと、8パッドすべてを次の音に入れ替える。

| Pad | 音 |
|---|---|
| 1 | Kick |
| 2 | Rim |
| 3 | Snare |
| 4 | Clap |
| 5 | Closed Hat |
| 6 | Open Hat |
| 7 | Low Tom |
| 8 | Cymbal |

キットのパッドは連打のたびに頭から鳴る。通常のファイルを読み直したパッドは、従来の再生／一時停止に戻る。生成ファイルは Application Support の `ladyland/starter-kit/` に保存され、次回起動も同じ URL から読み込む。

表示言語はアプリの英語・日本語・ドイツ語の設定に追従する。音が出ないときはトラックの MIDI フォーカス、音量、画面上部の sample rate とボイスモニターを確認する。
