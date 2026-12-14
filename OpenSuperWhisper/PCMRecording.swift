import AVFoundation
import Accelerate
import Foundation

struct RecordedAudio {
    let url: URL
    let samples: [Float]

    var duration: TimeInterval { Double(samples.count) / 16000 }
}

struct RecordingCaptureError: Error {
    let audio: RecordedAudio
    let underlying: Error
}

final class PCMRecordingWriter {
    private let url: URL
    private var file: AVAudioFile?
    private let converter: AVAudioConverter
    private let output: AVAudioPCMBuffer
    private var channels: [[Float]]
    /// Gets each piece of converted audio as 16 kHz mono (the live preview).
    /// Called on the writer's queue; must return quickly.
    private let onSamples: (([Float]) -> Void)?

    init(url: URL, inputFormat: AVAudioFormat, onSamples: (([Float]) -> Void)? = nil) throws {
        self.url = url
        self.onSamples = onSamples
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | inputFormat.channelCount) else {
            throw TranscriptionError.audioConversionFailed
        }
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000,
                                   interleaved: true, channelLayout: layout)
        guard let converter = AVAudioConverter(from: inputFormat, to: format),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else {
            throw TranscriptionError.audioConversionFailed
        }
        self.converter = converter
        self.output = output
        channels = Array(repeating: [], count: Int(format.channelCount))
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        converter.channelMap = (0..<inputFormat.channelCount).map { NSNumber(value: $0) }
        file = try AVAudioFile(forWriting: url, settings: format.settings,
                              commonFormat: .pcmFormatInt16, interleaved: true)
    }

    func append(_ buffer: AVAudioPCMBuffer) throws {
        guard file != nil else { throw TranscriptionError.audioConversionFailed }
        var consumed = false
        try convert { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
    }

    func finish() throws -> RecordedAudio {
        guard file != nil else { throw TranscriptionError.audioConversionFailed }
        try convert { _, status in
            status.pointee = .endOfStream
            return nil
        }
        file = nil
        return RecordedAudio(url: url, samples: mixedSamples())
    }

    func closeAfterFailure() -> RecordedAudio {
        file = nil
        return RecordedAudio(url: url, samples: mixedSamples())
    }

    private func convert(_ input: @escaping AVAudioConverterInputBlock) throws {
        guard let file else { throw TranscriptionError.audioConversionFailed }
        var status = AVAudioConverterOutputStatus.haveData
        while status == .haveData {
            output.frameLength = 0
            var error: NSError?
            status = converter.convert(to: output, error: &error, withInputFrom: input)
            if let error { throw error }
            guard status != .error else { throw TranscriptionError.audioConversionFailed }
            guard output.frameLength > 0 else { continue }
            try file.write(from: output)
            let data = output.int16ChannelData![0]
            let count = channels.count
            for channel in 0..<count {
                for frame in 0..<Int(output.frameLength) {
                    channels[channel].append(Float(data[frame * count + channel]) / 32768)
                }
            }
            if let onSamples {
                let frames = Int(output.frameLength)
                var mono = [Float](repeating: 0, count: frames)
                let scale = 1 / (32768 * Float(count))
                for frame in 0..<frames {
                    var sum: Int32 = 0
                    for channel in 0..<count { sum += Int32(data[frame * count + channel]) }
                    mono[frame] = Float(sum) * scale
                }
                onSamples(mono)
            }
        }
    }

    private func mixedSamples() -> [Float] {
        if channels.count == 1 { return channels[0] }
        let frameCount = channels[0].count
        let workers = frameCount > 160000 ? ProcessInfo.processInfo.activeProcessorCount : 1
        let framesPerWorker = frameCount / workers
        let inputChunkSize = workers == 1 ? 1_048_576 : 262_144
        let chunkSize = min(inputChunkSize, max(8 * 1024 * 1024 / (channels.count * 4), 65536))
        var result = [Float]()
        result.reserveCapacity(frameCount)
        for worker in 0..<workers {
            let start = worker * framesPerWorker
            let end = worker == workers - 1 ? frameCount : start + framesPerWorker
            for offset in stride(from: start, to: end, by: chunkSize) {
                let range = offset..<min(offset + chunkSize, end)
                let active = channels.indices.filter { channel in
                    var energy: Float = 0
                    for sample in channels[channel][range] { energy += sample * sample }
                    return sqrtf(energy / Float(range.count)) > 0.0001
                }
                let selected = active.isEmpty ? Array(channels.indices) : active
                let normalization = 1 / Float(selected.count)
                for frame in range {
                    var sample: Float = 0
                    for channel in selected { sample += channels[channel][frame] }
                    result.append(sample * normalization)
                }
            }
        }
        return result
    }
}

