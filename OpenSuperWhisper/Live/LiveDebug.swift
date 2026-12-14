#if DEBUG
import AppKit
import Combine
import Darwin
import Foundation

/// QA harness for the live preview (Debug builds only):
///     -LSDebugLiveFeed <audio file>    record this file instead of the microphone
///     -LSDebugLiveDownload YES         download the streaming model at launch
///     -LSDebugLiveRecord <seconds>     start a recording this long after launch
///                                      (once the model is ready)
///     -LSDebugLiveStopAtEnd YES        stop 3 s after the fed file ended
///     -LSDebugLiveSecondRecording <s>  right after the first is saved, record
///                                      again for <s> seconds (its preview waits
///                                      for the first transcription)
///     -LSDebugLiveScrollUpAt <s>       scroll the live page to its top <s> seconds
///                                      into the recording (as a reader would)
///     -LSDebugLiveCloseWindow YES      close the main window first (mini recorder only)
///     -LSDebugLiveShowWindow YES       put the main window on the current Space
///                                      (screenshots; the app is not activated)
/// Logs phases, sentences, translations, which speech model is in memory and
/// this process's memory to stdout ("[live] …").
@MainActor
enum LiveDebug {
    private static var cancellables = Set<AnyCancellable>()
    private static let start = Date()

    static func runIfRequested() {
        let defaults = UserDefaults.standard
        let record = defaults.double(forKey: "LSDebugLiveRecord")
        guard defaults.bool(forKey: "LSDebugLiveDownload") || record > 0 || PCMRecordingSession.debugFeedURL != nil else { return }
        // Perf runs measure the app, not this log.
        if defaults.string(forKey: "LSDebugPerf") == nil { observe() }
        if defaults.bool(forKey: "LSDebugLiveDownload") { LiveModelStore.shared.download() }
        guard record > 0 else { return }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(record * 1_000_000_000))
            while !LiveModelStore.shared.isReady {
                if case .failed = LiveModelStore.shared.state { return log("model failed: \(LiveModelStore.shared.state)") }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            if defaults.bool(forKey: "LSDebugLiveShowWindow") {
                for window in NSApp.windows where !(window is NSPanel) && window.canBecomeMain {
                    // Floating: only that shows over another app's full-screen Space.
                    // The Space behavior counts from the next time it is ordered in.
                    window.orderOut(nil)
                    window.level = .floating
                    window.collectionBehavior.insert([.canJoinAllSpaces, .fullScreenAuxiliary])
                    window.orderFrontRegardless()
                    log("main window \(window.frame.size) visible \(window.isVisible) onActiveSpace \(window.isOnActiveSpace)")
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            if defaults.bool(forKey: "LSDebugLiveCloseWindow") {
                for window in NSApp.windows where !(window is NSPanel) && window.canBecomeMain { window.close() }
                try? await Task.sleep(nanoseconds: 500_000_000)
                log("main window closed; windows left: \(NSApp.windows.filter { $0.isVisible }.map { "\(type(of: $0))" })")
            }
            log("start recording")
            ContentViewModel.shared.startRecording(origin: .mainWindow)
            let scrollUpAt = defaults.double(forKey: "LSDebugLiveScrollUpAt")
            if scrollUpAt > 0 {
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(scrollUpAt * 1_000_000_000))
                    log("scroll page to top: \(LiveScrollDebug.scrollPageToTop())")
                }
            }
            guard defaults.bool(forKey: "LSDebugLiveStopAtEnd") else { return }
            while !AudioRecorder.shared.debugFeedEnded {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            log("stop recording")
            ContentViewModel.shared.startDecoding()
            let second = defaults.double(forKey: "LSDebugLiveSecondRecording")
            guard second > 0 else { return }
            while ContentViewModel.shared.state != .idle {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            log("start second recording (queue processing \(TranscriptionQueue.shared.isProcessing))")
            ContentViewModel.shared.startRecording(origin: .mainWindow)
            try? await Task.sleep(nanoseconds: UInt64(second * 1_000_000_000))
            log("stop second recording")
            ContentViewModel.shared.startDecoding()
        }
    }

    private static func observe() {
        let live = LiveTranscriber.shared
        live.$phase.removeDuplicates().sink { phase in
            log("phase \(phase)")
            if phase == .live, TranscriptionService.shared.isEngineLoaded { log("VIOLATION: live started with the whisper model loaded") }
        }.store(in: &cancellables)
        LiveModelStore.shared.$state.removeDuplicates().sink { state in
            if case .downloading(let p) = state, Int(p * 100) % 10 != 0 { return }
            log("model \(state)")
        }.store(in: &cancellables)
        live.$sentences.sink { sentences in
            guard let last = sentences.last else { return }
            log("sentence \(last.id): \(last.text)\(last.translation.map { " ⇒ \($0)" } ?? "")")
        }.store(in: &cancellables)
        live.translator.$missingPack.compactMap { $0 }.sink { log("missing pack \($0.source)→\($0.target)") }
            .store(in: &cancellables)
        TranscriptionQueue.shared.$isProcessing.removeDuplicates().sink { log("queue processing \($0)") }
            .store(in: &cancellables)
        var whisperLoaded = TranscriptionService.shared.isEngineLoaded
        Timer.publish(every: 0.5, on: .main, in: .common).autoconnect().sink { _ in
            let loaded = TranscriptionService.shared.isEngineLoaded
            if loaded != whisperLoaded {
                whisperLoaded = loaded
                log("whisper model \(loaded ? "loaded" : "released"); live holds model: \(live.holdsModel)")
                if loaded, live.holdsModel { log("VIOLATION: whisper loaded while the streaming model is held") }
            }
        }.store(in: &cancellables)
        Timer.publish(every: 5, on: .main, in: .common).autoconnect().sink { _ in
            log("memory \(Int(footprintMB())) MB; live \(live.phase); whisper \(TranscriptionService.shared.isEngineLoaded)")
        }.store(in: &cancellables)
    }

    static func log(_ text: String) {
        print(String(format: "[live %6.1f] ", Date().timeIntervalSince(start)) + text)
        fflush(stdout)
    }

    private static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }
}
#endif
