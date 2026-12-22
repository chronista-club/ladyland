//! FGDP-50 の一級機材化 × `Drums` の演奏先（`activeDrumSlot`）の一元化（実機確認 2026-12-22 の根治）。
//!
//! 守りたい不変条件:
//!   - FGDP-50 の打鍵は `"FGDP-50 …"` とログに出る（LPD8 と取り違えない）
//!   - `Drums` パートで見えている席 = FGDP-50 / LPD8 が鳴らす席 = Overdub が刻む席 = `[◎ P]` が開く席
//!   - 鍵盤の持ち替え（Kbd の席を選ぶ）でドラムの演奏先は奪われない

import AudioToolbox
import Foundation
import StoryKit
import Testing

@testable import Ladyland

private final class RouteBox: @unchecked Sendable {
    var routes: [MidiRoute] = []
    var hits: [Int] = []
}

// MARK: - 層 1: 機材名・profile・トレース・Jack

@Suite("FGDP-50 一級機材化 — 名前・profile・トレース・Jack")
struct FgdpGearIdentityTests {
    @Test("生ポート名 \"Finger Drum Pad\" / profile \"fgdp\" は \"FGDP-50\" に正規化。lnx の model は優先")
    func canonicalTitle() {
        #expect(MIDIInput.canonicalGearTitle(forSourceName: "Finger Drum Pad", profileID: nil, lnxTitle: nil) == "FGDP-50")
        #expect(MIDIInput.canonicalGearTitle(forSourceName: "USB MIDI", profileID: "fgdp", lnxTitle: nil) == "FGDP-50")
        // 旧 lnx はポート名をそのまま名前にしていた — 生ポート名なら正規化する
        #expect(MIDIInput.canonicalGearTitle(
            forSourceName: "Finger Drum Pad", profileID: "fgdp", lnxTitle: "Finger Drum Pad") == "FGDP-50")
        // Plug & Identify が付けた model はそのまま
        #expect(MIDIInput.canonicalGearTitle(
            forSourceName: "Finger Drum Pad", profileID: "fgdp", lnxTitle: "FGDP-50") == "FGDP-50")
        #expect(MIDIInput.canonicalGearTitle(
            forSourceName: "LPD8 mk2", profileID: "lpd8", lnxTitle: "LPD8 mk2") == "LPD8 mk2")
        #expect(MIDIInput.canonicalGearTitle(forSourceName: "Zenith 2", profileID: nil, lnxTitle: nil) == "Zenith 2")
    }

    @Test("lnx の profile → 結線先")
    func profileRoutes() {
        #expect(MIDIInput.route(forProfileID: "fgdp") == .fgdp)
        #expect(MIDIInput.route(forProfileID: "lpd8") == .drums)
        #expect(MIDIInput.route(forProfileID: "keystage") == .keystage)
        #expect(MIDIInput.route(forProfileID: "minilab") == .miniLab)
        #expect(MIDIInput.route(forProfileID: "numa") == .secondKeyboard)
        #expect(MIDIInput.route(forProfileID: "nanokontrol") == .surface)
        #expect(MIDIInput.route(forProfileID: "xtouch") == .xtouch)
        #expect(MIDIInput.route(forProfileID: "unknown") == nil)
    }

    @Test("profile があれば名前より優先。ポートを選別する機材（X-Touch / NCXse）は名前の規則が残る")
    func profileTakesPriority() {
        // OS がポート名を変えても、lnx が FGDP-50 と見抜いていれば FGDP-50 として繋がる
        #expect(MIDIInput.route(forSourceName: "USB MIDI Device", hasKeystage: false, profileID: "fgdp") == .fgdp)
        #expect(MIDIInput.route(forSourceName: "Finger Drum Pad", hasKeystage: false, profileID: nil) == .fgdp)
        #expect(MIDIInput.route(forSourceName: "NCXse controller", hasKeystage: true, profileID: "numa") == nil)
        #expect(MIDIInput.route(forSourceName: "NCXse keyboard", hasKeystage: true, profileID: "numa") == .secondKeyboard)
        #expect(MIDIInput.route(forSourceName: "X-Touch EXT", hasKeystage: false, profileID: "xtouch") == nil)
        #expect(MIDIInput.route(forSourceName: "X-Touch INT", hasKeystage: false, profileID: "xtouch") == .xtouch)
        // 既存の名前だけの規則は不変
        let plan = MIDIInput.plan(sourceNames: ["Keystage KBD/CTRL", "Finger Drum Pad", "LPD8 mk2"])
        #expect(plan.map(\.route) == [.keystage, .fgdp, .drums])
        let profiled = MIDIInput.plan(sourceNames: ["Pad Port"], profiles: ["Pad Port": "fgdp"])
        #expect(profiled == [MIDIConnectedSource(name: "Pad Port", route: .fgdp)])
    }

    @Test("FGDP-50 の打鍵は \"FGDP-50 note on …\"、LPD8 は従来どおり \"LPD8 note on …\"")
    func traceNames() {
        let fgdp = MidiTraceFormat.line(
            .fingerDrum(status: 0x99, data1: 36, data2: 110, hasTarget: true),
            selectedSlot: "slot 1 (Berlin)", drumSlot: "T33 (Finger Sampler 50)")
        #expect(fgdp.text == "FGDP-50 note on 36 vel 110 (ch10) → T33 (Finger Sampler 50)")
        let lpd8 = MidiTraceFormat.line(
            .drums(status: 0x99, data1: 36, data2: 110, hasTarget: true),
            selectedSlot: "slot 1 (Berlin)", drumSlot: "T33 (Finger Sampler 50)")
        #expect(lpd8.text == "LPD8 note on 36 vel 110 (ch10) → T33 (Finger Sampler 50)")
        let named = MidiTraceFormat.line(
            .fingerDrum(status: 0x89, data1: 36, data2: 0, hasTarget: false),
            selectedSlot: "s", drumSlot: "d", fingerDrumName: "Yamaha FGDP-30")
        #expect(named.text == "Yamaha FGDP-30 note off 36 (ch10) → (送り先なし)")
    }

    @Test("router: FGDP-50 は .fingerDrum、LPD8 は .drums を出す")
    func routerTraceCases() {
        let router = MIDIRouter()
        let box = RouteBox()
        router.setTraceHandler { box.routes.append($0) }
        router.routeFingerDrum(0x99, 36, 110)
        router.routeDrums(0x99, 36, 110)
        #expect(box.routes == [
            .fingerDrum(status: 0x99, data1: 36, data2: 110, hasTarget: false),
            .drums(status: 0x99, data1: 36, data2: 110, hasTarget: false),
        ])
    }

    @Test("Jack 結線図に FGDP-50（26 パッド → Drums）の行があり、接続状態が写る")
    func jackRow() {
        let off = JackBoardView.gearRows(sources: [], lpd8KnobJack: .drums)
        let row = off.first { $0.id == "fgdp.pads" }
        #expect(row?.gear == "FGDP-50")
        #expect(row?.section == "26 パッド")
        #expect(row?.jack == .drums)
        #expect(row?.connected == false)
        let on = JackBoardView.gearRows(
            sources: [MIDIConnectedSource(name: "Finger Drum Pad", route: .fgdp)], lpd8KnobJack: .drums)
        #expect(on.first { $0.id == "fgdp.pads" }?.connected == true)
        #expect(on.first { $0.id == "lpd8.pads" }?.connected == false, "FGDP-50 を LPD8 と取り違えない")
        let en = JackBoardView.gearRows(sources: [], lpd8KnobJack: .drums, language: .en)
        #expect(en.first { $0.id == "fgdp.pads" }?.section == "26 Pads")
    }

    @Test("Finger Sampler 50 は Drums パートに推論される")
    func fingerSamplerIsDrums() {
        #expect(LadyMultiSampler.displayName == "Finger Sampler 50")
        #expect(BandPart.classify("Finger Sampler 50") == .drums)
    }
}

