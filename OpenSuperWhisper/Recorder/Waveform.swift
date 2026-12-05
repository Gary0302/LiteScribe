import AppKit
import QuartzCore
import SwiftUI

/// Where the waveform is scrolled to, as a function of time. Pure arithmetic,
/// in bars, so it can be tested without a window.
///
/// Audio arrives unevenly (the system hands it over in bursts of about 100 ms,
/// and the main thread is sometimes late), but the bars must slide at one
/// steady speed. So the strip never shows the newest bars at once: it keeps a
/// few of them ready beyond its visible edge (the runway) and slides towards
/// them. A late burst only shortens the runway; the motion does not stop
/// unless the runway is used up.
struct WaveformScroll: Equatable {
    static let barsPerSecond = LevelSlicer.slicesPerSecond
    /// Bars to have ready before the strip starts to move: 3 bars are 200 ms.
    static let runway = 3.0
    /// The runway the speed settles on, measured right after a burst arrived.
    static let settledRunway = runway + 1
    /// With more than this ready, the audio was not being shown for a while
    /// (main thread blocked, Mac asleep): skip ahead instead of racing through it.
    static let maxRunway = 14.0
    /// How far the speed leans to bring the runway back to `settledRunway`.
    static let speedRange = 0.85...1.35

    /// A slide from one position to another; positions are bars scrolled in.
    struct Motion: Equatable {
        var from = 0.0
        var to = 0.0
        var start = 0.0
        var duration = 0.0
    }

    /// Bars received so far.
    private(set) var total = 0
    private(set) var motion = Motion()
    private var smoothedRunway = WaveformScroll.settledRunway

    // What went wrong, for tests and the DEBUG performance report.
    /// Times the strip used up its runway and stopped while it was sliding.
    private(set) var stops = 0
    /// Times it skipped ahead.
    private(set) var skips = 0
    /// The shortest runway seen just before a burst arrived while sliding.
    private(set) var lowestRunway = Double.infinity

    /// Bars scrolled in at `time` (fractional while sliding).
    func position(at time: Double) -> Double {
        guard motion.duration > 0, time < motion.start + motion.duration else { return motion.to }
        let progress = max(0, (time - motion.start) / motion.duration)
        return motion.from + (motion.to - motion.from) * progress
    }

    /// `count` new bars arrived at `time`: returns the motion to show them with.
    @discardableResult
    mutating func add(_ count: Int, at time: Double) -> Motion {
        guard count > 0 else { return motion }
        var position = position(at: time)
        let isAtRest = position >= motion.to
        let before = Double(total) - position
        total += count
        var runway = Double(total) - position

        if isAtRest {
            if motion.duration > 0, before <= 0 { stops += 1 }
        } else {
            lowestRunway = min(lowestRunway, before)
        }
        if runway > Self.maxRunway {
            position = Double(total) - Self.settledRunway
            runway = Self.settledRunway
            smoothedRunway = runway
            skips += 1
        } else if isAtRest {
            // Not moving (start, pause, or it ran dry): wait for a full runway.
            guard runway >= Self.runway else {
                motion = Motion(from: position, to: position, start: time, duration: 0)
                return motion
            }
            smoothedRunway = Self.settledRunway
        } else {
            smoothedRunway += 0.3 * (runway - smoothedRunway)
        }

        let lean = 1 + 0.15 * (smoothedRunway - Self.settledRunway)
        let speed = Self.barsPerSecond * min(Self.speedRange.upperBound, max(Self.speedRange.lowerBound, lean))
        motion = Motion(from: position, to: Double(total), start: time, duration: runway / speed)
        return motion
    }
}

