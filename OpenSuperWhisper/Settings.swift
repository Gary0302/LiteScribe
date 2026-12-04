import AppKit
import Carbon
import Combine
import Foundation
import KeyboardShortcuts
import SwiftUI
import FluidAudio

@MainActor
class SettingsViewModel: ObservableObject {
    @Published var selectedEngine: String {
        didSet {
            guard !isApplyingSelection else { return }
            modelPreferences.selectedEngine = selectedEngine
            if selectedEngine == "whisper" {
                loadAvailableModels()
            } else {
                initializeFluidAudioModels()
            }
            resetLanguageIfUnsupported()
            refreshModels()
            reloadEngine()
        }
    }
    
    @Published var fluidAudioModelVersion: String {
        didSet {
            guard !isApplyingSelection else { return }
            modelPreferences.fluidAudioModelVersion = fluidAudioModelVersion
            if selectedEngine == "fluidaudio" {
                reloadEngine()
            }
            initializeFluidAudioModels()
            resetLanguageIfUnsupported()
            refreshModels()
        }
    }
    
    var supportedLanguages: [String] {
        LanguageUtil.supportedLanguages(engine: selectedEngine, fluidAudioModelVersion: fluidAudioModelVersion)
    }
    
    private func resetLanguageIfUnsupported() {
        if !supportedLanguages.contains(selectedLanguage) {
            selectedLanguage = LanguageUtil.fallbackLanguage(engine: selectedEngine)
        } else {
            NotificationCenter.default.post(name: .appPreferencesLanguageChanged, object: nil)
        }
    }
    
    @Published var selectedModelURL: URL? {
        didSet {
            guard !isApplyingSelection else { return }
            modelPreferences.selectedWhisperModelPath = selectedModelURL?.path
        }
    }

    /// User-initiated model selection. Persists the model and, if the model declares a
    /// preferred language (e.g. the ivrit.ai Hebrew model), switches the language to it.
    /// Do not call from init/restore — only in response to an explicit user action.
    func selectModel(_ url: URL) {
        selectedModelURL = url
        if selectedEngine == "whisper" {
            reloadEngine()
        }
        applyPreferredLanguage(forFilename: url.lastPathComponent)
        refreshModels()
    }

    private func applyPreferredLanguage(forFilename filename: String) {
        if let lang = SettingsDownloadableModels.preferredLanguage(forFilename: filename),
           selectedLanguage != lang {
            selectedLanguage = lang
        }
    }

    // MARK: Speech models (Settings → Speech Model)

    /// Every model the list shows, downloaded or not, with the one in use marked.
    @Published private(set) var speechModels: [SpeechModelInfo] = []
    /// Bytes used by the models LiteScribe downloaded (and can delete).
    @Published private(set) var modelsDiskUsage: Int64 = 0

    enum ModelDeletionOutcome: Equatable {
        /// The model wasn't in use; nothing else changed.
        case deleted
        /// The model was in use; LiteScribe switched to another downloaded model.
        case switched(to: SpeechModelInfo)
        /// The model was the last one; transcription needs a new download.
        case noModelLeft
    }

    private let modelPreferences: SpeechModelPreferences
    private let modelLibrary: SpeechModelLibrary
    private let reloadEngine: @MainActor () -> Void
    private var isApplyingSelection = false

    var currentModelSelection: SpeechModelSelection {
        SpeechModelSelection.read(from: modelPreferences)
    }

    var whisperModelsDirectory: URL { modelLibrary.storage.whisperDirectory }
    var parakeetModelsDirectory: URL { modelLibrary.storage.parakeetDirectory("v3").deletingLastPathComponent() }

    /// The model that transcribes now, if it is on disk.
    var modelInUse: SpeechModelInfo? {
        speechModels.first { $0.isInUse }
    }

    func refreshModels() {
        let systemLanguage = LanguageUtil.getSystemLanguage()
        let language = selectedLanguage
        speechModels = modelLibrary.scan(
            whisperCatalog: SettingsDownloadableModels.availableModels,
            parakeetCatalog: SettingsFluidAudioModels.availableModels,
            selection: currentModelSelection,
            outsidePaths: modelPreferences.outsideWhisperModelPaths,
            isVisible: { model, isDownloaded in
                var model = model
                model.isDownloaded = isDownloaded
                return SettingsDownloadableModels.isVisible(model, selectedLanguage: language, systemLanguage: systemLanguage)
            }
        )
        modelsDiskUsage = SpeechModelLibrary.diskUsage(of: speechModels)
    }

