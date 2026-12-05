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
    /// The highlighter (`==text==`): warmer and lighter than a find match.
    static let highlight = dynamic(light: 0xFDE047, dark: 0xEAB308, lightAlpha: 0.5, darkAlpha: 0.3)
    /// A translation under its sentence: the accent as a faint tint, and
    /// ink a little lighter than the sentence's own.
    static let translationTint = dynamic(light: 0x2563EB, dark: 0x60A5FA, lightAlpha: 0.075, darkAlpha: 0.17)
    static let translationInk = dynamic(light: 0x1E293B, dark: 0xE5E7EB, lightAlpha: 0.84, darkAlpha: 0.84)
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
    /// The text view became first responder.
    var onFocus: (() -> Void)?
    /// ⌘F / ⌘G / ⌘E from the Edit menu, routed to the page's find bar.
    var onFindCommand: ((FindCommand) -> Void)?
    /// Esc pressed in the text view; return true when handled (closes the find bar).
    var onEscape: (() -> Bool)?
    /// The text changed (typing, undo, replace).
    var onTextChange: (() -> Void)?
    /// A new text view was attached (tab switch).
    var onBind: (() -> Void)?
    /// The selection moved, or the marks under it changed.
    var onSelectionChange: (() -> Void)?

    /// The note's own commands for the right-click menu: the character under
    /// the pointer (UTF-16 offset) and the selection.
    var menuItems: ((Int, NSRange) -> [NSMenuItem])?
    /// The moment in the recording of a place in the note, and playing from
    /// a moment (the play button beside a line of the Translation tab).
    var audioTime: ((Int) -> TimeInterval?)?
    var playAudio: ((TimeInterval) -> Void)?

    func bind(_ textView: LSTextView) {
        guard self.textView !== textView else { return }
        self.textView = textView
        textView.handle = self
        onBind?()
    }

    // Every place given to the handle, or got from it, is a place in the
    // note. The Translation tab's text view holds a few line breaks more
    // (`SentenceLines`); what is asked here is carried over to it.

    var string: String {
        guard let textView else { return "" }
        return textView.pageMap == nil ? textView.string : textView.note.text
    }
    /// The words and their marks, as the text view holds them now.
    var note: NoteText { textView?.note ?? NoteText() }
    var isEditable: Bool { textView?.isEditable ?? false }
    var selectedRange: NSRange {
        guard let textView else { return NSRange(location: 0, length: 0) }
        return textView.pageMap?.noteRange(textView.selectedRange()) ?? textView.selectedRange()
    }

    /// Where a stretch of the note is in the text view.
    private func onPage(_ range: NSRange) -> NSRange {
        textView?.pageMap?.pageRange(range) ?? range
    }

    func focus() {
        guard let textView else { return }
        textView.window?.makeFirstResponder(textView)
    }

    /// Applies a clean-up to the words as one undoable edit (⌘Z restores the
    /// old text). The marks stay on the words they were on.
    func apply(_ transform: (String) -> String) {
        guard let textView else { return }
        let old = textView.note
        let new = old.transformed(transform)
        guard new != old else { return }
        textView.replaceEverything(with: new)
    }

    /// The places `query` is found.
    func matches(of query: String, matchCase: Bool, limit: Int = FindMatcher.limit) -> [NSRange] {
        guard textView != nil else { return [] }
        return FindMatcher.ranges(of: query, in: string, matchCase: matchCase, limit: limit)
    }

    /// Replaces one range as an undoable edit.
    @discardableResult
    func replace(_ range: NSRange, with replacement: String) -> Bool {
        guard let textView, textView.isEditable else { return false }
        return textView.replace(onPage(range), with: replacement, actionName: String(localized: "Replace"))
    }

    /// Replaces one range as an undoable edit even while the note is locked
    /// (the app's own change, such as a part transcribed again).
    @discardableResult
    func replaceWhileLocked(_ range: NSRange, with replacement: String, actionName: String) -> Bool {
        textView?.replaceWhileLocked(onPage(range), with: replacement, actionName: actionName) ?? false
    }

    /// Highlights or bolds what is selected (or `selection`), or takes the
    /// mark off when all of it has it. With nothing selected it switches the
    /// mark on or off for what is typed next, as a word processor does.
    func toggleMarkup(_ kind: NoteMarkup.Kind, selection: NSRange? = nil) {
        guard let textView, textView.isEditable else { return }
        textView.toggleMark(kind, in: selection.map(onPage) ?? textView.selectedRange())
    }

    /// Whether what is selected (with nothing selected: what is typed next)
    /// is highlighted and bold.
    var markState: (isHighlighted: Bool, isBold: Bool) {
        textView?.markState ?? (false, false)
    }

    /// Replaces every range in one undo step (one ⌘Z restores all of them).
    @discardableResult
    func replaceAll(_ ranges: [NSRange], with replacement: String) -> Bool {
        guard let textView else { return false }
        let map = textView.pageMap
        return textView.replaceAll(ranges.map { map?.pageRange($0) ?? $0 }, with: replacement)
    }

    /// Scrolls a range into view (and optionally selects it) without moving keyboard focus.
    func reveal(_ range: NSRange, select: Bool) {
        guard let textView else { return }
        let range = onPage(range)
        guard NSMaxRange(range) <= (textView.textStorage?.length ?? 0) else { return }
        if select { textView.setSelectedRange(range) }
        textView.scrollRangeToVisible(range)
    }

    /// Paints find matches with temporary (rendering) attributes: they never
    /// touch the text, the undo stack or the saved note.
    func setHighlights(_ ranges: [NSRange], current: NSRange?) {
        guard let textView else { return }
        let map = textView.pageMap
        textView.setFindHighlights(ranges.map { map?.pageRange($0) ?? $0 }, current: current.map { map?.pageRange($0) ?? $0 })
    }

    func clearHighlights() {
        textView?.setFindHighlights([], current: nil)
    }
}

