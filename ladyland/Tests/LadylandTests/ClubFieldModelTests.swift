// Action: mem_1Ci8fp2w8X3KR1aG2bWehK (Epic: mem_1Ci8fi2Qxccmv5pxCt61hn)
// Action: mem_1CiGQ2N7oEWaxU7eZrnL54 (presence.List)
// Phase 1 / Step 3: club-field 正規アドレス (#<name> / @<owner>#<name>)・Join 契約・変動駆動プランナ・実 QUIC Slave 同期テスト

import Foundation
import Testing
import GRDB
import UnisonClient
@testable import Ladyland

@Suite("ClubField アドレス・設定・変動駆動プランナ・Slave 同期", .serialized)
struct ClubFieldModelTests {
    private static let liveAddress = ProcessInfo.processInfo.environment["LADYLAND_TEST_CLUB_FIELD_ADDR"]
    private static let liveTarget = ProcessInfo.processInfo.environment["LADYLAND_TEST_CLUB_FIELD_TARGET"]
    private static let liveAutoTarget = ProcessInfo.processInfo.environment["LADYLAND_TEST_CLUB_FIELD_AUTO_TARGET"]

    @Test("手元省略形 #<name> を owner 空で解決し正規表記へ戻せる")
    func parsesShorthandFieldTarget() throws {
        let target = try #require(ClubFieldTarget("  #studio \n"))
        #expect(target.owner == "")
        #expect(target.name == "studio")
        #expect(target.canonical == "#studio")
    }

    @Test("名義付き @<owner>#<name> を owner と name に分解し正規表記へ戻せる")
    func parsesOwnedFieldTarget() throws {
        let target = try #require(ClubFieldTarget("@anycreative#anycreative-hq"))
        #expect(target.owner == "anycreative")
        #expect(target.name == "anycreative-hq")
        #expect(target.canonical == "@anycreative#anycreative-hq")
    }

    @Test(
        "不正な Field 指定（# 無し、空 owner、空 name、空白混入、余分な #/@）を拒否する",
        arguments: [
            "",
            "studio",
            "@local",
            "#",
            "@#studio",
            "@anycreative#",
            "anycreative#studio",
            "@any creative#hq",
            "@anycreative#hq room",
            "@a#b#c",
            "@@anycreative#hq",
        ]
    )
    func rejectsInvalidFieldTargets(raw: String) {
        #expect(ClubFieldTarget(raw) == nil)
    }

    @Test("環境変数から接続設定（既定 [::1]:7879 / #studio、上書き、退避路 =0）を解決する")
    func resolvesConfigurationFromEnvironment() {
        let defaults = ClubFieldConfig.resolve(environment: [:])
        #expect(defaults.enabled == true)
        #expect(defaults.address == ClubFieldAddress(host: "::1", port: 7879))
        #expect(defaults.target == ClubFieldTarget(owner: "", name: "studio"))
        #expect(defaults.explicitTarget == nil)
        for raw in ["", "invalid"] {
            #expect(ClubFieldConfig.resolve(environment: ["LADYLAND_FIELD_TARGET": raw]).explicitTarget == nil)
        }
        #expect(ClubFieldConfig.resolve(environment: ["LADYLAND_FIELD_TARGET": "#studio"]).explicitTarget == .defaultStudio)

        let custom = ClubFieldConfig.resolve(environment: [
            "LADYLAND_FIELD": "1",
            "LADYLAND_FIELD_ADDR": "192.168.1.20:17879",
            "LADYLAND_FIELD_TARGET": "@anycreative#anycreative-hq",
        ])
        #expect(custom.enabled == true)
        #expect(custom.address == ClubFieldAddress(host: "192.168.1.20", port: 17879))
        #expect(custom.target == ClubFieldTarget(owner: "anycreative", name: "anycreative-hq"))
        #expect(custom.explicitTarget == custom.target)

        let disabled = ClubFieldConfig.resolve(environment: ["LADYLAND_FIELD": "0"])
        #expect(disabled.enabled == false)
    }

