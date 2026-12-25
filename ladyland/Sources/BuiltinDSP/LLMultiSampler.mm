// Finger Sampler 50 ('ldms') の C++17 核。
//
// 鉄則（BuiltinDSP.mm と同じ）: LLMSMIDI / LLMSRender の経路は確保・ロック・
// 参照カウント・ログ・ファイル I/O をしない。ホストとの受け渡しは
//   - ソース: ホスト所有の記述子ポインタを atomic で差し替え（解放は柵 LLMSFence の後）
//   - Zone 表: 三重バッファ（ホストが裏を書いて中と交換、RT は中を表と交換）
//   - MIDI: 固定長キュー（producer フラグで書き手を 1 つに絞る。取り合いは緊急消音）
//   - 制御イベント: 固定長リング（MIDI スレッド → ホストの制御スレッド）
#include "LLMultiSampler.h"
#include <AudioToolbox/AUAudioUnitImplementation.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <time.h>

namespace {
constexpr double msPi = 3.14159265358979323846;
constexpr int msQueueSize = 1024, msControlSize = 512;
constexpr int stageIdle = 0, stageAttack = 1, stageDecay = 2, stageSustain = 3,
              stageRelease = 4, stageFade = 5;
/// チョーク（同グループの別ノート）と All Notes Off の減衰時間
constexpr double chokeSeconds = 0.003;
/// ボイススチール時のデクリック減衰時間（2–3ms）
constexpr double stealSeconds = 0.0025;
/// 試聴の開始・停止のフェード
constexpr double auditionFadeSeconds = 0.005;
/// OneShot の Decay がこれ以上なら「減衰なし」（素材の長さのまま鳴らす）
constexpr float decayOff = 9.99f;
/// FLOW モード操作子（A1–A8）直後の LinkGroup 同時ゴースト抑制窓（8ms）
constexpr uint64_t msLinkGroupWindowNs = 8000000ULL;

struct MSMessage { int64_t time; uint64_t generation; uint8_t status, a, b; bool relative; };
bool msRelativeTime(int64_t time) { return time >= AUEventSampleTimeImmediate && time < 0; }
double msEventTime(int64_t time, double blockStart) {
    return msRelativeTime(time) ? blockStart + double(time - AUEventSampleTimeImmediate) : double(time);
}
template<typename Consume> void msParseMIDI(const uint8_t *bytes, uint32_t length, Consume consume) {
    for (uint32_t i=0; bytes && i<length;) {
        uint8_t status=bytes[i], kind=status&0xf0;
        if (status < 0x80 || status == 0xf0) return;
        uint32_t size=kind==0xc0 || kind==0xd0 ? 2 : 3;
        if (kind == 0xf0) size=status==0xf2 ? 3 : (status==0xf1 || status==0xf3 ? 2 : 1);
        if (length-i < size) return;
        uint8_t a=size>1 ? bytes[i+1] : 0, b=size>2 ? bytes[i+2] : 0;
        if (a > 127 || b > 127) return;
        if (kind < 0xf0 && !consume(status,a,b)) return;
        i+=size;
    }
}
/// FGDP-50 は Note Off に `8n` を使わず `9n kk 00` だけを送る。両方を Note Off とみなす
inline bool msIsNoteOff(uint8_t status, uint8_t velocity) {
    const uint8_t kind = status & 0xf0;
    return kind == 0x80 || (kind == 0x90 && velocity == 0);
}
inline bool msIsNoteOn(uint8_t status, uint8_t velocity) {
    return (status & 0xf0) == 0x90 && velocity > 0;
}

struct ZoneTable { LLMSZone zones[LLMSMaxZones]; int32_t count = 0; };

inline float msAt(const float *d, int64_t i, int64_t n) { return (i < 0 || i >= n) ? 0.f : d[i]; }
/// 4 点 Hermite（Catmull-Rom）。整数位置では元のサンプルをそのまま返す
inline double msHermite(const float *d, double pos, int64_t n) {
    const double base = std::floor(pos);
    const int64_t i = int64_t(base);
    const double t = pos - base;
    const double xm1 = msAt(d,i-1,n), x0 = msAt(d,i,n), x1 = msAt(d,i+1,n), x2 = msAt(d,i+2,n);
    if (t == 0) return x0;
    const double c1 = 0.5*(x1-xm1);
    const double c2 = xm1 - 2.5*x0 + 2*x1 - 0.5*x2;
    const double c3 = 0.5*(x2-xm1) + 1.5*(x0-x1);
    return ((c3*t + c2)*t + c1)*t + x0;
}

struct MSVoice {
    int stage = stageIdle, zone = -1, note = 0, channel = 0, mode = 0, choke = 0, atTarget = 0;
    bool down = false;
    uint64_t age = 0;
    // サンプル読み出し層。pitchRatio（音程 = 読み出し速度）と stretchRatio（時間伸縮）を
    // 分けて持つ。Hermite 経路は stretchRatio = 1 のみを実装し、将来 Granular / Phase
    // Vocoder がここへ差し込まれる（ボイスの外の API は変えない）
    double pos = 0, pitchRatio = 1, stretchRatio = 1;
    int64_t start = 0, end = 0, loopStart = 0, loopEnd = 0, fade = 0;
    int source = -1;
    const LLMSSource *src = nullptr;
    double env = 0, velocity = 0, pressure = 0, damp = 1, dampMul = 1;
    double fadeGain = 1, fadeStep = 0;
    double attackStep = 1, decayMul = 1, sustain = 1, releaseMul = 0, gainL = 1, gainR = 1;
    double drive = 0, drivePre = 1, driveNorm = 1, crush = 0;
    bool filterOn = false;
    double a1 = 1, a2 = 0, a3 = 0, k = 2;
    double ic1L = 0, ic2L = 0, ic1R = 0, ic2R = 0;
    double basePitchSemis = 0;
    double level = 0;
    // スチール後に始める予約
    bool pending = false;
    /// 予約中に Note Off が届いたら false（始めた直後に離す。届いた Off を失わない）
    bool pendingDown = true;
    int pendingZone = -1, pendingNote = 0, pendingChannel = 0, pendingVelocity = 0;
};
}

