import AppKit
import AVFoundation
import QuartzCore
import XCTest
@testable import OpenSuperWhisper

/// The waveform must slide at one steady speed although audio arrives in
/// bursts and the main thread is sometimes late.
final class WaveformScrollTests: XCTestCase {
    private let bar = 1 / WaveformScroll.barsPerSecond

    /// Audio the way the system delivers it: a burst every 100 ms holding the
    /// bars completed since the last one, handed over `lateness()` seconds late.
    private func feed(_ scroll: inout WaveformScroll, from start: Double, seconds: Double,
                      lateness: (Int) -> Double, eachBurst: (Double, WaveformScroll) -> Void = { _, _ in }) {
        var delivered = 0
        var burst = 1
        while Double(burst) * 0.1 <= seconds {
            let captured = Int((Double(burst) * 0.1 / bar).rounded(.down))
            let time = start + Double(burst) * 0.1 + lateness(burst)
            if captured > delivered {
                scroll.add(captured - delivered, at: time)
                delivered = captured
            }
            eachBurst(time, scroll)
            burst += 1
        }
    }

    func testWaitsForARunwayBeforeMoving() {
        var scroll = WaveformScroll()
        scroll.add(1, at: 0)
        XCTAssertEqual(scroll.motion.duration, 0)
        XCTAssertEqual(scroll.position(at: 5), 0, "one bar is not enough to start sliding")
        scroll.add(2, at: 0.1)
        XCTAssertGreaterThan(scroll.motion.duration, 0)
        XCTAssertEqual(scroll.motion.from, 0)
        XCTAssertEqual(scroll.motion.to, 3)
        XCTAssertEqual(scroll.position(at: 0.1 + bar), 1, accuracy: 0.001, "one bar per slice of audio")
    }

    func testSteadyAudioNeverStopsOrSkips() {
        var scroll = WaveformScroll()
        var generator = SystemRandomNumberGenerator()
        var speeds: [Double] = []
        var last: (time: Double, position: Double)?
        feed(&scroll, from: 0, seconds: 60, lateness: { _ in Double.random(in: 0...0.04, using: &generator) }) { time, scroll in
            let position = scroll.position(at: time)
            if let last, time > last.time, scroll.motion.duration > 0 {
                XCTAssertGreaterThanOrEqual(position, last.position, "the strip never moves backwards")
            }
            last = (time, position)
            if scroll.motion.duration > 0 {
                speeds.append((scroll.motion.to - scroll.motion.from) / scroll.motion.duration)
            }
        }
        XCTAssertEqual(scroll.total, 900)
        XCTAssertEqual(scroll.stops, 0)
        XCTAssertEqual(scroll.skips, 0)
        XCTAssertGreaterThan(scroll.lowestRunway, 0.5, "a late burst must not use up the runway")
        let slowest = try! XCTUnwrap(speeds.min())
        let fastest = try! XCTUnwrap(speeds.max())
        XCTAssertGreaterThanOrEqual(slowest, WaveformScroll.barsPerSecond * WaveformScroll.speedRange.lowerBound - 0.001)
        XCTAssertLessThanOrEqual(fastest, WaveformScroll.barsPerSecond * WaveformScroll.speedRange.upperBound + 0.001)
        // Settled: the speed stays close to one bar per slice.
        let settled = speeds.suffix(300)
        XCTAssertLessThan(settled.max()! - settled.min()!, WaveformScroll.barsPerSecond * 0.2)
    }

    func testPositionIsContinuousWhenBarsArrive() {
        var scroll = WaveformScroll()
        feed(&scroll, from: 0, seconds: 3, lateness: { _ in 0 })
        let before = scroll.position(at: 3.05)
        scroll.add(2, at: 3.05)
        XCTAssertEqual(scroll.motion.from, before, accuracy: 0.0001)
        XCTAssertEqual(scroll.position(at: 3.05), before, accuracy: 0.0001)
    }

