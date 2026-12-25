//! **Drum Pad Orbits の再生 / Overdub / ERASE エンジン**（design/21 §4）。
//!
//! - 時計: `tempo()`（= `AppState.playbackBPM`）で拍を積分する。毎 tick 錨を打ち直すので、
//!   テンポが途中で変わっても拍は連続する。`▶ Play` は Story 再生中ならその拍から回り始める
//! - 再生: tick ごとに `[前回の拍, 今の拍)` に入る打点を `send(track, bytes)` で送る（Note On / Off）
//! - Overdub: 実演奏の Note On（`MIDIRouter.observeDrumHits`）を受けた**時刻**の拍から位相を出し、
//!   入力クオンタイズで刻む。⚠️ 刻んだ打点は実機の打鍵でもう鳴っているので、直後の tick で
//!   シーケンサーが同じ打点を鳴らさないよう、その 1 回（拍で特定）だけ飛ばす（`justRecorded`）
//! - ERASE: ERASE を押している間に叩いた（画面で選んだ）パッドは、再生位置が通過した区間の打点を消す
//! - `Finger Sampler 50` の `A4–A7` と双方向に同期する（`handleTransport` / `onSamplerSync`）

import Foundation
import StoryKit

@MainActor
final class DrumOrbitController: ObservableObject {
    @Published private(set) var bank = DrumOrbitBank()
    @Published private(set) var isPlaying = false
    @Published private(set) var isRecording = false
    /// 画面の `⌫ Erase`（トグル）
    @Published private(set) var uiEraseHeld = false
    /// `Finger Sampler 50` の `A5` を押している間
    @Published private(set) var samplerEraseHeld = false
    /// トラックごとの選択パッド（Last-Hit 追従）
    @Published private(set) var selectedNotes: [Int: UInt8] = [:]
    /// ERASE 中に叩かれ、消しゴムが掛かっているパッド
    @Published private(set) var eraseArmed: [Int: Set<UInt8>] = [:]

    var isEraseActive: Bool { uiEraseHeld || samplerEraseHeld }

    // MARK: 注入（AppState が配線、テストは差し替える）

    var tempo: () -> Double = { 120 }
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// `▶ Play` で回り始める拍（Story 再生中ならその拍）
    var startBeat: () -> Double = { 0 }
    /// 席へ MIDI を送る（シーケンサー自身の発音。router を通らないので Overdub に混ざらない）
    var send: (Int, [UInt8]) -> Void = { _, _ in }
    /// FLOW の `A1–A8` のように、打鍵が操作子で発音・刻印の対象でないノート
    var isControlNote: (Int, UInt8) -> Bool = { _, _ in false }
    /// Story がこのトラックの投影を再生中（二重発音を避けて Orbits からは鳴らさない）
    var isTrackSuppressed: (Int) -> Bool = { _ in false }
    /// 永続状態が変わった（常時保存へ）
    var onChange: () -> Void = {}
    /// `Finger Sampler 50` へ状態を写す
    var onSamplerSync: (Int, SamplerSync) -> Void = { _, _ in }

    struct SamplerSync: Equatable {
        var recording: Bool?
        var quantize: FlowQuantize?
        var cycle: FlowCycle?
    }

    static let tickInterval: TimeInterval = 1.0 / 250
    /// 打点ドットの減衰点灯の長さ
    static let flashSeconds: TimeInterval = 0.18

    // MARK: 内部状態

    private var anchorUptime: TimeInterval = 0
    private var anchorBeat = 0.0
    private var anchorTempo = 120.0
    /// 最後に処理し終えた拍（`[lastBeat, 次の拍)` を次の tick で処理する）
    private(set) var lastBeat = 0.0
    private var pendingOffs: [PendingOff] = []
    private var justRecorded: [SkipKey] = []
    /// 打点ドットの最終発音時刻（画面の減衰点灯用。publish しない — TimelineView が読む）
    private(set) var flashes: [FlashKey: TimeInterval] = [:]
    private var timer: Timer?

