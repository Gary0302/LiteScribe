import AppKit
import Combine
import SwiftUI

extension Notification.Name {
    /// userInfo["id"]: UUID of the note to select in the main window.
    static let openRecordingInLibrary = Notification.Name("LiteScribe.openRecordingInLibrary")
}

/// Whether the mini recorder shows live captions. One flag for both the
/// panel's height and the view's content, so the two never disagree.
@MainActor
final class MiniRecorderLayout: ObservableObject {
    static let shared = MiniRecorderLayout()
    @Published fileprivate(set) var showsCaptions = false
    private init() {}
}

/// A small floating recorder that stays above other apps (a lecture in Keynote,
/// a Zoom call…). It never steals focus, can be dragged anywhere, remembers
/// where it was put, and does not start recording just by opening.
@MainActor
final class MiniRecorder: NSObject, NSWindowDelegate {
    static let shared = MiniRecorder()

    static let size = NSSize(width: 344, height: 60)
    /// Room the live captions add under the controls (strip + hairline).
    static let captionHeight: CGFloat = LiveCaptionStrip.height + 1
    private static let originKey = "miniRecorderOrigin"
    private static let margin: CGFloat = 16

    private var panel: MiniRecorderPanel?
    /// Opened by the user (hotkey, menu) rather than by a recording starting.
    private var openedByUser = false
    private var autoHideTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private var hotkeyDownAt: Date?
    /// Live captions are open: the panel is taller, its top edge stays put.
    private var isExpanded = false

    var isVisible: Bool { panel?.isVisible == true }

    private override init() {
        super.init()
        // After a recording that opened the recorder itself is saved, put it
        // away again a few seconds later.
        ContentViewModel.shared.$lastSavedRecordingID
            .compactMap { $0 }
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleAutoHide() }
            .store(in: &cancellables)
        // Live captions open the panel downward while a recording has them.
        LiveTranscriber.shared.$isShown
            .combineLatest(ContentViewModel.shared.$state)
            .map { shown, state in shown && state == .recording }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] expanded in self?.setExpanded(expanded) }
            .store(in: &cancellables)
    }

    private var currentHeight: CGFloat {
        Self.size.height + (isExpanded ? Self.captionHeight : 0)
    }

    private func setExpanded(_ expanded: Bool) {
        guard expanded != isExpanded else { return }
        isExpanded = expanded
        MiniRecorderLayout.shared.showsCaptions = expanded
        guard let panel else { return }
        var frame = panel.frame
        let top = frame.maxY
        frame.size.height = currentHeight
        frame.origin.y = top - frame.size.height
        // Near the bottom of the screen it grows upward instead.
        if let visible = (panel.screen ?? NSScreen.main)?.visibleFrame, frame.minY < visible.minY {
            frame.origin.y = visible.minY
        }
        if panel.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
    }

    // MARK: Showing

    /// Builds the panel and draws it once, invisibly, ahead of the first
    /// recording. Doing this on the first press of Record froze the window for
    /// 60–150 ms (measured), right when the button should have changed to Stop.
    func prepare() {
        guard panel == nil else { return }
        let panel = makePanel()
        panel.setFrameOrigin(initialOrigin())
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        panel.displayIfNeeded()
        panel.orderOut(nil)
        panel.ignoresMouseEvents = false
        panel.alphaValue = 1
    }

    func show(byUser: Bool = false) {
        autoHideTask?.cancel()
        if byUser { openedByUser = true }
        AudioRecorder.shared.warmUp()
        let panel = self.panel ?? makePanel()
        if !panel.isVisible {
            let origin = initialOrigin()
            panel.setFrame(NSRect(x: origin.x, y: origin.y + Self.size.height - currentHeight,
                                  width: Self.size.width, height: currentHeight), display: false)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
                panel.animator().alphaValue = 1
            }
        } else {
            panel.orderFrontRegardless()
        }
    }

    func hide() {
        autoHideTask?.cancel()
        openedByUser = false
        if !ContentViewModel.shared.hasActiveSession {
            ContentViewModel.shared.acknowledgeSavedRecording()
        }
        guard let panel, panel.isVisible else { return }
        saveOrigin()
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {
                guard panel.alphaValue == 0 else { return }
                panel.orderOut(nil)
                panel.alphaValue = 1
            }
        })
    }

    func toggle() {
        isVisible ? hide() : show(byUser: true)
    }

    /// "Saved" stays for a few seconds. Then a recorder the user opened goes
    /// back to "Ready", and one that opened with the recording goes away.
    private func scheduleAutoHide() {
        autoHideTask?.cancel()
        autoHideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self else { return }
            let model = ContentViewModel.shared
            guard !model.hasActiveSession, model.state == .idle else { return }
            if self.openedByUser {
                model.acknowledgeSavedRecording()
            } else {
                self.hide()
            }
        }
    }

    // MARK: Hotkey

    /// Toggle mode: the first press opens the recorder, the next press records,
    /// and a press while recording stops and saves. Hold mode (Settings) records
    /// while the key is held.
    func hotkeyDown() {
        let model = ContentViewModel.shared
        hotkeyDownAt = Date()
        if model.hasActiveSession {
            model.startDecoding()
            return
        }
        guard model.state == .idle else { return }
        if AppPreferences.shared.holdToRecord {
            show(byUser: true)
            model.startRecording(origin: .miniRecorder)
            return
        }
        if !isVisible {
            show(byUser: true)
            return
        }
        model.startRecording(origin: .miniRecorder)
    }

    func hotkeyUp() {
        defer { hotkeyDownAt = nil }
        guard AppPreferences.shared.holdToRecord,
              let downAt = hotkeyDownAt, Date().timeIntervalSince(downAt) > 0.3 else { return }
        let model = ContentViewModel.shared
        if model.hasActiveSession { model.startDecoding() }
    }

    // MARK: Panel

    private func makePanel() -> MiniRecorderPanel {
        let panel = MiniRecorderPanel(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.title = "LiteScribe"
        let host = NSHostingView(rootView: MiniRecorderView(model: .shared).tint(LS.accent))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: Self.size)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        self.panel = panel
        return panel
    }

    nonisolated func windowDidMove(_ notification: Notification) {
        MainActor.assumeIsolated { saveOrigin() }
    }

    /// Saved as where the panel without captions would sit (same top edge),
    /// so opening and closing the captions never moves the remembered spot.
    private func saveOrigin() {
        guard let panel, panel.isVisible else { return }
        let origin = NSPoint(x: panel.frame.minX, y: panel.frame.maxY - Self.size.height)
        UserDefaults.standard.set(NSStringFromPoint(origin), forKey: Self.originKey)
    }

    /// The saved spot if it is still on a screen, otherwise the top-right
    /// corner of the screen with the mouse, out of the way of slides and video.
    private func initialOrigin() -> NSPoint {
        if let saved = UserDefaults.standard.string(forKey: Self.originKey) {
            let origin = NSPointFromString(saved)
            let frame = NSRect(origin: origin, size: Self.size)
            if let screen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(frame) }) {
                let visible = screen.visibleFrame
                return NSPoint(
                    x: min(max(origin.x, visible.minX), visible.maxX - Self.size.width),
                    y: min(max(origin.y, visible.minY), visible.maxY - Self.size.height)
                )
            }
        }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return NSPoint(x: visible.maxX - Self.size.width - Self.margin,
                       y: visible.maxY - Self.size.height - Self.margin)
    }
}

