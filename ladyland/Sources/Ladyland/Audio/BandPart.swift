// Action: mem_1CiCXg58D7Hu5SnMr6tEDh（Decision: mem_1CiCXQBCda1Bm4EcTt3V2a）
// バンドの 4 パート（Guitar / Bass / Drums / Kbd）— Compose の演者コンテナと club-field の
// `sound.{guitar,bass,drums,kbd}` ステムの単位。lnx `FieldSoundStem` と slot 名・表示名・アクセント色が一致する。

import Foundation

enum BandPart: String, CaseIterable, Codable, Sendable, Identifiable {
    case guitar
    case bass
    case drums
    case kbd

    var id: String { rawValue }

    /// club-field の slot 名（lnx `FieldSoundStem.slotName` と完全一致）
    var slotName: String { "sound.\(rawValue)" }

    var title: String {
        switch self {
        case .guitar: "Guitar"
        case .bass: "Bass"
        case .drums: "Drums"
        case .kbd: "Kbd"
        }
    }

    /// FIELD カードのミニメーター用の略号
    var shortTitle: String {
        switch self {
        case .guitar: "GTR"
        case .bass: "BASS"
        case .drums: "DRUM"
        case .kbd: "KBD"
        }
    }

    /// lnx `FieldSoundStem.accentHex` と同じ 4 系統
    var accentHex: String {
        switch self {
        case .guitar: "#F59E0B"
        case .bass: "#8B5CF6"
        case .drums: "#EF4444"
        case .kbd: "#06B6D4"
        }
    }

    var accentRGB: (red: Double, green: Double, blue: Double) {
        let value = Int(accentHex.dropFirst(), radix: 16) ?? 0
        return (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
    }

    // MARK: - 既存トラックの推論

    private static let drumKeywords = [
        "drum", "perc", "sampler", "multisampler", "slicer", "kit", "beat", "808", "909",
        "recife", "tokyo", "abu dhabi", "london", "gladstone",
    ]
    private static let bassKeywords = ["bass", "acid", "wobble", "303", "sub", "madrid", "miami", "chicago"]
    private static let guitarKeywords = ["guitar", "gtr", "amp", "strum", "pluck", "fret"]
    private static let kbdKeywords = [
        "piano", "keys", "organ", "clav", "pad", "lead", "synth", "fm", "wavetable", "modular", "mpe",
    ]

    /// 明示指定の無いトラックのパートを名前から推論する。
    /// - Drum 席（index 64）は常に Drums
    /// - トラック名（`customName`）に手掛かりがあればそれを優先し、無ければ音源名を見る
    /// - どちらにも手掛かりが無ければ Kbd
    static func infer(customName: String?, instrumentName: String?, isDrumSlot: Bool) -> BandPart {
        if isDrumSlot { return .drums }
        return classify(customName) ?? classify(instrumentName) ?? .kbd
    }

    /// 1 つの名前から手掛かりを探す（無ければ nil）。
    /// 優先順: Drums → `lead` 明示（Guitar 語があれば Guitar、無ければ Kbd）→ Bass → Guitar → Kbd
    static func classify(_ name: String?) -> BandPart? {
        guard let name, !name.isEmpty else { return nil }
        let tokens = tokenize(name)
        guard !tokens.isEmpty else { return nil }
        let joined = tokens.joined(separator: " ")
        func has(_ keywords: [String]) -> Bool {
            keywords.contains { keyword in
                keyword.contains(" ")
                    ? joined.contains(keyword)
                    : tokens.contains { $0.hasPrefix(keyword) }
            }
        }
        if has(drumKeywords) { return .drums }
        if has(["lead"]) { return has(guitarKeywords) ? .guitar : .kbd }
        if has(bassKeywords) { return .bass }
        if has(guitarKeywords) { return .guitar }
        if has(kbdKeywords) { return .kbd }
        return nil
    }

    /// 小文字の英数字トークン列（`"Tokyo (E.Perc)"` → `["tokyo", "e", "perc"]`）。
    /// トークン先頭一致で照合するので `"Lady Sampler"` の `amp` のような語中一致を拾わない
    private static func tokenize(_ name: String) -> [String] {
        name.lowercased()
            .split { !($0.isLetter || $0.isNumber) }
            .map(String.init)
    }
}
