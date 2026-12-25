// mem_1CiF7S6oEZWspkEhyvgKro — Slice B: Drum Pad Orbits（design/21）
import AudioToolbox
import BuiltinDSP
import CreoUI
import Foundation
import StoryKit
import Testing
@testable import Ladyland

private let drum = StoryDocument.drumTrackIndex

// MARK: - 純関数

@Suite("Drum Pad Orbits — 位相・角度・クオンタイズ")
struct DrumOrbitMathTests {
    @Test("拍 → 位相 / 角度（12 時起点・時計回り、周期で一周）")
    func phaseAndAngle() {
        #expect(DrumOrbitMath.phase(atBeat: 0, cycleBeats: 4) == 0)
        #expect(DrumOrbitMath.phase(atBeat: 1, cycleBeats: 4) == 0.25)
        #expect(DrumOrbitMath.phase(atBeat: 5, cycleBeats: 4) == 0.25)
        #expect(abs(DrumOrbitMath.phase(atBeat: 4.5, cycleBeats: 3) - 0.5) < 1e-12)
        #expect(abs(DrumOrbitMath.angle(atBeat: 2, cycleBeats: 4) - .pi) < 1e-12)
        #expect(DrumOrbitMath.normalized(-0.25) == 0.75)
        #expect(DrumOrbitMath.normalized(.nan) == 0)
    }

    @Test("Quantize Off は生の位相を保つ（マイクロタイミング）")
    func quantizeOff() {
        #expect(DrumOrbitMath.quantizedPhase(rawPhase: 0.2671, steps: 16, quantize: .off) == 0.2671)
    }

    @Test("1/16 は steps 等分の最寄りへスナップし、末尾は 0 へ回り込む")
    func quantizeSixteenth() {
        #expect(DrumOrbitMath.quantizedPhase(rawPhase: 0.27, steps: 16, quantize: .sixteenth) == 0.25)
        #expect(DrumOrbitMath.quantizedPhase(rawPhase: 0.29, steps: 16, quantize: .sixteenth) == 0.3125)
        #expect(DrumOrbitMath.quantizedPhase(rawPhase: 0.99, steps: 16, quantize: .sixteenth) == 0)
        // 3 拍周期（12 分割）は 1/12 格子
        #expect(abs(DrumOrbitMath.quantizedPhase(rawPhase: 0.34, steps: 12, quantize: .sixteenth) - 4.0 / 12) < 1e-12)
    }

    @Test("1/16 Swing は奇数ステップだけ後ろへずらす")
    func quantizeSwing() {
        let even = DrumOrbitMath.quantizedPhase(rawPhase: 0.126, steps: 16, quantize: .sixteenthSwing)
        #expect(even == 0.125)
        let odd = DrumOrbitMath.quantizedPhase(rawPhase: 0.0625, steps: 16, quantize: .sixteenthSwing)
        #expect(abs(odd - (1 + DrumOrbitMath.swingOffset) / 16) < 1e-12)
        #expect(odd > 1.0 / 16)
    }

    @Test("針の通過区間: 通常の区間とラップアラウンド（0.98 → 0.02）")
    func sweptInterval() {
        #expect(DrumOrbitMath.swept(0.3, from: 0.25, to: 0.35, window: 0))
        #expect(!DrumOrbitMath.swept(0.4, from: 0.25, to: 0.35, window: 0))
        #expect(DrumOrbitMath.swept(0.99, from: 0.98, to: 0.02, window: 0))
        #expect(DrumOrbitMath.swept(0.0, from: 0.98, to: 0.02, window: 0))
        #expect(DrumOrbitMath.swept(0.01, from: 0.98, to: 0.02, window: 0))
        #expect(!DrumOrbitMath.swept(0.5, from: 0.98, to: 0.02, window: 0))
        #expect(!DrumOrbitMath.swept(0.9, from: 0.98, to: 0.02, window: 0.01))
        #expect(DrumOrbitMath.swept(0.975, from: 0.98, to: 0.02, window: 0.01))
        #expect(DrumOrbitMath.swept(0.025, from: 0.98, to: 0.02, window: 0.01))
    }
}

@Suite("Drum Pad Orbits — PadOrbit")
struct PadOrbitTests {
    @Test("周期ごとの既定分割（1b→4 / 2b→8 / 3b→12 / 1Bar 以上→16）と範囲")
    func defaultSteps() {
        #expect(FlowCycle.allCases.map(PadOrbit.defaultSteps) == [4, 8, 12, 16, 16, 16])
        #expect(PadOrbit().cycle == .bar1 && PadOrbit().steps == 16)
        var orbit = PadOrbit()
        orbit.setSteps(64)
        #expect(orbit.steps == 32)
        orbit.setSteps(1)
        #expect(orbit.steps == 4)
    }

    @Test("周期を替えると既定分割は追従し、手で変えた分割は保つ")
    func cycleChange() {
        var orbit = PadOrbit()
        orbit.setCycle(.beats3)
        #expect(orbit.steps == 12)
        orbit.setSteps(9)
        orbit.setCycle(.bar1)
        #expect(orbit.steps == 9)
    }

    @Test("Overdub 刻印: クオンタイズして刻み、極近傍はベロシティ上書きで重複させない")
    func recordDedup() {
        var orbit = PadOrbit()
        orbit.record(rawPhase: 0.26, velocity: 80, quantize: .sixteenth)
        orbit.record(rawPhase: 0.245, velocity: 120, quantize: .sixteenth)
        #expect(orbit.hits.count == 1)
        #expect(orbit.hits[0].phase == 0.25 && orbit.hits[0].velocity == 120)
        orbit.record(rawPhase: 0.5, velocity: 90, quantize: .off)
        #expect(orbit.hits.map(\.phase) == [0.25, 0.5])
    }

    @Test("ステップドットの ON / OFF")
    func toggleStep() {
        var orbit = PadOrbit(cycle: .beat1)  // 4 分割
        orbit.toggleStep(2, velocity: 99)
        #expect(orbit.hits == [OrbitHit(phase: 0.5, velocity: 99)])
        #expect(orbit.hitIndex(atStep: 2) == 0)
        orbit.toggleStep(2)
        #expect(orbit.hits.isEmpty)
    }

    @Test("ERASE: ラップアラウンド区間（0.98 → 0.02）の打点だけが消える")
    func eraseWraparound() {
        var orbit = PadOrbit(hits: [OrbitHit(phase: 0, velocity: 100), OrbitHit(phase: 0.25, velocity: 100),
                                    OrbitHit(phase: 0.99, velocity: 100)])
        let erased = orbit.erase(sweptFrom: 0.98, to: 0.02)
        #expect(erased == 2)
        #expect(orbit.hits.map(\.phase) == [0.25])
    }

    @Test("発音の展開: [start, end) の半開区間・周期をまたぐ・ミュート中は空")
    func events() {
        var orbit = PadOrbit(cycle: .beat1, hits: [OrbitHit(phase: 0, velocity: 100), OrbitHit(phase: 0.5, velocity: 60)])
        #expect(orbit.events(from: 0, to: 2).map(\.beat) == [0, 0.5, 1, 1.5])
        #expect(orbit.events(from: 0.5, to: 1).map(\.beat) == [0.5])
        #expect(orbit.events(from: 0.6, to: 1).isEmpty)
        orbit.muted = true
        #expect(orbit.events(from: 0, to: 2).isEmpty)
    }

    @Test("独立周期のポリリズム: 3 拍（M1）× 4 拍（K）を 12 拍で展開すると 4 回 × 3 回")
    func polyrhythm() {
        var document = DrumOrbitDocument()
        document.update(37) { $0.setCycle(.beats3); $0.record(rawPhase: 0, velocity: 100, quantize: .sixteenth) }
        document.update(36) { $0.record(rawPhase: 0, velocity: 110, quantize: .sixteenth) }
        #expect(document.projectionLengthBeats == 12)
        let notes = document.projectedNotes()
        #expect(notes.filter { $0.note == 37 }.map(\.beat) == [0, 3, 6, 9])
        #expect(notes.filter { $0.note == 36 }.map(\.beat) == [0, 4, 8])
    }

