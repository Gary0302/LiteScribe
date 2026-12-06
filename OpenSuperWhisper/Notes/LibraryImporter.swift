import AppKit
import Foundation
import UniformTypeIdentifiers

/// Imports audio files, existing transcripts and whole folders.
///
/// Files are paired by name: `Lecture 5.mp3` + `Lecture 5.txt` become one
/// entry that keeps the existing transcript (no re-transcription; the audio
/// stays playable and can be transcribed again later). A transcript alone
/// becomes a text note; audio alone is queued for Whisper. This matches
/// exports from other recorder apps, e.g. "2026-09-09 15-50-47 Title [ID].mp3/.txt".
enum LibraryImporter {
    struct Summary: Equatable {
        var withTranscript = 0
        var textOnly = 0
        var queuedAudio = 0
        var alreadyImported = 0
        var failed: [String] = []

        var message: String {
            var lines: [String] = []
            if withTranscript > 0 { lines.append(String(localized: "\(withTranscript) recording(s) with their transcript")) }
            if textOnly > 0 { lines.append(String(localized: "\(textOnly) transcript(s) without audio")) }
            if queuedAudio > 0 { lines.append(String(localized: "\(queuedAudio) audio file(s) queued for transcription")) }
            if alreadyImported > 0 { lines.append(String(localized: "\(alreadyImported) skipped (already imported)")) }
            if !failed.isEmpty { lines.append(String(localized: "Could not import:") + "\n" + failed.joined(separator: "\n")) }
            return lines.isEmpty ? String(localized: "Nothing to import.") : lines.joined(separator: "\n")
        }
    }

    struct Group: Equatable {
        var audio: URL?
        var text: URL?
    }

    enum ImportError: LocalizedError {
        case unreadableText(String)
        case emptyText(String)

        var errorDescription: String? {
            switch self {
            case .unreadableText(let name): return String(localized: "\(name): unknown text encoding")
            case .emptyText(let name): return String(localized: "\(name): the file is empty")
            }
        }
    }

    // MARK: Entry points