/// When the recording animations may run continuously.
///
/// A continuous animation costs the app nothing, but the window server
/// redraws the screen for every frame of it: on a 120 Hz display a pulsing dot
/// alone kept it at a third of a CPU core. So each animation asks for no more
/// frames than it needs, and none run with Reduce Motion, in Low Power Mode or
/// when switched off in Settings (the waveform then moves a bar at a time and
/// the dot stays lit).
enum RecordingAnimation {
    static var isContinuous: Bool {
        AppPreferences.shared.smoothRecordingAnimation
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    /// The waveform slides about one point per frame at 60 frames a second.
    static let waveformFrameRate = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
    /// A slow fade does not need more.
    static let pulseFrameRate = CAFrameRateRange(minimum: 10, maximum: 20, preferred: 15)
}

#if DEBUG
/// Launch switches for comparing what each part of the recording animation costs.
enum AnimationDebug {
    static let noFade = UserDefaults.standard.bool(forKey: "LSDebugWaveNoFade")
    static let steps = UserDefaults.standard.bool(forKey: "LSDebugWaveStep")
    static let waveFPS = Float(UserDefaults.standard.integer(forKey: "LSDebugWaveFPS"))
    static let noPulse = UserDefaults.standard.bool(forKey: "LSDebugNoPulse")
    static let pulseFPS = Float(UserDefaults.standard.integer(forKey: "LSDebugPulseFPS"))
}
#endif

/// The live input levels of the recording, shared by every waveform strip on
/// screen (sidebar, welcome page, mini recorder). Main thread only.
@MainActor
final class WaveformFeed {
    /// Levels kept for a strip that appears, or is resized, mid-recording.
    static let capacity = 96

    private(set) var scroll = WaveformScroll()
    /// The last `capacity` levels; bar `index` is at `index % capacity`.
    private var recent = [Float](repeating: 0, count: WaveformFeed.capacity)
    private let strips = NSHashTable<WaveformStripView>.weakObjects()

    func add(_ strip: WaveformStripView) {
        strips.add(strip)
        strip.reload()
    }

    func remove(_ strip: WaveformStripView) {
        strips.remove(strip)
    }

    /// The level of bar `index`; 0 (drawn as a dot) before the recording began.
    func level(at index: Int) -> Float {
        guard index >= 0, index < scroll.total, index >= scroll.total - Self.capacity else { return 0 }
        return recent[index % Self.capacity]
    }

    func reset() {
        scroll = WaveformScroll()
        for strip in strips.allObjects { strip.reload() }
    }

    /// New levels from the recorder, oldest first (one per bar).
    func receive(_ levels: [Float], at time: CFTimeInterval = CACurrentMediaTime()) {
        guard !levels.isEmpty else { return }
        let first = scroll.total
        for (offset, level) in levels.enumerated() {
            recent[(first + offset) % Self.capacity] = level
        }
        scroll.add(levels.count, at: time)
        for strip in strips.allObjects { strip.show(barsFrom: first) }
    }
}

/// The live input level as bars sliding left.
///
/// The bars are layers in a row that Core Animation slides: the window server
/// moves it at the display's refresh rate, so the motion stays smooth without
/// the app drawing a single frame. When audio arrives (about ten times a
/// second) the app only places the one or two new bars and tells the row how
/// far to slide; bars that slid out are reused for the new ones. Redrawing the
/// strip from SwiftUI on every frame cost a third of a CPU core.
final class WaveformStripView: NSView {
    private let feed: WaveformFeed
    private let barWidth: CGFloat
    private let spacing: CGFloat
    private let row = CALayer()
    private let fade = CAGradientLayer()
    /// Bar `index` is drawn by `barLayers[index mod count]`.
    private var barLayers: [CALayer] = []
    /// The bar at x = 0 of the row; moved along so that coordinates stay small.
    private var origin = 0
    private var resolvedTint = CGColor.clear

    var tint: NSColor {
        didSet { if tint != oldValue { applyTint() } }
    }

    private var pitch: CGFloat { barWidth + spacing }
    private static let slideKey = "slide"
    private static let rebaseAfter = 4096

    init(feed: WaveformFeed, barWidth: CGFloat, spacing: CGFloat, tint: NSColor) {
        self.feed = feed
        self.barWidth = barWidth
        self.spacing = spacing
        self.tint = tint
        super.init(frame: .zero)
        wantsLayer = true
        layer = CALayer()
        layer?.masksToBounds = true
        row.anchorPoint = .zero
        layer?.addSublayer(row)
        // Bars fade in and out over the last bar and a half instead of popping at the edges.
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        fade.colors = [CGColor.clear, CGColor.black, CGColor.black, CGColor.clear]
        layer?.mask = fade
        #if DEBUG
        if AnimationDebug.noFade { layer?.mask = nil }
        #endif
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        MainActor.assumeIsolated {
            if window == nil { feed.remove(self) } else { feed.add(self) }
        }
    }

