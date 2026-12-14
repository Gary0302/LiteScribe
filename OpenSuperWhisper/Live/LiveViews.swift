import SwiftUI

extension Notification.Name {
    /// Shows the live page in the main window (the recorder dock while recording).
    static let showLivePage = Notification.Name("LiteScribe.showLivePage")
}

/// Live preview typography: the note's look, a step smaller, so it reads as
/// the page it is about to become without pretending to be the saved note.
private enum LiveLook {
    static let sentence = Font.system(size: 16)
    static let sentenceLineSpacing: CGFloat = 6
    static let translation = Font.system(size: 14)
    static let tint = Color(nsColor: NoteTextColors.translationTint)
    static let translationInk = Color(nsColor: NoteTextColors.translationInk)
}

// MARK: - One sentence

/// A finished sentence and, under it, its translation on the same blue tint
/// the Translation tab uses.
struct LiveSentenceView: View {
    let sentence: LiveSentence
    var font: Font = LiveLook.sentence
    var translationFont: Font = LiveLook.translation
    var lineSpacing: CGFloat = LiveLook.sentenceLineSpacing
    /// The mini recorder keeps each part to a few lines (the end of a long
    /// sentence, the start of its translation).
    var sentenceLines: Int? = nil
    var translationLines: Int? = nil
    var isSelectable = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(sentence.text)
                .font(font)
                .lineSpacing(lineSpacing)
                .foregroundStyle(LS.ink)
                .lineLimit(sentenceLines)
                .truncationMode(.head)
                .fixedSize(horizontal: false, vertical: true)
                .selectable(isSelectable)
            if let translation = sentence.translation, !translation.isEmpty {
                Text(translation)
                    .font(translationFont)
                    .lineSpacing(3)
                    .foregroundStyle(LiveLook.translationInk)
                    .lineLimit(translationLines)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(LiveLook.tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .selectable(isSelectable)
                    .transition(.opacity)
            }
        }
    }
}

private extension View {
    @ViewBuilder
    func selectable(_ on: Bool) -> some View {
        if on { textSelection(.enabled) } else { self }
    }
}

/// The words still being spoken: muted, with a quiet "listening" dot.
struct LiveTailView: View {
    let text: String
    var font: Font = LiveLook.sentence
    var lineLimit: Int? = nil
    var lineSpacing: CGFloat = LiveLook.sentenceLineSpacing

