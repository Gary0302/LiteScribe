import Foundation
import FluidAudio

// The model manager behind Settings → Speech Model: which models exist on disk, which one is in
// use, and how to switch or delete one. Everything that touches the disk or the preferences is
// injected, so tests never see the real models folder or the user's selection.

/// A speech model, independent of its display name.
enum SpeechModelID: Hashable {
    case whisper(filename: String)
    case parakeet(version: String)

    /// The `selectedEngine` preference value that runs this model.
    var engine: String {
        switch self {
        case .whisper: return "whisper"
        case .parakeet: return "fluidaudio"
        }
    }
}

/// The preferences that decide which model transcribes. `AppPreferences` in the app, an
/// in-memory object in tests.
protocol SpeechModelPreferences: AnyObject {
    var selectedEngine: String { get set }
    var selectedWhisperModelPath: String? { get set }
    var fluidAudioModelVersion: String { get set }
    /// The transcription language used before switching to Parakeet, restored when switching
    /// back to Whisper (Parakeet has no automatic detection and falls back to English).
    var languageBeforeParakeet: String? { get set }
    /// Whisper files outside the models folder that were in use before. They stay in the list
    /// (and can be used again) after switching to another model.
    var outsideWhisperModelPaths: [String] { get set }
}

extension AppPreferences: SpeechModelPreferences {
    var languageBeforeParakeet: String? {
        get { UserDefaults.standard.string(forKey: "settingsLanguageBeforeParakeet") }
        set { UserDefaults.standard.set(newValue, forKey: "settingsLanguageBeforeParakeet") }
    }

    var outsideWhisperModelPaths: [String] {
        get { UserDefaults.standard.stringArray(forKey: "settingsOutsideWhisperModelPaths") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "settingsOutsideWhisperModelPaths") }
    }
}

/// Engine, Whisper file and Parakeet version, read and written together.
struct SpeechModelSelection: Equatable {
    var engine: String
    var whisperPath: String?
    var parakeetVersion: String

    static func read(from prefs: SpeechModelPreferences) -> SpeechModelSelection {
        SpeechModelSelection(engine: prefs.selectedEngine,
                             whisperPath: prefs.selectedWhisperModelPath,
                             parakeetVersion: prefs.fluidAudioModelVersion)
    }

    /// Writes every value before anything reloads, so the engine never loads a half-written selection.
    func write(to prefs: SpeechModelPreferences) {
        prefs.selectedWhisperModelPath = whisperPath
        prefs.fluidAudioModelVersion = parakeetVersion
        prefs.selectedEngine = engine
    }

    /// Nothing to transcribe with: Whisper without a file. The engine then fails to load with a
    /// message that points to Settings, instead of silently downloading a deleted Parakeet model.
    static func noModel(keeping current: SpeechModelSelection) -> SpeechModelSelection {
        SpeechModelSelection(engine: "whisper", whisperPath: nil, parakeetVersion: current.parakeetVersion)
    }
}

/// One row of the model list.
struct SpeechModelInfo: Identifiable, Equatable {
    let id: SpeechModelID
    let name: String
    let description: String
    /// Advertised download size, in bytes.
    let downloadBytes: Int64?
    /// Matches `SettingsViewModel.downloadingModelName`; nil for files the catalog doesn't know.
    let downloadName: String?
    let pageURL: URL?
    /// The copy in LiteScribe's (or FluidAudio's) models folder. Only this copy can be deleted.
    var managedURL: URL?
    /// The Whisper file in use (or used before) when it lives outside the models folder.
    /// Never deleted.
    var externalURL: URL?
    var onDiskBytes: Int64?
    var isInUse = false

    var isDownloaded: Bool { managedURL != nil || externalURL != nil }
    var isCatalogModel: Bool { downloadName != nil }
    var canDelete: Bool { managedURL != nil }
    /// The file or folder to reveal in Finder.
    var location: URL? { externalURL ?? managedURL }
    var sizeBytes: Int64? { onDiskBytes ?? downloadBytes }
}

