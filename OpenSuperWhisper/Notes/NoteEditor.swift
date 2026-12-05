import AppKit
import AVFoundation
import Combine
import NaturalLanguage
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

/// The translation of a note, sentence by sentence. Keyed by the sentence's
/// own words, so correcting one sentence leaves every other translation
/// where it is, and a highlight or bold changes nothing.
struct SentenceTranslations: Codable, Equatable {
    var language = ""
    var pairs: [String: String] = [:]

    static func key(_ sentence: String) -> String {
        NoteMarkup.stripped(sentence).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The translation to show under a sentence: none when there is none, or
    /// when the sentence already is in the language asked for.
    func translation(of sentence: String) -> String? {
        let key = Self.key(sentence)
        guard let text = pairs[key], !text.isEmpty, text != key else { return nil }
        return text
    }

    /// The pairs of the sentences still in `text`, and the translation as
    /// one text (what is copied and exported).
    func fitted(to text: String) -> (kept: SentenceTranslations, whole: String) {
        let source = text as NSString
        var kept = SentenceTranslations(language: language)
        var whole = ""
        for sentence in NoteSentences.split(text) {
            let words = source.substring(with: sentence.range)
            let key = Self.key(words)
            if let translated = pairs[key] { kept.pairs[key] = translated }
            let shown = pairs[key] ?? key
            whole += shown
            let gap = source.substring(with: sentence.gap)
            whole += gap.isEmpty && shown.unicodeScalars.last.map({ $0.isASCII }) == true ? " " : gap
        }
        return (kept, whole.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

@MainActor
final class NoteEditorModel: ObservableObject {
    enum SaveState: Equatable {
        case saved, pending, saving
        case failed(String)
    }

    let id: UUID
    @Published private(set) var recording: Recording
    /// The transcript as it is edited: its words and where they are
    /// highlighted or bold. Every place in it (a sentence, a find match, an
    /// audio position) is an offset in its words.
    var content: NoteText {
        get { held }
        set {
            objectWillChange.send()
            held = newValue
            scheduleSave()
        }
    }
    private var held: NoteText
    private var announcement: DispatchWorkItem?
    /// The transcript's words.
    var transcript: String { content.text }

    /// What was just typed in the transcript. The note has it at once (it is
    /// saved, searched and translated from here); the page hears of it a
    /// moment after the last key. Rebuilding the page for every key cost
    /// more than the key itself (22 ms of processor time a key, whatever the
    /// length of the note).
    func typed(_ note: NoteText) {
        guard note != held else { return }
        held = note
        scheduleSave()
        announcement?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.objectWillChange.send() }
        announcement = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.typingPause, execute: work)
    }
    static let typingPause: TimeInterval = 0.25
    @Published var annotation: String { didSet { scheduleSave() } }
    @Published var translation: String { didSet { scheduleSave() } }
    @Published var translationLanguage: String { didSet { scheduleSave() } }
    @Published var title: String { didSet { scheduleSave() } }
    @Published private(set) var saveState: SaveState = .saved

    let transcriptHandle = TextViewHandle()
    let translationHandle = TextViewHandle()
    let player: EditorAudioPlayer?

    /// Where the transcript's words are in the recording; nil for notes
    /// transcribed before timings existed, and for imported text.
    @Published var timings: TranscriptTimings?
    /// What the Translation tab shows under each sentence.
    @Published private(set) var sentenceTranslations = SentenceTranslations()

    #if DEBUG
    /// The note opened last (measurement harness).
    static weak var debugLatest: NoteEditorModel?
    /// What the speech model returned for the last part transcribed again.
    static var debugLastPartial: String?
    #endif
    /// The part of the transcript being transcribed again, if any.
    @Published private(set) var partial: NSRange?
    private var partialTask: Task<Void, Never>?

    /// What the database holds: the transcript as read from it, and the
    /// Markdown it was read from. A note that is only opened is never written
    /// back, however its Markdown is spelled.
    private var saved: (transcript: NoteText, markdown: String, annotation: String, translation: String, language: String, title: String)
    private var saveTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var isClosed = false

    private final class Weak {
        weak var model: NoteEditorModel?
        init(_ model: NoteEditorModel) { self.model = model }
    }
    private static var open: [Weak] = []

    /// Saves every note that is open, with whatever was typed last: the
    /// app is about to quit, and a save waits most of a second after a key.
    static func saveAllOpen() async {
        for model in open.compactMap(\.model) where !model.isClosed {
            model.saveTask?.cancel()
            await model.saveNow()
        }
    }

    init(recording: Recording) {
        id = recording.id
        self.recording = recording
        let content = NoteText(markdown: recording.transcription)
        self.held = content
        annotation = recording.annotation
        translation = recording.translation
        translationLanguage = recording.translationLanguage
        title = recording.title
        saved = (content, recording.transcription, recording.annotation, recording.translation, recording.translationLanguage, recording.title)
        player = FileManager.default.fileExists(atPath: recording.url.path)
            ? EditorAudioPlayer(url: recording.url, duration: recording.duration) : nil

        NotificationCenter.default.publisher(for: RecordingStore.recordingsDidUpdateNotification)
            .merge(with: NotificationCenter.default.publisher(for: RecordingStore.recordingProgressDidUpdateNotification))
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in Task { await self?.reload() } }
            .store(in: &cancellables)

        #if DEBUG
        Self.debugLatest = self
        #endif
        Self.open.removeAll { $0.model == nil }
        Self.open.append(Weak(self))
        transcriptHandle.menuItems = { [weak self] index, selection in
            self?.transcriptMenuItems(at: index, selection: selection) ?? []
        }
        Task { [weak self] in
            await self?.loadTimings()
            await self?.loadSentenceTranslations()
        }
    }

    /// While the recording, or a part of it, is being transcribed again the
    /// transcript is read-only.
    var isLocked: Bool { recording.isPending || partial != nil }

    // MARK: Timings

    private func loadSentenceTranslations() async {
        guard let data = try? await RecordingStore.shared.extras(.translations, for: id),
              let value = try? JSONDecoder().decode(SentenceTranslations.self, from: data) else { return }
        sentenceTranslations = value
    }

    func setSentenceTranslations(_ value: SentenceTranslations) {
        guard value != sentenceTranslations else { return }
        sentenceTranslations = value
        #if DEBUG
        // Screenshots inject sample text without touching the database.
        if UserDefaults.standard.bool(forKey: "LSDebugNoSave") { return }
        #endif
        let id = id
        let data = value.pairs.isEmpty ? nil : try? JSONEncoder().encode(value)
        Task { try? await RecordingStore.shared.setExtras(data, .translations, for: id) }
    }

    private func loadTimings() async {
        let data = try? await RecordingStore.shared.extras(.timings, for: id)
        timings = data.flatMap { try? JSONDecoder().decode(TranscriptTimings.self, from: $0) }
    }

    /// The moment in the recording for a place (UTF-16 offset) in the transcript.
    func audioTime(at offset: Int) -> TimeInterval? {
        guard let player, player.isAvailable else { return nil }
        return timings?.time(at: offset, in: transcript).map { min($0, max(0, player.duration - 0.1)) }
    }

    /// Where every one of these places is in the recording.
    func audioTimes(at offsets: [Int]) -> [TimeInterval?] {
        guard let player, player.isAvailable, let timings else { return offsets.map { _ in nil } }
        let limit = max(0, player.duration - 0.1)
        return timings.times(at: offsets, in: transcript).map { $0.map { min($0, limit) } }
    }

    func playAudio(from time: TimeInterval) {
        guard let player, player.isAvailable else { return }
        player.seek(to: time)
        if !player.isPlaying { player.toggle() }
    }

    var canTranscribeAgain: Bool { !recording.isTextImport && !isLocked }

    /// The note's commands for a right-click in the transcript.
    func transcriptMenuItems(at index: Int, selection: NSRange) -> [NSMenuItem] {
        var items: [NSMenuItem] = []
        let recording = recording
        if let time = audioTime(at: index) {
            items.append(ActionMenuItem(
                title: String(localized: "Jump Audio to Here (\(RecordingStatusLine.clock(time)))"),
                systemImage: "play.circle"
            ) { [weak self] in self?.playAudio(from: time) })
        } else if timings == nil, canTranscribeAgain, player?.isAvailable == true, !transcript.isEmpty {
            // Notes from before timings existed get them by transcribing again.
            items.append(ActionMenuItem(
                title: String(localized: "Transcribe Again to Add Timestamps"),
                systemImage: "clock.arrow.circlepath"
            ) { TranscribeAgain.request(recording) })
        }
        if canTranscribeAgain, selection.length > 0,
           let span = timings?.span(of: Self.sentences(touching: selection, in: transcript), in: transcript) {
            let from = RecordingStatusLine.clock(span.time.lowerBound)
            let to = RecordingStatusLine.clock(span.time.upperBound)
            items.append(ActionMenuItem(
                title: String(localized: "Transcribe This Part Again (\(from)–\(to))"),
                systemImage: "arrow.triangle.2.circlepath"
            ) { [weak self] in self?.transcribeAgain(selection: selection) })
        }
        if canTranscribeAgain, !transcript.isEmpty {
            items.append(ActionMenuItem(
                title: String(localized: "Transcribe Whole Note Again"),
                systemImage: "arrow.clockwise"
            ) { TranscribeAgain.request(recording) })
        }
        // A mark goes on what is selected (a right-click selects the word
        // under the pointer when nothing else is).
        if !isLocked, selection.length > 0, content.hasWords(in: selection) {
            if !items.isEmpty { items.append(.separator()) }
            let handle = transcriptHandle
            let state = handle.markState
            for (kind, isOn, on, off, symbol) in [
                (NoteMarkup.Kind.highlight, state.isHighlighted, String(localized: "Highlight"), String(localized: "Remove Highlight"), "highlighter"),
                (NoteMarkup.Kind.bold, state.isBold, String(localized: "Bold"), String(localized: "Remove Bold"), "bold"),
            ] {
                items.append(ActionMenuItem(title: isOn ? off : on, systemImage: symbol) {
                    handle.toggleMarkup(kind, selection: selection)
                })
            }
        }
        return items
    }

    /// The whole sentences a selection touches. A few words cut out of a
    /// sentence are too little audio to transcribe well.
    static func sentences(touching selection: NSRange, in text: String) -> NSRange {
        NoteSentences.touching(selection, in: text)
    }

    /// Transcribes the sentences a selection touches again and puts the new
    /// text in their place. The rest of the note, corrections included, stays.
    func transcribeAgain(selection: NSRange) {
        let sentences = Self.sentences(touching: selection, in: transcript)
        guard canTranscribeAgain, let timings, let span = timings.span(of: sentences, in: transcript) else { return }
        let source = recording.url
        // Two seconds more on both sides: the sentences are then whole in the
        // audio, and `TranscriptStitch` keeps only what belongs to them.
        let time = max(0, span.time.lowerBound - 2)...(span.time.upperBound + 2)
        // "Auto" decodes Chinese and English alike in Chinese mode: right for
        // a lecture, but it turns a short English passage into Chinese. The
        // words being replaced say which language this part is in.
        var settings = Settings()
        let old = (transcript as NSString).substring(with: sentences)
        if settings.selectedLanguage == "auto", !old.unicodeScalars.contains(where: TranslationPlanner.isHanOrKana),
           NLLanguageRecognizer.dominantLanguage(for: old) == .english {
            settings.selectedLanguage = "en"
            if settings.initialPrompt == TranscriptionDefaults.chineseEnglishPrompt { settings.initialPrompt = "" }
        }
        partial = sentences
        transcriptHandle.reveal(sentences, select: true)
        partialTask = Task { [weak self] in
            defer { self?.partial = nil }
            do {
                let result = try await TranscriptionService.shared.transcribeRange(url: source, range: time, settings: settings)
                guard let self, !Task.isCancelled else { return }
                // Read-only meanwhile, so the range still holds.
                let part = TranscriptStitch.part(of: result.text, replacing: sentences, in: self.transcript)
                #if DEBUG
                Self.debugLastPartial = result.text
                #endif
                let old = (self.transcript as NSString).substring(with: sentences)
                let text = TranscriptStitch.keepingEndMark(
                    of: old, in: (result.text as NSString).substring(with: part).trimmingCharacters(in: .whitespacesAndNewlines))
                guard !text.isEmpty else {
                    AppErrorCenter.shared.report(String(localized: "Nothing was changed"),
                                                 message: String(localized: "No speech was detected in this part of the recording."))
                    return
                }
                let inserted = TranscriptTimings.make(text: result.text, segments: result.segments)?.slice(part)
                let updated = timings.replacing(sentences, in: self.transcript, with: text, inserted: inserted)
                // A highlighted sentence stays highlighted (NoteText.replacing;
                // the editor follows the same rule). Through the editor when
                // it is on screen: one step for ⌘Z.
                let replaced = self.content.replacing(sentences, with: text)
                if !self.transcriptHandle.replaceWhileLocked(sentences, with: text, actionName: String(localized: "Transcribe Again"))
                    || self.transcript != replaced.text {
                    self.content = replaced
                }
                self.timings = updated
                try? await RecordingStore.shared.setExtras(try? JSONEncoder().encode(updated), .timings, for: self.id)
            } catch is CancellationError {
            } catch {
                AppErrorCenter.shared.report(String(localized: "This part could not be transcribed again"), error: error)
            }
        }
    }


    var hasUnsavedChanges: Bool {
        content != saved.transcript || annotation != saved.annotation
            || translation != saved.translation || translationLanguage != saved.language
            || titleToSave != saved.title
    }

    /// The title as it is stored: nothing while it is still the automatic
    /// one (the title field holds that as text while it has the keyboard).
    private var titleToSave: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines) == recording.automaticTitle ? "" : title
    }

    private func scheduleSave() {
        guard !isClosed, hasUnsavedChanges else { return }
        #if DEBUG
        // Screenshots inject sample text without touching the database.
        if UserDefaults.standard.bool(forKey: "LSDebugNoSave") { return }
        #endif
        // (Setting it again would rebuild the page again, for every key.)
        if saveState != .pending { saveState = .pending }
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
        let snapshot = (content, annotation, translation, translationLanguage, titleToSave)
        // Written as Markdown only when the transcript itself changed.
        let markdown = (snapshot.0 != saved.transcript && !isLocked) ? snapshot.0.markdown : nil
        saveState = .saving
        do {
            try await RecordingStore.shared.saveEdits(
                id,
                transcription: markdown,
                annotation: snapshot.1 != saved.annotation ? snapshot.1 : nil,
                translation: snapshot.2 != saved.translation ? snapshot.2 : nil,
                translationLanguage: snapshot.3 != saved.language ? snapshot.3 : nil,
                title: snapshot.4 != saved.title ? snapshot.4 : nil
            )
            if let markdown {
                saved.transcript = snapshot.0
                saved.markdown = markdown
            }
            saved.annotation = snapshot.1
            saved.translation = snapshot.2
            saved.language = snapshot.3
            saved.title = snapshot.4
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
        // A (re)transcription just finished: its timings were stored with it.
        if wasLocked && !fresh.isPending { await loadTimings() }
        if content == saved.transcript && (fresh.transcription != saved.markdown || wasLocked) && !fresh.isPending {
            let read = NoteText(markdown: fresh.transcription)
            saved.transcript = read
            saved.markdown = fresh.transcription
            if content != read { content = read }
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
///
/// The `AVAudioPlayer` lives on its own queue. Opening the file and starting
/// playback both talk to the audio system, which takes tens of milliseconds on
/// a good day and seconds on a bad one; on the main thread that froze the page
/// while a note opened and again when Play was pressed.
///
/// The playback position is published by `clock`, not by the player: it
/// changes several times a second, and only the time label and the scrubber
/// should be redrawn for it. Published by the player it rebuilt the whole
/// audio bar, whose speed menu made the window lay itself out again each time
/// (an eighth of a CPU core while listening).
@MainActor
final class PlaybackClock: ObservableObject {
    @Published fileprivate(set) var time: TimeInterval = 0
}

@MainActor
final class EditorAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var isPlaying = false
    let clock = PlaybackClock()
    var currentTime: TimeInterval {
        get { clock.time }
        set { clock.time = newValue }
    }
    @Published var rate: Float = 1.0 {
        didSet {
            let rate = rate
            queue.async { [box] in box.player?.rate = rate }
        }
    }
    @Published private(set) var duration: TimeInterval
    /// False once the file turned out to be unplayable.
    @Published private(set) var isAvailable = true

    private final class Box: @unchecked Sendable {
        /// Touched on `queue` only.
        var player: AVAudioPlayer?
    }

    private let box = Box()
    private let queue = DispatchQueue(label: "com.gary.LiteScribe.note-player", qos: .userInitiated)
    private var timer: Timer?

    #if DEBUG
    /// The player of the note opened last (performance scenarios play it).
    static weak var debugLatest: EditorAudioPlayer?
    #endif

    /// `duration`: what the library knows, shown until the file has been opened.
    init(url: URL, duration: TimeInterval = 0) {
        self.duration = max(0, duration)
        super.init()
        #if DEBUG
        Self.debugLatest = self
        #endif
        queue.async { [box, weak self] in
            let player = try? AVAudioPlayer(contentsOf: url)
            player?.enableRate = true
            player?.delegate = self
            box.player = player
            // No prepareToPlay(): it opens the output device. play() prepares on demand.
            let duration = player?.duration
            DispatchQueue.main.async {
                guard let self else { return }
                if let duration {
                    if duration != self.duration { self.duration = duration }
                } else {
                    self.isAvailable = false
                }
            }
        }
    }

    func toggle() {
        if isPlaying {
            isPlaying = false
            timer?.invalidate()
            queue.async { [box, weak self] in
                box.player?.pause()
                self?.publishTime(box.player?.currentTime)
            }
        } else {
            guard isAvailable else { return }
            AudioRecorder.shared.stopPlaying()
            isPlaying = true
            let rate = rate
            queue.async { [box, weak self] in
                box.player?.rate = rate
                guard box.player?.play() != true else { return }
                DispatchQueue.main.async {
                    self?.isPlaying = false
                    self?.timer?.invalidate()
                }
            }
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self, box, queue] _ in
                queue.async { self?.publishTime(box.player?.currentTime) }
            }
            timer?.tolerance = 0.05
        }
    }

    /// Any thread: shows where playback is. Only when the label or the
    /// scrubber would look different: the second changed, or the position
    /// moved by a visible step of the scrubber.
    private nonisolated func publishTime(_ time: TimeInterval?) {
        guard let time else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let shown = self.clock.time
                let step = max(0.2, self.duration / 600)
                if time.rounded(.down) != shown.rounded(.down) || abs(time - shown) >= step {
                    self.clock.time = time
                }
            }
        }
    }

    func seek(to time: TimeInterval) {
        let time = min(max(0, time), duration)
        currentTime = time
        queue.async { [box] in box.player?.currentTime = time }
    }

    func skip(_ seconds: TimeInterval) { seek(to: currentTime + seconds) }

    func stop() {
        isPlaying = false
        timer?.invalidate()
        queue.async { [box] in box.player?.stop() }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.isPlaying = false
            self.timer?.invalidate()
            self.currentTime = 0
        }
    }
}