    /// `P01 Maple` の `LinkGroup`（`A1→H1`, `A4→S1`, `A7→A2`）同時送信の抑止窓（秒）
    static let linkGroupWindowSeconds: TimeInterval = FgdpLinkGroupFilter.windowSeconds

    private struct PendingOff {
        let track: Int
        let note: UInt8
        let beat: Double
    }

    private struct SkipKey: Equatable {
        let track: Int
        let note: UInt8
        let beat: Double
    }

    struct FlashKey: Hashable {
        let track: Int
        let note: UInt8
        let phaseKey: Int

        init(track: Int, note: UInt8, phase: Double) {
            self.track = track
            self.note = note
            phaseKey = Int((DrumOrbitMath.normalized(phase) * 100_000).rounded())
        }
    }

    // MARK: 文書

    func document(for track: Int) -> DrumOrbitDocument { bank.document(for: track) }

    func restore(_ bank: DrumOrbitBank) {
        guard bank != self.bank else { return }
        self.bank = bank
    }

    private func edit(_ track: Int, _ change: (inout DrumOrbitDocument) -> Void) {
        var next = bank
        next.update(track, change)
        guard next != bank else { return }
        bank = next
        onChange()
    }

    func selectedNote(for track: Int) -> UInt8? { selectedNotes[track] }

    // MARK: 時計

    /// 時刻 → 拍（再生中のみ意味を持つ）
    func beat(at uptime: TimeInterval) -> Double {
        anchorBeat + (uptime - anchorUptime) * anchorTempo / 60
    }

    /// 画面用の現在拍（停止中は最後の拍で止まる）
    func displayBeat(at uptime: TimeInterval) -> Double {
        isPlaying ? beat(at: uptime) : lastBeat
    }

    func play() {
        guard !isPlaying else { return }
        let start = startBeat()
        anchorUptime = now()
        anchorBeat = start.isFinite ? max(0, start) : 0
        anchorTempo = sanitizedTempo()
        lastBeat = anchorBeat
        pendingOffs.removeAll()
        justRecorded.removeAll()
        isPlaying = true
        startTimer()
    }

    func stop() {
        guard isPlaying else { return }
        isPlaying = false
        timer?.invalidate()
        timer = nil
        for off in pendingOffs { send(off.track, [0x80, off.note, 0]) }
        pendingOffs.removeAll()
        justRecorded.removeAll()
        if isRecording { setRecording(false) }
    }

    func togglePlay() { isPlaying ? stop() : play() }

    /// テンポが変わる直前に呼ぶ（それまでの拍を確定させる）
    func tempoWillChange() {
        guard isPlaying else { return }
        reanchor(at: now())
    }

    private func sanitizedTempo() -> Double {
        let bpm = tempo()
        return bpm.isFinite && bpm > 0 ? bpm : 120
    }

    private func reanchor(at uptime: TimeInterval) {
        anchorBeat = beat(at: uptime)
        anchorUptime = uptime
        anchorTempo = sanitizedTempo()
    }

