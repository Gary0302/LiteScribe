import Foundation
import NaturalLanguage

/// Plans the translation of a mixed-language transcript.
///
/// A Taiwanese lecture switches between Mandarin and English inside one
/// paragraph. A single translation session has one source language, so text in
/// the other language would come back untranslated. Instead the text is cut
/// into sentences (and long English clauses inside Chinese sentences), each
/// piece's language is detected, pieces already in the target language are
/// kept, Chinese is converted between scripts locally, and the rest is
/// translated with one session per source language. The answer is put back
/// together in the original order with the original paragraph breaks.
struct TranslationPlan: Equatable {
    struct Piece: Equatable {
        enum Action: Equatable {
            case keep
            /// Traditional ⇄ Simplified Chinese, done locally (no language pack).
            case convert(toTraditional: Bool)
            case translate(source: String)
        }

        var text: String
        var action: Action
        /// Whitespace or paragraph break that followed the piece in the original.
        var separator: String
    }

    let target: String
    var pieces: [Piece]

    /// Source languages that need a translation session, in order of appearance.
    var sourceLanguages: [String] {
        var seen: [String] = []
        for piece in pieces {
            if case .translate(let source) = piece.action, !seen.contains(source) { seen.append(source) }
        }
        return seen
    }

    /// Pieces to send to the session for `source`, keyed by piece index.
    func requests(for source: String) -> [(index: Int, text: String)] {
        pieces.enumerated().compactMap { index, piece in
            piece.action == .translate(source: source) ? (index, piece.text) : nil
        }
    }

    var translationCount: Int {
        pieces.filter { if case .translate = $0.action { return true } else { return false } }.count
    }

    /// Reassembles the note. Pieces without a translation (failed or
    /// unsupported) keep their original text rather than disappearing.
    func assemble(_ translations: [Int: String]) -> String {
        var output = ""
        var previous: String?
        for (index, piece) in pieces.enumerated() {
            let text: String
            switch piece.action {
            case .keep: text = piece.text
            case .convert(let toTraditional):
                text = (toTraditional ? ChineseScript.traditional : ChineseScript.simplified).convert(piece.text)
            case .translate: text = translations[index].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? piece.text
            }
            if let previous {
                output += TranslationPlanner.joiner(previous, pieces[index - 1].separator, text, target: target)
            }
            output += text
            previous = text
        }
        if let last = pieces.last { output += last.separator }
        return output
    }
}

enum TranslationPlanner {
    /// Requests stay paragraph-sized: enough context, well inside limits.
    static let maxRequestLength = 900
    /// An English run this long inside a Chinese sentence is its own clause.
    static let minimumClauseWords = 4

    static func plan(_ text: String, target: String) -> TranslationPlan {
        var pieces: [TranslationPlan.Piece] = []
        for token in tokens(text) {
            let action = action(for: token.text, target: target)
            // Neighbours with the same action in one paragraph become one request.
            if let last = pieces.last, last.action == action, !last.separator.contains("\n"),
               (last.text as NSString).length + (token.text as NSString).length < maxRequestLength {
                pieces[pieces.count - 1].text += last.separator + token.text
                pieces[pieces.count - 1].separator = token.separator
            } else {
                pieces.append(.init(text: token.text, action: action, separator: token.separator))
            }
        }
        return TranslationPlan(target: target, pieces: pieces)
    }

    /// Runs `translate` once per source language and reassembles the result.
    /// The closure receives the source language and the texts, and returns the
    /// translations in the same order.
    static func run(_ plan: TranslationPlan,
                    translate: (_ source: String, _ texts: [String]) async throws -> [String]) async throws -> String {
        var translations: [Int: String] = [:]
        for source in plan.sourceLanguages {
            let requests = plan.requests(for: source)
            let results = try await translate(source, requests.map(\.text))
            for (request, result) in zip(requests, results) { translations[request.index] = result }
        }
        return plan.assemble(translations)
    }

    // MARK: Segmentation

    struct Token: Equatable {
        var text: String
        var separator: String
    }

