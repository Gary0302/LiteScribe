import Foundation

/// Where each part of a transcript is in the recording, so a word can be
/// played back (right-click, "Jump Audio to Here") or transcribed again.
///
/// The speech model gives a start and an end for every segment it decodes.
/// The saved transcript is those segments joined and cleaned up (spacing,
/// Traditional Chinese), so the marks are placed in it by counting characters
/// that survive the clean-up: everything except spaces and line breaks.
struct TranscriptTimings: Codable, Equatable {
    struct Mark: Codable, Equatable {
        /// Index of the segment's first character among the text's content
        /// characters (see `TranscriptContent`).
        var position: Int
        /// Seconds from the start of the audio file.
        var start: TimeInterval
        var end: TimeInterval
    }

    /// The transcript the positions refer to, as saved after transcribing.
    var text: String
    var marks: [Mark]

    /// Playback starts this much before the estimated word.
    static let leadIn: TimeInterval = 0.4

    static func make(text: String, segments: [WhisperEngine.TimedSegment]) -> TranscriptTimings? {
        let total = TranscriptContent(text).count
        let counts = segments.map { TranscriptContent(WhisperEngine.cleaned($0.text)).count }
        let decoded = counts.reduce(0, +)
        guard total > 0, decoded > 0 else { return nil }
        // Clean-up rarely changes the number of characters; when it does the
        // marks are spread in proportion.
        let scale = Double(total) / Double(decoded)
        var marks: [Mark] = []
        var before = 0
        for (segment, count) in zip(segments, counts) {
            defer { before += count }
            guard count > 0, segment.end >= segment.start else { continue }
            let position = min(Int((Double(before) * scale).rounded()), total - 1)
            if let last = marks.last, last.position >= position { continue }
            marks.append(Mark(position: position, start: segment.start, end: segment.end))
        }
        return marks.isEmpty ? nil : TranscriptTimings(text: text, marks: marks)
    }

    private func markIndex(at position: Int) -> Int? {
        var low = 0, high = marks.count
        while low < high {
            let middle = (low + high) / 2
            if marks[middle].position <= position { low = middle + 1 } else { high = middle }
        }
        return low > 0 ? low - 1 : (marks.isEmpty ? nil : 0)
    }

    private func nextPosition(after index: Int, total: Int) -> Int {
        index + 1 < marks.count ? marks[index + 1].position : total
    }

    /// The moment in the recording for a place (UTF-16 offset) in `current`,
    /// the transcript as it is now, corrections and highlights included.
    func time(at offset: Int, in current: String) -> TimeInterval? {
        times(at: [offset], in: current)[0]
    }

    /// The same for many places at once (every sentence of the note): the
    /// two texts are compared only once.
    func times(at offsets: [Int], in current: String) -> [TimeInterval?] {
        let alignment = TranscriptAlignment(saved: text, current: current)
        guard alignment.saved.count > 0, alignment.current.count > 0 else { return offsets.map { _ in nil } }
        return offsets.map { offset in
            let position = alignment.savedPosition(forCurrent: alignment.current.position(atOffset: offset))
            guard let index = markIndex(at: position) else { return nil }
            let mark = marks[index]
            let length = max(1, nextPosition(after: index, total: alignment.saved.count) - mark.position)
            let fraction = min(max(Double(position - mark.position) / Double(length), 0), 1)
            let estimate = mark.start + fraction * (mark.end - mark.start)
            return max(mark.start, estimate - Self.leadIn)
        }
    }

    /// The whole segments a selection touches: their time in the recording and
    /// the range (UTF-16) they occupy in `current`. For transcribing a
    /// selection again.
    func span(of range: NSRange, in current: String) -> (time: ClosedRange<TimeInterval>, range: NSRange)? {
        let alignment = TranscriptAlignment(saved: text, current: current)
        guard alignment.saved.count > 0, alignment.current.count > 0, !marks.isEmpty else { return nil }
        let from = alignment.savedPosition(forCurrent: alignment.current.position(atOffset: range.location))
        let lastOffset = max(range.location, range.location + range.length - 1)
        let to = alignment.savedPosition(forCurrent: alignment.current.position(atOffset: lastOffset))
        guard let first = markIndex(at: from), let last = markIndex(at: max(from, to)) else { return nil }
        let startPosition = alignment.currentPosition(forSaved: marks[first].position)
        let endPosition = alignment.currentPosition(forSaved: nextPosition(after: last, total: alignment.saved.count))
        let start = alignment.current.offset(ofPosition: startPosition)
        // Up to the end of the last content character of the last segment.
        let end = endPosition > startPosition
            ? alignment.current.offset(ofPosition: endPosition - 1) + 1
            : start
        guard end > start, marks[last].end > marks[first].start else { return nil }
        return (marks[first].start...marks[last].end, NSRange(location: start, length: end - start))
    }

