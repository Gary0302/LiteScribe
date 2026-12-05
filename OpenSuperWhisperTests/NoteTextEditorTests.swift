import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// A note is its words plus where they are highlighted or bold. The `==` and
/// `**` exist only in the saved Markdown.
final class NoteTextTests: XCTestCase {
    private func words(_ note: NoteText, _ kind: NoteMarkup.Kind) -> [String] {
        note.marks[kind].map { (note.text as NSString).substring(with: $0) }
    }

    func testMarkdownIsReadIntoWordsAndMarks() {
        let note = NoteText(markdown: "今天講 ==抽樣分配== 跟 **標準誤**。")
        XCTAssertEqual(note.text, "今天講 抽樣分配 跟 標準誤。")
        XCTAssertEqual(words(note, .highlight), ["抽樣分配"])
        XCTAssertEqual(words(note, .bold), ["標準誤"])
        let both = NoteText(markdown: "==**both**== and **a ==b== c**")
        XCTAssertEqual(both.text, "both and a b c")
        XCTAssertEqual(words(both, .highlight), ["both", "b"])
        XCTAssertEqual(words(both, .bold), ["both", "a b c"])
        XCTAssertEqual(NoteText(markdown: "plain"), NoteText("plain"))
        XCTAssertEqual(NoteText(markdown: ""), NoteText())
    }

    func testWhatIsWrittenIsReadBackTheSame() {
        for markdown in [
            "plain text", "今天講 ==抽樣分配== 跟 **標準誤**。", "==**both**==", "**a ==b== c**", "==a **b**== c",
            "==第一句。==\n\n**第二句。**", "this **will** work", "",
        ] {
            XCTAssertEqual(NoteText(markdown: markdown).markdown, markdown)
        }
    }

    /// Opening a note leaves it as it is, however its Markdown is spelled:
    /// what is not a mark stays text, and reading is the same every time.
    func testANoteThatIsOnlyReadKeepsItsText() {
        for markdown in [
            "if a == b and c == d", "==open\nclose==", "Title\n=====\n*** \n==half", "====", "==a== ==b", "a ** b ** c", "***",
        ] {
            let note = NoteText(markdown: markdown)
            XCTAssertEqual(note, NoteText(markdown: markdown))
            XCTAssertEqual(NoteText(markdown: note.markdown), note, "“\(markdown)” is the same note after it is saved once")
        }
        XCTAssertEqual(NoteText(markdown: "if a == b and c == d").text, "if a == b and c == d")
        XCTAssertEqual(NoteText(markdown: "Title\n=====\n*** \n==half").marks, NoteMarks())
        // Two marked sentences written back to back are one highlighted stretch.
        let two = NoteText(markdown: "==一。====二。==")
        XCTAssertEqual(two.text, "一。二。")
        XCTAssertEqual(words(two, .highlight), ["一。二。"])
        XCTAssertEqual(two.markdown, "==一。二。==")
        XCTAssertEqual(NoteText(markdown: two.markdown), two)
    }

    /// A mark can begin and end anywhere, also right beside a `=` or a `*`
    /// of the text itself. Whatever is marked, the note is read back with
    /// the same words and the same marks, and never shows a marker.
    func testAnyMarksOnAnyTextAreReadBackTheSame() {
        func check(_ note: NoteText, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
            let written = note.markdown
            let read = NoteText(markdown: written)
            XCTAssertEqual(read.text, note.text, "the words of “\(written)” \(message)", file: file, line: line)
            XCTAssertEqual(read.marks, note.settled.marks, "the marks of “\(written)” \(message)", file: file, line: line)
            XCTAssertEqual(read.markdown, written, "“\(written)” is written the same way again \(message)", file: file, line: line)
        }
        func note(_ text: String, highlight: [String] = [], bold: [String] = []) -> NoteText {
            let source = text as NSString
            return NoteText(text, marks: NoteMarks(highlight: highlight.map { source.range(of: $0) }, bold: bold.map { source.range(of: $0) }))
        }
        // Beside the characters markers are made of.
        XCTAssertEqual(note("x = 5", highlight: ["= 5"]).markdown, "x ==\\= 5==")
        XCTAssertEqual(note("x =5", highlight: ["5"]).markdown, "x \\===5==")
        XCTAssertEqual(note("2*3*4", bold: ["3"]).markdown, "2\\***3**\\*4")
        XCTAssertEqual(note("a==b and c==d", bold: ["and"]).markdown, "a\\=\\=b **and** c\\=\\=d")
        XCTAssertEqual(note("a == b", highlight: ["a"]).markdown, "==a== == b", "left alone where it cannot be a marker")
        XCTAssertEqual(note("C:\\dir", bold: ["dir"]).markdown, "C:\\\\**dir**")
        XCTAssertEqual(note("C:\\dir", bold: ["C"]).markdown, "**C**:\\dir", "a backslash is doubled only where it must be")
        for sample in [
            note("x = 5", highlight: ["= 5"]), note("x =5", highlight: ["5"]), note("2*3*4", bold: ["3"]),
            note("a==b and c==d", bold: ["and"]), note("a==b and c==d", highlight: ["=b and c="]), note("=", highlight: ["="]),
            note("**", bold: ["**"]), note("==", highlight: ["="]), note("a\\=b", highlight: ["b"]), note("a\\", bold: ["\\"]),
            note("\\\\x", highlight: ["x"]), note("一=二", highlight: ["一"], bold: ["二"]), note("====", highlight: ["=="]),
            note("好👍🏽=。", highlight: ["👍🏽"], bold: ["👍🏽="]),
        ] {
            check(sample)
        }
        // What was typed as it stands stays as it stands: no marks appear on reopening.
        for typed in ["**typed** and ==typed==", "a==b … c==d", "\\=", "\\\\", "a\\*b", "1 ** 2", "==", "***"] {
            let plain = NoteText(typed)
            let read = NoteText(markdown: plain.markdown)
            XCTAssertEqual(read, plain, "“\(typed)” written as “\(plain.markdown)”")
        }
        // And everything else, at random (the same every run).
        var seed: UInt64 = 0x2545_F491_4F6C_DD1D
        func random(_ below: Int) -> Int {
            seed ^= seed << 13
            seed ^= seed >> 7
            seed ^= seed << 17
            return Int(seed % UInt64(below))
        }
        // (No emoji here: a range picked at random would cut one in two, which a selection never does.)
        let alphabet = ["a", "b", "字", "句", " ", " ", "\n", "=", "=", "*", "*", "\\", "。", "\r\n", "　"]
        for round in 0..<4000 {
            let text = (0..<random(14)).map { _ in alphabet[random(alphabet.count)] }.joined()
            let length = (text as NSString).length
            func ranges() -> [NSRange] {
                guard length > 0 else { return [] }
                return (0..<random(4)).map { _ in
                    let from = random(length)
                    return NSRange(location: from, length: 1 + random(length - from))
                }
            }
            check(NoteText(text, marks: NoteMarks(highlight: ranges(), bold: ranges())), "(round \(round))")
        }
    }

