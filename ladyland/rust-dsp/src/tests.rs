// mem_1CiQQk4c3CYnLqiS5hvMeZ
//! C ABI 越しの試験。`LLRedShim.mm` と同じ順番で核を回す。

use crate::params::*;
use crate::*;
use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;
use std::mem::{offset_of, size_of};

/// このスレッドの確保を数える（RT 経路の確保ゼロを固定する）
struct Counting;
thread_local!(static ALLOCATIONS: Cell<usize> = const { Cell::new(0) });
unsafe impl GlobalAlloc for Counting {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        let _ = ALLOCATIONS.try_with(|n| n.set(n.get() + 1));
        unsafe { System.alloc(layout) }
    }
    unsafe fn dealloc(&self, p: *mut u8, layout: Layout) { unsafe { System.dealloc(p, layout) } }
}
#[global_allocator]
static ALLOCATOR: Counting = Counting;

struct Rig { red: *mut Red, time: f64 }
impl Rig {
    fn new(rate: f64) -> Self {
        let red = LLRedCreate();
        LLRedSetRate(unsafe { &*red }, rate);
        Self { red, time: 0.0 }
    }
    /// Bite と Fine を切り、指定だけ足した Slot A だけの音
    fn bare(rate: f64, values: &[(usize, f32)]) -> Self {
        let rig = Self::new(rate);
        for &(p, v) in [(BITE95, 0.0), (OSC2_FINE, 0.0)].iter().chain(values) { rig.set(p, v) }
        rig
    }
    fn red(&self) -> &Red { unsafe { &*self.red } }
    fn set(&self, p: usize, value: f32) { LLRedSetParameter(self.red(), 0, p as u32, value) }
    fn midi(&self, bytes: &[u8]) { self.midi_at(0, bytes) }
    fn midi_at(&self, offset: i64, bytes: &[u8]) {
        unsafe { LLRedMIDI(self.red(), (0xffff_ffff_0000_0000u64 as i64) + offset, bytes.len() as u32, bytes.as_ptr()) }
    }
    fn render_into(&mut self, out: &mut [f64]) {
        let red = self.red;
        let red = unsafe { &*red };
        let chunk = unsafe { LLRedRenderBegin(red, self.time) } as usize;
        let mut frame = 0;
        while frame < out.len() {
            let now = self.time + frame as f64;
            let limit = chunk.min(out.len() - frame);
            let until = unsafe { LLRedRenderDrain(red, now) }.min(now + limit as f64);
            let n = ((until - now).ceil() as usize).clamp(1, limit);
            let mut right = [0.0; 32];
            unsafe { LLRedRenderChunk(red, n as u32, out[frame..].as_mut_ptr(), right.as_mut_ptr()) }
            frame += n;
        }
        unsafe { LLRedRenderEnd(red) }
        self.time += out.len() as f64;
    }
    fn render(&mut self, frames: usize) -> Vec<f64> {
        let mut out = vec![0.0; frames];
        for block in out.chunks_mut(512) { self.render_into(block) }
        out
    }
    fn sounding(&self) -> Vec<VoiceState> {
        (0..64).map(|i| LLRedVoice(self.red(), i / 16, i % 16)).filter(|v| v.on != 0).collect()
    }
}
impl Drop for Rig { fn drop(&mut self) { unsafe { LLRedDestroy(self.red) } } }

fn rms(x: &[f64]) -> f64 { (x.iter().map(|y| y * y).sum::<f64>() / x.len() as f64).sqrt() }
fn peak(x: &[f64]) -> f64 { x.iter().fold(0.0, |m, y| m.max(y.abs())) }
fn step(x: &[f64]) -> f64 { x.windows(2).fold(0.0, |m, w| m.max((w[1] - w[0]).abs())) }
fn difference(a: &[f64], b: &[f64]) -> f64 {
    rms(&a.iter().zip(b).map(|(x, y)| x - y).collect::<Vec<_>>()) / rms(a).max(1e-9)
}
/// 整数倍音（Nyquist 未満）を抜いた残り / 全体
fn inharmonic(x: &[f64], dt: f64) -> f64 {
    let window = |i: usize| 0.5 - 0.5 * (std::f64::consts::TAU * i as f64 / x.len() as f64).cos();
    let mut rest = x.to_vec();
    for k in 1..=(0.5 / dt) as usize {
        let angle = |i: usize| std::f64::consts::TAU * ((k as f64 * dt * i as f64) % 1.0);
        let (mut c, mut s) = (0.0, 0.0);
        for (i, y) in x.iter().enumerate() {
            c += y * window(i) * angle(i).cos();
            s += y * window(i) * angle(i).sin();
        }
        let scale = 4.0 / x.len() as f64;
        for (i, y) in rest.iter_mut().enumerate() { *y -= scale * (c * angle(i).cos() + s * angle(i).sin()) }
    }
    rms(&rest) / rms(x)
}

