import AppKit
import SwiftUI

// Building blocks for the Settings sheet, in LiteScribe's design system (LS tokens): white page,
// LS.sidebar surfaces, hairlines, quiet controls, blue accent, red only for destructive actions.

// MARK: - Layout

/// Title and one-line explanation at the top of a pane.
struct SettingsPaneHeader: View {
    let title: LocalizedStringKey
    var subtitle: LocalizedStringKey?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(LS.ink)
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(LS.mutedInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// A titled group of rows: a hairline-bordered white list, rows separated by hairlines.
struct SettingsGroup<Content: View, Trailing: View>: View {
    var title: LocalizedStringKey?
    var footer: LocalizedStringKey?
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content

    init(_ title: LocalizedStringKey? = nil, footer: LocalizedStringKey? = nil,
         @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() },
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.footer = footer
        self.trailing = trailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if title != nil || Trailing.self != EmptyView.self {
                HStack(alignment: .firstTextBaseline) {
                    if let title {
                        Text(title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(LS.mutedInk)
                            .accessibilityAddTraits(.isHeader)
                    }
                    Spacer(minLength: 8)
                    trailing()
                }
                .padding(.horizontal, 2)
            }
            VStack(spacing: 0) {
                _VariadicView.Tree(SettingsDividedLayout()) {
                    content()
                }
            }
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(LS.page))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(LS.fieldStroke))
            if let footer {
                Text(footer)
                    .font(.system(size: 11.5))
                    .foregroundStyle(LS.mutedInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
        }
    }
}

/// Puts a hairline between the rows of a group.
private struct SettingsDividedLayout: _VariadicView_MultiViewRoot {
    func body(children: _VariadicView.Children) -> some View {
        let last = children.last?.id
        ForEach(children) { child in
            child
            if child.id != last {
                Rectangle().fill(LS.hairline).frame(height: 1).padding(.leading, 14)
            }
        }
    }
}

/// A row: title and optional detail on the left, a control on the right. At least 44 pt tall.
struct SettingsRow<Accessory: View>: View {
    let title: LocalizedStringKey
    var detail: LocalizedStringKey?
    @ViewBuilder var accessory: () -> Accessory

    init(_ title: LocalizedStringKey, detail: LocalizedStringKey? = nil,
         @ViewBuilder accessory: @escaping () -> Accessory) {
        self.title = title
        self.detail = detail
        self.accessory = accessory
    }

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(LS.ink)
                if let detail {
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(LS.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            accessory()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minHeight: 44)
    }
}

/// A row with a switch.
struct SettingsToggleRow: View {
    let title: LocalizedStringKey
    var detail: LocalizedStringKey?
    @Binding var isOn: Bool

    init(_ title: LocalizedStringKey, detail: LocalizedStringKey? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        self._isOn = isOn
    }

    var body: some View {
        SettingsRow(title, detail: detail) {
            Toggle(title, isOn: $isOn)
                .toggleStyle(LSSwitchToggleStyle())
                .labelsHidden()
        }
    }
}

/// A folder path with a Show in Finder button.
struct SettingsPathRow: View {
    let title: LocalizedStringKey
    let url: URL
    var detail: LocalizedStringKey?

    var body: some View {
        SettingsRow(title, detail: detail) {
            HStack(spacing: 6) {
                Text(verbatim: url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(LS.mutedInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .frame(maxWidth: 260, alignment: .trailing)
                    .help(url.path)
                Button {
                    SettingsFinder.open(url)
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                }
                .buttonStyle(QuietButtonStyle(minSize: 26))
                .settingsFocusRing()
                .help(Text("Show in Finder"))
                .accessibilityLabel(Text("Show in Finder"))
            }
        }
    }
}

enum SettingsFinder {
    /// Selects a file or folder in a Finder window.
    static func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Opens a folder, creating it first if needed.
    static func open(_ folder: URL) {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }
}

// MARK: - Controls

/// Switch in the brand blue. macOS draws native switches in the system accent (red on Gary's
/// Mac) and ignores the AccentColor asset and `.tint`, so this one is drawn by hand.
struct LSSwitchToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        LSSwitch(configuration: configuration)
    }

    private struct LSSwitch: View {
        let configuration: ToggleStyleConfiguration
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            Button {
                configuration.isOn.toggle()
            } label: {
                ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                    Capsule(style: .continuous)
                        .fill(configuration.isOn ? LS.accent : Color.primary.opacity(0.16))
                    Circle()
                        .fill(Color.white)
                        .shadow(color: .black.opacity(0.22), radius: 1, y: 0.5)
                        .padding(2)
                }
                .frame(width: 32, height: 19)
                .opacity(isEnabled ? 1 : 0.45)
                // Movement only; with Reduce Motion the knob jumps and the color still changes.
                .animation(reduceMotion ? nil : LS.easeOut(0.16), value: configuration.isOn)
            }
            .buttonStyle(PressableStyle())
            .settingsFocusRing(cornerRadius: 10)
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) { configuration.label }
            }
        }
    }
}

