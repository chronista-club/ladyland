//! 4 Slot × 16 ボイスの楽器。どのスレッドからでも触れる `Shared` と、render だけが触る `Engine`。
//!
//! RT 経路に確保・ロック・無限再試行・I/O は無い。制御は 16 サンプル（100kHz 超では 32）ごとに計算し、
//! 間は直線で繋ぐ。

use crate::math::*;
use crate::params::*;
use crate::voice::*;
use crate::wavetable::{self, Wavetables};
use std::cell::UnsafeCell;
use std::f64::consts::PI;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU32, AtomicU64, Ordering::*};

pub const QUEUE: usize = 1024;

#[derive(Default)]
pub struct AtomicF32(AtomicU32);
impl AtomicF32 {
    pub fn load(&self) -> f32 { f32::from_bits(self.0.load(Relaxed)) }
    pub fn store(&self, value: f32) { self.0.store(value.to_bits(), Relaxed) }
    pub fn swap(&self, value: f32) -> f32 { f32::from_bits(self.0.swap(value.to_bits(), Relaxed)) }
}
#[derive(Default)]
pub struct AtomicF64(AtomicU64);
impl AtomicF64 {
    pub fn load(&self) -> f64 { f64::from_bits(self.0.load(Relaxed)) }
    pub fn store(&self, value: f64) { self.0.store(value.to_bits(), Relaxed) }
}

/// 隣り合うフレームが混ざって見えることはあるが、計器なので害はない
#[derive(Default)]
pub struct Mirror {
    pub channel: AtomicI32, pub note: AtomicI32, pub on: AtomicBool, pub sustained: AtomicBool,
    pub velocity: AtomicF64, pub aftertouch: AtomicF64, pub envelope: AtomicF64, pub cutoff: AtomicF64,
}

#[derive(Clone, Copy, Default)]
struct Message { time: i64, relative: bool, generation: u64, status: u8, a: u8, b: u8 }

pub struct Shared {
    params: [[AtomicF32; COUNT]; SLOTS],
    morphs: [[[AtomicF32; COUNT]; SOURCES]; SLOTS],
    enabled: [AtomicBool; SLOTS],
    pub focus: AtomicU32,
    /// 投影しているスレッド（0 = 投影していない）
    pub projecting: AtomicU64,
    pub revision: AtomicU64,
    pub wheel: AtomicF32,
    pub rate: AtomicF64,
    // producer は待たない。競合・満杯は世代を進めて全ボイスを release させる
    // （Note Off を失って音が残るより安全）。旧世代の Note On は後から届いても鳴らない
    queue: [UnsafeCell<Message>; QUEUE],
    read: AtomicU64,
    write: AtomicU64,
    pub dropped: AtomicU64,
    generation: AtomicU64,
    producer: AtomicBool,
    pub mirrors: [[Mirror; VOICES]; SLOTS],
    pub live_aftertouch: AtomicF64,
    pub live_velocity: AtomicF64,
    pub live_voices: AtomicI32,
    pub calls: AtomicU64,
    pub total_ns: AtomicU64,
    pub max_ns: AtomicU64,
    pub metered_frames: AtomicU64,
    pub frame_count: AtomicU32,
}
// SAFETY: `queue` 以外は atomic。queue の `write` 以降は `producer` を取ったスレッドだけが、
// `read..write` は render だけが触り、Release / Acquire の番号で受け渡す
unsafe impl Sync for Shared {}

/// AU の「いま」基準の時刻（`AUEventSampleTimeImmediate + オフセット`）
const IMMEDIATE: i64 = 0xffff_ffff_0000_0000u64 as i64;
fn is_relative(time: i64) -> bool { (IMMEDIATE..0).contains(&time) }
pub fn event_time(time: i64, block_start: f64) -> f64 {
    if is_relative(time) { block_start + (time - IMMEDIATE) as f64 } else { time as f64 }
}

/// 完結した MIDI 1.0 メッセージの並び（ランニングステータスなし）を 1 つずつ渡す。
/// Note Off は `8n` / `9n vel 0` のどちらで来ても `8n` に揃える
pub fn parse_midi(mut bytes: &[u8], mut consume: impl FnMut(u8, u8, u8) -> bool) {
    while let Some(&status) = bytes.first() {
        let kind = status & 0xf0;
        if status < 0x80 || status == 0xf0 { return }
        let size = match (kind, status) {
            (0xc0 | 0xd0, _) | (_, 0xf1 | 0xf3) => 2,
            (0xf0, 0xf2) => 3,
            (0xf0, _) => 1,
            _ => 3,
        };
        if bytes.len() < size { return }
        let a = if size > 1 { bytes[1] } else { 0 };
        let b = if size > 2 { bytes[2] } else { 0 };
        if a > 127 || b > 127 { return }
        let status = if kind == 0x90 && b == 0 { 0x80 | (status & 15) } else { status };
        if kind < 0xf0 && !consume(status, a, b) { return }
        bytes = &bytes[size..];
    }
}

