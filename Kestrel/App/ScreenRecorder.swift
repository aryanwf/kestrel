import ReplayKit
import UIKit

/// In-app screen recording with ReplayKit. Records Kestrel's own screen (camera, HUD and all), needs no
/// special entitlement. On stop, iOS shows its preview sheet where the clip can be trimmed and saved to Photos.
/// Call everything on the main thread.
final class ScreenRecorder: NSObject, ObservableObject, RPPreviewViewControllerDelegate, RPScreenRecorderDelegate {
    @Published private(set) var isRecording = false
    @Published private(set) var startDate: Date?
    /// Short error text for the HUD; clears itself after a few seconds.
    @Published private(set) var message: String?

    private var busy = false

    func toggle() {
        if isRecording { stop() } else { start() }
    }

    func start() {
        let recorder = RPScreenRecorder.shared()
        guard !busy, !isRecording else { return }
        guard recorder.isAvailable else {
            show("Recording unavailable")
            return
        }
        busy = true
        recorder.delegate = self
        recorder.isMicrophoneEnabled = Settings.recordMic
        recorder.startRecording { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                if let error {
                    let denied = (error as NSError).code == RPRecordingErrorCode.userDeclined.rawValue
                    self.show(denied ? "Recording declined" : "Recording failed")
                } else {
                    self.startDate = Date()
                    self.isRecording = true
                }
            }
        }
    }

    func stop() {
        guard !busy, isRecording else { return }
        busy = true
        RPScreenRecorder.shared().stopRecording { [weak self] preview, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                self.finish(preview: preview, failed: error != nil && preview == nil)
            }
        }
    }

    private func finish(preview: RPPreviewViewController?, failed: Bool) {
        isRecording = false
        startDate = nil
        if let preview {
            preview.previewControllerDelegate = self
            present(preview)
        } else if failed {
            show("Recording failed")
        }
    }

    private func show(_ text: String) {
        message = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            if self?.message == text { self?.message = nil }
        }
    }

    private func present(_ controller: UIViewController) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap { $0.windows }.first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var top = window?.rootViewController
        while let next = top?.presentedViewController { top = next }
        top?.present(controller, animated: true)
    }

    // MARK: RPPreviewViewControllerDelegate

    func previewControllerDidFinish(_ previewController: RPPreviewViewController) {
        previewController.dismiss(animated: true)
    }

    // MARK: RPScreenRecorderDelegate

    /// The system stopped the recording (for example from Control Centre).
    func screenRecorder(_ screenRecorder: RPScreenRecorder, didStopRecordingWith previewViewController: RPPreviewViewController?, error: Error?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRecording else { return }
            self.finish(preview: previewViewController, failed: error != nil && previewViewController == nil)
        }
    }
}
