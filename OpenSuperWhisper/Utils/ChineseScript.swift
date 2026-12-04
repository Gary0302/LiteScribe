import Foundation

enum TranscriptionDefaults {
    /// Used when the user leaves the initial prompt empty and the language is
    /// Chinese or auto. Tested on mixed Mandarin/English lectures: keeps the
    /// English parts in English and steers output to Traditional characters.
    /// It must stay short (carried across 30-second windows only up to ~111
    /// tokens) — re-test before changing the wording.
    static let chineseEnglishPrompt = "以下是台灣大學課堂的錄音。Okay, let's get started. 好，我們今天來看這個 function 的 input 跟 output。"
}

/// Which Chinese script transcriptions are written in. Whisper's Mandarin
/// output is mostly Simplified, so Traditional readers need a conversion step.
enum ChineseScript: String, CaseIterable, Identifiable {
    case traditional
    case simplified
    case original

    var id: String { rawValue }

    var label: String {
        switch self {
        case .traditional: return String(localized: "繁體中文 (Traditional)")
        case .simplified: return String(localized: "简体中文 (Simplified)")
        case .original: return String(localized: "Keep as transcribed")
        }
    }

    static var current: ChineseScript {
        ChineseScript(rawValue: AppPreferences.shared.chineseScript) ?? .traditional
    }

    /// Only Chinese and auto-detect can produce Chinese text; leaving other
    /// languages untouched keeps Japanese kanji from being rewritten.
    static func applies(toLanguage language: String) -> Bool {
        language == "zh" || language == "auto"
    }

    /// Converts the Han characters in `text`; Latin text, digits and
    /// punctuation pass through unchanged.
    func convert(_ text: String) -> String {
        guard self != .original, Self.containsHan(text), !Self.containsKana(text) else { return text }
        let transform = StringTransform(self == .traditional ? "Hans-Hant" : "Hant-Hans")
        return text.applyingTransform(transform, reverse: false) ?? text
    }

    private static func containsHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.isIdeographic }
    }

    /// Hiragana or Katakana means Japanese, whose kanji must not be converted.
    private static func containsKana(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) }
    }
}
