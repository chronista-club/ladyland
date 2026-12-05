import AppKit
import Combine
import SwiftUI

enum AppLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case en, ja, de

    var id: String { rawValue }
    var displayName: String { text("English", "日本語", "Deutsch") }
    var locale: Locale { Locale(identifier: rawValue) }

    /// Every call supplies English, Japanese and German in that order.
    func text(_ en: String, _ ja: String, _ de: String) -> String {
        switch self {
        case .en: en
        case .ja: ja
        case .de: de
        }
    }

    func floorBurstStatus(enabled: Bool, connected: Bool) -> String {
        if connected { return "● FloorBurst: LIVE" }
        if !enabled { return text("FloorBurst: OFF", "FloorBurst: OFF", "FloorBurst: AUS") }
        return text("FloorBurst: Standby", "FloorBurst: 待機", "FloorBurst: Bereit")
    }
}

/// Translated copy retained in state until a view resolves it for the current language.
struct AppCopy {
    let en: String
    let ja: String
    let de: String

    init(_ en: String, _ ja: String, _ de: String) {
        self.en = en
        self.ja = ja
        self.de = de
    }

    func resolve(in language: AppLanguage) -> String { language.text(en, ja, de) }
}

@MainActor
final class LanguageStore: ObservableObject {
    static let shared = LanguageStore()
    @Published var language: AppLanguage = .en

    func bindTitle(of window: NSWindow, _ title: @escaping (AppLanguage) -> String) -> AnyCancellable {
        $language.removeDuplicates().sink { [weak window] language in
            window?.title = title(language)
        }
    }
}

private struct AppLanguageKey: EnvironmentKey {
    static let defaultValue: AppLanguage = .en
}

extension EnvironmentValues {
    var appLanguage: AppLanguage {
        get { self[AppLanguageKey.self] }
        set { self[AppLanguageKey.self] = newValue }
    }
}
