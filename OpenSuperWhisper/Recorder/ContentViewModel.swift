import AVFoundation
import AppKit
import Combine
import Foundation
import SwiftUI

/// Live values of the running recording (elapsed time, input level). Kept out of
/// ContentViewModel so that ticking 15 times a second only redraws the small
/// recorder views, not the whole note list.
@MainActor
final class RecordingMeter: ObservableObject {
    static let barCount = 28
    @Published private(set) var seconds: TimeInterval = 0
    @Published private(set) var levels: [Float] = Array(repeating: 0, count: barCount)

    func update(seconds: TimeInterval, level: Float?) {
        if Int(seconds * 10) != Int(self.seconds * 10) { self.seconds = seconds }
        if let level {
            var next = levels
            next.removeFirst()
            next.append(level)
            levels = next
        }
    }

    func reset() {
        seconds = 0
        levels = Array(repeating: 0, count: Self.barCount)
    }
}

/// The one recording session of the app. The main window and the mini recorder
/// are two views of it: start in one, pause or stop in the other.
@MainActor
class ContentViewModel: ObservableObject {
    static let shared = ContentViewModel()

    enum Origin { case mainWindow, miniRecorder }

    @Published var state: RecordingState = .idle
    @Published private(set) var isPaused = false
    @Published var isBlinking = false
    @Published var recorder: AudioRecorder = .shared
    @Published var transcriptionService = TranscriptionService.shared
    @Published var transcriptionQueue = TranscriptionQueue.shared
    @Published var recordingStore = RecordingStore.shared
    @Published var recordings: [Recording] = []
    @Published var isLoadingMore = false
    @Published var canLoadMore = true
    @Published var recordingDuration: TimeInterval = 0
    @Published var microphoneService = MicrophoneService.shared
    @Published var shouldClearSearch = false
    /// The note created by the last finished recording (selected in the list,
    /// offered as "Open" in the mini recorder).
    @Published private(set) var lastSavedRecordingID: UUID?

    let meter = RecordingMeter()

    @Published private(set) var loadingError: String?
    private var pageTask: Task<Void, Never>?
    private var pageRequestID: UUID?
    private let fetchPage: (String, Int, Int) async throws -> [Recording]
    private var currentPage = 0
    private let pageSize = 100
    private(set) var currentSearchQuery = ""
    private var recordingSessionID: UUID?
    private var recordingStartedAt: Date?
    private var meterTimer: Timer?
    private var startWatchdog: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()

