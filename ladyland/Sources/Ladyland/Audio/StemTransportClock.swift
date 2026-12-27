// Action: mem_1CiSW2faGLtUneqfUTJT5x（Design: design/24-produce-stem-deck.md）
//! Produce マルチトラック波形デッキと全トラックの `LadyTape` を 0 サンプル誤差で同期させるロックフリー時計。

import Foundation
import os.lock
import Synchronization

final class StemTransportClock: @unchecked Sendable {
    struct RenderSnapshot: Equatable, Sendable {
        var generation: UInt64
        var isPlaying: Bool
        var anchorSeconds: Double
        var loopEnabled: Bool
        var loopStartSeconds: Double
        var loopEndSeconds: Double
    }

    private static let ringMask = 7
    private static let ringSize = 8

    private let ring: UnsafeMutablePointer<RenderSnapshot>
    private let activeGen = Atomic<UInt64>(1)
    private let renderedGen = Atomic<UInt64>(0)
    private let renderedPositionBits = Atomic<UInt64>(Double(0).bitPattern)
    private let renderedElapsedSamples = Atomic<Int64>(0)

    private struct HostState {
        var seq: UInt64 = 1
        var isPlaying: Bool = false
        var anchorSeconds: Double = 0
        var loopEnabled: Bool = false
        var loopStartSeconds: Double = 0
        var loopEndSeconds: Double = 0
        var onChange: (@Sendable () -> Void)?
    }

    private let hostLock = OSAllocatedUnfairLock(initialState: HostState())

    init() {
        ring = .allocate(capacity: Self.ringSize)
        let initial = RenderSnapshot(
            generation: 1,
            isPlaying: false,
            anchorSeconds: 0,
            loopEnabled: false,
            loopStartSeconds: 0,
            loopEndSeconds: 0
        )
        for i in 0..<Self.ringSize {
            (ring + i).initialize(to: initial)
        }
    }

    deinit {
        ring.deinitialize(count: Self.ringSize)
        ring.deallocate()
    }

    var onChange: (@Sendable () -> Void)? {
        get { hostLock.withLock { $0.onChange } }
        set { hostLock.withLock { $0.onChange = newValue } }
    }

    // MARK: - RT Render 読み書き（ロックなし・確保なし・ARC なし）

    func snapshotForRender() -> RenderSnapshot {
        let gen = activeGen.load(ordering: .acquiring)
        return ring[Int(gen) & Self.ringMask]
    }

    func reportRenderedPosition(seconds: Double, elapsedSamples: Int64, generation: UInt64) {
        guard activeGen.load(ordering: .relaxed) == generation else { return }
        renderedPositionBits.store(seconds.bitPattern, ordering: .relaxed)
        renderedElapsedSamples.store(elapsedSamples, ordering: .relaxed)
        renderedGen.store(generation, ordering: .releasing)
    }

    /// タイムライン位置の純粋解決（ループ有効時は `[loopStartSeconds, loopEndSeconds)` で折り返す）
    static func resolvePosition(snapshot: RenderSnapshot, elapsedSeconds: Double) -> Double {
        let elapsed = elapsedSeconds.isFinite ? max(0, elapsedSeconds) : 0
        let anchor = snapshot.anchorSeconds.isFinite ? max(0, snapshot.anchorSeconds) : 0
        let raw = anchor + elapsed
        if snapshot.loopEnabled {
            let span = snapshot.loopEndSeconds - snapshot.loopStartSeconds
            if span >= 0.01, anchor < snapshot.loopEndSeconds, raw >= snapshot.loopEndSeconds {
                let wrapped = (raw - snapshot.loopStartSeconds).truncatingRemainder(dividingBy: span)
                return snapshot.loopStartSeconds + max(0, wrapped)
            }
        }
        return raw
    }

    // MARK: - ホスト側読み取り

    var isPlaying: Bool {
        snapshotForRender().isPlaying
    }

    var loopEnabled: Bool {
        snapshotForRender().loopEnabled
    }

    var loopRange: (start: Double, end: Double)? {
        let snap = snapshotForRender()
        guard snap.loopEndSeconds > snap.loopStartSeconds + 0.005 else { return nil }
        return (snap.loopStartSeconds, snap.loopEndSeconds)
    }

    var currentPositionSeconds: Double {
        let gen = activeGen.load(ordering: .acquiring)
        let snap = ring[Int(gen) & Self.ringMask]
        if snap.isPlaying, renderedGen.load(ordering: .acquiring) == gen {
            let live = Double(bitPattern: renderedPositionBits.load(ordering: .relaxed))
            if live.isFinite { return max(0, live) }
        }
        return max(0, snap.anchorSeconds)
    }

    // MARK: - ホスト側操作

    func play() {
        let callback: (@Sendable () -> Void)? = hostLock.withLock { state in
            guard !state.isPlaying else { return nil }
            state.anchorSeconds = livePositionLocked(state)
            state.isPlaying = true
            publishLocked(&state)
            return state.onChange
        }
        callback?()
    }

