import AppKit
import SwiftUI

/// Reading text on the note page, modelled on Sindre Sorhus's Plain Text
/// Editor: monospaced 17 pt, 1.65× lines, a blank line's worth of space
/// between paragraphs, one centred column of about 580 pt.
enum NoteTextFont: String, CaseIterable, Identifiable {
    case monospaced, system, serif

    var id: String { rawValue }

    var title: String {
        switch self {
        case .monospaced: return String(localized: "Monospaced")
        case .system: return String(localized: "System")
        case .serif: return String(localized: "Serif")
        }
    }

    /// CJK falls back to PingFang automatically, as in Plain Text Editor.
    func font(size: CGFloat) -> NSFont {
        switch self {
        case .monospaced:
            return .monospacedSystemFont(ofSize: size, weight: .regular)
        case .system:
            return .systemFont(ofSize: size)
        case .serif:
            let base = NSFont.systemFont(ofSize: size)
            if let descriptor = base.fontDescriptor.withDesign(.serif), let serif = NSFont(descriptor: descriptor, size: size) {
                return serif
            }
            return NSFont(name: "Times New Roman", size: size) ?? base
        }
    }
}

enum NoteTextStyle {
    static let fontKey = "noteTextFont"
    static let sizeKey = "noteTextSize"
    static let defaultSize: Double = 17
    static let sizes: ClosedRange<Double> = 12...30
    /// Line height as a multiple of the point size (28 pt lines at 17 pt).
    static let lineHeight: CGFloat = 1.65
    /// Space after a paragraph, as a multiple of the line height (one blank line).
    static let paragraphSpacing: CGFloat = 1
    /// The reading column. Title, properties, notes and tabs share its left edge.
    static let column: CGFloat = 580
    /// Minimum white space beside the column in a narrow window.
    static let gutter: CGFloat = 40
    /// Space above the first line (the fixed line height adds the rest).
    static let topInset: CGFloat = 26

    static func bigger(_ size: Double) -> Double { min(sizes.upperBound, size + 1) }
    static func smaller(_ size: Double) -> Double { max(sizes.lowerBound, size - 1) }
}

extension NSAttributedString.Key {
    /// The note's own marks, kept on the text itself. What is seen (the
    /// yellow, the bold face) is always worked out from these two, never the
    /// other way round: the text system swaps fonts in and out as it likes.
    static let noteHighlight = NSAttributedString.Key("LSNoteHighlight")
    static let noteBold = NSAttributedString.Key("LSNoteBold")
    /// A line break the Translation tab adds after a sentence, on the page
    /// only (see `SentenceLines`): it is not part of the note.
    static let noteBreak = NSAttributedString.Key("LSNoteBreak")
    /// The translation shown under a line of the Translation tab (a
    /// `TranslationBlock`), carried by the whole line.
    static let noteTranslation = NSAttributedString.Key("LSNoteTranslation")
}

/// The translation under a line of the Translation tab. It is drawn in the
/// room the line's paragraph spacing leaves: it is not text of the note,
/// and the caret and the selection never go into it.
final class TranslationBlock: NSObject {
    let text: String
    /// Its height at the width, and with the fonts, it was last measured for.
    fileprivate var measured: (width: CGFloat, look: Int, height: CGFloat)?

    init(_ text: String) { self.text = text }

    /// Room between a sentence and its translation, around the translation's
    /// words inside their tint, and between the tint and the next sentence.
    static let gapAbove: CGFloat = 6
    static let padding = NSSize(width: 11, height: 7)
    static let gapBelow: CGFloat = 14
    static let cornerRadius: CGFloat = 7
}

/// How the note's text looks: its fonts and ink, and its paragraph styles.
/// The paragraph styles give a fixed line height (even rhythm with mixed
/// Latin and PingFang glyphs) and paragraph spacing applied visually, so the
/// saved text never changes. A paragraph followed by an empty line gets no
/// extra spacing, so "\n" and "\n\n" both read as one blank line.
@MainActor
final class ParagraphStyler: NSObject, NSTextStorageDelegate {
    private(set) var spaced = NSParagraphStyle()
    private(set) var tight = NSParagraphStyle()
    var isEnabled = false
    private(set) var font = NSFont.systemFont(ofSize: 14)
    private(set) var boldFont = NSFont.boldSystemFont(ofSize: 14)