enum SpeechModelLibraryError: LocalizedError {
    case notDeletable

    var errorDescription: String? {
        String(localized: "This model is outside LiteScribe's models folder, so LiteScribe won't delete it.")
    }
}

/// Where models live and how files are removed.
struct SpeechModelStorage {
    var whisperDirectory: URL
    /// The folder of one Parakeet version (FluidAudio's cache layout).
    var parakeetDirectory: (String) -> URL
    /// Whether every file of a Parakeet version is present.
    var isParakeetComplete: (String) -> Bool
    /// Moves a file or folder to the Trash (plain removal in tests).
    var remove: (URL) throws -> Void

    static func asrVersion(_ version: String) -> AsrModelVersion {
        version == "v2" ? .v2 : .v3
    }

    static func moveToTrash(_ url: URL) throws {
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    /// The real folders. In Debug builds `-LSDebugModelsRoot <dir>` points Settings at a scratch
    /// folder instead, so the model list can be exercised without touching downloaded models.
    static var live: SpeechModelStorage {
        #if DEBUG
        if let root = UserDefaults.standard.string(forKey: "LSDebugModelsRoot"), !root.isEmpty {
            return rooted(at: URL(fileURLWithPath: root, isDirectory: true), remove: moveToTrash)
        }
        #endif
        return SpeechModelStorage(
            whisperDirectory: WhisperModelManager.shared.modelsDirectory,
            parakeetDirectory: { AsrModels.defaultCacheDirectory(for: asrVersion($0)) },
            isParakeetComplete: { version in
                let asr = asrVersion(version)
                return AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: asr), version: asr)
            },
            remove: moveToTrash
        )
    }

    /// Whisper files in `<root>/whisper-models`, Parakeet versions in `<root>/FluidAudio/<repo folder>`.
    static func rooted(at root: URL, remove: @escaping (URL) throws -> Void,
                       isParakeetComplete: ((String) -> Bool)? = nil) -> SpeechModelStorage {
        let parakeetRoot = root.appendingPathComponent("FluidAudio", isDirectory: true)
        let folder: (String) -> URL = { version in
            let repoFolder = AsrModels.defaultCacheDirectory(for: asrVersion(version)).lastPathComponent
            return parakeetRoot.appendingPathComponent(repoFolder, isDirectory: true)
        }
        return SpeechModelStorage(
            whisperDirectory: root.appendingPathComponent("whisper-models", isDirectory: true),
            parakeetDirectory: folder,
            isParakeetComplete: isParakeetComplete ?? { version in
                AsrModels.modelsExist(at: folder(version), version: asrVersion(version))
            },
            remove: remove
        )
    }
}

/// Scans the disk and decides what switching or deleting does. Holds no state of its own.
struct SpeechModelLibrary {
    var storage: SpeechModelStorage
    var fileManager: FileManager = .default