struct LLMultiSampler {
    std::atomic<double> rate{44100};
    MSVoice voices[LLMSMaxVoices];
    ZoneTable tables[3];
    int hostBack = 0, front = 2;
    std::atomic<int> middle{1};
    std::atomic<const LLMSSource *> sources[LLMSMaxSources];
    std::atomic<uint8_t> roles[128];
    std::atomic<int> flowMode{0}, armPads{0}, learn{0};
    // producer フラグ内で読み書きする（FLOW 操作子直後の LinkGroup 同時ゴースト抑止）
    bool hasLastFlowControl = false;
    uint64_t lastFlowControlNs = 0;
    uint8_t lastFlowControlNote = 0;
    uint8_t lastFlowControlVel = 0;
    uint64_t suppressedGeneration = 0;
    uint16_t suppressedNoteOns[16][128] = {};
    MSMessage queue[msQueueSize];
    std::atomic<uint64_t> read{0}, write{0}, dropped{0};
    std::atomic_flag producer = ATOMIC_FLAG_INIT;
    std::atomic<uint64_t> generation{0};
    uint64_t renderedGeneration = 0;
    LLMSControlEvent control[msControlSize];
    std::atomic<uint64_t> controlRead{0}, controlWrite{0}, controlDropped{0};
    std::atomic<int32_t> focus{-1};
    std::atomic<float> focusParams[LLMSFocusParamCount];
    std::atomic<uint64_t> focusRevision{0};
    std::atomic<int32_t> auditionSource{-1};
    std::atomic<int64_t> auditionFrom{0};
    std::atomic<float> auditionGain{1};
    std::atomic<uint64_t> auditionSerial{0};
    uint64_t auditionSeen = 0;
    int32_t auditionPlaying = -1;
    int64_t auditionPos = 0;
    double auditionRamp = 0, auditionTarget = 0;
    std::atomic<int64_t> auditionPublished{-1};
    std::atomic<float *> captureLeft{nullptr}, captureRight{nullptr};
    std::atomic<int64_t> captureCapacity{0}, captureWritten{0};
    std::atomic<float> captureThreshold{0};
    std::atomic<int> captureArmed{0}, captureStarted{0};
    std::atomic<uint64_t> renderStarts{0}, renderEnds{0};
    std::atomic<float> noteLevels[128];
    std::atomic<int32_t> activeVoices{0};
    std::atomic<uint64_t> calls{0}, totalNs{0}, maxNs{0}, frames{0};
    std::atomic<uint32_t> frameCount{0};
    uint64_t age = 0;

    LLMultiSampler() {
        for (auto &s: sources) s.store(nullptr);
        for (auto &r: roles) r.store(LLMSRoleNone);
        for (auto &p: focusParams) p.store(0);
        for (auto &l: noteLevels) l.store(0);
    }

    const ZoneTable &table() const { return tables[front]; }

    /// ゾーンにフォーカスの上書き（CTRL つまみ）を重ねた値を返す
    LLMSZone effective(int index) const {
        LLMSZone z = table().zones[index];
        if (focus.load(std::memory_order_acquire) == index) {
            z.startFineMs = focusParams[LLMSFocusStartFine].load(std::memory_order_relaxed);
            z.endFineMs = focusParams[LLMSFocusEndFine].load(std::memory_order_relaxed);
            z.pitchSemitones = focusParams[LLMSFocusPitch].load(std::memory_order_relaxed);
            z.cutoff = focusParams[LLMSFocusCutoff].load(std::memory_order_relaxed);
            z.resonance = focusParams[LLMSFocusResonance].load(std::memory_order_relaxed);
            z.drive = focusParams[LLMSFocusDrive].load(std::memory_order_relaxed);
            z.decay = focusParams[LLMSFocusDecay].load(std::memory_order_relaxed);
            z.gain = focusParams[LLMSFocusLevel].load(std::memory_order_relaxed);
        }
        return z;
    }

    void fadeOut(MSVoice &v, double seconds, double sr) {
        if (v.stage == stageIdle) return;
        if (v.stage == stageFade) return;  // すでに消えかけている
        v.stage = stageFade;
        v.fadeGain = 1;
        v.fadeStep = 1.0 / std::max(1.0, seconds * sr);
    }

