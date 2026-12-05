import AppKit
import AVFoundation
import Combine
import GRDB
import XCTest
@testable import OpenSuperWhisper

/// The progress bar covers loading the speech model as well as transcribing.
final class TranscriptionProgressPlanTests: XCTestCase {
    func testNoLoadShareWhenTheModelIsLoaded() {
        let plan = TranscriptionProgressPlan(needsLoad: false, expectedLoad: 4, expectedWork: 10)
        XCTAssertEqual(plan.loadShare, 0)
        XCTAssertEqual(plan.whileLoading(elapsed: 3), 0)
        XCTAssertEqual(plan.whileWorking(engine: 0.1), 0.1)
        XCTAssertEqual(plan.whileWorking(engine: 1), 1)
    }

    func testNeverGoesBackwardsAndALongLoadNeverLooksFinished() {
        let plan = TranscriptionProgressPlan(needsLoad: true, expectedLoad: 3.7, expectedWork: 0.5)
        var last: Float = 0
        // Up to 40 s: ten times longer than expected.
        for step in 0...400 {
            let value = plan.whileLoading(elapsed: Double(step) * 0.1)
            XCTAssertGreaterThanOrEqual(value, last)
            XCTAssertLessThan(value, plan.loadShare)
            last = value
        }
        for engine in stride(from: Float(0), through: 1, by: 0.05) {
            let value = plan.whileWorking(engine: engine)
            XCTAssertGreaterThanOrEqual(value, last)
            last = value
        }
        XCTAssertEqual(last, 1, accuracy: 0.0001)
    }

    func testSharesFollowTheExpectedTimes() {
        // 3.7 s of loading before a short dictation: most of the bar.
        XCTAssertEqual(TranscriptionProgressPlan(needsLoad: true, expectedLoad: 3.7, expectedWork: 0.37).loadShare, 0.909, accuracy: 0.01)
        // Before a lecture that takes 17.4 s: about a sixth.
        XCTAssertEqual(TranscriptionProgressPlan(needsLoad: true, expectedLoad: 3.7, expectedWork: 17.4).loadShare, 0.175, accuracy: 0.01)
        // At the expected time the load has used nine tenths of its share.
        let plan = TranscriptionProgressPlan(needsLoad: true, expectedLoad: 4, expectedWork: 4)
        XCTAssertEqual(plan.whileLoading(elapsed: 4), 0.45, accuracy: 0.001)
    }

    func testPaceIsRememberedPerModelAndIgnoresShortClips() {
        let model = "test-\(UUID().uuidString)"
        XCTAssertEqual(TranscriptionPace.loadSeconds(for: model), TranscriptionPace.defaultLoadSeconds)
        TranscriptionPace.noteLoad(seconds: 3.7, for: model)
        XCTAssertEqual(TranscriptionPace.loadSeconds(for: model), 3.7)
        TranscriptionPace.noteWork(audioSeconds: 4, seconds: 2, for: model)
        XCTAssertEqual(TranscriptionPace.speed(for: model), TranscriptionPace.defaultSpeed)
        TranscriptionPace.noteWork(audioSeconds: 605, seconds: 17.4, for: model)
        XCTAssertEqual(TranscriptionPace.speed(for: model), 605 / 17.4, accuracy: 0.01)
        XCTAssertNil(UserDefaults.standard.object(forKey: "paceLoadSeconds.\(model)"), "tests must not write the app's preferences")
    }
}

@MainActor
final class ModelLoadProgressTests: XCTestCase {
    private let selection = TranscriptionService.EngineSelection(engine: "A", modelPath: nil, modelVersion: "v3")
    private let url = URL(fileURLWithPath: "/unused.wav")

    private func wait(_ what: String, until condition: () async -> Bool) async throws {
        for _ in 0..<400 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for: \(what)")
    }

    func testTheBarMovesWhileTheModelLoadsAndNeverGoesBack() async throws {
        let gate = EngineLoadGate()
        let service = TranscriptionService(selection: selection, loadsNow: false, engineLoader: { try await gate.load($0) })
        var seen: [Float] = []
        let watching = service.$progress.sink { seen.append($0) }
        defer { watching.cancel() }

        let task = Task { try await service.transcribeAudio(url: url, settings: Settings()) }
        try await wait("the model to be asked for") { await gate.hasRequest("A") }
        XCTAssertTrue(service.isPreparingModel)
        XCTAssertNotNil(service.activeOperationID, "the queue shows the progress of the waiting operation")
        try await wait("the bar to move during the load") { service.progress > 0.02 }
        XCTAssertLessThan(service.progress, 1)

        await gate.finish("A", result: .success(NamedTestEngine("done")))
        let text = try await task.value
        XCTAssertEqual(text, "done")
        XCTAssertFalse(service.isPreparingModel)
        XCTAssertEqual(service.progress, 1)
        let moving = Array(seen.drop(while: { $0 == 0 }))
        XCTAssertEqual(moving, moving.sorted(), "progress never goes backwards")
    }