    func testRecoversFromABlockedMainThread() {
        var scroll = WaveformScroll()
        feed(&scroll, from: 0, seconds: 5, lateness: { _ in 0 })
        XCTAssertEqual(scroll.stops, 0)
        // Nothing reaches the strip for 0.5 s: it uses up its runway and stops.
        let missed = Int((0.5 / bar).rounded(.down))
        scroll.add(missed, at: 5.5)
        XCTAssertEqual(scroll.stops, 1)
        XCTAssertEqual(scroll.skips, 0, "half a second is caught up with, not skipped")
        // Then it runs a little faster until the runway is back to normal.
        var runways: [Double] = []
        feed(&scroll, from: 5.5, seconds: 6, lateness: { _ in 0 }) { time, scroll in
            runways.append(Double(scroll.total) - scroll.position(at: time))
        }
        XCTAssertEqual(scroll.stops, 1)
        XCTAssertLessThan(runways.last!, WaveformScroll.settledRunway + 1.5)
        XCTAssertGreaterThan(runways.last!, 1)
    }

    func testSkipsAheadAfterALongGap() {
        var scroll = WaveformScroll()
        feed(&scroll, from: 0, seconds: 2, lateness: { _ in 0 })
        scroll.add(60, at: 6) // four seconds of audio at once
        XCTAssertEqual(scroll.skips, 1)
        XCTAssertEqual(scroll.motion.from, Double(scroll.total) - WaveformScroll.settledRunway, accuracy: 0.0001)
        XCTAssertEqual(scroll.motion.to, Double(scroll.total))
    }

    func testPauseLetsTheStripRunOutThenWaitsAgain() {
        var scroll = WaveformScroll()
        feed(&scroll, from: 0, seconds: 2, lateness: { _ in 0 })
        // Paused: no audio. The strip shows what it has and rests.
        XCTAssertEqual(scroll.position(at: 4), Double(scroll.total))
        scroll.add(1, at: 4)
        XCTAssertEqual(scroll.motion.duration, 0, "resumed: waits for a runway again")
        XCTAssertEqual(scroll.position(at: 4.5), Double(scroll.total - 1))
        scroll.add(2, at: 4.1)
        XCTAssertGreaterThan(scroll.motion.duration, 0)
    }
}

final class LevelSlicerTests: XCTestCase {
    private func consume(_ slicer: inout LevelSlicer, _ samples: [Float]) -> [Float] {
        samples.withUnsafeBufferPointer { slicer.consume($0) }
    }

    func testOneLevelPerSliceHoweverTheAudioIsCut() {
        var slicer = LevelSlicer(sampleRate: 44_100)
        XCTAssertEqual(slicer.framesPerSlice, 2_940)
        var levels = 0
        // The microphone tap delivers about 100 ms at a time: 1.5 slices.
        for _ in 0..<20 { levels += consume(&slicer, [Float](repeating: 0.1, count: 4_410)).count }
        XCTAssertEqual(levels, 20 * 4_410 / 2_940)
        // A single huge buffer gives the same number of levels.
        var whole = LevelSlicer(sampleRate: 44_100)
        XCTAssertEqual(consume(&whole, [Float](repeating: 0.1, count: 20 * 4_410)).count, levels)
    }

    func testLevelsFollowLoudness() {
        var slicer = LevelSlicer(sampleRate: 16_000, slicesPerSecond: 10)
        XCTAssertEqual(consume(&slicer, [Float](repeating: 0, count: 1_600)), [0])
        // A constant 0.0316 is -30 dBFS: the middle of the -55…-5 dB scale.
        let middle = consume(&slicer, [Float](repeating: 0.0316, count: 1_600))
        XCTAssertEqual(middle.count, 1)
        XCTAssertEqual(middle[0], 0.5, accuracy: 0.01)
        XCTAssertEqual(consume(&slicer, [Float](repeating: 1, count: 1_600)), [1])
    }

    func testResetDropsTheUnfinishedSlice() {
        var slicer = LevelSlicer(sampleRate: 16_000, slicesPerSecond: 10)
        XCTAssertTrue(consume(&slicer, [Float](repeating: 1, count: 1_000)).isEmpty)
        slicer.reset()
        // Without the reset, 600 more frames would complete a loud slice.
        XCTAssertTrue(consume(&slicer, [Float](repeating: 0, count: 600)).isEmpty)
        XCTAssertEqual(consume(&slicer, [Float](repeating: 0, count: 1_000)), [0])
    }
}