    /// ブロックごとの係数（ソース・音程・フィルタ・パン）。ゾーン表の差し替えにも追従する
    void prepare(MSVoice &v, double sr) {
        if (v.stage == stageIdle) return;
        const ZoneTable &t = table();
        if (v.zone < 0 || v.zone >= t.count || !t.zones[v.zone].active) {
            fadeOut(v, chokeSeconds, sr);
        }
        if (v.zone < 0 || v.zone >= t.count) { v.src = nullptr; return; }
        const LLMSZone z = effective(v.zone);
        v.src = (z.sourceID >= 0 && z.sourceID < LLMSMaxSources)
            ? sources[z.sourceID].load(std::memory_order_seq_cst) : nullptr;
        if (!v.src || v.src->frames <= 0 || !v.src->left) { v.src = nullptr; return; }
        v.end = std::min(v.end, v.src->frames);
        v.loopEnd = std::min(v.loopEnd, v.end);
        const double pressure = v.pressure;
        double semis = z.pitchSemitones + z.fineCents / 100.0
            + z.pitchKeyTrack * double(v.note - z.rootKey);
        if (v.atTarget == LLMSATPitchBend) semis += pressure * 2.0;
        v.pitchRatio = std::exp2(std::clamp(semis, -48.0, 48.0) / 12.0);
        v.stretchRatio = z.stretchRatio > 0 ? z.stretchRatio : 1.0;
        const double gain = std::clamp(double(z.gain), 0.0, 2.0) * v.velocity;
        const double angle = (std::clamp(double(z.pan), -1.0, 1.0) + 1) * msPi / 4;
        v.gainL = gain * std::cos(angle) * std::sqrt(2.0);
        v.gainR = gain * std::sin(angle) * std::sqrt(2.0);
        v.attackStep = 1.0 / std::max(1.0, double(z.attack) * sr);
        v.sustain = std::clamp(double(z.sustain), 0.0, 1.0);
        const double decay = std::max(0.005, double(z.decay));
        v.decayMul = std::exp(-1.0 / (decay * sr));
        if (v.mode == LLMSTriggerOneShot && z.decay >= decayOff) v.decayMul = 1;
        v.releaseMul = std::exp(-1.0 / (std::max(0.002, double(z.release)) * sr));
        double cutoff = std::clamp(double(z.cutoff), 20.0, 20000.0);
        if (v.atTarget == LLMSATFilterCutoff) cutoff = std::min(20000.0, cutoff * std::exp2(pressure * 4));
        const double resonance = std::clamp(double(z.resonance), 0.0, 1.0);
        v.filterOn = cutoff < 19900 || resonance > 0.001;
        if (v.filterOn) {
            const double g = std::tan(msPi * std::min(cutoff, sr * 0.45) / sr);
            v.k = 2 - 2 * resonance * 0.97;
            v.a1 = 1 / (1 + g * (g + v.k)); v.a2 = g * v.a1; v.a3 = g * v.a2;
        }
        v.drive = std::clamp(double(z.drive), 0.0, 1.0);
        v.drivePre = 1 + v.drive * 9;
        v.driveNorm = 1 / std::tanh(v.drivePre);
        // Lo-Fi の量子化（drive 0.05 以上で 16bit → 10bit 相当まで粗くなる）
        v.crush = v.drive > 0.05 ? std::exp2(16 - 6 * v.drive) : 0;
        if (v.atTarget == LLMSATCymbalDamp && pressure > 0) {
            // 押し込むほど速く消える（1.5s → 15ms）。離しても戻らない = シンバルを掴んだ
            const double tau = 1.5 + (0.015 - 1.5) * pressure;
            v.dampMul = std::exp(-1.0 / (tau * sr));
        } else v.dampMul = 1;
    }

    void begin(MSVoice &v, int zoneIndex, int note, int channel, int velocity, double sr) {
        const LLMSZone z = effective(zoneIndex);
        v = MSVoice{};
        v.zone = zoneIndex; v.note = note; v.channel = channel; v.down = true;
        v.mode = z.triggerMode; v.choke = z.chokeGroup; v.atTarget = z.atTarget;
        v.velocity = std::clamp(velocity / 127.0, 0.0, 1.0);
        v.age = ++age;
        v.source = z.sourceID;
        const LLMSSource *src = (z.sourceID >= 0 && z.sourceID < LLMSMaxSources)
            ? sources[z.sourceID].load(std::memory_order_seq_cst) : nullptr;
        if (!src || src->frames <= 1 || !src->left) { v.stage = stageIdle; return; }
        const int64_t n = src->frames;
        int64_t start = z.sliceStartFrame + int64_t(std::llround(z.startFineMs * sr / 1000.0));
        int64_t end = z.sliceEndFrame > z.sliceStartFrame ? z.sliceEndFrame : n;
        end += int64_t(std::llround(z.endFineMs * sr / 1000.0));
        start = std::clamp<int64_t>(start, 0, n - 1);
        end = std::clamp<int64_t>(end, start + 1, n);
        v.start = start; v.end = end;
        if (z.loopEndFrame > z.loopStartFrame) {
            v.loopStart = std::clamp<int64_t>(z.loopStartFrame, start, end - 1);
            v.loopEnd = std::clamp<int64_t>(z.loopEndFrame, v.loopStart + 1, end);
        } else { v.loopStart = start; v.loopEnd = end; }
        v.fade = std::max<int64_t>(0, std::min<int64_t>(z.fadeFrames, (end - start) / 2));
        v.pos = double(start);
        v.stage = stageAttack;
        v.env = 0;
        prepare(v, sr);
    }

