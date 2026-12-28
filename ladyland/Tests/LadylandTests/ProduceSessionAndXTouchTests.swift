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
}
