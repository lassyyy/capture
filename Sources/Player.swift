import AVFoundation
import AppKit
import Combine

enum ViewState: Equatable {
    case noDevice          // nothing connected
    case chooseDevice      // devices exist, auto-connect is off
    case cameraDenied
    case starting
    case waiting           // running, no frames for a moment
    case noSignal          // running, no frames for several seconds
    case playing
    case unavailable(String)
}

struct Stats: Equatable {
    var width: Int32 = 0
    var height: Int32 = 0
    var pixelFormat: FourCharCode = 0
    var captureFPS: Double = 0
    var droppedTotal = 0
    var deliveryMs: Double?
    var processingMs: Double?
}

struct InfoRow: Identifiable {
    let label: String
    let value: String
    var id: String { label }
}

/// App state: which devices exist, which are in use, preferences, and the status shown to the user.
@MainActor
final class Player: ObservableObject {
    private enum Key {
        static let volume = "volume", muted = "muted", output = "audioOutput"
        static let fill = "fillWindow", onTop = "keepOnTop", stats = "showStatistics"
        static let preventSleep = "preventDisplaySleep", autoConnect = "autoConnect"
        static let lastVideo = "lastVideoDevice"
        static func mode(_ id: String) -> String { "mode." + id }
        static func audio(_ id: String) -> String { "audio." + id }
    }
    private static let noAudio = "none"

    let displayLayer = AVSampleBufferDisplayLayer()
    private lazy var video = VideoCapture(renderer: displayLayer.sampleBufferRenderer)
    private let audio = AudioMonitor()
    private let defaults = UserDefaults.standard

    @Published private(set) var videoDevices: [AVCaptureDevice] = []
    @Published private(set) var audioDevices: [AVCaptureDevice] = []
    @Published private(set) var outputs: [AudioOutput] = []
    @Published private(set) var videoDevice: AVCaptureDevice?
    @Published private(set) var audioDevice: AVCaptureDevice?
    @Published private(set) var modes: [CaptureMode] = []
    @Published private(set) var activeMode: CaptureMode?
    @Published private(set) var isAutomaticMode = true
    @Published private(set) var stats = Stats()
    @Published private(set) var videoSize: CGSize?
    @Published private(set) var audioDenied = false
    @Published private(set) var state: ViewState = .noDevice {
        didSet {
            guard state != oldValue else { return }
            if state == .noSignal { video.clearImage() }
            if state == .playing { retries = 0 }
            updateActivity()
        }
    }

    @Published var volume: Double = Player.double(Key.volume, 1) {
        didSet { defaults.set(volume, forKey: Key.volume); audio.setVolume(effectiveVolume) }
    }
    @Published var muted: Bool = Player.bool(Key.muted, false) {
        didSet { defaults.set(muted, forKey: Key.muted); audio.setVolume(effectiveVolume) }
    }
    /// nil follows the system output.
    @Published var outputUID: String? = UserDefaults.standard.string(forKey: Key.output) {
        didSet { defaults.set(outputUID, forKey: Key.output); audio.setOutput(resolvedOutputUID) }
    }
    @Published var fillWindow: Bool = Player.bool(Key.fill, false) { didSet { defaults.set(fillWindow, forKey: Key.fill) } }
    @Published var keepOnTop: Bool = Player.bool(Key.onTop, false) { didSet { defaults.set(keepOnTop, forKey: Key.onTop) } }
    @Published var showStats: Bool = Player.bool(Key.stats, false) { didSet { defaults.set(showStats, forKey: Key.stats) } }
    @Published var preventSleep: Bool = Player.bool(Key.preventSleep, true) {
        didSet { defaults.set(preventSleep, forKey: Key.preventSleep); updateActivity() }
    }
    @Published var autoConnect: Bool = Player.bool(Key.autoConnect, true) { didSet { defaults.set(autoConnect, forKey: Key.autoConnect) } }

    private var cameraDenied = false
    private var wantedVideoID: String?
    private var silentSeconds = 0
    private var retries = 0
    private var droppedTotal = 0
    private var lastSample = CACurrentMediaTime()
    private var activity: NSObjectProtocol?
    private var activityPreventsSleep = false
    private var timer: Timer?
    private var started = false