    @Test("Story 投影は 16 小節で頭打ち・小節単位へ切り上げ")
    func projectionCap() {
        var document = DrumOrbitDocument()
        document.update(37) { $0.setCycle(.beats3); $0.toggleStep(0) }
        document.update(36) { $0.setCycle(.bars4); $0.toggleStep(0) }  // lcm(3, 16) = 48 拍
        #expect(document.projectionLengthBeats == 48)
        document.update(38) { $0.setCycle(.beats2); $0.toggleStep(0) }
        document.update(39) { orbit in orbit = PadOrbit(cycle: .beats3) }  // 打点なしは数えない
        #expect(document.projectionLengthBeats == 48)
        var odd = DrumOrbitDocument()
        odd.update(40) { $0.setCycle(.beats3); $0.toggleStep(0) }
        #expect(odd.projectionLengthBeats == 4)  // 3 拍 → 1 小節へ切り上げ
    }
}

// MARK: - レイアウト

@Suite("Drum Pad Orbits — 物理シルエット")
struct DrumOrbitLayoutTests {
    @Test("FGDP-50 は 26 パッド（上部 A1–A8 + アーチ 18）、ノートは padMap に従う")
    func fgdpCells() {
        let cells = DrumOrbitLayout.fgdp50.cells()
        #expect(cells.count == 26)
        #expect(cells.filter(\.isTopRow).map(\.label) == FgdpPadID.topRow.map(\.rawValue))
        #expect(Set(cells.map(\.note)).count == 26)
        #expect(cells.first { $0.label == "K" }?.shape == .arc)
        #expect(cells.first { $0.label == "S1" }?.shape == .arc)
        var map = FgdpPadMap.p07
        map.learn(.k, note: 35)
        #expect(DrumOrbitLayout.fgdp50.cells(padMap: map).first { $0.label == "K" }?.note == 35)
    }

    @Test("Fgdp50Silhouette: 26 パッド CAD 輪郭の Green 重心算出・対称性・アスペクト比・反転規則")
    func silhouetteSymmetryAndMirror() {
        #expect(Fgdp50Silhouette.contours.count == 26)
        #expect(Fgdp50Silhouette.aspectRatio == 1.4492)
        // ① 全 26 パッドで contour.center が独立数値積分（512 分割ポリゴンの Green 積分）と 1e-6 以内で一致し外接矩形内にある
        func independentCentroid(_ segments: [Fgdp50Silhouette.Segment]) -> CGPoint {
            var poly: [CGPoint] = []
            var cur = CGPoint.zero
            var start = CGPoint.zero
            for seg in segments {
                switch seg {
                case let .m(x, y): cur = CGPoint(x: x, y: y); start = cur; poly.append(cur)
                case let .l(x, y): cur = CGPoint(x: x, y: y); poly.append(cur)
                case let .c(x1, y1, x2, y2, x, y):
                    let p0 = cur
                    for i in 1...512 {
                        let t = CGFloat(i) / 512, mt = 1 - t
                        let bx = mt*mt*mt*p0.x + 3*mt*mt*t*x1 + 3*mt*t*t*x2 + t*t*t*x
                        let by = mt*mt*mt*p0.y + 3*mt*mt*t*y1 + 3*mt*t*t*y2 + t*t*t*y
                        poly.append(CGPoint(x: bx, y: by))
                    }
                    cur = CGPoint(x: x, y: y)
                case .z:
                    if poly.last != start { poly.append(start) }
                    cur = start
                }
            }
            var area2: CGFloat = 0, cx: CGFloat = 0, cy: CGFloat = 0
            for i in 0..<(poly.count - 1) {
                let a = poly[i], b = poly[i + 1]
                let cross = a.x * b.y - b.x * a.y
                area2 += cross
                cx += (a.x + b.x) * cross
                cy += (a.y + b.y) * cross
            }
            return CGPoint(x: cx / (3 * area2), y: cy / (3 * area2))
        }
        for pad in FgdpPadID.allCases {
            let c = Fgdp50Silhouette.contour(for: pad)
            let computed = independentCentroid(c.segments)
            #expect(abs(c.center.x - computed.x) < 1e-6)
            #expect(abs(c.center.y - computed.y) < 1e-6)
            #expect(c.boundingBox.contains(c.center))
        }
        // A1 の対称軸 x = 0.05365（旧手書き値の約 0.5pt ズレが無いこと）
        #expect(abs(Fgdp50Silhouette.contour(for: .a1).center.x - 0.05365) < 1e-4)
        // ② 実機 CAD 由来の中央・左右対称ペアが CAD 精度 (< 0.003) で対称
        for centerPad in [FgdpPadID.k, .s1, .s2, .h2] {
            #expect(abs(Fgdp50Silhouette.contour(for: centerPad).center.x - 0.5) < 0.003)
        }
        let pairs: [(FgdpPadID, FgdpPadID)] = [
            (.c1, .c2), (.h1, .h3), (.r1, .r2), (.t1, .t6), (.t2, .t5), (.t3, .t4), (.m1, .m2),
        ]
        for (left, right) in pairs {
            let l = Fgdp50Silhouette.contour(for: left)
            let r = Fgdp50Silhouette.contour(for: right)
            #expect(abs(l.center.x + r.center.x - 1.0) < 0.003)
            #expect(abs(l.center.y - r.center.y) < 0.003)
            #expect(l.inradius == r.inradius)
        }
        // ③ 反転は下部 18 パッドのみ厳密に n.x + m.x == 1.0 (< 1e-9)、上部 A1–A8 は固定
        for pad in FgdpPadID.allCases {
            let n = Fgdp50Silhouette.normalizedCenter(for: pad, mirrored: false)
            let m = Fgdp50Silhouette.normalizedCenter(for: pad, mirrored: true)
            if pad.isTopRow {
                #expect(n == m)
            } else {
                #expect(abs(n.x + m.x - 1.0) < 1e-9)
                #expect(n.y == m.y)
            }
            let c = Fgdp50Silhouette.contour(for: pad)
            #expect(c.topY < c.center.y && c.center.y < c.bottomY)
        }
        // 異形パッドの下縁（center.x 交点）が斜め下辺・弓形下辺を追従する
        #expect(abs(Fgdp50Silhouette.contour(for: .c1).bottomY - 0.3352) < 0.005)
        #expect(abs(Fgdp50Silhouette.contour(for: .s1).bottomY - 0.5909) < 0.005)
        #expect(abs(Fgdp50Silhouette.contour(for: .k).bottomY - 1.0) < 0.005)
    }

