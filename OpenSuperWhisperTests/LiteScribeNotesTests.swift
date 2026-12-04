import XCTest
@testable import OpenSuperWhisper

final class LiteScribeNotesTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiteScribeNotesTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func recording(
        id: UUID = UUID(),
        text: String = "今天我們講 gradient descent。",
        timestamp: Date = Date(timeIntervalSince1970: 1_764_800_000),
        duration: TimeInterval = 3_725,
        source: String? = nil
    ) -> Recording {
        Recording(
            id: id, timestamp: timestamp, fileName: Recording.fileName(for: id),
            transcription: text, duration: duration, status: .completed,
            progress: 1, sourceFileURL: source
        )
    }

    // MARK: Writing and locating notes

    func testRewritingTheSameRecordingUpdatesItsOwnNote() throws {
        var item = recording()
        let first = try NoteExporter.write(item, language: "zh", in: folder)
        item.transcription = "第二次轉錄。"
        let second = try NoteExporter.write(item, language: "zh", in: folder)

        XCTAssertEqual(first, second)
        let contents = try String(contentsOf: second, encoding: .utf8)
        XCTAssertTrue(contents.contains("第二次轉錄。"))
        XCTAssertFalse(contents.contains("gradient descent"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1)
    }

    func testDifferentRecordingsWithTheSameNameGetNumberedNotes() throws {
        let timestamp = Date(timeIntervalSince1970: 1_764_800_000)
        let a = try NoteExporter.write(recording(timestamp: timestamp), language: "zh", in: folder)
        let b = try NoteExporter.write(recording(timestamp: timestamp), language: "zh", in: folder)

        XCTAssertNotEqual(a, b)
        XCTAssertEqual(b.lastPathComponent, a.deletingPathExtension().lastPathComponent + " 2.md")
    }

    func testFrontMatterAndTitle() throws {
        let id = UUID()
        let url = try NoteExporter.write(recording(id: id), language: "zh", in: folder)
        let contents = try String(contentsOf: url, encoding: .utf8)

        XCTAssertTrue(contents.hasPrefix("---\n"))
        XCTAssertTrue(contents.contains("id: \(id.uuidString)"))
        XCTAssertTrue(contents.contains("duration: \"1:02:05\""))
        XCTAssertTrue(contents.contains("language: zh"))
        XCTAssertTrue(contents.contains("今天我們講 gradient descent。"))
        XCTAssertEqual(NoteExporter.existingNote(for: recording(id: id), in: folder), url)
    }

    func testImportedFileIsNamedAfterTheSourceFile() throws {
        let item = recording(source: "/Users/someone/Desktop/Lecture 5: Optimization.m4a")
        let url = try NoteExporter.write(item, language: "auto", in: folder)
        let contents = try String(contentsOf: url, encoding: .utf8)

        XCTAssertEqual(url.lastPathComponent, "Lecture 5- Optimization.md")
        XCTAssertTrue(contents.contains("source: \"Lecture 5: Optimization.m4a\""))
    }

    func testMicrophoneRecordingIsNamedByDateAndTime() {
        let item = recording(source: Recording.recordingsDirectory.appendingPathComponent("x.wav").path)
        XCTAssertNil(NoteExporter.importedSourceURL(for: item))
        XCTAssertTrue(NoteExporter.baseName(for: item).range(
            of: #"^\d{4}-\d{2}-\d{2} \d{2}\.\d{2}$"#, options: .regularExpression) != nil)
    }

    // MARK: Paragraphs

    func testShortTextIsLeftAlone() {
        XCTAssertEqual(NoteExporter.paragraphs("  短短一句。Short. "), "短短一句。Short.")
    }

    func testLongChineseTextIsSplitAfterSentences() {
        let sentence = String(repeating: "這是一段很長的課堂內容", count: 3) + "。"
        let text = String(repeating: sentence, count: 12)
        let result = NoteExporter.paragraphs(text, minimumLength: 100)

        XCTAssertTrue(result.contains("。\n\n"))
        XCTAssertEqual(result.replacingOccurrences(of: "\n\n", with: ""), text)
        XCTAssertFalse(result.hasSuffix("\n"))
    }

    func testLatinSplitNeedsASentenceStart() {
        let text = String(repeating: "The value is 3.14 and e.g. this stays. ", count: 8) + "Next part."
        let result = NoteExporter.paragraphs(text, minimumLength: 60)

        XCTAssertFalse(result.contains("3.\n"))
        XCTAssertFalse(result.contains("e.g.\n"))
        XCTAssertTrue(result.contains("stays.\n\nThe"))
    }

    // MARK: Chinese script

    func testTraditionalConversionKeepsLatinDigitsAndPunctuation() {
        XCTAssertEqual(
            ChineseScript.traditional.convert("这是一个测试，gradient descent 有 3 个参数。"),
            "這是一個測試，gradient descent 有 3 個參數。"
        )
    }

    func testJapaneseAndOriginalAreUntouched() {
        XCTAssertEqual(ChineseScript.traditional.convert("これは学习です"), "これは学习です")
        XCTAssertEqual(ChineseScript.original.convert("这是"), "这是")
        XCTAssertTrue(ChineseScript.applies(toLanguage: "auto"))
        XCTAssertTrue(ChineseScript.applies(toLanguage: "zh"))
        XCTAssertFalse(ChineseScript.applies(toLanguage: "ja"))
    }
}
