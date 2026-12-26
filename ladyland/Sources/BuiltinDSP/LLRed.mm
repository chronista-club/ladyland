// Lady Red の核 — render だけが所有する固定配列の 4 Slot × 16 ボイス。
// RT 経路に Objective-C・確保・ロック・無限再試行は無い。
//
// 制御は 16 サンプル（100kHz 超では 32）ごとに計算し、間は直線で繋ぐ。
// MIDI と AU イベントは区間を切ってサンプル位置どおりに適用する。
#include "LLRed.h"
#include <AudioToolbox/AUAudioUnitImplementation.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstring>
#include <pthread.h>
#include <time.h>

namespace {
constexpr double redPi = 3.14159265358979323846;
constexpr int slotCount = LLRedSlots, voiceCount = LLRedVoicesPerSlot;
constexpr int paramCount = LLRedParameterCount, sourceCount = LLRedMorphSources;
constexpr int queueSize = 1024, maxChunk = 32, maxPairs = 4;
static_assert(std::atomic<float>::is_always_lock_free);
static_assert(std::atomic<double>::is_always_lock_free);
static_assert(std::atomic<uint64_t>::is_always_lock_free);
static_assert(paramCount <= 64, "Morph マスクは 64bit");

// {最小, 最大, 初期値, 対数, 段つき}。順番は LLRed.h の enum と同じ
constexpr LLRedParameterInfo infos[paramCount] = {
    {35, 18500, 2200, 1, 0},     // cutoff
    {0, .96f, .2f, 0, 0},        // resonance
    {-1, 1, .3f, 0, 0},          // filterEnvAmt
    {0, 1, 0, 0, 0},             // fmAmount
    {-24, 24, 0, 0, 0},          // osc2Pitch
    {-1, 1, 0, 0, 0},            // modAmount
    {0, 1, .15f, 0, 0},          // bite95
    {.008f, 4, .35f, 1, 0},      // fDecay
    {0, 3, 0, 0, 1},             // osc1Wave
    {.06f, .94f, .5f, 0, 0},     // osc1PW
    {0, 4, 0, 0, 1},             // osc2Wave
    {0, 1, 0, 0, 1},             // ratioMode
    {-50, 50, 6, 0, 0},          // osc2Fine
    {0, 1, 1, 0, 1},             // osc2KbdTrack
    {0, 1, .5f, 0, 0},           // oscMix
    {0, 1, 0, 0, 1},             // hardSync
    {0, 1, 0, 0, 1},             // ringMod
    {0, 2, 0, 0, 1},             // unison
    {.0005f, 1.5f, .0005f, 1, 0},// modAttack
    {.005f, 2.5f, .25f, 1, 0},   // modDecay
    {0, 2, 0, 0, 1},             // modDest
    {0, 3, 0, 0, 1},             // lfoWave
    {.15f, 22, 5, 1, 0},         // lfoRate
    {0, 1, 0, 0, 0},             // lfoAmount
    {0, 3, 0, 0, 1},             // lfoDest
    {0, 4, 1, 0, 1},             // filterMode
    {0, 1, .4f, 0, 0},           // keyTrack
    {0, 1, 0, 0, 1},             // velToFilter
    {0, 1, 0, 0, 0},             // distortion
    {.0005f, 3, .001f, 1, 0},    // fAttack
    {0, 1, .4f, 0, 0},           // fSustain
    {.008f, 5, .25f, 1, 0},      // fRelease
    {.0005f, 3, .002f, 1, 0},    // aAttack
    {.008f, 4, .4f, 1, 0},       // aDecay
    {0, 1, .8f, 0, 0},           // aSustain
    {.008f, 5, .2f, 1, 0},       // aRelease
    {-2, 2, 0, 0, 1},            // slotOctave
    {-1, 1, 0, 0, 0},            // slotPan
    {0, 1, .8f, 0, 0},           // slotLevel
};
constexpr double ratios[] = {.5, .75, 1, 1.5, 2, 2.5, 3, 3.5, 4, 5, 6, 7, 8, 9, 12};
constexpr int ratioCount = int(sizeof(ratios) / sizeof(ratios[0]));

/// 全体の基準音量。ファクトリープリセットの 3 和音が -6 〜 -3 dBFS に乗る値（テストで固定）
constexpr double masterGain = .30;
/// 段差は OSC 段の遅れ（1）とフィルターの立ち上がりのぶん遅れて出る。その間は前の出力に揃える
constexpr int bridgeSamples = 4;

double clamp(double x, double lo, double hi) { return std::max(lo, std::min(hi, x)); }
double wrap(double x) { return x - std::floor(x); }
/// sin(2πp)。p は任意。誤差 1e-7 未満（libm の sin をボイス数だけ呼ばないため）
double sine(double p) {
    p -= std::floor(p + .5);                 // -.5 ... .5
    if (p > .25) p = .5 - p; else if (p < -.25) p = -.5 - p;
    const double x = 2 * redPi * p, y = x * x;
    return x * (1 + y * (-1.0/6 + y * (1.0/120 + y * (-1.0/5040 + y * (1.0/362880 - y / 39916800)))));
}
/// C1 連続の tanh 近似（|x| >= 3 で ±1）
double softTanh(double x) {
    if (x >= 3) return 1;
    if (x <= -3) return -1;
    const double y = x * x;
    return x * (27 + y) / (27 + 9 * y);
}
/// ±.6 までは素通し、その先だけ丸めて ±1 を超えない
double ceiling(double x) {
    const double a = std::abs(x);
    return a <= .6 ? x : std::copysign(.6 + .4 * softTanh((a - .6) / .4), x);
}
double blep(double t, double dt) {
    if (t < dt) { t = 1 - t / dt; return -t * t; }
    if (t > 1 - dt) { t = 1 + (t - 1) / dt; return t * t; }
    return 0;
}
/// 折れ線の角の丸め（blep の積分）
double blamp(double t, double dt) {
    if (t < dt) t = 1 - t / dt; else if (t > 1 - dt) t = 1 + (t - 1) / dt; else return 0;
    return t * t * t / 6;
}
enum { waveSaw, wavePulse, waveTriangle, waveSine, waveNoise };
/// 帯域制限なしの波形（Hard Sync の段差の高さを測るのにも使う）
double naive(int wave, double p, double width) {
    switch (wave) {
        case waveSaw: return 2 * p - 1;
        case wavePulse: return (p < width ? 1 : -1) - (2 * width - 1);
        case waveTriangle: return 1 - 4 * std::abs(p - .5);
        default: return sine(p);
    }
}
/// `round` = PolyBLEP の効き（1 = クリーン、'95 Bite で下げる）
double oscillator(int wave, double p, double dt, double width, double round) {
    double x = naive(wave, p, width);
    switch (wave) {
        case waveSaw: return x - round * blep(p, dt);
        case wavePulse: return x + round * (blep(p, dt) - blep(wrap(p - width), dt));
        case waveTriangle: return x + round * 8 * dt * (blamp(p, dt) - blamp(wrap(p + .5), dt));
        default: return x;
    }
}
double normalize(int p, double value) {
    const auto &i = infos[p];
    value = clamp(value, i.minimum, i.maximum);
    return i.logarithmic ? std::log(value / i.minimum) / std::log(double(i.maximum) / i.minimum)
                         : (value - i.minimum) / (double(i.maximum) - i.minimum);
}
double denormalize(int p, double n) {
    const auto &i = infos[p];
    n = clamp(n, 0, 1);
    return i.logarithmic ? i.minimum * std::exp(n * std::log(double(i.maximum) / i.minimum))
                         : i.minimum + n * (double(i.maximum) - i.minimum);
}
int ratioIndex(double osc2Pitch) {
    return int(std::lround(clamp((osc2Pitch + 24) / 48, 0, 1) * (ratioCount - 1)));
}
/// 決定的な乱数（S&H は周回番号から引くので、同じ Slot のボイスは同じ値になる）
double hashed(uint32_t x) {
    x ^= x >> 16; x *= 0x7feb352dU; x ^= x >> 15; x *= 0x846ca68bU; x ^= x >> 16;
    return x / 2147483647.5 - 1;
}

/// Unison の組ごとのデチューン（cent）・定位・初期位相
struct Spread { double detune[maxPairs], left[maxPairs], right[maxPairs], gain; };
Spread makeSpread(int pairs) {
    static constexpr double cents[3][maxPairs] = {{0,0,0,0}, {-7,7,0,0}, {-12,-4,5,11}};
    static constexpr double pans[3][maxPairs] = {{0,0,0,0}, {-.75,.75,0,0}, {-.85,.45,-.45,.85}};
    const int row = pairs == 4 ? 2 : pairs - 1;
    Spread s{};
    for (int i = 0; i < maxPairs; ++i) {
        s.detune[i] = std::exp2(cents[row][i] / 1200);
        s.left[i] = std::sqrt(2.0) * std::cos((pans[row][i] + 1) * redPi / 4);
        s.right[i] = std::sqrt(2.0) * std::sin((pans[row][i] + 1) * redPi / 4);
    }
    s.gain = 1 / std::sqrt(double(pairs));
    return s;
}
constexpr double startPhase[maxPairs] = {.5, .87, .21, .68};

struct Pair {
    double phase1 = .5, phase2 = .75, noise = 0, pending = 0, lastPM = 0;
    uint32_t random = 1;
};
struct Envelope {
    double value = 0;
    int stage = 0;  // 1 = attack, 2 = decay → sustain, 4 = release
    void start() { stage = 1; }
    /// n サンプルを閉形式で進める（制御レートの EG 用）
    void advance(double n, double sr, double a, double d, double s, double r) {
        if (stage == 1) {
            const double span = a * sr, left = (1 - value) * span;
            if (n < left) { value += n / span; return; }
            n -= left; value = 1; stage = 2;
        }
        if (stage == 2) value = s + (value - s) * std::exp(-5 * n / (d * sr));
        else if (stage == 4) value *= std::exp(-6.9 * n / (r * sr));
    }
};
/// 区間の端で計算し、間を直線で繋ぐ値
enum { cDt1, cDt2, cPW, cFM, cMix, cBite, cG, cK, cDrive, cMakeup, cLeft, cRight, cO1, cO2, controlCount };
struct Filter { double a1 = 0, a2 = 0, b1 = 0, b2 = 0; };
struct Voice {
    int channel = 0, note = 0;
    bool down = false, sustained = false, fresh = false, killed = false;
    int bridge = 0;  // 残り何サンプル、前の出力に揃えて段差を残差へ逃がすか
    uint64_t age = 0, released = 0;
    int wiring = -1;  // 波形・種別・Unison の組。変わったら段差を橋渡しする
    double velocity = 0, polyPressure = 0, aftertouch = 0;
    Pair pairs[maxPairs];
    Envelope amp, filter, mod;
    double lfoPhase = 0; uint32_t lfoCycle = 0;
    double control[controlCount]{};
    Filter svf[2];
    double hold[2]{}, holdPhase = 1;
    double last[2]{}, residual[2]{};
    double cutoff = 0;
    bool live() const { return amp.stage != 0; }
};
struct Channel { double bend = 0, pressure = 0; bool pedal = false; };
struct Message { int64_t time; uint64_t generation; uint8_t status, a, b; bool relative; };
struct Slot {
    Voice voices[voiceCount];
    double target[paramCount], base[paramCount], rampStep[paramCount]{};
    uint32_t rampLeft[paramCount]{};
    double morphTarget[sourceCount][paramCount]{}, morph[sourceCount][paramCount]{};
    double sum[paramCount], value[paramCount];  // Wheel まで足した正規化値と、その物理値
    uint64_t perVoice = 0;                      // AT / Velocity の Morph を持つパラメータ
    double lfoPhase = 0; uint32_t lfoCycle = 0;
    bool enabled = false, idle = true;
};
struct VoiceMirror {
    // 隣り合うフレームが混ざって見えることはあるが、計器なので害はない
    std::atomic<int> channel{0}, note{0}, on{0}, sustained{0};
    std::atomic<double> velocity{0}, aftertouch{0}, envelope{0}, cutoff{0};
};

bool relativeTime(int64_t t) { return t >= AUEventSampleTimeImmediate && t < 0; }
double eventTime(int64_t t, double blockStart) {
    return relativeTime(t) ? blockStart + double(t - AUEventSampleTimeImmediate) : double(t);
}
/// 完結した MIDI 1.0 メッセージの並び（ランニングステータスなし）を 1 つずつ渡す。
/// Note Off は `8n` / `9n vel 0` のどちらで来ても `8n` に揃える
template <typename Consume> void parseMIDI(const uint8_t *bytes, uint32_t length, Consume consume) {
    for (uint32_t i = 0; bytes && i < length;) {
        uint8_t status = bytes[i]; const uint8_t kind = status & 0xf0;
        if (status < 0x80 || status == 0xf0) return;
        uint32_t size = kind == 0xc0 || kind == 0xd0 ? 2 : 3;
        if (kind == 0xf0) size = status == 0xf2 ? 3 : (status == 0xf1 || status == 0xf3 ? 2 : 1);
        if (length - i < size) return;
        const uint8_t a = size > 1 ? bytes[i + 1] : 0, b = size > 2 ? bytes[i + 2] : 0;
        if (a > 127 || b > 127) return;
        if (kind == 0x90 && b == 0) status = uint8_t(0x80 | (status & 15));
        if (kind < 0xf0 && !consume(status, a, b)) return;
        i += size;
    }
}
uint64_t thisThread() { return uint64_t(reinterpret_cast<uintptr_t>(pthread_self())); }
}

