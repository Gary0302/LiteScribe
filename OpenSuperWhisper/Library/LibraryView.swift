import AppKit
import SwiftUI

/// The main window: notes on the left, the open note as a page on the right.
///
/// Two separate pieces of state:
/// - `openNoteID`: the note shown on the right. Always a note when there is one.
/// - `checked`: notes ticked for deletion, only while in Edit mode. Checking
///   never replaces the page on the right.
struct LibraryView: View {
    @ObservedObject private var model = ContentViewModel.shared
    @ObservedObject private var errors = AppErrorCenter.shared
    @ObservedObject private var deletions = DeletionCenter.shared
    @StateObject private var permissions = PermissionsManager()
    /// The live page covers the detail while a recording has live captions
    /// (until a note is opened; the recorder dock brings it back).
    @State private var showsLive = false
    @State private var liveShown = false

    @State private var openNoteID: UUID?
    /// Kept separately so a search that filters the open note out does not close it.
    @State private var openRecording: Recording?
    @State private var didOpenInitialNote = false
    @State private var checked = Set<UUID>()
    @State private var isEditing = false
    @State private var searchText = ""
    @State private var searchTask: Task<Void, Never>?
    @State private var isSettingsPresented = false
    /// Recordings beyond the loaded pages, picked up by Select All.
    @State private var selectAllPool: [UUID: Recording] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if DEBUG
    @State private var didApplyDebugState = false
    #endif

    private var visibleRecordings: [Recording] {
        model.recordings.filter { !deletions.hiddenIDs.contains($0.id) }
    }

    private var layout: some View {
        splitView
            .frame(minWidth: 760, minHeight: 480)
            .overlay { ToastHost() }
            .overlay { DialogHost() }
            .onAppear { model.loadInitialData() }
            .onChange(of: searchText) { _, query in performSearch(query) }
            .onChange(of: isEditing) { _, editing in
                checked = []
                if !editing { selectAllPool = [:] }
            }
            .onChange(of: model.recordings) { _, recordings in syncOpenNote(with: recordings) }
    }

    private var observing: some View {
        layout
            .onReceive(NotificationCenter.default.publisher(for: RecordingStore.recordingProgressDidUpdateNotification)) { notification in
                guard let info = notification.userInfo,
                      let id = info["id"] as? UUID,
                      let progress = info["progress"] as? Float,
                      let status = info["status"] as? RecordingStatus else { return }
                model.handleProgressUpdate(
                    id: id,
                    transcription: info["transcription"] as? String,
                    progress: progress,
                    status: status,
                    isRegeneration: info["isRegeneration"] as? Bool
                )
            }
            .onReceive(NotificationCenter.default.publisher(for: RecordingStore.recordingsDidUpdateNotification)) { _ in
                model.refresh()
            }
            .onReceive(NotificationCenter.default.publisher(for: .openRecordingInLibrary)) { notification in
                guard let id = notification.userInfo?["id"] as? UUID else { return }
                isEditing = false
                open(id: id)
            }
            .onReceive(model.$lastSavedRecordingID.compactMap { $0 }) { id in
                isEditing = false
                open(id: id)
            }
            .onReceive(LiveTranscriber.shared.$isShown) { liveShown = $0 }
            .onChange(of: liveShown) { _, shown in showsLive = shown }
            .onReceive(NotificationCenter.default.publisher(for: .showLivePage)) { _ in
                if liveShown { showsLive = true }
            }
            .onChange(of: model.shouldClearSearch) { _, shouldClear in
                guard shouldClear else { return }
                searchText = ""
                searchTask?.cancel()
                model.shouldClearSearch = false
            }
    }

    var body: some View {
        observing
            .tint(LS.accent)
            .onReceive(errors.$issue.compactMap { $0 }) { issue in
                (NSApplication.shared.delegate as? AppDelegate)?.showMainWindow()
                DialogCenter.shared.inform(issue.title, message: issue.message)
                errors.issue = nil
            }
            .onReceive(model.$loadingError.compactMap { $0 }) { message in
                errors.report(String(localized: "Notes could not be loaded"), message: message)
            }
            .onReceive(model.transcriptionService.$loadingError.compactMap { $0 }) { message in
                errors.report(String(localized: "The speech model could not be loaded"), message: message)
            }
            .fileDropHandler()
            .sheet(isPresented: $isSettingsPresented) {
                SettingsView()
                    .tint(LS.accent)
            }
            .onReceive(NotificationCenter.default.publisher(for: .openSettings)) { _ in
                isSettingsPresented = true
            }
    }