    func isDownloading(_ model: SpeechModelInfo) -> Bool {
        isDownloading && model.downloadName != nil && downloadingModelName == model.downloadName
    }

    func downloadProgress(for model: SpeechModelInfo) -> Double {
        guard isDownloading(model) else { return 0 }
        return downloadProgress
    }

    /// Starts the download of a catalog model. Cancelling is not an error.
    func download(_ model: SpeechModelInfo) async throws {
        switch model.id {
        case .whisper:
            guard let item = downloadableModels.first(where: { $0.name == model.downloadName }) else { return }
            try await downloadModel(item)
        case .parakeet(let version):
            guard let item = downloadableFluidAudioModels.first(where: { $0.version == version }) else { return }
            try await downloadFluidAudioModel(item)
        }
    }

    /// Makes `model` the one that transcribes: writes engine, file and version together, then
    /// reloads the engine once.
    func useModel(_ model: SpeechModelInfo) {
        guard let next = SpeechModelLibrary.selection(using: model, current: currentModelSelection) else { return }
        applyModelSelection(next)
        if case .whisper(let filename) = model.id {
            applyPreferredLanguage(forFilename: filename)
        }
    }

    /// Moves the model's files to the Trash. Deleting the model in use first switches to another
    /// downloaded model (same engine first); deleting the last one leaves no model, and the
    /// engine then reports that a model is needed.
    @discardableResult
    func deleteModel(_ model: SpeechModelInfo) throws -> ModelDeletionOutcome {
        let current = currentModelSelection
        let change = SpeechModelLibrary.selectionAfterDeleting(model, among: speechModels, current: current)
        try modelLibrary.remove(model)

        var outcome = ModelDeletionOutcome.deleted
        if let change {
            if model.isInUse {
                outcome = change.fallback.map { .switched(to: $0) } ?? .noModelLeft
                applyModelSelection(change.selection)
                if let fallback = change.fallback, case .whisper(let filename) = fallback.id {
                    applyPreferredLanguage(forFilename: filename)
                }
            } else {
                // The Whisper path pointed at the deleted file while Parakeet is in use: clear it
                // without reloading the engine that is running.
                writeModelSelection(change.selection)
            }
        }
        initializeDownloadableModels()
        initializeFluidAudioModels()
        refreshModels()
        return outcome
    }

    /// Message for the delete confirmation.
    func deletionConsequence(for model: SpeechModelInfo) -> String {
        let size = model.onDiskBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let trash = size.map { String(localized: "Its files (\($0)) are moved to the Trash.") }
            ?? String(localized: "Its files are moved to the Trash.")
        guard model.isInUse, model.externalURL == nil else {
            return trash + " " + String(localized: "You can download it again at any time.")
        }
        if let fallback = SpeechModelLibrary.fallback(afterDeleting: model.id, among: speechModels) {
            return String(localized: "This is the model in use. LiteScribe will switch to \(fallback.name).") + " " + trash
        }
        return String(localized: "This is your only downloaded model. You won't be able to transcribe until you download another one.") + " " + trash
    }

    private func writeModelSelection(_ next: SpeechModelSelection) {
        rememberOutsideWhisperModel(replacedBy: next)
        isApplyingSelection = true
        next.write(to: modelPreferences)
        selectedModelURL = next.whisperPath.map { URL(fileURLWithPath: $0) }
        fluidAudioModelVersion = next.parakeetVersion
        selectedEngine = next.engine
        isApplyingSelection = false
    }

    /// Keeps a Whisper file from another folder in the list after switching away from it.
    private func rememberOutsideWhisperModel(replacedBy next: SpeechModelSelection) {
        guard let path = currentModelSelection.whisperPath, path != next.whisperPath,
              modelLibrary.isOutsideModelsFolder(URL(fileURLWithPath: path)),
              FileManager.default.fileExists(atPath: path) else { return }
        var paths = modelPreferences.outsideWhisperModelPaths.filter { $0 != path }
        paths.insert(path, at: 0)
        modelPreferences.outsideWhisperModelPaths = Array(paths.prefix(5))
    }