// MARK: - 層 2: ドラムの演奏先の解決（純関数）

@Suite("activeDrumSlot — 解決規則（純関数）")
struct DrumTargetResolverTests {
    private typealias C = DrumTargetResolver.Candidate
    private func c(_ index: Int, _ part: BandPart, active: Bool = true, explicit: Bool = false, sampler: Bool = false) -> C {
        C(index: index, part: part, isActive: active, isExplicitPart: explicit, hasMultiSampler: sampler)
    }
    private let drum = StoryDocument.drumTrackIndex

    /// スクリーンショットのラック: Drum 席（64）は空、T27 / T28 / T31 / T33 が Drums、T1 は Kbd
    private var rack: [C] {
        [c(0, .kbd), c(26, .drums), c(27, .drums), c(30, .drums), c(32, .drums), c(drum, .drums, active: false)]
    }

    @Test("選択中の Drums 席（T33）が演奏先")
    func selectedDrumsSeat() {
        #expect(DrumTargetResolver.resolve(selected: 32, lastDrumTrack: nil, candidates: rack) == 32)
    }

    @Test("鍵盤で T1（Kbd）へ持ち替えても、最後に選んだ T33 を維持する")
    func keepsLastDrumSeat() {
        #expect(DrumTargetResolver.resolve(selected: 0, lastDrumTrack: 32, candidates: rack) == 32)
    }

