import Foundation
import Combine

@MainActor
class TranscriptionQueue: ObservableObject {
    static let shared = TranscriptionQueue()

    @Published private(set) var isProcessing = false
    @Published private(set) var currentRecordingId: UUID?

    private let transcriptionService: TranscriptionService
    private let recordingStore: RecordingStore
    private var processingTask: Task<Void, Never>?
    private var currentOperationID: UUID?
    private var currentTranscriptionTask: Task<Void, Error>?
    private var cancelledRecordingIds: Set<UUID> = []
    private var progressCancellable: AnyCancellable?

    init(transcriptionService: TranscriptionService = .shared, recordingStore: RecordingStore = .shared) {
        self.transcriptionService = transcriptionService
        self.recordingStore = recordingStore
        setupProgressObserver()
    }
    
    private func setupProgressObserver() {
        progressCancellable = transcriptionService.$progress
            .sink { [weak self] newProgress in
                guard let self = self,
                      let recordingId = self.currentRecordingId,
                      let operationID = self.currentOperationID,
                      self.transcriptionService.activeOperationID == operationID,
                      newProgress > 0,
                      newProgress < 1.0 else { return }
                
                self.recordingStore.updateRecordingProgressTransient(
                    recordingId,
                    progress: newProgress,
                    status: self.transcriptionService.isPreparingModel ? .converting : .transcribing
                )
            }
    }

    func cancelRecording(_ recordingId: UUID) {
        cancelledRecordingIds.insert(recordingId)

        if currentRecordingId == recordingId, let operationID = currentOperationID {
            transcriptionService.cancelTranscription(operationID: operationID)
            currentTranscriptionTask?.cancel()
        }
    }

    func cancelRecordingAndWait(_ id: UUID) async {
        cancelRecording(id)
        if currentRecordingId == id { _ = await currentTranscriptionTask?.result }
    }

    func stopProcessingQueue() async {
        processingTask?.cancel()
        if let id = currentRecordingId { cancelRecording(id) }
        await processingTask?.value
    }

    private func isRecordingCancelled(_ recordingId: UUID) -> Bool {
        return cancelledRecordingIds.contains(recordingId)
    }

    private func clearCancellation(_ recordingId: UUID) {
        cancelledRecordingIds.remove(recordingId)
    }

    func startProcessingQueue() {
        guard !isProcessing else { return }

        isProcessing = true

        processingTask = Task {
            do {
                try await cleanupMissingFiles()
                try await processQueue()
            } catch is CancellationError {
            } catch {
                AppErrorCenter.shared.report(String(localized: "Transcription queue stopped"), error: error)
            }
            isProcessing = false
            processingTask = nil
        }
    }

    private func cleanupMissingFiles() async throws {
        let pendingRecordings = try recordingStore.getPendingRecordings()

        let recordingsToDelete = await Task.detached(priority: .utility) {
            var toDelete: [Recording] = []
            for recording in pendingRecordings {
                guard let sourceURLString = recording.sourceFileURL,
                      !sourceURLString.isEmpty else {
                    toDelete.append(recording)
                    continue
                }

                let sourceURL = URL(fileURLWithPath: sourceURLString)
                if !FileManager.default.fileExists(atPath: sourceURL.path) {
                    toDelete.append(recording)
                }
            }
            return toDelete
        }.value
        
        for recording in recordingsToDelete {
            try await recordingStore.deleteRecordingSync(recording, cancelTranscription: false)
        }
    }

    func addFileToQueue(url: URL) async {
        do {
            let durationInSeconds = await AudioUtil.audioDuration(url: url)

            let timestamp = Date()
            let id = UUID()
            let fileName = Recording.fileName(for: id)

            let recording = Recording(
                id: id,
                timestamp: timestamp,
                fileName: fileName,
                transcription: "",
                duration: durationInSeconds,
                status: .pending,
                progress: 0.0,
                sourceFileURL: url.path
            )

            try await recordingStore.addRecordingSync(recording)

            startProcessingQueue()
        } catch {
            AppErrorCenter.shared.report(String(localized: "File could not be queued"), error: error)
        }
    }

    func requeueRecording(_ recording: Recording) async {
        do { try await requeue(recording) }
        catch { AppErrorCenter.shared.report(String(localized: "Recording could not be queued"), error: error) }
    }

    private func requeue(_ recording: Recording) async throws {
        if recording.isTextImport {
            AppErrorCenter.shared.report(String(localized: "Nothing to transcribe"),
                message: String(localized: "This note was imported from a text file and has no audio."))
            return
        }
        let sourceURL: URL? = await Task.detached(priority: .userInitiated) {
            // The original first (keeps sourceFileURL, used for the note's
            // name and duplicate detection), then the app's own copy.
            if let existingSource = recording.sourceFileURL,
               !existingSource.isEmpty,
               FileManager.default.fileExists(atPath: existingSource) {
                return URL(fileURLWithPath: existingSource)
            } else if FileManager.default.fileExists(atPath: recording.url.path) {
                return recording.url
            }
            return nil
        }.value
        
        guard let sourceURL = sourceURL else {
            // Keep the existing text; just tell the user.
            AppErrorCenter.shared.report(String(localized: "Cannot transcribe again"), message: String(localized: "The audio file for this recording was not found."))
            return
        }

        try await recordingStore.updateRecordingStatusOnly(
            recording.id,
            progress: 0.0,
            status: .pending,
            isRegeneration: true
        )

        try await recordingStore.updateSourceFileURL(recording.id, sourceURL: sourceURL.path)

        startProcessingQueue()
    }

