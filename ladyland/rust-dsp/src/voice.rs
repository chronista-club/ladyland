//! 1 ボイス — オシレーター・EG・フィルターと、その制御値。

use crate::math::*;
use crate::params::*;
use crate::wavetable::{Bank, Mip, Wavetables};
use std::f64::consts::{PI, SQRT_2};

pub const MAX_CHUNK: usize = 32;
pub const MAX_PAIRS: usize = 4;
/// 全体の基準音量。ファクトリープリセットの 3 和音が -6 〜 -3 dBFS に乗る値（テストで固定）
const MASTER_GAIN: f64 = 0.30;
/// 段差は OSC 段の遅れ（1）とフィルターの立ち上がりのぶん遅れて出る。その間は前の出力に揃える
pub const BRIDGE_SAMPLES: u32 = 4;

#[derive(Clone, Copy, PartialEq, Debug)]
enum Wave { Saw, Pulse, Triangle, Sine, Noise, Table }

impl Wave {
    fn osc1(choice: i32) -> Self {
        match choice { 0 => Self::Saw, 1 => Self::Pulse, 2 => Self::Triangle, 3 => Self::Sine, _ => Self::Table }
    }
    fn osc2(choice: i32) -> Self { if choice == 4 { Self::Noise } else { Self::osc1(choice) } }

    /// 角を丸めない波形（Hard Sync の段差の高さを測るのにも使う）。Wavetable は段の中で帯域制限済み
    #[inline(always)]
    fn naive(self, p: f64, slope: f64, width: f64, table: Bank, position: f64) -> f64 {
        match self {
            Self::Saw => 2.0 * p - 1.0,
            Self::Pulse => (if p < width { 1.0 } else { -1.0 }) - (2.0 * width - 1.0),
            Self::Triangle => 1.0 - 4.0 * (p - 0.5).abs(),
            Self::Table => table.read(p, position, Mip::new(slope)),
            _ => sine(p),
        }
    }
    /// `round` = PolyBLEP の効き（1 = クリーン、DAC Bite で下げる）
    #[inline(always)]
    fn at(self, p: f64, slope: f64, width: f64, round: f64, table: Bank, position: f64) -> f64 {
        let x = self.naive(p, slope, width, table, position);
        match self {
            Self::Saw => x - round * blep(p, slope),
            Self::Pulse => x + round * (blep(p, slope) - blep(wrap(p - width), slope)),
            Self::Triangle => x + round * 8.0 * slope * (blamp(p, slope) - blamp(wrap(p + 0.5), slope)),
            _ => x,
        }
    }
}

/// Unison の組ごとのデチューン・定位
pub struct Spread {
    detune: [f64; MAX_PAIRS],
    left: [f64; MAX_PAIRS],
    right: [f64; MAX_PAIRS],
}
impl Spread {
    /// `row` = Unison の選択肢（組の数は `1 << row`）
    pub fn new(row: usize) -> Self {
        const CENTS: [[f64; MAX_PAIRS]; 3] = [[0.0; 4], [-7.0, 7.0, 0.0, 0.0], [-12.0, -4.0, 5.0, 11.0]];
        const PANS: [[f64; MAX_PAIRS]; 3] = [[0.0; 4], [-0.75, 0.75, 0.0, 0.0], [-0.85, 0.45, -0.45, 0.85]];
        let gain = SQRT_2 / ((1 << row) as f64).sqrt();
        let angle = |u: usize| (PANS[row][u] + 1.0) * PI / 4.0;
        Self {
            detune: std::array::from_fn(|u| (CENTS[row][u] / 1200.0).exp2()),
            left: std::array::from_fn(|u| gain * angle(u).cos()),
            right: std::array::from_fn(|u| gain * angle(u).sin()),
        }
    }
}
const START_PHASE: [f64; MAX_PAIRS] = [0.5, 0.87, 0.21, 0.68];

#[derive(Clone, Copy)]
pub struct Pair { phase1: f64, phase2: f64, noise: f64, pending: f64, last_pm: f64, random: u32 }

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Stage { Off, Attack, Decay, Release }