struct LLRed {
    // ── 共有（どのスレッドからでも。すべて lock-free atomic）──
    std::atomic<float> params[slotCount][paramCount];
    std::atomic<float> morphs[slotCount][sourceCount][paramCount];
    std::atomic<int> enabled[slotCount];
    std::atomic<uint32_t> focus{0};
    std::atomic<uint64_t> projecting{0};
    std::atomic<uint64_t> revision{1};
    std::atomic<float> wheel{0};
    std::atomic<double> rate{44100};
    // producer は待たない。競合・満杯は世代を進めて全ボイスを release させる
    // （Note Off を失って音が残るより安全）。旧世代の Note On は後から届いても鳴らない
    Message queue[queueSize];
    std::atomic<uint64_t> read{0}, write{0}, dropped{0}, generation{0};
    std::atomic_flag producer = ATOMIC_FLAG_INIT;
    VoiceMirror mirrors[slotCount][voiceCount];
    std::atomic<double> liveAftertouch{0}, liveVelocity{0};
    std::atomic<int> liveVoices{0};
    std::atomic<uint64_t> calls{0}, totalNs{0}, maxNs{0}, meteredFrames{0};
    std::atomic<uint32_t> frameCount{0};

    // ── render 専有 ──
    Slot slots[slotCount];
    Channel channels[16];
    uint64_t seenRevision = 0, renderedGeneration = 0, age = 0;
    double wheelNow = 0, lastVelocity = 0;
    double blockX[2]{}, blockY[2]{};  // DC ブロッカー
    Spread spreads[3] = {makeSpread(1), makeSpread(2), makeSpread(4)};

