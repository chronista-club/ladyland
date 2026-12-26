//! パラメータの番地・範囲・正規化。`LLRed.h` の enum と同じ順番（番地は保存契約で不変）。

use crate::math::clamp;

pub const SLOTS: usize = 4;
pub const VOICES: usize = 16;
pub const SOURCES: usize = 3;
pub const WHEEL: usize = 0;
pub const AFTERTOUCH: usize = 1;
pub const VELOCITY: usize = 2;

/// `LLRedParameterInfo`
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Info {
    pub minimum: f32,
    pub maximum: f32,
    pub initial: f32,
    pub logarithmic: i32,
    pub discrete: i32,
}

const fn linear(minimum: f32, maximum: f32, initial: f32) -> Info {
    Info { minimum, maximum, initial, logarithmic: 0, discrete: 0 }
}
const fn log(minimum: f32, maximum: f32, initial: f32) -> Info {
    Info { minimum, maximum, initial, logarithmic: 1, discrete: 0 }
}
const fn steps(minimum: f32, maximum: f32, initial: f32) -> Info {
    Info { minimum, maximum, initial, logarithmic: 0, discrete: 1 }
}

macro_rules! parameters {
    ($($name:ident = $info:expr,)*) => {
        #[allow(non_camel_case_types, clippy::upper_case_acronyms)]
        #[repr(usize)]
        enum Address { $($name,)* COUNT }
        $(pub const $name: usize = Address::$name as usize;)*
        pub const COUNT: usize = Address::COUNT as usize;
        pub static INFOS: [Info; COUNT] = [$($info,)*];
    };
}

parameters! {
    CUTOFF = log(35.0, 18500.0, 2200.0),
    RESONANCE = linear(0.0, 0.96, 0.2),
    FILTER_ENV_AMT = linear(-1.0, 1.0, 0.3),
    FM_AMOUNT = linear(0.0, 1.0, 0.0),
    OSC2_PITCH = linear(-24.0, 24.0, 0.0),
    MOD_AMOUNT = linear(-1.0, 1.0, 0.0),
    BITE95 = linear(0.0, 1.0, 0.15),
    F_DECAY = log(0.008, 4.0, 0.35),
    OSC1_WAVE = steps(0.0, 4.0, 0.0),
    OSC1_PW = linear(0.06, 0.94, 0.5),
    OSC2_WAVE = steps(0.0, 5.0, 0.0),
    RATIO_MODE = steps(0.0, 1.0, 0.0),
    OSC2_FINE = linear(-50.0, 50.0, 6.0),
    OSC2_KBD_TRACK = steps(0.0, 1.0, 1.0),
    OSC_MIX = linear(0.0, 1.0, 0.5),
    HARD_SYNC = steps(0.0, 1.0, 0.0),
    RING_MOD = steps(0.0, 1.0, 0.0),
    UNISON = steps(0.0, 2.0, 0.0),
    MOD_ATTACK = log(0.0005, 1.5, 0.0005),
    MOD_DECAY = log(0.005, 2.5, 0.25),
    MOD_DEST = steps(0.0, 2.0, 0.0),
    LFO_WAVE = steps(0.0, 3.0, 0.0),
    LFO_RATE = log(0.15, 22.0, 5.0),
    LFO_AMOUNT = linear(0.0, 1.0, 0.0),
    LFO_DEST = steps(0.0, 3.0, 0.0),
    FILTER_MODE = steps(0.0, 4.0, 1.0),
    KEY_TRACK = linear(0.0, 1.0, 0.4),
    VEL_TO_FILTER = steps(0.0, 1.0, 0.0),
    DISTORTION = linear(0.0, 1.0, 0.0),
    F_ATTACK = log(0.0005, 3.0, 0.001),
    F_SUSTAIN = linear(0.0, 1.0, 0.4),
    F_RELEASE = log(0.008, 5.0, 0.25),
    A_ATTACK = log(0.0005, 3.0, 0.002),
    A_DECAY = log(0.008, 4.0, 0.4),
    A_SUSTAIN = linear(0.0, 1.0, 0.8),
    A_RELEASE = log(0.008, 5.0, 0.2),
    SLOT_OCTAVE = steps(-2.0, 2.0, 0.0),
    SLOT_PAN = linear(-1.0, 1.0, 0.0),
    SLOT_LEVEL = linear(0.0, 1.0, 0.8),
    WT_TABLE = steps(0.0, 7.0, 0.0),
    WT_POS = linear(0.0, 1.0, 0.5),
}
const _: () = assert!(COUNT == 41 && COUNT <= 64, "Morph マスクは 64bit");

pub fn normalize(p: usize, value: f64) -> f64 {
    let i = &INFOS[p];
    let (lo, hi) = (i.minimum as f64, i.maximum as f64);
    let value = clamp(value, lo, hi);
    if i.logarithmic != 0 { (value / lo).ln() / (hi / lo).ln() } else { (value - lo) / (hi - lo) }
}
pub fn denormalize(p: usize, n: f64) -> f64 {
    let i = &INFOS[p];
    let (lo, hi) = (i.minimum as f64, i.maximum as f64);
    let n = clamp(n, 0.0, 1.0);
    if i.logarithmic != 0 { lo * (n * (hi / lo).ln()).exp() } else { lo + n * (hi - lo) }
}

const RATIOS: [f64; 15] = [0.5, 0.75, 1.0, 1.5, 2.0, 2.5, 3.0, 3.5, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 12.0];
/// osc2Pitch の物理値が Ratio モードで指す倍率
pub fn ratio(osc2_pitch: f64) -> f64 {
    RATIOS[(clamp((osc2_pitch + 24.0) / 48.0, 0.0, 1.0) * (RATIOS.len() - 1) as f64).round() as usize]
}