#[derive(Clone, Copy)]
pub struct Envelope { pub value: f64, pub stage: Stage }
impl Envelope {
    const OFF: Self = Self { value: 0.0, stage: Stage::Off };
    /// n サンプルを閉形式で進める（制御レートの EG 用）
    fn advance(&mut self, mut n: f64, sr: f64, a: f64, d: f64, s: f64, r: f64) {
        if self.stage == Stage::Attack {
            let span = a * sr;
            let left = (1.0 - self.value) * span;
            if n < left { self.value += n / span; return }
            n -= left;
            *self = Self { value: 1.0, stage: Stage::Decay };
        }
        match self.stage {
            Stage::Decay => self.value = s + (self.value - s) * (-5.0 * n / (d * sr)).exp(),
            Stage::Release => self.value *= (-6.9 * n / (r * sr)).exp(),
            _ => {}
        }
    }
}

/// 区間の端で計算し、間を直線で繋ぐ値
#[derive(Clone, Copy, Default)]
struct Controls {
    dt1: f64, dt2: f64, width: f64, position: f64, fm: f64, mix: f64, bite: f64,
    g: f64, k: f64, drive: f64, makeup: f64, left: f64, right: f64, gain1: f64, gain2: f64,
}
impl Controls {
    fn step(&self, to: &Self, n: usize) -> Self {
        let d = |a: f64, b: f64| (b - a) / n as f64;
        Self {
            dt1: d(self.dt1, to.dt1), dt2: d(self.dt2, to.dt2), width: d(self.width, to.width),
            position: d(self.position, to.position), fm: d(self.fm, to.fm), mix: d(self.mix, to.mix),
            bite: d(self.bite, to.bite), g: d(self.g, to.g), k: d(self.k, to.k), drive: d(self.drive, to.drive),
            makeup: d(self.makeup, to.makeup), left: d(self.left, to.left), right: d(self.right, to.right),
            gain1: d(self.gain1, to.gain1), gain2: d(self.gain2, to.gain2),
        }
    }
}

#[derive(Clone, Copy, Default)]
struct Filter { a1: f64, a2: f64, b1: f64, b2: f64 }
impl Filter {
    #[inline(always)]
    fn step(&mut self, mode: i32, x: f64, g: f64, k: f64) -> f64 {
        let a1 = 1.0 / (1.0 + g * (g + k));
        let a2 = g * a1;
        let a3 = g * a2;
        let v3 = x - self.a2;
        let v1 = a1 * self.a1 + a2 * v3;
        let v2 = self.a2 + a2 * self.a1 + a3 * v3;
        self.a1 = 2.0 * v1 - self.a1;
        self.a2 = 2.0 * v2 - self.a2;
        match mode {
            1 => {
                // 24dB: 山は 1 段目だけに持たせ、2 段目は平ら（二重の山で暴れない）
                let b1 = 1.0 / (1.0 + g * (g + 1.5));
                let b2 = g * b1;
                let b3 = g * b2;
                let w3 = v2 - self.b2;
                let w1 = b1 * self.b1 + b2 * w3;
                let w2 = self.b2 + b2 * self.b1 + b3 * w3;
                self.b1 = 2.0 * w1 - self.b1;
                self.b2 = 2.0 * w2 - self.b2;
                w2
            }
            2 => v1 * k.sqrt(),
            3 => x - k * v1 - v2,
            4 => x - k * v1,
            _ => v2,
        }
    }
}

#[derive(Clone, Copy, Default)]
pub struct Channel { pub bend: f64, pub pressure: f64, pub pedal: bool }

#[derive(Clone, Copy)]
pub struct Voice {
    pub channel: usize,
    pub note: u8,
    pub down: bool,
    pub sustained: bool,
    pub killed: bool,
    fresh: bool,
    /// 残り何サンプル、前の出力に揃えて段差を残差へ逃がすか
    bridge: u32,
    pub age: u64,
    pub released: u64,
    /// 波形・種別・Unison の組。変わったら段差を橋渡しする
    wiring: Option<[i32; 9]>,
    pub velocity: f64,
    pub poly_pressure: f64,
    pub aftertouch: f64,
    pairs: [Pair; MAX_PAIRS],
    pub amp: Envelope,
    filter: Envelope,
    modulation: Envelope,
    lfo_phase: f64,
    lfo_cycle: u32,
    controls: Controls,
    svf: [Filter; 2],
    hold: [f64; 2],
    hold_phase: f64,
    last: [f64; 2],
    residual: [f64; 2],
    pub cutoff: f64,
}

/// ボイスが 1 区間を描くのに Slot と楽器から借りるもの
pub struct Scene<'a> {
    pub channels: &'a [Channel; 16],
    pub spreads: &'a [Spread; 3],
    pub tables: &'a Wavetables,
    /// Wheel まで足した正規化値と、その物理値
    pub sum: &'a [f64; COUNT],
    pub value: &'a [f64; COUNT],
    pub morph: &'a [[f64; COUNT]; SOURCES],
    /// AT / Velocity の Morph を持つパラメータ
    pub per_voice: u64,
    pub sr: f64,
    pub pressure_follow: f64,
}

