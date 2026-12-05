#if DEBUG
import AppKit
import AVFoundation
import Foundation
import QuartzCore
import SwiftUI

/// DEBUG-only performance harness, so that changes to recording start, the
/// waveform, playback or the note list come with numbers instead of impressions.
///
///     -LSDebugPerf record|wave|idle|transcribe|askmic   scripted scenario, then quit
///     -LSDebugPerfLabel <name>                      report: /tmp/ls-perf/<name>.txt
///     -LSDebugPerfSeconds <n>                       length of each test recording (8)
///     -LSDebugPerfPing NO                           no main-thread ping (clean CPU numbers)
///     -LSDebugIdleUnload <n>                        let the idle speech model go after n seconds
///
/// `record` needs the microphone grant (`askmic` asks for it). What it records
/// is deleted again before the app quits, and it is never read.
///
/// The report lists, per phase, the app's CPU use, its memory, and how long the
/// main thread kept a block waiting (a "ping" every few milliseconds): anything
/// above 16.7 ms is a dropped frame. For every wait above 40 ms it also shows
/// where the main thread was, so a stall can be traced to its cause.

/// Reads where the main thread is, from another thread.
final class MainThreadStack: @unchecked Sendable {
    private let thread: thread_act_t
    private let stackTop: UInt
    private let stackBottom: UInt
    private static let capacity = 96
    private let frames = UnsafeMutablePointer<UInt>.allocate(capacity: MainThreadStack.capacity)

    /// Call on the main thread.
    init() {
        let me = pthread_self()
        thread = pthread_mach_thread_np(me)
        stackTop = UInt(bitPattern: pthread_get_stackaddr_np(me))
        stackBottom = stackTop - UInt(pthread_get_stacksize_np(me))
    }

    /// Return addresses, innermost first. Nothing is allocated while the main
    /// thread is suspended (it may be holding the allocator's lock).
    func capture() -> [UInt] {
        var count = 0
        #if arch(arm64)
        guard thread_suspend(thread) == KERN_SUCCESS else { return [] }
        var state = arm_thread_state64_t()
        var size = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(size)) {
                thread_get_state(thread, ARM_THREAD_STATE64, $0, &size)
            }
        }
        if result == KERN_SUCCESS {
            frames[0] = UInt(state.__pc)
            frames[1] = UInt(state.__lr)
            count = 2
            var frame = UInt(state.__fp)
            while count < Self.capacity, frame >= stackBottom, frame + 16 <= stackTop, frame & 0x7 == 0 {
                let pointer = UnsafePointer<UInt>(bitPattern: frame)!
                let next = pointer[0]
                let address = pointer[1]
                guard address != 0 else { break }
                frames[count] = address
                count += 1
                guard next > frame else { break }
                frame = next
            }
        }
        thread_resume(thread)
        #endif
        return (0..<count).map { frames[$0] }
    }

    /// "image symbol" for an address (Swift names stay mangled; the report is
    /// passed through swift-demangle).
    static func describe(_ address: UInt) -> (image: String, symbol: String) {
        var info = Dl_info()
        guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0 else { return ("?", String(address, radix: 16)) }
        let image = info.dli_fname.map { URL(fileURLWithPath: String(cString: $0)).lastPathComponent } ?? "?"
        // No name (the app's own symbols are stripped from the binary): the
        // address, which the QA script resolves with atos and the dSYM.
        let symbol = info.dli_sname.map { String(cString: $0) } ?? "0x" + String(address, radix: 16)
        return (image, symbol)
    }
}

/// A small sampling profiler: where the main thread is, about every
/// millisecond, for a stretch the caller names (the first frames of a slide).
final class WindowProfiler: @unchecked Sendable {
    private let lock = NSLock()
    private var stacks: [(label: String, frames: [UInt])] = []
    /// After `report()`: "label<tab>outermost;…;innermost" per busy sample.
    private(set) var folded: [String] = []

