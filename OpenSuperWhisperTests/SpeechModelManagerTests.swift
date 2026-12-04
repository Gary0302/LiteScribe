import XCTest
@testable import OpenSuperWhisper

/// In-memory model preferences, so these tests never touch the user's real selection.
private final class MemoryModelPreferences: SpeechModelPreferences {
    var selectedEngine = "whisper"
    var selectedWhisperModelPath: String?
    var fluidAudioModelVersion = "v3"
    var languageBeforeParakeet: String?
    var outsideWhisperModelPaths: [String] = []
}

/// Settings → Speech Model: listing, Use, Delete and the fallback when the model in use goes away.
/// Models live in a scratch folder; files are removed instead of trashed.
@MainActor
final class SpeechModelManagerTests: XCTestCase {
    private var root: URL!
    private var storage: SpeechModelStorage!
    private var prefs: MemoryModelPreferences!
    private var reloads = 0
    private var savedLanguage: String!

    private let large = "ggml-large-v3-turbo.bin"
    private let medium = "ggml-large-v3-turbo-q8_0.bin"
    private let small = "ggml-large-v3-turbo-q5_0.bin"

    override func setUp() async throws {
        savedLanguage = AppPreferences.shared.whisperLanguage
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SpeechModelManagerTests-\(UUID().uuidString)", isDirectory: true)
        var storage = SpeechModelStorage.rooted(at: root, remove: { try FileManager.default.removeItem(at: $0) })
        let folder = storage.parakeetDirectory
        storage.isParakeetComplete = { FileManager.default.fileExists(atPath: folder($0).appendingPathComponent("model.bin").path) }
        self.storage = storage
        try FileManager.default.createDirectory(at: storage.whisperDirectory, withIntermediateDirectories: true)
        prefs = MemoryModelPreferences()
        reloads = 0
    }

