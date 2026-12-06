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
    @FocusState private var focus: Field?
    @Namespace private var tabUnderline
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(NoteTextStyle.fontKey) private var fontName = NoteTextFont.monospaced.rawValue
    @AppStorage(NoteTextStyle.sizeKey) private var fontSize = NoteTextStyle.defaultSize

    enum Tab: Hashable, CaseIterable {
        case transcript, translation

        var title: String {
            switch self {
            case .transcript: return String(localized: "Transcript")
            case .translation: return String(localized: "Translation")
            }
        }
    }

    private enum Field: Hashable { case title }

    /// The model is created once per note (StateObject's autoclosure), not on
    /// every redraw of the list.
    init(recording: Recording) {
        _model = StateObject(wrappedValue: NoteEditorModel(recording: recording))
    }

    /// What the highlighter and bold buttons act on. (Not observed here: only
    /// the two buttons are drawn again when the selection gains or loses a mark.)
    @State private var marking = MarkButtons()

    init(model: NoteEditorModel) {
        _model = StateObject(wrappedValue: model)
    }

    // MARK: Layout

    private var column: CGFloat { NoteTextStyle.column }
    private var gutter: CGFloat { NoteTextStyle.gutter }
    private var headerWidth: CGFloat { column }
    private var hasTranslation: Bool { !model.sentenceTranslations.pairs.isEmpty }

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
            marking.attach(model.transcriptHandle)
            counter.update(model.transcript)
            #if DEBUG
            applyDebugArguments()
            #endif
        }
        .onDisappear {
            translator.cancel()
            model.close()
        }
        .onChange(of: tab) { _, new in
            // A note that has no translation yet shows no text to search in there.
            if new == .translation, !hasTranslation { find.close() } else { attachFind() }
        }
        // (Both tabs show the note itself: the count is the note's on either.)
        .onChange(of: model.transcript) { _, _ in counter.update(model.transcript) }
        .onReceive(NotificationCenter.default.publisher(for: .focusNoteTitle)) { _ in focus = .title }
    }

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            titleField
            properties
            if let player = model.player, player.isAvailable {
                AudioBar(player: player)
            }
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
                    let automatic = model.recording.automaticTitle
                    if field == .title && model.title.isEmpty {
                        model.title = automatic
                    } else if field != .title && model.title.trimmingCharacters(in: .whitespacesAndNewlines) == automatic {
                        // Left as it was: still the automatic title, not one the user chose.
                        model.title = ""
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
            // The tools take what is left of the row, and choose between their
            // two forms at that width only. Left to itself, ViewThatFits is also
            // asked what the page's smallest size would be on every frame of a
            // resize, picks the compact row for that answer and the full one for
            // the real layout, and so builds and throws away a row of buttons
            // on each frame while the sidebar slides. Measured on a 120 Hz
            // display: beside a Spacer, hiding the sidebar drew about 25 of its
            // 31 frames (8 of the first 12); this way about 28 (10 to 11).
            GeometryReader { proxy in
                tools.frame(width: proxy.size.width, height: proxy.size.height, alignment: .trailing)
            }
            .frame(minWidth: 8)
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
                markupButtons
                if !compact, !model.recording.isTextImport { transcribeAgainButton }
                findButton
                cleanUpMenu
            case .translation:
                if hasTranslation {
                    markupButtons
                    findButton
                }
                translationTools(compact: compact)
            }
        }
        .fixedSize()
    }

    /// Highlight and bold: what is selected gets the mark, or loses it.
    @ViewBuilder
    private var markupButtons: some View {
        MarkButton(marking: marking, kind: .highlight, isLocked: model.isLocked)
        MarkButton(marking: marking, kind: .bold, isLocked: model.isLocked)
    }

    private var transcribeAgainButton: some View {
        Button { TranscribeAgain.request(model.recording) } label: {
            Image(systemName: "arrow.clockwise").font(.system(size: 12.5, weight: .medium))
        }
        .buttonStyle(QuietButtonStyle())
        .disabled(model.isLocked)
        .help("Transcribe the whole recording again")
        .accessibilityLabel("Transcribe Again")
    }

    private var findButton: some View {
        Button {
            openFind(replace: false)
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
        if translator.isBusy && hasTranslation {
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
        } else if hasTranslation {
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
                Button("Delete Translation") {
                    model.setSentenceTranslations(SentenceTranslations())
                    model.translation = ""
                }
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

    /// Every sentence again (the translations are the machine's own: there
    /// is nothing of yours to lose).
    private func requestRetranslate() {
        translator.translate(force: true)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch tab {
        case .transcript:
            transcriptPane(inset: gutter)
        case .translation:
            translationPane(compact: false, inset: gutter)
        }
    }

    private func transcriptPane(inset: CGFloat) -> some View {
        VStack(spacing: 0) {
            if model.isLocked {
                TranscribingBanner(recording: model.recording, isPartial: model.partial != nil)
                    .frame(maxWidth: column)
                    .padding(.horizontal, inset)
                    .padding(.top, 14)
            }
            NoteTextEditor(
                note: Binding(get: { model.content }, set: { model.typed($0) }),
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
            if translator.isBusy && hasTranslation {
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


    // MARK: Find wiring

    private func wireHandles() {
        let find = self.find
        let handle = model.transcriptHandle
        handle.onFindCommand = { [weak find] command in find?.perform(command) }
        handle.onSelectionChange = { [marking] in marking.selectionChanged(in: handle) }
        handle.audioTime = { [weak model] in model?.audioTime(at: $0) }
        handle.playAudio = { [weak model] in model?.playAudio(from: $0) }
    }

    private var activeHandle: TextViewHandle { model.transcriptHandle }

    private func attachFind() {
        find.attach(activeHandle)
    }

    private func openFind(replace: Bool) {
        guard tab == .transcript || hasTranslation else { return }
        attachFind()
        find.open(replace: replace)
    }

    // MARK: Keyboard

    /// ⌘F / ⌥⌘F open the find bar from anywhere on the page; ⌘+ ⌘− ⌘0 size the
    /// text. Not animated: keyboard actions happen instantly.
    private var keyboardShortcuts: some View {
        ZStack {
            Button("") { openFind(replace: false) }
                .keyboardShortcut("f", modifiers: .command)
            Button("") { openFind(replace: true) }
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
    /// `-LSDebugTab transcript|translation`, `-LSDebugFind <query>`,
    /// `-LSDebugFindReplace YES`, `-LSDebugReplace <text>`,
    /// `-LSDebugTranslation <sentence=translation|…>` (only with
    /// `-LSDebugNoSave YES`, nothing is saved), `-LSDebugDumpViews YES`.
    /// The window showing this page.
    private var debugWindow: NSWindow? {
        model.transcriptHandle.textView?.window
            ?? NSApp.windows.filter { $0.isVisible && !($0 is NSPanel) }.max { $0.frame.width < $1.frame.width }
    }

    private func applyDebugArguments() {
        let defaults = UserDefaults.standard
        switch defaults.string(forKey: "LSDebugTab") {
        case "translation": tab = .translation
        default: break
        }
        // In the note's editor: `-LSDebugSelectWords <words>` selects them and
        // `-LSDebugPressTool highlight|bold` presses that button with a mouse
        // event sent to this window. What the note then holds, once it has
        // had time to save, is written to /tmp/ls-perf/press.txt.
        if DebugAnchor.isWanted, DebugKeys.script == nil, let tool = defaults.string(forKey: "LSDebugPressTool") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                let words = defaults.string(forKey: "LSDebugSelectWords") ?? ""
                @MainActor func around() -> String {
                    let text = model.transcript as NSString
                    let range = text.range(of: words)
                    guard range.location != NSNotFound else { return "(words not found)" }
                    let from = max(0, range.location - 6)
                    return text.substring(with: NSRange(location: from, length: min(text.length - from, range.length + 12)))
                }
                if let view = model.transcriptHandle.textView {
                    view.setSelectedRange((view.string as NSString).range(of: words))
                    DebugAnchor.log("transcript before: \"\(around())\", editor is first responder \(view.window?.firstResponder === view)")
                }
                DebugAnchor.log("pressed \(tool): \(DebugAnchor.press(tool))")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    DebugAnchor.log("transcript after: \"\(around())\", save state \(model.saveState)")
                }
            }
        }
        // `-LSDebugKeys <steps>`: keys given to the note's editor (either tab)
        // as key events (see DebugKeys); what happened is written to
        // /tmp/ls-perf/press.txt.
        if let script = DebugKeys.script {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                guard let view = model.transcriptHandle.textView else {
                    DebugAnchor.log("keys: no transcript on screen")
                    return
                }
                DebugKeys.run(script, on: view, current: { model.transcriptHandle.textView },
                              setTab: { tab = $0 == "translation" ? .translation : .transcript },
                              check: { "page == view: \(model.transcriptHandle.textView.map { $0.note == model.content } ?? false), "
                                  + "\(model.content.marks.highlight.count) highlights, \((model.content.text as NSString).length) characters" }) {
                    guard let view = model.transcriptHandle.textView else { return DebugAnchor.log("  NO TEXT VIEW AT THE END") }
                    DebugAnchor.log("  the note: \(model.content.marks.highlight.count) highlighted and \(model.content.marks.bold.count) bold stretches, "
                        + "the page holds what the view shows: \(model.content == view.note), save state \(model.saveState)")
                    if view.styler?.isPage == true {
                        DebugAnchor.log("  translations drawn \(TranslationLayoutFragment.debugDraws) times, \(Int(TranslationLayoutFragment.debugArea / 1000)) thousand square points; clip \(view.enclosingScrollView?.contentView.bounds ?? .zero), prepared \(view.preparedContentRect)")
                    }
                    if let words = defaults.string(forKey: "LSDebugHoverWords") {
                        DebugAnchor.log("  pointer over “\(words)”: \(view.debugHover(words))")
                    }
                    if defaults.bool(forKey: "LSDebugDumpViews") {
                        func tree(_ layer: CALayer, _ depth: Int) -> String {
                            guard depth < 4 else { return "" }
                            return String(repeating: "  ", count: depth) + "\(type(of: layer)) \(layer.frame) delegate \(layer.delegate.map { String(describing: type(of: $0)) } ?? "-") filter \(String(describing: layer.compositingFilter))\n"
                                + (layer.sublayers ?? []).prefix(12).map { tree($0, depth + 1) }.joined()
                        }
                        DebugAnchor.log("  text view subviews: " + view.subviews.map { "\(type(of: $0)) \($0.frame)" }.joined(separator: "; "))
                        if let layer = view.layer { DebugAnchor.log("  layers:\n" + tree(layer, 2)) }
                    }
                    // `-LSDebugPressTool highlight|bold`: then that button, pressed with the mouse.
                    guard let tool = defaults.string(forKey: "LSDebugPressTool") else { return }
                    DebugAnchor.log("buttons before: lit \(marking.isHighlighted)/\(marking.isBold)")
                    DebugAnchor.log("pressed \(tool): \(DebugAnchor.press(tool))")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        DebugAnchor.log("  after the button: \(DebugKeys.state(view))")
                        DebugAnchor.log("  buttons: lit \(marking.isHighlighted)/\(marking.isBold); the page holds what the view shows: \(model.content == view.note)")
                    }
                }
            }
        }
        if defaults.bool(forKey: "LSDebugNoSave") {
            // `-LSDebugMark <words>` / `-LSDebugBold <words>`: marks them.
            for (flag, kind) in [("LSDebugMark", NoteMarkup.Kind.highlight), ("LSDebugBold", .bold)] {
                guard let words = defaults.string(forKey: flag) else { continue }
                let range = (model.transcript as NSString).range(of: words)
                if range.location != NSNotFound { model.content = model.content.toggling(kind, over: range) }
            }
        }
        if defaults.bool(forKey: "LSDebugNoSave") {
            // "first words of a sentence=its translation|…", or "auto": a
            // made-up translation under every sentence.
            var value = SentenceTranslations(language: translator.target)
            let source = model.transcript as NSString
            let given = (defaults.string(forKey: "LSDebugTranslation") ?? "").components(separatedBy: "|").compactMap { pair -> (String, String)? in
                let parts = pair.components(separatedBy: "=")
                return parts.count == 2 ? (parts[0], parts[1]) : nil
            }
            for sentence in NoteSentences.split(model.transcript) {
                let key = SentenceTranslations.key(source.substring(with: sentence.range))
                if let match = given.first(where: { key.hasPrefix($0.0) }) {
                    value.pairs[key] = match.1
                } else if defaults.string(forKey: "LSDebugTranslation") == "auto" {
                    value.pairs[key] = "(Translation) " + String(key.unicodeScalars.count) + " characters of the sentence above, in English."
                }
            }
            if !value.pairs.isEmpty { model.setSentenceTranslations(value) }
        }
        // `-LSDebugTranscribeAgain <words>`: the part with those words is
        // transcribed again, whichever tab is open; what the editor holds
        // during and after is written to the log.
        if let words = defaults.string(forKey: "LSDebugTranscribeAgain") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                let found = (model.transcript as NSString).range(of: words)
                guard found.location != NSNotFound else { return DebugAnchor.log("again: “\(words)” not found") }
                let before = model.content
                model.transcribeAgain(selection: found)
                DebugAnchor.log("again: started, locked \(model.isLocked), editable \(model.transcriptHandle.textView?.isEditable == true)")
                func wait(_ tries: Int) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        if model.isLocked, tries > 0 { return wait(tries - 1) }
                        let view = model.transcriptHandle.textView
                        DebugAnchor.log("again: done, locked \(model.isLocked), editable \(view?.isEditable == true), changed \(model.content != before), "
                            + "length \((before.text as NSString).length) -> \((model.content.text as NSString).length), "
                            + "the page holds what the view shows: \(view.map { $0.note == model.content } ?? false), "
                            + "the model heard \((NoteEditorModel.debugLastPartial ?? "").utf16.count) characters and the note holds them: \(NoteEditorModel.debugLastPartial.map { model.content.text.contains($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? false), "
                            + "added breaks \(view?.pageMap?.pageBreaks.count ?? 0), can undo \(view?.undoManager?.canUndo == true) “\(view?.undoManager?.undoActionName ?? "")”")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                            DebugAnchor.log("again: 4 s later, translations for \(model.sentenceTranslations.pairs.count) sentences, the page holds what the view shows: \(view.map { $0.note == model.content } ?? false)")
                        }
                    }
                }
                wait(240)
            }
        }
        // `-LSDebugTranslateNow YES`: a real translation, as Retranslate does;
        // `ask`, `askYes`, `askNo`: as the Translate button of a note that
        // shows no translation does (and the answer to what it may ask).
        if let how = defaults.string(forKey: "LSDebugTranslateNow") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard how.hasPrefix("ask") else { return translator.translate(force: true) }
                translator.startFromNothing()
                DebugAnchor.log("translate: asked first \(DialogCenter.shared.current != nil) “\(DialogCenter.shared.current?.title ?? "")”")
                guard how != "ask" else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { DialogCenter.shared.debugFinish(confirmed: how == "askYes") }
            }
        }
        switch defaults.string(forKey: "LSDebugTranslatePhase") {
        case "translating": translator.debugShow(phase: .translating(0.42))
        case "downloading": translator.debugShow(phase: .downloading)
        case "failed": translator.debugShow(phase: .failed(String(localized: "Translation failed: \("The operation couldn’t be completed.")")))
        case "unsupported": translator.debugShow(phase: .idle, unsupported: ["ko"])
        default: break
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
        // The words, not the `**` and `==` around them.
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
    /// One part of the note is transcribed again; the rest stays as it is.
    var isPartial = false
    @ObservedObject private var service = TranscriptionService.shared

    private var value: Float {
        // Until the part's own work begins, the service still shows the last one's 100%.
        let partial = service.activeOperationID == nil ? 0 : service.progress
        return min(max(isPartial ? partial : recording.progress, 0), 1)
    }
    private var isWaiting: Bool { !isPartial && recording.status == .pending }

    private var title: String {
        let percent = Int(value * 100)
        if isWaiting { return String(localized: "Waiting to transcribe…") }
        // The speech model is let go while idle: loading it is part of the bar.
        if service.isPreparingModel { return String(localized: "Loading speech model… \(percent)%") }
        if isPartial { return String(localized: "Transcribing this part again… \(percent)%") }
        return String(localized: "Transcribing… \(percent)%")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(LS.ink)
                    .contentTransition(.numericText())
                Spacer(minLength: 0)
            }
            ThinProgressBar(value: isWaiting ? nil : Double(value))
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

            PlaybackTimeLabel(clock: player.clock)

            AudioScrubber(player: player, clock: player.clock, duration: player.duration)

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
                ForEach(Self.rates, id: \.self) { rate in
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

    /// Playback speeds offered in the menu.
    static let rates: [Float] = [0.75, 1, 1.25, 1.5, 2, 2.5, 3]

    static func rateLabel(_ rate: Float) -> String {
        rate == Float(Int(rate)) ? "\(Int(rate))×" : String(format: "%g×", rate)
    }
}

/// The playback position as m:ss. Observes the clock itself, so a tick
/// redraws these few digits and nothing around them. Drawn in a canvas of a
/// fixed size: a `Text` that changes makes the window work out its smallest
/// size again, which takes about 20 ms with a long note open, on every tick.
private struct PlaybackTimeLabel: View {
    @ObservedObject var clock: PlaybackClock

    var body: some View {
        let time = RecordingStatusLine.clock(clock.time)
        Canvas { context, size in
            let text = context.resolve(
                Text(time).font(.system(size: 11).monospacedDigit()).foregroundStyle(LS.mutedInk)
            )
            context.draw(text, at: CGPoint(x: size.width, y: size.height / 2), anchor: .trailing)
        }
        .frame(width: 44, height: 16)
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue(time)
        .accessibilityAddTraits(.isStaticText)
    }
}

/// A thin scrubber in the accent (the stock slider follows the red system accent).
private struct AudioScrubber: View {
    let player: EditorAudioPlayer
    @ObservedObject var clock: PlaybackClock
    let duration: TimeInterval
    @State private var isHovering = false
    @State private var isDragging = false

    var body: some View {
        GeometryReader { proxy in
            let width = max(1, proxy.size.width)
            let fraction = duration > 0 ? min(max(clock.time / duration, 0), 1) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12)).frame(height: 3)
                // Scaled, not resized: a new width would lay the window out
                // again on every tick, a scale only redraws this bar.
                Rectangle().fill(LS.accent)
                    .scaleEffect(x: max(3 / width, fraction), y: 1, anchor: .leading)
                    .frame(height: 3)
                    .clipShape(Capsule())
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
                        player.seek(to: Double(min(max(value.location.x / width, 0), 1)) * duration)
                    }
                    .onEnded { _ in isDragging = false }
            )
        }
        .frame(height: 24)
        .onHover { isHovering = $0 }
        .animation(LS.hover, value: isHovering)
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue(RecordingStatusLine.clock(clock.time))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: player.skip(5)
            case .decrement: player.skip(-5)
            @unknown default: break
            }
        }
    }
}
