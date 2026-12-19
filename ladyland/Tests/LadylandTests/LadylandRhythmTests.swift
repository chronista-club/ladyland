// mem_1CiBaMB5TUERsNyDXACFBM — Step 1: 全アプリ拍同期 `LadylandRhythm`
import CreoUI
import Foundation
import Testing
@testable import Ladyland

@Suite("LadylandRhythm — HostTempo / playbackBPM × CreoRhythm の拍同期")
struct LadylandRhythmTests {
    private func beatsToSeconds(_ beats: Double, bpm: Double) -> Double { beats * 60 / bpm }

    @Test("BPM 未指定・非正値・非有限は CreoUI の既定テンポ 82.7 に落ちる")
    func resolvesFallbackTempo() {
        #expect(LadylandRhythm(bpm: nil).bpm == CreoUITokens.rhythmTempoBpm)
        #expect(LadylandRhythm(bpm: 0).bpm == CreoUITokens.rhythmTempoBpm)
        #expect(LadylandRhythm(bpm: -40).bpm == CreoUITokens.rhythmTempoBpm)
        #expect(LadylandRhythm(bpm: .nan).bpm == CreoUITokens.rhythmTempoBpm)
        #expect(LadylandRhythm(bpm: .infinity).bpm == CreoUITokens.rhythmTempoBpm)
        #expect(LadylandRhythm(bpm: 120).bpm == 120)
        #expect(LadylandRhythm.default.bpm == CreoUITokens.rhythmTempoBpm)
    }

    @Test("presence / interaction / micro は CreoUI トークンの拍数をテンポで秒へ割る", arguments: [120.0, 82.7, 60.0])
    func presetsDivideBeatsByTempo(bpm: Double) {
        let rhythm = LadylandRhythm(bpm: bpm)
        let cases: [(LadylandRhythm.Preset, Double, Double)] = [
            (.presence, CreoUITokens.rhythmPresenceEnterBeats, CreoUITokens.rhythmPresenceExitBeats),
            (.interaction, CreoUITokens.rhythmInteractionEnterBeats, CreoUITokens.rhythmInteractionExitBeats),
            (.micro, LadylandRhythm.microEnterBeats, LadylandRhythm.microExitBeats),
        ]
        for (preset, enter, exit) in cases {
            #expect(abs(rhythm.duration(preset, entering: true) - beatsToSeconds(enter, bpm: bpm)) < 1e-9)
            #expect(abs(rhythm.duration(preset, entering: false) - beatsToSeconds(exit, bpm: bpm)) < 1e-9)
        }
        // 拍割り: micro は interaction の半分（0.25 拍 / 0.5 拍）
        #expect(abs(rhythm.duration(.micro) * 2 - rhythm.duration(.interaction)) < 1e-9)
    }

    @Test("テンポが上がると全プリセットが短くなる（120 BPM は 82.7 BPM より速い）")
    func fasterTempoShortensDurations() {
        let slow = LadylandRhythm(bpm: 82.7)
        let fast = LadylandRhythm(bpm: 120)
        for preset in LadylandRhythm.Preset.allCases {
            #expect(fast.duration(preset) < slow.duration(preset))
        }
    }

    @Test("Reduce Motion では全プリセットが nil（アニメーションしない）")
    func reduceMotionDisablesAnimation() {
        let rhythm = LadylandRhythm(bpm: 120)
        for preset in LadylandRhythm.Preset.allCases {
            #expect(rhythm.animation(preset, reduceMotion: true) == nil)
            #expect(rhythm.animation(preset, entering: false, reduceMotion: true) == nil)
            #expect(rhythm.animation(preset, reduceMotion: false) != nil)
        }
    }

    @Test("audioCrossfadeSeconds: 1/32 拍・82.7 BPM 既定・上限 60ms・下限 10ms")
    func audioCrossfadeClamps() {
        let at120 = LadylandRhythm.audioCrossfadeSeconds(bpm: 120)
        #expect(abs(at120 - beatsToSeconds(1.0 / 32.0, bpm: 120)) < 1e-9)
        let fallback = LadylandRhythm.audioCrossfadeSeconds(bpm: nil)
        #expect(abs(fallback - beatsToSeconds(1.0 / 32.0, bpm: CreoUITokens.rhythmTempoBpm)) < 1e-9)
        #expect(LadylandRhythm.audioCrossfadeSeconds(bpm: 0) == fallback)
        #expect(LadylandRhythm.audioCrossfadeSeconds(bpm: -3) == fallback)
        // 超低 BPM でもモタつかない（上限 60ms）
        #expect(LadylandRhythm.audioCrossfadeSeconds(bpm: 1) == LadylandRhythm.audioCrossfadeMaxSeconds)
        #expect(LadylandRhythm.audioCrossfadeSeconds(bpm: 20) == LadylandRhythm.audioCrossfadeMaxSeconds)
        // 超高 BPM でも CreoRhythm 内蔵の 10ms を割らない
        #expect(LadylandRhythm.audioCrossfadeSeconds(bpm: 10_000) == 0.01)
        for bpm in stride(from: 1.0, through: 2_000, by: 7.3) {
            let s = LadylandRhythm.audioCrossfadeSeconds(bpm: bpm)
            #expect(s >= 0.01 && s <= LadylandRhythm.audioCrossfadeMaxSeconds)
        }
    }

    @Test("クロスフェード曲線は smoothPresence — 0→1 単調・端点固定・範囲外はクランプ")
    func crossfadeCurveIsMonotonic() {
        #expect(LadylandRhythm.crossfadeCurve(0) == 0)
        #expect(LadylandRhythm.crossfadeCurve(1) == 1)
        #expect(LadylandRhythm.crossfadeCurve(-1) == 0)
        #expect(LadylandRhythm.crossfadeCurve(2) == 1)
        var previous = -1.0
        for i in 0...200 {
            let value = LadylandRhythm.crossfadeCurve(Double(i) / 200)
            #expect(value >= previous)
            #expect(value == CreoRhythm.smoothPresence(Double(i) / 200))
            previous = value
        }
    }
}
