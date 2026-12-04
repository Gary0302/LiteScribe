import AppKit
import SwiftUI

/// Settings → Speech Model: the models on this Mac (switch, show, delete) and the ones that can
/// be downloaded, with the disk space they use.
struct SpeechModelPane: View {
    @ObservedObject var viewModel: SettingsViewModel
    @EnvironmentObject private var dialogs: SettingsDialogCenter
    @State private var notice: Notice?
    @State private var downloadFailure: (id: SpeechModelID, message: String)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    struct Notice: Equatable {
        let id = UUID()
        let kind: SettingsNotice.Kind
        let title: String
        var message: String?
    }

    private var downloaded: [SpeechModelInfo] { viewModel.speechModels.filter(\.isDownloaded) }
    private var available: [SpeechModelInfo] { viewModel.speechModels.filter { !$0.isDownloaded } }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsPaneHeader(
                title: "Speech Model",
                subtitle: "Transcription runs on this Mac. Switch models at any time, and delete the ones you no longer need to free up space."
            )

            if let notice {
                SettingsNotice(kind: notice.kind, title: notice.title, message: notice.message)
                    .transition(.opacity)
                    .id(notice.id)
            }

            if viewModel.modelInUse == nil {
                SettingsNotice(
                    kind: .warning,
                    title: String(localized: "No speech model in use"),
                    message: downloaded.isEmpty
                        ? String(localized: "Download a model below to transcribe recordings.")
                        : String(localized: "Choose Use next to a downloaded model to transcribe recordings.")
                )
            }

            SettingsGroup("On this Mac") {
                if viewModel.modelsDiskUsage > 0 {
                    Text(String(localized: "\(ByteCountFormatter.string(fromByteCount: viewModel.modelsDiskUsage, countStyle: .file)) used"))
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(LS.mutedInk)
                        .help(Text("Space used by the models LiteScribe downloaded"))
                }
            } content: {
                if downloaded.isEmpty {
                    Text("No models downloaded yet.")
                        .font(.system(size: 12.5))
                        .foregroundStyle(LS.mutedInk)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .padding(.horizontal, 14)
                } else {
                    ForEach(downloaded) { model in
                        row(for: model)
                    }
                }
            }

            if !available.isEmpty {
                SettingsGroup("Available to download") {
                    ForEach(available) { model in
                        row(for: model)
                    }
                }
            }

            SettingsGroup("Storage", footer: "Deleted models go to the Trash. Empty the Trash to free the space.") {
                SettingsPathRow(title: "Whisper models", url: viewModel.whisperModelsDirectory)
                SettingsPathRow(title: "Parakeet models", url: viewModel.parakeetModelsDirectory)
            }
        }
        #if DEBUG
        .onAppear(perform: runDebugActions)
        #endif
        .animation(reduceMotion ? nil : LS.easeOut(0.2), value: downloaded.map(\.id))
        .animation(LS.easeOut(0.2), value: notice)
    }

    private func confirmDelete(_ model: SpeechModelInfo) {
        dialogs.present(.init(
            title: String(localized: "Delete \(model.name)?"),
            message: viewModel.deletionConsequence(for: model),
            confirmTitle: String(localized: "Move to Trash"),
            isDestructive: true,
            onConfirm: { delete(model) }
        ))
    }

    private func row(for model: SpeechModelInfo) -> some View {
        SpeechModelRow(
            model: model,
            isDownloading: viewModel.isDownloading(model),
            progress: viewModel.downloadProgress(for: model),
            otherDownloadRunning: viewModel.isDownloading && !viewModel.isDownloading(model),
            failure: downloadFailure?.id == model.id ? downloadFailure?.message : nil,
            onUse: { viewModel.useModel(model) },
            onDownload: { startDownload(model) },
            onCancel: { viewModel.cancelDownload() },
            onDelete: { confirmDelete(model) }
        )
    }

    private func startDownload(_ model: SpeechModelInfo) {
        downloadFailure = nil
        Task {
            do {
                try await viewModel.download(model)
            } catch is CancellationError {
            } catch {
                let message = (error as? DiskSpaceError)?.errorDescription
                    ?? String(localized: "The download didn't finish. Check your internet connection and try again.")
                downloadFailure = (model.id, message)
            }
        }
    }

    private func delete(_ model: SpeechModelInfo) {
        do {
            switch try viewModel.deleteModel(model) {
            case .deleted, .noModelLeft:
                show(Notice(kind: .success, title: String(localized: "Moved \(model.name) to the Trash.")))
            case .switched(let fallback):
                show(Notice(kind: .success,
                            title: String(localized: "Moved \(model.name) to the Trash."),
                            message: String(localized: "Now using \(fallback.name).")))
            }
        } catch {
            show(Notice(kind: .warning,
                        title: String(localized: "Couldn't delete \(model.name)"),
                        message: error.localizedDescription))
        }
    }

    #if DEBUG
    /// `-LSDebugConfirmDelete <file or version>` opens the delete confirmation and
    /// `-LSDebugPerformDelete <file or version>` deletes, so both can be checked without clicking.
    /// Use with `-LSDebugModelsRoot` to work on scratch files.
    private func runDebugActions() {
        func find(_ key: String) -> SpeechModelInfo? {
            guard let value = UserDefaults.standard.string(forKey: key) else { return nil }
            return viewModel.speechModels.first {
                switch $0.id {
                case .whisper(let filename): return filename == value
                case .parakeet(let version): return "parakeet-\(version)" == value
                }
            }
        }
        // Deleting without a confirmation only ever touches the scratch models folder.
        if UserDefaults.standard.string(forKey: "LSDebugModelsRoot") != nil, let model = find("LSDebugPerformDelete") {
            delete(model)
        }
        if let model = find("LSDebugConfirmDelete") { confirmDelete(model) }
    }
    #endif

    private func show(_ value: Notice) {
        notice = value
        Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if notice?.id == value.id { notice = nil }
        }
    }
}