    @MainActor
    static func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Import Audio or Transcripts")
        panel.message = String(localized: "Choose audio files, .txt transcripts or a folder. Files with the same name (e.g. talk.mp3 + talk.txt) are imported together.")
        panel.prompt = String(localized: "Import")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        var types: [UTType] = [.audio, .mpeg4Movie, .plainText, .text, .folder]
        if let markdown = UTType(filenameExtension: "md") { types.append(markdown) }
        panel.allowedContentTypes = types
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await importAndReport(urls) }
    }

    @MainActor
    static func importAndReport(_ urls: [URL]) async {
        let summary = await importURLs(urls)
        // Queued audio shows up in the list with its progress; transcripts,
        // skipped duplicates and failures get a summary.
        let onlyQueuedAudio = summary.withTranscript == 0 && summary.textOnly == 0
            && summary.alreadyImported == 0 && summary.failed.isEmpty
        if onlyQueuedAudio && summary.queuedAudio > 0 { return }
        AppErrorCenter.shared.report(summary.failed.isEmpty ? String(localized: "Import finished") : String(localized: "Import finished with problems"),
                                     message: summary.message)
    }

    @MainActor
    static func importURLs(_ urls: [URL]) async -> Summary {
        let store = RecordingStore.shared
        var summary = Summary()
        let groups = await Task.detached(priority: .userInitiated) { groupFiles(expand(urls)) }.value

        for group in groups {
            let key = (group.audio ?? group.text)!.standardizedFileURL.path
            if (try? await store.hasRecording(sourcePath: key)) == true {
                summary.alreadyImported += 1
                continue
            }
            do {
                if let textURL = group.text {
                    let recording = try await makeRecording(text: textURL, audio: group.audio)
                    try await store.addRecordingSync(recording)
                    if group.audio != nil { summary.withTranscript += 1 } else { summary.textOnly += 1 }
                } else if let audioURL = group.audio {
                    await TranscriptionQueue.shared.addFileToQueue(url: audioURL)
                    summary.queuedAudio += 1
                }
            } catch {
                summary.failed.append(error.localizedDescription)
            }
        }
        return summary
    }

    // MARK: Building entries

    static func makeRecording(text textURL: URL, audio audioURL: URL?) async throws -> Recording {
        let transcript = try readText(textURL).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty else { throw ImportError.emptyText(textURL.lastPathComponent) }

        let id = UUID()
        var fileName = Recording.fileName(for: id)
        var duration: TimeInterval = 0
        if let audioURL {
            // Keep our own copy so the entry survives the export folder being
            // moved or deleted (dropped files are handled the same way).
            let ext = audioURL.pathExtension.isEmpty ? "audio" : audioURL.pathExtension.lowercased()
            fileName = "\(id.uuidString).\(ext)"
            let destination = Recording.recordingsDirectory.appendingPathComponent(fileName)
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: Recording.recordingsDirectory, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: audioURL, to: destination)
            }.value
            duration = await AudioUtil.audioDuration(url: destination)
        }

        let source = audioURL ?? textURL
        return Recording(
            id: id,
            timestamp: timestamp(for: source),
            fileName: fileName,
            // (A text file holds plain words: its "**" and "==" are text.)
            transcription: NoteMarkup.saved(plain: transcript),
            duration: duration,
            status: .completed,
            progress: 1,
            sourceFileURL: source.standardizedFileURL.path
        )
    }

    /// "2026-09-09 15-50-47 Title [ID].mp3" → that date; otherwise the file's
    /// creation date, so imported lectures sort where they belong.
    static func timestamp(for url: URL) -> Date {
        let name = url.deletingPathExtension().lastPathComponent
        if name.count >= 19 {
            let prefix = String(name.prefix(19))
            for format in ["yyyy-MM-dd HH-mm-ss", "yyyy-MM-dd HH.mm.ss", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd_HH-mm-ss"] {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = format
                if let date = formatter.date(from: prefix) { return date }
            }
        }
        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        return values?.creationDate ?? values?.contentModificationDate ?? Date()
    }

    // MARK: Files

    static func isAudio(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension.lowercased()) else { return false }
        return type.conforms(to: .audio) || type.conforms(to: .mpeg4Movie)
    }

    static func isText(_ url: URL) -> Bool {
        Recording.textExtensions.contains(url.pathExtension.lowercased())
    }

    /// Folders are expanded one level deep (plus their direct subfolders), skipping hidden files.
    static func expand(_ urls: [URL], depth: Int = 2) -> [URL] {
        var result: [URL] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { continue }
            if isDirectory.boolValue {
                guard depth > 0,
                      let children = try? FileManager.default.contentsOfDirectory(
                        at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                else { continue }
                result += expand(children.sorted { $0.path < $1.path }, depth: depth - 1)
            } else if isAudio(url) || isText(url) {
                result.append(url)
            }
        }
        return result
    }

    /// Pairs audio and transcript that share a folder and a base name.
    static func groupFiles(_ files: [URL]) -> [Group] {
        var order: [String] = []
        var groups: [String: Group] = [:]
        for file in files {
            let key = file.deletingPathExtension().standardizedFileURL.path
            if groups[key] == nil { order.append(key); groups[key] = Group() }
            if isAudio(file), groups[key]?.audio == nil { groups[key]?.audio = file }
            else if isText(file), groups[key]?.text == nil { groups[key]?.text = file }
        }
        return order.compactMap { groups[$0] }.filter { $0.audio != nil || $0.text != nil }
    }

    /// UTF-8 / UTF-16 (BOM) first, then Big5 (common for Taiwanese files) and
    /// GB18030. Fails instead of importing garbled text.
    static func readText(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        if data.starts(with: [0xEF, 0xBB, 0xBF]), let text = String(data: data.dropFirst(3), encoding: .utf8) {
            return text
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]),
           let text = String(data: data, encoding: .utf16) {
            return text
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        for cfEncoding in [CFStringEncodings.big5_HKSCS_1999, .big5, .GB_18030_2000] {
            let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cfEncoding.rawValue)))
            if let text = String(data: data, encoding: encoding) { return text }
        }
        throw ImportError.unreadableText(url.lastPathComponent)
    }
}