    private func applyModelSelection(_ next: SpeechModelSelection) {
        let previous = currentModelSelection
        guard next != previous else {
            // Same selection, but its file may have just come back (re-downloaded after being
            // removed in Finder): load it. TranscriptionService skips a load already in place.
            refreshModels()
            reloadEngine()
            return
        }
        if previous.engine == "whisper", next.engine == "fluidaudio" {
            modelPreferences.languageBeforeParakeet = selectedLanguage
        }
        writeModelSelection(next)
        if previous.engine == "fluidaudio", next.engine == "whisper" {
            // Parakeet forced English; give Whisper back the language it had (e.g. automatic
            // detection for lectures that mix Chinese and English), unless the user changed it.
            if let saved = modelPreferences.languageBeforeParakeet,
               selectedLanguage == LanguageUtil.fallbackLanguage(engine: "fluidaudio"),
               supportedLanguages.contains(saved) {
                selectedLanguage = saved
            }
            modelPreferences.languageBeforeParakeet = nil
        }
        resetLanguageIfUnsupported()
        initializeFluidAudioModels()
        refreshModels()
        reloadEngine()
    }

    @Published var availableModels: [URL] = []
    
    @Published var downloadableModels: [SettingsDownloadableModel] = []
    @Published var downloadableFluidAudioModels: [SettingsFluidAudioModel] = []
    @Published var isDownloading: Bool = false
    @Published var downloadProgress: Double = 0.0
    @Published var downloadingModelName: String?
    private var downloadTask: Task<Void, Error>?
    private var downloadID: UUID?
    
    @Published var selectedLanguage: String {
        didSet {
            AppPreferences.shared.whisperLanguage = selectedLanguage
            NotificationCenter.default.post(name: .appPreferencesLanguageChanged, object: nil)
            // Language-specific models (the Hebrew fine-tune) appear for their language.
            refreshModels()
        }
    }

    @Published var suppressBlankAudio: Bool {
        didSet {
            AppPreferences.shared.suppressBlankAudio = suppressBlankAudio
        }
    }

    @Published var showTimestamps: Bool {
        didSet {
            AppPreferences.shared.showTimestamps = showTimestamps
        }
    }
    
    @Published var temperature: Double {
        didSet {
            AppPreferences.shared.temperature = temperature
        }
    }

    @Published var noSpeechThreshold: Double {
        didSet {
            AppPreferences.shared.noSpeechThreshold = noSpeechThreshold
        }
    }

    @Published var initialPrompt: String {
        didSet {
            AppPreferences.shared.initialPrompt = initialPrompt
        }
    }

    @Published var useBeamSearch: Bool {
        didSet {
            AppPreferences.shared.useBeamSearch = useBeamSearch
        }
    }

    @Published var beamSize: Int {
        didSet {
            AppPreferences.shared.beamSize = beamSize
        }
    }

    @Published var debugMode: Bool {
        didSet {
            AppPreferences.shared.debugMode = debugMode
        }
    }
    
    @Published var playSoundOnRecordStart: Bool {
        didSet {
            AppPreferences.shared.playSoundOnRecordStart = playSoundOnRecordStart
        }
    }
    
    @Published var useAsianAutocorrect: Bool {
        didSet {
            AppPreferences.shared.useAsianAutocorrect = useAsianAutocorrect
        }
    }
    
    @Published var modifierOnlyHotkey: ModifierKey {
        didSet {
            AppPreferences.shared.modifierOnlyHotkey = modifierOnlyHotkey.rawValue
            if modifierOnlyHotkey != .none {
                AppPreferences.shared.lastModifierOnlyHotkey = modifierOnlyHotkey.rawValue
            }
            NotificationCenter.default.post(name: .hotkeySettingsChanged, object: nil)
        }
    }

    @Published var mouseButtonHotkey: MouseButton {
        didSet {
            AppPreferences.shared.mouseButtonHotkey = mouseButtonHotkey.rawValue
            NotificationCenter.default.post(name: .hotkeySettingsChanged, object: nil)
        }
    }
    
    @Published var holdToRecord: Bool {
        didSet {
            AppPreferences.shared.holdToRecord = holdToRecord
        }
    }
    
    @Published var escCancelWithoutConfirmation: Bool {
        didSet {
            AppPreferences.shared.escCancelWithoutConfirmation = escCancelWithoutConfirmation
        }
    }

    @Published var startHiddenInMenuBar: Bool {
        didSet {
            AppPreferences.shared.startHiddenInMenuBar = startHiddenInMenuBar
        }
    }
    
    @Published var addSpaceAfterSentence: Bool {
        didSet {
            AppPreferences.shared.addSpaceAfterSentence = addSpaceAfterSentence
        }
    }

    @Published var autoCopyToClipboard: Bool {
        didSet {
            AppPreferences.shared.autoCopyToClipboard = autoCopyToClipboard
        }
    }

    @Published var autoPasteTranscription: Bool {
        didSet {
            AppPreferences.shared.autoPasteTranscription = autoPasteTranscription
        }
    }