    @Test("単一右下ラベルスロット（半文字上マージン・サンプル名置換・反転対応）と重心オービット円のクリアランス")
    func zeroReflowPadGeometry() {
        let area = Fgdp50Silhouette.fittedRect(in: CGSize(width: 404, height: 280))
        #expect(Fgdp50Silhouette.showLabelsStorageKey == "ladyland.padSurface.showLabels")
        // ラベル優先順: FLOW 上段役割 > サンプル名 > Pad ID
        let flowRole = Fgdp50Silhouette.resolvePadLabel(pad: .a1, fallbackLabel: "A1", flowMode: true, sourceName: "Cowbell")
        #expect(flowRole.text == "SOURCE" && flowRole.kind == .flowRole)
        let sample = Fgdp50Silhouette.resolvePadLabel(pad: .k, fallbackLabel: "K", flowMode: true, sourceName: "Kick")
        #expect(sample.text == "Kick" && sample.kind == .sample)
        let playTop = Fgdp50Silhouette.resolvePadLabel(pad: .a1, fallbackLabel: "A1", flowMode: false, sourceName: "Cowbell")
        #expect(playTop.text == "Cowbell" && playTop.kind == .sample)
        let fallback = Fgdp50Silhouette.resolvePadLabel(pad: .k, fallbackLabel: "K", flowMode: true, sourceName: nil)
        #expect(fallback.text == "K" && fallback.kind == .padID)
        let blankFallback = Fgdp50Silhouette.resolvePadLabel(pad: .k, fallbackLabel: "K", flowMode: true, sourceName: "  ")
        #expect(blankFallback.text == "K" && blankFallback.kind == .padID)

        for mirrored in [false, true] {
            for pad in FgdpPadID.allCases {
                let c = Fgdp50Silhouette.contour(for: pad)
                let path = Fgdp50Silhouette.path(for: pad, in: area, mirrored: mirrored).cgPath
                let bounds = Fgdp50Silhouette.bounds(for: pad, in: area, mirrored: mirrored)
                let center = Fgdp50Silhouette.center(for: pad, in: area, mirrored: mirrored)
                let topLeft = Fgdp50Silhouette.topLeftAnchor(for: pad, in: area, mirrored: mirrored)
                let bottomRight = Fgdp50Silhouette.bottomRightAnchor(for: pad, in: area, mirrored: mirrored)
                let maxWidth = Fgdp50Silhouette.bottomRightMaxWidth(for: pad, in: area, mirrored: mirrored)
                let span = Fgdp50Silhouette.verticalSpan(for: pad, in: area)
                let padHeight = max(1, span.bottom - span.top)
                let inradius = Fgdp50Silhouette.inradius(for: pad, in: area)
                // 半文字＋枠線マージン分、底辺からしっかり浮いている
                #expect(c.boundingBox.maxY - c.bottomRight.y >= 0.0159, "\(pad): bottomRight margin too small")
                #expect(c.boundingBox.maxY - c.bottomLeft.y >= 0.0159, "\(pad): bottomLeft margin too small")
                #expect(maxWidth > 0)
                // 内側四隅アンカーと右下ラベル矩形の 4 隅が実際の Bezier 輪郭内部に収まる
                #expect(path.contains(topLeft), "\(pad) mirrored=\(mirrored): topLeft outside contour")
                #expect(path.contains(bottomRight), "\(pad) mirrored=\(mirrored): bottomRight outside contour")
                let labelHeight = 0.021 * area.height
                let labelCorners = [
                    CGPoint(x: bottomRight.x - maxWidth, y: bottomRight.y - labelHeight),
                    CGPoint(x: bottomRight.x, y: bottomRight.y - labelHeight),
                    CGPoint(x: bottomRight.x - maxWidth, y: bottomRight.y),
                    bottomRight,
                ]
                for corner in labelCorners {
                    #expect(path.contains(corner), "\(pad) mirrored=\(mirrored): label corner \(corner) outside contour")
                }
                // Drum Pad Orbits 側: オービット円は重心ど真ん中・フル半径 0.58 で右下アンカーと十分なクリアランス
                let orbit = Fgdp50Silhouette.orbitGeometry(
                    center: center, bottomRight: bottomRight,
                    bottomRightMaxWidth: maxWidth,
                    padHeight: padHeight, baseRadius: inradius * 0.58
                )
                #expect(orbit.orbitCenter == center)
                #expect(abs(orbit.orbitRadius - inradius * 0.58) < 1e-6)
                let distToBR = hypot(bottomRight.x - center.x, bottomRight.y - center.y)
                #expect(distToBR > orbit.orbitRadius + 8.0, "\(pad) mirrored=\(mirrored): insufficient orbit/label clearance")
                // Finger Sampler 50 側: LED は内側左上隅・単一ラベルスロットは内側右下隅
                let sampler = Fgdp50Silhouette.samplerPadGeometry(
                    for: pad, bounds: bounds, topLeft: topLeft,
                    bottomRight: bottomRight, bottomRightMaxWidth: maxWidth
                )
                #expect(sampler.ledCenter.x < sampler.labelBottomRight.x)
                #expect(sampler.ledCenter.y < sampler.labelBottomRight.y)
                #expect(sampler.labelMaxWidth > 0)
            }
        }
    }

    @Test("Right / Left 反転は下部 18 だけ（A1–A8 は対象外）")
    func mirror() {
        let normal = DrumOrbitLayout.fgdp50.cells()
        let mirrored = DrumOrbitLayout.fgdp50.cells(mirrored: true)
        for (a, b) in zip(normal, mirrored) {
            if a.isTopRow {
                #expect(a.center == b.center)
            } else {
                #expect(abs(a.center.x + b.center.x - 1) < 1e-9)
                #expect(a.center.y == b.center.y)
            }
        }
    }

    @Test("4×4（36–51）と 4×2（LPD8 PROG 1）")
    func grids() {
        #expect(Set(DrumOrbitLayout.grid4x4.cells().map(\.note)) == Set(36...51))
        #expect(DrumOrbitLayout.grid4x2.cells().map(\.note) == Lpd8DefaultPadNotes.program1)
    }

    @Test("自動選択: Finger Drum Pad → FGDP-50、LPD8 のみ → 4×2")
    func autoSelect() {
        #expect(DrumOrbitLayout.autoSelect(connectedSources: ["LPD8", "Finger Drum Pad"]) == .fgdp50)
        #expect(DrumOrbitLayout.autoSelect(connectedSources: ["LPD8 mk2"]) == .grid4x2)
        #expect(DrumOrbitLayout.autoSelect(connectedSources: []) == .fgdp50)
    }
}

// MARK: - 再生 / Overdub / ERASE エンジン

@MainActor
private final class Harness {
    let controller = DrumOrbitController()
    var sent: [(track: Int, bytes: [UInt8])] = []
    var clock: TimeInterval = 100

    init(bpm: Double = 120) {
        controller.tempo = { bpm }
        controller.now = { [unowned self] in clock }
        controller.send = { [unowned self] track, bytes in sent.append((track, bytes)) }
    }

    var noteOns: [UInt8] { sent.filter { $0.bytes[0] & 0xf0 == 0x90 }.map { $0.bytes[1] } }
}

@Suite("Drum Pad Orbits — 再生・Overdub・ERASE")
@MainActor
struct DrumOrbitControllerTests {
    @Test("再生: 打点を拍どおりに Drum 席へ送り、長さの後で Note Off")
    func playback() {
        let h = Harness()
        h.controller.toggleStep(0, track: drum, note: 36)
        h.controller.toggleStep(8, track: drum, note: 36)  // 1 Bar / 16 分割 → 2 拍目
        h.controller.play()
        h.controller.advance(to: 1)
        #expect(h.sent.map(\.bytes) == [[0x90, 36, 100]])
        #expect(h.sent.allSatisfy { $0.track == drum })
        h.controller.advance(to: 2.5)
        #expect(h.noteOns == [36, 36])
        #expect(h.sent.contains { $0.bytes == [0x80, 36, 0] })
        h.controller.stop()
        #expect(!h.controller.isPlaying)
    }

    @Test("時計: tempo（playbackBPM）で拍が進む")
    func clock() {
        let h = Harness(bpm: 120)
        h.controller.play()
        h.clock += 1  // 120 BPM で 1 秒 = 2 拍
        #expect(abs(h.controller.beat(at: h.clock) - 2) < 1e-9)
    }

    @Test("Overdub: 再生中の打鍵を刻み、刻んだその打点は直後の tick で二重発音しない")
    func overdubSkipsJustRecorded() {
        let h = Harness()
        h.controller.play()
        h.controller.setRecording(true)
        h.controller.advance(to: 0.95)
        // 拍 0.98 で叩く → 1/16 で拍 1.0 へ。発音はもう実機の打鍵で鳴っている
        h.controller.record(track: drum, note: 38, velocity: 110, atBeat: 0.98)
        #expect(h.controller.document(for: drum).orbit(for: 38).hits == [OrbitHit(phase: 0.25, velocity: 110)])
        h.controller.advance(to: 1.5)
        #expect(!h.noteOns.contains(38))
        // 次の周回では鳴る
        h.controller.advance(to: 5.5)
        #expect(h.noteOns.filter { $0 == 38 }.count == 1)
    }

