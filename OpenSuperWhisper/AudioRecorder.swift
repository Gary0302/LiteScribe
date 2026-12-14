import AVFoundation
import Foundation
import SwiftUI
import AppKit
import CoreAudio

class AudioRecorder: NSObject, ObservableObject {
    @Published private(set) var startFailure: RecordingStartFailure?
    @Published var isRecording = false
    @Published var isPlaying = false
    @Published var currentlyPlayingURL: URL?
    @Published var canRecord = false
    @Published var isConnecting = false
    @Published private(set) var isPaused = false
    /// Set when a paused recording cannot be resumed (the message of the error).
    @Published private(set) var resumeFailure: String?

    static let minimumRecordingDuration: TimeInterval = 1.0
    static let temporaryFileMaxAge: TimeInterval = 24 * 60 * 60
    /// Extra audio captured after a stop request, so the tail of the last word
    /// (released together with the hotkey) is not clipped.
    static let stopTailDuration: TimeInterval = 0.25
    
    // Serializes all recording state mutations (start/stop/cancel/connection monitoring)
    // so a stop arriving right after a start can never overtake it.
    private let workQueue = DispatchQueue(label: "com.opensuperwhisper.audiorecorder")
    
    private var recordingSession: PCMRecordingSession? {
        didSet {
            liveLock.lock()
            liveSession = recordingSession
            liveLock.unlock()
        }
    }
    /// Read from the main thread for the timer and level meter.
    private let liveLock = NSLock()
    private var liveSession: PCMRecordingSession?
    /// Called on the main thread when `drainLevels()` has new input levels
    /// (about ten times a second while capturing, never while paused or idle).
    /// Nothing polls for them: no audio, no work.
    var onLevels: (() -> Void)?
    /// True while a call of `onLevels` is on its way to the main thread, so a
    /// busy main thread gets one call for everything it missed, not a queue of them.
    private var isLevelsNoticePending = false
    private var audioPlayer: AVAudioPlayer?
    private var notificationSound: NSSound?
    private let temporaryDirectory: URL
    private var currentRecordingURL: URL?
    private var notificationObserver: Any?
    private var microphoneChangeObserver: Any?
    private var connectionCheckTimer: DispatchSourceTimer?
    private var recordingDeviceID: AudioDeviceID?
    private var previousDefaultInputDeviceID: AudioDeviceID?

    // MARK: - Singleton Instance

    static let shared = AudioRecorder()
    
