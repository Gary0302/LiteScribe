import Foundation

/// One finished sentence of the live preview. Its words no longer change; its
/// translation arrives a moment later.
struct LiveSentence: Identifiable, Equatable {
    let id: Int
    let text: String
    var translation: String?
}

/// Cuts the streaming model's running transcript into finished sentences.
/// The model only ever appends to that transcript, so a sentence that has
/// ended stays as it is; the words after the last ending are the sentence
/// still being spoken (the tail).
struct LiveSegmenter {
    /// Leading UTF-16 units of the running transcript already given out.
    private(set) var committed = 0
    /// A tail this long is cut after its last comma, so a run-on sentence
    /// does not keep its translation waiting.
    var maxTail = 90
    /// A cut leaves at least this much in front of the comma.
    var minPiece = 12

    mutating func reset() { committed = 0 }

    /// Feeds the whole running transcript (raw model text).
    mutating func update(_ running: String) -> (finished: [String], tail: String) {
        let ns = running as NSString
        if committed > ns.length { committed = ns.length }
        var finished: [String] = []
        var start = committed
        var index = committed
        while index < ns.length {
            let next: unichar? = index + 1 < ns.length ? ns.character(at: index + 1) : nil
            guard Self.endsSentence(ns.character(at: index), next: next) else {
                index += 1
                continue
            }
            var end = index + 1
            while end < ns.length, Self.isCloser(ns.character(at: end)) { end += 1 }
            Self.append(ns.substring(with: NSRange(location: start, length: end - start)), to: &finished)
            start = end
            index = end
        }
        if ns.length - start > maxTail,
           let comma = Self.lastComma(in: ns, from: start + minPiece, to: ns.length),
           comma > start {
            Self.append(ns.substring(with: NSRange(location: start, length: comma + 1 - start)), to: &finished)
            start = comma + 1
        }
        committed = start
        return (finished, ns.substring(from: start).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The speaker paused: the words still open make a sentence of their own.
    mutating func commitTail(_ running: String) -> String? {
        let ns = running as NSString
        guard committed < ns.length else { return nil }
        let piece = ns.substring(from: committed).trimmingCharacters(in: .whitespacesAndNewlines)
        committed = ns.length
        return piece.isEmpty ? nil : piece
    }

    private static func append(_ piece: String, to list: inout [String]) {
        let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { list.append(trimmed) }
    }

    /// 。！？ and ?! end a sentence at once; "." only when a space follows
    /// (not 3.14, and not yet at the very end: the next words or a pause decide).
    static func endsSentence(_ c: unichar, next: unichar?) -> Bool {
        switch c {
        case 0x3002, 0xFF01, 0xFF1F, 0x0021, 0x003F, 0xFF1B, 0x2026: return true // 。！？!?；…
        case 0x002E: // .
            guard let next else { return false }
            return next == 0x0020 || next == 0x000A
        default: return false
        }
    }

    private static func isCloser(_ c: unichar) -> Bool {
        c == 0x201D || c == 0x2019 || c == 0x300D || c == 0x300F || c == 0x0029 || c == 0xFF09 || c == 0x0022
    }

    private static func lastComma(in ns: NSString, from lower: Int, to upper: Int) -> Int? {
        guard lower < upper else { return nil }
        var index = upper - 1
        while index >= lower {
            let c = ns.character(at: index)
            if c == 0x002C || c == 0xFF0C || c == 0x3001 { return index } // , ，、
            index -= 1
        }
        return nil
    }
}

/// Writes the model's text the way saved transcripts are written.
enum LiveTextStyle {
    /// The streaming model writes Simplified Chinese with ASCII punctuation
    /// ("好, 我们"): convert the script, use full-width marks inside Chinese,
    /// then the same spacing rules as the transcripts.
    static func clean(_ text: String, script: ChineseScript = .current,
                      autocorrect: Bool = AppPreferences.shared.useAsianAutocorrect) -> String {
        var result = script.convert(text)
        result = fullWidthPunctuation(result)
        if autocorrect { result = AutocorrectWrapper.format(result) }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let fullWidth: [Character: Character] = [
        ",": "，", "?": "？", "!": "！", ";": "；", ":": "：", ".": "。",
    ]

    /// A mark right after a Chinese character becomes full-width (and so does
    /// a comma right before one); the spaces around it go.
    static func fullWidthPunctuation(_ text: String) -> String {
        let chars = Array(text)
        var out: [Character] = []
        out.reserveCapacity(chars.count)
        var dropSpaces = false
        for (index, c) in chars.enumerated() {
            if let full = fullWidth[c] {
                let before = out.last(where: { $0 != " " })
                let after = chars[(index + 1)...].first(where: { $0 != " " })
                let hanBefore = before.map(isHan) ?? false
                let hanAfter = after.map(isHan) ?? false
                let isDecimal = c == "." && (before?.isNumber ?? false) && (after?.isNumber ?? false)
                if !isDecimal, hanBefore || (c == "," && hanAfter) {
                    while out.last == " " { out.removeLast() }
                    out.append(full)
                    dropSpaces = true
                    continue
                }
            }
            if dropSpaces && c == " " { continue }
            dropSpaces = false
            out.append(c)
        }
        return String(out)
    }

    static func isHan(_ c: Character) -> Bool {
        c.unicodeScalars.first?.properties.isIdeographic ?? false
    }
}

/// What the live preview does with a finished sentence.
enum LiveTranslationChoice {
    /// The language to translate `sentence` into, or nil when it stays as it is.
    /// "auto": Chinese into English, everything else into Traditional Chinese.
    static func target(for sentence: String, setting: String) -> String? {
        guard let language = TranslationPlanner.language(of: sentence) else { return nil }
        let target = setting == "auto"
            ? (TranslationPlanner.isChinese(language) ? "en" : "zh-Hant")
            : setting
        return TranslationPlanner.same(language, target) ? nil : target
    }
}