    @Test("最後の席が Drums から外れたら、規則 3 以降へ落ちる")
    func lastSeatLeftDrums() {
        var moved = rack
        moved[4] = c(32, .bass)
        #expect(DrumTargetResolver.resolve(selected: 0, lastDrumTrack: 32, candidates: moved) == 26)
    }

    @Test("未選択時は Finger Sampler 50 を積んだ席が最優先（Lady Sampler の席や稼働中の Drum 席より先）")
    func multiSamplerFirst() {
        let candidates = [c(0, .kbd), c(26, .drums), c(32, .drums, sampler: true), c(drum, .drums)]
        #expect(DrumTargetResolver.resolve(selected: 0, lastDrumTrack: nil, candidates: candidates) == 32)
    }

    @Test("Finger Sampler 50 が無ければ: 稼働中の Drum 席 → Drums の最初の稼働席 → 空の Drum 席")
    func fallbacks() {
        #expect(DrumTargetResolver.resolve(selected: 0, lastDrumTrack: nil, candidates: [c(0, .kbd), c(26, .drums), c(drum, .drums)]) == drum)
        #expect(DrumTargetResolver.resolve(selected: 0, lastDrumTrack: nil, candidates: rack) == 26)
        #expect(DrumTargetResolver.resolve(selected: 0, lastDrumTrack: nil, candidates: [c(0, .kbd), c(drum, .drums, active: false)]) == drum)
    }

    @Test("`+ トラック` で作った空の Drums 席（明示パート）は選択中なら演奏先になる。推論だけの空席はならない")
    func emptyExplicitSeat() {
        let candidates = rack + [c(40, .drums, active: false, explicit: true)]
        #expect(DrumTargetResolver.resolve(selected: 40, lastDrumTrack: 32, candidates: candidates) == 40)
        let inferred = rack + [c(41, .drums, active: false)]
        #expect(DrumTargetResolver.resolve(selected: 41, lastDrumTrack: 32, candidates: inferred) == 32)
    }

    @Test("ログ名: T33 (Finger Sampler 50) / Drum (empty)")
    func labels() {
        #expect(DrumTargetResolver.label(index: 32, displayName: "Finger Sampler 50") == "T33 (Finger Sampler 50)")
        #expect(DrumTargetResolver.label(index: drum, displayName: nil) == "Drum (empty)")
    }

    @Test("Drums コンテナはドラムの演奏先を見せる（選択中の席が Drums に居ないとき）")
    func bundleShowsDrumTarget() {
        func track(_ index: Int, _ part: BandPart) -> ComposeTrackInput {
            ComposeTrackInput(index: index, title: "T\(index + 1)", part: part, output: .master, sendBuses: [], modules: [])
        }
        let tracks = [track(0, .kbd), track(26, .drums), track(32, .drums)]
        let performers = ComposeFlowLayoutMath.bundleParts(tracks, focusTrack: 0, drumFocusTrack: 32)
        #expect(performers.first { $0.part == .drums }?.focusTrack == 32)
        #expect(performers.first { $0.part == .kbd }?.focusTrack == 0)
        // 選択中の席が Drums に居ればそれが勝つ（規則 1 と同じ）
        let selected = ComposeFlowLayoutMath.bundleParts(tracks, focusTrack: 26, drumFocusTrack: 26)
        #expect(selected.first { $0.part == .drums }?.focusTrack == 26)
    }
}

// MARK: - 層 2: AppState の結線（router の発音先・Overdub・`[◎ P]` が 1 席）

