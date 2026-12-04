//
//  OnboardingView.swift
//  OpenSuperWhisper
//
//  Created by user on 08.02.2025.
//

import AppKit
import AVFoundation
import SwiftUI

/// First-launch guide: welcome → microphone → speech model → how it works.
/// Every "how to use" hint lives here so the main window can stay clean.
struct OnboardingView: View {
    enum Step: Int, CaseIterable, Identifiable {
        case welcome, microphone, model, tips
        var id: Int { rawValue }
    }

    @StateObject private var viewModel = OnboardingViewModel()
    @StateObject private var permissions = PermissionsManager()
    @EnvironmentObject private var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var step: Step = Self.initialStep
    /// +1 when moving forward, -1 when going back: the entering step slides in from that side.
    @State private var direction: CGFloat = 1
    /// Microphone authorization, read off the main thread; nil until the first check finishes.
    @State private var micStatus: AVAuthorizationStatus?
    @State private var autoAdvance: Task<Void, Never>?

    /// Nothing after the microphone step is reachable until this is true.
    private var isMicGranted: Bool { micStatus == .authorized }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                stepView
                    .id(step)
                    .transition(stepTransition)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            OnboardingFooter(
                step: step,
                reduceMotion: reduceMotion,
                back: { go(to: Step(rawValue: step.rawValue - 1)) }
            ) {
                primaryButton
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(LS.ink)
        // macOS keeps the user's system accent (e.g. red) for `Color.accentColor`; the guide uses the brand blue.
        .tint(LS.accent)
        .background(LS.page.ignoresSafeArea())
        // One white surface up to the traffic lights, like the main window (no grey title bar).
        .toolbarBackground(.hidden, for: .windowToolbar)
        .navigationTitle("")
        .task { await refreshMicrophone() }
        // PermissionsManager republishes after the system prompt and every second while the
        // window is key, which also picks up a change made in System Settings.
        .onReceive(permissions.$isMicrophonePermissionGranted.dropFirst()) { granted in
            guard !(granted && isMicGranted) else { return }
            Task { await refreshMicrophone() }
        }
        .onDisappear { autoAdvance?.cancel() }
    }

    // MARK: Steps

    @ViewBuilder
    private var stepView: some View {
        switch step {
        case .welcome:
            WelcomeStep()
        case .microphone:
            MicrophoneStep(status: micStatus, permissions: permissions)
        case .model:
            ModelStep(viewModel: viewModel)
        case .tips:
            TipsStep(viewModel: viewModel, showModels: { go(to: .model) })
        }
    }

    /// Only the entering step moves (10 pt); the leaving one just fades.
    /// No animation is attached here, so a keyboard-triggered change stays instant.
    private var stepTransition: AnyTransition {
        let insertion: AnyTransition = reduceMotion
            ? .opacity
            : .opacity.combined(with: .offset(x: 10 * direction))
        return .asymmetric(insertion: insertion, removal: .opacity)
    }

    @ViewBuilder
    private var primaryButton: some View {
        switch step {
        case .welcome:
            Button("Get Started") { go(to: .microphone) }
                .buttonStyle(PillButtonStyle(tint: LS.accentFill))
                .keyboardShortcut(.defaultAction)
        case .microphone:
            // Recording is the point of the app: the guide waits for microphone access.
            Button("Continue") { go(to: .model) }
                .buttonStyle(PillButtonStyle(tint: LS.accentFill))
                .keyboardShortcut(.defaultAction)
                .disabled(!isMicGranted)
                .help(isMicGranted ? "" : String(localized: "Allow the microphone to continue"))
        case .model:
            // A running download keeps going on the next step; finishing waits for it.
            Button("Continue") {
                if let model = viewModel.selectedModel, model.isDownloaded, !viewModel.isDownloading {
                    viewModel.selectModel(model)
                }
                go(to: .tips)
            }
            .buttonStyle(PillButtonStyle(tint: LS.accentFill))
            .keyboardShortcut(.defaultAction)
            .disabled(!viewModel.canContinue && !viewModel.isDownloading)
            .help(viewModel.canContinue || viewModel.isDownloading ? "" : String(localized: "Download a speech model to continue"))
        case .tips:
            Button("Start Using LiteScribe") { finish() }
                .buttonStyle(PillButtonStyle(tint: LS.accentFill))
                .keyboardShortcut(.defaultAction)
                .disabled(!viewModel.canFinish || !isMicGranted)
        }
    }

