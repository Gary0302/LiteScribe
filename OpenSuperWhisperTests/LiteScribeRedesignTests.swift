import XCTest
@testable import OpenSuperWhisper

final class LiteScribeRedesignTests: XCTestCase {
    func testPausedTimeIsNotRecorded() {
        var clock = CaptureClock(sampleRate: 48_000)
        XCTAssertTrue(clock.accept(frames: 48_000))
        clock.isPaused = true
        XCTAssertFalse(clock.accept(frames: 96_000), "Buffers arriving while paused must be dropped")
        clock.isPaused = false
        XCTAssertTrue(clock.accept(frames: 24_000))
        XCTAssertEqual(clock.seconds, 1.5, accuracy: 0.0001)
    }

    func testCleanedSourceTitleStripsExportDateAndID() {
        XCTAssertEqual(
            Recording.cleanedSourceTitle("2026-09-02 09-15-40 Intro to Machine Learning Week 2 [1F2E3D4C]"),
            "Intro to Machine Learning Week 2"
        )
        XCTAssertEqual(
            Recording.cleanedSourceTitle("2026-09-01 10-30-12 錄音 2026年9月1日 10 30 [5B6C7D8E]"),
            "錄音 2026年9月1日 10 30"
        )
        XCTAssertEqual(Recording.cleanedSourceTitle("Lecture 3"), "Lecture 3")
    }

    /// Until the user names a note it is called by the date and time it
    /// was recorded, never by its first words.
    func testANoteIsTitledByItsDateAndTimeUntilItIsNamed() {
        let id = UUID()
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        var recording = Recording(id: id, timestamp: date, fileName: Recording.fileName(for: id),
                                  transcription: "==第一句話。==第二句。", duration: 10, status: .completed, progress: 1)
        let automatic = date.formatted(date: .abbreviated, time: .shortened)
        XCTAssertEqual(recording.displayTitle, automatic)
        XCTAssertEqual(recording.automaticTitle, automatic)
        XCTAssertFalse(recording.displayTitle.contains("第一句"))
        XCTAssertTrue(NoteExporter.render(recording, language: "zh").contains("\n# \(automatic)\n"), "the note file has the same title")
        recording.status = .transcribing
        XCTAssertEqual(recording.displayTitle, automatic, "while it is transcribed, too")
        recording.title = "統計學 第三週"
        XCTAssertEqual(recording.displayTitle, "統計學 第三週")
        XCTAssertEqual(recording.automaticTitle, automatic)
        recording.title = "  "
        XCTAssertEqual(recording.displayTitle, automatic)
    }

    /// What leaves the app as plain text has no `==` or `**` in it.
    func testTheWordsAloneHaveNoMarkers() {
        XCTAssertEqual(NoteMarkup.stripped("==第一句話。==第二 **句**。x \\= 5"), "第一句話。第二 句。x = 5")
        XCTAssertEqual(NoteMarkup.stripped("no marks: a == b"), "no marks: a == b")
    }

    func testSectionsGroupByRecency() {
        let calendar = Calendar.current
        let now = Date()
        XCTAssertEqual(NoteSection(date: now, now: now), .today)
        XCTAssertEqual(NoteSection(date: calendar.date(byAdding: .day, value: -1, to: now)!, now: now), .yesterday)
        XCTAssertEqual(NoteSection(date: calendar.date(byAdding: .day, value: -4, to: now)!, now: now), .previous7Days)
        XCTAssertEqual(NoteSection(date: calendar.date(byAdding: .day, value: -20, to: now)!, now: now), .previous30Days)
        if case .month = NoteSection(date: calendar.date(byAdding: .day, value: -90, to: now)!, now: now) {} else {
            XCTFail("Older notes are grouped by month")
        }
        XCTAssertLessThan(NoteSection.today, NoteSection.previous30Days)
    }
}