    override func tearDown() async throws {
        AppPreferences.shared.whisperLanguage = savedLanguage
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Helpers

    @discardableResult
    private func addWhisper(_ filename: String, bytes: Int = 4096) throws -> URL {
        let url = storage.whisperDirectory.appendingPathComponent(filename)
        try Data(count: bytes).write(to: url)
        return url
    }

    @discardableResult
    private func addParakeet(_ version: String) throws -> URL {
        let folder = storage.parakeetDirectory(version)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(count: 2048).write(to: folder.appendingPathComponent("model.bin"))
        return folder
    }

    private func makeViewModel(downloadWhisper: @escaping (URL, String, @escaping (Double) -> Void) async throws -> Void = { _, _, _ in }) -> SettingsViewModel {
        SettingsViewModel(
            downloadWhisper: downloadWhisper,
            downloadFluid: { _, _ in throw CancellationError() },
            modelStorage: storage,
            modelPreferences: prefs,
            reloadEngine: { [weak self] in self?.reloads += 1 }
        )
    }

    private func model(_ id: SpeechModelID, in vm: SettingsViewModel) throws -> SpeechModelInfo {
        try XCTUnwrap(vm.speechModels.first { $0.id == id }, "\(id) is not listed")
    }

    // MARK: Listing

    func testListShowsEveryCatalogModelAndMarksTheOneInUse() throws {
        let mediumURL = try addWhisper(medium)
        prefs.selectedWhisperModelPath = mediumURL.path
        let vm = makeViewModel()

        let ids = vm.speechModels.map(\.id)
        for id in [SpeechModelID.whisper(filename: large), .whisper(filename: medium), .whisper(filename: small),
                   .parakeet(version: "v3"), .parakeet(version: "v2")] {
            XCTAssertTrue(ids.contains(id), "\(id) missing from the list")
        }
        let inUse = try model(.whisper(filename: medium), in: vm)
        XCTAssertTrue(inUse.isDownloaded)
        XCTAssertTrue(inUse.isInUse)
        XCTAssertEqual(vm.modelInUse?.id, .whisper(filename: medium))
        XCTAssertFalse(try model(.whisper(filename: large), in: vm).isDownloaded)
        XCTAssertGreaterThanOrEqual(vm.modelsDiskUsage, 4096)
        XCTAssertEqual(reloads, 0, "Opening Settings must not reload the engine")
        XCTAssertEqual(prefs.selectedWhisperModelPath, mediumURL.path, "Opening Settings must not change the selection")
    }

    func testFilesAddedByHandAreListedAndDeletable() throws {
        try addWhisper("ggml-custom.bin")
        let vm = makeViewModel()
        let custom = try model(.whisper(filename: "ggml-custom.bin"), in: vm)
        XCTAssertTrue(custom.isDownloaded)
        XCTAssertTrue(custom.canDelete)
        XCTAssertFalse(custom.isCatalogModel)
    }

    // MARK: Use

    func testUseSwitchesEngineReloadsOnceAndRestoresLanguage() throws {
        let mediumURL = try addWhisper(medium)
        try addParakeet("v3")
        prefs.selectedWhisperModelPath = mediumURL.path
        let vm = makeViewModel()
        vm.selectedLanguage = "auto"

        vm.useModel(try model(.parakeet(version: "v3"), in: vm))
        XCTAssertEqual(prefs.selectedEngine, "fluidaudio")
        XCTAssertEqual(prefs.fluidAudioModelVersion, "v3")
        XCTAssertEqual(prefs.selectedWhisperModelPath, mediumURL.path, "The Whisper choice is kept for switching back")
        XCTAssertEqual(reloads, 1)
        XCTAssertEqual(vm.modelInUse?.id, .parakeet(version: "v3"))
        XCTAssertEqual(vm.selectedLanguage, "en", "Parakeet has no automatic detection")

        vm.useModel(try model(.whisper(filename: medium), in: vm))
        XCTAssertEqual(prefs.selectedEngine, "whisper")
        XCTAssertEqual(prefs.selectedWhisperModelPath, mediumURL.path)
        XCTAssertEqual(reloads, 2)
        XCTAssertEqual(vm.modelInUse?.id, .whisper(filename: medium))
        XCTAssertEqual(vm.selectedLanguage, "auto", "Whisper gets its automatic detection back")
    }

    func testUseIgnoresModelsThatAreNotDownloaded() throws {
        let vm = makeViewModel()
        vm.useModel(try model(.whisper(filename: large), in: vm))
        XCTAssertNil(prefs.selectedWhisperModelPath)
        XCTAssertEqual(reloads, 0)
    }

    func testFinishedDownloadBecomesTheModelInUse() async throws {
        try addParakeet("v3")
        prefs.selectedEngine = "fluidaudio"
        let directory = storage.whisperDirectory
        let vm = makeViewModel(downloadWhisper: { _, name, progress in
            try Data(count: 1024).write(to: directory.appendingPathComponent(name))
            progress(1)
        })
        let item = try XCTUnwrap(vm.downloadableModels.first { $0.filename == small })

        try await vm.downloadModel(item)

        XCTAssertEqual(prefs.selectedEngine, "whisper")
        XCTAssertEqual(prefs.selectedWhisperModelPath, directory.appendingPathComponent(small).path)
        XCTAssertEqual(vm.modelInUse?.id, .whisper(filename: small))
        XCTAssertEqual(reloads, 1)
        XCTAssertFalse(vm.isDownloading)
    }

    // MARK: Delete

    func testDeletingAModelNotInUseKeepsTheSelection() throws {
        let largeURL = try addWhisper(large, bytes: 8192)
        let mediumURL = try addWhisper(medium)
        prefs.selectedWhisperModelPath = mediumURL.path
        let vm = makeViewModel()
        let usageBefore = vm.modelsDiskUsage

        let outcome = try vm.deleteModel(try model(.whisper(filename: large), in: vm))

        XCTAssertEqual(outcome, .deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: largeURL.path))
        XCTAssertEqual(prefs.selectedWhisperModelPath, mediumURL.path)
        XCTAssertEqual(reloads, 0)
        XCTAssertFalse(try model(.whisper(filename: large), in: vm).isDownloaded)
        XCTAssertLessThan(vm.modelsDiskUsage, usageBefore)
    }

