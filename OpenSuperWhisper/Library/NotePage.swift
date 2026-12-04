import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A note as one page: an editable title, a property line, the recording,
/// your own notes on one quiet line, then the transcript and its translation
/// as plain reading text (Plain Text Editor's feel: one centred column,
/// monospaced, generous lines). Everything edits in place and saves itself.
struct NotePage: View {
    @StateObject private var model: NoteEditorModel
    @StateObject private var find = FindReplaceController()
    @StateObject private var translator = TranslationController()
    @StateObject private var counter = StatsCounter()
    @State private var tab: Tab = .transcript
    /// In Side by Side, the column you last typed in (find works on it).
    @State private var activeEditor: Editor = .transcript
    @State private var isConfirmingRetranslate = false
    @FocusState private var focus: Field?
    @Namespace private var tabUnderline
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(NoteTextStyle.fontKey) private var fontName = NoteTextFont.monospaced.rawValue
    @AppStorage(NoteTextStyle.sizeKey) private var fontSize = NoteTextStyle.defaultSize

    enum Tab: Hashable, CaseIterable {
        case transcript, translation, sideBySide

        var title: String {
            switch self {
            case .transcript: return String(localized: "Transcript")
            case .translation: return String(localized: "Translation")
            case .sideBySide: return String(localized: "Side by Side")
            }
        }
    }

    enum Editor { case transcript, translation }

    private enum Field: Hashable { case title }

    /// The model is created once per note (StateObject's autoclosure), not on
    /// every redraw of the list.
    init(recording: Recording) {
        _model = StateObject(wrappedValue: NoteEditorModel(recording: recording))
    }

    init(model: NoteEditorModel) {
        _model = StateObject(wrappedValue: model)
    }

    // MARK: Layout

    private var column: CGFloat { NoteTextStyle.column }
    private var gutter: CGFloat { NoteTextStyle.gutter }
    /// Side by Side: two reading columns with narrower gutters, so both keep
    /// the full 580 pt measure beside an open sidebar on a 1512 pt screen
    /// (and do not re-wrap while the sidebar slides).
    private var paneGutter: CGFloat { 20 }
    private var sideBySideWidth: CGFloat { 2 * (column + 2 * paneGutter) + 1 }
    /// The header never moves between tabs; Side by Side widens only the text below it.
    private var headerWidth: CGFloat { column }