    func testAMarkIsWrittenAroundItsWordsParagraphByParagraph() {
        let text = "one two \nthree\n\nfour"
        let all = NSRange(location: 0, length: (text as NSString).length)
        XCTAssertEqual(NoteText(text).toggling(.bold, over: all).markdown, "**one two** \n**three**\n\n**four**")
        // The space at the ends of a marked stretch is left out of it.
        let spaced = NoteText("a b c", marks: NoteMarks(highlight: [NSRange(location: 1, length: 3)]))
        XCTAssertEqual(spaced.markdown, "a ==b== c")
        // A mark on nothing but space writes nothing.
        XCTAssertEqual(NoteText("a  b", marks: NoteMarks(bold: [NSRange(location: 1, length: 2)])).markdown, "a  b")
    }

    func testMarksAreKeptInOrderAndJoined() {
        let marks = NoteMarks(highlight: [NSRange(location: 8, length: 2), NSRange(location: 0, length: 3), NSRange(location: 3, length: 2),
                                          NSRange(location: 4, length: 0)])
        XCTAssertEqual(marks.highlight, [NSRange(location: 0, length: 5), NSRange(location: 8, length: 2)])
    }

    func testTogglingMarksAndUnmarks() {
        let note = NoteText("第一句話。第二句話。")
        let second = NSRange(location: 5, length: 5)
        let on = note.toggling(.highlight, over: second)
        XCTAssertEqual(on.markdown, "第一句話。==第二句話。==")
        XCTAssertTrue(on.covers(.highlight, second))
        XCTAssertTrue(on.covers(.highlight, NSRange(location: 7, length: 0)), "a caret inside")
        XCTAssertFalse(on.covers(.highlight, NSRange(location: 5, length: 0)), "a caret at its edge")
        XCTAssertFalse(on.covers(.highlight, NSRange(location: 3, length: 4)), "only part of this is marked")
        XCTAssertFalse(on.covers(.bold, second))
        XCTAssertEqual(on.toggling(.highlight, over: second), note)
        // Part of it marked: the rest is marked too, not unmarked.
        let part = NoteText(markdown: "第一句話。第二**句話**。")
        XCTAssertEqual(part.toggling(.bold, over: second).markdown, "第一句話。**第二句話。**")
        // Taking a mark off the middle of a longer one leaves the ends.
        let long = NoteText(markdown: "==一。二。三。==")
        XCTAssertEqual(long.toggling(.highlight, over: NSRange(location: 2, length: 2)).markdown, "==一。==二。==三。==")
        // Nothing to mark.
        XCTAssertEqual(NoteText("a  b").toggling(.bold, over: NSRange(location: 1, length: 2)), NoteText("a  b"))
        XCTAssertEqual(note.toggling(.bold, over: NSRange(location: 99, length: 1)), note)
    }

    func testTheSpaceBetweenTwoMarkedSentencesDoesNotCount() {
        let note = NoteText(markdown: "==One.== ==Two.== Three.")
        XCTAssertTrue(note.covers(.highlight, NSRange(location: 0, length: 9)), "both sentences, with the space between them")
        XCTAssertFalse(note.covers(.highlight, NSRange(location: 0, length: 16)))
    }

    func testReplacedWordsAreMarkedTheWayEverythingTheyReplaceWas() {
        let note = NoteText(markdown: "前面。==整句都標了。==後面 **粗** 體。")
        let sentence = (note.text as NSString).range(of: "整句都標了。")
        XCTAssertEqual(note.replacing(sentence, with: "重新轉錄的句子。").markdown, "前面。==重新轉錄的句子。==後面 **粗** 體。")
        // A word inside a mark.
        XCTAssertEqual(note.replacing((note.text as NSString).range(of: "都標"), with: "全部標").markdown, "前面。==整句全部標了。==後面 **粗** 體。")
        // Words that were only partly marked come back plain, and the marks beside them stay on their words.
        let across = (note.text as NSString).range(of: "標了。後面")
        XCTAssertEqual(note.replacing(across, with: "X").markdown, "前面。==整句都==X **粗** 體。")
        // Plain words stay plain; marks after them move along.
        XCTAssertEqual(note.replacing(NSRange(location: 0, length: 2), with: "最前面的").markdown, "最前面的。==整句都標了。==後面 **粗** 體。")
        // Taken out altogether.
        XCTAssertEqual(note.replacing(sentence, with: "").markdown, "前面。後面 **粗** 體。")
        // Put in at a caret: inside a mark it joins it, at its edge it does not.
        XCTAssertEqual(note.replacing(NSRange(location: 5, length: 0), with: "新").markdown, "前面。==整句新都標了。==後面 **粗** 體。")
        XCTAssertEqual(note.replacing(NSRange(location: 3, length: 0), with: "新").markdown, "前面。新==整句都標了。==後面 **粗** 體。")
        XCTAssertEqual(note.replacing(NSRange(location: 99, length: 1), with: "x"), note)
    }

    func testASentenceIsReplacedWithItsOwnMarks() {
        let note = NoteText(markdown: "第一句。==第二句。==第三句。")
        let second = NSRange(location: 4, length: 4)
        XCTAssertEqual(note.slice(second), NoteText(markdown: "==第二句。=="))
        // Another wording, which is also bold.
        let corrected = NoteText(markdown: " ==**第二句話。**==\n").trimmed
        XCTAssertEqual(note.replacing(second, with: corrected).markdown, "第一句。==**第二句話。**==第三句。")
        XCTAssertEqual(note.replacing(second, with: note.slice(second)), note, "nothing changed")
        XCTAssertEqual(note.replacing(second, with: NoteText()).markdown, "第一句。第三句。", "emptied: the sentence goes")
        // Only its mark changed.
        XCTAssertEqual(note.replacing(second, with: NoteText("第二句。")).markdown, "第一句。第二句。第三句。")
        XCTAssertEqual(NoteText(markdown: "  ==a== b \n").trimmed, NoteText(markdown: "==a== b"))
    }

