//
//  OnboardingSteps.swift
//  OpenSuperWhisper
//

import AppKit
import AVFoundation
import KeyboardShortcuts
import SwiftUI

// MARK: - Page scaffold

/// A centered column on the white page. Short content sits in the middle of the
/// window; taller content (e.g. the open model list in a small window) scrolls.
private struct OnboardingPage<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        GeometryReader { proxy in
            ScrollView(.vertical) {
                content
                    .frame(maxWidth: OnboardingMetrics.columnWidth)
                    .padding(.horizontal, OnboardingMetrics.sideMargin)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
            // The column is centered against the footer, so a legacy scroller must not
            // take width from it; soft edges show that more content is there instead.
            .scrollIndicators(.never)
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: 16)
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 24)
                }
            }
        }
    }
}

/// Symbol tile, title and one supporting sentence.
private struct StepHeader: View {
    let symbol: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: symbol)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(LS.mutedInk)
                .frame(width: 52, height: 52)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(LS.subtleFill))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(LS.hairline))
                .accessibilityHidden(true)

            StepTitle(title)
                .padding(.top, 20)

            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(LS.mutedInk)
                .multilineTextAlignment(.center)
                .lineSpacing(2)
                .frame(maxWidth: 440)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
        }
    }
}

private struct StepTitle: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 22, weight: .semibold))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - 1. Welcome

struct WelcomeStep: View {
    var body: some View {
        OnboardingPage {
            VStack(spacing: 0) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 96, height: 96)
                    .accessibilityHidden(true)

                Text(verbatim: "LiteScribe")
                    .font(LS.pageTitle)
                    .padding(.top, 14)
                    .accessibilityAddTraits(.isHeader)

                VStack(spacing: 3) {
                    Text("Record lectures and voice notes.")
                    Text("They're transcribed right on this Mac.")
                }
                .font(.system(size: 14))
                .foregroundStyle(LS.mutedInk)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)

                HStack(spacing: 5) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Nothing leaves your computer")
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(LS.mutedInk)
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(Capsule().fill(LS.subtleFill))
                .padding(.top, 18)
            }
        }
    }
}

// MARK: - 2. Microphone

struct MicrophoneStep: View {
    /// nil until the first check finishes, so no state flashes.
    let status: AVAuthorizationStatus?
    @ObservedObject var permissions: PermissionsManager

    var body: some View {
        OnboardingPage {
            VStack(spacing: 0) {
                StepHeader(
                    symbol: "mic",
                    title: "Allow the microphone",
                    subtitle: "LiteScribe needs your microphone to record. Audio stays on this Mac."
                )

                ZStack {
                    statusView
                        .id(status)
                        .transition(.opacity)
                }
                .frame(minHeight: 60)
                .padding(.top, 24)
                .animation(LS.easeOut(0.2), value: status)
            }
        }
    }

    @ViewBuilder
    private var statusView: some View {
        switch status {
        case .none:
            Color.clear.frame(height: 1)
        case .authorized?:
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color(nsColor: .systemGreen))
                Text("Microphone is on")
            }
            .font(.system(size: 13, weight: .medium))
            .frame(height: 30)
        case .notDetermined?:
            Button {
                permissions.requestMicrophonePermissionOrOpenSystemPreferences()
            } label: {
                Text("Allow Microphone")
            }
            .buttonStyle(PillButtonStyle(tint: LS.accentFill))
            .focusRing(.capsule)
        default:
            VStack(spacing: 10) {
                VStack(spacing: 2) {
                    Text("Microphone access is off.")
                    Text("Turn on LiteScribe in System Settings, then come back here.")
                }
                .font(.system(size: 12))
                .foregroundStyle(LS.mutedInk)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                Button {
                    permissions.openSystemPreferences(for: .microphone)
                } label: {
                    Text("Open System Settings")
                }
                .buttonStyle(PillButtonStyle(tint: LS.accentFill))
                .focusRing(.capsule)
            }
        }
    }
}

// MARK: - 3. Speech model

struct ModelStep: View {
    @ObservedObject var viewModel: OnboardingViewModel
    @State private var showsOtherModels = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        OnboardingPage {
            VStack(spacing: 0) {
                StepHeader(
                    symbol: "waveform",
                    title: "Download the speech model",
                    subtitle: "It turns speech into text on this Mac. You only download it once."
                )

                if let recommended = viewModel.recommendedModel {
                    ModelRow(model: recommended, viewModel: viewModel, isRecommended: true)
                        .padding(16)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(LS.page))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
                        .padding(.top, 24)
                }

                otherModels
                    .padding(.top, 10)
            }
        }
        .onAppear {
            // Open the list when the model in use is one of the others.
            if let selected = viewModel.selectedModel, selected.id != viewModel.recommendedModel?.id {
                showsOtherModels = true
            }
        }
    }

    private var otherModels: some View {
        VStack(spacing: 8) {
            Button {
                // Reduce Motion: the list and chevron change without movement.
                withAnimation(reduceMotion ? nil : LS.easeOut(0.2)) { showsOtherModels.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Text("Other models")
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(showsOtherModels ? 90 : 0))
                }
                .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(QuietButtonStyle(minSize: 26, horizontalPadding: 8))
            .focusRing(.rounded)
            .accessibilityValue(Text(showsOtherModels ? LocalizedStringKey("Expanded") : LocalizedStringKey("Collapsed")))

            if showsOtherModels {
                VStack(spacing: 0) {
                    ForEach(Array(viewModel.otherModels.enumerated()), id: \.element.id) { index, model in
                        if index > 0 {
                            Rectangle().fill(LS.hairline).frame(height: 1)
                        }
                        ModelRow(model: model, viewModel: viewModel, isRecommended: false)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                    }
                }
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(LS.page))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
                .transition(
                    reduceMotion
                        ? .opacity
                        : .asymmetric(insertion: .opacity.combined(with: .offset(y: -8)), removal: .opacity)
                )
            }
        }
    }
}

