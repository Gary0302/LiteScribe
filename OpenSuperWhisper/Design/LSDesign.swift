import AppKit
import SwiftUI

/// LiteScribe's small design system.
///
/// Motion follows Emil Kowalski's design-engineering rules:
/// - strong custom ease-out for anything entering, ease-in-out for movement on screen, never ease-in;
/// - UI animations stay under 300 ms (toasts are the exception, 400 ms `ease` like Sonner);
/// - pressable things scale to 0.97 for 160 ms;
/// - nothing animates when it is triggered from the keyboard or seen dozens of times a day
///   (list hover, selection, shortcuts);
/// - Reduce Motion keeps opacity changes and drops movement.
enum LS {
    // MARK: Colors (light appearance by default, every color also works in dark)

    /// The note page: white in light mode, like Notion.
    static let page = Color(nsColor: .textBackgroundColor)
    static let hairline = Color.primary.opacity(0.08)
    static let subtleFill = Color.primary.opacity(0.04)
    static let hoverFill = Color.primary.opacity(0.06)
    static let pressedFill = Color.primary.opacity(0.10)
    static let record = Color(nsColor: .systemRed)
    static let tertiaryText = Color.primary.opacity(0.38)

    // Design system (ui-ux-pro-max, "LiteScribe"): primary #3B82F6, surface #F8FAFC,
    // text #1E293B; hover feedback 50-100 ms; contrast >= 4.5:1.

    /// Brand accent. Explicit, not `Color.accentColor`: macOS only honours an
    /// app's AccentColor while the system accent is "Multicolor", so with a red
    /// system accent every control turned red. Roots apply `.tint(LS.accent)`.
    /// Light mode uses blue-600 so accent text passes 4.5:1 on white and on the sidebar.
    static let accent = dynamic(light: 0x2563EB, dark: 0x60A5FA)
    /// Fill behind white text (pills): 5.2:1 in both appearances.
    static let accentFill = dynamic(light: 0x2563EB, dark: 0x2563EB)
    /// The note list: one flat, opaque surface from the top of the window to the bottom.
    static let sidebar = dynamic(light: 0xF8FAFC, dark: 0x1C1D1F)
    /// Body text on the page.
    static let ink = dynamic(light: 0x1E293B, dark: 0xE5E7EB)
    /// Secondary text that still passes 4.5:1 on both surfaces.
    static let mutedInk = dynamic(light: 0x5B6472, dark: 0x9CA3AF)
    /// Selected row: neutral, so red keeps meaning "record" and "delete".
    static let selectedFill = Color.primary.opacity(0.075)
    /// Text inputs: white field with a hairline on the sidebar surface.
    static let field = dynamic(light: 0xFFFFFF, dark: 0x2A2B2E)
    static let fieldStroke = Color.primary.opacity(0.10)
    /// Readable line length for the page (Notion uses ~708 pt); full screen centers it.
    static let pageMaxWidth: CGFloat = 760
    /// Hover feedback, per the design system: 80 ms.
    static let hover = Animation.easeOut(duration: 0.08)

    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                           green: CGFloat((hex >> 8) & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }

    // MARK: Type

    static let pageTitle = Font.system(size: 28, weight: .bold)
    static let rowTitle = Font.system(size: 13, weight: .semibold)
    static let rowDetail = Font.system(size: 11.5)
    static let sectionHeader = Font.system(size: 11, weight: .semibold)
    static let timer = Font.system(size: 15, weight: .semibold, design: .rounded).monospacedDigit()

    // MARK: Motion

    static func easeOut(_ duration: Double = 0.2) -> Animation {
        .timingCurve(0.23, 1, 0.32, 1, duration: duration)
    }

    static func easeInOut(_ duration: Double = 0.25) -> Animation {
        .timingCurve(0.77, 0, 0.175, 1, duration: duration)
    }

