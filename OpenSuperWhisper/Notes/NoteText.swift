import Foundation

/// Where a note is highlighted and where it is bold: ranges of its words
/// (UTF-16), in order, never empty and never touching each other.
struct NoteMarks: Equatable {
    private(set) var highlight: [NSRange] = []
    private(set) var bold: [NSRange] = []

    init() {}

    init(highlight: [NSRange] = [], bold: [NSRange] = []) {
        self.highlight = Self.tidied(highlight)
        self.bold = Self.tidied(bold)
    }

    var isEmpty: Bool { highlight.isEmpty && bold.isEmpty }

    subscript(kind: NoteMarkup.Kind) -> [NSRange] {
        get { kind == .highlight ? highlight : bold }
        set {
            if kind == .highlight { highlight = Self.tidied(newValue) } else { bold = Self.tidied(newValue) }
        }
    }

    /// In order, with ranges that overlap or touch joined into one.
    static func tidied(_ ranges: [NSRange]) -> [NSRange] {
        var out: [NSRange] = []
        for range in ranges.filter({ $0.length > 0 && $0.location >= 0 }).sorted(by: { $0.location < $1.location }) {
            if let last = out.last, range.location <= NSMaxRange(last) {
                out[out.count - 1].length = max(NSMaxRange(last), NSMaxRange(range)) - last.location
            } else {
                out.append(range)
            }
        }
        return out
    }
}

/// A note as it is edited: its words, and where they are highlighted or
/// bold. The words never hold `==` or `**`; those exist only in the saved
/// Markdown (`init(markdown:)`, `markdown`). Every place in a note (the
/// caret, a find match, a sentence, an audio position) is an offset in
/// `text`.
struct NoteText: Equatable {
    /// (Always a Swift string of its own, see `String.native`: the page
    /// compares notes on every key.)
    var text: String { didSet { text = text.native } }
    var marks: NoteMarks

    init(_ text: String = "", marks: NoteMarks = NoteMarks()) {
        self.text = text.native
        self.marks = marks
    }

    var length: Int { (text as NSString).length }

    // MARK: Markdown

    /// Reads a saved note: `==highlighted==`, `**bold**`, and `\=`, `\*`,
    /// `\\` for those characters themselves.
    init(markdown: String) {
        guard NoteMarkup.mayHoldMarkup(markdown) else {
            self.init(markdown)
            return
        }
        let units = Array(markdown.utf16)
        let reading = NoteMarkup.read(units)
        guard !reading.isEmpty else {
            self.init(markdown)
            return
        }
        self.init(NoteMarkup.marked(units, reading))
    }

    /// The note as it is saved. A mark hugs its words and stays inside one
    /// paragraph, and a `=`, `*` or `\` of the text that could be taken for
    /// part of a marker gets a backslash, so what is written here is read
    /// back as the same words and the same marks.
    var markdown: String {
        marks.isEmpty && !NoteMarkup.mayHoldMarkup(text) ? text : NoteMarkup.written(marked)
    }

    /// The note with its marks where saving leaves them: on words only, off
    /// the space at their ends and off the line breaks.
    var settled: NoteText {
        guard !marks.isEmpty else { return self }
        var marked = marked
        marked.highlight = NoteMarkup.hugging(marked.highlight, over: marked.units)
        marked.bold = NoteMarkup.hugging(marked.bold, over: marked.units)
        return NoteText(marked)
    }

    init(_ marked: NoteMarkup.Marked) {
        self.init(marked.string, marks: NoteMarks(highlight: Self.ranges(of: marked.highlight), bold: Self.ranges(of: marked.bold)))
    }

    /// The words one by one, each with whether it is highlighted and bold.
    var marked: NoteMarkup.Marked {
        let units = Array(text.utf16)
        func flags(_ ranges: [NSRange]) -> [Bool] {
            var flags = [Bool](repeating: false, count: units.count)
            for range in ranges {
                for index in max(0, range.location)..<max(0, min(units.count, NSMaxRange(range))) { flags[index] = true }
            }
            return flags
        }
        return NoteMarkup.Marked(units: units, highlight: flags(marks.highlight), bold: flags(marks.bold))
    }

