// mem_1CiRNR6Xryoeq82wTMtbMH
//! VCM × ROTO DAW/MIX（`02 0A 07`）の動的投影。
//!
//! バイト列の正本は creo-ui `packages/inspector/src/vcm.rs`（実機 FW 3.3.0 で確認済み）。
//! 期待値は**実装の定数を使わず直書き**する — 同じ定数を両辺に置くと誤りごと一致する。

import AppKit
import AudioToolbox
import Foundation
import RotoKit
import SwiftUI
import Testing

@testable import Ladyland

private func roto(_ body: UInt8...) -> [UInt8] { [0xF0, 0x00, 0x22, 0x03, 0x02] + body + [0xF7] }

private func column(
    _ name: String, color: UInt8 = 22, motor: Double? = 0, lit: Bool = false
) -> RotoMixColumnSpec {
    .init(occupied: true, lcdAscii12: name, colorIndex: color, motorNorm: motor, buttonLit: lit)
}

private func columns(_ filled: RotoMixColumnSpec...) -> [RotoMixColumnSpec] {
    filled + Array(repeating: .empty, count: 8 - filled.count)
}

@Suite("ROTO DAW/MIX — track バッチ")
struct RotoMixBatchTests {
    @Test("04 → 05 → 07×8 → 08 をバイト単位で固定する")
    func batchBytes() {
        let batch = encodeMixTrackBatch(columns(column("CUTOFF", color: 5), column("RESO", color: 81)))
        #expect(batch.count == 11)
        #expect(batch[0] == roto(0x0A, 0x04, 0x00, 0x08))
        #expect(batch[1] == roto(0x0A, 0x05, 0x00, 0x00))
        #expect(batch[2] == roto(
            0x0A, 0x07, 0x00, 0x00,
            0x43, 0x55, 0x54, 0x4F, 0x46, 0x46, 0, 0, 0, 0, 0, 0, 0, 5, 0x00))
        #expect(batch[3] == roto(
            0x0A, 0x07, 0x00, 0x01,
            0x52, 0x45, 0x53, 0x4F, 0, 0, 0, 0, 0, 0, 0, 0, 0, 81, 0x00), "列ごとに色が違う")
        for index in 2..<8 {
            #expect(batch[2 + index] == roto(
                0x0A, 0x07, 0x00, UInt8(index), 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 70, 0x00),
                "空席は無名 + 黒（70）")
        }
        #expect(batch[10] == roto(0x0A, 0x08))
    }

    @Test("名前は印字 ASCII だけ 12 字・色は 82 で頭打ち・列が足りなくても 8 列")
    func clampsPayload() {
        let batch = encodeMixTrackBatch([column("音 Filter\u{7F}Cutoff Long", color: 200)])
        #expect(batch.count == 11)
        #expect(Array(batch[2][9..<22]) == Array(" FilterCutof".utf8) + [0])
        #expect(batch[2][22] == 82)
    }

    @Test("MIX 面の ◀ ▶ を生かすため、canPrev / canNext に応じて仮想窓（0A 04 / 05 / 07 index）を張る")
    func virtualWindowBounds() {
        let single = encodeMixTrackBatch(columns(column("A")), canPrev: false, canNext: false)
        #expect(single[0] == roto(0x0A, 0x04, 0x00, 0x08))
        #expect(single[1] == roto(0x0A, 0x05, 0x00, 0x00))
        #expect(single[2][7...8] == [0x00, 0x00])

        let head = encodeMixTrackBatch(columns(column("A")), canPrev: false, canNext: true)
        #expect(head[0] == roto(0x0A, 0x04, 0x00, 0x10))
        #expect(head[1] == roto(0x0A, 0x05, 0x00, 0x00))
        #expect(head[2][7...8] == [0x00, 0x00])

        let middle = encodeMixTrackBatch(columns(column("A")), canPrev: true, canNext: true)
        #expect(middle[0] == roto(0x0A, 0x04, 0x00, 0x18))
        #expect(middle[1] == roto(0x0A, 0x05, 0x00, 0x08))
        #expect(middle[2][7...8] == [0x00, 0x08])
        #expect(middle[9][7...8] == [0x00, 0x0F])

        let tail = encodeMixTrackBatch(columns(column("A")), canPrev: true, canNext: false)
        #expect(tail[0] == roto(0x0A, 0x04, 0x00, 0x10))
        #expect(tail[1] == roto(0x0A, 0x05, 0x00, 0x08))
        #expect(tail[2][7...8] == [0x00, 0x08])
    }
}

@Suite("ROTO DAW/MIX — 握手と差分投影")
struct RotoMixProjectorTests {
    private let idle = [Bool](repeating: false, count: 8)

    private func ready() -> RotoMixProjector {
        var projector = RotoMixProjector()
        _ = projector.handleInboundSysEx(roto(0x0C, 0x01, 0x00))
        return projector
    }

    private func project(
        _ projector: inout RotoMixProjector, _ specs: [RotoMixColumnSpec], at now: TimeInterval = 0
    ) -> (sysEx: [[UInt8]], rawMIDI: [[UInt8]]) {
        projector.pendingProjection(
            columns: specs, transportLEDs: idle, canPrev: false, canNext: false, now: now)
    }

    @Test("DAW_START は接続ごとに 1 回だけ")
    func startsOnce() {
        var projector = RotoMixProjector()
        #expect(projector.pendingHandshakeStart() == roto(0x0A, 0x01))
        #expect(projector.pendingHandshakeStart() == nil)
        projector.resetConnection()
        #expect(projector.pendingHandshakeStart() == roto(0x0A, 0x01), "挿し直したら再び名乗る")
    }

    @Test("hello / query へ正本どおり即答する")
    func answersHandshake() {
        var projector = RotoMixProjector()
        let hello = projector.handleInboundSysEx(roto(0x0A, 0x02))
        #expect(hello.replies == [roto(0x0A, 0x03, 0x02), roto(0x0C, 0x0B, 0x2F, 0x73)])
        #expect(hello.event == .protocolHandshake)
        let query = projector.handleInboundSysEx(roto(0x0A, 0x0C))
        #expect(query.replies == [roto(0x0A, 0x0D)])
        #expect(!projector.isInitialized, "応答しただけでは投影を始めない")
    }

