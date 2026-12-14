import Combine
import FluidAudio
import Foundation

/// The live preview of the recording in progress: the streaming model turns
/// the microphone audio into text every 2.24 s, cut into sentences that are
/// translated one by one. It is only a preview: nothing of it is saved, and
/// the transcript of the note still comes from the speech model after the
/// recording stops.
///
/// Memory: the streaming model and the Whisper model are never in memory
/// together (an 8 GB MacBook Neo is the main target). A recording that starts
/// while an earlier one is still being transcribed gets its preview once that
/// is done; the transcription queue waits for the preview to let go of its
/// model before loading Whisper.
@MainActor
final class LiveTranscriber: ObservableObject {
    static let shared = LiveTranscriber()

    enum Phase: Equatable {
        case off
        /// An earlier recording is still being transcribed.
        case waiting
        case loading
        case live
        case finishing
        case failed(String)
    }

    @Published private(set) var phase: Phase = .off {
        didSet { updateShown() }
    }
    /// The live page and the mini recorder's captions are on screen: from the
    /// start of the recording until its last words are decoded, and also when
    /// the preview failed while the recording goes on (to say so). Views that
    /// only need this watch `$isShown`, not the whole object, which changes
    /// with every new word.
    @Published private(set) var isShown = false
    @Published private(set) var sentences: [LiveSentence] = []
    /// Words of the sentence still being spoken.
    @Published private(set) var tail = ""

    let translator = LiveTranslator()

    /// The recording the preview belongs to. When it stops, the preview goes
    /// (the saved note opens and is transcribed by the speech model).
    private(set) var sessionID: UUID?
    /// The recording of `sessionID` is still running (begin … end / discard).
    private var isRecording = false {
        didSet { updateShown() }
    }
    private var run: Task<Void, Never>?
    private var input: AsyncStream<[Float]>.Continuation?
    private var segmenter = LiveSegmenter()
    private var running = ""
    private var pauseCommit: Task<Void, Never>?
    private var nextSentenceID = 0
    /// Sessions that claimed the streaming model and have not let it go yet
    /// (two only for a moment: a new recording right after one stopped).
    private var modelHolders = 0
    var holdsModel: Bool { modelHolders > 0 }
    private var modelFreed: [CheckedContinuation<Void, Never>] = []

    /// After this long without new words the open sentence counts as finished.
    static let pauseCommitDelay: TimeInterval = 3.0

    private init() {}

    /// Whether a recording that starts now gets a live preview. Hold-to-record
    /// notes are a few seconds long and load the Whisper model while they run.
    var isWanted: Bool {
        AppPreferences.shared.liveTranscription && LiveModelStore.shared.isReady && !AppPreferences.shared.holdToRecord
    }

    var isActive: Bool {
        switch phase {
        case .waiting, .loading, .live, .finishing: return true
        default: return false
        }
    }

    private func updateShown() {
        let shown = isActive || (isRecording && phase != .off)
        if shown != isShown { isShown = shown }
    }

    // MARK: Recording

    /// Starts the preview for a recording. Returns the sink the recorder hands
    /// its 16 kHz mono audio to (called on the recorder's queue), or nil when
    /// there is no preview for this recording.
    func begin(session: UUID) -> (([Float]) -> Void)? {
        guard isWanted else { return nil }
        stopRun()
        sessionID = session
        sentences = []
        tail = ""
        running = ""
        segmenter.reset()
        nextSentenceID = 0
        translator.reset()
        // About 100 s of audio waits while the model loads (or an earlier
        // transcription finishes); older audio is dropped.
        let (stream, continuation) = AsyncStream.makeStream(of: [Float].self, bufferingPolicy: .bufferingNewest(400))
        input = continuation
        isRecording = true
        phase = TranscriptionQueue.shared.isProcessing ? .waiting : .loading
        run = Task { [weak self] in await self?.runSession(session, stream: stream) }
        return { samples in continuation.yield(samples) }
    }

    /// The recording stopped: the last words are decoded, then the model goes.
    func end(session: UUID) {
        guard session == sessionID else { return }
        isRecording = false
        guard isActive else { return }
        input?.finish()
        input = nil
        if phase == .live { phase = .finishing } else { run?.cancel() }
    }

    /// The recording was thrown away.
    func discard(session: UUID) {
        guard session == sessionID else { return }
        isRecording = false
        stopRun()
        sentences = []
        tail = ""
        translator.reset()
        phase = .off
    }

    /// Waits until no recording holds the streaming model (immediate when none does).
    func waitUntilModelFree() async {
        guard holdsModel else { return }
        await withCheckedContinuation { modelFreed.append($0) }
    }

