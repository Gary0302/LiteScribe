import AppKit

/// Light (white pages, the default), dark, or follow the system.
@MainActor
enum AppAppearance: String, CaseIterable, Identifiable {
    case light, dark, system

    var id: String { rawValue }

    var label: String {
        switch self {
        case .light: return String(localized: "Light")
        case .dark: return String(localized: "Dark")
        case .system: return String(localized: "Match System")
        }
    }

    static var current: AppAppearance {
        get { AppAppearance(rawValue: AppPreferences.shared.appearance) ?? .light }
        set {
            AppPreferences.shared.appearance = newValue.rawValue
            apply()
        }
    }

    /// Applies to every window, sheet, menu and the mini recorder.
    static func apply() {
        switch current {
        case .light: NSApplication.shared.appearance = NSAppearance(named: .aqua)
        case .dark: NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        case .system: NSApplication.shared.appearance = nil
        }
    }
}