#[inline(always)]
fn choice(p: &[f64; COUNT], address: usize) -> i32 { p[address].round() as i32 }

fn lfo(wave: i32, p: f64, cycle: u32) -> f64 {
    match wave {
        0 => 1.0 - 4.0 * (p - 0.5).abs(),
        1 => 1.0 - 2.0 * p,
        2 => if p < 0.5 { 1.0 } else { -1.0 },
        _ => hashed(cycle),
    }
}

impl Voice {
    pub fn new(seeds: [u32; MAX_PAIRS]) -> Self {
        Self {
            channel: 0, note: 0, down: false, sustained: false, killed: false, fresh: false, bridge: 0,
            age: 0, released: 0, wiring: None, velocity: 0.0, poly_pressure: 0.0, aftertouch: 0.0,
            pairs: seeds.map(|random| Pair { phase1: 0.5, phase2: 0.75, noise: 0.0, pending: 0.0, last_pm: 0.0, random }),
            amp: Envelope::OFF, filter: Envelope::OFF, modulation: Envelope::OFF, lfo_phase: 0.0, lfo_cycle: 0,
            controls: Controls::default(), svf: [Filter::default(); 2], hold: [0.0; 2], hold_phase: 1.0,
            last: [0.0; 2], residual: [0.0; 2], cutoff: 0.0,
        }
    }
    pub fn live(&self) -> bool { self.amp.stage != Stage::Off }

    pub fn start(&mut self, slot: usize, channel: usize, note: u8, velocity: f64, age: u64, lfo: (f64, u32)) {
        if self.live() {
            // 位相とフィルターはそのまま、段差は残差で橋渡し
            self.bridge = BRIDGE_SAMPLES;
        } else {
            self.fresh = true;
            self.bridge = 0;
            self.wiring = None;
            self.amp.value = 0.0;
            self.filter.value = 0.0;
            self.svf = [Filter::default(); 2];
            self.hold_phase = 1.0;
            self.last = [0.0; 2];
            self.residual = [0.0; 2];
            for (pair, start) in self.pairs.iter_mut().zip(START_PHASE) {
                let phase = start + slot as f64 * 0.19;
                *pair = Pair { phase1: wrap(phase), phase2: wrap(phase + 0.27), noise: 0.0, pending: 0.0, last_pm: 0.0, random: pair.random };
            }
        }
        (self.channel, self.note, self.velocity, self.age) = (channel, note, velocity, age);
        (self.lfo_phase, self.lfo_cycle) = lfo;
        self.poly_pressure = 0.0;
        self.down = true;
        self.sustained = false;
        self.killed = false;
        self.amp.stage = Stage::Attack;
        self.filter.stage = Stage::Attack;
        self.modulation = Envelope { value: 0.0, stage: Stage::Attack };
    }
    pub fn release(&mut self, age: &mut u64) {
        self.down = false;
        self.sustained = false;
        if self.live() && self.amp.stage != Stage::Release {
            self.amp.stage = Stage::Release;
            self.filter.stage = Stage::Release;
            *age += 1;
            self.released = *age;
        }
    }

