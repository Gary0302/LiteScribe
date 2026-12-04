//
//  OnboardingViewModel.swift
//  OpenSuperWhisper
//
//  Created by user on 08.02.2025.
//

import Foundation
import SwiftUI
import FluidAudio

enum OnboardingShortcutOption: String, CaseIterable {
    case keyCombination
    case rightOption
}

extension OnboardingUnifiedModel {
    var isParakeet: Bool {
        if case .parakeet = type { return true }
        return false
    }

    /// Download size, e.g. "1.62 GB".
    var sizeString: String? {
        switch type {
        case .whisper(_, let size):
            return formatModelSize(megabytes: size)
        case .parakeet(let version):
            return SettingsFluidAudioModels.availableModels
                .first { $0.version == version }
                .map { formatModelSize(megabytes: $0.size) }
        }
    }
}

@MainActor
class OnboardingViewModel: ObservableObject {
    /// A download that ended with an error. Shown next to its model until the next attempt.
    struct DownloadFailure: Equatable {
        let modelId: UUID
        let message: String
        let detail: String
    }

    @Published var selectedShortcut: OnboardingShortcutOption {
        didSet {
            switch selectedShortcut {
            case .keyCombination:
                AppPreferences.shared.modifierOnlyHotkey = ModifierKey.none.rawValue
            case .rightOption:
                AppPreferences.shared.modifierOnlyHotkey = ModifierKey.rightOption.rawValue
                AppPreferences.shared.lastModifierOnlyHotkey = ModifierKey.rightOption.rawValue
            }
            NotificationCenter.default.post(name: .hotkeySettingsChanged, object: nil)
        }
    }

    @Published var unifiedModels: [OnboardingUnifiedModel] = []
    @Published var selectedModelId: UUID?
    @Published var isDownloading: Bool = false
    @Published var downloadProgress: Double = 0.0
    @Published var downloadingModelName: String?
    @Published private(set) var downloadFailure: DownloadFailure?

    /// Transcription language set up by onboarding: automatic detection, or the
    /// system language on Macs set to a supported language other than English or Chinese.
    let defaultLanguage: String

    private let modelManager = WhisperModelManager.shared
    private var downloadTask: Task<Void, Error>?
    private var downloadID: UUID?

    private let downloadFluid: (AsrModelVersion, ProgressHandler?) async throws -> AsrModels

    init(downloadFluid: @escaping (AsrModelVersion, ProgressHandler?) async throws -> AsrModels = {
        try await AsrModels.downloadAndLoad(version: $0, progressHandler: $1)
    }) {
        self.downloadFluid = downloadFluid
        // Automatic detection handles lectures that mix Chinese and English.
        let language = Self.defaultTranscriptionLanguage()
        self.defaultLanguage = language
        AppPreferences.shared.whisperLanguage = language

        let currentHotkey = ModifierKey(rawValue: AppPreferences.shared.modifierOnlyHotkey) ?? .none
        if currentHotkey == .none && !AppPreferences.shared.hasCompletedOnboarding {
            // Default to key combination mode — does NOT require Input Monitoring permission.
            // Users can switch to single modifier key mode later in Settings if they prefer.
            self.selectedShortcut = .keyCombination
            AppPreferences.shared.modifierOnlyHotkey = ModifierKey.none.rawValue
            NotificationCenter.default.post(name: .hotkeySettingsChanged, object: nil)
        } else {
            self.selectedShortcut = currentHotkey == .rightOption ? .rightOption : .keyCombination
        }

        initializeUnifiedModels()
    }

    /// "auto" for English, Chinese and unsupported system languages; otherwise the system language.
    static func defaultTranscriptionLanguage(preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        guard let identifier = preferredLanguages.first,
              let code = Locale(identifier: identifier).language.languageCode?.identifier.lowercased()
        else { return "auto" }
        if code == "en" || code == "zh" { return "auto" }
        return LanguageUtil.availableLanguages.contains(code) ? code : "auto"
    }