    private var splitView: some View {
        NavigationSplitView {
            NotesSidebar(
                model: model,
                permissions: permissions,
                recordings: visibleRecordings,
                openNoteID: openNoteID,
                checked: $checked,
                isEditing: $isEditing,
                searchText: $searchText,
                onOpen: open,
                onDelete: requestDelete,
                onDeleteChecked: { requestDelete(checkedRecordings()) },
                onSelectAll: selectAll
            )
            .navigationSplitViewColumnWidth(min: 240, ideal: sidebarIdealWidth, max: 380)
        } detail: {
            detail
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(LS.page.ignoresSafeArea())
                // The toolbar is transparent: the sidebar color and the white page
                // run to the top edge, like Notion (no white band over the sidebar).
                .toolbarBackground(.hidden, for: .windowToolbar)
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button { LibraryImporter.presentOpenPanel() } label: {
                            Label("Import", systemImage: "tray.and.arrow.down")
                        }
                        .help("Import audio, transcripts or a folder (⌘O)")
                        Button { MiniRecorder.shared.toggle() } label: {
                            Label("Mini Recorder", systemImage: "pip.enter")
                        }
                        .help("Show the mini recorder")
                        Button { isSettingsPresented = true } label: {
                            Label("Settings", systemImage: "gearshape")
                        }
                        .help("Settings")
                    }
                }
                .navigationSplitViewColumnWidth(min: 440, ideal: 800)
        }
        .navigationTitle("")
    }

    private var sidebarIdealWidth: CGFloat {
        #if DEBUG
        let width = UserDefaults.standard.double(forKey: "LSDebugSidebarWidth")
        if width > 0 { return width }
        #endif
        return 280
    }

    @ViewBuilder
    private var detail: some View {
        if showsLive && liveShown {
            LiveTranscriptPage(model: model)
        } else if let recording = openRecording, !deletions.hiddenIDs.contains(recording.id) {
            NotePage(recording: recording)
                .id(recording.id)
        } else {
            WelcomeView(model: model)
        }
    }

    // MARK: Opening notes

    private func open(_ recording: Recording) {
        showsLive = false
        openNoteID = recording.id
        openRecording = recording
    }

    private func open(id: UUID) {
        showsLive = false
        openNoteID = id
        openRecording = model.recordings.first { $0.id == id }
    }

    /// Keeps the open page current, and opens the newest note on launch.
    private func syncOpenNote(with recordings: [Recording]) {
        if let id = openNoteID, let fresh = recordings.first(where: { $0.id == id }) {
            openRecording = fresh
        }
        #if DEBUG
        // `-LSDebugNoNote YES`: nothing opens, the welcome page stays.
        if UserDefaults.standard.bool(forKey: "LSDebugNoNote") { didOpenInitialNote = true }
        #endif
        if !didOpenInitialNote, openNoteID == nil, searchText.isEmpty,
           let newest = NoteSection.group(visibleRecordings).first?.items.first {
            didOpenInitialNote = true
            open(newest)
        }
        #if DEBUG
        applyDebugState()
        #endif
    }

    #if DEBUG
    /// `-LSDebugOpenNote <title substring>` opens a note; `-LSDebugEditMode YES`
    /// starts in Edit mode. For screenshots without synthesized clicks.
    private func applyDebugState() {
        guard !didApplyDebugState, !visibleRecordings.isEmpty else { return }
        didApplyDebugState = true
        let defaults = UserDefaults.standard
        if let query = defaults.string(forKey: "LSDebugOpenNote"), !query.isEmpty,
           let match = visibleRecordings.first(where: { $0.displayTitle.contains(query) }) {
            open(match)
        }
        if defaults.bool(forKey: "LSDebugEditMode") { isEditing = true }
        if defaults.bool(forKey: "LSDebugMiniRecorder") { MiniRecorder.shared.show(byUser: true) }
        if defaults.bool(forKey: "LSDebugOpenSettings") { NotificationCenter.default.post(name: .openSettings, object: nil) }
        if let scenario = defaults.string(forKey: "LSDebugScenario") { runDebugScenario(scenario) }
    }

    /// `-LSDebugScenario delete|deleteUndo`: Edit, check the two oldest notes,
    /// ask to delete, confirm (and undo). Timed for window screenshots.
    private func runDebugScenario(_ name: String) {
        let targets = Array(NoteSection.group(visibleRecordings).flatMap(\.items).suffix(2))
        guard targets.count == 2 else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            isEditing = true
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            checked = Set(targets.map(\.id))
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            requestDelete(checkedRecordings())
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            DialogCenter.shared.debugFinish(confirmed: true)
            guard name == "deleteUndo" else { return }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            ToastCenter.shared.debugPerformAction()
        }
    }
    #endif

    // MARK: Search

    private func performSearch(_ query: String) {
        searchTask?.cancel()
        if query.isEmpty {
            model.search(query: "")
            return
        }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            model.search(query: query)
        }
    }

    // MARK: Edit mode & deletion

    private func checkedRecordings() -> [Recording] {
        let loaded = visibleRecordings.filter { checked.contains($0.id) }
        let loadedIDs = Set(loaded.map(\.id))
        let extra = checked.subtracting(loadedIDs).compactMap { selectAllPool[$0] }
        return loaded + extra
    }

    private func selectAll() {
        checked = Set(visibleRecordings.map(\.id))
        guard model.canLoadMore else { return }
        Task {
            let all = await model.allMatchingRecordings().filter { !deletions.hiddenIDs.contains($0.id) }
            selectAllPool = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            if isEditing { checked = Set(all.map(\.id)) }
        }
    }

    /// One note goes at once (Undo is in the toast); several ask first.
    private func requestDelete(_ recordings: [Recording]) {
        guard !recordings.isEmpty else { return }
        if recordings.count == 1 {
            commitDelete(recordings)
        } else {
            DialogCenter.shared.present(.init(
                title: String(localized: "Delete \(recordings.count) notes?"),
                message: String(localized: "Their recordings are deleted and their Markdown files are moved to the Trash. You can undo right after."),
                confirmTitle: String(localized: "Delete"),
                isDestructive: true,
                onConfirm: { commitDelete(recordings) }
            ))
        }
    }

    private func commitDelete(_ recordings: [Recording]) {
        let ids = Set(recordings.map(\.id))
        // If the open note goes, open its neighbour (like Notes), else nothing.
        if let current = openNoteID, ids.contains(current) {
            let ordered = NoteSection.group(visibleRecordings).flatMap(\.items)
            if let index = ordered.firstIndex(where: { $0.id == current }),
               let next = ordered[index...].first(where: { !ids.contains($0.id) })
                   ?? ordered[..<index].last(where: { !ids.contains($0.id) }) {
                open(next)
            } else {
                openNoteID = nil
                openRecording = nil
            }
        }
        DeletionCenter.shared.delete(recordings)
        checked = []
        // Deleting finishes the selection, as in Mail and Notes.
        if isEditing {
            withAnimation(reduceMotion ? nil : LS.easeOut(0.2)) { isEditing = false }
        }
    }
}