    void noteOn(int channel, int note, int velocity, double sr) {
        const ZoneTable &t = table();
        auto matches = [&](const LLMSZone &z) {
            return z.active && note >= z.keyLow && note <= z.keyHigh
                && velocity >= z.velLow && velocity <= z.velHigh;
        };
        // チョーク: 同じグループの鳴っているボイスを 3ms で消す（同じノートの再打鍵も含む）。
        // 先に全部消してから鳴らす — 同じ打鍵で重ねたレイヤー同士は消し合わない
        for (int zi = 0; zi < t.count; ++zi) {
            const LLMSZone &z = t.zones[zi];
            if (!matches(z) || z.chokeGroup <= 0) continue;
            for (auto &v: voices)
                if (v.stage != stageIdle && v.choke == z.chokeGroup) fadeOut(v, chokeSeconds, sr);
        }
        for (int zi = 0; zi < t.count; ++zi) {
            if (!matches(t.zones[zi])) continue;
            int index = -1;
            for (int i=0; i<LLMSMaxVoices; ++i) if (voices[i].stage == stageIdle) { index = i; break; }
            if (index >= 0) { begin(voices[index], zi, note, channel, velocity, sr); continue; }
            // スチール: リリース中で最も小さいもの → 無ければ最古。2.5ms で消してから始める
            double quietest = 2;
            for (int i=0; i<LLMSMaxVoices; ++i)
                if (voices[i].stage == stageRelease && voices[i].env < quietest) {
                    quietest = voices[i].env; index = i;
                }
            if (index < 0) {
                index = 0;
                for (int i=1; i<LLMSMaxVoices; ++i) if (voices[i].age < voices[index].age) index = i;
            }
            auto &victim = voices[index];
            if (victim.stage != stageFade) {
                victim.stage = stageFade; victim.fadeGain = 1;
                victim.fadeStep = 1.0 / std::max(1.0, stealSeconds * sr);
            }
            victim.pending = true; victim.pendingDown = true; victim.pendingZone = zi; victim.pendingNote = note;
            victim.pendingChannel = channel; victim.pendingVelocity = velocity;
        }
    }

    void midi(uint8_t status, uint8_t a, uint8_t b, double sr) {
        const int ch = status & 15, kind = status & 0xf0;
        if (msIsNoteOn(status, b)) { noteOn(ch, a, b, sr); return; }
        if (msIsNoteOff(status, b)) {
            for (auto &v: voices) {
                // スチール待ち（フェード中）の予約にも Off を届ける
                if (v.pending && v.pendingNote == a && v.pendingChannel == ch) v.pendingDown = false;
                if (v.stage == stageIdle || v.stage == stageFade || !v.down) continue;
                if (v.note != a || v.channel != ch) continue;
                v.down = false;
                if (v.mode != LLMSTriggerOneShot && v.stage != stageRelease) v.stage = stageRelease;
            }
            return;
        }
        if (kind == 0xa0) {
            for (auto &v: voices)
                if (v.stage != stageIdle && v.note == a && v.channel == ch) {
                    v.pressure = b / 127.0;
                    prepare(v, sr);
                }
            return;
        }
        if (kind == 0xb0 && (a == 120 || a == 123)) allOff(sr);
    }

    void allOff(double sr) { for (auto &v: voices) { v.pending = false; fadeOut(v, chokeSeconds, sr); } }