// MARK: - Text view

/// A menu item that runs a closure.
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, systemImage: String? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        if let systemImage { image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil) }
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc func run() { handler() }
}

/// The system's text view, used as it comes: typing, selection, deleting,
/// undo and input methods are AppKit's own. A highlight or a bold stretch is
/// an attribute of the text, so the text never holds `==` or `**`. Added
/// here: a placeholder drawn at the caret line, a centered text column of
/// bounded width, explicit LiteScribe colors, the note's commands in the
/// right-click menu, and find commands routed to the page's own find bar.
final class LSTextView: NSTextView {
    weak var handle: TextViewHandle?
    /// The note's fonts, ink and paragraph styles.
    var styler: ParagraphStyler?

    /// How every note text view is set up. Rich text, so that what is typed
    /// inside a highlighted or bold stretch joins it, with none of the other
    /// things a rich text view offers: no fonts, colors, rulers, pictures or
    /// links, and nothing that rewrites the transcript while it is typed.
    func configureForNotes() {
        isRichText = true
        importsGraphics = false
        allowsImageEditing = false
        usesFontPanel = false
        usesRuler = false
        usesInspectorBar = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        allowsUndo = true
        usesFindBar = false
        usesFindPanel = false
        isIncrementalSearchingEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isContinuousSpellCheckingEnabled = false
    }

    // MARK: The note

    /// The words and their marks. (On the Translation tab: without the
    /// line breaks the page added.)
    var note: NoteText {
        guard let storage = textStorage else { return NoteText() }
        let marks = ParagraphStyler.marks(in: storage)
        guard let map = pageMap else { return NoteText(String.native(storage.mutableString), marks: marks) }
        return SentenceLines.note(page: storage.mutableString, marks: marks, map: map)
    }

    /// Where the line breaks are that the Translation tab added to the note
    /// (`SentenceLines`); nil in an ordinary editor, and where there is none.
    var pageMap: SentenceLines.Map? {
        guard styler?.isPage == true, let storage = textStorage, storage.length > 0 else { return nil }
        let string = storage.mutableString
        var places: [Int] = []
        storage.enumerateAttribute(.noteBreak, in: NSRange(location: 0, length: storage.length),
                                   options: .longestEffectiveRangeNotRequired) { value, range, _ in
            guard value != nil else { return }
            for index in range.location..<NSMaxRange(range) where string.character(at: index) == 0x0A { places.append(index) }
        }
        return places.isEmpty ? nil : SentenceLines.Map(pageBreaks: places)
    }

    /// Shows other translations under the lines (the Translation tab). Not
    /// an edit: the words, the caret and what ⌘Z undoes stay as they are.
    func show(translations: SentenceTranslations) {
        guard let styler, styler.isPage, styler.translations != translations else { return }
        styler.translations = translations
        guard let storage = textStorage, storage.length > 0 else { return }
        let selection = selectedRanges
        storage.beginEditing()
        styler.settle(storage, around: NSRange(location: 0, length: storage.length), as: .translations)
        storage.endEditing()
        if selectedRanges != selection { selectedRanges = selection }
        fitLastTranslation()
        needsDisplay = true
    }

    /// The translation under the line the character at `index` is in.
    func translation(at index: Int) -> String? {
        guard let storage = textStorage, styler?.isPage == true, storage.length > 0 else { return nil }
        return (storage.attribute(.noteTranslation, at: min(max(0, index), storage.length - 1), effectiveRange: nil) as? TranslationBlock)?.text
    }

    /// Shows a note (another one, or this one after it changed elsewhere).
    /// Not an edit: there is nothing to undo afterwards.
    func show(_ note: NoteText) {
        guard let storage = textStorage, let styler else { return }
        storage.setAttributedString(styler.attributed(note))
        _ = styler.takeCaretToRestore()
        undoManager?.removeAllActions()
        resetTypingAttributes()
        fitLastTranslation()
        needsDisplay = true
    }

    /// Fonts, ink and paragraph styles again, after a setting changed. The
    /// marks stay where they are.
    func restyle() {
        guard let storage = textStorage, let styler else { return }
        let all = NSRange(location: 0, length: storage.length)
        if all.length > 0 {
            storage.beginEditing()
            storage.addAttributes([.font: styler.font, .foregroundColor: NoteTextColors.ink], range: all)
            storage.enumerateAttribute(.noteBold, in: all, options: []) { value, range, _ in
                if value != nil { storage.addAttribute(.font, value: styler.boldFont, range: range) }
            }
            if !styler.isEnabled { storage.addAttribute(.paragraphStyle, value: styler.tight, range: all) }
            styler.restyle(storage, around: all)
            storage.endEditing()
        }
        defaultParagraphStyle = styler.paragraph
        resetTypingAttributes()
        fitLastTranslation()
        needsDisplay = true
    }

    /// What is typed next joins the text around it: the same marks, and
    /// always the note's own font. (The text system puts PingFang on Chinese
    /// characters; Latin typed after one would otherwise come out in it.)
    override var typingAttributes: [NSAttributedString.Key: Any] {
        get { super.typingAttributes }
        set { super.typingAttributes = styler?.look(like: newValue) ?? newValue }
    }

    /// The typing attributes of the place the caret is in, as a text view
    /// works them out when the caret moves. Needed when the text under a
    /// caret that stayed put was marked or unmarked.
    func resetTypingAttributes() {
        guard let storage = textStorage, storage.length > 0 else {
            typingAttributes = [:]
            return
        }
        let selection = selectedRange()
        let text = storage.string as NSString
        var index = min(selection.location, storage.length - 1)
        if selection.length == 0, selection.location > 0 {
            // The character before the caret; at the start of a paragraph,
            // the one after.
            let before = text.character(at: selection.location - 1)
            if !(before == 0x0A && selection.location < storage.length) { index = selection.location - 1 }
        }
        typingAttributes = storage.attributes(at: index, effectiveRange: nil)
    }