    LLRed() {
        for (int s = 0; s < slotCount; ++s) {
            enabled[s].store(s == 0);
            for (int p = 0; p < paramCount; ++p) {
                params[s][p].store(infos[p].initial);
                for (int m = 0; m < sourceCount; ++m) morphs[s][m][p].store(0);
            }
            for (int v = 0; v < voiceCount; ++v)
                for (int u = 0; u < maxPairs; ++u)
                    slots[s].voices[v].pairs[u].random = 0x9e3779b9U * uint32_t(1 + u + maxPairs * (v + voiceCount * s));
        }
        loadTargets();
        for (auto &slot: slots) snap(slot);
    }

    // MARK: パラメータ

    void loadTarget(int s, int p) {
        double value = params[s][p].load(std::memory_order_relaxed);
        // 半音モードのノブは半音刻み。Morph と Mod Env は連続のまま足す
        if (p == LLRedOsc2Pitch && params[s][LLRedRatioMode].load(std::memory_order_relaxed) < .5f)
            value = std::round(value);
        slots[s].target[p] = normalize(p, value);
    }
    void loadTargets() {
        for (int s = 0; s < slotCount; ++s) {
            auto &slot = slots[s];
            const bool on = enabled[s].load(std::memory_order_relaxed) != 0;
            if (slot.enabled && !on) for (auto &v: slot.voices) release(v);
            slot.enabled = on;
            for (int p = 0; p < paramCount; ++p) {
                loadTarget(s, p);
                for (int m = 0; m < sourceCount; ++m)
                    slot.morphTarget[m][p] = morphs[s][m][p].load(std::memory_order_relaxed);
            }
        }
    }
    void snap(Slot &slot) {
        for (int p = 0; p < paramCount; ++p) {
            slot.base[p] = slot.target[p]; slot.rampLeft[p] = 0;
            for (int m = 0; m < sourceCount; ++m) slot.morph[m][p] = slot.morphTarget[m][p];
            slot.sum[p] = -100;  // 必ず計算し直す
        }
    }
    /// n サンプルぶん滑らせて、Wheel までの Morph を足した値を作る
    void updateSlot(Slot &slot, int n, double follow) {
        slot.perVoice = 0;
        for (int p = 0; p < paramCount; ++p) {
            if (slot.rampLeft[p]) {
                const uint32_t used = std::min(slot.rampLeft[p], uint32_t(n));
                slot.base[p] += slot.rampStep[p] * used; slot.rampLeft[p] -= used;
            } else approach(slot.base[p], slot.target[p], infos[p].discrete ? 1 : follow);
            for (int m = 0; m < sourceCount; ++m) approach(slot.morph[m][p], slot.morphTarget[m][p], follow);
            if (slot.morph[LLRedMorphAftertouch][p] != 0 || slot.morph[LLRedMorphVelocity][p] != 0)
                slot.perVoice |= 1ULL << p;
            const double sum = slot.base[p] + slot.morph[LLRedMorphWheel][p] * wheelNow;
            if (sum != slot.sum[p]) { slot.sum[p] = sum; slot.value[p] = denormalize(p, sum); }
        }
    }
    static void approach(double &value, double target, double follow) {
        value = std::abs(target - value) < 1e-6 ? target : value + (target - value) * follow;
    }

    // MARK: ボイスと MIDI