    func initializeUnifiedModels() {
        unifiedModels = OnboardingUnifiedModels.availableModels.map { model in
            var updatedModel = model
            switch model.type {
            case .whisper(let url, _):
                let filename = url.lastPathComponent
                updatedModel.isDownloaded = modelManager.isModelDownloaded(name: filename)
            case .parakeet(let version):
                updatedModel.isDownloaded = isFluidAudioModelDownloaded(version: version)
            }
            return updatedModel
        }

        // Prefer the model already in use; otherwise the first one that is ready.
        // Preferences are written only when the user picks a model or finishes.
        if selectedModelId == nil {
            let current = unifiedModels.first { $0.isDownloaded && matchesPreferences($0) }
            selectedModelId = (current ?? unifiedModels.first { $0.isDownloaded })?.id
        }
    }

    func isFluidAudioModelDownloaded(version: String) -> Bool {
        let asrVersion: AsrModelVersion = version == "v2" ? .v2 : .v3
        let cacheDirectory = AsrModels.defaultCacheDirectory(for: asrVersion)
        return AsrModels.modelsExist(at: cacheDirectory, version: asrVersion)
    }

    private func matchesPreferences(_ model: OnboardingUnifiedModel) -> Bool {
        let prefs = AppPreferences.shared
        switch model.type {
        case .whisper(let url, _):
            guard prefs.selectedEngine == "whisper", let path = prefs.selectedWhisperModelPath else { return false }
            return URL(fileURLWithPath: path).lastPathComponent == url.lastPathComponent
        case .parakeet(let version):
            return prefs.selectedEngine == "fluidaudio" && prefs.fluidAudioModelVersion == version
        }
    }

    // MARK: State for the views

    /// The one-click path: the first model in the list.
    var recommendedModel: OnboardingUnifiedModel? { unifiedModels.first }
    var otherModels: [OnboardingUnifiedModel] { Array(unifiedModels.dropFirst()) }

    var selectedModel: OnboardingUnifiedModel? {
        unifiedModels.first { $0.id == selectedModelId }
    }

    var canContinue: Bool {
        guard let selectedId = selectedModelId else { return false }
        return unifiedModels.contains { $0.id == selectedId && $0.isDownloaded }
    }

    /// Onboarding can end once a model is ready and nothing is still downloading.
    var canFinish: Bool { canContinue && !isDownloading }

    func isSelected(_ model: OnboardingUnifiedModel) -> Bool {
        selectedModelId == model.id && model.isDownloaded
    }

    func isDownloading(_ model: OnboardingUnifiedModel) -> Bool {
        isDownloading && downloadingModelName == model.name
    }

    func failure(for model: OnboardingUnifiedModel) -> DownloadFailure? {
        downloadFailure?.modelId == model.id ? downloadFailure : nil
    }

    // MARK: Actions

    func selectModel(_ model: OnboardingUnifiedModel) {
        selectedModelId = model.id
        let prefs = AppPreferences.shared

        switch model.type {
        case .whisper(let url, _):
            prefs.selectedEngine = "whisper"
            let modelPath = modelManager.modelsDirectory.appendingPathComponent(url.lastPathComponent).path
            prefs.selectedWhisperModelPath = modelPath
        case .parakeet(let version):
            prefs.selectedEngine = "fluidaudio"
            prefs.fluidAudioModelVersion = version
        }

        // Parakeet has no automatic detection: fall back like Settings does, and
        // return to the onboarding default when switching back to Whisper.
        let supported = LanguageUtil.supportedLanguages(
            engine: prefs.selectedEngine,
            fluidAudioModelVersion: prefs.fluidAudioModelVersion
        )
        let language = supported.contains(defaultLanguage)
            ? defaultLanguage
            : LanguageUtil.fallbackLanguage(engine: prefs.selectedEngine)
        if prefs.whisperLanguage != language {
            prefs.whisperLanguage = language
            NotificationCenter.default.post(name: .appPreferencesLanguageChanged, object: nil)
        }
    }