    /// Sentences (and long English clauses) with the whitespace or paragraph
    /// break that follows each. Concatenating text + separator gives back the
    /// original text exactly.
    static func tokens(_ text: String) -> [Token] {
        var result: [Token] = []
        for sentence in sentences(text) {
            let parts = clauses(sentence.text)
            if parts.isEmpty {
                result.append(sentence)
                continue
            }
            for (offset, part) in parts.enumerated() {
                let isLast = offset == parts.count - 1
                result.append(Token(text: part.text, separator: isLast ? sentence.separator : part.separator))
            }
        }
        return result
    }

    /// Splits after 。！？!?…； and after a period followed by a space, a line
    /// break or Chinese, keeping closing quotes and brackets with their sentence.
    static func sentences(_ text: String) -> [Token] {
        let characters = Array(text)
        let enders: Set<Character> = ["。", "！", "？", "!", "?", "…", "；"]
        let closers: Set<Character> = ["」", "』", "”", "’", ")", "）", "\"", "'"]
        var result: [Token] = []
        var current = ""
        var index = 0

        func flush(_ separator: String) {
            var body = current
            var tail = ""
            while let last = body.last, last.isWhitespace {
                tail.insert(last, at: tail.startIndex)
                body.removeLast()
            }
            let gap = tail + separator
            if body.isEmpty {
                if let last = result.indices.last {
                    result[last].separator += gap
                } else if !gap.isEmpty {
                    result.append(Token(text: "", separator: gap))
                }
            } else {
                result.append(Token(text: body, separator: gap))
            }
            current = ""
        }

        func whitespace(includingNewlines: Bool) -> String {
            var run = ""
            while index < characters.count, characters[index].isWhitespace,
                  includingNewlines || !characters[index].isNewline {
                run.append(characters[index])
                index += 1
            }
            return run
        }

        while index < characters.count {
            let character = characters[index]
            if character.isNewline {
                flush(whitespace(includingNewlines: true))
                continue
            }
            if character.isWhitespace && current.isEmpty {
                flush(whitespace(includingNewlines: false))
                continue
            }
            current.append(character)
            index += 1
            let next: Character? = index < characters.count ? characters[index] : nil
            let isEnd: Bool
            if enders.contains(character) {
                isEnd = true
            } else if character == "." {
                isEnd = next.map { $0.isWhitespace || isCJK($0) } ?? true
            } else {
                isEnd = false
            }
            guard isEnd else { continue }
            while index < characters.count, closers.contains(characters[index]) || enders.contains(characters[index]) {
                current.append(characters[index])
                index += 1
            }
            flush(whitespace(includingNewlines: false))
        }
        flush("")
        return result
    }

    /// Cuts long English clauses out of a sentence that also has Chinese, so
    /// "我覺得 this is the most important part 對不對" translates both halves.
    /// Short terms ("sampling distribution", "R") stay with their sentence.
    static func clauses(_ sentence: String) -> [Token] {
        guard !sentence.isEmpty else { return [] }
        guard sentence.unicodeScalars.contains(where: isHanOrKana),
              let regex = try? NSRegularExpression(pattern: "[A-Za-z][A-Za-z0-9'’\\-]*(?:[ ,]+[A-Za-z0-9][A-Za-z0-9'’\\-]*)+[.,!?]?")
        else { return [Token(text: sentence, separator: "")] }
        let ns = sentence as NSString
        var cuts: [NSRange] = []
        for match in regex.matches(in: sentence, range: NSRange(location: 0, length: ns.length)) {
            let words = ns.substring(with: match.range).split(whereSeparator: { $0 == " " || $0 == "," }).count
            if words >= minimumClauseWords { cuts.append(match.range) }
        }
        guard !cuts.isEmpty else { return [Token(text: sentence, separator: "")] }
        var tokens: [Token] = []
        var location = 0
        func add(_ range: NSRange) {
            guard range.length > 0 else { return }
            let piece = ns.substring(with: range)
            let trimmed = piece.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else {
                if let last = tokens.indices.last { tokens[last].separator += piece }
                return
            }
            let leading = piece.prefix(while: { $0 == " " })
            if !leading.isEmpty, let last = tokens.indices.last { tokens[last].separator += leading }
            let trailing = String(piece.reversed().prefix(while: { $0 == " " }))
            tokens.append(Token(text: trimmed, separator: trailing))
        }
        for cut in cuts {
            add(NSRange(location: location, length: cut.location - location))
            add(cut)
            location = NSMaxRange(cut)
        }
        add(NSRange(location: location, length: ns.length - location))
        if let last = tokens.indices.last { tokens[last].separator = "" }
        return tokens
    }

