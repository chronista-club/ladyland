// Task: mem_1ChjAWZYuXAyMoBHapnLpL
import Foundation
import Testing
@testable import Ladyland

struct LocalizationTests {
    @MainActor
    @Test func legacyWindowPreferencesDefaultToEnglish() throws {
        let (directory, url) = try temporaryWindowStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"mode":"windowed","assignSidebarWidth":412}"#.utf8).write(to: url)

        let store = LanguageStore()
        let placement = WindowPlacementController(storeURL: url, languageStore: store)
        #expect(placement.language == .en)
        #expect(store.language == .en)
        #expect(placement.mode == .windowed)
        #expect(placement.assignSidebarWidth == 412)
        #expect(WindowStore.load(from: url)?.language == nil)
    }

    @MainActor
    @Test(arguments: AppLanguage.allCases)
    func persistsAndRestoresLanguage(language: AppLanguage) throws {
        let (directory, url) = try temporaryWindowStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        let store = LanguageStore()
        let placement = WindowPlacementController(storeURL: url, languageStore: store)
        store.language = language
        #expect(placement.language == language)
        #expect(WindowStore.load(from: url)?.language == language)

        let restoredStore = LanguageStore()
        let restored = WindowPlacementController(storeURL: url, languageStore: restoredStore)
        #expect(restored.language == language)
        #expect(restoredStore.language == language)

        let next: AppLanguage = language == .ja ? .de : .ja
        restored.language = next
        #expect(restoredStore.language == next)
        #expect(WindowStore.load(from: url)?.language == next)
    }

    @Test(arguments: AppLanguage.allCases)
    func representativeLabels(language: AppLanguage) {
        let hud = WorkspaceHUD(latchEngaged: true, latchSustaining: 4)
        switch language {
        case .en:
            #expect(hud.latchText(in: language) == "Holding 4 notes")
            #expect(language.floorBurstStatus(enabled: true, connected: false) == "FloorBurst: Standby")
            #expect(SettingsTab.appearance.title(in: language) == "Appearance")
        case .ja:
            #expect(hud.latchText(in: language) == "キープ中 4 音")
            #expect(language.floorBurstStatus(enabled: true, connected: false) == "FloorBurst: 待機")
            #expect(SettingsTab.appearance.title(in: language) == "外観")
        case .de:
            #expect(hud.latchText(in: language) == "Hält 4 Noten")
            #expect(language.floorBurstStatus(enabled: true, connected: false) == "FloorBurst: Bereit")
            #expect(SettingsTab.appearance.title(in: language) == "Darstellung")
        }
    }

    private func temporaryWindowStore() throws -> (URL, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, directory.appendingPathComponent("window.json"))
    }
}