    @Published var saveNotesEnabled: Bool {
        didSet { AppPreferences.shared.saveNotesEnabled = saveNotesEnabled }
    }

    /// nil = default folder (~/Documents/LiteScribe).
    @Published var notesFolderPath: String? {
        didSet { AppPreferences.shared.notesFolderPath = notesFolderPath }
    }

    @Published var chineseScript: ChineseScript {
        didSet { AppPreferences.shared.chineseScript = chineseScript.rawValue }
    }

    var notesFolderURL: URL {
        if let notesFolderPath, !notesFolderPath.isEmpty {
            return URL(fileURLWithPath: notesFolderPath, isDirectory: true)
        }
        return NoteExporter.defaultFolder
    }

    func chooseNotesFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Use Folder")
        panel.message = String(localized: "Choose where LiteScribe saves your Markdown notes")
        panel.directoryURL = notesFolderURL
        if panel.runModal() == .OK, let url = panel.url {
            notesFolderPath = url.path
        }
    }

    private let downloadWhisper: (URL, String, @escaping (Double) -> Void) async throws -> Void

    private let downloadFluid: (AsrModelVersion, ProgressHandler?) async throws -> AsrModels

    init(downloadWhisper: @escaping (URL, String, @escaping (Double) -> Void) async throws -> Void = {
        try await WhisperModelManager.shared.downloadModel(url: $0, name: $1, progressCallback: $2)
    }, downloadFluid: @escaping (AsrModelVersion, ProgressHandler?) async throws -> AsrModels = {
        try await AsrModels.downloadAndLoad(version: $0, progressHandler: $1)
    }, modelStorage: SpeechModelStorage = .live,
       modelPreferences: SpeechModelPreferences = AppPreferences.shared,
       reloadEngine: @escaping @MainActor () -> Void = { TranscriptionService.shared.reloadEngine() }) {
        self.downloadFluid = downloadFluid
        self.downloadWhisper = downloadWhisper
        self.modelPreferences = modelPreferences
        self.modelLibrary = SpeechModelLibrary(storage: modelStorage)
        self.reloadEngine = reloadEngine
        let prefs = AppPreferences.shared
        self.selectedEngine = modelPreferences.selectedEngine
        self.fluidAudioModelVersion = modelPreferences.fluidAudioModelVersion
        self.selectedLanguage = prefs.whisperLanguage
        self.suppressBlankAudio = prefs.suppressBlankAudio
        self.showTimestamps = prefs.showTimestamps
        self.temperature = prefs.temperature
        self.noSpeechThreshold = prefs.noSpeechThreshold
        self.initialPrompt = prefs.initialPrompt
        self.useBeamSearch = prefs.useBeamSearch
        self.beamSize = prefs.beamSize
        self.debugMode = prefs.debugMode
        self.playSoundOnRecordStart = prefs.playSoundOnRecordStart
        self.useAsianAutocorrect = prefs.useAsianAutocorrect
        self.modifierOnlyHotkey = ModifierKey(rawValue: prefs.modifierOnlyHotkey) ?? .none
        self.mouseButtonHotkey = MouseButton(rawValue: prefs.mouseButtonHotkey) ?? .none
        self.holdToRecord = prefs.holdToRecord
        self.escCancelWithoutConfirmation = prefs.escCancelWithoutConfirmation
        self.startHiddenInMenuBar = prefs.startHiddenInMenuBar
        self.addSpaceAfterSentence = prefs.addSpaceAfterSentence
        self.autoCopyToClipboard = prefs.autoCopyToClipboard
        self.autoPasteTranscription = prefs.autoPasteTranscription
        self.saveNotesEnabled = prefs.saveNotesEnabled
        self.notesFolderPath = prefs.notesFolderPath
        self.chineseScript = ChineseScript(rawValue: prefs.chineseScript) ?? .traditional

        if let savedPath = modelPreferences.selectedWhisperModelPath {
            self.selectedModelURL = URL(fileURLWithPath: savedPath)
        }
        loadAvailableModels()
        initializeFluidAudioModels()
        refreshModels()
        
        if !supportedLanguages.contains(selectedLanguage) {
            let fallback = LanguageUtil.fallbackLanguage(engine: selectedEngine)
            selectedLanguage = fallback
            AppPreferences.shared.whisperLanguage = fallback
            NotificationCenter.default.post(name: .appPreferencesLanguageChanged, object: nil)
        }
    }
    
    func initializeFluidAudioModels() {
        let previous = downloadableFluidAudioModels
        downloadableFluidAudioModels = SettingsFluidAudioModels.availableModels.map { model in
            var updatedModel = model
            updatedModel.isDownloaded = isFluidAudioModelDownloaded(version: model.version)
            if let old = previous.first(where: { $0.version == model.version }) {
                updatedModel.downloadProgress = old.downloadProgress
            }
            return updatedModel
        }
    }
    
    func isFluidAudioModelDownloaded(version: String) -> Bool {
        // ~/Library/Application Support/FluidAudio/Models/<version-folder>/ with every model file.
        modelLibrary.storage.isParakeetComplete(version)
    }
    
    func initializeDownloadableModels() {
        let directory = modelLibrary.storage.whisperDirectory
        let previous = downloadableModels
        downloadableModels = SettingsDownloadableModels.availableModels.map { model in
            var updatedModel = model
            updatedModel.isDownloaded = FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(model.filename).path)
            if let old = previous.first(where: { $0.name == model.name }) {
                updatedModel.downloadProgress = old.downloadProgress
            }
            return updatedModel
        }
    }
    
    /// Lists the Whisper files. Never changes the selection: that only happens when the user
    /// picks or deletes a model.
    func loadAvailableModels() {
        let directory = modelLibrary.storage.whisperDirectory
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        availableModels = files.filter { $0.pathExtension == "bin" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        initializeDownloadableModels()
    }
    
    @MainActor
    func downloadModel(_ model: SettingsDownloadableModel) async throws {
        guard !isDownloading else { return }
        try DiskSpaceUtil.ensureEnoughFreeSpaceForModelDownload()
        
        isDownloading = true
        downloadingModelName = model.name
        downloadProgress = 0.0
        
        let id = UUID()
        downloadID = id
        downloadTask = Task {
            defer {
                if downloadID == id { downloadTask = nil; downloadID = nil }
            }
            do {
                let filename = model.filename
                
                try await downloadWhisper(model.url, filename) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self = self, self.downloadID == id, !Task.isCancelled else { return }
                        guard let task = self.downloadTask, !task.isCancelled else { return }
                        
                        self.downloadProgress = progress
                        if let index = self.downloadableModels.firstIndex(where: { $0.name == model.name }) {
                            self.downloadableModels[index].downloadProgress = progress
                        }
                    }
                }
                
                guard !Task.isCancelled else {
                    await MainActor.run {
                        guard self.downloadID == id else { return }
                        self.isDownloading = false
                        self.downloadingModelName = nil
                        self.downloadProgress = 0.0
                        if let index = self.downloadableModels.firstIndex(where: { $0.name == model.name }) {
                            self.downloadableModels[index].downloadProgress = 0.0
                        }
                    }
                    return
                }
                
                await MainActor.run {
                    guard self.downloadID == id else { return }
                    if let index = downloadableModels.firstIndex(where: { $0.name == model.name }) {
                        downloadableModels[index].isDownloaded = true
                        downloadableModels[index].downloadProgress = 0.0
                    }
                    isDownloading = false
                    downloadingModelName = nil
                    downloadProgress = 0.0
                    // A finished download becomes the model in use, whichever engine was running.
                    loadAvailableModels()
                    refreshModels()
                    if let info = speechModels.first(where: { $0.id == .whisper(filename: filename) }) {
                        useModel(info)
                    }
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard self.downloadID == id else { return }
                    isDownloading = false
                    downloadingModelName = nil
                    downloadProgress = 0.0
                    if let index = downloadableModels.firstIndex(where: { $0.name == model.name }) {
                        downloadableModels[index].downloadProgress = 0.0
                    }
                }
            } catch {
                guard self.downloadID == id, !Task.isCancelled else { return }
                await MainActor.run {
                    guard self.downloadID == id else { return }
                    isDownloading = false
                    downloadingModelName = nil
                    downloadProgress = 0.0
                    if let index = downloadableModels.firstIndex(where: { $0.name == model.name }) {
                        downloadableModels[index].downloadProgress = 0.0
                    }
                }
                throw error
            }
        }
        
        try await downloadTask?.value
    }
    
    func cancelDownload() {
        downloadID = nil
        downloadTask?.cancel()
        if let modelName = downloadingModelName {
            // Whatever engine is in use: in the single model list a Whisper download can run
            // while Parakeet transcribes.
            if let model = downloadableModels.first(where: { $0.name == modelName }) {
                let filename = model.filename
                WhisperModelManager.shared.cancelDownload(name: filename)
            }
            // Reset progress for the downloading model
            if let index = downloadableModels.firstIndex(where: { $0.name == modelName }) {
                downloadableModels[index].downloadProgress = 0.0
            }
            if let index = downloadableFluidAudioModels.firstIndex(where: { $0.name == modelName }) {
                downloadableFluidAudioModels[index].downloadProgress = 0.0
            }
        }
        isDownloading = false
        downloadingModelName = nil
        downloadProgress = 0.0
    }
    
    @MainActor
    func downloadFluidAudioModel(_ model: SettingsFluidAudioModel) async throws {
        guard !isDownloading else { return }
        try DiskSpaceUtil.ensureEnoughFreeSpaceForModelDownload()
        
        isDownloading = true
        downloadingModelName = model.name
        downloadProgress = 0.0
        
        if let index = downloadableFluidAudioModels.firstIndex(where: { $0.id == model.id }) {
            downloadableFluidAudioModels[index].downloadProgress = 0.0
        }
        
        var wasCancelled = false
        
        let id = UUID()
        downloadID = id
        downloadTask = Task {
            defer {
                if downloadID == id { downloadTask = nil; downloadID = nil }
            }
            do {
                let version: AsrModelVersion = model.version == "v2" ? .v2 : .v3
                
                guard !Task.isCancelled else {
                    await MainActor.run {
                        guard self.downloadID == id else { return }
                        self.isDownloading = false
                        self.downloadingModelName = nil
                        self.downloadProgress = 0.0
                        if let index = self.downloadableFluidAudioModels.firstIndex(where: { $0.id == model.id }) {
                            self.downloadableFluidAudioModels[index].downloadProgress = 0.0
                        }
                    }
                    throw CancellationError()
                }
                
                let modelId = model.id
                let models = try await downloadFluid(version) { [weak self] progress in
                    print("[ParakeetProgress] fraction=\(progress.fractionCompleted) phase=\(progress.phase)")
                    Task { @MainActor [weak self] in
                        guard let self = self, self.downloadID == id, !Task.isCancelled else { return }
                        guard let task = self.downloadTask, !task.isCancelled else { return }
                        self.downloadProgress = progress.fractionCompleted
                        if let index = self.downloadableFluidAudioModels.firstIndex(where: { $0.id == modelId }) {
                            self.downloadableFluidAudioModels[index].downloadProgress = progress.fractionCompleted
                        }
                    }
                }
                
                guard !Task.isCancelled else {
                    await MainActor.run {
                        guard self.downloadID == id else { return }
                        self.isDownloading = false
                        self.downloadingModelName = nil
                        self.downloadProgress = 0.0
                        if let index = self.downloadableFluidAudioModels.firstIndex(where: { $0.id == model.id }) {
                            self.downloadableFluidAudioModels[index].downloadProgress = 0.0
                        }
                    }
                    throw CancellationError()
                }
                
                let manager = AsrManager(config: .default)
                try await manager.loadModels(models)
                
                await MainActor.run {
                    guard self.downloadID == id else { return }
                    if let index = downloadableFluidAudioModels.firstIndex(where: { $0.id == model.id }) {
                        downloadableFluidAudioModels[index].isDownloaded = true
                        downloadableFluidAudioModels[index].downloadProgress = 0.0
                    }
                    isDownloading = false
                    downloadingModelName = nil
                    downloadProgress = 0.0
                    // A finished download becomes the model in use, whichever engine was running.
                    initializeFluidAudioModels()
                    refreshModels()
                    if let info = speechModels.first(where: { $0.id == .parakeet(version: model.version) }) {
                        useModel(info)
                    }
                }
            } catch is CancellationError {
                wasCancelled = true
                await MainActor.run {
                    guard self.downloadID == id else { return }
                    isDownloading = false
                    downloadingModelName = nil
                    downloadProgress = 0.0
                    if let index = downloadableFluidAudioModels.firstIndex(where: { $0.id == model.id }) {
                        downloadableFluidAudioModels[index].downloadProgress = 0.0
                    }
                }
                // Don't re-throw CancellationError - it's a manual cancellation
            } catch {
                guard self.downloadID == id, !Task.isCancelled else { return }
                // Check if we were cancelled before the error occurred
                if Task.isCancelled {
                    wasCancelled = true
                    await MainActor.run {
                        guard self.downloadID == id else { return }
                        isDownloading = false
                        downloadingModelName = nil
                        downloadProgress = 0.0
                        if let index = downloadableFluidAudioModels.firstIndex(where: { $0.id == model.id }) {
                            downloadableFluidAudioModels[index].downloadProgress = 0.0
                        }
                    }
                } else {
                    await MainActor.run {
                        guard self.downloadID == id else { return }
                        isDownloading = false
                        downloadingModelName = nil
                        downloadProgress = 0.0
                        if let index = downloadableFluidAudioModels.firstIndex(where: { $0.id == model.id }) {
                            downloadableFluidAudioModels[index].downloadProgress = 0.0
                        }
                    }
                    throw error
                }
            }
        }
        
        // Handle cancellation gracefully - don't throw if cancelled
        do {
            try await downloadTask?.value
        } catch is CancellationError {
            // Already handled in catch block above, just consume the error
            wasCancelled = true
        } catch {
            // If we were cancelled, don't throw
            if !wasCancelled {
                throw error
            }
        }
    }
    
    @MainActor
    func downloadFluidAudioModel() async throws {
        let versionString = AppPreferences.shared.fluidAudioModelVersion
        if let model = downloadableFluidAudioModels.first(where: { $0.version == versionString }) {
            try await downloadFluidAudioModel(model)
        }
    }
}

