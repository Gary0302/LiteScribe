import AppKit
import KeyboardShortcuts
import SwiftUI

/// Date groups like Apple Notes.
enum NoteSection: Hashable, Comparable {
    case today, yesterday, previous7Days, previous30Days, month(year: Int, month: Int)

    init(date: Date, now: Date = Date(), calendar: Calendar = .current) {
        if calendar.isDateInToday(date) { self = .today; return }
        if calendar.isDateInYesterday(date) { self = .yesterday; return }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days < 7 { self = .previous7Days; return }
        if days < 30 { self = .previous30Days; return }
        let parts = calendar.dateComponents([.year, .month], from: date)
        self = .month(year: parts.year ?? 0, month: parts.month ?? 0)
    }

    var title: String {
        switch self {
        case .today: return String(localized: "Today")
        case .yesterday: return String(localized: "Yesterday")
        case .previous7Days: return String(localized: "Previous 7 Days")
        case .previous30Days: return String(localized: "Previous 30 Days")
        case .month(let year, let month):
            let date = Calendar.current.date(from: DateComponents(year: year, month: month, day: 1)) ?? Date()
            return date.formatted(.dateTime.year().month(.wide))
        }
    }

    private var rank: (Int, Int) {
        switch self {
        case .today: return (0, 0)
        case .yesterday: return (1, 0)
        case .previous7Days: return (2, 0)
        case .previous30Days: return (3, 0)
        case .month(let year, let month): return (4, -(year * 12 + month))
        }
    }

    static func < (lhs: NoteSection, rhs: NoteSection) -> Bool { lhs.rank < rhs.rank }

    static func group(_ recordings: [Recording]) -> [(section: NoteSection, items: [Recording])] {
        let now = Date()
        let grouped = Dictionary(grouping: recordings) { NoteSection(date: $0.timestamp, now: now) }
        return grouped.keys.sorted().map { key in
            (key, grouped[key]!.sorted { $0.timestamp > $1.timestamp })
        }
    }
}

/// The note list. A plain scroll view instead of `List`, so that:
/// - the selection is ours: a neutral fill (red means record and delete here),
///   never moved to another row by index when rows disappear;
/// - one opaque surface runs from the top of the window to the bottom (no
///   translucent sidebar material picking up the desktop);
/// - Edit mode only checks notes; the open note stays on the right.
struct NotesSidebar: View {
    @ObservedObject var model: ContentViewModel
    @ObservedObject var permissions: PermissionsManager
    let recordings: [Recording]
    let openNoteID: UUID?
    @Binding var checked: Set<UUID>
    @Binding var isEditing: Bool
    @Binding var searchText: String
    let onOpen: (Recording) -> Void
    let onDelete: ([Recording]) -> Void
    let onDeleteChecked: () -> Void
    let onSelectAll: () -> Void

