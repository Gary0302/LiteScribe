import Foundation
import SwiftUI
import UniformTypeIdentifiers
import AVFoundation

@MainActor
class FileDropHandler: ObservableObject {
    static let shared = FileDropHandler()
    
    @Published var isDragging = false
    
    private let transcriptionQueue: TranscriptionQueue
    
    private init() {
        self.transcriptionQueue = TranscriptionQueue.shared
    }
    
    /// Any file or folder: audio, .txt/.md transcripts and same-named pairs
    /// are routed through LibraryImporter.
    func handleFileDrop(of providers: [NSItemProvider]) async {
        var urls: [URL] = []
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            if let url = try? await withCheckedThrowingContinuation({ (continuation: CheckedContinuation<URL?, Error>) in
                _ = provider.loadObject(ofClass: URL.self) { url, error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: url) }
                }
            }) {
                urls.append(url)
            }
        }
        guard !urls.isEmpty else { return }
        await LibraryImporter.importAndReport(urls)
    }

    func handleDrop(of providers: [NSItemProvider]) async {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.audio.identifier) {
                do {
                    let url = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL?, Error>) in
                        provider.loadItem(forTypeIdentifier: UTType.audio.identifier) { item, error in
                            if let error = error {
                                continuation.resume(throwing: error)
                                return
                            }
                            continuation.resume(returning: item as? URL)
                        }
                    }
                    
                    guard let url = url else {
                        print("Error loading item: not a URL")
                        continue
                    }
                    
                    print("Adding to queue: \(url)")
                    await transcriptionQueue.addFileToQueue(url: url)
                    
                } catch {
                    print("Error loading dropped audio file: \(error)")
                }
            }
        }
    }
}

struct FileDropOverlay: ViewModifier {
    @ObservedObject private var handler: FileDropHandler
    
    init() {
        self.handler = FileDropHandler.shared
    }
    
    func body(content: Content) -> some View {
        content
            .overlay {
                if handler.isDragging {
                    ZStack {
                        Color(NSColor.windowBackgroundColor)
                            .opacity(0.95)
                        VStack(spacing: 16) {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 48))
                                .foregroundColor(.accentColor)
                                .symbolEffect(.bounce, value: handler.isDragging)
                            Text("Drop to import")
                                .font(.headline)
                            Text("Audio is transcribed. A .txt with the same name as its audio is kept as the transcript.")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                    .ignoresSafeArea()
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $handler.isDragging) { providers in
                Task {
                    await handler.handleFileDrop(of: providers)
                }
                return true
            }
    }
}

extension View {
    func fileDropHandler() -> some View {
        modifier(FileDropOverlay())
    }
}