/// Quiet segmented control: text segments on a faint track, the selected one on a white chip.
/// Selection changes are not animated (seen often, and triggered from the keyboard too).
struct LSSegmentedPicker<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let isSelected = option.value == selection
                Button {
                    selection = option.value
                } label: {
                    Text(verbatim: option.title)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? LS.ink : LS.mutedInk)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                        .frame(minHeight: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? LS.field : Color.clear)
                                .shadow(color: .black.opacity(isSelected ? 0.08 : 0), radius: 1, y: 0.5)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(isSelected ? LS.fieldStroke : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableStyle())
                .settingsFocusRing(cornerRadius: 6)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(LS.subtleFill))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(LS.hairline))
        .fixedSize()
    }
}

/// `LSMenu` whose items are a checkmarked choice.
struct LSChoiceMenu<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value

    private var title: String {
        options.first { $0.value == selection }?.title ?? ""
    }

    var body: some View {
        LSMenu(title: title) {
            Picker(selection: $selection) {
                ForEach(options, id: \.value) { option in
                    Text(verbatim: option.title).tag(option.value)
                }
            } label: {
                EmptyView()
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        .foregroundStyle(LS.ink)
    }
}

/// Quiet text button in red, for Delete. Red appears only on destructive actions.
struct DestructiveQuietButtonStyle: ButtonStyle {
    var minSize: CGFloat = 28
    var horizontalPadding: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        StyleBody(configuration: configuration, minSize: minSize, horizontalPadding: horizontalPadding)
    }

    private struct StyleBody: View {
        let configuration: ButtonStyleConfiguration
        let minSize: CGFloat
        let horizontalPadding: CGFloat
        @State private var isHovering = false
        @Environment(\.isEnabled) private var isEnabled

        private var red: Color { Color(nsColor: .systemRed) }

        var body: some View {
            configuration.label
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(isEnabled ? red : Color.primary.opacity(0.25))
                .padding(.horizontal, horizontalPadding)
                .frame(minWidth: minSize, minHeight: minSize)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(configuration.isPressed ? red.opacity(0.16) : (isHovering && isEnabled ? red.opacity(0.09) : .clear))
                )
                .contentShape(Rectangle())
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .animation(LS.press, value: configuration.isPressed)
                .animation(LS.hover, value: isHovering)
                .onHover { isHovering = $0 }
        }
    }
}

/// Small capsule label, e.g. "In use".
struct SettingsBadge: View {
    let title: LocalizedStringKey
    var systemImage: String?
    var tint: Color = LS.accent

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage {
                Image(systemName: systemImage).font(.system(size: 9, weight: .bold))
            }
            Text(title)
        }
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(tint)
        .padding(.horizontal, 7)
        .frame(height: 18)
        .background(Capsule().fill(tint.opacity(0.12)))
        .fixedSize()
    }
}

/// Thin progress bar with the percentage on the right.
struct SettingsProgressBar: View {
    let progress: Double

    var body: some View {
        HStack(spacing: 10) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(LS.accent)
                        .frame(width: max(4, proxy.size.width * min(max(progress, 0), 1)))
                }
            }
            .frame(height: 4)
            Text(progress.formatted(.percent.precision(.fractionLength(0))))
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(LS.mutedInk)
                .frame(minWidth: 32, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Downloading"))
        .accessibilityValue(Text(progress.formatted(.percent.precision(.fractionLength(0)))))
    }
}

/// Inline message with an icon, for notices inside a pane.
struct SettingsNotice: View {
    enum Kind { case info, warning, success }
    let kind: Kind
    let title: String
    var message: String?

    private var icon: (String, Color) {
        switch kind {
        case .info: return ("info.circle.fill", LS.accent)
        case .warning: return ("exclamationmark.triangle.fill", Color(nsColor: .systemOrange))
        case .success: return ("checkmark.circle.fill", Color(nsColor: .systemGreen))
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon.0)
                .foregroundStyle(icon.1)
                .font(.system(size: 12))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(LS.ink)
                if let message {
                    Text(verbatim: message)
                        .font(.system(size: 12))
                        .foregroundStyle(LS.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(icon.1.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(icon.1.opacity(0.18)))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Focus ring

extension View {
    /// Keyboard focus ring that follows a rounded control (the system ring is a plain rectangle
    /// around custom-styled buttons).
    func settingsFocusRing(cornerRadius: CGFloat = 7.5) -> some View {
        modifier(SettingsFocusRing(cornerRadius: cornerRadius))
    }
}

private struct SettingsFocusRing: ViewModifier {
    let cornerRadius: CGFloat
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .focusEffectDisabled()
            .focused($isFocused)
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(LS.accent.opacity(0.6), lineWidth: 2.5)
                    .padding(-2)
                    .opacity(isFocused ? 1 : 0)
                    .allowsHitTesting(false)
            }
    }
}
