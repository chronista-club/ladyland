//! 長尺セッション（design/21 §5.1・design/22 §4）— 一覧・取り込み・シーク試聴・ピーク抽出・ズーム窓。

import AVFoundation
import BuiltinDSP
import Foundation
import Testing

@testable import Ladyland

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("sessions-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func write(_ text: String, to url: URL, modified: TimeInterval = 0) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: url.path)
}

// MARK: - 一覧とメニュー

@MainActor
@Suite("Workspace Sessions — 一覧とメニュー")
struct SessionLibraryTests {
    @Test("直下 + 1 階層下を新しい順に拾う。音声以外・2 階層下・隠しファイルは出ない")
    func scan() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("a", to: root.appendingPathComponent("loose.wav"), modified: 100)
        try write("b", to: root.appendingPathComponent("sess_20260923/session1_ishii.wav"), modified: 300)
        try write("c", to: root.appendingPathComponent("sess_20260923/session2_nak.AIFF"), modified: 200)
        try write("d", to: root.appendingPathComponent("sess_20260923/memo.txt"), modified: 400)
        try write("e", to: root.appendingPathComponent("sess_20260923/deep/x.wav"), modified: 500)
        try write("f", to: root.appendingPathComponent(".import-x.wav"), modified: 600)
        #expect(SessionScanner.scan(root).map(\.title)
                == ["[sess_20260923] session1_ishii", "[sess_20260923] session2_nak", "loose"])
        #expect(SessionScanner.scan(root.appendingPathComponent("nope")).isEmpty)
    }

    @Test("50 本まで並ぶ（複数セッションでも溢れない）")
    func limit() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<55 { try write("x", to: root.appendingPathComponent("s\(index % 5)/\(index).wav")) }
        #expect(SessionScanner.scan(root).count == 50)
    }

    @Test("メニュー: 見出し → フォルダは 2 段・名前順 → 直下 → Bounces ▸ → 取り込み")
    func menu() {
        func entry(_ name: String, _ folder: String?, _ time: TimeInterval) -> BounceEntry {
            BounceEntry(url: URL(fileURLWithPath: "/s/\(folder ?? "")/\(name).wav"), workspace: folder,
                        modified: Date(timeIntervalSince1970: time))
        }
        var loaded: [String] = []
        var imports = 0
        let items = SessionSourceMenu.items(
            language: .en,
            sessions: [entry("s10", "new", 9), entry("s2", "new", 8), entry("loose", nil, 7), entry("a", "old", 1)],
            bounces: [entry("take", "studio", 5)],
            onLoad: { loaded.append($0.lastPathComponent) }, onImport: { imports += 1 })
        #expect(items.map(\.title) == [
            "Workspace Sessions", "new", "old", "loose", "", "Bounces", "", "Import Session to Workspace…",
        ])
        #expect(!items[0].isEnabled)
        #expect(items[1].children?.map(\.title) == ["s2", "s10"])
        #expect(items[5].children?.map(\.title) == ["[studio] take"])
        if case let .action(perform)? = items[1].children?[0].kind { perform() }
        if case let .action(perform)? = items.last?.kind { perform() }
        #expect(loaded == ["s2.wav"])
        #expect(imports == 1)
    }

    @Test("空でも見出し・Bounces・取り込みは出る")
    func emptyMenu() {
        let items = SessionSourceMenu.items(language: .en, sessions: [], bounces: [], onLoad: { _ in }, onImport: {})
        #expect(items.count == 6)
        #expect(!items[1].isEnabled)
        #expect(items[3].children?.count == 1)
    }
}