@MainActor
final class WaveformFeedTests: XCTestCase {
    func testKeepsRecentLevelsForStripsThatAppearLater() {
        let feed = WaveformFeed()
        XCTAssertEqual(feed.level(at: -1), 0)
        XCTAssertEqual(feed.level(at: 0), 0, "nothing recorded yet draws as a dot")
        feed.receive([0.2, 0.4], at: 0)
        feed.receive([0.6], at: 0.1)
        XCTAssertEqual(feed.scroll.total, 3)
        XCTAssertEqual(feed.level(at: 0), 0.2)
        XCTAssertEqual(feed.level(at: 2), 0.6)
        XCTAssertEqual(feed.level(at: 3), 0, "not recorded yet")
        // More than it keeps: the oldest are forgotten, the newest stay right.
        feed.receive((0..<200).map { Float($0) / 200 }, at: 0.2)
        XCTAssertEqual(feed.level(at: 202), 199.0 / 200)
        XCTAssertEqual(feed.level(at: 203 - WaveformFeed.capacity), Float(200 - WaveformFeed.capacity) / 200)
        XCTAssertEqual(feed.level(at: 202 - WaveformFeed.capacity), 0)
        feed.reset()
        XCTAssertEqual(feed.scroll.total, 0)
        XCTAssertEqual(feed.level(at: 0), 0)
    }

    func testPausedBarsStayGrey() {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
                let grey = WaveformStripView.barColor(for: .secondaryLabelColor)
                XCTAssertLessThan(grey.alpha, 0.6, "paused bars are lighter than a label")
                XCTAssertGreaterThan(grey.alpha, 0.3)
                XCTAssertEqual(WaveformStripView.barColor(for: .systemRed).alpha, 0.85, accuracy: 0.01)
            }
        }
    }

    func testAStripShowsTheFeedWithoutAWindow() {
        // Layout and bar placement must not depend on being on screen.
        let feed = WaveformFeed()
        let strip = WaveformStripView(feed: feed, barWidth: 2.5, spacing: 2, tint: .systemRed)
        strip.frame = NSRect(x: 0, y: 0, width: 97, height: 14)
        feed.add(strip)
        feed.receive([0.5, 1, 0.25], at: CACurrentMediaTime())
        feed.receive((0..<300).map { _ in 0.5 }, at: CACurrentMediaTime()) // far more than fits
        feed.remove(strip)
        XCTAssertEqual(feed.scroll.total, 303)
    }
}

/// The speech model is let go while nothing needs it and loaded again on demand.
@MainActor
final class IdleModelTests: XCTestCase {
    private let selection = TranscriptionService.EngineSelection(engine: "A", modelPath: nil, modelVersion: "v3")
    private let url = URL(fileURLWithPath: "/unused.wav")
    private var savedDelay: TimeInterval = 0

    override func setUp() async throws {
        savedDelay = TranscriptionService.idleUnloadDelay
        TranscriptionService.idleUnloadDelay = 0.15
    }

    override func tearDown() async throws {
        TranscriptionService.idleUnloadDelay = savedDelay
    }

    private func wait(_ what: String, until condition: () async -> Bool) async throws {
        for _ in 0..<300 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("Timed out waiting for: \(what)")
    }

    func testDoesNotLoadUntilNeededWhenAsked() async throws {
        let gate = EngineLoadGate()
        let service = TranscriptionService(selection: selection, loadsNow: false, engineLoader: { try await gate.load($0) })
        try await Task.sleep(nanoseconds: 50_000_000)
        var count = await gate.count
        XCTAssertEqual(count, 0)
        XCTAssertFalse(service.isEngineLoaded)
        XCTAssertFalse(service.isLoading)
        service.ensureEngineLoaded()
        XCTAssertTrue(service.isLoading)
        service.ensureEngineLoaded() // a second request does not load twice
        try await wait("the loader to be called") { await gate.hasRequest("A") }
        count = await gate.count
        XCTAssertEqual(count, 1)
        await gate.finish("A", result: .success(NamedTestEngine("ready")))
        try await wait("the engine") { service.isEngineLoaded }
    }

    func testIdleModelIsLetGoAndLoadedAgainForTheNextTranscription() async throws {
        let gate = EngineLoadGate()
        let service = TranscriptionService(selection: selection, engineLoader: { try await gate.load($0) })
        try await wait("the first load") { await gate.hasRequest("A") }
        await gate.finish("A", result: .success(NamedTestEngine("first")))
        try await wait("the engine") { service.isEngineLoaded }

        try await wait("the idle model to be let go") { !service.isEngineLoaded }
        XCTAssertFalse(service.isLoading)
        XCTAssertNil(service.loadingError)

        let task = Task { try await service.transcribeAudio(url: url, settings: Settings()) }
        try await wait("the model to be loaded again") { await gate.hasRequest("A") }
        let count = await gate.count
        XCTAssertEqual(count, 2)
        await gate.finish("A", result: .success(NamedTestEngine("second")))
        let text = try await task.value
        XCTAssertEqual(text, "second")
        XCTAssertTrue(service.isEngineLoaded, "kept for a while after the transcription")
        try await wait("it to be let go again") { !service.isEngineLoaded }
    }