/// `LLRed.h` の構造体と 1 バイトも違わない
#[test]
fn abi_layout_matches_the_header() {
    assert_eq!((size_of::<Info>(), offset_of!(Info, logarithmic), offset_of!(Info, discrete)), (20, 12, 16));
    assert_eq!((size_of::<VoiceState>(), offset_of!(VoiceState, velocity), offset_of!(VoiceState, cutoff)), (48, 16, 40));
    assert_eq!((size_of::<Live>(), offset_of!(Live, active_voices)), (32, 24));
    assert_eq!((size_of::<Meter>(), offset_of!(Meter, dropped_midi), offset_of!(Meter, frame_count)), (48, 32, 40));
}

#[test]
fn addresses_are_a_saved_contract() {
    assert_eq!([CUTOFF, F_DECAY, OSC1_WAVE, OSC2_WAVE, SLOT_LEVEL, WT_TABLE, WT_POS, COUNT], [0, 7, 8, 10, 38, 39, 40, 41]);
    for p in 0..COUNT {
        for n in [0.0, 0.25, 1.0] { assert!((normalize(p, denormalize(p, n)) - n).abs() < 1e-9) }
    }
}

#[test]
fn every_channel_plays_sixteen_voices_and_steals_the_oldest() {
    for channel in 0..16u8 {
        let mut rig = Rig::bare(48000.0, &[(A_RELEASE, 5.0)]);
        for note in 40..56 { rig.midi(&[0x90 | channel, note, 100]) }
        rig.render(480);
        assert_eq!(rig.sounding().len(), 16);
        rig.midi(&[0x90 | channel, 90, 100]);
        rig.render(480);
        let notes: Vec<i32> = rig.sounding().iter().map(|v| v.note).collect();
        assert!(notes.len() == 16 && !notes.contains(&40) && notes.contains(&90));
    }
}

#[test]
fn stealing_a_wavetable_voice_leaves_no_step() {
    // 波のどこで奪っても段差が出ない（位相 8 通り）
    for phase in 0..8 {
        // フィルターは開けきる（閉じていると段差をならして隠してしまう）
        let mut rig = Rig::bare(48000.0, &[(OSC1_WAVE, 4.0), (WT_POS, 0.0), (OSC_MIX, 0.0), (FILTER_ENV_AMT, 0.0),
                                           (CUTOFF, 18500.0), (FILTER_MODE, 0.0), (A_ATTACK, 0.05)]);
        rig.midi(&[0x90, 48, 127]);
        rig.render(480);
        for note in 60..75 { rig.midi(&[0x90, note, 1]) }
        let mut sound = rig.render(14400 + phase * 46);
        let at = sound.len();
        let limit = step(&sound[4800..]);
        rig.midi(&[0x90, 48, 20]);
        sound.extend(rig.render(2400));
        let joint = step(&sound[at - 1..]);
        assert!(joint < limit * 1.5, "{phase}: {joint} / {limit}");
    }
}

#[test]
fn wavetable_does_not_alias_at_the_top_of_the_keyboard() {
    // 核の歪み段を通さず、読み口そのものを測る。C7〜C8（48kHz）
    for bank in 0..8 {
        for note in 96..=108 {
            let dt = 440.0 * ((note as f64 - 69.0) / 12.0).exp2() / 48000.0;
            let table = wavetable::shared().bank(bank);
            let x: Vec<f64> = (0..8192).map(|i| table.read((i as f64 * dt) % 1.0, 0.77, wavetable::Mip::new(dt))).collect();
            let rest = inharmonic(&x, dt);
            assert!(rest < 1e-3, "bank {bank} note {note}: {:.1} dB", 20.0 * rest.log10());
        }
    }
}

#[test]
fn wavetable_joins_every_intermodulation() {
    let sound = |values: &[(usize, f32)]| {
        let mut rig = Rig::bare(48000.0, &[&[(CUTOFF, 12000.0), (WT_TABLE, 1.0)], values].concat());
        rig.midi(&[0x90, 48, 100]);
        rig.render(9600)
    };
    // (OSC 1, OSC 2): WT × VA、VA × WT、WT × WT
    for (wave1, wave2) in [(4.0, 0.0), (0.0, 5.0), (4.0, 5.0)] {
        let base = [(OSC1_WAVE, wave1), (OSC2_WAVE, wave2), (OSC2_PITCH, 7.0)];
        let plain = sound(&base);
        for (p, v) in [(FM_AMOUNT, 0.6), (HARD_SYNC, 1.0), (RING_MOD, 1.0), (WT_POS, 0.9), (WT_TABLE, 6.0), (UNISON, 2.0)] {
            let changed = sound(&[&base[..], &[(p, v)]].concat());
            assert!(changed.iter().all(|y| y.is_finite()) && rms(&changed) > 0.003);
            assert!(difference(&plain, &changed) > 0.05, "{wave1}/{wave2} 番地 {p}");
        }
    }
}

