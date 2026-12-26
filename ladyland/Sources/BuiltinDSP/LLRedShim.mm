// Lady Red の Apple 側の殻 — `AURenderEvent` の連結リストと `AudioBufferList` をほどいて
// Rust 核（`ladyland/rust-dsp/`）へ渡すだけ。音も状態もここには無い。
// RT 経路なので、使うのはスタックの小さなバッファだけ。
#include "LLRed.h"
#include <AudioToolbox/AUAudioUnitImplementation.h>
#include <algorithm>
#include <cmath>
#include <time.h>

// render スレッド専用の口。順番は Begin →（Drain → ApplyEvent* → Chunk）* → End
extern "C" {
double LLRedEventTime(int64_t time, double blockStart);
uint32_t LLRedRenderBegin(LLRed *s, double sampleTime);     // 1 区間の最大長を返す
double LLRedRenderDrain(LLRed *s, double now);              // 次の MIDI 予約の時刻を返す（無ければ +∞）
void LLRedApplyEventMIDI(LLRed *s, uint32_t length, const uint8_t *bytes);
void LLRedApplyEventParam(LLRed *s, uint64_t address, float value, uint32_t rampFrames);
void LLRedRenderChunk(LLRed *s, uint32_t frames, double *left, double *right);
void LLRedRenderEnd(LLRed *s);
void LLRedRecordMeter(LLRed *s, uint32_t frames, uint64_t elapsedNs);
}

OSStatus LLRedRender(LLRed *s, uint32_t frames, AudioBufferList *output,
                     double sampleTime, const void *eventList, int metering) {
    constexpr uint32_t maxChunk = 32;
    if (!output) return kAudioUnitErr_InvalidPropertyValue;
    for (uint32_t b = 0; b < output->mNumberBuffers; ++b)
        if (!output->mBuffers[b].mData || output->mBuffers[b].mDataByteSize <
            frames * output->mBuffers[b].mNumberChannels * sizeof(float)) return kAudioUnitErr_TooManyFramesToProcess;
    const uint64_t start = metering ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    const uint32_t chunk = std::min(LLRedRenderBegin(s, sampleTime), maxChunk);
    auto *event = static_cast<const AURenderEvent *>(eventList);
    for (uint32_t frame = 0; frame < frames;) {
        const double now = sampleTime + frame;
        const int limit = int(std::min(chunk, frames - frame));
        double until = std::min(now + limit, LLRedRenderDrain(s, now));
        for (; event; event = event->head.next) {
            const double at = LLRedEventTime(event->head.eventSampleTime, sampleTime);
            if (at > now) { until = std::min(until, at); break; }
            if (event->head.eventType == AURenderEventMIDI)
                LLRedApplyEventMIDI(s, event->MIDI.length, event->MIDI.data);
            else if (event->head.eventType == AURenderEventParameter || event->head.eventType == AURenderEventParameterRamp)
                LLRedApplyEventParam(s, event->parameter.parameterAddress, event->parameter.value,
                                     event->parameter.rampDurationSampleFrames);
        }
        // 時刻に小数があると until - now が limit をわずかに超える。長さは必ず整数側で縛る
        const int n = std::clamp(int(std::ceil(until - now)), 1, limit);
        double mix[2][maxChunk];
        LLRedRenderChunk(s, uint32_t(n), mix[0], mix[1]);
        for (uint32_t b = 0; b < output->mNumberBuffers; ++b) {
            auto &buffer = output->mBuffers[b]; auto *data = static_cast<float *>(buffer.mData);
            for (uint32_t c = 0; c < buffer.mNumberChannels; ++c)
                for (int i = 0; i < n; ++i)
                    data[(frame + uint32_t(i)) * buffer.mNumberChannels + c] = float(mix[(b + c) % 2][i]);
        }
        frame += uint32_t(n);
    }
    LLRedRenderEnd(s);
    if (metering) LLRedRecordMeter(s, frames, clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start);
    return noErr;
}