    static let press = easeOut(0.16)
    /// Sonner's toast timing: CSS `ease`, 400 ms in.
    static let toastIn = Animation.timingCurve(0.25, 0.1, 0.25, 1, duration: 0.4)
    /// Exits are faster than entrances.
    static let toastOut = easeOut(0.2)
}

// MARK: - Button styles

/// Any pressable surface: scales to 0.97 while pressed.
struct PressableStyle: ButtonStyle {
    var scale: CGFloat = 0.97

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(LS.press, value: configuration.isPressed)
    }
}

/// Quiet icon or text button with a hover fill. The hover fill is not animated:
/// it is seen dozens of times a day.
struct QuietButtonStyle: ButtonStyle {
    var minSize: CGFloat = 28
    var horizontalPadding: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        QuietButtonBody(configuration: configuration, minSize: minSize, horizontalPadding: horizontalPadding)
    }

    private struct QuietButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let minSize: CGFloat
        let horizontalPadding: CGFloat
        @State private var isHovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isEnabled ? Color.primary.opacity(0.72) : Color.primary.opacity(0.25))
                .padding(.horizontal, horizontalPadding)
                .frame(minWidth: minSize, minHeight: minSize)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(configuration.isPressed ? LS.pressedFill : (isHovering && isEnabled ? LS.hoverFill : .clear))
                )
                .contentShape(Rectangle())
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .animation(LS.press, value: configuration.isPressed)
                .animation(LS.hover, value: isHovering)
                .onHover { isHovering = $0 }
        }
    }
}

/// Capsule button for the one main action on a surface.
struct PillButtonStyle: ButtonStyle {
    var tint: Color = LS.accentFill
    var isProminent = true

    func makeBody(configuration: Configuration) -> some View {
        PillBody(configuration: configuration, tint: tint, isProminent: isProminent)
    }

    private struct PillBody: View {
        let configuration: ButtonStyleConfiguration
        let tint: Color
        let isProminent: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isProminent ? Color.white : tint)
                .padding(.horizontal, 14)
                .frame(minHeight: 30)
                .background(
                    Capsule(style: .continuous)
                        .fill(isProminent ? tint : tint.opacity(0.12))
                        .brightness(configuration.isPressed ? -0.06 : 0)
                )
                .opacity(isEnabled ? 1 : 0.4)
                .contentShape(Capsule())
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .animation(LS.press, value: configuration.isPressed)
        }
    }
}

// MARK: - Record buttons

/// Red record button: a red dot in a ring (start) or a rounded square (stop).
struct RecordGlyph: View {
    enum Kind { case record, stop }
    let kind: Kind
    var size: CGFloat = 44

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(Color.primary.opacity(0.14), lineWidth: max(2, size * 0.06))
            switch kind {
            case .record:
                Circle()
                    .fill(LS.record)
                    .padding(size * 0.16)
            case .stop:
                RoundedRectangle(cornerRadius: size * 0.08, style: .continuous)
                    .fill(LS.record)
                    .frame(width: size * 0.36, height: size * 0.36)
            }
        }
        .frame(width: size, height: size)
        .contentShape(Circle())
    }
}

/// Small round secondary control (pause, resume) next to the record button.
struct RoundControl: View {
    let systemImage: String
    var size: CGFloat = 32

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.38, weight: .semibold))
            .foregroundStyle(Color.primary.opacity(0.75))
            .frame(width: size, height: size)
            .background(Circle().fill(LS.subtleFill))
            .overlay(Circle().strokeBorder(LS.hairline))
            .contentShape(Circle())
    }
}

/// Live input level as a row of bars, newest on the right.
struct LevelMeter: View {
    let levels: [Float]
    var barWidth: CGFloat = 2.5
    var spacing: CGFloat = 2
    var height: CGFloat = 18
    var tint: Color = LS.record

    var body: some View {
        HStack(alignment: .center, spacing: spacing) {
            ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
                Capsule()
                    .fill(tint.opacity(0.85))
                    .frame(width: barWidth, height: max(barWidth, CGFloat(level) * height))
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

/// Keyboard shortcut rendered as key caps, e.g. ⌥ `.
struct KeyHint: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(LS.subtleFill))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(LS.hairline))
    }
}