    func testDeletingTheModelInUseFallsBackToTheSameEngineFirst() throws {
        try addWhisper(medium)
        let v3 = try addParakeet("v3")
        try addParakeet("v2")
        prefs.selectedEngine = "fluidaudio"
        prefs.fluidAudioModelVersion = "v3"
        let vm = makeViewModel()

        let outcome = try vm.deleteModel(try model(.parakeet(version: "v3"), in: vm))

        guard case .switched(let fallback) = outcome else { return XCTFail("Expected a fallback, got \(outcome)") }
        XCTAssertEqual(fallback.id, .parakeet(version: "v2"), "Same engine before Whisper Medium, which is earlier in the list")
        XCTAssertFalse(FileManager.default.fileExists(atPath: v3.path))
        XCTAssertEqual(prefs.selectedEngine, "fluidaudio")
        XCTAssertEqual(prefs.fluidAudioModelVersion, "v2")
        XCTAssertEqual(vm.modelInUse?.id, .parakeet(version: "v2"))
        XCTAssertEqual(reloads, 1)
    }

    func testDeletingTheModelInUseFallsBackToAnotherEngine() throws {
        let mediumURL = try addWhisper(medium)
        try addParakeet("v3")
        prefs.selectedWhisperModelPath = mediumURL.path
        let vm = makeViewModel()

        let outcome = try vm.deleteModel(try model(.whisper(filename: medium), in: vm))

        guard case .switched(let fallback) = outcome else { return XCTFail("Expected a fallback, got \(outcome)") }
        XCTAssertEqual(fallback.id, .parakeet(version: "v3"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mediumURL.path))
        XCTAssertEqual(prefs.selectedEngine, "fluidaudio")
        XCTAssertNil(prefs.selectedWhisperModelPath, "The Whisper preference must not point at a deleted file")
        XCTAssertEqual(reloads, 1)
    }

    func testDeletingTheLastModelLeavesNoModelInsteadOfRedownloading() throws {
        let v3 = try addParakeet("v3")
        prefs.selectedEngine = "fluidaudio"
        let vm = makeViewModel()
        let only = try model(.parakeet(version: "v3"), in: vm)
        XCTAssertTrue(vm.deletionConsequence(for: only).contains(String(localized: "This is your only downloaded model. You won't be able to transcribe until you download another one.")))

        let outcome = try vm.deleteModel(only)

        XCTAssertEqual(outcome, .noModelLeft)
        XCTAssertFalse(FileManager.default.fileExists(atPath: v3.path))
        // Parakeet's engine downloads a missing model on load; Whisper without a file reports instead.
        XCTAssertEqual(prefs.selectedEngine, "whisper")
        XCTAssertNil(prefs.selectedWhisperModelPath)
        XCTAssertNil(vm.modelInUse)
        XCTAssertFalse(vm.speechModels.contains { $0.isDownloaded })
        XCTAssertEqual(vm.modelsDiskUsage, 0)
        XCTAssertEqual(reloads, 1)
    }

    func testDeletingTheWhisperFileBehindParakeetClearsThePathWithoutReloading() throws {
        let mediumURL = try addWhisper(medium)
        try addParakeet("v3")
        prefs.selectedEngine = "fluidaudio"
        prefs.selectedWhisperModelPath = mediumURL.path
        let vm = makeViewModel()

        let outcome = try vm.deleteModel(try model(.whisper(filename: medium), in: vm))

        XCTAssertEqual(outcome, .deleted)
        XCTAssertNil(prefs.selectedWhisperModelPath)
        XCTAssertEqual(prefs.selectedEngine, "fluidaudio")
        XCTAssertEqual(reloads, 0)
    }

    func testModelSelectedFromAnotherFolderIsShownButNeverDeleted() throws {
        let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let external = elsewhere.appendingPathComponent(large)
        try Data(count: 1024).write(to: external)
        prefs.selectedWhisperModelPath = external.path
        let vm = makeViewModel()
        let row = try model(.whisper(filename: large), in: vm)

        XCTAssertTrue(row.isDownloaded)
        XCTAssertTrue(row.isInUse)
        XCTAssertFalse(row.canDelete)
        XCTAssertEqual(row.externalURL?.path, external.path)
        XCTAssertEqual(vm.modelsDiskUsage, 0, "Only files in LiteScribe's folders count as its disk use")
        XCTAssertThrowsError(try vm.deleteModel(row))
        XCTAssertTrue(FileManager.default.fileExists(atPath: external.path))
        XCTAssertEqual(prefs.selectedWhisperModelPath, external.path)
    }