    func testNoLoadStageWhenTheModelIsAlreadyThere() async throws {
        let service = TranscriptionService(engine: NamedTestEngine("ready"))
        var preparing = false
        let watching = service.$isPreparingModel.sink { if $0 { preparing = true } }
        defer { watching.cancel() }
        _ = try await service.transcribeAudio(url: url, settings: Settings())
        XCTAssertFalse(preparing)
        XCTAssertEqual(service.progress, 1)
    }

    func testAFailedLoadLeavesNoHalfFilledBar() async throws {
        let gate = EngineLoadGate()
        let service = TranscriptionService(selection: selection, loadsNow: false, engineLoader: { try await gate.load($0) })
        let task = Task { try await service.transcribeAudio(url: url, settings: Settings()) }
        try await wait("the model to be asked for") { await gate.hasRequest("A") }
        await gate.finish("A", result: .failure(TranscriptionError.contextInitializationFailed))
        do {
            _ = try await task.value
            XCTFail("expected the transcription to fail")
        } catch {}
        XCTAssertFalse(service.isPreparingModel)
        XCTAssertNil(service.activeOperationID)
        XCTAssertEqual(service.progress, 0)
    }
}

/// Whisper's clock runs over the speech-only audio; the note needs file time.
final class SpeechTimelineTests: XCTestCase {
    func testTimesOfTheSpeechOnlyAudioGoBackToTheFile() {
        // Speech from 0 to 11 s, twenty seconds of silence, speech from 31 to 42 s.
        let samples = [Float](repeating: 0.1, count: 42 * 16_000)
        let speech = [WhisperVadSegment(startCs: 0, endCs: 1_100), WhisperVadSegment(startCs: 3_100, endCs: 4_200)]
        let layout = WhisperEngine.speechOnlyLayout(from: samples, segments: speech)
        XCTAssertEqual(layout.samples.count, (11 * 16_000 + 1_600) + 1_600 + 11 * 16_000)
        XCTAssertEqual(layout.samples.count, WhisperEngine.speechOnlySamples(from: samples, segments: speech).count)
        XCTAssertEqual(layout.pieces, [
            .init(trimmedStart: 0, fileStart: 0, count: 177_600),
            .init(trimmedStart: 179_200, fileStart: 496_000, count: 176_000),
        ])
        func fileTime(_ seconds: Double) -> Double { WhisperEngine.fileTime(ofTrimmed: seconds, pieces: layout.pieces) }
        XCTAssertEqual(fileTime(5), 5, accuracy: 0.001)
        XCTAssertEqual(fileTime(13.2), 33, accuracy: 0.001, "the second sentence is at 33 s in the file, not at 13 s")
        XCTAssertEqual(fileTime(11.15), 11.1, accuracy: 0.001, "the silence between two pieces belongs to the first")
        XCTAssertEqual(fileTime(99), 42, accuracy: 0.001)
        XCTAssertEqual(WhisperEngine.fileTime(ofTrimmed: 13.2, pieces: []), 13.2, "nothing was trimmed")
    }
}

final class TranscriptTimingsTests: XCTestCase {
    private let sentence = "And so my fellow Americans, ask not what your country can do for you, ask what you can do for your country."

    /// The test recording: one sentence said again and again, 10 s every 11 s.
    private func lecture(_ count: Int) -> TranscriptTimings {
        let segments = (0..<count).map {
            WhisperEngine.TimedSegment(text: " " + sentence, start: Double($0) * 11, end: Double($0) * 11 + 10)
        }
        let text = Array(repeating: sentence, count: count).joined(separator: " ")
        return TranscriptTimings.make(text: text, segments: segments)!
    }

    /// UTF-16 offset of `word` in the sentence number `index` (from 0).
    private func offset(of word: String, sentence index: Int, in text: String) -> Int {
        var from = text.startIndex
        var found = text.range(of: word)!
        for _ in 0...index {
            found = text.range(of: word, range: from..<text.endIndex)!
            from = found.upperBound
        }
        return found.lowerBound.utf16Offset(in: text)
    }

