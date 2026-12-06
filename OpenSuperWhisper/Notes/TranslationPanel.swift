import SwiftUI
import Translation

// MARK: - Languages

enum TranslationLanguages {
    /// Target languages, named in their own language like Apple's pickers.
    static let all: [(id: String, name: String)] = [
        ("en", "English"),
        ("zh-Hant", "繁體中文"),
        ("zh-Hans", "简体中文"),
        ("ja", "日本語"),
        ("ko", "한국어"),
        ("es", "Español"),
        ("fr", "Français"),
        ("de", "Deutsch"),
    ]

    static func name(_ id: String) -> String {
        all.first { $0.id == id }?.name ?? localizedName(id)
    }

    /// In the interface language ("English", "英文"), for sentences.
    static func localizedName(_ id: String) -> String {
        Locale.current.localizedString(forIdentifier: id) ?? id
    }
}

// MARK: - Controller

/// Runs a translation: plans the mixed-language text, checks the language
/// packs before anything can show Apple's download sheet, then translates
/// with one session per detected source language. It lives on the page, so a
/// translation keeps going when you switch tabs.
@MainActor
final class TranslationController: ObservableObject {
    enum Phase: Equatable {
        case idle
        case downloading
        case translating(Double)
        case failed(String)
    }

    enum Packs: Equatable {
        case unknown
        case ready
        /// Source languages whose pack (or the target's) still has to download.
        case missing([String])
    }

    @Published var target: String = ""
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var packs: Packs = .unknown
    /// Sources this Mac cannot translate into the target; their text stays as is.
    @Published private(set) var unsupported: [String] = []
    /// A `TranslationSession.Configuration` (macOS 15), boxed so the class
    /// itself stays available on macOS 14.
    @Published private(set) var sessionConfiguration: Any?

    private enum Job { case download, translate }
    private var job: Job = .translate
    private var queue: [String] = []
    private var currentSource: String?
    private var plan: TranslationPlan?
    private var results: [Int: String] = [:]
    /// Which pieces of the plan make up which sentence.
    private var rows: [SentenceRow] = []
    /// Translations kept from before (sentences that did not change).
    private var known: [String: String] = [:]

    struct SentenceRow: Equatable {
        var key: String
        var pieces: Range<Int>
    }

    /// One plan for every sentence that has no translation yet.
    nonisolated static func sentencePlan(_ text: String, target: String, known: [String: String]) -> (plan: TranslationPlan, rows: [SentenceRow]) {
        var pieces: [TranslationPlan.Piece] = []
        var rows: [SentenceRow] = []
        var seen = Set<String>()
        let source = text as NSString
        for sentence in NoteSentences.split(text) {
            let key = SentenceTranslations.key(source.substring(with: sentence.range))
            guard !key.isEmpty, known[key] == nil, seen.insert(key).inserted else { continue }
            let part = TranslationPlanner.plan(key, target: target).pieces
            rows.append(SentenceRow(key: key, pieces: pieces.count..<pieces.count + part.count))
            pieces += part
        }
        return (TranslationPlan(target: target, pieces: pieces), rows)
    }

