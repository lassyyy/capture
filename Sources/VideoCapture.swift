import AVFoundation
import QuartzCore

enum CaptureError: Error {
    case cannotAddInput
}

/// The video pipeline: AVCaptureVideoDataOutput → AVSampleBufferVideoRenderer.
///
/// Why this path and not AVCaptureVideoPreviewLayer: the preview layer is equally zero-copy,
/// but it hides the frames, so there is no way to drop stale frames ourselves, measure
/// delivery or detect a lost signal. Here every frame is an IOSurface-backed CVPixelBuffer
/// handed straight to the display layer, marked "display immediately" so no timebase or
/// presentation queue sits between capture and the screen. Late frames are discarded by
/// the output and by us, so latency can never accumulate.
final class VideoCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    struct Snapshot {
        var frames = 0
        var dropped = 0
        var deliverySum = 0.0
        var deliveryCount = 0
        var processingSum = 0.0
        var width: Int32 = 0
        var height: Int32 = 0
        var pixelFormat: FourCharCode = 0
    }

    /// Called on a background queue when the session reports a runtime error.
    var onError: ((Error?) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "local.Capture.video-session")
    private let frameQueue = DispatchQueue(label: "local.Capture.video-frames", qos: .userInteractive)
    private let output = AVCaptureVideoDataOutput()
    private var input: AVCaptureDeviceInput?
    private let renderer: AVSampleBufferVideoRenderer
    /// The clock frame timestamps are on. Guarded by `lock`.
    private var clock = CMClockGetHostTimeClock()

    private let lock = NSLock()
    private var counters = Snapshot()

    init(renderer: AVSampleBufferVideoRenderer) {
        self.renderer = renderer
        super.init()
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: frameQueue)
        NotificationCenter.default.addObserver(self, selector: #selector(runtimeError(_:)),
                                               name: .AVCaptureSessionRuntimeError, object: session)
    }

    func start(device: AVCaptureDevice, mode: CaptureMode?, completion: @escaping (Error?) -> Void) {
        sessionQueue.async { [self] in
            do {
                try configure(device: device, mode: mode)
                completion(nil)
            } catch {
                logger.error("Video start failed for \(device.localizedName, privacy: .public): \(String(describing: error), privacy: .public)")
                completion(error)
            }
        }
    }

    func stop() {
        sessionQueue.async { [self] in
            if session.isRunning { session.stopRunning() }
            if let input { session.removeInput(input) }
            input = nil
            clearImage()
        }
    }

    /// Removes the last frame from the screen, e.g. when the signal is lost.
    func clearImage() {
        frameQueue.async { [renderer] in renderer.flush(removingDisplayedImage: true, completionHandler: nil) }
    }

    /// Returns the counters gathered since the previous call and resets them.
    func takeSnapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        let snapshot = counters
        counters = Snapshot(width: snapshot.width, height: snapshot.height, pixelFormat: snapshot.pixelFormat)
        return snapshot
    }

    // MARK: Configuration (session queue)

    private func configure(device: AVCaptureDevice, mode: CaptureMode?) throws {
        let target = mode.flatMap { DeviceCatalog.resolve($0, on: device) }

        // Keep the device locked until the session is running; otherwise the session may
        // replace the chosen format with one matching its preset.
        try device.lockForConfiguration()
        defer { device.unlockForConfiguration() }
        apply(target, to: device)

        try rebuildGraph(for: device)

        if !session.isRunning { session.startRunning() }
        let syncClock = session.synchronizationClock ?? CMClockGetHostTimeClock()
        lock.lock()
        clock = syncClock
        lock.unlock()
        if let target, device.activeFormat != target.format { apply(target, to: device) }
        logger.info("Video running: \(device.localizedName, privacy: .public) \(mode?.shortName ?? "default", privacy: .public)")
    }

    private func apply(_ target: ResolvedMode?, to device: AVCaptureDevice) {
        guard let target else { return }
        if device.activeFormat != target.format { device.activeFormat = target.format }
        // Pin the rate to the mode's own advertised maximum, which is always a valid value.
        device.activeVideoMinFrameDuration = target.range.minFrameDuration
        device.activeVideoMaxFrameDuration = target.range.minFrameDuration
    }

    private func rebuildGraph(for device: AVCaptureDevice) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if input?.device != device {
            if let input { session.removeInput(input) }
            input = nil
            let newInput = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(newInput) else { throw CaptureError.cannotAddInput }
            session.addInput(newInput)
            input = newInput
        }
        if !session.outputs.contains(output), session.canAddOutput(output) {
            session.addOutput(output)
        }

        // Ask for the device's own pixel format when the display can show it as-is (no conversion).
        // Compressed formats (Motion JPEG, H.264) are decoded in hardware to 4:2:0 biplanar.
        let native = CMFormatDescriptionGetMediaSubType(device.activeFormat.formatDescription)
        let available = Set(output.availableVideoPixelFormatTypes)
        let wanted = CaptureMode.passthroughFormats.contains(native) ? native : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var settings: [String: Any] = [:]
        if available.contains(wanted) { settings[kCVPixelBufferPixelFormatTypeKey as String] = wanted }
        output.videoSettings = settings

        lock.lock()
        counters = Snapshot()
        lock.unlock()
    }

    @objc private func runtimeError(_ note: Notification) {
        let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
        logger.error("Video session runtime error: \(String(describing: error), privacy: .public)")
        onError?(error)
    }

    // MARK: Frames (frame queue)

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let started = CACurrentMediaTime()
        // Time from the frame's capture timestamp to it reaching the app, on the session's own clock.
        // It excludes the card's and the display's own latency.
        lock.lock()
        let clock = self.clock
        lock.unlock()
        let delivery = CMTimeGetSeconds(CMTimeSubtract(CMClockGetTime(clock),
                                                       CMSampleBufferGetPresentationTimeStamp(sampleBuffer)))
        markDisplayImmediately(sampleBuffer)

        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
        }
        // Never queue behind a busy renderer: a dropped frame is better than added latency.
        let shown = renderer.isReadyForMoreMediaData
        if shown { renderer.enqueue(sampleBuffer) }
        let processing = CACurrentMediaTime() - started

        let format = CMSampleBufferGetFormatDescription(sampleBuffer)
        lock.lock()
        if shown { counters.frames += 1 } else { counters.dropped += 1 }
        if delivery.isFinite, delivery >= 0, delivery < 1 {
            counters.deliverySum += delivery
            counters.deliveryCount += 1
        }
        counters.processingSum += processing
        if let format {
            let dims = CMVideoFormatDescriptionGetDimensions(format)
            counters.width = dims.width
            counters.height = dims.height
            counters.pixelFormat = CMFormatDescriptionGetMediaSubType(format)
        }
        lock.unlock()
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        lock.lock()
        counters.dropped += 1
        lock.unlock()
    }

    private func markDisplayImmediately(_ sampleBuffer: CMSampleBuffer) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true),
              CFArrayGetCount(attachments) > 0 else { return }
        let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        let yes: CFBoolean = kCFBooleanTrue
        CFDictionarySetValue(dict,
                             Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(yes).toOpaque())
    }
}