    /// `stack` must not be shared with another reader.
    func run(_ label: String, seconds: Double, stack: MainThreadStack) {
        let thread = Thread { [self] in
            let start = CFAbsoluteTimeGetCurrent()
            let end = start + seconds
            var taken: [(String, [UInt])] = []
            taken.reserveCapacity(Int(seconds * 1500) + 8)
            // Each sample is filed under the 25 ms it fell in.
            let names = (0...Int(seconds * 40)).map { String(format: "%@ +%03d", label, $0 * 25) }
            while true {
                let now = CFAbsoluteTimeGetCurrent()
                guard now < end else { break }
                taken.append((names[min(names.count - 1, Int((now - start) * 40))], stack.capture()))
                usleep(800)
            }
            lock.lock()
            stacks.append(contentsOf: taken.map { (label: $0.0, frames: $0.1) })
            lock.unlock()
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func report() -> [String] {
        lock.lock()
        let all = stacks
        lock.unlock()
        var lines: [String] = []
        folded = []
        var cache: [UInt: String] = [:]
        func name(_ address: UInt) -> String {
            if let hit = cache[address] { return hit }
            let symbol = MainThreadStack.describe(address).symbol
            cache[address] = symbol
            return symbol
        }
        for label in Set(all.map(\.label)).sorted() {
            let taken = all.filter { $0.label == label }.map(\.frames)
            var inclusive: [String: Int] = [:]
            var own: [String: Int] = [:]
            var busy = 0
            for frames in taken {
                let names = frames.map(name)
                guard let top = names.first else { continue }
                if top == "mach_msg2_trap", names.contains("__CFRunLoopServiceMachPort") { continue }
                busy += 1
                own[top, default: 0] += 1
                for symbol in Set(names) { inclusive[symbol, default: 0] += 1 }
            }
            // Every busy sample, outermost call first, for a closer look.
            for frames in taken {
                let names = frames.map(name)
                guard let top = names.first, !(top == "mach_msg2_trap" && names.contains("__CFRunLoopServiceMachPort")) else { continue }
                folded.append(label + "\t" + names.reversed().joined(separator: ";"))
            }
            lines.append("")
            lines.append("PROFILE \(label): \(taken.count) samples, \(busy) busy")
        }
        return lines
    }
}

final class MainThreadPing: @unchecked Sendable {
    struct Sample {
        let time: Double
        let latency: Double
    }

    /// The main thread's stack while a ping sent at `sent` was still waiting.
    struct Capture {
        let sent: Double
        let frames: [UInt]
    }

    private let lock = NSLock()
    private var samples: [Sample] = []
    private var captures: [Capture] = []
    private var isRunning = false
    private static let maxCaptures = 800

    func start(stack: MainThreadStack) {
        lock.lock()
        guard !isRunning else { lock.unlock(); return }
        isRunning = true
        lock.unlock()
        let thread = Thread { [self] in
            let done = DispatchSemaphore(value: 0)
            while true {
                lock.lock()
                let running = isRunning
                lock.unlock()
                guard running else { return }
                let sent = CFAbsoluteTimeGetCurrent()
                DispatchQueue.main.async {
                    let latency = CFAbsoluteTimeGetCurrent() - sent
                    self.lock.lock()
                    self.samples.append(Sample(time: sent, latency: latency))
                    self.lock.unlock()
                    done.signal()
                }
                // `-LSDebugStallMs <n>`: look sooner (a 120 Hz frame is 8 ms).
                let patience = max(4, UserDefaults.standard.integer(forKey: "LSDebugStallMs") > 0 ? UserDefaults.standard.integer(forKey: "LSDebugStallMs") : 40)
                while done.wait(timeout: .now() + .milliseconds(patience)) == .timedOut {
                    let frames = stack.capture()
                    lock.lock()
                    if captures.count < Self.maxCaptures { captures.append(Capture(sent: sent, frames: frames)) }
                    lock.unlock()
                }
                usleep(4000)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.name = "LSDebug main-thread ping"
        thread.start()
    }

    func stop() {
        lock.lock()
        isRunning = false
        lock.unlock()
    }

    func snapshot() -> (samples: [Sample], captures: [Capture]) {
        lock.lock()
        defer { lock.unlock() }
        return (samples, captures)
    }
}

@MainActor
enum PerfProbe {
    nonisolated static var scenario: String? { UserDefaults.standard.string(forKey: "LSDebugPerf") }

    private static let ping = MainThreadPing()
    private static let profiler = WindowProfiler()
    private static var marks: [(time: Double, cpu: Double, memory: Double, name: String)] = []
    private static var lines: [String] = []

    private static var label: String { UserDefaults.standard.string(forKey: "LSDebugPerfLabel") ?? "perf" }
    private static var recordingSeconds: Double {
        let seconds = UserDefaults.standard.double(forKey: "LSDebugPerfSeconds")
        return seconds > 0 ? seconds : 8
    }
    private static var usesPing: Bool {
        UserDefaults.standard.object(forKey: "LSDebugPerfPing") == nil || UserDefaults.standard.bool(forKey: "LSDebugPerfPing")
    }
    private static func now() -> Double { CFAbsoluteTimeGetCurrent() }
    private static func cpuSeconds() -> Double { Double(clock()) / Double(CLOCKS_PER_SEC) }

    /// What Activity Monitor shows as "Memory".
    private static func memoryMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    static func note(_ text: String) { lines.append(text) }

    static func mark(_ name: String) {
        marks.append((now(), cpuSeconds(), memoryMB(), name))
    }

    /// Call once the app has launched.
    static func runIfRequested() {
        guard let scenario else { return }
        keepRenderingInBackground()
        let unloadDelay = UserDefaults.standard.double(forKey: "LSDebugIdleUnload")
        if unloadDelay > 0 { TranscriptionService.idleUnloadDelay = unloadDelay }
        let stack = MainThreadStack()
        Task { @MainActor in
            note("scenario \(scenario), microphone authorization \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue) (3 = authorized), ping \(usesPing ? "on" : "off")")
            if usesPing { ping.start(stack: stack) }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            switch scenario {
            case "askmic": await askForMicrophone()
            case "record": await record()
            case "wave": await wave()
            case "coldwait": await coldWait()
            case "play": await playOnly()
            case "timings": await timings()
            case "sidebar": await sidebar()
            case "transcribe": await transcribe()
            default: await idle()
            }
            mark("end")
            ping.stop()
            writeReport()
            // Free the model first: ggml aborts when the process exits with it loaded.
            await TranscriptionService.shared.shutdown()
            exit(0)
        }
    }

    /// Scenarios run behind the user's windows (`open -g`), where AppKit would
    /// report the window as occluded and SwiftUI would stop updating it. Report
    /// every window as visible, so the measured work is what a visible window does.
    private static func keepRenderingInBackground() {
        let selector = #selector(getter: NSWindow.occlusionState)
        let visible: @convention(block) (NSWindow) -> UInt = { _ in NSWindow.OcclusionState.visible.rawValue }
        if let method = class_getInstanceMethod(NSWindow.self, selector) {
            method_setImplementation(method, imp_implementationWithBlock(visible))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            for window in NSApp.windows {
                NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
        }
    }

    private static func sleep(_ seconds: Double) async {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    /// Shows the system microphone prompt for the test copy and waits for an answer.
    private static func askForMicrophone() async {
        mark("askmic")
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            let began = now()
            while AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined, now() - began < 150 {
                await sleep(0.5)
            }
        }
        note("microphone authorization after asking: \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)")
    }

    private static func idle() async {
        mark("idle")
        await sleep(10)
    }

    private nonisolated static func audioComponentServicePID() -> String {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-u", "\(getuid())", "-x", "AudioComponentRegistrar"]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        guard (try? pgrep.run()) != nil else { return "?" }
        pgrep.waitUntilExit()
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return text.split(separator: "\n").joined(separator: ",")
    }

    /// The app has been running for a while and macOS has stopped its audio
    /// component service: is the next press of Record slow? Waits (at most
    /// `-LSDebugPerfSeconds`) until the service is gone, then records.
    private static func coldWait() async {
        let model = ContentViewModel.shared
        mark("waiting")
        let began = now()
        let limit = UserDefaults.standard.double(forKey: "LSDebugPerfSeconds")
        let atLaunch = audioComponentServicePID()
        var atClick = atLaunch
        while now() - began < (limit > 0 ? limit : 1500) {
            await sleep(3)
            atClick = await Task.detached { audioComponentServicePID() }.value
            if atClick.isEmpty { break }
        }
        note(String(format: "waited %.0f s; component service at launch [%@], at the click [%@]%@", now() - began, atLaunch, atClick,
                    atClick.isEmpty ? " (stopped by macOS: a cold start)" : " (still running: NOT a cold start)"))
        mark("start")
        let clicked = now()
        model.startRecording()
        note(String(format: "startRecording() returned after %.1f ms", (now() - clicked) * 1000))
        var engineAt: Double?
        var firstAudioAt: Double?
        while now() - clicked < 12, firstAudioAt == nil {
            if engineAt == nil, model.recorder.isRecording { engineAt = now() }
            if model.recorder.liveStats().seconds > 0 { firstAudioAt = now() }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        note(String(format: "engine running after %@ ms, first audio after %@ ms",
                    engineAt.map { String(format: "%.0f", ($0 - clicked) * 1000) } ?? "never",
                    firstAudioAt.map { String(format: "%.0f", ($0 - clicked) * 1000) } ?? "never"))
        let after = await Task.detached { audioComponentServicePID() }.value
        note("component service after the click [\(after)]")
        mark("recording")
        await sleep(3)
        mark("discard")
        model.discardRecording()
        mark("after")
        await sleep(2)
    }

    /// Idle, then two recordings in one process: the first is saved, played
    /// back and deleted; the second is discarded.
    private static func record() async {
        let model = ContentViewModel.shared
        mark("idle")
        await sleep(5)
        for round in 1...2 {
            mark("start \(round)")
            let clicked = now()
            model.startRecording()
            note(String(format: "round %d: startRecording() returned after %.1f ms", round, (now() - clicked) * 1000))
            var engineAt: Double?
            var firstAudioAt: Double?
            while now() - clicked < 12, firstAudioAt == nil {
                if engineAt == nil, model.recorder.isRecording { engineAt = now() }
                if model.recorder.liveStats().seconds > 0 { firstAudioAt = now() }
                try? await Task.sleep(nanoseconds: 2_000_000)
            }
            note(String(format: "round %d: engine running after %@ ms, first audio after %@ ms", round,
                        engineAt.map { String(format: "%.0f", ($0 - clicked) * 1000) } ?? "never",
                        firstAudioAt.map { String(format: "%.0f", ($0 - clicked) * 1000) } ?? "never"))
            mark("recording \(round)")
            await sleep(recordingSeconds)
            noteWaveform(round)
            mark("pause \(round)")
            model.togglePause()
            await sleep(1.5)
            mark("resume \(round)")
            model.togglePause()
            await sleep(1.5)
            if round == 1 {
                let before = Set(model.recordings.map(\.id))
                mark("stop+save \(round)")
                let stopped = now()
                model.startDecoding()
                while model.state != .idle, now() - stopped < 20 {
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                note(String(format: "round %d: saved %.0f ms after stop", round, (now() - stopped) * 1000))
                mark("saved \(round)")
                await sleep(6)
                mark("note open \(round)")
                await sleep(4)
                await play()
                if let saved = model.recordings.first(where: { !before.contains($0.id) }) {
                    mark("delete \(round)")
                    model.deleteRecording(saved)
                    note("round \(round): the test recording was deleted")
                } else {
                    note("round \(round): NO SAVED RECORDING FOUND TO DELETE")
                }
            } else {
                mark("discard \(round)")
                let stopped = now()
                model.discardRecording()
                note(String(format: "round %d: discardRecording() returned after %.1f ms", round, (now() - stopped) * 1000))
            }
            mark("after \(round)")
            await sleep(3)
        }
    }

    /// One recording and nothing else: what the recording animation costs.
    private static func wave() async {
        let model = ContentViewModel.shared
        mark("idle")
        await sleep(6)
        mark("start")
        let clicked = now()
        model.startRecording()
        while now() - clicked < 12, model.recorder.liveStats().seconds <= 0 {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        await sleep(1)
        mark("recording")
        await sleep(recordingSeconds)
        noteWaveform(1)
        let pause = UserDefaults.standard.double(forKey: "LSDebugWavePause")
        if pause > 0 {
            mark("paused")
            model.togglePause()
            await sleep(pause)
        }
        mark("discard")
        model.discardRecording()
        mark("after")
        await sleep(5)
    }

    private static func noteWaveform(_ round: Int) {
        note("recording animation continuous: \(RecordingAnimation.isContinuous)")
        let scroll = ContentViewModel.shared.meter.waveform.scroll
        note(String(format: "round %d: waveform %d bars, stopped %d times, skipped %d times, lowest runway %.2f bars",
                    round, scroll.total, scroll.stops, scroll.skips, scroll.lowestRunway))
    }

    /// Plays the note that was just saved: at 1×, then at 3×.
    private static func play() async {
        guard let player = EditorAudioPlayer.debugLatest, player.isAvailable else {
            note("play: no player (the saved note did not open)")
            return
        }
        mark("play 1x")
        player.rate = 1
        player.toggle()
        let began = now()
        await sleep(4)
        let afterNormal = player.currentTime
        note(String(format: "play: 1x advanced %.2f s of audio in %.2f s", afterNormal, now() - began))
        mark("play 3x")
        player.rate = 3
        let fast = now()
        await sleep(1.5)
        note(String(format: "play: 3x advanced %.2f s of audio in %.2f s (still playing: %@)",
                    player.currentTime - afterNormal, now() - fast, player.isPlaying ? "yes" : "no"))
        player.stop()
    }

    /// Hides and shows the sidebar with a note open (`-LSDebugOpenNote`): how
    /// long the main thread is away while the page slides.
    private static func sidebar() async {
        func find(_ controller: NSViewController?) -> NSSplitViewController? {
            guard let controller else { return nil }
            if let split = controller as? NSSplitViewController { return split }
            for child in controller.children { if let split = find(child) { return split } }
            return nil
        }
        // SwiftUI keeps its split view controller out of the window's own tree:
        // it is the delegate of the NSSplitView.
        func splitView(in view: NSView?) -> NSSplitView? {
            guard let view else { return nil }
            if let found = view as? NSSplitView { return found }
            for child in view.subviews { if let found = splitView(in: child) { return found } }
            return nil
        }
        let windows = NSApp.windows.filter { $0.isVisible && !($0 is NSPanel) }
        let split = windows.compactMap { find($0.contentViewController) }.first
            ?? windows.compactMap { splitView(in: $0.contentView)?.delegate as? NSSplitViewController }.first
        note("sidebar: split view controller \(split == nil ? "not found" : "found"), items \(split?.splitViewItems.count ?? 0)")
        // What the eye gets: on every refresh of the display, where the
        // detail column's left edge is on screen. A smooth slide is a new
        // position on every refresh, a refresh apart.
        // `-LSDebugNoSizing YES`: the hosting views stop working out their
        // smallest and largest sizes on every layout (an experiment).
        func hosts(in view: NSView, depth: Int = 0, into list: inout [(NSView, Int)]) {
            if view is SizingOptionsHolder { list.append((view, depth)) }
            for child in view.subviews { hosts(in: child, depth: depth + 1, into: &list) }
        }
        var hosting: [(NSView, Int)] = []
        if let frame = windows.first?.contentView?.superview { hosts(in: frame, into: &hosting) }
        note("sidebar: \(hosting.count) hosting views: " + hosting.prefix(14).map { view, depth in
            "d\(depth) \(Int(view.frame.width))x\(Int(view.frame.height)) opts \((view as? SizingOptionsHolder)?.sizingOptions.rawValue ?? -1)"
        }.joined(separator: "; "))
        if UserDefaults.standard.bool(forKey: "LSDebugNoSizing") {
            for (view, _) in hosting { (view as? SizingOptionsHolder)?.sizingOptions = [] }
        }
        let detail = split?.splitViewItems.last?.viewController.view
        let watcher = FrameWatcher(view: detail)
        let profileMs = UserDefaults.standard.integer(forKey: "LSDebugProfileMs")
        let profilerStack = MainThreadStack()
        if let host = windows.first?.contentView { watcher.start(on: host) }
        note(String(format: "sidebar: display refreshes every %.1f ms", watcher.refreshInterval * 1000))
        await sleep(2)
        var states: [String] = []
        for round in 1...4 {
            for name in ["hide", "show"] {
                mark("\(name) \(round)")
                watcher.begin()
                // `-LSDebugProfileMs <n>`: where the main thread is during
                // the first n ms of each slide.
                if profileMs > 0 { profiler.run(name, seconds: Double(profileMs) / 1000, stack: profilerStack) }
                // `-LSDebugSlideSignal <ms>`: a file appears that long into each
                // slide, for a script that photographs the window mid-way.
                let signal = UserDefaults.standard.integer(forKey: "LSDebugSlideSignal")
                if signal > 0 {
                    let path = "/tmp/ls-perf/slide-\(name)-\(round).now"
                    DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .milliseconds(signal)) {
                        FileManager.default.createFile(atPath: path, contents: nil)
                    }
                }
                if let split { split.toggleSidebar(nil) } else {
                    NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil)
                }
                await sleep(1.2)
                note("slide \(name) \(round): " + watcher.summary())
                note("SLIDE \(name) \(watcher.numbers)")
                states.append(split?.splitViewItems.first.map { $0.isCollapsed ? "hidden" : "\(Int($0.viewController.view.frame.width))" } ?? "?")
            }
        }
        watcher.stop()
        note("sidebar: after each toggle: " + states.joined(separator: " "))
        mark("after")
        await sleep(1)
    }

    /// Records, on every display refresh, where a view's left edge is on
    /// screen (the layer being shown, not the one being animated to).
    @MainActor
    private final class FrameWatcher: NSObject {
        private weak var view: NSView?
        private var link: CADisplayLink?
        private var ticks: [(time: Double, x: Double)] = []
        private(set) var refreshInterval = 1.0 / 60

        init(view: NSView?) { self.view = view }

        func start(on host: NSView) {
            let link = host.displayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
            if let screen = host.window?.screen, screen.maximumFramesPerSecond > 0 {
                refreshInterval = 1.0 / Double(screen.maximumFramesPerSecond)
            }
        }

        func stop() { link?.invalidate() }
        private var began = CACurrentMediaTime()
        /// After `summary()`: the same in a form a script can read.
        private(set) var numbers = ""
        func begin() {
            ticks.removeAll(keepingCapacity: true)
            began = CACurrentMediaTime()
        }

        @objc private func tick(_ link: CADisplayLink) {
            guard let view, let layer = view.layer else { return }
            let shown = layer.presentation() ?? layer
            let x = shown.convert(CGPoint.zero, to: nil).x
            ticks.append((CACurrentMediaTime(), Double(x)))
        }

        /// From the first refresh on which the edge moved to the last.
        func summary() -> String {
            guard let first = ticks.indices.dropFirst().first(where: { abs(ticks[$0].x - ticks[$0 - 1].x) > 0.01 }),
                  let last = ticks.indices.dropFirst().last(where: { abs(ticks[$0].x - ticks[$0 - 1].x) > 0.01 }) else {
                return "the edge never moved (\(ticks.count) refreshes seen)"
            }
            let slide = Array(ticks[(first - 1)...last])
            var gaps: [Double] = []
            var still = 0
            for index in slide.indices.dropFirst() {
                gaps.append(slide[index].time - slide[index - 1].time)
                if abs(slide[index].x - slide[index - 1].x) <= 0.01 { still += 1 }
            }
            let late = gaps.filter { $0 > refreshInterval * 1.5 }
            let lost = gaps.reduce(0.0) { $0 + max(0, ($1 / refreshInterval).rounded() - 1) }
            let longest = gaps.sorted(by: >).prefix(5).map { String(format: "%.0f", $0 * 1000) }.joined(separator: " ")
            // Where in the slide each late refresh fell: "+ms into the slide: wait (points jumped)".
            var where_: [String] = []
            for index in slide.indices.dropFirst() where slide[index].time - slide[index - 1].time > refreshInterval * 1.5 {
                where_.append(String(format: "+%.0f: %.0f ms (%.0f pt)", (slide[index - 1].time - slide.first!.time) * 1000,
                                     (slide[index].time - slide[index - 1].time) * 1000, abs(slide[index].x - slide[index - 1].x)))
            }
            // The biggest step the edge took between two refreshes, and the
            // biggest in the first 100 ms (where a note makes it stumble).
            var jump = 0.0, earlyJump = 0.0, early = 0
            for index in slide.indices.dropFirst() {
                let step = abs(slide[index].x - slide[index - 1].x)
                jump = max(jump, step)
                if slide[index].time - slide.first!.time <= 0.1 {
                    earlyJump = max(earlyJump, step)
                    early += 1
                }
            }
            numbers = String(format: "drawn=%d early=%d jump=%.0f earlyjump=%.0f longest=%.0f", gaps.count, early, jump, earlyJump, (gaps.max() ?? 0) * 1000)
            // Before the edge first moved: how long the toggle took to start.
            let lead = (slide.first!.time - began) * 1000
            return String(format: "%.0f ms, %d refreshes drawn, %.0f missed (%d late, %d without movement), longest waits %@ ms, moved %.0f pt, started after %.0f ms; late at %@",
                          (slide.last!.time - slide.first!.time) * 1000, gaps.count, lost, late.count, still, longest,
                          abs(slide.last!.x - slide.first!.x), lead, where_.joined(separator: ", "))
        }
    }

    /// Transcribes the audio imported at launch (one sentence every 11 s),
    /// then uses the note's right-click commands: where does a word of
    /// sentence k send the audio, and does transcribing one part again work?
    private static func timings() async {
        let model = ContentViewModel.shared
        let before = Set(model.recordings.filter { !$0.isPending }.map(\.id))
        mark("transcribing")
        var began = now()
        while now() - began < 20, !model.recordings.contains(where: { $0.isPending }) { await sleep(0.1) }
        while now() - began < 600, model.recordings.contains(where: { $0.isPending }) { await sleep(0.25) }
        guard let imported = model.recordings.first(where: { !before.contains($0.id) }) else {
            note("timings: nothing was imported")
            return
        }
        note(String(format: "transcribed in %.1f s", now() - began))
        model.debugOpen(imported.id)
        mark("note open")
        began = now()
        while now() - began < 10, NoteEditorModel.debugLatest?.id != imported.id || NoteEditorModel.debugLatest?.timings == nil { await sleep(0.2) }
        guard let editor = NoteEditorModel.debugLatest, editor.id == imported.id, let marks = editor.timings else {
            note("timings: the note has no timings")
            model.deleteRecording(imported)
            return
        }
        let word = UserDefaults.standard.string(forKey: "LSDebugTimingWord") ?? "ask not"
        func offsets() -> [Int] {
            let text = editor.transcript as NSString
            var found: [Int] = []
            var from = 0
            while from < text.length {
                let range = text.range(of: word, options: .caseInsensitive, range: NSRange(location: from, length: text.length - from))
                guard range.location != NSNotFound else { break }
                found.append(range.location)
                from = NSMaxRange(range)
            }
            return found
        }
        var places = offsets()
        note("timings: \(marks.marks.count) marks, \(places.count) occurrences of \"\(word)\" in \((editor.transcript as NSString).length) characters")
        note("timings: text begins: " + (editor.transcript as NSString).substring(to: min(330, (editor.transcript as NSString).length)))
        note("timings: first marks: " + marks.marks.prefix(6).map { String(format: "%d@%.1f-%.1f", $0.position, $0.start, $0.end) }.joined(separator: " "))
        if let words = UserDefaults.standard.string(forKey: "LSDebugTimingWords") {
            let text = editor.transcript as NSString
            let found = words.split(separator: ",").map { word -> String in
                var times: [String] = []
                var from = 0
                while from < text.length {
                    let range = text.range(of: String(word), options: .caseInsensitive, range: NSRange(location: from, length: text.length - from))
                    guard range.location != NSNotFound else { break }
                    times.append(String(format: "%.2f", editor.audioTime(at: range.location) ?? -1))
                    from = NSMaxRange(range)
                }
                return times.isEmpty ? "\(word)=missing" : "\(word)=" + times.joined(separator: "/")
            }
            note("timings: words: " + found.joined(separator: " "))
            note("timings: full text: " + editor.transcript.replacingOccurrences(of: "\n", with: " / "))
            note("timings: all marks: " + marks.marks.map { String(format: "%d@%.1f-%.1f", $0.position, $0.start, $0.end) }.joined(separator: " "))
        }
        for k in [1, 2, 10, 20, 40, 55] where k <= places.count {
            let time = editor.audioTime(at: places[k - 1]) ?? -1
            note(String(format: "timings: occurrence %d sends the audio to %.1f s (sentence %d starts at %d s)", k, time, k, (k - 1) * 11))
        }
        if places.count >= 20 {
            let items = editor.transcriptMenuItems(at: places[19], selection: NSRange(location: places[19], length: 3))
            note("timings: menu: " + items.map(\.title).joined(separator: " | "))
            (items.first as? ActionMenuItem)?.run()
            await sleep(1.5)
            note(String(format: "timings: after the first command the player is at %.1f s, playing: %@", editor.player?.currentTime ?? -1, editor.player?.isPlaying == true ? "yes" : "no"))
            editor.player?.stop()
        }
        if places.count >= 8 {
            let unloads = UserDefaults.standard.double(forKey: "LSDebugIdleUnload") > 0
            if unloads {
                // The usual case: an old note is opened and one part is transcribed again.
                editor.player?.stop()
                let waited = now()
                while TranscriptionService.shared.isEngineLoaded, now() - waited < 90 { await sleep(0.25) }
                note(String(format: "timings: speech model let go after %.1f s (still loaded: %@)", now() - waited, TranscriptionService.shared.isEngineLoaded ? "YES" : "no"))
                mark("model let go")
                await sleep(3)
            }
            mark("part again")
            let length = (editor.transcript as NSString).length
            began = now()
            let pick = places.count * 3 / 4
            note(String(format: "timings: part again at occurrence %d (%.1f s)", pick + 1, editor.audioTime(at: places[pick]) ?? -1))
            let touched = NoteEditorModel.sentences(touching: NSRange(location: places[pick], length: 1), in: editor.transcript)
            note("timings: sentence picked: " + (editor.transcript as NSString).substring(with: touched))
            editor.transcribeAgain(selection: NSRange(location: places[pick], length: 1))
            let picked = editor.partial
            var sawLoading = false
            var highest: Float = 0
            var last: Float = 0
            var wentBack = false
            var loadingUntil = 0.0
            var seen: [String] = []
            while editor.partial != nil, now() - began < 120 {
                let service = TranscriptionService.shared
                if service.isPreparingModel { sawLoading = true; loadingUntil = now() - began }
                let progress = service.progress
                if progress + 0.001 < last { wentBack = true }
                let step = String(format: "%@%.2f", service.isPreparingModel ? "L" : "", progress)
                if seen.last != step { seen.append(step) }
                last = progress
                highest = max(highest, progress)
                await sleep(0.05)
            }
            note(String(format: "timings: part again progress: loading stage seen %@ (for %.1f s), highest %.2f, went backwards %@", sawLoading ? "yes" : "no", loadingUntil, highest, wentBack ? "YES" : "no"))
            note("timings: progress steps (L = loading the model): " + seen.prefix(60).joined(separator: " "))
            note(String(format: "timings: part again took %.1f s; replaced range %@; length %d -> %d", now() - began, picked.map { NSStringFromRange($0) } ?? "none", length, (editor.transcript as NSString).length))
            note("timings: the model heard: " + (NoteEditorModel.debugLastPartial ?? "nothing"))
            if let picked {
                let grown = picked.length + (editor.transcript as NSString).length - length
                note("timings: was: " + ((imported.transcription.isEmpty ? "" : "") + "(range \(NSStringFromRange(picked)))"))
                note("timings: new text there: " + (editor.transcript as NSString).substring(with: NSRange(location: picked.location, length: max(0, min(grown, (editor.transcript as NSString).length - picked.location)))))
            }
            places = offsets()
            for k in [pick, pick + 2, places.count] where k >= 1 && k <= places.count {
                note(String(format: "timings: afterwards occurrence %d sends the audio to %.1f s", k, editor.audioTime(at: places[k - 1]) ?? -1))
            }
        }
        if UserDefaults.standard.double(forKey: "LSDebugIdleUnload") > 0 {
            let waited = now()
            while TranscriptionService.shared.isEngineLoaded, now() - waited < 90 { await sleep(0.25) }
            note(String(format: "timings: after the part, speech model let go after %.1f s (still loaded: %@)", now() - waited, TranscriptionService.shared.isEngineLoaded ? "YES" : "no"))
            mark("let go again")
            await sleep(3)
        }
        mark("after")
        await sleep(1.5)
        model.deleteRecording(imported)
    }

    /// Opens the audio imported at launch in its note and plays it at 1x and
    /// 3x: what listening to a long recording costs. Needs no microphone.
    private static func playOnly() async {
        let model = ContentViewModel.shared
        let before = Set(model.recordings.filter { !$0.isPending }.map(\.id))
        mark("waiting")
        var began = now()
        while now() - began < 20, !model.recordings.contains(where: { $0.isPending }) { await sleep(0.1) }
        while now() - began < 300, model.recordings.contains(where: { $0.isPending }) { await sleep(0.25) }
        guard let imported = model.recordings.first(where: { !before.contains($0.id) }) else {
            note("play: nothing was imported")
            return
        }
        model.debugOpen(imported.id)
        began = now()
        while TranscriptionService.shared.isEngineLoaded, now() - began < 60 { await sleep(0.25) }
        await sleep(3)
        mark("note open")
        await sleep(5)
        if let player = EditorAudioPlayer.debugLatest, player.isAvailable {
            note(String(format: "play: %.0f s of audio, speech model loaded: %@", player.duration, TranscriptionService.shared.isEngineLoaded ? "YES" : "no"))
            for rate in [Float(1), 3] {
                mark(rate == 1 ? "play 1x" : "play 3x")
                player.rate = rate
                if !player.isPlaying { player.toggle() }
                let from = player.currentTime
                let started = now()
                await sleep(10)
                note(String(format: "play: %.0fx advanced %.1f s of audio in %.1f s", rate, player.currentTime - from, now() - started))
            }
            player.stop()
        } else {
            note("play: no player (the note did not open)")
        }
        mark("after")
        await sleep(3)
        model.deleteRecording(imported)
    }

    /// Measures the app while the queue transcribes the audio imported at
    /// launch, then waits for the idle model to be let go.
    private static func transcribe() async {
        let model = ContentViewModel.shared
        let before = Set(model.recordings.filter { !$0.isPending }.map(\.id))
        mark("waiting")
        var began = now()
        while now() - began < 20, !model.recordings.contains(where: { $0.isPending }) {
            await sleep(0.1)
        }
        mark("transcribing")
        began = now()
        var finishedAt: Double?
        while now() - began < 600 {
            if !model.recordings.contains(where: { $0.isPending }) {
                finishedAt = now()
                break
            }
            await sleep(0.25)
        }
        note(finishedAt.map { String(format: "transcription finished %.1f s after it began", $0 - began) } ?? "transcription did not finish in 600 s")
        mark("after")
        await sleep(3)
        mark("model idle")
        began = now()
        while TranscriptionService.shared.isEngineLoaded, now() - began < 60 { await sleep(0.25) }
        note(String(format: "speech model let go %.1f s after the transcription (still loaded: %@)", now() - began + 3, TranscriptionService.shared.isEngineLoaded ? "YES" : "no"))
        mark("model let go")
        await sleep(4)
        mark("load again")
        began = now()
        TranscriptionService.shared.ensureEngineLoaded()
        while !TranscriptionService.shared.isEngineLoaded, now() - began < 60 { try? await Task.sleep(nanoseconds: 5_000_000) }
        note(String(format: "speech model loaded again in %.2f s", now() - began))
        mark("loaded again")
        await sleep(1)
        for imported in model.recordings where !before.contains(imported.id) {
            mark("delete")
            model.deleteRecording(imported)
        }
        await sleep(1)
    }

    private static func writeReport() {
        let (samples, captures) = ping.snapshot()
        var report = lines
        if let header = _dyld_get_image_header(0) {
            report.append("image LiteScribe loaded at 0x" + String(UInt(bitPattern: header), radix: 16))
        }
        let clock = DateFormatter()
        clock.dateFormat = "HH:mm:ss"
        report.append("")
        report.append("phase                at         secs   cpu%  mem MB  pings  >16.7ms  >33ms  >50ms  >100ms   max ms  stalled ms")
        for index in marks.indices.dropLast() {
            let from = marks[index]
            let to = marks[index + 1]
            let latencies = samples.filter { $0.time >= from.time && $0.time < to.time }.map(\.latency)
            let duration = to.time - from.time
            let cpu = duration > 0 ? (to.cpu - from.cpu) / duration * 100 : 0
            func count(over limit: Double) -> Int { latencies.filter { $0 > limit }.count }
            let stalled = latencies.filter { $0 > 0.0167 }.reduce(0, +)
            report.append(String(format: "%@ %@ %6.1f %6.1f %7.0f %6d %8d %6d %6d %7d %8.1f %11.0f",
                                 from.name.padding(toLength: 20, withPad: " ", startingAt: 0),
                                 clock.string(from: Date(timeIntervalSinceReferenceDate: from.time)),
                                 duration, cpu, to.memory, latencies.count,
                                 count(over: 0.0167), count(over: 0.033), count(over: 0.050), count(over: 0.100),
                                 (latencies.max() ?? 0) * 1000, stalled * 1000))
        }

        // On a 120 Hz display a frame is 8.3 ms: the same waits, counted finer.
        if marks.contains(where: { $0.name.hasPrefix("hide") }) {
            report.append("")
            for index in marks.indices.dropLast() {
                let from = marks[index]
                let to = marks[index + 1]
                let latencies = samples.filter { $0.time >= from.time && $0.time < to.time }.map(\.latency).sorted(by: >)
                report.append(String(format: "fine %@ >4ms %3d  >8.3ms %3d  longest: %@",
                                     from.name.padding(toLength: 8, withPad: " ", startingAt: 0),
                                     latencies.filter { $0 > 0.004 }.count, latencies.filter { $0 > 0.0083 }.count,
                                     latencies.prefix(8).map { String(format: "%.0f", $0 * 1000) }.joined(separator: " ")))
            }
        }

        report.append(contentsOf: profiler.report())
        if !profiler.folded.isEmpty, let header = _dyld_get_image_header(0) {
            let text = "image LiteScribe loaded at 0x" + String(UInt(bitPattern: header), radix: 16) + "\n" + profiler.folded.joined(separator: "\n") + "\n"
            try? text.write(to: URL(fileURLWithPath: "/tmp/ls-perf/\(label).stacks.txt"), atomically: true, encoding: .utf8)
        }

        // Where the main thread was during each wait above 40 ms.
        let latencyBySend = Dictionary(samples.map { ($0.time, $0.latency) }, uniquingKeysWith: { first, _ in first })
        var stalls: [(sent: Double, stacks: [[UInt]])] = []
        for capture in captures {
            if stalls.last?.sent == capture.sent {
                stalls[stalls.count - 1].stacks.append(capture.frames)
            } else {
                stalls.append((capture.sent, [capture.frames]))
            }
        }
        if !stalls.isEmpty { report.append("") }
        for stall in stalls {
            let phase = marks.last(where: { $0.time <= stall.sent })?.name ?? "?"
            let latency = latencyBySend[stall.sent].map { String(format: "%.0f ms", $0 * 1000) } ?? "unfinished"
            report.append(String(format: "STALL %@ in \"%@\" at %@", latency, phase,
                                 clock.string(from: Date(timeIntervalSinceReferenceDate: stall.sent))))
            var seen = Set<String>()
            for (index, frames) in stall.stacks.enumerated() {
                let described = frames.map(MainThreadStack.describe)
                let app = described.filter { $0.image == "LiteScribe" }.map(\.symbol)
                let signature = (described.prefix(3).map(\.symbol) + app.prefix(4)).joined(separator: "|")
                guard seen.insert(signature).inserted else { continue }
                report.append(String(format: "  +%d ms  %@", (index + 1) * 40,
                                     described.prefix(14).map { "\($0.symbol)" }.joined(separator: " < ")))
                if !app.isEmpty {
                    report.append("          app: " + app.prefix(8).joined(separator: " < "))
                }
            }
        }
        let url = URL(fileURLWithPath: "/tmp/ls-perf/\(label).txt")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? report.joined(separator: "\n").appending("\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Any NSHostingView, whatever it hosts.
protocol SizingOptionsHolder: AnyObject {
    var sizingOptions: NSHostingSizingOptions { get set }
}

extension NSHostingView: SizingOptionsHolder {}

/// Marks where a SwiftUI control is in its window, so a test launch can
/// press it with a real mouse event sent to this app's own window (never a
/// click on the screen). Only present with `-LSDebugPress…` arguments.
struct DebugAnchor: NSViewRepresentable {
    let name: String

    static let isWanted = UserDefaults.standard.object(forKey: "LSDebugPressTool") != nil

    private final class Anchor: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    private final class Weak {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }
    @MainActor private static var views: [String: Weak] = [:]

    func makeNSView(context: Context) -> NSView {
        let view = Anchor()
        Self.views[name] = Weak(view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { Self.views[name] = Weak(view) }

    /// Mouse down and up in the middle of the control, through the window.
    @MainActor @discardableResult
    static func press(_ name: String) -> Bool {
        guard let view = views[name]?.view, let window = view.window else { return false }
        let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                               pressure: type == .leftMouseDown ? 1 : 0)
        }
        guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { return false }
        let hit = window.contentView?.superview?.hitTest(point)
        log("    (press \(name) at \(Int(point.x)),\(Int(point.y)) in a \(Int(window.frame.width))x\(Int(window.frame.height)) window, anchor \(Int(view.bounds.width))x\(Int(view.bounds.height)), "
            + "hit \(hit.map { String(describing: type(of: $0)) } ?? "nothing"), key \(window.isKeyWindow), app active \(NSApp.isActive))")
        // The release waits in this app's queue in case the press is tracked in a loop.
        // `-LSDebugPressVia queue`: both through the queue, as real clicks arrive.
        if UserDefaults.standard.string(forKey: "LSDebugPressVia") == "queue" {
            NSApp.postEvent(down, atStart: false)
            NSApp.postEvent(up, atStart: false)
            return true
        }
        // A window that is not the key one drops a first click on a view that
        // does not take first mouse (the test copy stays in the background).
        // `-LSDebugPressVia view`: straight to the view under the pointer.
        if UserDefaults.standard.string(forKey: "LSDebugPressVia") == "view", let hit {
            log("    (takes first mouse: \(hit.acceptsFirstMouse(for: down)))")
            hit.mouseDown(with: down)
            hit.mouseUp(with: up)
            return true
        }
        NSApp.postEvent(up, atStart: false)
        NSApp.sendEvent(down)
        return true
    }

    @MainActor
    static func log(_ line: String) {
        let url = URL(fileURLWithPath: "/tmp/ls-perf/press.txt")
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try? (old + line + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}

// MARK: - Keys

/// Keys given to a text view as key events (`keyDown`), the way the keyboard
/// gives them, in a window that stays in the background.
/// `-LSDebugKeys "<step> <step> …"`, each step one of:
///   after:<words>  before:<words>  select:<words>   (the caret put there; "_" is a space)
///   type:<text>    one key per character ("_" is a space); characters no key
///                  types arrive as an input method delivers them
///   left right up down delete fwddelete return, with shift+ cmd+ opt+ in
///   front, and *<n> behind to repeat (shift+right*3); cmd+z, cmd+shift+z,
///   cmd+b and cmd+shift+h as the Edit menu and the editor take them
///   bench:<n>      n letters typed, each key timed
///   wait:<seconds> nothing pressed for that long
///   bottom         scrolled to the end of the note
///   tab:<name>     the other tab (transcript, translation), then on in its text view
/// After every step the text around the caret and the paragraph's Markdown
/// are written to /tmp/ls-perf/press.txt.
@MainActor
enum DebugKeys {
    static var script: String? { UserDefaults.standard.string(forKey: "LSDebugKeys") }

    private static let codes: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
        "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
        "n": 45, "m": 46, ".": 47, " ": 49,
    ]
    private static let named: [String: (characters: String, code: UInt16, flags: NSEvent.ModifierFlags)] = [
        "left": ("\u{F702}", 123, [.numericPad, .function]), "right": ("\u{F703}", 124, [.numericPad, .function]),
        "down": ("\u{F701}", 125, [.numericPad, .function]), "up": ("\u{F700}", 126, [.numericPad, .function]),
        "delete": ("\u{7F}", 51, []), "fwddelete": ("\u{F728}", 117, [.function]), "return": ("\r", 36, []),
    ]

    private static func event(_ characters: String, code: UInt16, flags: NSEvent.ModifierFlags, in window: NSWindow) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                         windowNumber: window.windowNumber, context: nil, characters: characters,
                         charactersIgnoringModifiers: characters.lowercased(), isARepeat: false, keyCode: code)
    }

    /// The text around the caret, the selection in brackets, and the Markdown of its paragraph.
    static func state(_ view: LSTextView) -> String {
        let text = view.string as NSString
        let selection = view.selectedRange()
        let from = max(0, selection.location - 10)
        let to = min(text.length, NSMaxRange(selection) + 10)
        func show(_ range: NSRange) -> String { text.substring(with: range).replacingOccurrences(of: "\n", with: "⏎") }
        let around = show(NSRange(location: from, length: selection.location - from))
            + (selection.length > 0 ? "[\(show(selection))]" : "|")
            + show(NSRange(location: NSMaxRange(selection), length: to - NSMaxRange(selection)))
        let paragraph = text.paragraphRange(for: selection)
        let map = view.pageMap
        var markdown = view.note.slice(map?.noteRange(paragraph) ?? paragraph).markdown.replacingOccurrences(of: "\n", with: "⏎")
        if (markdown as NSString).length > 150 { markdown = String(markdown.prefix(150)) + "…" }
        if view.styler?.isPage == true {
            // The Translation tab: the line's translation and the room under it.
            let at = min(paragraph.location, max(0, text.length - 1))
            let room = text.length > 0 ? (view.textStorage?.attribute(.paragraphStyle, at: at, effectiveRange: nil) as? NSParagraphStyle)?.paragraphSpacing ?? 0 : 0
            markdown += "   [\(map?.pageBreaks.count ?? 0) added breaks; under this line: \(view.translation(at: at).map { "“\($0.prefix(28))”" } ?? "nothing"), room \(Int(room))]"
        }
        let undo = view.undoManager
        return "…\(around)…   sel \(selection.location),\(selection.length)   undo: level \(undo?.groupingLevel ?? -1), by event \(undo?.groupsByEvent ?? false), can \(undo?.canUndo ?? false) “\(undo?.undoActionName ?? "")”   paragraph: \(markdown)"
    }

    // Each key is handled inside the app's own event loop, as a key press
    // is: an event is posted to the app, and the key is given to the text
    // view while that event is being sent. (The app ends an undo group after
    // each event it sends; work started from a timer would all be one group.)
    private static var pending: (() -> Void)?
    private static var monitor: Any?

    private static func inEventLoop(after delay: TimeInterval, _ work: @escaping () -> Void) {
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .applicationDefined) { event in
                guard event.subtype.rawValue == 0x4C53 else { return event }
                let work = pending
                pending = nil
                work?()
                return nil
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            pending = work
            if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: 0, context: nil, subtype: 0x4C53, data1: 0, data2: 0) {
                NSApp.postEvent(event, atStart: false)
            }
        }
    }

    static func run(_ script: String, on first: LSTextView, current: (() -> LSTextView?)? = nil, setTab: ((String) -> Void)? = nil,
                    check: (() -> String)? = nil, done: @escaping () -> Void = {}) {
        // (The other tab has a text view of its own: `tab:` goes on with that one.)
        var view = first
        guard let window = view.window else {
            DebugAnchor.log("keys: the text view is in no window")
            return
        }
        window.makeFirstResponder(view)
        DebugAnchor.log("keys: first responder \(window.firstResponder === view), key window \(window.isKeyWindow), app active \(NSApp.isActive), "
            + "TextKit \(view.textLayoutManager != nil ? 2 : 1), \((view.string as NSString).length) characters")
        DebugAnchor.log("  start: \(state(view))")
        func words(_ step: String) -> String { String(step.drop(while: { $0 != ":" }).dropFirst()).replacingOccurrences(of: "_", with: " ") }
        func press(_ name: String) -> Bool {
            var parts = name.lowercased().components(separatedBy: "+")
            let key = parts.removeLast()
            var flags: NSEvent.ModifierFlags = []
            for part in parts {
                switch part {
                case "shift": flags.insert(.shift)
                case "cmd": flags.insert(.command)
                case "opt": flags.insert(.option)
                default: return false
                }
            }
            if flags.contains(.command) {
                // ⌘B and ⇧⌘H are the editor's own; ⌘Z is the Edit menu's.
                guard let event = event(flags.contains(.shift) ? key.uppercased() : key, code: codes[Character(key)] ?? 0, flags: flags, in: window) else { return false }
                if view.performKeyEquivalent(with: event) { return true }
                if key == "z" { return view.tryToPerform(flags.contains(.shift) ? Selector(("redo:")) : Selector(("undo:")), with: nil) }
                return false
            }
            guard let spec = named[key], let event = event(spec.characters, code: spec.code, flags: flags.union(spec.flags), in: window) else { return false }
            view.keyDown(with: event)
            return true
        }
        // Every step as the keys it is made of; the last key of a step says so.
        var keys: [(run: () -> String, report: String?)] = []
        for step in script.split(separator: " ").map(String.init) {
            if step.hasPrefix("after:") || step.hasPrefix("before:") || step.hasPrefix("select:") {
                keys.append(({
                    let range = (view.string as NSString).range(of: words(step))
                    guard range.location != NSNotFound else { return "  (not found)" }
                    if step.hasPrefix("select:") {
                        view.setSelectedRange(range)
                    } else {
                        view.setSelectedRange(NSRange(location: step.hasPrefix("after:") ? NSMaxRange(range) : range.location, length: 0))
                    }
                    view.scrollRangeToVisible(view.selectedRange())
                    return ""
                }, step))
            } else if step.hasPrefix("type:") {
                let characters = Array(words(step))
                for (index, character) in characters.enumerated() {
                    keys.append(({
                        let lower = Character(character.lowercased())
                        if let code = codes[lower], character.isASCII,
                           let event = event(String(character), code: code, flags: character.isUppercase ? [.shift] : [], in: window) {
                            view.keyDown(with: event)
                        } else {
                            // As an input method delivers what it composed.
                            view.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
                        }
                        return ""
                    }, index == characters.count - 1 ? step : nil))
                }
            } else if step == "bottom" {
                keys.append(({
                    view.scrollToEndOfDocument(nil)
                    return "  (view \(Int(view.frame.height)) pt tall, showing down to \(Int(view.visibleRect.maxY)))"
                }, step))
            } else if step.hasPrefix("bench:") || step.hasPrefix("wait:") || step.hasPrefix("tab:") {
                keys.append(({ "" }, step))
            } else {
                let parts = step.components(separatedBy: "*")
                let count = parts.count > 1 ? Int(parts[1]) ?? 1 : 1
                for index in 0..<count {
                    keys.append(({ press(parts[0]) ? "" : "  (not handled)" }, index == count - 1 ? step : nil))
                }
            }
        }
        func next() {
            guard !keys.isEmpty else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    // (A text view that fell back to TextKit 1 stays there.)
                    DebugAnchor.log("  at the end: TextKit \(view.textLayoutManager != nil ? 2 : 1)")
                    DebugAnchor.log("keys: done")
                    done()
                }
                return
            }
            let key = keys.removeFirst()
            if let step = key.report, step.hasPrefix("bench:") {
                bench(Int(words(step)) ?? 50, on: view, in: window) { line in
                    DebugAnchor.log("  \(step): \(line)")
                    DebugAnchor.log("    \(state(view))")
                    next()
                }
                return
            }
            if let step = key.report, step.hasPrefix("wait:") {
                // Nothing is pressed for so many seconds (a translation arrives, a save runs).
                DispatchQueue.main.asyncAfter(deadline: .now() + (Double(words(step)) ?? 1)) {
                    DebugAnchor.log("  \(step): \(state(view))\(check.map { "   [" + $0() + "]" } ?? "")")
                    next()
                }
                return
            }
            if let step = key.report, step.hasPrefix("tab:") {
                // The other tab is chosen at once (the page has not been told
                // of the last keys yet), and the keys go on in its text view.
                let old = view
                let began = CFAbsoluteTimeGetCurrent()
                setTab?(words(step))
                func look(_ tries: Int) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        if let now = current?(), now !== old, now.window != nil {
                            view = now
                            window.makeFirstResponder(now)
                            DebugAnchor.log(String(format: "  %@: another text view after %.0f ms, first responder %@, old one still in the window %@: ", step,
                                                   (CFAbsoluteTimeGetCurrent() - began) * 1000, window.firstResponder === now ? "true" : "false", old.window != nil ? "YES" : "no")
                                + state(now) + (check.map { "   [" + $0() + "]" } ?? ""))
                            next()
                        } else if tries > 0 {
                            look(tries - 1)
                        } else {
                            DebugAnchor.log("  \(step): NO OTHER TEXT VIEW (the handle's view: \(current?() == nil ? "none" : current?() === old ? "the old one" : "not in a window"))")
                            next()
                        }
                    }
                }
                look(60)
                return
            }
            inEventLoop(after: 0.04) {
                let note = key.run()
                // The state is read once the event is over.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                    if let step = key.report { DebugAnchor.log("  \(step)\(note): \(state(view))\(check.map { "   [" + $0() + "]" } ?? "")") }
                    next()
                }
            }
        }
        next()
    }

    /// Letters typed one key at a time, 50 ms apart: how long each `keyDown`
    /// took, and the processor time the whole app spent per key (laying the
    /// text out and drawing it included).
    private static func bench(_ count: Int, on view: LSTextView, in window: NSWindow, done: @escaping (String) -> Void) {
        var times: [Double] = []
        func cpu() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1000 + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1000
        }
        let cpuStart = cpu()
        let start = CACurrentMediaTime()
        func one(_ index: Int) {
            guard index < count else {
                let sorted = times.sorted()
                let spent = cpu() - cpuStart
                done(String(format: "%d keys: keyDown median %.2f ms, worst %.2f ms; processor time %.2f ms per key (%.1f%% of one core at this typing speed of %.0f keys a second)",
                            count, sorted[sorted.count / 2], sorted.last ?? 0, spent / Double(count),
                            spent / ((CACurrentMediaTime() - start) * 1000) * 100, Double(count) / (CACurrentMediaTime() - start)))
                return
            }
            let letter = "etaoinshr"[("etaoinshr".index("etaoinshr".startIndex, offsetBy: index % 9))]
            inEventLoop(after: 0.05) {
                if let event = event(String(letter), code: codes[letter] ?? 0, flags: [], in: window) {
                    let before = CACurrentMediaTime()
                    view.keyDown(with: event)
                    times.append((CACurrentMediaTime() - before) * 1000)
                }
                one(index + 1)
            }
        }
        one(0)
    }
}
#endif