    /// Every model to list: the Whisper catalog, the Parakeet versions, then Whisper files the
    /// catalog doesn't know (added by hand, or the selected file in another folder).
    func scan(whisperCatalog: [SettingsDownloadableModel],
              parakeetCatalog: [SettingsFluidAudioModel],
              selection: SpeechModelSelection,
              outsidePaths: [String] = [],
              isVisible: (SettingsDownloadableModel, Bool) -> Bool = { _, _ in true }) -> [SpeechModelInfo] {
        // Whisper files outside the models folder that still exist: the selected one first.
        var externals: [URL] = []
        for path in [selection.whisperPath].compactMap({ $0 }) + outsidePaths {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard isOutsideModelsFolder(url), fileManager.fileExists(atPath: url.path),
                  !externals.contains(url) else { continue }
            externals.append(url)
        }
        var models: [SpeechModelInfo] = []
        var knownFilenames = Set<String>()

        for item in whisperCatalog {
            knownFilenames.insert(item.filename)
            var info = SpeechModelInfo(
                id: .whisper(filename: item.filename),
                name: item.name,
                description: item.description,
                downloadBytes: Int64(item.size) * 1_000_000,
                downloadName: item.name,
                pageURL: item.huggingFacePageURL
            )
            fillWhisperLocation(&info, filename: item.filename, externals: externals)
            guard isVisible(item, info.isDownloaded) else { continue }
            models.append(info)
        }

        for item in parakeetCatalog {
            let folder = storage.parakeetDirectory(item.version)
            let complete = storage.isParakeetComplete(item.version)
            let repo = item.version == "v2" ? "parakeet-tdt-0.6b-v2-coreml" : "parakeet-tdt-0.6b-v3-coreml"
            models.append(SpeechModelInfo(
                id: .parakeet(version: item.version),
                name: item.name,
                description: item.description,
                downloadBytes: Int64(item.size) * 1_000_000,
                downloadName: item.name,
                pageURL: URL(string: "https://huggingface.co/FluidInference/\(repo)"),
                managedURL: complete ? folder : nil,
                onDiskBytes: complete ? allocatedSize(of: folder) : nil
            ))
        }

        var others: [String] = whisperFilesOnDisk().filter { !knownFilenames.contains($0) }
        for url in externals where !knownFilenames.contains(url.lastPathComponent) && !others.contains(url.lastPathComponent) {
            others.append(url.lastPathComponent)
        }
        for filename in others.sorted() {
            var info = SpeechModelInfo(
                id: .whisper(filename: filename),
                name: filename,
                description: String(localized: "Whisper model added by hand"),
                downloadBytes: nil,
                downloadName: nil,
                pageURL: nil
            )
            fillWhisperLocation(&info, filename: filename, externals: externals)
            if info.isDownloaded { models.append(info) }
        }

        for index in models.indices {
            models[index].isInUse = Self.isInUse(models[index], selection: selection)
        }
        return models
    }

    private func fillWhisperLocation(_ info: inout SpeechModelInfo, filename: String, externals: [URL]) {
        let managed = storage.whisperDirectory.appendingPathComponent(filename)
        if fileManager.fileExists(atPath: managed.path) {
            info.managedURL = managed
        }
        info.externalURL = externals.first { $0.lastPathComponent == filename }
        if let location = info.location {
            info.onDiskBytes = allocatedSize(of: location)
        }
    }

    /// The model that transcribes now: the selected engine's model, and only if it is on disk.
    static func isInUse(_ info: SpeechModelInfo, selection: SpeechModelSelection) -> Bool {
        guard info.isDownloaded, selection.engine == info.id.engine else { return false }
        switch info.id {
        case .parakeet(let version):
            return selection.parakeetVersion == version
        case .whisper:
            guard let path = selection.whisperPath else { return false }
            let selected = URL(fileURLWithPath: path).standardizedFileURL.path
            return [info.managedURL, info.externalURL].compactMap { $0?.standardizedFileURL.path }.contains(selected)
        }
    }

    /// The selection that makes `info` the model in use, or nil if it isn't on disk.
    static func selection(using info: SpeechModelInfo, current: SpeechModelSelection) -> SpeechModelSelection? {
        switch info.id {
        case .whisper:
            // LiteScribe's own copy first; otherwise the file the user used from another folder.
            guard let url = info.managedURL ?? info.externalURL else { return nil }
            return SpeechModelSelection(engine: "whisper", whisperPath: url.path, parakeetVersion: current.parakeetVersion)
        case .parakeet(let version):
            guard info.isDownloaded else { return nil }
            return SpeechModelSelection(engine: "fluidaudio", whisperPath: current.whisperPath, parakeetVersion: version)
        }
    }

    /// The model to switch to when the model in use is deleted: another downloaded model of the
    /// same engine (catalog order: most accurate first), then any downloaded model.
    static func fallback(afterDeleting id: SpeechModelID, among models: [SpeechModelInfo]) -> SpeechModelInfo? {
        let candidates = models.filter { $0.id != id && $0.isDownloaded }
        return candidates.first { $0.id.engine == id.engine } ?? candidates.first
    }

