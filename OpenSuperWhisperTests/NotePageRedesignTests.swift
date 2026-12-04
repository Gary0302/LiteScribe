import AppKit
import XCTest
@testable import OpenSuperWhisper

/// Note page: mixed-language translation planning, find & replace, counts and
/// paragraph spacing.
final class NotePageRedesignTests: XCTestCase {
    private let sample = "好，我們今天來看 sampling distribution。Okay, let's get started. 下禮拜的作業請大家用 R 模擬一次。"

    // MARK: Segmentation

    func testMixedSampleSplitsIntoSentencesWithLanguages() {
        let tokens = TranslationPlanner.tokens(sample)
        XCTAssertEqual(tokens.map(\.text), [
            "好，我們今天來看 sampling distribution。",
            "Okay, let's get started.",
            "下禮拜的作業請大家用 R 模擬一次。",
        ])
        XCTAssertEqual(tokens.map { TranslationPlanner.language(of: $0.text) }, ["zh-Hant", "en", "zh-Hant"])
    }

    func testTokensRoundTripExactly() {
        let texts = [
            sample,
            "  leading space\n\n第二段。Second paragraph.\n第三行",
            "我覺得 this is the most important part 對不對？\n\nSo the 期望值 is the mean.  Next.",
            "",
            "3.14 是圓周率。e.g. this stays.",
        ]
        for text in texts {
            XCTAssertEqual(TranslationPlanner.tokens(text).map { $0.text + $0.separator }.joined(), text, text)
        }
    }

    func testChineseWithEnglishTermsIsChinese() {
        // Mostly English letters, but Chinese: the Chinese model passes the terms through.
        XCTAssertEqual(TranslationPlanner.language(of: "sampling distribution 的定義"), "zh-Hant")
        XCTAssertEqual(TranslationPlanner.language(of: "这是简体中文"), "zh-Hans")
        XCTAssertEqual(TranslationPlanner.language(of: "Okay."), "en")
        XCTAssertNil(TranslationPlanner.language(of: "3.5 — 42"))
    }

    func testLongEnglishClauseInsideChineseSentenceIsItsOwnPiece() {
        let tokens = TranslationPlanner.tokens("我覺得 this is the most important part 對不對？")
        XCTAssertEqual(tokens.map(\.text), ["我覺得", "this is the most important part", "對不對？"])
        // Short terms stay with their sentence.
        XCTAssertEqual(TranslationPlanner.tokens("今天要講 sampling distribution。").count, 1)
    }

    // MARK: Plans

    func testPlanIntoEnglishTranslatesOnlyChinese() {
        let plan = TranslationPlanner.plan(sample, target: "en")
        XCTAssertEqual(plan.sourceLanguages, ["zh-Hant"])
        XCTAssertEqual(plan.pieces.map(\.action), [
            .translate(source: "zh-Hant"), .keep, .translate(source: "zh-Hant"),
        ])
        XCTAssertEqual(plan.requests(for: "zh-Hant").map(\.index), [0, 2])
    }

    func testPlanIntoTraditionalChineseTranslatesOnlyEnglish() {
        let plan = TranslationPlanner.plan(sample, target: "zh-Hant")
        XCTAssertEqual(plan.sourceLanguages, ["en"])
        XCTAssertEqual(plan.pieces.map(\.action), [.keep, .translate(source: "en"), .keep])
    }

    func testPlanIntoSimplifiedChineseConvertsScriptLocally() {
        let plan = TranslationPlanner.plan(sample, target: "zh-Hans")
        XCTAssertEqual(plan.sourceLanguages, ["en"])
        XCTAssertEqual(plan.pieces.first?.action, .convert(toTraditional: false))
        XCTAssertTrue(plan.assemble([:]).hasPrefix("好，我们今天来看 sampling distribution。"))
    }

