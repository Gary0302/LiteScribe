import SwiftUI

/// What the highlighter and bold buttons act on: the note's editor, in
/// either tab. They mark what is selected there, and are lit when it
/// carries the mark already (with nothing selected: when what is typed
/// next will).
@MainActor
final class MarkButtons: ObservableObject {
    @Published private(set) var isHighlighted = false
    @Published private(set) var isBold = false
    private weak var editor: TextViewHandle?

    /// Points the buttons at an editor.
    func attach(_ handle: TextViewHandle?) {
        editor = handle
        refresh()
    }

    /// The selection moved in `handle`, or the marks under it changed.
    func selectionChanged(in handle: TextViewHandle) {
        if editor === handle { refresh() }
    }

    func use(_ kind: NoteMarkup.Kind) {
        editor?.toggleMarkup(kind)
        refresh()
    }

    // Only what changed is published: the two buttons are drawn again and
    // nothing else, however often the caret moves.
    private func refresh() {
        let state: (isHighlighted: Bool, isBold: Bool) = editor?.markState ?? (false, false)
        if isHighlighted != state.isHighlighted { isHighlighted = state.isHighlighted }
        if isBold != state.isBold { isBold = state.isBold }
    }
}

/// The highlighter or the bold button of a note's toolbar.
struct MarkButton: View {
    @ObservedObject var marking: MarkButtons
    let kind: NoteMarkup.Kind
    let isLocked: Bool

    var body: some View {
        let isOn = kind == .highlight ? marking.isHighlighted : marking.isBold
        Button { marking.use(kind) } label: {
            Image(systemName: kind == .highlight ? "highlighter" : "bold").font(.system(size: 12.5, weight: .medium))
        }
        .buttonStyle(QuietButtonStyle(isOn: isOn))
        .disabled(isLocked)
        .help(kind == .highlight ? String(localized: "Highlight (⇧⌘H)") : String(localized: "Bold (⌘B)"))
        .accessibilityLabel(kind == .highlight ? String(localized: "Highlight") : String(localized: "Bold"))
        .accessibilityAddTraits(isOn ? .isSelected : [])
        #if DEBUG
        .background { if DebugAnchor.isWanted { DebugAnchor(name: kind == .highlight ? "highlight" : "bold") } }
        #endif
    }
}