    private var textFont: NSFont {
        (NoteTextFont(rawValue: fontName) ?? .monospaced).font(size: CGFloat(fontSize))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .frame(maxWidth: headerWidth, alignment: .leading)
                .padding(.horizontal, gutter)
                .frame(maxWidth: .infinity)

            Rectangle().fill(LS.hairline).frame(height: 1)

            // minWidth/minHeight 0: the page always takes the window's size and
            // never grows the window to fit its content.
            content
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .clipped()

            statusBar
        }
        .background(LS.page)
        .tint(LS.accent)
        .toolbar { toolbarContent }
        .background { keyboardShortcuts }
        .modifier(TranslationSessionHost(controller: translator))
        .onAppear {
            translator.attach(model)
            wireHandles()
            attachFind()
            counter.update(activeText)
            #if DEBUG
            applyDebugArguments()
            #endif
        }
        .onDisappear {
            translator.cancel()
            model.close()
        }
        .onChange(of: tab) { _, _ in
            attachFind()
            counter.update(activeText)
        }
        .onChange(of: activeEditor) { _, _ in
            attachFind()
            counter.update(activeText)
        }
        .onChange(of: model.transcript) { _, _ in counter.update(activeText) }
        .onChange(of: model.translation) { _, _ in counter.update(activeText) }
        .onReceive(NotificationCenter.default.publisher(for: .focusNoteTitle)) { _ in focus = .title }
        .confirmationDialog(
            String(localized: "Replace your edited translation?"),
            isPresented: $isConfirmingRetranslate,
            titleVisibility: .visible
        ) {
            Button("Retranslate", role: .destructive) { translator.translate() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your changes to the translation will be replaced.")
        }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            titleField
            properties
            if let player = model.player, player.isAvailable {
                AudioBar(player: player)
            }
            NotesLine(text: $model.annotation)
            tabBar
                .padding(.top, 4)
            if find.isVisible {
                FindReplaceBar(controller: find)
                    .padding(.bottom, 8)
            }
        }
        .padding(.top, 20)
    }

    /// The automatic title is drawn as normal text (a placeholder would be grey)
    /// and becomes editable text as soon as the field is focused.
    private var titleField: some View {
        ZStack(alignment: .topLeading) {
            if model.title.isEmpty && focus != .title {
                Text(model.recording.displayTitle)
                    .font(LS.pageTitle)
                    .foregroundStyle(LS.ink)
                    .lineLimit(3)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            TextField("", text: $model.title, axis: .vertical)
                .font(LS.pageTitle)
                .foregroundStyle(LS.ink)
                .textFieldStyle(.plain)
                .lineLimit(1...3)
                .focused($focus, equals: .title)
                .onSubmit { focus = nil }
                .onChange(of: focus) { _, field in
                    if field == .title && model.title.isEmpty {
                        model.title = model.recording.displayTitle
                    }
                }
                .accessibilityLabel("Title")
        }
    }

    private var properties: some View {
        HStack(spacing: 14) {
            Label(model.recording.timestamp.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
            if model.recording.duration > 0 {
                Label(NoteExporter.formatDuration(model.recording.duration), systemImage: "waveform")
            }
            if model.recording.isTextImport {
                Label("Imported text", systemImage: "doc.text")
            } else if let source = NoteExporter.importedSourceURL(for: model.recording) {
                Label(source.lastPathComponent, systemImage: "square.and.arrow.down")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if model.recording.isEdited {
                Text("Edited")
                    .font(.system(size: 10.5, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(LS.subtleFill))
                    .help("The transcript was corrected by hand")
            }
            Spacer(minLength: 8)
            saveState
        }
        .font(.system(size: 12))
        .foregroundStyle(LS.mutedInk)
        .labelStyle(PropertyLabelStyle())
    }

    @ViewBuilder
    private var saveState: some View {
        switch model.saveState {
        case .saved:
            EmptyView()
        case .pending, .saving:
            Text("Saving…")
        case .failed(let message):
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color(nsColor: NoteTextColors.warning))
                Text("Not saved").foregroundStyle(Color(nsColor: NoteTextColors.warning))
                Button("Retry") { Task { await model.saveNow() } }
                    .buttonStyle(QuietButtonStyle(minSize: 20, horizontalPadding: 6))
            }
            .help(message)
        }
    }

    // MARK: Tabs and tools (one quiet row)

    private var tabBar: some View {
        HStack(alignment: .center, spacing: 18) {
            ForEach(Tab.allCases, id: \.self) { item in
                Button {
                    withAnimation(reduceMotion ? nil : LS.easeOut(0.2)) { tab = item }
                } label: {
                    Text(item.title)
                }
                .buttonStyle(TabButtonStyle(isSelected: tab == item, underline: tabUnderline))
                .accessibilityAddTraits(tab == item ? .isSelected : [])
            }
            Spacer(minLength: 8)
            tools
        }
        .frame(height: 32)
    }

    @ViewBuilder
    /// Full tools when they fit beside the tabs; in a narrow column the
    /// language and Retranslate move into the translation's ⋯ menu.
    private var tools: some View {
        ViewThatFits(in: .horizontal) {
            toolsRow(compact: false)
            toolsRow(compact: true)
        }
    }

    private func toolsRow(compact: Bool) -> some View {
        HStack(spacing: 2) {
            switch tab {
            case .transcript:
                findButton
                cleanUpMenu
            case .translation:
                translationTools(compact: compact)
                if !model.translation.isEmpty { findButton }
            case .sideBySide:
                findButton
                cleanUpMenu
                if !model.translation.isEmpty {
                    if !compact {
                        Rectangle().fill(LS.hairline).frame(width: 1, height: 16).padding(.horizontal, 6)
                    }
                    translationTools(compact: compact)
                }
            }
        }
        .fixedSize()
    }

    private var findButton: some View {
        Button {
            attachFind()
            find.open(replace: false)
        } label: {
            Image(systemName: "magnifyingglass").font(.system(size: 12.5, weight: .medium))
        }
        .buttonStyle(QuietButtonStyle())
        .help("Find & Replace (⌘F)")
        .accessibilityLabel("Find & Replace")
    }

    private var cleanUpMenu: some View {
        Menu {
            Button("Convert to Traditional Chinese") {
                model.transcriptHandle.apply { ChineseScript.traditional.convert($0) }
            }
            Button("Convert to Simplified Chinese") {
                model.transcriptHandle.apply { ChineseScript.simplified.convert($0) }
            }
            Divider()
            Button("Fix Spacing Between Chinese and English") {
                model.transcriptHandle.apply { AutocorrectWrapper.format($0) }
            }
            Button("Add Paragraph Breaks") {
                model.transcriptHandle.apply { NoteExporter.paragraphs($0, respectExistingBreaks: false) }
            }
        } label: {
            Image(systemName: "wand.and.stars")
                .font(.system(size: 12.5, weight: .medium))
                .frame(width: 28, height: 28)
        }
        .menuStyle(.button)
        .buttonStyle(QuietButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Clean up the transcript (each step can be undone with ⌘Z)")
        .accessibilityLabel("Clean Up")
        .disabled(model.isLocked)
    }

    /// "English ▾ · Retranslate · ⋯" once a translation exists; progress while translating.
    @ViewBuilder
    private func translationTools(compact: Bool) -> some View {
        if translator.isBusy && !model.translation.isEmpty {
            if compact {
                Text(translator.progress.formatted(.percent.precision(.fractionLength(0))))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(LS.mutedInk)
                Button { translator.cancel() } label: {
                    Image(systemName: "xmark").font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(QuietButtonStyle())
                .help("Cancel")
                .accessibilityLabel("Cancel")
            } else {
                TranslationProgressRow(controller: translator, showsBar: false)
            }
        } else if !model.translation.isEmpty {
            if !compact {
                TargetLanguageMenu(controller: translator) { _ in requestRetranslate() }
                Button("Retranslate") { requestRetranslate() }
                    .buttonStyle(QuietButtonStyle(minSize: 26, horizontalPadding: 8))
                    .lineLimit(1)
                    .fixedSize()
                    .help("Translate the transcript again")
            }
            Menu {
                if compact {
                    Picker("Translate into", selection: Binding(
                        get: { translator.target },
                        set: { id in
                            guard id != translator.target else { return }
                            translator.target = id
                            translator.refreshAvailability()
                            requestRetranslate()
                        }
                    )) {
                        ForEach(TranslationLanguages.all, id: \.id) { language in
                            Text(language.name).tag(language.id)
                        }
                    }
                    .pickerStyle(.inline)
                    Button("Retranslate") { requestRetranslate() }
                    Divider()
                }
                Button("Copy Translation") { copy(model.translation) }
                Divider()
                Button("Delete Translation") { model.translationHandle.apply { _ in "" } }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12.5, weight: .medium))
                    .frame(width: 28, height: 28)
            }
            .menuStyle(.button)
            .buttonStyle(QuietButtonStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .help("More for the translation")
            .accessibilityLabel("Translation Options")
        }
    }

    private func requestRetranslate() {
        if TranslationController.isEdited(model.translation, for: model.id) {
            isConfirmingRetranslate = true
        } else {
            translator.translate()
        }
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .transcript:
            transcriptPane(inset: gutter)
        case .translation:
            translationPane(compact: false, inset: gutter)
        case .sideBySide:
            // Plain stack in one hosting view: both columns are opaque pages
            // (HSplitView hosted each pane in its own transparent NSHostingView).
            HStack(spacing: 0) {
                transcriptPane(inset: paneGutter)
                Rectangle().fill(LS.hairline).frame(width: 1)
                translationPane(compact: true, inset: paneGutter)
            }
            .frame(maxWidth: sideBySideWidth)
            .frame(maxWidth: .infinity)
            .background(LS.page)
        }
    }

    private func transcriptPane(inset: CGFloat) -> some View {
        VStack(spacing: 0) {
            if model.isLocked {
                TranscribingBanner(recording: model.recording)
                    .frame(maxWidth: column)
                    .padding(.horizontal, inset)
                    .padding(.top, 14)
            }
            PlainTextEditor(
                text: $model.transcript,
                isEditable: !model.isLocked,
                handle: model.transcriptHandle,
                font: textFont,
                accessibilityLabel: String(localized: "Transcript"),
                placeholder: transcriptPlaceholder,
                maxTextWidth: column,
                horizontalInset: inset,
                verticalInset: NoteTextStyle.topInset,
                lineHeight: NoteTextStyle.lineHeight,
                paragraphSpacing: NoteTextStyle.paragraphSpacing
            )
        }
        .background(LS.page)
    }

    private func translationPane(compact: Bool, inset: CGFloat) -> some View {
        VStack(spacing: 0) {
            if translator.isBusy && !model.translation.isEmpty {
                ThinProgressBar(value: translator.progress).frame(height: 2)
            }
            TranslationPanel(
                model: model,
                controller: translator,
                font: textFont,
                maxTextWidth: column,
                horizontalInset: inset,
                isCompact: compact
            )
        }
    }

    private var transcriptPlaceholder: String {
        guard model.transcript.isEmpty, !model.isLocked else { return "" }
        return model.recording.status == .failed
            ? String(localized: "This recording could not be transcribed. Use Transcribe Again in the ⋯ menu.")
            : String(localized: "No speech was detected in this recording.")
    }

    // MARK: Status bar

    private var statusBar: some View {
        VStack(spacing: 0) {
            Rectangle().fill(LS.hairline).frame(height: 1)
            Text(statusText)
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(LS.mutedInk)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 24)
        }
        .accessibilityElement(children: .combine)
    }

    private var statusText: String {
        guard counter.stats.characters > 0 else { return "" }
        var parts = [counter.stats.summary]
        if model.recording.duration > 0 { parts.append(RecordingStatusLine.clock(model.recording.duration)) }
        return parts.joined(separator: " · ")
    }

    private var activeText: String {
        switch tab {
        case .transcript: return model.transcript
        case .translation: return model.translation
        case .sideBySide: return activeEditor == .translation ? model.translation : model.transcript
        }
    }

    // MARK: Find wiring

    private func wireHandles() {
        model.transcriptHandle.onFocus = { activeEditor = .transcript }
        model.translationHandle.onFocus = { activeEditor = .translation }
        let find = self.find
        for handle in [model.transcriptHandle, model.translationHandle] {
            handle.onFindCommand = { [weak find] command in find?.perform(command) }
        }
    }

    private var activeHandle: TextViewHandle {
        switch tab {
        case .transcript: return model.transcriptHandle
        case .translation: return model.translationHandle
        case .sideBySide: return activeEditor == .translation ? model.translationHandle : model.transcriptHandle
        }
    }

    private func attachFind() {
        find.attach(activeHandle)
    }

    // MARK: Keyboard

    /// ⌘F / ⌥⌘F open the find bar from anywhere on the page; ⌘+ ⌘− ⌘0 size the
    /// text. Not animated: keyboard actions happen instantly.
    private var keyboardShortcuts: some View {
        ZStack {
            Button("") { attachFind(); find.open(replace: false) }
                .keyboardShortcut("f", modifiers: .command)
            Button("") { attachFind(); find.open(replace: true) }
                .keyboardShortcut("f", modifiers: [.command, .option])
            Button("") { fontSize = NoteTextStyle.bigger(fontSize) }
                .keyboardShortcut("=", modifiers: .command)
            Button("") { fontSize = NoteTextStyle.bigger(fontSize) }
                .keyboardShortcut("+", modifiers: .command)
            Button("") { fontSize = NoteTextStyle.smaller(fontSize) }
                .keyboardShortcut("-", modifiers: .command)
            Button("") { fontSize = NoteTextStyle.defaultSize }
                .keyboardShortcut("0", modifiers: .command)
        }
        .buttonStyle(.plain)
        .frame(width: 0, height: 0)
        .opacity(0)
        .accessibilityHidden(true)
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Button("Copy Transcript") { copy(model.transcript) }
                    .disabled(model.transcript.isEmpty)
                Button("Copy Translation") { copy(model.translation) }
                    .disabled(model.translation.isEmpty)
                Divider()
                Button("Export as Markdown…") { exportMarkdown() }
                Button("Show Markdown File in Finder") {
                    Task {
                        await model.saveNow()
                        NoteExporter.revealInFinder(model.recording)
                    }
                }
                Divider()
                Section("Text") {
                    Picker("Font", selection: $fontName) {
                        ForEach(NoteTextFont.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    Button("Bigger") { fontSize = NoteTextStyle.bigger(fontSize) }
                        .keyboardShortcut("+", modifiers: .command)
                        .disabled(fontSize >= NoteTextStyle.sizes.upperBound)
                    Button("Smaller") { fontSize = NoteTextStyle.smaller(fontSize) }
                        .keyboardShortcut("-", modifiers: .command)
                        .disabled(fontSize <= NoteTextStyle.sizes.lowerBound)
                    Button("Default Size (\(Int(NoteTextStyle.defaultSize)) pt)") { fontSize = NoteTextStyle.defaultSize }
                        .keyboardShortcut("0", modifiers: .command)
                        .disabled(fontSize == NoteTextStyle.defaultSize)
                }
                Divider()
                if !model.recording.isTextImport {
                    Button("Transcribe Again") { TranscribeAgain.request(model.recording) }
                        .disabled(model.isLocked)
                }
                Button("Open in New Window") { NoteEditorWindows.show(model.recording) }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .help("Copy, export, text size and more")
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        ToastCenter.shared.show(String(localized: "Copied"))
    }

    private func exportMarkdown() {
        Task {
            await model.saveNow()
            let recording = (try? await RecordingStore.shared.fetchRecording(id: model.id)) ?? model.recording
            let panel = NSSavePanel()
            panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
            panel.nameFieldStringValue = NoteExporter.sanitize(recording.displayTitle) + ".md"
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do {
                let text = NoteExporter.render(recording, language: AppPreferences.shared.whisperLanguage)
                try text.write(to: url, atomically: true, encoding: .utf8)
                ToastCenter.shared.show(String(localized: "Exported"))
            } catch {
                AppErrorCenter.shared.report(String(localized: "Export failed"), error: error)
            }
        }
    }

    // MARK: Debug

    #if DEBUG
    /// Launch arguments for screenshots without synthesized clicks:
    /// `-LSDebugTab transcript|translation|sideBySide`, `-LSDebugFind <query>`,
    /// `-LSDebugFindReplace YES`, `-LSDebugReplace <text>`,
    /// `-LSDebugNoteText <text>` (only with `-LSDebugNoSave YES`, nothing is saved),
    /// `-LSDebugNoteCollapsed YES`, `-LSDebugDumpViews YES`.
    /// The window showing this page.
    private var debugWindow: NSWindow? {
        model.transcriptHandle.textView?.window ?? model.translationHandle.textView?.window
            ?? NSApp.windows.filter { $0.isVisible && !($0 is NSPanel) }.max { $0.frame.width < $1.frame.width }
    }

    private func applyDebugArguments() {
        let defaults = UserDefaults.standard
        switch defaults.string(forKey: "LSDebugTab") {
        case "translation": tab = .translation
        case "sideBySide": tab = .sideBySide
        default: break
        }
        if let text = defaults.string(forKey: "LSDebugNoteText"), defaults.bool(forKey: "LSDebugNoSave") {
            model.annotation = text.replacingOccurrences(of: "\\n", with: "\n")
        }
        if let text = defaults.string(forKey: "LSDebugTranslation"), defaults.bool(forKey: "LSDebugNoSave") {
            model.translation = text.replacingOccurrences(of: "\\n", with: "\n")
            model.translationLanguage = "en"
        }
        switch defaults.string(forKey: "LSDebugTranslatePhase") {
        case "translating": translator.debugShow(phase: .translating(0.42))
        case "downloading": translator.debugShow(phase: .downloading)
        case "failed": translator.debugShow(phase: .failed(String(localized: "Translation failed: \("The operation couldn’t be completed.")")))
        case "unsupported": translator.debugShow(phase: .idle, unsupported: ["ko"])
        default: break
        }
        if defaults.bool(forKey: "LSDebugNoteCollapsed") {
            DispatchQueue.main.async { NotificationCenter.default.post(name: .debugCollapseNotes, object: nil) }
        }
        if let query = defaults.string(forKey: "LSDebugFind") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                attachFind()
                find.open(replace: defaults.bool(forKey: "LSDebugFindReplace"))
                find.query = query
                if let replacement = defaults.string(forKey: "LSDebugReplace") { find.replacement = replacement }
            }
        }
        if defaults.string(forKey: "LSDebugAppearance") == "dark" {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        if defaults.bool(forKey: "LSDebugForceDisplay") {
            // A window on another Space is occluded, and SwiftUI stops rendering
            // occluded windows; window screenshots then show stale layers. For
            // screenshots only: report every window as visible and redraw.
            let selector = #selector(getter: NSWindow.occlusionState)
            let visible: @convention(block) (NSWindow) -> UInt = { _ in NSWindow.OcclusionState.visible.rawValue }
            if let method = class_getInstanceMethod(NSWindow.self, selector) {
                method_setImplementation(method, imp_implementationWithBlock(visible))
            }
            for window in NSApp.windows {
                NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
            Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                MainActor.assumeIsolated {
                    for window in NSApp.windows where window.isVisible && window.styleMask.contains(.titled) {
                        window.contentView?.superview?.layoutSubtreeIfNeeded()
                        window.display()
                    }
                }
            }
        }
        if let size = defaults.string(forKey: "LSDebugWindowSize")?.split(separator: "x").compactMap({ Double($0) }), size.count == 2 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard let window = debugWindow else { return }
                // Animated: AppDelegate.windowWillResize still clamps live resizes to 450.
                window.setFrame(NSRect(x: window.frame.minX, y: window.frame.maxY - size[1], width: size[0], height: size[1]),
                                display: true, animate: true)
                try? "requested \(size) got \(window.frame) screen \(String(describing: window.screen?.frame))".write(toFile: "/tmp/ls-notepage-shots/window-size.txt", atomically: true, encoding: .utf8)
            }
        }
        if defaults.bool(forKey: "LSDebugResizeTest") {
            // Animates the sidebar closed and open and the window wider, then
            // writes how often the transcript was re-wrapped or re-set.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                guard let window = debugWindow else { return }
                var log = "start width=\(window.frame.width) wraps=\(LSTextView.debugContainerWidthChanges) sets=\(LSTextView.debugStringSets) textViewWidth=\(model.transcriptHandle.textView?.frame.width ?? -1)\n"
                NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    log += "after sidebar collapse: wraps=\(LSTextView.debugContainerWidthChanges) sets=\(LSTextView.debugStringSets) textViewWidth=\(model.transcriptHandle.textView?.frame.width ?? -1)\n"
                    NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                        log += "after sidebar expand: wraps=\(LSTextView.debugContainerWidthChanges) sets=\(LSTextView.debugStringSets) textViewWidth=\(model.transcriptHandle.textView?.frame.width ?? -1)\n"
                        var frame = window.frame
                        frame.size.width = 1600
                        window.setFrame(frame, display: true, animate: true)
                        log += "after animated resize to 1600: wraps=\(LSTextView.debugContainerWidthChanges) sets=\(LSTextView.debugStringSets) textViewWidth=\(model.transcriptHandle.textView?.frame.width ?? -1)\n"
                        NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                            log += "wide window, sidebar collapse: wraps=\(LSTextView.debugContainerWidthChanges) sets=\(LSTextView.debugStringSets) textViewWidth=\(model.transcriptHandle.textView?.frame.width ?? -1)\n"
                            NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                log += "wide window, sidebar expand: wraps=\(LSTextView.debugContainerWidthChanges) sets=\(LSTextView.debugStringSets) textViewWidth=\(model.transcriptHandle.textView?.frame.width ?? -1)\n"
                                try? log.write(toFile: "/tmp/ls-notepage-shots/resize-test.txt", atomically: true, encoding: .utf8)
                            }
                        }
                    }
                }
            }
        }
        if defaults.bool(forKey: "LSDebugDumpViews") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                guard let window = debugWindow, let root = window.contentView?.superview else { return }
                let text = (root.perform(Selector(("_subtreeDescription")))?.takeUnretainedValue() as? String) ?? ""
                try? text.write(toFile: "/tmp/ls-notepage-shots/views.txt", atomically: true, encoding: .utf8)
            }
        }
    }
    #endif
}

