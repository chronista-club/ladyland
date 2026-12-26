#pragma once
#include <stdint.h>
#include <AudioToolbox/AudioToolbox.h>
#include "LLMultiSampler.h"  // Finger Sampler 50 の核（umbrella に載せる）
#include "LLRed.h"           // Lady Red の核
#ifdef __cplusplus
extern "C" {
#endif

typedef struct LLSynth LLSynth;
enum {
    LLWave, LLPulse, LLDetune, LLSub, LLSubWave,
    LLCutoff, LLResonance, LLFilterEnv, LLKeyTrack,
    LLAttack, LLDecay, LLSustain, LLRelease, LLDrive, LLChorus,
    LLExpression, LLVibrato, LLLevel,
    LLRatio, LLFine, LLDepth, LLModDecay, LLModSustain, LLFeedback,
    LLTine, LLBrightness, LLTremolo, LLTremRate, LLParameterCount
};
typedef struct {
    int channel, note, on, sustained;
    double velocity, bend, pressure, timbre, envelope, semitones;
} LLVoiceState;
typedef struct {
    uint64_t calls, totalNs, maxNs, frames, droppedMIDI;
    uint32_t frameCount;
} LLMeter;

LLSynth *LLSynthCreate(int fm);
// Init only: after the first preset is set, before publishing the AU to a host.
void LLSynthPrimeParameters(LLSynth *s);
void LLSynthDestroy(LLSynth *s);
void LLSynthSetRate(LLSynth *s, double rate);
double LLSynthRate(LLSynth *s);
void LLSynthSilence(LLSynth *s);
void LLSynthSetParameter(LLSynth *s, uint32_t address, float value);
float LLSynthParameter(LLSynth *s, uint32_t address);
uint64_t LLSynthRevision(LLSynth *s);
void LLSynthMIDI(LLSynth *s, int64_t time, uint32_t length, const uint8_t *bytes);
OSStatus LLSynthRender(LLSynth *s, uint32_t frames, AudioBufferList *output,
                     double sampleTime, const void *events, int metering);
LLVoiceState LLSynthVoice(LLSynth *s, int index);
LLMeter LLSynthDrainMeter(LLSynth *s);
#ifdef __cplusplus
}
#endif