    func testModelFromAnotherFolderStaysListedAfterSwitchingAway() throws {
        let elsewhere = root.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let external = elsewhere.appendingPathComponent(large)
        try Data(count: 1024).write(to: external)
        let mediumURL = try addWhisper(medium)
        try addParakeet("v3")
        prefs.selectedWhisperModelPath = external.path
        let vm = makeViewModel()

        vm.useModel(try model(.whisper(filename: medium), in: vm))
        XCTAssertEqual(prefs.selectedWhisperModelPath, mediumURL.path)
        let largeRow = try model(.whisper(filename: large), in: vm)
        XCTAssertTrue(largeRow.isDownloaded, "The file from another folder must not turn into a Download row")
        XCTAssertFalse(largeRow.isInUse)
        XCTAssertFalse(largeRow.canDelete)

        // Through Parakeet and back: still listed, and Use restores the original path.
        vm.useModel(try model(.parakeet(version: "v3"), in: vm))
        vm.useModel(try model(.whisper(filename: large), in: vm))
        XCTAssertEqual(prefs.selectedEngine, "whisper")
        XCTAssertEqual(prefs.selectedWhisperModelPath, external.path)
        XCTAssertEqual(vm.modelInUse?.id, .whisper(filename: large))
        XCTAssertTrue(FileManager.default.fileExists(atPath: external.path))
    }

    func testRedownloadingTheSelectedModelReloadsTheEngine() async throws {
        // The selected file was removed in Finder; downloading it again keeps the same selection.
        let smallPath = storage.whisperDirectory.appendingPathComponent(small).path
        prefs.selectedWhisperModelPath = smallPath
        let directory = storage.whisperDirectory
        let vm = makeViewModel(downloadWhisper: { _, name, _ in
            try Data(count: 1024).write(to: directory.appendingPathComponent(name))
        })
        XCTAssertNil(vm.modelInUse)
        let item = try XCTUnwrap(vm.downloadableModels.first { $0.filename == small })

        try await vm.downloadModel(item)

        XCTAssertEqual(prefs.selectedWhisperModelPath, smallPath)
        XCTAssertEqual(vm.modelInUse?.id, .whisper(filename: small))
        XCTAssertEqual(reloads, 1, "The engine must load the file that came back")
    }

    func testLibraryRefusesToRemoveFilesOutsideTheModelsFolder() throws {
        let outside = root.appendingPathComponent(large)
        try Data(count: 16).write(to: outside)
        let info = SpeechModelInfo(id: .whisper(filename: large), name: "X", description: "", downloadBytes: nil,
                                   downloadName: nil, pageURL: nil, managedURL: outside)
        XCTAssertThrowsError(try SpeechModelLibrary(storage: storage).remove(info))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
    }

    func testFallbackPrefersTheSameEngineThenCatalogOrder() {
        func info(_ id: SpeechModelID, downloaded: Bool) -> SpeechModelInfo {
            SpeechModelInfo(id: id, name: "\(id)", description: "", downloadBytes: nil, downloadName: nil, pageURL: nil,
                            managedURL: downloaded ? URL(fileURLWithPath: "/tmp/x") : nil)
        }
        let models = [info(.whisper(filename: large), downloaded: true),
                      info(.whisper(filename: medium), downloaded: false),
                      info(.whisper(filename: small), downloaded: true),
                      info(.parakeet(version: "v3"), downloaded: true)]
        XCTAssertEqual(SpeechModelLibrary.fallback(afterDeleting: .whisper(filename: large), among: models)?.id,
                       .whisper(filename: small))
        XCTAssertEqual(SpeechModelLibrary.fallback(afterDeleting: .parakeet(version: "v3"), among: models)?.id,
                       .whisper(filename: large))
        XCTAssertNil(SpeechModelLibrary.fallback(afterDeleting: .parakeet(version: "v3"),
                                                 among: [info(.parakeet(version: "v3"), downloaded: true)]))
    }

    // MARK: No model

    func testMissingModelErrorPointsToSettings() {
        let message = TranscriptionError.contextInitializationFailed.localizedDescription
        XCTAssertFalse(message.contains("TranscriptionError"))
        XCTAssertEqual(message, String(localized: "LiteScribe couldn't load a speech model. Download or choose one in Settings → Speech Model."))
    }
}
