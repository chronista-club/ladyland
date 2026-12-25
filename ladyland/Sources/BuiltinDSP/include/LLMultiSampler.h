#pragma once
// Finger Sampler 50 ('ldms') の C++17 核（design/16 §Finger Sampler 50）。
//
// RT 経路（LLMSMIDI / LLMSRender）は確保・ロック・ログ・ファイル I/O をしない。
// ホストが持つもの: 変換済み Float32 のソースバッファ（エンジンレート済み）と Zone 表。
// 核が持つもの: 64 ボイス・固定長キュー・三重バッファの Zone 表・計測。
#include <stdint.h>
#include <AudioToolbox/AudioToolbox.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct LLMultiSampler LLMultiSampler;

enum {
    LLMSMaxVoices = 64,
    LLMSMaxZones = 128,
    LLMSMaxSources = 64,
};

enum { LLMSTriggerOneShot = 0, LLMSTriggerGate = 1, LLMSTriggerLoop = 2 };
enum { LLMSATOff = 0, LLMSATCymbalDamp = 1, LLMSATFilterCutoff = 2, LLMSATPitchBend = 3 };

/// ノート番号の役割（FLOW / PLAY ゲートに使う）
enum {
    LLMSRoleNone = 0,      ///< パッド表に無いノート（鍵盤など）— 常に発音
    LLMSRolePad = 1,       ///< 下部 18 パッド — 割当待機中は発音を止めて制御へ回す
    LLMSRoleFlowPad = 2,   ///< 上部 A1–A8 — FLOW では発音せず制御へ回す
};

/// 1 ゾーン。フレームはすべて**いまのエンジンレート**のフレーム。
typedef struct {
    int32_t active;
    int32_t keyLow, keyHigh, rootKey, velLow, velHigh;
    float pitchKeyTrack;            ///< 0 = 固定ピッチ（ドラム）、1 = クロマチック
    int32_t sourceID;               ///< 共有ソース表の添字
    int64_t sliceStartFrame, sliceEndFrame;   ///< end <= start なら「ソースの終わりまで」
    int64_t loopStartFrame, loopEndFrame;     ///< Loop モード用（end <= start ならスライス全体）
    int64_t fadeFrames;             ///< スライス頭と尻のデクリック直線フェード
    float startFineMs, endFineMs;   ///< 微調整（CTRL つまみ）。フレームへの換算は核が行う
    int32_t triggerMode;            ///< LLMSTrigger*
    int32_t chokeGroup;             ///< 0 = なし、1..8
    float gain, pan, pitchSemitones, fineCents;
    float attack, decay, sustain, release;   ///< 秒 / sustain は 0..1
    float cutoff, resonance, drive;
    int32_t atTarget;               ///< LLMSAT*
    float stretchRatio;             ///< 将来の Time-Stretch 枠（現在は 1.0 固定で読まれる）
} LLMSZone;

/// 共有ソース。メモリはホストが所有し、差し替え後は LLMSFence が通るまで解放しない
typedef struct {
    const float *left;
    const float *right;   ///< mono なら left と同じポインタ
    int64_t frames;
} LLMSSource;

/// 制御イベント（MIDI スレッド → ホストの制御スレッド）
typedef struct {
    uint8_t kind;      ///< 1 = Note On, 0 = Note Off（8n / 9n kk 00 を正規化済み）, 2 = Poly AT
    uint8_t note;
    uint8_t value;
    uint8_t sounded;   ///< 1 = ボイスにも渡した
    uint8_t channel;
    uint64_t timeNs;   ///< 受信時刻（CLOCK_UPTIME_RAW ナノ秒。バッチ処理でも元の打鍵間隔を保つ）
} LLMSControlEvent;

/// CTRL つまみ 8 本（フォーカス中ゾーンへの上書き）
enum {
    LLMSFocusStartFine = 0, LLMSFocusEndFine, LLMSFocusPitch, LLMSFocusCutoff,
    LLMSFocusResonance, LLMSFocusDrive, LLMSFocusDecay, LLMSFocusLevel, LLMSFocusParamCount
};

typedef struct {
    uint64_t calls, totalNs, maxNs, frames, droppedMIDI;
    uint32_t frameCount;
} LLMSMeter;