    /// Each sentence's translation, put together from its pieces.
    nonisolated static func sentences(of plan: TranslationPlan, rows: [SentenceRow], results: [Int: String]) -> [String: String] {
        var pairs: [String: String] = [:]
        for row in rows {
            let part = TranslationPlan(target: plan.target, pieces: Array(plan.pieces[row.pieces]))
            var local: [Int: String] = [:]
            for index in row.pieces { if let text = results[index] { local[index - row.pieces.lowerBound] = text } }
            pairs[row.key] = part.assemble(local).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return pairs
    }

    /// The same, once the typing has stopped for a moment.
    func translateNewSentencesSoon() {
        soon?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.translateNewSentences() }
        soon = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.typingPause, execute: work)
    }
    static let typingPause: TimeInterval = 1.2
    private var soon: DispatchWorkItem?
    /// The transcript the running translation was planned for.
    private var translatedText: String?

    /// Translates the sentences added or corrected since the last time, if
    /// the note has a translation. Never asks for a download by itself.
    func translateNewSentences() {
        guard let model, !isBusy, !model.sentenceTranslations.pairs.isEmpty,
              model.sentenceTranslations.language == target else { return }
        if case .missing = packs { return }
        let text = model.transcript as NSString
        let pairs = model.sentenceTranslations.pairs
        let isMissing = NoteSentences.split(model.transcript).contains {
            pairs[SentenceTranslations.key(text.substring(with: $0.range))] == nil
        }
        if isMissing { translate() }
    }
    private var translateAfterDownload = false
    private weak var model: NoteEditorModel?
    private var availabilityTask: Task<Void, Never>?

    #if DEBUG
    /// Screenshots of states that need a real session (`-LSDebugTranslatePhase`).
    func debugShow(phase: Phase, unsupported: [String] = []) {
        self.phase = phase
        self.unsupported = unsupported
    }
    #endif

    var isBusy: Bool {
        switch phase {
        case .downloading, .translating: return true
        default: return false
        }
    }

    var progress: Double {
        if case .translating(let value) = phase { return value }
        return 0
    }

    static var isAvailable: Bool {
        if #available(macOS 15.0, *) { return true }
        return false
    }

    func attach(_ model: NoteEditorModel) {
        self.model = model
        if target.isEmpty {
            target = model.translationLanguage.isEmpty
                ? (TranslationPlanner.dominantIsChinese(model.transcript) ? "en" : "zh-Hant")
                : model.translationLanguage
        }
    }

    // MARK: Availability

    /// Which language packs the current transcript needs, checked quietly.
    func refreshAvailability() {
        guard let model, #available(macOS 15.0, *) else { return }
        let text = model.transcript
        let target = self.target
        availabilityTask?.cancel()
        availabilityTask = Task {
            let plan = await Task.detached(priority: .userInitiated) {
                TranslationPlanner.plan(text, target: target)
            }.value
            guard !Task.isCancelled else { return }
            let (missing, unsupported) = await Self.check(plan.sourceLanguages, target: target)
            guard !Task.isCancelled, self.target == target else { return }
            self.plan = plan
            self.unsupported = unsupported
            self.packs = missing.isEmpty ? .ready : .missing(missing)
        }
    }

    @available(macOS 15.0, *)
    private static func check(_ sources: [String], target: String) async -> (missing: [String], unsupported: [String]) {
        let availability = LanguageAvailability()
        var missing: [String] = []
        var unsupported: [String] = []
        for source in sources {
            switch await availability.status(from: Locale.Language(identifier: source), to: Locale.Language(identifier: target)) {
            case .installed: break
            case .supported: missing.append(source)
            case .unsupported: unsupported.append(source)
            @unknown default: unsupported.append(source)
            }
        }
        return (missing, unsupported)
    }

    // MARK: Actions

    /// Downloads missing packs (Apple's sheet appears now, because you asked),
    /// then translates.
    func download() {
        guard case .missing(let sources) = packs, !sources.isEmpty else { return }
        job = .download
        queue = sources
        translateAfterDownload = true
        phase = .downloading
        advance()
    }

    /// Translate or Download, pressed where the tab shows no translation. A
    /// note translated by 1.0.1 holds its translation as one text, perhaps
    /// corrected by hand, which this tab does not show: the new translation
    /// replaces it in the note and in its file, so that is asked first.
    func startFromNothing(download: Bool = false) {
        let start = { [weak self] in
            guard let self else { return }
            if download { self.download() } else { self.translate() }
        }
        guard let model, model.sentenceTranslations.pairs.isEmpty,
              !model.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            start()
            return
        }
        DialogCenter.shared.present(.init(
            title: String(localized: "Replace the earlier translation?"),
            message: String(localized: "This note has a translation made by an earlier version of LiteScribe. It is still in the note’s Markdown file, and the new translation will replace it."),
            confirmTitle: String(localized: "Translate"),
            onConfirm: start
        ))
    }

    /// Translates the sentences that have no translation in the target
    /// language yet; all of them with `force` (Retranslate).
    func translate(force: Bool = false) {
        guard let model, #available(macOS 15.0, *) else { return }
        if case .missing = packs { download(); return }
        let text = model.transcript
        let target = self.target
        let known = force || model.sentenceTranslations.language != target ? [:] : model.sentenceTranslations.pairs
        phase = .translating(0)
        results = [:]
        translatedText = text
        Task {
            let (plan, rows) = await Task.detached(priority: .userInitiated) {
                Self.sentencePlan(text, target: target, known: known)
            }.value
            let (missing, unsupported) = await Self.check(plan.sourceLanguages, target: target)
            guard case .translating = self.phase, self.target == target else { return }
            self.plan = plan
            self.rows = rows
            self.known = known
            self.unsupported = unsupported
            if !missing.isEmpty {
                // Never let the system sheet appear by surprise.
                self.packs = .missing(missing)
                self.phase = .idle
                return
            }
            self.packs = .ready
            self.job = .translate
            self.queue = plan.sourceLanguages.filter { !unsupported.contains($0) }
            self.advance()
        }
    }

    func cancel() {
        queue = []
        currentSource = nil
        sessionConfiguration = nil
        translateAfterDownload = false
        phase = .idle
    }

    private func advance() {
        guard #available(macOS 15.0, *) else { return }
        guard !queue.isEmpty else {
            currentSource = nil
            sessionConfiguration = nil
            finishJob()
            return
        }
        let source = queue.removeFirst()
        currentSource = source
        var configuration = TranslationSession.Configuration(
            source: Locale.Language(identifier: source),
            target: Locale.Language(identifier: target)
        )
        if let current = sessionConfiguration as? TranslationSession.Configuration, current == configuration {
            configuration = current
            configuration.invalidate()
        }
        sessionConfiguration = configuration
    }

    private func finishJob() {
        switch job {
        case .download:
            phase = .idle
            packs = .unknown
            if translateAfterDownload {
                translateAfterDownload = false
                translate()
            } else {
                refreshAvailability()
            }
        case .translate:
            guard let plan, let model, case .translating = phase else { return }
            var value = SentenceTranslations(language: target, pairs: known)
            value.pairs.merge(Self.sentences(of: plan, rows: rows, results: results)) { _, new in new }
            // The note may have been corrected meanwhile: keep what still fits.
            let fitted = value.fitted(to: model.transcript)
            model.setSentenceTranslations(fitted.kept)
            model.translation = fitted.whole
            model.translationLanguage = target
            phase = .idle
            // Sentences typed while this ran were not in its plan.
            if translatedText != model.transcript { translateNewSentences() }
        }
    }

    /// Called from `.translationTask` with a session for `currentSource`.
    @available(macOS 15.0, *)
    func run(_ session: TranslationSession) async {
        guard let source = currentSource else { return }
        do {
            switch job {
            case .download:
                try await session.prepareTranslation()
            case .translate:
                guard let plan else { return }
                let requests = plan.requests(for: source).map {
                    TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.index))
                }
                let total = Double(max(1, plan.translationCount))
                for try await response in session.translate(batch: requests) {
                    guard currentSource == source else { return }
                    if let id = response.clientIdentifier.flatMap(Int.init) { results[id] = response.targetText }
                    phase = .translating(Double(results.count) / total)
                }
            }
            guard currentSource == source else { return }
            DispatchQueue.main.async { self.advance() }
        } catch {
            guard currentSource == source else { return }
            queue = []
            currentSource = nil
            sessionConfiguration = nil
            if job == .download {
                // Closing Apple's sheet is not an error worth a message.
                phase = .idle
                translateAfterDownload = false
                refreshAvailability()
            } else {
                phase = .failed(String(localized: "Translation failed: \(error.localizedDescription)"))
            }
        }
    }
}