    /// The timings of one part of this text (UTF-16 range), on its own.
    func slice(_ range: NSRange) -> TranscriptTimings? {
        let content = TranscriptContent(text)
        let from = content.position(atOffset: range.location)
        let to = content.position(atOffset: range.location + range.length)
        guard to > from else { return nil }
        var kept: [Mark] = []
        if let index = markIndex(at: from), marks[index].position < from {
            // The part begins inside a segment: it begins where that segment does.
            kept.append(Mark(position: 0, start: marks[index].start, end: marks[index].end))
        }
        for mark in marks where mark.position >= from && mark.position < to {
            kept.append(Mark(position: mark.position - from, start: mark.start, end: mark.end))
        }
        guard !kept.isEmpty else { return nil }
        return TranscriptTimings(text: (text as NSString).substring(with: range), marks: kept)
    }

    /// The marks after the text in `range` (of `current`) was transcribed
    /// again: `current` with the range replaced becomes the new saved text.
    /// `inserted` holds the timings of the replacement, when it has any.
    func replacing(_ range: NSRange, in current: String, with replacement: String,
                   inserted: TranscriptTimings?) -> TranscriptTimings {
        let alignment = TranscriptAlignment(saved: text, current: current)
        let fromPosition = alignment.current.position(atOffset: range.location)
        let toPosition = alignment.current.position(atOffset: range.location + range.length)
        let insertedCount = TranscriptContent(replacement).count
        var result: [Mark] = []
        for mark in marks {
            let position = alignment.currentPosition(forSaved: mark.position)
            if position < fromPosition {
                result.append(Mark(position: position, start: mark.start, end: mark.end))
            }
        }
        for mark in inserted?.marks ?? [] {
            result.append(Mark(position: fromPosition + mark.position, start: mark.start, end: mark.end))
        }
        for mark in marks {
            let position = alignment.currentPosition(forSaved: mark.position)
            if position >= toPosition {
                result.append(Mark(position: position - (toPosition - fromPosition) + insertedCount, start: mark.start, end: mark.end))
            }
        }
        let updated = (current as NSString).replacingCharacters(in: range, with: replacement)
        return TranscriptTimings(text: updated, marks: result)
    }
}

/// Fits a new transcription of a stretch of the recording into the note.
///
/// A sentence cannot be cut out of the audio exactly, and a clip that begins
/// or ends inside a word makes the speech model invent text. So a little more
/// audio than the sentence is transcribed, and the new text is laid over the
/// old one: what lines up with the neighbours is dropped, what lines up with
/// the sentence, and what is new inside it, is kept.
enum TranscriptStitch {
    /// The part of `new` (UTF-16 range) that belongs where `range` of `old` is.
    static func part(of new: String, replacing range: NSRange, in old: String, context: Int = 80) -> NSRange {
        func normalized(_ unit: UInt16) -> UInt16 { unit >= 0x41 && unit <= 0x5A ? unit + 0x20 : unit }
        let oldUnits = Array(old.utf16)
        let newUnits = Array(new.utf16)
        guard !newUnits.isEmpty else { return NSRange(location: 0, length: 0) }
        let fresh = newUnits.map(normalized)
        let start = max(0, min(range.location, oldUnits.count))
        let end = max(start, min(range.location + range.length, oldUnits.count))

        // Each end is placed on its own, from the text around it: a long
        // selection costs no more than a short one.
        let reach = 200
        let low = max(0, start - context)
        let headOld = oldUnits[low..<min(oldUnits.count, start + reach)].map(normalized)
        let headNew = Array(fresh.prefix(context + reach + 120))
        var from = boundary(at: start - low, old: headOld, new: headNew, oldIsCut: start + reach < oldUnits.count)

        // The end is the same question asked backwards.
        let high = min(oldUnits.count, end + context)
        let tailOld = Array(oldUnits[max(0, end - reach)..<high].map(normalized).reversed())
        let tailNew = Array(fresh.suffix(context + reach + 120).reversed())
        var to = max(from, fresh.count - boundary(at: high - end, old: tailOld, new: tailNew, oldIsCut: end - reach > 0))

        // Never between the two halves of a character outside the basic plane.
        func isTrail(_ index: Int) -> Bool { index > 0 && index < newUnits.count && (0xDC00...0xDFFF).contains(newUnits[index]) }
        if isTrail(from) { from -= 1 }
        if isTrail(to) { to += 1 }
        // The space between two sentences belongs to neither.
        func isSpace(_ unit: UInt16) -> Bool { unit == 0x20 || unit == 0x0A || unit == 0x09 || unit == 0x3000 }
        while from < to, isSpace(newUnits[from]) { from += 1 }
        while to > from, isSpace(newUnits[to - 1]) { to -= 1 }
        return NSRange(location: from, length: to - from)
    }