/// One model: name, what it's good at, size, and its download state on the right.
private struct ModelRow: View {
    let model: OnboardingUnifiedModel
    @ObservedObject var viewModel: OnboardingViewModel
    let isRecommended: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Phase: Equatable { case available, downloading, ready, selectable, failed }

    private var phase: Phase {
        if viewModel.isDownloading(model) { return .downloading }
        if model.isDownloaded { return viewModel.isSelected(model) ? .ready : .selectable }
        if viewModel.failure(for: model) != nil { return .failed }
        return .available
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(verbatim: model.name)
                            .font(.system(size: isRecommended ? 14 : 13, weight: .semibold))
                        if isRecommended {
                            Text("Recommended")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(LS.accent)
                                .padding(.horizontal, 6)
                                .frame(height: 17)
                                .background(Capsule().fill(LS.accent.opacity(0.12)))
                        }
                    }
                    Text(verbatim: subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(LS.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                accessory
                    .frame(minWidth: 84, alignment: .trailing)
            }

            if phase == .downloading {
                DownloadProgressBar(progress: model.downloadProgress)
                    .padding(.top, 10)
                    .transition(.opacity)
            } else if phase == .failed, let failure = viewModel.failure(for: model) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(Color(nsColor: .systemOrange))
                    Text(verbatim: failure.message)
                        .foregroundStyle(LS.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.system(size: 11.5))
                .help(failure.detail)
                .padding(.top, 8)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : LS.easeOut(0.2), value: phase)
    }

    private var subtitle: String {
        guard let size = model.sizeString else { return model.description }
        // Non-breaking spaces keep "· 574 MB" together with the last word when the line wraps.
        let nbsp = "\u{00A0}"
        return model.description + nbsp + "·" + nbsp + size.replacingOccurrences(of: " ", with: nbsp)
    }

    /// Neutral grey pill: only the recommended model gets the accent color.
    private var secondaryStyle: PillButtonStyle {
        PillButtonStyle(tint: LS.ink, isProminent: false)
    }

    @ViewBuilder
    private var accessory: some View {
        switch phase {
        case .ready:
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color(nsColor: .systemGreen))
                Text("Ready")
                    .foregroundStyle(LS.mutedInk)
            }
            .font(.system(size: 12, weight: .medium))
            .frame(height: 30)
        case .selectable:
            Button("Use") { viewModel.selectModel(model) }
                .buttonStyle(secondaryStyle)
                .focusRing(.capsule)
                .disabled(viewModel.isDownloading)
        case .downloading:
            Button("Cancel") { viewModel.cancelDownload() }
                .buttonStyle(QuietButtonStyle(minSize: 30, horizontalPadding: 10))
                .focusRing(.rounded)
        case .failed:
            Button("Try Again") { viewModel.startDownload(model) }
                .buttonStyle(isRecommended ? PillButtonStyle(tint: LS.accentFill) : secondaryStyle)
                .focusRing(.capsule)
                .disabled(viewModel.isDownloading)
        case .available:
            Button("Download") { viewModel.startDownload(model) }
                .buttonStyle(isRecommended ? PillButtonStyle(tint: LS.accentFill) : secondaryStyle)
                .focusRing(.capsule)
                .disabled(viewModel.isDownloading)
        }
    }
}

/// Thin bar with the percentage on the right.
private struct DownloadProgressBar: View {
    let progress: Double