    private func assertTime(_ time: TimeInterval?, inSentence index: Int, _ message: String = "", line: UInt = #line) {
        let time = time ?? -1
        XCTAssertGreaterThanOrEqual(time, Double(index) * 11, message, line: line)
        XCTAssertLessThanOrEqual(time, Double(index) * 11 + 10, message, line: line)
    }

    func testEverySentenceLandsInItsOwnStretchOfTheRecording() {
        let timings = lecture(55)
        XCTAssertEqual(timings.marks.count, 55)
        for index in [0, 1, 20, 54] {
            let early = timings.time(at: offset(of: "fellow", sentence: index, in: timings.text), in: timings.text)
            let late = timings.time(at: offset(of: "for your country.", sentence: index, in: timings.text), in: timings.text)
            assertTime(early, inSentence: index)
            assertTime(late, inSentence: index)
            XCTAssertGreaterThan(late ?? 0, (early ?? 0) + 3, "a later word is later in the audio")
        }
        XCTAssertEqual(timings.time(at: 0, in: timings.text), 0)
    }

    func testACorrectionInTheMiddleMovesNothingElse() {
        let timings = lecture(55)
        let at = offset(of: "fellow Americans", sentence: 20, in: timings.text)
        let edited = (timings.text as NSString).replacingCharacters(
            in: NSRange(location: at, length: 16), with: "dear friends and neighbours")
        for index in [5, 19, 21, 40, 54] {
            assertTime(timings.time(at: offset(of: "ask not", sentence: index, in: edited), in: edited), inSentence: index)
        }
        assertTime(timings.time(at: offset(of: "ask not", sentence: 20, in: edited), in: edited), inSentence: 20,
                   "the corrected sentence itself is still found")
    }

    func testHighlightsAndLineBreaksDoNotCount() {
        let timings = lecture(55)
        var edited = timings.text
        for index in [3, 30] {
            let at = offset(of: "ask not", sentence: index, in: edited)
            edited = (edited as NSString).replacingCharacters(in: NSRange(location: at, length: 7), with: "==ask not==")
        }
        let breakAt = offset(of: "And so", sentence: 11, in: edited)
        edited = (edited as NSString).replacingCharacters(in: NSRange(location: breakAt, length: 0), with: "\n\n**")
        for index in [2, 3, 12, 31, 54] {
            assertTime(timings.time(at: offset(of: "fellow", sentence: index, in: edited), in: edited), inSentence: index)
        }
    }

    func testMarksSurviveTheCleanUpAfterTranscribing() {
        // Decoded in Simplified without spaces; saved in Traditional with spaces.
        let segments = [
            WhisperEngine.TimedSegment(text: "今天我们来看", start: 0, end: 2),
            WhisperEngine.TimedSegment(text: "sampling distribution也就是", start: 2, end: 5),
            WhisperEngine.TimedSegment(text: "样本平均数的分配。", start: 5, end: 8),
        ]
        let text = "今天我們來看 sampling distribution 也就是樣本平均數的分配。"
        let timings = TranscriptTimings.make(text: text, segments: segments)!
        XCTAssertEqual(timings.marks.map(\.start), [0, 2, 5])
        func time(_ word: String) -> TimeInterval { timings.time(at: (text as NSString).range(of: word).location, in: text) ?? -1 }
        XCTAssertEqual(time("今天"), 0)
        XCTAssertEqual(time("sampling"), 2, accuracy: 0.01)
        XCTAssertGreaterThan(time("也就是"), 3.5)
        XCTAssertLessThan(time("也就是"), 5)
        XCTAssertEqual(time("樣本"), 5, accuracy: 0.01)
        XCTAssertGreaterThan(time("分配"), 6)
    }

    func testSoundLabelsAreNotCounted() {
        let segments = [
            WhisperEngine.TimedSegment(text: " [MUSIC]", start: 0, end: 4),
            WhisperEngine.TimedSegment(text: " Hello there.", start: 4, end: 6),
            WhisperEngine.TimedSegment(text: " [BLANK_AUDIO]", start: 6, end: 30),
            WhisperEngine.TimedSegment(text: " Second sentence.", start: 30, end: 33),
        ]
        let text = "Hello there. Second sentence."
        let timings = TranscriptTimings.make(text: text, segments: segments)!
        XCTAssertEqual(timings.marks.map(\.start), [4, 30])
        XCTAssertEqual(timings.time(at: 13, in: text), 30)
        XCTAssertNil(TranscriptTimings.make(text: "", segments: segments))
        XCTAssertNil(TranscriptTimings.make(text: text, segments: []))
    }

