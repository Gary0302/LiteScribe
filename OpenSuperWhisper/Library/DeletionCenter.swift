import AppKit
import Foundation

/// Deleting is instant and undoable, like Notion: rows disappear at once, a
/// toast offers Undo, and the actual delete (database row, audio file, and the
/// Markdown note moved to the Trash) happens when the toast is gone.
@MainActor
final class DeletionCenter: ObservableObject {
    static let shared = DeletionCenter()
    static let undoWindow: TimeInterval = 6

    /// Rows waiting for their delete to be committed (hidden from the list).
    @Published private(set) var hiddenIDs: Set<UUID> = []
    private var batches: [UUID: [Recording]] = [:]
    private var timers: [UUID: Task<Void, Never>] = [:]

    func delete(_ recordings: [Recording]) {
        let recordings = recordings.filter { !hiddenIDs.contains($0.id) }
        guard !recordings.isEmpty else { return }
        let batch = UUID()
        batches[batch] = recordings
        hiddenIDs.formUnion(recordings.map(\.id))

        let message = recordings.count == 1
            ? String(localized: "Note deleted")
            : String(localized: "\(recordings.count) notes deleted")
        ToastCenter.shared.show(message, actionTitle: String(localized: "Undo"), duration: Self.undoWindow) { [weak self] in
            self?.undo(batch)
        }
        timers[batch] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64((Self.undoWindow + 0.5) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.commit(batch)
        }
    }

    func undo(_ batch: UUID) {
        timers.removeValue(forKey: batch)?.cancel()
        guard let recordings = batches.removeValue(forKey: batch) else { return }
        hiddenIDs.subtract(recordings.map(\.id))
    }

    /// Commits everything still pending (called when the app quits).
    func commitAll() async {
        for batch in Array(batches.keys) {
            timers.removeValue(forKey: batch)?.cancel()
            await commit(batch)
        }
    }

    var hasPendingDeletes: Bool { !batches.isEmpty }

    private func commit(_ batch: UUID) async {
        timers[batch] = nil
        guard let recordings = batches.removeValue(forKey: batch) else { return }
        do {
            try await RecordingStore.shared.deleteRecordingsSync(recordings)
            let notes = recordings.compactMap { NoteExporter.existingNote(for: $0) }
            if !notes.isEmpty {
                await Task.detached(priority: .utility) {
                    for url in notes { try? FileManager.default.trashItem(at: url, resultingItemURL: nil) }
                }.value
            }
        } catch {
            AppErrorCenter.shared.report(String(localized: "Notes could not be deleted"), error: error)
        }
        hiddenIDs.subtract(recordings.map(\.id))
    }
}

extension Recording {
    /// The user's title, else the imported file's name, else the first words of
    /// the transcript (like Apple Notes), else "New Recording".
    var displayTitle: String {
        let custom = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        if let source = NoteExporter.importedSourceURL(for: self) {
            let cleaned = Self.cleanedSourceTitle(source.deletingPathExtension().lastPathComponent)
            if !cleaned.isEmpty { return cleaned }
        }
        if status == .completed, let line = Self.firstSentence(of: transcription) { return line }
        return String(localized: "New Recording")
    }

    /// True when the title comes from the transcript's first words.
    var isTitleFromTranscript: Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && NoteExporter.importedSourceURL(for: self) == nil
            && status == .completed && Self.firstSentence(of: transcription) != nil
    }

    /// One line of preview text under the title.
    var previewText: String {
        var text = transcription.trimmingCharacters(in: .whitespacesAndNewlines)
        if isTitleFromTranscript, let first = Self.firstSentence(of: text), text.hasPrefix(first) {
            text = String(text.dropFirst(first.count))
        }
        return text
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .replacingOccurrences(of: "\n", with: " ")
    }

    /// "2026-09-09 15-50-47 Title [C373535B]" → "Title".
    static func cleanedSourceTitle(_ name: String) -> String {
        var result = name
        if let range = result.range(of: #"^\d{4}-\d{2}-\d{2}[ _T]\d{2}[-.:]\d{2}([-.:]\d{2})?\s*"#, options: .regularExpression) {
            result.removeSubrange(range)
        }
        if let range = result.range(of: #"\s*\[[0-9A-Za-z]{4,}\]$"#, options: .regularExpression) {
            result.removeSubrange(range)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func firstSentence(of text: String, maxLength: Int = 48) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let terminators: Set<Character> = ["。", "！", "？", ".", "!", "?", "\n", "，", ","]
        var sentence = ""
        for character in trimmed {
            if terminators.contains(character) {
                if sentence.count >= 4 { break }
                if character == "\n" { if !sentence.isEmpty { break } else { continue } }
            }
            sentence.append(character)
            if sentence.count >= maxLength { sentence += "…"; break }
        }
        let result = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }
}