@Suite("Workspace Sessions — 取り込み")
struct SessionImporterTests {
    @Test("Sessions/ を作ってコピーし、同名は連番（上書きしない・途中ファイルを残さない）")
    func copiesWithNumbering() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("ws/Sessions")
        let source = root.appendingPathComponent("take.wav")
        try write("one", to: source)
        let first = try SessionImporter.importFile(source, into: sessions)
        try write("two", to: source)
        let second = try SessionImporter.importFile(source, into: sessions)
        let third = try SessionImporter.importFile(source, into: sessions)
        #expect([first, second, third].map(\.lastPathComponent) == ["take.wav", "take 2.wav", "take 3.wav"])
        #expect(try String(contentsOf: first, encoding: .utf8) == "one")
        #expect(try String(contentsOf: second, encoding: .utf8) == "two")
        #expect(try FileManager.default.contentsOfDirectory(atPath: sessions.path).count == 3)
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test("既に Sessions/ の中（サブフォルダ含む）なら二重コピーしない。名前が似た隣のフォルダは別物")
    func skipsOwnedFiles() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("Sessions")
        let owned = sessions.appendingPathComponent("sess_20260923/a.wav")
        try write("a", to: owned)
        #expect(try SessionImporter.importFile(owned, into: sessions) == owned)
        #expect(try FileManager.default.contentsOfDirectory(atPath: sessions.path) == ["sess_20260923"])
        let neighbour = root.appendingPathComponent("Sessions-old/a.wav")
        try write("b", to: neighbour)
        #expect(try SessionImporter.importFile(neighbour, into: sessions).lastPathComponent == "a.wav")
    }

    @Test("コピーに失敗したら投げて、何も残さない")
    func failureLeavesNothing() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessions = root.appendingPathComponent("Sessions")
        #expect(throws: (any Error).self) {
            try SessionImporter.importFile(root.appendingPathComponent("missing.wav"), into: sessions)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: sessions.path).isEmpty)
    }
}

// MARK: - シーク試聴

@Suite("Finger Sampler 50 — シーク試聴")
struct SessionSeekTests {
    private static let rate = 44100.0

    /// 2 秒の直線（値 = 位置 / 長さ）を読み込んだサンプラー
    private func makeSampler() throws -> LadyMultiSampler {
        let sampler = try LadyMultiSampler(componentDescription: LadyMultiSampler.registeredDescription)
        sampler.fgdpOutput = { _ in false }
        try sampler.loadSessionSource(url: makeFile())
        return sampler
    }