    /// What deleting `info` does to the selection, or nil if the selection stays as it is.
    /// The selection only changes when the deleted copy is the one being used.
    static func selectionAfterDeleting(_ info: SpeechModelInfo, among models: [SpeechModelInfo],
                                       current: SpeechModelSelection) -> (selection: SpeechModelSelection, fallback: SpeechModelInfo?)? {
        guard let deletedURL = info.managedURL else { return nil }
        let usesDeletedCopy = info.isInUse && info.externalURL == nil
        var whisperPathIsDeleted = false
        if case .whisper = info.id, let path = current.whisperPath {
            whisperPathIsDeleted = URL(fileURLWithPath: path).standardizedFileURL.path == deletedURL.standardizedFileURL.path
        }
        guard usesDeletedCopy || whisperPathIsDeleted else { return nil }

        var next = current
        var fallback: SpeechModelInfo?
        if usesDeletedCopy {
            fallback = Self.fallback(afterDeleting: info.id, among: models)
            next = fallback.flatMap { selection(using: $0, current: current) } ?? .noModel(keeping: current)
        }
        // Never leave the Whisper preference pointing at a file in the Trash.
        if whisperPathIsDeleted, next.whisperPath == current.whisperPath {
            next.whisperPath = nil
        }
        return (next, fallback)
    }

    /// Moves LiteScribe's copy of the model to the Trash. Refuses anything outside the models folders.
    func remove(_ info: SpeechModelInfo) throws {
        guard let url = info.managedURL, isManaged(url, id: info.id) else {
            throw SpeechModelLibraryError.notDeletable
        }
        try storage.remove(url)
    }

    private func isManaged(_ url: URL, id: SpeechModelID) -> Bool {
        switch id {
        case .whisper(let filename):
            return isInWhisperDirectory(url) && url.lastPathComponent == filename
        case .parakeet(let version):
            return url.standardizedFileURL.path == storage.parakeetDirectory(version).standardizedFileURL.path
        }
    }

    /// A Whisper file that is not in LiteScribe's models folder.
    func isOutsideModelsFolder(_ url: URL) -> Bool {
        !isInWhisperDirectory(url)
    }

    private func isInWhisperDirectory(_ url: URL) -> Bool {
        url.standardizedFileURL.deletingLastPathComponent().path == storage.whisperDirectory.standardizedFileURL.path
    }

    /// Bytes used by the copies LiteScribe can delete.
    static func diskUsage(of models: [SpeechModelInfo]) -> Int64 {
        models.filter { $0.managedURL != nil }.reduce(0) { $0 + ($1.onDiskBytes ?? 0) }
    }

    private func whisperFilesOnDisk() -> [String] {
        let files = (try? fileManager.contentsOfDirectory(at: storage.whisperDirectory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "bin" }.map(\.lastPathComponent)
    }

    func allocatedSize(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        guard values.isDirectory == true else {
            // The file's own size, as Finder shows it (and as the download size was advertised).
            return Int64(values.fileSize ?? values.totalFileAllocatedSize ?? 0)
        }
        var total: Int64 = 0
        let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: Array(keys))
        while let file = enumerator?.nextObject() as? URL {
            if let fileValues = try? file.resourceValues(forKeys: keys), fileValues.isDirectory != true {
                total += Int64(fileValues.fileSize ?? fileValues.totalFileAllocatedSize ?? 0)
            }
        }
        return total
    }
}

// Users saw "The operation couldn't be completed (TranscriptionError error 0)" when no model could
// be loaded. `contextInitializationFailed` covers a missing or deleted model file as well as
// whisper state and VAD failures, so the wording is true for all of them.
extension TranscriptionError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .contextInitializationFailed:
            return String(localized: "LiteScribe couldn't load a speech model. Download or choose one in Settings → Speech Model.")
        case .audioConversionFailed:
            return String(localized: "The audio couldn't be converted for transcription.")
        case .processingFailed:
            return String(localized: "The speech model couldn't process this audio.")
        }
    }
}