struct SettingsDownloadableModel: Identifiable {
    let id = UUID()
    let name: String
    var isDownloaded: Bool
    let url: URL
    let size: Int
    let description: String
    var downloadProgress: Double = 0.0
    let filename: String
    let preferredLanguage: String?

    var sizeString: String {
        formatModelSize(megabytes: size)
    }

    var huggingFacePageURL: URL? {
        makeHuggingFacePageURL(fromDownloadURL: url)
    }

    init(name: String, isDownloaded: Bool, url: URL, size: Int, description: String,
         filename: String? = nil, preferredLanguage: String? = nil) {
        self.name = name
        self.isDownloaded = isDownloaded
        self.url = url
        self.size = size
        self.description = description
        self.filename = filename ?? url.lastPathComponent
        self.preferredLanguage = preferredLanguage
    }
}

struct SettingsDownloadableModels {
    /// The Whisper models from onboarding (same names and descriptions, so a model is called
    /// the same everywhere), then language-specific fine-tunes.
    static let availableModels: [SettingsDownloadableModel] = OnboardingUnifiedModels.availableModels.compactMap { model in
        guard case .whisper(let url, let size) = model.type else { return nil }
        return SettingsDownloadableModel(name: model.name, isDownloaded: false, url: url, size: size,
                                         description: model.description)
    } + [
        SettingsDownloadableModel(
            name: "Whisper V3 Hebrew",
            isDownloaded: false,
            url: URL(string: "https://huggingface.co/ivrit-ai/whisper-large-v3-turbo-ggml/resolve/main/ggml-model.bin?download=true")!,
            size: 1624,
            description: String(localized: "Hebrew fine-tune of Turbo V3 by ivrit.ai. Sets the language to Hebrew."),
            filename: "ggml-ivrit-large-v3-turbo.bin",
            preferredLanguage: "he"
        )
    ]