    // MARK: Language

    /// "zh-Hant", "zh-Hans", "en", "ja", "ko", … or nil for digits and punctuation.
    static func language(of text: String) -> String? {
        var han = 0, kana = 0, hangul = 0, latin = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF: kana += 1
            case 0xAC00...0xD7AF, 0x1100...0x11FF: hangul += 1
            default:
                if scalar.properties.isIdeographic { han += 1 }
                else if scalar.properties.isAlphabetic, scalar.value < 0x0250 { latin += 1 }
            }
        }
        if kana > 0 { return "ja" }
        if hangul > 0, hangul >= han { return "ko" }
        if han > 0 {
            // Chinese wins even with English terms inside: the Chinese model
            // passes "sampling distribution" through and translates the rest.
            return ChineseScript.traditional.convert(text) == text ? "zh-Hant" : "zh-Hans"
        }
        guard latin > 0 else { return nil }
        let words = text.split(whereSeparator: { !$0.isLetter }).count
        guard words >= 3 else { return "en" }
        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.english, .spanish, .french, .german, .italian, .portuguese, .dutch, .indonesian, .vietnamese, .turkish, .polish]
        recognizer.languageHints = [.english: 0.7]
        recognizer.processString(text)
        guard let (language, confidence) = recognizer.languageHypotheses(withMaximum: 1).first, confidence >= 0.6 else { return "en" }
        return language.rawValue
    }

    static func action(for text: String, target: String) -> TranslationPlan.Piece.Action {
        guard let language = language(of: text) else { return .keep }
        if same(language, target) { return .keep }
        if isChinese(language) && isChinese(target) {
            return .convert(toTraditional: target == "zh-Hant")
        }
        return .translate(source: language)
    }

    static func isChinese(_ language: String) -> Bool { language.hasPrefix("zh") }

    static func same(_ a: String, _ b: String) -> Bool {
        if isChinese(a) || isChinese(b) { return a == b }
        return a.prefix(2) == b.prefix(2)
    }

    /// Chinese, Japanese and Thai write sentences without spaces between them.
    static func usesSpaces(_ language: String) -> Bool {
        !(isChinese(language) || language.hasPrefix("ja") || language.hasPrefix("th"))
    }

    /// What goes between two reassembled pieces of one paragraph.
    static func joiner(_ left: String, _ separator: String, _ right: String, target: String) -> String {
        if separator.contains("\n") { return separator }
        guard let last = left.last, let first = right.first else { return separator }
        if usesSpaces(target) {
            // Sentences need a space, except after full-width punctuation that
            // stayed Chinese (a piece that could not be translated).
            if separator.isEmpty, !last.isWhitespace, !first.isWhitespace, !isFullWidthPunctuation(last),
               !",.;:!?)）".contains(first) { return " " }
            return separator
        }
        // Chinese and Japanese: no space after full-width punctuation or between
        // two CJK characters; a space between Chinese and English stays.
        if isFullWidthPunctuation(last) || (isCJK(last) && isCJK(first)) { return "" }
        return separator
    }

    static func isCJK(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            isHanOrKana(scalar) || (0x3000...0x303F).contains(scalar.value) || (0xFF00...0xFFEF).contains(scalar.value)
        }
    }

    static func isFullWidthPunctuation(_ character: Character) -> Bool {
        character.unicodeScalars.contains { (0x3000...0x303F).contains($0.value) || (0xFF00...0xFF65).contains($0.value) }
    }

    static func isHanOrKana(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isIdeographic || (0x3040...0x30FF).contains(scalar.value)
    }

    /// The main language of a transcript, to default the target to the other one.
    static func dominantIsChinese(_ text: String) -> Bool {
        var han = 0
        for scalar in text.unicodeScalars where scalar.properties.isIdeographic { han += 1 }
        let latinWords = text.split(whereSeparator: { !($0.isASCII && $0.isLetter) }).count
        return han >= latinWords && han > 0
    }
}