    func testUseKeepsTheModel() async throws {
        TranscriptionService.idleUnloadDelay = 0.3
        let gate = EngineLoadGate()
        let service = TranscriptionService(selection: selection, engineLoader: { try await gate.load($0) })
        try await wait("the first load") { await gate.hasRequest("A") }
        await gate.finish("A", result: .success(NamedTestEngine("ready")))
        try await wait("the engine") { service.isEngineLoaded }
        // A recording starts every 100 ms: the model stays.
        for _ in 0..<6 {
            try await Task.sleep(nanoseconds: 100_000_000)
            service.ensureEngineLoaded()
            XCTAssertTrue(service.isEngineLoaded)
        }
        let count = await gate.count
        XCTAssertEqual(count, 1)
    }

    func testAnEngineHandedInIsNeverLetGo() async throws {
        // It could not be loaded again: the service did not load it.
        let service = TranscriptionService(engine: NamedTestEngine("given"))
        _ = try await service.transcribeAudio(url: url, settings: Settings())
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(service.isEngineLoaded)
        let text = try await service.transcribeAudio(url: url, settings: Settings())
        XCTAssertEqual(text, "given")
    }

    func testAFailedLoadIsNotRetriedBehindTheUsersBack() async throws {
        let gate = EngineLoadGate()
        let service = TranscriptionService(selection: selection, engineLoader: { try await gate.load($0) })
        try await wait("the first load") { await gate.hasRequest("A") }
        await gate.finish("A", result: .failure(TranscriptionError.contextInitializationFailed))
        try await wait("the failure") { service.loadingError != nil }
        service.ensureEngineLoaded()
        try await Task.sleep(nanoseconds: 50_000_000)
        let count = await gate.count
        XCTAssertEqual(count, 1)
        XCTAssertFalse(service.isLoading)
    }
}

/// The note's audio player does its audio work off the main thread.
@MainActor
final class EditorAudioPlayerTests: XCTestCase {
    private func makeTone(seconds: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("player-test-\(UUID().uuidString).wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(seconds * 16_000)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        try file.write(from: buffer)
        return url
    }

    func testOpensTheFileInTheBackgroundAndSeeksAtOnce() async throws {
        let url = try makeTone(seconds: 12)
        defer { try? FileManager.default.removeItem(at: url) }
        let player = EditorAudioPlayer(url: url, duration: 11)
        XCTAssertEqual(player.duration, 11, "shows what the library knows until the file is open")
        XCTAssertTrue(player.isAvailable)
        for _ in 0..<300 where player.duration == 11 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(player.duration, 12, accuracy: 0.05)
        player.seek(to: 5)
        XCTAssertEqual(player.currentTime, 5)
        XCTAssertEqual(player.clock.time, 5)
        player.skip(-100)
        XCTAssertEqual(player.currentTime, 0)
        player.skip(100)
        XCTAssertEqual(player.currentTime, player.duration)
        player.rate = 3
        XCTAssertEqual(player.rate, 3)
        XCTAssertFalse(player.isPlaying)
    }

    func testAnUnreadableFileIsReported() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("not-audio-\(UUID().uuidString).wav")
        try Data("not audio".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let player = EditorAudioPlayer(url: url)
        for _ in 0..<300 where player.isAvailable { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(player.isAvailable)
        player.toggle() // must not start a timer or claim to play
        XCTAssertFalse(player.isPlaying)
    }

    func testSpeedMenuGoesUpToThreeTimes() {
        XCTAssertEqual(AudioBar.rateLabel(3), "3×")
        XCTAssertEqual(AudioBar.rateLabel(2.5), "2.5×")
        XCTAssertEqual(AudioBar.rateLabel(0.75), "0.75×")
        XCTAssertEqual(AudioBar.rates.last, 3)
        XCTAssertEqual(AudioBar.rates.first, 0.75)
    }
}