    func testVisibleTimestampLabelsAreCountedWithTheirSegment() throws {
        // "Show timestamps": the saved text has a label before every segment.
        let segments = [
            WhisperEngine.TimedSegment(text: "[0.0->2.5] 第一句話在這裡。", start: 0, end: 2.5),
            WhisperEngine.TimedSegment(text: "[2.5->6.0] 第二句話在這裡。", start: 2.5, end: 6),
            WhisperEngine.TimedSegment(text: "[6.0->9.0] 第三句話在這裡。", start: 6, end: 9),
        ]
        let text = segments.map(\.text).joined(separator: "\n")
        let timings = try XCTUnwrap(TranscriptTimings.make(text: text, segments: segments))
        XCTAssertEqual(timings.marks.map(\.start), [0, 2.5, 6])
        let third = (text as NSString).range(of: "第三句話").location
        let time = try XCTUnwrap(timings.time(at: third, in: text))
        XCTAssertGreaterThanOrEqual(time, 6)
        XCTAssertLessThan(time, 9)
    }

    func testASelectionGrowsToWholeSegmentsAndReplacingKeepsTheRest() throws {
        let timings = lecture(6)
        let text = timings.text
        let picked = NSRange(location: offset(of: "your country can", sentence: 2, in: text), length: 16)
        let span = try XCTUnwrap(timings.span(of: picked, in: text))
        XCTAssertEqual(span.time, 22...32)
        XCTAssertEqual((text as NSString).substring(with: span.range), sentence)
        XCTAssertEqual(span.range.location, offset(of: "And so", sentence: 2, in: text))

        let inserted = TranscriptTimings.make(text: "Short one.", segments: [
            WhisperEngine.TimedSegment(text: " Short one.", start: 22.5, end: 24),
        ])
        let updated = timings.replacing(span.range, in: text, with: "Short one.", inserted: inserted)
        XCTAssertEqual(updated.text.components(separatedBy: "Short one.").count, 2)
        XCTAssertEqual(updated.text.components(separatedBy: sentence).count, 6, "five sentences are left")
        let now = updated.text
        XCTAssertEqual(updated.time(at: (now as NSString).range(of: "Short").location, in: now), 22.5)
        // The sentences after it moved up in the text, not in the recording.
        assertTime(updated.time(at: offset(of: "fellow", sentence: 2, in: now), in: now), inSentence: 3)
        assertTime(updated.time(at: offset(of: "fellow", sentence: 4, in: now), in: now), inSentence: 5)
        assertTime(updated.time(at: offset(of: "fellow", sentence: 1, in: now), in: now), inSentence: 1)
    }
}

@MainActor
final class RecordingExtrasTests: XCTestCase {
    func testExtrasBelongToTheirRecording() async throws {
        let store = try RecordingStore(databaseQueue: DatabaseQueue())
        let id = UUID()
        let recording = Recording(id: id, timestamp: Date(), fileName: Recording.fileName(for: id),
                                  transcription: "text", duration: 1, status: .completed, progress: 1)
        try await store.addRecordingSync(recording)

        try await store.setExtras(Data("first".utf8), .timings, for: id)
        try await store.setExtras(Data("second".utf8), .timings, for: id)
        var timings = try await store.extras(.timings, for: id)
        XCTAssertEqual(timings, Data("second".utf8))
        var translations = try await store.extras(.translations, for: id)
        XCTAssertNil(translations)

        // A recording that does not exist keeps nothing.
        let stranger = UUID()
        try await store.setExtras(Data("lost".utf8), .timings, for: stranger)
        let lost = try await store.extras(.timings, for: stranger)
        XCTAssertNil(lost)

        // An editor saving its whole (older) copy of the row does not touch them.
        var stale = recording
        stale.transcription = "edited"
        try await store.updateRecordingSync(stale)
        timings = try await store.extras(.timings, for: id)
        XCTAssertEqual(timings, Data("second".utf8))

        try await store.setExtras(Data("pairs".utf8), .translations, for: id)
        try await store.setExtras(nil, .timings, for: id)
        timings = try await store.extras(.timings, for: id)
        XCTAssertNil(timings)

        try await store.deleteRecordingSync(recording, cancelTranscription: false)
        translations = try await store.extras(.translations, for: id)
        XCTAssertNil(translations, "extras go when the recording goes")
    }
}

