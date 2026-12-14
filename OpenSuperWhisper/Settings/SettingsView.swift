import AppKit
import KeyboardShortcuts
import SwiftUI

/// The sections of Settings, listed in the sidebar.
enum SettingsPane: String, CaseIterable, Identifiable {
    case general, speechModel, transcription, shortcuts, notes, advanced

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .general: return "General"
        case .speechModel: return "Speech Model"
        case .transcription: return "Transcription"
        case .shortcuts: return "Shortcuts"
        case .notes: return "Notes"
        case .advanced: return "Advanced"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .speechModel: return "waveform"
        case .transcription: return "text.bubble"
        case .shortcuts: return "command"
        case .notes: return "doc.text"
        case .advanced: return "slider.horizontal.3"
        }
    }

    private static let storageKey = "settingsPane"

    /// The pane shown last. Debug builds accept `-LSDebugSettingsPane speechModel`.
    static var initial: SettingsPane {
        #if DEBUG
        if let raw = UserDefaults.standard.string(forKey: "LSDebugSettingsPane"), let pane = SettingsPane(rawValue: raw) {
            return pane
        }
        #endif
        return UserDefaults.standard.string(forKey: storageKey).flatMap(SettingsPane.init(rawValue:)) ?? .general
    }

    func remember() {
        UserDefaults.standard.set(rawValue, forKey: Self.storageKey)
    }
}

/// Settings, presented as a sheet from the main window: a sidebar of sections on the left,
/// the section on a white page on the right, Done at the bottom.
struct SettingsView: View {
    @StateObject private var viewModel = SettingsViewModel()
    @StateObject private var permissionsManager = PermissionsManager()
    @StateObject private var dialogs = SettingsDialogCenter()
    @Environment(\.dismiss) private var dismiss
    @State private var pane = SettingsPane.initial
    @FocusState private var focusedPane: SettingsPane?
    @State private var interfaceLanguage = InterfaceLanguage.current
    @FocusState private var isPromptFocused: Bool
    @AppStorage("appearance") private var appearance = AppAppearance.light.rawValue
    @AppStorage("showMiniRecorderWhileRecording") private var showMiniRecorderWhileRecording = true
    @AppStorage("smoothRecordingAnimation") private var smoothRecordingAnimation = true

