// mem_1Ci285Y9U8acNWe52b7PFF — 設定 > 外観「キーボードショートカットを表示する」トグル & 地側 ShortcutHint 永続化・導出テスト
import Foundation
import Testing
@testable import Ladyland

@Suite("キーボードショートカット表示設定 & 地側 ShortcutHint")
struct ShortcutHintTests {
    @Test("ShortcutHintModel.activeBankDigitKey: アクティブ 8 トラックバンク (bankStart ..< bankStart + 8) のみ 1〜8 を返す")
    func activeBankDigitKeyDerivation() {
        // Bank 1 (0..<8)
        #expect(ShortcutHintModel.activeBankDigitKey(slotIndex: 0, bankStart: 0) == "1")
        #expect(ShortcutHintModel.activeBankDigitKey(slotIndex: 7, bankStart: 0) == "8")
        #expect(ShortcutHintModel.activeBankDigitKey(slotIndex: 8, bankStart: 0) == nil)

        // Bank 2 (8..<16)
        #expect(ShortcutHintModel.activeBankDigitKey(slotIndex: 7, bankStart: 8) == nil)
        #expect(ShortcutHintModel.activeBankDigitKey(slotIndex: 8, bankStart: 8) == "1")
        #expect(ShortcutHintModel.activeBankDigitKey(slotIndex: 15, bankStart: 8) == "8")
        #expect(ShortcutHintModel.activeBankDigitKey(slotIndex: 16, bankStart: 8) == nil)
    }

    @MainActor
    @Test("WindowPlacementController & ShortcutDisplayStore: 未保存時は既定 ON (true)、ON/OFF 切替が window.kdl に即時保存・復元される")
    func showKeyboardShortcutsPersistenceAndSync() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-shortcut-hints-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let kdlURL = directory.appendingPathComponent("window.kdl")

        let store = ShortcutDisplayStore()
        let controller = WindowPlacementController(
            storeURL: kdlURL,
            shortcutDisplayStore: store
        )
        // 初回未保存時は既定 ON (true)
        #expect(controller.showKeyboardShortcuts == true)
        #expect(store.showKeyboardShortcuts == true)

        // 設定 > 外観 トグル相当で OFF にすると window.kdl に show-keyboard-shortcuts=#false が保存される
        store.showKeyboardShortcuts = false
        #expect(controller.showKeyboardShortcuts == false)
        let savedFalseKDL = try String(contentsOf: kdlURL, encoding: .utf8)
        #expect(savedFalseKDL.contains("show-keyboard-shortcuts=#false"))

        // 再起動復元で OFF が引き継がれる
        let reloadedStore = ShortcutDisplayStore()
        let reloaded = WindowPlacementController(
            storeURL: kdlURL,
            shortcutDisplayStore: reloadedStore
        )
        #expect(reloaded.showKeyboardShortcuts == false)
        #expect(reloadedStore.showKeyboardShortcuts == false)

        // 再度 ON に戻して保存・復元できる
        reloaded.showKeyboardShortcuts = true
        #expect(reloadedStore.showKeyboardShortcuts == true)
        let savedTrueKDL = try String(contentsOf: kdlURL, encoding: .utf8)
        #expect(savedTrueKDL.contains("show-keyboard-shortcuts=#true"))

        let secondReload = WindowPlacementController(storeURL: kdlURL)
        #expect(secondReload.showKeyboardShortcuts == true)
    }

    @MainActor
    @Test("旧 window.json（showKeyboardShortcuts 未定義）からの移行時も既定 ON (true) で開く")
    func legacyWindowJSONDefaultsShortcutHintsToTrue() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-shortcut-legacy-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let legacyJSON = directory.appendingPathComponent("window.json")
        let kdlURL = directory.appendingPathComponent("window.kdl")
        try Data(#"{"mode":"windowed"}"#.utf8).write(to: legacyJSON)

        let store = ShortcutDisplayStore()
        store.showKeyboardShortcuts = false // 起動前が false でも復元値 (既定 true) で同期初期化されること
        let controller = WindowPlacementController(
            storeURL: kdlURL,
            shortcutDisplayStore: store
        )
        #expect(controller.showKeyboardShortcuts == true)
        #expect(store.showKeyboardShortcuts == true)
    }
}

@Suite("エディタモードの Esc")
struct EditorModeEscapeTests {
    @MainActor
    @Test("エディタモード中の Esc はエディタモードを閉じて true を返し、そうでなければ何もせず false を返す")
    func escapeClosesEditorModeOnlyWhenOpen() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ladyland-editor-esc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let appState = AppState(supportDirectory: directory)

        #expect(appState.closeEditorModeOnEscape() == false)
        #expect(appState.editorModeOn == false)

        appState.editorModeOn = true
        #expect(appState.closeEditorModeOnEscape() == true)
        #expect(appState.editorModeOn == false)
    }
}