    @Test("Overdub: 録音中でないとき・停止中は刻まない。FLOW の操作子ノートは無視")
    func overdubGuards() {
        let h = Harness()
        h.controller.isControlNote = { _, note in note == 67 }
        h.controller.padInput(track: drum, status: 0x99, note: 36, velocity: 100, time: h.clock)
        #expect(!h.controller.document(for: drum).hasHits)
        #expect(h.controller.selectedNote(for: drum) == 36)  // Last-Hit 追従は効く
        h.controller.setRecording(true)  // 録音を入れると回り出す
        #expect(h.controller.isPlaying)
        h.controller.padInput(track: drum, status: 0x99, note: 67, velocity: 100, time: h.clock)
        #expect(h.controller.selectedNote(for: drum) == 36)
        #expect(!h.controller.document(for: drum).hasHits)
        h.clock += 0.02
        h.controller.padInput(track: drum, status: 0x99, note: 36, velocity: 100, time: h.clock)
        #expect(h.controller.document(for: drum).orbit(for: 36).hits.count == 1)
    }

    @Test("FLOW の操作子ノート（A1–A8）はシーケンサーから鳴らさない（サンプラーの操作を誤発火させない）")
    func controlNotesAreNotFired() {
        let h = Harness()
        h.controller.toggleStep(0, track: drum, note: 67)
        h.controller.toggleStep(0, track: drum, note: 36)
        var flow = true
        h.controller.isControlNote = { _, note in flow && note == 67 }
        h.controller.play()
        h.controller.advance(to: 0.5)
        h.controller.audition(track: drum, note: 67)
        #expect(h.noteOns == [36])
        flow = false  // PLAY モードでは 26 パッドすべて発音
        h.controller.advance(to: 4.5)
        #expect(h.noteOns == [36, 67, 36] || h.noteOns == [36, 36, 67])
    }

    @Test("ERASE: 押している間に叩いたパッドだけ、針が通過した打点（ラップアラウンド含む）を消す")
    func eraseHoldAndPad() {
        let h = Harness()
        for step in [0, 4, 15] { h.controller.toggleStep(step, track: drum, note: 36) }
        h.controller.toggleStep(0, track: drum, note: 38)
        h.controller.play()
        h.controller.advance(to: 3.9)
        h.controller.handleTransport(.eraseHeld(true), track: drum)
        h.controller.padInput(track: drum, status: 0x99, note: 36, velocity: 100, time: h.clock)
        // 拍 3.9 → 4.1（位相 0.975 → 0.025）: 15 ステップ目（0.9375）は通過済み、0 は消える
        h.controller.advance(to: 4.1)
        #expect(h.controller.document(for: drum).orbit(for: 36).hits.map(\.phase) == [0.25, 0.9375])
        #expect(h.controller.document(for: drum).orbit(for: 38).hits.count == 1)  // 叩いていないパッドは残る
        h.controller.handleTransport(.eraseHeld(false), track: drum)
        #expect(h.controller.eraseArmed.isEmpty)
        h.controller.advance(to: 5.5)
        #expect(h.controller.document(for: drum).orbit(for: 36).hits.count == 2)
    }

    @Test("A4–A7: ORBIT REC / QUANTIZE / CYCLE（フォーカス中のパッドの周期）")
    func transportActions() {
        let h = Harness()
        h.controller.handleTransport(.orbitRecord(true), track: drum)
        #expect(h.controller.isRecording && h.controller.isPlaying)
        h.controller.handleTransport(.quantize(.sixteenthSwing), track: drum)
        #expect(h.controller.document(for: drum).quantize == .sixteenthSwing)
        h.controller.handleTransport(.cycle(.beats3), track: drum)  // 選択なし → 何もしない
        #expect(h.controller.document(for: drum).notes.isEmpty)
        h.controller.select(track: drum, note: 37)
        h.controller.handleTransport(.cycle(.beats3), track: drum)
        #expect(h.controller.document(for: drum).orbit(for: 37).cycle == .beats3)
        #expect(h.controller.document(for: drum).orbit(for: 36).cycle == .bar1)
        h.controller.handleTransport(.orbitRecord(false), track: drum)
        #expect(!h.controller.isRecording)
    }

    @Test("画面の操作はサンプラーへ写る（Rec / Quantize / 選択パッドの周期）")
    func samplerSync() {
        let h = Harness()
        var syncs: [DrumOrbitController.SamplerSync] = []
        h.controller.onSamplerSync = { _, sync in syncs.append(sync) }
        h.controller.setQuantize(.off, track: drum)
        h.controller.select(track: drum, note: 36)
        h.controller.setCycle(.bars2, track: drum, note: 36)
        h.controller.setRecording(true)
        #expect(syncs.contains(.init(quantize: .off)))
        #expect(syncs.contains(.init(cycle: .bar1)))
        #expect(syncs.contains(.init(cycle: .bars2)))
        #expect(syncs.contains(.init(recording: true)))
    }

    @Test("打点ドットの減衰点灯は約 180ms で 0 へ")
    func flashDecays() {
        let h = Harness()
        h.controller.toggleStep(0, track: drum, note: 36)
        h.controller.play()
        h.controller.advance(to: 0.1, at: 50)
        #expect(h.controller.flashLevel(track: drum, note: 36, phase: 0, at: 50) == 1)
        #expect(h.controller.flashLevel(track: drum, note: 36, phase: 0, at: 50.09) > 0.4)
        #expect(h.controller.flashLevel(track: drum, note: 36, phase: 0, at: 50.2) == 0)
    }
}

// MARK: - Finger Sampler 50 結合

@Suite("Drum Pad Orbits × Finger Sampler 50（A4–A7）")
@MainActor
struct DrumOrbitSamplerIntegrationTests {
    private func makeSampler() throws -> LadyMultiSampler {
        let sampler = try LadyMultiSampler(componentDescription: LadyMultiSampler.registeredDescription)
        sampler.samplesDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ldms-orbit-\(UUID().uuidString)", isDirectory: true)
        sampler.fgdpOutput = { _ in false }
        return sampler
    }

    private func press(_ sampler: LadyMultiSampler, _ bytes: [UInt8]) {
        var bytes = bytes
        sampler.scheduleMIDIEventBlock!(AUEventSampleTimeImmediate, 0, bytes.count, &bytes)
        sampler.processControlEvents()
    }

    @Test("A4 ORBIT REC / A5 ERASE（9n kk 00 で解除）/ A6 QUANTIZE / A7 CYCLE が Orbit の状態を動かす")
    func samplerTransportDrivesOrbit() throws {
        let sampler = try makeSampler()
        let h = Harness()
        sampler.onTransport = { action in
            MainActor.assumeIsolated { h.controller.handleTransport(action, track: drum) }
        }
        h.controller.onSamplerSync = { _, sync in
            sampler.syncOrbitState(recording: sync.recording, quantize: sync.quantize, cycle: sync.cycle)
        }
        let map = FgdpPadMap.p07
        press(sampler, [0x99, map.note(for: .a4), 100])
        #expect(h.controller.isRecording && h.controller.isPlaying)

        press(sampler, [0x99, map.note(for: .a5), 101])
        #expect(h.controller.samplerEraseHeld && h.controller.isEraseActive)
        press(sampler, [0x99, map.note(for: .a5), 0])  // FGDP-50 の Note Off
        #expect(!h.controller.samplerEraseHeld)

        h.controller.setQuantize(.off, track: drum)  // 画面 → サンプラーへ写す
        press(sampler, [0x99, map.note(for: .a6), 102])
        #expect(h.controller.document(for: drum).quantize == .sixteenth)

        // K を選ぶとサンプラーの CYCLE の起点が K の周期（1 Bar）へ揃い、A7 で次（2 Bars）へ
        h.controller.select(track: drum, note: map.note(for: .k))
        h.controller.setCycle(.beats2, track: drum, note: map.note(for: .k))
        press(sampler, [0x99, map.note(for: .a7), 103])
        #expect(h.controller.document(for: drum).orbit(for: map.note(for: .k)).cycle == .beats3)

        // A4 をもう一度 → 止める（サンプラーと Orbit の Rec が食い違わない）
        press(sampler, [0x99, map.note(for: .a4), 104])
        #expect(!h.controller.isRecording)
    }