    func testOneSessionPerSourceLanguageInOrder() async throws {
        let text = "中文第一句。English sentence number one.\n\n中文第二句。Another English sentence here."
        let plan = TranslationPlanner.plan(text, target: "ja")
        var calls: [(String, [String])] = []
        let result = try await TranslationPlanner.run(plan) { source, texts in
            calls.append((source, texts))
            return texts.map { _ in "<\(source)>" }
        }
        XCTAssertEqual(calls.map(\.0), ["zh-Hant", "en"])
        XCTAssertEqual(calls[0].1, ["中文第一句。", "中文第二句。"])
        XCTAssertEqual(result, "<zh-Hant><en>\n\n<zh-Hant><en>")
    }

    func testReassemblyIntoEnglishSpacesSentencesAndKeepsParagraphs() async throws {
        let text = sample + "\n\n第二段。"
        let plan = TranslationPlanner.plan(text, target: "en")
        let result = try await TranslationPlanner.run(plan) { _, texts in
            texts.map { $0.hasPrefix("好") ? "OK, today we look at sampling distribution." :
                $0.hasPrefix("下") ? "Next week, simulate it once in R." : "Second paragraph." }
        }
        XCTAssertEqual(result, "OK, today we look at sampling distribution. Okay, let's get started. Next week, simulate it once in R.\n\nSecond paragraph.")
    }

    func testReassemblyIntoChineseDropsSpacesAfterFullWidthPunctuation() async throws {
        let plan = TranslationPlanner.plan(sample, target: "zh-Hant")
        let result = try await TranslationPlanner.run(plan) { _, texts in texts.map { _ in "好，我們開始吧。" } }
        XCTAssertEqual(result, "好，我們今天來看 sampling distribution。好，我們開始吧。下禮拜的作業請大家用 R 模擬一次。")
    }

    func testFailedPiecesKeepTheirOriginalText() {
        let plan = TranslationPlanner.plan(sample, target: "en")
        XCTAssertEqual(plan.assemble([:]), sample)
    }

    func testDefaultTargetIsTheOtherLanguage() {
        XCTAssertTrue(TranslationPlanner.dominantIsChinese(sample))
        XCTAssertFalse(TranslationPlanner.dominantIsChinese("Today we talk about the 期望值 of a random variable."))
    }

    func testChunksStillFollowParagraphs() {
        let text = String(repeating: "這是一句很長的課堂內容，用來測試分段。", count: 40)
        XCTAssertGreaterThan(TranslationPanel.chunks(of: text).count, 1)
    }

    func testFingerprintIsStable() {
        XCTAssertEqual(TranslationController.fingerprint("abc"), TranslationController.fingerprint("abc"))
        XCTAssertNotEqual(TranslationController.fingerprint("abc"), TranslationController.fingerprint("abd"))
    }

    // MARK: Find & replace

    func testFindMatchesCJKAndIgnoresCaseByDefault() {
        let text = "抽樣分配與 Sample；sample 的分配"
        XCTAssertEqual(FindMatcher.ranges(of: "分配", in: text).map(\.location), [2, 21])
        XCTAssertEqual(FindMatcher.ranges(of: "sample", in: text).count, 2)
        XCTAssertEqual(FindMatcher.ranges(of: "sample", in: text, matchCase: true).count, 1)
        XCTAssertTrue(FindMatcher.ranges(of: "", in: text).isEmpty)
        XCTAssertTrue(FindMatcher.ranges(of: "missing", in: text).isEmpty)
    }

    func testFindRangesAreUTF16() {
        let text = "😀 R 😀 R"
        let ranges = FindMatcher.ranges(of: "R", in: text)
        XCTAssertEqual(ranges, [NSRange(location: 3, length: 1), NSRange(location: 8, length: 1)])
    }

    func testFirstMatchWrapsAroundFromTheCaret() {
        let ranges = [NSRange(location: 2, length: 1), NSRange(location: 10, length: 1)]
        XCTAssertEqual(FindMatcher.index(startingAt: 5, in: ranges), 1)
        XCTAssertEqual(FindMatcher.index(startingAt: 11, in: ranges), 0)
        XCTAssertNil(FindMatcher.index(startingAt: 0, in: []))
    }

    func testReplacementContainingTheQueryDoesNotLoop() {
        let text = "分配 分配"
        let ranges = FindMatcher.ranges(of: "分配", in: text)
        XCTAssertEqual(FindMatcher.replacing(ranges, in: text, with: "抽樣分配"), "抽樣分配 抽樣分配")
    }