    private var sheetSize: CGSize {
        let visibleFrame = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        return CGSize(width: min(820, visibleFrame.width - 40), height: min(600, visibleFrame.height - 60))
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 188)
            Rectangle().fill(LS.hairline).frame(width: 1)
            VStack(spacing: 0) {
                ScrollView {
                    paneContent
                        .padding(.horizontal, 28)
                        .padding(.top, 24)
                        .padding(.bottom, 28)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(pane)
                footer
            }
            .background(LS.page)
        }
        .overlay { SettingsDialogHost(center: dialogs) }
        .environmentObject(dialogs)
        .frame(width: sheetSize.width, height: sheetSize.height)
        .background(LS.page)
        .tint(LS.accent)
        .onAppear { viewModel.refreshModels() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Models may have been added or removed in Finder.
            viewModel.refreshModels()
        }
        .onChange(of: pane) { _, newPane in newPane.remember() }
        .onExitCommand { dismiss() }
    }

    // MARK: Chrome

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Settings")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(LS.mutedInk)
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
            ForEach(SettingsPane.allCases) { item in
                Button {
                    pane = item
                } label: {
                    Label {
                        Text(item.title)
                    } icon: {
                        Image(systemName: item.symbol)
                            .frame(width: 18)
                    }
                }
                .buttonStyle(SettingsSidebarItemStyle(isSelected: pane == item, isFocused: focusedPane == item))
                .focusEffectDisabled()
                .focused($focusedPane, equals: item)
                .accessibilityAddTraits(pane == item ? .isSelected : [])
            }
            Spacer(minLength: 12)
            Button {
                OpenSourceLicenses.show()
            } label: {
                Text("Open-Source Licenses")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(LS.mutedInk)
            }
            .buttonStyle(QuietButtonStyle(minSize: 24, horizontalPadding: 8))
            .settingsFocusRing()
        }
        .padding(.horizontal, 10)
        .padding(.top, 20)
        .padding(.bottom, 12)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(LS.sidebar)
        // Keyboard focus starts on the selected section (not the first one), and the arrow keys
        // move between sections like a sidebar list.
        .defaultFocus($focusedPane, pane)
        .onMoveCommand { direction in
            guard let current = focusedPane, let index = SettingsPane.allCases.firstIndex(of: current) else { return }
            let next = direction == .up ? index - 1 : (direction == .down ? index + 1 : index)
            guard SettingsPane.allCases.indices.contains(next), next != index else { return }
            pane = SettingsPane.allCases[next]
            focusedPane = pane
        }
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button("Done") { dismiss() }
                .buttonStyle(PillButtonStyle(tint: LS.accentFill))
                .settingsFocusRing(cornerRadius: 15)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(LS.page)
        .overlay(alignment: .top) { Rectangle().fill(LS.hairline).frame(height: 1) }
    }

    @ViewBuilder
    private var paneContent: some View {
        switch pane {
        case .general: generalPane
        case .speechModel: SpeechModelPane(viewModel: viewModel)
        case .transcription: transcriptionPane
        case .shortcuts: shortcutsPane
        case .notes: notesPane
        case .advanced: advancedPane
        }
    }

    // MARK: General

    private var generalPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsPaneHeader(title: "General")
            SettingsGroup("Application") {
                SettingsRow("Appearance") {
                    LSSegmentedPicker(
                        options: AppAppearance.allCases.map { ($0.rawValue, $0.label) },
                        selection: Binding(get: { appearance }, set: { newValue in
                            appearance = newValue
                            AppAppearance.apply()
                        })
                    )
                }
                SettingsRow("Interface Language") {
                    LSChoiceMenu(
                        options: InterfaceLanguage.allCases.map { ($0, $0.displayName) },
                        selection: Binding(get: { interfaceLanguage }, set: { newValue in
                            interfaceLanguage = newValue
                            InterfaceLanguage.choose(newValue)
                        })
                    )
                }
            }
            SettingsGroup("Windows") {
                SettingsToggleRow("Show mini recorder while recording",
                                  detail: "Pops up when a recording starts; you can hide it at any time",
                                  isOn: $showMiniRecorderWhileRecording)
                SettingsToggleRow("Smooth recording animation",
                                  detail: "The waveform glides and the red dot pulses. Turn it off to save power: the bars then move one at a time",
                                  isOn: $smoothRecordingAnimation)
                SettingsToggleRow("Start hidden in menu bar",
                                  detail: "Launch without opening the window, and hide the Dock icon when the window is closed",
                                  isOn: $viewModel.startHiddenInMenuBar)
            }
        }
    }

    // MARK: Transcription

    private var transcriptionPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsPaneHeader(title: "Transcription")
            SettingsGroup("Language Settings") {
                SettingsRow("Transcription Language") {
                    LSChoiceMenu(
                        options: viewModel.supportedLanguages.map { ($0, LanguageUtil.languageNames[$0] ?? $0) },
                        selection: $viewModel.selectedLanguage
                    )
                }
                if ChineseScript.applies(toLanguage: viewModel.selectedLanguage) {
                    SettingsRow("Chinese Characters",
                                detail: "Whisper writes Mandarin mostly in Simplified characters; this converts the result.") {
                        LSChoiceMenu(
                            options: ChineseScript.allCases.map { ($0, $0.label) },
                            selection: $viewModel.chineseScript
                        )
                    }
                }
                if Settings.asianLanguages.contains(viewModel.selectedLanguage) {
                    SettingsToggleRow("Use Asian Autocorrect", isOn: $viewModel.useAsianAutocorrect)
                }
            }
            LiveSettingsGroup()
            SettingsGroup("Output Options") {
                SettingsToggleRow("Show Timestamps", isOn: $viewModel.showTimestamps)
                SettingsToggleRow("Suppress Blank Audio", isOn: $viewModel.suppressBlankAudio)
                SettingsToggleRow("Add Space After Sentence",
                                  detail: "Appends a space when transcription ends with punctuation",
                                  isOn: $viewModel.addSpaceAfterSentence)
            }
            SettingsGroup(
                "Initial Prompt",
                footer: ChineseScript.applies(toLanguage: viewModel.selectedLanguage)
                    ? "Leave empty to use the built-in prompt for Chinese–English lectures (recommended): “\(TranscriptionDefaults.chineseEnglishPrompt)”"
                    : "Optional text to guide the model's transcription"
            ) {
                TextEditor(text: $viewModel.initialPrompt)
                    .font(.system(size: 12.5))
                    .foregroundStyle(LS.ink)
                    .scrollContentBackground(.hidden)
                    .scrollIndicators(.never)
                    .focused($isPromptFocused)
                    .frame(height: 64)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(LS.field))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(isPromptFocused ? LS.accent.opacity(0.55) : LS.fieldStroke,
                                          lineWidth: isPromptFocused ? 1.5 : 1)
                    )
                    .padding(12)
                    .accessibilityLabel(Text("Initial Prompt"))
            }
        }
    }

    // MARK: Shortcuts

    private enum TriggerMode: Hashable {
        case keyCombo
        case modifier
        case mouse
    }

    private var triggerMode: TriggerMode {
        if viewModel.mouseButtonHotkey != .none { return .mouse }
        if viewModel.modifierOnlyHotkey != .none { return .modifier }
        return .keyCombo
    }

    private var triggerBinding: Binding<TriggerMode> {
        Binding(get: { triggerMode }, set: { newMode in
            switch newMode {
            case .keyCombo:
                viewModel.mouseButtonHotkey = .none
                viewModel.modifierOnlyHotkey = .none
            case .modifier:
                viewModel.mouseButtonHotkey = .none
                if viewModel.modifierOnlyHotkey == .none {
                    viewModel.modifierOnlyHotkey =
                        ModifierKey(rawValue: AppPreferences.shared.lastModifierOnlyHotkey) ?? .leftCommand
                }
            case .mouse:
                viewModel.modifierOnlyHotkey = .none
                if viewModel.mouseButtonHotkey == .none {
                    viewModel.mouseButtonHotkey = .middle
                }
            }
        })
    }

    private var shortcutsPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsPaneHeader(title: "Shortcuts")
            SettingsGroup("Recording Trigger") {
                HStack {
                    LSSegmentedPicker(
                        options: [
                            (TriggerMode.keyCombo, String(localized: "Key Combination")),
                            (TriggerMode.modifier, String(localized: "Single Modifier Key")),
                            (TriggerMode.mouse, String(localized: "Mouse Button")),
                        ],
                        selection: triggerBinding
                    )
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                switch triggerMode {
                case .keyCombo:
                    SettingsRow("Shortcut") {
                        KeyboardShortcuts.Recorder("", name: .toggleRecord)
                            .frame(width: 150)
                    }
                case .modifier:
                    SettingsRow("Modifier Key", detail: "One-tap to toggle recording") {
                        LSChoiceMenu(
                            options: ModifierKey.allCases.filter { $0 != .none }.map { ($0, $0.displayName) },
                            selection: $viewModel.modifierOnlyHotkey
                        )
                    }
                    if permissionsManager.hasCompletedInitialCheck && !permissionsManager.isInputMonitoringPermissionGranted {
                        permissionRow(String(localized: "This mode requires Input Monitoring permission. macOS requires this to detect single modifier key presses globally. Only modifier key events (⌘, ⌥, ⇧, ⌃, Fn) are monitored — no regular keystrokes are captured.")) {
                            permissionsManager.requestInputMonitoringPermissionOrOpenSystemPreferences()
                        }
                    }
                case .mouse:
                    SettingsRow("Mouse Button",
                                detail: "Click to toggle recording, or hold when Hold to Record is on. The left and right buttons are reserved — pick the middle or an extra (thumb) button.") {
                        LSChoiceMenu(
                            options: MouseButton.allCases.filter { $0 != .none }.map { ($0, $0.displayName) },
                            selection: $viewModel.mouseButtonHotkey
                        )
                    }
                    if permissionsManager.hasCompletedInitialCheck && !permissionsManager.isAccessibilityPermissionGranted {
                        permissionRow(String(localized: "This mode requires Accessibility permission so the button can be detected globally and used only as a recording trigger. Only the selected mouse button is intercepted — no other clicks or keystrokes are captured.")) {
                            permissionsManager.requestAccessibilityPermissionOrOpenSystemPreferences()
                        }
                    }
                }
            }
            SettingsGroup("Recording Behavior") {
                SettingsToggleRow("Hold to Record",
                                  detail: "Hold the shortcut to record, release to stop",
                                  isOn: $viewModel.holdToRecord)
                SettingsToggleRow("Play sound when recording starts", isOn: $viewModel.playSoundOnRecordStart)
                SettingsToggleRow("Cancel without confirmation",
                                  detail: "Skip the double-Esc confirmation for recordings longer than 10 seconds",
                                  isOn: $viewModel.escCancelWithoutConfirmation)
            }
        }
    }

    private func permissionRow(_ message: String, grant: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color(nsColor: .systemOrange))
            Text(verbatim: message)
                .font(.system(size: 11.5))
                .foregroundStyle(LS.mutedInk)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(action: grant) {
                Text("Grant Permission").foregroundStyle(LS.accent)
            }
            .buttonStyle(QuietButtonStyle(minSize: 26, horizontalPadding: 8))
            .settingsFocusRing()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    // MARK: Notes

    private var notesPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsPaneHeader(title: "Notes")
            SettingsGroup("Markdown Notes") {
                SettingsToggleRow("Save transcriptions as notes",
                                  detail: "One .md file per recording, with date, duration and source at the top. Works with Obsidian, Bear, Typora and any text editor.",
                                  isOn: $viewModel.saveNotesEnabled)
                notesFolderRow
                    .disabled(!viewModel.saveNotesEnabled)
                    .opacity(viewModel.saveNotesEnabled ? 1 : 0.5)
            }
            SettingsGroup(
                "Audio & History Folder",
                footer: "Recorded audio and the history database. Notes are saved separately, in the notes folder."
            ) {
                SettingsPathRow(title: "Folder", url: Recording.recordingsDirectory)
            }
            RecordingStorageSettingsView()
        }
    }

    private var notesFolderRow: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Notes Folder")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(LS.ink)
                Text(verbatim: viewModel.notesFolderURL.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(LS.mutedInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(viewModel.notesFolderURL.path)
                Text("Transcribing again updates the same note. Deleting a recording from history keeps its note.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(LS.mutedInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 2) {
                if viewModel.notesFolderPath != nil {
                    Button("Use Default") { viewModel.notesFolderPath = nil }
                        .buttonStyle(QuietButtonStyle(minSize: 28, horizontalPadding: 8))
                        .settingsFocusRing()
                }
                Button {
                    viewModel.chooseNotesFolder()
                } label: {
                    Text("Choose…").foregroundStyle(LS.accent)
                }
                .buttonStyle(QuietButtonStyle(minSize: 28, horizontalPadding: 8))
                .settingsFocusRing()
                Button {
                    NoteExporter.openFolder()
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                }
                .buttonStyle(QuietButtonStyle(minSize: 28))
                .settingsFocusRing()
                .help(Text("Open in Finder"))
                .accessibilityLabel(Text("Open notes folder in Finder"))
            }
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 44)
    }

    // MARK: Advanced

    private var tenths: [(value: Int, title: String)] {
        (0...10).map { ($0, String(format: "%.1f", Double($0) / 10)) }
    }

    private var advancedPane: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsPaneHeader(title: "Advanced")
            SettingsGroup("Decoding Strategy") {
                SettingsToggleRow("Use Beam Search",
                                  detail: "Beam search can provide better results but is slower",
                                  isOn: $viewModel.useBeamSearch)
                if viewModel.useBeamSearch {
                    SettingsRow("Beam Size", detail: "Number of beams to use in beam search") {
                        LSChoiceMenu(options: (1...10).map { ($0, "\($0)") }, selection: $viewModel.beamSize)
                    }
                }
            }
            SettingsGroup("Model Parameters") {
                SettingsRow("Temperature", detail: "Higher values make the output more random") {
                    LSChoiceMenu(options: tenths, selection: Binding(
                        get: { Int((viewModel.temperature * 10).rounded()) },
                        set: { viewModel.temperature = Double($0) / 10 }
                    ))
                }
                SettingsRow("No Speech Threshold", detail: "Threshold for detecting speech vs. silence") {
                    LSChoiceMenu(options: tenths, selection: Binding(
                        get: { Int((viewModel.noSpeechThreshold * 10).rounded()) },
                        set: { viewModel.noSpeechThreshold = Double($0) / 10 }
                    ))
                }
            }
            SettingsGroup("Debug Options") {
                SettingsToggleRow("Debug Mode",
                                  detail: "Enable additional logging and debugging information",
                                  isOn: $viewModel.debugMode)
            }
        }
    }
}