    private static func ranges(of flags: [Bool]) -> [NSRange] {
        var ranges: [NSRange] = []
        var index = 0
        while index < flags.count {
            guard flags[index] else {
                index += 1
                continue
            }
            var end = index
            while end < flags.count, flags[end] { end += 1 }
            ranges.append(NSRange(location: index, length: end - index))
            index = end
        }
        return ranges
    }

    // MARK: Reading the marks

    /// True when every word in `range` has the mark. A stretch without
    /// words (a caret, the space between two sentences) has it when it lies
    /// inside a marked stretch.
    func covers(_ kind: NoteMarkup.Kind, _ range: NSRange) -> Bool {
        let source = text as NSString
        guard range.location >= 0, NSMaxRange(range) <= source.length else { return false }
        let ranges = marks[kind]
        guard !ranges.isEmpty else { return false }
        var hasWords = false
        var index = range.location
        var at = 0
        while index < NSMaxRange(range) {
            if NoteMarkup.isSpace(source.character(at: index)) {
                index += 1
                continue
            }
            hasWords = true
            while at < ranges.count, NSMaxRange(ranges[at]) <= index { at += 1 }
            guard at < ranges.count, ranges[at].location <= index else { return false }
            // The rest of this marked stretch is covered: skip to its end.
            index = max(index + 1, min(NSMaxRange(range), NSMaxRange(ranges[at])))
        }
        if hasWords { return true }
        return ranges.contains { $0.location < range.location && NSMaxRange(range) < NSMaxRange($0) }
    }

    /// The marks every word in `range` has.
    func kinds(over range: NSRange) -> Set<NoteMarkup.Kind> {
        Set(NoteMarkup.Kind.allCases.filter { covers($0, range) })
    }

    /// The words of `range` in pieces, each with its marks.
    func runs(in range: NSRange) -> [NoteMarkup.Run] {
        let source = text as NSString
        guard range.length > 0, range.location >= 0, NSMaxRange(range) <= source.length else { return [] }
        var cuts: Set<Int> = [range.location, NSMaxRange(range)]
        for kind in NoteMarkup.Kind.allCases {
            for mark in marks[kind] where mark.location < NSMaxRange(range) && range.location < NSMaxRange(mark) {
                cuts.insert(max(range.location, mark.location))
                cuts.insert(min(NSMaxRange(range), NSMaxRange(mark)))
            }
        }
        let edges = cuts.sorted()
        func isMarked(_ kind: NoteMarkup.Kind, at index: Int) -> Bool {
            marks[kind].contains { $0.location <= index && index < NSMaxRange($0) }
        }
        return zip(edges, edges.dropFirst()).map { from, to in
            NoteMarkup.Run(text: source.substring(with: NSRange(location: from, length: to - from)),
                           isHighlighted: isMarked(.highlight, at: from), isBold: isMarked(.bold, at: from))
        }
    }

    // MARK: Changing the note

    /// A part of the note, with the marks it has.
    func slice(_ range: NSRange) -> NoteText {
        let source = text as NSString
        guard range.location >= 0, NSMaxRange(range) <= source.length else { return NoteText() }
        func inside(_ ranges: [NSRange]) -> [NSRange] {
            ranges.compactMap { mark in
                let from = max(mark.location, range.location)
                let to = min(NSMaxRange(mark), NSMaxRange(range))
                return to > from ? NSRange(location: from - range.location, length: to - from) : nil
            }
        }
        return NoteText(source.substring(with: range), marks: NoteMarks(highlight: inside(marks.highlight), bold: inside(marks.bold)))
    }

    /// Without the space and line breaks around it.
    var trimmed: NoteText {
        let source = text as NSString
        var from = 0
        var to = source.length
        while from < to, NoteMarkup.isSpace(source.character(at: from)) { from += 1 }
        while to > from, NoteMarkup.isSpace(source.character(at: to - 1)) { to -= 1 }
        return from == 0 && to == source.length ? self : slice(NSRange(location: from, length: to - from))
    }

