import AppKit
import SwiftUI

// MARK: - Colors for AppKit text

/// Explicit colors for the AppKit text views. `controlAccentColor` and
/// `selectedTextBackgroundColor` follow the system accent (red on Gary's Mac),
/// so the caret, selection and find highlights use LiteScribe's blue directly.
enum NoteTextColors {
    static let ink = dynamic(light: 0x1E293B, dark: 0xE5E7EB)
    static let mutedInk = dynamic(light: 0x5B6472, dark: 0x9CA3AF)
    static let accent = dynamic(light: 0x2563EB, dark: 0x60A5FA)
    static let selection = dynamic(light: 0x3B82F6, dark: 0x60A5FA, lightAlpha: 0.22, darkAlpha: 0.38)
    static let findMatch = dynamic(light: 0xF5B400, dark: 0xF5B400, lightAlpha: 0.26, darkAlpha: 0.30)
    static let findCurrent = dynamic(light: 0xF59E0B, dark: 0xF59E0B, lightAlpha: 0.62, darkAlpha: 0.55)
    /// Warning text (amber 700 / 400): 5:1 on white, unlike systemOrange (2.2:1).
    static let warning = dynamic(light: 0xB45309, dark: 0xFBBF24)

    static func dynamic(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                           green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255,
                           alpha: isDark ? darkAlpha : lightAlpha)
        }
    }
}

// MARK: - Handle

/// Find commands that reach a text view from the Edit menu (⌘F, ⌘G, ⌘E…).
enum FindCommand: Equatable {
    case show(replace: Bool)
    case next, previous, useSelection
}

/// Lets the page act on a text view it does not own: undoable transforms,
/// find highlights and replacements, focus. The text view is recreated when
/// tabs change; `bind` reattaches it and tells the find bar to refresh.
@MainActor
final class TextViewHandle {
    private(set) weak var textView: LSTextView?
    /// The text view became first responder (Side by Side tracks the active editor).
    var onFocus: (() -> Void)?
    /// ⌘F / ⌘G / ⌘E from the Edit menu, routed to the page's find bar.
    var onFindCommand: ((FindCommand) -> Void)?
    /// Esc pressed in the text view; return true when handled (closes the find bar).
    var onEscape: (() -> Bool)?
    /// The text changed (typing, undo, replace).
    var onTextChange: (() -> Void)?
    /// A new text view was attached (tab switch).
    var onBind: (() -> Void)?

    func bind(_ textView: LSTextView) {
        guard self.textView !== textView else { return }
        self.textView = textView
        textView.handle = self
        onBind?()
    }

    var string: String { textView?.string ?? "" }
    var isEditable: Bool { textView?.isEditable ?? false }
    var selectedRange: NSRange { textView?.selectedRange() ?? NSRange(location: 0, length: 0) }

    func focus() {
        guard let textView else { return }
        textView.window?.makeFirstResponder(textView)
    }

    /// Applies `transform` as one undoable edit (⌘Z restores the old text).
    func apply(_ transform: (String) -> String) {
        guard let textView else { return }
        let old = textView.string
        let new = transform(old)
        guard new != old else { return }
        let range = NSRange(location: 0, length: (old as NSString).length)
        if textView.shouldChangeText(in: range, replacementString: new) {
            textView.textStorage?.replaceCharacters(in: range, with: new)
            textView.didChangeText()
        }
    }

    /// Replaces one range as an undoable edit.
    @discardableResult
    func replace(_ range: NSRange, with replacement: String) -> Bool {
        guard let textView, textView.isEditable, let storage = textView.textStorage,
              NSMaxRange(range) <= storage.length,
              textView.shouldChangeText(in: range, replacementString: replacement) else { return false }
        storage.replaceCharacters(in: range, with: replacement)
        textView.didChangeText()
        textView.undoManager?.setActionName(String(localized: "Replace"))
        return true
    }

    /// Replaces every range in one undo step (one ⌘Z restores all of them).
    @discardableResult
    func replaceAll(_ ranges: [NSRange], with replacement: String) -> Bool {
        guard let textView else { return false }
        return Self.replaceAll(in: textView, ranges: ranges, with: replacement)
    }

    /// Shared with the tests, which drive a bare NSTextView.
    static func replaceAll(in textView: NSTextView, ranges: [NSRange], with replacement: String) -> Bool {
        guard textView.isEditable, let storage = textView.textStorage, !ranges.isEmpty,
              let last = ranges.last, NSMaxRange(last) <= storage.length else { return false }
        let values = ranges.map { NSValue(range: $0) }
        let strings = Array(repeating: replacement, count: ranges.count)
        guard textView.shouldChangeText(inRanges: values, replacementStrings: strings) else { return false }
        storage.beginEditing()
        for range in ranges.reversed() {
            storage.replaceCharacters(in: range, with: replacement)
        }
        storage.endEditing()
        textView.didChangeText()
        textView.undoManager?.setActionName(String(localized: "Replace All"))
        return true
    }