    bool held(const Voice &v) const { return channels[0].pedal || channels[v.channel].pedal; }
    void release(Voice &v) {
        v.down = v.sustained = false;
        if (v.live() && v.amp.stage != 4) {
            v.amp.stage = v.filter.stage = 4; v.released = ++age;
        }
    }
    void allOff(bool kill) {
        for (auto &c: channels) c.pedal = false;
        for (auto &slot: slots) for (auto &v: slot.voices) { release(v); if (kill) v.killed = true; }
    }
    Voice &allocate(Slot &slot, int channel) {
        // MPE メンバーは 1 チャンネル 1 ボイス。ch1 はプール全体を使う
        if (channel) for (auto &v: slot.voices) if (v.live() && v.channel == channel) return v;
        for (auto &v: slot.voices) if (!v.live()) return v;
        Voice *found = nullptr;
        for (auto &v: slot.voices)
            if (v.amp.stage == 4 && (!found || v.released < found->released)) found = &v;
        if (found) return *found;
        found = &slot.voices[0];
        for (auto &v: slot.voices) if (v.age < found->age) found = &v;
        return *found;
    }
    void noteOn(int channel, int note, int velocity) {
        lastVelocity = velocity / 127.0;
        for (int s = 0; s < slotCount; ++s) {
            auto &slot = slots[s];
            if (!slot.enabled) continue;
            auto &v = allocate(slot, channel);
            if (v.live()) v.bridge = bridgeSamples;  // 位相とフィルターはそのまま、段差は残差で橋渡し
            else {
                v.fresh = true; v.bridge = 0; v.wiring = -1;
                v.amp.value = v.filter.value = 0;
                v.svf[0] = v.svf[1] = {};
                v.holdPhase = 1;
                v.last[0] = v.last[1] = v.residual[0] = v.residual[1] = 0;
                for (int u = 0; u < maxPairs; ++u) {
                    auto &pair = v.pairs[u];
                    pair.phase1 = wrap(startPhase[u] + s * .19);
                    pair.phase2 = wrap(startPhase[u] + s * .19 + .27);
                    pair.noise = pair.pending = pair.lastPM = 0;
                }
            }
            v.channel = channel; v.note = note; v.velocity = lastVelocity;
            v.polyPressure = 0; v.down = true; v.sustained = v.killed = false; v.age = ++age;
            v.amp.start(); v.filter.start();
            v.mod.value = 0; v.mod.start();
            v.lfoPhase = slot.lfoPhase; v.lfoCycle = slot.lfoCycle;
        }
    }
    void noteOff(int channel, int note) {
        for (auto &slot: slots) {
            Voice *found = nullptr;
            for (auto &v: slot.voices)
                if (v.down && v.channel == channel && v.note == note && (!found || v.age < found->age)) found = &v;
            if (!found) continue;
            found->down = false;
            if (held(*found)) found->sustained = true; else release(*found);
        }
    }
    void midi(uint8_t status, uint8_t a, uint8_t b) {
        const int channel = status & 15;
        switch (status & 0xf0) {
            case 0x90: noteOn(channel, a, b); break;
            case 0x80: noteOff(channel, a); break;
            case 0xa0:
                for (auto &slot: slots) for (auto &v: slot.voices)
                    if (v.live() && v.channel == channel && v.note == a) v.polyPressure = b / 127.0;
                break;
            case 0xd0: channels[channel].pressure = a / 127.0; break;
            case 0xe0: channels[channel].bend = ((int(b) * 128 + a) - 8192) / 8192.0; break;
            case 0xb0:
                if (a == 1 || a == 116) wheel.store(b / 127.0f, std::memory_order_relaxed);
                else if (a == 64) {
                    channels[channel].pedal = b >= 64;
                    for (auto &slot: slots) for (auto &v: slot.voices)
                        if (v.sustained && !held(v)) release(v);
                } else if (a == 120 || a == 123) allOff(a == 120);
                break;
        }
    }

    // MARK: 1 ボイス

    static double lfo(int wave, double p, uint32_t cycle) {
        switch (wave) {
            case 0: return 1 - 4 * std::abs(p - .5);
            case 1: return 1 - 2 * p;
            case 2: return p < .5 ? 1 : -1;
            default: return hashed(cycle);
        }
    }
    static int choice(const double *value, int p) { return int(std::lround(value[p])); }

    /// 現在の EG / LFO / Morph から区間の端の値を作る
    void controls(Voice &v, const double *P, double sr, double *out) const {
        const double bend = channels[0].bend * 2 + (v.channel ? channels[v.channel].bend * 48 : 0);
        const double move = lfo(choice(P, LLRedLfoWave), v.lfoPhase, v.lfoCycle) * P[LLRedLfoAmount];
        const double kick = v.mod.value * P[LLRedModAmount];
        const int lfoDest = choice(P, LLRedLfoDest), modDest = choice(P, LLRedModDest);
        const double played = v.note + 12 * choice(P, LLRedSlotOctave);
        const double note = played + bend + (lfoDest == 0 ? move * 1.5 : 0);
        const double f1 = 440 * std::exp2((note - 69) / 12);

        const bool noise = choice(P, LLRedOsc2Wave) == waveNoise;
        double f2 = choice(P, LLRedOsc2KbdTrack) ? f1 : 261.6255653;
        double semis = (noise ? 0 : P[LLRedOsc2Fine] / 100) + (modDest == 0 ? kick * 36 : 0);
        if (choice(P, LLRedRatioMode)) f2 *= ratios[ratioIndex(P[LLRedOsc2Pitch])];
        else semis += P[LLRedOsc2Pitch];
        f2 *= std::exp2(semis / 12);
        // Nyquist に届くオシレーターは折り返さず消す
        out[cDt1] = clamp(f1 / sr, 1e-7, .45); out[cO1] = clamp((.48 - f1 / sr) / .08, 0, 1);
        out[cDt2] = clamp(f2 / sr, 1e-7, .45); out[cO2] = noise ? 1 : clamp((.48 - f2 / sr) / .08, 0, 1);

        out[cPW] = clamp(P[LLRedOsc1PW] + (modDest == 2 ? kick * .44 : 0) + (lfoDest == 2 ? move * .44 : 0), .06, .94);
        out[cFM] = clamp(P[LLRedFMAmount] + (modDest == 1 ? kick : 0) + (lfoDest == 3 ? move : 0), 0, 1.5);
        out[cMix] = P[LLRedOscMix];
        out[cBite] = P[LLRedBite95];

        const double octaves = P[LLRedFilterEnvAmt] * 6.5 * v.filter.value * (choice(P, LLRedVelToFilter) ? v.velocity : 1)
            + P[LLRedKeyTrack] * (played - 60) / 12 + (lfoDest == 1 ? move * 3 : 0);
        v.cutoff = clamp(P[LLRedCutoff] * std::exp2(octaves), 20, std::min(.42 * sr, 20000.0));
        out[cG] = std::tan(redPi * v.cutoff / sr);
        out[cK] = 2 * (1 - P[LLRedResonance]);
        out[cDrive] = 1 + P[LLRedDistortion] * 6.5;
        out[cMakeup] = 1 / softTanh(out[cDrive]);

        const double gain = masterGain * (.2 + .8 * v.velocity) * P[LLRedSlotLevel] * P[LLRedSlotLevel];
        const double angle = (P[LLRedSlotPan] + 1) * redPi / 4;
        out[cLeft] = gain * std::sqrt(2.0) * std::cos(angle);
        out[cRight] = gain * std::sqrt(2.0) * std::sin(angle);
    }