    static func preferredLanguage(forFilename filename: String) -> String? {
        availableModels.first { $0.filename == filename }?.preferredLanguage
    }

    static func isVisible(_ model: SettingsDownloadableModel,
                          selectedLanguage: String,
                          systemLanguage: String) -> Bool {
        guard let lang = model.preferredLanguage else { return true }
        if model.isDownloaded { return true }
        return selectedLanguage == lang || systemLanguage == lang
    }
}

func countLabel(_ count: Int, singular: String, plural: String) -> String {
    count == 1 ? "\(count) \(singular)" : "\(count) \(plural)"
}

func formatModelSize(megabytes: Int) -> String {
    let formatter = ByteCountFormatter()
    formatter.allowedUnits = [.useMB, .useGB]
    formatter.countStyle = .file
    formatter.includesUnit = true
    formatter.isAdaptive = true
    return formatter.string(fromByteCount: Int64(megabytes) * 1000000)
}

func makeHuggingFacePageURL(fromDownloadURL url: URL) -> URL? {
    let absoluteString = url.absoluteString
    guard let range = absoluteString.range(of: "/resolve/") else { return nil }
    return URL(string: String(absoluteString[..<range.lowerBound]))
}

/// The Hugging Face owner (user / organization) from a model page URL,
/// e.g. https://huggingface.co/ivrit-ai/whisper-... -> "ivrit-ai".
func huggingFaceOwner(fromPageURL url: URL) -> String? {
    url.pathComponents.first { $0 != "/" }
}