    private func makeFile() throws -> URL {
        let frames = Int(Self.rate * 2)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("seek-\(UUID().uuidString).wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Self.rate, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        for frame in 0..<frames { buffer.floatChannelData![0][frame] = Float(frame) / Float(frames) }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        return url
    }

    @discardableResult
    private func render(_ sampler: LadyMultiSampler, frames: Int) -> [Float] {
        var left = [Float](repeating: 0, count: frames), right = left
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                let list = AudioBufferList.allocate(maximumBuffers: 2)
                defer { free(list.unsafeMutablePointer) }
                list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: l.baseAddress)
                list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: r.baseAddress)
                _ = LLMSRender(sampler.kernel, UInt32(frames), list.unsafeMutablePointer, 0, nil, 0)
            }
        }
        return left
    }

    @Test("選択が無ければシーク位置から、あれば選択の頭から鳴る")
    func startPosition() throws {
        let sampler = try makeSampler()
        #expect(sampler.seekSeconds == 0)
        sampler.seekSession(to: 1)
        #expect(sampler.snapshot().seekSeconds == 1)
        sampler.startAudition()
        #expect(LLMSAuditionPosition(sampler.kernel) == 44100)
        #expect(abs(render(sampler, frames: 512)[511] - 0.5) < 0.01)
        sampler.stopAudition()
        sampler.setSelection(start: 0.25, end: 0.5)
        sampler.startAudition()
        #expect(LLMSAuditionPosition(sampler.kernel) == 11025)
        sampler.stopAudition()
        sampler.setSelection(start: nil, end: nil)
        sampler.startAudition()
        #expect(LLMSAuditionPosition(sampler.kernel) == 44100)
    }

    @Test("実機の A1（Note On）もシーク位置から鳴る")
    func hardwareA1() throws {
        let sampler = try makeSampler()
        sampler.seekSession(to: 1.5)
        var bytes: [UInt8] = [0x99, FgdpPadMap.p07.note(for: .a1), 100]
        sampler.scheduleMIDIEventBlock!(AUEventSampleTimeImmediate, 0, 3, &bytes)
        sampler.processControlEvents()
        #expect(abs(render(sampler, frames: 512)[511] - 0.75) < 0.01)
    }

    @Test("試聴中のシークは鳴ったまま即座に移り、停止中のシークは鳴らさない")
    func seekWhilePlaying() throws {
        let sampler = try makeSampler()
        sampler.seekSession(to: 0.5)
        #expect(LLMSAuditionPosition(sampler.kernel) < 0)
        sampler.startAudition()
        render(sampler, frames: 512)
        sampler.seekSession(to: 1.5)
        #expect(abs(render(sampler, frames: 512)[511] - 0.75) < 0.01)
        #expect(LLMSAuditionPosition(sampler.kernel) == 66150 + 512)
        #expect(sampler.flowState.auditioning)
        // 素材の終わりで止まった後のシークは鳴らし直さない
        for _ in 0..<50 { render(sampler, frames: 512) }
        #expect(LLMSAuditionPosition(sampler.kernel) < 0)
        sampler.seekSession(to: 0.1)
        #expect(LLMSAuditionPosition(sampler.kernel) < 0)
    }

    @Test("開いているセッションと同じファイルが差し替わったら世代が進む（波形を描き直す）。無関係な読み込みでは進まない")
    func replacedSourceAdvancesGeneration() throws {
        let sampler = try makeSampler()
        let url = try makeFile()
        try sampler.loadSessionSource(url: url)
        let before = sampler.snapshot()
        try sampler.assignFile(url: makeFile(), to: .s1)
        sampler.loadStarterKit()
        #expect(sampler.snapshot().sessionGeneration == before.sessionGeneration)

        // 同じパスの中身を無音へ差し替えて、パッドへ読み直す
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Self.rate, channels: 1))
        let silence = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100))
        silence.frameLength = 44100
        try FileManager.default.removeItem(at: url)
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: silence)
        try sampler.assignFile(url: url, to: .k)
        #expect(sampler.snapshot().sessionGeneration > before.sessionGeneration)
        #expect(sampler.sessionWaveformPeaks(startSeconds: 0, endSeconds: 1, columns: 8).highs.max() == 0)
        // セッションを開き直したわけではないので、ズーム窓は保つ
        #expect(sampler.snapshot().sessionOpenCount == before.sessionOpenCount)
    }

    @Test("範囲外は端に留め、NaN は無視し、新しいセッションで 0 に戻る")
    func clampAndReset() throws {
        let sampler = try makeSampler()
        sampler.seekSession(to: 99)
        #expect(abs(sampler.seekSeconds - 2) < 1e-6)
        sampler.seekSession(to: .nan)
        #expect(abs(sampler.seekSeconds - 2) < 1e-6)
        sampler.seekSession(to: -1)
        #expect(sampler.seekSeconds == 0)
        sampler.seekSession(to: 1)
        let generation = sampler.snapshot().sessionGeneration
        try sampler.loadSessionSource(url: makeFile())
        #expect(sampler.seekSeconds == 0)
        #expect(sampler.snapshot().sessionGeneration > generation)
        let empty = try LadyMultiSampler(componentDescription: LadyMultiSampler.registeredDescription)
        empty.seekSession(to: 5)
        #expect(empty.seekSeconds == 0)
        #expect(empty.sessionWaveformPeaks(startSeconds: 0, endSeconds: 1, columns: 10).isEmpty)
        #expect(empty.snapSeconds(3) == 3)
    }
}

// MARK: - ピーク抽出

@Suite("長尺セッション — ピーク抽出")
struct WaveformPeaksTests {
    private static let rate = 48000.0