/// Can become key (for Space / Esc) without activating the app.
final class MiniRecorderPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - View

struct MiniRecorderView: View {
    @ObservedObject var model: ContentViewModel
    @ObservedObject private var microphones = MicrophoneService.shared
    @ObservedObject private var layout = MiniRecorderLayout.shared
    @State private var isConfirmingDiscard = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Phase: Equatable { case ready, connecting, recording, paused, saving, saved, noMicrophone, confirmDiscard }

    private var phase: Phase {
        if isConfirmingDiscard && model.hasActiveSession { return .confirmDiscard }
        switch model.state {
        case .connecting: return .connecting
        case .recording: return model.isPaused ? .paused : .recording
        case .decoding: return .saving
        default:
            if model.lastSavedRecordingID != nil { return .saved }
            return microphones.availableMicrophones.isEmpty ? .noMicrophone : .ready
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                content
            }
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .frame(height: MiniRecorder.size.height)
            if layout.showsCaptions {
                Rectangle().fill(LS.hairline).frame(height: 1)
                LiveCaptionStrip()
                    .transition(.opacity)
            }
        }
        // Top-aligned and as tall as the panel: while the panel grows or
        // shrinks around the captions, the controls stay where they are.
        .frame(width: MiniRecorder.size.width)
        .frame(minHeight: MiniRecorder.size.height, maxHeight: .infinity, alignment: .top)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(LS.page)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10))
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .animation(reduceMotion ? nil : LS.easeOut(0.18), value: phase)
        .animation(reduceMotion ? nil : LS.easeOut(0.2), value: layout.showsCaptions)
        .onChange(of: model.hasActiveSession) { _, active in
            if !active { isConfirmingDiscard = false }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
        case .ready:
            Button { model.startRecording(origin: .miniRecorder) } label: {
                RecordGlyph(kind: .record, size: 38)
            }
            .buttonStyle(PressableStyle(scale: 0.94))
            .keyboardShortcut(.space, modifiers: [])
            .help("Start recording (Space)")
            .accessibilityLabel("Start recording")

            VStack(alignment: .leading, spacing: 1) {
                Text("Ready to record")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize()
                MicrophoneMenu(microphones: microphones) {
                    HStack(spacing: 3) {
                        Text(microphones.currentMicrophone?.displayName ?? String(localized: "Microphone"))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 170, alignment: .leading)
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
            }
            .transition(.opacity)
            Spacer(minLength: 4)
            openLibraryButton
            hideButton

        case .connecting:
            ProgressView().controlSize(.small).frame(width: 38)
            Text("Connecting to microphone…")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            hideButton

        case .recording, .paused:
            Button { model.startDecoding() } label: {
                RecordGlyph(kind: .stop, size: 38)
            }
            .buttonStyle(PressableStyle(scale: 0.94))
            .keyboardShortcut(.space, modifiers: [])
            .help("Stop and save (Space)")
            .accessibilityLabel("Stop and save")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if phase == .recording {
                        RecordingDot()
                    } else {
                        Text("Paused")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    }
                    RecordingClock(meter: model.meter, isPaused: phase == .paused, isStarting: model.isSlowToStart)
                }
                .fixedSize()
                WaveformView(meter: model.meter, bars: 22, height: 14, isPaused: phase == .paused)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)

            Button { model.togglePause() } label: {
                RoundControl(systemImage: phase == .paused ? "play.fill" : "pause.fill", size: 30)
            }
            .buttonStyle(PressableStyle(scale: 0.94))
            .help(phase == .paused ? "Resume" : "Pause")
            .accessibilityLabel(phase == .paused ? "Resume" : "Pause")

            Menu {
                Button("Open LiteScribe") { openLibrary(nil) }
                Divider()
                Button("Discard Recording…", role: .destructive) { isConfirmingDiscard = true }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 24, height: 28)
            }
            .menuStyle(.button)
            .buttonStyle(QuietButtonStyle(minSize: 26))
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More")
            hideButton

        case .confirmDiscard:
            Image(systemName: "trash")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(LS.record)
                .frame(width: 38)
            Text("Discard this recording?")
                .font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 4)
            Button("Cancel") { isConfirmingDiscard = false }
                .buttonStyle(QuietButtonStyle(minSize: 26, horizontalPadding: 8))
                .keyboardShortcut(.cancelAction)
            Button("Discard") {
                isConfirmingDiscard = false
                model.discardRecording()
            }
            .buttonStyle(PillButtonStyle(tint: LS.record))

        case .saving:
            ProgressView().controlSize(.small).frame(width: 38)
            Text("Saving…")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)

        case .saved:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 26))
                .foregroundStyle(.green)
                .frame(width: 38)
            VStack(alignment: .leading, spacing: 1) {
                Text("Saved")
                    .font(.system(size: 13, weight: .semibold))
                Text("Transcribing in the background")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button("Open") { openLibrary(model.lastSavedRecordingID) }
                .buttonStyle(PillButtonStyle())
            Button { model.startRecording(origin: .miniRecorder) } label: {
                Image(systemName: "record.circle")
            }
            .buttonStyle(QuietButtonStyle(minSize: 26))
            .help("Record again")
            .accessibilityLabel("Record again")
            hideButton

        case .noMicrophone:
            Image(systemName: "mic.slash")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.orange)
                .frame(width: 38)
            Text("No microphone found")
                .font(.system(size: 13, weight: .semibold))
            Spacer(minLength: 4)
            hideButton
        }
    }

    private var openLibraryButton: some View {
        Button { openLibrary(nil) } label: {
            Image(systemName: "macwindow")
        }
        .buttonStyle(QuietButtonStyle(minSize: 26))
        .help("Open LiteScribe")
        .accessibilityLabel("Open LiteScribe")
    }

    private var hideButton: some View {
        Button { MiniRecorder.shared.hide() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .semibold))
        }
        .buttonStyle(QuietButtonStyle(minSize: 26))
        .keyboardShortcut(phase == .confirmDiscard ? nil : .cancelAction)
        .help(model.hasActiveSession ? "Hide (keeps recording)" : "Hide")
        .accessibilityLabel(model.hasActiveSession ? "Hide, keep recording" : "Hide")
    }

    private func openLibrary(_ id: UUID?) {
        (NSApplication.shared.delegate as? AppDelegate)?.showMainWindow()
        if let id {
            NotificationCenter.default.post(name: .openRecordingInLibrary, object: nil, userInfo: ["id": id])
        }
        MiniRecorder.shared.hide()
    }
}