@MainActor
final class NoteMenuTests: XCTestCase {
    func testTheNotesCommandsGoAboveTheSystemMenu() {
        let handle = TextViewHandle()
        let view = LSTextView(usingTextLayoutManager: true)
        view.string = "one two three"
        handle.bind(view)
        view.setSelectedRange(NSRange(location: 4, length: 3))

        let menu = NSMenu()
        menu.addItem(withTitle: "Cut", action: nil, keyEquivalent: "")
        view.addNoteItems(to: menu, at: 5)
        XCTAssertEqual(menu.items.map(\.title), ["Cut"], "a note without commands leaves the menu alone")

        var asked: (index: Int, selection: NSRange)?
        var ran = false
        handle.menuItems = { index, selection in
            asked = (index, selection)
            return [ActionMenuItem(title: "Jump Audio to Here (0:12)") { ran = true }]
        }
        view.addNoteItems(to: menu, at: 5)
        XCTAssertEqual(menu.items.first?.title, "Jump Audio to Here (0:12)")
        XCTAssertTrue(menu.items[1].isSeparatorItem)
        XCTAssertEqual(menu.items[2].title, "Cut")
        XCTAssertEqual(asked?.index, 5)
        XCTAssertEqual(asked?.selection, NSRange(location: 4, length: 3))
        (menu.items[0] as? ActionMenuItem)?.run()
        XCTAssertTrue(ran)
    }
}

@MainActor
final class SentenceSelectionTests: XCTestCase {
    func testASelectionGrowsToWholeSentences() {
        let text = "第一句話。第二句比較長，有逗號。Third sentence here. Fourth one!\n\n最後一句"
        func grown(_ picked: String) -> String {
            let range = NoteEditorModel.sentences(touching: (text as NSString).range(of: picked), in: text)
            return (text as NSString).substring(with: range)
        }
        XCTAssertEqual(grown("比較"), "第二句比較長，有逗號。")
        XCTAssertEqual(grown("sentence"), "Third sentence here.")
        XCTAssertEqual(grown("逗號。Third"), "第二句比較長，有逗號。Third sentence here.")
        XCTAssertEqual(grown("最後"), "最後一句")
        // A caret (no selection) picks the sentence it is in.
        let caret = NSRange(location: (text as NSString).range(of: "Fourth").location + 2, length: 0)
        XCTAssertEqual((text as NSString).substring(with: NoteEditorModel.sentences(touching: caret, in: text)), "Fourth one!")
    }
}

/// Transcribing a part again: more audio than the sentence is decoded, and
/// only what belongs to the sentence goes into the note.
final class TranscriptStitchTests: XCTestCase {
    private func stitched(_ new: String, over picked: String, in old: String) -> String {
        let part = TranscriptStitch.part(of: new, replacing: (old as NSString).range(of: picked), in: old)
        return (new as NSString).substring(with: part)
    }

    func testNeighboursHeardAgainAreDropped() {
        let old = "請大家打開電腦，執行 Mike 這個指令，看看結果是不是跟我一樣。如果 P 值小於 0.05，我們就拒絕虛無假設。"
        let new = "大家打開電腦，執行 Mike 這個指令，看看結果是不是跟我一樣。如果 P 值小於 0,"
        XCTAssertEqual(stitched(new, over: "看看結果是不是跟我一樣。", in: old), "看看結果是不是跟我一樣。")
    }

    func testAnInventedBeginningIsDroppedAndACorrectionInsideIsKept() {
        let old = "期中考之後我們會進入變異數分析，也就是課本上寫的「POPPA」。記得交作業的時候要附上程式碼。"
        let new = "這個文化的文化的文化，是在《文化學院藝術分析》,也就是課本上寫的「Papa」。記得交"
        XCTAssertEqual(stitched(new, over: "也就是課本上寫的「POPPA」。", in: old), "也就是課本上寫的「Papa」。")
    }

    func testAChangedFirstOrLastWordIsKept() {
        let old = "我們上次講到這裡。今天天氣很好我們去公園。然後回家吃飯。"
        let new = "講到這裡。明天天氣很好，我們去公園玩。然後回家"
        XCTAssertEqual(stitched(new, over: "今天天氣很好我們去公園。", in: old), "明天天氣很好，我們去公園玩。")
    }

    func testAtTheEdgesOfTheNoteEverythingNewIsKept() {
        let old = "第一句話。第二句話。"
        XCTAssertEqual(stitched("低一句話。第二", over: "第一句話。", in: old), "低一句話。")
        XCTAssertEqual(stitched("句話。第二句話啊！", over: "第二句話。", in: old), "第二句話啊！")
        XCTAssertEqual(stitched("Completely different words", over: "第一句話。第二句話。", in: old), "Completely different words")
    }

    func testEnglishIsMatchedWhateverTheCapitals() {
        let old = "for your country.And so, my fellow Americans, ask what your country can do for you.And so, my fellow"
        let new = "your country. And so, my fellow Americans, ask not what your country can do for you. and so"
        XCTAssertEqual(stitched(new, over: "And so, my fellow Americans, ask what your country can do for you.", in: old),
                       "And so, my fellow Americans, ask not what your country can do for you.")
    }

