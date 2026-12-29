// Action: mem_1CiTMcoSvyhK24JeLqGuis（Design: design/24-produce-stem-deck.md）
// Workspace 配下マルチセッション切替 (Session 1 / Session 2) & X-Touch × Produce 双方向ミキサー連動のテスト

import AVFoundation
import Foundation
import Testing
@testable import Ladyland

@Suite("ProduceSessionBook — Workspace 配下マルチセッションの切替・FX卓共有・SQLite永続化")
struct ProduceSessionTests {
    private static func writeWAV(at url: URL, sampleRate: Double = 48_000, seconds: Double = 0.4, freq: Double = 330) throws {
        let frames = AVAudioFrameCount((sampleRate * seconds).rounded())
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: false)
        )
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        pcm.frameLength = frames
        let l = try #require(pcm.floatChannelData?[0])
        let r = try #require(pcm.floatChannelData?[1])
        for i in 0..<Int(frames) {
            let v = Float(0.5 * sin(2.0 * .pi * freq * Double(i) / sampleRate))
            l[i] = v
            r[i] = v
        }
        let f = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try f.write(from: pcm)
    }

    @Test("既存ステム装填済み Workspace から Session 1 を自動引き継ぎ、Session 2 新規作成・卓共有・切替・SQLite/Workspace複製が往復する")
    @MainActor
    func multiSessionSwitchSharesConsoleAndPersistsPerWorkspace() async throws {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-multi-sess-\(UUID().uuidString)", isDirectory: true)
        let s1Dir = rootDir.appendingPathComponent("Sess1", isDirectory: true)
        let s2Dir = rootDir.appendingPathComponent("Sess2", isDirectory: true)
        let supportDir = rootDir.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: s1Dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: s2Dir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootDir) }

        let s1Drums = s1Dir.appendingPathComponent("01_Drums_S1.wav")
        let s1Air = s1Dir.appendingPathComponent("02_Air_S1.wav")
        let s2Drums = s2Dir.appendingPathComponent("01_Drums_S2.wav")
        let s2Air = s2Dir.appendingPathComponent("02_Air_S2.wav")
        try Self.writeWAV(at: s1Drums, freq: 220)
        try Self.writeWAV(at: s1Air, freq: 220)
        try Self.writeWAV(at: s2Drums, freq: 440)
        try Self.writeWAV(at: s2Air, freq: 440)

        let database = try RackDatabase.inMemory()
        let app = AppState(automaticallyLoadsStarterSet: false, supportDirectory: supportDir)
        await (try app.restoreSession(from: database))?.value

        // T1 (slot 0) に既存シンセが居る想定（T10 以降にステムが並ぶケースを再現）
        _ = await app.loadInstrument(LadySynth.catalogEntry, into: app.rack.slots[0])

        // Session 1 のステムを一括装填 → T2 (slot 1), T3 (slot 2) に入る
        let s1Slots = await app.importStems(urls: [s1Dir])
        #expect(s1Slots == [1, 2])
        #expect(app.produceSessions.sessions.count == 1)
        #expect(app.produceSessions.activeSession.name == "Session 1")

        // T2 (Drums) に Bus 1 Send を設定（＝卓の設定、Session 間で共有されるべきもの）
        app.setTrackSend(app.rack.slots[1], busIndex: 0, level: 0.45)

        // Session 1 の個別設定（Volume, Offset, Phase, Loop）
        app.setGain(app.rack.slots[1], to: 0.72)
        let s1AirTape = try #require(app.rack.slots[2].audioUnit?.auAudioUnit as? LadyTape)
        s1AirTape.startOffsetSeconds = 0.035
        s1AirTape.phaseInverted = true
        app.rack.stemTransport.seek(to: 0.15)
        app.rack.stemTransport.setLoop(start: 0.05, end: 0.30, enabled: true)

        // [+ 新規セッション] で Session 2 を作成
        app.createProduceSession(named: "Session 2")
        #expect(app.produceSessions.sessions.count == 2)
        #expect(app.produceSessions.activeSession.name == "Session 2")
        // 音声リールは空になるが、卓の Bus Send と LadyTape 席および基準 Gain は維持される
        #expect(app.rack.loadedStemSlots.isEmpty)
        #expect(abs((app.rack.slots[1].sends[0] ?? 0) - 0.45) < 1e-5)
        #expect(abs(app.rack.slots[1].gain - 0.72) < 1e-5)
        #expect(app.rack.stemTransport.currentPositionSeconds == 0)
        #expect(app.rack.stemTransport.loopRange == nil)

        // Session 2 に別ファイルをドロップ → 空リールの同じ卓席 (slot 1, 2) にそのまま装填される！
        let s2Slots = await app.importStems(urls: [s2Dir])
        #expect(s2Slots == [1, 2])
        #expect(app.rack.slots[1].customName == "01_Drums_S2")
        app.setGain(app.rack.slots[1], to: 0.50)
        let s2AirTape = try #require(app.rack.slots[2].audioUnit?.auAudioUnit as? LadyTape)
        s2AirTape.startOffsetSeconds = -0.018
        s2AirTape.phaseInverted = false

        // Session 1 に切り替えると Session 1 のファイル・名前・Offset・Ø・Volume・Loop が即座に復元される
        let s1ID = app.produceSessions.sessions[0].id
        let s2ID = app.produceSessions.sessions[1].id
        app.switchProduceSession(to: s1ID)
        #expect(app.rack.slots[1].customName == "01_Drums_S1")
        #expect(abs(app.rack.slots[1].gain - 0.72) < 1e-5)
        let restoredS1Air = try #require(app.rack.slots[2].audioUnit?.auAudioUnit as? LadyTape)
        #expect(restoredS1Air.sourceURL?.lastPathComponent == "02_Air_S1.wav")
        #expect(abs(restoredS1Air.startOffsetSeconds - 0.035) < 1e-6)
        #expect(restoredS1Air.phaseInverted == true)
        #expect(app.rack.stemTransport.loopEnabled == true)

        // Session 2 に戻すと Session 2 の状態に戻る（卓の Bus Send 0.45 はずっと維持）
        app.switchProduceSession(to: s2ID)
        #expect(app.rack.slots[1].customName == "01_Drums_S2")
        #expect(abs(app.rack.slots[1].gain - 0.50) < 1e-5)
        #expect(abs((app.rack.slots[1].sends[0] ?? 0) - 0.45) < 1e-5)
        let restoredS2Air = try #require(app.rack.slots[2].audioUnit?.auAudioUnit as? LadyTape)
        #expect(restoredS2Air.sourceURL?.lastPathComponent == "02_Air_S2.wav")
        #expect(abs(restoredS2Air.startOffsetSeconds - (-0.018)) < 1e-6)
        #expect(restoredS2Air.phaseInverted == false)

        // セッション複製・リネーム・削除（残り1件では削除不可ガード込み）
        app.duplicateProduceSession()
        #expect(app.produceSessions.sessions.count == 3)
        let dupID = app.produceSessions.activeSession.id
        app.renameProduceSession(dupID, to: "Session 2 Alt Mix")
        #expect(app.produceSessions.activeSession.name == "Session 2 Alt Mix")
        app.deleteProduceSession(dupID)
        #expect(app.produceSessions.sessions.count == 2)

        // Issue #2 回帰検証: 単独セッションで × 削除 (removeProduceStem) した席が produceSessions にゾンビ残留しないこと
        // まずは Session 1 アクティブ（playhead=0.15, loop=[0.05, 0.30] ON）の状態で Workspace 複製・切替を検証（Issue #1 回帰検証）
        app.switchProduceSession(to: s1ID)
        #expect(abs(app.rack.stemTransport.currentPositionSeconds - 0.15) < 1e-5)
        #expect(app.rack.stemTransport.loopEnabled == true)

        // SQLite 保存 & Workspace 複製でもアクティブセッションの playhead / loop を含め全セッション情報が欠落なく引き継がれる
        #expect(await app.duplicateActiveWorkspace(named: "Band Copy"))
        #expect(app.produceSessions.sessions.count == 2)
        #expect(app.produceSessions.activeSession.name == "Session 1")
        #expect(abs(app.rack.stemTransport.currentPositionSeconds - 0.15) < 1e-5)
        #expect(app.rack.stemTransport.loopEnabled == true)
        #expect(abs((app.rack.stemTransport.loopRange?.start ?? 0) - 0.05) < 1e-5)
        #expect(abs((app.rack.stemTransport.loopRange?.end ?? 0) - 0.30) < 1e-5)

        // 複製先 Workspace で Session 2 を削除して単独セッションにし、× で slot 2 を削除したとき takes から完全に消えること
        let copyS2ID = app.produceSessions.sessions[1].id
        #expect(app.deleteProduceSession(copyS2ID))
        #expect(app.produceSessions.sessions.count == 1)
        app.removeProduceStem(on: app.rack.slots[2])
        #expect(app.produceSessions.activeSession.takes.map(\.trackIndex) == [1])

        // X-Touch CYCLE (0x56) / Jog Wheel (CC 0x3C) が AppState 経由で stemTransport を駆動する
        app.rack.stemTransport.clearLoop()
        app.handleXTouch(.toggleCycle)
        #expect(app.rack.stemTransport.loopEnabled == true)
        #expect(app.rack.stemTransport.loopRange != nil)
        app.handleXTouch(.toggleCycle)
        #expect(app.rack.stemTransport.loopEnabled == false)
        app.rack.stemTransport.seek(to: 0.10)
        app.handleXTouch(.jog(2))
        #expect(app.rack.stemTransport.currentPositionSeconds > 0.10)
    }
}

