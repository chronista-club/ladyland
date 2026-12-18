// Action: mem_1Ci8fp2w8X3KR1aG2bWehK (Epic: mem_1Ci8fi2Qxccmv5pxCt61hn)
// Phase 1 / Step 3: club-field 正規アドレス (#<name> / @<owner>#<name>) と変動駆動差分プランナの単体テスト

import Foundation
import Testing
@testable import Ladyland

@Suite("ClubField アドレス・設定・変動駆動プランナ")
struct ClubFieldModelTests {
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

        // 初回は全対象 slot が出る
        let first = planner.plan(tracks: baseTracks, pulse: basePulse)
        #expect(first.map(\.slot) == ["ladyland.tracks", ".pulse"])

        // 完全同一および量子化閾値未満（0.002 差）のレベル揺れでは何も送らない
        let jitterTracks = [
            FieldEntity(id: 1, name: "Montreal", color: "#E5343E", selected: true, level: 0.202)
        ]
        #expect(planner.plan(tracks: jitterTracks, pulse: basePulse).isEmpty)

        // レベルが有意に跳ねたときは ladyland.tracks だけ出る（.pulse は再送しない）
        let hitTracks = [
            FieldEntity(id: 1, name: "Montreal", color: "#E5343E", selected: true, level: 0.650)
        ]
        let third = planner.plan(tracks: hitTracks, pulse: basePulse)
        #expect(third.map(\.slot) == ["ladyland.tracks"])

        // Cue は連番付きで即時送出され、同じ Cue を勝手に再送しない
        let cueItem = planner.planCue(kind: "drop", label: "Drop")
        #expect(cueItem.slot == ".cue")
        #expect(planner.plan(tracks: hitTracks, pulse: basePulse).isEmpty)
    }
}