    @Test("0A 0E / 0C 01 / 0C 02 で準備完了 — 影も捨てる", arguments: [
        [UInt8(0x0A), 0x0E], [0x0C, 0x01], [0x0C, 0x02],
    ])
    func becomesReady(command: [UInt8]) {
        var projector = RotoMixProjector()
        let frame = [0xF0, 0x00, 0x22, 0x03, 0x02] + command + [0xF7]
        #expect(project(&projector, columns(column("A"))).sysEx.isEmpty, "準備前は何も送らない")
        #expect(projector.handleInboundSysEx(frame).event == .modeReady)
        #expect(projector.isInitialized)
        #expect(project(&projector, columns(column("A"))).sysEx.count == 11)
        #expect(project(&projector, columns(column("A"))).sysEx.isEmpty)
        _ = projector.handleInboundSysEx(frame)
        #expect(project(&projector, columns(column("A"))).sysEx.count == 11, "再入場で全部塗り直す")
    }

    @Test("他社・途中切れの SysEx には反応しない")
    func ignoresForeignFrames() {
        var projector = RotoMixProjector()
        for frame: [UInt8] in [
            [], [0xF0, 0xF7], [0xF0, 0x00, 0x22, 0x03, 0x02, 0x0A, 0x02],
            [0xF0, 0x00, 0x20, 0x03, 0x02, 0x0A, 0x02, 0xF7],
        ] {
            let result = projector.handleInboundSysEx(frame)
            #expect(result.replies.isEmpty && result.event == nil)
        }
    }

    @Test("初回は全部、変化なしは 0 通、値だけなら CC 2 通")
    func sendsOnlyDifferences() {
        var projector = ready()
        let first = projector.pendingProjection(
            columns: columns(column("A", motor: 0.5, lit: true)),
            transportLEDs: [true] + idle.dropFirst(), canPrev: false, canNext: true, now: 0)
        #expect(first.sysEx.count == 11)
        #expect(first.rawMIDI.count == 16 + 8 + 8 + 2)
        #expect(Array(first.rawMIDI.prefix(2)) == [[0xBF, 12, 64], [0xBF, 44, 0]], "0.5 → 8192")
        #expect(first.rawMIDI.contains([0xBF, 20, 0x7F]))
        #expect(first.rawMIDI.contains([0xBF, 28, 0x7F]))
        #expect(first.rawMIDI.contains([0xBF, 36, 0x00]))
        #expect(first.rawMIDI.contains([0xBF, 37, 0x7F]))

        let same = projector.pendingProjection(
            columns: columns(column("A", motor: 0.5, lit: true)),
            transportLEDs: [true] + idle.dropFirst(), canPrev: false, canNext: true, now: 1)
        #expect(same.sysEx.isEmpty && same.rawMIDI.isEmpty)

        let moved = projector.pendingProjection(
            columns: columns(column("A", motor: 1, lit: true)),
            transportLEDs: [true] + idle.dropFirst(), canPrev: false, canNext: true, now: 2)
        #expect(moved.sysEx.isEmpty)
        #expect(moved.rawMIDI == [[0xBF, 12, 0x7F], [0xBF, 44, 0x7F]])
    }

