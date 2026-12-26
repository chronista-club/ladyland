//! 確保も分岐の深い libm 呼び出しもしない小さな数式。

use std::f64::consts::PI;

/// NaN は `hi` に落ちる（`f64::clamp` は NaN を通す）
#[inline(always)]
pub fn clamp(x: f64, lo: f64, hi: f64) -> f64 {
    let x = if x < hi { x } else { hi };
    if x > lo { x } else { lo }
}
#[inline(always)]
pub fn wrap(x: f64) -> f64 { x - x.floor() }

/// sin(2πp)。p は任意。誤差 1e-7 未満（libm の sin をボイス数だけ呼ばないため）
#[inline(always)]
pub fn sine(p: f64) -> f64 {
    let mut p = p - (p + 0.5).floor(); // -.5 ... .5
    if p > 0.25 { p = 0.5 - p } else if p < -0.25 { p = -0.5 - p }
    let x = 2.0 * PI * p;
    let y = x * x;
    x * (1.0 + y * (-1.0 / 6.0 + y * (1.0 / 120.0 + y * (-1.0 / 5040.0 + y * (1.0 / 362880.0 - y / 39916800.0)))))
}
/// C1 連続の tanh 近似（|x| >= 3 で ±1）
#[inline(always)]
pub fn soft_tanh(x: f64) -> f64 {
    if x >= 3.0 { return 1.0 }
    if x <= -3.0 { return -1.0 }
    let y = x * x;
    x * (27.0 + y) / (27.0 + 9.0 * y)
}
/// ±.6 までは素通し、その先だけ丸めて ±1 を超えない
#[inline(always)]
pub fn ceiling(x: f64) -> f64 {
    let a = x.abs();
    if a <= 0.6 { x } else { (0.6 + 0.4 * soft_tanh((a - 0.6) / 0.4)).copysign(x) }
}
#[inline(always)]
pub fn blep(t: f64, dt: f64) -> f64 {
    if t < dt { let t = 1.0 - t / dt; return -t * t }
    if t > 1.0 - dt { let t = 1.0 + (t - 1.0) / dt; return t * t }
    0.0
}
/// 折れ線の角の丸め（blep の積分）
#[inline(always)]
pub fn blamp(t: f64, dt: f64) -> f64 {
    let t = if t < dt { 1.0 - t / dt } else if t > 1.0 - dt { 1.0 + (t - 1.0) / dt } else { return 0.0 };
    t * t * t / 6.0
}
#[inline(always)]
pub fn approach(value: &mut f64, target: f64, follow: f64) {
    *value = if (target - *value).abs() < 1e-6 { target } else { *value + (target - *value) * follow };
}
/// 決定的な乱数（S&H は周回番号から引くので、同じ Slot のボイスは同じ値になる）
pub fn hashed(mut x: u32) -> f64 {
    x ^= x >> 16;
    x = x.wrapping_mul(0x7feb352d);
    x ^= x >> 15;
    x = x.wrapping_mul(0x846ca68b);
    x ^= x >> 16;
    x as f64 / 2147483647.5 - 1.0
}