    /// 1 ボイス 1 サンプル。戻り値は鳴ったか
    bool tick(MSVoice &v, double sr, double &outL, double &outR) {
        if (v.stage == stageIdle) return false;
        double fadeGain = 1;
        if (v.stage == stageFade) {
            v.fadeGain -= v.fadeStep;
            if (v.fadeGain <= 0) {
                if (v.pending) {
                    const int zone = v.pendingZone, note = v.pendingNote,
                              channel = v.pendingChannel, velocity = v.pendingVelocity;
                    const bool down = v.pendingDown;
                    begin(v, zone, note, channel, velocity, sr);
                    if (!down && v.stage != stageIdle) {
                        v.down = false;
                        if (v.mode != LLMSTriggerOneShot) v.stage = stageRelease;
                    }
                } else v.stage = stageIdle;
                return false;
            }
            fadeGain = v.fadeGain;
        }
        const LLMSSource *src = v.src;
        if (!src) { v.stage = stageIdle; return false; }
        if (v.mode == LLMSTriggerLoop && v.pos >= double(v.loopEnd) && v.loopEnd > v.loopStart)
            v.pos = double(v.loopStart) + std::fmod(v.pos - double(v.loopEnd), double(v.loopEnd - v.loopStart));
        if (v.pos >= double(v.end)) { v.stage = stageIdle; return false; }
        // エンベロープ
        switch (v.stage) {
        case stageAttack:
            v.env += v.attackStep;
            if (v.env >= 1) { v.env = 1; v.stage = stageDecay; }
            break;
        case stageDecay:
            if (v.mode == LLMSTriggerOneShot) {
                v.env *= v.decayMul;  // OneShot = AD（Decay が最大なら素材なりに鳴らす）
                if (v.env < 1e-5) { v.stage = stageIdle; return false; }
            } else {
                v.env = v.sustain + (v.env - v.sustain) * v.decayMul;
                if (std::abs(v.env - v.sustain) < 1e-4) { v.env = v.sustain; v.stage = stageSustain; }
            }
            break;
        case stageRelease:
            v.env *= v.releaseMul;
            if (v.env < 1e-5) { v.stage = stageIdle; return false; }
            break;
        default: break;
        }
        v.damp *= v.dampMul;
        if (v.damp < 1e-4) { v.stage = stageIdle; return false; }
        // スライス頭と尻のデクリック
        double edge = 1;
        if (v.fade > 0) {
            const double fromStart = v.pos - double(v.start), toEnd = double(v.end) - v.pos;
            if (fromStart < double(v.fade)) edge *= fromStart / double(v.fade);
            if (v.mode != LLMSTriggerLoop && toEnd < double(v.fade)) edge *= toEnd / double(v.fade);
        }
        const int64_t n = src->frames;
        double l = msHermite(src->left, v.pos, n);
        double r = (src->right && src->right != src->left) ? msHermite(src->right, v.pos, n) : l;
        if (v.filterOn) {
            const double v3l = l - v.ic2L, v1l = v.a1 * v.ic1L + v.a2 * v3l,
                         v2l = v.ic2L + v.a2 * v.ic1L + v.a3 * v3l;
            v.ic1L = 2 * v1l - v.ic1L; v.ic2L = 2 * v2l - v.ic2L; l = v2l;
            const double v3r = r - v.ic2R, v1r = v.a1 * v.ic1R + v.a2 * v3r,
                         v2r = v.ic2R + v.a2 * v.ic1R + v.a3 * v3r;
            v.ic1R = 2 * v1r - v.ic1R; v.ic2R = 2 * v2r - v.ic2R; r = v2r;
        }
        if (v.drive > 0.001) {
            l = std::tanh(l * v.drivePre) * v.driveNorm;
            r = std::tanh(r * v.drivePre) * v.driveNorm;
            if (v.crush > 0) { l = std::round(l * v.crush) / v.crush; r = std::round(r * v.crush) / v.crush; }
        }
        const double amp = v.env * v.damp * edge * fadeGain;
        outL += l * amp * v.gainL;
        outR += r * amp * v.gainR;
        v.level = std::max(v.level, amp * std::max(v.gainL, v.gainR));
        // Hermite 経路: 読み出し速度 = pitchRatio。stretchRatio は保持のみ（将来枠）
        v.pos += v.pitchRatio;
        return true;
    }
};