    /// A sentence that ended with a full stop still does: transcribed with
    /// what follows it, the model writes a comma there.
    static func keepingEndMark(of old: String, in new: String) -> String {
        let terminal: Set<Character> = ["。", "！", "？", ".", "!", "?", "…"]
        let clause: Set<Character> = ["，", ",", "、", "；", ";", "：", ":"]
        guard let oldLast = old.trimmingCharacters(in: .whitespacesAndNewlines).last, terminal.contains(oldLast),
              let newLast = new.last, clause.contains(newLast) else { return new }
        return String(new.dropLast()) + String(oldLast)
    }

    /// Where position `at` of `old` falls in `new`, both read from their
    /// beginning. `old` may begin earlier than `new` does and go on after it;
    /// `new` goes on after `old` only when `old` is a cut piece of the note.
    private static func boundary(at: Int, old: [UInt16], new: [UInt16], oldIsCut: Bool) -> Int {
        // The selection begins where the note does: all of it is new.
        guard at > 0, !old.isEmpty, !new.isEmpty else { return 0 }
        let partner = alignment(old: old, new: new, newMayOutlast: oldIsCut)
        var before = at - 1
        while before >= 0, partner[before] < 0 { before -= 1 }
        var after = at
        while after < old.count, partner[after] < 0 { after += 1 }
        let previous = before >= 0 ? partner[before] + 1 : nil
        let next = after < old.count ? partner[after] : nil
        switch (previous, next) {
        // Nothing lines up at all: the new text is taken whole.
        case (nil, nil): return 0
        // Nothing lines up before: what comes first is the invented
        // beginning of a clipped phrase, or the neighbour heard differently.
        case (nil, let next?): return next
        case (let previous?, nil): return previous
        case (let previous?, let next?):
            // New text between two anchors goes with the old text it replaces.
            let oldBefore = at - 1 - before
            let oldAfter = after - at
            if oldBefore == 0 { return previous }
            if oldAfter == 0 { return next }
            return previous + (next - previous) * oldBefore / (oldBefore + oldAfter)
        }
    }

    /// For every character of `old`, the character of `new` it is (or -1).
    ///
    /// Counting common characters is not enough: "And so" is also found,
    /// letter by letter, scattered over the sentence before it. Gaps cost, so
    /// text that is there in one piece lines up in one piece; and a single
    /// matching character on its own is nobody's anchor.
    static func alignment(old: [UInt16], new: [UInt16], newMayOutlast: Bool = false) -> [Int] {
        let n = old.count, m = new.count
        var partner = [Int](repeating: -1, count: n)
        guard n > 0, m > 0 else { return partner }
        let width = m + 1
        var score = [Int32](repeating: 0, count: (n + 1) * width)
        for j in 1...m { score[j] = Int32(-j) }
        for i in 1...n {
            let row = i * width, above = row - width
            let unit = old[i - 1]
            for j in 1...m {
                let diagonal = score[above + j - 1] + (unit == new[j - 1] ? 2 : -1)
                let gap = max(score[above + j], score[row + j - 1]) - 1
                score[row + j] = max(diagonal, gap)
            }
        }
        // The old text may go on after the new one has ended.
        var i = n, j = m
        var best = score[n * width + m]
        for line in 0..<n where score[line * width + m] > best { best = score[line * width + m]; i = line; j = m }
        if newMayOutlast {
            for column in 0..<m where score[n * width + column] > best { best = score[n * width + column]; i = n; j = column }
        }
        while i > 0, j > 0 {
            let here = score[i * width + j]
            let same = old[i - 1] == new[j - 1]
            if here == score[(i - 1) * width + j - 1] + (same ? 2 : -1) {
                if same { partner[i - 1] = j - 1 }
                i -= 1
                j -= 1
            } else if here == score[(i - 1) * width + j] - 1 {
                i -= 1
            } else {
                j -= 1
            }
        }
        // One matching character between two that do not match is chance.
        var kept = partner
        for index in 0..<n where partner[index] >= 0 {
            let joinsBefore = index > 0 && partner[index - 1] == partner[index] - 1
            let joinsAfter = index + 1 < n && partner[index + 1] == partner[index] + 1
            if !joinsBefore && !joinsAfter { kept[index] = -1 }
        }
        return kept
    }
}

