import Foundation
class LanguageUtil {

    static let availableLanguages = [
        "auto", "en", "zh", "de", "es", "ru", "ko", "fr", "ja", "pt", "tr", "pl", "ca", "nl", "ar",
        "he", "sv", "it", "id", "hi", "fi",
    ]

    static let parakeetV2Languages = ["en"]

    static let parakeetV3Languages = [
        "en", "de", "es", "ru", "fr", "pt", "pl", "nl", "sv", "it", "fi",
        "bg", "hr", "cs", "da", "el", "et", "hu", "lv", "lt", "mt", "ro", "sk", "sl", "uk",
    ]

    static let languageNames = [
        "auto": String(localized: "Auto-detect (recommended)"),
        "en": String(localized: "English"),
        "zh": String(localized: "Chinese"),
        "de": String(localized: "German"),
        "es": String(localized: "Spanish"),
        "ru": String(localized: "Russian"),
        "ko": String(localized: "Korean"),
        "fr": String(localized: "French"),
        "ja": String(localized: "Japanese"),
        "pt": String(localized: "Portuguese"),
        "tr": String(localized: "Turkish"),
        "pl": String(localized: "Polish"),
        "ca": String(localized: "Catalan"),
        "nl": String(localized: "Dutch"),
        "ar": String(localized: "Arabic"),
        "he": String(localized: "Hebrew"),
        "sv": String(localized: "Swedish"),
        "it": String(localized: "Italian"),
        "id": String(localized: "Indonesian"),
        "hi": String(localized: "Hindi"),
        "fi": String(localized: "Finnish"),
        "bg": String(localized: "Bulgarian"),
        "hr": String(localized: "Croatian"),
        "cs": String(localized: "Czech"),
        "da": String(localized: "Danish"),
        "el": String(localized: "Greek"),
        "et": String(localized: "Estonian"),
        "hu": String(localized: "Hungarian"),
        "lv": String(localized: "Latvian"),
        "lt": String(localized: "Lithuanian"),
        "mt": String(localized: "Maltese"),
        "ro": String(localized: "Romanian"),
        "sk": String(localized: "Slovak"),
        "sl": String(localized: "Slovenian"),
        "uk": String(localized: "Ukrainian"),
    ]

    static func supportedLanguages(engine: String, fluidAudioModelVersion: String) -> [String] {
        guard engine == "fluidaudio" else { return availableLanguages }
        return fluidAudioModelVersion == "v2" ? parakeetV2Languages : parakeetV3Languages
    }

    static func fallbackLanguage(engine: String) -> String {
        engine == "fluidaudio" ? "en" : "auto"
    }

    static func getSystemLanguage() -> String {
        if let preferredLanguage = Locale.preferredLanguages.first {
            let preferredLanguage = preferredLanguage.prefix(2).lowercased()
            return availableLanguages.contains(preferredLanguage) ? preferredLanguage : "en"
        } else {
            return "eng"
        }
    }
}
