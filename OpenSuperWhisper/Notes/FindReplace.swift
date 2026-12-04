import AppKit
import SwiftUI

// MARK: - Matching (pure, tested)

/// Finds and replaces in UTF-16 ranges, the units NSTextView works in.
enum FindMatcher {
    /// Enough for any lecture; beyond it the count shows "1000+" and stays fast.
    static let limit = 1000

    static func ranges(of query: String, in text: String, matchCase: Bool = false, limit: Int = FindMatcher.limit) -> [NSRange] {
        guard !query.isEmpty else { return [] }
        let string = text as NSString
        let options: NSString.CompareOptions = matchCase ? [] : [.caseInsensitive]
        var result: [NSRange] = []
        var location = 0
        while location < string.length, result.count < limit {
            let found = string.range(of: query, options: options,
                                     range: NSRange(location: location, length: string.length - location))
            guard found.location != NSNotFound, found.length > 0 else { break }
            result.append(found)
            location = NSMaxRange(found)
        }
        return result
    }

    /// The match to show first: the first one at or after `location` (wrapping).
    static func index(startingAt location: Int, in ranges: [NSRange]) -> Int? {
        guard !ranges.isEmpty else { return nil }
        return ranges.firstIndex { $0.location >= location } ?? 0
    }

    /// Text after replacing every range (back to front, so offsets stay valid).
    static func replacing(_ ranges: [NSRange], in text: String, with replacement: String) -> String {
        let result = NSMutableString(string: text)
        for range in ranges.sorted(by: { $0.location > $1.location }) where NSMaxRange(range) <= result.length {
            result.replaceCharacters(in: range, with: replacement)
        }
        return result as String
    }
}

// MARK: - Controller

/// State of the page's find & replace bar. It works on whichever editor is
/// active (transcript or translation) through that editor's handle.
@MainActor
final class FindReplaceController: ObservableObject {
    @Published var isVisible = false
    @Published var showsReplace = false
    @Published var query = "" {
        didSet { if query != oldValue { refresh(from: searchStart) } }
    }
    @Published var replacement = ""
    @Published var matchCase = false {
        didSet { if matchCase != oldValue { refresh(from: searchStart) } }
    }
    @Published private(set) var matches: [NSRange] = []
    @Published private(set) var currentIndex: Int?
    /// Bumped to move keyboard focus into the search field (and select its text).
    @Published private(set) var focusRequest = 0
    @Published private(set) var canReplace = false

    private(set) var handle: TextViewHandle?
    private var pendingRefresh: DispatchWorkItem?

    /// Points the bar at another editor (tab switch, Side by Side focus).
    func attach(_ handle: TextViewHandle) {
        if self.handle !== handle {
            self.handle?.clearHighlights()
            self.handle = handle
        }
        handle.onEscape = { [weak self] in
            guard let self, self.isVisible else { return false }
            self.close()
            return true
        }
        handle.onTextChange = { [weak self] in self?.textDidChange() }
        handle.onBind = { [weak self] in
            guard let self, self.handle === handle else { return }
            DispatchQueue.main.async { self.refresh(from: self.searchStart) }
        }
        refresh(from: searchStart)
    }

    var countLabel: String {
        guard !query.isEmpty else { return "" }
        guard let currentIndex, !matches.isEmpty else { return String(localized: "No results") }
        let total = matches.count >= FindMatcher.limit ? "\(FindMatcher.limit)+" : "\(matches.count)"
        return String(localized: "\(currentIndex + 1) of \(total)")
    }

    func open(replace: Bool) {
        if replace { showsReplace = true }
        if let handle {
            // Like Xcode and Safari: a short single-line selection seeds the search.
            let selection = handle.selectedRange
            if selection.length > 0, selection.length <= 80 {
                let selected = (handle.string as NSString).substring(with: selection)
                if !selected.contains("\n") { query = selected }
            }
        }
        isVisible = true
        focusRequest += 1
        refresh(from: searchStart)
    }

    func close() {
        guard isVisible else { return }
        isVisible = false
        pendingRefresh?.cancel()
        handle?.clearHighlights()
        // Like Xcode: the current match stays selected when the bar closes.
        if let currentIndex, matches.indices.contains(currentIndex) {
            handle?.reveal(matches[currentIndex], select: true)
        }
        handle?.focus()
    }

