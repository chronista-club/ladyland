//! Lady Red (`'ldrd'`) の DSP 核（design/16 §Lady Red）。C の宣言は `BuiltinDSP/include/LLRed.h`。
//!
//! ここは C ABI の薄い表面だけ。Apple の型（`AURenderEvent` / `AudioBufferList`）は
//! `LLRedShim.mm` がほどき、`LLRedRender*` を render スレッドから順に呼ぶ:
//! `Begin → (Drain → Event* → Chunk)* → End`。

mod engine;
mod math;
mod params;
mod voice;
mod wavetable;
#[cfg(test)]
mod tests;

use engine::Red;
use params::Info;
use std::sync::atomic::Ordering::*;

#[repr(C)]
#[derive(Default)]
pub struct VoiceState {
    channel: i32, note: i32, on: i32, sustained: i32,
    velocity: f64, aftertouch: f64, envelope: f64, cutoff: f64,
}
#[repr(C)]
pub struct Live { wheel: f64, aftertouch: f64, velocity: f64, active_voices: i32 }
#[repr(C)]
pub struct Meter { calls: u64, total_ns: u64, max_ns: u64, frames: u64, dropped_midi: u64, frame_count: u32 }

extern "C" { fn pthread_self() -> *mut std::ffi::c_void; }
fn this_thread() -> u64 { unsafe { pthread_self() as usize as u64 } }

// 以下の `red` はすべて `LLRedCreate` が返し、まだ `LLRedDestroy` していないポインタ（C 側の約束）。

#[no_mangle]
pub extern "C" fn LLRedInfo(address: u32) -> Info { params::INFOS.get(address as usize).copied().unwrap_or_default() }
#[no_mangle]
pub extern "C" fn LLRedNormalize(address: u32, value: f64) -> f64 {
    if (address as usize) < params::COUNT && value.is_finite() { params::normalize(address as usize, value) } else { 0.0 }
}
#[no_mangle]
pub extern "C" fn LLRedDenormalize(address: u32, normalized: f64) -> f64 {
    if (address as usize) < params::COUNT && normalized.is_finite() { params::denormalize(address as usize, normalized) } else { 0.0 }
}
#[no_mangle]
pub extern "C" fn LLRedHarmonicRatio(osc2_pitch: f64) -> f64 { params::ratio(osc2_pitch) }

#[no_mangle]
pub extern "C" fn LLRedCreate() -> *mut Red { Box::into_raw(Red::new()) }
/// # Safety
/// `red` は `LLRedCreate` の戻り値で、以後使わない
#[no_mangle]
pub unsafe extern "C" fn LLRedDestroy(red: *mut Red) { if !red.is_null() { drop(unsafe { Box::from_raw(red) }) } }

#[no_mangle]
pub extern "C" fn LLRedSetRate(red: &Red, rate: f64) {
    if (8000.0..=384000.0).contains(&rate) { red.shared.rate.store(rate) }
}
#[no_mangle]
pub extern "C" fn LLRedRate(red: &Red) -> f64 { red.shared.rate.load() }
#[no_mangle]
pub extern "C" fn LLRedSilence(red: &Red) { red.shared.silence() }

#[no_mangle]
pub extern "C" fn LLRedSetParameter(red: &Red, slot: u32, address: u32, value: f32) {
    red.shared.set_parameter(slot as usize, address as usize, value)
}
#[no_mangle]
pub extern "C" fn LLRedParameter(red: &Red, slot: u32, address: u32) -> f32 {
    red.shared.parameter(slot as usize, address as usize)
}
#[no_mangle]
pub extern "C" fn LLRedSetMorph(red: &Red, slot: u32, source: u32, address: u32, delta: f32) {
    red.shared.set_morph(slot as usize, source as usize, address as usize, delta)
}
#[no_mangle]
pub extern "C" fn LLRedMorph(red: &Red, slot: u32, source: u32, address: u32) -> f32 {
    red.shared.morph(slot as usize, source as usize, address as usize)
}
#[no_mangle]
pub extern "C" fn LLRedSetSlotEnabled(red: &Red, slot: u32, enabled: i32) {
    red.shared.set_enabled(slot as usize, enabled != 0)
}
#[no_mangle]
pub extern "C" fn LLRedSlotEnabled(red: &Red, slot: u32) -> i32 { red.shared.enabled(slot as usize) as i32 }

#[no_mangle]
pub extern "C" fn LLRedSetFocus(red: &Red, slot: u32) { red.shared.set_focus(slot) }
#[no_mangle]
pub extern "C" fn LLRedFocus(red: &Red) -> u32 { red.shared.focus.load(Acquire) }
#[no_mangle]
pub extern "C" fn LLRedSetFocusedParameter(red: &Red, address: u32, value: f32) {
    if red.shared.projecting.load(Acquire) == this_thread() { return }
    LLRedSetParameter(red, LLRedFocus(red), address, value)
}
#[no_mangle]
pub extern "C" fn LLRedFocusedParameter(red: &Red, address: u32) -> f32 { LLRedParameter(red, LLRedFocus(red), address) }
#[no_mangle]
pub extern "C" fn LLRedBeginProjection(red: &Red) { red.shared.projecting.store(this_thread(), Release) }
#[no_mangle]
pub extern "C" fn LLRedEndProjection(red: &Red) { red.shared.projecting.store(0, Release) }

