import Foundation

@MainActor
class TranscriptionService: ObservableObject {
    static let shared: TranscriptionService = {
        let service = TranscriptionService(loadsNow: !canLoadOnFirstUse)
        // Read the preferences when the model is first needed, not now.
        service.deferredSelection = nil
        return service
    }()

    /// At launch the speech model stays on disk until something needs it,
    /// unless its file is missing: then the usual load runs and reports that
    /// at once, as it always did.
    private static var canLoadOnFirstUse: Bool {
        let selection = EngineSelection.current
        guard selection.engine != "fluidaudio", let path = selection.modelPath else { return false }
        return FileManager.default.isReadableFile(atPath: path)
    }
    
    @Published private(set) var isTranscribing = false
    @Published private(set) var transcribedText = ""
    @Published private(set) var currentSegment = ""
    @Published private(set) var isLoading = false
    @Published private(set) var progress: Float = 0.0
    @Published private(set) var isConverting = false
    @Published private(set) var conversionProgress: Float = 0.0
    
    private final class TranscriptionTaskBox {
        let id: UUID
        let engine: TranscriptionEngine
        let task: Task<String, Error>

        init(id: UUID, engine: TranscriptionEngine, task: Task<String, Error>) {
            self.id = id
            self.engine = engine
            self.task = task
        }
    }
    
    private var currentEngine: TranscriptionEngine?
    private var transcriptionTask: TranscriptionTaskBox? = nil
    var activeOperationID: UUID? { transcriptionTask?.id ?? waitingOperationID }

    /// True while a transcription waits for the speech model to be loaded:
    /// `progress` then covers the load, and the note says so.
    @Published private(set) var isPreparingModel = false
    private var waitingOperationID: UUID?

    /// Where the segments of the last transcription are in the audio.
    private var timedSegments: (operation: UUID, segments: [WhisperEngine.TimedSegment])?

    /// Transcribes one stretch of a recording (seconds) again: its text and
    /// where its segments are in the file. Waits its turn like any other
    /// transcription and loads the speech model when needed.
    func transcribeRange(url: URL, range: ClosedRange<TimeInterval>, settings: Settings) async throws
        -> (text: String, segments: [WhisperEngine.TimedSegment]) {
        let operationID = UUID()
        let text = try await transcribeAudio(url: url, settings: settings, operationID: operationID, range: range)
        return (text, takeTimedSegments(for: operationID))
    }

    /// The segment times of an operation that just finished, once.
    func takeTimedSegments(for operationID: UUID) -> [WhisperEngine.TimedSegment] {
        defer { timedSegments = nil }
        return timedSegments?.operation == operationID ? timedSegments?.segments ?? [] : []
    }
    private var engineLoadBegan: Date?

    private var paceKey: String {
        guard let selection = engineSelection else { return "default" }
        let model = selection.modelPath.map { ($0 as NSString).lastPathComponent } ?? selection.modelVersion
        return "\(selection.engine).\(model)"
    }
    private var cancellationRequestedFor: UUID?

    private struct RecordingPreparation {
        let engine: WhisperEngine
        let task: Task<Void, Error>
    }

    private var recordingPreparation: RecordingPreparation?
    private var backgroundOperations: [UUID: Task<Void, Never>] = [:]
    private var shutdownTask: Task<Void, Never>?
    private var shutdownEngines: [WhisperEngine] = []
    private(set) var isShuttingDown = false

    func shutdown() async {
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        isShuttingDown = true
        idleUnload?.cancel()
        engineLoadTask?.cancel()
        cancelTranscription()
        let engine = currentEngine
        let preparation = recordingPreparation
        let activeTask = transcriptionTask
        let operations = Array(backgroundOperations.values)
        let task = Task {
            _ = await activeTask?.task.result
            _ = await preparation?.task.result
            for operation in operations {
                await operation.value
            }
            for engine in shutdownEngines {
                engine.unload()
            }
            shutdownEngines.removeAll()
            (activeTask?.engine as? WhisperEngine)?.unload()
            preparation?.engine.unload()
            (engine as? WhisperEngine)?.unload()
            currentEngine = nil
            recordingPreparation = nil
            transcriptionTask = nil
            engineLoadTask = nil
            engineLoadID = nil
            isLoading = false
            isTranscribing = false
        }
        shutdownTask = task
        await task.value
    }

