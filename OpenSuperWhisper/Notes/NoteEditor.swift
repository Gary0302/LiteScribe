import AppKit
import AVFoundation
import Combine
import SwiftUI

/// Editor windows are ordinary resizable windows, unlike the fixed-width main window.
final class NoteEditorWindow: NSWindow {}

// MARK: - Window management

@MainActor
enum NoteEditorWindows {
    private static var open: [UUID: (window: NoteEditorWindow, model: NoteEditorModel)] = [:]
    private static var closeObservers: [UUID: NSObjectProtocol] = [:]

    static func show(_ recording: Recording) {
        if let existing = open[recording.id] {
            existing.window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            return
        }
        let model = NoteEditorModel(recording: recording)
        let window = NoteEditorWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = recording.displayTitle
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 680, height: 420)
        // Explicit tint: the AccentColor asset is ignored unless the system accent is Multicolor.
        window.contentViewController = NSHostingController(rootView: NotePage(model: model).tint(LS.accent))
        window.setContentSize(NSSize(width: 920, height: 640))
        window.center()
        open[recording.id] = (window, model)

        let id = recording.id
        closeObservers[id] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                if let entry = open[id] {
                    entry.model.close()
                }
                open[id] = nil
                if let observer = closeObservers.removeValue(forKey: id) {
                    NotificationCenter.default.removeObserver(observer)
                }
            }
        }

        NSApplication.shared.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    static var hasVisibleEditor: Bool {
        open.values.contains { $0.window.isVisible }
    }
}

// MARK: - Model

@MainActor
final class NoteEditorModel: ObservableObject {
    enum SaveState: Equatable {
        case saved, pending, saving
        case failed(String)
    }

    let id: UUID
    @Published private(set) var recording: Recording
    @Published var transcript: String { didSet { scheduleSave() } }
    @Published var annotation: String { didSet { scheduleSave() } }
    @Published var translation: String { didSet { scheduleSave() } }
    @Published var translationLanguage: String { didSet { scheduleSave() } }
    @Published var title: String { didSet { scheduleSave() } }
    @Published private(set) var saveState: SaveState = .saved

    let transcriptHandle = TextViewHandle()
    let translationHandle = TextViewHandle()
    let player: EditorAudioPlayer?

    private var saved: (transcript: String, annotation: String, translation: String, language: String, title: String)
    private var saveTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var isClosed = false

    init(recording: Recording) {
        id = recording.id
        self.recording = recording
        transcript = recording.transcription
        annotation = recording.annotation
        translation = recording.translation
        translationLanguage = recording.translationLanguage
        title = recording.title
        saved = (recording.transcription, recording.annotation, recording.translation, recording.translationLanguage, recording.title)
        player = FileManager.default.fileExists(atPath: recording.url.path)
            ? EditorAudioPlayer(url: recording.url) : nil

        NotificationCenter.default.publisher(for: RecordingStore.recordingsDidUpdateNotification)
            .merge(with: NotificationCenter.default.publisher(for: RecordingStore.recordingProgressDidUpdateNotification))
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in Task { await self?.reload() } }
            .store(in: &cancellables)
    }

    /// While the recording is being (re)transcribed the transcript is read-only.
    var isLocked: Bool { recording.isPending }

    var hasUnsavedChanges: Bool {
        transcript != saved.transcript || annotation != saved.annotation
            || translation != saved.translation || translationLanguage != saved.language
            || title != saved.title
    }

    private func scheduleSave() {
        guard !isClosed, hasUnsavedChanges else { return }
        #if DEBUG
        // Screenshots inject sample text without touching the database.
        if UserDefaults.standard.bool(forKey: "LSDebugNoSave") { return }
        #endif
        saveState = .pending
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            await self?.saveNow()
        }
    }

    func saveNow() async {
        guard hasUnsavedChanges else { saveState = .saved; return }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "LSDebugNoSave") { return }
        #endif
        let snapshot = (transcript, annotation, translation, translationLanguage, title)
        saveState = .saving
        do {
            try await RecordingStore.shared.saveEdits(
                id,
                transcription: (snapshot.0 != saved.transcript && !isLocked) ? snapshot.0 : nil,
                annotation: snapshot.1 != saved.annotation ? snapshot.1 : nil,
                translation: snapshot.2 != saved.translation ? snapshot.2 : nil,
                translationLanguage: snapshot.3 != saved.language ? snapshot.3 : nil,
                title: snapshot.4 != saved.title ? snapshot.4 : nil
            )
            saved = (isLocked ? saved.transcript : snapshot.0, snapshot.1, snapshot.2, snapshot.3, snapshot.4)
            saveState = hasUnsavedChanges ? .pending : .saved
        } catch {
            saveState = .failed(error.localizedDescription)
        }
    }

    /// Picks up a finished re-transcription. Text the user is editing is never
    /// replaced: only fields without unsaved changes are refreshed.
    private func reload() async {
        guard !isClosed, let fresh = try? await RecordingStore.shared.fetchRecording(id: id) else { return }
        let wasLocked = recording.isPending
        recording = fresh
        if transcript == saved.transcript && (fresh.transcription != saved.transcript || wasLocked) && !fresh.isPending {
            saved.transcript = fresh.transcription
            transcript = fresh.transcription
        }
    }

    func close() {
        player?.stop()
        guard !isClosed else { return }
        saveTask?.cancel()
        Task { await saveNow(); isClosed = true }
    }

    var subtitle: String {
        var parts = [recording.timestamp.formatted(date: .abbreviated, time: .shortened)]
        if recording.duration > 0 { parts.append(NoteExporter.formatDuration(recording.duration)) }
        if recording.isTextImport { parts.append(String(localized: "Imported text")) }
        if let source = NoteExporter.importedSourceURL(for: recording) { parts.append(source.lastPathComponent) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Audio

/// Small player for listening while correcting: play/pause, ±5 s, scrubbing, speed.
@MainActor
final class EditorAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var isPlaying = false
    @Published var currentTime: TimeInterval = 0
    @Published var rate: Float = 1.0 { didSet { player?.rate = rate } }
    let duration: TimeInterval
    private let player: AVAudioPlayer?
    private var timer: Timer?

    init(url: URL) {
        player = try? AVAudioPlayer(contentsOf: url)
        duration = player?.duration ?? 0
        super.init()
        player?.enableRate = true
        player?.delegate = self
        // No prepareToPlay() here: it opens the output device, and when
        // coreaudiod is slow it blocked the main thread while the page opened
        // (the window froze before its first frame). play() prepares on demand.
    }

    var isAvailable: Bool { player != nil }

    func toggle() {
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            isPlaying = false
            timer?.invalidate()
        } else {
            AudioRecorder.shared.stopPlaying()
            player.rate = rate
            player.play()
            isPlaying = true
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let player = self.player else { return }
                    self.currentTime = player.currentTime
                }
            }
        }
    }

    func seek(to time: TimeInterval) {
        guard let player else { return }
        player.currentTime = min(max(0, time), duration)
        currentTime = player.currentTime
    }

    func skip(_ seconds: TimeInterval) { seek(to: currentTime + seconds) }

    func stop() {
        player?.stop()
        isPlaying = false
        timer?.invalidate()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.isPlaying = false
            self.timer?.invalidate()
            self.currentTime = 0
        }
    }
}