    @Test("routeFingerDrum → padInput: FLOW / PLAY 両モードで上段 A1–A8 直後 8ms 以内・同一ベロシティの LinkGroup ゴーストを除外し、下部和音・LPD8 は通す")
    func padInputSuppressesLinkGroupGhost() throws {
        let sampler = try makeSampler()
        let h = Harness()
        let map = FgdpPadMap.p07
        let router = MIDIRouter()
        router.setDrumsTarget(delivery: nil, track: drum, multiSampler: sampler)
        router.observeDrumHits { track, status, note, velocity, time in
            MainActor.assumeIsolated {
                h.controller.padInput(track: track, status: status, note: note, velocity: velocity, time: time)
            }
        }
        h.controller.isControlNote = { _, note in
            sampler.flowState.mode == .flow && sampler.flowState.learningPad == nil
                && sampler.padMap.pad(forNote: note)?.isTopRow == true
        }
        h.controller.setRecording(true)

        // FLOW モード: A1 + 同時 H1 同一ベロシティ → 両方とも Orbits に選択・刻印されない
        router.routeFingerDrum(0x99, map.note(for: .a1), 100, time: 1.000)
        router.routeFingerDrum(0x99, map.note(for: .h1), 100, time: 1.002)
        #expect(h.controller.selectedNote(for: drum) == nil)
        #expect(!h.controller.document(for: drum).hasHits)
        // 異なるベロシティは通常受理
        router.routeFingerDrum(0x99, map.note(for: .h1), 95, time: 1.003)
        #expect(h.controller.selectedNote(for: drum) == map.note(for: .h1))
        #expect(h.controller.document(for: drum).orbit(for: map.note(for: .h1)).hits.count == 1)
        // 8ms 超の同一ベロシティも通常受理
        router.routeFingerDrum(0x99, map.note(for: .s1), 100, time: 1.020)
        #expect(h.controller.selectedNote(for: drum) == map.note(for: .s1))
        #expect(h.controller.document(for: drum).orbit(for: map.note(for: .s1)).hits.count == 1)

        // PLAY モード: A1→H1 / A7→A2 の同時ゴーストを捨て、叩いた A1 / A7 自体にフォーカス・記録が残る
        sampler.setMode(.play)
        router.routeFingerDrum(0x99, map.note(for: .a1), 65, time: 2.000)
        router.routeFingerDrum(0x99, map.note(for: .h1), 65, time: 2.001)
        #expect(h.controller.selectedNote(for: drum) == map.note(for: .a1))
        #expect(h.controller.document(for: drum).orbit(for: map.note(for: .a1)).hits.count == 1)
        #expect(h.controller.document(for: drum).orbit(for: map.note(for: .h1)).hits.count == 1) // 増えない

        router.routeFingerDrum(0x99, map.note(for: .a7), 55, time: 2.050)
        router.routeFingerDrum(0x99, map.note(for: .a2), 55, time: 2.051)
        #expect(h.controller.selectedNote(for: drum) == map.note(for: .a7))
        #expect(h.controller.document(for: drum).orbit(for: map.note(for: .a7)).hits.count == 1)
        #expect(h.controller.document(for: drum).orbit(for: map.note(for: .a2)).hits.isEmpty)

        // 下部 18 パッド同士（K + M2）の同一ベロシティ同時和音は抑止せず両方通す
        router.routeFingerDrum(0x99, map.note(for: .k), 100, time: 2.100)
        router.routeFingerDrum(0x99, map.note(for: .m2), 100, time: 2.101)
        #expect(h.controller.selectedNote(for: drum) == map.note(for: .m2))
        #expect(h.controller.document(for: drum).orbit(for: map.note(for: .k)).hits.count == 1)
        #expect(h.controller.document(for: drum).orbit(for: map.note(for: .m2)).hits.count == 1)

        // 同一上段パッド A1 を 0ms と 6ms に連打すると窓が更新され、10ms の H1 ゴーストも抑制される
        sampler.setMode(.flow)
        router.routeFingerDrum(0x99, map.note(for: .a1), 100, time: 3.000)
        router.routeFingerDrum(0x99, map.note(for: .a1), 100, time: 3.006)
        router.routeFingerDrum(0x99, map.note(for: .h1), 100, time: 3.010)
        #expect(h.controller.selectedNote(for: drum) == map.note(for: .m2))

        // LPD8（routeDrums）からの同一ベロシティ同時打鍵は上段番号と重なっても抑止しない
        sampler.setMode(.play)
        router.routeDrums(0x99, map.note(for: .a3), 90, deviceID: "lpd8")
        router.routeDrums(0x99, map.note(for: .c1), 90, deviceID: "lpd8")
        #expect(h.controller.document(for: drum).orbit(for: map.note(for: .a3)).hits.count == 1)
        #expect(h.controller.document(for: drum).orbit(for: map.note(for: .c1)).hits.count == 1)
    }

    @Test("legacyPre113Guessed 自動移行: 終了時保存なしで強制終了・再起動を繰り返しても二重変換されず [37, 47] が保たれる")
    @MainActor
    func legacyPre113MigrationPersistsWithoutCleanShutdown() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-orbit-mig-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try RackDatabase.inMemory()

        // 初回保存: 旧マップ（K=36, S1=38）のサンプラー + Orbits + Story を DB / story.kdl へ書く
        do {
            let setup = AppState(supportDirectory: dir)
            await (try setup.restoreSession(from: db))?.value
            setup.storyController.edit { $0 = StoryDocument() }
            try await setup.rack.load(LadyMultiSampler.catalogEntry, into: setup.rack.slots[0])
            let sampler = try #require(setup.multiSampler(on: 0))
            sampler.loadStarterKit()
            sampler.applyPadMap(.legacyPre113Guessed)
            setup.drumOrbits.toggleStep(0, track: 0, note: FgdpPadMap.legacyPre113Guessed.note(for: .k), velocity: 110)
            setup.drumOrbits.toggleStep(4, track: 0, note: FgdpPadMap.legacyPre113Guessed.note(for: .s1), velocity: 100)
            setup.syncDrumOrbitsToStory(track: 0)
            setup.saveRack(refresh: .all, synchronous: true)
        }

        let p07 = FgdpPadMap.p07
        let expectedNotes: Set<UInt8> = [p07.note(for: .k), p07.note(for: .s1)] // [37, 47]