    /// 無音の中に、左右それぞれ 1 サンプルだけのパルス
    private func pulses(seconds: Double, left: [(Int, Float)], right: [(Int, Float)]) -> MultiSourceBuffer {
        let buffer = MultiSourceBuffer(capacity: Int(seconds * Self.rate), stereo: true, rate: Self.rate)
        for (frame, value) in left { buffer.left[frame] = value }
        for (frame, value) in right { buffer.right![frame] = value }
        buffer.commit(frames: buffer.capacity)
        return buffer
    }

    @Test("ズームイン: 1 サンプルのパルスが正しい列に正しい高さで出る（L/R 合成）")
    func zoomedIn() {
        // 60 秒のうち [30, 31) を 480 列 = 1 列 100 フレーム
        let base = Int(30 * Self.rate)
        let buffer = pulses(seconds: 60, left: [(base + 1050, 0.8)], right: [(base + 20099, -0.6), (base - 1, 1)])
        let peaks = buffer.waveformPeaks(startSeconds: 30, endSeconds: 31, columns: 480)
        #expect(peaks.lows.count == 480)
        #expect(peaks.highs[10] == 0.8)
        #expect(peaks.lows[200] == -0.6)
        #expect(peaks.highs.filter { $0 != 0 }.count == 1)
        #expect(peaks.lows.filter { $0 != 0 }.count == 1)
    }

    @Test("どの倍率でも 1 サンプルのパルスを取りこぼさない（段の境目を含む）",
          arguments: [0.25, 5, 10.6, 10.7, 60, 170, 171, 600])
    func neverMissesATransient(span: Double) {
        let hit = Int(300.123 * Self.rate)
        let buffer = pulses(seconds: 600, left: [(hit, 0.9)], right: [(hit, -0.7)])
        let start = min(max(0, 300.123 - span * 0.4), 600 - span)
        let peaks = buffer.waveformPeaks(startSeconds: start, endSeconds: start + span, columns: 600)
        let column = Int((300.123 - start) / span * 600)
        #expect(peaks.highs.max() == 0.9)
        #expect(peaks.lows.min() == -0.7)
        for (index, high) in peaks.highs.enumerated() where high > 0 { #expect(abs(index - column) <= 1) }
    }

    @Test("区間のすぐ外（1 フレーム手前・直後）のピークは端の列に混ざらない（生 / 細 / 粗の各段）", arguments: [480, 64, 4])
    func excludesTransientsOutsideRange(columns: Int) {
        let buffer = pulses(seconds: 2, left: [(64, 1), (48065, 1)], right: [(64, -1), (48065, -1)])
        let silent = buffer.waveformPeaks(startSeconds: 65.0 / 48000, endSeconds: 48065.0 / 48000, columns: columns)
        #expect(silent.highs == [Float](repeating: 0, count: columns))
        #expect(silent.lows == [Float](repeating: 0, count: columns))
        // 1 フレームずつ広げれば両端の列に出る（終端の半フレームは秒 → フレームの丸め誤差よけ）
        let wide = buffer.waveformPeaks(startSeconds: 64.0 / 48000, endSeconds: 48066.5 / 48000, columns: columns)
        #expect(wide.highs.first == 1 && wide.highs.last == 1)
        #expect(wide.lows.first == -1 && wide.lows.last == -1)
    }

    @Test("素材の外は 0、不正な区間は空（落ちない）")
    func outOfRange() {
        let buffer = MultiSourceBuffer(left: [Float](repeating: 0.5, count: 48000), right: nil, rate: Self.rate)
        let around = buffer.waveformPeaks(startSeconds: -1, endSeconds: 2, columns: 30)
        #expect(around.highs[0..<10].allSatisfy { $0 == 0 })
        #expect(around.highs[10..<20].allSatisfy { $0 == 0.5 })
        #expect(around.highs[20..<30].allSatisfy { $0 == 0 })
        #expect(buffer.waveformPeaks(startSeconds: 100, endSeconds: 200, columns: 8).highs == [Float](repeating: 0, count: 8))
        #expect(buffer.waveformPeaks(startSeconds: -1e300, endSeconds: 1e300, columns: 8).highs.count == 8)
        for (start, end, columns) in [(1.0, 1.0, 8), (2, 1, 8), (.nan, 1, 8), (0, .infinity, 8), (0, 1, 0), (0, 1, -3)] {
            #expect(buffer.waveformPeaks(startSeconds: start, endSeconds: end, columns: columns).isEmpty)
        }
        // 1 列が 1 フレーム未満でも埋まる
        #expect(buffer.waveformPeaks(startSeconds: 0.5, endSeconds: 0.501, columns: 480).highs.allSatisfy { $0 == 0.5 })
    }

    /// `LADYLAND_BENCH=1 swift test -c release --filter "ピーク抽出"`
    @Test("42 分 / 48kHz ステレオで、どの倍率でも 0.3ms 未満",
          .enabled(if: ProcessInfo.processInfo.environment["LADYLAND_BENCH"] != nil))
    func bench() {
        let seconds = 2529.0
        let buffer = MultiSourceBuffer(capacity: Int(seconds * Self.rate), stereo: true, rate: Self.rate)
        let build = ContinuousClock().measure { buffer.commit(frames: buffer.capacity) }
        print("段の作成（commit）: \(build)")
        for span in [0.25, 2, 7.6, 7.7, 30, 122, 123, 600, seconds] {
            var times: [Duration] = []
            for index in 0..<101 {
                let start = (seconds - span) * Double(index) / 100
                times.append(ContinuousClock().measure {
                    _ = buffer.waveformPeaks(startSeconds: start, endSeconds: start + span, columns: 720)
                })
            }
            times.sort()
            print("窓 \(span)s: 中央値 \(times[50]) / 最大 \(times[100])")
            #expect(times[50] < .microseconds(300))
        }
    }
}

// MARK: - ズーム窓

@Suite("ズーム窓（ZoomViewport）とドラッグ")
struct ZoomViewportTests {
    private let fit = ZoomViewport(duration: 2400)

