//! 自前スペクトルの Wavetable。倍音の振幅と位相を数式で書き、逆 FFT で単周期波形にする。
//! 外部の波形・ROM・PCM は使わない。
//!
//! 8 バンク × 32 フレーム × 10 段のミップマップをプロセスで 1 回だけ作り、全ボイスで共有する。
//! 段 k は倍音を 512 >> k 本しか持たないので、その段の上限まで速く読んでも折り返さない。
//! RT 側は読むだけ（確保・ロックなし）。

use std::f64::consts::PI;
use std::sync::OnceLock;

pub const BANKS: usize = 8;
pub const FRAMES: usize = 32;
const LEVELS: usize = 10;
const HARMONICS: usize = 512;
/// 段ごとの 1 周期の長さ。最低でも最高次倍音の 4 倍で標本化する
const LENGTHS: [usize; LEVELS] = [2048, 2048, 1024, 1024, 512, 512, 512, 512, 512, 512];
/// Hermite が前 1・後 2 サンプルを読むので、折り返しの判定をなくす番人を足しておく
const GUARD: usize = 3;
const OFFSETS: [usize; LEVELS + 1] = {
    let mut offsets = [0; LEVELS + 1];
    let mut k = 0;
    while k < LEVELS {
        offsets[k + 1] = offsets[k] + LENGTHS[k] + GUARD;
        k += 1;
    }
    offsets
};
const FRAME_SIZE: usize = OFFSETS[LEVELS];
const BANK_SIZE: usize = FRAME_SIZE * FRAMES;

pub struct Wavetables(Vec<f32>);

/// 初回だけ作る。RT からは呼ばない（核が参照を持つ）
pub fn shared() -> &'static Wavetables {
    static TABLES: OnceLock<Wavetables> = OnceLock::new();
    TABLES.get_or_init(Wavetables::generate)
}

/// 1 バンクの読み口
#[derive(Clone, Copy)]
pub struct Bank<'a>(&'a [f32; BANK_SIZE]);

/// 位相の増分から選んだ段と、次の段への混ぜ具合
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Mip { level: usize, fade: f64 }

impl Mip {
    /// 段 k は `dt <= 2^k / 1024` まで折り返さない。上限の手前 15% で次の段へ渡す。
    /// log2 の代わりに浮動小数点の指数部を読む
    #[inline(always)]
    pub fn new(dt: f64) -> Self {
        let bits = (dt * (2 * HARMONICS) as f64).to_bits();
        let exponent = ((bits >> 52) & 0x7ff) as i64 - 1023;
        let level = exponent + 1;
        if level < 0 { return Self { level: 0, fade: 0.0 } }
        if level >= LEVELS as i64 - 1 { return Self { level: LEVELS - 1, fade: 0.0 } }
        let mantissa = f64::from_bits(bits & 0x000f_ffff_ffff_ffff | 0x3ff0_0000_0000_0000);
        Self { level: level as usize, fade: ((mantissa - 1.7) / 0.3).max(0.0) }
    }
}

impl Wavetables {
    #[inline(always)]
    pub fn bank(&self, bank: usize) -> Bank<'_> {
        let start = bank.min(BANKS - 1) * BANK_SIZE;
        Bank(self.0[start..start + BANK_SIZE].try_into().unwrap())
    }

    fn generate() -> Self {
        let mut data = vec![0f32; BANK_SIZE * BANKS];
        for (index, frame) in data.chunks_exact_mut(FRAME_SIZE).enumerate() {
            write_frame(frame, &spectrum(index / FRAMES, (index % FRAMES) as f64 / (FRAMES - 1) as f64));
        }
        Self(data)
    }
}

impl Bank<'_> {
    /// 位相 0..1、位置 0..1 を読む
    #[inline(always)]
    pub fn read(self, phase: f64, position: f64, mip: Mip) -> f64 {
        let place = position * (FRAMES - 1) as f64;
        // f64 → usize は飽和変換なので負や NaN は 0 になる
        let frame = (place as usize).min(FRAMES - 2);
        let blend = (place - frame as f64) as f32;
        let near = self.level(phase, frame, blend, mip.level);
        if mip.fade == 0.0 { return near }
        near + (self.level(phase, frame, blend, mip.level + 1) - near) * mip.fade
    }
    #[inline(always)]
    fn level(self, phase: f64, frame: usize, blend: f32, level: usize) -> f64 {
        let length = LENGTHS[level];
        let x = phase * length as f64;
        let i = (x as usize).min(length - 1);
        let t = (x - i as f64) as f32;
        let at = frame * FRAME_SIZE + OFFSETS[level] + i;
        let a: &[f32; 4] = self.0[at..at + 4].try_into().unwrap();
        let b: &[f32; 4] = self.0[at + FRAME_SIZE..at + FRAME_SIZE + 4].try_into().unwrap();
        let y: [f32; 4] = std::array::from_fn(|n| a[n] + (b[n] - a[n]) * blend);
        // Catmull-Rom
        let c1 = 0.5 * (y[2] - y[0]);
        let c2 = y[0] - 2.5 * y[1] + 2.0 * y[2] - 0.5 * y[3];
        let c3 = 0.5 * (y[3] - y[0]) + 1.5 * (y[1] - y[2]);
        (((c3 * t + c2) * t + c1) * t + y[1]) as f64
    }
}