// MARK: - Toasts (Sonner-style)

@MainActor
final class ToastCenter: ObservableObject {
    struct Toast: Identifiable, Equatable {
        let id = UUID()
        let message: String
        let actionTitle: String?
        let action: (() -> Void)?

        static func == (lhs: Toast, rhs: Toast) -> Bool { lhs.id == rhs.id }
    }

    static let shared = ToastCenter()
    @Published private(set) var current: Toast?
    private var dismissTask: Task<Void, Never>?

    func show(_ message: String, actionTitle: String? = nil, duration: TimeInterval = 5, action: (() -> Void)? = nil) {
        let toast = Toast(message: message, actionTitle: actionTitle, action: action)
        current = toast
        dismissTask?.cancel()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.dismiss(toast.id)
        }
    }

    #if DEBUG
    func debugPerformAction() {
        guard let toast = current else { return }
        toast.action?()
        dismiss(toast.id)
    }
    #endif

    func dismiss(_ id: UUID? = nil) {
        guard id == nil || current?.id == id else { return }
        current = nil
    }
}

struct ToastHost: View {
    @ObservedObject var center: ToastCenter = .shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottom) {
            if let toast = center.current {
                HStack(spacing: 12) {
                    Text(toast.message)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                    if let title = toast.actionTitle, let action = toast.action {
                        Button {
                            action()
                            center.dismiss(toast.id)
                        } label: {
                            Text(title).font(.system(size: 13, weight: .semibold))
                        }
                        .buttonStyle(QuietButtonStyle(minSize: 24, horizontalPadding: 8))
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, toast.actionTitle == nil ? 16 : 8)
                .frame(minHeight: 40)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(LS.page)
                        .shadow(color: .black.opacity(0.12), radius: 16, y: 6)
                )
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(LS.hairline))
                .padding(.bottom, 20)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .asymmetric(
                            insertion: .offset(y: 24).combined(with: .opacity),
                            removal: .opacity.combined(with: .scale(scale: 0.97))
                        )
                )
                .id(toast.id)
                .accessibilityElement(children: .combine)
            }
        }
        .animation(center.current == nil ? LS.toastOut : LS.toastIn, value: center.current)
        // Empty space around the toast is not hit-testable, so the window stays clickable.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}


// MARK: - Inputs and menus (replace stock bezels and pop-up buttons)

/// Text input surface: white, 7 pt corners, hairline; an accent ring while focused.
struct LSFieldBackground: ViewModifier {
    var isFocused: Bool
    var height: CGFloat = 28

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 8)
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(LS.field))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(isFocused ? LS.accent.opacity(0.55) : LS.fieldStroke, lineWidth: isFocused ? 1.5 : 1)
            )
    }
}

extension View {
    func lsField(focused: Bool, height: CGFloat = 28) -> some View {
        modifier(LSFieldBackground(isFocused: focused, height: height))
    }
}

/// Label for a `Menu` that should look like quiet text with a small chevron, not a
/// pop-up button. Use with `.menuStyle(.button)`, `.buttonStyle(QuietButtonStyle(...))`
/// and `.menuIndicator(.hidden)` (see `LSMenu`).
struct LSMenuLabel: View {
    let title: String
    var systemImage: String?

    var body: some View {
        HStack(spacing: 5) {
            if let systemImage {
                Image(systemName: systemImage).font(.system(size: 11, weight: .medium))
            }
            Text(title).lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .bold))
                .opacity(0.55)
        }
        .fixedSize()
    }
}

/// A quiet dropdown: `LSMenu(title: "English") { Button(...) ... }`.
struct LSMenu<Content: View>: View {
    let title: String
    var systemImage: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        Menu {
            content()
        } label: {
            LSMenuLabel(title: title, systemImage: systemImage)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(QuietButtonStyle(minSize: 26, horizontalPadding: 8))
        .fixedSize()
    }
}