    private func startTimer() {
        timer?.invalidate()
        let timer = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func tick() {
        guard isPlaying else { return }
        let uptime = now()
        let target = beat(at: uptime)
        reanchor(at: uptime)
        advance(to: target, at: uptime)
    }

    // MARK: 再生の本体

    /// `[lastBeat, beat)` を処理する: Note Off → ERASE → 発音
    func advance(to beat: Double, at uptime: TimeInterval? = nil) {
        guard isPlaying, beat.isFinite, beat > lastBeat else { return }
        let from = lastBeat
        let stamp = uptime ?? now()

        // 1. 期限の来た Note Off
        let due = pendingOffs.filter { $0.beat <= beat }
        pendingOffs.removeAll { $0.beat <= beat }
        for off in due { send(off.track, [0x80, off.note, 0]) }

        // 2. ERASE（発音より先に消す — 消した打点を鳴らさない）
        if isEraseActive { erasePass(from: from, to: beat) }

        // 3. 発音
        for document in bank.documents {
            let track = document.trackIndex
            if isTrackSuppressed(track) { continue }
            for note in document.notes {
                // ⚠️ FLOW の A1–A8 は操作子。鳴らすとサンプラーが「押された」と解釈する（A4 で Rec が切り替わる等）
                if isControlNote(track, note) { continue }
                let orbit = document.orbit(for: note)
                for occurrence in orbit.events(from: from, to: beat) {
                    if consumeSkip(track: track, note: note, beat: occurrence.beat) { continue }
                    send(track, [0x90, note, occurrence.velocity])
                    pendingOffs.append(PendingOff(
                        track: track, note: note, beat: occurrence.beat + occurrence.durationBeats))
                    flashes[FlashKey(track: track, note: note, phase: orbit.hits[occurrence.hitIndex].phase)] = stamp
                }
            }
        }
        lastBeat = beat
        justRecorded.removeAll { $0.beat < beat - 1 }
        flashes = flashes.filter { stamp - $0.value < 1 }
    }

    private func erasePass(from: Double, to: Double) {
        var next = bank
        var erased = 0
        for (track, notes) in eraseArmed {
            next.update(track) { document in
                for note in notes {
                    document.update(note) { orbit in
                        if to - from >= orbit.cycleBeats {
                            erased += orbit.hits.count
                            orbit.hits.removeAll()
                        } else {
                            erased += orbit.erase(sweptFrom: orbit.phase(atBeat: from), to: orbit.phase(atBeat: to))
                        }
                    }
                }
            }
        }
        guard erased > 0 else { return }
        bank = next
        onChange()
    }

    private func consumeSkip(track: Int, note: UInt8, beat: Double) -> Bool {
        guard let index = justRecorded.firstIndex(where: {
            $0.track == track && $0.note == note && abs($0.beat - beat) < 1e-6
        }) else { return false }
        justRecorded.remove(at: index)
        return true
    }

    // MARK: 実演奏（Overdub / ERASE / Last-Hit）

    /// Drum 経路の実演奏（Note On / Off）。`time` = router が受けた時刻（systemUptime）。
    /// FGDP-50 の `LinkGroup` 8ms 同時ゴーストは上流の `MIDIRouter.routeFingerDrum` で除外済み。
    func padInput(track: Int, status: UInt8, note: UInt8, velocity: UInt8, time: TimeInterval) {
        guard note < 128, status & 0xf0 == 0x90, velocity > 0 else { return }
        guard !isControlNote(track, note) else { return }
        select(track: track, note: note)
        if isEraseActive {
            eraseArmed[track, default: []].insert(note)
            return
        }
        guard isRecording, isPlaying else { return }
        record(track: track, note: note, velocity: velocity, atBeat: beat(at: time), uptime: time)
    }

    /// 拍 `beat` の打鍵を刻む（テストからも直接呼ぶ）
    func record(track: Int, note: UInt8, velocity: UInt8, atBeat beat: Double, uptime: TimeInterval? = nil) {
        var stored: OrbitHit?
        var cycleBeats = 4.0
        edit(track) { document in
            let quantize = document.quantize
            document.update(note) { orbit in
                cycleBeats = orbit.cycleBeats
                stored = orbit.record(rawPhase: orbit.phase(atBeat: beat), velocity: velocity, quantize: quantize)
            }
        }
        guard let stored else { return }
        // 刻んだ打点の「打鍵に最も近い 1 回」を、events と同じ式で拍に直して飛ばす
        let cycleIndex = Int(floor(beat / cycleBeats))
        let candidates = (cycleIndex - 1...cycleIndex + 1).map { (Double($0) + stored.phase) * cycleBeats }
        if let nearest = candidates.min(by: { abs($0 - beat) < abs($1 - beat) }),
           !justRecorded.contains(where: { $0.track == track && $0.note == note && abs($0.beat - nearest) < 1e-6 }) {
            justRecorded.append(SkipKey(track: track, note: note, beat: nearest))
        }
        flashes[FlashKey(track: track, note: note, phase: stored.phase)] = uptime ?? now()
    }

    // MARK: Finger Sampler 50 の A4–A7

    func handleTransport(_ action: FlowTransportAction, track: Int) {
        switch action {
        case let .orbitRecord(on):
            setRecording(on, fromSampler: true)
        case let .eraseHeld(held):
            samplerEraseHeld = held
            if !isEraseActive { eraseArmed.removeAll() }
        case let .quantize(quantize):
            edit(track) { $0.quantize = quantize }
        case let .cycle(cycle):
            guard let note = selectedNotes[track] else { return }
            edit(track) { $0.update(note) { $0.setCycle(cycle) } }
        }
    }

    // MARK: 画面の操作

    func setRecording(_ on: Bool, fromSampler: Bool = false) {
        if isRecording != on { isRecording = on }
        if on && !isPlaying { play() }
        if !fromSampler {
            for track in syncTracks { onSamplerSync(track, SamplerSync(recording: on)) }
        }
    }

    func toggleRecording() { setRecording(!isRecording) }

    /// 画面の `⌫ Erase`。入れた時点の選択パッドに消しゴムを掛ける
    func setUIErase(_ on: Bool, track: Int) {
        uiEraseHeld = on
        if on, let note = selectedNotes[track] {
            eraseArmed[track, default: []].insert(note)
        }
        if !isEraseActive { eraseArmed.removeAll() }
    }

    /// パッドを選ぶ（画面のクリック / Last-Hit）。サンプラーの CYCLE の起点もそのパッドの周期へ
    func select(track: Int, note: UInt8) {
        if selectedNotes[track] != note { selectedNotes[track] = note }
        onSamplerSync(track, SamplerSync(cycle: document(for: track).orbit(for: note).cycle))
    }

    func setQuantize(_ quantize: FlowQuantize, track: Int) {
        edit(track) { $0.quantize = quantize }
        onSamplerSync(track, SamplerSync(quantize: quantize))
    }

    func setLayout(_ layout: DrumOrbitLayout, track: Int) { edit(track) { $0.layout = layout } }
    func setMirrored(_ mirrored: Bool, track: Int) { edit(track) { $0.mirrored = mirrored } }

    func setCycle(_ cycle: FlowCycle, track: Int, note: UInt8) {
        edit(track) { $0.update(note) { $0.setCycle(cycle) } }
        if selectedNotes[track] == note { onSamplerSync(track, SamplerSync(cycle: cycle)) }
    }

    func setSteps(_ steps: Int, track: Int, note: UInt8) { edit(track) { $0.update(note) { $0.setSteps(steps) } } }
    func setMuted(_ muted: Bool, track: Int, note: UInt8) { edit(track) { $0.update(note) { $0.muted = muted } } }
    func toggleStep(_ step: Int, track: Int, note: UInt8, velocity: UInt8 = 100) {
        edit(track) { $0.update(note) { $0.toggleStep(step, velocity: velocity) } }
    }

    func setVelocity(_ velocity: UInt8, track: Int, note: UInt8, hitIndex: Int) {
        edit(track) { document in
            document.update(note) { orbit in
                guard orbit.hits.indices.contains(hitIndex) else { return }
                orbit.hits[hitIndex].velocity = min(max(velocity, 1), 127)
            }
        }
    }

    func clearPad(track: Int, note: UInt8) { edit(track) { $0.update(note) { $0.hits.removeAll() } } }
    func clearAll(track: Int) { edit(track) { $0.clearAll() } }

    /// パッドマップ自動移行に合わせてトラック内のオービット・選択ノート・消しゴム対象を張り替える
    func remapNotes(track: Int, from oldMap: FgdpPadMap, to newMap: FgdpPadMap) {
        guard oldMap != newMap else { return }
        if let sel = selectedNotes[track], let pad = oldMap.pad(forNote: sel) {
            selectedNotes[track] = newMap.note(for: pad)
        }
        if let armed = eraseArmed[track], !armed.isEmpty {
            eraseArmed[track] = Set(armed.map { note in
                oldMap.pad(forNote: note).map { newMap.note(for: $0) } ?? note
            })
        }
        edit(track) { $0.remapNotes(from: oldMap, to: newMap) }
    }

    /// 試聴（Option+クリック / 試打ボタン）
    func audition(track: Int, note: UInt8, velocity: UInt8 = 100) {
        guard !isControlNote(track, note) else { return }
        send(track, [0x90, note, velocity])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.send(track, [0x80, note, 0])
        }
    }