    func perform(_ command: FindCommand) {
        switch command {
        case .show(let replace): open(replace: replace)
        case .next:
            if isVisible && !query.isEmpty { next() } else { open(replace: false) }
        case .previous:
            if isVisible && !query.isEmpty { previous() } else { open(replace: false) }
        case .useSelection:
            if let handle {
                let selection = handle.selectedRange
                if selection.length > 0 { query = (handle.string as NSString).substring(with: selection) }
            }
        }
    }

    func next() { step(by: 1) }
    func previous() { step(by: -1) }

    private func step(by delta: Int) {
        guard !matches.isEmpty else { return }
        let count = matches.count
        let index = ((currentIndex ?? (delta > 0 ? -1 : 0)) + delta + count) % count
        currentIndex = index
        paint(reveal: true)
    }

    func replaceCurrent() {
        guard canReplace, let handle, let currentIndex, matches.indices.contains(currentIndex) else { return }
        let range = matches[currentIndex]
        // Only replace what is still a match (the text may have changed since).
        let text = handle.string as NSString
        guard NSMaxRange(range) <= text.length,
              text.substring(with: range).compare(query, options: matchCase ? [] : [.caseInsensitive]) == .orderedSame
        else { refresh(from: range.location); return }
        if handle.replace(range, with: replacement) {
            refresh(from: range.location + (replacement as NSString).length, reveal: true)
        }
    }

    func replaceAll() {
        guard canReplace, let handle, !matches.isEmpty else { return }
        let all = FindMatcher.ranges(of: query, in: handle.string, matchCase: matchCase, limit: .max)
        if handle.replaceAll(all, with: replacement) {
            refresh(from: 0)
        }
    }

    // MARK: Refresh

    private var searchStart: Int {
        guard let handle else { return 0 }
        if let currentIndex, matches.indices.contains(currentIndex) { return matches[currentIndex].location }
        return handle.selectedRange.location
    }

    private func textDidChange() {
        guard isVisible, !query.isEmpty else { return }
        pendingRefresh?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.refresh(from: self.searchStart)
        }
        pendingRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func refresh(from location: Int, reveal: Bool = false) {
        canReplace = handle?.isEditable ?? false
        guard isVisible, let handle else {
            matches = []
            currentIndex = nil
            return
        }
        matches = FindMatcher.ranges(of: query, in: handle.string, matchCase: matchCase)
        currentIndex = FindMatcher.index(startingAt: location, in: matches)
        paint(reveal: reveal || currentIndex != nil)
    }

    private func paint(reveal: Bool) {
        guard let handle else { return }
        let current = currentIndex.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
        handle.setHighlights(matches, current: current)
        if reveal, let current { handle.reveal(current, select: false) }
    }
}

// MARK: - Bar

/// Find & replace in the design system: one quiet row under the tabs.
/// Return / ⇧Return step through matches, Esc closes, ⌘F refocuses.
struct FindReplaceBar: View {
    @ObservedObject var controller: FindReplaceController
    @State private var isFindFocused = false
    @State private var isReplaceFocused = false