    /// Starts a download that keeps running when the user moves to another step.
    /// Errors are published in `downloadFailure`; cancelling is not an error.
    func startDownload(_ model: OnboardingUnifiedModel) {
        guard !isDownloading else { return }
        downloadFailure = nil
        Task {
            do {
                try await downloadModel(model)
            } catch is CancellationError {
            } catch {
                let message = (error as? DiskSpaceError)?.errorDescription
                    ?? String(localized: "The download didn't finish. Check your internet connection and try again.")
                downloadFailure = DownloadFailure(modelId: model.id, message: message, detail: error.localizedDescription)
            }
        }
    }

    /// Saves the chosen model and loads it, so the first recording can be transcribed.
    func finish() {
        if let model = selectedModel, model.isDownloaded {
            selectModel(model)
        }
        TranscriptionService.shared.reloadEngine()
    }

    @MainActor
    func downloadModel(_ model: OnboardingUnifiedModel) async throws {
        guard !isDownloading else { return }
        try DiskSpaceUtil.ensureEnoughFreeSpaceForModelDownload()

        isDownloading = true
        downloadingModelName = model.name
        downloadProgress = 0.0

        if let index = unifiedModels.firstIndex(where: { $0.id == model.id }) {
            unifiedModels[index].downloadProgress = 0.0
        }

        switch model.type {
        case .whisper(let url, _):
            try await downloadWhisperModel(model: model, url: url)
        case .parakeet(let version):
            try await downloadParakeetModel(model: model, version: version)
        }
    }