    private func stopRun() {
        input?.finish()
        input = nil
        run?.cancel()
        run = nil
        pauseCommit?.cancel()
    }

    // MARK: One model at a time

    /// Runs `body` with the streaming model's claim held: after the queue's
    /// transcriptions, with Whisper out of memory, and with Whisper kept out
    /// until it ends. Also used for the first load after the download.
    func whileHoldingModel<T>(_ body: () async throws -> T) async throws -> T {
        try await waitForIdleQueue()
        modelHolders += 1
        defer { releaseModel() }
        await freeWhisper()
        try Task.checkCancellation()
        return try await body()
    }

    /// An earlier recording is still being transcribed: its Whisper model
    /// stays loaded until the queue is empty.
    private func waitForIdleQueue() async throws {
        while TranscriptionQueue.shared.isProcessing {
            for await busy in TranscriptionQueue.shared.$isProcessing.values where !busy { break }
            try Task.checkCancellation()
        }
    }

    /// Whisper goes before the streaming model loads. Nothing loads it again
    /// while `holdsModel` (`TranscriptionService.loadEngine`); a transcription
    /// still running keeps it until it ends, so this waits for that too.
    private func freeWhisper() async {
        let service = TranscriptionService.shared
        await service.letGoOfModelForLivePreview()
        while service.isEngineLoaded, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 250_000_000)
            await service.letGoOfModelForLivePreview()
        }
    }

    private func releaseModel() {
        modelHolders = max(0, modelHolders - 1)
        guard modelHolders == 0, !modelFreed.isEmpty else { return }
        let waiting = modelFreed
        modelFreed = []
        waiting.forEach { $0.resume() }
    }

    private func runSession(_ session: UUID, stream: AsyncStream<[Float]>) async {
        do {
            try await waitForIdleQueue()
        } catch {
            return finishSession(session, claimed: false, error: nil)
        }
        guard !Task.isCancelled, session == sessionID else { return }
        modelHolders += 1
        phase = .loading
        await freeWhisper()

        let manager = StreamingNemotronMultilingualAsrManager()
        do {
            let shared = try await StreamingNemotronMultilingualAsrManager.preloadShared(from: LiveModelStore.variantDirectory)
            try await manager.loadFromShared(shared)
            await manager.setLanguage(LiveModelStore.language)
            await manager.setPartialCallback { [weak self] text in
                Task { @MainActor in self?.received(text, session: session) }
            }
            guard !Task.isCancelled, session == sessionID else {
                await manager.cleanup()
                return finishSession(session, claimed: true, error: nil)
            }
            phase = .live
            for await samples in stream {
                if Task.isCancelled { break }
                _ = try await manager.process(samples: samples)
            }
            if !Task.isCancelled {
                let text = try await manager.finish()
                received(text, session: session)
                commitTail(session: session)
            }
            await manager.cleanup()
            finishSession(session, claimed: true, error: nil)
        } catch {
            await manager.cleanup()
            finishSession(session, claimed: true, error: error)
            // Files gone or broken: Settings offers the download again.
            LiveModelStore.shared.refresh()
        }
    }

    private func finishSession(_ session: UUID, claimed: Bool, error: Error?) {
        if claimed { releaseModel() }
        guard session == sessionID else { return }
        pauseCommit?.cancel()
        if let error {
            phase = .failed(error.localizedDescription)
        } else if phase != .off {
            phase = .off
        }
    }

    // MARK: Text

    private func received(_ text: String, session: UUID) {
        guard session == sessionID, text != running else { return }
        running = text
        let (finished, open) = segmenter.update(text)
        for piece in finished { add(piece) }
        tail = LiveTextStyle.clean(open)
        pauseCommit?.cancel()
        guard !open.isEmpty else { return }
        pauseCommit = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(Self.pauseCommitDelay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.commitTail(session: session)
        }
    }

    private func commitTail(session: UUID) {
        guard session == sessionID, let piece = segmenter.commitTail(running) else { return }
        add(piece)
        tail = ""
    }

    private func add(_ raw: String) {
        let text = LiveTextStyle.clean(raw)
        guard !text.isEmpty else { return }
        let sentence = LiveSentence(id: nextSentenceID, text: text)
        nextSentenceID += 1
        sentences.append(sentence)
        translator.enqueue(sentence) { [weak self] id, translation in
            guard let self, let index = self.sentences.firstIndex(where: { $0.id == id }) else { return }
            self.sentences[index].translation = translation
        }
    }

    #if DEBUG
    /// Test harness: drives the preview from text as the model would.
    func debugReceive(_ text: String) {
        received(text, session: sessionID ?? UUID())
    }
    #endif
}