/// Hosts the translation session on the page (not inside a tab), so it
/// survives tab switches.
struct TranslationSessionHost: ViewModifier {
    @ObservedObject var controller: TranslationController

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.translationTask(controller.sessionConfiguration as? TranslationSession.Configuration) { session in
                await controller.run(session)
            }
        } else {
            content
        }
    }
}

// MARK: - Panel

/// The Translation tab.
/// - No translation yet: a calm, centered empty state with the target
///   language and one Translate button. The source is always detected.
/// - Translating: progress in the same place, with Cancel.
/// - Translated: the note itself, a sentence to a line, each translation
///   under its sentence (see `page`).
struct TranslationPanel: View {
    @ObservedObject var model: NoteEditorModel
    @ObservedObject var controller: TranslationController
    var font: NSFont = NoteTextFont.monospaced.font(size: 17)
    var maxTextWidth: CGFloat = NoteTextStyle.column
    var horizontalInset: CGFloat = NoteTextStyle.gutter
    var isCompact = false

    var body: some View {
        Group {
            if !TranslationController.isAvailable {
                unavailable
            } else if model.sentenceTranslations.pairs.isEmpty {
                TranslationEmptyState(model: model, controller: controller, isCompact: isCompact)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            } else {
                page
            }
        }
        .background(LS.page)
        .onAppear {
            controller.attach(model)
            controller.refreshAvailability()
            controller.translateNewSentences()
        }
        // What was typed is translated once the typing has stopped.
        .onChange(of: model.transcript) { _, _ in controller.translateNewSentencesSoon() }
        .onChange(of: model.isLocked) { _, locked in
            if !locked { controller.translateNewSentences() }
        }
    }

