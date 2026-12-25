//! **SP-303 ハンズオン・フロー**（Blueprint §4、案 A: FGDP-50 単体で完結）の純粋ステートマシン。
//!
//! 入力は正規化済みのパッドイベント（Note On / Note Off / Poly AT / 時刻 tick）、出力は
//! AU が実行する効果（`Effect`）の列。音・ファイル・スレッドには一切触れないので、
//! 単体テストで状態遷移をすべて検証できる。
//!
//! | パッド | FLOW での役割 |
//! |---|---|
//! | `A1` | SOURCE PLAY / STOP — セッション録音の試聴 |
//! | `A2` | MARK — 試聴中は 1 回目 Start / 2 回目 End、停止中は波形の選択範囲 → 割当待機 |
//! | `A3` | RESAMPLE — 1 回目で録音開始、2 回目で WAV 書き出し → 割当待機 |
//! | `A4` | ORBIT REC（Slice B へ通知） |
//! | `A5` | ERASE — 押している間だけ（`9n kk 00` / `8n` で離す） |
//! | `A6` | QUANTIZE 巡回 |
//! | `A7` | CYCLE 巡回 |
//! | `A8` | FLOW → PLAY |
//!
//! PLAY では 26 パッドすべてが発音し、`A8` の Poly AT `>= 100` を約 1 秒保つと FLOW に戻る。

import Foundation

/// Slice B（Drum Pad Orbits）が購読するトランスポート操作
enum FlowTransportAction: Equatable, Sendable {
    case orbitRecord(Bool)
    case eraseHeld(Bool)
    case quantize(FlowQuantize)
    case cycle(FlowCycle)
}

struct SP303Flow: Equatable, Sendable {
    // MARK: 状態

    var mode: SamplerSurfaceMode = .flow
    var padMap: FgdpPadMap = .p07
    /// A1 の試聴が鳴っているか（AU の実状態を `auditionStopped()` で同期する）
    private(set) var auditioning = false
    private(set) var markStart: Int?
    private(set) var markEnd: Int?
    private(set) var waitingPadForChop = false
    private(set) var resampling = false
    private(set) var waitingPadForResample = false
    private(set) var isEraseHeld = false
    private(set) var orbitRecording = false
    var quantize: FlowQuantize = .off
    var cycle: FlowCycle = .bar1
    /// Last-Hit Auto-Focus（直前に叩いた / UI で選んだパッド）
    var focusedPad: FgdpPadID?
    /// Pad Learn の進み（nil = 学習していない）。`FgdpPadID.allCases` の添字
    private(set) var learnIndex: Int?
    /// 直前の学習打鍵を受理した時刻（80ms 未満の同時バースト / LinkGroup を弾く）
    private(set) var lastLearnTime: TimeInterval?
    /// 今回の `startLearn()` セッションで割り当て済みのノート番号（NoteRepeat / チャタリング防御）
    private(set) var learnedNotes: Set<UInt8> = []
    /// A8 の強押しが始まった時刻（PLAY → FLOW の長押し判定）
    private(set) var a8PressureSince: TimeInterval?

    /// A8 の強押しと見なす Poly AT の値と、保つ時間
    static let returnPressure: UInt8 = 100
    static let returnHoldSeconds: TimeInterval = 1.0
    /// Pad Learn の同時バースト（LinkGroup / クロストーク）無視窓（秒）
    static let learnDebounceSeconds: TimeInterval = 0.08

    // MARK: 入出力

    enum Input: Equatable, Sendable {
        case noteOn(UInt8, velocity: UInt8)
        case noteOff(UInt8)
        case pressure(UInt8, value: UInt8, at: TimeInterval)
        case tick(TimeInterval)
    }

    /// 判断に要る AU 側の事実（試聴の位置・波形の選択）
    struct Context {
        /// 試聴中ならその位置（フレーム）
        var auditionPosition: Int?
        /// 波形の選択（フレーム、start < end）
        var selection: (start: Int, end: Int)?
        /// ゼロクロス / トランジェントの頭出し補正
        var snap: (Int) -> Int = { $0 }
        /// イベント時刻（秒。`nil` のときは時間デバウンスを省略し、既割当ノートの重複のみ防ぐ）
        var now: TimeInterval?

        init(auditionPosition: Int? = nil, selection: (start: Int, end: Int)? = nil,
             snap: @escaping (Int) -> Int = { $0 }, now: TimeInterval? = nil) {
            self.auditionPosition = auditionPosition
            self.selection = selection
            self.snap = snap
            self.now = now
        }
    }