    @Test("見出しが変わったらモーターと LED は値が同じでも送り直す")
    func headerChangeForcesResend() {
        var projector = ready()
        _ = project(&projector, columns(column("A", motor: 0.25, lit: true)))
        let renamed = project(&projector, columns(column("B", motor: 0.25, lit: true)))
        #expect(renamed.sysEx.count == 11)
        #expect(renamed.rawMIDI.count == 16 + 8, "Transport と矢印は変わっていない")
        let recolored = project(&projector, columns(column("B", color: 9, motor: 0.25, lit: true)))
        #expect(recolored.sysEx.count == 11, "色も見出しの一部")
        _ = project(&projector, columns())
        #expect(project(&projector, columns(column("", color: 70))).rawMIDI.count == 16 + 8,
                "見た目が同じでも、空席から割当に変われば置き直す")
    }

    @Test("14bit ノブは MSB + LSB が揃って 1 回 — 受けた値は送り返さない")
    func decodesKnob() {
        var projector = ready()
        _ = project(&projector, columns(column("A")))
        #expect(projector.handleInboundShort(status: 0xBF, data1: 45, data2: 1, now: 0) == nil, "MSB 待ち")
        #expect(projector.handleInboundShort(status: 0xBF, data1: 12, data2: 0x40, now: 0) == nil)
        #expect(projector.handleInboundShort(status: 0xBF, data1: 44, data2: 0x01, now: 0)
            == .knobTurn(slot: 0, norm: 8193.0 / 16383.0))
        let after = project(&projector, columns(column("A", motor: 8193.0 / 16383.0)), at: 5)
        #expect(!after.rawMIDI.contains { $0[1] == 12 || $0[1] == 44 })
    }

    @Test("触れている間と離して 300ms 未満はモーターを動かさない")
    func holdsMotorAgainstHand() {
        var projector = ready()
        _ = project(&projector, columns(column("A", motor: 0)))
        let target = columns(column("A", motor: 1))
        #expect(projector.handleInboundShort(status: 0xBF, data1: 52, data2: 127, now: 10)
            == .knobTouch(slot: 0, pressed: true))
        #expect(project(&projector, target, at: 60).rawMIDI.isEmpty, "触れている限り待つ")
        #expect(projector.nextMotorRelease(after: 60) == nil, "離すまで起きる必要はない")
        _ = projector.handleInboundShort(status: 0xBF, data1: 52, data2: 0, now: 100)
        #expect(project(&projector, target, at: 100.299).rawMIDI.isEmpty)
        let release = projector.nextMotorRelease(after: 100.299)
        #expect(release == 100 + 0.3)
        #expect(project(&projector, target, at: release!).rawMIDI == [[0xBF, 12, 0x7F], [0xBF, 44, 0x7F]])
        #expect(projector.nextMotorRelease(after: release!) == nil)
    }

    @Test("回しただけ（touch なし）でも 300ms は逆駆動しない")
    func turningHoldsMotor() {
        var projector = ready()
        _ = project(&projector, columns(column("A", motor: 0)))
        _ = projector.handleInboundShort(status: 0xBF, data1: 12, data2: 1, now: 1)
        #expect(project(&projector, columns(column("A", motor: 1)), at: 1.2).rawMIDI.isEmpty)
        #expect(project(&projector, columns(column("A", motor: 1)), at: 1.3).rawMIDI.count == 2)
    }

    @Test("ボタン・Transport・矢印の解釈")
    func decodesButtons() {
        var projector = RotoMixProjector()
        func feed(_ cc: UInt8, _ value: UInt8, status: UInt8 = 0xBF) -> RotoMixInputEvent? {
            projector.handleInboundShort(status: status, data1: cc, data2: value, now: 0)
        }
        #expect(feed(20, 127) == .trackButton(slot: 0, pressed: true))
        #expect(feed(27, 0) == .trackButton(slot: 7, pressed: false))
        #expect(feed(28, 127) == .transportPress(index: 0))
        #expect(feed(35, 0) == nil, "Transport は押下だけ")
        #expect(feed(36, 127) == .stepArrow(delta: -1))
        #expect(feed(37, 127) == .stepArrow(delta: 1))
        #expect(feed(37, 0) == nil)
        #expect(feed(20, 127, status: 0xBE) == nil, "ch16 だけを見る")
        #expect(feed(60, 2) == nil)
    }

    @Test("握手が返らないときの安全弁")
    func forcesReady() {
        var projector = RotoMixProjector()
        projector.assumeReady()
        #expect(projector.isInitialized)
        #expect(project(&projector, columns(column("A"))).sysEx.count == 11)
    }

    @Test("0A 0A（TRANSPORT 要求）には 0A 0B 8 byte で即答し、実機側の面を記録する")
    func answersTransportAndTracksHardwareFace() {
        var projector = RotoMixProjector()
        #expect(projector.hardwareFace == .waiting)
        _ = projector.handleInboundSysEx(roto(0x0C, 0x01, 0x00, 0x00, 0x00, 0x00))
        #expect(projector.hardwareFace == .mixAll && !projector.hardwareFace.hidesVcmProjection)

        _ = projector.handleInboundSysEx(roto(0x0C, 0x02, 0x00))
        #expect(projector.hardwareFace == .mixTrackFocus && projector.hardwareFace.hidesVcmProjection)

        let transport = projector.handleInboundSysEx(roto(0x0A, 0x0A))
        #expect(transport.replies == [roto(0x0A, 0x0B, 0, 0, 0, 0, 0, 0, 0, 0)])
        #expect(projector.hardwareFace == .transport && projector.hardwareFace.hidesVcmProjection)

        _ = projector.handleInboundSysEx(roto(0x0B, 0x01))
        #expect(projector.hardwareFace == .plugin && projector.hardwareFace.hidesVcmProjection)
    }

    @Test("MIX 面の ◀ ▶（0A 06 SET_FIRST_TRACK）と ◀+▶ 同時押し（0C 05）を解釈して再投影する")
    func mixArrowsAndChordFromSysEx() {
        var projector = ready()
        _ = projector.pendingProjection(
            columns: columns(column("A")), transportLEDs: idle, canPrev: false, canNext: true, now: 0)

        // 先頭（firstTrack = 0）から ▶ → 0A 06 00 08
        let next = projector.handleInboundSysEx(roto(0x0A, 0x06, 0x00, 0x08))
        #expect(next.event == .stepArrow(delta: 1))
        // 見出し文字が同じでも、実機側の窓が動いたので必ず 11 通塗り直す
        let middleOut = projector.pendingProjection(
            columns: columns(column("A")), transportLEDs: idle, canPrev: true, canNext: true, now: 1)
        #expect(middleOut.sysEx.count == 11)

        // 中間（firstTrack = 8）から ◀ → 0A 06 00 00 / ▶ → 0A 06 00 10
        #expect(projector.handleInboundSysEx(roto(0x0A, 0x06, 0x00, 0x00)).event == .stepArrow(delta: -1))
        _ = projector.pendingProjection(
            columns: columns(column("A")), transportLEDs: idle, canPrev: true, canNext: true, now: 2)
        #expect(projector.handleInboundSysEx(roto(0x0A, 0x06, 0x00, 0x10)).event == .stepArrow(delta: 1))

        // ◀ + ▶ 同時押し（0C 05）→ 階層巡回 + 再投影
        let chord = projector.handleInboundSysEx(roto(0x0C, 0x05, 0x01))
        #expect(chord.event == .cycleLevel)
        #expect(projector.pendingProjection(
            columns: columns(column("A")), transportLEDs: idle, canPrev: true, canNext: true, now: 3
        ).sysEx.count == 11)
    }
}

@Suite("PadGestureTracker")
struct PadGestureTrackerTests {
    @Test("実機 FW 3.3.0 と同じく押下（7F）単発で即 Tap、260ms 以内の 2 打目は DoubleTap（00 解放なしで詰まらない）")
    func tapsOnPressWithoutRelease() {
        var pads = PadGestureTracker()
        #expect(pads.onButton(slot: 2, pressed: true, now: 1.00) == .tap)
        #expect(pads.onButton(slot: 2, pressed: true, now: 1.26) == .doubleTap)
        #expect(pads.onButton(slot: 2, pressed: true, now: 1.40) == .tap, "3 打目は数え直し")
        #expect(pads.onButton(slot: 2, pressed: true, now: 1.72) == .tap, "260ms を超えたら単独 Tap")
    }

    @Test("離し（00）が届く環境でも二重発火しない・範囲外は無視する")
    func ignoresReleaseAndOutOfRange() {
        var pads = PadGestureTracker()
        #expect(pads.onButton(slot: 0, pressed: true, now: 1.0) == .tap)
        #expect(pads.onButton(slot: 0, pressed: false, now: 1.05) == nil)
        #expect(pads.onButton(slot: 0, pressed: true, now: 1.15) == .doubleTap)
        #expect(pads.onButton(slot: 0, pressed: false, now: 1.20) == nil)
        #expect(pads.onButton(slot: 8, pressed: true, now: 1.0) == nil)
        #expect(pads.onButton(slot: -1, pressed: true, now: 1.0) == nil)
        #expect(pads.onButton(slot: 3, pressed: false, now: 1.0) == nil)
    }
}

@Suite("RotoVcm — 3 階層の面")
struct RotoVcmMachineTests {
    private func pad(_ target: RotoVcmPad.Target, _ name: String, active: Bool = false) -> RotoVcmPad {
        .init(target: target, label: name, lcd: name, colorIndex: 9, active: active)
    }