    @FocusState private var isSearchFocused: Bool
    @FocusState private var isListFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var isSearching: Bool { !searchText.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            header
            noteList
            bottomBar
        }
        .background(LS.sidebar.ignoresSafeArea())
    }

    // MARK: Header: search + Edit

    private var header: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(LS.mutedInk)
                TextField("", text: $searchText, prompt: Text("Search"))
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                    .foregroundStyle(LS.ink)
                    .focused($isSearchFocused)
                    .onExitCommand { searchText = ""; isSearchFocused = false }
                if !searchText.isEmpty {
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(LS.mutedInk.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                } else if !isSearchFocused {
                    Text(verbatim: "⌘K")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .foregroundStyle(LS.mutedInk.opacity(0.8))
                        .accessibilityHidden(true)
                }
            }
            .lsField(focused: isSearchFocused)
            .contentShape(Rectangle())
            .onTapGesture { isSearchFocused = true }
            .onReceive(NotificationCenter.default.publisher(for: .focusNoteSearch)) { _ in isSearchFocused = true }

            Button {
                setEditing(!isEditing)
            } label: {
                Text(isEditing ? String(localized: "Done") : String(localized: "Edit"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(isEditing ? LS.accent : LS.ink.opacity(0.75))
                    .lineLimit(1)
                    .fixedSize()
            }
            .buttonStyle(QuietButtonStyle(minSize: 28, horizontalPadding: 8))
            .help(isEditing ? "Finish selecting" : "Select notes to delete")
            .disabled(recordings.isEmpty && !isEditing)
        }
        .padding(.horizontal, 10)
        .padding(.top, 2)
        .padding(.bottom, 8)
    }

    /// DEBUG `-LSDebugHideMicBanner YES`: marketing screenshots from a copy without microphone access.
    private static var hidesMicrophoneBanner: Bool {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "LSDebugHideMicBanner")
        #else
        return false
        #endif
    }

    private func setEditing(_ editing: Bool) {
        withAnimation(reduceMotion ? nil : LS.easeOut(0.2)) { isEditing = editing }
    }

    // MARK: List

    private var noteList: some View {
        let groups = NoteSection.group(recordings)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(groups, id: \.section) { group in
                        Text(group.section.title)
                            .font(LS.sectionHeader)
                            .foregroundStyle(LS.mutedInk)
                            .padding(.horizontal, 10)
                            .padding(.top, group.section == groups.first?.section ? 4 : 16)
                            .padding(.bottom, 4)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(group.items) { recording in
                            NoteListRow(
                                recording: recording,
                                isOpen: !isEditing && recording.id == openNoteID,
                                isEditing: isEditing,
                                isChecked: checked.contains(recording.id)
                            )
                            .id(recording.id)
                            .onTapGesture { activate(recording) }
                            .accessibilityAction { activate(recording) }
                            .contextMenu { contextMenu(for: recording) }
                            .onAppear {
                                if recording.id == model.recordings.last?.id { model.loadMore() }
                            }
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
            .overlay(alignment: .topLeading) {
                if recordings.isEmpty && !model.isLoadingMore {
                    emptyState
                        .padding(.horizontal, 18)
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                }
            }
            .focusable()
            .focused($isListFocused)
            .focusEffectDisabled()
            .onMoveCommand(perform: move)
            .onDeleteCommand(perform: deleteFromKeyboard)
            .onExitCommand { if isEditing { setEditing(false) } }
            .onChange(of: openNoteID) { _, id in
                // Scrolls only as much as needed; no animation (keyboard-driven).
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private func activate(_ recording: Recording) {
        isListFocused = true
        if isEditing {
            if checked.contains(recording.id) { checked.remove(recording.id) } else { checked.insert(recording.id) }
            return
        }
        onOpen(recording)
        if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
            NoteEditorWindows.show(recording)
        }
    }

    private func move(_ direction: MoveCommandDirection) {
        guard !isEditing else { return }
        let ordered = NoteSection.group(recordings).flatMap(\.items)
        guard !ordered.isEmpty else { return }
        let index = ordered.firstIndex { $0.id == openNoteID }
        switch direction {
        case .up: onOpen(ordered[max((index ?? 0) - 1, 0)])
        case .down: onOpen(ordered[min((index ?? -1) + 1, ordered.count - 1)])
        default: break
        }
    }

    private func deleteFromKeyboard() {
        if isEditing {
            if !checked.isEmpty { onDeleteChecked() }
        } else if let id = openNoteID, let recording = recordings.first(where: { $0.id == id }) {
            onDelete([recording])
        }
    }

    @ViewBuilder
    private func contextMenu(for recording: Recording) -> some View {
        if isEditing, checked.contains(recording.id), checked.count > 1 {
            Button("Delete \(checked.count) Notes", role: .destructive) { onDeleteChecked() }
        } else {
            Button("Open in New Window") { NoteEditorWindows.show(recording) }
            Button("Copy Transcript") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(NoteMarkup.stripped(recording.transcription), forType: .string)
            }
            .disabled(recording.transcription.isEmpty)
            if !recording.isTextImport {
                Button("Transcribe Again") { TranscribeAgain.request(recording) }
                    .disabled(recording.isPending)
            }
            Button("Show Markdown File in Finder") { NoteExporter.revealInFinder(recording) }
            Divider()
            Button("Delete", role: .destructive) { onDelete([recording]) }
        }
    }

    // MARK: Bottom: recorder, or the edit bar

    private var bottomBar: some View {
        VStack(spacing: 0) {
            Rectangle().fill(LS.hairline).frame(height: 1)
            if isEditing {
                editBar
            } else {
                if permissions.hasCompletedInitialCheck && !permissions.isMicrophonePermissionGranted && !Self.hidesMicrophoneBanner {
                    MicrophoneOffBanner(permissions: permissions)
                }
                RecorderDock(model: model, microphones: model.microphoneService)
            }
        }
        .background(LS.sidebar)
    }

    private var editBar: some View {
        let allChecked = !recordings.isEmpty && recordings.allSatisfy { checked.contains($0.id) }
        return HStack(spacing: 6) {
            Button {
                if allChecked { checked = [] } else { onSelectAll() }
            } label: {
                Text(allChecked ? String(localized: "Deselect All") : String(localized: "Select All"))
                    .lineLimit(1)
                    .fixedSize()
            }
            .buttonStyle(QuietButtonStyle(minSize: 28, horizontalPadding: 8))
            Spacer(minLength: 4)
            // Only the count; the checkboxes already say "select notes".
            if !checked.isEmpty {
                Text(String(localized: "\(checked.count) selected"))
                    .font(.system(size: 12))
                    .foregroundStyle(LS.mutedInk)
                    .monospacedDigit()
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 4)
            }
            Button(action: onDeleteChecked) {
                Text("Delete")
                    .lineLimit(1)
                    .fixedSize()
            }
            .buttonStyle(PillButtonStyle(tint: LS.record))
            .disabled(checked.isEmpty)
        }
        .padding(.horizontal, 10)
        .frame(height: 56)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(isSearching ? "No results" : "No notes yet")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(LS.mutedInk)
            if isSearching {
                Text("Try other words.")
                    .font(.system(size: 12))
                    .foregroundStyle(LS.mutedInk.opacity(0.8))
            }
        }
    }
}