/// Sidebar item: icon and title, a neutral fill when selected, a faint fill on hover. With
/// keyboard focus the item turns blue, like a focused Finder sidebar, instead of getting a ring.
/// Nothing here is animated: it is seen many times a day.
private struct SettingsSidebarItemStyle: ButtonStyle {
    let isSelected: Bool
    let isFocused: Bool

    func makeBody(configuration: Configuration) -> some View {
        ItemBody(configuration: configuration, isSelected: isSelected, isFocused: isFocused)
    }

    private struct ItemBody: View {
        let configuration: ButtonStyleConfiguration
        let isSelected: Bool
        let isFocused: Bool
        @State private var isHovering = false

        private var fill: Color {
            if isFocused { return LS.accent.opacity(isSelected ? 0.14 : 0.08) }
            if isSelected { return LS.selectedFill }
            return isHovering ? LS.hoverFill : .clear
        }

        var body: some View {
            configuration.label
                .labelStyle(.titleAndIcon)
                .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isFocused ? LS.accent : (isSelected ? LS.ink : LS.ink.opacity(0.8)))
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(fill))
                .contentShape(Rectangle())
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .animation(LS.press, value: configuration.isPressed)
                .onHover { isHovering = $0 }
        }
    }
}

/// History storage: disk use and automatic deletion of old recordings.
struct RecordingStorageSettingsView: View {
    @EnvironmentObject private var dialogs: SettingsDialogCenter
    @State private var autoDeleteEnabled = AppPreferences.shared.autoDeleteRecordingsEnabled
    @State private var retentionDays = AppPreferences.shared.autoDeleteRecordingsAfterDays
    @State private var diskUsage: Int64 = 0