    /// オシレーター 1 組ぶんを L/R に足す
    static void renderPair(Pair &u, const double *from, const double *step, int n, int wave1, int wave2,
                           bool sync, bool ring, double detune, double color, double colorGain,
                           double gainL, double gainR, double *left, double *right) {
        double dt1 = from[cDt1] * detune, dt2 = from[cDt2] * detune;
        double width = from[cPW], fm = from[cFM], mix = from[cMix], round = 1 - .85 * from[cBite];
        double o1Gain = from[cO1], o2Gain = from[cO2];
        const double dt1Step = step[cDt1] * detune, dt2Step = step[cDt2] * detune;
        for (int i = 0; i < n; ++i) {
            dt1 += dt1Step; dt2 += dt2Step; width += step[cPW]; fm += step[cFM]; mix += step[cMix];
            round -= .85 * step[cBite]; o1Gain += step[cO1]; o2Gain += step[cO2];
            const double inc1 = std::min(dt1, .45), inc2 = std::min(dt2, .45);
            double o2, before = 0;  // before = 1 つ前のサンプルへ戻す Sync の丸め
            u.phase1 += inc1;
            const bool wrapped = u.phase1 >= 1;
            if (wrapped) u.phase1 -= 1;
            if (wave2 == waveNoise) {
                u.random ^= u.random << 13; u.random ^= u.random >> 17; u.random ^= u.random << 5;
                u.noise += (u.random / 2147483647.5 - 1 - u.noise) * color;
                o2 = clamp(u.noise * colorGain, -1.6, 1.6);
            } else if (sync && wrapped) {
                // OSC 1 が回った瞬間（x サンプル前）に OSC 2 を頭へ戻す。
                // 段差の高さを測り、前後 2 サンプルの PolyBLEP で丸める
                const double x = u.phase1 / inc1;
                const double jump = (naive(wave2, 0, .5) - naive(wave2, wrap(u.phase2 + inc2 * (1 - x)), .5)) * .5 * round;
                u.phase2 = x * inc2;
                o2 = (naive(wave2, u.phase2, .5) - jump * (1 - x) * (1 - x)) * o2Gain;
                before = jump * x * x * o2Gain;
            } else {
                u.phase2 += inc2;
                if (u.phase2 >= 1) u.phase2 -= 1;
                o2 = oscillator(wave2, u.phase2, inc2, .5, round) * o2Gain;
            }
            double p1 = u.phase1, slope = inc1;
            if (fm > 0) {
                // 変調で速くなった位相の幅で丸める（FM の折り返しを抑える）
                const double pm = o2 * fm * .45;
                p1 = wrap(p1 + pm);
                slope = clamp(std::abs(inc1 + pm - u.lastPM), inc1, .45);
                u.lastPM = pm;
            } else u.lastPM = 0;
            const double o1 = oscillator(wave1, p1, slope, width, round) * o1Gain;
            double out = o1 * (1 - mix) + o2 * mix, weight = mix;
            if (ring) { out = .3 * out + .9 * o1 * o2; weight *= .3; }
            const double ready = u.pending + before * weight;
            u.pending = out;
            left[i] += ready * gainL; right[i] += ready * gainR;
        }
    }

    static double filterStep(Filter &f, int mode, double x, double g, double k) {
        const double a1 = 1 / (1 + g * (g + k)), a2 = g * a1, a3 = g * a2;
        const double v3 = x - f.a2, v1 = a1 * f.a1 + a2 * v3, v2 = f.a2 + a2 * f.a1 + a3 * v3;
        f.a1 = 2 * v1 - f.a1; f.a2 = 2 * v2 - f.a2;
        switch (mode) {
            case 1: {  // 24dB: 山は 1 段目だけに持たせ、2 段目は平ら（二重の山で暴れない）
                constexpr double k2 = 1.5;
                const double b1 = 1 / (1 + g * (g + k2)), b2 = g * b1, b3 = g * b2;
                const double w3 = v2 - f.b2, w1 = b1 * f.b1 + b2 * w3, w2 = f.b2 + b2 * f.b1 + b3 * w3;
                f.b1 = 2 * w1 - f.b1; f.b2 = 2 * w2 - f.b2;
                return w2;
            }
            case 2: return v1 * std::sqrt(k);
            case 3: return x - k * v1 - v2;
            case 4: return x - k * v1;
            default: return v2;
        }
    }