    // MARK: Navigation

    private func go(to newStep: Step?, animated: Bool? = nil) {
        guard let newStep, newStep != step else { return }
        // Every way forward passes this gate (buttons, Return, the DEBUG start step).
        if newStep.rawValue > Step.microphone.rawValue && !isMicGranted { return }
        autoAdvance?.cancel()
        direction = newStep.rawValue > step.rawValue ? 1 : -1
        // Return moves instantly; clicks get the short transition.
        if animated ?? (NSApp.currentEvent?.type != .keyDown) {
            withAnimation(LS.easeOut(0.25)) { step = newStep }
        } else {
            step = newStep
        }
    }

    /// `authorizationStatus` is a synchronous round-trip to tccd: keep it off the main thread.
    private func refreshMicrophone() async {
        let status = await Task.detached(priority: .userInitiated) {
            AVCaptureDevice.authorizationStatus(for: .audio)
        }.value
        guard status != micStatus else { return }
        let isFirstCheck = micStatus == nil
        let wasGranted = isMicGranted
        micStatus = status

        if status != .authorized, step.rawValue > Step.microphone.rawValue {
            // Started past this step, or access was turned off meanwhile: go back to it.
            autoAdvance?.cancel()
            direction = -1
            if isFirstCheck {
                step = .microphone
            } else {
                withAnimation(LS.easeOut(0.25)) { step = .microphone }
            }
        } else if status == .authorized, !wasGranted, !isFirstCheck, step == .microphone {
            // Just allowed: let the check mark land, then move on.
            autoAdvance?.cancel()
            autoAdvance = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard !Task.isCancelled, step == .microphone, isMicGranted else { return }
                go(to: .model, animated: true)
            }
        }
    }

    private func finish() {
        guard viewModel.canFinish, isMicGranted else { return }
        viewModel.finish()
        appState.hasCompletedOnboarding = true
    }


    private static var initialStep: Step {
        #if DEBUG
        // e.g. `--args -onboardingStep 2` opens the guide on the speech model step
        // (it still returns to the microphone step until access is granted).
        if let step = Step(rawValue: UserDefaults.standard.integer(forKey: "onboardingStep")) {
            return step
        }
        #endif
        return .welcome
    }
}

// MARK: - Footer

/// Back on the left, step dots in the middle, the main action on the right.
/// It stays put while the steps change above it.
private struct OnboardingFooter<Primary: View>: View {
    let step: OnboardingView.Step
    let reduceMotion: Bool
    let back: () -> Void
    @ViewBuilder let primary: Primary

    var body: some View {
        ZStack {
            StepDots(current: step, reduceMotion: reduceMotion)

            HStack(spacing: 0) {
                Button(action: back) {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Back")
                    }
                }
                .buttonStyle(QuietButtonStyle(minSize: 30, horizontalPadding: 10))
                .focusRing(.rounded)
                .opacity(step == .welcome ? 0 : 1)
                .disabled(step == .welcome)
                .accessibilityHidden(step == .welcome)

                Spacer(minLength: 16)

                primary
                    .focusRing(.capsule)
            }
        }
        .frame(maxWidth: OnboardingMetrics.columnWidth)
        .padding(.horizontal, OnboardingMetrics.sideMargin)
        .padding(.top, 12)
        .padding(.bottom, 28)
        .frame(maxWidth: .infinity)
    }
}

private struct StepDots: View {
    let current: OnboardingView.Step
    let reduceMotion: Bool

    var body: some View {
        HStack(spacing: 6) {
            ForEach(OnboardingView.Step.allCases) { step in
                let isCurrent = step == current
                Capsule()
                    .fill(isCurrent ? LS.mutedInk : Color.primary.opacity(0.14))
                    .frame(width: isCurrent && !reduceMotion ? 16 : 6, height: 6)
            }
        }
        .accessibilityElement()
        .accessibilityLabel(Text("Step \(current.rawValue + 1) of \(OnboardingView.Step.allCases.count)"))
    }
}

enum OnboardingMetrics {
    /// The guide is a centered column; it narrows with the window.
    static let columnWidth: CGFloat = 520
    static let sideMargin: CGFloat = 32
}

#Preview {
    OnboardingView()
        .environmentObject(AppState())
        .frame(width: 1080, height: 720)
}