    private let dayOptions = [1, 7, 14, 30, 90]

    var body: some View {
        SettingsGroup("History Storage") {
            Text(ByteCountFormatter.string(fromByteCount: diskUsage, countStyle: .file))
                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                .foregroundStyle(LS.mutedInk)
                .help(Text("Recordings on disk:"))
        } content: {
            SettingsToggleRow(
                "Auto-delete old recordings",
                detail: "Removes both audio files and their transcriptions from history",
                isOn: Binding(
                    get: { autoDeleteEnabled },
                    set: { newValue in
                        if newValue {
                            requestAutoDelete(days: retentionDays)
                        } else {
                            autoDeleteEnabled = false
                            AppPreferences.shared.autoDeleteRecordingsEnabled = false
                        }
                    }
                )
            )
            SettingsRow("Delete recordings older than") {
                LSChoiceMenu(
                    options: dayOptions.map { days in
                        (days, countLabel(days, singular: String(localized: "day"), plural: String(localized: "days")))
                    },
                    selection: Binding(
                        get: { retentionDays },
                        set: { newValue in
                            if autoDeleteEnabled {
                                requestAutoDelete(days: newValue)
                            } else {
                                retentionDays = newValue
                                AppPreferences.shared.autoDeleteRecordingsAfterDays = newValue
                            }
                        }
                    )
                )
            }
        }
        .onAppear {
            refreshDiskUsage()
        }
    }