    /// サンプラーへ写すトラック（文書のあるトラック + Drum 席）
    private var syncTracks: [Int] {
        Array(Set(bank.documents.map(\.trackIndex) + [StoryDocument.drumTrackIndex])).sorted()
    }

    // MARK: 画面の読み出し

    /// 打点ドットの輝度（0...1）。発音から `flashSeconds` で静かに減衰する
    func flashLevel(track: Int, note: UInt8, phase: Double, at uptime: TimeInterval) -> Double {
        guard let fired = flashes[FlashKey(track: track, note: note, phase: phase)] else { return 0 }
        let age = uptime - fired
        guard age >= 0, age < Self.flashSeconds else { return 0 }
        return 1 - age / Self.flashSeconds
    }
}

// MARK: - Story への投影

extension StoryDocument {
    /// 投影の上限（Story がこれより長くても、ここで打ち切る）
    static let maxDrumOrbitLayerBeats = 1024.0

    static func drumOrbitPatternID(track: Int) -> String { "drum-orbits-\(track)" }
    static func drumOrbitLayerID(track: Int) -> String { "drum-orbits-\(track)-layer" }

    /// このトラックの投影が Story から再生される状態か
    func referencesDrumOrbitProjection(track: Int) -> Bool {
        let id = Self.drumOrbitPatternID(track: track)
        return steps.contains { $0.patternID == id } || overrides.contains { $0.overridePatternID == id }
    }