    var body: some View {
        Text(text)
            .font(font)
            .lineSpacing(lineSpacing)
            .foregroundStyle(LS.mutedInk)
            .lineLimit(lineLimit)
            .truncationMode(.head)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Status

/// What the preview is doing when it has no words to show.
struct LiveStatusText: View {
    @ObservedObject var live: LiveTranscriber
    var compact = false

    /// Shown when there are no words yet, and below the words if the preview stopped.
    static func isNeeded(for live: LiveTranscriber) -> Bool {
        if case .failed = live.phase { return true }
        return live.sentences.isEmpty && live.tail.isEmpty
    }

    var body: some View {
        HStack(spacing: 8) {
            if live.phase == .loading {
                ProgressView().controlSize(.small).scaleEffect(compact ? 0.8 : 1)
            }
            Text(message)
                .font(.system(size: compact ? 12 : 14))
                .foregroundStyle(isFailure ? Color(nsColor: NoteTextColors.warning) : LS.mutedInk)
                .lineLimit(compact ? 2 : nil)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var isFailure: Bool {
        if case .failed = live.phase { return true }
        return false
    }

    private var message: String {
        switch live.phase {
        case .waiting:
            return String(localized: "Live captions start when the previous recording has been transcribed.")
        case .loading:
            return String(localized: "Getting live captions ready…")
        case .failed:
            // The reason is for the log; the recording itself is fine.
            return String(localized: "Live captions stopped. The recording goes on, and the transcript is made when you stop.")
        default:
            return String(localized: "Start speaking — the words appear here.")
        }
    }
}

// MARK: - Main window

/// The main window while a recording with live captions runs: the recorder
/// controls on top, the transcript as it is spoken below, each sentence with
/// its translation. It follows the newest words unless you scroll up to read.
struct LiveTranscriptPage: View {
    @ObservedObject var model: ContentViewModel
    @ObservedObject var live: LiveTranscriber
    @ObservedObject var translator: LiveTranslator
    /// Following the newest words. Only scrolling changes it (up to read:
    /// off, back at the bottom: on), never text arriving.
    @State private var isFollowing = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let bottomID = "live-bottom"

    init(model: ContentViewModel, live: LiveTranscriber = .shared) {
        self.model = model
        self.live = live
        self.translator = live.translator
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let pair = translator.missingPack {
                packBanner(pair)
            }
            Rectangle().fill(LS.hairline).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(live.sentences) { sentence in
                            LiveSentenceView(sentence: sentence)
                                .id(sentence.id)
                        }
                        if !live.tail.isEmpty {
                            LiveTailView(text: live.tail)
                        }
                        if LiveStatusText.isNeeded(for: live) {
                            LiveStatusText(live: live)
                                .padding(.top, live.sentences.isEmpty ? 8 : 0)
                        }
                        Color.clear
                            .frame(height: 1)
                            .id(Self.bottomID)
                    }
                    .background(ScrollFollowProbe(isFollowing: $isFollowing))
                    .frame(maxWidth: NoteTextStyle.column, alignment: .leading)
                    .padding(.horizontal, NoteTextStyle.gutter)
                    .padding(.top, 26)
                    .padding(.bottom, 40)
                    .frame(maxWidth: .infinity)
                    .animation(reduceMotion ? nil : LS.easeOut(0.22), value: live.sentences)
                }
                // Whole sentences, not their count: a translation coming in
                // makes the page taller too.
                .onChange(of: live.sentences) { _, _ in follow(proxy) }
                .onChange(of: live.tail) { _, _ in follow(proxy) }
                .onAppear { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
                .overlay(alignment: .bottom) {
                    if !isFollowing && !live.sentences.isEmpty {
                        Button {
                            isFollowing = true
                            scrollToBottom(proxy)
                        } label: {
                            Label("Latest", systemImage: "arrow.down")
                        }
                        // Solid: it sits over text.
                        .buttonStyle(PillButtonStyle())
                        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                        .padding(.bottom, 18)
                        .transition(.opacity)
                    }
                }
            }
        }
        .modifier(LiveTranslationHost(translator: translator, canAskForDownload: true))
    }

    private var header: some View {
        HStack(spacing: 12) {
            Button { model.startDecoding() } label: { RecordGlyph(kind: .stop, size: 36) }
                .buttonStyle(PressableStyle(scale: 0.94))
                .help("Stop and save")
                .accessibilityLabel("Stop and save")
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if model.isPaused {
                        Text("Paused").font(.system(size: 10, weight: .bold)).foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    } else {
                        RecordingDot()
                    }
                    RecordingClock(meter: model.meter, isPaused: model.isPaused, isStarting: model.isSlowToStart)
                }
                .fixedSize()
                WaveformView(meter: model.meter, bars: 24, height: 12, isPaused: model.isPaused)
                    .frame(width: 150)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 2) {
                Text("Live preview")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(LS.ink)
                Text("The full transcript is made when you stop.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(LS.mutedInk)
            }
            .multilineTextAlignment(.trailing)
            Button { model.togglePause() } label: {
                RoundControl(systemImage: model.isPaused ? "play.fill" : "pause.fill", size: 30)
            }
            .buttonStyle(PressableStyle(scale: 0.94))
            .help(model.isPaused ? "Resume" : "Pause")
            .accessibilityLabel(model.isPaused ? "Resume" : "Pause")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func packBanner(_ pair: LiveTranslator.Pair) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "character.bubble")
                .foregroundStyle(LS.accent)
            Text("Translating \(TranslationLanguages.localizedName(pair.source)) into \(TranslationLanguages.localizedName(pair.target)) needs a language pack (downloads once).")
                .font(.system(size: 12))
                .foregroundStyle(LS.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Download") { translator.downloadMissingPack() }
                .buttonStyle(PillButtonStyle())
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 9)
        .background(LS.subtleFill)
    }

    /// New words push the page up at once, like captions: an animated scroll
    /// every 2.24 s kept the page drawing a quarter of the time.
    private func follow(_ proxy: ScrollViewProxy) {
        guard isFollowing else { return }
        proxy.scrollTo(Self.bottomID, anchor: .bottom)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        if reduceMotion {
            proxy.scrollTo(Self.bottomID, anchor: .bottom)
        } else {
            withAnimation(LS.easeOut(0.25)) { proxy.scrollTo(Self.bottomID, anchor: .bottom) }
        }
    }
}

// MARK: - Mini recorder

/// The mini recorder's caption well: the newest words at the bottom, older
/// ones sliding up and fading out at the top, like a caption line.
struct LiveCaptionStrip: View {
    @ObservedObject var live: LiveTranscriber
    @ObservedObject var translator: LiveTranslator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let height: CGFloat = 120

