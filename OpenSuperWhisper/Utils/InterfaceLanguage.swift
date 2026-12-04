import AppKit
import Foundation

/// The language of LiteScribe's own interface (menus, settings, alerts), as
/// opposed to the transcription language. Without a choice the app follows
/// macOS: the first language in System Settings → General → Language & Region
/// that the app is localized in. A choice is stored as this app's
/// `AppleLanguages` and takes effect after a relaunch.
enum InterfaceLanguage: String, CaseIterable, Identifiable {
    case english = "en"
    case traditionalChinese = "zh-Hant"

    var id: String { rawValue }

    /// Each language is named in itself, so it reads the same in both interfaces.
    var displayName: String {
        switch self {
        case .english: return "English"
        case .traditionalChinese: return "繁體中文"
        }
    }

    private static let preferenceKey = "AppleLanguages"

    /// A choice made in this session that applies after the next launch.
    private static var pendingChoice: InterfaceLanguage?

    /// The language the interface was loaded in.
    static var loaded: InterfaceLanguage {
        language(for: Bundle.main.preferredLocalizations.first)
    }

    /// The language shown now, or after a relaunch if it was just changed.
    static var current: InterfaceLanguage {
        pendingChoice ?? loaded
    }

    /// What macOS would pick for this app from the system-wide preferred languages.
    static var systemDefault: InterfaceLanguage {
        let systemLanguages = CFPreferencesCopyValue(
            preferenceKey as CFString,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? [String] ?? []
        let resolved = Bundle.preferredLocalizations(
            from: Bundle.main.localizations,
            forPreferences: systemLanguages
        ).first
        return language(for: resolved)
    }

    private static func language(for localization: String?) -> InterfaceLanguage {
        localization?.hasPrefix("zh") == true ? .traditionalChinese : .english
    }

    /// Saves the choice and offers to relaunch. Choosing the language macOS
    /// would pick anyway removes the override, so the app keeps following the system.
    @MainActor
    static func choose(_ language: InterfaceLanguage) {
        guard language != current else { return }
        if language == systemDefault {
            UserDefaults.standard.removeObject(forKey: preferenceKey)
        } else {
            UserDefaults.standard.set([language.rawValue], forKey: preferenceKey)
        }
        if language == loaded {
            pendingChoice = nil
            return
        }
        pendingChoice = language
        // Asked once the menu / SwiftUI update that made the change is done.
        // A run-loop block rather than DispatchQueue.main.async: inside a main
        // queue block the modal alert and the quit below could not run the
        // main-actor tasks they wait for (applicationShouldTerminate's shutdown).
        RunLoop.main.perform {
            MainActor.assumeIsolated { promptRelaunch() }
        }
    }

    private static var isPromptingRelaunch = false

    @MainActor
    private static func promptRelaunch() {
        guard !isPromptingRelaunch else { return }
        isPromptingRelaunch = true
        defer { isPromptingRelaunch = false }
        let alert = NSAlert()
        alert.messageText = String(localized: "Relaunch LiteScribe now?")
        alert.informativeText = String(localized: "The new interface language is used after LiteScribe relaunches.")
        alert.addButton(withTitle: String(localized: "Relaunch"))
        alert.addButton(withTitle: String(localized: "Later"))
        // Picked from the menu bar while another app is in front: keep the
        // question visible instead of leaving an invisible modal alert.
        alert.window.hidesOnDeactivate = false
        NSApplication.shared.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            relaunch()
        }
    }

    /// Opens a fresh copy once this process has exited. Quitting can take a
    /// moment (the transcription engine shuts down first), and `open` would
    /// only re-activate the old process if it were still running.
    @MainActor
    private static func relaunch() {
        let script = """
        i=0
        while kill -0 "$1" 2>/dev/null && [ "$i" -lt 150 ]; do sleep 0.2; i=$((i + 1)); done
        sleep 0.3
        /usr/bin/open "$2"
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "relaunch",
                             String(ProcessInfo.processInfo.processIdentifier),
                             Bundle.main.bundlePath]
        do {
            try process.run()
        } catch {
            AppErrorCenter.shared.report(String(localized: "LiteScribe could not relaunch"), error: error)
            return
        }
        // Quit from the top of the run loop, like the Quit menu item, so the
        // asynchronous shutdown in applicationShouldTerminate can finish.
        NSApplication.shared.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
    }
}