/// One row: neutral fill when open or checked, a faint fill on hover (80 ms).
struct NoteListRow: View {
    let recording: Recording
    let isOpen: Bool
    let isEditing: Bool
    let isChecked: Bool
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 10) {
            if isEditing {
                Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16))
                    .foregroundStyle(isChecked ? LS.accent : LS.mutedInk.opacity(0.55))
                    .frame(width: 18)
                    .transition(.move(edge: .leading).combined(with: .opacity))
                    .accessibilityHidden(true)
            }
            NoteRow(recording: recording)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isOpen || (isEditing && isChecked) ? LS.selectedFill : (isHovering ? LS.hoverFill.opacity(0.7) : .clear))
        )
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onHover { isHovering = $0 }
        .animation(LS.hover, value: isHovering)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(isOpen || isChecked ? .isSelected : [])
    }
}

/// Shown above the recorder while microphone access is off: notes stay usable.
struct MicrophoneOffBanner: View {
    @ObservedObject var permissions: PermissionsManager

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "mic.slash.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
            Text("Microphone is off")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(LS.ink)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                permissions.requestMicrophonePermissionOrOpenSystemPreferences()
            } label: {
                Text("Turn On")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(LS.accent)
                    .fixedSize()
            }
            .buttonStyle(QuietButtonStyle(minSize: 24, horizontalPadding: 8))
        }
        .padding(.leading, 10)
        .padding(.trailing, 4)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(LS.subtleFill))
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .help("Microphone access is off. Turn on LiteScribe in System Settings.")
    }
}

/// One note in the list: its title, and under it the date on the left and
/// the length on the right. While a note is being transcribed, or could not
/// be, that takes the date's place.
struct NoteRow: View {
    let recording: Recording

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(recording.displayTitle)
                .font(LS.rowTitle)
                .foregroundStyle(LS.ink)
                .lineLimit(1)
            HStack(spacing: 5) {
                status
                Spacer(minLength: 8)
                if recording.duration > 0 {
                    Text(NoteExporter.formatDuration(recording.duration))
                        .monospacedDigit()
                        .foregroundStyle(LS.mutedInk)
                }
            }
            .font(LS.rowDetail)
            .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var status: some View {
        switch recording.status {
        case .pending, .converting, .transcribing:
            ProgressView(value: Double(min(max(recording.progress, 0.02), 1)))
                .progressViewStyle(.circular)
                .controlSize(.mini)
                .frame(width: 11, height: 11)
            Text(recording.status == .pending
                 ? String(localized: "Waiting to transcribe")
                 : String(localized: "Transcribing \(Int(recording.progress * 100))%"))
                .foregroundStyle(LS.accent)
                .contentTransition(.numericText())
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .imageScale(.small)
            Text("Couldn’t transcribe")
                .foregroundStyle(.orange)
        case .completed:
            Text(recording.timestamp.formatted(date: .abbreviated, time: .omitted))
                .foregroundStyle(LS.mutedInk)
        }
    }
}