    /// The note with `range` replaced by `piece`, marks and all. The marks
    /// before and after stay on their words.
    func replacing(_ range: NSRange, with piece: NoteText) -> NoteText {
        let source = text as NSString
        guard range.location >= 0, NSMaxRange(range) <= source.length else { return self }
        let delta = piece.length - range.length
        func moved(_ ranges: [NSRange], _ inserted: [NSRange]) -> [NSRange] {
            var out: [NSRange] = []
            for mark in ranges {
                if mark.location < range.location {
                    out.append(NSRange(location: mark.location, length: min(NSMaxRange(mark), range.location) - mark.location))
                }
                if NSMaxRange(mark) > NSMaxRange(range) {
                    let from = max(mark.location, NSMaxRange(range))
                    out.append(NSRange(location: from + delta, length: NSMaxRange(mark) - from))
                }
            }
            return out + inserted.map { NSRange(location: $0.location + range.location, length: $0.length) }
        }
        return NoteText(source.replacingCharacters(in: range, with: piece.text),
                        marks: NoteMarks(highlight: moved(marks.highlight, piece.marks.highlight),
                                         bold: moved(marks.bold, piece.marks.bold)))
    }

    /// The note with `range` replaced by plain words. They are marked the
    /// way everything they replace was: a highlighted sentence that is
    /// corrected, found-and-replaced or transcribed again stays highlighted.
    func replacing(_ range: NSRange, with words: String) -> NoteText {
        replacing(range, with: NoteText(words).marked(kinds(over: range)))
    }

    /// The whole of it marked with `kinds`.
    func marked(_ kinds: Set<NoteMarkup.Kind>) -> NoteText {
        guard !kinds.isEmpty, length > 0 else { return self }
        var copy = self
        let all = NSRange(location: 0, length: length)
        for kind in kinds { copy.marks[kind] = [all] }
        return copy
    }

    /// True when `range` holds something a mark can go on.
    func hasWords(in range: NSRange) -> Bool {
        let source = text as NSString
        guard range.location >= 0, NSMaxRange(range) <= source.length else { return false }
        return (range.location..<NSMaxRange(range)).contains { !NoteMarkup.isSpace(source.character(at: $0)) }
    }

    /// Puts the mark on `range`, or takes it off when all of it is marked
    /// already.
    func toggling(_ kind: NoteMarkup.Kind, over range: NSRange) -> NoteText {
        guard hasWords(in: range) else { return self }
        return setting(kind, !covers(kind, range), over: range)
    }

    func setting(_ kind: NoteMarkup.Kind, _ isOn: Bool, over range: NSRange) -> NoteText {
        guard range.location >= 0, NSMaxRange(range) <= length, range.length > 0 else { return self }
        var copy = self
        if isOn {
            copy.marks[kind] = marks[kind] + [range]
        } else {
            copy.marks[kind] = marks[kind].flatMap { mark -> [NSRange] in
                var parts: [NSRange] = []
                if mark.location < range.location {
                    parts.append(NSRange(location: mark.location, length: min(NSMaxRange(mark), range.location) - mark.location))
                }
                if NSMaxRange(mark) > NSMaxRange(range) {
                    let from = max(mark.location, NSMaxRange(range))
                    parts.append(NSRange(location: from, length: NSMaxRange(mark) - from))
                }
                return parts
            }
        }
        return copy
    }

    /// Runs a clean-up (spacing, paragraph breaks, script conversion) on the
    /// words and keeps the marks on the words they were on.
    func transformed(_ transform: (String) -> String) -> NoteText {
        let after = transform(text)
        guard after != text else { return self }
        guard !marks.isEmpty else { return NoteText(after) }
        return NoteText(NoteMarkup.carrying(marked, to: after))
    }
}

// MARK: - Markdown, word by word

extension NoteMarkup {
    /// The words of a note one by one, each with its marks.
    struct Marked: Equatable {
        var units: [UInt16] = []
        var highlight: [Bool] = []
        var bold: [Bool] = []

        var count: Int { units.count }
        var string: String { String(utf16CodeUnits: units, count: units.count) }
    }