        // 終了時保存（saveRack / prepareForTermination）を一切呼ばずに 3 回起動を繰り返す
        for launch in 1...3 {
            let app = AppState(supportDirectory: dir)
            await (try app.restoreSession(from: db))?.value
            let sampler = try #require(app.multiSampler(on: 0))
            #expect(sampler.padMap == p07, "launch \(launch): padMap is p07")
            #expect(Set(app.drumOrbits.document(for: 0).notes) == expectedNotes, "launch \(launch): orbits stay [37, 47]")
            let pattern = try #require(app.storyController.document.patterns.first { $0.trackIndex == 0 })
            guard case let .midi(events) = pattern.kind else {
                Issue.record("expected .midi pattern on launch \(launch)")
                return
            }
            #expect(Set(events.map(\.note)) == expectedNotes, "launch \(launch): story stays [37, 47]")
        }
    }

    @Test(".lldata 席のみ取り込み（includeGlobals=false）: 旧サンプラーを読み込んでも現在の Workspace の p07 Orbits / Story を壊さない")
    @MainActor
    func lldataSlotOnlyImportDoesNotCorruptExistingWorkspaceOrbitsOrStory() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-lldata-mig-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try RackDatabase.inMemory()

        // 旧マップ（legacyPre113Guessed）のサンプラーを持つ .lldata を作る
        let exportedText: String
        do {
            let exporter = AppState(supportDirectory: dir.appendingPathComponent("exp", isDirectory: true))
            await (try exporter.restoreSession(from: try RackDatabase.inMemory()))?.value
            try await exporter.rack.load(LadyMultiSampler.catalogEntry, into: exporter.rack.slots[0])
            let legacySampler = try #require(exporter.multiSampler(on: 0))
            legacySampler.loadStarterKit()
            legacySampler.applyPadMap(.legacyPre113Guessed)
            exporter.rack.refreshAllStateCaches()
            let snap = exporter.rack.snapshot()
            exportedText = LlDataSnapshot.export(snap, at: Date(timeIntervalSince1970: 0))
        }
        let lldata = try LlDataSnapshot.import(exportedText)

        // 受け側 Workspace は既に p07（K=37, S1=47）の Orbits と Story を持っている
        let p07 = FgdpPadMap.p07
        let expectedNotes: Set<UInt8> = [p07.note(for: .k), p07.note(for: .s1)] // [37, 47]
        let app = AppState(supportDirectory: dir)
        await (try app.restoreSession(from: db))?.value
        app.storyController.edit { $0 = StoryDocument() }
        app.drumOrbits.toggleStep(0, track: 0, note: p07.note(for: .k), velocity: 110)
        app.drumOrbits.toggleStep(4, track: 0, note: p07.note(for: .s1), velocity: 100)
        app.syncDrumOrbitsToStory(track: 0)
        app.saveRack(refresh: .all, synchronous: true)

        // 席 0 だけ（includeGlobals: false）を取り込む
        app.applySnapshot(lldata, slotIndices: [0], includeGlobals: false)
        while app.isApplyingSnapshot {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(app.multiSampler(on: 0)?.padMap == p07)
        #expect(Set(app.drumOrbits.document(for: 0).notes) == expectedNotes, "現在の p07 Orbits [37, 47] が壊れない")
        let pattern = try #require(app.storyController.document.patterns.first { $0.trackIndex == 0 })
        if case let .midi(events) = pattern.kind {
            #expect(Set(events.map(\.note)) == expectedNotes, "現在の p07 Story [37, 47] が壊れない")
        } else {
            Issue.record("expected .midi pattern")
        }
    }

    @Test("Story ライブ録音: FGDP-50 の LinkGroup ゴーストは除外し、Keystage 等の鍵盤和音（C4=60 + E4=64 同一ベロシティ）は 2 音とも録音する")
    @MainActor
    func storyRecordingKeepsKeyboardChordsWhileFilteringFgdpGhost() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-story-chord-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = AppState(supportDirectory: dir)
        app.storyController.edit { $0 = StoryDocument() }
        try await app.rack.load(LadyMultiSampler.catalogEntry, into: app.rack.drumSlot)
        let drumSampler = try #require(app.multiSampler(on: StoryDocument.drumTrackIndex))
        drumSampler.setMode(.play)
        app.select(0)
        app.router.setKeyboardTarget(delivery: nil, track: 0)
        app.router.setDrumsTarget(
            delivery: nil, track: StoryDocument.drumTrackIndex, multiSampler: drumSampler)

        // Story 録音を開始（capture + observeNotes が配線される）
        app.storyController.toggleRecord()
        try await Task.sleep(for: .milliseconds(5))

        // 1) Keystage（routeKeyboard）から C4(60 = p07 の A7 と同番号) + E4(64) を同一ベロシティ 100 で同時打鍵
        app.router.routeKeyboard(0x90, 60, 100, origin: .keystage, deviceID: "keystage")
        app.router.routeKeyboard(0x90, 64, 100, origin: .keystage, deviceID: "keystage")
        try await Task.sleep(for: .milliseconds(15))
        app.router.routeKeyboard(0x80, 60, 0, origin: .keystage, deviceID: "keystage")
        app.router.routeKeyboard(0x80, 64, 0, origin: .keystage, deviceID: "keystage")

        // 2) FGDP-50（routeFingerDrum）から A1(54) + H1(50 ゴースト) を同一ベロシティ 80 で同時打鍵
        app.router.routeFingerDrum(0x99, 54, 80, deviceID: "fgdp-live", time: ProcessInfo.processInfo.systemUptime)
        app.router.routeFingerDrum(0x99, 50, 80, deviceID: "fgdp-live", time: ProcessInfo.processInfo.systemUptime)
        try await Task.sleep(for: .milliseconds(15))
        app.router.routeFingerDrum(0x99, 54, 0, deviceID: "fgdp-live")
        app.router.routeFingerDrum(0x99, 50, 0, deviceID: "fgdp-live")

        // DispatchQueue.main.async キューを消化してから録音を閉じて保存
        try await Task.sleep(for: .milliseconds(30))
        app.storyController.stop()

        let keystageNotes = app.storyController.document.patterns
            .filter { $0.trackIndex == 0 }
            .flatMap { pattern -> [UInt8] in
                if case let .midi(notes) = pattern.kind { return notes.map(\.note) }
                return []
            }
        #expect(Set(keystageNotes) == [60, 64], "鍵盤の同時和音 C4(60) + E4(64) は 2 音とも録音される")

        let fgdpNotes = app.storyController.document.patterns
            .filter { $0.trackIndex == StoryDocument.drumTrackIndex }
            .flatMap { pattern -> [UInt8] in
                if case let .midi(notes) = pattern.kind { return notes.map(\.note) }
                return []
            }
        #expect(fgdpNotes == [54], "FGDP-50 の A1(54) のみ録音され、同時 H1(50) ゴーストは除外される")
    }
}

// MARK: - Compose FocusGroup

@Suite("Drum Pad Orbits — Compose FocusGroup のタブ")
struct ComposeFocusTabIDTests {
    @Test("`.drumOrbits` 表示中は AU を誰にも貸さない（composeEmpty）。`.plugin` は従来どおり")
    func custody() {
        let id = UUID()
        #expect(ComposeFocusCustody.resolve(
            workspaceTab: .compose, focusGroupCollapsed: false,
            activeID: .drumOrbits(trackIndex: drum), isLive: { _ in true }) == .composeEmpty)
        #expect(ComposeFocusCustody.resolve(
            workspaceTab: .compose, focusGroupCollapsed: false,
            activeID: .plugin(id), isLive: { $0 == id }) == .composeTab(id))
        #expect(ComposeFocusCustody.resolve(
            workspaceTab: .play, focusGroupCollapsed: false,
            activeID: .drumOrbits(trackIndex: drum), isLive: { _ in true }) == .legacy)
    }

    @Test("`.plugin` と `.drumOrbits` のピン留め同居。prune はノードだけ掃除し Orbits タブは残す")
    func pinnedTogether() {
        let a = UUID(), dead = UUID()
        var tabs = CUPinnableTabState<ComposeFocusTabID>()
        tabs.pin(.plugin(a))
        tabs.pin(.drumOrbits(trackIndex: drum))
        tabs.pin(.plugin(dead))
        tabs.focus(.drumOrbits(trackIndex: drum))
        let pruned = ComposeFocusCustody.pruned(tabs, liveIDs: [a])
        #expect(pruned.pinnedIDs == [.plugin(a), .drumOrbits(trackIndex: drum)])
        #expect(pruned.activeID == .drumOrbits(trackIndex: drum))
    }

    @Test("永続化: プラグインは UUID のまま（後方互換）、Orbits は drum-orbits:<track>")
    func persistence() throws {
        let id = UUID()
        #expect(ComposeFocusTabID.plugin(id).persistedString == id.uuidString)
        #expect(ComposeFocusTabID(persistedString: id.uuidString) == .plugin(id))
        #expect(ComposeFocusTabID.drumOrbits(trackIndex: 64).persistedString == "drum-orbits:64")
        #expect(ComposeFocusTabID(persistedString: "drum-orbits:64") == .drumOrbits(trackIndex: 64))
        #expect(ComposeFocusTabID(persistedString: "drum-orbits:x") == nil)
        #expect(ComposeFocusTabID(persistedString: "garbage") == nil)

        var tabs = CUPinnableTabState<ComposeFocusTabID>()
        tabs.pin(.plugin(id))
        tabs.focus(.drumOrbits(trackIndex: drum))
        var prefs = WindowPreferences(mode: .windowed)
        prefs.composeFocusTabs = tabs
        let text = KDLMini.emit([prefs.kdlNode()])
        #expect(text.contains("drum-orbits:64"))
        let back = try #require(WindowPreferences.decodeKDL(try KDLMini.parse(text)))
        #expect(back.composeFocusTabs == tabs)
        let json = try JSONDecoder().decode(WindowPreferences.self, from: JSONEncoder().encode(prefs))
        #expect(json.composeFocusTabs == tabs)
    }

    @Test("AppState: Drums のピルから開くと Compose のまま下段に出て、畳んでいれば開く。AU は貸さない")
    @MainActor
    func openFromAppState() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-orbits-tab-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = AppState(supportDirectory: dir)
        await (try app.restoreSession(from: try RackDatabase.inMemory()))?.value
        app.windowPlacement.workspaceTab = .compose
        let limiter = PluginNode.makeDefaultMasterPeakLimiter(hostTempo: app.rack.hostTempo)
        app.rack.masterStrip.setAudioFXNodes([limiter])
        app.composePin(limiter.id)
        #expect(app.focusPaneNodeID == limiter.id)

        app.setComposeFocusCollapsed(true)
        app.openDrumPadOrbits(track: drum)
        #expect(!app.windowPlacement.composeFocusCollapsed)
        #expect(app.windowPlacement.workspaceTab == .compose)
        #expect(app.composeFocusTabState.activeID == .drumOrbits(trackIndex: drum))
        #expect(app.composeFocusCustody == .composeEmpty)
        #expect(app.focusPaneNodeID == nil)

        app.openDrumPadOrbits(track: drum, pin: true)
        #expect(app.composeFocusTabState.pinnedIDs == [.plugin(limiter.id), .drumOrbits(trackIndex: drum)])
        app.composeFocus(limiter.id)
        #expect(app.focusPaneNodeID == limiter.id)
        app.pruneComposeFocusTabs()
        #expect(app.composeFocusTabState.pinnedIDs.contains(.drumOrbits(trackIndex: drum)))
    }
}