    func testWordsAreNotFoundScatteredOverTheSentenceBefore() {
        // The model heard exactly the sentence. Its first letters are also
        // in the sentence before, one here and one there.
        let sentence = "And so, my fellow Americans, ask not what your country can do for you, ask what you can do for your country."
        let old = [sentence, sentence, sentence].joined()
        let second = NSRange(location: (sentence as NSString).length, length: (sentence as NSString).length)
        let part = TranscriptStitch.part(of: sentence, replacing: second, in: old)
        XCTAssertEqual((sentence as NSString).substring(with: part), sentence)
    }

    func testARepeatedPhraseStaysWithTheSentenceItBegins() {
        let old = "看看結果是不是跟我一樣。如果 P 值小於 0.05，我們請大家打開電腦。0.05，我們就拒絕虛無假設。這個規則叫做 November。"
        let new = "如果 P 值小於 0.05，我們就拒絕虛無假設，這個規則叫做"
        XCTAssertEqual(stitched(new, over: "0.05，我們就拒絕虛無假設。", in: old), "0.05，我們就拒絕虛無假設，")
    }

    func testSomethingCompletelyDifferentIsTakenWhole() {
        let old = "前面有一句完整的話在這裡。阿斯克諾特沃特尤爾康翠。後面也有一句完整的話在這裡。"
        XCTAssertEqual(stitched("Ask not what your country", over: "阿斯克諾特沃特尤爾康翠。", in: old), "Ask not what your country")
        // With the neighbours heard too, they say where it begins and ends.
        XCTAssertEqual(stitched("完整的話在這裡。Ask not what your country. 後面也有一句", over: "阿斯克諾特沃特尤爾康翠。", in: old),
                       "Ask not what your country.")
    }

    func testALongSelectionIsPlacedByItsTwoEnds() {
        let body = (1...300).map { "第\($0)句的內容寫在這裡。" }.joined()
        let old = "開場白說了一些話。" + body + "結尾也說了一些話。"
        let new = "說了一些話。" + body.replacingOccurrences(of: "第150句", with: "第一百五十句") + "結尾也說"
        let part = TranscriptStitch.part(of: new, replacing: (old as NSString).range(of: body), in: old)
        let kept = (new as NSString).substring(with: part)
        XCTAssertTrue(kept.hasPrefix("第1句的內容"), String(kept.prefix(12)))
        XCTAssertTrue(kept.hasSuffix("第300句的內容寫在這裡。"), String(kept.suffix(14)))
        XCTAssertTrue(kept.contains("第一百五十句"))
    }

    func testTheSentenceKeepsItsFullStop() {
        XCTAssertEqual(TranscriptStitch.keepingEndMark(of: "我們就拒絕虛無假設。", in: "0.05，我們就拒絕虛無假設，"), "0.05，我們就拒絕虛無假設。")
        XCTAssertEqual(TranscriptStitch.keepingEndMark(of: "Is that so? ", in: "Is that so,"), "Is that so?")
        XCTAssertEqual(TranscriptStitch.keepingEndMark(of: "沒有句號", in: "沒有句號，"), "沒有句號，")
        XCTAssertEqual(TranscriptStitch.keepingEndMark(of: "結束了。", in: "結束了！"), "結束了！")
        XCTAssertEqual(TranscriptStitch.keepingEndMark(of: "結束了。", in: ""), "")
    }

    @MainActor
    func testAPartTranscribedAgainIsOneUndoStepAfterOtherEdits() {
        let host = StitchUndoHost()
        // The note page's text view (TextKit 2).
        let textView = LSTextView(usingTextLayoutManager: true)
        textView.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        textView.allowsUndo = true
        textView.delegate = host
        textView.string = "第一句話。第二句畫。第三句話。"
        // A correction typed by hand first. (Without a run loop the undo
        // manager would put the whole test in one group.)
        host.undoManager.groupsByEvent = false
        host.undoManager.beginUndoGrouping()
        textView.insertText("很好的", replacementRange: NSRange(location: 0, length: 0))
        textView.breakUndoCoalescing()
        host.undoManager.endUndoGrouping()
        // Locked while the part is transcribed.
        textView.isEditable = false
        let range = (textView.string as NSString).range(of: "第二句畫。")
        host.undoManager.beginUndoGrouping()
        XCTAssertTrue(textView.replaceWhileLocked(range, with: "第二句話比較長。", actionName: "Transcribe Again"))
        host.undoManager.endUndoGrouping()
        XCTAssertFalse(textView.isEditable, "the lock is left as it was")
        XCTAssertEqual(textView.string, "很好的第一句話。第二句話比較長。第三句話。")
        host.undoManager.undo()
        XCTAssertEqual(textView.string, "很好的第一句話。第二句畫。第三句話。")
        host.undoManager.undo()
        XCTAssertEqual(textView.string, "第一句話。第二句畫。第三句話。")
        host.undoManager.redo()
        host.undoManager.redo()
        XCTAssertEqual(textView.string, "很好的第一句話。第二句話比較長。第三句話。")
    }