    // A grid, so the find and replace fields share one width and the
    // buttons line up in a column, at any window width.
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 6) {
            GridRow {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(LS.mutedInk)
                        .accessibilityHidden(true)
                    FindTextField(
                        text: $controller.query,
                        placeholder: String(localized: "Find in note"),
                        accessibilityLabel: String(localized: "Find"),
                        focusRequest: controller.focusRequest,
                        isFocused: $isFindFocused,
                        onSubmit: { backwards in backwards ? controller.previous() : controller.next() },
                        onEscape: { controller.close() }
                    )
                    Text(controller.countLabel)
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(LS.mutedInk)
                        .fixedSize()
                        .accessibilityLabel(controller.countLabel)
                    MatchCaseToggle(isOn: $controller.matchCase)
                }
                .lsField(focused: isFindFocused)
                .frame(maxWidth: 340)
                HStack(spacing: 6) {
                    Button { controller.previous() } label: {
                        Image(systemName: "chevron.up").font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(QuietButtonStyle(minSize: 26))
                    .disabled(controller.matches.isEmpty)
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                    .help("Previous match (⇧Return)")
                    .accessibilityLabel("Previous match")

                    Button { controller.next() } label: {
                        Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(QuietButtonStyle(minSize: 26))
                    .disabled(controller.matches.isEmpty)
                    .keyboardShortcut("g", modifiers: .command)
                    .help("Next match (Return)")
                    .accessibilityLabel("Next match")

                    Button {
                        controller.showsReplace.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8.5, weight: .bold))
                                .rotationEffect(.degrees(controller.showsReplace ? 90 : 0))
                            Text("Replace")
                        }
                    }
                    .buttonStyle(QuietButtonStyle(minSize: 26, horizontalPadding: 8))
                    .help("Show replace (⌥⌘F)")
                    .accessibilityLabel(controller.showsReplace ? "Hide Replace" : "Show Replace")

                    Spacer(minLength: 4)

                    Button("Done") { controller.close() }
                        .buttonStyle(QuietButtonStyle(minSize: 26, horizontalPadding: 10))
                        .help("Close (Esc)")
                }
            }
            if controller.showsReplace {
                GridRow {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.2.squarepath")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(LS.mutedInk)
                            .accessibilityHidden(true)
                        FindTextField(
                            text: $controller.replacement,
                            placeholder: String(localized: "Replace with"),
                            accessibilityLabel: String(localized: "Replace with"),
                            focusRequest: 0,
                            isFocused: $isReplaceFocused,
                            onSubmit: { _ in controller.replaceCurrent() },
                            onEscape: { controller.close() }
                        )
                    }
                    .lsField(focused: isReplaceFocused)
                    .frame(maxWidth: 340)
                    HStack(spacing: 6) {
                        Button("Replace") { controller.replaceCurrent() }
                            .buttonStyle(QuietButtonStyle(minSize: 26, horizontalPadding: 8))
                            .disabled(!controller.canReplace || controller.currentIndex == nil)
                            .help(controller.canReplace ? "Replace this match" : "The transcript is read-only while it is being transcribed")

                        Button("Replace All") { controller.replaceAll() }
                            .buttonStyle(QuietButtonStyle(minSize: 26, horizontalPadding: 8))
                            .disabled(!controller.canReplace || controller.matches.isEmpty)
                            .help("Replace every match (⌘Z undoes it in one step)")
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// "Aa": match case. Quiet toggle inside the search field.
private struct MatchCaseToggle: View {
    @Binding var isOn: Bool
    @State private var isHovering = false

    var body: some View {
        Button { isOn.toggle() } label: {
            Text("Aa")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isOn ? LS.accent : LS.mutedInk)
                .frame(width: 22, height: 18)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isOn ? LS.accent.opacity(0.14) : (isHovering ? LS.hoverFill : .clear))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(LS.hover, value: isHovering)
        .help("Match case")
        .accessibilityLabel("Match Case")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Borderless AppKit text field for the find bar. AppKit's own commands give
/// exact keyboard behavior: Return → next, ⇧Return → previous, Esc → close.
struct FindTextField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var accessibilityLabel: String
    var focusRequest: Int
    @Binding var isFocused: Bool
    var onSubmit: (_ backwards: Bool) -> Void
    var onEscape: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FocusReportingTextField {
        let field = FocusReportingTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = NoteTextColors.ink
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .foregroundColor: NoteTextColors.mutedInk,
            .font: NSFont.systemFont(ofSize: 13),
        ])
        field.setAccessibilityLabel(accessibilityLabel)
        field.delegate = context.coordinator
        field.stringValue = text
        field.onFocusChange = { focused in
            DispatchQueue.main.async { context.coordinator.parent.isFocused = focused }
        }
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: FocusReportingTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text, field.currentEditor() == nil || context.coordinator.isExternalChange(text) {
            field.stringValue = text
        }
        if focusRequest != context.coordinator.lastFocusRequest {
            context.coordinator.lastFocusRequest = focusRequest
            guard focusRequest > 0 else { return }
            DispatchQueue.main.async {
                guard let window = field.window else { return }
                window.makeFirstResponder(field)
                field.currentEditor()?.selectAll(nil)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: FindTextField
        var lastFocusRequest = 0
        private var lastTyped = ""

        init(_ parent: FindTextField) { self.parent = parent }

        func isExternalChange(_ text: String) -> Bool { text != lastTyped }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            lastTyped = field.stringValue
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                let backwards = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
                parent.onSubmit(backwards)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onEscape()
                return true
            default:
                return false
            }
        }
    }
}

final class FocusReportingTextField: NSTextField {
    var onFocusChange: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            onFocusChange?(true)
            // Explicit colors: the field editor would otherwise use the red system accent.
            if let editor = currentEditor() as? NSTextView {
                editor.insertionPointColor = NoteTextColors.accent
                editor.selectedTextAttributes = [.backgroundColor: NoteTextColors.selection]
            }
        }
        return accepted
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocusChange?(false)
    }
}