    private func requestAutoDelete(days: Int) {
        Task { @MainActor in
            let result: (count: Int, oldestDate: Date?) = (try? await RecordingStore.shared.recordingsOlderThan(days: days)) ?? (count: 0, oldestDate: nil)
            if result.count > 0 {
                let count = result.count
                let recordings = countLabel(count, singular: String(localized: "recording"), plural: String(localized: "recordings"))
                let transcriptions = count == 1 ? String(localized: "its transcription") : String(localized: "their transcriptions")
                dialogs.present(.init(
                    title: String(localized: "Delete Old Recordings?"),
                    message: String(localized: "\(recordings) with \(transcriptions) starting from \(formattedDate(result.oldestDate)) will be deleted."),
                    confirmTitle: String(localized: "Delete"),
                    isDestructive: true,
                    onConfirm: { applyAutoDelete(days: days) }
                ))
            } else {
                applyAutoDelete(days: days)
            }
        }
    }

    private func applyAutoDelete(days: Int) {
        retentionDays = days
        autoDeleteEnabled = true
        AppPreferences.shared.autoDeleteRecordingsAfterDays = days
        AppPreferences.shared.autoDeleteRecordingsEnabled = true
        Task { @MainActor in
            try? await RecordingStore.shared.deleteRecordings(olderThanDays: days)
            refreshDiskUsage()
        }
    }

    private func refreshDiskUsage() {
        Task.detached {
            let usage = RecordingStore.recordingsDiskUsage()
            await MainActor.run {
                diskUsage = usage
            }
        }
    }

    private func formattedDate(_ date: Date?) -> String {
        guard let date else { return "-" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}