impl Shared {
    fn new() -> Self {
        Self {
            params: std::array::from_fn(|_| std::array::from_fn(|p| {
                let value = AtomicF32::default();
                value.store(INFOS[p].initial);
                value
            })),
            morphs: std::array::from_fn(|_| std::array::from_fn(|_| std::array::from_fn(|_| AtomicF32::default()))),
            enabled: std::array::from_fn(|s| AtomicBool::new(s == 0)),
            focus: AtomicU32::new(0),
            projecting: AtomicU64::new(0),
            revision: AtomicU64::new(1),
            wheel: AtomicF32::default(),
            rate: { let rate = AtomicF64::default(); rate.store(44100.0); rate },
            queue: std::array::from_fn(|_| UnsafeCell::new(Message::default())),
            read: AtomicU64::new(0),
            write: AtomicU64::new(0),
            dropped: AtomicU64::new(0),
            generation: AtomicU64::new(0),
            producer: AtomicBool::new(false),
            mirrors: std::array::from_fn(|_| std::array::from_fn(|_| Mirror::default())),
            live_aftertouch: AtomicF64::default(),
            live_velocity: AtomicF64::default(),
            live_voices: AtomicI32::new(0),
            calls: AtomicU64::new(0),
            total_ns: AtomicU64::new(0),
            max_ns: AtomicU64::new(0),
            metered_frames: AtomicU64::new(0),
            frame_count: AtomicU32::new(0),
        }
    }
    fn touch(&self) { self.revision.fetch_add(1, Release); }
    pub fn silence(&self) { self.generation.fetch_add(1, Release); }

    pub fn set_parameter(&self, slot: usize, p: usize, value: f32) {
        if slot >= SLOTS || p >= COUNT || !value.is_finite() { return }
        let info = &INFOS[p];
        let mut value = value.clamp(info.minimum, info.maximum);
        if info.discrete != 0 { value = value.round() }
        if self.params[slot][p].swap(value) != value { self.touch() }
    }
    pub fn parameter(&self, slot: usize, p: usize) -> f32 {
        if slot < SLOTS && p < COUNT { self.params[slot][p].load() } else { 0.0 }
    }
    pub fn set_morph(&self, slot: usize, source: usize, p: usize, delta: f32) {
        if slot >= SLOTS || source >= SOURCES || p >= COUNT || INFOS[p].discrete != 0 || !delta.is_finite() { return }
        let delta = delta.clamp(-1.0, 1.0);
        if self.morphs[slot][source][p].swap(delta) != delta { self.touch() }
    }
    pub fn morph(&self, slot: usize, source: usize, p: usize) -> f32 {
        if slot < SLOTS && source < SOURCES && p < COUNT { self.morphs[slot][source][p].load() } else { 0.0 }
    }
    pub fn set_enabled(&self, slot: usize, on: bool) {
        if slot < SLOTS && self.enabled[slot].swap(on, Relaxed) != on { self.touch() }
    }
    pub fn enabled(&self, slot: usize) -> bool { slot < SLOTS && self.enabled[slot].load(Relaxed) }
    pub fn set_focus(&self, slot: u32) {
        if (slot as usize) < SLOTS && self.focus.swap(slot, AcqRel) != slot { self.touch() }
    }

    pub fn midi(&self, time: i64, bytes: &[u8]) {
        let generation = self.generation.load(Acquire);
        if self.producer.swap(true, Acquire) {
            self.dropped.fetch_add(1, Relaxed);
            self.silence();
            return;
        }
        let mut write = self.write.load(Relaxed);
        let read = self.read.load(Acquire);
        parse_midi(bytes, |status, a, b| {
            if write - read >= QUEUE as u64 {
                self.dropped.fetch_add(1, Relaxed);
                self.silence();
                return false;
            }
            // SAFETY: producer を持っていて、この番地はまだ render に渡していない
            unsafe {
                *self.queue[write as usize % QUEUE].get() =
                    Message { time, relative: is_relative(time), generation, status, a, b };
            }
            write += 1;
            true
        });
        self.write.store(write, Release);
        self.producer.store(false, Release);
    }
}