    override func layout() {
        super.layout()
        MainActor.assumeIsolated { reload() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTint()
    }

    private func withoutAnimation(_ changes: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        changes()
        CATransaction.commit()
    }

    /// Rebuilds the row for the current size and shows where the recording is now.
    @MainActor
    func reload() {
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return }
        // Enough layers for what is visible plus the longest runway, and a spare on each side.
        let count = Int((size.width / pitch).rounded(.up)) + Int(WaveformScroll.maxRunway) + 4
        assert(count <= WaveformFeed.capacity)
        withoutAnimation {
            fade.frame = bounds
            let edge = min(0.45, Double(pitch * 1.5 / size.width))
            fade.locations = [0, NSNumber(value: edge), NSNumber(value: 1 - edge), 1]
            row.bounds = CGRect(origin: .zero, size: size)
            if barLayers.count != count {
                barLayers.forEach { $0.removeFromSuperlayer() }
                barLayers = (0..<count).map { _ in
                    let bar = CALayer()
                    bar.cornerRadius = barWidth / 2
                    row.addSublayer(bar)
                    return bar
                }
                applyTint()
            }
            let total = feed.scroll.total
            origin = total - count
            for index in (total - count)..<total { place(index) }
        }
        slide()
    }

    /// Bars `first...` are new: place them and slide on.
    @MainActor
    func show(barsFrom first: Int) {
        guard !barLayers.isEmpty else { return }
        let total = feed.scroll.total
        withoutAnimation {
            let oldest = total - barLayers.count
            if total - origin > Self.rebaseAfter {
                origin = oldest
                for index in oldest..<max(first, oldest) { place(index) }
            }
            for index in max(first, oldest)..<total { place(index) }
        }
        slide()
    }

    @MainActor
    private func place(_ index: Int) {
        let count = barLayers.count
        let bar = barLayers[((index % count) + count) % count]
        let height = max(barWidth, CGFloat(feed.level(at: index)) * bounds.height)
        bar.frame = CGRect(x: CGFloat(index - origin) * pitch, y: (bounds.height - height) / 2,
                           width: barWidth, height: height)
    }

    /// Where the row sits when `position` bars have scrolled in: the newest of
    /// them is at the right edge.
    private func rowX(at position: Double) -> CGFloat {
        bounds.width - barWidth - CGFloat(position - 1 - Double(origin)) * pitch
    }

    /// Applies the feed's current motion to the row.
    @MainActor
    private func slide() {
        let motion = feed.scroll.motion
        var slides = RecordingAnimation.isContinuous
        #if DEBUG
        if AnimationDebug.steps { slides = false }
        #endif
        withoutAnimation {
            // Not sliding: the bars step in as they arrive.
            row.position = CGPoint(x: rowX(at: slides ? motion.to : Double(feed.scroll.total)), y: 0)
        }
        row.removeAnimation(forKey: Self.slideKey)
        guard slides, motion.duration > 0, motion.to > motion.from else { return }
        let slide = CABasicAnimation(keyPath: "position.x")
        slide.fromValue = rowX(at: motion.from)
        slide.toValue = rowX(at: motion.to)
        slide.beginTime = row.convertTime(motion.start, from: nil)
        slide.duration = motion.duration
        slide.timingFunction = CAMediaTimingFunction(name: .linear)
        slide.preferredFrameRateRange = RecordingAnimation.waveformFrameRate
        #if DEBUG
        if AnimationDebug.waveFPS > 0 {
            slide.preferredFrameRateRange = CAFrameRateRange(minimum: min(15, AnimationDebug.waveFPS), maximum: AnimationDebug.waveFPS, preferred: AnimationDebug.waveFPS)
        }
        #endif
        row.add(slide, forKey: Self.slideKey)
    }

    /// The bars' colour in the current drawing appearance: 85 % of the tint's
    /// own opacity. The paused grey is already half transparent and must not
    /// come out darker than a label.
    static func barColor(for tint: NSColor) -> CGColor {
        let own = tint.usingColorSpace(.sRGB)?.alphaComponent ?? 1
        return tint.withAlphaComponent(own * 0.85).cgColor
    }

    private func applyTint() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedTint = Self.barColor(for: tint)
        }
        withoutAnimation {
            barLayers.forEach { $0.backgroundColor = resolvedTint }
        }
    }
}