    enum Effect: Equatable, Sendable {
        case audition(play: Bool)
        case marked(start: Int, end: Int?)
        case assignSlice(FgdpPadID, start: Int, end: Int)
        case startResample
        case finishResample
        case assignResample(FgdpPadID)
        /// 割当直後に音を確認する（ゲートで止めた打鍵を鳴らし直す）
        case retrigger(FgdpPadID, velocity: UInt8)
        case transport(FlowTransportAction)
        case modeChanged(SamplerSurfaceMode)
        case focus(FgdpPadID)
        case learned(FgdpPadID, note: UInt8)
        case learnFinished
    }

    /// 核（LLMSSetGate）へ渡すゲート
    var gate: (flowMode: Bool, armPads: Bool, learn: Bool) {
        (mode == .flow, waitingPadForChop || waitingPadForResample, learnIndex != nil)
    }

    /// いま A1–A8 が操作子か
    func isControl(_ pad: FgdpPadID) -> Bool { mode == .flow && pad.isTopRow }

    mutating func handle(_ input: Input, context: Context = Context()) -> [Effect] {
        switch input {
        case let .noteOn(note, velocity):
            if let index = learnIndex { return learn(note: note, index: index, now: context.now) }
            guard let pad = padMap.pad(forNote: note) else { return [] }
            if isControl(pad) { return control(pad, context: context) }
            return hit(pad, velocity: velocity)
        case let .noteOff(note):
            guard let pad = padMap.pad(forNote: note) else { return [] }
            if pad == .a8 { a8PressureSince = nil }
            if pad == .a5, isControl(pad), isEraseHeld {
                isEraseHeld = false
                return [.transport(.eraseHeld(false))]
            }
            return []
        case let .pressure(note, value, time):
            guard mode == .play, padMap.pad(forNote: note) == .a8 else { return [] }
            if value >= Self.returnPressure {
                if a8PressureSince == nil { a8PressureSince = time }
            } else {
                a8PressureSince = nil
            }
            return checkReturn(at: time)
        case let .tick(time):
            return checkReturn(at: time)
        }
    }

    // MARK: 個別の遷移

    private mutating func hit(_ pad: FgdpPadID, velocity: UInt8) -> [Effect] {
        focusedPad = pad
        if waitingPadForChop, let start = markStart, let end = markEnd {
            waitingPadForChop = false
            return [.assignSlice(pad, start: start, end: end), .retrigger(pad, velocity: velocity), .focus(pad)]
        }
        if waitingPadForResample {
            waitingPadForResample = false
            return [.assignResample(pad), .retrigger(pad, velocity: velocity), .focus(pad)]
        }
        return [.focus(pad)]
    }

    private mutating func control(_ pad: FgdpPadID, context: Context) -> [Effect] {
        switch pad {
        case .a1:
            auditioning.toggle()
            return [.audition(play: auditioning)]
        case .a2:
            return mark(context: context)
        case .a3:
            if resampling {
                resampling = false
                return [.finishResample]
            }
            resampling = true
            waitingPadForResample = false
            return [.startResample]
        case .a4:
            orbitRecording.toggle()
            return [.transport(.orbitRecord(orbitRecording))]
        case .a5:
            isEraseHeld = true
            return [.transport(.eraseHeld(true))]
        case .a6:
            quantize = quantize.next
            return [.transport(.quantize(quantize))]
        case .a7:
            cycle = cycle.next
            return [.transport(.cycle(cycle))]
        case .a8:
            return setMode(.play)
        default:
            return []
        }
    }

    private mutating func mark(context: Context) -> [Effect] {
        if let position = context.auditionPosition {
            let snapped = max(0, context.snap(position))
            if let start = markStart, markEnd == nil {
                // 2 回目: End。逆向きに打ったら入れ替える
                let (lo, hi) = snapped >= start ? (start, snapped) : (snapped, start)
                guard hi > lo else { return [] }
                markStart = lo
                markEnd = hi
                waitingPadForChop = true
                waitingPadForResample = false
                return [.marked(start: lo, end: hi)]
            }
            // 1 回目（またはやり直し）: Start
            markStart = snapped
            markEnd = nil
            waitingPadForChop = false
            return [.marked(start: snapped, end: nil)]
        }
        // 停止中: 波形の選択範囲をそのまま割当待機へ
        guard let selection = context.selection, selection.end > selection.start else { return [] }
        markStart = selection.start
        markEnd = selection.end
        waitingPadForChop = true
        waitingPadForResample = false
        return [.marked(start: selection.start, end: selection.end)]
    }

    private mutating func checkReturn(at time: TimeInterval) -> [Effect] {
        guard mode == .play, let since = a8PressureSince, time - since >= Self.returnHoldSeconds else {
            return []
        }
        a8PressureSince = nil
        return setMode(.flow)
    }