    private nonisolated static func bool(_ key: String, _ fallback: Bool) -> Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? fallback }
    private nonisolated static func double(_ key: String, _ fallback: Double) -> Double { UserDefaults.standard.object(forKey: key) as? Double ?? fallback }

    // MARK: Lifecycle

    func start() {
        guard !started else { return }
        started = true

        let nc = NotificationCenter.default
        for name in [Notification.Name.AVCaptureDeviceWasConnected, .AVCaptureDeviceWasDisconnected] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshDevices() }
            }
        }
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.suspend() }
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resumeAfterWake() }
        }
        DeviceCatalog.observeOutputs { [weak self] in
            MainActor.assumeIsolated { self?.refreshOutputs() }
        }
        video.onError = { [weak self] error in
            Task { @MainActor in self?.videoFailed(error) }
        }

        refreshOutputs()
        refreshDevices()

        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        timer?.tolerance = 0.1
    }

    func shutdown() {
        video.stop()
        audio.stop()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    private func suspend() {
        logger.info("System sleeping; stopping capture")
        video.stop()
        audio.stop()
    }

    private func resumeAfterWake() {
        logger.info("System woke; restarting capture")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            refreshDevices()
            if let device = videoDevice { startVideo(device) }
            if let device = audioDevice { selectAudio(device, remember: false) }
        }
    }

    // MARK: Devices

    func refreshDevices() {
        videoDevices = DeviceCatalog.videoDevices()
        audioDevices = DeviceCatalog.audioDevices()

        if let current = videoDevice, !videoDevices.contains(where: { $0.uniqueID == current.uniqueID }) {
            logger.info("Video device disconnected: \(current.localizedName, privacy: .public)")
            video.stop()
            videoDevice = nil
            activeMode = nil
            modes = []
            videoSize = nil
        }
        if let current = audioDevice, !audioDevices.contains(where: { $0.uniqueID == current.uniqueID }) {
            audio.stop()
            audioDevice = nil
        }

        if videoDevice == nil {
            connectAutomatically()
        } else if audioDevice == nil, let video = videoDevice {
            // The card's audio often enumerates a moment after its video.
            restoreAudio(for: video)
        }
        if videoDevice == nil { showIdleState() }
    }

    private func connectAutomatically() {
        let remembered = wantedVideoID ?? (autoConnect ? defaults.string(forKey: Key.lastVideo) : nil)
        if let id = remembered, let device = videoDevices.first(where: { $0.uniqueID == id }) {
            selectVideo(device)
        } else if autoConnect, let device = videoDevices.first {
            selectVideo(device)
        }
    }

    private func showIdleState() {
        if cameraDenied { state = .cameraDenied }
        else if videoDevices.isEmpty { state = .noDevice }
        else { state = .chooseDevice }
    }

    func selectVideo(id: String) {
        if let device = videoDevices.first(where: { $0.uniqueID == id }) { selectVideo(device) }
    }

    func selectVideo(_ device: AVCaptureDevice) {
        wantedVideoID = device.uniqueID
        defaults.set(device.uniqueID, forKey: Key.lastVideo)
        withCameraAccess { [weak self] in
            guard let self else { return }
            self.startVideo(device)
            self.restoreAudio(for: device)
        }
    }

    private func withCameraAccess(_ then: @escaping @MainActor () -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            cameraDenied = false
            then()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor [weak self] in
                    self?.cameraDenied = !granted
                    if granted { then() } else { self?.showIdleState() }
                }
            }
        default:
            cameraDenied = true
            showIdleState()
        }
    }

    func retry() {
        retries = 0
        if let device = videoDevice { startVideo(device) }
    }

    private func startVideo(_ device: AVCaptureDevice) {
        let available = DeviceCatalog.modes(for: device)
        let saved = CaptureMode(plist: defaults.object(forKey: Key.mode(device.uniqueID))).flatMap { s in
            available.contains(s) ? s : nil
        }
        modes = available
        isAutomaticMode = saved == nil
        activeMode = saved ?? DeviceCatalog.preferredMode(available)
        if videoDevice != device { videoSize = nil }
        videoDevice = device
        silentSeconds = 0
        state = .starting
        video.start(device: device, mode: activeMode) { [weak self] error in
            guard let error else { return }
            Task { @MainActor in self?.videoFailed(error) }
        }
    }

    private func videoFailed(_ error: Error?) {
        guard let device = videoDevice else { return }
        if device.isConnected, retries < 2 {
            retries += 1
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if self.videoDevice == device { self.startVideo(device) }
            }
        } else {
            state = .unavailable(device.localizedName)
        }
    }

    // MARK: Formats

    /// nil returns to automatic selection.
    func setMode(_ mode: CaptureMode?) {
        guard let device = videoDevice else { return }
        if let mode { defaults.set(mode.plist, forKey: Key.mode(device.uniqueID)) }
        else { defaults.removeObject(forKey: Key.mode(device.uniqueID)) }
        startVideo(device)
    }

    var resolutions: [CaptureMode] {
        var seen = Set<String>()
        return modes.filter { seen.insert($0.resolutionName).inserted }
    }

    func rates(width: Int32, height: Int32) -> [Double] {
        var seen = Set<Double>()
        return modes.filter { $0.width == width && $0.height == height }.map(\.fps).filter { seen.insert($0).inserted }
    }

    func formats(width: Int32, height: Int32, fps: Double) -> [CaptureMode] {
        modes.filter { $0.width == width && $0.height == height && $0.fps == fps }
    }

    func chooseResolution(width: Int32, height: Int32) {
        setMode(DeviceCatalog.preferredMode(modes.filter { $0.width == width && $0.height == height }))
    }

    func chooseRate(_ fps: Double) {
        guard let m = activeMode else { return }
        setMode(DeviceCatalog.preferredMode(formats(width: m.width, height: m.height, fps: fps)))
    }

    var formatLabel: String? { state == .playing ? activeMode?.shortName : nil }

    // MARK: Audio

    func selectAudio(id: String) {
        selectAudio(audioDevices.first { $0.uniqueID == id }, remember: true)
    }

    func selectAudio(_ device: AVCaptureDevice?, remember: Bool) {
        if remember, let video = videoDevice {
            defaults.set(device?.uniqueID ?? Self.noAudio, forKey: Key.audio(video.uniqueID))
        }
        audio.stop()
        audioDevice = device
        guard let device else { return }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            audioDenied = false
            startAudio(device)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.audioDenied = !granted
                    if granted, self.audioDevice == device { self.startAudio(device) }
                }
            }
        default:
            audioDenied = true
        }
    }

    private func restoreAudio(for video: AVCaptureDevice) {
        let saved = defaults.string(forKey: Key.audio(video.uniqueID))
        if saved == Self.noAudio {
            selectAudio(nil, remember: false)
        } else if let saved, let device = audioDevices.first(where: { $0.uniqueID == saved }) {
            selectAudio(device, remember: false)
        } else if let paired = DeviceCatalog.pairedAudio(for: video, in: audioDevices) {
            selectAudio(paired, remember: false)
        } else {
            // Don't leave the previous input's audio playing under this picture.
            selectAudio(nil, remember: false)
        }
    }

    private func startAudio(_ device: AVCaptureDevice) {
        audio.start(device: device, volume: effectiveVolume, outputUID: resolvedOutputUID)
    }

    private var effectiveVolume: Float { muted ? 0 : Float(volume) }

    var resolvedOutputUID: String? {
        if let uid = outputUID, outputs.contains(where: { $0.uid == uid }) { return uid }
        return DeviceCatalog.defaultOutputUID()
    }

    var currentOutput: AudioOutput? { outputs.first { $0.uid == resolvedOutputUID } }

    private func refreshOutputs() {
        outputs = DeviceCatalog.audioOutputs()
        audio.setOutput(resolvedOutputUID)
    }

    func toggleMute() { muted.toggle() }

    func nudgeVolume(_ delta: Double) {
        muted = false
        volume = min(1, max(0, volume + delta))
    }

    var volumeSymbol: String {
        if muted || volume == 0 { return "speaker.slash.fill" }
        if volume < 0.34 { return "speaker.wave.1.fill" }
        if volume < 0.67 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    func openPrivacySettings(microphone: Bool) {
        let pane = microphone ? "Privacy_Microphone" : "Privacy_Camera"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: Monitoring

    /// Once a second: turn frame counters into status and (when shown) statistics.
    private func sample() {
        let snapshot = video.takeSnapshot()
        let now = CACurrentMediaTime()
        let elapsed = max(now - lastSample, 0.001)
        lastSample = now
        droppedTotal += snapshot.dropped

        guard videoDevice != nil else { return }
        switch state {
        case .starting, .waiting, .noSignal, .playing:
            if snapshot.frames > 0 {
                silentSeconds = 0
                state = .playing
            } else {
                silentSeconds += 1
                state = silentSeconds >= 3 ? .noSignal : .waiting
            }
        default:
            break
        }

        if snapshot.width > 0 {
            let size = CGSize(width: Int(snapshot.width), height: Int(snapshot.height))
            if videoSize != size { videoSize = size }
        }

        if showStats {
            stats = Stats(width: snapshot.width,
                          height: snapshot.height,
                          pixelFormat: snapshot.pixelFormat,
                          captureFPS: Double(snapshot.frames) / elapsed,
                          droppedTotal: droppedTotal,
                          deliveryMs: snapshot.deliveryCount > 0 ? snapshot.deliverySum / Double(snapshot.deliveryCount) * 1000 : nil,
                          processingMs: snapshot.frames > 0 ? snapshot.processingSum / Double(snapshot.frames) * 1000 : nil)
        }
    }

    /// Keeps the display awake (when allowed) and asks the system not to coalesce our timers
    /// while video is playing. Released as soon as video stops.
    private func updateActivity() {
        let playing = state == .playing
        if let activity, !playing || activityPreventsSleep != preventSleep {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        guard playing, activity == nil else { return }
        var options: ProcessInfo.ActivityOptions = [.userInitiated, .latencyCritical]
        if preventSleep { options.insert(.idleDisplaySleepDisabled) }
        activity = ProcessInfo.processInfo.beginActivity(options: options, reason: "Showing live video")
        activityPreventsSleep = preventSleep
    }

    // MARK: Information

    var audioSampleRate: Double? {
        guard let device = audioDevice,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(device.activeFormat.formatDescription) else { return nil }
        return asbd.pointee.mSampleRate
    }

    var deviceInfo: [InfoRow] {
        var rows: [InfoRow] = []
        if let d = videoDevice {
            rows.append(InfoRow(label: "Video input", value: d.localizedName))
            rows.append(InfoRow(label: "Manufacturer", value: d.manufacturer.isEmpty ? "Unknown" : d.manufacturer))
            rows.append(InfoRow(label: "Connection", value: DeviceCatalog.transportName(d.transportType)))
            if let m = activeMode {
                rows.append(InfoRow(label: "Capture format", value: "\(m.resolutionName), \(m.rateName) fps, \(m.formatName)"))
            }
            rows.append(InfoRow(label: "Selection", value: isAutomaticMode ? "Automatic" : "Manual"))
        } else {
            rows.append(InfoRow(label: "Video input", value: "None"))
        }
        if let a = audioDevice {
            var value = a.localizedName
            if let rate = audioSampleRate { value += ", \(String(format: "%g", rate / 1000)) kHz" }
            rows.append(InfoRow(label: "Audio input", value: value))
        } else {
            rows.append(InfoRow(label: "Audio input", value: "None"))
        }
        let output = currentOutput?.name ?? "Unknown"
        rows.append(InfoRow(label: "Audio output", value: outputUID == nil ? "\(output) (system default)" : output))
        return rows
    }

    /// Plain-text report for bug reports. Contains no unique IDs or personal information.
    var troubleshootingReport: String {
        let info = Bundle.main.infoDictionary
        var lines = [
            "Capture \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))",
            "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Model \(Self.hardwareModel)",
            "State \(String(describing: state))",
        ]
        lines += deviceInfo.map { "\($0.label): \($0.value)" }
        if let d = videoDevice {
            lines.append("Model ID: \(d.modelID)")
            lines.append("In use by another app: \(d.isInUseByAnotherApplication)")
            lines.append("Formats:")
            lines += modes.map { "  \($0.resolutionName) @ \($0.rateName) \($0.formatName)" }
        }
        lines.append("Video inputs: \(videoDevices.map(\.localizedName).joined(separator: ", "))")
        lines.append("Audio inputs: \(audioDevices.map(\.localizedName).joined(separator: ", "))")
        lines.append("Camera access: \(AVCaptureDevice.authorizationStatus(for: .video).rawValue), microphone access: \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)")
        return lines.joined(separator: "\n")
    }

    private static var hardwareModel: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buffer = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buffer, &size, nil, 0)
        return String(cString: buffer)
    }

    func resetSettings() {
        if let id = Bundle.main.bundleIdentifier { defaults.removePersistentDomain(forName: id) }
        volume = 1
        muted = false
        outputUID = nil
        fillWindow = false
        keepOnTop = false
        showStats = false
        preventSleep = true
        autoConnect = true
        if let device = videoDevice {
            defaults.set(device.uniqueID, forKey: Key.lastVideo)
            startVideo(device)
            restoreAudio(for: device)
        }
    }
}