    /// 現在の EG / LFO / Morph から区間の端の値を作る
    fn aim(&mut self, scene: &Scene, p: &[f64; COUNT]) -> Controls {
        let (sr, channels) = (scene.sr, scene.channels);
        let bend = (channels[self.channel].bend + if self.channel != 0 { channels[0].bend } else { 0.0 }) * 2.0;
        let sway = lfo(choice(p, LFO_WAVE), self.lfo_phase, self.lfo_cycle) * p[LFO_AMOUNT];
        let kick = self.modulation.value * p[MOD_AMOUNT];
        let to_lfo = |dest: i32| if choice(p, LFO_DEST) == dest { sway } else { 0.0 };
        let to_mod = |dest: i32| if choice(p, MOD_DEST) == dest { kick } else { 0.0 };
        let played = self.note as f64 + 12.0 * choice(p, SLOT_OCTAVE) as f64;
        let note = played + bend + to_lfo(0) * 1.5;
        let f1 = 440.0 * ((note - 69.0) / 12.0).exp2();

        let noise = Wave::osc2(choice(p, OSC2_WAVE)) == Wave::Noise;
        let mut f2 = if choice(p, OSC2_KBD_TRACK) != 0 { f1 } else { 261.6255653 };
        let mut semis = if noise { 0.0 } else { p[OSC2_FINE] / 100.0 } + to_mod(0) * 36.0;
        if choice(p, RATIO_MODE) != 0 { f2 *= ratio(p[OSC2_PITCH]) } else { semis += p[OSC2_PITCH] }
        f2 *= (semis / 12.0).exp2();
        // Nyquist に届くオシレーターは折り返さず消す
        let audible = |f: f64| clamp((0.48 - f / sr) / 0.08, 0.0, 1.0);

        let octaves = p[FILTER_ENV_AMT] * 6.5 * self.filter.value
            * if choice(p, VEL_TO_FILTER) != 0 { self.velocity } else { 1.0 }
            + p[KEY_TRACK] * (played - 60.0) / 12.0 + to_lfo(1) * 3.0;
        self.cutoff = clamp(p[CUTOFF] * octaves.exp2(), 20.0, (0.42 * sr).min(20000.0));
        let drive = 1.0 + p[DISTORTION] * 6.5;
        let gain = MASTER_GAIN * (0.2 + 0.8 * self.velocity) * p[SLOT_LEVEL] * p[SLOT_LEVEL] * SQRT_2;
        let (right, left) = ((p[SLOT_PAN] + 1.0) * PI / 4.0).sin_cos();
        Controls {
            dt1: clamp(f1 / sr, 1e-7, 0.45),
            dt2: clamp(f2 / sr, 1e-7, 0.45),
            gain1: audible(f1),
            gain2: if noise { 1.0 } else { audible(f2) },
            width: clamp(p[OSC1_PW] + (to_mod(2) + to_lfo(2)) * 0.44, 0.06, 0.94),
            // PW 行きは Wavetable の位置も動かす。Mod Env は 1 本で全フレームを掃ける
            position: clamp(p[WT_POS] + to_mod(2) + to_lfo(2) * 0.5, 0.0, 1.0),
            fm: clamp(p[FM_AMOUNT] + to_mod(1) + to_lfo(3), 0.0, 1.5),
            mix: p[OSC_MIX],
            bite: p[BITE95],
            g: (PI * self.cutoff / sr).tan(),
            k: 2.0 * (1.0 - p[RESONANCE]),
            drive,
            makeup: 1.0 / soft_tanh(drive),
            left: gain * left,
            right: gain * right,
        }
    }