    void renderVoice(Slot &slot, Voice &v, int n, double sr, double pressureFollow, double *mixL, double *mixR) {
        const double pressure = std::max(channels[v.channel].pressure, v.polyPressure);
        if (v.fresh) v.aftertouch = pressure; else approach(v.aftertouch, pressure, pressureFollow);

        double P[paramCount];
        std::memcpy(P, slot.value, sizeof(P));
        for (uint64_t bits = slot.perVoice; bits; bits &= bits - 1) {
            const int p = __builtin_ctzll(bits);
            P[p] = denormalize(p, slot.sum[p] + slot.morph[LLRedMorphAftertouch][p] * v.aftertouch
                                              + slot.morph[LLRedMorphVelocity][p] * v.velocity);
        }
        if (v.fresh) controls(v, P, sr, v.control);  // 頭の区間は EG = 0 の値から始める
        v.fresh = false;

        v.filter.advance(n, sr, P[LLRedFAttack], P[LLRedFDecay], P[LLRedFSustain], P[LLRedFRelease]);
        v.mod.advance(n, sr, P[LLRedModAttack], P[LLRedModDecay], 0, 1);
        v.lfoPhase += P[LLRedLfoRate] * n / sr;
        if (v.lfoPhase >= 1) { v.lfoPhase = wrap(v.lfoPhase); ++v.lfoCycle; }
        double next[controlCount], step[controlCount], now[controlCount];
        controls(v, P, sr, next);
        for (int c = 0; c < controlCount; ++c) { now[c] = v.control[c]; step[c] = (next[c] - now[c]) / n; }

        const int wave1 = choice(P, LLRedOsc1Wave), wave2 = choice(P, LLRedOsc2Wave);
        const int mode = choice(P, LLRedFilterMode), unison = choice(P, LLRedUnison);
        const auto &spread = spreads[unison];
        const int wiring = wave1 | wave2 << 2 | mode << 5 | unison << 8 | choice(P, LLRedHardSync) << 10
            | choice(P, LLRedRingMod) << 11 | choice(P, LLRedRatioMode) << 12 | choice(P, LLRedOsc2KbdTrack) << 13;
        if (wiring != v.wiring) {
            if (v.wiring >= 0) v.bridge = bridgeSamples;
            v.wiring = wiring;
        }
        double color = 0, colorGain = 0;
        if (wave2 == waveNoise) {
            color = 1 - std::exp(-2 * redPi * 120 * std::exp2((P[LLRedOsc2Fine] + 50) / 100 * 7.2) / sr);
            colorGain = .5 * std::sqrt(3 * (2 - color) / color);  // 色を変えても音量を保つ
        }
        double left[maxChunk]{}, right[maxChunk]{};
        for (int u = 0; u < (1 << unison); ++u)
            renderPair(v.pairs[u], now, step, n, wave1, wave2, choice(P, LLRedHardSync), choice(P, LLRedRingMod),
                       spread.detune[u], color, colorGain,
                       spread.gain * spread.left[u], spread.gain * spread.right[u], left, right);

        // '95 Bite: 約 28kHz のサンプルホールド + 粗い固定小数点。レート比で刻むので高レートでも同じ帯域
        if (now[cBite] > 0 || next[cBite] > 0) {
            const double hop = std::min(1.0, 28000 / sr), levels = std::exp2(10 - 4 * next[cBite]);
            double bite = now[cBite];
            for (int i = 0; i < n; ++i) {
                v.holdPhase += hop; bite += step[cBite];
                if (v.holdPhase >= 1) {
                    v.holdPhase -= std::floor(v.holdPhase);
                    v.hold[0] = std::round(left[i] * levels) / levels;
                    v.hold[1] = std::round(right[i] * levels) / levels;
                }
                left[i] += (v.hold[0] - left[i]) * bite; right[i] += (v.hold[1] - right[i]) * bite;
            }
        } else v.holdPhase = 1;

        const double releaseTime = v.killed ? .006 : P[LLRedARelease];
        const double rise = 1 / (P[LLRedAAttack] * sr);
        const double fall = v.amp.stage == 4 ? std::exp(-6.9 / (releaseTime * sr)) : std::exp(-5 / (P[LLRedADecay] * sr));
        const double fade = std::exp(-1 / (.005 * sr));
        const bool stereo = unison != 0;
        double g = now[cG], k = now[cK], drive = now[cDrive], makeup = now[cMakeup];
        double gainL = now[cLeft], gainR = now[cRight];
        for (int i = 0; i < n; ++i) {
            g += step[cG]; k += step[cK]; drive += step[cDrive]; makeup += step[cMakeup];
            gainL += step[cLeft]; gainR += step[cRight];
            if (v.amp.stage == 1) {
                v.amp.value += rise;
                if (v.amp.value >= 1) { v.amp.value = 1; v.amp.stage = 2; }
            } else if (v.amp.stage == 2) v.amp.value = P[LLRedASustain] + (v.amp.value - P[LLRedASustain]) * fall;
            else v.amp.value *= fall;
            double l = softTanh(filterStep(v.svf[0], mode, left[i], g, k) * drive) * makeup;
            double r = stereo ? softTanh(filterStep(v.svf[1], mode, right[i], g, k) * drive) * makeup : l;
            l *= v.amp.value * gainL; r *= v.amp.value * gainR;
            if (v.bridge) { v.residual[0] = v.last[0] - l; v.residual[1] = v.last[1] - r; --v.bridge; }
            l += v.residual[0]; r += v.residual[1];
            v.residual[0] *= fade; v.residual[1] *= fade;
            v.last[0] = left[i] = l; v.last[1] = right[i] = r;
        }
        if (!stereo) v.svf[1] = v.svf[0];  // 押したまま Unison を入れても右が跳ねない
        std::memcpy(v.control, next, sizeof(next));
        if (!std::isfinite(v.last[0] + v.last[1] + v.svf[0].a1 + v.svf[0].a2 + v.svf[1].a1 + v.svf[1].a2)) {
            // 壊れたボイスだけを捨てる。乱数の種は残す（0 だと noise が止まる）
            uint32_t seeds[maxPairs];
            for (int u = 0; u < maxPairs; ++u) seeds[u] = v.pairs[u].random;
            v = Voice{};
            for (int u = 0; u < maxPairs; ++u) v.pairs[u].random = seeds[u];
            return;
        }
        for (int i = 0; i < n; ++i) { mixL[i] += left[i]; mixR[i] += right[i]; }
        if (v.amp.stage == 4 && v.amp.value < 1e-5 && std::abs(v.residual[0]) + std::abs(v.residual[1]) < 1e-6) {
            v.amp = v.filter = v.mod = {};
        }
    }

    // MARK: 区間

    void renderChunk(int n, double sr, double *left, double *right) {
        const double follow = 1 - std::exp(-n / (.01 * sr)), pressureFollow = 1 - std::exp(-n / (.008 * sr));
        bool sounding = false, resting = true;
        for (auto &slot: slots) resting &= slot.idle;
        approach(wheelNow, wheel.load(std::memory_order_relaxed), resting ? 1 : follow);
        for (auto &slot: slots) {
            bool live = false;
            for (auto &v: slot.voices) live |= v.live();
            // 鳴っていない Slot は滑らせない — 最初の 1 音から設定どおりの Attack になる
            if (live && slot.idle) snap(slot);
            slot.idle = !live;
            if (live) {
                sounding = true;
                updateSlot(slot, n, follow);
                for (auto &v: slot.voices) if (v.live()) renderVoice(slot, v, n, sr, pressureFollow, left, right);
            }
            const double hz = live ? slot.value[LLRedLfoRate] : denormalize(LLRedLfoRate, slot.target[LLRedLfoRate]);
            slot.lfoPhase += hz * n / sr;
            if (slot.lfoPhase >= 1) { slot.lfoPhase = wrap(slot.lfoPhase); ++slot.lfoCycle; }
        }
        // 同音の Ring Mod や FM が作る DC を 6Hz で切る
        double *channel[2] = {left, right};
        const double pole = std::exp(-2 * redPi * 6 / sr);
        for (int c = 0; c < 2; ++c) {
            if (!sounding && std::abs(blockY[c]) < 1e-7) { blockX[c] = blockY[c] = 0; continue; }
            for (int i = 0; i < n; ++i) {
                blockY[c] = channel[c][i] - blockX[c] + pole * blockY[c];
                blockX[c] = channel[c][i];
                channel[c][i] = ceiling(blockY[c]);
            }
        }
    }