extension Notification.Name {
    static let focusNoteTitle = Notification.Name("LiteScribe.focusNoteTitle")
    static let debugCollapseNotes = Notification.Name("LiteScribe.debugCollapseNotes")
}

// MARK: - Pieces

/// Counts words and characters for the status bar, a moment after typing stops.
@MainActor
final class StatsCounter: ObservableObject {
    @Published private(set) var stats = TextStats()
    private var pending: DispatchWorkItem?
    private var hasCounted = false

    func update(_ text: String) {
        pending?.cancel()
        guard hasCounted else {
            hasCounted = true
            stats = TextStats(text)
            return
        }
        let work = DispatchWorkItem { [weak self] in self?.stats = TextStats(text) }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }
}

/// Tab label with an underline that slides between tabs, a hover state and a
/// visible focus ring for keyboard navigation.
private struct TabButtonStyle: ButtonStyle {
    let isSelected: Bool
    let underline: Namespace.ID

    func makeBody(configuration: Configuration) -> some View {
        TabBody(configuration: configuration, isSelected: isSelected, underline: underline)
    }

    private struct TabBody: View {
        let configuration: ButtonStyleConfiguration
        let isSelected: Bool
        let underline: Namespace.ID
        @State private var isHovering = false
        @Environment(\.isFocused) private var isFocused