    /// `left` / `right` に n サンプル足す
    pub fn render(&mut self, scene: &Scene, mix_l: &mut [f64], mix_r: &mut [f64]) {
        let n = mix_l.len();
        let sr = scene.sr;
        let pressure = scene.channels[0].pressure.max(scene.channels[self.channel].pressure).max(self.poly_pressure);
        if self.fresh { self.aftertouch = pressure } else { approach(&mut self.aftertouch, pressure, scene.pressure_follow) }

        let mut p = *scene.value;
        let mut bits = scene.per_voice;
        while bits != 0 {
            let i = bits.trailing_zeros() as usize;
            bits &= bits - 1;
            p[i] = denormalize(i, scene.sum[i] + scene.morph[AFTERTOUCH][i] * self.aftertouch
                                               + scene.morph[VELOCITY][i] * self.velocity);
        }
        let p = &p;
        if self.fresh { self.controls = self.aim(scene, p) } // 頭の区間は EG = 0 の値から始める
        self.fresh = false;

        self.filter.advance(n as f64, sr, p[F_ATTACK], p[F_DECAY], p[F_SUSTAIN], p[F_RELEASE]);
        self.modulation.advance(n as f64, sr, p[MOD_ATTACK], p[MOD_DECAY], 0.0, 1.0);
        self.lfo_phase += p[LFO_RATE] * n as f64 / sr;
        if self.lfo_phase >= 1.0 {
            self.lfo_phase = wrap(self.lfo_phase);
            self.lfo_cycle = self.lfo_cycle.wrapping_add(1);
        }
        let now = self.controls;
        let next = self.aim(scene, p);
        let step = now.step(&next, n);

        let (wave1, wave2) = (Wave::osc1(choice(p, OSC1_WAVE)), Wave::osc2(choice(p, OSC2_WAVE)));
        let (mode, unison) = (choice(p, FILTER_MODE), choice(p, UNISON));
        // 使っていない Wavetable の差し替えでは橋を架けない
        let table = if wave1 == Wave::Table || wave2 == Wave::Table { choice(p, WT_TABLE) } else { 0 };
        let wiring = Some([choice(p, OSC1_WAVE), choice(p, OSC2_WAVE), mode, unison, choice(p, HARD_SYNC),
                           choice(p, RING_MOD), choice(p, RATIO_MODE), choice(p, OSC2_KBD_TRACK), table]);
        if wiring != self.wiring {
            if self.wiring.is_some() { self.bridge = BRIDGE_SAMPLES }
            self.wiring = wiring;
        }
        let (mut color, mut color_gain) = (0.0, 0.0);
        if wave2 == Wave::Noise {
            color = 1.0 - (-2.0 * PI * 120.0 * ((p[OSC2_FINE] + 50.0) / 100.0 * 7.2).exp2() / sr).exp();
            color_gain = 0.5 * (3.0 * (2.0 - color) / color).sqrt(); // 色を変えても音量を保つ
        }
        let (mut left, mut right) = ([0.0; MAX_CHUNK], [0.0; MAX_CHUNK]);
        let (left, right) = (&mut left[..n], &mut right[..n]);
        let spread = &scene.spreads[unison as usize];
        let patch = Patch {
            wave1, wave2, sync: choice(p, HARD_SYNC) != 0, ring: choice(p, RING_MOD) != 0,
            table: scene.tables.bank(table as usize), color, color_gain,
        };
        for (u, pair) in self.pairs.iter_mut().take(1 << unison).enumerate() {
            pair.render(&patch, &now, &step, (spread.detune[u], spread.left[u], spread.right[u]), left, right);
        }
        self.crush(&now, &step, &next, sr, left, right);

        let release_time = if self.killed { 0.006 } else { p[A_RELEASE] };
        let rise = 1.0 / (p[A_ATTACK] * sr);
        let fall = if self.amp.stage == Stage::Release { (-6.9 / (release_time * sr)).exp() }
                   else { (-5.0 / (p[A_DECAY] * sr)).exp() };
        let fade = (-1.0 / (0.005 * sr)).exp();
        let stereo = unison != 0;
        let mut c = now;
        for (l_out, r_out) in left.iter_mut().zip(right.iter_mut()) {
            c.g += step.g;
            c.k += step.k;
            c.drive += step.drive;
            c.makeup += step.makeup;
            c.left += step.left;
            c.right += step.right;
            match self.amp.stage {
                Stage::Attack => {
                    self.amp.value += rise;
                    if self.amp.value >= 1.0 { self.amp = Envelope { value: 1.0, stage: Stage::Decay } }
                }
                Stage::Decay => self.amp.value = p[A_SUSTAIN] + (self.amp.value - p[A_SUSTAIN]) * fall,
                _ => self.amp.value *= fall,
            }
            let l = soft_tanh(self.svf[0].step(mode, *l_out, c.g, c.k) * c.drive) * c.makeup;
            let r = if stereo { soft_tanh(self.svf[1].step(mode, *r_out, c.g, c.k) * c.drive) * c.makeup } else { l };
            let mut out = [l * self.amp.value * c.left, r * self.amp.value * c.right];
            if self.bridge > 0 {
                self.residual = [self.last[0] - out[0], self.last[1] - out[1]];
                self.bridge -= 1;
            }
            for (y, residual) in out.iter_mut().zip(&mut self.residual) {
                *y += *residual;
                *residual *= fade;
            }
            self.last = out;
            [*l_out, *r_out] = out;
        }
        if !stereo { self.svf[1] = self.svf[0] } // 押したまま Unison を入れても右が跳ねない
        self.controls = next;
        let [a, b] = &self.svf;
        if !(self.last[0] + self.last[1] + a.a1 + a.a2 + b.a1 + b.a2).is_finite() {
            // 壊れたボイスだけを捨てる。乱数の種は残す（0 だと noise が止まる）
            *self = Self::new(self.pairs.map(|pair| pair.random));
            return;
        }
        for i in 0..n {
            mix_l[i] += left[i];
            mix_r[i] += right[i];
        }
        if self.amp.stage == Stage::Release && self.amp.value < 1e-5
            && self.residual[0].abs() + self.residual[1].abs() < 1e-6 {
            (self.amp, self.filter, self.modulation) = (Envelope::OFF, Envelope::OFF, Envelope::OFF);
        }
    }