/// The characters of a transcript that carry its words: no spaces or line
/// breaks (the clean-up after transcribing adds and removes those) and no
/// formatting marks (`==highlight==`, `**bold**`).
struct TranscriptContent {
    /// UTF-16 units of the content characters.
    let units: [UInt16]
    /// UTF-16 offset of each content unit in the text.
    let offsets: [Int]
    let length: Int

    var count: Int { units.count }

    init(_ text: String) {
        let utf16 = Array(text.utf16)
        var units: [UInt16] = []
        var offsets: [Int] = []
        units.reserveCapacity(utf16.count)
        offsets.reserveCapacity(utf16.count)
        var index = 0
        while index < utf16.count {
            let unit = utf16[index]
            if Self.isSpace(unit) { index += 1; continue }
            if Self.isMarker(unit) {
                var end = index + 1
                while end < utf16.count, utf16[end] == unit { end += 1 }
                if end - index >= 2 { index = end; continue }
            }
            units.append(unit)
            offsets.append(index)
            index += 1
        }
        self.units = units
        self.offsets = offsets
        length = utf16.count
    }

    private static func isSpace(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0xA0, 0x2028, 0x2029, 0x3000, 0xFEFF: return true
        default: return unit >= 0x2000 && unit <= 0x200B
        }
    }

    /// `=`, `*` and `~`: two or more in a row are a formatting mark.
    private static func isMarker(_ unit: UInt16) -> Bool { unit == 0x3D || unit == 0x2A || unit == 0x7E }

    /// Number of content characters before a UTF-16 offset.
    func position(atOffset offset: Int) -> Int {
        var low = 0, high = offsets.count
        while low < high {
            let middle = (low + high) / 2
            if offsets[middle] < offset { low = middle + 1 } else { high = middle }
        }
        return low
    }

    /// UTF-16 offset of the content character at `position` (the end of the
    /// text for a position past the last one).
    func offset(ofPosition position: Int) -> Int {
        position < offsets.count ? offsets[max(0, position)] : length
    }
}

/// Finds a place of the edited transcript in the saved one and back. What is
/// the same at the beginning and at the end matches exactly, which covers a
/// correction anywhere in between; inside the changed part places are spread
/// evenly.
struct TranscriptAlignment {
    let saved: TranscriptContent
    let current: TranscriptContent
    private let prefix: Int
    private let suffix: Int

    init(saved: String, current: String) {
        let a = TranscriptContent(saved)
        let b = TranscriptContent(current)
        let limit = min(a.count, b.count)
        var prefix = 0
        while prefix < limit, a.units[prefix] == b.units[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < limit - prefix, a.units[a.count - 1 - suffix] == b.units[b.count - 1 - suffix] { suffix += 1 }
        self.saved = a
        self.current = b
        self.prefix = prefix
        self.suffix = suffix
    }

    private static func map(_ position: Int, from: Int, to: Int, prefix: Int, suffix: Int) -> Int {
        if position < prefix { return position }
        if position >= from - suffix { return to - (from - position) }
        let fromMiddle = from - prefix - suffix
        let toMiddle = to - prefix - suffix
        guard fromMiddle > 0, toMiddle > 0 else { return prefix }
        return prefix + min(toMiddle - 1, (position - prefix) * toMiddle / fromMiddle)
    }

    func savedPosition(forCurrent position: Int) -> Int {
        Self.map(min(max(0, position), current.count), from: current.count, to: saved.count, prefix: prefix, suffix: suffix)
    }

    func currentPosition(forSaved position: Int) -> Int {
        Self.map(min(max(0, position), saved.count), from: saved.count, to: current.count, prefix: prefix, suffix: suffix)
    }
}
