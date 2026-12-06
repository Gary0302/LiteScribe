import GRDB
import XCTest
@testable import OpenSuperWhisper

/// Words that never held a mark (what the speech model heard, an imported
/// text file, a note made by 1.0.1) must read as they are, whatever
/// asterisks, equals signs and backslashes they hold.
@MainActor
final class PlainTextUpgradeTests: XCTestCase {
    private let samples = [
        "What the f**k? Holy s**t.", "a==b, c==d", "C:\\\\Users\\\\gary", "x \\= 5", "2**3 和 3**2",
        "==重點==", "**粗體**和==螢光==", "a \\ b", "***", "====", "\\", "\\\\", "\\*", "**", "==",
        "第一行 **a\n第二行 b**", "==一。====二。==", "x == y and y == z", "好👍🏽**。**",
        "沒有任何記號的一句話。", "",
    ]

    func testPlainWordsAreSavedSoThatTheyReadAsTheyAre() {
        for words in samples {
            let saved = NoteMarkup.saved(plain: words)
            let read = NoteText(markdown: saved)
            XCTAssertEqual(read.text, words, "the words of “\(words)”, saved as “\(saved)”")
            XCTAssertTrue(read.marks.isEmpty, "“\(words)”, saved as “\(saved)”, holds no mark")
            // Saving the note again changes nothing more.
            XCTAssertEqual(read.markdown, saved)
            XCTAssertEqual(NoteMarkup.stripped(saved), words)
        }
        // Nothing to take for a marker: saved as it is.
        XCTAssertEqual(NoteMarkup.saved(plain: "a = b * c"), "a = b * c")
        // And this is what went wrong before: read as it stands, it is bold.
        XCTAssertFalse(NoteText(markdown: "What the f**k? Holy s**t.").marks.isEmpty)
    }

    func testAnyPlainWordsReadAsTheyAre() {
        var generator = SystemRandomNumberGenerator()
        let pieces = ["=", "==", "*", "**", "\\", " ", "\n", "a", "字", "。", "b ", " c", "👍🏽", "***", "===="]
        for _ in 0..<3000 {
            let words = (0..<Int.random(in: 0...14, using: &generator)).map { _ in pieces.randomElement(using: &generator)! }.joined()
            let saved = NoteMarkup.saved(plain: words)
            let read = NoteText(markdown: saved)
            guard read.text == words, read.marks.isEmpty, read.markdown == saved else {
                XCTFail("“\(words.debugDescription)” was saved as “\(saved.debugDescription)” and read as “\(read.text.debugDescription)” with marks \(read.marks)")
                return
            }
        }
    }

    /// A library as 1.0.1 left it: migrations up to v4, no extras table.
    private func libraryFrom101(_ notes: [(id: String, transcription: String)]) throws -> DatabaseQueue {
        let queue = try DatabaseQueue()
        _ = try RecordingStore(databaseQueue: queue)
        try queue.write { db in
            try db.execute(sql: """
                DELETE FROM grdb_migrations WHERE identifier NOT IN ('v1', 'v2_add_status', 'v3_litescribe_notes', 'v4_litescribe_title');
                DROP TRIGGER IF EXISTS recordingExtrasCleanup;
                DROP TABLE IF EXISTS recordingExtras;
                """)
            for note in notes {
                try db.execute(sql: """
                    INSERT INTO recordings (id, timestamp, fileName, transcription, duration, status, progress, annotation, translation, translationLanguage, title)
                    VALUES (?, '2026-12-04 10:00:00.000', ?, ?, 12, 'completed', 1, '期中考範圍：**第 1–5 章**', 'An earlier **translation**.', 'en', '')
                    """, arguments: [note.id, note.id + ".wav", note.transcription])
            }
        }
        return queue
    }

    private func transcripts(in queue: DatabaseQueue) throws -> [String: String] {
        try queue.read { db in
            Dictionary(uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT id, transcription FROM recordings").map { ($0["id"] as String, $0["transcription"] as String) })
        }
    }

    func testNotesFrom101ReadAsTheyDidThere() throws {
        let notes = samples.enumerated().map { (id: "note-\($0.offset)", transcription: $0.element) }
        let queue = try libraryFrom101(notes)
        // The upgrade: the library is opened by this version.
        _ = try RecordingStore(databaseQueue: queue)
        let after = try transcripts(in: queue)
        XCTAssertEqual(after.count, notes.count)
        for note in notes {
            let read = NoteText(markdown: after[note.id] ?? "missing")
            XCTAssertEqual(read.text, note.transcription, "the words of “\(note.transcription)”")
            XCTAssertTrue(read.marks.isEmpty, "“\(note.transcription)” got no mark")
        }
        // The other columns are left as they were.
        try queue.read { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT count(*) FROM recordings WHERE annotation = '期中考範圍：**第 1–5 章**' AND translation = 'An earlier **translation**.'"), notes.count)
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier").suffix(2),
                           ["v5_litescribe_extras", "v6_litescribe_plain_transcripts"])
        }
        // Opening it again changes nothing more.
        _ = try RecordingStore(databaseQueue: queue)
        XCTAssertEqual(try transcripts(in: queue), after)
    }

    func testNotesThatAlreadyHoldMarksAreLeftAlone() throws {
        // A library that this version's marks were already used in (v5 was
        // applied, the new migration was not): "==x==" there is a highlight.
        let queue = try DatabaseQueue()
        _ = try RecordingStore(databaseQueue: queue)
        let marked = "好，我們今天來看==抽樣分配==。**重點**在這裡，x \\= 5。"
        try queue.write { db in
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'v6_litescribe_plain_transcripts'")
            try db.execute(sql: """
                INSERT INTO recordings (id, timestamp, fileName, transcription, duration, status, progress)
                VALUES ('marked', '2026-12-05 10:00:00.000', 'marked.wav', ?, 12, 'completed', 1)
                """, arguments: [marked])
        }
        _ = try RecordingStore(databaseQueue: queue)
        XCTAssertEqual(try transcripts(in: queue)["marked"], marked)
        // A new library has nothing to rewrite, and later notes are not touched either.
        let fresh = try DatabaseQueue()
        _ = try RecordingStore(databaseQueue: fresh)
        try fresh.write { db in
            try db.execute(sql: """
                INSERT INTO recordings (id, timestamp, fileName, transcription, duration, status, progress)
                VALUES ('marked', '2026-12-05 10:00:00.000', 'marked.wav', ?, 12, 'completed', 1)
                """, arguments: [marked])
        }
        _ = try RecordingStore(databaseQueue: fresh)
        XCTAssertEqual(try transcripts(in: fresh)["marked"], marked)
    }
}