/// The recorder at the bottom of the note list (like Voice Memos).
struct RecorderDock: View {
    @ObservedObject var model: ContentViewModel
    @State private var liveShown = false
    @ObservedObject var microphones: MicrophoneService

    var body: some View {
        HStack(spacing: 10) {
            switch model.state {
            case .recording:
                Button { model.startDecoding() } label: { RecordGlyph(kind: .stop, size: 36) }
                    .buttonStyle(PressableStyle(scale: 0.94))
                    .help("Stop and save")
                    .accessibilityLabel("Stop and save")
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if model.isPaused {
                            Text("Paused").font(.system(size: 10, weight: .bold)).foregroundStyle(.orange)
                                .accessibilityHidden(true)
                        } else {
                            RecordingDot()
                        }
                        RecordingClock(meter: model.meter, isPaused: model.isPaused, isStarting: model.isSlowToStart)
                    }
                    .fixedSize()
                    WaveformView(meter: model.meter, bars: 20, height: 12, isPaused: model.isPaused)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 4)
                if liveShown {
                    Button { NotificationCenter.default.post(name: .showLivePage, object: nil) } label: {
                        RoundControl(systemImage: "captions.bubble", size: 30)
                    }
                    .buttonStyle(PressableStyle(scale: 0.94))
                    .help("Show live captions")
                    .accessibilityLabel("Show live captions")
                }
                Button { model.togglePause() } label: {
                    RoundControl(systemImage: model.isPaused ? "play.fill" : "pause.fill", size: 30)
                }
                .buttonStyle(PressableStyle(scale: 0.94))
                .help(model.isPaused ? "Resume" : "Pause")
                .accessibilityLabel(model.isPaused ? "Resume" : "Pause")
            case .connecting, .decoding:
                ProgressView().controlSize(.small).frame(width: 36)
                Text(model.state == .connecting ? "Connecting to microphone…" : "Saving…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
            default:
                Button { model.startRecording() } label: { RecordGlyph(kind: .record, size: 36) }
                    .buttonStyle(PressableStyle(scale: 0.94))
                    .disabled(microphones.availableMicrophones.isEmpty)
                    .onHover { if $0 { AudioRecorder.shared.warmUp() } }
                    .help("Start recording")
                    .accessibilityLabel("Start recording")
                VStack(alignment: .leading, spacing: 3) {
                    Text("New Recording")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    ShortcutHint()
                }
                .fixedSize()
                Spacer(minLength: 4)
                MicrophoneMenu(microphones: microphones) {
                    Image(systemName: microphones.availableMicrophones.isEmpty ? "mic.slash" : "mic")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Microphone")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 64)
        .onReceive(LiveTranscriber.shared.$isShown) { liveShown = $0 }
    }
}

/// "⌥ ` Mini recorder" — the global shortcut, in one line.
struct ShortcutHint: View {
    var body: some View {
        HStack(spacing: 5) {
            if let shortcut = Self.currentShortcut {
                KeyHint(text: shortcut)
            }
            Text("Mini recorder")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .fixedSize()
        .help("Shows the mini recorder from any app. Change it in Settings.")
    }

    static var currentShortcut: String? {
        let mouseButton = MouseButton(rawValue: AppPreferences.shared.mouseButtonHotkey) ?? .none
        if mouseButton != .none { return mouseButton.shortSymbol }
        let modifierKey = ModifierKey(rawValue: AppPreferences.shared.modifierOnlyHotkey) ?? .none
        if modifierKey != .none { return modifierKey.shortSymbol }
        return KeyboardShortcuts.getShortcut(for: .toggleRecord)?.description
    }
}

/// Re-transcription that asks first when the transcript was corrected by hand.
@MainActor
enum TranscribeAgain {
    static func request(_ recording: Recording) {
        let requeue = { Task { await TranscriptionQueue.shared.requeueRecording(recording) } }
        guard recording.isEdited else { _ = requeue(); return }
        DialogCenter.shared.present(.init(
            title: String(localized: "Transcribe again?"),
            message: String(localized: "Your corrections to the transcript will be replaced. The translation is kept."),
            confirmTitle: String(localized: "Transcribe Again"),
            onConfirm: { _ = requeue() }
        ))
    }
}

extension Notification.Name {
    static let focusNoteSearch = Notification.Name("LiteScribe.focusNoteSearch")
}