struct Settings {
    static let asianLanguages: Set<String> = ["zh", "ja", "ko"]
    
    var selectedLanguage: String
    var suppressBlankAudio: Bool
    var showTimestamps: Bool
    var temperature: Double
    var noSpeechThreshold: Double
    var initialPrompt: String
    var useBeamSearch: Bool
    var beamSize: Int
    var useAsianAutocorrect: Bool
    var chineseScript: ChineseScript
    
    var isAsianLanguage: Bool {
        Settings.asianLanguages.contains(selectedLanguage)
    }
    
    var shouldApplyAsianAutocorrect: Bool {
        isAsianLanguage && useAsianAutocorrect
    }
    
    init() {
        let prefs = AppPreferences.shared
        self.selectedLanguage = prefs.whisperLanguage
        self.suppressBlankAudio = prefs.suppressBlankAudio
        self.showTimestamps = prefs.showTimestamps
        self.temperature = prefs.temperature
        self.noSpeechThreshold = prefs.noSpeechThreshold
        self.initialPrompt = prefs.initialPrompt.isEmpty && ChineseScript.applies(toLanguage: prefs.whisperLanguage)
            ? TranscriptionDefaults.chineseEnglishPrompt
            : prefs.initialPrompt
        self.useBeamSearch = prefs.useBeamSearch
        self.beamSize = prefs.beamSize
        self.useAsianAutocorrect = prefs.useAsianAutocorrect
        self.chineseScript = ChineseScript(rawValue: prefs.chineseScript) ?? .traditional
    }
}