/// One model: name, what it's good for, size and state; actions on the right.
private struct SpeechModelRow: View {
    let model: SpeechModelInfo
    let isDownloading: Bool
    let progress: Double
    let otherDownloadRunning: Bool
    let failure: String?
    let onUse: () -> Void
    let onDownload: () -> Void
    let onCancel: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(verbatim: model.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(LS.ink)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if model.isInUse {
                            SettingsBadge(title: "In use", systemImage: "checkmark")
                        }
                    }
                    Text(verbatim: subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(LS.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                    if let external = model.externalURL {
                        Text(String(localized: "Stored in \(external.deletingLastPathComponent().path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))"))
                            .font(.system(size: 11))
                            .foregroundStyle(LS.mutedInk)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(external.path)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                actions
            }

            if isDownloading {
                SettingsProgressBar(progress: progress)
                    .padding(.top, 10)
            } else if let failure {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(Color(nsColor: .systemOrange))
                    Text(verbatim: failure)
                        .foregroundStyle(LS.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 11.5))
                .padding(.top, 8)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .contextMenu { menu }
        .accessibilityElement(children: .contain)
    }

    /// "Most accurate for … · 1.62 GB", kept together on wrap.
    private var subtitle: String {
        guard let bytes = model.sizeBytes else { return model.description }
        let nbsp = "\u{00A0}"
        let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return model.description + nbsp + "·" + nbsp + size.replacingOccurrences(of: " ", with: nbsp)
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: 2) {
            if isDownloading {
                Button("Cancel", action: onCancel)
                    .buttonStyle(QuietButtonStyle(minSize: 28, horizontalPadding: 8))
                    .settingsFocusRing()
            } else if model.isDownloaded {
                if !model.isInUse {
                    Button(action: onUse) {
                        Text("Use").foregroundStyle(LS.accent)
                    }
                    .buttonStyle(QuietButtonStyle(minSize: 28, horizontalPadding: 10))
                    .settingsFocusRing()
                    .help(Text("Transcribe with this model"))
                }
                if let location = model.location {
                    Button {
                        SettingsFinder.reveal(location)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(QuietButtonStyle(minSize: 28))
                    .settingsFocusRing()
                    .help(Text("Show in Finder"))
                    .accessibilityLabel(Text("Show in Finder"))
                }
                Button("Delete", action: onDelete)
                    .buttonStyle(DestructiveQuietButtonStyle())
                    .settingsFocusRing()
                    .disabled(!model.canDelete)
                    .help(model.canDelete
                          ? String(localized: "Move this model to the Trash")
                          : String(localized: "This model is outside LiteScribe's models folder, so LiteScribe won't delete it."))
            } else {
                Button(action: onDownload) {
                    Label("Download", systemImage: "arrow.down.circle")
                        .foregroundStyle(otherDownloadRunning ? Color.primary.opacity(0.3) : LS.accent)
                }
                .buttonStyle(QuietButtonStyle(minSize: 28, horizontalPadding: 10))
                .settingsFocusRing()
                .disabled(otherDownloadRunning)
                .help(otherDownloadRunning
                      ? String(localized: "Another model is downloading. Wait for it to finish or cancel it.")
                      : String(localized: "Download this model and use it"))
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private var menu: some View {
        if model.isDownloaded && !model.isInUse {
            Button("Use", action: onUse)
        }
        if let location = model.location {
            Button("Show in Finder") { SettingsFinder.reveal(location) }
        }
        if let page = model.pageURL {
            Button("View on Hugging Face") { NSWorkspace.shared.open(page) }
        }
        if model.canDelete && !isDownloading {
            Divider()
            Button("Delete…", role: .destructive, action: onDelete)
        }
    }
}
