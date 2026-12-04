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
            Recording.cleanedSourceTitle("2026-09-09 15-50-47 Practicing Pause and Managing Emotional Reaction [C373535B]"),
            "Practicing Pause and Managing Emotional Reaction"
        )
        XCTAssertEqual(
            Recording.cleanedSourceTitle("2026-09-09 16-04-26 錄音 2026年9月9日 16 14 [9577D0CE]"),
            "錄音 2026年9月9日 16 14"
        )
        XCTAssertEqual(Recording.cleanedSourceTitle("Lecture 3"), "Lecture 3")
    }

    func testAutomaticTitleUsesFirstSentence() {
        XCTAssertEqual(Recording.firstSentence(of: "好，我們今天來看這個 function。接下來…"), "好，我們今天來看這個 function")
        XCTAssertEqual(Recording.firstSentence(of: "OK. Today we talk about attention."), "OK. Today we talk about attention")
        XCTAssertNil(Recording.firstSentence(of: "   "))
        let long = String(repeating: "字", count: 80)
        XCTAssertEqual(Recording.firstSentence(of: long)?.count, 49)
    }

    func testDisplayTitlePrefersUserTitle() {
        let id = UUID()
        var recording = Recording(id: id, timestamp: Date(), fileName: Recording.fileName(for: id),
                                  transcription: "第一句話。第二句。", duration: 10, status: .completed, progress: 1)
        XCTAssertEqual(recording.displayTitle, "第一句話")
        XCTAssertEqual(recording.previewText, "第二句")
        recording.title = "統計學 第三週"
        XCTAssertEqual(recording.displayTitle, "統計學 第三週")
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
