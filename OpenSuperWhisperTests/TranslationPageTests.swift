import AppKit
import SwiftUI
import XCTest
@testable import OpenSuperWhisper

/// The Translation tab holds the note one sentence to a line. The line
/// breaks it adds are the page's, never the note's.
final class SentenceLinesTests: XCTestCase {
    private func lined(_ text: String) -> String {
        SentenceLines.lined(text, breaks: SentenceLines.breaks(in: text)).replacingOccurrences(of: "\n", with: "⏎")
    }

    func testASentenceThatSharesItsParagraphGetsALineOfItsOwn() {
        XCTAssertEqual(lined("第一句。第二句。第三句。"), "第一句。⏎第二句。⏎第三句。")
        // The space after a sentence stays at the end of its line.
        XCTAssertEqual(lined("One. Two? Three!"), "One. ⏎Two? ⏎Three!")
        // Where the note already breaks the line, nothing is added.
        XCTAssertEqual(lined("第一句。\n第二句。\n\n第三句。第四句。"), "第一句。⏎第二句。⏎⏎第三句。⏎第四句。")
        XCTAssertEqual(SentenceLines.breaks(in: "第一句。\n第二句。\n\n第三句。第四句。"), [15])
        XCTAssertEqual(lined("只有一句"), "只有一句")
        XCTAssertEqual(lined(""), "")
        XCTAssertEqual(lined("  前面有空白。後面也有。  "), "  前面有空白。⏎後面也有。  ")
    }

    func testPlacesInTheNoteAndOnThePageAreToldApart() {
        let text = "第一句。第二句。第三句。"
        let map = SentenceLines.Map(noteBreaks: SentenceLines.breaks(in: text))
        XCTAssertEqual(map.pageBreaks, [4, 9])
        // A character keeps its place on its own line.
        XCTAssertEqual(map.pageOffset(0), 0)
        XCTAssertEqual(map.pageOffset(3), 3)
        XCTAssertEqual(map.pageOffset(4), 5, "the first character of the second sentence stands after the break")
        XCTAssertEqual(map.pageOffset(8), 10)
        XCTAssertEqual(map.noteOffset(4), 4, "before the break: the end of the first sentence")
        XCTAssertEqual(map.noteOffset(5), 4, "after the break: the same place in the note")
        XCTAssertEqual(map.noteOffset(14), 12)
        // A stretch begins after a break and ends before one.
        XCTAssertEqual(map.pageRange(NSRange(location: 4, length: 4)), NSRange(location: 5, length: 4))
        XCTAssertEqual(map.pageRange(NSRange(location: 2, length: 4)), NSRange(location: 2, length: 5), "the break inside is part of it")
        XCTAssertEqual(map.pagePieces(NSRange(location: 2, length: 4)), [NSRange(location: 2, length: 2), NSRange(location: 5, length: 2)])
        XCTAssertEqual(map.pagePieces(NSRange(location: 0, length: 12)),
                       [NSRange(location: 0, length: 4), NSRange(location: 5, length: 4), NSRange(location: 10, length: 4)])
        XCTAssertEqual(map.noteRange(NSRange(location: 2, length: 5)), NSRange(location: 2, length: 4))
        XCTAssertEqual(map.noteRange(NSRange(location: 4, length: 1)), NSRange(location: 4, length: 0), "a break alone is nothing of the note")
    }

    func testAnyPlaceComesBackFromThePage() {
        var seed: UInt64 = 0x5EED_1234
        func random(_ below: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(max(1, below)))
        }
        let alphabet = Array("句子。話！？a b.C d\n，、")
        for _ in 0..<600 {
            let text = String((0..<random(60)).map { _ in alphabet[random(alphabet.count)] })
            let breaks = SentenceLines.breaks(in: text)
            let map = SentenceLines.Map(noteBreaks: breaks)
            let page = SentenceLines.lined(text, breaks: breaks) as NSString
            let length = (text as NSString).length
            XCTAssertEqual(page.length, length + breaks.count)
            XCTAssertEqual(SentenceLines.note(page: page, marks: NoteMarks(), map: map).text, text)
            for place in 0...length {
                XCTAssertEqual(map.noteOffset(map.pageOffset(place)), place)
                if place < length {
                    XCTAssertEqual(page.character(at: map.pageOffset(place)), (text as NSString).character(at: place))
                }
            }
            let from = random(length + 1)
            let range = NSRange(location: from, length: random(length - from + 1))
            XCTAssertEqual(map.noteRange(map.pageRange(range)), range)
            let pieces = map.pagePieces(range)
            XCTAssertEqual(pieces.reduce(0) { $0 + $1.length }, range.length, "the pieces hold the stretch's own characters and no break")
            for piece in pieces {
                XCTAssertFalse(map.pageBreaks.contains { $0 >= piece.location && $0 < NSMaxRange(piece) })
            }
        }
    }
}

