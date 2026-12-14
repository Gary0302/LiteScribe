import SwiftUI

/// Settings → Transcription → Live Captions: the switch, the streaming model
/// (downloaded when the switch is first turned on), and the translation.
struct LiveSettingsGroup: View {
    @ObservedObject private var store = LiveModelStore.shared
    @AppStorage("liveTranscription") private var isOn = false
    @AppStorage("liveTranslation") private var translates = true
    @AppStorage("liveTranslationTarget") private var target = "auto"
    @AppStorage("holdToRecord") private var holdToRecord = false

    var body: some View {
        SettingsGroup(
            "Live Captions",
            footer: "A preview while you record: the note’s transcript is still made by the speech model when you stop, and nothing of the preview is saved. While the recording runs it keeps about 5–8% of one CPU core busy."
        ) {
            SettingsToggleRow("Show live captions while recording",
                              detail: "In the main window and under the mini recorder.",
                              isOn: $isOn)
            if isOn || store.state != .missing {
                modelRow
            }
            if isOn {
                SettingsToggleRow("Translate each sentence", isOn: $translates)
                if translates {
                    SettingsRow("Translate into") {
                        LSChoiceMenu(options: targets, selection: $target)
                    }
                }
                if holdToRecord {
                    SettingsNotice(kind: .info,
                                   title: String(localized: "Not used with Hold to Record"),
                                   message: String(localized: "Hold-to-record notes are short; they are transcribed as soon as you let go."))
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                }
            }
        }
        .onChange(of: isOn) { _, on in
            if on, store.state == .missing { store.download() }
        }
        .onAppear { store.refresh() }
    }

    private var targets: [(value: String, title: String)] {
        [("auto", String(localized: "Automatic (Chinese → English, other languages → 繁體中文)"))]
            + TranslationLanguages.all.map { ($0.id, $0.name) }
    }

    private var modelRow: some View {
        SettingsRow("Live caption model", detail: "Nemotron 3.5 Streaming Multilingual · \(LiveModelStore.approximateSize)") {
            switch store.state {
            case .missing:
                Button("Download") { store.download() }
                    .buttonStyle(PillButtonStyle())
            case .downloading(let progress):
                HStack(spacing: 8) {
                    SettingsProgressBar(progress: progress)
                        .frame(width: 150)
                    Button("Cancel") { store.cancelDownload() }
                        .buttonStyle(QuietButtonStyle(minSize: 26, horizontalPadding: 8))
                }
            case .preparing:
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Preparing…")
                        .font(.system(size: 12))
                        .foregroundStyle(LS.mutedInk)
                }
            case .ready:
                HStack(spacing: 8) {
                    SettingsBadge(title: "Ready", systemImage: "checkmark")
                    Button("Delete") { store.delete() }
                        .buttonStyle(DestructiveQuietButtonStyle())
                }
            case .failed(let message):
                HStack(spacing: 8) {
                    Text(message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color(nsColor: NoteTextColors.warning))
                        .lineLimit(2)
                        .frame(maxWidth: 180, alignment: .trailing)
                    Button("Try Again") { store.download() }
                        .buttonStyle(PillButtonStyle())
                }
            }
        }
    }
}