        var body: some View {
            // Every tab reserves its semibold width, so selecting one never
            // shifts its neighbours. Leading, so the first tab keeps the column edge.
            ZStack(alignment: .leading) {
                configuration.label
                    .font(.system(size: 13, weight: .semibold))
                    .hidden()
                configuration.label
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
            }
                .foregroundStyle(isSelected || isHovering ? LS.ink : LS.mutedInk)
                .frame(height: 32)
                .overlay(alignment: .bottom) {
                    if isSelected {
                        Rectangle()
                            .fill(LS.ink)
                            .frame(height: 2)
                            .matchedGeometryEffect(id: "underline", in: underline)
                    }
                }
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(LS.accent.opacity(isFocused ? 0.7 : 0), lineWidth: 1.5)
                        .padding(.horizontal, -5)
                        .padding(.vertical, 3)
                )
                .contentShape(Rectangle())
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .animation(LS.press, value: configuration.isPressed)
                .onHover { isHovering = $0 }
                .animation(LS.hover, value: isHovering)
        }
    }
}

/// "My Notes" on one quiet line: a prompt when empty, your text when not,
/// growing to eight lines before it scrolls. Folds to one line.
private struct NotesLine: View {
    @Binding var text: String
    @State private var isCollapsed = false
    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let font = NSFont.systemFont(ofSize: 13.5)
    private static let lineHeightMultiple: CGFloat = 1.5
    private var lineHeight: CGFloat { round(Self.font.pointSize * Self.lineHeightMultiple) }

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            gutterControl
            if isCollapsed && !text.isEmpty {
                Button { toggle() } label: {
                    HStack(spacing: 6) {
                        Text("My Notes")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(LS.ink)
                        Text(text.replacingOccurrences(of: "\n", with: " "))
                            .font(.system(size: 13.5))
                            .foregroundStyle(LS.mutedInk)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .frame(height: lineHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Expand My Notes")
            } else {
                PlainTextEditor(
                    text: $text,
                    font: Self.font,
                    accessibilityLabel: String(localized: "My notes"),
                    placeholder: String(localized: "Add a note…"),
                    verticalInset: 0,
                    lineHeight: Self.lineHeightMultiple,
                    drawsBackground: false,
                    growsWithContent: true,
                    maxLines: 8
                )
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovering && text.isEmpty ? LS.hoverFill : .clear)
        )
        .padding(.horizontal, -6)
        .onHover { isHovering = $0 }
        .onReceive(NotificationCenter.default.publisher(for: .debugCollapseNotes)) { _ in isCollapsed = true }
    }

    /// Empty: a pencil. With notes: a chevron that folds them to one line.
    @ViewBuilder
    private var gutterControl: some View {
        if text.isEmpty {
            // The fixed line height puts glyphs 1 pt below the line's centre.
            Image(systemName: "square.and.pencil")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(LS.mutedInk)
                .offset(y: 1)
                .frame(width: 18, height: lineHeight)
                .accessibilityHidden(true)
        } else {
            Button { toggle() } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .bold))
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    .offset(y: 1)
                    .frame(width: 18, height: lineHeight)
            }
            .buttonStyle(QuietButtonStyle(minSize: 18))
            .frame(width: 18, height: lineHeight)
            .help(isCollapsed ? "Show My Notes" : "Fold My Notes to one line")
            .accessibilityLabel(isCollapsed ? "Expand My Notes" : "Collapse My Notes")
        }
    }

    private func toggle() {
        withAnimation(reduceMotion ? nil : LS.easeOut(0.18)) { isCollapsed.toggle() }
    }
}