@Suite("X-Touch × Produce — T10〜T21 ステム直結と双方向ミキサー・Cycle・Jog 連動")
struct XTouchProduceBidirectionalTests {
    @Test("T10〜T21 にステムが並んでいても Produce Stems モード中は Ch 1〜8 がステム列へ 1:1 直結し、BANK 移動・BUSES 切替・双方向操作が一致する")
    @MainActor
    func xtouchMapsDirectlyToNonContiguousProduceStems() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-xt-stems-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let wav = tempDir.appendingPathComponent("Stem.wav")
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        )
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        pcm.frameLength = 4800
        let file = try AVAudioFile(forWriting: wav, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: pcm)

        let rack = InstrumentRack()
        // T1〜T9 (slots 0..<9) はシンセや空席とし、T10〜T19 (slots 9..<19) の 10 本に LadyTape ステムを載せる
        for idx in 9..<19 {
            try await rack.load(LadyTape.catalogEntry, into: rack.slots[idx])
            rack.slots[idx].customName = "Stem\(idx - 8)"
            let tape = try #require(rack.slots[idx].audioUnit?.auAudioUnit as? LadyTape)
            try tape.loadFile(at: wav)
        }

        let controller = XTouchController(
            rack: rack,
            onSelect: { rack.select($0) },
            onSelectBus: { rack.selectBus($0) },
            onChange: {}
        )

        // 通常モードでは Ch1 = T1
        #expect(controller.strips[0].name == "T1")

        // Produce Stems フォーカス ON → Ch 1〜8 と画面 Mini Mixer / XTouchSurface の activeTrackIndices が Stem1 (T10) 〜 Stem8 (T17) に直結！
        controller.setProduceStemsActive(true)
        #expect(controller.strips.count == 8)
        #expect(controller.activeTrackIndices == Array(9...16))
        #expect(controller.canMoveBankBackward == false)
        #expect(controller.canMoveBankForward == true)
        #expect(controller.strips[0].name == "Stem1")
        #expect(controller.strips[0].index == 9)
        #expect(controller.strips[7].name == "Stem8")
        #expect(controller.strips[7].index == 16)
        #expect(controller.assignedChannel(forSlotIndex: 9) == 0)
        #expect(controller.assignedChannel(forSlotIndex: 16) == 7)
        #expect(controller.assignedChannel(forSlotIndex: 0) == nil)

        // X-Touch 実機 → Ladyland（Fader, Pan, CenterPan, Mute, Solo, Select）が T10..T17 に効き、T1 は無傷
        controller.handle(.touch(0, true))
        controller.handle(.fader(0, 0.35))
        controller.handle(.touch(0, false))
        #expect(abs(rack.slots[9].gain - 0.35) < 1e-5)
        #expect(abs(rack.slots[0].gain - 0.8) < 1e-5)

        controller.handle(.pan(1, -5))
        #expect(abs(rack.slots[10].pan - (-0.10)) < 1e-5)
        controller.handle(.centerPan(1))
        #expect(rack.slots[10].pan == 0)

        controller.handle(.mute(2))
        #expect(rack.slots[11].mute == true)
        controller.handle(.solo(3))
        #expect(rack.slots[12].solo == true)
        controller.handle(.select(4))
        #expect(rack.selected == 13)

        // Ladyland 画面 → X-Touch 投影フレーム（画面で gain を変えると X-Touch Fader / LCD フレームが追従）
        rack.slots[9].gain = 0.60
        let frames = XTouchProjection.frames(
            strips: controller.strips,
            master: rack.masterGain,
            touched: [],
            greeting: false
        )
        #expect(frames.contains { $0.key == "fader.0" && $0.bytes == XTouchMCU.fader(0, 0.60) })
        #expect(frames.contains { $0.key == "lcd.0.0" && $0.bytes == XTouchMCU.lcd(0, line: 0, text: "Stem1") })

        // FADER BANK ▶ (+8) で残り 2 本 (Stem9=T18, Stem10=T19) が先頭に入り、空きチャンネルへの操作は安全に無視される
        controller.handle(.move(8))
        #expect(controller.strips.count == 2)
        #expect(controller.activeTrackIndices == [17, 18])
        #expect(controller.canMoveBankBackward == true)
        #expect(controller.canMoveBankForward == false)
        #expect(controller.strips[0].name == "Stem9")
        #expect(controller.strips[1].name == "Stem10")
        controller.handle(.mute(5)) // 空チャンネル押下は何も壊さない

        // Produce 中でも BUSES (0x43) を押せば Bus 1–8 に切り替わり、もう一度押せば Stems に戻る
        controller.handle(.toggleBuses)
        #expect(controller.layer == .buses)
        #expect(controller.strips[0].name == "B1")
        controller.handle(.toggleBuses)
        #expect(controller.layer == .tracks)
        #expect(controller.strips[0].name == "Stem9")
    }

    @Test("MCU CYCLE (0x56) と Jog Wheel (CC 0x3C) がデコードされ、割当台帳テストと整合する")
    func cycleAndJogWheelDecode() {
        #expect(XTouchMCU.decode(0x90, 0x56, 127) == .toggleCycle)
        #expect(XTouchMCU.decode(0x90, 0x56, 0) == nil)
        #expect(XTouchMCU.decode(0xb0, 0x3c, 0x03) == .jog(3))
        #expect(XTouchMCU.decode(0xb0, 0x3c, 0x42) == .jog(-2))
    }

    @Test("静電タッチ未発火のフェーダー移動でも音量・LCD・モーター目標値エコーが即時追従し、ホスト起点モーター移動直後 200ms のみ逆流を抑止する")
    @MainActor
    func touchlessFaderUpdatesGainEchoesImmediatelyAndSuppressesHostMotorTravel() async throws {
        // Action: mem_1CiTV9zjmFV2bvw22EqMFN
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-xt-touchless-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let wav = tempDir.appendingPathComponent("Stem.wav")
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        )
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2400))
        pcm.frameLength = 2400
        let file = try AVAudioFile(forWriting: wav, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: pcm)

        let rack = InstrumentRack()
        for idx in 8..<10 {
            try await rack.load(LadyTape.catalogEntry, into: rack.slots[idx])
            rack.slots[idx].customName = "Stem\(idx - 7)"
            let tape = try #require(rack.slots[idx].audioUnit?.auAudioUnit as? LadyTape)
            try tape.loadFile(at: wav)
        }

        var fakeNow: TimeInterval = 100.0
        let controller = XTouchController(
            rack: rack,
            onSelect: { rack.select($0) },
            onSelectBus: { rack.selectBus($0) },
            onChange: {},
            now: { fakeNow }
        )
        controller.setProduceStemsActive(true)

        var sentFrames: [[UInt8]] = []
        controller.start(ready: {}, greetingDuration: 0) { bytes in
            sentFrames.append(bytes)
        }

        // 初期同期フレームが送信されるまで待機（ホスト起点のモーター移動なので 200ms 抑止窓に入る）
        for _ in 0..<100 where !sentFrames.contains(XTouchMCU.fader(0, 0.8)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(controller.isHostMotorSuppressed(0) == true)

        // 1) ホスト起点モーター移動から 50ms 以内のタッチ無し .fader トランジェントは抑止される
        fakeNow += 0.05
        controller.handle(.fader(0, 0.12))
        #expect(abs(rack.slots[8].gain - 0.8) < 1e-5)

        // ただし同じ抑止窓内でも明示的な静電タッチ .touch(1, true) があれば人間操作として即優先される
        sentFrames.removeAll()
        controller.handle(.touch(1, true))
        controller.handle(.fader(1, 0.42))
        #expect(abs(rack.slots[9].gain - 0.42) < 1e-5)
        controller.handle(.touch(1, false))
        for _ in 0..<40 where !sentFrames.contains(XTouchMCU.fader(1, 0.42)) {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(sentFrames.contains(XTouchMCU.fader(1, 0.42)))

        // 2) 200ms 経過後: X-Touch Ch 1 (touch 未発火) の連続フェーダー操作を受理し、即時エコーで引き戻しを防ぐ
        fakeNow += 0.25
        #expect(controller.isHostMotorSuppressed(0) == false)
        sentFrames.removeAll()

        controller.handle(.fader(0, 0.75))
        #expect(abs(rack.slots[8].gain - 0.75) < 1e-5)
        #expect(controller.isChannelTouched(0) == false)
        #expect(controller.isChannelActive(0) == true)

        for _ in 0..<40 where !sentFrames.contains(XTouchMCU.fader(0, 0.75)) {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(sentFrames.contains(XTouchMCU.fader(0, 0.75)))
        // 移動中 (< 120ms) は 3-byte フェーダー目標値エコーを最優先し、重い 15-byte LCD SysEx (% 更新) は送らない
        #expect(!sentFrames.contains(XTouchMCU.lcd(0, line: 1, text: " 75%")))

        // ハード起点のエコー返信はホスト抑止窓を発火させないため、直後の連続スライドも途切れず追従する
        // さらに連続移動中 (2発目以降) は進行方向（下向き）へ微小先行アシスト (電動パワステ) を送り、停止後 120ms で実位置 0.52 & LCD 52% に収束する
        #expect(controller.isHostMotorSuppressed(0) == false)
        sentFrames.removeAll()
        fakeNow += 0.01
        controller.handle(.fader(0, 0.52))
        #expect(abs(rack.slots[8].gain - 0.52) < 1e-5)
        for _ in 0..<40 where !sentFrames.contains(where: { $0.first == 0xe0 }) {
            try await Task.sleep(for: .milliseconds(2))
        }
        let assistFrame = try #require(sentFrames.first { $0.first == 0xe0 })
        let decodedAssist = try #require(XTouchMCU.decode(assistFrame[0], assistFrame[1], assistFrame[2]))
        if case let .fader(0, assistTarget) = decodedAssist {
            #expect(assistTarget < 0.52)
            #expect(assistTarget >= 0.49)
            // 万一モーター追従分の値が返っても先行目標を超えない限り再加速（自走）しないこと
            let countBefore = sentFrames.filter { $0.first == 0xe0 }.count
            fakeNow += 0.005
            controller.handle(.fader(0, assistTarget + 0.005))
            try await Task.sleep(for: .milliseconds(10))
            #expect(sentFrames.filter { $0.first == 0xe0 }.count == countBefore)
        } else {
            Issue.record("Expected fader(0, assistTarget)")
        }
        // 実位置を 0.52 に合わせて停止
        fakeNow += 0.005
        controller.handle(.fader(0, 0.52))
        #expect(!sentFrames.contains(XTouchMCU.lcd(0, line: 1, text: " 52%")))

        // 指が止まって 120ms 以上経過すると、先行オフセットが消えて実位置 0.52 と最終値の LCD % 表示が送信される（自己抑止も発火しない）
        fakeNow += 0.15
        for _ in 0..<80 where !sentFrames.contains(XTouchMCU.lcd(0, line: 1, text: " 52%")) {
            try await Task.sleep(for: .milliseconds(3))
        }
        #expect(sentFrames.contains(XTouchMCU.fader(0, 0.52)))
        #expect(sentFrames.contains(XTouchMCU.lcd(0, line: 1, text: " 52%")))
        #expect(!sentFrames.contains(XTouchMCU.lcd(0, line: 1, text: " 75%")))
        #expect(controller.isHostMotorSuppressed(0) == false)

        // X-Touch 実機の 10-bit ADC 最小刻み (16 / 16383 ≈ 0.000977) でゆっくり連続スライドした際もエコーが凍結せず追従前進すること
        sentFrames.removeAll()
        let baseRaw = 8192
        for step in 0...32 {
            fakeNow += 0.012
            let raw = min(16383, baseRaw + step * 16)
            let event = try #require(XTouchMCU.decode(0xe0, UInt8(raw & 0x7f), UInt8((raw >> 7) & 0x7f)))
            controller.handle(event)
            try await Task.sleep(for: .milliseconds(2))
        }
        let sweepFaderFrames = sentFrames.filter { $0.first == 0xe0 }
        #expect(sweepFaderFrames.count >= 3)
        let lastSweepFrame = try #require(sweepFaderFrames.last)
        if case let .fader(0, lastSweepTarget)? = XTouchMCU.decode(lastSweepFrame[0], lastSweepFrame[1], lastSweepFrame[2]) {
            #expect(lastSweepTarget > 0.52)
        } else {
            Issue.record("Expected advancing fader target during 10-bit ADC sweep")
        }
        // スイープ停止後に settle させておく
        fakeNow += 0.15
        try await Task.sleep(for: .milliseconds(150))
        #expect(controller.isHostMotorSuppressed(0) == false)

        // 3) Master (ch 8) と Buses レイヤーでもタッチレスフェーダーが同様に追従・エコー返信される
        controller.handle(.fader(8, 0.65))
        #expect(abs(rack.masterGain - 0.65) < 1e-5)
        for _ in 0..<40 where !sentFrames.contains(XTouchMCU.fader(8, 0.65)) {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(sentFrames.contains(XTouchMCU.fader(8, 0.65)))

        controller.handle(.toggleBuses)
        // レイヤー切替でホストが Bus 初期フェーダーを送った後の時刻へ進める
        for _ in 0..<40 where !sentFrames.contains(XTouchMCU.led(0x43, on: true)) {
            try await Task.sleep(for: .milliseconds(2))
        }
        fakeNow += 0.25
        sentFrames.removeAll()
        controller.handle(.fader(0, 0.30))
        #expect(abs(rack.buses[0].gain - 0.30) < 1e-5)
        for _ in 0..<40 where !sentFrames.contains(XTouchMCU.fader(0, 0.30)) {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(sentFrames.contains(XTouchMCU.fader(0, 0.30)))

        // 4) タッチレス操作停止から 350ms 超でアクティブバッジ状態が解除される
        fakeNow += 0.40
        #expect(controller.isChannelActive(0) == false)

        await controller.stop()
    }

    @Test("非同期 IPC 送信のサスペンド中に後続フェーダー値が届いても自己抑止せず最新値を送り、空席パーク逆流抑止・Session切替再同期・350ms満了通知が正しく動く")
    @MainActor
    func asyncSendRaceUnassignedParkingAndSessionSwitchResync() async throws {
        // Moody Blues Round 1 回帰検証 (Issues #1, #2, #3, #4)
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-xt-race-\(UUID().uuidString)", isDirectory: true)
        let supportDir = tempDir.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let wav = tempDir.appendingPathComponent("StemA.wav")
        let format = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        )
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2400))
        pcm.frameLength = 2400
        let file = try AVAudioFile(forWriting: wav, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: pcm)

        let rack = InstrumentRack()
        try await rack.load(LadyTape.catalogEntry, into: rack.slots[0])
        rack.slots[0].customName = "StemA"
        let tape = try #require(rack.slots[0].audioUnit?.auAudioUnit as? LadyTape)
        try tape.loadFile(at: wav)

        var fakeNow: TimeInterval = 200.0
        let controller = XTouchController(
            rack: rack,
            onSelect: { rack.select($0) },
            onSelectBus: { rack.selectBus($0) },
            onChange: {},
            now: { fakeNow }
        )
        controller.setProduceStemsActive(true)

        var sentFrames: [[UInt8]] = []
        var injectFollowupFaderOnNextFaderSend = false
        controller.start(ready: {}, greetingDuration: 0) { bytes in
            sentFrames.append(bytes)
            // fader.0 (0.52) の非同期 IPC 送信中 (@MainActor サスペンド中) に次の .fader(0, 0.64) が到着する実機レースを再現
            if injectFollowupFaderOnNextFaderSend, bytes == XTouchMCU.fader(0, 0.52) {
                injectFollowupFaderOnNextFaderSend = false
                await Task.yield()
                controller.handle(.fader(0, 0.64))
            }
        }

        // 初期同期完了待ち（Ch 0 = 0.8、未割当の Ch 1..7 = 0 パークで全員 200ms 抑止窓に入る）
        for _ in 0..<100 where !sentFrames.contains(XTouchMCU.fader(1, 0)) {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Issue #2: 未割当チャンネル (Ch 1) のモーターが 0 へ移動中 (50ms 時点 = 抑止窓内) に逆流 .fader が来ても再送信ループを起こさない
        fakeNow += 0.05
        #expect(controller.isHostMotorSuppressed(1) == true)
        sentFrames.removeAll()
        controller.handle(.fader(1, 0.15))
        try await Task.sleep(for: .milliseconds(20))
        #expect(!sentFrames.contains(XTouchMCU.fader(1, 0)))

        // 200ms 抑止窓明け
        fakeNow += 0.25
        sentFrames.removeAll()

        // fader.0 (0.52) 送信サスペンド中に 0.52 → 0.64 へ動いても 200ms 自己抑止が誤発火せず、LCD SysEx を挟まずに上向き先行アシストが続き、直後の 0.71 も通る
        injectFollowupFaderOnNextFaderSend = true
        controller.handle(.fader(0, 0.52))
        for _ in 0..<60 where sentFrames.filter({ $0.first == 0xe0 }).count < 2 {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(controller.isHostMotorSuppressed(0) == false)
        let secondFader = try #require(sentFrames.filter { $0.first == 0xe0 }.last)
        if case let .fader(0, secondTarget)? = XTouchMCU.decode(secondFader[0], secondFader[1], secondFader[2]) {
            #expect(secondTarget >= 0.64)
        } else {
            Issue.record("Expected upward power-assist fader frame")
        }
        #expect(!sentFrames.contains(XTouchMCU.lcd(0, line: 1, text: " 52%")))
        #expect(!sentFrames.contains(XTouchMCU.lcd(0, line: 1, text: " 64%")))

        controller.handle(.fader(0, 0.71))
        #expect(abs(rack.slots[0].gain - 0.71) < 1e-5)

        // Issue #4: [350ms, 365ms) の間に View.body 等から isChannelActive(0) が読まれても副作用で消さず、満了 Task が objectWillChange を発火する
        var changeCount = 0
        let cancellable = controller.objectWillChange.sink { _ in changeCount += 1 }
        _ = cancellable
        fakeNow += 0.355
        #expect(controller.isChannelActive(0) == false)
        try await Task.sleep(for: .milliseconds(400))
        #expect(changeCount >= 1)

        await controller.stop()

        // Issue #3: Produce 表示中 (produceStemsActive == true) のまま Session 1 ⇄ Session 2 を切り替えた際も fader キャッシュが無効化され再送される
        let database = try RackDatabase.inMemory()
        let app = AppState(automaticallyLoadsStarterSet: false, supportDirectory: supportDir)
        await (try app.restoreSession(from: database))?.value
        app.windowPlacement.workspaceTab = .produce
        _ = await app.importStems(urls: [wav])
        app.refreshXTouchProduceFocus()
        #expect(app.xtouch.produceStemsActive == true)

        var appSent: [[UInt8]] = []
        app.xtouch.start(ready: {}, greetingDuration: 0) { bytes in
            appSent.append(bytes)
        }
        for _ in 0..<100 where !appSent.contains(XTouchMCU.fader(0, 0.8)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        let s1ID = app.produceSessions.activeSession.id
        _ = app.createProduceSession(named: "Session 2")
        _ = await app.importStems(urls: [wav])
        // Session 2 の初期同期が完了するのを待ってから記録をクリアし、produceStemsActive == true のまま Session 1 へ切り替える
        appSent.removeAll()
        for _ in 0..<60 where !appSent.contains(XTouchMCU.fader(0, 0.8)) {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(app.xtouch.produceStemsActive == true)
        appSent.removeAll()
        // 両セッションとも gain == 0.8 で produceStemsActive == true のままだが、Session 切替時にキャッシュ無効化＋再投影が走って fader.0 が再送されること
        app.switchProduceSession(to: s1ID)
        for _ in 0..<60 where !appSent.contains(XTouchMCU.fader(0, 0.8)) {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(appSent.contains(XTouchMCU.fader(0, 0.8)))
        await app.xtouch.stop()
    }

    @Test("Ch 1〜3 をスキップ設定にすると物理 Ch 1〜3 は常時パーク・入力無視され、XT4〜XT8 (5本単位) に詰めて割り当て＆BANK送り＆UserDefaults永続化される")
    @MainActor
    func xtouchChannelSkipParksDisabledFadersPacksToEnabledChannelsAndPersistsLocally() async throws {
        // Action: mem_1CiW9YXFrmLngW4g3DEEsm
        let suiteName = "com.chronista.ladyland.tests.xtouch-skip.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-xtouch-skip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let wav = tempDir.appendingPathComponent("stem.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2400))
        pcm.frameLength = 2400
        do {
            let outFile = try AVAudioFile(forWriting: wav, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            try outFile.write(from: pcm)
        }

        let rack = InstrumentRack()
        // T10〜T16 (slots 9...15) に 7 本のステムを装填
        for idx in 9...15 {
            try await rack.load(LadyTape.catalogEntry, into: rack.slots[idx])
            rack.slots[idx].customName = "Stem\(idx - 8)"
            let tape = try #require(rack.slots[idx].audioUnit?.auAudioUnit as? LadyTape)
            try tape.loadFile(at: wav)
        }

        let controller = XTouchController(
            rack: rack,
            onSelect: { rack.select($0) },
            onSelectBus: { rack.selectBus($0) },
            onChange: {},
            userDefaults: defaults
        )

        // Ch 1〜3 (index 0, 1, 2) を OFF (スキップ) に設定
        #expect(controller.setChannelEnabled(0, false) == true)
        #expect(controller.setChannelEnabled(1, false) == true)
        #expect(controller.setChannelEnabled(2, false) == true)
        #expect(controller.disabledChannels == [0, 1, 2])
        #expect(controller.enabledChannels == [3, 4, 5, 6, 7])
        #expect(controller.pageWidth == 5)

        // 全 8ch を OFF にしようとしても最後の 1 本は拒否して最低 1ch を維持する
        for ch in 3...6 {
            #expect(controller.setChannelEnabled(ch, false) == true)
        }
        #expect(controller.setChannelEnabled(7, false) == false)
        #expect(controller.enabledChannels == [7])
        for ch in 3...6 {
            #expect(controller.setChannelEnabled(ch, true) == true)
        }
        #expect(controller.enabledChannels == [3, 4, 5, 6, 7])

        // 同一 UserDefaults を渡した新規インスタンスでローカル設定が復元され、未指定インスタンスは標準 8ch のままであること
        let reloadedController = XTouchController(rack: rack, onSelect: { _ in }, onChange: {}, userDefaults: defaults)
        #expect(reloadedController.disabledChannels == [0, 1, 2])
        let cleanController = XTouchController(rack: rack, onSelect: { _ in }, onChange: {})
        #expect(cleanController.disabledChannels.isEmpty)

        // Produce Stems ON: 1ページ目は Stem1〜Stem5 が XT4〜XT8 (index 3...7) に詰まり、Ch 1〜3 は nil（パーク）
        controller.setProduceStemsActive(true)
        #expect(controller.activeTrackIndices == [9, 10, 11, 12, 13])
        #expect(controller.assignedChannel(forSlotIndex: 9) == 3)
        #expect(controller.assignedChannel(forSlotIndex: 13) == 7)
        #expect(controller.assignedChannel(forSlotIndex: 14) == nil)
        #expect(controller.channelStrips[0] == nil)
        #expect(controller.channelStrips[1] == nil)
        #expect(controller.channelStrips[2] == nil)
        #expect(controller.channelStrips[3]?.name == "Stem1")
        #expect(controller.channelStrips[7]?.name == "Stem5")

        let frames = XTouchProjection.frames(
            channelStrips: controller.channelStrips,
            master: rack.masterGain,
            touched: [],
            greeting: false
        )
        #expect(frames.contains { $0.key == "fader.0" && $0.bytes == XTouchMCU.fader(0, 0) })
        #expect(frames.contains { $0.key == "lcd.0.0" && $0.bytes == XTouchMCU.lcd(0, line: 0, text: "") })
        #expect(frames.contains { $0.key == "ring.0" && $0.bytes == [0xb0, 0x30, 0] })
        #expect(frames.contains { $0.key == "fader.3" && $0.bytes == XTouchMCU.fader(3, 0.8) })
        #expect(frames.contains { $0.key == "lcd.3.0" && $0.bytes == XTouchMCU.lcd(3, line: 0, text: "Stem1") })
        #expect(frames.contains { $0.key == "ring.3" && $0.bytes == XTouchMCU.ring(3, pan: 0) })

        // 無効化した Ch 1〜3 からの誤タッチ・フェーダー・ボタン入力は完全に無視され、BANK 切替もブロックしない
        controller.handle(.touch(0, true))
        controller.handle(.fader(0, 0.20))
        controller.handle(.mute(1))
        controller.handle(.solo(2))
        #expect(abs(rack.slots[9].gain - 0.8) < 1e-5)
        #expect(rack.slots[10].mute == false)
        #expect(rack.slots[11].solo == false)

        // 有効な XT4 (index 3) / XT5 (index 4) の操作は Stem1 / Stem2 に効く
        controller.handle(.fader(3, 0.42))
        controller.handle(.mute(4))
        #expect(abs(rack.slots[9].gain - 0.42) < 1e-5)
        #expect(rack.slots[10].mute == true)

        // FADER BANK ▶ (+8 イベント) は有効幅 5 本ぶん進み、2ページ目 (Stem6, Stem7) も XT4, XT5 に乗る（Ch 1〜3 を踏まない）
        controller.handle(.move(8))
        #expect(controller.activeTrackIndices == [14, 15])
        #expect(controller.assignedChannel(forSlotIndex: 14) == 3)
        #expect(controller.assignedChannel(forSlotIndex: 15) == 4)
        #expect(controller.channelStrips[0] == nil)
        #expect(controller.channelStrips[3]?.name == "Stem6")
        #expect(controller.channelStrips[4]?.name == "Stem7")
        #expect(controller.channelStrips[5] == nil)

        // BUSES レイヤーでも B1〜B5 が XT4〜XT8 に詰まり、BANK ▶ で B6〜B8 へアクセスできること
        controller.handle(.toggleBuses)
        #expect(controller.layer == .buses)
        #expect(controller.activeBusIndices == [0, 1, 2, 3, 4])
        #expect(controller.assignedChannel(forBusIndex: 0) == 3)
        #expect(controller.assignedChannel(forBusIndex: 5) == nil)
        #expect(controller.channelStrips[0] == nil)
        #expect(controller.channelStrips[3]?.name == "B1")
        #expect(controller.channelStrips[7]?.name == "B5")
        controller.handle(.fader(3, 0.31))
        #expect(abs(rack.buses[0].gain - 0.31) < 1e-5)
        controller.handle(.move(8))
        #expect(controller.activeBusIndices == [5, 6, 7])
        #expect(controller.assignedChannel(forBusIndex: 5) == 3)
        #expect(controller.channelStrips[3]?.name == "B6")
        #expect(controller.channelStrips[5]?.name == "B8")

        // AppState.setBusGain がスキップ適用時の物理チャンネル (B1 → XT4 = ch 3) に対しても noteHostGainEdited を通して即時投影を起こすこと
        let database = try RackDatabase.inMemory()
        let app = AppState(automaticallyLoadsStarterSet: false, supportDirectory: tempDir)
        await (try app.restoreSession(from: database))?.value
        #expect(app.xtouch.setChannelEnabled(0, false) == true)
        #expect(app.xtouch.setChannelEnabled(1, false) == true)
        #expect(app.xtouch.setChannelEnabled(2, false) == true)
        app.xtouch.setLayer(.buses)
        var busSent: [[UInt8]] = []
        app.xtouch.start(ready: {}, greetingDuration: 0) { busSent.append($0) }
        for _ in 0..<80 where !busSent.contains(XTouchMCU.fader(3, 0.8)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        // 実機タッチレス先行アシスト発火中 (0.60 → 0.64) に画面側 setBusGain で 0.50 へ変更した瞬間、120ms 保留を待たず即座に先行アシストが解除され物理 ch 3 へ 0.50 が送られること
        app.xtouch.handle(.fader(3, 0.60))
        app.xtouch.handle(.fader(3, 0.64))
        busSent.removeAll()
        app.setBusGain(app.rack.buses[0], to: 0.50)
        for _ in 0..<20 where !busSent.contains(XTouchMCU.fader(3, 0.50)) {
            try await Task.sleep(for: .milliseconds(3))
        }
        #expect(busSent.contains(XTouchMCU.fader(3, 0.50)))
        await app.xtouch.stop()
    }
}
