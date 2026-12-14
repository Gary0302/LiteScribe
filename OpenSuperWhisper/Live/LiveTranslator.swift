import SwiftUI
import Translation

/// Translates the finished sentences of the live preview, one by one, with
/// Apple's on-device translation (measured on a MacBook Neo: ~0.05 s a
/// sentence after the first). On macOS 15 a translation session only exists
/// inside a SwiftUI view, so the live views host it (`LiveTranslationHost`):
/// the main window's live page and the mini recorder's captions. Whichever is
/// on screen does the work; with neither, sentences wait until one appears.
@MainActor
final class LiveTranslator: ObservableObject {
    struct Job {
        let id: Int
        let text: String
        let source: String
        let target: String
        let done: (Int, String) -> Void
    }

    struct Pair: Hashable {
        let source: String
        let target: String
    }

    enum PackStatus { case installed, supported, unsupported }

    /// The session the hosts open (one language pair at a time): a
    /// `TranslationSession.Configuration` (macOS 15), boxed so this class
    /// stays available on macOS 14, where there is no live translation.
    @Published private(set) var configuration: Any?
    /// A language pack has to be downloaded first (asked for in the main window).
    @Published private(set) var missingPack: Pair?

    private var current: Pair?
    private var jobs: [Job] = []
    private var status: [Pair: PackStatus] = [:]
    private var checking: Set<Pair> = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var downloadRequested = false
    private var generation = 0

    /// A new recording: forget the previous one's sentences.
    func reset() {
        generation += 1
        jobs = []
        current = nil
        configuration = nil
        missingPack = nil
        downloadRequested = false
        wake()
    }

    func enqueue(_ sentence: LiveSentence, done: @escaping (Int, String) -> Void) {
        guard #available(macOS 15.0, *), AppPreferences.shared.liveTranslation,
              let target = LiveTranslationChoice.target(for: sentence.text, setting: AppPreferences.shared.liveTranslationTarget)
        else { return }
        switch TranslationPlanner.action(for: sentence.text, target: target) {
        case .keep:
            return
        case .convert(let toTraditional):
            done(sentence.id, (toTraditional ? ChineseScript.traditional : .simplified).convert(sentence.text))
        case .translate(let source):
            jobs.append(Job(id: sentence.id, text: sentence.text, source: source, target: target, done: done))
            schedule()
        }
    }

    /// The main window's button: download the missing pack (Apple's sheet).
    func downloadMissingPack() {
        guard let pair = missingPack else { return }
        downloadRequested = true
        open(pair)
    }

    // MARK: Choosing the session

    private func schedule() {
        guard let pair = jobs.first.map({ Pair(source: $0.source, target: $0.target) }) else { return }
        if pair == current, configuration != nil {
            wake()
            return
        }
        switch status[pair] {
        case .installed?:
            open(pair)
        case .supported?:
            missingPack = pair
        case .unsupported?:
            jobs.removeAll { Pair(source: $0.source, target: $0.target) == pair }
            schedule()
        default:
            check(pair)
        }
    }

    private func check(_ pair: Pair) {
        guard #available(macOS 15.0, *), !checking.contains(pair) else { return }
        checking.insert(pair)
        Task {
            let result = await LanguageAvailability().status(
                from: Locale.Language(identifier: pair.source), to: Locale.Language(identifier: pair.target))
            checking.remove(pair)
            switch result {
            case .installed: status[pair] = .installed
            case .supported: status[pair] = .supported
            default: status[pair] = .unsupported
            }
            schedule()
        }
    }

    private func open(_ pair: Pair) {
        guard #available(macOS 15.0, *) else { return }
        current = pair
        var configuration = TranslationSession.Configuration(
            source: Locale.Language(identifier: pair.source),
            target: Locale.Language(identifier: pair.target))
        if let existing = self.configuration as? TranslationSession.Configuration, existing == configuration {
            configuration = existing
            configuration.invalidate()
        }
        self.configuration = configuration
    }

    // MARK: Serving (called by the hosts)

    @available(macOS 15.0, *)
    func serve(_ session: TranslationSession, canAskForDownload: Bool) async {
        guard let pair = current else { return }
        let generation = self.generation
        if downloadRequested {
            guard canAskForDownload else { return }
            downloadRequested = false
            do {
                try await session.prepareTranslation()
                status[pair] = .installed
                if missingPack == pair { missingPack = nil }
            } catch {
                return
            }
        } else if status[pair] != .installed {
            return
        }
        while !Task.isCancelled, generation == self.generation, current == pair {
            if let index = jobs.firstIndex(where: { $0.source == pair.source && $0.target == pair.target }) {
                let job = jobs.remove(at: index)
                do {
                    let response = try await session.translate(job.text)
                    if generation == self.generation { job.done(job.id, response.targetText) }
                } catch {
                    // Cancelled (the view went away): someone else takes it.
                    if Task.isCancelled, generation == self.generation { jobs.insert(job, at: 0) }
                }
            } else if !jobs.isEmpty {
                schedule() // another language pair is next
                return
            } else {
                await waitForWork()
            }
        }
    }

    private func waitForWork() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { waiters.append($0) }
        } onCancel: {
            Task { @MainActor [weak self] in self?.wake() }
        }
    }

    private func wake() {
        let waiting = waiters
        waiters = []
        waiting.forEach { $0.resume() }
    }
}

/// Gives the live translator a session while this view is on screen.
struct LiveTranslationHost: ViewModifier {
    @ObservedObject var translator: LiveTranslator
    /// Only a regular window may show Apple's language-pack sheet.
    var canAskForDownload: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.translationTask(translator.configuration as? TranslationSession.Configuration) { session in
                await translator.serve(session, canAskForDownload: canAskForDownload)
            }
        } else {
            content
        }
    }
}
