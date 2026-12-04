import SwiftUI

/// One line under the record button that always says what the app is doing:
/// the elapsed time of a (possibly 90-minute) recording, then the progress of
/// its transcription. The height is fixed so the layout never jumps.
struct RecordingStatusLine: View {
    let state: RecordingState
    let duration: TimeInterval
    let isBlinking: Bool
    @ObservedObject var transcription: TranscriptionService

    var body: some View {
        Group {
            switch state {
            case .recording:
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 8, height: 8)
                        .opacity(isBlinking ? 0.35 : 1)
                        .animation(.easeInOut(duration: 0.6), value: isBlinking)
                    Text(Self.clock(duration))
                        .font(.system(.callout, design: .rounded).monospacedDigit().weight(.semibold))
                        .foregroundColor(.primary)
                        .contentTransition(.numericText())
                    Text("· Click to stop and transcribe")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Recording, \(Self.clock(duration)) elapsed")
            case .connecting:
                label("Connecting to microphone…")
            case .decoding:
                HStack(spacing: 8) {
                    ProgressView(value: Double(min(max(transcription.progress, 0), 1)))
                        .progressViewStyle(.linear)
                        .frame(width: 120)
                    Text("Transcribing \(Int(transcription.progress * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.secondary)
                        .contentTransition(.numericText())
                }
                .accessibilityElement(children: .combine)
            case .busy:
                label("Busy…")
            case .noMicrophone:
                label("No microphone available")
            case .idle:
                label(transcription.isLoading ? "Loading speech model…" : "Click to record")
            }
        }
        .frame(height: 20)
        .padding(.bottom, 8)
        .animation(.easeInOut(duration: 0.2), value: state)
    }

    private func label(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.caption)
            .foregroundColor(.secondary)
    }

    /// 0:42, 12:05, 1:32:10 — always with seconds so the timer visibly ticks.
    static func clock(_ duration: TimeInterval) -> String {
        let total = max(0, Int(duration))
        let hours = total / 3600, minutes = (total % 3600) / 60, seconds = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%d:%02d", minutes, seconds)
    }
}