/// 倍音 1 本の (sin 成分, cos 成分)。添字 = 次数 - 1
type Spectrum = [(f64, f64); HARMONICS];

fn write_frame(frame: &mut [f32], spectrum: &Spectrum) {
    let mut peak = 1e-9f32;
    for level in 0..LEVELS {
        let (length, limit) = (LENGTHS[level], HARMONICS >> level);
        let mut re = vec![0.0; length];
        let mut im = vec![0.0; length];
        // DC（0 番）は 0 のまま。実信号なので負の周波数に共役を置く
        for n in 1..=limit {
            let (s, c) = spectrum[n - 1];
            let w = 0.5 * sigma(n, limit);
            re[n] = c * w;
            im[n] = -s * w;
            re[length - n] = c * w;
            im[length - n] = s * w;
        }
        inverse_fft(&mut re, &mut im);
        let out = &mut frame[OFFSETS[level]..OFFSETS[level + 1]];
        for (i, y) in out.iter_mut().enumerate() {
            *y = re[(i + length - 1) % length] as f32;
            peak = peak.max(y.abs());
        }
    }
    // 段を渡るときに音量が動かないよう、フレーム全体を 1 つの倍率で揃える
    for y in frame.iter_mut() { *y /= peak }
}

/// 打ち切りの上半分だけに掛ける Lanczos σ（Gibbs のリンギングを消す）。基音は痩せさせない
fn sigma(n: usize, limit: usize) -> f64 {
    let half = limit / 2;
    if n <= half.max(1) { return 1.0 }
    let x = PI * (n - half) as f64 / (limit - half + 1) as f64;
    x.sin() / x
}

/// Radix-2 の逆 FFT（係数の 1/N は掛けない）。長さは 2 の冪
fn inverse_fft(re: &mut [f64], im: &mut [f64]) {
    let n = re.len();
    let shift = usize::BITS - n.trailing_zeros();
    for i in 0..n {
        let j = i.reverse_bits() >> shift;
        if i < j {
            re.swap(i, j);
            im.swap(i, j);
        }
    }
    let mut size = 2;
    while size <= n {
        let half = size / 2;
        for k in 0..half {
            let (ws, wc) = (2.0 * PI * k as f64 / size as f64).sin_cos();
            for a in (k..n).step_by(size) {
                let b = a + half;
                let (x, y) = (re[b] * wc - im[b] * ws, re[b] * ws + im[b] * wc);
                (re[b], im[b]) = (re[a] - x, im[a] - y);
                (re[a], im[a]) = (re[a] + x, im[a] + y);
            }
        }
        size *= 2;
    }
}