    private func context(page: Int = 0, tracks: Int = 3, selected: Int = 0) -> RotoVcmContext {
        var context = RotoVcmContext()
        context.stripKey = selected
        context.page = page
        context.knobs = (0..<8).map { slot in
            slot < 2
                ? RotoVcmKnob(
                    ctrl: page * 8 + slot, occupied: true, label: "K\(slot)", lcd: "K\(slot)",
                    colorIndex: 5, norm: 0.5, lit: slot == 1)
                : RotoVcmKnob(ctrl: page * 8 + slot)
        }
        context.pages = [0, 2, 5].map { pad(.page($0), "P\($0 + 1)", active: $0 == page) }
        context.tracks = (0..<tracks).map { pad(.track($0), "T\($0 + 1)", active: $0 == selected) }
        return context
    }

    private func press(
        _ vcm: inout RotoVcm, _ slot: Int, on surface: RotoSurfaceSnapshot, at now: TimeInterval
    ) -> [RotoVcmAction] {
        vcm.handle(.trackButton(slot: slot, pressed: true), on: surface, now: now)
            + vcm.handle(.trackButton(slot: slot, pressed: false), on: surface, now: now + 0.05)
    }

    @Test("Controls — 上段がそのまま実機の 8 列になる")
    func controlsColumns() {
        var vcm = RotoVcm()
        let surface = vcm.project(context(page: 2))
        #expect(surface.columns[0] == .init(
            occupied: true, lcdAscii12: "K0", colorIndex: 5, motorNorm: 0.5, buttonLit: false))
        #expect(surface.columns[1].buttonLit)
        #expect(surface.columns[2] == .empty)
        #expect(surface.canPrev && surface.canNext)
        #expect(!vcm.project(context(page: 0)).canPrev)
        #expect(!vcm.project(context(page: 7)).canNext)
        #expect(surface.lower[1].active, "下段には現在ページが見えている")
    }

    @Test("Tap = 次の段 / DoubleTap = 初期値 / 空席は無反応")
    func padGesturesOnControls() {
        var vcm = RotoVcm()
        let surface = vcm.project(context(page: 1))
        #expect(press(&vcm, 1, on: surface, at: 0) == [.advance(ctrl: 9)])
        #expect(press(&vcm, 1, on: surface, at: 0.1) == [.reset(ctrl: 9)])
        #expect(press(&vcm, 5, on: surface, at: 1).isEmpty)
        #expect(vcm.handle(.knobTurn(slot: 1, norm: 0.25), on: surface, now: 2)
            == [.turn(ctrl: 9, norm: 0.25)])
    }

    @Test("◀+▶（cycleLevel）で Controls → Tracks → Pages → Controls、一覧の空枠・選択枠 1 押しでも Controls に帰還する")
    func cycleLevelAndSingleEdgeReturn() {
        var vcm = RotoVcm()
        var surface = vcm.project(context())
        #expect(surface.level == .controls)

        // Controls → Tracks
        #expect(vcm.handle(.cycleLevel, on: surface, now: 0).isEmpty)
        surface = vcm.project(context())
        #expect(surface.level == .tracks)

        // Tracks → Pages
        #expect(vcm.handle(.cycleLevel, on: surface, now: 0.1).isEmpty)
        surface = vcm.project(context())
        #expect(surface.level == .pages)
        #expect(surface.columns.map(\.lcdAscii12).prefix(3) == ["P1", "P3", "P6"])
        #expect(surface.columns[0].motorNorm == 1 && surface.columns[0].buttonLit)
        #expect(surface.columns[1].motorNorm == 0 && !surface.columns[1].buttonLit)
        #expect(surface.columns[3] == .empty)
        #expect(vcm.handle(.knobTurn(slot: 0, norm: 1), on: surface, now: 0.2).isEmpty)

        // 空枠（slot 5）を押下（7F のみ、00 なし）しても迷子にならず Controls へ帰還する
        #expect(vcm.handle(.trackButton(slot: 5, pressed: true), on: surface, now: 0.3).isEmpty)
        #expect(vcm.level == .controls)

        // 再び Pages へ入り、押下 7F 単発でページ選択 + Controls 帰還
        vcm.enter(.pages)
        surface = vcm.project(context())
        #expect(vcm.handle(.trackButton(slot: 1, pressed: true), on: surface, now: 1.0) == [.goToPage(2)])
        #expect(vcm.level == .controls)

        // Pages → Controls（3 回目の cycleLevel）
        vcm.enter(.pages)
        surface = vcm.project(context())
        #expect(vcm.handle(.cycleLevel, on: surface, now: 2.0).isEmpty)
        #expect(vcm.level == .controls)
    }

    @Test("一覧を素早く 2 度押ししても、戻った先のパラメータを初期化しない")
    func doubleTapDoesNotLeakIntoControls() {
        var vcm = RotoVcm()
        vcm.enter(.pages)
        #expect(vcm.handle(.trackButton(slot: 1, pressed: true), on: vcm.project(context()), now: 0) == [.goToPage(2)])
        let controls = vcm.project(context(page: 2))
        #expect(vcm.handle(.trackButton(slot: 1, pressed: true), on: controls, now: 0.1) == [.advance(ctrl: 17)])
    }

    @Test("1 打目の後にページやトラックが替わったら、2 打目が DoubleTap に化けない")
    func contentChangeResetsDoubleTapWindow() {
        for changed in [context(page: 2), context(selected: 1)] {
            var vcm = RotoVcm()
            let before = vcm.project(context())
            #expect(vcm.handle(.trackButton(slot: 1, pressed: true), on: before, now: 0) == [.advance(ctrl: 1)])
            let after = vcm.project(changed)
            let expectedCtrl = changed.page * 8 + 1
            #expect(vcm.handle(.trackButton(slot: 1, pressed: true), on: after, now: 0.1) == [.advance(ctrl: expectedCtrl)])
        }
    }

    @Test("Transport 1 / 2 は階層の行き来、3 はショートカット")
    func transportTogglesLevels() {
        var vcm = RotoVcm()
        let surface = vcm.project(context())
        #expect(vcm.handle(.transportPress(index: 0), on: surface, now: 0).isEmpty)
        #expect(vcm.project(context()).transportLEDs.prefix(2) == [true, false])
        _ = vcm.handle(.transportPress(index: 1), on: surface, now: 0)
        #expect(vcm.project(context()).transportLEDs.prefix(2) == [false, true])
        _ = vcm.handle(.transportPress(index: 1), on: surface, now: 0)
        #expect(vcm.level == .controls)
        #expect(vcm.handle(.transportPress(index: 2), on: surface, now: 0) == [.shortcut])
        #expect(vcm.handle(.transportPress(index: 7), on: surface, now: 0).isEmpty)
    }

    @Test("矢印 — Controls はページ、一覧は窓。全 65 席まで届く")
    func arrowsStep() {
        var vcm = RotoVcm()
        #expect(vcm.handle(.stepArrow(delta: 1), on: vcm.project(context()), now: 0) == [.stepPage(1)])

        vcm.enter(.tracks)
        let all = context(tracks: 65, selected: 9)
        var surface = vcm.project(all)
        #expect(surface.windowIndex == 1 && surface.windowCount == 9, "選択中のトラックがある窓から始まる")
        #expect(surface.lower[1].active)
        for _ in 0..<20 {
            #expect(vcm.handle(.stepArrow(delta: 1), on: surface, now: 0).isEmpty)
            surface = vcm.project(all)
        }
        #expect(surface.windowIndex == 8 && !surface.canNext && surface.canPrev)
        #expect(surface.lower[0].target == .track(64), "最後の Drum 席まで届く")
        #expect(surface.columns[1] == .empty)
        #expect(vcm.project(all).windowIndex == 8, "選択が動かない限り窓は戻らない")
        #expect(press(&vcm, 0, on: surface, at: 1) == [.selectTrack(64)])

        vcm.enter(.tracks)
        #expect(vcm.project(context(tracks: 3)).windowIndex == 0, "一覧が縮んでも窓は範囲内")
    }

    @Test("トラックが 1 つも無くても壊れない")
    func emptyTracks() {
        var vcm = RotoVcm()
        vcm.enter(.tracks)
        let surface = vcm.project(context(tracks: 0))
        #expect(surface.windowCount == 1 && !surface.canPrev && !surface.canNext)
        #expect(surface.columns.allSatisfy { $0 == .empty })
        #expect(press(&vcm, 0, on: surface, at: 0).isEmpty)
    }
}

