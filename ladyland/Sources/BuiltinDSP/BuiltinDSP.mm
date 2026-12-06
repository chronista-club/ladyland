// Fixed-storage, single render-owner Poly/MPE engine. No Objective-C objects,
// allocation, reference counting, locks, or unbounded retry in the audio path.
#include "BuiltinDSP.h"
#include <AudioToolbox/AUAudioUnitImplementation.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <time.h>

namespace {
constexpr double synthPi = 3.14159265358979323846;
constexpr int voicesCount = 16, queueSize = 1024, delaySize = 16384;
static_assert(std::atomic<double>::is_always_lock_free);
static_assert(std::atomic<float>::is_always_lock_free);
static_assert(std::atomic<uint64_t>::is_always_lock_free);
constexpr float lows[LLParameterCount] = {
    0,.05,0,0,0, 20,0,-4,0, .002,.01,0,.01,0,0, 0,0,0,
    .25,-30,0,.01,0,0,0,0,0,.1
};
constexpr float highs[LLParameterCount] = {
    3,.95,40,1,1, 20000,.95,6,1, 5,5,1,8,2,1, 1,.5,1,
    12,30,12,5,1,.9,1,1,1,12
};
constexpr float defaults[LLParameterCount] = {
    3,.5,12,.15,0, 1800,.2,1,.3, .08,.5,.7,.5,.15,.3, .7,.05,.65,
    1,2,2.8,.8,.12,.1,.3,.65,.25,4.5
};
double clamp(double x, double lo, double hi) { return std::max(lo, std::min(hi, x)); }
double wrap(double x) { return x - std::floor(x); }
double blep(double t, double dt) {
    if (t < dt) { t /= dt; return t + t - t*t - 1; }
    if (t > 1-dt) { t = (t-1)/dt; return t*t + t + t + 1; }
    return 0;
}
double saw(double p, double dt) { return 2*p - 1 - blep(p, dt); }
double pulse(double p, double dt, double width) {
    // Remove the duty-cycle mean before filtering/saturation; a narrow pulse
    // otherwise spends most of its headroom on DC instead of audible harmonics.
    return (p < width ? 1 : -1) - (2*width-1) + blep(p, dt) - blep(wrap(p-width), dt);
}
struct Voice {
    int channel = 0, note = 0, stage = 0;
    bool down = false, sustained = false;
    uint64_t age = 0, released = 0;
    double velocity = 0, pressure = 0, phase = 0, phase2 = .23, phase3 = .61;
    double subPhase = 0, modPhase = 0, tinePhase = 0, feedback = 0;
    double env = 0, modEnv = 0, filter1 = 0, filter2 = 0;
    double a1 = 1, a2 = 0, a3 = 0, last = 0, correction = 0;
    bool stolen = false;
};
struct Channel { double bend = 0, pressure = 0, timbre = .5; bool pedal = false; };
struct Message { int64_t time; uint64_t generation; uint8_t status, a, b; bool relative; };
bool relativeTime(int64_t time) { return time >= AUEventSampleTimeImmediate && time < 0; }
double eventTime(int64_t time, double blockStart) {
    return relativeTime(time) ? blockStart + double(time - AUEventSampleTimeImmediate) : double(time);
}
// AU MIDI chunks contain one or more complete MIDI 1.0 messages, no running
// status. Skip unsupported system messages and reject malformed/truncated data.
template<typename Consume> void parseMIDI(const uint8_t *bytes, uint32_t length, Consume consume) {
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
struct VoiceMirror {
    // Atomic fields avoid racing the render owner. A UI poll can see adjacent
    // frames, which is harmless for a meter; it never reads live Voice storage.
    std::atomic<int> channel{0}, note{0}, on{0}, sustained{0};
    std::atomic<double> velocity{0}, bend{0}, pressure{0}, timbre{.5}, env{0}, semitones{0};
};
}

struct LLSynth {
    const bool fm;
    Voice voices[voicesCount];
    Channel channels[16];
    VoiceMirror mirrors[voicesCount];
    std::atomic<float> params[LLParameterCount];
    double smooth[LLParameterCount], targets[LLParameterCount], rampStep[LLParameterCount]{};
    uint32_t rampLeft[LLParameterCount]{};
    std::atomic<double> rate{44100};
    std::atomic<uint64_t> revision{0};
    Message queue[queueSize];
    std::atomic<uint64_t> read{0}, write{0}, dropped{0};
    // Producers never wait. Contention/overflow requests an emergency release
    // rather than losing a Note Off and leaving a stuck note.
    std::atomic_flag producer = ATOMIC_FLAG_INIT;
    // Every cancellation advances the epoch. An interrupted producer may
    // publish later, but its old-epoch Note On can never resurrect a voice.
    std::atomic<uint64_t> generation{0};
    uint64_t renderedGeneration = 0;
    float delay[delaySize]{};
    int delayIndex = 0;
    uint64_t age = 0, frameClock = 0;
    double chorusPhase = 0, vibratoPhase = 0, tremoloPhase = 0;
    std::atomic<uint64_t> calls{0}, totalNs{0}, maxNs{0}, frames{0};
    std::atomic<uint32_t> frameCount{0};
    explicit LLSynth(bool isFM): fm(isFM) {
        for (int p=0; p<LLParameterCount; ++p) {
            params[p].store(defaults[p]); smooth[p] = targets[p] = defaults[p];
        }
    }
    bool held(const Voice &v) const { return channels[0].pedal || channels[v.channel].pedal; }
    void release(Voice &v) {
        v.down = v.sustained = false;
        if (v.stage && v.stage != 4) { v.stage = 4; v.released = ++age; }
    }
    void allOff() {
        for (auto &ch: channels) ch.pedal = false;
        for (auto &v: voices) release(v);
    }
    void noteOn(int ch, int note, int velocity) {
        int index = -1;
        // MPE members keep one current voice; ch1 uses the entire pool.
        if (ch) for (int i=0; i<voicesCount; ++i)
            if (voices[i].channel == ch && voices[i].stage) { index = i; break; }
        if (index < 0) for (int i=0; i<voicesCount; ++i)
            if (!voices[i].stage) { index = i; break; }
        if (index < 0) {
            uint64_t oldest = UINT64_MAX;
            for (int i=0; i<voicesCount; ++i)
                if (voices[i].stage == 4 && voices[i].released < oldest) {
                    oldest = voices[i].released; index = i;
                }
        }
        if (index < 0) {
            index = 0;
            for (int i=1; i<voicesCount; ++i)
                if (voices[i].age < voices[index].age) index = i;
        }
        auto &v = voices[index];
        v.stolen = v.stage != 0;
        // Keep oscillator and filter history. On the next sample, bridge the
        // change in waveform/velocity using a 5ms decaying residual.
        v.channel = ch; v.note = note; v.velocity = velocity / 127.0;
        v.pressure = channels[ch].pressure; v.down = true; v.sustained = false;
        v.age = ++age; v.stage = 1; v.modEnv = 1;
    }
    void midi(uint8_t status, uint8_t a, uint8_t b) {
        int ch = status & 15, kind = status & 0xf0;
        if (a > 127 || b > 127) return;
        if (kind == 0x90 && b) { noteOn(ch, a, b); return; }
        if (kind == 0x80 || kind == 0x90) {
            int index = -1;
            for (int i=0; i<voicesCount; ++i) {
                auto &v = voices[i];
                if (v.channel == ch && v.note == a && v.down &&
                    (index < 0 || v.age < voices[index].age)) index = i;
            }
            if (index >= 0) {
                auto &v = voices[index]; v.down = false;
                if (held(v)) v.sustained = true; else release(v);
            }
        } else if (kind == 0xe0) channels[ch].bend = ((int(b)*128+a)-8192)/8192.0;
        else if (kind == 0xd0) {
            channels[ch].pressure = a/127.0;
            for (auto &v: voices) if (v.channel == ch) v.pressure = a/127.0;
        } else if (kind == 0xa0) {
            for (auto &v: voices) if (v.channel == ch && v.note == a && v.stage) v.pressure = b/127.0;
        } else if (kind == 0xb0) {
            if (a == 74) channels[ch].timbre = b/127.0;
            else if (a == 64) {
                channels[ch].pedal = b >= 64;
                for (auto &v: voices) if (v.sustained && !held(v)) release(v);
            } else if (a == 120 || a == 123) allOff();
        }
    }
    double bend(const Voice &v) const {
        return channels[0].bend*2 + (v.channel ? channels[v.channel].bend*48 : 0);
    }
    void publish() {
        for (int i=0; i<voicesCount; ++i) {
            const auto &v=voices[i]; auto &m=mirrors[i];
            m.channel.store(v.channel, std::memory_order_relaxed);
            m.note.store(v.note, std::memory_order_relaxed);
            m.on.store(v.down || v.sustained, std::memory_order_relaxed);
            m.sustained.store(v.sustained, std::memory_order_relaxed);
            m.velocity.store(v.velocity, std::memory_order_relaxed);
            m.bend.store(channels[v.channel].bend, std::memory_order_relaxed);
            m.pressure.store(v.pressure, std::memory_order_relaxed);
            m.timbre.store(channels[v.channel].timbre, std::memory_order_relaxed);
            m.env.store(v.env, std::memory_order_relaxed);
            m.semitones.store(bend(v), std::memory_order_relaxed);
        }
    }
    double tick(Voice &v, double sr, double vibrato) {
        if (!v.stage) return 0;
        if (v.stage == 1) {
            v.env += 1/(smooth[LLAttack]*sr);
            if (v.env >= 1) { v.env=1; v.stage=2; }
        } else if (v.stage == 2) {
            v.env += (smooth[LLSustain]-v.env) * (1-std::exp(-5/(smooth[LLDecay]*sr)));
            if (std::abs(v.env-smooth[LLSustain]) < .0001) v.stage=3;
        } else if (v.stage == 3) v.env += (smooth[LLSustain]-v.env)*.002;
        else {
            v.env *= 1-std::min(1.0, 7/(smooth[LLRelease]*sr));
            if (v.env < .00001) { v.env=0; v.stage=0; v.last=0; return 0; }
        }
        double expression = smooth[LLExpression];
        double timbre = channels[v.channel].timbre;
        double motion = expression*(v.pressure*.8 + (timbre-.5)*.7);
        double frequency = 440*std::exp2((v.note + bend(v) - 69 +
            vibrato*smooth[LLVibrato]*(.2+expression*v.pressure))/12);
        double dt = clamp(frequency/sr, .000001, .4);
        double sample;
        if (fm) {
            v.modEnv += (smooth[LLModSustain]-v.modEnv) * (1-std::exp(-5/(smooth[LLModDecay]*sr)));
            double ratio = smooth[LLRatio]*std::exp2(smooth[LLFine]/1200);
            double modDT = std::min(.45, dt*ratio);
            double mod = std::sin(2*synthPi*v.modPhase + v.feedback*smooth[LLFeedback]*2);
            v.feedback = mod;
            // Index and tine respond independently per key to velocity/pressure.
            double depth = smooth[LLDepth]*(.12+.88*v.velocity*v.velocity)*
                std::max(.05, 1+motion)*v.modEnv;
            // Roll back index near Nyquist to keep the upper register playable.
            depth *= clamp((.48-dt)/(modDT*(1+depth)+.001), 0, 1);
            double tine = std::sin(2*synthPi*v.tinePhase)*smooth[LLTine]*v.modEnv*
                (v.velocity*v.velocity + std::max(0.0,motion));
            sample = std::sin(2*synthPi*v.phase + mod*depth + tine*2.5);
            sample = sample*(.3+.7*smooth[LLBrightness]) +
                std::sin(2*synthPi*v.phase)*(.7-.7*smooth[LLBrightness]);
            v.modPhase=wrap(v.modPhase+modDT);
            v.tinePhase=wrap(v.tinePhase+std::min(.45,dt*7.01));
        } else {
            int wave = int(std::round(targets[LLWave]));
            if (wave == 1) sample=pulse(v.phase,dt,smooth[LLPulse]);
            else if (wave == 2) {
                sample=std::sin(2*synthPi*v.phase);
                if (dt*3 < .45) sample-=std::sin(6*synthPi*v.phase)/9;
                if (dt*5 < .45) sample+=std::sin(10*synthPi*v.phase)/25;
                sample*=.81;
            } else if (wave == 3) {
                double detune=std::exp2(smooth[LLDetune]/1200);
                double dt2=std::min(.45,dt*detune), dt3=dt/detune;
                sample=(saw(v.phase,dt)+saw(v.phase2,dt2)+saw(v.phase3,dt3))/3;
                v.phase2=wrap(v.phase2+dt2); v.phase3=wrap(v.phase3+dt3);
            } else sample=saw(v.phase,dt);
            double sub = targets[LLSubWave] >= .5 ? pulse(v.subPhase,dt*.5,.5) : std::sin(2*synthPi*v.subPhase);
            sample=(sample+smooth[LLSub]*sub)/(1+smooth[LLSub]);
            if ((frameClock & 15) == 0) {
                double cutoff=clamp(smooth[LLCutoff]*std::exp2(
                    smooth[LLFilterEnv]*v.env*v.velocity + smooth[LLKeyTrack]*(v.note-60)/12 +
                    motion*3 + (v.velocity-.5)*expression),20,sr*.4);
                double g=std::tan(synthPi*cutoff/sr), k=2-1.9*smooth[LLResonance];
                v.a1=1/(1+g*(g+k)); v.a2=g*v.a1; v.a3=g*v.a2;
            }
            // Trapezoidal SVF (Simper/Cytomic), double precision, bounded Q/cutoff.
            double v3=sample-v.filter2;
            double v1=v.a1*v.filter1+v.a2*v3;
            double v2=v.filter2+v.a2*v.filter1+v.a3*v3;
            v.filter1=2*v1-v.filter1; v.filter2=2*v2-v.filter2;
            sample=v2;
        }
        v.phase=wrap(v.phase+dt); v.subPhase=wrap(v.subPhase+dt*.5);
        sample *= v.env*v.velocity*(1+expression*v.pressure*.15)*.14;
        if (v.stolen) { v.correction=v.last-sample; v.stolen=false; }
        sample+=v.correction;
        v.correction*=std::max(0.0,1-1/(.005*sr));
        if (!std::isfinite(sample)) { v=Voice{}; return 0; }
        v.last=sample;
        return sample;
    }
    double delayed(double samples) const {
        double position=wrap((delayIndex-samples)/delaySize)*delaySize;
        int i=int(position); double f=position-i;
        return delay[i]*(1-f)+delay[(i+1)%delaySize]*f;
    }
};

LLSynth *LLSynthCreate(int fm) { return new LLSynth(fm != 0); }
void LLSynthPrimeParameters(LLSynth *s) {
    for (int p=0; p<LLParameterCount; ++p)
        s->smooth[p]=s->targets[p]=s->params[p].load(std::memory_order_relaxed);
}
void LLSynthDestroy(LLSynth *s) { delete s; }
void LLSynthSetRate(LLSynth *s,double rate) {
    if (std::isfinite(rate) && rate >= 8000 && rate <= 384000) s->rate.store(rate);
}
double LLSynthRate(LLSynth *s) { return s->rate.load(); }
void LLSynthSilence(LLSynth *s) { s->generation.fetch_add(1,std::memory_order_release); }
void LLSynthSetParameter(LLSynth *s,uint32_t address,float value) {
    if (address >= LLParameterCount || !std::isfinite(value)) return;
    value=clamp(value,lows[address],highs[address]);
    if (s->params[address].exchange(value,std::memory_order_relaxed) != value)
        s->revision.fetch_add(1,std::memory_order_relaxed);
}
float LLSynthParameter(LLSynth *s,uint32_t address) {
    return address < LLParameterCount ? s->params[address].load(std::memory_order_relaxed) : 0;
}
uint64_t LLSynthRevision(LLSynth *s) { return s->revision.load(std::memory_order_relaxed); }
void LLSynthMIDI(LLSynth *s,int64_t time,uint32_t length,const uint8_t *bytes) {
    if (!bytes || !length) return;
    const auto generation=s->generation.load(std::memory_order_acquire);
    if (s->producer.test_and_set(std::memory_order_acquire)) {
        s->dropped.fetch_add(1,std::memory_order_relaxed); LLSynthSilence(s); return;
    }
    uint64_t w=s->write.load(std::memory_order_relaxed), r=s->read.load(std::memory_order_acquire);
    parseMIDI(bytes,length,[&](uint8_t status,uint8_t a,uint8_t b) {
        if (w-r >= queueSize) { s->dropped.fetch_add(1); LLSynthSilence(s); return false; }
        s->queue[w%queueSize]={time,generation,status,a,b,relativeTime(time)};
        ++w; return true;
    });
    s->write.store(w,std::memory_order_release);
    s->producer.clear(std::memory_order_release);
}
OSStatus LLSynthRender(LLSynth *s,uint32_t frames,AudioBufferList *output,
                     double sampleTime,const void *eventList,int metering) {
    if (!output) return kAudioUnitErr_InvalidPropertyValue;
    for (uint32_t b=0; b<output->mNumberBuffers; ++b)
        if (!output->mBuffers[b].mData || output->mBuffers[b].mDataByteSize <
            frames*output->mBuffers[b].mNumberChannels*sizeof(float)) return kAudioUnitErr_TooManyFramesToProcess;
    uint64_t start=metering ? clock_gettime_nsec_np(CLOCK_UPTIME_RAW) : 0;
    double sr=s->rate.load(std::memory_order_relaxed), follow=1-std::exp(-1/(.01*sr));
    for (int p=0;p<LLParameterCount;++p) s->targets[p]=s->params[p].load(std::memory_order_relaxed);
    auto *event=static_cast<const AURenderEvent *>(eventList);
    // Bound work even if producers keep adding messages while rendering.
    // Snapshot available BEFORE the generation, so a concurrent cancellation
    // cannot defer allOff until after post-cancellation messages have played.
    const auto available=s->write.load(std::memory_order_acquire);
    const auto generation=s->generation.load(std::memory_order_acquire);
    if (generation != s->renderedGeneration) {
        s->allOff(); s->renderedGeneration=generation;
    }
    auto read=s->read.load(std::memory_order_relaxed);
    // Anchor every newly visible relative event to the same render block,
    // including those behind a future event at the head of the queue.
    for (auto index=read; index<available; ++index) {
        auto &m=s->queue[index%queueSize];
        if (m.relative) { m.time=int64_t(eventTime(m.time,sampleTime)); m.relative=false; }
    }
    for (uint32_t frame=0;frame<frames;++frame) {
        const double now=sampleTime+frame;
        while (read < available) {
            auto &m=s->queue[read%queueSize];
            if (m.generation != generation) { ++read; continue; }
            if (m.time > now) break;
            s->midi(m.status,m.a,m.b); ++read;
        }
        while (event && eventTime(event->head.eventSampleTime,sampleTime) <= now) {
            if (event->head.eventType == AURenderEventMIDI && event->MIDI.length >= 2) {
                const auto &m=event->MIDI;
                parseMIDI(m.data,m.length,[&](uint8_t status,uint8_t a,uint8_t b) {
                    s->midi(status,a,b); return true;
                });
            } else if (event->head.eventType == AURenderEventParameter || event->head.eventType == AURenderEventParameterRamp) {
                const auto &p=event->parameter;
                if (p.parameterAddress < LLParameterCount && std::isfinite(p.value)) {
                    auto address=uint32_t(p.parameterAddress);
                    LLSynthSetParameter(s,address,p.value);
                    s->targets[address]=LLSynthParameter(s,address);
                    s->rampLeft[address]=p.rampDurationSampleFrames;
                    if (s->rampLeft[address]) s->rampStep[address]=
                        (s->targets[address]-s->smooth[address])/s->rampLeft[address];
                }
            }
            event=event->head.next;
        }
        for (int p=0;p<LLParameterCount;++p) {
            if (s->rampLeft[p]) { s->smooth[p]+=s->rampStep[p]; --s->rampLeft[p]; }
            else s->smooth[p]+=(s->targets[p]-s->smooth[p])*follow;
        }
        double dry=0, vibrato=std::sin(2*synthPi*s->vibratoPhase);
        for (auto &v:s->voices) dry+=s->tick(v,sr,vibrato);
        dry=std::tanh(dry*(1+s->smooth[LLDrive]*2))*s->smooth[LLLevel];
        s->delay[s->delayIndex]=float(dry);
        double chorus=s->smooth[LLChorus]*.4;
        double l=dry*(1-chorus)+chorus*s->delayed(sr*(.014+.003*std::sin(2*synthPi*s->chorusPhase)));
        double r=dry*(1-chorus)+chorus*s->delayed(sr*(.014+.003*std::sin(2*synthPi*(s->chorusPhase+.25))));
        if (s->fm) {
            double pan=std::sin(2*synthPi*s->tremoloPhase)*s->smooth[LLTremolo];
            l*=1-.5*s->smooth[LLTremolo]+.5*pan;
            r*=1-.5*s->smooth[LLTremolo]-.5*pan;
        }
        for (uint32_t b=0;b<output->mNumberBuffers;++b) {
            auto &buffer=output->mBuffers[b]; auto *data=static_cast<float *>(buffer.mData);
            for (uint32_t ch=0;ch<buffer.mNumberChannels;++ch)
                data[frame*buffer.mNumberChannels+ch]=float((b+ch)%2 ? r : l);
        }
        s->delayIndex=(s->delayIndex+1)%delaySize;
        s->chorusPhase=wrap(s->chorusPhase+.27/sr);
        s->vibratoPhase=wrap(s->vibratoPhase+5.2/sr);
        s->tremoloPhase=wrap(s->tremoloPhase+s->smooth[LLTremRate]/sr);
        ++s->frameClock;
    }
    s->read.store(read,std::memory_order_release); s->publish();
    if (metering) {
        auto elapsed=clock_gettime_nsec_np(CLOCK_UPTIME_RAW)-start;
        s->calls.fetch_add(1,std::memory_order_relaxed);
        s->totalNs.fetch_add(elapsed,std::memory_order_relaxed);
        // One render writer; drain may reset this between load and store. Meter
        // windows are approximate, never a reason to retry on the audio thread.
        s->maxNs.store(std::max(s->maxNs.load(std::memory_order_relaxed),elapsed),std::memory_order_relaxed);
        s->frames.fetch_add(frames,std::memory_order_relaxed);
        s->frameCount.store(frames,std::memory_order_relaxed);
    }
    return noErr;
}
LLVoiceState LLSynthVoice(LLSynth *s,int index) {
    if (index < 0 || index >= voicesCount) return {};
    const auto &m=s->mirrors[index];
    return {m.channel.load(),m.note.load(),m.on.load(),m.sustained.load(),m.velocity.load(),
            m.bend.load(),m.pressure.load(),m.timbre.load(),m.env.load(),m.semitones.load()};
}
LLMeter LLSynthDrainMeter(LLSynth *s) {
    return {s->calls.exchange(0),s->totalNs.exchange(0),s->maxNs.exchange(0),s->frames.exchange(0),
            s->dropped.exchange(0),s->frameCount.load()};
}
