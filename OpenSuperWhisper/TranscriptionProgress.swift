import AVFoundation
import Foundation

/// One progress value for the whole wait after a recording stops: loading the
/// speech model (it is let go while the app is idle), then converting and
/// decoding. Each stage gets the share of the bar that its expected time has
/// in the total, so the bar moves at an even pace from the first moment.
struct TranscriptionProgressPlan: Equatable {
    /// Share of the bar for loading the model; 0 when it is already loaded.
    let loadShare: Float
    let expectedLoad: TimeInterval

    init(needsLoad: Bool, expectedLoad: TimeInterval, expectedWork: TimeInterval) {
        let load = max(0.1, expectedLoad)
        let work = max(0.3, expectedWork)
        self.expectedLoad = load
        loadShare = needsLoad ? Float(load / (load + work)) : 0
    }

    /// While the model loads: even for the expected time, then slower and
    /// slower, so a load that takes longer than expected never looks finished.
    func whileLoading(elapsed: TimeInterval) -> Float {
        guard loadShare > 0 else { return 0 }
        let x = max(0, elapsed) / expectedLoad
        let fraction = x <= 1 ? 0.9 * x : 0.9 + 0.1 * (1 - 1 / x)
        return loadShare * Float(min(fraction, 0.995))
    }

    /// While the engine converts and decodes; `engine` is its own 0…1.
    func whileWorking(engine: Float) -> Float {
        loadShare + (1 - loadShare) * min(max(engine, 0), 1)
    }
}

/// How long the speech model took to load and how fast it transcribed last
/// time, per model: what the progress bar's shares are estimated from.
enum TranscriptionPace {
    static let defaultLoadSeconds: TimeInterval = 4
    static let defaultSpeed: Double = 25

    /// Unit tests run inside the app: they must not write into its preferences.
    private static let isTesting = NSClassFromString("XCTestCase") != nil
    private static var memory: [String: Double] = [:]
    private static let lock = NSLock()

    private static func value(_ key: String) -> Double? {
        lock.lock(); defer { lock.unlock() }
        if isTesting { return memory[key] }
        let stored = UserDefaults.standard.double(forKey: key)
        return stored > 0 ? stored : nil
    }

    private static func store(_ value: Double, _ key: String) {
        lock.lock(); defer { lock.unlock() }
        if isTesting { memory[key] = value } else { UserDefaults.standard.set(value, forKey: key) }
    }

    static func loadSeconds(for model: String) -> TimeInterval {
        value("paceLoadSeconds.\(model)") ?? defaultLoadSeconds
    }

    /// Seconds of audio transcribed per second.
    static func speed(for model: String) -> Double {
        value("paceSpeed.\(model)") ?? defaultSpeed
    }

    static func noteLoad(seconds: TimeInterval, for model: String) {
        guard seconds.isFinite, seconds > 0 else { return }
        store(min(max(seconds, 0.1), 120), "paceLoadSeconds.\(model)")
    }

    /// Short clips say little about the speed (start-up dominates): ignored.
    static func noteWork(audioSeconds: TimeInterval, seconds: TimeInterval, for model: String) {
        guard audioSeconds >= 10, seconds > 0.05 else { return }
        store(min(max(audioSeconds / seconds, 0.5), 1_000), "paceSpeed.\(model)")
    }

    /// Length of an audio file, or nil when it cannot be read cheaply.
    static func audioSeconds(of url: URL) -> TimeInterval? {
        guard let file = try? AVAudioFile(forReading: url), file.processingFormat.sampleRate > 0 else { return nil }
        return Double(file.length) / file.processingFormat.sampleRate
    }
}