/// Recorded time of a capture: counts delivered frames and ignores (drops)
/// everything that arrives while paused.
struct CaptureClock {
    let sampleRate: Double
    private(set) var frames: Double = 0
    var isPaused = false

    init(sampleRate: Double) {
        self.sampleRate = max(sampleRate, 1)
    }

    /// False while paused: the buffer must not be written.
    mutating func accept(frames count: Int) -> Bool {
        guard !isPaused else { return false }
        frames += Double(count)
        return true
    }

    var seconds: TimeInterval { frames / sampleRate }
}

/// Cuts the captured audio into equal slices of time and gives one input level
/// (0…1) per slice, however the system chops the audio into buffers
/// (AVAudioEngine delivers about 100 ms at a time). The live waveform shows one
/// bar per slice, so its bars are evenly spaced in time.
struct LevelSlicer {
    static let slicesPerSecond = 15.0

    let framesPerSlice: Int
    private var sumOfSquares: Float = 0
    private var frames = 0

    init(sampleRate: Double, slicesPerSecond: Double = LevelSlicer.slicesPerSecond) {
        framesPerSlice = max(1, Int((max(sampleRate, 1) / slicesPerSecond).rounded()))
    }

    /// Feeds samples; returns the levels of the slices they completed.
    mutating func consume(_ samples: UnsafeBufferPointer<Float>) -> [Float] {
        guard let base = samples.baseAddress else { return [] }
        var levels: [Float] = []
        var index = 0
        while index < samples.count {
            let take = min(framesPerSlice - frames, samples.count - index)
            var partial: Float = 0
            vDSP_svesq(base + index, 1, &partial, vDSP_Length(take))
            sumOfSquares += partial
            frames += take
            index += take
            if frames == framesPerSlice {
                levels.append(Self.level(meanSquare: sumOfSquares / Float(framesPerSlice)))
                sumOfSquares = 0
                frames = 0
            }
        }
        return levels
    }

    /// Drops the unfinished slice (pause).
    mutating func reset() {
        sumOfSquares = 0
        frames = 0
    }

    /// RMS mapped from -55…-5 dBFS to 0…1.
    static func level(meanSquare: Float) -> Float {
        let decibels = 10 * log10(max(meanSquare, 1e-14))
        return min(1, max(0, (decibels + 55) / 50))
    }
}

final class PCMRecordingSession {
    private let engine = AVAudioEngine()
    private let queue = DispatchQueue(label: "com.opensuperwhisper.pcm", qos: .userInitiated)
    private let writer: PCMRecordingWriter
    private var failure: Error?
    private let onFailure: (Error) -> Void

    // Pause state and live statistics, shared between the audio tap thread and
    // the UI. Elapsed time counts captured frames, so paused time never counts.
    private let statsLock = NSLock()
    private var clock: CaptureClock
    private var lastLevel: Float = 0
    private var slicer: LevelSlicer
    /// Levels not yet shown by the waveform (bounded: nobody may be watching).
    private var pendingLevels: [Float] = []
    private static let maxPendingLevels = 64
    /// Called on the audio thread when `drainLevels()` has something new.
    private let onLevels: (() -> Void)?

