import Foundation

/// The two marks a note can carry. In the saved Markdown they are written
/// the way Markdown editors write them, `==highlighted==` and `**bold**`;
/// this is what reads them. While a note is open the markers do not exist:
/// see `NoteText`.
enum NoteMarkup {
    enum Kind: CaseIterable {
        case highlight, bold

        var marker: String { self == .highlight ? "==" : "**" }
        fileprivate var unit: UInt16 { self == .highlight ? 0x3D : 0x2A }
    }

    struct Span: Equatable {
        var kind: Kind
        /// With its two markers.
        var outer: NSRange
        /// The marked text itself.
        var inner: NSRange
    }

    /// A stretch of text and how it is marked, markers left out.
    struct Run: Equatable {
        var text: String
        var isHighlighted = false
        var isBold = false
    }

    static func isSpace(_ unit: UInt16) -> Bool {
        unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D || unit == 0x3000
    }

    /// `=`, `*` and `\`: written with a backslash in front where they would
    /// otherwise be read as part of a marker (`x \= 5`), as Markdown does.
    static func isEscapable(_ unit: UInt16) -> Bool {
        unit == 0x3D || unit == 0x2A || unit == 0x5C
    }

    /// False for text that holds nothing to read: no marker, no backslash.
    static func mayHoldMarkup(_ text: String) -> Bool {
        let source = text as NSString
        return source.range(of: "==").location != NSNotFound || source.range(of: "**").location != NSNotFound
            || source.range(of: "\\").location != NSNotFound
    }

    /// Plain words (what the speech model heard, an imported text file, a
    /// note from before marks existed) as a note is saved. A `**`, `==` or
    /// backslash of the words themselves gets a backslash where it would be
    /// read as a marker: "f**k … s**t" is not bold, and reads back as it was.
    static func saved(plain text: String) -> String {
        mayHoldMarkup(text) ? NoteText(text).markdown : text
    }

    /// What a saved note holds besides its words.
    struct Reading {
        /// The marked stretches, ordered by where they begin.
        var spans: [Span] = []
        /// Where a backslash only says that the `=`, `*` or `\` after it is
        /// a character of the text.
        var escapes: [Int] = []

        var isEmpty: Bool { spans.isEmpty && escapes.isEmpty }
    }

    /// The marked stretches, ordered by where they begin. A mark opens and
    /// closes inside one paragraph, hugs its text (`a == b` is arithmetic),
    /// and a marker without a partner is plain text.
    static func spans(in text: String) -> [Span] {
        guard mayHoldMarkup(text) else { return [] }
        return read(Array(text.utf16)).spans
    }

    static func spans(in units: [UInt16]) -> [Span] {
        read(units).spans
    }

    static func read(_ units: [UInt16]) -> Reading {
        var reading = Reading()
        var open: [Kind: Int] = [:]
        var index = 0
        let count = units.count
        while index < count {
            let unit = units[index]
            if unit == 0x0A {
                open.removeAll()
                index += 1
                continue
            }
            if unit == 0x5C, index + 1 < count, isEscapable(units[index + 1]) {
                reading.escapes.append(index)
                index += 2
                continue
            }
            guard let kind = Kind.allCases.first(where: { $0.unit == unit }) else {
                index += 1
                continue
            }
            var end = index
            while end < count, units[end] == unit { end += 1 }
            defer { index = end }
            // Two marked sentences with nothing between them: one mark closes
            // and the next opens ("==一。====二。==").
            if end - index == 4, let start = open[kind], index > start + 2, !isSpace(units[index - 1]),
               end < count, !isSpace(units[end]) {
                reading.spans.append(Span(kind: kind, outer: NSRange(location: start, length: index + 2 - start),
                                          inner: NSRange(location: start + 2, length: index - start - 2)))
                open[kind] = index + 2
                continue
            }
            // "===" under a title or "***" between sections are not marks.
            guard end - index == 2 else { continue }
            if let start = open[kind], index > start + 2, !isSpace(units[index - 1]) {
                reading.spans.append(Span(kind: kind, outer: NSRange(location: start, length: end - start),
                                          inner: NSRange(location: start + 2, length: index - start - 2)))
                open[kind] = nil
            } else if end < count, !isSpace(units[end]) {
                open[kind] = index
            }
        }
        reading.spans.sort { $0.outer.location < $1.outer.location }
        return reading
    }