    func testACharacterCutInTwoWaitsForItsOtherHalf() {
        let bytes = Array("樣本，".utf8)
        XCTAssertEqual(WhisperEngine.wholeCharacterCount(bytes), 9)
        XCTAssertEqual(WhisperEngine.wholeCharacterCount(Array(bytes[..<8])), 6)
        XCTAssertEqual(WhisperEngine.wholeCharacterCount(Array(bytes[..<7])), 6)
        XCTAssertEqual(WhisperEngine.wholeCharacterCount(Array(bytes[..<6])), 6)
        XCTAssertEqual(WhisperEngine.wholeCharacterCount(Array("ab".utf8)), 2)
        XCTAssertEqual(WhisperEngine.wholeCharacterCount(Array("a😀".utf8).dropLast()), 1)
        XCTAssertEqual(WhisperEngine.wholeCharacterCount([]), 0)
    }

    func testTheTimingsOfAPartCanBeCutOut() throws {
        let segments = [
            WhisperEngine.TimedSegment(text: "前面的話。", start: 10, end: 12),
            WhisperEngine.TimedSegment(text: "要留下的", start: 12, end: 14),
            WhisperEngine.TimedSegment(text: "這一句。", start: 14, end: 16),
            WhisperEngine.TimedSegment(text: "後面的話", start: 16, end: 18),
        ]
        let text = "前面的話。要留下的這一句。後面的話"
        let timings = try XCTUnwrap(TranscriptTimings.make(text: text, segments: segments))
        let part = try XCTUnwrap(timings.slice((text as NSString).range(of: "要留下的這一句。")))
        XCTAssertEqual(part.text, "要留下的這一句。")
        XCTAssertEqual(part.marks.map(\.position), [0, 4])
        XCTAssertEqual(part.marks.map(\.start), [12, 14])
        // Beginning inside a segment: it begins where that segment does.
        let inside = try XCTUnwrap(timings.slice((text as NSString).range(of: "下的這一句。")))
        XCTAssertEqual(inside.marks.map(\.start), [12, 14])
        XCTAssertEqual(inside.marks.map(\.position), [0, 2])
    }
}

final class NoteMarkupTests: XCTestCase {
    private func spans(_ text: String) -> [String] {
        NoteMarkup.spans(in: text).map { ($0.kind == .highlight ? "H:" : "B:") + (text as NSString).substring(with: $0.inner) }
    }

    func testMarksAreReadLikeMarkdown() {
        XCTAssertEqual(spans("今天講 ==抽樣分配== 跟 **標準誤**。"), ["H:抽樣分配", "B:標準誤"])
        XCTAssertEqual(spans("==**both**== and ==two words=="), ["H:**both**", "B:both", "H:two words"])
        XCTAssertEqual(spans("plain text"), [])
    }

    func testWhatIsNotAMarkStaysText() {
        XCTAssertEqual(spans("if a == b and c == d"), [], "arithmetic")
        XCTAssertEqual(spans("==open\nclose=="), [], "a mark does not cross a line break")
        XCTAssertEqual(spans("Title\n=====\n*** \n==half"), [])
        XCTAssertEqual(spans("====") , [])
        XCTAssertEqual(spans("==a== ==b"), ["H:a"], "the marker without a partner is text")
    }

    func testRunsLeaveTheMarkersOut() {
        XCTAssertEqual(NoteMarkup.runs(of: "a ==b **c** d== e"), [
            .init(text: "a "), .init(text: "b ", isHighlighted: true), .init(text: "c", isHighlighted: true, isBold: true),
            .init(text: " d", isHighlighted: true), .init(text: " e"),
        ])
        XCTAssertEqual(NoteMarkup.stripped("==抽樣== 分配 **x**"), "抽樣 分配 x")
        XCTAssertEqual(NoteMarkup.stripped("a == b"), "a == b")
        XCTAssertEqual(NoteMarkup.runs(of: ""), [])
    }
}