/// The Translation tab: the note's own editor, a sentence to a line, each
/// translation in the room under its line.
@MainActor
final class TranslationPageTests: XCTestCase {
    private final class Box { var note = NoteText(); var changes = 0 }

    private var window: NSWindow!
    private var view: LSTextView!
    private var handle: TextViewHandle!
    private var coordinator: NoteTextEditor.Coordinator!
    private var box: Box!
    private let font = NSFont.monospacedSystemFont(ofSize: 17, weight: .regular)

    private let pairs = [
        "第一句。": "The first.", "第二句很重要。": "The second matters.", "第三句。": "The third.",
        "One.": "一。", "Two?": "二？", "Already English.": "Already English.",
    ]

    /// A text view set up the way the Translation tab sets one up.
    private func open(_ markdown: String, pairs: [String: String]? = nil) {
        let box = Box()
        self.box = box
        view = LSTextView(usingTextLayoutManager: true)
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 300)
        view.textContainer?.lineFragmentPadding = 0
        view.configureForNotes()
        coordinator = NoteTextEditor.Coordinator(note: Binding(get: { box.note }, set: { box.note = $0; box.changes += 1 }))
        coordinator.styler.configure(font: font, lineHeight: 1.65, paragraphSpacing: 0)
        coordinator.styler.isEnabled = false
        coordinator.styler.translations = SentenceTranslations(language: "en", pairs: pairs ?? self.pairs)
        coordinator.styler.blockWidth = 580
        coordinator.textView = view
        view.delegate = coordinator
        view.styler = coordinator.styler
        view.textStorage?.delegate = coordinator.styler
        view.textLayoutManager?.delegate = coordinator
        view.restyle()
        handle = TextViewHandle()
        handle.bind(view)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.borderless], backing: .buffered, defer: true)
        // Never made first responder: that would reach the input method of
        // whoever is using this Mac while the tests run.
        window.contentView?.addSubview(view)
        let note = NoteText(markdown: markdown)
        box.note = note
        coordinator.lastNote = note
        view.show(note)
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

    private var page: String { view.string.replacingOccurrences(of: "\n", with: "⏎") }
    private var markdown: String { view.note.markdown }
    private func place(of words: String) -> NSRange { (view.string as NSString).range(of: words) }
    private func caret(after words: String) { view.setSelectedRange(NSRange(location: NSMaxRange(place(of: words)), length: 0)) }
    private func caret(before words: String) { view.setSelectedRange(NSRange(location: place(of: words).location, length: 0)) }
    private func step(_ body: () -> Void) {
        view.undoManager?.beginUndoGrouping()
        body()
        view.breakUndoCoalescing()
        view.undoManager?.endUndoGrouping()
    }
    private func type(_ text: String) { step { view.insertText(text, replacementRange: view.selectedRange()) } }
    private func translation(under words: String) -> String? { view.translation(at: place(of: words).location) }
    private func room(under words: String) -> CGFloat {
        (view.textStorage?.attribute(.paragraphStyle, at: place(of: words).location, effectiveRange: nil) as? NSParagraphStyle)?.paragraphSpacing ?? -1
    }

    func testOpeningThePageChangesNothingOfTheNote() {
        let saved = "第一句。==第二句很重要。第三==句。\n\nOne. **Two?** Already English."
        open(saved)
        XCTAssertEqual(page, "第一句。⏎第二句很重要。⏎第三句。⏎⏎One. ⏎Two? ⏎Already English.")
        XCTAssertEqual(view.note, NoteText(markdown: saved))
        XCTAssertEqual(markdown, saved)
        XCTAssertEqual(box.changes, 0, "showing a note is not an edit")
        XCTAssertEqual(view.undoManager?.canUndo, false)
        XCTAssertEqual(handle.string, "第一句。第二句很重要。第三句。\n\nOne. Two? Already English.", "what is searched is the note")
        // The break inside the highlighted stretch is not highlighted itself.
        let storage = view.textStorage!
        let first = place(of: "第二句很重要。")
        XCTAssertNotNil(storage.attribute(.noteHighlight, at: first.location, effectiveRange: nil))
        XCTAssertNil(storage.attribute(.noteHighlight, at: NSMaxRange(first), effectiveRange: nil))
        XCTAssertNotNil(storage.attribute(.noteBreak, at: NSMaxRange(first), effectiveRange: nil))
        XCTAssertNotNil(storage.attribute(.noteHighlight, at: NSMaxRange(first) + 1, effectiveRange: nil))
    }

    func testAnyNoteComesBackFromThePageAsItWas() {
        var seed: UInt64 = 0xC0FFEE
        func random(_ below: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(max(1, below)))
        }
        let alphabet = Array("句子。話！？a b.C d\n，、")
        open("")
        for round in 0..<250 {
            let text = String((0..<random(50)).map { _ in alphabet[random(alphabet.count)] })
            let length = (text as NSString).length
            func ranges() -> [NSRange] {
                (0..<random(3)).map { _ in
                    let from = random(length + 1)
                    return NSRange(location: from, length: random(length - from + 1))
                }
            }
            // (As a note is after it was saved: marks on words, inside one paragraph.)
            let note = NoteText(text, marks: NoteMarks(highlight: ranges(), bold: ranges())).settled
            view.show(note)
            XCTAssertEqual(view.note, note, "round \(round): \(note.markdown.debugDescription) came back as \(view.note.markdown.debugDescription)")
            XCTAssertEqual(view.note.markdown, note.markdown)
        }
    }

    func testEveryLineHasItsTranslationUnderIt() {
        open("第一句。第二句很重要。沒有翻譯的一句。\n\nOne. Already English.")
        XCTAssertEqual(translation(under: "第一句。"), "The first.")
        XCTAssertEqual(translation(under: "第二句很重要。"), "The second matters.")
        XCTAssertNil(translation(under: "沒有翻譯的一句。"))
        XCTAssertEqual(translation(under: "One."), "一。")
        XCTAssertNil(translation(under: "Already English."), "nothing to show when it already is in that language")
        // A line with a translation leaves room for it; the others only a gap.
        let block = TranslationBlock("The first.")
        let height = coordinator.styler.height(of: block)
        XCTAssertEqual(height, 28 + 2 * TranslationBlock.padding.height, "one line of words and the padding around them")
        XCTAssertEqual(room(under: "第一句。"), TranslationBlock.gapAbove + height + TranslationBlock.gapBelow)
        XCTAssertEqual(room(under: "沒有翻譯的一句。"), 0, "a blank line follows")
        XCTAssertEqual(room(under: "Already English."), 0, "the last line")
        XCTAssertEqual(room(under: "One."), TranslationBlock.gapAbove + height + TranslationBlock.gapBelow)
    }

    func testSelectingAcrossLinesMarksTheWordsOfBoth() {
        open("第一句。第二句很重要。第三句。")
        let from = place(of: "一句。").location
        view.setSelectedRange(NSRange(location: from, length: NSMaxRange(place(of: "第二句")) - from))
        XCTAssertEqual((view.string as NSString).substring(with: view.selectedRange()), "一句。\n第二句")
        XCTAssertEqual(handle.selectedRange, NSRange(location: 1, length: 6), "in the note there is no break between them")
        step { handle.toggleMarkup(.highlight) }
        XCTAssertEqual(markdown, "第==一句。第二句==很重要。第三句。")
        XCTAssertEqual(box.note.markdown, markdown)
        XCTAssertTrue(handle.markState.isHighlighted)
        XCTAssertNil(view.textStorage?.attribute(.noteHighlight, at: place(of: "\n").location, effectiveRange: nil))
        // Again: off, in one step for ⌘Z each time.
        step { handle.toggleMarkup(.highlight) }
        XCTAssertEqual(markdown, "第一句。第二句很重要。第三句。")
        view.undoManager?.undo()
        XCTAssertEqual(markdown, "第==一句。第二句==很重要。第三句。")
        // A place of the note given by the page's menu or the find bar.
        step { handle.toggleMarkup(.bold, selection: NSRange(location: 4, length: 3)) }
        XCTAssertEqual(markdown, "第==一句。**第二句**==很重要。第三句。")
    }

    func testTypingKeepsTheLinesTranslationUntilANewOneComes() {
        open("第一句。第二句很重要。第三句。")
        let room = room(under: "第二句很重要。")
        caret(after: "第二句")
        type("真的")
        XCTAssertEqual(page, "第一句。⏎第二句真的很重要。⏎第三句。")
        XCTAssertEqual(box.note.text, "第一句。第二句真的很重要。第三句。", "the note has what was typed, and none of the page's breaks")
        XCTAssertEqual(view.selectedRange().location, NSMaxRange(place(of: "真的")), "the caret stays where the typing is")
        XCTAssertEqual(translation(under: "第二句真的"), "The second matters.", "the old translation stays until there is a new one")
        XCTAssertEqual(self.room(under: "第二句真的"), room, "and the lines below stay where they are")

        // The new translation arrives: not an edit.
        let selection = view.selectedRange()
        var newer = pairs
        newer["第二句真的很重要。"] = "The second really matters."
        view.show(translations: SentenceTranslations(language: "en", pairs: newer))
        XCTAssertEqual(translation(under: "第二句真的"), "The second really matters.")
        XCTAssertEqual(view.selectedRange(), selection)
        XCTAssertEqual(box.note.text, "第一句。第二句真的很重要。第三句。")
        XCTAssertEqual(view.undoManager?.canUndo, true)
        view.undoManager?.undo()
        XCTAssertEqual(page, "第一句。⏎第二句很重要。⏎第三句。")
        XCTAssertEqual(box.note.text, "第一句。第二句很重要。第三句。")
    }

    func testReturnCutsALineInTwoAndUndoPutsItBack() {
        open("第一句。第二句很重要。第三句。")
        caret(after: "第二句")
        step { view.insertNewline(nil) }
        XCTAssertEqual(page, "第一句。⏎第二句⏎很重要。⏎第三句。")
        XCTAssertEqual(box.note.text, "第一句。第二句\n很重要。第三句。", "a Return is a line break of the note, as in the transcript")
        XCTAssertEqual(view.selectedRange(), NSRange(location: place(of: "很重要").location, length: 0))
        XCTAssertNil(translation(under: "第二句"), "neither half is the sentence that was translated")
        XCTAssertNil(translation(under: "很重要。"))
        XCTAssertEqual(translation(under: "第三句。"), "The third.")
        view.undoManager?.undo()
        XCTAssertEqual(page, "第一句。⏎第二句很重要。⏎第三句。")
        XCTAssertEqual(box.note.text, "第一句。第二句很重要。第三句。")
        XCTAssertEqual(view.selectedRange(), NSRange(location: NSMaxRange(place(of: "第二句")), length: 0), "the caret is back where Return was pressed")
        XCTAssertEqual(translation(under: "第二句很重要。"), "The second matters.")
    }

    func testDeletingAtTheStartOfALineJoinsItToTheLineBefore() {
        open("第一句。第二句很重要。第三句。")
        let changes = box.changes
        caret(before: "第二句")
        step { view.deleteBackward(nil) }
        XCTAssertEqual(page, "第一句。第二句很重要。⏎第三句。")
        XCTAssertEqual(view.note.text, "第一句。第二句很重要。第三句。", "the break was the page's: the note is as it was")
        XCTAssertEqual(box.changes, changes)
        XCTAssertEqual(view.selectedRange(), NSRange(location: 4, length: 0))
        XCTAssertEqual(translation(under: "第一句。"), "The first. The second matters.", "the line shows the translations of both its sentences")
        view.undoManager?.undo()
        XCTAssertEqual(page, "第一句。⏎第二句很重要。⏎第三句。")
        XCTAssertEqual(view.selectedRange(), NSRange(location: 5, length: 0), "the caret is at the start of the second line again")
        XCTAssertEqual(translation(under: "第一句。"), "The first.")
        XCTAssertEqual(translation(under: "第二句很重要。"), "The second matters.")
        // Deleting on: the end mark of the first sentence goes, in the note too.
        caret(before: "第二句")
        step { view.deleteBackward(nil) }
        step { view.deleteBackward(nil) }
        XCTAssertEqual(box.note.text, "第一句第二句很重要。第三句。")
    }

    func testALineAsksTheRecordingForItsPlaceInTheNote() {
        // Three sentences of one paragraph: the page puts two breaks in, so
        // the third line begins two places further on the page than in the note.
        open("第一句。  第二句很重要。第三句。")
        XCTAssertEqual(page, "第一句。  ⏎第二句很重要。⏎第三句。")
        XCTAssertEqual(place(of: "第三句").location, 15)
        XCTAssertEqual(view.notePlace(ofLineAt: 0), 0)
        XCTAssertEqual(view.notePlace(ofLineAt: 9), 6)
        // Anywhere in the third line, its end included.
        XCTAssertEqual(view.notePlace(ofLineAt: 15), 13)
        XCTAssertEqual(view.notePlace(ofLineAt: 17), 13)
        XCTAssertEqual(view.notePlace(ofLineAt: 99), 13)
        // The play button beside a line asks for that place, and plays what it was given.
        var asked: [Int] = []
        var played: [TimeInterval] = []
        handle.audioTime = { asked.append($0); return TimeInterval($0) * 10 }
        handle.playAudio = { played.append($0) }
        view.layoutSubtreeIfNeeded()
        view.textLayoutManager?.ensureLayout(for: view.textLayoutManager!.documentRange)
        if let frame = view.textLayoutManager?.textLayoutFragment(for: view.textLayoutManager!.documentRange.endLocation)?.layoutFragmentFrame
            ?? lastFragmentFrame() {
            let origin = view.textContainerOrigin
            view.showPlayButton(at: NSPoint(x: origin.x + 20, y: origin.y + frame.minY + 6))
            XCTAssertEqual(asked, [13])
        } else {
            XCTFail("the page was not laid out")
        }
    }

    private func lastFragmentFrame() -> CGRect? {
        guard let layout = view.textLayoutManager else { return nil }
        var frame: CGRect?
        layout.enumerateTextLayoutFragments(from: layout.documentRange.endLocation, options: [.reverse, .ensuresLayout]) { fragment in
            frame = fragment.layoutFragmentFrame
            return false
        }
        return frame
    }

    func testLeavingTheWindowTakesTheUndoStepsAlong() {
        // The window's undo stack holds steps in this text view. Once the
        // view is gone (the other tab was chosen), ⌘Z must find nothing.
        open("第一句。第二句很重要。第三句。")
        let undo = window.undoManager
        XCTAssertTrue(undo === view.undoManager)
        view.setSelectedRange(place(of: "很重要"))
        step { handle.toggleMarkup(.highlight) }
        caret(after: "第三句")
        type("x")
        XCTAssertEqual(undo?.canUndo, true)
        view.removeFromSuperview()
        XCTAssertEqual(undo?.canUndo, false)
        XCTAssertEqual(undo?.canRedo, false)
        // What was done stays done.
        XCTAssertEqual(markdown, "第一句。第二句==很重要==。第三句x。")
    }

    func testTheHandleSpeaksInPlacesOfTheNote() {
        open("第一句。==第二句很重要。==第三句。")
        XCTAssertEqual(handle.matches(of: "句", matchCase: false), [2, 6, 13].map { NSRange(location: $0, length: 1) })
        handle.reveal(NSRange(location: 4, length: 7), select: true)
        XCTAssertEqual((view.string as NSString).substring(with: view.selectedRange()), "第二句很重要。")
        XCTAssertEqual(handle.selectedRange, NSRange(location: 4, length: 7))
        handle.setHighlights([NSRange(location: 6, length: 1), NSRange(location: 13, length: 1)], current: NSRange(location: 13, length: 1))
        // A find match replaced: it keeps the mark of what it replaces.
        step { XCTAssertTrue(handle.replace(NSRange(location: 6, length: 1), with: "段")) }
        XCTAssertEqual(markdown, "第一句。==第二段很重要。==第三句。")
        XCTAssertEqual(page, "第一句。⏎第二段很重要。⏎第三句。")
        step { XCTAssertTrue(handle.replaceAll(handle.matches(of: "句", matchCase: false), with: "行")) }
        XCTAssertEqual(markdown, "第一行。==第二段很重要。==第三行。")
        view.undoManager?.undo()
        XCTAssertEqual(markdown, "第一句。==第二段很重要。==第三句。")
    }

    func testAPartTheAppPutsInIsLinedLikeTheRest() {
        open("第一句。==第二句很重要。==第三句。")
        // Transcribed again: two sentences where one was.
        step { XCTAssertTrue(handle.replaceWhileLocked(NSRange(location: 4, length: 7), with: "第二句很重要。還有一句。", actionName: "Transcribe Again")) }
        XCTAssertEqual(page, "第一句。⏎第二句很重要。⏎還有一句。⏎第三句。")
        XCTAssertEqual(markdown, "第一句。==第二句很重要。還有一句。==第三句。", "the highlight stays on what replaced the sentence")
        XCTAssertEqual(box.note.markdown, markdown)
        XCTAssertEqual(translation(under: "第二句很重要。"), "The second matters.")
        XCTAssertNil(translation(under: "還有一句。"))
        view.undoManager?.undo()
        XCTAssertEqual(page, "第一句。⏎第二句很重要。⏎第三句。")
        XCTAssertEqual(markdown, "第一句。==第二句很重要。==第三句。")
    }

    func testWhatIsCopiedIsTheNotesWords() {
        open("One. Two? 第三句。")
        XCTAssertEqual(page, "One. ⏎Two? ⏎第三句。")
        // Never the general pasteboard: that is the user's.
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("litescribe-tests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        view.setSelectedRange(NSRange(location: 0, length: (view.string as NSString).length))
        XCTAssertTrue(view.writeSelection(to: pasteboard, types: view.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), "One. Two? 第三句。")
        view.setSelectedRange(place(of: "Two?"))
        XCTAssertTrue(view.writeSelection(to: pasteboard, types: view.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), "Two?")
    }

    func testATranslationWaitsWhileAnInputMethodIsComposing() {
        open("第一句。第二句很重要。")
        caret(after: "第二句")
        view.undoManager?.beginUndoGrouping()
        view.setMarkedText("ㄓㄣ", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.hasMarkedText())
        var newer = pairs
        newer["第二句真很重要。"] = "The second truly matters."
        // (What the page does when translations come while there is marked text.)
        coordinator.translationsToShow = SentenceTranslations(language: "en", pairs: newer)
        XCTAssertEqual(translation(under: "第二句"), "The second matters.")
        view.insertText("真", replacementRange: NSRange(location: NSNotFound, length: 0))
        view.breakUndoCoalescing()
        view.undoManager?.endUndoGrouping()
        XCTAssertFalse(view.hasMarkedText())
        XCTAssertEqual(box.note.text, "第一句。第二句真很重要。")
        XCTAssertEqual(translation(under: "第二句真"), "The second truly matters.", "shown once the character was picked")
        XCTAssertNil(coordinator.translationsToShow)
    }

    func testTheMenuOffersTheLinesTranslation() {
        open("第一句。沒有翻譯的一句。")
        let menu = NSMenu()
        view.addNoteItems(to: menu, at: 1)
        XCTAssertTrue(menu.items.contains { $0.title == String(localized: "Copy Translation") })
        let other = NSMenu()
        view.addNoteItems(to: other, at: place(of: "沒有").location)
        XCTAssertFalse(other.items.contains { $0.title == String(localized: "Copy Translation") })
    }

    func testALineSaysWhetherAllOfItIsTranslated() {
        open("第一句。")
        let styler = coordinator.styler
        XCTAssertEqual(styler.translation(ofLine: "第一句。\n").text, "The first.")
        XCTAssertTrue(styler.translation(ofLine: "第一句。\n").isComplete)
        XCTAssertEqual(styler.translation(ofLine: "One. Two? ").text, "一。二？")
        XCTAssertEqual(styler.translation(ofLine: "第一句。第二句很重要。").text, "The first. The second matters.")
        let partly = styler.translation(ofLine: "第一句。剛打的一句。")
        XCTAssertEqual(partly.text, "The first.")
        XCTAssertFalse(partly.isComplete)
        XCTAssertNil(styler.translation(ofLine: "Already English.").text)
        XCTAssertTrue(styler.translation(ofLine: "Already English.").isComplete)
    }
}