struct SettingsFluidAudioModel: Identifiable {
    let id = UUID()
    let name: String
    let version: String
    var isDownloaded: Bool
    let description: String
    let size: Int
    var downloadProgress: Double = 0.0

    var sizeString: String {
        formatModelSize(megabytes: size)
    }
}

struct SettingsFluidAudioModels {
    /// Parakeet versions, described as in onboarding.
    static let availableModels = [
        SettingsFluidAudioModel(
            name: "Parakeet v3",
            version: "v3",
            isDownloaded: false,
            description: parakeetDescription("v3") ?? String(localized: "Multilingual, 25 languages"),
            size: 483
        ),
        SettingsFluidAudioModel(
            name: "Parakeet v2",
            version: "v2",
            isDownloaded: false,
            description: parakeetDescription("v2") ?? String(localized: "English-only, higher recall"),
            size: 464
        )
    ]

    private static func parakeetDescription(_ version: String) -> String? {
        OnboardingUnifiedModels.availableModels.first {
            if case .parakeet(let v) = $0.type { return v == version }
            return false
        }?.description
    }
}

enum OnboardingModelType {
    case whisper(url: URL, size: Int)
    case parakeet(version: String)
}

struct OnboardingUnifiedModel: Identifiable {
    let id = UUID()
    let name: String
    var isDownloaded: Bool
    let description: String
    let type: OnboardingModelType
    var downloadProgress: Double = 0.0

    var huggingFacePageURL: URL? {
        switch type {
        case .whisper(let url, _):
            return makeHuggingFacePageURL(fromDownloadURL: url)
        case .parakeet(let version):
            let repo = version == "v2" ? "parakeet-tdt-0.6b-v2-coreml" : "parakeet-tdt-0.6b-v3-coreml"
            return URL(string: "https://huggingface.co/FluidInference/\(repo)")
        }
    }
}

struct OnboardingUnifiedModels {
    /// The first model is the recommended one-click download in onboarding.
    static let availableModels = [
        OnboardingUnifiedModel(
            name: "Whisper V3 Large",
            isDownloaded: false,
            description: String(localized: "Most accurate for lectures that mix Chinese and English"),
            type: .whisper(
                url: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin?download=true")!,
                size: 1624
            )
        ),
        OnboardingUnifiedModel(
            name: "Whisper Medium",
            isDownloaded: false,
            description: String(localized: "Balanced speed and accuracy"),
            type: .whisper(
                url: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q8_0.bin?download=true")!,
                size: 874
            )
        ),
        OnboardingUnifiedModel(
            name: "Whisper Small",
            isDownloaded: false,
            description: String(localized: "Smallest download; may skip English parts in long recordings"),
            type: .whisper(
                url: URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin?download=true")!,
                size: 574
            )
        ),
        OnboardingUnifiedModel(
            name: "Parakeet v3",
            isDownloaded: false,
            description: String(localized: "Fastest. English and European languages only — no Chinese"),
            type: .parakeet(version: "v3")
        ),
        OnboardingUnifiedModel(
            name: "Parakeet v2",
            isDownloaded: false,
            description: String(localized: "Fastest. English only — no Chinese"),
            type: .parakeet(version: "v2")
        )
    ]
}
