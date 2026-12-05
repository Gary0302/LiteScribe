import AVFoundation
import Foundation

/// Microphone permission for the Record button. Asking macOS is a synchronous
/// round-trip to another process (tccd) that can take tens of milliseconds, so
/// once access is known to be granted the answer is remembered; it is re-read
/// off the main thread when the app comes to the front. The recorder checks
/// again on its own queue before it captures, so a stale "granted" cannot record.
final class MicrophoneAccess: @unchecked Sendable {
    static let shared = MicrophoneAccess()

    private let lock = NSLock()
    private var isKnownGranted = false
    private let queue = DispatchQueue(label: "com.gary.LiteScribe.microphone-access", qos: .utility)

    /// Free once access is known to be granted; otherwise asks macOS.
    var status: AVAuthorizationStatus {
        lock.lock()
        let granted = isKnownGranted
        lock.unlock()
        if granted { return .authorized }
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .authorized { remember(true) }
        return status
    }

    /// Re-reads the permission in the background (launch, app activation).
    func refresh() {
        queue.async {
            self.remember(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
        }
    }

    private func remember(_ granted: Bool) {
        lock.lock()
        isKnownGranted = granted
        lock.unlock()
    }
}
