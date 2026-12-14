import Foundation

@propertyWrapper
struct UserDefault<T> {
    let key: String
    let defaultValue: T
    
    var wrappedValue: T {
        get { UserDefaults.standard.object(forKey: key) as? T ?? defaultValue }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

@propertyWrapper
struct OptionalUserDefault<T> {
    let key: String
    
    var wrappedValue: T? {
        get { UserDefaults.standard.object(forKey: key) as? T }
        set { UserDefaults.standard.set(newValue, forKey: key) }
    }
}

final class AppPreferences {
    static let shared = AppPreferences()
    private init() {
        migrateOldPreferences()
    }
    
    private func migrateOldPreferences() {
        if let oldPath = UserDefaults.standard.string(forKey: "selectedModelPath"),
           UserDefaults.standard.string(forKey: "selectedWhisperModelPath") == nil {
            UserDefaults.standard.set(oldPath, forKey: "selectedWhisperModelPath")
        }
    }
    
    // Engine settings
    @UserDefault(key: "selectedEngine", defaultValue: "whisper")
    var selectedEngine: String
    
    // Model settings
    var selectedModelPath: String? {
        get {
            if selectedEngine == "whisper" {
                return selectedWhisperModelPath
            }
            return nil
        }
        set {
            if selectedEngine == "whisper" {
                selectedWhisperModelPath = newValue
            }
        }
    }
    
    @OptionalUserDefault(key: "selectedWhisperModelPath")
    var selectedWhisperModelPath: String?
    
    @UserDefault(key: "fluidAudioModelVersion", defaultValue: "v3")
    var fluidAudioModelVersion: String
    
    @UserDefault(key: "qwen3Variant", defaultValue: "f32")
    var qwen3Variant: String
    
    // LiteScribe: Chinese decodes mixed Chinese/English lectures best and keeps
    // English-only audio word-for-word (measured with timestamp decoding).
    @UserDefault(key: "whisperLanguage", defaultValue: "auto")
    var whisperLanguage: String
    
    // Transcription settings
    @UserDefault(key: "suppressBlankAudio", defaultValue: true)
    var suppressBlankAudio: Bool
    
    @UserDefault(key: "showTimestamps", defaultValue: false)
    var showTimestamps: Bool
    
    @UserDefault(key: "temperature", defaultValue: 0.0)
    var temperature: Double
    
    @UserDefault(key: "noSpeechThreshold", defaultValue: 0.6)
    var noSpeechThreshold: Double
    
    @UserDefault(key: "initialPrompt", defaultValue: "")
    var initialPrompt: String
    
    @UserDefault(key: "useBeamSearch", defaultValue: false)
    var useBeamSearch: Bool
    
    @UserDefault(key: "beamSize", defaultValue: 5)
    var beamSize: Int
    
    @UserDefault(key: "debugMode", defaultValue: false)
    var debugMode: Bool
    
    @UserDefault(key: "playSoundOnRecordStart", defaultValue: false)
    var playSoundOnRecordStart: Bool
    
    @UserDefault(key: "hasCompletedOnboarding", defaultValue: false)
    var hasCompletedOnboarding: Bool
    
    @UserDefault(key: "useAsianAutocorrect", defaultValue: true)
    var useAsianAutocorrect: Bool
    
    @OptionalUserDefault(key: "selectedMicrophoneData")
    var selectedMicrophoneData: Data?
    
    @UserDefault(key: "modifierOnlyHotkey", defaultValue: "none")
    var modifierOnlyHotkey: String
    
    /// Last non-none modifier key, used to restore the user's choice
    /// when switching back to Single Modifier Key mode.
    @UserDefault(key: "lastModifierOnlyHotkey", defaultValue: "leftCommand")
    var lastModifierOnlyHotkey: String
    
    @UserDefault(key: "mouseButtonHotkey", defaultValue: "none")
    var mouseButtonHotkey: String


    // LiteScribe: notes-first defaults — a click starts a long recording and a
    // second click stops it (hold-to-record suits short dictation only).
    @UserDefault(key: "holdToRecord", defaultValue: false)
    var holdToRecord: Bool
    
    @UserDefault(key: "addSpaceAfterSentence", defaultValue: true)
    var addSpaceAfterSentence: Bool

    // Clipboard settings
    @UserDefault(key: "autoCopyToClipboard", defaultValue: false)
    var autoCopyToClipboard: Bool

    @UserDefault(key: "autoPasteTranscription", defaultValue: false)
    var autoPasteTranscription: Bool

    @UserDefault(key: "escCancelWithoutConfirmation", defaultValue: false)
    var escCancelWithoutConfirmation: Bool

    @UserDefault(key: "startHiddenInMenuBar", defaultValue: false)
    var startHiddenInMenuBar: Bool

    @UserDefault(key: "autoDeleteRecordingsEnabled", defaultValue: false)
    var autoDeleteRecordingsEnabled: Bool

    @UserDefault(key: "autoDeleteRecordingsAfterDays", defaultValue: 30)
    var autoDeleteRecordingsAfterDays: Int

    // MARK: LiteScribe notes

    /// Save every finished transcription as a Markdown note.
    @UserDefault(key: "saveNotesEnabled", defaultValue: true)
    var saveNotesEnabled: Bool

    /// "light" (default: white pages), "dark" or "system".
    @UserDefault(key: "appearance", defaultValue: "light")
    var appearance: String

    /// Pop up the mini recorder whenever a recording starts.
    @UserDefault(key: "showMiniRecorderWhileRecording", defaultValue: true)
    var showMiniRecorderWhileRecording: Bool

    /// The waveform glides and the recording dot pulses. Off: the bars move
    /// one at a time and the dot stays lit, which lets the display rest.
    @UserDefault(key: "smoothRecordingAnimation", defaultValue: true)
    var smoothRecordingAnimation: Bool

    /// Folder for Markdown notes; nil means ~/Documents/LiteScribe.
    @OptionalUserDefault(key: "notesFolderPath")
    var notesFolderPath: String?

    /// How Chinese text is written: "traditional", "simplified" or "original".
    @UserDefault(key: "chineseScript", defaultValue: ChineseScript.traditional.rawValue)
    var chineseScript: String

    // MARK: Live transcription (1.2.0)

    /// Show the words while recording (a preview; the saved transcript still
    /// comes from the speech model after the recording stops). Off by default:
    /// it costs a few percent of CPU for as long as the recording runs.
    @UserDefault(key: "liveTranscription", defaultValue: false)
    var liveTranscription: Bool

    /// Translate each finished sentence of the live preview.
    @UserDefault(key: "liveTranslation", defaultValue: true)
    var liveTranslation: Bool

    /// "auto" (Chinese sentences into English, others into Traditional
    /// Chinese) or a language id from `TranslationLanguages`.
    @UserDefault(key: "liveTranslationTarget", defaultValue: "auto")
    var liveTranslationTarget: String
}
