// fix-menu-stability: 無音アイドル時にメーター（level / peakHold / clipped）が objectWillChange を
// 空撃ちしないこと。空撃ちはメニュー展開中の body 再評価 → SwiftUI ネスト Menu の二段目が閉じる原因の 1 つ
import Combine
import Foundation
import Testing
@testable import Ladyland

@Suite("Meter @Published gating (silence = 0 fires)", .serialized)
@MainActor
struct MeterPublishGatingTests {
    /// `ingest` を `peaks` の順に流し、その間の objectWillChange 発火回数を数える
    private func fires<O: ObservableObject>(_ object: O, _ body: () -> Void) -> Int
    where O.ObjectWillChangePublisher == ObservableObjectPublisher {
        var count = 0
        let cancellable = object.objectWillChange.sink { count += 1 }
        body()
        cancellable.cancel()
        return count
    }

    @Test("無音 0 の連続取り込みは Track / Bus / Master とも 1 回も発火しない")
    func silenceDoesNotFire() {
        let rack = InstrumentRack()
        let slot = rack.slots[0], bus = rack.buses[0], master = rack.masterStrip
        #expect(fires(slot) { for _ in 0..<100 { slot.ingestSampledPeak(0) } } == 0)
        #expect(fires(bus) { for _ in 0..<100 { bus.ingestSampledPeak(0) } } == 0)
        #expect(fires(master) { for _ in 0..<100 { master.ingestSampledPeak(0) } } == 0)
    }

    @Test("有音 → 減衰 → 0 到達では発火し、0 に落とし切った後の無音は発火しない")
    func decayReachesZeroThenGoesQuiet() {
        let rack = InstrumentRack()
        let slot = rack.slots[0]
        #expect(fires(slot) { slot.ingestSampledPeak(0.5) } > 0)
        #expect(slot.level == 0.5)

        // 減衰しきるまで流す（有限回で 0 に落ちること）
        var steps = 0
        let decayFires = fires(slot) {
            while slot.level != 0, steps < 200 {
                slot.ingestSampledPeak(0)
                steps += 1
            }
        }
        #expect(slot.level == 0)
        #expect(steps < 60, "silence floor で早めに 0 へ落とし切る（denormal まで引きずらない）")
        #expect(decayFires > 0)

        // 0 到達後の無音は空撃ちしない。peakHold は保持されたまま
        #expect(fires(slot) { for _ in 0..<100 { slot.ingestSampledPeak(0) } } == 0)
        #expect(slot.peakHold == 0.5)
    }

    @Test("Peak Hold / Clip ラッチの既存挙動は変わらず、同値の取り込みは発火しない")
    func holdAndClipStillLatch() {
        let rack = InstrumentRack()
        let master = rack.masterStrip
        master.ingestSampledPeak(1.05)
        #expect(master.clipped)
        #expect(master.peakHold == 1.05)
        master.ingestSampledPeak(0.1)
        #expect(master.clipped)
        #expect(master.peakHold == 1.05)

        // 減衰させ切ってから、同じ大きさ以下の値が続く間はラッチ済みの hold / clip を書き直さない
        while master.level != 0 { master.ingestSampledPeak(0) }
        #expect(fires(master) { master.ingestSampledPeak(0) } == 0)
    }

    @Test("resetPeakHold は既に 0 / false なら発火しない")
    func resetIsIdempotentWithoutFiring() {
        let rack = InstrumentRack()
        let bus = rack.buses[1]
        #expect(fires(bus) { bus.resetPeakHold() } == 0)
        bus.ingestSampledPeak(1.2)
        #expect(fires(bus) { bus.resetPeakHold() } > 0)
        #expect(bus.peakHold == 0)
        #expect(!bus.clipped)
        #expect(fires(bus) { bus.resetPeakHold() } == 0)
    }

    @Test("AudioMeterMath.nextLevel は silence floor 未満を 0 に丸める")
    func nextLevelSnapsBelowFloor() {
        #expect(AudioMeterMath.nextLevel(current: 0, newPeak: 0) == 0)
        #expect(AudioMeterMath.nextLevel(current: 1e-5, newPeak: 0) == 0)
        #expect(AudioMeterMath.nextLevel(current: 1, newPeak: 0) == 0.7)
        #expect(AudioMeterMath.nextLevel(current: 0, newPeak: 0.3) == 0.3)
    }
}