    func prepareForRecording() {
        guard !isShuttingDown, !isLoading, transcriptionTask == nil, recordingPreparation == nil,
              let engine = currentEngine as? WhisperEngine else { return }
        let task = Task.detached(priority: .userInitiated) {
            try engine.prepareForRecording()
        }
        recordingPreparation = RecordingPreparation(engine: engine, task: task)
        let id = UUID()
        backgroundOperations[id] = Task { [weak self] in
            _ = await task.result
            self?.backgroundOperations[id] = nil
        }
    }
    
    struct EngineSelection: Equatable {
        let engine: String
        let modelPath: String?
        let modelVersion: String

        static var current: Self {
            let prefs = AppPreferences.shared
            return Self(engine: prefs.selectedEngine,
                        modelPath: prefs.selectedWhisperModelPath ?? prefs.selectedModelPath,
                        modelVersion: prefs.fluidAudioModelVersion)
        }
    }

    @Published private(set) var loadingError: String?
    private let engineLoader: (EngineSelection) async throws -> TranscriptionEngine
    private var engineLoadTask: Task<TranscriptionEngine, Error>?
    private var engineLoadID: UUID?
    private var engineSelection: EngineSelection?

    init(selection: EngineSelection = .current, loadsNow: Bool = true,
         engineLoader: @escaping (EngineSelection) async throws -> TranscriptionEngine = TranscriptionService.makeEngine) {
        self.engineLoader = engineLoader
        if loadsNow {
            loadEngine(selection: selection)
        } else {
            deferredSelection = selection
        }
    }

    /// What to load on first use when nothing was loaded at the start.
    private var deferredSelection: EngineSelection?

    // MARK: - Letting the model go while idle

    /// The speech model is only needed while there is something to transcribe,
    /// and it is big: the default one holds about 1.6 GB of memory, part of it
    /// on the GPU. It is let go after this long without work and loaded again
    /// when a recording starts or something is queued (a second or two).
    static var idleUnloadDelay: TimeInterval = 120
    private var idleUnload: Task<Void, Never>?

    /// True while a model is in memory.
    var isEngineLoaded: Bool { currentEngine != nil }

    /// Transcription is likely soon (a recording started): loads the model if
    /// it was let go, and keeps a loaded one for another `idleUnloadDelay`.
    func ensureEngineLoaded() {
        guard !isShuttingDown else { return }
        if currentEngine != nil {
            scheduleIdleUnload()
        } else if engineLoadTask == nil, loadingError == nil {
            loadEngine(selection: engineSelection ?? deferredSelection ?? .current)
        }
    }