final class NoteSentencesTests: XCTestCase {
    private func sentences(_ text: String) -> [String] {
        NoteSentences.split(text).map { (text as NSString).substring(with: $0.range) }
    }

    func testChineseEnglishAndGluedSentences() {
        XCTAssertEqual(sentences("第一句。第二句！Third one. Fourth?最後"), ["第一句。", "第二句！", "Third one.", "Fourth?", "最後"])
        XCTAssertEqual(sentences("for your country.And so, my fellow Americans."), ["for your country.", "And so, my fellow Americans."])
        XCTAssertEqual(sentences("P 值小於 0.05，我們拒絕。v2.1 is out."), ["P 值小於 0.05，我們拒絕。", "v2.1 is out."])
        XCTAssertEqual(sentences("他說「好。」然後走了。重點。下一句"), ["他說「好。」", "然後走了。", "重點。", "下一句"])
        XCTAssertEqual(sentences("  \n "), [])
    }

    func testParagraphsAndGapsAreKept() {
        let text = "一。 二。\n\n三"
        let parts = NoteSentences.split(text)
        XCTAssertEqual(parts.map(\.endsParagraph), [false, true, false])
        XCTAssertEqual(parts.map { (text as NSString).substring(with: $0.gap) }, [" ", "\n\n", ""])
        // Sentences and gaps together are the whole note.
        let rebuilt = parts.map { (text as NSString).substring(with: $0.range) + (text as NSString).substring(with: $0.gap) }.joined()
        XCTAssertEqual(rebuilt, text)
    }
}

final class SentenceTranslationTests: XCTestCase {
    func testOnlySentencesWithoutATranslationArePlanned() {
        // The note's words: a highlight is not part of them.
        let text = NoteText(markdown: "第一句話。Second sentence here. 第一句話。==第三句話。==").text
        let all = TranslationController.sentencePlan(text, target: "en", known: [:])
        XCTAssertEqual(all.rows.map(\.key), ["第一句話。", "Second sentence here.", "第三句話。"], "each sentence once")
        // Every piece of the plan belongs to exactly one sentence.
        XCTAssertEqual(all.rows.map(\.pieces.count).reduce(0, +), all.plan.pieces.count)
        XCTAssertEqual(all.rows.first?.pieces.lowerBound, 0)

        let some = TranslationController.sentencePlan(text, target: "en", known: ["第一句話。": "The first sentence."])
        XCTAssertEqual(some.rows.map(\.key), ["Second sentence here.", "第三句話。"])
        let none = TranslationController.sentencePlan("", target: "en", known: [:])
        XCTAssertTrue(none.rows.isEmpty)
        XCTAssertTrue(none.plan.pieces.isEmpty)
    }

    func testResultsGoBackToTheirSentences() {
        let text = "第一句話。第二句話。"
        let planned = TranslationController.sentencePlan(text, target: "en", known: [:])
        var results: [Int: String] = [:]
        for row in planned.rows {
            for index in row.pieces { results[index] = "EN(\(planned.plan.pieces[index].text))" }
        }
        let pairs = TranslationController.sentences(of: planned.plan, rows: planned.rows, results: results)
        XCTAssertEqual(Set(pairs.keys), ["第一句話。", "第二句話。"])
        XCTAssertTrue(pairs["第一句話。"]?.contains("EN(") == true)
        XCTAssertFalse(pairs["第一句話。"]?.contains("第二") == true, "one sentence's translation holds nothing of the next")
    }

    func testCorrectingOneSentenceKeepsTheOthers() {
        var value = SentenceTranslations(language: "en", pairs: [
            "第一句話。": "The first sentence.", "第二句畫。": "The second painting.", "舊的句子。": "An old sentence.",
        ])
        XCTAssertEqual(value.translation(of: "==第一句話。=="), "The first sentence.", "a highlight changes nothing")
        XCTAssertNil(value.translation(of: "第二句話。"), "the corrected sentence waits for its own translation")
        value.pairs["English already."] = "English already."
        XCTAssertNil(value.translation(of: "English already."), "nothing to show when it already is in that language")

        let fitted = value.fitted(to: "第一句話。第二句話。\n\nEnglish already.")
        XCTAssertEqual(Set(fitted.kept.pairs.keys), ["第一句話。", "English already."], "sentences that are gone take their translation with them")
        XCTAssertEqual(fitted.kept.language, "en")
        XCTAssertEqual(fitted.whole, "The first sentence. 第二句話。\n\nEnglish already.")
    }

}

private final class StitchUndoHost: NSObject, NSTextViewDelegate {
    let undoManager = UndoManager()

    func undoManager(for view: NSTextView) -> UndoManager? { undoManager }
}