    /// `units` without the markers and the escaping backslashes of `reading`.
    static func marked(_ units: [UInt16], _ reading: Reading) -> Marked {
        var highlight = [Bool](repeating: false, count: units.count)
        var bold = [Bool](repeating: false, count: units.count)
        var isLeftOut = [Bool](repeating: false, count: units.count)
        for span in reading.spans where span.outer.location >= 0 && NSMaxRange(span.outer) <= units.count {
            for index in span.inner.location..<NSMaxRange(span.inner) {
                if span.kind == .highlight { highlight[index] = true } else { bold[index] = true }
            }
            isLeftOut[span.outer.location] = true
            isLeftOut[span.outer.location + 1] = true
            isLeftOut[NSMaxRange(span.inner)] = true
            isLeftOut[NSMaxRange(span.inner) + 1] = true
        }
        for index in reading.escapes where index >= 0 && index < units.count { isLeftOut[index] = true }
        var text = Marked()
        text.units.reserveCapacity(units.count)
        text.highlight.reserveCapacity(units.count)
        text.bold.reserveCapacity(units.count)
        for index in units.indices where !isLeftOut[index] {
            text.units.append(units[index])
            text.highlight.append(highlight[index])
            text.bold.append(bold[index])
        }
        return text
    }

    /// The words with their markers. A mark is written around its words
    /// only (never around the space beside them) and paragraph by
    /// paragraph; bold goes inside highlight: `==**words**==`. Where a `=`,
    /// `*` or `\` of the text itself could be read as part of a marker it
    /// gets a backslash (`x ==\= 5==`); everywhere else the text is written
    /// as it is.
    static func written(_ text: Marked) -> String {
        let count = text.count
        let units = text.units
        let highlight = hugging(text.highlight, over: units)
        let bold = hugging(text.bold, over: units)
        /// A marker is written in front of the character at `index`.
        func turns(at index: Int) -> Bool {
            let wasHighlighted = index > 0 && highlight[index - 1]
            let wasBold = index > 0 && bold[index - 1]
            let isHighlighted = index < count && highlight[index]
            let isBold = index < count && bold[index]
            return wasHighlighted != isHighlighted || wasBold != isBold
        }
        // The `=` and `*` of the text that need a backslash: a run of them
        // that a marker touches, and a run that looks like a marker itself
        // (two or four, right against a word).
        var isEscaped = [Bool](repeating: false, count: count)
        var start = 0
        while start < count {
            let unit = units[start]
            guard unit == 0x3D || unit == 0x2A else {
                start += 1
                continue
            }
            var end = start
            while end < count, units[end] == unit { end += 1 }
            let length = end - start
            let isAgainstWord = (start > 0 && !isSpace(units[start - 1])) || (end < count && !isSpace(units[end]))
            if (start...end).contains(where: turns) || ((length == 2 || length == 4) && isAgainstWord) {
                for index in start..<end { isEscaped[index] = true }
            }
            start = end
        }
        var out: [UInt16] = []
        out.reserveCapacity(count + 16)
        for index in 0...count {
            let wasHighlighted = index > 0 && highlight[index - 1]
            let wasBold = index > 0 && bold[index - 1]
            let isHighlighted = index < count && highlight[index]
            let isBold = index < count && bold[index]
            if wasBold, !isBold { out.append(contentsOf: [0x2A, 0x2A]) }
            if wasHighlighted, !isHighlighted { out.append(contentsOf: [0x3D, 0x3D]) }
            if isHighlighted, !wasHighlighted { out.append(contentsOf: [0x3D, 0x3D]) }
            if isBold, !wasBold { out.append(contentsOf: [0x2A, 0x2A]) }
            guard index < count else { break }
            let unit = units[index]
            if unit == 0x5C {
                // A backslash in front of what a backslash escapes, or of a marker.
                if (index + 1 < count && isEscapable(units[index + 1])) || turns(at: index + 1) { out.append(0x5C) }
            } else if isEscaped[index] {
                out.append(0x5C)
            }
            out.append(unit)
        }
        return String(utf16CodeUnits: out, count: out.count).native
    }