    func configure(font: NSFont, lineHeight: CGFloat, paragraphSpacing: CGFloat) {
        look += 1
        pageStyles = [:]
        self.font = font
        boldFont = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        let height = round(font.pointSize * lineHeight)
        let base = NSMutableParagraphStyle()
        base.minimumLineHeight = height
        base.maximumLineHeight = height
        tight = base.copy() as! NSParagraphStyle
        let withSpacing = base.mutableCopy() as! NSMutableParagraphStyle
        withSpacing.paragraphSpacing = round(height * paragraphSpacing)
        spaced = withSpacing.copy() as! NSParagraphStyle
    }

    /// The paragraph style new text starts with.
    var paragraph: NSParagraphStyle { isEnabled ? spaced : tight }

    /// What a stretch of text carries, given its marks.
    func look(isHighlighted: Bool, isBold: Bool) -> [NSAttributedString.Key: Any] {
        var look: [NSAttributedString.Key: Any] = [.font: isBold ? boldFont : font, .foregroundColor: NoteTextColors.ink]
        if isBold { look[.noteBold] = true }
        if isHighlighted {
            look[.noteHighlight] = true
            look[.backgroundColor] = NoteTextColors.highlight
        }
        return look
    }

    /// The same marks, with the look they should have (what is typed next).
    func look(like attributes: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        var look = look(isHighlighted: attributes[.noteHighlight] != nil, isBold: attributes[.noteBold] != nil)
        look[.paragraphStyle] = attributes[.paragraphStyle] ?? paragraph
        return look
    }

    /// A note as the text view holds it.
    func attributed(_ note: NoteText) -> NSAttributedString {
        if isPage { return paged(note) }
        var plain = look(isHighlighted: false, isBold: false)
        plain[.paragraphStyle] = paragraph
        let text = NSMutableAttributedString(string: note.text, attributes: plain)
        let length = text.length
        func clamped(_ range: NSRange) -> NSRange {
            let from = min(max(0, range.location), length)
            return NSRange(location: from, length: min(NSMaxRange(range), length) - from)
        }
        for range in note.marks.highlight.map(clamped) where range.length > 0 {
            text.addAttributes([.noteHighlight: true, .backgroundColor: NoteTextColors.highlight], range: range)
        }
        for range in note.marks.bold.map(clamped) where range.length > 0 {
            text.addAttributes([.noteBold: true, .font: boldFont], range: range)
        }
        return text
    }

    /// The marks a text view's text carries.
    static func marks(in text: NSAttributedString) -> NoteMarks {
        let all = NSRange(location: 0, length: text.length)
        func ranges(_ key: NSAttributedString.Key) -> [NSRange] {
            var ranges: [NSRange] = []
            text.enumerateAttribute(key, in: all, options: []) { value, range, _ in
                if value != nil { ranges.append(range) }
            }
            return ranges
        }
        return NoteMarks(highlight: ranges(.noteHighlight), bold: ranges(.noteBold))
    }

    nonisolated func textStorage(_ textStorage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions,
                                 range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated {
            editEnd = NSMaxRange(editedRange)
            caretToRestore = nil
            if isPage {
                keepBreaksOnLineEnds(textStorage, in: editedRange)
                settle(textStorage, around: editedRange, as: .edit(editedRange))
            } else {
                restyle(textStorage, around: editedRange)
            }
            editEnd = .max
        }
    }

    // MARK: The Translation tab

    /// What the Translation tab shows under the sentences. With this set,
    /// the text view holds the note one sentence to a line (`SentenceLines`)
    /// and every line that has a translation leaves room for it below.
    var translations: SentenceTranslations?
    var isPage: Bool { translations != nil }
    /// How wide the text column is: the translations are measured for it.
    var blockWidth: CGFloat = NoteTextStyle.column
    /// Changes with the fonts, so that heights measured before are not used.
    private var look = 0
    private var pageStyles: [CGFloat: NSParagraphStyle] = [:]