    var body: some View {
        HStack(spacing: 10) {
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(LS.accent)
                        .frame(width: max(4, proxy.size.width * min(max(progress, 0), 1)))
                        .animation(LS.easeOut(0.2), value: progress)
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

// MARK: - 4. How it works

struct TipsStep: View {
    @ObservedObject var viewModel: OnboardingViewModel
    let showModels: () -> Void

    var body: some View {
        OnboardingPage {
            VStack(spacing: 0) {
                StepTitle("How it works")

                VStack(alignment: .leading, spacing: 16) {
                    TipRow {
                        RecordGlyph(kind: .record, size: 26)
                    } text: {
                        Text("Record — notes appear on the left and transcribe in the background")
                    }
                    TipRow {
                        KeyCaps(keys: shortcutKeys)
                    } text: {
                        Text("Mini recorder from any app — press again to record")
                    }
                    TipRow {
                        Image(systemName: "arrow.down.doc")
                            .font(.system(size: 19, weight: .regular))
                            .foregroundStyle(LS.mutedInk)
                    } text: {
                        Text("Drop audio or text files into the window to import")
                    }
                }
                .frame(maxWidth: 500, alignment: .leading)
                .padding(.top, 24)

                shortcutChoice
                    .padding(.top, 28)

                modelStatus
                    .padding(.top, 20)
            }
        }
    }

    // MARK: Shortcut

    private var keyCombination: String {
        KeyboardShortcuts.getShortcut(for: .toggleRecord)?.description ?? "⌥`"
    }

    private var shortcutKeys: [String] {
        let mouseButton = MouseButton(rawValue: AppPreferences.shared.mouseButtonHotkey) ?? .none
        if mouseButton != .none { return [mouseButton.shortSymbol] }
        switch viewModel.selectedShortcut {
        case .rightOption:
            return [String(localized: "Right ⌥")]
        case .keyCombination:
            return KeyCaps.split(keyCombination)
        }
    }

    /// Optional: the default needs no extra permission; right ⌥ alone needs Input Monitoring.
    private var shortcutChoice: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Text("Shortcut")
                    .font(.system(size: 12))
                    .foregroundStyle(LS.mutedInk)
                Picker(selection: $viewModel.selectedShortcut) {
                    Text(verbatim: KeyCaps.split(keyCombination).joined(separator: " "))
                        .tag(OnboardingShortcutOption.keyCombination)
                    Text("Right ⌥").tag(OnboardingShortcutOption.rightOption)
                } label: {
                    Text("Shortcut")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }

            Group {
                if viewModel.selectedShortcut == .rightOption {
                    Text("Right ⌥ needs Input Monitoring permission. Only modifier keys are read.")
                } else {
                    Text("You can change it anytime in Settings.")
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(LS.mutedInk)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Model status

    /// Only shown when the speech model isn't ready yet (still downloading or failed).
    @ViewBuilder
    private var modelStatus: some View {
        if viewModel.isDownloading {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Downloading the speech model… \(viewModel.downloadProgress.formatted(.percent.precision(.fractionLength(0))))")
                    .monospacedDigit()
            }
            .font(.system(size: 12))
            .foregroundStyle(LS.mutedInk)
            .frame(height: 24)
        } else if !viewModel.canContinue {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundStyle(Color(nsColor: .systemOrange))
                Text("The speech model isn't ready yet.")
                    .foregroundStyle(LS.mutedInk)
                Button("Download", action: showModels)
                    .buttonStyle(QuietButtonStyle(minSize: 24, horizontalPadding: 6))
                    .focusRing(.rounded)
            }
            .font(.system(size: 12))
            .frame(height: 24)
        }
    }
}

/// Icon in a fixed slot, then one line of text, so every line starts at the same x.
private struct TipRow<Icon: View, Content: View>: View {
    @ViewBuilder let icon: Icon
    @ViewBuilder let text: Content

    var body: some View {
        HStack(spacing: 14) {
            icon
                .frame(width: 56, height: 30)
                .accessibilityHidden(true)
            text
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A shortcut as separate key caps, e.g. [⌥] [`].
private struct KeyCaps: View {
    let keys: [String]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                Text(verbatim: key)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(LS.mutedInk)
                    .padding(.horizontal, 6)
                    .frame(minWidth: 24, minHeight: 24)
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(LS.subtleFill))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
            }
        }
    }

    /// "⌃⌥`" → ["⌃", "⌥", "`"]: one cap per modifier, the rest as one key.
    static func split(_ shortcut: String) -> [String] {
        let modifiers: Set<Character> = ["⌃", "⌥", "⇧", "⌘"]
        var caps: [String] = []
        var rest = Substring(shortcut)
        while let first = rest.first, modifiers.contains(first) {
            caps.append(String(first))
            rest = rest.dropFirst()
        }
        if !rest.isEmpty { caps.append(String(rest)) }
        return caps
    }
}

enum OnboardingFocusShape { case rounded, capsule }

extension View {
    /// Keyboard-navigation focus ring in the brand blue that follows the button's own shape:
    /// rounded for `QuietButtonStyle`, a capsule for `PillButtonStyle`. (The system ring would be
    /// a plain rectangle around quiet buttons and uses the user's system accent color.)
    func focusRing(_ shape: OnboardingFocusShape) -> some View {
        modifier(OnboardingFocusRing(shape: shape))
    }
}

private struct OnboardingFocusRing: ViewModifier {
    let shape: OnboardingFocusShape
    @FocusState private var isFocused: Bool

    func body(content: Content) -> some View {
        content
            .focusEffectDisabled()
            .focused($isFocused)
            .overlay {
                ring
                    .padding(-1.5)
                    .opacity(isFocused ? 1 : 0)
                    .allowsHitTesting(false)
            }
    }

    @ViewBuilder
    private var ring: some View {
        switch shape {
        case .rounded:
            RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                .stroke(LS.accent.opacity(0.5), lineWidth: 3)
        case .capsule:
            Capsule(style: .continuous)
                .stroke(LS.accent.opacity(0.5), lineWidth: 3)
        }
    }
}