    func testASentencesWordsComeInPiecesWithTheirMarks() {
        let note = NoteText(markdown: "x a ==b **c** d== e y")
        let sentence = (note.text as NSString).range(of: "a b c d e")
        XCTAssertEqual(note.runs(in: sentence), [
            .init(text: "a "), .init(text: "b ", isHighlighted: true), .init(text: "c", isHighlighted: true, isBold: true),
            .init(text: " d", isHighlighted: true), .init(text: " e"),
        ])
        XCTAssertEqual(NoteText("plain").runs(in: NSRange(location: 0, length: 5)), [.init(text: "plain")])
        XCTAssertEqual(note.runs(in: NSRange(location: 0, length: 0)), [])
        // A mark that begins before the sentence and ends after it.
        let whole = NoteText(markdown: "==一。二。三。==")
        XCTAssertEqual(whole.runs(in: NSRange(location: 2, length: 2)), [.init(text: "二。", isHighlighted: true)])
    }

    func testCleanUpsKeepTheMarksOnTheirWords() {
        // Spacing between Chinese and English.
        let spaced = NoteText(markdown: "這是**bold**字，==重點english==。").transformed { text in
            XCTAssertFalse(text.contains("*") || text.contains("="), "the clean-up sees words only")
            return text.replacingOccurrences(of: "是b", with: "是 b").replacingOccurrences(of: "d字", with: "d 字")
                .replacingOccurrences(of: "點e", with: "點 e")
        }
        XCTAssertEqual(spaced.markdown, "這是 **bold** 字，==重點 english==。")
        // Paragraph breaks after a sentence that is marked.
        let broken = NoteText(markdown: "==第一句。==第二句。").transformed { $0.replacingOccurrences(of: "。第", with: "。\n\n第") }
        XCTAssertEqual(broken.markdown, "==第一句。==\n\n第二句。")
        // Character for character.
        let converted = NoteText(markdown: "==简体== 字").transformed { $0.replacingOccurrences(of: "简体", with: "簡體") }
        XCTAssertEqual(converted.markdown, "==簡體== 字")
        // No marks, or no change: untouched.
        XCTAssertEqual(NoteText("a == b").transformed { $0 + "!" }, NoteText("a == b!"))
        XCTAssertEqual(NoteText(markdown: "**x**").transformed { $0 }, NoteText(markdown: "**x**"))
        // Rewritten in the middle: the ends keep their marks.
        let rewritten = NoteText(markdown: "**開頭** 中間的字 ==結尾==").transformed { $0.replacingOccurrences(of: "中間的字", with: "完全不同") }
        XCTAssertEqual(rewritten.markdown, "**開頭** 完全不同 ==結尾==")
    }

    func testSentencesAreCutFromTheWordsAlone() {
        let note = NoteText(markdown: "==第一句。==第二句。**Third one.** Fourth")
        let sentences = NoteSentences.split(note.text).map { (note.text as NSString).substring(with: $0.range) }
        XCTAssertEqual(sentences, ["第一句。", "第二句。", "Third one.", "Fourth"])
        XCTAssertEqual(SentenceTranslations.key("第一句。"), "第一句。")
    }
}

/// The system's text view, used as it comes. What the keys do in it.
@MainActor
final class NoteTextEditorTests: XCTestCase {
    private final class Box { var note = NoteText(); var changes = 0 }

    private var window: NSWindow!
    private var view: LSTextView!
    private var handle: TextViewHandle!
    private var coordinator: NoteTextEditor.Coordinator!
    private var box: Box!
    private let font = NSFont.monospacedSystemFont(ofSize: 17, weight: .regular)