    /// オービットの打点群を Drum トラックの `.midi` パターンへ書き出し、Story の頭から全長を覆う
    /// **layer Override** で重ねる（Step の後ろに並べない — 他のトラックと同時に鳴る）。
    /// 長さ = 周期の最小公倍数（≤ 16 小節）と Story 全長の長い方（上限 `maxDrumOrbitLayerBeats`）。
    /// 打点が無ければパターンと参照を取り除く。何度呼んでも 1 組だけ
    mutating func upsertDrumOrbitProjection(_ orbit: DrumOrbitDocument) {
        let id = Self.drumOrbitPatternID(track: orbit.trackIndex)
        patterns.removeAll { $0.id == id }
        steps.removeAll { $0.patternID == id }
        overrides.removeAll { $0.overridePatternID == id }
        guard orbit.hasHits else { return }
        let storyLength = totalStoryBeats
        let length = min(max(orbit.projectionLengthBeats, storyLength), Self.maxDrumOrbitLayerBeats)
        patterns.append(Pattern(
            id: id, name: "Drum Pad Orbits", trackIndex: orbit.trackIndex, lengthBeats: length,
            kind: .midi(notes: orbit.projectedNotes(lengthBeats: length))))
        overrides.append(StoryOverride(
            id: Self.drumOrbitLayerID(track: orbit.trackIndex), startBeat: 0, lengthBeats: length,
            overridePatternID: id, mode: .layer))
    }

    /// 指定トラックの `.midi` パターンのノート番号をパッドマップ移行に合わせて張り替える（変更があれば `true`）
    @discardableResult
    mutating func remapTrackNotes(track: Int, from oldMap: FgdpPadMap, to newMap: FgdpPadMap) -> Bool {
        guard oldMap != newMap else { return false }
        var changed = false
        for index in patterns.indices where patterns[index].trackIndex == track {
            guard case var .midi(notes) = patterns[index].kind else { continue }
            var patternChanged = false
            for noteIndex in notes.indices {
                if let pad = oldMap.pad(forNote: notes[noteIndex].note) {
                    let mapped = newMap.note(for: pad)
                    if mapped != notes[noteIndex].note {
                        notes[noteIndex].note = mapped
                        patternChanged = true
                    }
                }
            }
            if patternChanged {
                notes.sort { ($0.beat, $0.note) < ($1.beat, $1.note) }
                patterns[index].kind = .midi(notes: notes)
                changed = true
            }
        }
        return changed
    }
}