    /// Scrolls a range into view (and optionally selects it) without moving keyboard focus.
    func reveal(_ range: NSRange, select: Bool) {
        guard let textView, NSMaxRange(range) <= (textView.string as NSString).length else { return }
        if select { textView.setSelectedRange(range) }
        textView.scrollRangeToVisible(range)
    }

    /// Paints find matches with temporary (rendering) attributes: they never
    /// touch the text, the undo stack or the saved note.
    func setHighlights(_ ranges: [NSRange], current: NSRange?) {
        textView?.setFindHighlights(ranges, current: current)
    }

    func clearHighlights() {
        textView?.setFindHighlights([], current: nil)
    }
}

// MARK: - Text view

/// NSTextView with a placeholder drawn at the caret line, a centered text
/// column of bounded width, explicit LiteScribe colors, and find commands
/// routed to the page's own find bar instead of AppKit's stock one.
final class LSTextView: NSTextView {
    weak var handle: TextViewHandle?

    var placeholder: String = "" {
        didSet { if placeholder != oldValue { needsDisplay = true } }
    }

    /// Widest the text column may get; 0 means as wide as the view.
    var maxTextWidth: CGFloat = 0 {
        didSet { if maxTextWidth != oldValue { updateTextGeometry() } }
    }
    /// Space kept on each side when the view is narrower than the column.
    var minHorizontalInset: CGFloat = 0 {
        didSet { if minHorizontalInset != oldValue { updateTextGeometry() } }
    }
    var verticalInset: CGFloat = 0 {
        didSet { if verticalInset != oldValue { updateTextGeometry() } }
    }

    /// The caret is drawn over the first glyph's left edge; starting the
    /// placeholder a hair to the right keeps both readable.
    static let placeholderCaretGap: CGFloat = 2

    // A wider window only moves the column: the container keeps its width,
    // so the text is not re-wrapped while the sidebar animates.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateTextGeometry()
    }

    #if DEBUG
    /// Counts for the resize test (`-LSDebugResizeTest`): how often the text was
    /// re-wrapped (container width changed) or replaced wholesale.
    static var debugContainerWidthChanges = 0
    static var debugStringSets = 0
    #endif

    func updateTextGeometry() {
        guard let container = textContainer else { return }
        let available = max(40, bounds.width - 2 * minHorizontalInset)
        let width = maxTextWidth > 0 ? min(maxTextWidth, available) : available
        let inset = NSSize(width: max(0, floor((bounds.width - width) / 2)), height: verticalInset)
        if textContainerInset != inset {
            textContainerInset = inset
        }
        if abs(container.size.width - width) > 0.5 {
            container.size = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            #if DEBUG
            Self.debugContainerWidthChanges += 1
            #endif
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { handle?.onFocus?() }
        return accepted
    }

    // MARK: Placeholder

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawPlaceholderIfNeeded()
    }

    private func drawPlaceholderIfNeeded() {
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let origin = textContainerOrigin
        let padding = textContainer?.lineFragmentPadding ?? 0
        let width = max(10, (textContainer?.size.width ?? bounds.width) - 2 * padding - Self.placeholderCaretGap)
        let rect = NSRect(x: origin.x + padding + Self.placeholderCaretGap, y: origin.y,
                          width: width, height: max(0, bounds.height - origin.y))
        var attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 14),
            .foregroundColor: NoteTextColors.mutedInk,
        ]
        if let style = defaultParagraphStyle { attributes[.paragraphStyle] = style }
        NSAttributedString(string: placeholder, attributes: attributes)
            .draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
    }

    override func didChangeText() {
        super.didChangeText()
        // The placeholder appears or disappears with the first character.
        if (textStorage?.length ?? 0) <= 1 { needsDisplay = true }
    }

    // MARK: Find

    private static let findActions: Set<Selector> = [
        #selector(NSTextView.performFindPanelAction(_:)),
        #selector(NSResponder.performTextFinderAction(_:)),
    ]

    override func performFindPanelAction(_ sender: Any?) {
        routeFind(tag: Self.tag(of: sender))
    }

    override func performTextFinderAction(_ sender: Any?) {
        routeFind(tag: Self.tag(of: sender))
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if let action = item.action, Self.findActions.contains(action) {
            return handle?.onFindCommand != nil
        }
        return super.validateUserInterfaceItem(item)
    }

    override func cancelOperation(_ sender: Any?) {
        if handle?.onEscape?() == true { return }
        super.cancelOperation(sender)
    }

    private static func tag(of sender: Any?) -> Int {
        if let item = sender as? NSValidatedUserInterfaceItem { return item.tag }
        if let control = sender as? NSControl { return control.tag }
        return NSTextFinder.Action.showFindInterface.rawValue
    }

    private func routeFind(tag: Int) {
        guard let handle, let route = handle.onFindCommand else { return }
        switch NSTextFinder.Action(rawValue: tag) {
        case .showReplaceInterface, .replace, .replaceAll, .replaceAndFind: route(.show(replace: true))
        case .nextMatch: route(.next)
        case .previousMatch: route(.previous)
        case .setSearchString: route(.useSelection)
        default: route(.show(replace: false))
        }
    }

    // MARK: Find highlights

    func setFindHighlights(_ ranges: [NSRange], current: NSRange?) {
        let length = (string as NSString).length
        if let layoutManager = textLayoutManager, let content = layoutManager.textContentManager {
            layoutManager.removeRenderingAttribute(.backgroundColor, for: layoutManager.documentRange)
            // Offsets are walked forward from the previous match: linear in the text.
            var cursor = content.documentRange.location
            var cursorOffset = 0
            for range in ranges where NSMaxRange(range) <= length {
                guard let start = content.location(cursor, offsetBy: range.location - cursorOffset),
                      let end = content.location(start, offsetBy: range.length),
                      let textRange = NSTextRange(location: start, end: end) else { continue }
                let color = range == current ? NoteTextColors.findCurrent : NoteTextColors.findMatch
                layoutManager.addRenderingAttribute(.backgroundColor, value: color, for: textRange)
                cursor = end
                cursorOffset = NSMaxRange(range)
            }
            needsDisplay = true
        } else if let layoutManager {
            let all = NSRange(location: 0, length: length)
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
            for range in ranges where NSMaxRange(range) <= length {
                let color = range == current ? NoteTextColors.findCurrent : NoteTextColors.findMatch
                layoutManager.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: range)
            }
        }
    }
}