    init(fetchPage: ((String, Int, Int) async throws -> [Recording])? = nil) {
        self.fetchPage = fetchPage ?? { query, limit, offset in
            if query.isEmpty {
                return try await RecordingStore.shared.fetchRecordings(limit: limit, offset: offset)
            }
            return try await RecordingStore.shared.searchRecordingsAsync(query: query, limit: limit, offset: offset)
        }
        recorder.$startFailure
            .compactMap { $0 }
            .sink { [weak self] failure in
                guard let self, self.recordingSessionID == failure.sessionID else { return }
                self.resetAfterRecordingFailure()
                AppErrorCenter.shared.report(String(localized: "Recording failed"), message: failure.message)
            }
            .store(in: &cancellables)

        recorder.$isConnecting
            .receive(on: RunLoop.main)
            .sink { [weak self] isConnecting in
                guard let self = self else { return }
                if isConnecting && self.recorder.isConnecting && RecordingSessionController.shared.isCapturing && self.state != .decoding {
                    self.state = .connecting
                    self.stopMeter()
                }
            }
            .store(in: &cancellables)

        recorder.$isRecording
            .receive(on: RunLoop.main)
            .sink { [weak self] isRecording in
                guard let self = self else { return }
                if isRecording && self.recorder.isRecording && RecordingSessionController.shared.isCapturing && self.state != .decoding {
                    self.state = .recording
                    self.startMeter()
                } else if !isRecording && !self.recorder.isRecording && self.state == .recording {
                    self.state = .idle
                    self.isPaused = false
                    self.stopMeter()
                    self.recordingDuration = 0
                }
            }
            .store(in: &cancellables)

        recorder.$resumeFailure
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] message in
                guard let self, self.state == .recording else { return }
                // Keep what was recorded: finish and transcribe it.
                self.isPaused = false
                self.startDecoding()
                AppErrorCenter.shared.report(
                    String(localized: "The recording could not continue"),
                    message: String(localized: "What was recorded before the pause is saved and being transcribed.\n\(message)")
                )
            }
            .store(in: &cancellables)
    }

    // MARK: - Library

    func loadInitialData() {
        search(query: "")
    }

    func loadMore() {
        guard !isLoadingMore && canLoadMore else { return }
        isLoadingMore = true
        loadingError = nil
        let id = UUID()
        pageRequestID = id
        let page = currentPage
        let query = currentSearchQuery
        let limit = pageSize
        pageTask = Task {
            defer {
                if pageRequestID == id {
                    isLoadingMore = false
                    pageTask = nil
                }
            }
            do {
                let result = try await fetchPage(query, limit, page * limit)
                try Task.checkCancellation()
                guard pageRequestID == id else { return }
                if page == 0 { recordings = result }
                else { recordings.append(contentsOf: result) }
                canLoadMore = result.count == limit
                currentPage = page + 1
            } catch {
                guard pageRequestID == id, !Task.isCancelled else { return }
                loadingError = error.localizedDescription
            }
        }
    }

    /// Every recording matching the current search, not only the loaded pages
    /// (used by Select All).
    func allMatchingRecordings() async -> [Recording] {
        var result: [Recording] = []
        var offset = 0
        let limit = 500
        while true {
            guard let page = try? await fetchPage(currentSearchQuery, limit, offset) else { break }
            result.append(contentsOf: page)
            if page.count < limit { break }
            offset += limit
        }
        return result
    }

    func search(query: String) {
        pageTask?.cancel()
        pageRequestID = nil
        isLoadingMore = false
        currentSearchQuery = query
        currentPage = 0
        canLoadMore = true
        recordings = []
        loadMore()
    }

    /// Reloads the visible pages in place (no flash of an empty list).
    func refresh() {
        pageTask?.cancel()
        let query = currentSearchQuery
        let limit = max(pageSize, recordings.count)
        let id = UUID()
        pageRequestID = id
        isLoadingMore = true
        pageTask = Task {
            defer {
                if pageRequestID == id {
                    isLoadingMore = false
                    pageTask = nil
                }
            }
            do {
                let result = try await fetchPage(query, limit, 0)
                try Task.checkCancellation()
                guard pageRequestID == id else { return }
                recordings = result
                canLoadMore = result.count == limit
                currentPage = max(1, limit / pageSize)
            } catch {
                guard pageRequestID == id, !Task.isCancelled else { return }
                loadingError = error.localizedDescription
            }
        }
    }

    func handleProgressUpdate(id: UUID, transcription: String?, progress: Float, status: RecordingStatus, isRegeneration: Bool?) {
        if let index = recordings.firstIndex(where: { $0.id == id }) {
            if let transcription = transcription {
                recordings[index].transcription = transcription
            }
            recordings[index].progress = progress
            recordings[index].status = status
            if let isRegeneration = isRegeneration {
                recordings[index].isRegeneration = isRegeneration
            }
        }
    }

    func deleteRecording(_ recording: Recording) {
        recordingStore.deleteRecording(recording)
    }

    func deleteAllRecordings() {
        recordingStore.deleteAllRecordings()
    }

    // MARK: - Recording

    var isRecording: Bool {
        recorder.isRecording
    }

    /// True from pressing Record until the audio is handed to transcription.
    var hasActiveSession: Bool {
        state == .recording || state == .connecting
    }

    func resetAfterRecordingFailure() {
        startWatchdog?.cancel()
        RecordingSessionController.shared.finish(recordingSessionID)
        recordingSessionID = nil
        state = .idle
        isPaused = false
        stopMeter()
        recordingDuration = 0
    }

    /// Injectable for tests.
    static var microphoneAuthorization: () -> AVAuthorizationStatus = {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    func startRecording(origin: Origin = .mainWindow) {
        guard microphoneService.getActiveMicrophone() != nil else { return }
        // Catch missing permission here: otherwise the engine starts on silence
        // and the start watchdog reports "macOS audio is not responding".
        switch Self.microphoneAuthorization() {
        case .authorized:
            break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                guard granted else { return }
                Task { @MainActor in self.startRecording(origin: origin) }
            }
            return
        default:
            AppErrorCenter.shared.report(
                String(localized: "Microphone is off"),
                message: String(localized: "Microphone access is off. Turn on LiteScribe in System Settings.")
            )
            return
        }
        guard let id = RecordingSessionController.shared.begin(stop: { self.saveRecording() }) else { return }
        recordingSessionID = id
        isPaused = false
        lastSavedRecordingID = nil
        recordingStartedAt = Date()
        meter.reset()

        if microphoneService.isActiveMicrophoneRequiresConnection() {
            state = .connecting
            stopMeter()
            recordingDuration = 0
        } else {
            state = .recording
            recordingDuration = 0
            startMeter()
        }

        recorder.startRecording(sessionID: id)
        watchStart(of: id)

        // The mini recorder follows every recording (it can be hidden).
        if AppPreferences.shared.showMiniRecorderWhileRecording {
            MiniRecorder.shared.show()
        }
    }

    func pauseRecording() {
        guard state == .recording, !isPaused else { return }
        isPaused = true
        recorder.pauseRecording()
    }

    func resumeRecording() {
        guard state == .recording, isPaused else { return }
        isPaused = false
        recorder.resumeRecording()
    }

    /// The mini recorder showed "Saved" long enough.
    func acknowledgeSavedRecording() {
        lastSavedRecordingID = nil
    }

    func togglePause() {
        isPaused ? resumeRecording() : pauseRecording()
    }

    /// Stops and saves. The note appears in the list right away and is
    /// transcribed in the background.
    func startDecoding() {
        if RecordingSessionController.shared.hasSession {
            RecordingSessionController.shared.requestStop()
        }
    }

    /// Throws the recording away (after the user confirmed).
    func discardRecording() {
        guard hasActiveSession else { return }
        recorder.cancelRecording()
        resetAfterRecordingFailure()
    }

    private func saveRecording() {
        state = .decoding
        isPaused = false
        stopMeter()
        let startedAt = recordingStartedAt ?? Date()
        recordingStartedAt = nil

        Task { [weak self] in
            guard let self = self else { return }
            let sessionID = self.recordingSessionID
            defer {
                RecordingSessionController.shared.finish(sessionID)
                self.recordingSessionID = nil
                self.state = .idle
                self.recordingDuration = 0
                self.meter.reset()
            }
            guard let audio = await self.stopRecordingWithTimeout() else { return }

            // Pure digital silence means the microphone delivered nothing
            // (usually a denied permission or a disconnected device).
            if audio.duration > 3, audio.samples.allSatisfy({ $0 == 0 }) {
                try? FileManager.default.removeItem(at: audio.url)
                AppErrorCenter.shared.report(
                    String(localized: "No sound was recorded"),
                    message: String(localized: "The microphone delivered only silence. Check System Settings → Privacy & Security → Microphone for LiteScribe, and the selected input device.")
                )
                return
            }

            let id = UUID()
            let recording = Recording(
                id: id,
                timestamp: startedAt,
                fileName: Recording.fileName(for: id),
                transcription: "",
                duration: audio.duration,
                status: .pending,
                progress: 0,
                sourceFileURL: nil
            )
            do {
                try self.recorder.moveTemporaryRecording(from: audio.url, to: recording.url)
                var queued = recording
                queued.sourceFileURL = recording.url.path
                do { try await self.recordingStore.addRecordingSync(queued) }
                catch { throw PreservedAudioError(url: recording.url, underlying: error) }

                if !self.currentSearchQuery.isEmpty {
                    self.shouldClearSearch = true
                    self.currentSearchQuery = ""
                }
                if !self.recordings.contains(where: { $0.id == id }) {
                    self.recordings.insert(queued, at: 0)
                }
                self.lastSavedRecordingID = id
                TranscriptionQueue.shared.startProcessingQueue()
            } catch {
                let source = (error as? PreservedAudioError)?.url ?? audio.url
                await self.recordingStore.preserveFailedDictation(RecordedAudio(url: source, samples: audio.samples), error: error)
            }
        }
    }

    // MARK: - Watchdogs
    // When macOS audio (coreaudiod) stops responding, AVAudioEngine calls can
    // block forever. The UI must not claim to be recording, or sit on
    // "Saving…", in that case.

    private func watchStart(of sessionID: UUID) {
        startWatchdog?.cancel()
        startWatchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard let self, !Task.isCancelled, self.recordingSessionID == sessionID,
                  self.state == .recording, !self.recorder.isRecording else { return }
            self.resetAfterRecordingFailure()
            AppErrorCenter.shared.report(
                String(localized: "The microphone did not start"),
                message: String(localized: "macOS audio is not responding. Try again; if it keeps happening, restart your Mac.")
            )
        }
    }

    private func stopRecordingWithTimeout(seconds: Double = 15) async -> RecordedAudio? {
        let gate = StopGate()
        return await withCheckedContinuation { continuation in
            gate.continuation = continuation
            Task { @MainActor in
                let audio = await self.recorder.stopRecording()
                gate.resume(audio)
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if gate.resume(nil) {
                    AppErrorCenter.shared.report(
                        String(localized: "The recording could not be saved"),
                        message: String(localized: "macOS audio stopped responding. Restart your Mac to make recording work again.")
                    )
                }
            }
        }
    }

    // MARK: - Meter

    private func startMeter() {
        guard meterTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let stats = self.recorder.liveStats()
                self.meter.update(seconds: stats.seconds, level: self.isPaused ? 0 : stats.level)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    private func stopMeter() {
        meterTimer?.invalidate()
        meterTimer = nil
        isBlinking = false
    }
}

/// Resumes a continuation once: whichever of "stopped" or "timed out" comes first.
@MainActor
private final class StopGate {
    var continuation: CheckedContinuation<RecordedAudio?, Never>?

    @discardableResult
    func resume(_ audio: RecordedAudio?) -> Bool {
        guard let continuation else { return false }
        self.continuation = nil
        continuation.resume(returning: audio)
        return true
    }
}