#[test]
fn pw_destinations_and_poly_pressure_move_the_position() {
    let base = [(OSC1_WAVE, 4.0), (OSC_MIX, 0.0), (WT_TABLE, 1.0), (WT_POS, 0.3), (CUTOFF, 15000.0)];
    let play = |values: &[(usize, f32)], morph: f32, pressure: u8| {
        let mut rig = Rig::bare(48000.0, &[&base[..], values].concat());
        LLRedSetMorph(rig.red(), 0, AFTERTOUCH as u32, WT_POS as u32, morph);
        rig.midi(&[0x90, 48, 100, 0xa0, 48, pressure]);
        rig.render(9600)
    };
    let still = play(&[], 0.0, 0);
    assert!(difference(&still, &play(&[(MOD_DEST, 2.0), (MOD_AMOUNT, 0.7)], 0.0, 0)) > 0.05);
    assert!(difference(&still, &play(&[(LFO_DEST, 2.0), (LFO_AMOUNT, 0.7)], 0.0, 0)) > 0.05);
    assert!(difference(&still, &play(&[], 0.6, 127)) > 0.05);
    assert_eq!(difference(&still, &play(&[], 0.6, 0)), 0.0);
}

#[test]
fn unused_wavetable_settings_do_not_touch_the_sound() {
    let sound = |values: &[(usize, f32)]| {
        let mut rig = Rig::bare(48000.0, values);
        rig.midi(&[0x90, 48, 100]);
        rig.render(4800)
    };
    assert_eq!(sound(&[]), sound(&[(WT_TABLE, 5.0), (WT_POS, 0.9)]));
}

#[test]
fn switching_tables_while_held_is_bridged() {
    // どちらも滑らかな波形にして、段差だけが飛び出すようにする。切り替える位相は 8 通り
    for phase in 0..8 {
        let mut rig = Rig::bare(48000.0, &[(OSC1_WAVE, 4.0), (WT_POS, 0.1), (OSC_MIX, 0.0), (CUTOFF, 18500.0), (FILTER_MODE, 0.0)]);
        rig.midi(&[0x90, 36, 100]);
        let mut sound = rig.render(9600 + phase * 92);
        let at = sound.len();
        rig.set(WT_TABLE, 5.0);
        sound.extend(rig.render(9600));
        let settled = step(&sound[at + 4800..]).max(step(&sound[at - 2400..at]));
        let joint = step(&sound[at - 1..at + 4800]);
        assert!(joint < settled * 2.5, "{phase}: {joint} / {settled}");
    }
}

#[test]
fn rendering_never_allocates() {
    let mut rig = Rig::new(192000.0);
    for slot in 0..4 {
        LLRedSetSlotEnabled(rig.red(), slot, 1);
        for (p, v) in [(OSC1_WAVE, 4.0), (OSC2_WAVE, 5.0), (UNISON, 2.0), (FM_AMOUNT, 0.5)] {
            LLRedSetParameter(rig.red(), slot, p as u32, v)
        }
        LLRedSetMorph(rig.red(), slot, 1, WT_POS as u32, 0.5);
    }
    let mut out = [0.0; 512];
    let before = ALLOCATIONS.get();
    for note in 0..40u8 {
        rig.midi(&[0x90, 40 + note, 100, 0xa0, 40 + note, 90, 0xb0, 1, note]);
        LLRedSetParameter(rig.red(), 0, WT_POS as u32, note as f32 / 40.0);
        rig.render_into(&mut out);
        if note > 20 { rig.midi(&[0x80, 20 + note, 0]) }
    }
    rig.midi(&[0xb0, 120, 0]);
    rig.render_into(&mut out);
    assert_eq!(ALLOCATIONS.get(), before);
    assert!(peak(&out) <= 1.0);
}

#[test]
fn random_patches_stay_finite_and_below_full_scale() {
    let mut seed = 1u32;
    let mut random = move || { seed = seed.wrapping_mul(1664525).wrapping_add(1013904223); (seed >> 8) as f64 / (1u32 << 24) as f64 };
    for round in 0..150 {
        let mut rig = Rig::new([44100.0, 48000.0, 192000.0][round % 3]);
        for slot in 0..4 {
            LLRedSetSlotEnabled(rig.red(), slot, 1);
            for p in 0..COUNT {
                LLRedSetParameter(rig.red(), slot, p as u32, denormalize(p, random()) as f32);
                LLRedSetMorph(rig.red(), slot, (random() * 3.0) as u32, p as u32, (random() * 2.0 - 1.0) as f32);
            }
        }
        rig.midi(&[0xb0, 1, 127, 0xd0, 127, 0xe0, 127, 127]);
        for _ in 0..12 { rig.midi(&[0x90, (random() * 128.0) as u8, 127]) }
        let sound = rig.render(4096);
        assert!(sound.iter().all(|y| y.is_finite()) && peak(&sound) <= 1.0, "round {round}");
    }
}

#[test]
fn events_land_on_their_sample_and_overflow_releases_everything() {
    let mut rig = Rig::bare(48000.0, &[]);
    rig.midi_at(200, &[0x90, 60, 100]);
    let sound = rig.render(512);
    assert!(sound[..200].iter().all(|&y| y == 0.0) && sound[200..264].iter().any(|&y| y != 0.0));
    for _ in 0..1200 { rig.midi(&[0xd0, 80]) }
    rig.render(512);
    assert!(rig.sounding().is_empty());
    assert!(LLRedDrainMeter(rig.red()).dropped_midi > 0);
}