    private mutating func learn(note: UInt8, index: Int, now: TimeInterval?) -> [Effect] {
        // (a) 直前の学習打鍵から 80ms 未満の同時バースト（LinkGroup / クロストークの 2 音目）を無視
        if let now, let last = lastLearnTime, now - last < Self.learnDebounceSeconds {
            return []
        }
        // (b) 今回のセッションで既に前パッドへ割り当て済みのノート番号（NoteRepeat 連打等）を無視
        if learnedNotes.contains(note) {
            return []
        }
        let pads = FgdpPadID.allCases
        let pad = pads[index]
        padMap.learn(pad, note: note)
        learnedNotes.insert(note)
        if let now { lastLearnTime = now }
        let next = index + 1
        if next >= pads.count {
            learnIndex = nil
            lastLearnTime = nil
            learnedNotes.removeAll()
            return [.learned(pad, note: note), .learnFinished]
        }
        learnIndex = next
        return [.learned(pad, note: note)]
    }

    // MARK: AU / UI からの操作

    mutating func setMode(_ newMode: SamplerSurfaceMode) -> [Effect] {
        guard mode != newMode else { return [] }
        mode = newMode
        a8PressureSince = nil
        if newMode == .play {
            // 操作子が消えるので、押しっぱなしの ERASE は離したことにする
            var effects: [Effect] = [.modeChanged(.play)]
            if isEraseHeld {
                isEraseHeld = false
                effects.append(.transport(.eraseHeld(false)))
            }
            return effects
        }
        return [.modeChanged(.flow)]
    }

    /// Drum Pad Orbits 側の状態を写す（画面の ● Rec / Quantize や、フォーカスしたパッドの周期）。
    /// 次の `A4` / `A6` / `A7` がこの値から巡回する（双方向同期）
    mutating func syncOrbit(recording: Bool? = nil, quantize: FlowQuantize? = nil, cycle: FlowCycle? = nil) {
        if let recording { orbitRecording = recording }
        if let quantize { self.quantize = quantize }
        if let cycle { self.cycle = cycle }
    }

    @discardableResult
    mutating func startLearn() -> [Effect] {
        learnIndex = 0
        lastLearnTime = nil
        learnedNotes.removeAll()
        a8PressureSince = nil
        guard isEraseHeld else { return [] }
        isEraseHeld = false
        return [.transport(.eraseHeld(false))]
    }

    mutating func cancelLearn() {
        learnIndex = nil
        lastLearnTime = nil
        learnedNotes.removeAll()
    }

    /// パッドマップを差し替える（学習中・`A5` ERASE 押下中なら安全に解放して張り付きを防ぐ）
    @discardableResult
    mutating func replacePadMap(_ map: FgdpPadMap) -> [Effect] {
        cancelLearn()
        padMap = map
        a8PressureSince = nil
        guard isEraseHeld else { return [] }
        isEraseHeld = false
        return [.transport(.eraseHeld(false))]
    }

    /// Pad Learn で次に叩くパッド
    var learningPad: FgdpPadID? { learnIndex.map { FgdpPadID.allCases[$0] } }

    /// 試聴が素材の終わりまで行って止まった / UI で止めた
    mutating func auditionStopped() { auditioning = false }
    mutating func auditionStarted() { auditioning = true }

    /// 再サンプリングを書き出せなかった（無音・失敗）
    mutating func resampleFailed() {
        resampling = false
        waitingPadForResample = false
    }

    /// 書き出しが済んだ → 次に叩いた下部パッドへ割り当てる
    mutating func resampleReady() { waitingPadForResample = true }

    /// 割当待機をやめる（UI の取り消し）
    mutating func cancelWaiting() {
        waitingPadForChop = false
        waitingPadForResample = false
    }

    /// 人が読む現在の状態（上部バーに出す）
    var statusText: String {
        if let pad = learningPad { return "PAD LEARN: \(pad.rawValue) を叩いて登録…" }
        if resampling { return "RESAMPLE REC… もう一度 A3 で書き出し" }
        if waitingPadForResample { return "RESAMPLE: 下のパッドを叩いて割当待機中…" }
        if waitingPadForChop { return "MARK: 下のパッドを叩いて割当待機中…" }
        if markStart != nil, markEnd == nil { return "MARK: Start を打った — もう一度 A2 で End" }
        if isEraseHeld { return "ERASE HOLD" }
        if auditioning { return "SOURCE PLAY — A2 で MARK" }
        return mode == .flow ? "FLOW" : "PLAY — A8 を強く押し続けて FLOW へ"
    }
}