    void publish() {
        double aftertouch = 0; int active = 0;
        for (int s = 0; s < slotCount; ++s) for (int i = 0; i < voiceCount; ++i) {
            const auto &v = slots[s].voices[i]; auto &m = mirrors[s][i];
            const bool live = v.live();
            if (live) { ++active; if (v.down || v.sustained) aftertouch = std::max(aftertouch, v.aftertouch); }
            else if (m.envelope.load(std::memory_order_relaxed) == 0 && !m.on.load(std::memory_order_relaxed)) continue;
            m.channel.store(v.channel, std::memory_order_relaxed);
            m.note.store(v.note, std::memory_order_relaxed);
            m.on.store(v.down || v.sustained, std::memory_order_relaxed);
            m.sustained.store(v.sustained, std::memory_order_relaxed);
            m.velocity.store(v.velocity, std::memory_order_relaxed);
            m.aftertouch.store(v.aftertouch, std::memory_order_relaxed);
            m.envelope.store(v.amp.value, std::memory_order_relaxed);
            m.cutoff.store(v.cutoff, std::memory_order_relaxed);
        }
        liveAftertouch.store(aftertouch, std::memory_order_relaxed);
        liveVelocity.store(active ? lastVelocity : 0, std::memory_order_relaxed);
        liveVoices.store(active, std::memory_order_relaxed);
    }

    void apply(const AUParameterEvent &event) {
        if (event.parameterAddress >= paramCount || !std::isfinite(event.value)) return;
        const int p = int(event.parameterAddress), s = int(focus.load(std::memory_order_relaxed));
        LLRedSetParameter(this, uint32_t(s), uint32_t(p), event.value);
        auto &slot = slots[s];
        loadTarget(s, p);
        if (p == LLRedRatioMode) loadTarget(s, LLRedOsc2Pitch);
        slot.rampLeft[p] = infos[p].discrete ? 0 : event.rampDurationSampleFrames;
        if (slot.rampLeft[p]) slot.rampStep[p] = (slot.target[p] - slot.base[p]) / slot.rampLeft[p];
    }
};

LLRedParameterInfo LLRedInfo(uint32_t address) {
    return address < paramCount ? infos[address] : LLRedParameterInfo{};
}
double LLRedNormalize(uint32_t address, double value) {
    return address < paramCount && std::isfinite(value) ? normalize(int(address), value) : 0;
}
double LLRedDenormalize(uint32_t address, double normalized) {
    return address < paramCount && std::isfinite(normalized) ? denormalize(int(address), normalized) : 0;
}
double LLRedHarmonicRatio(double osc2Pitch) { return ratios[ratioIndex(osc2Pitch)]; }

LLRed *LLRedCreate(void) { return new LLRed(); }
void LLRedDestroy(LLRed *s) { delete s; }
void LLRedSetRate(LLRed *s, double rate) {
    if (std::isfinite(rate) && rate >= 8000 && rate <= 384000) s->rate.store(rate);
}
double LLRedRate(LLRed *s) { return s->rate.load(); }
void LLRedSilence(LLRed *s) { s->generation.fetch_add(1, std::memory_order_release); }

void LLRedSetParameter(LLRed *s, uint32_t slot, uint32_t address, float value) {
    if (slot >= slotCount || address >= paramCount || !std::isfinite(value)) return;
    const auto &info = infos[address];
    value = std::max(info.minimum, std::min(info.maximum, value));
    if (info.discrete) value = std::round(value);
    if (s->params[slot][address].exchange(value, std::memory_order_relaxed) != value)
        s->revision.fetch_add(1, std::memory_order_release);
}
float LLRedParameter(LLRed *s, uint32_t slot, uint32_t address) {
    return slot < slotCount && address < paramCount ? s->params[slot][address].load(std::memory_order_relaxed) : 0;
}
void LLRedSetMorph(LLRed *s, uint32_t slot, uint32_t source, uint32_t address, float delta) {
    if (slot >= slotCount || source >= sourceCount || address >= paramCount ||
        infos[address].discrete || !std::isfinite(delta)) return;
    delta = std::max(-1.0f, std::min(1.0f, delta));
    if (s->morphs[slot][source][address].exchange(delta, std::memory_order_relaxed) != delta)
        s->revision.fetch_add(1, std::memory_order_release);
}
float LLRedMorph(LLRed *s, uint32_t slot, uint32_t source, uint32_t address) {
    return slot < slotCount && source < sourceCount && address < paramCount
        ? s->morphs[slot][source][address].load(std::memory_order_relaxed) : 0;
}
void LLRedSetSlotEnabled(LLRed *s, uint32_t slot, int enabled) {
    if (slot < slotCount && s->enabled[slot].exchange(enabled != 0, std::memory_order_relaxed) != (enabled != 0))
        s->revision.fetch_add(1, std::memory_order_release);
}
int LLRedSlotEnabled(LLRed *s, uint32_t slot) {
    return slot < slotCount ? s->enabled[slot].load(std::memory_order_relaxed) : 0;
}
void LLRedSetFocus(LLRed *s, uint32_t slot) {
    if (slot < slotCount && s->focus.exchange(slot, std::memory_order_acq_rel) != slot)
        s->revision.fetch_add(1, std::memory_order_release);
}
uint32_t LLRedFocus(LLRed *s) { return s->focus.load(std::memory_order_acquire); }
void LLRedSetFocusedParameter(LLRed *s, uint32_t address, float value) {
    if (s->projecting.load(std::memory_order_acquire) == thisThread()) return;
    LLRedSetParameter(s, LLRedFocus(s), address, value);
}
float LLRedFocusedParameter(LLRed *s, uint32_t address) { return LLRedParameter(s, LLRedFocus(s), address); }
void LLRedBeginProjection(LLRed *s) { s->projecting.store(thisThread(), std::memory_order_release); }
void LLRedEndProjection(LLRed *s) { s->projecting.store(0, std::memory_order_release); }
void LLRedSetWheel(LLRed *s, float value) {
    if (std::isfinite(value)) s->wheel.store(std::max(0.0f, std::min(1.0f, value)), std::memory_order_relaxed);
}
uint64_t LLRedRevision(LLRed *s) { return s->revision.load(std::memory_order_acquire); }

