import SwiftUI

/// Confirmations inside the Settings sheet, styled like `DialogCenter`'s in-app dialogs
/// (quiet Cancel, red pill for destructive actions) instead of system alerts with grey bezels.
/// `DialogHost` is drawn over the main window, which sits behind the sheet, so Settings has
/// its own host.
@MainActor
final class SettingsDialogCenter: ObservableObject {
    struct Dialog: Identifiable {
        let id = UUID()
        var title: String
        var message: String?
        var confirmTitle: String
        var isDestructive = false
        var onConfirm: () -> Void = {}
        var onCancel: () -> Void = {}
    }

    @Published private(set) var current: Dialog?

    func present(_ dialog: Dialog) { current = dialog }

    func finish(confirmed: Bool) {
        guard let dialog = current else { return }
        current = nil
        confirmed ? dialog.onConfirm() : dialog.onCancel()
    }
}

struct SettingsDialogHost: View {
    @ObservedObject var center: SettingsDialogCenter
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let dialog = center.current {
                Color.black.opacity(0.14)
                    .contentShape(Rectangle())
                    .onTapGesture {}
                    .transition(.opacity)
                SettingsDialogCard(dialog: dialog) { center.finish(confirmed: $0) }
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(LS.easeOut(0.18), value: center.current?.id)
    }
}

private struct SettingsDialogCard: View {
    let dialog: SettingsDialogCenter.Dialog
    let finish: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: dialog.title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(LS.ink)
                .fixedSize(horizontal: false, vertical: true)
            if let message = dialog.message, !message.isEmpty {
                Text(verbatim: message)
                    .font(.system(size: 12.5))
                    .foregroundStyle(LS.mutedInk)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
            }
            HStack(spacing: 8) {
                Spacer()
                Button { finish(false) } label: { Text("Cancel").fixedSize() }
                    .buttonStyle(QuietButtonStyle(minSize: 30, horizontalPadding: 12))
                    .keyboardShortcut(.cancelAction)
                    .settingsFocusRing()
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
        let button = Button { finish(true) } label: { Text(verbatim: dialog.confirmTitle).fixedSize() }
            .buttonStyle(PillButtonStyle(tint: dialog.isDestructive ? LS.record : LS.accent))
            .settingsFocusRing(cornerRadius: 15)
        // A destructive action never fires from Return.
        if dialog.isDestructive {
            button
        } else {
            button.keyboardShortcut(.defaultAction)
        }
    }
}