/// The waveform strip in SwiftUI. It is not rebuilt as the bars move: the
/// strip listens to the meter's feed itself.
struct WaveformView: NSViewRepresentable {
    let meter: RecordingMeter
    var bars = 22
    var barWidth: CGFloat = 2.5
    var spacing: CGFloat = 2
    var height: CGFloat = 18
    var isPaused = false

    private var tint: NSColor { isPaused ? .secondaryLabelColor : .systemRed }

    func makeNSView(context: Context) -> WaveformStripView {
        WaveformStripView(feed: meter.waveform, barWidth: barWidth, spacing: spacing, tint: tint)
    }

    func updateNSView(_ strip: WaveformStripView, context: Context) {
        strip.tint = tint
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: WaveformStripView, context: Context) -> CGSize? {
        CGSize(width: CGFloat(bars) * (barWidth + spacing) - spacing, height: height)
    }
}

/// A dot or capsule that fades in and out for as long as it is on screen. The
/// pulse is a Core Animation animation, which the window server runs by itself;
/// the same pulse as a repeating SwiftUI animation kept the app re-evaluating
/// and committing the window on every frame (about 10% of a CPU core for one dot).
struct PulsingFill: NSViewRepresentable {
    var color: NSColor
    /// Opacity of the fill at its brightest.
    var alpha: CGFloat = 1
    /// Opacity at the dim end of the pulse, relative to the brightest.
    var dimmed: Float = 0.35
    var period: CFTimeInterval = 0.9

    func makeNSView(context: Context) -> PulsingFillView {
        PulsingFillView(color: color, alpha: alpha, dimmed: dimmed, period: period)
    }

    func updateNSView(_ view: PulsingFillView, context: Context) {
        view.color = color
    }
}

final class PulsingFillView: NSView {
    var color: NSColor {
        didSet { if color != oldValue { applyColor() } }
    }
    private let alpha: CGFloat
    private let dimmed: Float
    private let period: CFTimeInterval
    private let dot = CALayer()
    private static let pulseKey = "pulse"

    init(color: NSColor, alpha: CGFloat, dimmed: Float, period: CFTimeInterval) {
        self.color = color
        self.alpha = alpha
        self.dimmed = dimmed
        self.period = period
        super.init(frame: .zero)
        wantsLayer = true
        layer = CALayer()
        layer?.addSublayer(dot)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.frame = bounds
        dot.cornerRadius = min(bounds.width, bounds.height) / 2
        CATransaction.commit()
        applyColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor()
    }

    /// Animations are dropped when a layer leaves the window, so the pulse is
    /// (re)started whenever the dot is shown.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        dot.removeAnimation(forKey: Self.pulseKey)
        guard window != nil, RecordingAnimation.isContinuous else { return }
        #if DEBUG
        if AnimationDebug.noPulse { return }
        #endif
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = dimmed
        pulse.duration = period
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pulse.preferredFrameRateRange = RecordingAnimation.pulseFrameRate
        #if DEBUG
        if AnimationDebug.pulseFPS > 0 {
            pulse.preferredFrameRateRange = CAFrameRateRange(minimum: min(10, AnimationDebug.pulseFPS), maximum: AnimationDebug.pulseFPS, preferred: AnimationDebug.pulseFPS)
        }
        #endif
        dot.add(pulse, forKey: Self.pulseKey)
    }

    private func applyColor() {
        var resolved = CGColor.clear
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolved = color.withAlphaComponent(alpha).cgColor
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.backgroundColor = resolved
        CATransaction.commit()
    }
}

/// The elapsed time of the recording. It observes the meter itself, so the
/// views around it are not rebuilt every second.
struct RecordingClock: View {
    @ObservedObject var meter: RecordingMeter
    var isPaused = false
    /// The microphone is taking a moment to start: say so instead of showing 0:00.
    var isStarting = false
    var font: Font = LS.timer

    var body: some View {
        let clock = RecordingStatusLine.clock(meter.seconds)
        Text(isStarting ? String(localized: "Starting…") : clock)
            .font(font)
            .foregroundStyle(isPaused || isStarting ? Color.secondary : Color.primary)
            .accessibilityLabel(isStarting
                ? String(localized: "Starting…")
                : (isPaused
                    ? String(localized: "Paused, \(clock) recorded")
                    : String(localized: "Recording, \(clock)")))
    }
}
