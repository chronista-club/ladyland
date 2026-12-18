// Action: mem_1Ci8fp2w8X3KR1aG2bWehK (Epic: mem_1Ci8fi2Qxccmv5pxCt61hn)
// Phase 1 / Step 3: club-field 正規アドレス (#<name> / @<owner>#<name>)・Join 契約・変動駆動プランナ・実 QUIC Slave 同期テスト

import Foundation
import Testing
import UnisonClient
@testable import Ladyland

@Suite("ClubField アドレス・設定・変動駆動プランナ・Slave 同期", .serialized)
struct ClubFieldModelTests {
    private static let liveAddress = ProcessInfo.processInfo.environment["LADYLAND_TEST_CLUB_FIELD_ADDR"]
    private static let liveTarget = ProcessInfo.processInfo.environment["LADYLAND_TEST_CLUB_FIELD_TARGET"]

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

        let custom = ClubFieldConfig.resolve(environment: [
            "LADYLAND_FIELD": "1",
            "LADYLAND_FIELD_ADDR": "192.168.1.20:17879",
            "LADYLAND_FIELD_TARGET": "@anycreative#anycreative-hq",
        ])
        #expect(custom.enabled == true)
        #expect(custom.address == ClubFieldAddress(host: "192.168.1.20", port: 17879))
        #expect(custom.target == ClubFieldTarget(owner: "anycreative", name: "anycreative-hq"))

        let disabled = ClubFieldConfig.resolve(environment: ["LADYLAND_FIELD": "0"])
        #expect(disabled.enabled == false)
    }

    @Test("変動駆動プランナは無変化や微小ノイズでは再送せず、有意な変化と Cue だけを送出する")
    func outboundPlannerCoalescesUnchangedSlots() {
        var planner = ClubFieldOutboundPlanner()
        let baseTracks = [
            FieldEntity(id: 1, name: "Montreal", color: "#E5343E", selected: true, level: 0.200)
        ]
        let basePulse = FloorBurstPulse(bpm: 124.0, playing: true, storyBeat: 4.0)
        let baseEnergy = FloorBurstEnergy(
            rms: 0.15,
            peak: 0.20,
            selectedTrack: 1,
            activeTracks: [.init(track: 1, name: "Montreal", level: 0.20, color: "#E5343E")]
        )

        // 初回は全対象 slot が出る
        let first = planner.plan(tracks: baseTracks, pulse: basePulse, energy: baseEnergy)
        #expect(first.map(\.slot) == ["ladyland.tracks", ".pulse", ".energy"])

        // 完全同一および量子化閾値未満（0.002 差）のレベル揺れでは何も送らない
        let jitterTracks = [
            FieldEntity(id: 1, name: "Montreal", color: "#E5343E", selected: true, level: 0.202)
        ]
        #expect(planner.plan(tracks: jitterTracks, pulse: basePulse, energy: baseEnergy).isEmpty)

        // レベルが有意に跳ねたときは ladyland.tracks だけ出る（.pulse / .energy は再送しない）
        let hitTracks = [
            FieldEntity(id: 1, name: "Montreal", color: "#E5343E", selected: true, level: 0.650)
        ]
        let third = planner.plan(tracks: hitTracks, pulse: basePulse, energy: baseEnergy)
        #expect(third.map(\.slot) == ["ladyland.tracks"])

        // Cue は連番付きで即時送出され、同じ Cue を勝手に再送しない
        let cueItem = planner.planCue(kind: "drop", label: "Drop")
        #expect(cueItem.slot == ".cue")
        #expect(planner.plan(tracks: hitTracks, pulse: basePulse, energy: baseEnergy).isEmpty)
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
                target: .defaultStudio
            )
        )
        link.startSupply {
            .init(
                tracks: [FieldEntity(id: 1, name: "T1", color: nil, selected: true, level: 0)],
                pulse: .init(bpm: 120, playing: false, storyBeat: nil),
                energy: nil
            )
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
        let target = Self.liveTarget.flatMap(ClubFieldTarget.init) ?? .defaultStudio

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
            config: ClubFieldConfig(enabled: true, address: address, target: target)
        )
        link.startSupply {
            .init(
                tracks: [
                    FieldEntity(id: 1, name: "Chicago", color: "#E5343E", selected: true, level: 0.75)
                ],
                pulse: FloorBurstPulse(bpm: 128.0, playing: true, storyBeat: 2.0),
                energy: FloorBurstEnergy(
                    rms: 0.4,
                    peak: 0.75,
                    selectedTrack: 1,
                    activeTracks: [.init(track: 1, name: "Chicago", level: 0.75, color: "#E5343E")]
                )
            )
        }

        // FieldLink の接続完了を待つ
        for _ in 0..<50 where !link.connected {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(link.connected == true)

        // Cue も発火
        link.sendCue("drop", label: "Drop")

        // DarkNight 役の Slave に Ladyland の tracks / .pulse / .energy / .cue が自動合流するのを待つ
        for _ in 0..<50 {
            let snap = await peerConnected.slave.snapshot()
            if snap.slots["ladyland.tracks"] != nil,
               snap.slots[".pulse"] != nil,
               snap.slots[".energy"] != nil,
               snap.slots[".cue"] != nil
            {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        let peerTracks = try await #require(peerConnected.slave.get("ladyland.tracks"))
            .decodeJSON([FieldEntity].self)
        #expect(peerTracks.first?.name == "Chicago")
        let peerPulse = try await #require(peerConnected.slave.get(".pulse"))
            .decodeJSON(FloorBurstPulse.self)
        #expect(peerPulse.bpm == 128.0)
        let peerCue = try await #require(peerConnected.slave.get(".cue"))
            .decodeJSON(ClubFieldCueEvent.self)
        #expect(peerCue.kind == "drop")

        // 逆方向: DarkNight 役が camera slot を Set すると、FieldLink.remoteSlots にリアルタイム反映される
        _ = try await peerConnected.slave.setJSON("camera", "bunker-wide")
        for _ in 0..<50 where link.remoteSlots["camera"] == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        let camera = try #require(link.remoteSlots["camera"]).decodeJSON(String.self)
        #expect(camera == "bunker-wide")

        await link.stop()
        #expect(link.connected == false)
        #expect(link.remoteSlots.isEmpty)
        await peerConnected.leave()
    }
}
