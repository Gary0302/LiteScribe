import SwiftUI

/// In-app dialogs in the design system, instead of system alerts (whose
/// buttons follow the system accent and look out of place).
@MainActor
final class DialogCenter: ObservableObject {
    static let shared = DialogCenter()

    struct Dialog: Identifiable {
        let id = UUID()
        var title: String
        var message: String?
        var confirmTitle: String
        var isDestructive = false
        /// nil shows a single button (information).
        var cancelTitle: String? = String(localized: "Cancel")
        var onConfirm: () -> Void = {}
        var onCancel: () -> Void = {}
    }

    @Published private(set) var current: Dialog?

    func present(_ dialog: Dialog) { current = dialog }

    func inform(_ title: String, message: String?) {
        present(Dialog(title: title, message: message, confirmTitle: String(localized: "OK"), cancelTitle: nil))
    }

    #if DEBUG
    func debugFinish(confirmed: Bool) { finish(confirmed: confirmed) }
    #endif

    fileprivate func finish(confirmed: Bool) {
        guard let dialog = current else { return }
        current = nil
        confirmed ? dialog.onConfirm() : dialog.onCancel()
    }
}

/// Place once over the window content (like `ToastHost`).
struct DialogHost: View {
    @ObservedObject private var center = DialogCenter.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let dialog = center.current {
                Color.black.opacity(0.14)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {}
                    .transition(.opacity)
                DialogCard(dialog: dialog) { center.finish(confirmed: $0) }
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(LS.easeOut(0.18), value: center.current?.id)
    }
}

private struct DialogCard: View {
    let dialog: DialogCenter.Dialog
    let finish: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(dialog.title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(LS.ink)
                .fixedSize(horizontal: false, vertical: true)
            if let message = dialog.message, !message.isEmpty {
                Text(message)
                    .font(.system(size: 12.5))
                    .foregroundStyle(LS.mutedInk)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            }
            HStack(spacing: 8) {
                Spacer()
                if let cancel = dialog.cancelTitle {
                    Button { finish(false) } label: { Text(cancel).fixedSize() }
                        .buttonStyle(QuietButtonStyle(minSize: 30, horizontalPadding: 12))
                        .keyboardShortcut(.cancelAction)
                }
                confirmButton
            }
            .padding(.top, 18)
        }
        .padding(20)
        .frame(width: 360)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(LS.page))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(LS.hairline))
        .shadow(color: .black.opacity(0.16), radius: 28, y: 12)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    @ViewBuilder
    private var confirmButton: some View {
        let button = Button { finish(true) } label: { Text(dialog.confirmTitle).fixedSize() }
            .buttonStyle(PillButtonStyle(tint: dialog.isDestructive ? LS.record : LS.accent))
        // A destructive action never fires from Return; information dialogs close with Return or Esc.
        if dialog.isDestructive {
            button
        } else if dialog.cancelTitle == nil {
            button.keyboardShortcut(.defaultAction)
        } else {
            button.keyboardShortcut(.defaultAction)
        }
    }
}
