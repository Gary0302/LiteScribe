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

    func translate() {
        guard let model, #available(macOS 15.0, *) else { return }
        if case .missing = packs { download(); return }
        let text = model.transcript
        let target = self.target
        phase = .translating(0)
        results = [:]
        Task {
            let plan = await Task.detached(priority: .userInitiated) {
                TranslationPlanner.plan(text, target: target)
            }.value
            let (missing, unsupported) = await Self.check(plan.sourceLanguages, target: target)
            guard case .translating = self.phase, self.target == target else { return }
            self.plan = plan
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
            let text = plan.assemble(results)
            model.translation = text
            model.translationLanguage = target
            Self.rememberMachineTranslation(text, for: model.id)
            phase = .idle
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

    // MARK: Edited translations

    private static let fingerprintsKey = "noteTranslationFingerprints"

    /// Remembers the machine translation, so Retranslate only asks before
    /// replacing a translation you have edited.
    static func rememberMachineTranslation(_ text: String, for id: UUID) {
        var all = UserDefaults.standard.dictionary(forKey: fingerprintsKey) as? [String: String] ?? [:]
        all[id.uuidString] = fingerprint(text)
        UserDefaults.standard.set(all, forKey: fingerprintsKey)
    }

    static func isEdited(_ text: String, for id: UUID) -> Bool {
        guard !text.isEmpty else { return false }
        let all = UserDefaults.standard.dictionary(forKey: fingerprintsKey) as? [String: String] ?? [:]
        return all[id.uuidString] != fingerprint(text)
    }

    /// FNV-1a: stable across launches, unlike `hashValue`.
    nonisolated static func fingerprint(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(hash, radix: 16)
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

/// The Translation tab (and the right column of Side by Side).
/// - No translation yet: a calm, centered empty state with the target
///   language and one Translate button. The source is always detected.
/// - Translating: progress in the same place, with Cancel.
/// - Translated: the editable translation fills the page like the transcript.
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
            } else if model.translation.isEmpty {
                TranslationEmptyState(model: model, controller: controller, isCompact: isCompact)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            } else {
                PlainTextEditor(
                    text: $model.translation,
                    handle: model.translationHandle,
                    font: font,
                    accessibilityLabel: String(localized: "Translation"),
                    maxTextWidth: maxTextWidth,
                    horizontalInset: horizontalInset,
                    verticalInset: NoteTextStyle.topInset,
                    lineHeight: NoteTextStyle.lineHeight,
                    paragraphSpacing: NoteTextStyle.paragraphSpacing
                )
            }
        }
        .background(LS.page)
        .onAppear {
            controller.attach(model)
            controller.refreshAvailability()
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
                        Button("Download") { controller.download() }
                            .buttonStyle(PillButtonStyle())
                            .help("Downloads the language once; translating then runs on this Mac")
                    } else {
                        Button("Translate") { controller.translate() }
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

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
                    Capsule()
                        .fill(LS.accent.opacity(pulse ? 0.55 : 0.25))
                        .onAppear {
                            guard !reduceMotion else { return }
                            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true }
                        }
                }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue(value.map { "\(Int($0 * 100))%" } ?? "")
    }
}