@Suite("RotoVcmSource — ラックから面を起こす")
@MainActor
struct RotoVcmSourceTests {
    private func surface(_ rack: InstrumentRack, page: Int = 0, story: [Double] = []) -> RotoVcmContext {
        RotoVcmSource.context(
            rack: rack, strip: rack.activeKnobStrip, page: page, colors: .init(), storyKnobs: story)
    }

    @Test("割当の無いトラックでも現在ページと選択席は一覧に出る")
    func emptyRack() {
        let context = surface(InstrumentRack(), page: 3)
        #expect(context.knobs.count == 8 && context.knobs.allSatisfy { !$0.occupied })
        #expect(context.pages.map(\.target) == [.page(3)])
        #expect(context.tracks.map(\.target) == [.track(0)])
        #expect(context.tracks[0].lcd == "T1" && context.tracks[0].active)
        #expect(!context.hasShortcut)
    }

    @Test("ページは割当のあるものだけ、名前は別名を優先し、日本語だけなら座標名")
    func namesAndPages() {
        let rack = InstrumentRack()
        rack.slots[0].knobMappings = [
            .init(knob: 1, address: 1, name: "Resonance", alias: "Reso", color: 33),
            .init(knob: 0, address: 0, name: "カットオフ"),
            .init(knob: 17, address: 2, name: "Drive"),
        ]
        rack.slots[0].rotoColor = 12
        rack.slots[4].customName = "Lead"
        rack.drumSlot.customName = "太鼓"
        let context = surface(rack)
        #expect(context.knobs[0].lcd == "P1-1" && context.knobs[0].label == "カットオフ")
        #expect(context.knobs[0].colorIndex == 12, "トラックカラー")
        #expect(context.knobs[1].lcd == "Reso" && context.knobs[1].colorIndex == 33, "パラメータ色が勝つ")
        #expect(context.pages.map(\.target) == [.page(0), .page(2)])
        #expect(context.pages[1].lcd == "P3 Drive")
        #expect(context.tracks.map(\.target) == [.track(0), .track(4), .track(64)])
        #expect(context.tracks.map(\.lcd) == ["T1", "Lead", "DRUM"])
    }

    @Test("Story を彫っている間は先頭 7 ノブが生成ルールになる")
    func storyKnobs() {
        let context = surface(InstrumentRack(), story: [0, 0.25, 0, 1, 0, 0.5, 0.5])
        #expect(context.knobs.prefix(7).allSatisfy { $0.occupied })
        #expect(context.knobs[1].lcd == "Cycles" && context.knobs[1].norm == 0.25)
        #expect(!context.knobs[7].occupied)
    }

    @Test("Tap で進むのは段つきだけ — 連続値は動かさない")
    func nextStep() {
        func next(_ value: Float, _ low: Float, _ high: Float, _ unit: AudioUnitParameterUnit) -> Float? {
            RotoVcmSource.nextStep(value: value, min: low, max: high, unit: unit)
        }
        #expect(next(0, 0, 1, .boolean) == 1)
        #expect(next(1, 0, 1, .boolean) == 0)
        #expect(next(0, 0, 1, .indexed) == 1)
        #expect(next(4, 0, 4, .indexed) == 0, "末尾の次は先頭")
        #expect(next(-2, -2, 2, .indexed) == -1)
        #expect(next(0.5, 0, 1, .generic) == nil)
        #expect(next(0, 0, 0, .indexed) == nil)
    }
}

private final class RotoWireRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [[UInt8]] = []
    func add(_ bytes: [UInt8]) { lock.withLock { messages.append(bytes) } }
    func take() -> [[UInt8]] {
        lock.withLock {
            defer { messages = [] }
            return messages
        }
    }
}

/// `RotoService` の実経路（受信 → 状態機械 → 1 本の送信キュー）を実機なしで通す
@Suite("RotoService × VCM")
@MainActor
struct RotoServiceVcmTests {
    private let wire = RotoWireRecorder()
    private let rack = InstrumentRack()