    /// How a translation's words are drawn.
    var blockAttributes: [NSAttributedString.Key: Any] {
        [.font: font, .foregroundColor: NoteTextColors.translationInk, .paragraphStyle: tight]
    }

    func height(of block: TranslationBlock) -> CGFloat {
        if let measured = block.measured, measured.width == blockWidth, measured.look == look { return measured.height }
        let width = max(40, blockWidth - 2 * TranslationBlock.padding.width)
        let words = NSAttributedString(string: block.text, attributes: blockAttributes)
            .boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude),
                          options: [.usesLineFragmentOrigin, .usesFontLeading])
        let height = ceil(words.height) + 2 * TranslationBlock.padding.height
        block.measured = (blockWidth, look, height)
        return height
    }

    /// Draws a translation in `rect` (as tall as `height(of:)` says), over
    /// `page`: a selection that runs through the lines above and below
    /// does not show through, because the translation is not selected.
    func draw(_ block: TranslationBlock, in rect: NSRect, page: NSColor) {
        // The tint as one opaque color, put down in plain rectangles with
        // only the four corners cut round: every visible translation is
        // painted again at each key, and a blended fill of its whole shape
        // cost three times the typing itself.
        Self.blended(NoteTextColors.translationTint, over: page).setFill()
        let radius = TranslationBlock.cornerRadius
        let rect = NSRect(x: rect.minX.rounded(), y: rect.minY.rounded(), width: rect.width.rounded(), height: rect.height.rounded())
        NSRect(x: rect.minX, y: rect.minY + radius, width: rect.width, height: rect.height - 2 * radius).fill(using: .copy)
        for y in [rect.minY, rect.maxY - radius] {
            NSRect(x: rect.minX + radius, y: y, width: rect.width - 2 * radius, height: radius).fill(using: .copy)
        }
        for (x, y) in [(rect.minX + radius, rect.minY + radius), (rect.maxX - radius, rect.minY + radius),
                       (rect.minX + radius, rect.maxY - radius), (rect.maxX - radius, rect.maxY - radius)] {
            let corner = NSBezierPath()
            let center = NSPoint(x: x, y: y)
            corner.move(to: center)
            let start: CGFloat = (x < rect.midX) ? (y < rect.midY ? 180 : 90) : (y < rect.midY ? 270 : 0)
            corner.appendArc(withCenter: center, radius: radius, startAngle: start, endAngle: start + 90)
            corner.close()
            corner.fill()
        }
        // A line is taller than its glyphs and they sit at its foot: half of
        // the difference goes back above them.
        let lineHeight = tight.minimumLineHeight
        let lift = max(0, (lineHeight - (font.ascender - font.descender)) / 2)
        let words = rect.insetBy(dx: TranslationBlock.padding.width, dy: TranslationBlock.padding.height).offsetBy(dx: 0, dy: -floor(lift * 0.6))
        NSAttributedString(string: block.text, attributes: blockAttributes)
            .draw(with: words, options: [.usesLineFragmentOrigin, .usesFontLeading])
    }

    /// `tint` laid over `page`, as one opaque color.
    static func blended(_ tint: NSColor, over page: NSColor) -> NSColor {
        guard let top = tint.usingColorSpace(.sRGB), let under = page.usingColorSpace(.sRGB) else { return page }
        let alpha = top.alphaComponent
        func mix(_ over: CGFloat, _ below: CGFloat) -> CGFloat { over * alpha + below * (1 - alpha) }
        return NSColor(srgbRed: mix(top.redComponent, under.redComponent), green: mix(top.greenComponent, under.greenComponent),
                       blue: mix(top.blueComponent, under.blueComponent), alpha: 1)
    }

    /// The translation under a line that says `words`: the translations of
    /// its sentences (one, unless lines were joined or a sentence added).
    /// `isComplete` is false while a sentence of the line has not been
    /// translated yet.
    func translation(ofLine words: String) -> (text: String?, isComplete: Bool) {
        guard let translations else { return (nil, true) }
        let source = words as NSString
        var text = ""
        var isComplete = true
        for sentence in NoteSentences.split(words) {
            let key = SentenceTranslations.key(source.substring(with: sentence.range))
            guard !key.isEmpty else { continue }
            guard let translated = translations.pairs[key] else {
                isComplete = false
                continue
            }
            guard !translated.isEmpty, translated != key else { continue }
            if !text.isEmpty, text.unicodeScalars.last?.isASCII == true { text += " " }
            text += translated
        }
        return (text.isEmpty ? nil : text, isComplete)
    }

    /// A note as the Translation tab holds it: a line to a sentence, and
    /// under each line the room its translation needs.
    private func paged(_ note: NoteText) -> NSAttributedString {
        let breaks = SentenceLines.breaks(in: note.text)
        let map = SentenceLines.Map(noteBreaks: breaks)
        var plain = look(isHighlighted: false, isBold: false)
        plain[.paragraphStyle] = tight
        let text = NSMutableAttributedString(string: SentenceLines.lined(note.text, breaks: breaks), attributes: plain)
        let length = note.length
        func pieces(_ range: NSRange) -> [NSRange] {
            let from = min(max(0, range.location), length)
            return map.pagePieces(NSRange(location: from, length: min(NSMaxRange(range), length) - from))
        }
        for piece in note.marks.highlight.flatMap(pieces) {
            text.addAttributes([.noteHighlight: true, .backgroundColor: NoteTextColors.highlight], range: piece)
        }
        for piece in note.marks.bold.flatMap(pieces) {
            text.addAttributes([.noteBold: true, .font: boldFont], range: piece)
        }
        for place in map.pageBreaks {
            text.addAttribute(.noteBreak, value: true, range: NSRange(location: place, length: 1))
        }
        settle(text, around: NSRange(location: 0, length: text.length), as: .translations)
        return text
    }

    /// The words to put on the page in place of others (a part transcribed
    /// again, a replacement): one sentence to a line, like the rest.
    func lined(_ words: String, look: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let breaks = SentenceLines.breaks(in: words)
        let text = NSMutableAttributedString(string: SentenceLines.lined(words, breaks: breaks), attributes: look)
        var plain = self.look(isHighlighted: false, isBold: false)
        plain[.paragraphStyle] = look[.paragraphStyle] ?? tight
        plain[.noteBreak] = true
        for place in SentenceLines.Map(noteBreaks: breaks).pageBreaks {
            text.setAttributes(plain, range: NSRange(location: place, length: 1))
        }
        return text
    }

    /// Only a line break can be one of the page's added breaks: whatever
    /// else was put in carrying that attribute loses it.
    private func keepBreaksOnLineEnds(_ storage: NSMutableAttributedString, in range: NSRange) {
        guard range.length > 0 else { return }
        let string = storage.string as NSString
        var wrong: [NSRange] = []
        storage.enumerateAttribute(.noteBreak, in: range, options: .longestEffectiveRangeNotRequired) { value, found, _ in
            guard value != nil else { return }
            for index in found.location..<NSMaxRange(found) where string.character(at: index) != 0x0A {
                wrong.append(NSRange(location: index, length: 1))
            }
        }
        for range in wrong { storage.removeAttribute(.noteBreak, range: range) }
    }

    enum Settling {
        /// The text of `range` was just typed, pasted or put back (undo).
        case edit(NSRange)
        /// The translations changed, or the note was just put on the page.
        case translations
        /// Only the room under the lines (another width, another font).
        case spacing
    }

    /// Gives the lines touching `range` their translations and the room
    /// for them (and the line before: its room depends on whether a blank
    /// line follows).
    ///
    /// A line that is being typed in keeps the translation it had, old as
    /// it is, until a new one comes: the lines below do not jump at every
    /// key. A line that was cut in two or joined with another is looked up
    /// again from its words.
    func settle(_ storage: NSMutableAttributedString, around range: NSRange, as settling: Settling) {
        let string = storage.string as NSString
        let length = string.length
        guard length > 0 else { return }
        let low = min(range.location, length - 1)
        let high = min(max(NSMaxRange(range), range.location), length - 1)
        var start = string.paragraphRange(for: NSRange(location: low, length: 0)).location
        if start > 0 { start = string.paragraphRange(for: NSRange(location: start - 1, length: 0)).location }
        let end = NSMaxRange(string.paragraphRange(for: NSRange(location: high, length: 0)))
        var edited: NSRange?
        var editHasBreak = false
        if case .edit(let range) = settling {
            edited = range
            editHasBreak = range.length > 0
                && string.rangeOfCharacter(from: .newlines, options: [], range: NSIntersectionRange(range, NSRange(location: 0, length: length))).location != NSNotFound
        }
        var location = start
        while location < end {
            let paragraph = string.paragraphRange(for: NSRange(location: location, length: 0))
            guard paragraph.length > 0 else { break }
            let next = NSMaxRange(paragraph)
            let isBlank = Self.isBlank(string, paragraphAt: location)
            let nextIsBlank = next >= length || Self.isBlank(string, paragraphAt: next)

            // What the line carries now, outside what was just put in.
            var carried: [TranslationBlock?] = []
            storage.enumerateAttribute(.noteTranslation, in: paragraph, options: []) { value, found, _ in
                if let edited, found.location >= edited.location, NSMaxRange(found) <= NSMaxRange(edited) { return }
                let block = value as? TranslationBlock
                if !carried.contains(where: { $0 === block }) { carried.append(block) }
            }
            let kept = carried.count == 1 ? carried[0] : nil
            var block: TranslationBlock?
            switch settling {
            case .spacing:
                block = storage.attribute(.noteTranslation, at: paragraph.location, effectiveRange: nil) as? TranslationBlock
            case .edit where !editHasBreak && kept != nil:
                block = kept
            case .edit, .translations:
                let found = isBlank ? (text: nil, isComplete: true) : translation(ofLine: string.substring(with: paragraph))
                if let kept, found.text == kept.text || (found.text == nil && !found.isComplete && !editHasBreak) {
                    block = kept
                } else {
                    block = found.text.map(TranslationBlock.init)
                }
            }
            put(.noteTranslation, block, on: paragraph, in: storage) { ($0 as? TranslationBlock) === ($1 as? TranslationBlock) }
            var room: CGFloat = 0
            if let block { room += TranslationBlock.gapAbove + height(of: block) }
            if !isBlank, !nextIsBlank { room += block == nil ? TranslationBlock.gapBelow - 4 : TranslationBlock.gapBelow }
            put(.paragraphStyle, pageStyle(room: room), on: paragraph, in: storage) { ($0 as? NSParagraphStyle) == ($1 as? NSParagraphStyle) }
            location = next
        }
    }

    /// The fixed line height, and `room` under the paragraph.
    private func pageStyle(room: CGFloat) -> NSParagraphStyle {
        if let style = pageStyles[room] { return style }
        let style = tight.mutableCopy() as! NSMutableParagraphStyle
        style.paragraphSpacing = room
        let made = style.copy() as! NSParagraphStyle
        pageStyles[room] = made
        return made
    }

    /// Gives `range` an attribute, touching only the stretches that do not
    /// have it yet (see `caretToRestore`).
    private func put(_ key: NSAttributedString.Key, _ value: Any?, on range: NSRange, in storage: NSMutableAttributedString,
                     same: (Any?, Any?) -> Bool) {
        var changes: [NSRange] = []
        storage.enumerateAttribute(key, in: range, options: []) { current, found, _ in
            if !same(current, value) { changes.append(found) }
        }
        for change in changes {
            if let value { storage.addAttribute(key, value: value, range: change) } else { storage.removeAttribute(key, range: change) }
            if NSMaxRange(change) > editEnd { caretToRestore = editEnd }
        }
    }

    // A text view puts the caret at the end of whatever an edit changed, and
    // styling done here counts as part of the edit. So only a paragraph that
    // really needs another style is touched (typing then changes nothing past
    // the caret), and when that does reach past the edit (a paragraph that is
    // no longer followed by a blank line), the text view asks here where the
    // caret belongs.
    private var editEnd = Int.max
    private var caretToRestore: Int?

    /// Where the caret belongs after the edit just processed, if styling
    /// would have moved it.
    func takeCaretToRestore() -> Int? {
        defer { caretToRestore = nil }
        return caretToRestore
    }

    /// Gives the paragraphs touching `range` their spacing (and the
    /// paragraph before, whose spacing depends on whether the next one is
    /// empty). Nothing else about the text is touched here.
    func restyle(_ storage: NSTextStorage, around range: NSRange) {
        if isPage {
            settle(storage, around: range, as: .spacing)
            return
        }
        guard isEnabled else { return }
        let string = storage.string as NSString
        let length = string.length
        guard length > 0 else { return }
        let low = min(range.location, length - 1)
        let high = min(max(NSMaxRange(range), range.location), length - 1)
        var start = string.paragraphRange(for: NSRange(location: low, length: 0)).location
        if start > 0 { start = string.paragraphRange(for: NSRange(location: start - 1, length: 0)).location }
        let end = NSMaxRange(string.paragraphRange(for: NSRange(location: high, length: 0)))
        var location = start
        while location < end {
            let paragraph = string.paragraphRange(for: NSRange(location: location, length: 0))
            let next = NSMaxRange(paragraph)
            let nextIsBlank = next >= length || Self.isBlank(string, paragraphAt: next)
            let style = (Self.isBlank(string, paragraphAt: location) || nextIsBlank) ? tight : spaced
            guard paragraph.length > 0 else { break }
            var at = paragraph.location
            while at < next {
                var effective = NSRange()
                let rest = NSRange(location: at, length: next - at)
                let current = storage.attribute(.paragraphStyle, at: at, longestEffectiveRange: &effective, in: rest) as? NSParagraphStyle
                if current != style {
                    storage.addAttribute(.paragraphStyle, value: style, range: effective)
                    if NSMaxRange(effective) > editEnd { caretToRestore = editEnd }
                }
                at = max(NSMaxRange(effective), at + 1)
            }
            location = next
        }
    }

    static func isBlank(_ string: NSString, paragraphAt location: Int) -> Bool {
        let paragraph = string.paragraphRange(for: NSRange(location: location, length: 0))
        return string.substring(with: paragraph).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

// MARK: - Counts for the status bar

/// Counts for the status bar. Mostly-Chinese text shows characters ("184 字"),
/// English shows words ("124 words"): each convention where it is natural.
/// Characters are everything except whitespace; words are Latin-script runs.
struct TextStats: Equatable {
    var characters = 0
    var cjkCharacters = 0
    var latinWords = 0

    init() {}

    init(_ text: String) {
        var inWord = false
        for character in text {
            if character.isWhitespace {
                inWord = false
                continue
            }
            characters += 1
            if TextStats.isCJKCharacter(character) {
                cjkCharacters += 1
                inWord = false
            } else if character.isLetter || character.isNumber {
                if !inWord { latinWords += 1 }
                inWord = true
            } else if inWord && (character == "'" || character == "’" || character == "-") {
                // don't, well-known: still one word
            } else {
                inWord = false
            }
        }
    }

    var isMostlyCJK: Bool { cjkCharacters > 0 && cjkCharacters >= latinWords }

    static func isCJKCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            scalar.properties.isIdeographic
                || (0x3040...0x30FF).contains(scalar.value)  // kana
                || (0xAC00...0xD7AF).contains(scalar.value)  // hangul
        }
    }

    /// "184 characters" for Chinese, "124 words" for English, localized.
    var summary: String {
        if isMostlyCJK {
            let count = characters.formatted(.number)
            return characters == 1 ? String(localized: "1 character") : String(localized: "\(count) characters")
        }
        let count = latinWords.formatted(.number)
        return latinWords == 1 ? String(localized: "1 word") : String(localized: "\(count) words")
    }
}