    /// The text in pieces, each with its marks and without the markers.
    static func runs(of text: String) -> [Run] {
        let note = NoteText(markdown: text)
        return note.runs(in: NSRange(location: 0, length: note.length))
    }

    /// The words alone: no markers, no backslashes that only escape.
    static func stripped(_ text: String) -> String {
        mayHoldMarkup(text) ? NoteText(markdown: text).text : text
    }

    /// The parts of `range` a mark can go on: paragraph by paragraph, and
    /// without the space at the ends of each (a mark hugs its words).
    static func markable(_ range: NSRange, in text: NSString) -> [NSRange] {
        guard range.location >= 0, NSMaxRange(range) <= text.length else { return [] }
        var pieces: [NSRange] = []
        var from = range.location
        let end = NSMaxRange(range)
        while from < end {
            var to = from
            while to < end, text.character(at: to) != 0x0A, text.character(at: to) != 0x0D { to += 1 }
            var first = from
            var last = to
            while first < last, isSpace(text.character(at: first)) { first += 1 }
            while last > first, isSpace(text.character(at: last - 1)) { last -= 1 }
            if last > first { pieces.append(NSRange(location: first, length: last - first)) }
            from = to + 1
        }
        return pieces
    }
}

/// A note cut into sentences: what the translation is shown under, what
/// "Transcribe This Part Again" grows a selection to.
enum NoteSentences {
    struct Sentence: Equatable {
        /// The sentence, without the space around it.
        var range: NSRange
        /// The space, or the paragraph break, before the next sentence.
        var gap: NSRange
        var endsParagraph: Bool
    }

    private static func isSpace(_ unit: UInt16) -> Bool {
        unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D || unit == 0x3000
    }

    /// 。！？!?… and a line break end a sentence; so does a period before a
    /// space, a line break, Chinese or a capital (not the one in "3.14").
    private static func endsSentence(_ units: [UInt16], _ index: Int) -> Bool {
        switch units[index] {
        case 0x3002, 0xFF01, 0xFF1F, 0x21, 0x3F, 0x2026, 0x0A: return true
        case 0x2E:
            guard index + 1 < units.count else { return true }
            let next = units[index + 1]
            return isSpace(next) || next >= 0x2E80 || (next >= 0x41 && next <= 0x5A)
        default: return false
        }
    }

    /// Closing quotes, brackets and marks stay with the sentence they close.
    private static func closes(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x300D, 0x300F, 0x201D, 0x2019, 0xFF09, 0x29, 0x300B, 0x22, 0x27,
             0x3002, 0xFF01, 0xFF1F, 0x21, 0x3F, 0x2026: return true
        default: return false
        }
    }

    static func split(_ text: String) -> [Sentence] {
        let units = Array(text.utf16)
        var sentences: [Sentence] = []
        var index = 0
        while index < units.count {
            while index < units.count, isSpace(units[index]) { index += 1 }
            guard index < units.count else { break }
            let start = index
            var end = start + 1
            while end < units.count, !endsSentence(units, end - 1) { end += 1 }
            while end < units.count, units[end - 1] != 0x0A, closes(units[end]) { end += 1 }
            var gapEnd = end
            while gapEnd < units.count, isSpace(units[gapEnd]) { gapEnd += 1 }
            var last = end
            while last > start, isSpace(units[last - 1]) { last -= 1 }
            sentences.append(Sentence(
                range: NSRange(location: start, length: last - start),
                gap: NSRange(location: last, length: gapEnd - last),
                endsParagraph: units[last..<gapEnd].contains(0x0A)
            ))
            index = gapEnd
        }
        return sentences
    }

    /// The whole sentences a selection (or a caret) touches.
    static func touching(_ selection: NSRange, in text: String) -> NSRange {
        let from = selection.location
        let to = selection.location + max(1, selection.length)
        var first: NSRange?
        var last: NSRange?
        for sentence in split(text) {
            // A caret in the space after a sentence still means that sentence.
            let reach = NSMaxRange(sentence.gap)
            guard sentence.range.location < to, from < max(reach, NSMaxRange(sentence.range) + 1) else { continue }
            if first == nil { first = sentence.range }
            last = sentence.range
            if reach >= to { break }
        }
        guard let first, let last else { return selection }
        return NSRange(location: first.location, length: NSMaxRange(last) - first.location)
    }
}