    /// DAC Bite: 約 28kHz のサンプルホールド + 粗い固定小数点。レート比で刻むので高レートでも同じ帯域
    fn crush(&mut self, now: &Controls, step: &Controls, next: &Controls, sr: f64, left: &mut [f64], right: &mut [f64]) {
        if now.bite <= 0.0 && next.bite <= 0.0 { self.hold_phase = 1.0; return }
        let hop = (28000.0 / sr).min(1.0);
        let levels = (10.0 - 4.0 * next.bite).exp2();
        let mut bite = now.bite;
        for (l, r) in left.iter_mut().zip(right) {
            self.hold_phase += hop;
            bite += step.bite;
            if self.hold_phase >= 1.0 {
                self.hold_phase -= self.hold_phase.floor();
                self.hold = [(*l * levels).round() / levels, (*r * levels).round() / levels];
            }
            *l += (self.hold[0] - *l) * bite;
            *r += (self.hold[1] - *r) * bite;
        }
    }
}

/// 1 区間のあいだ変わらないオシレーターの組み方
struct Patch<'a> {
    wave1: Wave, wave2: Wave, sync: bool, ring: bool,
    table: Bank<'a>, color: f64, color_gain: f64,
}

impl Pair {
    /// オシレーター 1 組ぶんを L/R に足す
    fn render(&mut self, patch: &Patch, from: &Controls, step: &Controls, (detune, gain_l, gain_r): (f64, f64, f64),
              left: &mut [f64], right: &mut [f64]) {
        let &Patch { wave1, wave2, sync, ring, table, color, color_gain } = patch;
        let (mut dt1, mut dt2) = (from.dt1 * detune, from.dt2 * detune);
        let (dt1_step, dt2_step) = (step.dt1 * detune, step.dt2 * detune);
        let mut round = 1.0 - 0.85 * from.bite;
        let mut c = *from;
        for (l_out, r_out) in left.iter_mut().zip(right) {
            dt1 += dt1_step;
            dt2 += dt2_step;
            c.width += step.width;
            c.position += step.position;
            c.fm += step.fm;
            c.mix += step.mix;
            round -= 0.85 * step.bite;
            c.gain1 += step.gain1;
            c.gain2 += step.gain2;
            let (inc1, inc2) = (dt1.min(0.45), dt2.min(0.45));
            let mut before = 0.0; // 1 つ前のサンプルへ戻す Sync の丸め
            self.phase1 += inc1;
            let wrapped = self.phase1 >= 1.0;
            if wrapped { self.phase1 -= 1.0 }
            let o2 = if wave2 == Wave::Noise {
                self.random ^= self.random << 13;
                self.random ^= self.random >> 17;
                self.random ^= self.random << 5;
                self.noise += (self.random as f64 / 2147483647.5 - 1.0 - self.noise) * color;
                clamp(self.noise * color_gain, -1.6, 1.6)
            } else if sync && wrapped {
                // OSC 1 が回った瞬間（x サンプル前）に OSC 2 を頭へ戻す。
                // 段差の高さを測り、前後 2 サンプルの PolyBLEP で丸める
                let x = self.phase1 / inc1;
                let naive = |p: f64| wave2.naive(p, inc2, 0.5, table, c.position);
                let jump = (naive(0.0) - naive(wrap(self.phase2 + inc2 * (1.0 - x)))) * 0.5 * round;
                self.phase2 = x * inc2;
                before = jump * x * x * c.gain2;
                (naive(self.phase2) - jump * (1.0 - x) * (1.0 - x)) * c.gain2
            } else {
                self.phase2 += inc2;
                if self.phase2 >= 1.0 { self.phase2 -= 1.0 }
                wave2.at(self.phase2, inc2, 0.5, round, table, c.position) * c.gain2
            };
            let (mut p1, mut slope) = (self.phase1, inc1);
            if c.fm > 0.0 {
                // 変調で速くなった位相の幅で丸める（FM の折り返しを抑える。Wavetable はそのぶん上の段を読む）
                let pm = o2 * c.fm * 0.45;
                p1 = wrap(p1 + pm);
                slope = clamp((inc1 + pm - self.last_pm).abs(), inc1, 0.45);
                self.last_pm = pm;
            } else { self.last_pm = 0.0 }
            let o1 = wave1.at(p1, slope, c.width, round, table, c.position) * c.gain1;
            let (mut out, mut weight) = (o1 * (1.0 - c.mix) + o2 * c.mix, c.mix);
            if ring {
                out = 0.3 * out + 0.9 * o1 * o2;
                weight *= 0.3;
            }
            let ready = self.pending + before * weight;
            self.pending = out;
            *l_out += ready * gain_l;
            *r_out += ready * gain_r;
        }
    }
}