    static var temporaryRecordingsDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("temp_recordings")
    }
    
    override private init() {
        temporaryDirectory = Self.temporaryRecordingsDirectory
        
        super.init()
        createTemporaryDirectoryIfNeeded()
        workQueue.async { [temporaryDirectory] in
            Self.cleanupOldTemporaryFiles(in: temporaryDirectory, olderThan: Self.temporaryFileMaxAge)
        }
        setup()
    }
    
    deinit {
        if let observer = notificationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = microphoneChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }
    
    private func setup() {
        updateCanRecordStatus()
        
        notificationObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureDeviceWasConnected,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateCanRecordStatus()
        }
        
        NotificationCenter.default.addObserver(
            forName: .AVCaptureDeviceWasDisconnected,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateCanRecordStatus()
        }
        
        microphoneChangeObserver = NotificationCenter.default.addObserver(
            forName: .microphoneDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateCanRecordStatus()
        }
    }
    
    private func updateCanRecordStatus() {
        canRecord = MicrophoneService.shared.getActiveMicrophone() != nil
    }
    
    private func createTemporaryDirectoryIfNeeded() {
        do {
            try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        } catch {
            print("Failed to create temporary recordings directory: \(error)")
        }
    }
    
    static func cleanupOldTemporaryFiles(in directory: URL, olderThan maxAge: TimeInterval) {
        let fileManager = FileManager.default
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        
        let cutoff = Date().addingTimeInterval(-maxAge)
        for file in files {
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey])
            if let modified = values?.contentModificationDate, modified < cutoff {
                try? fileManager.removeItem(at: file)
            }
        }
    }
    
    // Loaded once: decoding the mp3 from disk takes ~15 ms on the main thread,
    // which drops frames of the indicator appear animation on every hotkey press.
    private static let cachedNotificationSound: NSSound? = {
        guard let soundURL = Bundle.main.url(forResource: "notification", withExtension: "mp3"),
              let sound = NSSound(contentsOf: soundURL, byReference: false) else {
            print("Failed to load notification sound file")
            return nil
        }
        sound.volume = 0.3
        return sound
    }()
    
    private func playNotificationSound() {
        guard let sound = Self.cachedNotificationSound else {
            NSSound.beep()
            return
        }
        if sound.isPlaying {
            sound.stop()
        }
        sound.play()
        notificationSound = sound
    }
    
    /// `liveSink` gets the audio as 16 kHz mono while it is recorded (the live
    /// preview); it is called on the writer's queue.
    func startRecording(sessionID: UUID = UUID(), liveSink: (([Float]) -> Void)? = nil) {
        // Everything below costs CoreAudio HAL round-trips (device queries,
        // AudioQueue start for the notification sound) — 20-35 ms that used to
        // block the main thread right when the indicator appear animation
        // starts, so the whole start sequence runs on the work queue.
        let playSound = AppPreferences.shared.playSoundOnRecordStart
        workQueue.async {
            guard self.recordingSession == nil else { return }
            #if DEBUG
            if PCMRecordingSession.debugFeedURL != nil {
                self.updateRecordingState(isRecording: false, isConnecting: false)
                self.performStart(activeMic: nil, monitorConnection: false, sessionID: sessionID, liveSink: liveSink)
                return
            }
            #endif
            guard let activeMic = MicrophoneService.shared.getActiveMicrophone() else {
                self.failStart(sessionID: sessionID, message: String(localized: "No audio input is available."))
                return
            }
            
            guard Self.isMicrophoneAuthorized else {
                self.failStart(sessionID: sessionID, message: String(localized: "Microphone access is not granted. Enable it in System Settings."))
                return
            }
            if playSound {
                self.playNotificationSound()
            }
            
            let requiresConnection = MicrophoneService.shared.isActiveMicrophoneRequiresConnection()
            self.updateRecordingState(isRecording: false, isConnecting: requiresConnection)
            self.performStart(activeMic: activeMic, monitorConnection: requiresConnection, sessionID: sessionID, liveSink: liveSink)
        }
    }
    
    // MARK: - Warm-up

    private static let warmUpQueue = DispatchQueue(label: "com.gary.LiteScribe.audio-warm-up", qos: .utility)
    private static let warmUpLock = NSLock()
    private static var lastWarmUp: Date?
    /// The first use of audio in a process asks macOS's audio component
    /// service (AudioComponentRegistrar) for its list, and macOS stops that
    /// service whenever memory is tight. If it has to be started again, the
    /// answer takes one and a half to two seconds: that was the long pause
    /// after the first press of Record (measured: 1.7 s before the first
    /// sample, against 0.25 s). The warm-up asks at launch, in the background;
    /// the process keeps the list, so later recordings do not ask again.
    static let warmUpInterval: TimeInterval = 120

    /// Wakes the capture path ahead of a likely recording (app activated, mini
    /// recorder shown, pointer over Record) by doing what a start does, minus
    /// starting: no audio is captured and the microphone indicator stays off.
    /// Runs on its own queue so a recording never waits behind it.
    func warmUp() {
        Self.warmUpLock.lock()
        let isDue = Self.lastWarmUp.map { Date().timeIntervalSince($0) > Self.warmUpInterval } ?? true
        if isDue { Self.lastWarmUp = Date() }
        Self.warmUpLock.unlock()
        guard isDue else { return }
        let directory = temporaryDirectory
        Self.warmUpQueue.async {
            // Before access is granted, touching the input would make macOS ask for it.
            guard Self.isMicrophoneAuthorized else {
                Self.warmUpLock.lock()
                Self.lastWarmUp = nil
                Self.warmUpLock.unlock()
                return
            }
            self.liveLock.lock()
            let isCapturing = self.liveSession != nil
            self.liveLock.unlock()
            guard !isCapturing else { return }
            Self.askAudioComponentService()
            let engine = AVAudioEngine()
            let format = engine.inputNode.outputFormat(forBus: 0)
            let url = directory.appendingPathComponent("warm-up-\(UUID().uuidString).wav")
            _ = try? PCMRecordingWriter(url: url, inputFormat: format)
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Fetches the full component list (with audio unit extensions) from the
    /// component service, so that no later audio call has to. Only the first
    /// call in a process reaches the service; it touches no microphone.
    private static func askAudioComponentService() {
        let halOutput = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0
        )
        _ = AVAudioUnitComponentManager.shared().components(matching: halOutput)
    }

    private static var isMicrophoneAuthorized: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    private func performStart(activeMic: MicrophoneService.AudioDevice?, monitorConnection: Bool, sessionID: UUID,
                              liveSink: (([Float]) -> Void)? = nil) {
        guard recordingSession == nil else { return }
        
        let fileURL = temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        currentRecordingURL = fileURL
        
        print("start record file to \(fileURL)")
        
        var channelCount = 1
        #if os(macOS)
        if let activeMic = activeMic {
            switchSystemDefaultInput(to: activeMic)
            channelCount = MicrophoneService.shared.getInputChannelCount(for: activeMic)
            print("Recording with \(channelCount) input channel(s) from \(activeMic.displayName)")
        }
        #endif
        
        do {
            let session = try PCMRecordingSession(url: fileURL, onLevels: { [weak self] in
                self?.noticeLevels()
            }, onSamples: liveSink) { [weak self] error in
                self?.workQueue.async {
                    guard let self, self.currentRecordingURL == fileURL else { return }
                    _ = self.performStop(discard: false)
                    self.failStart(sessionID: sessionID, message: error.localizedDescription)
                }
            }
            recordingSession = session
            try session.start()
            // No whisper decoding state here: a lecture is transcribed after it
            // ends, and the state (hundreds of MB, built on the GPU) would
            // compete with the first seconds of capture and then sit unused
            // for the whole recording. Transcription creates its own.
            if monitorConnection {
                startConnectionMonitoring()
            } else {
                updateRecordingState(isRecording: true, isConnecting: false)
            }
            print("Recording started successfully")
        } catch {
            print("Failed to start recording: \(error)")
            recordingSession = nil
            currentRecordingURL = nil
            restoreSystemDefaultInputIfNeeded()
            failStart(sessionID: sessionID, message: error.localizedDescription)
        }
    }

    private func failStart(sessionID: UUID, message: String) {
        DispatchQueue.main.async {
            self.isRecording = false
            self.isConnecting = false
            self.startFailure = RecordingStartFailure(sessionID: sessionID, message: message)
        }
    }

    func stopRecording() async -> RecordedAudio? {
        await withCheckedContinuation { continuation in
            workQueue.async {
                guard let recorder = self.recordingSession, let url = self.currentRecordingURL else {
                    continuation.resume(returning: self.performStop(discard: false))
                    return
                }
                
                // Detach the session immediately (UI state, connection monitoring),
                // then keep capturing a short tail before actually stopping, so the
                // end of the last word released together with the hotkey survives.
                self.recordingSession = nil
                self.currentRecordingURL = nil
                self.stopConnectionMonitoring()
                self.updateRecordingState(isRecording: false, isConnecting: false)
                
                self.workQueue.asyncAfter(deadline: .now() + Self.stopTailDuration) {
                    let recording: RecordedAudio?
                    do { recording = try recorder.finish() }
                    catch {
                        self.preserveCaptureFailure(error)
                        self.restoreSystemDefaultInputIfNeeded()
                        continuation.resume(returning: nil)
                        return
                    }
                    // A new recording may have started during the tail window;
                    // it will restore the system input itself when it stops.
                    if self.recordingSession == nil {
                        self.restoreSystemDefaultInputIfNeeded()
                    }
                    
                    if let recording, recording.duration >= Self.minimumRecordingDuration {
                        continuation.resume(returning: recording)
                    } else {
                        try? FileManager.default.removeItem(at: url)
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
    }
    
    /// Elapsed recorded time (pauses excluded) and the input level 0…1.
    func liveStats() -> (seconds: TimeInterval, level: Float) {
        liveLock.lock()
        let session = liveSession
        liveLock.unlock()
        return session?.stats ?? (0, 0)
    }

    /// Audio thread: tells the main thread, once, that levels are waiting.
    private func noticeLevels() {
        liveLock.lock()
        let isPending = isLevelsNoticePending
        isLevelsNoticePending = true
        liveLock.unlock()
        guard !isPending else { return }
        DispatchQueue.main.async {
            self.liveLock.lock()
            self.isLevelsNoticePending = false
            self.liveLock.unlock()
            self.onLevels?()
        }
    }

    #if DEBUG
    /// `-LSDebugLiveFeed`: the whole file has been recorded.
    var debugFeedEnded: Bool {
        liveLock.lock()
        let session = liveSession
        liveLock.unlock()
        return session?.debugFeedEnded ?? false
    }
    #endif

    /// Input levels captured since the last call, one per waveform bar.
    func drainLevels() -> [Float] {
        liveLock.lock()
        let session = liveSession
        liveLock.unlock()
        return session?.drainLevels() ?? []
    }

    func pauseRecording() {
        workQueue.async {
            guard let session = self.recordingSession else { return }
            session.pause()
            DispatchQueue.main.async { self.isPaused = true }
        }
    }

    func resumeRecording() {
        workQueue.async {
            guard let session = self.recordingSession else { return }
            do {
                try session.resume()
                DispatchQueue.main.async { self.isPaused = false }
            } catch {
                DispatchQueue.main.async {
                    self.isPaused = false
                    self.resumeFailure = error.localizedDescription
                }
            }
        }
    }

    /// Throws the recording away. Stopping the audio engine can take a while
    /// (tens of milliseconds, seconds when macOS audio is struggling), so it
    /// happens on the work queue; the published state changes at once, so a
    /// caller on the main thread sees "not recording" when this returns.
    func cancelRecording() {
        let publishesNow = Thread.isMainThread
        if publishesNow { applyRecordingState(isRecording: false, isConnecting: false) }
        workQueue.async {
            _ = self.performStop(discard: true, publishesState: !publishesNow)
        }
    }

    private func performStop(discard: Bool, publishesState: Bool = true) -> RecordedAudio? {
        let recording: RecordedAudio?
        var failed = false
        if discard {
            recordingSession?.cancel()
            recording = nil
        } else {
            do { recording = try recordingSession?.finish() }
            catch {
                preserveCaptureFailure(error)
                failed = true
                recording = nil
            }
        }
        recordingSession = nil
        stopConnectionMonitoring()
        restoreSystemDefaultInputIfNeeded()
        if publishesState { updateRecordingState(isRecording: false, isConnecting: false) }
        
        guard let url = currentRecordingURL else { return nil }
        currentRecordingURL = nil
        
        guard !failed else { return nil }
        guard let recording, recording.duration >= Self.minimumRecordingDuration else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return recording
    }
    
    private func preserveCaptureFailure(_ error: Error) {
        Task { @MainActor in
            if let failure = error as? RecordingCaptureError {
                await RecordingStore.shared.preserveFailedDictation(failure.audio, error: failure.underlying)
            } else {
                AppErrorCenter.shared.report(String(localized: "Recording failed"), error: error)
            }
        }
    }

    #if os(macOS)
    private func switchSystemDefaultInput(to device: MicrophoneService.AudioDevice) {
        guard let targetID = MicrophoneService.shared.getCoreAudioDeviceID(for: device) else { return }
        recordingDeviceID = targetID
        
        let currentDefault = MicrophoneService.shared.getCurrentSystemDefaultInputDevice()
        guard currentDefault != targetID else { return }
        
        if MicrophoneService.shared.setSystemDefaultInputDevice(targetID) {
            previousDefaultInputDeviceID = currentDefault
            print("Set system default input to: \(device.displayName)")
        }
    }
    
    private func restoreSystemDefaultInputIfNeeded() {
        guard let previous = previousDefaultInputDeviceID else { return }
        previousDefaultInputDeviceID = nil
        
        // Restore only if the default is still the device we set,
        // so a manual change made by the user during recording is kept.
        if MicrophoneService.shared.getCurrentSystemDefaultInputDevice() == recordingDeviceID {
            _ = MicrophoneService.shared.setSystemDefaultInputDevice(previous)
        }
    }
    #else
    private func switchSystemDefaultInput(to device: MicrophoneService.AudioDevice) {}
    private func restoreSystemDefaultInputIfNeeded() {}
    #endif
    
    func moveTemporaryRecording(from tempURL: URL, to finalURL: URL) throws {

        let directory = finalURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        try FileManager.default.moveItem(at: tempURL, to: finalURL)
    }
    
    func playRecording(url: URL) {
        // Stop current playback if any
        stopPlaying()
        
        do {
            audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer?.delegate = self
            audioPlayer?.play()
            isPlaying = true
            currentlyPlayingURL = url
        } catch {
            print("Failed to play recording: \(error), url: \(url)")
            isPlaying = false
            currentlyPlayingURL = nil
        }
    }
    
    func stopPlaying() {
        audioPlayer?.stop()
        audioPlayer = nil
        isPlaying = false
        currentlyPlayingURL = nil
    }
    
    /// Held while capturing so idle sleep can't cut a long lecture short
    /// (the display may still sleep). Touched on the main queue only.
    private var sleepActivity: NSObjectProtocol?

    private func updateRecordingState(isRecording: Bool, isConnecting: Bool) {
        DispatchQueue.main.async {
            self.applyRecordingState(isRecording: isRecording, isConnecting: isConnecting)
        }
    }

    /// Main thread only.
    private func applyRecordingState(isRecording: Bool, isConnecting: Bool) {
        if self.isRecording != isRecording { self.isRecording = isRecording }
        if self.isConnecting != isConnecting { self.isConnecting = isConnecting }
        if !isRecording && !isConnecting && isPaused { isPaused = false }
        if isRecording || isConnecting {
            if sleepActivity == nil {
                sleepActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleSystemSleepDisabled],
                    reason: "Recording audio for transcription"
                )
            }
        } else if let activity = sleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            sleepActivity = nil
        }
    }
    
    private func startConnectionMonitoring() {
        stopConnectionMonitoring()
        
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        timer.schedule(deadline: .now() + 0.05, repeating: 0.05)
        let initialFileSize: Int64 = 4096
        var growthCount = 0
        
        timer.setEventHandler { [weak self] in
            guard let self = self, let _ = self.recordingSession, let url = self.currentRecordingURL else { return }
            
            let currentFileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            let totalGrowth = currentFileSize - initialFileSize
            
            if totalGrowth > 8000 {
                growthCount += 1
            }
            
            if growthCount >= 2 {
                self.stopConnectionMonitoring()
                self.updateRecordingState(isRecording: true, isConnecting: false)
            }
        }
        connectionCheckTimer = timer
        timer.resume()
    }
    
    private func stopConnectionMonitoring() {
        connectionCheckTimer?.cancel()
        connectionCheckTimer = nil
    }
}

extension AudioRecorder: AVAudioPlayerDelegate {
    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        isPlaying = false
        currentlyPlayingURL = nil
    }
}