#[no_mangle]
pub extern "C" fn LLRedSetWheel(red: &Red, value: f32) {
    if value.is_finite() { red.shared.wheel.store(value.clamp(0.0, 1.0)) }
}
#[no_mangle]
pub extern "C" fn LLRedRevision(red: &Red) -> u64 { red.shared.revision.load(Acquire) }

/// # Safety
/// `bytes` は `length` バイト読める（NULL は無視する）
#[no_mangle]
pub unsafe extern "C" fn LLRedMIDI(red: &Red, time: i64, length: u32, bytes: *const u8) {
    if bytes.is_null() || length == 0 { return }
    red.shared.midi(time, unsafe { std::slice::from_raw_parts(bytes, length as usize) })
}

#[no_mangle]
pub extern "C" fn LLRedVoice(red: &Red, slot: u32, index: u32) -> VoiceState {
    let Some(m) = red.shared.mirrors.get(slot as usize).and_then(|slot| slot.get(index as usize)) else {
        return VoiceState::default();
    };
    VoiceState {
        channel: m.channel.load(Relaxed), note: m.note.load(Relaxed),
        on: m.on.load(Relaxed) as i32, sustained: m.sustained.load(Relaxed) as i32,
        velocity: m.velocity.load(), aftertouch: m.aftertouch.load(), envelope: m.envelope.load(), cutoff: m.cutoff.load(),
    }
}
#[no_mangle]
pub extern "C" fn LLRedLiveState(red: &Red) -> Live {
    let s = &red.shared;
    Live {
        wheel: s.wheel.load() as f64, aftertouch: s.live_aftertouch.load(),
        velocity: s.live_velocity.load(), active_voices: s.live_voices.load(Relaxed),
    }
}
#[no_mangle]
pub extern "C" fn LLRedDrainMeter(red: &Red) -> Meter {
    let s = &red.shared;
    Meter {
        calls: s.calls.swap(0, Relaxed), total_ns: s.total_ns.swap(0, Relaxed), max_ns: s.max_ns.swap(0, Relaxed),
        frames: s.metered_frames.swap(0, Relaxed), dropped_midi: s.dropped.swap(0, Relaxed),
        frame_count: s.frame_count.load(Relaxed),
    }
}

// MARK: render スレッド専用（`LLRedShim.mm` だけが呼ぶ）

#[no_mangle]
pub extern "C" fn LLRedEventTime(time: i64, block_start: f64) -> f64 { engine::event_time(time, block_start) }

/// # Safety
/// `LLRedRender*` は 1 本の render スレッドからだけ呼ぶ
#[no_mangle]
pub unsafe extern "C" fn LLRedRenderBegin(red: &Red, sample_time: f64) -> u32 {
    unsafe { red.engine() }.begin(&red.shared, sample_time) as u32
}
/// # Safety
/// `LLRedRenderBegin` と同じ
#[no_mangle]
pub unsafe extern "C" fn LLRedRenderDrain(red: &Red, now: f64) -> f64 { unsafe { red.engine() }.drain(&red.shared, now) }
/// # Safety
/// `LLRedRenderBegin` と同じ。`bytes` は `length` バイト読める
#[no_mangle]
pub unsafe extern "C" fn LLRedApplyEventMIDI(red: &Red, length: u32, bytes: *const u8) {
    if bytes.is_null() { return }
    let engine = unsafe { red.engine() };
    engine::parse_midi(unsafe { std::slice::from_raw_parts(bytes, length as usize) }, |status, a, b| {
        engine.midi(&red.shared, status, a, b);
        true
    })
}
/// # Safety
/// `LLRedRenderBegin` と同じ
#[no_mangle]
pub unsafe extern "C" fn LLRedApplyEventParam(red: &Red, address: u64, value: f32, ramp: u32) {
    unsafe { red.engine() }.parameter_event(&red.shared, address, value, ramp)
}
/// # Safety
/// `LLRedRenderBegin` と同じ。`left` / `right` は重ならず、それぞれ `frames`（最大 32）個書ける
#[no_mangle]
pub unsafe extern "C" fn LLRedRenderChunk(red: &Red, frames: u32, left: *mut f64, right: *mut f64) {
    let n = (frames as usize).min(voice::MAX_CHUNK);
    if n == 0 { return }
    let (left, right) = unsafe { (std::slice::from_raw_parts_mut(left, n), std::slice::from_raw_parts_mut(right, n)) };
    unsafe { red.engine() }.chunk(&red.shared, left, right)
}
/// # Safety
/// `LLRedRenderBegin` と同じ
#[no_mangle]
pub unsafe extern "C" fn LLRedRenderEnd(red: &Red) { unsafe { red.engine() }.end(&red.shared) }
#[no_mangle]
pub extern "C" fn LLRedRecordMeter(red: &Red, frames: u32, elapsed_ns: u64) {
    let s = &red.shared;
    s.calls.fetch_add(1, Relaxed);
    s.total_ns.fetch_add(elapsed_ns, Relaxed);
    s.max_ns.fetch_max(elapsed_ns, Relaxed);
    s.metered_frames.fetch_add(frames as u64, Relaxed);
    s.frame_count.store(frames, Relaxed);
}