    func pause(resetToZero: Bool = false) {
        let callback: (@Sendable () -> Void)? = hostLock.withLock { state in
            let current = resetToZero ? 0 : livePositionLocked(state)
            let changed = state.isPlaying || abs(state.anchorSeconds - current) > 1e-9
            state.isPlaying = false
            state.anchorSeconds = current
            if changed {
                publishLocked(&state)
                return state.onChange
            }
            return nil
        }
        callback?()
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func seek(to seconds: Double) {
        let clamped = seconds.isFinite ? max(0, seconds) : 0
        let callback: (@Sendable () -> Void)? = hostLock.withLock { state in
            state.anchorSeconds = clamped
            publishLocked(&state)
            return state.onChange
        }
        callback?()
    }

    func rewindToStart() {
        let callback: (@Sendable () -> Void)? = hostLock.withLock { state in
            if state.loopEnabled, state.loopEndSeconds > state.loopStartSeconds + 0.01 {
                state.anchorSeconds = state.loopStartSeconds
            } else {
                state.anchorSeconds = 0
            }
            publishLocked(&state)
            return state.onChange
        }
        callback?()
    }

    func setLoop(start: Double, end: Double, enabled: Bool) {
        let s0 = start.isFinite ? max(0, start) : 0
        let e0 = end.isFinite ? max(0, end) : 0
        let lo = min(s0, e0)
        let hi = max(s0, e0)
        let callback: (@Sendable () -> Void)? = hostLock.withLock { state in
            state.anchorSeconds = livePositionLocked(state)
            state.loopStartSeconds = lo
            state.loopEndSeconds = hi
            state.loopEnabled = enabled && (hi - lo >= 0.01)
            if state.loopEnabled, state.anchorSeconds >= hi {
                state.anchorSeconds = lo
            }
            publishLocked(&state)
            return state.onChange
        }
        callback?()
    }

    func setLoopEnabled(_ enabled: Bool) {
        let callback: (@Sendable () -> Void)? = hostLock.withLock { state in
            guard state.loopEndSeconds - state.loopStartSeconds >= 0.01 else {
                if state.loopEnabled {
                    state.loopEnabled = false
                    publishLocked(&state)
                    return state.onChange
                }
                return nil
            }
            state.anchorSeconds = livePositionLocked(state)
            state.loopEnabled = enabled
            if enabled, state.anchorSeconds >= state.loopEndSeconds {
                state.anchorSeconds = state.loopStartSeconds
            }
            publishLocked(&state)
            return state.onChange
        }
        callback?()
    }

    func clearLoop() {
        setLoop(start: 0, end: 0, enabled: false)
    }

    /// `AVAudioEngine.stop()`（グラフ変更・FX 挿抜・新規トラック追加・サンプルレート追従）の直前に呼び、
    /// 現在までの再生位置を `anchorSeconds` へ畳んで `generation` を進める（再開後の最初のブロックで全トラックが一斉再ラッチする）。
    func reanchorForEngineStop() {
        hostLock.withLock { state in
            guard state.isPlaying else { return }
            state.anchorSeconds = livePositionLocked(state)
            publishLocked(&state)
        }
    }

    /// Workspace 切替時に再生状態・カーソル位置・ループ区間を初期状態へ戻す
    func reset() {
        let callback: (@Sendable () -> Void)? = hostLock.withLock { state in
            let hadState = state.isPlaying
                || state.anchorSeconds != 0
                || state.loopEnabled
                || state.loopStartSeconds != 0
                || state.loopEndSeconds != 0
            state.isPlaying = false
            state.anchorSeconds = 0
            state.loopEnabled = false
            state.loopStartSeconds = 0
            state.loopEndSeconds = 0
            if hadState {
                publishLocked(&state)
                return state.onChange
            }
            return nil
        }
        callback?()
    }

    private func livePositionLocked(_ state: HostState) -> Double {
        let gen = activeGen.load(ordering: .acquiring)
        if state.isPlaying, renderedGen.load(ordering: .acquiring) == gen {
            let live = Double(bitPattern: renderedPositionBits.load(ordering: .relaxed))
            if live.isFinite { return max(0, live) }
        }
        return max(0, state.anchorSeconds)
    }

    private func publishLocked(_ state: inout HostState) {
        state.seq &+= 1
        let gen = state.seq
        let snap = RenderSnapshot(
            generation: gen,
            isPlaying: state.isPlaying,
            anchorSeconds: state.anchorSeconds,
            loopEnabled: state.loopEnabled,
            loopStartSeconds: state.loopStartSeconds,
            loopEndSeconds: state.loopEndSeconds
        )
        ring[Int(gen) & Self.ringMask] = snap
        renderedPositionBits.store(state.anchorSeconds.bitPattern, ordering: .releasing)
        renderedElapsedSamples.store(0, ordering: .releasing)
        activeGen.store(gen, ordering: .releasing)
    }
}