/// Shown when nothing is selected: one clear action and two quiet hints.
struct WelcomeView: View {
    @ObservedObject var model: ContentViewModel

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            switch model.state {
            case .recording:
                Button { model.startDecoding() } label: { RecordGlyph(kind: .stop, size: 72) }
                    .buttonStyle(PressableStyle(scale: 0.95))
                    .help("Stop and save")
                    .accessibilityLabel("Stop and save")
                VStack(spacing: 8) {
                    RecordingClock(meter: model.meter, isPaused: model.isPaused, isStarting: model.isSlowToStart,
                                   font: .system(size: 30, weight: .semibold, design: .rounded).monospacedDigit())
                    WaveformView(meter: model.meter, bars: 28, barWidth: 3, spacing: 3, height: 26, isPaused: model.isPaused)
                }
                Button(model.isPaused ? "Resume" : "Pause") { model.togglePause() }
                    .buttonStyle(PillButtonStyle(tint: .primary, isProminent: false))
            case .connecting, .decoding:
                ProgressView().controlSize(.regular).frame(height: 72)
                Text(model.state == .connecting ? "Connecting to microphone…" : "Saving…")
                    .foregroundStyle(.secondary)
            default:
                Button { model.startRecording() } label: { RecordGlyph(kind: .record, size: 72) }
                    .buttonStyle(PressableStyle(scale: 0.95))
                    .disabled(model.microphoneService.availableMicrophones.isEmpty)
                    .onHover { if $0 { AudioRecorder.shared.warmUp() } }
                    .help("Start recording")
                    .accessibilityLabel("Start recording")
                Text("New Recording")
                    .font(.system(size: 17, weight: .semibold))
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 8) {
                        Image(systemName: "pip").frame(width: 18)
                        if let shortcut = ShortcutHint.currentShortcut {
                            KeyHint(text: shortcut)
                        }
                        Text("Mini recorder, from any app")
                    }
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.down.doc").frame(width: 18)
                        Text("Drop audio or text files here to import")
                    }
                }
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .padding(.top, 6)
            }
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}