/// バンクの倍音式。`t` = フレーム位置 0..1
fn spectrum(bank: usize, t: f64) -> Spectrum {
    let mut out = [(0.0, 0.0); HARMONICS];
    let bump = |x: f64, center: f64, width: f64| (-0.5 * ((x - center) / width).powi(2)).exp();
    // 位相を 2 次で散らして、山の鋭い波形でも音量を稼ぐ（全フレーム共通なので Morph で打ち消さない）
    let spread = |n: f64| 0.18 * n * n;
    let tone = |amplitude: f64, phase: f64| (amplitude * phase.cos(), amplitude * phase.sin());
    match bank {
        // Harmonic: 正弦波 → 鋸波
        0 => fill(&mut out, |n| (((1.0 - n) / (0.2 * 5000f64.powf(t))).exp() / n, 0.0)),
        // Formant: 1 つの山が倍音列を昇る
        1 => {
            let center = 2.0 * 14f64.powf(t);
            fill(&mut out, |n| tone(0.35 / n + bump(n.ln(), center.ln(), 0.22) * n.powf(-0.35), spread(n)));
        }
        // Glass: n² - 1 に並ぶ疎な倍音。位置で上の列が開く
        2 => for (i, n) in [1usize, 3, 8, 15, 24, 35, 48, 63].into_iter().enumerate() {
            let i = i as f64;
            out[n - 1] = tone((-i * (1.6 - 1.25 * t)).exp(), spread(n as f64));
        },
        // Bell: 整数に寄せた鐘の部分音。低い群から高い群へ移る
        3 => for (i, n) in [1usize, 2, 3, 5, 6, 8, 11, 13, 16, 21, 27, 34].into_iter().enumerate() {
            let focus = bump(i as f64, 9.0 * t, 2.2);
            out[n - 1] = tone(if i == 0 { 0.8 } else { 0.0 } + focus * (n as f64).powf(-0.3), spread(n as f64));
        },
        // Organ: 笛 1 本 → 全ストップ
        4 => for (i, n) in [1usize, 2, 3, 4, 6, 8, 10, 12, 16].into_iter().enumerate() {
            let open = (t * 9.0 - i as f64 + 1.0).clamp(0.0, 1.0);
            out[n - 1] = (open * 0.9f64.powi(i as i32), 0.0);
        },
        // Fold: sin(g·sinθ + b) の折り返し。倍音は Bessel 関数で決まる
        5 => {
            let (gain, bias) = (0.3 + 13.0 * t, 0.6 * t);
            for n in 1..=48 {
                let j = 2.0 * bessel(n, gain);
                out[n - 1] = if n % 2 == 1 { (j * f64::cos(bias), 0.0) } else { (0.0, j * f64::sin(bias)) };
            }
            // J₁ の零点で基音が消えると、倍音の残らない高音で無音になる。直交する成分で支える
            out[0].1 = 0.3;
        }
        // Pulse Sweep: 矩形 → 細いパルス
        6 => {
            let width = 0.5 - 0.46 * t;
            fill(&mut out, |n| (0.0, (n * PI * width).sin() / n));
        }
        // Vocal: 基音 130Hz の声として、母音 A → E → I → O → U の 3 つの山を渡る
        _ => {
            const VOWELS: [[f64; 3]; 5] = [
                [800.0, 1200.0, 2600.0], [480.0, 1900.0, 2550.0], [290.0, 2250.0, 3000.0],
                [460.0, 850.0, 2500.0], [330.0, 720.0, 2300.0],
            ];
            let place = t * 4.0;
            let v = (place as usize).min(3);
            let peak = |i: usize| (VOWELS[v][i].ln() + (VOWELS[v + 1][i] / VOWELS[v][i]).ln() * (place - v as f64)).exp();
            let peaks = [(peak(0), 1.0, 90.0), (peak(1), 0.65, 130.0), (peak(2), 0.35, 190.0)];
            fill(&mut out, |n| {
                let body: f64 = peaks.iter().map(|&(hz, gain, width)| gain * bump(130.0 * n, hz, width)).sum();
                tone(0.12 / n + body, spread(n))
            });
        }
    }
    out
}
fn fill(out: &mut Spectrum, formula: impl Fn(f64) -> (f64, f64)) {
    for (i, h) in out.iter_mut().enumerate() { *h = formula((i + 1) as f64) }
}
/// 整数次の第 1 種 Bessel 関数 J_n(x)（周期積分なので等間隔の和で十分に収束する）
fn bessel(n: usize, x: f64) -> f64 {
    const POINTS: usize = 256;
    (0..POINTS).map(|i| {
        let a = 2.0 * PI * i as f64 / POINTS as f64;
        (n as f64 * a - x * a.sin()).cos()
    }).sum::<f64>() / POINTS as f64
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 1 段を素の DFT で測った倍音の振幅
    fn harmonic(bank: usize, frame: usize, level: usize, n: usize) -> f64 {
        let length = LENGTHS[level];
        let start = bank * BANK_SIZE + frame * FRAME_SIZE + OFFSETS[level] + 1;
        let wave = &shared().0[start..start + length];
        let (mut re, mut im) = (0.0, 0.0);
        for (i, &y) in wave.iter().enumerate() {
            let (s, c) = (2.0 * PI * ((n * i) % length) as f64 / length as f64).sin_cos();
            re += y as f64 * c;
            im += y as f64 * s;
        }
        re.hypot(im) * 2.0 / length as f64
    }

    #[test]
    fn inverse_fft_places_one_harmonic() {
        let (mut re, mut im) = (vec![0.0; 64], vec![0.0; 64]);
        (re[3], re[61]) = (0.5, 0.5);
        inverse_fft(&mut re, &mut im);
        for i in 0..64 {
            assert!((re[i] - (2.0 * PI * 3.0 * i as f64 / 64.0).cos()).abs() < 1e-12);
            assert!(im[i].abs() < 1e-12);
        }
    }

    #[test]
    fn every_frame_is_finite_normalized_and_free_of_dc() {
        for (index, frame) in shared().0.chunks_exact(FRAME_SIZE).enumerate() {
            let peak = frame.iter().fold(0f32, |m, y| m.max(y.abs()));
            assert!((peak - 1.0).abs() < 1e-6, "frame {index}: {peak}");
            for level in 0..LEVELS {
                let wave = &frame[OFFSETS[level]..OFFSETS[level + 1]];
                let body = &wave[1..=LENGTHS[level]];
                assert!((body.iter().sum::<f32>() / body.len() as f32).abs() < 1e-5);
                assert!(body.iter().any(|y| y.abs() > 0.01), "frame {index} level {level} が無音");
                assert_eq!((wave[0], wave[wave.len() - 2]), (body[body.len() - 1], body[0]), "番人は 1 周ぶん先と同じ");
            }
        }
    }

    #[test]
    fn levels_stop_at_their_harmonic_limit() {
        for bank in 0..BANKS {
            for level in 0..LEVELS {
                let limit = HARMONICS >> level;
                for n in [limit + 1, limit * 3 / 2 + 1, LENGTHS[level] / 2 - 1] {
                    if n > limit { assert!(harmonic(bank, 31, level, n) < 1e-5, "bank {bank} level {level} n {n}") }
                }
            }
        }
        assert!(harmonic(0, 31, 0, 200) > 1e-4, "最下段には高い倍音がある");
    }

    #[test]
    fn sigma_window_fades_only_the_upper_half() {
        // Harmonic の右端はほぼ 1/n。段 3（64 本）で、基音に対する比を窓なしの式と比べる
        let kept = |n: usize| {
            let raw = |n: usize| { let (s, c) = spectrum(0, 1.0)[n - 1]; f64::hypot(s, c) };
            harmonic(0, 31, 3, n) / harmonic(0, 31, 3, 1) * raw(1) / raw(n)
        };
        assert!((kept(32) - 1.0).abs() < 0.01, "{}", kept(32));
        assert!((0.55..0.75).contains(&kept(48)), "{}", kept(48));
        assert!(kept(64) < 0.05, "{}", kept(64));
        assert_eq!(sigma(1, 1), 1.0, "最後の段でも基音は痩せない");
    }

    #[test]
    fn mip_never_aliases_and_moves_continuously() {
        let mut dt = 1e-5;
        let mut last = Mip::new(dt);
        while dt < 0.45 {
            let mip = Mip::new(dt);
            assert!((HARMONICS >> mip.level) as f64 * dt <= 0.5 + 1e-9, "{dt}: {mip:?}");
            let depth = |m: Mip| m.level as f64 + m.fade;
            assert!((depth(mip) - depth(last)).abs() < 0.01, "{dt}: {last:?} → {mip:?}");
            last = mip;
            dt *= 1.001;
        }
    }

    #[test]
    fn position_morphs_without_steps() {
        for bank in 0..BANKS {
            let bank = shared().bank(bank);
            let mip = Mip::new(0.002);
            let row = |position: f64| -> Vec<f64> {
                (0..256).map(|i| bank.read(i as f64 / 256.0, position, mip)).collect()
            };
            let distance = |a: &[f64], b: &[f64]| a.iter().zip(b).fold(0f64, |m, (x, y)| m.max((x - y).abs()));
            let mut last = row(0.0);
            for step in 1..=2000 {
                let next = row(step as f64 / 2000.0);
                assert!(distance(&last, &next) < 0.04, "{step}");
                last = next;
            }
            assert!(distance(&row(0.0), &last) > 0.1, "両端は別の波形");
        }
    }

    #[test]
    fn banks_differ_from_each_other() {
        let row = |bank: usize| -> Vec<f64> {
            (0..256).map(|i| shared().bank(bank).read(i as f64 / 256.0, 0.6, Mip::new(0.001))).collect()
        };
        for a in 0..BANKS {
            for b in 0..a {
                let d: f64 = row(a).iter().zip(row(b)).map(|(x, y)| (x - y).powi(2)).sum::<f64>() / 256.0;
                assert!(d.sqrt() > 0.05, "{a} と {b}");
            }
        }
    }

    #[test]
    fn read_survives_bad_input() {
        for x in [f64::NAN, -1.0, 2.0, f64::INFINITY] {
            shared().bank(99).read(x, x, Mip::new(x));
        }
    }
}