private struct PropertyLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

/// Progress of a running transcription, shown above the (locked) transcript.
struct TranscribingBanner: View {
    let recording: Recording

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(recording.status == .pending
                     ? String(localized: "Waiting to transcribe…")
                     : String(localized: "Transcribing… \(Int(recording.progress * 100))%"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(LS.ink)
                    .contentTransition(.numericText())
                Text("You can write your notes meanwhile.")
                    .font(.system(size: 12))
                    .foregroundStyle(LS.mutedInk)
                Spacer(minLength: 0)
            }
            ThinProgressBar(value: recording.status == .pending ? nil : Double(min(max(recording.progress, 0), 1)))
                .frame(height: 3)
        }
    }
}

/// Listening while correcting: play/pause (⌥Space), ±5 s, scrubbing, speed.
/// One quiet row, no panel, so the text stays the main thing.
struct AudioBar: View {
    @ObservedObject var player: EditorAudioPlayer

    var body: some View {
        HStack(spacing: 8) {
            Button { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .offset(x: player.isPlaying ? 0 : 1)
                    .frame(width: 24, height: 24)
                    .background(Circle().fill(LS.accentFill))
            }
            .buttonStyle(PressableStyle())
            .keyboardShortcut(.space, modifiers: [.option])
            .help(player.isPlaying ? "Pause (⌥Space)" : "Play (⌥Space)")
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

            Button { player.skip(-5) } label: {
                Image(systemName: "gobackward.5").font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(QuietButtonStyle(minSize: 24))
            .help("Back 5 seconds")
            .accessibilityLabel("Back 5 seconds")

            Text(RecordingStatusLine.clock(player.currentTime))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(LS.mutedInk)
                .frame(minWidth: 34, alignment: .trailing)

            AudioScrubber(player: player)

            Text(RecordingStatusLine.clock(player.duration))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(LS.mutedInk)
                .frame(minWidth: 34, alignment: .leading)

            Button { player.skip(5) } label: {
                Image(systemName: "goforward.5").font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(QuietButtonStyle(minSize: 24))
            .help("Forward 5 seconds")
            .accessibilityLabel("Forward 5 seconds")

            Menu {
                ForEach([Float(0.75), 1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                    Toggle(Self.rateLabel(rate), isOn: Binding(get: { player.rate == rate }, set: { if $0 { player.rate = rate } }))
                }
            } label: {
                Text(Self.rateLabel(player.rate))
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .frame(minWidth: 32, minHeight: 24)
            }
            .menuStyle(.button)
            .buttonStyle(QuietButtonStyle(minSize: 24))
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Playback speed")
            .accessibilityLabel("Playback speed")
        }
        .frame(height: 28)
    }

    static func rateLabel(_ rate: Float) -> String {
        rate == Float(Int(rate)) ? "\(Int(rate))×" : String(format: "%g×", rate)
    }
}

/// A thin scrubber in the accent (the stock slider follows the red system accent).
private struct AudioScrubber: View {
    @ObservedObject var player: EditorAudioPlayer
    @State private var isHovering = false
    @State private var isDragging = false

    var body: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let fraction = player.duration > 0 ? min(max(player.currentTime / player.duration, 0), 1) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12)).frame(height: 3)
                Capsule().fill(LS.accent).frame(width: max(3, width * fraction), height: 3)
                Circle()
                    .fill(LS.accent)
                    .frame(width: 10, height: 10)
                    .offset(x: width * fraction - 5)
                    .opacity(isHovering || isDragging ? 1 : 0)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        isDragging = true
                        player.seek(to: Double(min(max(value.location.x / width, 0), 1)) * player.duration)
                    }
                    .onEnded { _ in isDragging = false }
            )
        }
        .frame(height: 24)
        .onHover { isHovering = $0 }
        .animation(LS.hover, value: isHovering)
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue(RecordingStatusLine.clock(player.currentTime))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: player.skip(5)
            case .decrement: player.skip(-5)
            @unknown default: break
            }
        }
    }
}