    /// A mark as it can be written: off the line breaks, and off the space
    /// at both ends of each stretch.
    static func hugging(_ flags: [Bool], over units: [UInt16]) -> [Bool] {
        var flags = flags
        for index in flags.indices where units[index] == 0x0A || units[index] == 0x0D { flags[index] = false }
        var index = 0
        while index < flags.count {
            guard flags[index] else {
                index += 1
                continue
            }
            var end = index
            while end < flags.count, flags[end] { end += 1 }
            var first = index
            var last = end
            while first < last, isSpace(units[first]) {
                flags[first] = false
                first += 1
            }
            while last > first, isSpace(units[last - 1]) {
                flags[last - 1] = false
                last -= 1
            }
            index = end
        }
        return flags
    }

    /// `old`'s marks on the words of `after`, a cleaned-up version of the
    /// same text.
    static func carrying(_ old: Marked, to after: String) -> Marked {
        var new = Marked(units: Array(after.utf16))
        new.highlight = [Bool](repeating: false, count: new.count)
        new.bold = [Bool](repeating: false, count: new.count)
        func carry(_ index: Int, to target: Int) {
            new.highlight[target] = old.highlight[index]
            new.bold[target] = old.bold[index]
        }
        if new.count == old.count {
            // Character for character (Traditional ↔ Simplified).
            for index in 0..<old.count { carry(index, to: index) }
            return new
        }
        // Clean-ups add and remove space and swap a character here and there.
        // Walk both texts from the front, then from the back; whatever is left
        // in the middle was rewritten and keeps no mark.
        var i = 0
        var j = 0
        while i < old.count, j < new.count {
            if old.units[i] == new.units[j] {
                carry(i, to: j)
                i += 1
                j += 1
            } else if isSpace(new.units[j]) {
                // New space between two words of one mark stays in the mark.
                if j > 0 {
                    if new.highlight[j - 1], old.highlight[i] { new.highlight[j] = true }
                    if new.bold[j - 1], old.bold[i] { new.bold[j] = true }
                }
                j += 1
            } else if isSpace(old.units[i]) {
                i += 1
            } else if i + 1 < old.count, j + 1 < new.count, old.units[i + 1] == new.units[j + 1] {
                carry(i, to: j)
                i += 1
                j += 1
            } else {
                break
            }
        }
        var k = old.count
        var l = new.count
        while k > i, l > j {
            if old.units[k - 1] == new.units[l - 1] {
                carry(k - 1, to: l - 1)
                k -= 1
                l -= 1
            } else if isSpace(new.units[l - 1]) {
                l -= 1
            } else if isSpace(old.units[k - 1]) {
                k -= 1
            } else {
                break
            }
        }
        return new
    }
}

extension String {
    /// This text as a Swift string of its own (UTF-8, in one piece), not a
    /// window onto an NSString, which is what AppKit hands over. Two Swift
    /// strings are compared byte by byte (3 µs for 100,000 characters); with
    /// a window onto an NSString it goes a character at a time (1 ms and
    /// more). Foundation writes the bytes in one pass (0.25 ms).
    var native: String {
        if utf8.withContiguousStorageIfAvailable({ _ in true }) != nil { return self }
        return String.native(self as NSString)
    }

    static func native(_ source: NSString) -> String {
        let all = NSRange(location: 0, length: source.length)
        guard all.length > 0 else { return "" }
        let capacity = all.length * 3
        var left = NSRange(location: 0, length: 0)
        let text = String(unsafeUninitializedCapacity: capacity) { buffer in
            var used = 0
            source.getBytes(buffer.baseAddress, maxLength: capacity, usedLength: &used, encoding: String.Encoding.utf8.rawValue,
                            options: [], range: all, remaining: &left)
            return used
        }
        // Half of a surrogate pair cannot be written as UTF-8: Foundation
        // stops there. Swift then repairs it, at the same length.
        guard left.length == 0 else {
            var units = [unichar](repeating: 0, count: all.length)
            source.getCharacters(&units, range: all)
            return String(decoding: units, as: UTF16.self)
        }
        return text
    }
}
