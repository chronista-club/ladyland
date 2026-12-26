#pragma once
// Lady Red ('ldrd') の核（design/16 §Lady Red）。実装は Rust（`ladyland/rust-dsp/`）で、
// AU のイベントとバッファをほどく `LLRedRender` だけが `LLRedShim.mm` にある。
// ⚠️ 番地と構造体は `rust-dsp/src/{params,lib}.rs` と 1 対 1（両側のテストで固定）。
//
// 4 Slot × 16 ボイスの 2-Osc 相互変調シンセ。RT 経路（LLRedMIDI / LLRedRender）は
// 確保・ロック・ログ・ファイル I/O をしない。パラメータの範囲・初期値・対数の別は
// 核の表（`LLRedInfo`）が唯一の正で、Swift 側は写しを持たない。
#include <stdint.h>
#include <AudioToolbox/AudioToolbox.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct LLRed LLRed;

enum { LLRedSlots = 4, LLRedVoicesPerSlot = 16, LLRedMorphSources = 3 };
enum { LLRedMorphWheel = 0, LLRedMorphAftertouch = 1, LLRedMorphVelocity = 2 };

/// AUParameter の address（保存契約）。番地は不変 — 足すときは末尾へ。
/// 0..7 は Keystage / ROTO の P1 に自動配置される顔つまみ。
enum {
    LLRedCutoff = 0, LLRedResonance, LLRedFilterEnvAmt, LLRedFMAmount,
    LLRedOsc2Pitch, LLRedModAmount, LLRedBite95, LLRedFDecay,
    LLRedOsc1Wave, LLRedOsc1PW,
    LLRedOsc2Wave, LLRedRatioMode, LLRedOsc2Fine, LLRedOsc2KbdTrack,
    LLRedOscMix, LLRedHardSync, LLRedRingMod, LLRedUnison,
    LLRedModAttack, LLRedModDecay, LLRedModDest,
    LLRedLfoWave, LLRedLfoRate, LLRedLfoAmount, LLRedLfoDest,
    LLRedFilterMode, LLRedKeyTrack, LLRedVelToFilter, LLRedDistortion,
    LLRedFAttack, LLRedFSustain, LLRedFRelease,
    LLRedAAttack, LLRedADecay, LLRedASustain, LLRedARelease,
    LLRedSlotOctave, LLRedSlotPan, LLRedSlotLevel,
    LLRedWtTable, LLRedWtPos,
    LLRedParameterCount
};

typedef struct {
    float minimum, maximum, initial;
    int32_t logarithmic;  ///< 正規化空間が対数
    int32_t discrete;     ///< 段つき（Morph の対象外）
} LLRedParameterInfo;

typedef struct {
    int32_t channel, note, on, sustained;
    double velocity, aftertouch, envelope, cutoff;  ///< cutoff は変調後の Hz
} LLRedVoiceState;

typedef struct {
    double wheel, aftertouch, velocity;  ///< aftertouch は発音中の最大、velocity は直近
    int32_t activeVoices;
} LLRedLive;

typedef struct {
    uint64_t calls, totalNs, maxNs, frames, droppedMIDI;
    uint32_t frameCount;
} LLRedMeter;

LLRedParameterInfo LLRedInfo(uint32_t address);
/// 物理値 ⇄ 正規化値（log パラメータは対数空間）。Morph はこの正規化空間で足す
double LLRedNormalize(uint32_t address, double value);
double LLRedDenormalize(uint32_t address, double normalized);
/// osc2Pitch の物理値が Ratio モードで指す倍率
double LLRedHarmonicRatio(double osc2Pitch);

LLRed *LLRedCreate(void);
void LLRedDestroy(LLRed *s);
void LLRedSetRate(LLRed *s, double rate);
double LLRedRate(LLRed *s);
void LLRedSilence(LLRed *s);

void LLRedSetParameter(LLRed *s, uint32_t slot, uint32_t address, float value);
float LLRedParameter(LLRed *s, uint32_t slot, uint32_t address);
void LLRedSetMorph(LLRed *s, uint32_t slot, uint32_t source, uint32_t address, float delta);
float LLRedMorph(LLRed *s, uint32_t slot, uint32_t source, uint32_t address);
void LLRedSetSlotEnabled(LLRed *s, uint32_t slot, int enabled);
int LLRedSlotEnabled(LLRed *s, uint32_t slot);

/// AUParameterTree が指す Slot。ホスト側の口（observer / provider）はこの 2 つを使う
void LLRedSetFocus(LLRed *s, uint32_t slot);
uint32_t LLRedFocus(LLRed *s);
void LLRedSetFocusedParameter(LLRed *s, uint32_t address, float value);
float LLRedFocusedParameter(LLRed *s, uint32_t address);
/// 投影の区間。呼んだスレッドからの SetFocusedParameter だけを捨てる
/// （他スレッドの本物の編集は通す）。投影するスレッドは同時に 1 本
void LLRedBeginProjection(LLRed *s);
void LLRedEndProjection(LLRed *s);

void LLRedSetWheel(LLRed *s, float value);
uint64_t LLRedRevision(LLRed *s);
void LLRedMIDI(LLRed *s, int64_t time, uint32_t length, const uint8_t *bytes);
OSStatus LLRedRender(LLRed *s, uint32_t frames, AudioBufferList *output,
                     double sampleTime, const void *events, int metering);
LLRedVoiceState LLRedVoice(LLRed *s, uint32_t slot, uint32_t index);
LLRedLive LLRedLiveState(LLRed *s);
LLRedMeter LLRedDrainMeter(LLRed *s);

#ifdef __cplusplus
}
#endif
