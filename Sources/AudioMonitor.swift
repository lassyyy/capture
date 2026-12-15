import AVFoundation

/// Plays a capture device's audio straight to an output device.
///
/// AVCaptureAudioPreviewOutput is the system's own monitoring path (the one QuickTime uses):
/// Core Audio moves samples from input to output with a small fixed buffer and no extra
/// processing in this process. It runs in its own session, so audio trouble never stops video.
final class AudioMonitor {
    private let session = AVCaptureSession()
    private let preview = AVCaptureAudioPreviewOutput()
    private var input: AVCaptureDeviceInput?
    private let queue = DispatchQueue(label: "local.Capture.audio", qos: .userInteractive)

    init() {
        preview.volume = 0
        if session.canAddOutput(preview) { session.addOutput(preview) }
        NotificationCenter.default.addObserver(forName: .AVCaptureSessionRuntimeError, object: session, queue: nil) { [weak self] note in
            logger.error("Audio session runtime error: \(String(describing: note.userInfo?[AVCaptureSessionErrorKey]), privacy: .public)")
            self?.restartAfterError()
        }
    }

    func start(device: AVCaptureDevice, volume: Float, outputUID: String?) {
        queue.async { [self] in
            session.beginConfiguration()
            if let input { session.removeInput(input) }
            input = nil
            do {
                let newInput = try AVCaptureDeviceInput(device: device)
                if session.canAddInput(newInput) {
                    session.addInput(newInput)
                    input = newInput
                }
            } catch {
                logger.error("Audio input failed for \(device.localizedName, privacy: .public): \(String(describing: error), privacy: .public)")
            }
            preview.outputDeviceUniqueID = outputUID
            preview.volume = volume
            session.commitConfiguration()
            if input != nil, !session.isRunning { session.startRunning() }
        }
    }

    /// One restart attempt a second after an error, so a brief glitch doesn't leave audio off.
    private func restartAfterError() {
        queue.asyncAfter(deadline: .now() + 1) { [self] in
            if input != nil, !session.isRunning { session.startRunning() }
        }
    }

    func stop() {
        queue.async { [self] in
            if session.isRunning { session.stopRunning() }
            if let input { session.removeInput(input) }
            input = nil
        }
    }

    func setVolume(_ volume: Float) {
        queue.async { [preview] in preview.volume = volume }
    }

    func setOutput(_ uid: String?) {
        queue.async { [preview] in
            if preview.outputDeviceUniqueID != uid { preview.outputDeviceUniqueID = uid }
        }
    }
}