@Suite("activeDrumSlot — AppState の結線", .serialized)
@MainActor
struct ActiveDrumSlotAppStateTests {
    private func makeApp() async throws -> (AppState, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-active-drum-\(UUID().uuidString)", isDirectory: true)
        let app = AppState(supportDirectory: dir)
        await (try app.restoreSession(from: try RackDatabase.inMemory()))?.value
        return (app, dir)
    }

    @Test("Drum 席（64）が空で T27 / T33 が Drums: T33 を選ぶと T33 が鳴り、T1（Kbd）へ持ち替えても T33 のまま。[◎ P] と Overdub も T33")
    func followsDrumsSelection() async throws {
        let (app, dir) = try await makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let rack = app.rack
        rack.slots[0].customName = "Berlin"
        rack.slots[0].explicitPart = .kbd
        rack.slots[26].customName = "Recife"
        rack.slots[32].customName = "Beats"
        rack.slots[32].explicitPart = .drums
        #expect(rack.slots[26].effectivePart == .drums)
        #expect(!AppState.isActiveTrack(rack.drumSlot))

        let box = RouteBox()
        app.router.observeDrumHits { track, _, _, _, _ in box.hits.append(track) }

        app.select(32)
        #expect(app.activeDrumTrackIndex == 32)
        app.router.routeFingerDrum(0x99, 36, 110)

        app.select(0)  // 鍵盤の持ち替え
        #expect(app.lastDrumTrackIndex == 32)
        #expect(app.activeDrumTrackIndex == 32)
        app.router.routeFingerDrum(0x99, 38, 100)
        app.router.routeDrums(0x99, 36, 90)
        #expect(box.hits == [32, 32, 32], "FGDP-50 / LPD8 の打鍵は T33 へ（Drum 席 64 ではない）")

        // `[◎ P]` が開く席 = Drums コンテナが見せている席 = 演奏先
        let input = PerformerFlowCanvasView.makeInput(
            appState: app, drumFocused: app.drumSeatFocused, partOverride: nil, knobBindings: [:])
        #expect(input.performers.first { $0.part == .drums }?.focusTrack == 32)

        app.select(26)
        #expect(app.activeDrumTrackIndex == 26)
        app.select(0)
        #expect(app.activeDrumTrackIndex == 26)
    }

    @Test("`+ トラック` で作った空の Drums 席がそのまま演奏先になり、Drums コンテナにも見える")
    func addedEmptyDrumsTrack() async throws {
        let (app, dir) = try await makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        app.rack.slots[26].customName = "Recife"
        let added = try #require(app.addTrack(in: .drums))
        #expect(app.activeDrumTrackIndex == added.index)
        #expect(app.activeDrumSlot.instrumentNode == nil)
        app.select(0)
        #expect(app.activeDrumTrackIndex == added.index)
        let input = PerformerFlowCanvasView.makeInput(
            appState: app, drumFocused: app.drumSeatFocused, partOverride: nil, knobBindings: [:])
        #expect(input.performers.first { $0.part == .drums }?.focusTrack == added.index)
    }

    @Test("Compose で Drum 席のピルを選ぶと Drum 席が演奏先。通常トラックの選択で解ける")
    func drumSeatFocus() async throws {
        let (app, dir) = try await makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        app.rack.drumSlot.customName = "Kit"
        app.rack.slots[32].customName = "Beats"
        app.rack.slots[32].explicitPart = .drums
        app.select(32)
        app.focusDrumSlot()
        #expect(app.drumSeatFocused)
        #expect(app.activeDrumTrackIndex == StoryDocument.drumTrackIndex)
        app.select(32)
        #expect(!app.drumSeatFocused)
        #expect(app.activeDrumTrackIndex == 32)
    }

    @Test("改名でパートが変われば演奏先も即座に解決し直す（router が旧い席に残らない）")
    func renameRecomputesRouting() async throws {
        let (app, dir) = try await makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let box = RouteBox()
        // note on だけを見る（押さえたままの切替で旧い席へ出る Note Off の観測は別テスト）
        app.router.observeDrumHits { track, status, _, velocity, _ in
            if status & 0xF0 == 0x90, velocity > 0 { box.hits.append(track) }
        }
        app.setTrackName(app.rack.slots[26], to: "Recife")
        app.setTrackName(app.rack.slots[32], to: "Beat Kit")
        app.select(32)
        app.select(0)
        app.router.routeFingerDrum(0x99, 36, 110)
        app.setTrackName(app.rack.slots[32], to: "Bass")  // T33 が Bass へ — Drums から外れる
        #expect(app.activeDrumTrackIndex == 26)
        app.router.routeFingerDrum(0x99, 38, 110)
        #expect(box.hits == [32, 26])
    }