LLMultiSampler *LLMSCreate(void);
void LLMSDestroy(LLMultiSampler *s);
void LLMSSetRate(LLMultiSampler *s, double rate);
double LLMSRate(LLMultiSampler *s);
/// 全ボイスを止める（レート変更・All Notes Off）。どのスレッドからでもよい
void LLMSSilence(LLMultiSampler *s);

/// ソースを差し替える（ホスト）。desc は LLMSFence が通るまで生かすこと（NULL で空にする）
void LLMSSetSource(LLMultiSampler *s, int32_t index, const LLMSSource *desc);
/// Zone 表を丸ごと差し替える（ホスト、単一書き手）。三重バッファで RT は破れた表を見ない
void LLMSSetZones(LLMultiSampler *s, const LLMSZone *zones, int32_t count);

/// render の柵。戻り値を控え、LLMSFencePassed が真になれば差し替え前のメモリを解放してよい
uint64_t LLMSFence(LLMultiSampler *s);
int LLMSFencePassed(LLMultiSampler *s, uint64_t fence);

void LLMSSetNoteRole(LLMultiSampler *s, int32_t note, int32_t role);
/// flowMode: A1–A8 を制御へ回す / armPads: 下部パッドの発音を止め制御へ回す / learn: 全ノートを制御へ
void LLMSSetGate(LLMultiSampler *s, int flowMode, int armPads, int learn);
/// RT 安全な状態照会（`MIDIRouter.routeFingerDrum` がロック無しで `Pad Learn` と上段 `A1–A8` を引く）
int LLMSIsLearning(const LLMultiSampler *s);
int LLMSIsActiveTopRowNote(const LLMultiSampler *s, int32_t note);

/// CoreMIDI 直結の入口（RT 安全）。ゲート判定 → ボイスキュー + 制御リング
void LLMSMIDI(LLMultiSampler *s, int64_t time, uint32_t length, const uint8_t *bytes);
/// ゲートを通さずボイスへ直接（割当直後の試聴・オフライン Bounce）
void LLMSMIDIDirect(LLMultiSampler *s, int64_t time, uint32_t length, const uint8_t *bytes);
/// 制御リングから 1 件取り出す（ホストの制御スレッド）。無ければ 0
int LLMSPopControl(LLMultiSampler *s, LLMSControlEvent *out);

void LLMSSetFocus(LLMultiSampler *s, int32_t zoneIndex);
void LLMSSetFocusParam(LLMultiSampler *s, uint32_t param, float value);
float LLMSFocusParam(LLMultiSampler *s, uint32_t param);
int32_t LLMSFocusZone(LLMultiSampler *s);
uint64_t LLMSFocusRevision(LLMultiSampler *s);

/// 試聴（Audition）: ソースをそのまま（1:1）出力へ混ぜる
void LLMSAuditionStart(LLMultiSampler *s, int32_t source, int64_t fromFrame, float gain);
void LLMSAuditionStop(LLMultiSampler *s);
/// 再生位置（停止中は -1）
int64_t LLMSAuditionPosition(LLMultiSampler *s);

/// 再サンプリング: 最終ステレオ出力をホスト確保のバッファへ録る。
/// threshold > 0 なら最初にそれを超えた時点から録り始める（SP-303 のオートスタート）
void LLMSCaptureArm(LLMultiSampler *s, float *left, float *right, int64_t capacity, float threshold);
/// 録音を止める。戻り値は書き終えたフレーム数（バッファを読むのは LLMSFence が通ってから）
int64_t LLMSCaptureDisarm(LLMultiSampler *s);
int64_t LLMSCaptureFrames(LLMultiSampler *s);
int LLMSCaptureStarted(LLMultiSampler *s);

OSStatus LLMSRender(LLMultiSampler *s, uint32_t frames, AudioBufferList *output,
                    double sampleTime, const void *events, int metering);

int32_t LLMSActiveVoices(LLMultiSampler *s);
/// ノートごとの直近の出力レベル（0..1、UI のインジケータドット用）
float LLMSNoteLevel(LLMultiSampler *s, int32_t note);
LLMSMeter LLMSDrainMeter(LLMultiSampler *s);

#ifdef __cplusplus
}
#endif
