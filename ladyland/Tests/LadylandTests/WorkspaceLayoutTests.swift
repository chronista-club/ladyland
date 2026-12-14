// mem_1ChUnGHxJNU9XAJdmdySnR / mem_1Ci285K7dtwxvvjPUQrbcq
import AppKit
import Foundation
import Testing

@testable import Ladyland

@Suite("中央 5動詞ワークスペースと Inspector")
struct WorkspaceLayoutTests {
    @Test(
        "window.json は 5動詞ワークスペースの選択を保持し、旧名も後方互換で読み替える",
        arguments: [
            ("compose", WorkspaceTab.compose),
            ("play", WorkspaceTab.play),
            ("mix", WorkspaceTab.mix),
            ("edit", WorkspaceTab.edit),
            ("produce", WorkspaceTab.produce),
            ("mixer", WorkspaceTab.mix),
            ("story", WorkspaceTab.edit),
            ("studio", WorkspaceTab.compose),
        ]
    )
    func workspaceSelectionSurvivesRoundTrip(raw: String, expected: WorkspaceTab) throws {
        let json = Data("""
            {"mode":"windowed","assignTab":"lpd8","drumPaneExpanded":true,"workspaceTab":"\(raw)"}
            """.utf8)
        let prefs = try JSONDecoder().decode(WindowPreferences.self, from: json)
        #expect(prefs.workspaceTab == expected)

        let encoded = try JSONEncoder().encode(prefs)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["workspaceTab"] as? String == expected.rawValue)
        #expect(prefs.assignTab == .lpd8)
        #expect(prefs.drumPaneExpanded == true)
    }

    @MainActor
    @Test("未設定時はロック無しの Compose で開き、5動詞タブの変更を次回起動へ引き継ぐ")
    func controllerRestoresWorkspace() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-workspace-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("window.json")
        try Data(#"{"mode":"windowed","assignTab":"jack","drumPaneExpanded":true}"#.utf8)
            .write(to: url)

        let controller = WindowPlacementController(storeURL: url)
        #expect(controller.workspaceTab == .compose)
        #expect(controller.assignTab == .jack)
        #expect(controller.drumPaneExpanded)
        controller.workspaceTab = .produce

        let restored = WindowPlacementController(storeURL: url)
        #expect(restored.workspaceTab == .produce)
        #expect(restored.assignTab == .jack)
        #expect(restored.drumPaneExpanded)
    }

    @MainActor
    @Test("左レール 5動詞タブには別々の有効な SF Symbol と対応するポップアウト・3言語ラベルがある")
    func workspacePresentation() {
        let tabs = WorkspaceTab.allCases
        #expect(tabs.map(\.title) == ["Compose", "Play", "Mix", "Edit", "Produce"])
        #expect(tabs.map(\.paneID) == [nil, nil, .xtouch, .story, nil])
        #expect(Set(tabs.map(\.icon)).count == tabs.count)
        for tab in tabs {
            #expect(NSImage(systemSymbolName: tab.icon, accessibilityDescription: nil) != nil)
            #expect(!tab.localizedTitle(in: .en).isEmpty)
            #expect(!tab.localizedTitle(in: .ja).isEmpty)
            #expect(!tab.localizedTitle(in: .de).isEmpty)
            #expect(!tab.localizedTooltip(in: .en).isEmpty)
            #expect(!tab.localizedTooltip(in: .ja).isEmpty)
            #expect(!tab.localizedTooltip(in: .de).isEmpty)
        }
    }

    @Test("Inspector は Track と 3 機材だけを表示し、旧設定の中央面は Track へ戻す")
    func inspectorSurface() {
        #expect(SurfaceTab.gearTabs == [.roto, .keystage, .lpd8])
        for tab in [.track] + SurfaceTab.gearTabs {
            #expect(tab.inspectorTab == tab)
        }
        for tab in [SurfaceTab.mixer, .xtouch, .jack] {
            #expect(tab.inspectorTab == .track)
        }
    }

    // mem_1ChiPVMuekqJvenvAN1NfM
    @Test("上部 8 ノブ帯を廃止しても BPM・トランスポート・キープバッジがタブヘッダに導出される")
    func workspaceHeaderHUD() {
        let idle = WorkspaceHUD()
        #expect(idle.bpmText == nil)
        #expect(idle.transportText == nil)
        #expect(idle.latchText == nil)

        let active = WorkspaceHUD(
            clockBPM: 124.26,
            tempoSyncEnabled: false,
            transport: TransportReadout.make(positionSeconds: 2.0, bpm: 120.0, recordArmed: true),
            latchEngaged: true,
            latchSustaining: 4
        )
        #expect(active.bpmText == "124.3")
        #expect(active.transportText == "2.1")
        #expect(active.latchText == "キープ中 4 音")

        let latchZero = WorkspaceHUD(latchEngaged: true, latchSustaining: 0)
        #expect(latchZero.latchText == "キープ中")
    }
}