    /// The note itself, in the same editor as the Transcript tab: select,
    /// type, highlight and undo as there. Here it stands one sentence to a
    /// line, each translation on its tint under its sentence, so what was
    /// said and what was translated never get mixed up.
    private var page: some View {
        VStack(spacing: 0) {
            if model.isLocked {
                TranscribingBanner(recording: model.recording, isPartial: model.partial != nil)
                    .frame(maxWidth: maxTextWidth)
                    .padding(.horizontal, horizontalInset)
                    .padding(.top, 14)
            }
            NoteTextEditor(
                note: Binding(get: { model.content }, set: { model.typed($0) }),
                isEditable: !model.isLocked,
                handle: model.transcriptHandle,
                font: font,
                accessibilityLabel: String(localized: "Transcript with translation"),
                maxTextWidth: maxTextWidth,
                horizontalInset: horizontalInset,
                verticalInset: NoteTextStyle.topInset,
                lineHeight: NoteTextStyle.lineHeight,
                translations: model.sentenceTranslations
            )
        }
    }

    private var unavailable: some View {
        VStack(spacing: 8) {
            Image(systemName: "character.bubble")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(LS.mutedInk)
            Text("Translation needs macOS 15 or later.")
                .font(.system(size: 13))
                .foregroundStyle(LS.mutedInk)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Paragraph-sized pieces keep the structure and stay well inside request limits.
    static func chunks(of text: String) -> [String] {
        NoteExporter.paragraphs(text, minimumLength: 300, respectExistingBreaks: false)
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

/// Icon, one line, target language and Translate. Language packs are checked
/// first: a missing pack shows our own line with Download.
struct TranslationEmptyState: View {
    @ObservedObject var model: NoteEditorModel
    @ObservedObject var controller: TranslationController
    var isCompact = false

    private var hasTranscript: Bool {
        !model.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "character.bubble")
                .font(.system(size: isCompact ? 20 : 24, weight: .light))
                .foregroundStyle(LS.mutedInk)
                .padding(.bottom, 12)
                .accessibilityHidden(true)
            Text("Translate this note")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(LS.ink)
                .padding(.bottom, 4)
            Text(hasTranscript
                 ? String(localized: "Mixed Chinese and English is translated in full, on this Mac.")
                 : String(localized: "There is no transcript to translate yet."))
                .font(.system(size: 12.5))
                .foregroundStyle(LS.mutedInk)
                .multilineTextAlignment(.center)
                .padding(.bottom, 16)

            switch controller.phase {
            case .translating, .downloading:
                TranslationProgressRow(controller: controller)
                    .frame(maxWidth: 260)
            default:
                HStack(spacing: 8) {
                    TargetLanguageMenu(controller: controller)
                    if case .missing = controller.packs {
                        Button("Download") { controller.startFromNothing(download: true) }
                            .buttonStyle(PillButtonStyle())
                            .help("Downloads the language once; translating then runs on this Mac")
                    } else {
                        Button("Translate") { controller.startFromNothing() }
                            .buttonStyle(PillButtonStyle())
                            .disabled(!hasTranscript || model.isLocked)
                    }
                }
                TranslationStatusLine(controller: controller)
                    .padding(.top, 10)
            }
        }
        .padding(24)
        .frame(maxWidth: 440)
    }
}

/// "English pack needed", unsupported languages, or an error. One quiet line.
struct TranslationStatusLine: View {
    @ObservedObject var controller: TranslationController

    var body: some View {
        Group {
            if case .failed(let message) = controller.phase {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Color(nsColor: NoteTextColors.warning))
            } else if case .missing = controller.packs {
                Text("\(TranslationLanguages.localizedName(controller.target)) language pack needed (downloads once)")
                    .foregroundStyle(LS.mutedInk)
            } else if !controller.unsupported.isEmpty {
                Text("\(controller.unsupported.map(TranslationLanguages.localizedName).joined(separator: ", ")) can't be translated on this Mac and stays as is.")
                    .foregroundStyle(LS.mutedInk)
            }
        }
        .font(.system(size: 11.5))
        .multilineTextAlignment(.center)
    }
}

/// Target language as a quiet chip. In a translated note, picking another
/// language retranslates (asking first if the translation was edited).
struct TargetLanguageMenu: View {
    @ObservedObject var controller: TranslationController
    var onChange: ((String) -> Void)?