    @Test("LPD8 ノブは LPD8 の CC だけを演奏先の顔つまみへ横取りする（通常トラックのページ割当 CC は飲まない）")
    func lpd8KnobsOnlyLpd8CCs() async throws {
        let (app, dir) = try await makeApp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let seat = app.rack.slots[32]
        seat.customName = "Beats"
        seat.explicitPart = .drums
        let lpd8CC = Int(app.lpd8KnobCCs[0])
        seat.knobMappings = [
            FaceKnobMapping(knob: 20, address: 1, name: "Page"),
            FaceKnobMapping(knob: lpd8CC, address: 2, name: "Cutoff"),
        ]
        app.select(32)
        let box = RouteBox()
        app.router.setTraceHandler { box.routes.append($0) }
        app.router.routeDrums(0xB0, 20, 64)
        app.router.routeDrums(0xB0, UInt8(lpd8CC), 64)
        #expect(!box.routes.contains(.drumKnob(cc: 20, value: 64)))
        #expect(box.routes.contains(.drumKnob(cc: UInt8(lpd8CC), value: 64)))
    }
}

@Suite("ドラムの演奏先の切替 — 握ったままのパッド")
struct DrumTargetSwitchTests {
    @Test("押さえたまま演奏先が替わると、旧いトラックで Note Off を観測して対を閉じる（Story / Overdub を割らない）")
    func closesPairsOnOldTrack() {
        final class Box: @unchecked Sendable { var hits: [(Int, UInt8, UInt8, UInt8)] = [] }
        let box = Box()
        let router = MIDIRouter()
        router.observeDrumHits { track, status, note, velocity, _ in box.hits.append((track, status, note, velocity)) }
        router.setDrumsTarget(delivery: nil, track: 32)
        router.routeFingerDrum(0x99, 36, 110, deviceID: "fgdp")
        router.setDrumsTarget(delivery: nil, track: 26)
        router.setDrumsTarget(delivery: nil, track: 26)  // 同じ先への再設定は何もしない
        router.routeFingerDrum(0x99, 38, 100, deviceID: "fgdp")
        #expect(box.hits.map(\.0) == [32, 32, 26])
        #expect(box.hits[1].1 == 0x89 && box.hits[1].2 == 36 && box.hits[1].3 == 0)
    }

    @Test("発音の途中（trace の中）で演奏先が替わっても、旧い席には On → Off の順で届き Note On が残らない")
    func switchDuringDeliveryLeavesNoStuckNote() {
        final class Sent: @unchecked Sendable {
            var a: [[UInt8]] = []
            var b: [[UInt8]] = []
        }
        let sent = Sent()
        func target(_ id: String, _ record: @escaping @Sendable ([UInt8]) -> Void) -> MIDIDeliveryTarget {
            let block: AUScheduleMIDIEventBlock = { _, _, count, bytes in
                record(Array(UnsafeBufferPointer(start: bytes, count: count)))
            }
            return MIDIDeliveryTarget(
                identityToken: AnyHashable(id), midiStages: [],
                sinks: [.init(scheduleBlock: block, instrument: nil)])
        }
        let a = target("T33") { sent.a.append($0) }
        let b = target("T27") { sent.b.append($0) }
        let router = MIDIRouter()
        router.setDrumsTarget(delivery: a, track: 32)
        var switched = false
        router.setTraceHandler { _ in
            guard !switched else { return }
            switched = true
            router.setDrumsTarget(delivery: b, track: 26)  // 発音の直後に席が替わる
        }
        router.routeFingerDrum(0x99, 36, 110, deviceID: "fgdp")
        router.routeFingerDrum(0x89, 36, 0, deviceID: "fgdp")
        #expect(sent.a == [[0x99, 36, 110], [0x89, 36, 0]], "旧い席は On のあとに Off で閉じる")
        #expect(sent.b == [[0x89, 36, 0]], "離した Off は新しい席へ（無害）")
    }

}