// MARK: - SwiftUI wrapper

/// Overlay scrollers only: they appear while scrolling and never take width,
/// even when "Show scroll bars: Always" would switch them back to legacy.
final class OverlayScrollView: NSScrollView {
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }
}

/// A plain-text editor page: native undo, no smart quotes or autocorrect
/// rewriting the transcript, an opaque background, a placeholder that sits
/// beside the caret, and optional auto-growing height (My Notes).
struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String
    var isEditable: Bool = true
    var handle: TextViewHandle?
    var font: NSFont = .systemFont(ofSize: 14)
    var accessibilityLabel: String = ""
    var placeholder: String = ""
    /// Widest text column; the view centers it. 0 = full width.
    var maxTextWidth: CGFloat = 0
    /// Minimum space beside the text column.
    var horizontalInset: CGFloat = 0
    var verticalInset: CGFloat = 12
    /// Fixed line height as a multiple of the point size.
    var lineHeight: CGFloat = 1.4
    /// Space after each paragraph as a multiple of the line height (0 = none).
    var paragraphSpacing: CGFloat = 0
    /// Draws the page color behind the text (main editors). The notes field is clear.
    var drawsBackground = true
    /// Grows with its text up to `maxLines`, then scrolls.
    var growsWithContent = false
    var maxLines = 8

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = OverlayScrollView()
        scrollView.borderType = .noBorder
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = !growsWithContent
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsetsZero
        scrollView.drawsBackground = drawsBackground
        scrollView.backgroundColor = .textBackgroundColor

        // Long transcripts use TextKit 2, which only lays out what is on screen.
        // The short notes field uses TextKit 1 so its height can be measured exactly.
        let textView = LSTextView(usingTextLayoutManager: !growsWithContent)
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.size = NSSize(width: max(100, maxTextWidth), height: CGFloat.greatestFiniteMagnitude)

        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = false
        textView.usesFindPanel = false
        textView.isIncrementalSearchingEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.drawsBackground = drawsBackground
        textView.backgroundColor = .textBackgroundColor
        textView.insertionPointColor = NoteTextColors.accent
        textView.selectedTextAttributes = [.backgroundColor: NoteTextColors.selection]
        textView.maxTextWidth = maxTextWidth
        textView.minHorizontalInset = horizontalInset
        textView.verticalInset = verticalInset
        textView.placeholder = placeholder
        textView.isEditable = isEditable
        textView.setAccessibilityLabel(accessibilityLabel)
        textView.setAccessibilityPlaceholderValue(placeholder)

        let coordinator = context.coordinator
        textView.textStorage?.delegate = coordinator.styler
        applyStyle(to: textView, coordinator: coordinator)
        textView.string = text
        coordinator.lastText = text

        scrollView.documentView = textView
        handle?.bind(textView)
        return scrollView
    }

    /// Font, color and paragraph styles; re-applied only when they change.
    private func applyStyle(to textView: LSTextView, coordinator: Coordinator) {
        let key = StyleKey(font: font, lineHeight: lineHeight, paragraphSpacing: paragraphSpacing)
        guard coordinator.styleKey != key else { return }
        coordinator.styleKey = key
        let styler = coordinator.styler
        styler.configure(font: font, lineHeight: lineHeight, paragraphSpacing: paragraphSpacing)
        styler.isEnabled = paragraphSpacing > 0
        let base = paragraphSpacing > 0 ? styler.spaced : styler.tight
        textView.font = font
        textView.textColor = NoteTextColors.ink
        textView.defaultParagraphStyle = base
        textView.typingAttributes = [.font: font, .foregroundColor: NoteTextColors.ink, .paragraphStyle: base]
        if let storage = textView.textStorage, storage.length > 0 {
            let all = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            storage.addAttributes([.font: font, .foregroundColor: NoteTextColors.ink], range: all)
            if styler.isEnabled { styler.restyle(storage, around: all) } else { storage.addAttribute(.paragraphStyle, value: base, range: all) }
            storage.endEditing()
        }
        textView.needsDisplay = true
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? LSTextView else { return }
        let coordinator = context.coordinator
        coordinator.text = $text
        handle?.bind(textView)
        if textView.isEditable != isEditable { textView.isEditable = isEditable }
        textView.placeholder = placeholder
        textView.maxTextWidth = maxTextWidth
        textView.minHorizontalInset = horizontalInset
        textView.verticalInset = verticalInset
        applyStyle(to: textView, coordinator: coordinator)
        // Only push text into the view when it really changed outside it. The
        // comparison is against what the view last reported, which shares
        // storage with `text` while typing, so it is O(1) on every redraw.
        if text != coordinator.lastText && !coordinator.isUpdatingBinding {
            coordinator.lastText = text
            if textView.string != text {
                #if DEBUG
                LSTextView.debugStringSets += 1
                #endif
                let selection = textView.selectedRanges
                textView.string = text
                let length = (text as NSString).length
                textView.selectedRanges = selection.map { value in
                    let range = value.rangeValue
                    return NSValue(range: NSRange(location: min(range.location, length), length: 0))
                }
                handle?.onTextChange?()
            }
        }
        if growsWithContent {
            let width = textView.textContainer?.size.width ?? scrollView.frame.width
            let overflow = Self.contentHeight(text, width: width, font: font, lineHeight: lineHeight) > maxContentHeight + 0.5
            if scrollView.hasVerticalScroller != overflow { scrollView.hasVerticalScroller = overflow }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard growsWithContent else { return nil }
        let width = proposal.width ?? nsView.frame.width
        guard width > 0, width.isFinite else { return nil }
        let available = width - 2 * horizontalInset
        let column = maxTextWidth > 0 ? min(maxTextWidth, available) : available
        let content = Self.contentHeight(text, width: max(40, column), font: font, lineHeight: lineHeight)
        let height = min(max(content, oneLineHeight), maxContentHeight) + 2 * verticalInset
        return CGSize(width: width, height: ceil(height))
    }

    private var oneLineHeight: CGFloat { round(font.pointSize * lineHeight) }
    private var maxContentHeight: CGFloat { oneLineHeight * CGFloat(maxLines) }

    /// Height of `text` laid out like the text view does (TextKit 1 metrics,
    /// fixed line height, no paragraph spacing).
    static func contentHeight(_ text: String, width: CGFloat, font: NSFont, lineHeight: CGFloat) -> CGFloat {
        let style = NSMutableParagraphStyle()
        let height = round(font.pointSize * lineHeight)
        style.minimumLineHeight = height
        style.maximumLineHeight = height
        // An empty last line (after a return) still takes a line.
        var measured = text.isEmpty ? " " : text
        if measured.hasSuffix("\n") { measured += " " }
        let rect = NSAttributedString(string: measured, attributes: [.font: font, .paragraphStyle: style])
            .boundingRect(with: NSSize(width: width, height: CGFloat.greatestFiniteMagnitude),
                          options: [.usesLineFragmentOrigin, .usesFontLeading])
        return ceil(rect.height)
    }

    struct StyleKey: Equatable {
        var font: NSFont
        var lineHeight: CGFloat
        var paragraphSpacing: CGFloat
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var isUpdatingBinding = false
        /// What the view last reported or was given.
        var lastText = ""
        var styleKey: StyleKey?
        let styler = ParagraphStyler()

        init(text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? LSTextView else { return }
            let value = textView.string
            lastText = value
            isUpdatingBinding = true
            text.wrappedValue = value
            isUpdatingBinding = false
            textView.handle?.onTextChange?()
        }
    }
}