    // MARK: Undo

    // Undoing a mark puts the old attributes back without the text view
    // saying that its text changed, so the page would go on holding the mark.
    // After every undo and redo the page is told to look again.
    private var undoObservers: [NSObjectProtocol] = []
    /// The words and the selection just before an undo or redo. When only a
    /// mark came back or went, the selection stays as it was: TextKit 1
    /// would select the whole stretch, and the next key would replace it.
    private var beforeUndo: (words: String, selection: NSRange)?

    // The steps on the window's undo stack are steps in this text view. When
    // it leaves the window (the other tab, another note) there is nothing
    // left to take them back in: ⌘Z would reach a view that is gone (a crash).
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window != nil, newWindow !== window { undoManager?.removeAllActions() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        undoObservers.forEach(NotificationCenter.default.removeObserver)
        undoObservers = []
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        scrollObserver = nil
        guard window != nil else { return }
        if styler?.isPage == true, let clip = enclosingScrollView?.contentView {
            // The text scrolls away under a pointer that stays where it is.
            clip.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.hidePlayButton() }
            }
        }
        for name in [Notification.Name.NSUndoManagerWillUndoChange, .NSUndoManagerWillRedoChange] {
            undoObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self, let manager = notification.object as? UndoManager, manager === self.undoManager,
                          let storage = self.textStorage else { return }
                    // (A copy: `string` is the text itself, and changes with it.)
                    self.beforeUndo = (String.native(storage.mutableString), self.selectedRange())
                }
            })
        }
        for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
            undoObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self, let manager = notification.object as? UndoManager, manager === self.undoManager,
                          !self.hasMarkedText() else { return }
                    if let before = self.beforeUndo, let storage = self.textStorage, before.words == String.native(storage.mutableString) {
                        self.setSelectedRange(before.selection)
                    } else if self.styler?.isPage == true, let caret = self.styler?.takeCaretToRestore() ?? self.caretAfterUndo,
                              caret <= (self.textStorage?.length ?? 0) {
                        self.setSelectedRange(NSRange(location: caret, length: 0))
                    }
                    self.caretAfterUndo = nil
                    self.beforeUndo = nil
                    self.resetTypingAttributes()
                    self.delegate?.textDidChange?(Notification(name: NSText.didChangeNotification, object: self))
                    self.handle?.onSelectionChange?()
                }
            })
        }
    }

    deinit {
        undoObservers.forEach(NotificationCenter.default.removeObserver)
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
    }

    // MARK: The app's own edits

    /// True while the app itself changes the text (a replacement, a
    /// clean-up): the caret stays where the user left it.
    private var isOwnEdit = false
    /// On the Translation tab, where the caret belongs after an undo or a
    /// redo that changed the room under lines past the text it put back
    /// (the text view would leave the caret at the end of those lines).
    private var caretAfterUndo: Int?

    /// Puts a mark on a stretch of the text, or takes it off. One step for ⌘Z.
    @discardableResult
    func setMark(_ kind: NoteMarkup.Kind, _ isOn: Bool, in range: NSRange, actionName: String) -> Bool {
        setMark(kind, isOn, in: [range], actionName: actionName)
    }

    /// The same on several stretches, still one step for ⌘Z.
    @discardableResult
    func setMark(_ kind: NoteMarkup.Kind, _ isOn: Bool, in ranges: [NSRange], actionName: String) -> Bool {
        guard let storage = textStorage, let styler, !ranges.isEmpty, !hasMarkedText(),
              ranges.allSatisfy({ $0.length > 0 && $0.location >= 0 && NSMaxRange($0) <= storage.length }) else { return false }
        // Its own step for ⌘Z: not part of the typing before it or after it.
        breakUndoCoalescing()
        defer { breakUndoCoalescing() }
        guard shouldChangeText(inRanges: ranges.map { NSValue(range: $0) }, replacementStrings: nil) else { return false }
        storage.beginEditing()
        for range in ranges {
            switch (kind, isOn) {
            case (.highlight, true):
                storage.addAttributes([.noteHighlight: true, .backgroundColor: NoteTextColors.highlight], range: range)
            case (.highlight, false):
                storage.removeAttribute(.noteHighlight, range: range)
                storage.removeAttribute(.backgroundColor, range: range)
            case (.bold, true):
                storage.addAttributes([.noteBold: true, .font: styler.boldFont], range: range)
            case (.bold, false):
                storage.removeAttribute(.noteBold, range: range)
                storage.addAttribute(.font, value: styler.font, range: range)
            }
        }
        storage.endEditing()
        didChangeText()
        undoManager?.setActionName(actionName)
        resetTypingAttributes()
        handle?.onSelectionChange?()
        return true
    }

    /// The parts of `range` a mark goes on: the words selected, paragraph
    /// by paragraph, without the space at their ends.
    private func markable(_ range: NSRange) -> [NSRange] {
        guard let storage = textStorage else { return [] }
        return NoteMarkup.markable(range, in: storage.mutableString)
    }

    /// True when all of `range` carries the mark.
    private func isMarked(_ kind: NoteMarkup.Kind, _ range: NSRange) -> Bool {
        guard let storage = textStorage, range.length > 0, NSMaxRange(range) <= storage.length else { return false }
        var effective = NSRange()
        let value = storage.attribute(kind == .highlight ? .noteHighlight : .noteBold, at: range.location,
                                      longestEffectiveRange: &effective, in: range)
        return value != nil && NSMaxRange(effective) >= NSMaxRange(range)
    }

    /// Highlights or bolds exactly what `range` selects, or takes the mark
    /// off when all of it has it already. With nothing selected, what is
    /// typed next gets the mark, or no longer gets it.
    func toggleMark(_ kind: NoteMarkup.Kind, in range: NSRange) {
        guard let storage = textStorage, isEditable, !hasMarkedText(),
              range.location >= 0, NSMaxRange(range) <= storage.length else { return }
        guard range.length > 0 else {
            let key: NSAttributedString.Key = kind == .highlight ? .noteHighlight : .noteBold
            var next = typingAttributes
            if next[key] == nil { next[key] = true } else { next[key] = nil }
            // (The setter gives them the font and the color that go with the marks.)
            typingAttributes = next
            handle?.onSelectionChange?()
            return
        }
        let pieces = markable(range)
        guard !pieces.isEmpty else { return }
        let isOn = !pieces.allSatisfy { isMarked(kind, $0) }
        setMark(kind, isOn, in: pieces,
                actionName: kind == .highlight ? String(localized: "Highlight") : String(localized: "Bold"))
    }

    /// Whether what is selected is highlighted and bold; with nothing
    /// selected, whether what is typed next will be.
    var markState: (isHighlighted: Bool, isBold: Bool) {
        let selection = selectedRange()
        guard selection.length > 0 else {
            let next = typingAttributes
            return (next[.noteHighlight] != nil, next[.noteBold] != nil)
        }
        let pieces = markable(selection)
        guard !pieces.isEmpty else { return (false, false) }
        return (pieces.allSatisfy { isMarked(.highlight, $0) }, pieces.allSatisfy { isMarked(.bold, $0) })
    }

    /// `words` as they go into the note in place of `range`: marked the way
    /// everything there was (see `NoteText.replacing`). Said outright each
    /// time, because text put in as a plain string takes on whatever the
    /// first character it replaces happened to carry.
    private func piece(_ words: String, replacing range: NSRange, in note: NoteText, map: SentenceLines.Map?) -> NSAttributedString {
        guard let styler, let storage = textStorage else { return NSAttributedString(string: words) }
        let kinds = note.kinds(over: map?.noteRange(range) ?? range)
        var look = styler.look(isHighlighted: kinds.contains(.highlight), isBold: kinds.contains(.bold))
        look[.paragraphStyle] = storage.length > 0
            ? storage.attribute(.paragraphStyle, at: min(range.location, storage.length - 1), effectiveRange: nil) ?? styler.paragraph
            : styler.paragraph
        return styler.isPage ? styler.lined(words, look: look) : NSAttributedString(string: words, attributes: look)
    }

    /// Replaces one range as one undoable edit.
    @discardableResult
    func replace(_ range: NSRange, with words: String, actionName: String) -> Bool {
        guard let storage = textStorage, range.location >= 0, NSMaxRange(range) <= storage.length, !hasMarkedText() else { return false }
        let piece = piece(words, replacing: range, in: note, map: pageMap)
        isOwnEdit = true
        breakUndoCoalescing()
        defer {
            isOwnEdit = false
            breakUndoCoalescing()
        }
        guard shouldChangeText(in: range, replacementString: piece.string) else { return false }
        storage.replaceCharacters(in: range, with: piece)
        didChangeText()
        undoManager?.setActionName(actionName)
        return true
    }

    /// The same while the note is locked (the app's own change).
    @discardableResult
    func replaceWhileLocked(_ range: NSRange, with words: String, actionName: String) -> Bool {
        let wasEditable = isEditable
        isEditable = true
        defer { isEditable = wasEditable }
        return replace(range, with: words, actionName: actionName)
    }

    /// Replaces every range in one undo step.
    @discardableResult
    func replaceAll(_ ranges: [NSRange], with words: String) -> Bool {
        guard isEditable, let storage = textStorage, !ranges.isEmpty, !hasMarkedText(),
              ranges.allSatisfy({ $0.location >= 0 && NSMaxRange($0) <= storage.length }) else { return false }
        let ordered = ranges.sorted { $0.location < $1.location }
        let note = note
        let map = pageMap
        let pieces = ordered.map { piece(words, replacing: $0, in: note, map: map) }
        isOwnEdit = true
        breakUndoCoalescing()
        defer {
            isOwnEdit = false
            breakUndoCoalescing()
        }
        guard shouldChangeText(inRanges: ordered.map { NSValue(range: $0) },
                               replacementStrings: pieces.map(\.string)) else { return false }
        storage.beginEditing()
        for (range, piece) in zip(ordered, pieces).reversed() {
            storage.replaceCharacters(in: range, with: piece)
        }
        storage.endEditing()
        didChangeText()
        undoManager?.setActionName(String(localized: "Replace All"))
        return true
    }

    /// Puts another version of the whole note in place (a clean-up) as one
    /// undoable edit.
    @discardableResult
    func replaceEverything(with note: NoteText) -> Bool {
        guard let storage = textStorage, let styler, !hasMarkedText() else { return false }
        let all = NSRange(location: 0, length: storage.length)
        let caret = selectedRange().location
        isOwnEdit = true
        breakUndoCoalescing()
        defer {
            isOwnEdit = false
            breakUndoCoalescing()
        }
        let new = styler.attributed(note)
        guard shouldChangeText(in: all, replacementString: new.string) else { return false }
        storage.replaceCharacters(in: all, with: new)
        didChangeText()
        // The caret stays about where it was instead of going to the end of the note.
        setSelectedRange(NSRange(location: min(caret, storage.length), length: 0))
        return true
    }

    // MARK: Clipboard

    // Plain text in and out. What is pasted or dropped takes the look of the
    // place it lands in, never another app's fonts and colors; what is copied
    // is the words, for the app it is pasted into to style.
    // (Text views still write plain text under its old name.)
    private static let plainText: [NSPasteboard.PasteboardType] = [.string, NSPasteboard.PasteboardType("NSStringPboardType")]
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { Self.plainText }
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { Self.plainText }
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { Self.plainText }

    // What is copied or dragged out of the Translation tab is the note's
    // words: without the line breaks the page added between sentences.
    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard let map = pageMap, let storage = textStorage else { return super.writeSelection(to: pboard, types: types) }
        let ranges = selectedRanges.map(\.rangeValue).filter { $0.length > 0 && NSMaxRange($0) <= storage.length }
        guard !ranges.isEmpty else { return super.writeSelection(to: pboard, types: types) }
        let note = note
        let words = ranges.map { (note.text as NSString).substring(with: map.noteRange($0)) }.joined(separator: "\n")
        pboard.declareTypes([.string], owner: nil)
        return pboard.setString(words, forType: .string)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        // The system first selects the word under the pointer.
        let menu = super.menu(for: event) ?? NSMenu()
        let point = convert(event.locationInWindow, from: nil)
        addNoteItems(to: menu, at: characterIndexForInsertion(at: point))
        return menu
    }

    /// Puts the note's commands (jump the audio here, transcribe again,
    /// highlight) above the system's; on the Translation tab, the line's
    /// translation can be copied too.
    func addNoteItems(to menu: NSMenu, at index: Int) {
        let map = pageMap
        var items = handle?.menuItems?(map?.noteOffset(index) ?? index, map?.noteRange(selectedRange()) ?? selectedRange()) ?? []
        if let translation = translation(at: index) {
            if !items.isEmpty { items.append(.separator()) }
            items.append(ActionMenuItem(title: String(localized: "Copy Translation"), systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(translation, forType: .string)
            })
        }
        guard !items.isEmpty else { return }
        for (position, item) in (items + [.separator()]).enumerated() {
            menu.insertItem(item, at: position)
        }
    }

    // MARK: Play beside a line (the Translation tab)

    // The line under the pointer gets a small play button in the margin:
    // the recording jumps to where that sentence was said.
    private var playButton: NSHostingView<LinePlayButton>?
    private var playLine: Int?
    private var pointerArea: NSTrackingArea?
    private var scrollObserver: NSObjectProtocol?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerArea {
            removeTrackingArea(pointerArea)
            self.pointerArea = nil
        }
        guard styler?.isPage == true else { return }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        if styler?.isPage == true { showPlayButton(at: convert(event.locationInWindow, from: nil)) }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if event.trackingArea === pointerArea { hidePlayButton() }
    }

    /// Where the first line of the paragraph at `index` is, in the view.
    private func firstLineRect(ofParagraphAt index: Int) -> NSRect? {
        guard let layout = textLayoutManager, let content = layout.textContentManager,
              let location = content.location(content.documentRange.location, offsetBy: index),
              let fragment = layout.textLayoutFragment(for: location), let line = fragment.textLineFragments.first else { return nil }
        let frame = fragment.layoutFragmentFrame
        let origin = textContainerOrigin
        return line.typographicBounds.offsetBy(dx: frame.minX + origin.x, dy: frame.minY + origin.y)
    }

    /// Where the line holding the page's character at `index` begins in the
    /// note (its first word): the place the recording is asked for. The
    /// page is longer than the note by the breaks it added before the line.
    func notePlace(ofLineAt index: Int) -> Int? {
        guard let storage = textStorage, storage.length > 0 else { return nil }
        let string = storage.mutableString
        let paragraph = string.paragraphRange(for: NSRange(location: min(max(0, index), storage.length - 1), length: 0))
        var first = paragraph.location
        while first < NSMaxRange(paragraph), NoteMarkup.isSpace(string.character(at: first)) { first += 1 }
        guard first < NSMaxRange(paragraph) else { return nil }
        return pageMap?.noteOffset(first) ?? first
    }

    /// Shows the play button beside the line at `point`, if that line has
    /// a place in the recording.
    func showPlayButton(at point: NSPoint) {
        guard let styler, styler.isPage, let handle, let audioTime = handle.audioTime, let storage = textStorage, storage.length > 0 else {
            hidePlayButton()
            return
        }
        let index = min(characterIndexForInsertion(at: point), storage.length - 1)
        let paragraph = storage.mutableString.paragraphRange(for: NSRange(location: index, length: 0))
        guard playLine != paragraph.location || playButton?.isHidden != false else { return }
        let room = (storage.attribute(.paragraphStyle, at: paragraph.location, effectiveRange: nil) as? NSParagraphStyle)?.paragraphSpacing ?? 0
        guard let place = notePlace(ofLineAt: index), let line = firstLineRect(ofParagraphAt: paragraph.location),
              point.y >= line.minY - 4, point.y <= line.maxY + room + CGFloat(max(0, numberOfLines(in: paragraph) - 1)) * line.height,
              let time = audioTime(place) else {
            hidePlayButton()
            return
        }
        let view = LinePlayButton(clock: RecordingStatusLine.clock(time)) { [weak handle] in handle?.playAudio?(time) }
        if let playButton {
            playButton.rootView = view
        } else {
            let button = NSHostingView(rootView: view)
            addSubview(button)
            playButton = button
        }
        // Beside the glyphs of the first line (they sit at the foot of the line).
        let glyphs = styler.font.ascender - styler.font.descender
        let size = LinePlayButton.size
        playButton?.frame = NSRect(x: textContainerOrigin.x - LinePlayButton.margin,
                                   y: (line.maxY - glyphs / 2 - size / 2).rounded(), width: size, height: size)
        playButton?.isHidden = false
        playLine = paragraph.location
    }

    /// (Counted from the text: enough to tell how far down a paragraph reaches.)
    private func numberOfLines(in paragraph: NSRange) -> Int {
        guard let layout = textLayoutManager, let content = layout.textContentManager,
              let location = content.location(content.documentRange.location, offsetBy: paragraph.location),
              let fragment = layout.textLayoutFragment(for: location) else { return 1 }
        return max(1, fragment.textLineFragments.count)
    }

    #if DEBUG
    /// `-LSDebugHoverWords <words>`: as if the pointer were over the line
    /// that holds them. Says where the button went.
    func debugHover(_ words: String) -> String {
        let range = (string as NSString).range(of: words)
        guard range.location != NSNotFound, let line = firstLineRect(ofParagraphAt: (string as NSString).paragraphRange(for: range).location) else { return "not found" }
        showPlayButton(at: NSPoint(x: line.midX, y: line.midY))
        guard let playButton, !playButton.isHidden else { return "no button (line at \(line))" }
        return "button at \(playButton.frame), line at \(line), \(playButton.rootView.clock)"
    }
    #endif

    func hidePlayButton() {
        guard playLine != nil || playButton?.isHidden == false else { return }
        playButton?.isHidden = true
        playLine = nil
    }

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
        var size = newSize
        if roomUnderLastLine > 0, let text = textLayoutManager?.usageBoundsForTextContainer {
            // Paragraph spacing is room between two lines: the text ends at
            // its last line, and the view with it. The translation under
            // that line needs the view to go on a little further.
            size.height = max(size.height, ceil(text.maxY + 2 * textContainerInset.height + roomUnderLastLine))
        }
        super.setFrameSize(size)
        updateTextGeometry()
    }

    /// The room the translation under the last line takes (the Translation tab).
    private var roomUnderLastLine: CGFloat = 0

    /// Looks at the last line again: called when the text or the translations changed.
    private func fitLastTranslation() {
        var room: CGFloat = 0
        if let styler, styler.isPage, let storage = textStorage, storage.length > 0,
           let block = storage.attribute(.noteTranslation, at: storage.length - 1, effectiveRange: nil) as? TranslationBlock,
           storage.mutableString.character(at: storage.length - 1) != 0x0A {
            room = TranslationBlock.gapAbove + styler.height(of: block)
        }
        guard room != roomUnderLastLine else { return }
        roomUnderLastLine = room
        sizeToFit()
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
        fitTranslations(to: width)
    }

    /// The translations under the lines are as wide as the text column:
    /// at another width they take other heights.
    private func fitTranslations(to width: CGFloat) {
        guard let styler, styler.isPage, abs(styler.blockWidth - width) > 0.5 else { return }
        styler.blockWidth = width
        guard let storage = textStorage, storage.length > 0 else { return }
        storage.beginEditing()
        styler.restyle(storage, around: NSRange(location: 0, length: storage.length))
        storage.endEditing()
        fitLastTranslation()
        needsDisplay = true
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
        // The length, not `string`: that would copy the whole note on every draw.
        guard (textStorage?.length ?? 0) == 0, !placeholder.isEmpty else { return }
        let origin = textContainerOrigin
        let padding = textContainer?.lineFragmentPadding ?? 0
        let width = max(10, (textContainer?.size.width ?? bounds.width) - 2 * padding - Self.placeholderCaretGap)
        let rect = NSRect(x: origin.x + padding + Self.placeholderCaretGap, y: origin.y,
                          width: width, height: max(0, bounds.height - origin.y))
        var attributes: [NSAttributedString.Key: Any] = [
            .font: styler?.font ?? font ?? NSFont.systemFont(ofSize: 14),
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
        let caret = styler?.takeCaretToRestore()
        hidePlayButton()
        fitLastTranslation()
        if undoManager?.isUndoing == true || undoManager?.isRedoing == true {
            if styler?.isPage == true { caretAfterUndo = caret }
            return
        }
        guard !hasMarkedText() else { return }
        if let caret, !isOwnEdit, caret <= (textStorage?.length ?? 0), selectedRange() != NSRange(location: caret, length: 0) {
            // Paragraph spacing that reached past the edit took the caret
            // with it (see ParagraphStyler): back to where the typing was.
            setSelectedRange(NSRange(location: caret, length: 0))
        }
    }

    // ⌘B and ⇧⌘H, as in other editors.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if isEditable, window?.firstResponder === self, let handle {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let key = event.charactersIgnoringModifiers?.lowercased()
            if flags == .command, key == "b" {
                handle.toggleMarkup(.bold)
                return true
            }
            if flags == [.command, .shift], key == "h" {
                handle.toggleMarkup(.highlight)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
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
        findRanges = ranges
        findCurrent = current
        paint()
    }

    private var findRanges: [NSRange] = []
    private var findCurrent: NSRange?
    private var hasPaint = false

    /// Paints the find matches. Rendering attributes only: they never touch
    /// the text, the undo stack or the saved note, and a highlighted
    /// sentence under a match shows its own yellow again afterwards.
    private func paint() {
        let length = (string as NSString).length
        var paints: [(range: NSRange, color: NSColor)] = []
        for range in findRanges where NSMaxRange(range) <= length {
            paints.append((range, range == findCurrent ? NoteTextColors.findCurrent : NoteTextColors.findMatch))
        }
        guard hasPaint || !paints.isEmpty else { return }
        hasPaint = !paints.isEmpty
        if let layoutManager = textLayoutManager, let content = layoutManager.textContentManager {
            layoutManager.removeRenderingAttribute(.backgroundColor, for: layoutManager.documentRange)
            // Offsets are walked forward from the previous range: linear in the text.
            var cursor = content.documentRange.location
            var cursorOffset = 0
            for paint in paints {
                if paint.range.location < cursorOffset {
                    cursor = content.documentRange.location
                    cursorOffset = 0
                }
                guard let start = content.location(cursor, offsetBy: paint.range.location - cursorOffset),
                      let end = content.location(start, offsetBy: paint.range.length),
                      let textRange = NSTextRange(location: start, end: end) else { continue }
                layoutManager.addRenderingAttribute(.backgroundColor, value: paint.color, for: textRange)
                cursor = start
                cursorOffset = paint.range.location
            }
            needsDisplay = true
        } else if let layoutManager {
            let all = NSRange(location: 0, length: length)
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
            for paint in paints {
                layoutManager.addTemporaryAttribute(.backgroundColor, value: paint.color, forCharacterRange: paint.range)
            }
        }
    }
}

