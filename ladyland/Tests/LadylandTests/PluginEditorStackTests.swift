// mem_1ChzJnkEHuTGzbit227pHK — Step 1: PluginEditorWindows の UUID 個体管理と FocusPane スタック切替テスト
import AppKit
import AVFoundation
import Testing
@testable import Ladyland

@Suite("PluginEditorWindows UUID 管理 & スタック内 FocusPane 切替", .serialized)
@MainActor
struct PluginEditorStackTests {
    init() {
        TestInstrumentAU.register()
        TestAudioFXAU.register()
        TestMIDIFXAU.register()
    }

    private func waitUntilViewReady(
        _ editors: PluginEditorWindows,
        for node: PluginNode
    ) async throws -> NSView {
        if let v = editors.borrowFocusPaneView(for: node) { return v }
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(20))
            if let v = editors.borrowFocusPaneView(for: node) { return v }
        }
        return try #require(editors.borrowFocusPaneView(for: node))
    }

    @Test("同一 Track 内の音源と Audio FX が独立した VC を持ち、FocusPane 切替・別窓同時表示・順序入替後も VC を失わない")
    func multiNodeViewCustodyAndSimultaneousWindow() async throws {
        let rack = InstrumentRack()
        let tone = try await TestInstrumentAU.component(in: rack)
        let slot = rack.slots[0]
        try await rack.load(tone, into: slot)
        let fxA = try await rack.insertAudioFX(TestAudioFXAU.gainComponent, into: slot)
        let fxB = try await rack.insertAudioFX(TestAudioFXAU.clampComponent, into: slot)

        let instNode = try #require(slot.instrumentNode)
        let editors = PluginEditorWindows()
        defer {
            for n in slot.allNodes { editors.close(for: n.id) }
        }

        // 1) まず音源を FocusPane で借りる
        let instView = try await waitUntilViewReady(editors, for: instNode)

        // 2) FocusPane を fxA に切り替える（音源を返却し fxA を借りる）
        editors.reclaimFocusPaneView(instNode.id)
        let fxAView = try await waitUntilViewReady(editors, for: fxA)
        #expect(instView !== fxAView)

        // 3) fxA を別ウィンドウで開きつつ、FocusPane には音源を同時に映せる
        editors.open(for: fxA)
        #expect(editors.isOpenOnScreen(fxA.id) == true)
        let instViewAgain = try #require(editors.borrowFocusPaneView(for: instNode))
        #expect(instViewAgain === instView, "1回限りの VC が再要求なしでそのまま借り直せること")

        // 4) Audio FX の順序を入れ替え・Track をスワップしても UUID 紐付けの VC と別窓は維持される
        rack.moveAudioFX(in: slot, from: 1, to: 0)
        rack.swapSlots(0, 1)
        #expect(editors.isOpenOnScreen(fxA.id) == true)

        // 5) fxA だけ閉じても音源と fxB は無傷
        editors.close(for: fxA.id)
        #expect(editors.isOpenOnScreen(fxA.id) == false)
        let fxBView = try await waitUntilViewReady(editors, for: fxB)
        #expect(fxBView !== instView)
        for n in rack.slots[1].allNodes { editors.close(for: n.id) }
    }
}