    private func connected(usesVcm: Bool = true) -> RotoService {
        let service = RotoService(usesVcm: usesVcm)
        service.workGate.activate()
        service.attach(rack: rack)
        service.connectVcmForTesting(sender: RotoSendQueue(
            gate: service.workGate, sysEx: { [wire] bytes, _ in wire.add(bytes) },
            raw: { [wire] bytes, _ in wire.add(bytes) }))
        return service
    }

    /// キューの間合い（SysEx 5ms / CC 1ms）を待って、流れたものを取り出す
    private func sent(after milliseconds: Int = 250) async throws -> [[UInt8]] {
        try await Task.sleep(for: .milliseconds(milliseconds))
        return wire.take()
    }

    private func isTrackCell(_ message: [UInt8]) -> Bool {
        message.starts(with: [0xF0, 0x00, 0x22, 0x03, 0x02, 0x0A, 0x07])
    }

    @Test("握手 → 全投影 → 以後は差分だけ")
    func handshakeThenProjection() async throws {
        let service = connected()
        service.receiveForTesting(roto(0x0A, 0x02))
        service.refresh()
        #expect(try await sent() == [
            roto(0x0A, 0x01), roto(0x0A, 0x03, 0x02), roto(0x0C, 0x0B, 0x2F, 0x73),
        ], "準備完了までは握手だけ")
        service.receiveForTesting(roto(0x0C, 0x01, 0x00))
        let first = try await sent()
        #expect(first.filter(isTrackCell).count == 8)
        #expect(first.last == [0xBF, 37, 0x7F], "SysEx の後に CC")
        service.refresh()
        #expect(try await sent().isEmpty)
        #expect(service.inspection.handshakeDone)
    }

    @Test("矢印とボタンでページを移り、画面と同じ面が実機へ出る")
    func navigatesPages() async throws {
        rack.slots[0].knobMappings = [
            .init(knob: 0, address: 0, name: "Cutoff"), .init(knob: 16, address: 1, name: "Drive"),
        ]
        let service = connected()
        service.receiveForTesting(roto(0x0C, 0x02))
        _ = try await sent()
        service.receiveShortForTesting(0xBF, 37, 127)
        #expect(service.smartPage == 1)
        service.receiveShortForTesting(0xBF, 28, 127)
        #expect(service.vcmSnapshot.level == .pages)
        #expect(service.vcmSnapshot.lower.prefix(3).map(\.target) == [.page(0), .page(1), .page(2)])
        service.receiveShortForTesting(0xBF, 22, 127)
        service.receiveShortForTesting(0xBF, 22, 0)
        #expect(service.smartPage == 2 && service.vcmSnapshot.level == .controls)
        #expect(service.vcmSnapshot.columns[0].lcdAscii12 == "Drive")
        let cells = try await sent(after: 500).filter(isTrackCell)
        #expect(Array(cells.suffix(8)[cells.count - 8][9..<14]) == Array("Drive".utf8))
    }

    @Test("実機の 7F 単発ボタン・MIX 矢印（0A 06）・◀+▶ 同時押し（0C 05）・TRANSPORT 応答・デバッグ状態が一貫して動く")
    func physicalSingleEdgeMixNavigationAndDebugTelemetry() async throws {
        rack.slots[0].knobMappings = [
            .init(knob: 0, address: 0, name: "Cutoff"),
            .init(knob: 8, address: 1, name: "Attack"),
        ]
        rack.slots[2].customName = "Bass"
        let service = connected()
        var selected: [Int] = []
        service.onSelectTrack = { selected.append($0) }

        service.receiveForTesting(roto(0x0C, 0x01, 0x00, 0x00, 0x00, 0x00))
        _ = try await sent()
        #expect(service.vcmDebug.hardwareFace == .mixAll)

        // Controls で 7F 単発（00 解放なし）を押しても 300ms 後に勝手に Pages へ飛ばない
        service.receiveShortForTesting(0xBF, 25, 127)
        try await Task.sleep(for: .milliseconds(360))
        #expect(service.vcmSnapshot.level == .controls)

        // MIX 面の ▶（0A 06 00 08）で P1 → P2 へ直接進み、実機へ再投影する
        service.receiveForTesting(roto(0x0A, 0x06, 0x00, 0x08))
        #expect(service.smartPage == 1)
        #expect(try await sent().filter(isTrackCell).count == 8)

        // ◀ + ▶ 同時押し（0C 05 01）で Controls → Tracks へ入り、7F 単発（00 なし）で Bass を選んで即 Controls へ戻る
        service.receiveForTesting(roto(0x0C, 0x05, 0x01))
        #expect(service.vcmSnapshot.level == .tracks)
        service.receiveShortForTesting(0xBF, 21, 127)
        #expect(selected == [2] && service.vcmSnapshot.level == .controls)

        // FUNC（0C 02）や TRANSPORT（0A 0A）もデバッグ状態に出し、0A 0A には 0A 0B を返す
        service.receiveForTesting(roto(0x0C, 0x02, 0x00))
        #expect(service.vcmDebug.hardwareFace == .mixTrackFocus)
        _ = try await sent()
        service.receiveForTesting(roto(0x0A, 0x0A))
        #expect(service.vcmDebug.hardwareFace == .transport)
        #expect(try await sent().contains(roto(0x0A, 0x0B, 0, 0, 0, 0, 0, 0, 0, 0)))
        #expect(service.vcmDebug.rxEventCount >= 6)
    }

    @Test("トラック一覧から選ぶと選択の経路を 1 回だけ通る")
    func selectsTrack() {
        rack.slots[2].customName = "Bass"
        let service = connected()
        var selected: [Int] = []
        service.onSelectTrack = { selected.append($0) }
        service.receiveShortForTesting(0xBF, 29, 127)
        #expect(service.vcmSnapshot.lower[1].target == .track(2))
        service.receiveShortForTesting(0xBF, 21, 127)
        service.receiveShortForTesting(0xBF, 21, 0)
        #expect(selected == [2])
        #expect(service.vcmSnapshot.level == .controls)
    }

    @Test("Drum 席を選んでいる間は Drum の割当を映す")
    func followsDrumSeat() {
        rack.drumSlot.knobMappings = [.init(knob: 0, address: 0, name: "Kick")]
        let service = connected()
        #expect(!service.vcmSnapshot.upper[0].occupied)
        service.isDrumSeatFocused = { true }
        service.refreshVcm()
        #expect(service.vcmSnapshot.upper[0].lcd == "Kick")
    }

    @Test("ノブは Track 音量ではなく割当へ届く（旧 MIX 経路に落ちない）")
    func knobDoesNotTouchGain() {
        let service = connected()
        let gain = rack.slots[0].gain
        var turned: [Float] = []
        service.onStoryKnob = { _, ctrl, value in
            if ctrl == 0 { turned.append(value) }
            return true
        }
        service.receiveShortForTesting(0xBF, 12, 127)
        service.receiveShortForTesting(0xBF, 44, 127)
        #expect(turned == [1])
        #expect(rack.slots[0].gain == gain)
    }

    @Test("MIDI モードの冊（ch1 / ch2）は VCM 中も生きている")
    func midiModeStillWorks() {
        let service = connected()
        service.receiveShortForTesting(0xB1, 3, 0)
        #expect(rack.slots[3].gain == 0)
    }

    @Test("握手が返らなければ保険で 1 回だけ投影する")
    func safetyValve() async throws {
        let service = connected()
        service.expireVcmHandshakeForTesting()
        #expect(try await sent().filter(isTrackCell).count == 8)
        service.expireVcmHandshakeForTesting()
        #expect(try await sent().isEmpty)
    }

    @Test("解放したら何も送らず、次の接続は握手からやり直す")
    func releaseStopsProjection() async throws {
        let service = connected()
        service.receiveForTesting(roto(0x0C, 0x02))
        _ = try await sent()
        await service.releaseDevice()
        service.stepSmartPage(1)
        #expect(try await sent().isEmpty)
        #expect(service.vcmSnapshot.page == 1, "画面の盤面は切断中も動く")
        service.workGate.activate()
        service.connectVcmForTesting(sender: RotoSendQueue(
            gate: service.workGate, sysEx: { [wire] bytes, _ in wire.add(bytes) },
            raw: { [wire] bytes, _ in wire.add(bytes) }))
        #expect(try await sent() == [roto(0x0A, 0x01)])
    }

    @Test("画面のパッドと矢印は実機と同じ所へ着く")
    func screenUsesTheSameMachine() {
        rack.slots[0].knobMappings = [.init(knob: 24, address: 0, name: "Mix")]
        let service = RotoService(usesVcm: true)
        service.attach(rack: rack)
        #expect(service.vcmSnapshot.lower[1].target == .page(3))
        service.activateVcmPad(1)
        #expect(service.smartPage == 3 && service.vcmSnapshot.upper[0].lcd == "Mix")
        service.stepVcm(-1)
        #expect(service.smartPage == 2)
        service.setVcmLevel(.tracks)
        #expect(service.vcmSnapshot.level == .tracks)
    }

    @Test("退避路 — `=0` だけが VCM を切り、旧 Logic 経路の応答と RK 直選に戻る")
    func escapeHatch() async throws {
        #expect(RotoService.isVcmEnabled(in: [:]))
        #expect(RotoService.isVcmEnabled(in: ["LADYLAND_ROTO_VCM": "1"]))
        #expect(!RotoService.isVcmEnabled(in: ["LADYLAND_ROTO_VCM": "0"]))
        #expect(RotoService.describeFlags.contains("ROTO_VCM=\(RotoService.vcmEnabled ? "on" : "off")"))

        let legacy = connected(usesVcm: false)
        _ = try await sent()
        legacy.receiveForTesting(roto(0x0A, 0x02))
        #expect(try await sent() == [roto(0x0A, 0x03, 0x03), roto(0x0C, 0x0B, 87, 113)], "Logic を名乗る")
        legacy.receiveShortForTesting(0xBF, 22, 127)
        #expect(legacy.smartPage == 2)
        #expect(try await sent().allSatisfy { !isTrackCell($0) })
    }
}