// MARK: - StoryKit Drum 席 & 永続化

@Suite("Drum Pad Orbits — StoryKit Drum 席（index 64）と永続化")
struct DrumOrbitStoryAndPersistenceTests {
    @Test("Drum 席のパターンが KDL で往復する（track=\"drum\"）。既存の 1..64 は不変")
    func storyKDLRoundTrip() throws {
        let drumPattern = Pattern(id: "d", name: "Drums", trackIndex: StoryDocument.drumTrackIndex, lengthBeats: 4,
                                  kind: .midi(notes: [MIDINoteEvent(beat: 0, durationBeats: 0.2, note: 36, velocity: 100)]))
        let last = Pattern(id: "t64", name: "T64", trackIndex: 63, lengthBeats: 4, kind: .midi(notes: []))
        let document = StoryDocument(patterns: [drumPattern, last], steps: [StoryStep(id: "s", patternID: "d")])
        let text = document.encodeKDL()
        #expect(text.contains("track=\"drum\""))
        #expect(text.contains("track=64 "))
        #expect(try StoryDocument.decodeKDL(text) == document)
        // 65 も Drum 席として読む / 66 は不正
        let numeric = text.replacingOccurrences(of: "track=\"drum\"", with: "track=65")
        #expect(try StoryDocument.decodeKDL(numeric) == document)
        let invalid = text.replacingOccurrences(of: "track=\"drum\"", with: "track=66")
        #expect(throws: (any Error).self) { try StoryDocument.decodeKDL(invalid) }
        #expect(StoryDocument.trackIndices == 0...64)
    }

    @Test("Story 再生は Drum 席のノートも解決する / 録音（StoryCapture）も Drum 席を受ける")
    func storyResolveAndCapture() {
        let pattern = Pattern(id: "d", name: "Drums", trackIndex: drum, lengthBeats: 4,
                              kind: .midi(notes: [MIDINoteEvent(beat: 0, durationBeats: 1, note: 36, velocity: 100)]))
        let document = StoryDocument(patterns: [pattern], steps: [StoryStep(id: "s", patternID: "d")])
        #expect(document.resolve(atStoryBeat: 0.5).midi.map(\.trackIndex) == [drum])

        var capture = StoryCapture(mode: .pattern)
        capture.note(track: drum, status: 0x99, note: 38, velocity: 90, at: 0)
        capture.note(track: drum, status: 0x89, note: 38, velocity: 0, at: 0.5)
        var story = StoryDocument()
        capture.commit(to: &story, elapsed: 1)
        #expect(story.patterns.first?.trackIndex == drum)
    }

    @Test("オービット → Story: Drum パターン + 全長を覆う layer Override（他トラックと同時に鳴る）。更新は 1 組、空なら取り除く")
    func storyProjection() {
        var orbit = DrumOrbitDocument()
        orbit.update(36) { $0.toggleStep(0) }
        var story = StoryDocument.starter
        let storyLength = story.totalStoryBeats
        #expect(storyLength > 4)
        story.upsertDrumOrbitProjection(orbit)
        let id = StoryDocument.drumOrbitPatternID(track: drum)
        #expect(story.pattern(id)?.trackIndex == drum)
        #expect(story.pattern(id)?.lengthBeats == storyLength)
        #expect(!story.steps.contains { $0.patternID == id })
        let layer = story.overrides.filter { $0.overridePatternID == id }
        #expect(layer.count == 1 && layer.first?.mode == .layer && layer.first?.startBeat == 0)
        #expect(story.totalStoryBeats == storyLength)  // Story は伸びない
        #expect(story.referencesDrumOrbitProjection(track: drum))
        // 頭の小節で、元のトラック 1 のノートと Drum 席のキックが同時に解決される
        let tracks = Set(story.resolve(atStoryBeat: 0.05).midi.map(\.trackIndex))
        #expect(tracks.contains(0) && tracks.contains(drum))
        // 後半の小節でも鳴る（周期を全長へ敷き詰める）
        #expect(story.resolve(atStoryBeat: 4.05).midi.contains { $0.trackIndex == drum })

        orbit.update(37) { $0.setCycle(.beats3); $0.toggleStep(0) }
        story.upsertDrumOrbitProjection(orbit)
        #expect(story.patterns.filter { $0.id == id }.count == 1)
        #expect(story.overrides.filter { $0.overridePatternID == id }.count == 1)
        #expect(story.pattern(id)?.lengthBeats == max(12, storyLength))

        orbit.clearAll()
        story.upsertDrumOrbitProjection(orbit)
        #expect(story.pattern(id) == nil && !story.referencesDrumOrbitProjection(track: drum))

        // 空の Story では周期の長さで 1 組（Story の長さ = 投影の長さ）
        var empty = StoryDocument()
        orbit.update(36) { $0.toggleStep(0) }
        empty.upsertDrumOrbitProjection(orbit)
        #expect(empty.totalStoryBeats == orbit.projectionLengthBeats)
    }

    @Test("Story が投影を再生している間は Orbits から同じトラックを鳴らさない（二重発音防止）")
    @MainActor
    func suppressedWhileStoryPlaysProjection() {
        let h = Harness()
        h.controller.toggleStep(0, track: drum, note: 36)
        var storyPlaysProjection = true
        h.controller.isTrackSuppressed = { _ in storyPlaysProjection }
        h.controller.play()
        h.controller.advance(to: 1)
        #expect(h.noteOns.isEmpty)
        storyPlaysProjection = false
        h.controller.advance(to: 4.5)
        #expect(h.noteOns == [36])
    }

    private func sampleBank() -> DrumOrbitBank {
        var bank = DrumOrbitBank()
        bank.update(drum) { document in
            document.layout = .grid4x4
            document.mirrored = true
            document.quantize = .sixteenthSwing
            document.update(37) { $0.setCycle(.beats3); $0.record(rawPhase: 1.0 / 3, velocity: 77, quantize: .off) }
            document.update(36) { $0.toggleStep(0, velocity: 120); $0.muted = true }
        }
        return bank
    }