struct Slot {
    voices: [Voice; VOICES],
    target: [f64; COUNT],
    base: [f64; COUNT],
    ramp_step: [f64; COUNT],
    ramp_left: [u32; COUNT],
    morph_target: [[f64; COUNT]; SOURCES],
    morph: [[f64; COUNT]; SOURCES],
    /// Wheel まで足した正規化値と、その物理値
    sum: [f64; COUNT],
    value: [f64; COUNT],
    per_voice: u64,
    lfo_phase: f64,
    lfo_cycle: u32,
    enabled: bool,
    idle: bool,
}

impl Slot {
    fn snap(&mut self) {
        self.base = self.target;
        self.ramp_left = [0; COUNT];
        self.morph = self.morph_target;
        self.sum = [-100.0; COUNT]; // 必ず計算し直す
    }
    /// n サンプルぶん滑らせて、Wheel までの Morph を足した値を作る
    fn update(&mut self, n: usize, follow: f64, wheel: f64) {
        self.per_voice = 0;
        for p in 0..COUNT {
            if self.ramp_left[p] > 0 {
                let used = self.ramp_left[p].min(n as u32);
                self.base[p] += self.ramp_step[p] * used as f64;
                self.ramp_left[p] -= used;
            } else {
                approach(&mut self.base[p], self.target[p], if INFOS[p].discrete != 0 { 1.0 } else { follow });
            }
            for m in 0..SOURCES { approach(&mut self.morph[m][p], self.morph_target[m][p], follow) }
            if self.morph[AFTERTOUCH][p] != 0.0 || self.morph[VELOCITY][p] != 0.0 { self.per_voice |= 1 << p }
            let sum = self.base[p] + self.morph[WHEEL][p] * wheel;
            if sum != self.sum[p] {
                self.sum[p] = sum;
                self.value[p] = denormalize(p, sum);
            }
        }
    }
    fn allocate(&mut self) -> &mut Voice {
        // 全チャンネル（ch1〜16）とも Slot の 16 ボイスプール全体を使うポリシンセ（MPE は Lady MPE の領分）
        let index = self.voices.iter().position(|v| !v.live())
            .or_else(|| (0..VOICES).filter(|&i| self.voices[i].amp.stage == Stage::Release)
                                   .min_by_key(|&i| self.voices[i].released))
            .or_else(|| (0..VOICES).min_by_key(|&i| self.voices[i].age))
            .unwrap_or(0);
        &mut self.voices[index]
    }
}

pub struct Engine {
    slots: [Slot; SLOTS],
    channels: [Channel; 16],
    seen_revision: u64,
    generation: u64,
    age: u64,
    wheel: f64,
    last_velocity: f64,
    /// DC ブロッカーの (x, y)
    blocker: [(f64, f64); 2],
    spreads: [Spread; 3],
    tables: &'static Wavetables,
    sr: f64,
    /// このブロックで見えている MIDI キューの範囲
    read: u64,
    available: u64,
}

impl Engine {
    fn new(shared: &Shared) -> Self {
        let mut engine = Self {
            slots: std::array::from_fn(|s| Slot {
                voices: std::array::from_fn(|v| Voice::new(std::array::from_fn(|u| {
                    0x9e3779b9u32.wrapping_mul((1 + u + MAX_PAIRS * (v + VOICES * s)) as u32)
                }))),
                target: [0.0; COUNT], base: [0.0; COUNT], ramp_step: [0.0; COUNT], ramp_left: [0; COUNT],
                morph_target: [[0.0; COUNT]; SOURCES], morph: [[0.0; COUNT]; SOURCES],
                sum: [0.0; COUNT], value: [0.0; COUNT], per_voice: 0,
                lfo_phase: 0.0, lfo_cycle: 0, enabled: false, idle: true,
            }),
            channels: [Channel::default(); 16],
            seen_revision: 0, generation: 0, age: 0, wheel: 0.0, last_velocity: 0.0,
            blocker: [(0.0, 0.0); 2],
            spreads: std::array::from_fn(Spread::new),
            tables: wavetable::shared(),
            sr: 44100.0, read: 0, available: 0,
        };
        engine.load_targets(shared);
        engine.slots.iter_mut().for_each(Slot::snap);
        engine
    }

    // MARK: パラメータ