    @MainActor
    func testReplaceAllIsOneUndoStep() throws {
        let host = UndoHost()
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        textView.allowsUndo = true
        textView.delegate = host
        textView.string = "分配 sample 分配 分配"
        let ranges = FindMatcher.ranges(of: "分配", in: textView.string)
        XCTAssertTrue(TextViewHandle.replaceAll(in: textView, ranges: ranges, with: "分布"))
        XCTAssertEqual(textView.string, "分布 sample 分布 分布")
        XCTAssertTrue(host.undoManager.canUndo)
        host.undoManager.undo()
        XCTAssertEqual(textView.string, "分配 sample 分配 分配")
    }

    @MainActor
    func testReplaceAllRefusesReadOnlyText() {
        let textView = NSTextView()
        textView.string = "分配"
        textView.isEditable = false
        XCTAssertFalse(TextViewHandle.replaceAll(in: textView, ranges: [NSRange(location: 0, length: 2)], with: "x"))
        XCTAssertEqual(textView.string, "分配")
    }

    // MARK: Status bar counts

    func testMostlyChineseTextCountsCharactersAndEnglishCountsWords() {
        let chinese = TextStats("我們今天來看 sampling distribution。")
        XCTAssertEqual(chinese.cjkCharacters, 6)
        XCTAssertEqual(chinese.latinWords, 2)
        XCTAssertEqual(chinese.characters, 6 + 8 + 12 + 1)
        XCTAssertTrue(chinese.isMostlyCJK)
        XCTAssertEqual(chinese.summary, String(localized: "\(27.formatted(.number)) characters"))

        let english = TextStats("So the 期望值 is the mean, don't stop-now 3.5")
        XCTAssertFalse(english.isMostlyCJK)
        XCTAssertEqual(english.latinWords, 5 + 2 + 2)
        XCTAssertEqual(english.summary, String(localized: "\(9.formatted(.number)) words"))

        XCTAssertEqual(TextStats("").characters, 0)
        XCTAssertEqual(TextStats("one").summary, String(localized: "1 word"))
    }

    // MARK: Paragraph spacing

    @MainActor
    func testSingleAndDoubleLineBreaksBothReadAsOneBlankLine() {
        let styler = ParagraphStyler()
        styler.configure(font: .monospacedSystemFont(ofSize: 17, weight: .regular), lineHeight: 1.65, paragraphSpacing: 1)
        XCTAssertEqual(styler.tight.minimumLineHeight, 28)
        XCTAssertEqual(styler.spaced.paragraphSpacing, 28)

        let storage = NSTextStorage(string: "one\ntwo\n\nthree")
        styler.restyle(storage, around: NSRange(location: 0, length: storage.length))
        func spacing(at location: Int) -> CGFloat {
            (storage.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle)?.paragraphSpacing ?? -1
        }
        XCTAssertEqual(spacing(at: 0), 28)  // "one" followed by text: spacing
        XCTAssertEqual(spacing(at: 4), 0)   // "two" followed by an empty line: the line is the gap
        XCTAssertEqual(spacing(at: 8), 0)   // the empty line itself
        XCTAssertEqual(spacing(at: 9), 0)   // last paragraph
    }

    func testAutoGrowingHeightUsesFixedLines() {
        let font = NSFont.systemFont(ofSize: 13.5)
        let one = PlainTextEditor.contentHeight("", width: 400, font: font, lineHeight: 1.5)
        let three = PlainTextEditor.contentHeight("a\nb\nc", width: 400, font: font, lineHeight: 1.5)
        XCTAssertEqual(one, 20)
        XCTAssertEqual(three, 60)
        XCTAssertEqual(PlainTextEditor.contentHeight("a\n", width: 400, font: font, lineHeight: 1.5), 40)
    }
}

private final class UndoHost: NSObject, NSTextViewDelegate {
    let undoManager = UndoManager()

    func undoManager(for view: NSTextView) -> UndoManager? { undoManager }
}