    nonisolated static func shouldDiscardEmptyDictation(text: String, sourceURL: URL) -> Bool {
        text.isEmpty && sourceURL.path.hasPrefix(AudioRecorder.temporaryRecordingsDirectory.path)
    }

    private func processQueue() async throws {
        while let recording = try recordingStore.getNextPendingRecording() {
            try Task.checkCancellation()
            // A live preview holds the streaming model: the Whisper model is
            // loaded only after it lets go (never both in memory).
            await LiveTranscriber.shared.waitUntilModelFree()
            try Task.checkCancellation()
            currentRecordingId = recording.id
            currentOperationID = UUID()
            defer { currentRecordingId = nil; currentOperationID = nil }
            try await processRecording(recording)
        }
    }

    private func processRecording(_ recording: Recording) async throws {
        if isRecordingCancelled(recording.id) {
            clearCancellation(recording.id)
            return
        }

        let isRegeneration = !recording.transcription.isEmpty &&
            recording.transcription != "In queue..." &&
            recording.transcription != "Starting transcription..."

        /// A re-transcription that fails puts the previous text back (it may be
        /// hand-corrected or imported) and reports the error instead.
        func fail(_ message: String) async throws {
            if isRegeneration {
                try await recordingStore.updateRecordingProgressOnlySync(
                    recording.id, transcription: recording.transcription,
                    progress: 1.0, status: .completed, isRegeneration: false)
                AppErrorCenter.shared.report(String(localized: "Transcription failed"), message: String(localized: "\(message)\nThe previous transcript was kept."))
            } else {
                try await recordingStore.updateRecordingProgressOnlySync(
                    recording.id, transcription: message, progress: 0.0, status: .failed, isRegeneration: false)
            }
        }

        guard let sourceURLString = recording.sourceFileURL,
              !sourceURLString.isEmpty else {
            try await fail(String(localized: "Source file not found"))
            return
        }

        let sourceURL = URL(fileURLWithPath: sourceURLString)

        let sourceExists = await Task.detached(priority: .userInitiated) {
            FileManager.default.fileExists(atPath: sourceURL.path)
        }.value
        
        guard sourceExists else {
            try await fail(String(localized: "Source file not found"))
            return
        }

        if isRegeneration {
            try await recordingStore.updateRecordingStatusOnly(
                recording.id,
                progress: 0.0,
                status: .converting
            )
        } else {
            try await recordingStore.updateRecordingProgressOnlySync(
                recording.id,
                transcription: "",
                progress: 0.0,
                status: .converting
            )
        }

        guard let operationID = currentOperationID else { return }
        currentTranscriptionTask = Task {
            do {
                if isRecordingCancelled(recording.id) {
                    return
                }

                if isRecordingCancelled(recording.id) || Task.isCancelled {
                    return
                }

                let settings = Settings()
                let text = try await transcriptionService.transcribeAudio(url: sourceURL, settings: settings, operationID: operationID)

                if isRecordingCancelled(recording.id) || Task.isCancelled {
                    return
                }

                // Transcribing again found no speech: keep what we had.
                if isRegeneration && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    try await fail(String(localized: "No speech was detected in the audio."))
                    return
                }

                if Self.shouldDiscardEmptyDictation(text: text, sourceURL: sourceURL) {
                    await Task.detached(priority: .utility) {
                        try? FileManager.default.removeItem(at: sourceURL)
                    }.value
                    try await recordingStore.deleteRecordingSync(recording, cancelTranscription: false)
                    return
                }

                let finalURL = recording.url
                try await Task.detached(priority: .userInitiated) {
                    try? FileManager.default.createDirectory(
                        at: Recording.recordingsDirectory,
                        withIntermediateDirectories: true
                    )

                    // Transcribing again: the app already has its own copy.
                    if sourceURL.path != finalURL.path && !FileManager.default.fileExists(atPath: finalURL.path) {
                        // Our own temp recordings are moved (no disk duplication);
                        // user-provided files must stay in place, so they are copied.
                        if sourceURL.path.hasPrefix(AudioRecorder.temporaryRecordingsDirectory.path) {
                            try FileManager.default.moveItem(at: sourceURL, to: finalURL)
                        } else {
                            try FileManager.default.copyItem(at: sourceURL, to: finalURL)
                        }
                    }
                }.value

                // Before the text, so whoever reloads the note finds both.
                let timings = TranscriptTimings.make(
                    text: text, segments: transcriptionService.takeTimedSegments(for: operationID))
                try? await recordingStore.setExtras(timings.flatMap { try? JSONEncoder().encode($0) }, .timings, for: recording.id)

                // (What was heard is plain words: saved so that no "**" or
                // "==" in it is taken for a mark.)
                try await recordingStore.updateRecordingProgressOnlySync(
                    recording.id,
                    transcription: NoteMarkup.saved(plain: text),
                    progress: 1.0,
                    status: .completed,
                    isRegeneration: false
                )

            } catch {
                if !isRecordingCancelled(recording.id) && !Task.isCancelled {
                    try await fail(String(localized: "Failed to transcribe: \(error.localizedDescription)"))
                }
            }
        }

        defer { currentTranscriptionTask = nil; clearCancellation(recording.id) }
        try await currentTranscriptionTask?.value
    }

}
