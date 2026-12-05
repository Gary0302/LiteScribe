import Foundation

/// The Translation tab shows the note one sentence to a line, so that each
/// translation fits under its sentence. The note is not written that way:
/// the page adds a line break after a sentence that shares its paragraph
/// with the next one, and leaves those breaks out again when it hands the
/// note back. This is about the added breaks: where they go, and how a
/// place in the note and the same place on the page (which is longer by
/// the breaks before it) are told apart.
enum SentenceLines {
    /// Where the page adds a break: places in the note (UTF-16), in order.
    /// A break stands in front of the character at its place, after the
    /// space that follows the sentence before.
    static func breaks(in text: String) -> [Int] {
        NoteSentences.split(text).dropLast().filter { !$0.endsParagraph }.map { NSMaxRange($0.gap) }
    }

    /// The page's text: the note with a line break at each of `breaks`.
    static func lined(_ text: String, breaks: [Int]) -> String {
        guard !breaks.isEmpty else { return text }
        let source = text as NSString
        let out = NSMutableString(capacity: source.length + breaks.count)
        var from = 0
        for place in breaks where place >= from && place <= source.length {
            out.append(source.substring(with: NSRange(location: from, length: place - from)))
            out.append("\n")
            from = place
        }
        out.append(source.substring(from: from))
        return String.native(out)
    }

    /// The note a page holds: its words without the added breaks, and its
    /// marks where those words are in the note.
    static func note(page: NSString, marks: NoteMarks, map: Map) -> NoteText {
        guard !map.pageBreaks.isEmpty else { return NoteText(String.native(page), marks: marks) }
        let out = NSMutableString(capacity: page.length)
        var from = 0
        for place in map.pageBreaks where place >= from && place < page.length {
            out.append(page.substring(with: NSRange(location: from, length: place - from)))
            from = place + 1
        }
        out.append(page.substring(from: min(from, page.length)))
        return NoteText(String.native(out), marks: NoteMarks(highlight: marks.highlight.map(map.noteRange),
                                                             bold: marks.bold.map(map.noteRange)))
    }

    /// Places in the note and places on the page, one from the other.
    struct Map: Equatable {
        /// Where the added breaks are on the page, in order.
        let pageBreaks: [Int]

        init(pageBreaks: [Int] = []) { self.pageBreaks = pageBreaks }

        /// For a note whose breaks (`SentenceLines.breaks`) were just added.
        init(noteBreaks: [Int]) {
            pageBreaks = noteBreaks.enumerated().map { $1 + $0 }
        }

        var isEmpty: Bool { pageBreaks.isEmpty }

        /// How many added breaks stand before `page`.
        private func breaks(before page: Int) -> Int {
            var low = 0
            var high = pageBreaks.count
            while low < high {
                let middle = (low + high) / 2
                if pageBreaks[middle] < page { low = middle + 1 } else { high = middle }
            }
            return low
        }

        /// How many added breaks stand before the note's character at
        /// `note`; with `orAt` false, not the one right in front of it.
        private func breaks(beforeNote note: Int, orAt: Bool) -> Int {
            // (The break numbered n stands at pageBreaks[n] - n in the note.)
            var low = 0
            var high = pageBreaks.count
            while low < high {
                let middle = (low + high) / 2
                let place = pageBreaks[middle] - middle
                if place < note || (orAt && place == note) { low = middle + 1 } else { high = middle }
            }
            return low
        }

        func noteOffset(_ page: Int) -> Int { page - breaks(before: page) }

        /// Where the note's character at `note` is on the page (a caret
        /// there stands at the start of its line).
        func pageOffset(_ note: Int) -> Int { note + breaks(beforeNote: note, orAt: true) }

        func noteRange(_ page: NSRange) -> NSRange {
            let from = noteOffset(page.location)
            return NSRange(location: from, length: noteOffset(NSMaxRange(page)) - from)
        }

        /// The same stretch on the page. It begins after a break and ends
        /// before one, and holds the breaks in between.
        func pageRange(_ note: NSRange) -> NSRange {
            let from = pageOffset(note.location)
            guard note.length > 0 else { return NSRange(location: from, length: 0) }
            let to = NSMaxRange(note) + breaks(beforeNote: NSMaxRange(note), orAt: false)
            return NSRange(location: from, length: max(0, to - from))
        }

        /// The same stretch on the page, cut where an added break stands
        /// inside it (a mark is never on a break).
        func pagePieces(_ note: NSRange) -> [NSRange] {
            let whole = pageRange(note)
            guard whole.length > 0 else { return [] }
            var pieces: [NSRange] = []
            var from = whole.location
            var index = breaks(before: whole.location)
            while index < pageBreaks.count, pageBreaks[index] < NSMaxRange(whole) {
                if pageBreaks[index] > from { pieces.append(NSRange(location: from, length: pageBreaks[index] - from)) }
                from = pageBreaks[index] + 1
                index += 1
            }
            if NSMaxRange(whole) > from { pieces.append(NSRange(location: from, length: NSMaxRange(whole) - from)) }
            return pieces
        }
    }
}