    @Test("DrumOrbitBank の JSON 往復（M1 = 3 拍 × K = 4 拍の独立周期を欠落なく）")
    func bankJSON() throws {
        let bank = sampleBank()
        let json = try #require(bank.persistedJSON)
        let back = try #require(DrumOrbitBank.decode(json: json))
        #expect(back == bank)
        #expect(back.document(for: drum).orbit(for: 37).cycle == .beats3)
        #expect(back.encodedJSON() == json)  // 正準（キー順・パッド順が固定）
        #expect(DrumOrbitBank().persistedJSON == nil)
        #expect(DrumOrbitBank.decode(json: "{nope") == nil)
    }

    @Test("SQLite（RackDatabase）往復")
    func databaseRoundTrip() throws {
        let db = try RackDatabase.inMemory()
        var snapshot = RackSnapshot(slots: [], selected: 0)
        snapshot.drumOrbits = sampleBank().persistedJSON
        try db.save(snapshot, includeBlobs: false)
        let loaded = try #require(try db.load())
        #expect(DrumOrbitBank.decode(json: loaded.drumOrbits) == sampleBank())
    }

    @Test(".lldata（KDL スナップショット）往復")
    func lldataRoundTrip() throws {
        var snapshot = RackSnapshot(slots: [], selected: 0)
        snapshot.drumOrbits = sampleBank().persistedJSON
        let imported = try LlDataSnapshot.import(LlDataSnapshot.export(snapshot, at: Date(timeIntervalSince1970: 0)))
        #expect(imported.globals.drumOrbits == snapshot.drumOrbits)
        let partial = imported.partial(slotIndices: [], includeGlobals: true)
        #expect(DrumOrbitBank.decode(json: partial.drumOrbits) == sampleBank())
    }

    @Test("AppState: 空の Drum 席に Finger Sampler 50 + Starter Kit を 1 回で載せる。FLOW の A1–A8 は操作子として判定")
    @MainActor
    func loadStarterKitAndControlNotes() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-orbits-kit-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let app = AppState(supportDirectory: dir)
        await (try app.restoreSession(from: try RackDatabase.inMemory()))?.value
        #expect(app.multiSampler(on: drum) == nil)
        await app.loadMultiSamplerStarterKit(track: drum)
        let sampler = try #require(app.multiSampler(on: drum))
        sampler.fgdpOutput = { _ in false }
        #expect(Set(sampler.allZones().compactMap(\.pad)) == Set(FgdpPadID.allCases))
        let map = sampler.padMap
        #expect(app.isSamplerControlNote(track: drum, note: map.note(for: .a4)))
        #expect(!app.isSamplerControlNote(track: drum, note: map.note(for: .k)))
        #expect(!app.isSamplerControlNote(track: 0, note: map.note(for: .a4)))  // サンプラーの無い席
        sampler.setMode(.play)
        #expect(!app.isSamplerControlNote(track: drum, note: map.note(for: .a4)))
    }

    @Test("AppState: 保存 → 復元でオービットが戻る")
    @MainActor
    func appStateRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-orbits-persist-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try RackDatabase.inMemory()
        let app = AppState(supportDirectory: dir)
        await (try app.restoreSession(from: db))?.value
        app.drumOrbits.restore(sampleBank())
        app.saveRack(synchronous: true)

        let next = AppState(supportDirectory: dir)
        await (try next.restoreSession(from: db))?.value
        #expect(next.drumOrbits.bank == sampleBank())
    }
}

// MARK: - Santa R1（Sticky Fingers）の回帰

private func renderSampler(_ sampler: LadyMultiSampler, frames: Int) {
    var left = [Float](repeating: 0, count: frames)
    var right = [Float](repeating: 0, count: frames)
    left.withUnsafeMutableBufferPointer { l in
        right.withUnsafeMutableBufferPointer { r in
            let list = AudioBufferList.allocate(maximumBuffers: 2)
            defer { free(list.unsafeMutablePointer) }
            list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: l.baseAddress)
            list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: r.baseAddress)
            _ = LLMSRender(sampler.kernel, UInt32(frames), list.unsafeMutablePointer, 0, nil, 0)
        }
    }
}

@Suite("Drum Pad Orbits — Santa R1 の回帰（Note Off の素通し・コールバックの競合）")
struct DrumOrbitSantaRegressionTests {
    private func makeSampler() throws -> LadyMultiSampler {
        let sampler = try LadyMultiSampler(componentDescription: LadyMultiSampler.registeredDescription)
        sampler.samplesDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ldms-santa-\(UUID().uuidString)", isDirectory: true)
        sampler.fgdpOutput = { _ in false }
        return sampler
    }

    private func midi(_ sampler: LadyMultiSampler, _ bytes: [UInt8]) {
        var bytes = bytes
        sampler.scheduleMIDIEventBlock!(AUEventSampleTimeImmediate, 0, bytes.count, &bytes)
    }

    @Test("Story の送出: 操作子への Note On だけ止め、Note Off は常に通す")
    func storyGate() {
        #expect(!AppState.storyNoteShouldSend(velocity: 100, isControl: true))
        #expect(AppState.storyNoteShouldSend(velocity: 0, isControl: true))
        #expect(AppState.storyNoteShouldSend(velocity: 100, isControl: false))
        #expect(AppState.storyNoteShouldSend(velocity: 0, isControl: false))
    }

    @Test("PLAY で鳴らし始めた A1 の Loop は、FLOW へ戻した後の Note Off（9n kk 00）で止まる")
    func loopReleasedAfterReturningToFlow() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        sampler.updateZone(for: .a1) { $0.triggerMode = .loop }
        sampler.setMode(.play)
        let a1 = sampler.padMap.note(for: .a1)
        midi(sampler, [0x99, a1, 110])
        renderSampler(sampler, frames: 44100)
        #expect(LLMSActiveVoices(sampler.kernel) > 0)  // Loop は押している間鳴り続ける
        sampler.setMode(.flow)
        midi(sampler, [0x99, a1, 0])
        sampler.processControlEvents()
        renderSampler(sampler, frames: 44100)
        #expect(LLMSActiveVoices(sampler.kernel) == 0)
        // 押していない操作子の Note Off は FLOW の状態を動かさない
        #expect(!sampler.flowState.orbitRecording && !sampler.flowState.isEraseHeld)
    }

    @Test("SP303Flow: 押していない A4–A7 の Note Off では遷移しない")
    func unpairedNoteOffsAreInert() {
        var flow = SP303Flow()
        for pad in [FgdpPadID.a4, .a5, .a6, .a7] {
            #expect(flow.handle(.noteOff(FgdpPadMap.p07.note(for: pad))).isEmpty)
        }
        #expect(!flow.orbitRecording && !flow.isEraseHeld && flow.quantize == .off && flow.cycle == .bar1)
    }

    @Test("onTransport / onStateChanged / fgdpOutput: main の差し替えと制御スレッドの読み出しが並走しても壊れない")
    func callbacksAreLockProtected() throws {
        let sampler = try makeSampler()
        sampler.loadStarterKit()
        let a4 = sampler.padMap.note(for: .a4)
        let counter = Counter()
        // 制御リングは単一コンシューマ — 読み手（制御スレッド役）は 1 本、差し替え（main 役）はこのスレッド
        let reader = DispatchGroup()
        DispatchQueue.global(qos: .userInteractive).async(group: reader) {
            for _ in 0..<300 {
                var bytes: [UInt8] = [0x99, a4, 100]
                sampler.scheduleMIDIEventBlock!(AUEventSampleTimeImmediate, 0, bytes.count, &bytes)
                sampler.processControlEvents()
            }
        }
        for _ in 0..<300 {
            sampler.onTransport = { _ in counter.bump() }
            sampler.onStateChanged = {}
            sampler.fgdpOutput = { _ in false }
        }
        reader.wait()
        sampler.processControlEvents()
        #expect(counter.value > 0)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}
