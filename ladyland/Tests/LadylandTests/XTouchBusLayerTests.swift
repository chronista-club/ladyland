// mem_1ChzJp1bnZ3pUqavgcsAcR — Step 2: X-Touch / Mixer Tracks ⇄ Buses 1-tap 切替
import Foundation
import Testing
@testable import Ladyland

@Suite("X-Touch Tracks ⇄ Buses 1-tap レイヤー切替")
struct XTouchBusLayerTests {
    @Test("MCU BUSES ボタン (0x43) の押下で toggleBuses を発行し、LED 投影と割当一覧が一致する")
    func mcuBusesDecodeAndProjection() throws {
        #expect(XTouchMCU.decode(0x90, 0x43, 127) == .toggleBuses)
        #expect(XTouchMCU.decode(0x90, 0x43, 0) == nil)
        #expect(XTouchMCU.decode(0x80, 0x43, 127) == nil)

        let assignment = try #require(XTouchAssignments.all.first { $0.id == "buses" })
        #expect(assignment.assigned)
        #expect(assignment.notes == (0x43...0x43))

        let strips = (0..<8).map {
            XTouchStrip(index: $0, name: "B\($0 + 1)", gain: 0.8, pan: 0, mute: false, solo: false, selected: $0 == 0, color: 7)
        }
        let greeting = XTouchProjection.frames(strips: strips, master: 0.9, touched: [], greeting: true, busesActive: true)
        #expect(greeting.count == 17)
        #expect(!greeting.contains { $0.key == "buses" })

        let busesFrames = XTouchProjection.frames(strips: strips, master: 0.9, touched: [], greeting: false, busesActive: true)
        #expect(busesFrames.contains { $0.key == "buses" && $0.bytes == [0x90, 0x43, 127] })

        let tracksFrames = XTouchProjection.frames(strips: strips, master: 0.9, touched: [], greeting: false, busesActive: false)
        #expect(tracksFrames.contains { $0.key == "buses" && $0.bytes == [0x90, 0x43, 0] })
    }

    @MainActor
    @Test("1-tap で Tracks (T1–T64) ⇄ Buses (B1–B8) を切り替え、Bus 1〜8 の Fader/Pan/M/S/Select と常設 Master が独立に動く")
    func tracksAndBusesSwitching() {
        let rack = InstrumentRack()
        rack.select(3)
        let controller = XTouchController(
            rack: rack,
            onSelect: { rack.select($0) },
            onSelectBus: { rack.selectBus($0) },
            onChange: {}
        )

        #expect(controller.layer == .tracks)
        #expect(controller.strips.map(\.name).first == "T1")
        #expect(rack.activeStrip == .track(3))

        // Track バンクを T9–T16 へ進めてから Buses へ 1-tap 切替
        controller.move(8)
        #expect(controller.bank.start == 8)
        controller.handle(.toggleBuses)
        #expect(controller.layer == .buses)
        #expect(controller.strips.count == 8)
        #expect(controller.strips[0].name == "B1")
        #expect(controller.strips[7].name == "B8")

        // Bus のカスタム名が LCD ストリップ名に反映される
        rack.buses[1].customName = "Verb"
        #expect(controller.strips[1].name == "Verb")

        // Buses レイヤーでの BANK / CHANNEL 操作は Track の bank.start を壊さない
        controller.handle(.move(8))
        #expect(controller.bank.start == 8)

        // Bus 1〜8 への Fader（ホスト駆動直後 200ms は逆流無視、touch または通常時は入力受理）/ Pan / CenterPan / Mute / Solo / Select
        let originalTrack8Gain = rack.slots[8].gain
        controller.noteHostMotorCommand(channel: 0)
        controller.handle(.fader(0, 0.25)) // ホストモーター移動直後の逆流は無視
        #expect(rack.buses[0].gain == 0.8)
        controller.handle(.touch(0, true))
        controller.handle(.fader(0, 0.25))
        controller.handle(.touch(0, false))
        #expect(rack.buses[0].gain == 0.25)
        #expect(rack.slots[8].gain == originalTrack8Gain)

        controller.handle(.pan(2, 5))
        #expect(abs(rack.buses[2].pan - 0.10) < 0.001)
        controller.handle(.centerPan(2))
        #expect(rack.buses[2].pan == 0)

        controller.handle(.mute(4))
        controller.handle(.solo(5))
        #expect(rack.buses[4].mute)
        #expect(rack.buses[5].solo)
        #expect(!rack.slots[12].mute)
        #expect(!rack.slots[13].solo)

        // Bus Select は鍵盤演奏先 (rack.selected == 3) を維持したまま activeStrip を Bus へ移す
        controller.handle(.select(2))
        #expect(rack.activeStrip == .bus(2))
        #expect(rack.selected == 3)
        #expect(controller.strips[2].selected)

        // Master (index 8) は Buses レイヤーでも常設で全体音量を動かす
        controller.handle(.touch(8, true))
        controller.handle(.fader(8, 0.55))
        controller.handle(.touch(8, false))
        #expect(rack.masterGain == 0.55)

        // 1-tap で Tracks レイヤー (元の T9–T16 バンク) に復帰
        controller.handle(.toggleBuses)
        #expect(controller.layer == .tracks)
        #expect(controller.bank.start == 8)
        #expect(controller.strips[0].name == "T9")

        // Track を Select すると activeStrip が Track に戻る
        controller.handle(.select(1))
        #expect(rack.selected == 9)
        #expect(rack.activeStrip == .track(9))
    }

    @MainActor
    @Test("チャンネルフェーダー touch 中のレイヤー切替は保留して誤書き込みを防ぎ、Master touch 中は即時切替する")
    func touchDeferralAcrossLayerSwitch() {
        let rack = InstrumentRack()
        let controller = XTouchController(rack: rack, onSelect: { rack.select($0) }, onChange: {})

        // Track 1 フェーダーを触ったまま BUSES を押すと保留され、移動は引き続き Track 1 に効く
        controller.handle(.touch(0, true))
        controller.handle(.toggleBuses)
        #expect(controller.layer == .tracks)
        #expect(controller.pendingLayer == .buses)

        controller.handle(.fader(0, 0.33))
        #expect(rack.slots[0].gain == 0.33)
        #expect(rack.buses[0].gain == 0.8)

        // 指を離した瞬間に Buses レイヤーへ切り替わる
        controller.handle(.touch(0, false))
        #expect(controller.layer == .buses)
        #expect(controller.pendingLayer == nil)

        // Master (fader 8) だけの touch は左右 8 本のレイヤー切替をブロックしない
        controller.handle(.touch(8, true))
        controller.handle(.toggleBuses)
        #expect(controller.layer == .tracks)
        controller.handle(.touch(8, false))
    }
}