    @MainActor
    private func downloadWhisperModel(model: OnboardingUnifiedModel, url: URL) async throws {
        let id = UUID()
        downloadID = id
        downloadTask = Task {
            defer {
                if downloadID == id { downloadTask = nil; downloadID = nil }
            }
            do {
                let filename = url.lastPathComponent

                try await modelManager.downloadModel(url: url, name: filename) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self = self, self.downloadID == id, !Task.isCancelled else { return }
                        guard let task = self.downloadTask, !task.isCancelled else { return }

                        self.downloadProgress = progress
                        if let index = self.unifiedModels.firstIndex(where: { $0.id == model.id }) {
                            self.unifiedModels[index].downloadProgress = progress
                        }
                    }
                }

                guard !Task.isCancelled else {
                    await MainActor.run {
                        guard self.downloadID == id else { return }
                        self.isDownloading = false
                        self.downloadingModelName = nil
                        self.downloadProgress = 0.0
                        if let index = self.unifiedModels.firstIndex(where: { $0.id == model.id }) {
                            self.unifiedModels[index].downloadProgress = 0.0
                        }
                    }
                    throw CancellationError()
                }

                await MainActor.run {
                    guard self.downloadID == id else { return }
                    if let index = unifiedModels.firstIndex(where: { $0.id == model.id }) {
                        unifiedModels[index].isDownloaded = true
                        unifiedModels[index].downloadProgress = 0.0
                    }
                    selectModel(model)
                    isDownloading = false
                    downloadingModelName = nil
                    downloadProgress = 0.0
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard self.downloadID == id else { return }
                    isDownloading = false
                    downloadingModelName = nil
                    downloadProgress = 0.0
                    if let index = unifiedModels.firstIndex(where: { $0.id == model.id }) {
                        unifiedModels[index].downloadProgress = 0.0
                    }
                }
            } catch {
                guard self.downloadID == id, !Task.isCancelled else { return }
                await MainActor.run {
                    guard self.downloadID == id else { return }
                    isDownloading = false
                    downloadingModelName = nil
                    downloadProgress = 0.0
                    if let index = unifiedModels.firstIndex(where: { $0.id == model.id }) {
                        unifiedModels[index].downloadProgress = 0.0
                    }
                }
                throw error
            }
        }

        try await downloadTask?.value
    }

    @MainActor
    private func downloadParakeetModel(model: OnboardingUnifiedModel, version: String) async throws {
        var wasCancelled = false

        let id = UUID()
        downloadID = id
        downloadTask = Task {
            defer {
                if downloadID == id { downloadTask = nil; downloadID = nil }
            }
            do {
                let asrVersion: AsrModelVersion = version == "v2" ? .v2 : .v3

                guard !Task.isCancelled else {
                    await MainActor.run {
                        guard self.downloadID == id else { return }
                        self.isDownloading = false
                        self.downloadingModelName = nil
                        self.downloadProgress = 0.0
                        if let index = self.unifiedModels.firstIndex(where: { $0.id == model.id }) {
                            self.unifiedModels[index].downloadProgress = 0.0
                        }
                    }
                    throw CancellationError()
                }

                let modelId = model.id
                let models = try await downloadFluid(asrVersion) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self = self, self.downloadID == id, !Task.isCancelled else { return }
                        guard let task = self.downloadTask, !task.isCancelled else { return }
                        self.downloadProgress = progress.fractionCompleted
                        if let index = self.unifiedModels.firstIndex(where: { $0.id == modelId }) {
                            self.unifiedModels[index].downloadProgress = progress.fractionCompleted
                        }
                    }
                }

                guard !Task.isCancelled else {
                    await MainActor.run {
                        guard self.downloadID == id else { return }
                        self.isDownloading = false
                        self.downloadingModelName = nil
                        self.downloadProgress = 0.0
                        if let index = self.unifiedModels.firstIndex(where: { $0.id == model.id }) {
                            self.unifiedModels[index].downloadProgress = 0.0
                        }
                    }
                    throw CancellationError()
                }

                let manager = AsrManager(config: .default)
                try await manager.loadModels(models)

                await MainActor.run {
                    guard self.downloadID == id else { return }
                    if let index = unifiedModels.firstIndex(where: { $0.id == model.id }) {
                        unifiedModels[index].isDownloaded = true
                        unifiedModels[index].downloadProgress = 1.0
                    }
                    selectModel(model)
                    isDownloading = false
                    downloadingModelName = nil
                    downloadProgress = 1.0
                }
            } catch is CancellationError {
                wasCancelled = true
                await MainActor.run {
                    guard self.downloadID == id else { return }
                    isDownloading = false
                    downloadingModelName = nil
                    downloadProgress = 0.0
                    if let index = unifiedModels.firstIndex(where: { $0.id == model.id }) {
                        unifiedModels[index].downloadProgress = 0.0
                    }
                }
            } catch {
                guard self.downloadID == id, !Task.isCancelled else { return }
                if Task.isCancelled {
                    wasCancelled = true
                    await MainActor.run {
                        guard self.downloadID == id else { return }
                        isDownloading = false
                        downloadingModelName = nil
                        downloadProgress = 0.0
                        if let index = unifiedModels.firstIndex(where: { $0.id == model.id }) {
                            unifiedModels[index].downloadProgress = 0.0
                        }
                    }
                } else {
                    await MainActor.run {
                        guard self.downloadID == id else { return }
                        isDownloading = false
                        downloadingModelName = nil
                        downloadProgress = 0.0
                        if let index = unifiedModels.firstIndex(where: { $0.id == model.id }) {
                            unifiedModels[index].downloadProgress = 0.0
                        }
                    }
                    throw error
                }
            }
        }

        do {
            try await downloadTask?.value
        } catch is CancellationError {
            wasCancelled = true
        } catch {
            if !wasCancelled {
                throw error
            }
        }
    }

    func cancelDownload() {
        downloadID = nil
        downloadTask?.cancel()
        if let modelName = downloadingModelName {
            if let model = unifiedModels.first(where: { $0.name == modelName }) {
                if case .whisper(let url, _) = model.type {
                    let filename = url.lastPathComponent
                    modelManager.cancelDownload(name: filename)
                }
            }
            if let index = unifiedModels.firstIndex(where: { $0.name == modelName }) {
                unifiedModels[index].downloadProgress = 0.0
            }
        }
        isDownloading = false
        downloadingModelName = nil
        downloadProgress = 0.0
    }
}