    var body: some View {
        LSMenu(title: TranslationLanguages.name(controller.target)) {
            ForEach(TranslationLanguages.all, id: \.id) { language in
                Toggle(language.name, isOn: Binding(
                    get: { controller.target == language.id },
                    set: { isOn in
                        guard isOn, controller.target != language.id else { return }
                        controller.target = language.id
                        controller.refreshAvailability()
                        onChange?(language.id)
                    }
                ))
            }
        }
        .help("Translate into")
        .accessibilityLabel("Target language")
        .disabled(controller.isBusy)
    }
}

/// Thin accent bar, "Translating… 40%" and Cancel.
struct TranslationProgressRow: View {
    @ObservedObject var controller: TranslationController
    var showsBar = true

    var body: some View {
        VStack(spacing: 8) {
            if showsBar {
                ThinProgressBar(value: controller.phase == .downloading ? nil : controller.progress)
                    .frame(height: 3)
            }
            HStack(spacing: 8) {
                Text(label)
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(LS.mutedInk)
                    .contentTransition(.numericText())
                Button("Cancel") { controller.cancel() }
                    .buttonStyle(QuietButtonStyle(minSize: 24, horizontalPadding: 8))
            }
        }
    }

    private var label: String {
        if controller.phase == .downloading { return String(localized: "Downloading language…") }
        return String(localized: "Translating… \(Int((controller.progress * 100).rounded()))%")
    }
}

/// A 3 pt capsule in the accent; indeterminate (nil) shows a soft pulse.
struct ThinProgressBar: View {
    var value: Double?

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(LS.hairline)
                if let value {
                    Capsule()
                        .fill(LS.accent)
                        .frame(width: max(3, proxy.size.width * min(max(value, 0), 1)))
                        .animation(LS.easeOut(0.25), value: value)
                } else {
                    // Indeterminate: a pulse run by Core Animation (see `PulsingFill`).
                    PulsingFill(color: NoteTextColors.accent, alpha: 0.55, dimmed: 0.45)
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue(value.map { "\(Int($0 * 100))%" } ?? "")
    }
}