    @Test("List は有効な手元 Field の先頭を優先し、なければ名義付きの先頭を使う", arguments: [
        (#"{"fields":[{"owner":"band","name":"other"},{"owner":"","name":""},{"owner":"","name":"hq"},{"owner":"","name":"studio"}]}"#, "#hq"),
        (#"{"fields":[{"owner":"band","name":"hq"},{"owner":"other","name":"studio"}]}"#, "@band#hq"),
        (#"{"fields":[]}"#, "#studio"),
        (#"{"fields":[{"owner":"","name":""}]}"#, "#studio"),
        (#"{"fields":[{"owner":"","name":"hq"}],"error":"unsupported"}"#, "#studio"),
        (#"{"error":"unsupported"}"#, "#studio"),
        ("bad JSON", "#studio"),
    ])
    func resolvesListTarget(reply: String, expected: String) {
        #expect(ClubFieldProtocol.targetFromListReply(Data(reply.utf8)).canonical == expected)
    }

    @MainActor
    @Test("実 Join 先は切断しても表示に残る")
    func displaysLastJoinedTarget() async {
        let link = FieldLink(config: .resolve(environment: [:]))
        #expect(link.effectiveTarget == .defaultStudio)
        link.recordJoinedField(.init(owner: "", name: "hq", place: "local", life: 1))
        #expect(link.effectiveTarget.canonical == "#hq")
        await link.stop()
        #expect(link.fieldInfo == nil)
        #expect(link.effectiveTarget.canonical == "#hq")
    }

    @Test(
        "4 段階スコープ: #name=loopback / @host.local・非ハンドル owner=LAN / @owner=Hub 共有 / @world=Hub 公開",
        arguments: [
            ("#studio", ClubFieldScope.loopback, false),
            ("@mito-mba.local#studio", ClubFieldScope.lan, false),
            ("@Mito-MBA#studio", ClubFieldScope.lan, false),
            ("@studio_mac#studio", ClubFieldScope.lan, false),
            ("@-lead#studio", ClubFieldScope.lan, false),
            ("@a234567890123456789012345678901x#hq", ClubFieldScope.lan, false),
            ("@anycreative#anycreative-hq", ClubFieldScope.hubShared, true),
            ("@a23456789012345678901234567890x#hq", ClubFieldScope.hubShared, true),
            ("@world#field", ClubFieldScope.hubPublic, true),
        ]
    )
    func resolvesFourTierScope(raw: String, scope: ClubFieldScope, publishable: Bool) throws {
        let target = try #require(ClubFieldTarget(raw))
        #expect(target.scope == scope, "\(raw)")
        #expect(target.isHubPublishable == publishable, "\(raw)")
        #expect(scope.isHubPublishable == publishable)
    }

    @Test("スコープの wire 表記は lnx FieldScope と一致する")
    func scopeRawValuesMatchLnx() {
        #expect(ClubFieldScope.allCases.map(\.rawValue) == ["loopback", "lan", "hub_shared", "hub_public"])
    }

    @Test("ステムは compact・sortedKeys JSON で lnx と同じ形にエンコードされる（voices 0 は active を省く）")
    func stemPayloadWireShape() throws {
        var planner = ClubFieldOutboundPlanner()
        let items = planner.plan(
            stems: [
                .kbd: ClubFieldSoundStemPayload(active: "Dublin", level: 0.42, muted: false, peak: 0.65, voices: 28)
            ],
            pulse: FloorBurstPulse(bpm: 124, playing: true, storyBeat: nil))
        let kbd = try #require(items.first { $0.slot == "sound.kbd" })
        #expect(String(decoding: kbd.json, as: UTF8.self) == #"{"active":"Dublin","level":0.42,"muted":false,"peak":0.65,"voices":28}"#)
        let guitar = try #require(items.first { $0.slot == "sound.guitar" })
        #expect(String(decoding: guitar.json, as: UTF8.self) == #"{"level":0,"muted":false,"peak":0,"voices":0}"#)
    }

    @Test("変動駆動プランナ: 初回は 4 ステム + .pulse、以降は量子化後に変わった slot だけ（無変化 0 件・旧 slot は出ない）")
    func outboundPlannerCoalescesUnchangedSlots() throws {
        var planner = ClubFieldOutboundPlanner()
        let pulse = FloorBurstPulse(bpm: 124.0, playing: true, storyBeat: 4.0)
        var stems: [BandPart: ClubFieldSoundStemPayload] = [
            .bass: .init(active: "Madrid (Bass)", level: 0.200, muted: false, peak: 0.30, voices: 1),
            .drums: .init(active: "Recife (Drum)", level: 0.500, muted: false, peak: 0.60, voices: 2),
        ]

        let first = planner.plan(stems: stems, pulse: pulse)
        #expect(first.map(\.slot) == ["sound.guitar", "sound.bass", "sound.drums", "sound.kbd", ".pulse"])
        #expect(!first.contains { ["ladyland.tracks", ".energy"].contains($0.slot) })

        // 完全同一・量子化刻み未満（0.002）の揺れは 0 件
        #expect(planner.plan(stems: stems, pulse: pulse).isEmpty)
        stems[.bass]?.level = 0.202
        #expect(planner.plan(stems: stems, pulse: pulse).isEmpty)

        // 有意な変化はその 1 ステムだけ
        stems[.bass]?.level = 0.650
        let third = planner.plan(stems: stems, pulse: pulse)
        #expect(third.map(\.slot) == ["sound.bass"])
        let bass = try JSONDecoder().decode(ClubFieldSoundStemPayload.self, from: third[0].json)
        #expect(bass.level == 0.65)

        // pulse だけ変わる
        let next = FloorBurstPulse(bpm: 128.0, playing: true, storyBeat: 4.0)
        #expect(planner.plan(stems: stems, pulse: next).map(\.slot) == [".pulse"])

        // 範囲外・非有限は 0...1 に丸める
        stems[.drums]?.peak = 7
        stems[.drums]?.level = .nan
        let clamped = planner.plan(stems: stems, pulse: next)
        let drums = try JSONDecoder().decode(ClubFieldSoundStemPayload.self, from: try #require(clamped.first).json)
        #expect(drums.peak == 1 && drums.level == 0)

        // reset（再接続）で 4 ステム + .pulse を確定送出し直す
        planner.reset()
        #expect(planner.plan(stems: stems, pulse: next).count == 5)
    }

    @Test(".cue の seq はリモート（lnx / dark-night）の seq を追い越し、決して逆行しない。label 既定は ladyland")
    func cueSequenceIsMonotonicAcrossPeers() throws {
        var planner = ClubFieldOutboundPlanner()
        func decode(_ item: ClubFieldSlotItem) throws -> ClubFieldCueEvent {
            try JSONDecoder().decode(ClubFieldCueEvent.self, from: item.json)
        }
        let a = try decode(planner.planCue(kind: "drop"))
        #expect(a.seq == 1 && a.kind == "drop" && a.label == "ladyland")
        // 他ピアが seq 40 を書いていた → 41
        let b = try decode(planner.planCue(kind: "build", label: "Build", remoteSeq: 40))
        #expect(b.seq == 41 && b.label == "Build")
        // リモートが古い値（自分の echo 含む）でも手元より戻らない
        let c = try decode(planner.planCue(kind: "break", remoteSeq: 3))
        #expect(c.seq == 42)
        // reset（再接続）でも巻き戻さない
        planner.reset()
        let d = try decode(planner.planCue(kind: "pulse", remoteSeq: nil))
        #expect(d.seq == 43)
        // 上限で飽和し、0 へ折り返さない
        let e = try decode(planner.planCue(kind: "drop", remoteSeq: .max))
        #expect(e.seq == .max)
        #expect(try decode(planner.planCue(kind: "drop")).seq == .max)
        #expect(planner.planCue(kind: "drop").slot == ".cue")
    }

    @Test("ステム集計: level は鳴っている最大、peak は peakHold 込みの最大、muted は全員 silenced、active は選択中 > 最大発音")
    func stemAggregation() {
        #expect(ClubFieldSoundStemPayload.aggregate([]) == .silent)
        let tracks = [
            ClubFieldStemTrack(name: "Salzburg (Piano)", level: 0.3, peakHold: 0.9, silenced: false, isSelected: false),
            ClubFieldStemTrack(name: "Dublin (Semi-modular)", level: 0.6, peakHold: 0.4, silenced: false, isSelected: false),
            ClubFieldStemTrack(name: "Muted Pad", level: 0.8, peakHold: 0.2, silenced: true, isSelected: false),
        ]
        let stem = ClubFieldSoundStemPayload.aggregate(tracks)
        #expect(stem.level == 0.6)
        #expect(stem.peak == 0.9)
        #expect(stem.muted == false)
        #expect(stem.voices == 3)
        #expect(stem.active == "Muted Pad")  // 最大発音（silenced でも名前は代表になれる）
        var selected = tracks
        selected[0].isSelected = true
        #expect(ClubFieldSoundStemPayload.aggregate(selected).active == "Salzburg (Piano)")
        let allMuted = tracks.map { var t = $0; t.silenced = true; return t }
        let mutedStem = ClubFieldSoundStemPayload.aggregate(allMuted)
        #expect(mutedStem.muted == true && mutedStem.level == 0)
    }

    @Test("SSOT 投影: vision.camera（object / 単一文字列）・vision.light・.cue・sound.*・.pulse をデコードし、壊れた slot は nil")
    func ssotSnapshotDecodesRemoteSlots() {
        func slot(_ json: String, rev: UInt64 = 1) -> SlotState { SlotState(rev: rev, payload: Data(json.utf8)) }
        let snap = ClubFieldSSOTSnapshot.extract(from: [
            "vision.camera": slot(#"{"rig":"orbit"}"#, rev: 7),
            "vision.light": slot(#"{"ceiling":0.8,"floor":0.25,"blackout":false,"released":true}"#, rev: 3),
            ".cue": slot(#"{"seq":12,"kind":"drop","label":"dark-night"}"#),
            "sound.kbd": slot(#"{"active":"Dublin","level":0.42,"muted":false,"peak":0.65,"voices":28}"#),
            "sound.bass": slot(#"{"level":2.0}"#),
            "sound.drums": slot("not json"),
            ".pulse": slot(#"{"bpm":124,"playing":true,"story_beat":8}"#),
        ])
        #expect(snap.camera == ClubFieldVisionCamera(rig: "orbit", rev: 7))
        #expect(snap.light == ClubFieldVisionLight(ceiling: 0.8, floor: 0.25, blackout: false, released: true, rev: 3))
        #expect(snap.cue == ClubFieldCueEvent(seq: 12, kind: "drop", label: "dark-night"))
        #expect(snap.stems[.kbd] == ClubFieldSoundStemPayload(active: "Dublin", level: 0.42, muted: false, peak: 0.65, voices: 28))
        #expect(snap.stems[.bass] == ClubFieldSoundStemPayload(active: nil, level: 1, muted: false, peak: 1, voices: 0))
        #expect(snap.stems[.drums] == nil)
        #expect(snap.stems[.guitar] == nil)
        #expect(snap.pulse == FloorBurstPulse(bpm: 124, playing: true, storyBeat: 8))

        let stringCamera = ClubFieldSSOTSnapshot.extract(from: ["vision.camera": slot(#""wide""#)])
        #expect(stringCamera.camera?.rig == "wide")
        let broken = ClubFieldSSOTSnapshot.extract(from: [
            "vision.camera": slot(#"{"angle":3}"#), "vision.light": slot("[]"), ".cue": slot("{}"),
        ])
        #expect(broken == ClubFieldSSOTSnapshot.empty)
        // light の欠落キーは false 既定・型違いのキーだけ読み飛ばす（lnx と同じキーごとの読み）
        let partialLight = ClubFieldSSOTSnapshot.extract(from: ["vision.light": slot(#"{"blackout":true,"ceiling":"high"}"#)])
        #expect(partialLight.light == ClubFieldVisionLight(ceiling: nil, floor: nil, blackout: true, released: false, rev: 1))
        // 他ピアの .cue は seq だけあれば読む（小数は切り捨て、kind 欠落は空）・voices の小数は切り捨て
        let lenient = ClubFieldSSOTSnapshot.extract(from: [
            ".cue": slot(#"{"seq":40.9}"#),
            "sound.kbd": slot(#"{"voices":28.7,"level":0.5}"#),
        ])
        #expect(lenient.cue == ClubFieldCueEvent(seq: 40, kind: "", label: nil))
        #expect(lenient.stems[.kbd]?.voices == 28)
        #expect(ClubFieldSSOTSnapshot.extract(from: [".cue": slot(#"{"seq":-1,"kind":"drop"}"#)]).cue == nil)
    }

    @Test("club-field の Join リクエストと応答（名札付き Snapshot / error 拒否）を往復変換できる")
    func encodesAndDecodesClubFieldJoinWire() throws {
        let reqData = try ClubFieldProtocol.encodeJoinRequest(
            target: ClubFieldTarget(owner: "anycreative", name: "anycreative-hq")
        )
        let reqObj = try #require(JSONSerialization.jsonObject(with: reqData) as? [String: String])
        #expect(reqObj == ["owner": "anycreative", "name": "anycreative-hq"])

        let okJSON = Data(#"""
        {
          "owner": "anycreative",
          "name": "anycreative-hq",
          "place": "local",
          "life": 1795407248953,
          "slots": {
            "camera": { "rev": 2, "value": "wide" }
          }
        }
        """#.utf8)
        let (info, snapshot) = try ClubFieldProtocol.decodeJoinReply(okJSON)
        #expect(info == ClubFieldInfo(owner: "anycreative", name: "anycreative-hq", place: "local", life: 1795407248953))
        #expect(snapshot.life == 1795407248953)
        #expect(try snapshot.slots["camera"]?.decodeJSON(String.self) == "wide")
        #expect(snapshot.slots["camera"]?.rev == 2)

        let refusedJSON = Data(#"{"error":"no_such_field"}"#.utf8)
        #expect(throws: SyncError.refused("no_such_field")) {
            _ = try ClubFieldProtocol.decodeJoinReply(refusedJSON)
        }
    }

    @MainActor
    @Test("LADYLAND_FIELD=0 退避路では接続試行を起動せず安全に停止できる")
    func disabledFieldLinkDoesNotConnect() async {
        let link = FieldLink(
            config: ClubFieldConfig(
                enabled: false,
                address: .defaultValue,
                explicitTarget: .defaultStudio
            )
        )
        link.startSupply {
            .init(stems: [:], pulse: .init(bpm: 120, playing: false, storyBeat: nil))
        }
        link.sendCue("drop", label: "Drop")
        #expect(link.connected == false)
        await link.stop()
        #expect(link.connected == false)
    }

    @MainActor
    @Test(
        "実 club-field サーバと接続し、Ladyland の slot 送出と他メンバーからの slot 受信が双方向同期する",
        .enabled(if: liveAddress != nil)
    )
    func liveBidirectionalSlaveSyncWithClubField() async throws {
        let rawAddr = try #require(Self.liveAddress)
        let address = try #require(ClubFieldAddress(rawAddr))
        let explicitTarget = Self.liveTarget.flatMap(ClubFieldTarget.init)
        let target = Self.liveAutoTarget.flatMap(ClubFieldTarget.init) ?? explicitTarget ?? .defaultStudio

        // DarkNight 役の別クライアントとして同じ Field に Join する
        let peerConn = try await UnisonClient.connect(to: address.unison, trust: .skipVerify)
        defer { Task { await peerConn.disconnect() } }
        let (peerInfo, peerConnected) = try await ClubFieldProtocol.join(
            connection: peerConn,
            target: target
        )
        #expect(peerInfo.owner == target.owner)
        #expect(peerInfo.name == target.name)

        // Ladyland 側の FieldLink を起動
        let link = FieldLink(
            config: ClubFieldConfig(
                enabled: true, address: address,
                explicitTarget: Self.liveAutoTarget == nil ? explicitTarget : nil
            )
        )
        link.startSupply {
            .init(
                stems: [.bass: .init(active: "Chicago (Acid)", level: 0.75, muted: false, peak: 0.8, voices: 1)],
                pulse: FloorBurstPulse(bpm: 128.0, playing: true, storyBeat: 2.0)
            )
        }

        // FieldLink の接続完了を待つ
        for _ in 0..<50 where !link.connected {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(link.connected == true)
        #expect(link.effectiveTarget == target)

        // Cue も発火
        link.sendCue("drop", label: "Drop")

        // DarkNight 役の Slave に Ladyland の sound.* / .pulse / .cue が自動合流するのを待つ
        for _ in 0..<50 {
            let snap = await peerConnected.slave.snapshot()
            if snap.slots["sound.bass"] != nil,
               snap.slots[".pulse"] != nil,
               snap.slots[".cue"] != nil
            {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        let peerBass = try await #require(peerConnected.slave.get("sound.bass"))
            .decodeJSON(ClubFieldSoundStemPayload.self)
        #expect(peerBass.active == "Chicago (Acid)")
        #expect(await peerConnected.slave.get("ladyland.tracks") == nil)
        let peerPulse = try await #require(peerConnected.slave.get(".pulse"))
            .decodeJSON(FloorBurstPulse.self)
        #expect(peerPulse.bpm == 128.0)
        let peerCue = try await #require(peerConnected.slave.get(".cue"))
            .decodeJSON(ClubFieldCueEvent.self)
        #expect(peerCue.kind == "drop")

        // 逆方向: DarkNight 役が vision.camera を Set すると、FieldLink.ssot にリアルタイム反映される
        _ = try await peerConnected.slave.setJSON("vision.camera", ["rig": "orbit"])
        for _ in 0..<50 where link.ssot.camera == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(link.ssot.camera?.rig == "orbit")

        await link.stop()
        #expect(link.connected == false)
        #expect(link.remoteSlots.isEmpty)
        #expect(link.effectiveTarget == target)
        await peerConnected.leave()
    }
}

// MARK: - 4 パート（BandPart）の推論と永続化

@Suite("BandPart — 4 パート推論・明示指定・SQLite / .lldata 永続化")
struct BandPartTests {
    @Test("slot 名・表示名・アクセント色は lnx FieldSoundStem と一致する")
    func matchesLnxSoundStems() {
        #expect(BandPart.allCases.map(\.slotName) == ["sound.guitar", "sound.bass", "sound.drums", "sound.kbd"])
        #expect(BandPart.allCases.map(\.title) == ["Guitar", "Bass", "Drums", "Kbd"])
        #expect(BandPart.allCases.map(\.accentHex) == ["#F59E0B", "#8B5CF6", "#EF4444", "#06B6D4"])
    }

    @Test(
        "実機 36 トラック相当の実名が期待パートに分類される",
        arguments: [
            // (customName, instrumentName, isDrumSlot, expected)
            (nil, "Salzburg (Piano)", false, BandPart.kbd),
            (nil, "Montreal (E.Piano)", false, .kbd),
            (nil, "Madrid (Bass)", false, .bass),
            (nil, "Chicago (Acid)", false, .bass),
            ("BB LEAD", "Chicago (Acid)", false, .kbd),
            (nil, "Dublin (Semi-modular)", false, .kbd),
            (nil, "Recife (Drum)", false, .drums),
            (nil, "Tokyo (E.Perc)", false, .drums),
            (nil, "Lady Sampler", false, .drums),
            (nil, LadyMultiSampler.displayName, false, .drums),
            (nil, "Abu Dhabi (Slicer)", false, .drums),
            (nil, "London", false, .drums),
            (nil, "Gladstone", false, .drums),
            (nil, "Miami (808 Sub)", false, .drums),
            (nil, "Miami", false, .bass),
            (nil, "Guitar Rig 7", false, .guitar),
            ("Lead Guitar", "Dublin (Semi-modular)", false, .guitar),
            ("Bass Guitar", nil, false, .bass),
            ("Synth Bass", nil, false, .bass),
            (nil, "Wobble Machine", false, .bass),
            (nil, "Pluck Strum", false, .guitar),
            (nil, "Organ", false, .kbd),
            (nil, "Wavetable Pad", false, .kbd),
            (nil, "Unknown Plugin", false, .kbd),
            (nil, nil, false, .kbd),
            ("Vox", "Madrid (Bass)", false, .bass),
            (nil, nil, true, .drums),
            ("Piano", "Salzburg (Piano)", true, .drums),
        ] as [(String?, String?, Bool, BandPart)]
    )
    func infersPartFromNames(custom: String?, instrument: String?, drumSlot: Bool, expected: BandPart) {
        #expect(BandPart.infer(customName: custom, instrumentName: instrument, isDrumSlot: drumSlot) == expected)
    }

    @Test("語中一致を拾わない（Sampler の amp・Dublin の sub は Guitar / Bass にならない）")
    func ignoresMidWordMatches() {
        #expect(BandPart.classify("Lady Sampler") == .drums)
        #expect(BandPart.classify("Champion") == nil)
        #expect(BandPart.classify("Dublin") == nil)
        #expect(BandPart.classify("") == nil)
        #expect(BandPart.classify("   ") == nil)
    }

    @Test("explicitPart は推論を上書きし、nil で推論へ戻る")
    @MainActor
    func explicitPartOverridesInference() {
        let slot = InstrumentSlot(index: 3)
        slot.customName = "Madrid (Bass)"
        #expect(slot.effectivePart == .bass)
        slot.explicitPart = .guitar
        #expect(slot.effectivePart == .guitar)
        slot.explicitPart = nil
        #expect(slot.effectivePart == .bass)
        #expect(InstrumentSlot(index: InstrumentRack.trackCount).effectivePart == .drums)
        // パートだけ指定した空席も保存対象になる
        let empty = InstrumentSlot(index: 9)
        #expect(empty.snapshot() == nil)
        empty.explicitPart = .drums
        #expect(empty.snapshot()?.part == .drums)
    }

    private func slot(_ index: Int, _ name: String, part: BandPart?) -> SlotSnapshot {
        var snap = SlotSnapshot(
            index: index, componentType: 1635085685, componentSubType: 100,
            componentManufacturer: 1263553842, name: name, gain: 0.8, state: nil, knobs: nil)
        snap.part = part
        return snap
    }

    @Test("SQLite: v15 までの既存 DB に v16-band-part を無損失で当て、part を保存・復元できる")
    func sqliteMigrationAndRoundTrip() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-band-part-\(UUID().uuidString)/ladyland.sqlite")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        // v15 時点の DB（実機の 36 トラック相当の席を持つ）
        do {
            let queue = try DatabaseQueue(path: url.path)
            try RackDatabase.migrator.migrate(queue, upTo: "v15-plugin-stack-and-bus")
            try queue.write { db in
                try db.execute(sql: "INSERT INTO rackState (id, trackCount, selected) VALUES (1, 64, 23)")
                for index in 0..<36 {
                    try db.execute(
                        sql: """
                            INSERT INTO slot (slotIndex, componentType, componentSubType, componentManufacturer, name, gain, customName)
                            VALUES (?, 1635085685, 100, 1263553842, ?, 0.8, ?)
                            """,
                        arguments: [index, "Track \(index + 1)", index == 23 ? "BB LEAD" : nil])
                }
            }
        }

        let migrated = try RackDatabase(path: url)
        // v18（design/22）: 旧データは archived-studio へ退避される — そこを開いて読む
        try migrated.setActiveWorkspace(RackDatabase.SeedWorkspace.archivedStudio)
        let loaded = try #require(try migrated.load())
        #expect(loaded.slots.count == 36)
        #expect(loaded.selected == 23)
        #expect(loaded.slots.allSatisfy { $0.part == nil })
        #expect(loaded.slots.first { $0.index == 23 }?.customName == "BB LEAD")

        // 明示指定を保存 → 再オープンで戻る（重い保存・軽い保存の両方）
        var snapshot = loaded
        snapshot.slots[0].part = .guitar
        snapshot.slots[1].part = .drums
        try migrated.save(snapshot, includeBlobs: true)
        snapshot.slots[2].part = .bass
        try migrated.save(snapshot, includeBlobs: false)
        let reopened = try #require(try RackDatabase(path: url).load())
        #expect(reopened.slots.first { $0.index == 0 }?.part == .guitar)
        #expect(reopened.slots.first { $0.index == 1 }?.part == .drums)
        #expect(reopened.slots.first { $0.index == 2 }?.part == .bass)
        #expect(reopened.slots.first { $0.index == 3 }?.part == nil)

        // 未知値は nil（推論へ fail-open）
        try DatabaseQueue(path: url.path).write { db in
            try db.execute(sql: "UPDATE slot SET part = 'theremin' WHERE slotIndex = 0")
        }
        #expect(try #require(try RackDatabase(path: url).load()).slots.first { $0.index == 0 }?.part == nil)
    }

    @Test(".lldata: part プロパティを往復し、欠落・未知値は nil")
    func llDataRoundTrip() throws {
        let snapshot = RackSnapshot(
            slots: [slot(0, "Guitar Rig", part: .guitar), slot(5, "Salzburg (Piano)", part: nil)], selected: 0)
        let text = LlDataSnapshot.export(snapshot, at: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(text.contains(#"part="guitar""#))
        let imported = try LlDataSnapshot.import(text)
        #expect(imported.slots.first { $0.index == 0 }?.part == .guitar)
        #expect(imported.slots.first { $0.index == 5 }?.part == nil)

        let unknown = try LlDataSnapshot.import(text.replacingOccurrences(of: #"part="guitar""#, with: #"part="theremin""#))
        #expect(unknown.slots.first { $0.index == 0 }?.part == nil)
    }
}