    fn load_target(&mut self, shared: &Shared, s: usize, p: usize) {
        let mut value = shared.parameter(s, p) as f64;
        // 半音モードのノブは半音刻み。Morph と Mod Env は連続のまま足す
        if p == OSC2_PITCH && shared.parameter(s, RATIO_MODE) < 0.5 { value = value.round() }
        self.slots[s].target[p] = normalize(p, value);
    }
    fn load_targets(&mut self, shared: &Shared) {
        for s in 0..SLOTS {
            let on = shared.enabled(s);
            if self.slots[s].enabled && !on {
                for v in &mut self.slots[s].voices { v.release(&mut self.age) }
            }
            self.slots[s].enabled = on;
            for p in 0..COUNT {
                self.load_target(shared, s, p);
                for m in 0..SOURCES { self.slots[s].morph_target[m][p] = shared.morph(s, m, p) as f64 }
            }
        }
    }
    /// ホストの自動化。フォーカス中の Slot だけを動かす
    pub fn parameter_event(&mut self, shared: &Shared, address: u64, value: f32, ramp: u32) {
        if address >= COUNT as u64 || !value.is_finite() { return }
        let (p, s) = (address as usize, shared.focus.load(Relaxed) as usize);
        shared.set_parameter(s, p, value);
        self.load_target(shared, s, p);
        if p == RATIO_MODE { self.load_target(shared, s, OSC2_PITCH) }
        let slot = &mut self.slots[s];
        slot.ramp_left[p] = if INFOS[p].discrete != 0 { 0 } else { ramp };
        if slot.ramp_left[p] > 0 { slot.ramp_step[p] = (slot.target[p] - slot.base[p]) / slot.ramp_left[p] as f64 }
    }

    // MARK: MIDI

    fn all_off(&mut self, kill: bool) {
        for c in &mut self.channels { c.pedal = false }
        for v in self.slots.iter_mut().flat_map(|slot| &mut slot.voices) {
            v.release(&mut self.age);
            if kill { v.killed = true }
        }
    }
    pub fn midi(&mut self, shared: &Shared, status: u8, a: u8, b: u8) {
        let channel = (status & 15) as usize;
        let unit = |x: u8| x as f64 / 127.0;
        match status & 0xf0 {
            0x90 => {
                self.last_velocity = unit(b);
                for (s, slot) in self.slots.iter_mut().enumerate().filter(|(_, slot)| slot.enabled) {
                    self.age += 1;
                    let lfo = (slot.lfo_phase, slot.lfo_cycle);
                    slot.allocate().start(s, channel, a, unit(b), self.age, lfo);
                }
            }
            0x80 => for slot in &mut self.slots {
                let held = self.channels[0].pedal || self.channels[channel].pedal;
                let found = slot.voices.iter_mut().filter(|v| v.down && v.channel == channel && v.note == a)
                    .min_by_key(|v| v.age);
                if let Some(v) = found {
                    if held { v.down = false; v.sustained = true } else { v.release(&mut self.age) }
                }
            },
            0xa0 => for v in self.slots.iter_mut().flat_map(|slot| &mut slot.voices) {
                if v.live() && v.channel == channel && v.note == a { v.poly_pressure = unit(b) }
            },
            0xd0 => self.channels[channel].pressure = unit(a),
            0xe0 => self.channels[channel].bend = ((b as i32 * 128 + a as i32) - 8192) as f64 / 8192.0,
            0xb0 => match a {
                1 | 116 => shared.wheel.store(b as f32 / 127.0),
                64 => {
                    self.channels[channel].pedal = b >= 64;
                    for v in self.slots.iter_mut().flat_map(|slot| &mut slot.voices) {
                        let held = self.channels[0].pedal || self.channels[v.channel].pedal;
                        if v.sustained && !held { v.release(&mut self.age) }
                    }
                }
                120 | 123 => self.all_off(a == 120),
                _ => {}
            },
            _ => {}
        }
    }

    // MARK: 区間