    /// A text view set up the way the note page sets one up, showing `markdown`.
    private func open(_ markdown: String, textKit2: Bool = true, spacing: Bool = true) {
        let box = Box()
        self.box = box
        view = LSTextView(usingTextLayoutManager: textKit2)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        view.textContainer?.lineFragmentPadding = 0
        view.configureForNotes()
        coordinator = NoteTextEditor.Coordinator(note: Binding(get: { box.note }, set: { box.note = $0; box.changes += 1 }))
        coordinator.styler.configure(font: font, lineHeight: 1.65, paragraphSpacing: spacing ? 1 : 0)
        coordinator.styler.isEnabled = spacing
        view.delegate = coordinator
        view.styler = coordinator.styler
        view.textStorage?.delegate = coordinator.styler
        view.restyle()
        handle = TextViewHandle()
        handle.bind(view)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.borderless], backing: .buffered, defer: true)
        // Never made first responder: that would reach the input method of
        // whoever is using this Mac while the tests run.
        window.contentView?.addSubview(view)
        let note = NoteText(markdown: markdown)
        box.note = note
        view.show(note)
        // Without a run loop the undo manager would put a whole test in one group.
        view.undoManager?.groupsByEvent = false
    }

    override func tearDown() {
        view = nil
        handle = nil
        coordinator = nil
        window = nil
        box = nil
        super.tearDown()
    }

    private var markdown: String { view.note.markdown }
    private func caret(at index: Int) { view.setSelectedRange(NSRange(location: index, length: 0)) }
    private func caret(after words: String) { caret(at: NSMaxRange((view.string as NSString).range(of: words))) }
    private func caret(before words: String) { caret(at: (view.string as NSString).range(of: words).location) }
    private func select(_ words: String) { view.setSelectedRange((view.string as NSString).range(of: words)) }
    private func type(_ text: String) { step { view.insertText(text, replacementRange: view.selectedRange()) } }
    private func backspace() { step { view.deleteBackward(nil) } }
    private func forwardDelete() { step { view.deleteForward(nil) } }
    private func newline() { step { view.insertNewline(nil) } }
    /// 注音 in progress, the candidate changing as it is typed, then picked.
    private func compose(_ steps: [String], commit: String?) {
        step {
            for text in steps {
                view.setMarkedText(text, selectedRange: NSRange(location: (text as NSString).length, length: 0),
                                   replacementRange: NSRange(location: NSNotFound, length: 0))
            }
            if let commit { view.insertText(commit, replacementRange: NSRange(location: NSNotFound, length: 0)) }
        }
    }
    private func font(at index: Int) -> NSFont? { view.textStorage?.attribute(.font, at: index, effectiveRange: nil) as? NSFont }
    private func isBoldFace(_ index: Int) -> Bool { font(at: index)?.fontDescriptor.symbolicTraits.contains(.bold) ?? false }
    /// One undo step, as one key press or one command is in the app.
    private func step(_ body: () -> Void) {
        view.undoManager?.beginUndoGrouping()
        body()
        view.breakUndoCoalescing()
        view.undoManager?.endUndoGrouping()
    }
    private func engines(_ body: (Bool) -> Void) {
        for textKit2 in [true, false] { body(textKit2) }
    }

    // MARK: The text holds words only

    func testTheTextNeverHoldsAMarker() {
        engines { textKit2 in
            open("this **will** work, ==all of this==.", textKit2: textKit2)
            XCTAssertEqual(view.string, "this will work, all of this.")
            XCTAssertEqual(view.note, NoteText(markdown: "this **will** work, ==all of this==."))
            XCTAssertTrue(isBoldFace(5))
            XCTAssertFalse(isBoldFace(4))
            XCTAssertFalse(isBoldFace(9))
            XCTAssertNotNil(view.textStorage?.attribute(.backgroundColor, at: 16, effectiveRange: nil))
            XCTAssertNil(view.textStorage?.attribute(.backgroundColor, at: 0, effectiveRange: nil))
            XCTAssertEqual(box.changes, 0, "showing a note is not an edit")
            XCTAssertEqual(view.undoManager?.canUndo, false)
        }
    }

    func testANoteIsShownAsItWasRead() {
        for markdown in [
            "plain", "==一。====二。==", "==第一句。==\n\n**第二句。**\n", "a ==b **c** d== e", "if a == b", "==half", "**開頭** 中 ==結尾==\n\n",
        ] {
            engines { textKit2 in
                open(markdown, textKit2: textKit2)
                XCTAssertEqual(view.note, NoteText(markdown: markdown), "TextKit \(textKit2 ? 2 : 1): “\(markdown)”")
            }
        }
    }

    // MARK: Typing

    func testTypingInsideAMarkJoinsIt() {
        engines { textKit2 in
            open("this **will** work", textKit2: textKit2)
            caret(after: "wi")
            type("X")
            XCTAssertEqual(view.string, "this wiXll work")
            XCTAssertEqual(markdown, "this **wiXll** work")
            XCTAssertEqual(box.note, view.note, "the note the page holds is the one in the view")
            // At its end it joins too, as in any editor; at its start it does not.
            caret(after: "wiXll")
            type("Y")
            XCTAssertEqual(markdown, "this **wiXllY** work")
            caret(before: "wiXllY")
            type("Z")
            XCTAssertEqual(markdown, "this Z**wiXllY** work")
            // Beside it, plain.
            caret(after: "work")
            type("!")
            XCTAssertEqual(markdown, "this Z**wiXllY** work!")
        }
    }

    func testDeletingTakesOneCharacterWhereverTheCaretIs() {
        engines { textKit2 in
            open("this **will** work", textKit2: textKit2)
            caret(after: "will")
            backspace()
            XCTAssertEqual(markdown, "this **wil** work")
            caret(before: "wil")
            backspace()
            XCTAssertEqual(markdown, "this**wil** work")
            forwardDelete()
            XCTAssertEqual(markdown, "this**il** work")
            caret(after: "il")
            forwardDelete()
            XCTAssertEqual(markdown, "this**il**work")
            // The whole marked word selected and typed over: what is typed takes its place and its mark.
            select("il")
            type("was")
            XCTAssertEqual(markdown, "this**was**work")
            // Deleted altogether, nothing is left behind.
            select("was")
            backspace()
            XCTAssertEqual(markdown, "thiswork")
            XCTAssertEqual(view.note.marks, NoteMarks())
        }
    }

    func testTheArrowKeysMoveOneCharacterAtATime() {
        engines { textKit2 in
            open("a **bc** ==d== e", textKit2: textKit2)
            let length = (view.string as NSString).length
            caret(at: 0)
            for expected in 1...length {
                view.moveRight(nil)
                XCTAssertEqual(view.selectedRange(), NSRange(location: expected, length: 0))
            }
            for expected in stride(from: length - 1, through: 0, by: -1) {
                view.moveLeft(nil)
                XCTAssertEqual(view.selectedRange(), NSRange(location: expected, length: 0))
            }
            // Extending a selection across both marks.
            for expected in 1...length {
                view.moveRightAndModifySelection(nil)
                XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: expected))
            }
        }
    }

    func testTheCaretStaysWhereTheTypingIs() {
        let notes = [
            "first line here\nsecond line of text here\n\nthird paragraph",
            "first **bold** here\nsecond ==marked== text **here** too\n\nthird ==paragraph==",
        ]
        engines { textKit2 in
            for markdown in notes {
                let length = NoteText(markdown: markdown).length
                for position in 0...length {
                    open(markdown, textKit2: textKit2)
                    let before = view.string
                    caret(at: position)
                    type("x")
                    XCTAssertEqual(view.selectedRange(), NSRange(location: position + 1, length: 0),
                                   "TextKit \(textKit2 ? 2 : 1): typed at \(position) in “\(before)”")
                    XCTAssertEqual((view.string as NSString).substring(with: NSRange(location: position, length: 1)), "x")
                    // Backspace takes it away again and the caret is back.
                    backspace()
                    XCTAssertEqual(view.string, before, "typed at \(position)")
                    XCTAssertEqual(view.selectedRange(), NSRange(location: position, length: 0))
                }
            }
        }
    }

    func testReturnAndJoiningLinesKeepTheCaret() {
        engines { textKit2 in
            open("first line here\nsecond line of text here\n\nthird paragraph", textKit2: textKit2)
            caret(at: 22)
            newline()
            XCTAssertEqual(view.selectedRange(), NSRange(location: 23, length: 0))
            backspace()
            XCTAssertEqual(view.selectedRange(), NSRange(location: 22, length: 0))
            // The blank line taken out: the paragraphs around it change their spacing.
            caret(at: 42)
            backspace()
            XCTAssertEqual(view.string, "first line here\nsecond line of text here\nthird paragraph")
            XCTAssertEqual(view.selectedRange(), NSRange(location: 41, length: 0))
            // The first letter on an empty line.
            open("one\n\ntwo", textKit2: textKit2)
            caret(at: 4)
            type("x")
            XCTAssertEqual(view.string, "one\nx\ntwo")
            XCTAssertEqual(view.selectedRange(), NSRange(location: 5, length: 0))
        }
    }

    func testParagraphsKeepTheirSpacingWhileTyping() {
        open("one\ntwo\n\nthree")
        func spacing(_ index: Int) -> CGFloat {
            (view.textStorage?.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle)?.paragraphSpacing ?? -1
        }
        XCTAssertEqual(spacing(0), 28, "a paragraph followed by another")
        XCTAssertEqual(spacing(4), 0, "a paragraph followed by a blank line")
        XCTAssertEqual(spacing(9), 0, "the last one")
        caret(at: 3)
        newline()
        type("new")
        XCTAssertEqual(view.string, "one\nnew\ntwo\n\nthree")
        XCTAssertEqual(spacing(4), 28)
        XCTAssertEqual((view.textStorage?.attribute(.paragraphStyle, at: 4, effectiveRange: nil) as? NSParagraphStyle)?.minimumLineHeight, 28)
    }

    /// The text system puts PingFang on Chinese characters. What is typed
    /// after one must still be in the note's own font.
    func testWhatIsTypedIsAlwaysInTheNotesFont() {
        engines { textKit2 in
            for spacing in [true, false] {
                open("上禮拜講到 **population** 的差別。", textKit2: textKit2, spacing: spacing)
                view.layoutManager?.ensureLayout(for: view.textContainer!)
                caret(after: "講到")
                type("abc")
                type("d")
                caret(after: "差別。")
                type("xyz")
                caret(after: "popu")
                type("中QQ")
                view.layoutManager?.ensureLayout(for: view.textContainer!)
                let text = view.string as NSString
                for letter in ["a", "d", "x", "z"] {
                    let index = text.range(of: letter).location
                    XCTAssertEqual(font(at: index)?.fontName, font.fontName, "TextKit \(textKit2 ? 2 : 1): “\(letter)” typed after Chinese")
                    XCTAssertEqual(font(at: index)?.pointSize, 17)
                }
                let bold = text.range(of: "QQ").location
                XCTAssertEqual(font(at: bold)?.fontName, coordinator.styler.boldFont.fontName)
                XCTAssertEqual(markdown, "上禮拜講到abcd **popu中QQlation** 的差別。xyz")
            }
        }
    }

    // MARK: Input methods

    func testComposingChineseInsideAndBesideAMark() {
        engines { textKit2 in
            for (place, expected) in [("wi", "this **wi注ll** work"), ("this ", "this 注**will** work"), ("will", "this **will注** work"),
                                      ("work", "this **will** work注")] {
                open("this **will** work", textKit2: textKit2)
                caret(after: place)
                let start = view.selectedRange().location
                compose(["ㄓ", "ㄓㄨˋ"], commit: nil)
                XCTAssertTrue(view.hasMarkedText())
                XCTAssertEqual(view.markedRange(), NSRange(location: start, length: 3))
                for index in start..<start + 3 {
                    XCTAssertEqual(font(at: index)?.pointSize, 17, "the text being composed is readable")
                }
                step { view.insertText("注", replacementRange: NSRange(location: NSNotFound, length: 0)) }
                XCTAssertFalse(view.hasMarkedText())
                XCTAssertEqual(markdown, expected, "TextKit \(textKit2 ? 2 : 1), composed after “\(place)”")
                XCTAssertEqual(view.selectedRange(), NSRange(location: start + 1, length: 0))
                XCTAssertEqual(box.note, view.note)
            }
        }
    }

    func testReturnAndEscapeWhileComposingBelongToTheInputMethod() {
        open("一句話", textKit2: false, spacing: false)
        var committed = 0, cancelled = 0
        caret(at: 3)
        compose(["ㄓㄨ"], commit: nil)
        // (Set only now: a text view that has no keyboard focus, as here,
        // reports every change as the end of the editing.)
        coordinator.onCommit = { committed += 1 }
        coordinator.onCancel = { cancelled += 1 }
        XCTAssertFalse(coordinator.textView(view, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertFalse(coordinator.textView(view, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual([committed, cancelled], [0, 0])
        // A mark cannot be set in the middle of a composition either.
        handle.toggleMarkup(.highlight)
        XCTAssertEqual(view.note.marks, NoteMarks())
        coordinator.onCommit = nil
        step { view.insertText("住", replacementRange: NSRange(location: NSNotFound, length: 0)) }
        coordinator.onCommit = { committed += 1 }
        XCTAssertTrue(coordinator.textView(view, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertTrue(coordinator.textView(view, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual([committed, cancelled], [1, 1])
    }

    // MARK: Marking

    func testAMarkGoesOnExactlyWhatIsSelected() {
        engines { textKit2 in
            open("第一句話。第二句話。第三句話。", textKit2: textKit2)
            select("二句")
            step { handle.toggleMarkup(.highlight) }
            XCTAssertEqual(view.string, "第一句話。第二句話。第三句話。", "the words are untouched")
            XCTAssertEqual(markdown, "第一句話。第==二句==話。第三句話。", "those two characters, not their sentence")
            XCTAssertEqual(view.selectedRange(), NSRange(location: 6, length: 2), "the selection stays")
            XCTAssertEqual(box.note, view.note)
            XCTAssertTrue(handle.markState.isHighlighted)
            XCTAssertFalse(handle.markState.isBold)
            view.undoManager?.undo()
            XCTAssertEqual(markdown, "第一句話。第二句話。第三句話。")
            XCTAssertEqual(view.selectedRange(), NSRange(location: 6, length: 2), "TextKit \(textKit2 ? 2 : 1): after undoing the mark")
            XCTAssertFalse(handle.markState.isHighlighted)
            view.undoManager?.redo()
            XCTAssertEqual(markdown, "第一句話。第==二句==話。第三句話。")
            XCTAssertEqual(view.selectedRange(), NSRange(location: 6, length: 2), "TextKit \(textKit2 ? 2 : 1): after marking it again")
            // The other mark on words that overlap the first one, across two sentences.
            select("句話。第三")
            step { handle.toggleMarkup(.bold) }
            XCTAssertEqual(markdown, "第一句話。第==二**句==話。第三**句話。")
            XCTAssertEqual(NoteText(markdown: markdown), view.note, "and it is read back as it is")
            XCTAssertTrue(isBoldFace(7))
            XCTAssertFalse(isBoldFace(6))
            // Part of it marked and part not: all of it gets the mark.
            select("第二句話")
            XCTAssertFalse(handle.markState.isHighlighted)
            step { handle.toggleMarkup(.highlight) }
            XCTAssertEqual(markdown, "第一句話。==第二**句話==。第三**句話。")
            XCTAssertTrue(handle.markState.isHighlighted)
            // All of it marked already: the mark comes off, and only there.
            step { handle.toggleMarkup(.highlight) }
            XCTAssertEqual(markdown, "第一句話。第二**句話。第三**句話。")
            view.setSelectedRange(NSRange(location: 8, length: 3))
            step { handle.toggleMarkup(.bold) }
            XCTAssertEqual(markdown, "第一句話。第二**句**話。第**三**句話。")
            XCTAssertFalse(isBoldFace(8), "the bold face goes with the mark")
            // Each of these was one step for ⌘Z.
            view.undoManager?.undo()
            XCTAssertEqual(markdown, "第一句話。第二**句話。第三**句話。")
            XCTAssertEqual(box.note, view.note, "the page hears about an undone mark")
            view.undoManager?.undo()
            XCTAssertEqual(markdown, "第一句話。==第二**句話==。第三**句話。")
            view.undoManager?.undo()
            view.undoManager?.undo()
            XCTAssertEqual(markdown, "第一句話。第==二句==話。第三句話。")
            view.undoManager?.undo()
            XCTAssertEqual(markdown, "第一句話。第二句話。第三句話。")
            XCTAssertEqual(view.undoManager?.canUndo, false)
            view.undoManager?.redo()
            XCTAssertEqual(markdown, "第一句話。第==二句==話。第三句話。")
            // A locked note is left alone.
            view.isEditable = false
            handle.toggleMarkup(.highlight, selection: NSRange(location: 0, length: 3))
            XCTAssertEqual(markdown, "第一句話。第==二句==話。第三句話。")
        }
    }

    /// A mark hugs its words: the space at the ends of what was selected
    /// and the line breaks inside it stay unmarked, as they are saved.
    func testAMarkLeavesOutTheSpaceAroundTheWordsSelected() {
        engines { textKit2 in
            open("one two \nthree  four", textKit2: textKit2)
            view.setSelectedRange(NSRange(location: 3, length: 13))
            XCTAssertEqual((view.string as NSString).substring(with: view.selectedRange()), " two \nthree  ")
            step { handle.toggleMarkup(.bold) }
            XCTAssertEqual(markdown, "one **two** \n**three**  four")
            XCTAssertEqual(view.note, NoteText(markdown: markdown), "the view holds the marks as they are saved")
            XCTAssertTrue(handle.markState.isBold)
            // Both paragraphs were one step.
            view.undoManager?.undo()
            XCTAssertEqual(markdown, "one two \nthree  four")
            view.undoManager?.redo()
            step { handle.toggleMarkup(.bold) }
            XCTAssertEqual(markdown, "one two \nthree  four", "pressed again, the mark comes off both")
            // Only space selected: nothing to mark.
            view.setSelectedRange(NSRange(location: 14, length: 2))
            step { handle.toggleMarkup(.highlight) }
            XCTAssertEqual(view.note.marks, NoteMarks())
            // A word inside a marked stretch loses the mark alone.
            open("this **will work** fine.", textKit2: textKit2)
            select("work")
            step { handle.toggleMarkup(.bold) }
            XCTAssertEqual(markdown, "this **will** work fine.")
            XCTAssertFalse(isBoldFace(10), "the bold face goes with the mark")
        }
    }

    /// As in a word processor: with nothing selected the button is for
    /// what is typed next, and it shows that.
    func testWithNothingSelectedTheMarkIsForWhatIsTypedNext() {
        engines { textKit2 in
            open("第一句話。", textKit2: textKit2)
            caret(after: "第一")
            XCTAssertFalse(handle.markState.isBold)
            handle.toggleMarkup(.bold)
            XCTAssertEqual(markdown, "第一句話。", "nothing is marked yet")
            XCTAssertEqual(view.undoManager?.canUndo, false, "and there is nothing to undo")
            XCTAssertTrue(handle.markState.isBold)
            type("新")
            type("字")
            XCTAssertEqual(markdown, "第一**新字**句話。", "TextKit \(textKit2 ? 2 : 1)")
            XCTAssertTrue(isBoldFace(2))
            XCTAssertTrue(handle.markState.isBold, "still inside the bold words")
            handle.toggleMarkup(.bold)
            XCTAssertFalse(handle.markState.isBold)
            type("後")
            XCTAssertEqual(markdown, "第一**新字**後句話。")
            XCTAssertFalse(isBoldFace(4))
            // Both marks at once.
            handle.toggleMarkup(.highlight)
            handle.toggleMarkup(.bold)
            type("重")
            XCTAssertEqual(markdown, "第一**新字**後==**重**==句話。")
            XCTAssertEqual(box.note, view.note)
            // Moving the caret away forgets it.
            handle.toggleMarkup(.highlight)
            caret(at: 0)
            XCTAssertFalse(handle.markState.isHighlighted)
            type("x")
            XCTAssertEqual(markdown, "x第一**新字**後==**重**==句話。")
            // What is typed with 注音 gets the mark too.
            caret(after: "句話")
            handle.toggleMarkup(.highlight)
            compose(["ㄓ", "ㄓㄨ"], commit: "住")
            XCTAssertEqual(markdown, "x第一**新字**後==**重**==句話==住==。", "TextKit \(textKit2 ? 2 : 1)")
        }
    }

    /// The buttons show what the selection carries.
    func testTheMarkButtonsFollowTheSelection() {
        open("plain **bold** ==**both**== ==light==")
        var changes = 0
        handle.onSelectionChange = { changes += 1 }
        func state() -> [Bool] { [handle.markState.isHighlighted, handle.markState.isBold] }
        caret(at: 2)
        XCTAssertEqual(state(), [false, false])
        XCTAssertGreaterThan(changes, 0, "moving the caret is reported")
        caret(after: "bol")
        XCTAssertEqual(state(), [false, true])
        select("both")
        XCTAssertEqual(state(), [true, true])
        select("both light")
        XCTAssertEqual(state(), [false, false], "the space between two marked words is not marked")
        select("bold both")
        XCTAssertEqual(state(), [false, false])
        select("light")
        XCTAssertEqual(state(), [true, false])
        let before = changes
        step { handle.toggleMarkup(.highlight) }
        XCTAssertEqual(state(), [false, false])
        XCTAssertGreaterThan(changes, before, "a mark that changed under the selection is reported")
        let undone = changes
        view.undoManager?.undo()
        XCTAssertEqual(state(), [true, false])
        XCTAssertGreaterThan(changes, undone, "and so is one that was undone")
    }

    func testWhatIsTypedRightAfterMarkingJoinsTheMark() {
        engines { textKit2 in
            open("第一句話。第二句話。", textKit2: textKit2)
            select("第二句話。")
            step { handle.toggleMarkup(.bold) }
            caret(after: "第二")
            type("新")
            XCTAssertEqual(markdown, "第一句話。**第二新句話。**")
            XCTAssertTrue(isBoldFace(7))
            // And after the mark is taken off again, plain.
            select("第二新句話。")
            step { handle.toggleMarkup(.bold) }
            caret(after: "新")
            type("字")
            XCTAssertEqual(markdown, "第一句話。第二新字句話。")
            XCTAssertFalse(isBoldFace(8))
        }
    }

    /// What the app does itself (a mark, a replacement, a clean-up) is its
    /// own step for ⌘Z, between the typing before it and after it. (That a
    /// run of typing in the running app does not swallow such a step is
    /// checked there, with key events: the run loop is part of it.)
    func testTypingAndTheAppsOwnEditsAreUndoneInOrder() {
        engines { textKit2 in
            open("一個分配，兩個分配。", textKit2: textKit2)
            caret(at: 0)
            type("x")
            let matches = handle.matches(of: "分配", matchCase: false)
            step { XCTAssertTrue(handle.replaceAll(matches, with: "分布")) }
            type("y")
            step { XCTAssertTrue(handle.replace(NSRange(location: 0, length: 1), with: "Z")) }
            XCTAssertEqual(view.selectedRange(), NSRange(location: 2, length: 0), "a replacement elsewhere leaves the caret")
            type("w")
            step { handle.apply { $0.replacingOccurrences(of: "，", with: ", ") } }
            XCTAssertEqual(view.selectedRange(), NSRange(location: 3, length: 0), "a clean-up leaves the caret where it was")
            type("v")
            view.setSelectedRange(NSRange(location: 0, length: (view.string as NSString).length))
            step { handle.toggleMarkup(.bold) }
            caret(at: 4)
            type("u")
            let steps = ["**Zywvu一個分布, 兩個分布。**", "**Zywv一個分布, 兩個分布。**", "Zywv一個分布, 兩個分布。", "Zyw一個分布, 兩個分布。", "Zyw一個分布，兩個分布。",
                         "Zy一個分布，兩個分布。", "xy一個分布，兩個分布。", "x一個分布，兩個分布。", "x一個分配，兩個分配。", "一個分配，兩個分配。"]
            XCTAssertEqual(markdown, steps[0])
            for expected in steps.dropFirst() {
                view.undoManager?.undo()
                XCTAssertEqual(markdown, expected, "TextKit \(textKit2 ? 2 : 1)")
            }
            XCTAssertEqual(view.undoManager?.canUndo, false)
        }
    }

    /// The note read from the view has the view's text, unit for unit, also
    /// with emoji, composed characters and half a surrogate pair in it.
    func testTheNoteReadFromTheViewHasItsTextUnitForUnit() {
        let half = String(utf16CodeUnits: [0xD83D], count: 1)
        for text in ["", "abc", "統計學 statistics", "一👍🏽二 e\u{301} 가 👨‍👩‍👧", "前" + half + "後", half] {
            let storage = NSTextStorage(string: text)
            let words = String.native(storage.mutableString)
            XCTAssertEqual(words.utf16.count, storage.length, text)
            XCTAssertNotNil(words.utf8.withContiguousStorageIfAvailable { _ in true }, "a Swift string of its own")
            XCTAssertNotNil(NoteText(storage.string).text.utf8.withContiguousStorageIfAvailable { _ in true })
            XCTAssertNotNil(NoteText(markdown: "==" + text + "==").text.utf8.withContiguousStorageIfAvailable { _ in true })
            if !text.contains(half) {
                XCTAssertEqual(Array(words.utf16), Array(text.utf16), text)
                XCTAssertEqual(words, text)
            } else {
                XCTAssertEqual(Array(words.utf16), Array(text.utf16).map { $0 == 0xD83D ? 0xFFFD : $0 }, "half a pair is repaired in place")
            }
        }
        open("==第一句話。==第二句話👍🏽。")
        caret(after: "第二")
        type("字")
        XCTAssertEqual(view.note.text, "第一句話。第二字句話👍🏽。")
        XCTAssertEqual(markdown, "==第一句話。==第二字句話👍🏽。")
    }

    func testTypingThenUndoing() {
        engines { textKit2 in
            open("this **will** work", textKit2: textKit2)
            caret(after: "will")
            step { view.insertText(" not", replacementRange: view.selectedRange()) }
            XCTAssertEqual(markdown, "this **will not** work")
            XCTAssertEqual(view.selectedRange(), NSRange(location: 13, length: 0))
            view.undoManager?.undo()
            XCTAssertEqual(markdown, "this **will** work")
            // The caret goes back to where the typing began, as in any editor.
            XCTAssertEqual(view.selectedRange(), NSRange(location: 9, length: 0), "TextKit \(textKit2 ? 2 : 1): after undoing the typing")
            view.undoManager?.redo()
            XCTAssertEqual(markdown, "this **will not** work")
            XCTAssertEqual(view.selectedRange(), NSRange(location: 13, length: 0), "TextKit \(textKit2 ? 2 : 1): after typing it again")
        }
    }

    func testChangingTheFontKeepsTheMarks() {
        engines { textKit2 in
            open("this **will** work, ==all 都==.", textKit2: textKit2)
            let before = view.note
            let serif = NSFont.systemFont(ofSize: 20)
            coordinator.styler.configure(font: serif, lineHeight: 1.65, paragraphSpacing: 1)
            view.restyle()
            XCTAssertEqual(view.note, before)
            XCTAssertEqual(font(at: 0)?.pointSize, 20)
            XCTAssertTrue(isBoldFace(5))
            XCTAssertEqual(font(at: 5)?.pointSize, 20)
            XCTAssertFalse(isBoldFace(10))
            XCTAssertEqual(box.changes, 0, "not an edit")
            caret(after: "wi")
            type("X")
            XCTAssertEqual(font(at: 7)?.pointSize, 20)
            XCTAssertTrue(isBoldFace(7))
        }
    }

    // MARK: The clipboard

    func testPasteBringsWordsOnlyAndCopyGivesWordsOnly() throws {
        engines { textKit2 in
            open("第一句。==第二句很重要。==第三句。", textKit2: textKit2)
            // Never the general pasteboard: that is the user's.
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("litescribe-tests-\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            let rich = NSAttributedString(string: "RED", attributes: [.font: NSFont(name: "Helvetica", size: 30) as Any, .foregroundColor: NSColor.red])
            pasteboard.declareTypes([.rtf, .string], owner: nil)
            pasteboard.setData(rich.rtf(from: NSRange(location: 0, length: 3), documentAttributes: [:]), forType: .rtf)
            pasteboard.setString("RED", forType: .string)
            caret(after: "第二句")
            let type = view.preferredPasteboardType(from: pasteboard.types ?? [], restrictedToTypesFrom: nil)
            XCTAssertEqual(type, .string, "the plain words are taken, not the rich text beside them")
            step { XCTAssertTrue(view.readSelection(from: pasteboard, type: .string)) }
            XCTAssertEqual(markdown, "第一句。==第二句RED很重要。==第三句。", "pasted words take the look of the place they land in")
            let pasted = (view.string as NSString).range(of: "RED").location
            XCTAssertEqual(font(at: pasted)?.fontName, font.fontName)
            XCTAssertEqual(font(at: pasted)?.pointSize, 17)
            XCTAssertEqual(view.textStorage?.attribute(.foregroundColor, at: pasted, effectiveRange: nil) as? NSColor, NoteTextColors.ink)

            // Copy: the words, nothing of this app's fonts and colors.
            pasteboard.clearContents()
            select("第二句RED很重要。")
            XCTAssertTrue(view.writeSelection(to: pasteboard, types: view.writablePasteboardTypes))
            XCTAssertEqual(pasteboard.string(forType: .string), "第二句RED很重要。")
            XCTAssertNil(pasteboard.data(forType: .rtf))
            XCTAssertNil(pasteboard.data(forType: .rtfd))
        }
    }

    // MARK: The app's own edits

    func testFindReadsTheWordsAsTheyAreSeen() {
        open("this **will** work, and it will work again")
        let matches = handle.matches(of: "will work", matchCase: false)
        XCTAssertEqual(matches, [NSRange(location: 5, length: 9), NSRange(location: 23, length: 9)])
        // What is selected is what is searched for.
        select("will work")
        XCTAssertEqual((handle.string as NSString).substring(with: handle.selectedRange), "will work")
    }

    func testReplacingAFindMatchKeepsTheMarkOfWhatItReplaces() {
        engines { textKit2 in
            open("==整句有分配兩個字。==這句也有分配。**分配**", textKit2: textKit2)
            let matches = handle.matches(of: "分配", matchCase: false)
            XCTAssertEqual(matches.count, 3)
            step { XCTAssertTrue(handle.replace(matches[0], with: "distribution")) }
            XCTAssertEqual(markdown, "==整句有distribution兩個字。==這句也有分配。**分配**")
            let replaced = (view.string as NSString).range(of: "distribution").location
            XCTAssertEqual(font(at: replaced)?.fontName, font.fontName, "Latin put in after Chinese is in the note's font")
            view.undoManager?.undo()
            XCTAssertEqual(markdown, "==整句有分配兩個字。==這句也有分配。**分配**")
            // All of them: one step.
            step { XCTAssertTrue(handle.replaceAll(matches, with: "分布")) }
            XCTAssertEqual(markdown, "==整句有分布兩個字。==這句也有分布。**分布**")
            XCTAssertEqual(box.note, view.note)
            view.undoManager?.undo()
            XCTAssertEqual(markdown, "==整句有分配兩個字。==這句也有分配。**分配**")
            XCTAssertEqual(view.undoManager?.canUndo, false)
            // Not in a note that is locked.
            view.isEditable = false
            XCTAssertFalse(handle.replace(matches[0], with: "x"))
            XCTAssertFalse(handle.replaceAll(matches, with: "x"))
            XCTAssertEqual(markdown, "==整句有分配兩個字。==這句也有分配。**分配**")
        }
    }

    /// The editor and the note agree on what a replaced part looks like, so
    /// what is saved is what is on screen.
    func testAPartTranscribedAgainKeepsTheHighlightOfItsSentence() {
        let cases: [(note: String, old: String, new: String, expected: String)] = [
            ("前面。==整句都標了。==後面。", "整句都標了。", "重新轉錄的句子。", "前面。==重新轉錄的句子。==後面。"),
            ("前面。==整句都標了。==後面。", "前面。", "新的開頭。", "新的開頭。==整句都標了。==後面。"),
            ("前面。==一。二。==後面。", "一。二。", "一和二。", "前面。==一和二。==後面。"),
            ("==**又粗又亮。**==後面。", "又粗又亮。", "又粗又亮的句子。", "==**又粗又亮的句子。**==後面。"),
            ("this **will** work. Next.", "this will work.", "This would work.", "This would work. Next."),
            ("前面。==標了。==沒標。", "標了。沒標。", "兩句一起。", "前面。兩句一起。"),
        ]
        engines { textKit2 in
            for item in cases {
                open(item.note, textKit2: textKit2)
                let before = view.note
                let range = (view.string as NSString).range(of: item.old)
                view.isEditable = false
                step { XCTAssertTrue(handle.replaceWhileLocked(range, with: item.new, actionName: "Transcribe Again")) }
                XCTAssertFalse(view.isEditable, "the lock is left as it was")
                XCTAssertEqual(markdown, item.expected)
                XCTAssertEqual(before.replacing(range, with: item.new).markdown, item.expected, "the note without an editor on screen does the same")
                XCTAssertEqual(box.note, view.note)
                // The lock comes off when the part is done; then ⌘Z.
                view.isEditable = true
                view.undoManager?.undo()
                XCTAssertEqual(view.note, before, "one step for ⌘Z")
                XCTAssertEqual(box.note, before)
            }
        }
    }

    func testACleanUpIsOneUndoStepAndKeepsTheMarks() {
        engines { textKit2 in
            open("這是**bold**字，==重點english==。", textKit2: textKit2)
            let before = view.note
            caret(at: 3)
            step {
                handle.apply { $0.replacingOccurrences(of: "是b", with: "是 b").replacingOccurrences(of: "d字", with: "d 字")
                    .replacingOccurrences(of: "點e", with: "點 e") }
            }
            XCTAssertEqual(markdown, "這是 **bold** 字，==重點 english==。")
            XCTAssertEqual(box.note, view.note)
            XCTAssertTrue(isBoldFace(3))
            XCTAssertFalse(isBoldFace(1))
            view.undoManager?.undo()
            XCTAssertEqual(view.note, before)
            // A clean-up that changes nothing is not an edit.
            let changes = box.changes
            handle.apply { $0 }
            XCTAssertEqual(box.changes, changes)
            XCTAssertEqual(view.undoManager?.canUndo, false)
        }
    }

    func testTheSystemMenuOffersNoFontsOrColors() throws {
        open("this **will** work")
        select("will")
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: NSPoint(x: 10, y: 290), modifierFlags: [], timestamp: 0,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(view.menu(for: event))
        func actions(_ menu: NSMenu) -> [Selector] {
            menu.items.flatMap { item in [item.action].compactMap { $0 } + (item.submenu.map(actions) ?? []) }
        }
        let offered = Set(actions(menu).map { NSStringFromSelector($0) })
        for action in ["orderFrontFontPanel:", "addFontTrait:", "underline:", "orderFrontColorPanel:", "orderFrontStylesPanel:", "toggleRuler:"] {
            XCTAssertFalse(offered.contains(action), "the menu offers \(action): \(menu.items.map(\.title))")
        }
    }
}
