import AppKit
import Foundation

extension Notification.Name {
    static let noteDidSave = Notification.Name("NoteExporter.noteDidSave")
}

/// Saves every finished transcription as a Markdown note in the user's notes folder.
///
/// Notes belong to the user: they are created and updated here (a regenerated
/// transcription overwrites its own note, found by the `id` in its front matter),
/// but never deleted — removing a recording from history leaves its note alone.
enum NoteExporter {
    static var defaultFolder: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LiteScribe", isDirectory: true)
    }

    static var folder: URL {
        if let path = AppPreferences.shared.notesFolderPath, !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return defaultFolder
    }

    /// Writes (or rewrites) the note for a completed recording off the main thread.
    /// Failures are reported but never interrupt transcription or history.
    static func export(_ recording: Recording) {
        guard AppPreferences.shared.saveNotesEnabled,
              recording.status == .completed,
              !recording.transcription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        let folder = self.folder
        let language = AppPreferences.shared.whisperLanguage
        Task.detached(priority: .utility) {
            do {
                let url = try write(recording, language: language, in: folder)
                if recording.noteFileName != url.lastPathComponent {
                    try? await RecordingStore.shared.setNoteFileName(recording.id, name: url.lastPathComponent)
                }
                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .noteDidSave, object: nil,
                        userInfo: ["id": recording.id, "url": url]
                    )
                }
            } catch {
                await MainActor.run {
                    AppErrorCenter.shared.report(
                        String(localized: "Note could not be saved"),
                        message: String(localized: "\(error.localizedDescription)\nNotes folder: \(folder.path)")
                    )
                }
            }
        }
    }

    /// The note already written for this recording, if it still exists.
    static func existingNote(for recording: Recording, in folder: URL? = nil) -> URL? {
        locate(recording, in: folder ?? Self.folder).match
    }

    /// The recording's note, written now if it doesn't exist yet (e.g. a
    /// recording made before notes were turned on, or a note the user deleted).
    static func noteURLCreatingIfNeeded(for recording: Recording) throws -> URL {
        if let existing = existingNote(for: recording) { return existing }
        return try write(recording, language: AppPreferences.shared.whisperLanguage, in: folder)
    }

    @MainActor
    static func open(_ recording: Recording) {
        do { NSWorkspace.shared.open(try noteURLCreatingIfNeeded(for: recording)) }
        catch { AppErrorCenter.shared.report(String(localized: "Note could not be opened"), error: error) }
    }

    @MainActor
    static func revealInFinder(_ recording: Recording) {
        do { NSWorkspace.shared.activateFileViewerSelecting([try noteURLCreatingIfNeeded(for: recording)]) }
        catch { AppErrorCenter.shared.report(String(localized: "Note could not be shown"), error: error) }
    }

    @MainActor
    static func openFolder() {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        } catch {
            AppErrorCenter.shared.report(String(localized: "Notes folder could not be opened"), error: error)
        }
    }

    // MARK: - Writing

    @discardableResult
    static func write(_ recording: Recording, language: String, in folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (match, firstFree) = locate(recording, in: folder)
        guard let url = match ?? firstFree else {
            throw CocoaError(.fileWriteFileExists)
        }
        let markdown = render(recording, language: language)
        try Data(markdown.utf8).write(to: url, options: .atomic)
        return url
    }

    /// Scans `<base>.md`, `<base> 2.md`, … : returns the note carrying this
    /// recording's id (if any) and the first unused name. A name remembered
    /// from an earlier export wins, so the note keeps its file.
    private static func locate(_ recording: Recording, in folder: URL) -> (match: URL?, firstFree: URL?) {
        let idLine = "id: \(recording.id.uuidString)"
        if let remembered = recording.noteFileName, !remembered.isEmpty {
            let url = folder.appendingPathComponent(remembered)
            if !FileManager.default.fileExists(atPath: url.path) { return (nil, url) }
            if frontMatter(of: url).contains(idLine) { return (url, nil) }
            // Another file took the name; fall back to scanning.
        }
        let base = baseName(for: recording)
        for index in 1...500 {
            let name = index == 1 ? base : "\(base) \(index)"
            let url = folder.appendingPathComponent(name).appendingPathExtension("md")
            guard FileManager.default.fileExists(atPath: url.path) else {
                return (nil, url)
            }
            if frontMatter(of: url).contains(idLine) {
                return (url, nil)
            }
        }
        return (nil, nil)
    }

    private static func frontMatter(of url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 1024)) ?? Data()
        let text = String(decoding: head, as: UTF8.self)
        guard text.hasPrefix("---") else { return "" }
        return text
    }

    // MARK: - Formatting

    static func baseName(for recording: Recording) -> String {
        if let source = importedSourceURL(for: recording) {
            let name = sanitize(source.deletingPathExtension().lastPathComponent)
            if !name.isEmpty { return name }
        }
        return fileTimestamp.string(from: recording.timestamp)
    }

    /// The user's own audio file for dropped/imported recordings; nil for
    /// microphone recordings (which live in the app's own folders).
    static func importedSourceURL(for recording: Recording) -> URL? {
        guard let path = recording.sourceFileURL, !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let temporaryRecordings = FileManager.default.temporaryDirectory.appendingPathComponent("temp_recordings")
        let ownFolders = [Recording.recordingsDirectory, temporaryRecordings]
            .map { $0.standardizedFileURL.path }
        if ownFolders.contains(where: { url.path.hasPrefix($0) }) { return nil }
        return url
    }

    /// The title the library shows (typed title, cleaned file name, or the
    /// transcript's first words); the timestamp only while nothing better exists.
    /// The file name itself stays `baseName(for:)`.
    static func markdownTitle(for recording: Recording) -> String {
        let custom = recording.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        if let source = importedSourceURL(for: recording) {
            let cleaned = Recording.cleanedSourceTitle(source.deletingPathExtension().lastPathComponent)
            if !cleaned.isEmpty { return cleaned }
        }
        if recording.status == .completed, let line = Recording.firstSentence(of: recording.transcription) {
            return line
        }
        return baseName(for: recording)
    }

    static func render(_ recording: Recording, language: String) -> String {
        let title = markdownTitle(for: recording)
        var meta: [String] = [
            "title: \(yamlQuoted(title))",
            "date: \(isoTimestamp.string(from: recording.timestamp))",
            "duration: \(yamlQuoted(formatDuration(recording.duration)))",
        ]
        if let source = importedSourceURL(for: recording) {
            meta.append("source: \(yamlQuoted(source.lastPathComponent))")
        }
        meta.append("language: \(language)")
        meta.append("id: \(recording.id.uuidString)")

        var body = "# \(title)\n\n"
        let annotation = recording.annotation.trimmingCharacters(in: .whitespacesAndNewlines)
        let translation = recording.translation.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSections = !annotation.isEmpty || !translation.isEmpty
        if !annotation.isEmpty {
            body += "## \(String(localized: "My Notes"))\n\n\(annotation)\n\n"
        }
        if hasSections { body += "## \(String(localized: "Transcript"))\n\n" }
        body += paragraphs(recording.transcription) + "\n"
        if !translation.isEmpty {
            let name = languageName(recording.translationLanguage)
            let heading = name.isEmpty ? String(localized: "Translation") : String(localized: "Translation (\(name))")
            body += "\n## \(heading)\n\n\(translation)\n"
        }

        return "---\n" + meta.joined(separator: "\n") + "\n---\n\n" + body
    }

    /// The language's name in the interface language ("English", or "英文" in Chinese).
    static func languageName(_ identifier: String) -> String {
        guard !identifier.isEmpty else { return "" }
        let interfaceLanguage = Bundle.main.preferredLocalizations.first ?? "en"
        return Locale(identifier: interfaceLanguage).localizedString(forIdentifier: identifier) ?? identifier
    }

    /// Whisper returns one unbroken block; a 90-minute lecture needs paragraphs
    /// to be readable. Breaks go after sentence-ending punctuation once a
    /// paragraph is long enough. Existing line breaks are kept.
    ///
    /// With `respectExistingBreaks` (used for notes), text that already has
    /// line breaks — e.g. formatted by hand — is left exactly as it is.
    /// Without it (the editor's "Add Paragraph Breaks"), each existing
    /// paragraph is split further.
    static func paragraphs(_ text: String, minimumLength: Int = 220, respectExistingBreaks: Bool = true) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("\n") {
            if respectExistingBreaks { return trimmed }
            return trimmed
                .components(separatedBy: "\n")
                .map { line in
                    let piece = line.trimmingCharacters(in: .whitespaces)
                    return piece.isEmpty ? piece : splitIntoParagraphs(piece, minimumLength: minimumLength)
                }
                .joined(separator: "\n")
                .replacingOccurrences(of: "\n\n\n+", with: "\n\n", options: .regularExpression)
        }
        return splitIntoParagraphs(trimmed, minimumLength: minimumLength)
    }

    private static func splitIntoParagraphs(_ trimmed: String, minimumLength: Int) -> String {
        let cjkEnders: Set<Character> = ["。", "！", "？", "…"]
        let latinEnders: Set<Character> = [".", "!", "?"]
        let characters = Array(trimmed)
        var result = ""
        var paragraphLength = 0
        var index = 0
        while index < characters.count {
            let character = characters[index]
            result.append(character)
            paragraphLength += 1
            index += 1

            guard paragraphLength >= minimumLength else { continue }
            let isCJKEnd = cjkEnders.contains(character)
            let isLatinEnd = latinEnders.contains(character)
                && index < characters.count
                && characters[index] == " "
                && index + 1 < characters.count
                && (characters[index + 1].isUppercase || isHan(characters[index + 1]))
            guard isCJKEnd || isLatinEnd else { continue }
            // Keep closing quotes/brackets with their sentence.
            while index < characters.count, "」』”’)）".contains(characters[index]) {
                result.append(characters[index])
                index += 1
            }
            while index < characters.count, characters[index] == " " { index += 1 }
            if index < characters.count {
                result.append("\n\n")
                paragraphLength = 0
            }
        }
        return result
    }

    private static func isHan(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
        }
    }

    static func sanitize(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return String(cleaned.prefix(120))
    }

    private static func yamlQuoted(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    static func formatDuration(_ duration: TimeInterval) -> String {
        let total = max(0, Int(duration.rounded()))
        let hours = total / 3600, minutes = (total % 3600) / 60, seconds = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%d:%02d", minutes, seconds)
    }

    private static let fileTimestamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        return formatter
    }()

    private static let isoTimestamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}