    /// ブロックの頭。1 区間の最大長を返す
    pub fn begin(&mut self, shared: &Shared, sample_time: f64) -> usize {
        self.sr = shared.rate.load();
        let revision = shared.revision.load(Acquire);
        if revision != self.seen_revision {
            self.load_targets(shared);
            self.seen_revision = revision;
        }
        // 個数を世代より先に読む — 並行する取り消しの後のメッセージを、all_off の前に鳴らさない
        self.available = shared.write.load(Acquire);
        let generation = shared.generation.load(Acquire);
        if generation != self.generation {
            self.all_off(false);
            self.generation = generation;
        }
        self.read = shared.read.load(Relaxed);
        // 相対時刻は、先頭に未来の予約が居ても、見えたブロックを基準に固定する
        for i in self.read..self.available {
            // SAFETY: read..available は producer が渡し終えた、render だけのもの
            let m = unsafe { &mut *shared.queue[i as usize % QUEUE].get() };
            if m.relative {
                m.time = event_time(m.time, sample_time) as i64;
                m.relative = false;
            }
        }
        if self.sr > 100000.0 { MAX_CHUNK } else { 16 }
    }
    /// `now` までに届いた MIDI を適用し、次の予約の時刻を返す（無ければ +∞）
    pub fn drain(&mut self, shared: &Shared, now: f64) -> f64 {
        while self.read < self.available {
            // SAFETY: 同上
            let m = unsafe { *shared.queue[self.read as usize % QUEUE].get() };
            if m.generation == self.generation {
                if m.time as f64 > now { return m.time as f64 }
                self.midi(shared, m.status, m.a, m.b);
            }
            self.read += 1;
        }
        f64::INFINITY
    }
    /// 1 区間（最大 `MAX_CHUNK`）を描く
    pub fn chunk(&mut self, shared: &Shared, left: &mut [f64], right: &mut [f64]) {
        left.fill(0.0);
        right.fill(0.0);
        let (n, sr) = (left.len(), self.sr);
        let follow = 1.0 - (-(n as f64) / (0.01 * sr)).exp();
        let pressure_follow = 1.0 - (-(n as f64) / (0.008 * sr)).exp();
        let resting = self.slots.iter().all(|slot| slot.idle);
        approach(&mut self.wheel, shared.wheel.load() as f64, if resting { 1.0 } else { follow });
        let mut sounding = false;
        for slot in &mut self.slots {
            let live = slot.voices.iter().any(Voice::live);
            // 鳴っていない Slot は滑らせない — 最初の 1 音から設定どおりの Attack になる
            if live && slot.idle { slot.snap() }
            slot.idle = !live;
            if live {
                sounding = true;
                slot.update(n, follow, self.wheel);
                let scene = Scene {
                    channels: &self.channels, spreads: &self.spreads, tables: self.tables,
                    sum: &slot.sum, value: &slot.value, morph: &slot.morph, per_voice: slot.per_voice,
                    sr, pressure_follow,
                };
                for v in slot.voices.iter_mut().filter(|v| v.live()) { v.render(&scene, left, right) }
            }
            let hz = if live { slot.value[LFO_RATE] } else { denormalize(LFO_RATE, slot.target[LFO_RATE]) };
            slot.lfo_phase += hz * n as f64 / sr;
            if slot.lfo_phase >= 1.0 {
                slot.lfo_phase = wrap(slot.lfo_phase);
                slot.lfo_cycle = slot.lfo_cycle.wrapping_add(1);
            }
        }
        // 同音の Ring Mod や FM が作る DC を 6Hz で切る
        let pole = (-2.0 * PI * 6.0 / sr).exp();
        for ((x, y), channel) in self.blocker.iter_mut().zip([left, right]) {
            if !sounding && y.abs() < 1e-7 { (*x, *y) = (0.0, 0.0); continue }
            for sample in channel {
                *y = *sample - *x + pole * *y;
                *x = *sample;
                *sample = ceiling(*y);
            }
        }
    }
    /// ブロックの終わり。読んだぶんを producer へ返し、画面用の写しを出す
    pub fn end(&mut self, shared: &Shared) {
        shared.read.store(self.read, Release);
        let (mut aftertouch, mut active) = (0f64, 0);
        for (slot, mirrors) in self.slots.iter().zip(&shared.mirrors) {
            for (v, m) in slot.voices.iter().zip(mirrors) {
                let on = v.down || v.sustained;
                if v.live() {
                    active += 1;
                    if on { aftertouch = aftertouch.max(v.aftertouch) }
                } else if m.envelope.load() == 0.0 && !m.on.load(Relaxed) { continue }
                m.channel.store(v.channel as i32, Relaxed);
                m.note.store(v.note as i32, Relaxed);
                m.on.store(on, Relaxed);
                m.sustained.store(v.sustained, Relaxed);
                m.velocity.store(v.velocity);
                m.aftertouch.store(v.aftertouch);
                m.envelope.store(v.amp.value);
                m.cutoff.store(v.cutoff);
            }
        }
        shared.live_aftertouch.store(aftertouch);
        shared.live_velocity.store(if active > 0 { self.last_velocity } else { 0.0 });
        shared.live_voices.store(active, Relaxed);
    }
}

/// C から見える `LLRed`
pub struct Red {
    pub shared: Shared,
    /// render スレッドだけが触る
    engine: UnsafeCell<Engine>,
}
impl Red {
    pub fn new() -> Box<Self> {
        let shared = Shared::new();
        let engine = UnsafeCell::new(Engine::new(&shared));
        Box::new(Self { shared, engine })
    }
    /// # Safety
    /// render スレッドからだけ呼び、返した参照を呼び出しの外へ持ち出さない
    #[allow(clippy::mut_from_ref)]
    pub unsafe fn engine(&self) -> &mut Engine { unsafe { &mut *self.engine.get() } }
}