    @Test("全体から始まり、ズームしてもアンカーは画面の同じ位置に留まる")
    func zoomKeepsAnchor() {
        #expect(fit.isFit && fit.start == 0 && fit.end == 2400)
        let zoomed = fit.zoomed(by: 2, around: 600)
        #expect(zoomed.span == 1200)
        #expect(abs(zoomed.x(600, width: 100) - fit.x(600, width: 100)) < 1e-9)
        #expect(zoomed.zoomed(by: 0.5, around: 600) == fit)
        #expect(fit.zoomed(by: 0.5) == fit)
    }

    @Test("最小 0.25 秒まで。素材がそれより短ければ全体のまま")
    func minimumSpan() {
        let deepest = fit.zoomed(by: 1e9, around: 100)
        #expect(abs(deepest.span - 0.25) < 1e-9)
        #expect(!deepest.canZoomIn)
        #expect(deepest.contains(100))
        #expect(ZoomViewport(duration: 0.1).zoomed(by: 4).isFit)
        let empty = ZoomViewport(duration: 0)
        #expect(empty.zoomed(by: 2) == empty)
        #expect(empty.x(1, width: 100) == 0)
        #expect(fit.zoomed(by: .nan) == fit)
    }

    @Test("パンと中心移動は幅を保ったまま端で止まる")
    func panClamps() {
        let window = ZoomViewport(start: 100, span: 10, duration: 2400)
        #expect(window.panned(by: 5).start == 105)
        #expect(window.panned(by: -500).start == 0)
        #expect(window.panned(by: 1e6).end == 2400)
        #expect(window.centered(at: 50).start == 45)
        #expect(window.centered(at: 2400).start == 2390)
        #expect(abs(window.centered(at: 2400).span - 10) < 1e-9)
    }

