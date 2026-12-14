import FluidAudio
import Foundation

/// The streaming speech model behind the live preview: Nemotron 3.5 Streaming
/// Multilingual 0.6B, the 2240 ms build (about 665 MB), kept in Application
/// Support next to the Whisper models. Measured on a MacBook Neo: 0.08 s of
/// Neural Engine work per 2.24 s of speech, ~5% of one CPU core.
@MainActor
final class LiveModelStore: ObservableObject {
    static let shared = LiveModelStore()

    enum State: Equatable {
        case missing
        case downloading(Double)
        /// First load: Core ML builds the model for the Neural Engine once.
        case preparing
        case ready
        case failed(String)
    }

    @Published private(set) var state: State = .missing

    /// 2.24 s pieces: the build recommended for Chinese (smaller ones lose accuracy).
    static let chunkMs = 2240
    /// Only "auto" works for Mandarin with English terms: "zh-TW" makes the
    /// model write nothing but <unk>, "zh-CN" drops most English (measured).
    static let language = "auto"
    static let approximateSize = "665 MB"
    /// FluidAudio's own folder for the model ("nemotron-multilingual"), which
    /// `downloadVariant` writes into under `root`.
    private static var repoFolder: String { Repo.nemotronMultilingual.folderName }
    private static let readyMarker = ".litescribe-ready"

    private var task: Task<Void, Never>?

    var isReady: Bool { state == .ready }

    static var root: URL {
        #if DEBUG
        if let path = UserDefaults.standard.string(forKey: "LSDebugLiveModelsRoot"), !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        #endif
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return support.appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.gary.LiteScribe")
            .appendingPathComponent("live-models", isDirectory: true)
    }

    static var variantDirectory: URL {
        root.appendingPathComponent(repoFolder, isDirectory: true)
            .appendingPathComponent("multilingual", isDirectory: true)
            .appendingPathComponent("\(chunkMs)ms", isDirectory: true)
    }

    private init() {
        refresh()
    }

    func refresh() {
        guard task == nil else { return }
        // The marker says the download finished; the model's own files must
        // still be there too (a broken folder is offered for download again).
        let marker = Self.variantDirectory.appendingPathComponent(Self.readyMarker)
        let metadata = Self.variantDirectory.appendingPathComponent("metadata.json")
        let present = FileManager.default.fileExists(atPath: marker.path) && FileManager.default.fileExists(atPath: metadata.path)
        state = present ? .ready : .missing
    }

    /// Downloads the model, then loads it once so the first recording does not
    /// wait for Core ML to build it.
    func download() {
        guard task == nil, state != .ready else { return }
        state = .downloading(0)
        task = Task { [weak self] in
            do {
                let directory = try await StreamingNemotronMultilingualAsrManager.downloadVariant(
                    languageCode: Self.language, chunkMs: Self.chunkMs, to: Self.root
                ) { progress in
                    let fraction = min(1, max(0, progress.fractionCompleted))
                    Task { @MainActor [weak self] in
                        // Whole percents only: the handler fires for every few
                        // kilobytes, and each change redraws Settings.
                        guard let self, case .downloading(let shown) = self.state,
                              Int(fraction * 100) != Int(shown * 100) else { return }
                        self.state = .downloading(fraction)
                    }
                }
                try Task.checkCancellation()
                self?.state = .preparing
                // Like a recording's preview: never next to the Whisper model.
                _ = try await LiveTranscriber.shared.whileHoldingModel {
                    try await StreamingNemotronMultilingualAsrManager.preloadShared(from: directory)
                }
                try Task.checkCancellation()
                FileManager.default.createFile(atPath: directory.appendingPathComponent(Self.readyMarker).path, contents: Data())
                self?.finish(.ready)
            } catch is CancellationError {
                self?.finish(.missing)
            } catch {
                self?.finish(Task.isCancelled ? .missing : .failed(error.localizedDescription))
            }
        }
    }

    func cancelDownload() {
        task?.cancel()
    }

    /// Removes the model files (the live preview then needs a new download).
    func delete() {
        task?.cancel()
        task = nil
        try? FileManager.default.removeItem(at: Self.root.appendingPathComponent(Self.repoFolder))
        state = .missing
    }

    private func finish(_ state: State) {
        task = nil
        self.state = state
    }
}