    init(live: LiveTranscriber = .shared) {
        self.live = live
        self.translator = live.translator
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Bottom-aligned: older lines go up under the fade at the top.
            ForEach(live.sentences.suffix(2)) { sentence in
                LiveSentenceView(sentence: sentence, font: .system(size: 13), translationFont: .system(size: 12),
                                 lineSpacing: 2, sentenceLines: 3, translationLines: 2, isSelectable: false)
            }
            if !live.tail.isEmpty {
                LiveTailView(text: live.tail, font: .system(size: 13), lineLimit: 2, lineSpacing: 2)
            }
            if LiveStatusText.isNeeded(for: live) {
                LiveStatusText(live: live, compact: true)
            }
            if translator.missingPack != nil {
                // Apple's download sheet needs a regular window.
                Button {
                    (NSApplication.shared.delegate as? AppDelegate)?.showMainWindow()
                    NotificationCenter.default.post(name: .showLivePage, object: nil)
                } label: {
                    Label("Translation needs a language pack: download it in the main window", systemImage: "character.bubble")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(LS.accent)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        // A fixed height first, then the clip: what does not fit goes out at
        // the top (under the fade), never over the controls above.
        .frame(height: Self.height, alignment: .bottom)
        .clipped()
        .mask(
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.22)],
                           startPoint: .top, endPoint: .bottom)
        )
        .animation(reduceMotion ? nil : LS.easeOut(0.22), value: live.sentences)
        .modifier(LiveTranslationHost(translator: translator, canAskForDownload: false))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Following the newest words

/// Watches the page's scroll view (AppKit's, under SwiftUI's) and tells
/// whether the reader is following the newest words. Only the reader's own
/// scrolling counts (the wheel or trackpad over this view, or dragging its
/// scroller): after it, following is on if the view is at the bottom and off
/// if not. SwiftUI moves the scroll position itself when the page grows, so
/// position changes alone say nothing about the reader.
private struct ScrollFollowProbe: NSViewRepresentable {
    @Binding var isFollowing: Bool

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        update(view)
        return view
    }

    func updateNSView(_ view: ProbeView, context: Context) {
        update(view)
    }

    private func update(_ view: ProbeView) {
        let binding = $isFollowing
        view.onChange = { following in
            if binding.wrappedValue != following { binding.wrappedValue = following }
        }
    }

    final class ProbeView: NSView {
        var onChange: ((Bool) -> Void)?
        private weak var scrollView: NSScrollView?
        private var observers: [NSObjectProtocol] = []
        private var wheelMonitor: Any?
        /// Within this of the bottom counts as at the bottom.
        private let tolerance: CGFloat = 48

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard window != nil else { return }
            #if DEBUG
            LiveDebug.log("follow probe: scroll view \(enclosingScrollView == nil ? "NOT found" : "found")")
            Self.current = self
            #endif
            guard let scrollView = enclosingScrollView else { return }
            self.scrollView = scrollView
            for name in [NSScrollView.didLiveScrollNotification, NSScrollView.didEndLiveScrollNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: scrollView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.readerScrolled() }
                })
            }
            wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                if let self, let scrollView = self.scrollView, event.window === self.window,
                   scrollView.bounds.contains(scrollView.convert(event.locationInWindow, from: nil)) {
                    // Once the event has moved the view.
                    DispatchQueue.main.async { [weak self] in self?.readerScrolled() }
                }
                return event
            }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow == nil { detach() }
        }

        private func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
            wheelMonitor = nil
        }

        #if DEBUG
        static weak var current: ProbeView?

        /// QA: scrolls to the top the way a reader dragging the scroller would.
        func debugScrollToTop() -> Bool {
            guard let scrollView, let document = scrollView.contentView.documentView else { return false }
            let clip = scrollView.contentView
            let top = clip.isFlipped ? NSPoint.zero : NSPoint(x: 0, y: document.frame.height - clip.bounds.height)
            clip.scroll(to: top)
            scrollView.reflectScrolledClipView(clip)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scrollView)
            return true
        }
        #endif

        private func readerScrolled() {
            guard let clip = scrollView?.contentView, let document = clip.documentView else { return }
            // A flipped document grows downward (y = 0 is the top).
            let toBottom = clip.isFlipped
                ? document.frame.maxY - clip.bounds.maxY
                : clip.bounds.minY - document.frame.minY
            onChange?(toBottom <= tolerance)
        }
    }
}

#if DEBUG
@MainActor
enum LiveScrollDebug {
    /// QA: the live page scrolled to its top as a reader would.
    static func scrollPageToTop() -> Bool {
        ScrollFollowProbe.ProbeView.current?.debugScrollToTop() ?? false
    }
}
#endif