    @Test("Zoom Sel は前後に余白をつけて選択全体を映す")
    func zoomSelection() {
        let zoomed = fit.zoomed(toStart: 100, end: 110)
        #expect(abs(zoomed.start - 99) < 1e-9 && abs(zoomed.end - 111) < 1e-9)
        #expect(fit.zoomed(toStart: 5, end: 5.01).span == 0.25)
        #expect(fit.zoomed(toStart: 0, end: 10).start == 0)
    }

    @Test("再生カーソル追従: 窓の中では動かず、右端を超えたら次のページ、遠ければその位置へ")
    func follow() {
        let window = ZoomViewport(start: 100, span: 10, duration: 2400)
        #expect(window.following(109) == window)
        #expect(window.following(110.04).start == 110)
        #expect(window.following(500).start == 499)
        #expect(window.following(20).start == 19)
        #expect(ZoomViewport(start: 2385, span: 10, duration: 2400).following(2396).end == 2400)
    }

    @Test("端 ±7pt を掴めば片側だけ、それ以外は新規選択")
    func dragKind() {
        let window = ZoomViewport(start: 0, span: 100, duration: 2400)  // 1000pt = 100 秒
        let selection = (start: 20.0, end: 40.0)
        func begin(_ x: Double) -> WaveformDrag { .begin(x: x, width: 1000, viewport: window, selection: selection) }
        #expect(begin(206) == .start(fixedEnd: 40, grab: 6))
        #expect(begin(393) == .end(fixedStart: 20, grab: -7))
        #expect(begin(208) == .create(anchor: 20.8))
        #expect(WaveformDrag.begin(x: 200, width: 1000, viewport: window, selection: nil) == .create(anchor: 20))
        // 細い選択でも外側から両端を掴み分けられる
        #expect(WaveformDrag.begin(x: 198, width: 1000, viewport: window, selection: (20, 20)) == .start(fixedEnd: 20, grab: -2))
        #expect(WaveformDrag.begin(x: 202, width: 1000, viewport: window, selection: (20, 20)) == .end(fixedStart: 20, grab: 2))
    }

    @Test("端のドラッグは反対側を動かさず、追い越さない。スナップを通る")
    func dragSelection() throws {
        let window = ZoomViewport(start: 0, span: 100, duration: 2400)
        func apply(_ drag: WaveformDrag, _ x: Double, snap: @escaping (Double) -> Double = { $0 }) -> (start: Double, end: Double)? {
            drag.selection(x: x, width: 1000, viewport: window, snap: snap)
        }
        let start = WaveformDrag.start(fixedEnd: 40, grab: 6)
        #expect(try #require(apply(start, 206)) == (20, 40))
        #expect(try #require(apply(start, 306)) == (30, 40))
        #expect(try #require(apply(start, 900)).end == 40)
        #expect(try #require(apply(start, 900)).start < 40)
        #expect(try #require(apply(.end(fixedStart: 20, grab: 0), 500, snap: { $0.rounded() + 1 })) == (20, 51))
        #expect(try #require(apply(.end(fixedStart: 20, grab: 0), 10)).end > 20)
        #expect(try #require(apply(.create(anchor: 50), 300)) == (30, 50))
        #expect(apply(.create(anchor: 50), 500) == nil)
    }

    @Test("mm:ss.d 表記")
    func clock() {
        #expect(SessionTimeFormat.clock(862.3) == "14:22.3")
        #expect(SessionTimeFormat.clock(2195.29) == "36:35.2")
        #expect(SessionTimeFormat.clock(59.99) == "00:59.9")
        #expect(SessionTimeFormat.clock(4330) == "72:10.0")
        #expect(SessionTimeFormat.clock(-1) == "00:00.0")
        #expect(SessionTimeFormat.clock(.nan) == "00:00.0")
    }
}