extern "C" {
LLMultiSampler *LLMSCreate(void) { return new LLMultiSampler(); }
void LLMSDestroy(LLMultiSampler *s) { delete s; }
void LLMSSetRate(LLMultiSampler *s, double rate) { if (rate > 0) s->rate.store(rate); }
double LLMSRate(LLMultiSampler *s) { return s->rate.load(); }
void LLMSSilence(LLMultiSampler *s) { s->generation.fetch_add(1, std::memory_order_release); }

void LLMSSetSource(LLMultiSampler *s, int32_t index, const LLMSSource *desc) {
    if (index < 0 || index >= LLMSMaxSources) return;
    // seq_cst: 差し替え（store）→ 柵の読み（LLMSFence の load）の順序を形式的に保証する
    s->sources[index].store(desc, std::memory_order_seq_cst);
}
void LLMSSetZones(LLMultiSampler *s, const LLMSZone *zones, int32_t count) {
    auto &back = s->tables[s->hostBack];
    const int32_t n = std::clamp(count, 0, int32_t(LLMSMaxZones));
    if (n > 0 && zones) std::memcpy(back.zones, zones, sizeof(LLMSZone) * size_t(n));
    for (int32_t i = n; i < LLMSMaxZones; ++i) back.zones[i].active = 0;
    back.count = n;
    s->hostBack = s->middle.exchange(s->hostBack | 4, std::memory_order_acq_rel) & 3;
}
uint64_t LLMSFence(LLMultiSampler *s) { return s->renderStarts.load(std::memory_order_seq_cst); }
int LLMSFencePassed(LLMultiSampler *s, uint64_t fence) {
    return s->renderEnds.load(std::memory_order_acquire) >= fence ? 1 : 0;
}

void LLMSSetNoteRole(LLMultiSampler *s, int32_t note, int32_t role) {
    if (note >= 0 && note < 128) s->roles[note].store(uint8_t(role), std::memory_order_relaxed);
}
void LLMSSetGate(LLMultiSampler *s, int flowMode, int armPads, int learn) {
    s->flowMode.store(flowMode, std::memory_order_relaxed);
    s->armPads.store(armPads, std::memory_order_relaxed);
    s->learn.store(learn, std::memory_order_relaxed);
}
int LLMSIsLearning(const LLMultiSampler *s) {
    return s && s->learn.load(std::memory_order_relaxed) != 0 ? 1 : 0;
}
int LLMSIsActiveTopRowNote(const LLMultiSampler *s, int32_t note) {
    if (!s || note < 0 || note >= 128) return 0;
    if (s->learn.load(std::memory_order_relaxed) != 0) return 0;
    return s->roles[note].load(std::memory_order_relaxed) == LLMSRoleFlowPad ? 1 : 0;
}

static void msPushControl(LLMultiSampler *s, uint8_t kind, uint8_t note, uint8_t value,
                          uint8_t sounded, uint8_t channel, uint64_t timeNs) {
    // 書き手は producer フラグで 1 つ。読み手はホストの制御スレッド 1 つ
    const auto w = s->controlWrite.load(std::memory_order_relaxed);
    const auto r = s->controlRead.load(std::memory_order_acquire);
    if (w - r >= msControlSize) { s->controlDropped.fetch_add(1, std::memory_order_relaxed); return; }
    s->control[w % msControlSize] = {kind, note, value, sounded, channel, timeNs};
    s->controlWrite.store(w + 1, std::memory_order_release);
}

static void msPush(LLMultiSampler *s, int64_t time, uint32_t length, const uint8_t *bytes, bool gated) {
    const auto generation = s->generation.load(std::memory_order_acquire);
    if (s->producer.test_and_set(std::memory_order_acquire)) {
        s->dropped.fetch_add(1, std::memory_order_relaxed); LLMSSilence(s); return;
    }
    if (generation != s->suppressedGeneration) {
        std::memset(s->suppressedNoteOns, 0, sizeof(s->suppressedNoteOns));
        s->hasLastFlowControl = false;
        s->suppressedGeneration = generation;
    }
    uint64_t w = s->write.load(std::memory_order_relaxed), r = s->read.load(std::memory_order_acquire);
    const bool flow = s->flowMode.load(std::memory_order_relaxed) != 0;
    const bool arm = s->armPads.load(std::memory_order_relaxed) != 0;
    const bool learn = s->learn.load(std::memory_order_relaxed) != 0;
    const uint64_t nowNs = gated ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    msParseMIDI(bytes, length, [&](uint8_t status, uint8_t a, uint8_t b) {
        const uint8_t kind = status & 0xf0, channel = status & 15;
        bool toVoice = true;
        if (gated) {
            if (msIsNoteOn(status, b)) {
                const uint8_t role = s->roles[a].load(std::memory_order_relaxed);
                // 素の P01 Maple の LinkGroup（A1→H1, A4→S1, A7→A2）:
                // FLOW 操作子直後 8ms 以内に同一ベロシティで届いた別ノートは発音も制御もスキップする
                // （PLAY モードの FGDP-50 ゴーストは機材確定済みの入口 `MIDIRouter.routeFingerDrum` で除外し、
                //   ここを通る Keystage / LPD8 の PLAY モード和音は抑止しない）
                if (flow && !learn) {
                    const bool isLinkGhost = s->hasLastFlowControl
                        && a != s->lastFlowControlNote
                        && b == s->lastFlowControlVel
                        && nowNs >= s->lastFlowControlNs
                        && (nowNs - s->lastFlowControlNs) <= msLinkGroupWindowNs;
                    if (isLinkGhost && s->suppressedNoteOns[channel][a] < UINT16_MAX) {
                        ++s->suppressedNoteOns[channel][a];
                        return true;
                    }
                    if (role == LLMSRoleFlowPad) {
                        s->hasLastFlowControl = true;
                        s->lastFlowControlNs = nowNs;
                        s->lastFlowControlNote = a;
                        s->lastFlowControlVel = b;
                    }
                }
                if (learn || (flow && role == LLMSRoleFlowPad) || (arm && role == LLMSRolePad)) toVoice = false;
                msPushControl(s, 1, a, b, toVoice ? 1 : 0, channel, nowNs);
            } else if (msIsNoteOff(status, b)) {
                if (s->suppressedNoteOns[channel][a] > 0) {
                    --s->suppressedNoteOns[channel][a];
                    return true;
                }
                msPushControl(s, 0, a, 0, 1, channel, nowNs);
            } else if (kind == 0xa0) {
                msPushControl(s, 2, a, b, 1, channel, nowNs);
            }
        }
        if (kind == 0xb0 && (a == 120 || a == 123)) {
            std::memset(s->suppressedNoteOns, 0, sizeof(s->suppressedNoteOns));
            s->hasLastFlowControl = false;
        }
        if (!toVoice) return true;
        if (kind != 0x80 && kind != 0x90 && kind != 0xa0 && kind != 0xb0) return true;
        if (w - r >= msQueueSize) { s->dropped.fetch_add(1); LLMSSilence(s); return false; }
        // Note Off は 8n に正規化して積む（`9n kk 00` も同じ扱い）
        const uint8_t normalized = msIsNoteOff(status, b) ? uint8_t(0x80 | channel) : status;
        s->queue[w % msQueueSize] = {time, generation, normalized, a, b, msRelativeTime(time)};
        ++w; return true;
    });
    s->write.store(w, std::memory_order_release);
    s->producer.clear(std::memory_order_release);
}
void LLMSMIDI(LLMultiSampler *s, int64_t time, uint32_t length, const uint8_t *bytes) {
    msPush(s, time, length, bytes, true);
}
void LLMSMIDIDirect(LLMultiSampler *s, int64_t time, uint32_t length, const uint8_t *bytes) {
    msPush(s, time, length, bytes, false);
}
int LLMSPopControl(LLMultiSampler *s, LLMSControlEvent *out) {
    const auto r = s->controlRead.load(std::memory_order_relaxed);
    if (r >= s->controlWrite.load(std::memory_order_acquire)) return 0;
    if (out) *out = s->control[r % msControlSize];
    s->controlRead.store(r + 1, std::memory_order_release);
    return 1;
}

void LLMSSetFocus(LLMultiSampler *s, int32_t zoneIndex) {
    s->focus.store(zoneIndex, std::memory_order_release);
}
void LLMSSetFocusParam(LLMultiSampler *s, uint32_t param, float value) {
    if (param >= LLMSFocusParamCount || !std::isfinite(value)) return;
    s->focusParams[param].store(value, std::memory_order_relaxed);
    s->focusRevision.fetch_add(1, std::memory_order_release);
}
float LLMSFocusParam(LLMultiSampler *s, uint32_t param) {
    return param < LLMSFocusParamCount ? s->focusParams[param].load(std::memory_order_relaxed) : 0;
}
int32_t LLMSFocusZone(LLMultiSampler *s) { return s->focus.load(std::memory_order_acquire); }
uint64_t LLMSFocusRevision(LLMultiSampler *s) { return s->focusRevision.load(std::memory_order_acquire); }

void LLMSAuditionStart(LLMultiSampler *s, int32_t source, int64_t fromFrame, float gain) {
    s->auditionFrom.store(std::max<int64_t>(0, fromFrame), std::memory_order_relaxed);
    s->auditionGain.store(gain, std::memory_order_relaxed);
    s->auditionSource.store(source, std::memory_order_relaxed);
    s->auditionPublished.store(std::max<int64_t>(0, fromFrame), std::memory_order_relaxed);
    s->auditionSerial.fetch_add(1, std::memory_order_release);
}
void LLMSAuditionStop(LLMultiSampler *s) {
    s->auditionSource.store(-1, std::memory_order_relaxed);
    s->auditionPublished.store(-1, std::memory_order_relaxed);
    s->auditionSerial.fetch_add(1, std::memory_order_release);
}
int64_t LLMSAuditionPosition(LLMultiSampler *s) { return s->auditionPublished.load(std::memory_order_relaxed); }

void LLMSCaptureArm(LLMultiSampler *s, float *left, float *right, int64_t capacity, float threshold) {
    s->captureArmed.store(0, std::memory_order_release);
    s->captureLeft.store(left, std::memory_order_relaxed);
    s->captureRight.store(right, std::memory_order_relaxed);
    s->captureCapacity.store(capacity, std::memory_order_relaxed);
    s->captureThreshold.store(threshold, std::memory_order_relaxed);
    s->captureWritten.store(0, std::memory_order_relaxed);
    s->captureStarted.store(threshold > 0 ? 0 : 1, std::memory_order_relaxed);
    s->captureArmed.store(left && right && capacity > 0 ? 1 : 0, std::memory_order_release);
}
int64_t LLMSCaptureDisarm(LLMultiSampler *s) {
    s->captureArmed.store(0, std::memory_order_release);
    return s->captureWritten.load(std::memory_order_acquire);
}
int64_t LLMSCaptureFrames(LLMultiSampler *s) { return s->captureWritten.load(std::memory_order_acquire); }
int LLMSCaptureStarted(LLMultiSampler *s) { return s->captureStarted.load(std::memory_order_acquire); }

OSStatus LLMSRender(LLMultiSampler *s, uint32_t frames, AudioBufferList *output,
                    double sampleTime, const void *eventList, int metering) {
    if (!output) return kAudioUnitErr_InvalidPropertyValue;
    for (uint32_t b=0; b<output->mNumberBuffers; ++b)
        if (!output->mBuffers[b].mData || output->mBuffers[b].mDataByteSize <
            frames*output->mBuffers[b].mNumberChannels*sizeof(float)) return kAudioUnitErr_TooManyFramesToProcess;
    s->renderStarts.fetch_add(1, std::memory_order_seq_cst);
    const uint64_t start = metering ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    const double sr = s->rate.load(std::memory_order_relaxed);
    // Zone 表: 新しい版が中にあれば表と交換する
    if (s->middle.load(std::memory_order_acquire) & 4)
        s->front = s->middle.exchange(s->front, std::memory_order_acq_rel) & 3;
    const auto available = s->write.load(std::memory_order_acquire);
    const auto generation = s->generation.load(std::memory_order_acquire);
    if (generation != s->renderedGeneration) { s->allOff(sr); s->renderedGeneration = generation; }
    for (auto &v: s->voices) { v.level = 0; s->prepare(v, sr); }
    // 試聴の指令
    const auto serial = s->auditionSerial.load(std::memory_order_acquire);
    if (serial != s->auditionSeen) {
        s->auditionSeen = serial;
        const int32_t requested = s->auditionSource.load(std::memory_order_relaxed);
        if (requested >= 0) {
            s->auditionPlaying = requested;
            s->auditionPos = s->auditionFrom.load(std::memory_order_relaxed);
            s->auditionRamp = 0; s->auditionTarget = 1;
        } else s->auditionTarget = 0;
    }
    const LLMSSource *audition = (s->auditionPlaying >= 0 && s->auditionPlaying < LLMSMaxSources)
        ? s->sources[s->auditionPlaying].load(std::memory_order_seq_cst) : nullptr;
    const double auditionGain = s->auditionGain.load(std::memory_order_relaxed);
    const double auditionStep = 1.0 / std::max(1.0, auditionFadeSeconds * sr);
    // キャプチャ
    const bool capturing = s->captureArmed.load(std::memory_order_acquire) != 0;
    float *capL = capturing ? s->captureLeft.load(std::memory_order_relaxed) : nullptr;
    float *capR = capturing ? s->captureRight.load(std::memory_order_relaxed) : nullptr;
    const int64_t capCapacity = s->captureCapacity.load(std::memory_order_relaxed);
    int64_t capWritten = s->captureWritten.load(std::memory_order_relaxed);
    bool capStarted = s->captureStarted.load(std::memory_order_relaxed) != 0;
    const double capThreshold = s->captureThreshold.load(std::memory_order_relaxed);

    auto read = s->read.load(std::memory_order_relaxed);
    for (auto index=read; index<available; ++index) {
        auto &m = s->queue[index % msQueueSize];
        if (m.relative) { m.time = int64_t(msEventTime(m.time, sampleTime)); m.relative = false; }
    }
    auto *event = static_cast<const AURenderEvent *>(eventList);
    for (uint32_t frame=0; frame<frames; ++frame) {
        const double now = sampleTime + frame;
        while (read < available) {
            auto &m = s->queue[read % msQueueSize];
            if (m.generation != generation) { ++read; continue; }
            if (m.time > now) break;
            s->midi(m.status, m.a, m.b, sr); ++read;
        }
        while (event && msEventTime(event->head.eventSampleTime, sampleTime) <= now) {
            if (event->head.eventType == AURenderEventMIDI && event->MIDI.length >= 2) {
                const auto &m = event->MIDI;
                msParseMIDI(m.data, m.length, [&](uint8_t status, uint8_t a, uint8_t b) {
                    s->midi(status, a, b, sr); return true;
                });
            } else if (event->head.eventType == AURenderEventParameter
                       || event->head.eventType == AURenderEventParameterRamp) {
                // ホスト自動化の CTRL つまみ（ランプは終点へ即時。値は次ブロックの prepare で効く）
                const auto &p = event->parameter;
                if (p.parameterAddress < LLMSFocusParamCount)
                    LLMSSetFocusParam(s, uint32_t(p.parameterAddress), p.value);
            }
            event = event->head.next;
        }
        double l = 0, r = 0;
        for (auto &v: s->voices) s->tick(v, sr, l, r);
        if (s->auditionPlaying >= 0) {
            if (!audition || s->auditionPos >= audition->frames) {
                s->auditionPlaying = -1;
            } else {
                if (s->auditionRamp < s->auditionTarget) s->auditionRamp = std::min(1.0, s->auditionRamp + auditionStep);
                else if (s->auditionRamp > s->auditionTarget) s->auditionRamp = std::max(0.0, s->auditionRamp - auditionStep);
                const double g = auditionGain * s->auditionRamp;
                const float al = audition->left[s->auditionPos];
                const float ar = audition->right ? audition->right[s->auditionPos] : al;
                l += al * g; r += ar * g;
                ++s->auditionPos;
                if (s->auditionTarget == 0 && s->auditionRamp <= 0) s->auditionPlaying = -1;
            }
        }
        if (capL && capR) {
            if (!capStarted && (std::abs(l) > capThreshold || std::abs(r) > capThreshold)) {
                capStarted = true;
                s->captureStarted.store(1, std::memory_order_relaxed);
            }
            if (capStarted && capWritten < capCapacity) {
                capL[capWritten] = float(l); capR[capWritten] = float(r); ++capWritten;
            }
        }
        for (uint32_t b=0; b<output->mNumberBuffers; ++b) {
            auto &buffer = output->mBuffers[b]; auto *data = static_cast<float *>(buffer.mData);
            for (uint32_t ch=0; ch<buffer.mNumberChannels; ++ch)
                data[frame*buffer.mNumberChannels+ch] = float((b+ch)%2 ? r : l);
        }
    }
    s->read.store(read, std::memory_order_release);
    if (capL && capR) s->captureWritten.store(capWritten, std::memory_order_release);
    s->auditionPublished.store(s->auditionPlaying >= 0 ? s->auditionPos : -1, std::memory_order_relaxed);
    // ノートごとのレベル（UI のインジケータドット）
    float levels[128] = {};
    int32_t active = 0;
    for (const auto &v: s->voices) {
        if (v.stage == stageIdle) continue;
        ++active;
        if (v.note >= 0 && v.note < 128) levels[v.note] = std::max(levels[v.note], float(v.level));
    }
    for (int n=0; n<128; ++n) s->noteLevels[n].store(levels[n], std::memory_order_relaxed);
    s->activeVoices.store(active, std::memory_order_relaxed);
    if (metering) {
        const auto elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
        s->calls.fetch_add(1, std::memory_order_relaxed);
        s->totalNs.fetch_add(elapsed, std::memory_order_relaxed);
        s->maxNs.store(std::max(s->maxNs.load(std::memory_order_relaxed), elapsed), std::memory_order_relaxed);
        s->frames.fetch_add(frames, std::memory_order_relaxed);
        s->frameCount.store(frames, std::memory_order_relaxed);
    }
    s->renderEnds.fetch_add(1, std::memory_order_acq_rel);
    return noErr;
}

int32_t LLMSActiveVoices(LLMultiSampler *s) { return s->activeVoices.load(std::memory_order_relaxed); }
float LLMSNoteLevel(LLMultiSampler *s, int32_t note) {
    return note >= 0 && note < 128 ? s->noteLevels[note].load(std::memory_order_relaxed) : 0;
}
LLMSMeter LLMSDrainMeter(LLMultiSampler *s) {
    return {s->calls.exchange(0), s->totalNs.exchange(0), s->maxNs.exchange(0), s->frames.exchange(0),
            s->dropped.exchange(0), s->frameCount.load()};
}
}