    private func scheduleIdleUnload() {
        idleUnload?.cancel()
        // Only engines this service loaded itself can be loaded again.
        guard engineSelection != nil, !isShuttingDown else { return }
        let delay = Self.idleUnloadDelay
        idleUnload = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.unloadIfIdle()
        }
    }

    /// A live preview is about to load its streaming model: the Whisper model
    /// goes now if nothing uses it (an 8 GB Mac should not hold both), and
    /// this returns once it is freed.
    func letGoOfModelForLivePreview() async {
        idleUnload?.cancel()
        // A load already under way finishes first, then goes with the rest
        // (no new one starts: `loadEngine` waits while the preview holds its model).
        for _ in 0..<4 where !backgroundOperations.isEmpty {
            for operation in Array(backgroundOperations.values) {
                await operation.value
            }
        }
        idleUnload?.cancel()
        unloadIfIdle()
        for operation in Array(backgroundOperations.values) {
            await operation.value
        }
    }

    private func unloadIfIdle() {
        guard !isShuttingDown, let engine = currentEngine else { return }
        guard transcriptionTask == nil, recordingPreparation == nil, engineLoadTask == nil else {
            scheduleIdleUnload() // busy: look again later
            return
        }
        currentEngine = nil
        guard let whisper = engine as? WhisperEngine else { return }
        // Freeing the model takes tens of milliseconds: not on the main thread.
        // (Registered, so quitting waits for it: ggml aborts when the process
        // exits with a model still loaded.)
        let id = UUID()
        backgroundOperations[id] = Task { [weak self] in
            await Task.detached(priority: .utility) { whisper.unload() }.value
            self?.backgroundOperations[id] = nil
        }
    }

    init(engine: TranscriptionEngine) {
        engineLoader = Self.makeEngine
        currentEngine = engine
    }

    private static func makeEngine(_ selection: EngineSelection) async throws -> TranscriptionEngine {
        let engine: TranscriptionEngine
        if selection.engine == "fluidaudio" {
            engine = FluidAudioEngine(modelVersion: selection.modelVersion)
        } else {
            guard let path = selection.modelPath else { throw TranscriptionError.contextInitializationFailed }
            engine = WhisperEngine(modelPath: path)
        }
        try await engine.initialize()
        return engine
    }

    func cancelTranscription() {
        guard let activeTask = transcriptionTask else { return }

        cancel(activeTask)
    }

    func cancelTranscription(operationID: UUID) {
        guard let activeTask = transcriptionTask,
              activeTask.id == operationID else { return }

        cancel(activeTask)
    }

    private func cancel(_ activeTask: TranscriptionTaskBox) {

        // Keep the task registered, and keep isTranscribing true, until the
        // engine's native call has actually returned. Clearing either here lets
        // a new recording enter the same engine while whisper.cpp is aborting.
        cancellationRequestedFor = activeTask.id
        activeTask.engine.cancelTranscription()
        activeTask.task.cancel()

        currentSegment = ""
        transcribedText = ""
        progress = 0.0
    }
    
    func loadEngine(selection: EngineSelection) {
        guard !isShuttingDown else { return }
        // The live preview's streaming model is in memory, and the two are
        // never loaded together (8 GB Macs). The choice is kept and loaded
        // when the preview lets go (`ensureEngineLoaded` after the recording).
        if LiveTranscriber.shared.holdsModel {
            engineLoadTask?.cancel()
            engineLoadTask = nil
            engineLoadID = nil
            isLoading = false
            engineSelection = nil
            deferredSelection = selection
            if currentEngine != nil { unloadIfIdle() }
            return
        }
        guard selection != engineSelection || (!isLoading && currentEngine == nil) else { return }
        engineLoadTask?.cancel()
        engineSelection = selection
        let id = UUID()
        engineLoadID = id
        currentEngine = nil
        recordingPreparation = nil
        loadingError = nil
        isLoading = true
        engineLoadBegan = Date()
        let loader = engineLoader
        let task = Task.detached(priority: .userInitiated) {
            let engine = try await loader(selection)
            try Task.checkCancellation()
            return engine
        }
        engineLoadTask = task
        backgroundOperations[id] = Task { [weak self] in
            let result = await task.result
            self?.finishEngineLoad(id: id, result: result)
            self?.backgroundOperations[id] = nil
        }
    }

    private func finishEngineLoad(id: UUID, result: Result<TranscriptionEngine, Error>) {
        guard !isShuttingDown else {
            if case .success(let engine as WhisperEngine) = result {
                shutdownEngines.append(engine)
            }
            return
        }
        guard engineLoadID == id else { return }
        engineLoadTask = nil
        engineLoadID = nil
        isLoading = false
        switch result {
        case .success(let engine):
            currentEngine = engine
            if let began = engineLoadBegan {
                TranscriptionPace.noteLoad(seconds: Date().timeIntervalSince(began), for: paceKey)
            }
            scheduleIdleUnload()
        case .failure(let error): loadingError = error.localizedDescription
        }
    }

    func waitUntilReady() async throws {
        guard !isShuttingDown else { throw CancellationError() }
        ensureEngineLoaded()
        while let task = engineLoadTask, let id = engineLoadID {
            let result = await task.result
            try Task.checkCancellation()
            guard !isShuttingDown else { throw CancellationError() }
            finishEngineLoad(id: id, result: result)
        }
        try Task.checkCancellation()
        guard !isShuttingDown else { throw CancellationError() }
        guard currentEngine != nil else { throw TranscriptionError.contextInitializationFailed }
    }

    func reloadEngine() {
        loadEngine(selection: .current)
    }

    func reloadModel(with path: String) {
        if AppPreferences.shared.selectedEngine == "whisper" {
            AppPreferences.shared.selectedWhisperModelPath = path
            reloadEngine()
        }
    }
    
    func transcribeAudio(url: URL, settings: Settings, pcmSamples: [Float]? = nil) async throws -> String {
        try await transcribeAudio(
            url: url,
            settings: settings,
            operationID: UUID(),
            pcmSamples: pcmSamples
        )
    }

    func transcribeAudio(
        url: URL,
        settings: Settings,
        operationID: UUID,
        pcmSamples: [Float]? = nil,
        range: ClosedRange<TimeInterval>? = nil
    ) async throws -> String {
        try Task.checkCancellation()

        // Serialize access to the engine: a whisper context must not process
        // two transcriptions concurrently (indicator flow and queue flow can
        // both reach this point due to async busy checks).
        //
        // The speech model is let go while the app is idle. Loading it again
        // is the first part of the wait, so it is the first part of the bar.
        let needsLoad = currentEngine == nil && transcriptionTask == nil
        if needsLoad { ensureEngineLoaded() }
        let pace = paceKey
        let audioSeconds: TimeInterval
        if let range {
            audioSeconds = range.upperBound - range.lowerBound
        } else if let pcmSamples {
            audioSeconds = Double(pcmSamples.count) / 16_000
        } else {
            audioSeconds = await Task.detached(priority: .userInitiated) { TranscriptionPace.audioSeconds(of: url) }.value ?? 60
        }
        let plan = TranscriptionProgressPlan(
            needsLoad: needsLoad,
            expectedLoad: TranscriptionPace.loadSeconds(for: pace),
            expectedWork: audioSeconds / TranscriptionPace.speed(for: pace)
        )
        var loadTicker: Task<Void, Never>?
        if needsLoad {
            waitingOperationID = operationID
            isPreparingModel = true
            progress = 0
            let began = Date()
            loadTicker = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self, self.waitingOperationID == operationID else { return }
                    if self.transcriptionTask == nil {
                        self.progress = plan.whileLoading(elapsed: Date().timeIntervalSince(began))
                    }
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
        }
        func endWaiting() {
            loadTicker?.cancel()
            if waitingOperationID == operationID {
                waitingOperationID = nil
                isPreparingModel = false
            }
        }
        do {
            while true {
                try await waitUntilReady()
                guard let existing = transcriptionTask else { break }
                _ = try? await existing.task.value
                try Task.checkCancellation()
                if transcriptionTask === existing {
                    transcriptionTask = nil
                    if cancellationRequestedFor == existing.id {
                        cancellationRequestedFor = nil
                    }
                }
            }
        } catch {
            endWaiting()
            if needsLoad { progress = 0 }
            throw error
        }
        endWaiting()

        progress = plan.whileWorking(engine: 0)
        conversionProgress = 0.0
        isConverting = true
        isTranscribing = true
        transcribedText = ""
        currentSegment = ""
        cancellationRequestedFor = nil
        
        guard let engine = currentEngine else {
            isTranscribing = false
            isConverting = false
            throw TranscriptionError.contextInitializationFailed
        }

        let preparation = recordingPreparation
        recordingPreparation = nil

        // Setup progress callback for engines
        if let whisperEngine = engine as? WhisperEngine {
            whisperEngine.onProgressUpdate = { [weak self] newProgress in
                Task { @MainActor in
                    guard let self,
                          self.transcriptionTask?.id == operationID,
                          self.cancellationRequestedFor != operationID else { return }
                    self.progress = plan.whileWorking(engine: newProgress)
                }
            }
        } else if let fluidEngine = engine as? FluidAudioEngine {
            fluidEngine.onProgressUpdate = { [weak self] newProgress in
                Task { @MainActor in
                    guard let self,
                          self.transcriptionTask?.id == operationID,
                          self.cancellationRequestedFor != operationID else { return }
                    self.progress = plan.whileWorking(engine: newProgress)
                }
            }
        }
        
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            if let preparation, preparation.engine === engine {
                try await preparation.task.value
            }
            try Task.checkCancellation()
            
            let cancelled = await MainActor.run {
                guard let self = self else { return true }
                return self.cancellationRequestedFor == operationID
            }
            
            guard !cancelled else {
                throw CancellationError()
            }
            
            var result: String
            var timed: [WhisperEngine.TimedSegment] = []
            do {
                if let whisper = engine as? WhisperEngine {
                    let detailed: WhisperEngine.DetailedTranscription
                    if let range {
                        detailed = try await whisper.transcribeAudioDetailed(url: url, range: range, settings: settings)
                    } else if let pcmSamples {
                        detailed = try await whisper.transcribeSamplesDetailed(pcmSamples, settings: settings)
                    } else {
                        detailed = try await whisper.transcribeAudioDetailed(url: url, settings: settings)
                    }
                    result = detailed.text
                    timed = detailed.timed
                } else {
                    // Only the Whisper engine can decode a stretch of a file.
                    if range != nil { throw TranscriptionError.processingFailed }
                    result = try await engine.transcribeAudio(url: url, settings: settings)
                }
                // One place for every engine and entry point (live, mini
                // recorder, dropped files, regenerate).
                if ChineseScript.applies(toLanguage: settings.selectedLanguage) {
                    result = settings.chineseScript.convert(result)
                }
            } catch {
                // Native engines may surface their own generic error after an
                // abort callback. Preserve cancellation as cancellation for the
                // indicator and queue instead of treating it as a failed decode.
                try Task.checkCancellation()
                let cancellationRequested = await MainActor.run {
                    guard let self = self else { return true }
                    return self.cancellationRequestedFor == operationID
                }
                if cancellationRequested {
                    throw CancellationError()
                }
                throw error
            }
            
            try Task.checkCancellation()
            
            let finalCancelled = await MainActor.run {
                guard let self = self else { return true }
                return self.cancellationRequestedFor == operationID
                    || self.transcriptionTask?.id != operationID
            }

            guard !finalCancelled else {
                throw CancellationError()
            }

            let didPublish = await MainActor.run {
                guard let self,
                      self.transcriptionTask?.id == operationID,
                      self.cancellationRequestedFor != operationID else { return false }
                self.transcribedText = result
                self.timedSegments = (operationID, timed)
                self.progress = 1.0
                return true
            }

            guard didPublish else { throw CancellationError() }
            try Task.checkCancellation()
            
            return result
        }
        
        let taskBox = TranscriptionTaskBox(
            id: operationID,
            engine: engine,
            task: task
        )
        transcriptionTask = taskBox

        defer {
            if transcriptionTask === taskBox {
                let wasCancelled = cancellationRequestedFor == taskBox.id
                transcriptionTask = nil
                if wasCancelled {
                    cancellationRequestedFor = nil
                    transcribedText = ""
                }
                isTranscribing = false
                isConverting = false
                currentSegment = ""
                progress = wasCancelled ? 0.0 : 1.0
            }
            scheduleIdleUnload()
        }
        
        do {
            let began = Date()
            let text = try await task.value
            TranscriptionPace.noteWork(audioSeconds: audioSeconds, seconds: Date().timeIntervalSince(began), for: pace)
            return text
        } catch is CancellationError {
            throw CancellationError()
        }
    }
}

enum TranscriptionError: Error {
    case contextInitializationFailed
    case audioConversionFailed
    case processingFailed
}
