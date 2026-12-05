import GRDB
import XCTest
@testable import OpenSuperWhisper

/// Import of audio, transcripts and exported folders (e.g. "date title [ID].mp3/.txt").
final class LiteScribeImportTests: XCTestCase {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
    private static let mp3 = repoRoot.appendingPathComponent("OpenSuperWhisperTests/Fixtures/jfk.mp3")

    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiteScribeImportTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: mp3

    func testMP3DecodesThroughTheAppsConversionPath() async throws {
        let converted = try await WhisperEngine().convertAudioToPCM(fileURL: Self.mp3)
        let samples = try XCTUnwrap(converted)
        let seconds = Double(samples.count) / 16000
        XCTAssertEqual(seconds, 11.0, accuracy: 0.3, "mp3 should decode to ~11 s of 16 kHz audio")
        let duration = await AudioUtil.audioDuration(url: Self.mp3)
        XCTAssertEqual(duration, 11.0, accuracy: 0.3)
    }

    func testMP3TranscribesWithTheBundledTinyModel() async throws {
        let modelURL = Self.repoRoot.appendingPathComponent("ggml-tiny.en.bin")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: modelURL.path), "tiny model not present")
        let context = try XCTUnwrap(MyWhisperContext.initFromFileNoState(path: modelURL.path, params: WhisperContextParams()))
        let converted = try await WhisperEngine().convertAudioToPCM(fileURL: Self.mp3)
        let samples = try XCTUnwrap(converted)

        var params = WhisperFullParams()
        params.language = "en"
        var cParams = params.toC()
        XCTAssertTrue(context.initState())
        defer { context.freeState() }
        XCTAssertTrue(context.full(samples: samples, params: &cParams))
        var text = ""
        for i in 0..<context.fullNSegments { text += context.fullGetSegmentText(iSegment: i) ?? "" }
        XCTAssertTrue(text.lowercased().contains("your country"), "Unexpected transcription: \(text)")
    }

    // MARK: Pairing

    func testSameNamedAudioAndTranscriptArePaired() throws {
        let base = "2026-09-02 09-15-40 Intro to Machine Learning [1F2E3D4C]"
        let audio = folder.appendingPathComponent(base + ".mp3")
        let text = folder.appendingPathComponent(base + ".txt")
        let lone = folder.appendingPathComponent("2026-09-01 10-30-12 錄音 [5B6C7D8E].txt")
        let json = folder.appendingPathComponent("raw.json")
        for url in [audio, text, lone, json] { FileManager.default.createFile(atPath: url.path, contents: Data("x".utf8)) }

        let groups = LibraryImporter.groupFiles(LibraryImporter.expand([folder]))

        XCTAssertEqual(groups.count, 2, "json is ignored; the pair is one entry")
        let pair = try XCTUnwrap(groups.first { $0.audio != nil })
        XCTAssertEqual(pair.audio?.lastPathComponent, audio.lastPathComponent)
        XCTAssertEqual(pair.text?.lastPathComponent, text.lastPathComponent)
        XCTAssertTrue(groups.contains { $0.audio == nil && $0.text?.lastPathComponent == lone.lastPathComponent })
    }

    func testPairKeepsTheExistingTranscriptAndCopiesTheAudio() async throws {
        let base = "2026-10-06 12-52-21 寫作課 [3A4B5C6D]"
        let audio = folder.appendingPathComponent(base + ".mp3")
        let text = folder.appendingPathComponent(base + ".txt")
        try FileManager.default.copyItem(at: Self.mp3, to: audio)
        try "  論文的主張要有範例支持。\n第二段。 ".write(to: text, atomically: true, encoding: .utf8)

        let recording = try await LibraryImporter.makeRecording(text: text, audio: audio)
        defer { try? FileManager.default.removeItem(at: recording.url) }

        XCTAssertEqual(recording.status, .completed)
        XCTAssertEqual(recording.transcription, "論文的主張要有範例支持。\n第二段。")
        XCTAssertFalse(recording.isTextImport)
        XCTAssertTrue(recording.fileName.hasSuffix(".mp3"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recording.url.path), "audio copied into the app")
        XCTAssertEqual(recording.duration, 11.0, accuracy: 0.3)
        XCTAssertEqual(NoteExporter.baseName(for: recording), base)

        var parts = DateComponents()
        parts.year = 2026; parts.month = 10; parts.day = 6; parts.hour = 12; parts.minute = 52; parts.second = 21
        XCTAssertEqual(recording.timestamp, Calendar.current.date(from: parts))
    }

    func testTranscriptWithoutAudioIsATextNote() async throws {
        let text = folder.appendingPathComponent("meeting.txt")
        try "Hello".write(to: text, atomically: true, encoding: .utf8)
        let recording = try await LibraryImporter.makeRecording(text: text, audio: nil)
        XCTAssertTrue(recording.isTextImport)
        XCTAssertEqual(recording.duration, 0)
    }

    // MARK: Encodings

    func testBig5AndUTF16TranscriptsAreReadCorrectly() throws {
        let sample = "臺灣大學的課堂錄音，包含 English 名詞。"
        let big5 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
        let big5URL = folder.appendingPathComponent("big5.txt")
        try XCTUnwrap(sample.data(using: big5)).write(to: big5URL)
        XCTAssertEqual(try LibraryImporter.readText(big5URL), sample)

        let utf16URL = folder.appendingPathComponent("utf16.txt")
        try XCTUnwrap(sample.data(using: .utf16)).write(to: utf16URL)  // includes a BOM
        XCTAssertEqual(try LibraryImporter.readText(utf16URL), sample)

        let bomURL = folder.appendingPathComponent("bom.txt")
        try (Data([0xEF, 0xBB, 0xBF]) + Data(sample.utf8)).write(to: bomURL)
        XCTAssertEqual(try LibraryImporter.readText(bomURL), sample)
    }

    func testEmptyTranscriptIsRejected() async throws {
        let text = folder.appendingPathComponent("empty.txt")
        try "  \n ".write(to: text, atomically: true, encoding: .utf8)
        do {
            _ = try await LibraryImporter.makeRecording(text: text, audio: nil)
            XCTFail("empty file should not import")
        } catch {}
    }

    // MARK: Duplicates

    @MainActor
    func testDuplicateLookupBySourcePath() async throws {
        let store = try RecordingStore(databaseQueue: DatabaseQueue())
        let source = folder.appendingPathComponent("talk.mp3").path
        let id = UUID()
        try await store.addRecordingSync(Recording(
            id: id, timestamp: Date(), fileName: Recording.fileName(for: id), transcription: "x",
            duration: 1, status: .completed, progress: 1, sourceFileURL: source))

        let found = try await store.hasRecording(sourcePath: source)
        let other = try await store.hasRecording(sourcePath: folder.appendingPathComponent("other.mp3").path)
        XCTAssertTrue(found)
        XCTAssertFalse(other)
    }

    // MARK: Editing keeps other fields

    @MainActor
    func testSaveEditsTouchesOnlyTheGivenColumns() async throws {
        let store = try RecordingStore(databaseQueue: DatabaseQueue())
        let id = UUID()
        try await store.addRecordingSync(Recording(
            id: id, timestamp: Date(), fileName: Recording.fileName(for: id), transcription: "原文",
            duration: 1, status: .completed, progress: 1, sourceFileURL: nil))

        try await store.saveEdits(id, annotation: "我的筆記")
        var fetched = try await store.fetchRecording(id: id)
        var saved = try XCTUnwrap(fetched)
        XCTAssertEqual(saved.transcription, "原文")
        XCTAssertEqual(saved.annotation, "我的筆記")
        XCTAssertFalse(saved.isEdited, "annotating is not editing the transcript")

        try await store.saveEdits(id, transcription: "修正後", translation: "Corrected", translationLanguage: "en")
        fetched = try await store.fetchRecording(id: id)
        saved = try XCTUnwrap(fetched)
        XCTAssertEqual(saved.transcription, "修正後")
        XCTAssertEqual(saved.annotation, "我的筆記")
        XCTAssertEqual(saved.translation, "Corrected")
        XCTAssertTrue(saved.isEdited)
    }

    func testNoteContainsNotesTranscriptAndTranslationSections() throws {
        let id = UUID()
        var recording = Recording(
            id: id, timestamp: Date(), fileName: Recording.fileName(for: id), transcription: "逐字稿內容。",
            duration: 60, status: .completed, progress: 1, sourceFileURL: nil)
        recording.annotation = "重點：期中考範圍"
        recording.translation = "Transcript content."
        recording.translationLanguage = "en"

        let markdown = NoteExporter.render(recording, language: "zh")
        let notes = try XCTUnwrap(markdown.range(of: "## My Notes\n\n重點：期中考範圍"))
        let transcript = try XCTUnwrap(markdown.range(of: "## Transcript\n\n逐字稿內容。"))
        let translation = try XCTUnwrap(markdown.range(of: "## Translation (English)\n\nTranscript content."))
        XCTAssertLessThan(notes.lowerBound, transcript.lowerBound)
        XCTAssertLessThan(transcript.lowerBound, translation.lowerBound)
    }

    func testMarkdownTitleMatchesLibraryTitle() {
        let id = UUID()
        let imported = Recording(
            id: id, timestamp: Date(), fileName: Recording.fileName(for: id),
            transcription: "And so, my fellow Americans.", duration: 11, status: .completed, progress: 1,
            sourceFileURL: "/tmp/2026-12-01 09-00-00 JFK sample [ABCDEF12].mp3")
        XCTAssertEqual(NoteExporter.markdownTitle(for: imported), "JFK sample")
        XCTAssertTrue(NoteExporter.render(imported, language: "en").contains("\n# JFK sample\n"))
        XCTAssertEqual(NoteExporter.baseName(for: imported), "2026-12-01 09-00-00 JFK sample [ABCDEF12]")

        var typed = imported
        typed.title = "Inaugural address"
        XCTAssertEqual(NoteExporter.markdownTitle(for: typed), "Inaugural address")

        let pending = Recording(
            id: id, timestamp: Date(), fileName: Recording.fileName(for: id), transcription: "",
            duration: 0, status: .pending, progress: 0, sourceFileURL: nil)
        XCTAssertEqual(NoteExporter.markdownTitle(for: pending), pending.timestamp.formatted(date: .abbreviated, time: .shortened))
    }

    func testTranslationChunksFollowParagraphs() {
        let text = String(repeating: "這是一句很長的課堂內容，用來測試分段。", count: 40)
        let chunks = TranslationPanel.chunks(of: text)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertEqual(chunks.joined(), text)
    }
}
