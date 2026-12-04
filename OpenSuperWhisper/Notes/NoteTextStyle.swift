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

/// Paragraph styles for the reading text: fixed line height (even rhythm with
/// mixed Latin and PingFang glyphs) and paragraph spacing applied visually, so
/// the Markdown text never changes. A paragraph followed by an empty line gets
/// no extra spacing, so "\n" and "\n\n" both read as one blank line.
@MainActor
final class ParagraphStyler: NSObject, NSTextStorageDelegate {
    private(set) var spaced = NSParagraphStyle()
    private(set) var tight = NSParagraphStyle()
    var isEnabled = false

    func configure(font: NSFont, lineHeight: CGFloat, paragraphSpacing: CGFloat) {
        let height = round(font.pointSize * lineHeight)
        let base = NSMutableParagraphStyle()
        base.minimumLineHeight = height
        base.maximumLineHeight = height
        tight = base.copy() as! NSParagraphStyle
        let withSpacing = base.mutableCopy() as! NSMutableParagraphStyle
        withSpacing.paragraphSpacing = round(height * paragraphSpacing)
        spaced = withSpacing.copy() as! NSParagraphStyle
    }

    nonisolated func textStorage(_ textStorage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions,
                                 range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        MainActor.assumeIsolated {
            guard isEnabled else { return }
            restyle(textStorage, around: editedRange)
        }
    }

    /// Restyles the paragraphs touching `range`, plus the one before it (its
    /// spacing depends on whether the next paragraph is empty).
    func restyle(_ storage: NSTextStorage, around range: NSRange) {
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
            storage.addAttribute(.paragraphStyle, value: style, range: paragraph)
            guard paragraph.length > 0 else { break }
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