    init(url: URL, onLevels: (() -> Void)? = nil, onSamples: (([Float]) -> Void)? = nil,
         onFailure: @escaping (Error) -> Void = { _ in }) throws {
        self.onFailure = onFailure
        self.onLevels = onLevels
        #if DEBUG
        if let feed = Self.debugFeedURL {
            let file = try AVAudioFile(forReading: feed)
            writer = try PCMRecordingWriter(url: url, inputFormat: file.processingFormat, onSamples: onSamples)
            clock = CaptureClock(sampleRate: file.processingFormat.sampleRate)
            slicer = LevelSlicer(sampleRate: file.processingFormat.sampleRate)
            debugFile = file
            return
        }
        #endif
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        writer = try PCMRecordingWriter(url: url, inputFormat: format, onSamples: onSamples)
        clock = CaptureClock(sampleRate: format.sampleRate)
        slicer = LevelSlicer(sampleRate: format.sampleRate)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.handle(buffer)
        }
        engine.prepare()
    }

    /// Audio thread: counts the buffer and hands a copy to the writer's queue.
    private func handle(_ buffer: AVAudioPCMBuffer) {
        guard accept(buffer) else { return }
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            queue.async { self.recordFailure(TranscriptionError.audioConversionFailed) }
            return
        }
        copy.frameLength = buffer.frameLength
        let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for index in source.indices {
            memcpy(destination[index].mData!, source[index].mData!, Int(source[index].mDataByteSize))
        }
        queue.async {
            guard self.failure == nil else { return }
            do { try self.writer.append(copy) }
            catch { self.recordFailure(error) }
        }
    }

    #if DEBUG
    /// `-LSDebugLiveFeed <audio file>`: QA records this file at real-time pace
    /// instead of the microphone (no device switch, no microphone use).
    static var debugFeedURL: URL? {
        guard let path = UserDefaults.standard.string(forKey: "LSDebugLiveFeed"), !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path)
    }
    private var debugFile: AVAudioFile?
    private var debugTimer: DispatchSourceTimer?
    private var isDebugFeed: Bool { debugFile != nil }

    private func startDebugFeed() {
        guard let file = debugFile else { return }
        let frames = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.gary.LiteScribe.debug-feed"))
        timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in
            guard let self, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else { return }
            if (try? file.read(into: buffer, frameCount: frames)) == nil || buffer.frameLength == 0 {
                // The file ended: silence from here on, as a quiet room would give.
                buffer.frameLength = frames
                for channel in 0..<Int(file.processingFormat.channelCount) {
                    memset(buffer.floatChannelData![channel], 0, Int(frames) * MemoryLayout<Float>.size)
                }
            }
            self.handle(buffer)
        }
        debugTimer = timer
        timer.resume()
    }

    var debugFeedEnded: Bool {
        guard let file = debugFile else { return false }
        return file.framePosition >= file.length
    }
    #else
    private var isDebugFeed: Bool { false }
    private func startDebugFeed() {}
    #endif

    private func recordFailure(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        onFailure(error)
    }

    func start() throws {
        if isDebugFeed { return startDebugFeed() }
        try engine.start()
    }

    private func stopCapture() {
        #if DEBUG
        if isDebugFeed {
            debugTimer?.cancel()
            debugTimer = nil
            return
        }
        #endif
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
    }

    /// Counts the buffer and updates the levels; false while paused (dropped).
    private func accept(_ buffer: AVAudioPCMBuffer) -> Bool {
        statsLock.lock()
        guard clock.accept(frames: Int(buffer.frameLength)) else {
            statsLock.unlock()
            return false
        }
        var hasNewLevels = false
        if let channels = buffer.floatChannelData, buffer.frameLength > 0 {
            let levels = slicer.consume(UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength)))
            if let newest = levels.last { lastLevel = newest }
            hasNewLevels = !levels.isEmpty
            pendingLevels.append(contentsOf: levels)
            if pendingLevels.count > Self.maxPendingLevels {
                pendingLevels.removeFirst(pendingLevels.count - Self.maxPendingLevels)
            }
        }
        statsLock.unlock()
        if hasNewLevels { onLevels?() }
        return true
    }

    /// The levels captured since the last call, oldest first (one per waveform bar).
    func drainLevels() -> [Float] {
        statsLock.lock()
        defer { statsLock.unlock() }
        guard !pendingLevels.isEmpty else { return [] }
        let levels = pendingLevels
        pendingLevels.removeAll(keepingCapacity: true)
        return levels
    }

    /// Pauses without touching the audio engine: buffers keep arriving and
    /// are dropped (not written, not counted). Restarting a paused
    /// AVAudioEngine input could hang inside CoreAudio (seen on macOS 15.1),
    /// which would block saving the recording; dropping buffers cannot.
    func pause() {
        statsLock.lock()
        clock.isPaused = true
        lastLevel = 0
        slicer.reset()
        statsLock.unlock()
    }

    func resume() throws {
        statsLock.lock()
        clock.isPaused = false
        statsLock.unlock()
    }

    /// Recorded (not wall-clock) time and the latest input level 0…1.
    var stats: (seconds: TimeInterval, level: Float) {
        statsLock.lock()
        defer { statsLock.unlock() }
        return (clock.seconds, lastLevel)
    }

    func cancel() {
        stopCapture()
        queue.sync {}
    }

    func finish() throws -> RecordedAudio {
        stopCapture()
        return try queue.sync {
            do {
                if let failure { throw failure }
                return try writer.finish()
            } catch {
                throw RecordingCaptureError(audio: writer.closeAfterFailure(), underlying: error)
            }
        }
    }
}