void LLRedMIDI(LLRed *s, int64_t time, uint32_t length, const uint8_t *bytes) {
    if (!bytes || !length) return;
    const auto generation = s->generation.load(std::memory_order_acquire);
    if (s->producer.test_and_set(std::memory_order_acquire)) {
        s->dropped.fetch_add(1, std::memory_order_relaxed); LLRedSilence(s); return;
    }
    uint64_t w = s->write.load(std::memory_order_relaxed);
    const uint64_t r = s->read.load(std::memory_order_acquire);
    parseMIDI(bytes, length, [&](uint8_t status, uint8_t a, uint8_t b) {
        if (w - r >= queueSize) { s->dropped.fetch_add(1, std::memory_order_relaxed); LLRedSilence(s); return false; }
        s->queue[w % queueSize] = {time, generation, status, a, b, relativeTime(time)};
        ++w; return true;
    });
    s->write.store(w, std::memory_order_release);
    s->producer.clear(std::memory_order_release);
}

OSStatus LLRedRender(LLRed *s, uint32_t frames, AudioBufferList *output,
                     double sampleTime, const void *eventList, int metering) {
    if (!output) return kAudioUnitErr_InvalidPropertyValue;
    for (uint32_t b = 0; b < output->mNumberBuffers; ++b)
        if (!output->mBuffers[b].mData || output->mBuffers[b].mDataByteSize <
            frames * output->mBuffers[b].mNumberChannels * sizeof(float)) return kAudioUnitErr_TooManyFramesToProcess;
    const uint64_t start = metering ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    const double sr = s->rate.load(std::memory_order_relaxed);
    const int chunk = sr > 100000 ? maxChunk : 16;
    const auto revision = s->revision.load(std::memory_order_acquire);
    if (revision != s->seenRevision) { s->loadTargets(); s->seenRevision = revision; }

    auto *event = static_cast<const AURenderEvent *>(eventList);
    // 個数を世代より先に読む — 並行する取り消しの後のメッセージを、allOff の前に鳴らさない
    const auto available = s->write.load(std::memory_order_acquire);
    const auto generation = s->generation.load(std::memory_order_acquire);
    if (generation != s->renderedGeneration) { s->allOff(false); s->renderedGeneration = generation; }
    auto read = s->read.load(std::memory_order_relaxed);
    // 相対時刻は、先頭に未来の予約が居ても、見えたブロックを基準に固定する
    for (auto i = read; i < available; ++i) {
        auto &m = s->queue[i % queueSize];
        if (m.relative) { m.time = int64_t(eventTime(m.time, sampleTime)); m.relative = false; }
    }
    for (uint32_t frame = 0; frame < frames;) {
        const double now = sampleTime + frame;
        const int limit = int(std::min(uint32_t(chunk), frames - frame));
        double until = now + limit;
        for (; read < available; ++read) {
            const auto &m = s->queue[read % queueSize];
            if (m.generation != generation) continue;
            if (double(m.time) > now) { until = std::min(until, double(m.time)); break; }
            s->midi(m.status, m.a, m.b);
        }
        for (; event; event = event->head.next) {
            const double at = eventTime(event->head.eventSampleTime, sampleTime);
            if (at > now) { until = std::min(until, at); break; }
            if (event->head.eventType == AURenderEventMIDI)
                parseMIDI(event->MIDI.data, event->MIDI.length, [&](uint8_t status, uint8_t a, uint8_t b) {
                    s->midi(status, a, b); return true;
                });
            else if (event->head.eventType == AURenderEventParameter || event->head.eventType == AURenderEventParameterRamp)
                s->apply(event->parameter);
        }
        // 時刻に小数があると until - now が limit をわずかに超える。長さは必ず整数側で縛る
        const int n = std::clamp(int(std::ceil(until - now)), 1, limit);
        double mix[2][maxChunk]{};
        s->renderChunk(n, sr, mix[0], mix[1]);
        for (uint32_t b = 0; b < output->mNumberBuffers; ++b) {
            auto &buffer = output->mBuffers[b]; auto *data = static_cast<float *>(buffer.mData);
            for (uint32_t c = 0; c < buffer.mNumberChannels; ++c)
                for (int i = 0; i < n; ++i)
                    data[(frame + uint32_t(i)) * buffer.mNumberChannels + c] = float(mix[(b + c) % 2][i]);
        }
        frame += uint32_t(n);
    }
    s->read.store(read, std::memory_order_release);
    s->publish();
    if (metering) {
        const auto elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start;
        s->calls.fetch_add(1, std::memory_order_relaxed);
        s->totalNs.fetch_add(elapsed, std::memory_order_relaxed);
        s->maxNs.store(std::max(s->maxNs.load(std::memory_order_relaxed), elapsed), std::memory_order_relaxed);
        s->meteredFrames.fetch_add(frames, std::memory_order_relaxed);
        s->frameCount.store(frames, std::memory_order_relaxed);
    }
    return noErr;
}

LLRedVoiceState LLRedVoice(LLRed *s, uint32_t slot, uint32_t index) {
    if (slot >= slotCount || index >= voiceCount) return {};
    const auto &m = s->mirrors[slot][index];
    return {m.channel.load(), m.note.load(), m.on.load(), m.sustained.load(),
            m.velocity.load(), m.aftertouch.load(), m.envelope.load(), m.cutoff.load()};
}
LLRedLive LLRedLiveState(LLRed *s) {
    return {s->wheel.load(), s->liveAftertouch.load(), s->liveVelocity.load(), s->liveVoices.load()};
}
LLRedMeter LLRedDrainMeter(LLRed *s) {
    return {s->calls.exchange(0), s->totalNs.exchange(0), s->maxNs.exchange(0), s->meteredFrames.exchange(0),
            s->dropped.exchange(0), s->frameCount.load()};
}