/// Pulsing red dot shown while recording (static with Reduce Motion).
struct RecordingDot: View {
    var body: some View {
        PulsingFill(color: .systemRed)
            .frame(width: 7, height: 7)
            .accessibilityHidden(true)
    }
}

/// Microphone picker as a native menu (with a custom label).
struct MicrophoneMenu<Label: View>: View {
    @ObservedObject var microphones: MicrophoneService
    @ViewBuilder var label: () -> Label

    var body: some View {
        Menu {
            if microphones.availableMicrophones.isEmpty {
                Text("No microphones available")
            } else {
                let builtIn = microphones.availableMicrophones.filter(\.isBuiltIn)
                let external = microphones.availableMicrophones.filter { !$0.isBuiltIn }
                Section("Built-in") {
                    ForEach(builtIn) { item($0) }
                }
                if !external.isEmpty {
                    Section("External") {
                        ForEach(external) { item($0) }
                    }
                }
            }
        } label: {
            label()
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose microphone")
    }

    @ViewBuilder
    private func item(_ microphone: MicrophoneService.AudioDevice) -> some View {
        Toggle(microphone.displayName, isOn: Binding(
            get: { microphones.currentMicrophone?.id == microphone.id },
            set: { if $0 { microphones.selectMicrophone(microphone) } }
        ))
    }
}