/// The play button in the margin beside a line of the Translation tab.
struct LinePlayButton: View {
    let clock: String
    let action: () -> Void

    static let size: CGFloat = 22
    /// How far left of the text its own left edge is.
    static let margin: CGFloat = 30

    var body: some View {
        Button(action: action) {
            Image(systemName: "play.fill").font(.system(size: 9, weight: .semibold))
        }
        .buttonStyle(QuietButtonStyle(minSize: Self.size))
        .help(String(localized: "Jump Audio to Here (\(clock))"))
        .accessibilityLabel(String(localized: "Jump Audio to Here (\(clock))"))
    }
}

/// A line of the Translation tab with its translation: the line as the
/// text system lays it out, and under it, in the room its paragraph spacing
/// leaves, the translation on its tint.
final class TranslationLayoutFragment: NSTextLayoutFragment {
    var block: TranslationBlock?
    weak var styler: ParagraphStyler?
    weak var view: NSTextView?

    /// The room under the line (its paragraph spacing) and, in it, where
    /// the translation goes; both counted from the fragment's own corner.
    private var rects: (room: CGRect, block: CGRect)? {
        guard let block, let styler else { return nil }
        return MainActor.assumeIsolated {
            let bottom = textLineFragments.last.map { $0.typographicBounds.maxY } ?? 0
            let height = styler.height(of: block)
            var room = TranslationBlock.gapAbove + height
            if let text = (textElement as? NSTextParagraph)?.attributedString, text.length > 0,
               let style = text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle {
                room = max(room, style.paragraphSpacing)
            }
            return (CGRect(x: -layoutFragmentFrame.minX, y: bottom, width: styler.blockWidth, height: room),
                    CGRect(x: -layoutFragmentFrame.minX, y: bottom + TranslationBlock.gapAbove, width: styler.blockWidth, height: height))
        }
    }