/// 実 AU（Lady Red）で、ボタンが音のパラメータまで届くことを確かめる
@Suite("VCM → AU パラメータ")
@MainActor
struct RotoVcmParameterTests {
    @Test("Tap で次の段、DoubleTap で初期値、Transport 3 で Slot 送り")
    func buttonsReachLadyRed() async throws {
        let rack = InstrumentRack()
        try await rack.load(
            try #require(rack.catalog.first { $0.name == LadyRed.displayName }), into: rack.slots[0])
        let red = try #require(rack.slots[0].audioUnit?.auAudioUnit as? LadyRed)
        rack.slots[0].knobMappings = [
            .init(knob: 0, address: LadyRedParameter.cutoff.address, name: "Cutoff"),
            .init(knob: 1, address: LadyRedParameter.filterMode.address, name: "Filter Mode"),
        ]
        let service = RotoService(usesVcm: true)
        service.workGate.activate()
        service.attach(rack: rack)
        service.connectVcmForTesting(sender: RotoSendQueue(gate: service.workGate, sysEx: { _, _ in }, raw: { _, _ in }))
        var saves = 0
        service.onParamChanged = { saves += 1 }
        func tap(_ slot: UInt8) {
            service.receiveShortForTesting(0xBF, 20 + slot, 127)
            service.receiveShortForTesting(0xBF, 20 + slot, 0)
        }

        red.setValue(.filterMode, 0)
        tap(1)
        #expect(red.value(.filterMode) == 1)
        #expect(saves == 1)
        let cutoff = red.value(.cutoff)
        tap(0)
        #expect(red.value(.cutoff) == cutoff, "連続値は Tap で動かない")

        service.receiveShortForTesting(0xBF, 12, 127)
        service.receiveShortForTesting(0xBF, 44, 127)
        #expect(red.value(.cutoff) == LadyRedParameter.cutoff.range.upperBound)
        for _ in 0..<100 where service.vcmSnapshot.columns[0].motorNorm != 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(service.vcmSnapshot.columns[0].motorNorm == 1, "観測で面も追従する")
        tap(0)
        tap(0)
        #expect(red.value(.cutoff) == LadyRedParameter.cutoff.initial, "実機の 2 連打")

        #expect(service.vcmSnapshot.transportLEDs[2])
        for expected in [1, 2, 3, 0] {
            service.receiveShortForTesting(0xBF, 30, 127)
            #expect(red.focusedSlot == expected)
        }
    }

    @Test("AUv2 の初期値は本体に聞く")
    func readsAudioUnitDefault() async throws {
        let rack = InstrumentRack()
        let lowPass = try #require(rack.audioFXCatalog.first {
            $0.description.componentSubType == kAudioUnitSubType_LowPassFilter
        })
        let slot = rack.slots[0]
        try await rack.insertAudioFX(lowPass, into: slot)
        let node = try #require(slot.audioFXNodes.first)
        let param = try #require(slot.parameter(
            at: AUParameterAddress(kLowPassParam_CutoffFrequency), nodeID: node.id))
        let mapping = FaceKnobMapping(
            knob: 0, address: param.address, name: "Cutoff", nodeID: node.id)
        let initial = param.value
        param.value = param.minValue
        #expect(RotoVcmSource.defaultValue(of: mapping, in: slot) == initial)
        #expect(RotoVcmSource.defaultValue(
            of: .init(knob: 0, address: 9_999, name: "?", nodeID: node.id), in: slot) == nil)
    }

    @Test("内蔵シンセの初期値は定義から、分からなければ中央の段")
    func readsBuiltinDefault() async throws {
        let rack = InstrumentRack()
        try await rack.load(
            try #require(rack.catalog.first { $0.name == LadySynth.displayName }), into: rack.slots[0])
        for id in SynthParameter.exposed(for: .analog) {
            let mapping = FaceKnobMapping(knob: 0, address: UInt64(id.rawValue), name: "")
            #expect(RotoVcmSource.defaultValue(of: mapping, in: rack.slots[0]) == id.spec.initial)
        }
        try await rack.load(
            try #require(rack.catalog.first { $0.name == LadyMultiSampler.displayName }), into: rack.slots[1])
        let cutoff = FaceKnobMapping(knob: 0, address: UInt64(MultiZone.Knob.cutoff.rawValue), name: "")
        #expect(RotoVcmSource.defaultValue(of: cutoff, in: rack.slots[1]) == Float(MultiZone().cutoff))
        #expect(RotoVcmSource.middle(min: 0, max: 1, unit: .generic) == 0.5)
        #expect(RotoVcmSource.middle(min: 0, max: 1, unit: .boolean) == 0)
        #expect(RotoVcmSource.middle(min: 0, max: 3, unit: .indexed) == 1)
    }

    // 見た目の確認用（既定では何もしない）。音声も MIDI も起動しない
    @Test func visualFixture() throws {
        guard let path = ProcessInfo.processInfo.environment["LADYLAND_ROTO_SURFACE_RENDER"] else { return }
        let rack = InstrumentRack()
        rack.slots[0].customName = "Lead"
        rack.slots[3].customName = "Bass"
        rack.slots[0].knobMappings = ["Cutoff", "Resonance", "Filter Env", "FM Amt", "Drive"].enumerated().map {
            .init(knob: $0.offset, address: 0, name: $0.element, color: UInt8(14 + $0.offset * 2))
        } + [.init(knob: 8, address: 0, name: "Attack"), .init(knob: 24, address: 0, name: "LFO Rate")]
        let service = RotoService(usesVcm: true)
        service.attach(rack: rack)
        service.storyKnobValues = [0.2, 0.5, 0.8]
        service.refreshVcm()
        let view = NSHostingView(rootView: RotoVirtualSurfaceView(roto: service)
            .padding(12).background(Color(nsColor: .windowBackgroundColor)))
        view.appearance = NSAppearance(named: .darkAqua)
        view.frame = NSRect(x: 0, y: 0, width: 380, height: 330)
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }
}

@Suite("AppState × VCM")
@MainActor
struct AppStateVcmTests {
    private func app() throws -> (AppState, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("roto-vcm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (AppState(supportDirectory: directory), directory)
    }

    @Test("Drum 席の選択は Drum フォーカスへ、通常席は選択へ")
    func routesTrackSelection() throws {
        let (app, directory) = try app()
        defer { try? FileManager.default.removeItem(at: directory) }
        app.connectRotoCallbacks()
        app.rack.drumSlot.knobMappings = [.init(knob: 0, address: 0, name: "Kick")]
        app.selectBus(0)
        app.roto.onSelectTrack?(64)
        #expect(app.drumSeatFocused)
        #expect(app.roto.vcmSnapshot.upper[0].lcd == "Kick")
        app.roto.onSelectTrack?(5)
        #expect(!app.drumSeatFocused && app.rack.selected == 5)
        #expect(!app.roto.vcmSnapshot.upper[0].occupied)
    }

    @Test("順送りでトラックを移ったら、ノブも Drum から離れる")
    func relativeSelectionLeavesDrum() throws {
        let (app, directory) = try app()
        defer { try? FileManager.default.removeItem(at: directory) }
        app.connectRotoCallbacks()
        app.rack.drumSlot.knobMappings = [.init(knob: 0, address: 0, name: "Kick")]
        for move in [{ app.selectNext() }, { app.selectPrevious() }, { app.selectOffset(8) }] {
            app.focusDrumSlot()
            #expect(app.roto.vcmSnapshot.upper[0].lcd == "Kick")
            move()
            #expect(!app.roto.vcmSnapshot.upper[0].occupied)
        }
    }

    @Test("トラックカラーは焼かずにその場で面へ出る")
    func colorsWithoutFlash() throws {
        let (app, directory) = try app()
        defer { try? FileManager.default.removeItem(at: directory) }
        app.connectRotoCallbacks()
        app.rack.slots[0].knobMappings = [.init(knob: 0, address: 0, name: "Cutoff")]
        app.setTrackColor(app.rack.slots[0], to: 33)
        #expect(app.roto.vcmSnapshot.columns[0].colorIndex == 33)
        #expect((app.rotoSetupSync.desired == nil) == RotoService.vcmEnabled, "自動焼き込みは退避路だけ")
    }

    @Test("取り下げた冊は、機材を掴み直しても焼かれない")
    func withdrawForgetsSetups() {
        let sync = RotoSetupSync(session: MIDIUseSession())
        sync.submit([.init(setup: 0, content: .init(name: "BOOK"))])
        #expect(sync.desired != nil)
        sync.withdraw()
        #expect(sync.desired == nil && sync.status == .idle)
    }
}