    override var renderingSurfaceBounds: CGRect {
        let bounds = super.renderingSurfaceBounds
        return rects.map { bounds.union($0.room) } ?? bounds
    }

    #if DEBUG
    /// How often a translation was drawn, and over how many points (measurements).
    static var debugDraws = 0
    static var debugArea: CGFloat = 0
    #endif

    override func draw(at point: CGPoint, in context: CGContext) {
        super.draw(at: point, in: context)
        guard let block, let styler, let rects else { return }
        #if DEBUG
        Self.debugDraws += 1
        Self.debugArea += rects.room.width * rects.room.height
        #endif
        MainActor.assumeIsolated {
            let page = view?.backgroundColor ?? .textBackgroundColor
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
            (view?.effectiveAppearance ?? NSApp.effectiveAppearance).performAsCurrentDrawingAppearance {
                // A selection running from this line into the next is painted
                // through the room between them too. The translation is not
                // selected: the room stays the page's own color (the strips
                // above and below the tint, and outside its round corners).
                let room = rects.room.offsetBy(dx: point.x, dy: point.y)
                let tint = rects.block.offsetBy(dx: point.x, dy: point.y)
                let radius = TranslationBlock.cornerRadius
                page.setFill()
                NSRect(x: room.minX, y: room.minY, width: room.width, height: tint.minY - room.minY + radius).fill(using: .copy)
                NSRect(x: room.minX, y: tint.maxY - radius, width: room.width, height: room.maxY - tint.maxY + radius).fill(using: .copy)
                styler.draw(block, in: tint, page: page)
            }
            NSGraphicsContext.restoreGraphicsState()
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

/// The note's text in the system's own text view: native typing, selection,
/// undo and input methods, no smart quotes or autocorrect rewriting the
/// transcript, an opaque background, a placeholder that sits beside the
/// caret, and optional auto-growing height (a sentence being corrected).
struct NoteTextEditor: NSViewRepresentable {
    @Binding var note: NoteText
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
    /// Return ends the edit instead of adding a line; so does leaving the field.
    var onCommit: (() -> Void)?
    /// Escape.
    var onCancel: (() -> Void)?
    /// Draws the page color behind the text (main editors). The notes field is clear.
    var drawsBackground = true
    /// Grows with its text up to `maxLines`, then scrolls.
    var growsWithContent = false
    var maxLines = 8
    /// The Translation tab: the note one sentence to a line, with these
    /// translations under the lines. Nil: the note as it is written.
    var translations: SentenceTranslations?

    func makeCoordinator() -> Coordinator { Coordinator(note: $note) }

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
        textView.configureForNotes()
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
        coordinator.onCommit = onCommit
        coordinator.onCancel = onCancel
        textView.styler = coordinator.styler
        textView.textStorage?.delegate = coordinator.styler
        if let translations {
            coordinator.styler.translations = translations
            coordinator.styler.blockWidth = textView.textContainer?.size.width ?? maxTextWidth
            coordinator.textView = textView
            textView.textLayoutManager?.delegate = coordinator
        }
        applyStyle(to: textView, coordinator: coordinator)
        textView.show(note)
        coordinator.lastNote = note

        scrollView.documentView = textView
        handle?.bind(textView)
        return scrollView
    }

    /// Font, color and paragraph styles; re-applied only when they change.
    private func applyStyle(to textView: LSTextView, coordinator: Coordinator) {
        let key = StyleKey(font: font, lineHeight: lineHeight, paragraphSpacing: paragraphSpacing)
        guard coordinator.styleKey != key else { return }
        coordinator.styleKey = key
        coordinator.styler.configure(font: font, lineHeight: lineHeight, paragraphSpacing: paragraphSpacing)
        coordinator.styler.isEnabled = paragraphSpacing > 0
        textView.restyle()
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? LSTextView else { return }
        let coordinator = context.coordinator
        coordinator.note = $note
        coordinator.onCommit = onCommit
        coordinator.onCancel = onCancel
        handle?.bind(textView)
        if textView.isEditable != isEditable { textView.isEditable = isEditable }
        textView.placeholder = placeholder
        textView.maxTextWidth = maxTextWidth
        textView.minHorizontalInset = horizontalInset
        textView.verticalInset = verticalInset
        applyStyle(to: textView, coordinator: coordinator)
        // Only push the note into the view when it really changed outside it.
        // The comparison is against what the view last reported, which shares
        // storage with `note` while typing, so it is O(1) on every redraw.
        if note != coordinator.lastNote && !coordinator.isUpdatingBinding {
            coordinator.lastNote = note
            if textView.note != note {
                #if DEBUG
                LSTextView.debugStringSets += 1
                #endif
                let selection = textView.selectedRanges
                // (The steps on the undo stack describe the text that is gone.)
                textView.show(note)
                let length = note.length
                textView.selectedRanges = selection.map { value in
                    let range = value.rangeValue
                    return NSValue(range: NSRange(location: min(range.location, length), length: 0))
                }
                textView.resetTypingAttributes()
                handle?.onTextChange?()
            }
        }
        // Other translations (one arrived, a language was chosen): not while
        // an input method is composing, the text must not move under it.
        if let translations {
            if textView.hasMarkedText() {
                coordinator.translationsToShow = translations
            } else {
                coordinator.translationsToShow = nil
                textView.show(translations: translations)
            }
        }
        if growsWithContent {
            let width = textView.textContainer?.size.width ?? scrollView.frame.width
            let overflow = Self.contentHeight(note.text, width: width, font: font, lineHeight: lineHeight) > maxContentHeight + 0.5
            if scrollView.hasVerticalScroller != overflow { scrollView.hasVerticalScroller = overflow }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        guard growsWithContent else {
            // A page editor takes the room it is offered. Saying so here keeps
            // SwiftUI from measuring the scroll view through Auto Layout on
            // every layout, which is every frame while the sidebar slides.
            guard let width = proposal.width, let height = proposal.height else { return nil }
            return CGSize(width: width, height: height)
        }
        let width = proposal.width ?? nsView.frame.width
        guard width > 0, width.isFinite else { return nil }
        let available = width - 2 * horizontalInset
        let column = maxTextWidth > 0 ? min(maxTextWidth, available) : available
        let content = Self.contentHeight(note.text, width: max(40, column), font: font, lineHeight: lineHeight)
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
    final class Coordinator: NSObject, NSTextViewDelegate, NSTextLayoutManagerDelegate {
        /// (The Translation tab.)
        weak var textView: LSTextView?
        /// Translations that came while an input method was composing.
        var translationsToShow: SentenceTranslations?

        // A line that has a translation is laid out with it.
        nonisolated func textLayoutManager(_ textLayoutManager: NSTextLayoutManager,
                                           textLayoutFragmentFor location: NSTextLocation,
                                           in textElement: NSTextElement) -> NSTextLayoutFragment {
            MainActor.assumeIsolated {
                guard let text = (textElement as? NSTextParagraph)?.attributedString, text.length > 0,
                      let block = text.attribute(.noteTranslation, at: 0, effectiveRange: nil) as? TranslationBlock else {
                    return NSTextLayoutFragment(textElement: textElement, range: textElement.elementRange)
                }
                let fragment = TranslationLayoutFragment(textElement: textElement, range: textElement.elementRange)
                fragment.block = block
                fragment.styler = styler
                fragment.view = textView
                return fragment
            }
        }

        var note: Binding<NoteText>
        var isUpdatingBinding = false
        /// What the view last reported or was given.
        var lastNote = NoteText()
        var styleKey: StyleKey?
        let styler = ParagraphStyler()

        var onCommit: (() -> Void)?
        var onCancel: (() -> Void)?

        init(note: Binding<NoteText>) { self.note = note }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            // Return or Escape while composing (注音, 拼音) belong to the
            // input method: they pick or drop a candidate.
            guard !textView.hasMarkedText() else { return false }
            if selector == #selector(NSResponder.insertNewline(_:)), let onCommit {
                onCommit()
                return true
            }
            if selector == #selector(NSResponder.cancelOperation(_:)), let onCancel {
                onCancel()
                return true
            }
            return false
        }

        func textDidEndEditing(_ notification: Notification) {
            onCommit?()
        }

        // The mark buttons show what the selection carries.
        func textViewDidChangeSelection(_ notification: Notification) {
            (notification.object as? LSTextView)?.handle?.onSelectionChange?()
        }

        func textViewDidChangeTypingAttributes(_ notification: Notification) {
            (notification.object as? LSTextView)?.handle?.onSelectionChange?()
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? LSTextView else { return }
            if let translations = translationsToShow, !textView.hasMarkedText() {
                translationsToShow = nil
                textView.show(translations: translations)
            }
            let value = textView.note
            // (An undo is reported twice when it changed the words.)
            guard value != lastNote else { return }
            lastNote = value
            isUpdatingBinding = true
            note.wrappedValue = value
            isUpdatingBinding = false
            textView.handle?.onTextChange?()
        }
    }
}
