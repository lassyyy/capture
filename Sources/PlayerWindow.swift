import AppKit
import AVFoundation
import Combine
import SwiftUI

/// Window chrome state shared with the SwiftUI overlay.
@MainActor
final class Chrome: ObservableObject {
    @Published var visible = true
    @Published var hovering = false
    @Published var isFullScreen = false
    var toggleFullScreen: () -> Void = {}
    var actualSize: () -> Void = {}
}

/// The video surface. The display layer is the view's own backing layer, so frames go from
/// the capture output to the window server with no intermediate compositing.
final class VideoSurfaceView: NSView {
    var onDoubleClick: () -> Void = {}

    init(displayLayer: AVSampleBufferDisplayLayer) {
        super.init(frame: .zero)
        displayLayer.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        layer = displayLayer
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isOpaque: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClick()
        } else {
            window?.performDrag(with: event)
        }
    }
}

struct VideoSurface: NSViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    let fill: Bool
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> VideoSurfaceView {
        VideoSurfaceView(displayLayer: layer)
    }

    func updateNSView(_ view: VideoSurfaceView, context: Context) {
        view.onDoubleClick = onDoubleClick
        let gravity: AVLayerVideoGravity = fill ? .resizeAspectFill : .resizeAspect
        if layer.videoGravity != gravity {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.videoGravity = gravity
            CATransaction.commit()
        }
    }
}

/// The main window: QuickTime-style, with the title bar and controls fading out over video.
final class PlayerWindowController: NSWindowController, NSWindowDelegate {
    let player: Player
    let chrome = Chrome()
    private var monitors: [Any] = []
    private var hideTimer: Timer?
    private var lastAspect: CGSize?
    private var cancellables = Set<AnyCancellable>()

    init(player: Player) {
        self.player = player
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 540),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Capture"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        window.collectionBehavior = [.fullScreenPrimary]
        window.tabbingMode = .disallowed
        window.minSize = NSSize(width: 320, height: 180)
        super.init(window: window)
        window.delegate = self

        let host = NSHostingView(rootView: ContentView().environmentObject(player).environmentObject(chrome))
        host.sizingOptions = []
        window.contentView = host
        host.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                            owner: self, userInfo: nil))

        window.center()
        if UserDefaults.standard.object(forKey: "rememberWindowFrame") as? Bool ?? true {
            window.setFrameAutosaveName("CaptureMainWindow")
        }

        chrome.toggleFullScreen = { [weak window] in window?.toggleFullScreen(nil) }
        chrome.actualSize = { [weak self] in self?.actualSize() }
        installMonitors()
        observePlayer()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        guard UserDefaults.standard.bool(forKey: "openInFullScreen") else { return }
        // Wait a turn: AppKit can ignore a full-screen request made as the window first appears.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let window = self.window, !self.chrome.isFullScreen else { return }
                window.toggleFullScreen(nil)
            }
        }
    }

    // MARK: Observation

    private func observePlayer() {
        // @Published emits before the property changes, so react on the next turn of the run loop.
        player.$state.removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.stateChanged() } }
        }.store(in: &cancellables)

        player.$videoSize.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.updateAspect() } }
        }.store(in: &cancellables)

        player.$fillWindow.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.updateAspect() } }
        }.store(in: &cancellables)

        player.$keepOnTop.sink { [weak self] onTop in
            self?.window?.level = onTop ? .floating : .normal
        }.store(in: &cancellables)
    }

    private func stateChanged() {
        if player.state == .playing {
            scheduleHide()
        } else {
            hideTimer?.invalidate()
            setChrome(visible: true)
        }
    }

    /// In "fit" mode the window keeps the video's aspect ratio, so there are no black bars
    /// while windowed. When a new source shape arrives, the height follows the current width.
    private func updateAspect() {
        guard let window, let size = player.videoSize, size.width > 0, size.height > 0 else { return }
        if player.fillWindow {
            window.contentResizeIncrements = NSSize(width: 1, height: 1)
            lastAspect = nil
            return
        }
        window.contentAspectRatio = size
        guard !chrome.isFullScreen, lastAspect != size else { return }
        lastAspect = size
        var content = window.contentRect(forFrameRect: window.frame)
        let height = (content.width * size.height / size.width).rounded()
        content.origin.y += content.height - height
        content.size.height = height
        window.setFrame(window.frameRect(forContentRect: content), display: true, animate: false)
    }

    /// One video pixel per screen pixel, limited to the screen.
    func actualSize() {
        guard let window, let size = player.videoSize, !chrome.isFullScreen else { NSSound.beep(); return }
        let scale = window.backingScaleFactor
        var content = NSSize(width: size.width / scale, height: size.height / scale)
        if let visible = window.screen?.visibleFrame {
            let chromeHeight = window.frame.height - window.contentRect(forFrameRect: window.frame).height
            let fit = min(1, visible.width / content.width, (visible.height - chromeHeight) / content.height)
            content = NSSize(width: (content.width * fit).rounded(), height: (content.height * fit).rounded())
        }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        frame.origin = NSPoint(x: window.frame.midX - frame.width / 2, y: window.frame.maxY - frame.height)
        window.setFrame(window.constrainFrameRect(frame, to: window.screen), display: true, animate: true)
    }

    // MARK: Controls visibility

    private func installMonitors() {
        let mouse = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .leftMouseDragged, .scrollWheel]) { [weak self] event in
            MainActor.assumeIsolated {
                if let self, event.window === self.window { self.revealControls() }
            }
            return event
        }
        let keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return event }
                return self.handleKey(event)
            }
        }
        monitors = [mouse, keys].compactMap { $0 }
    }

    func revealControls() {
        if !chrome.visible { setChrome(visible: true) }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTimer?.invalidate()
        guard player.state == .playing else { return }
        // The timer runs in the default run loop mode, so it pauses while a menu is open.
        hideTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideControls() }
        }
    }

    private func hideControls() {
        guard player.state == .playing else { return }
        if chrome.hovering { scheduleHide(); return }
        setChrome(visible: false)
        if chrome.isFullScreen { NSCursor.setHiddenUntilMouseMoves(true) }
    }

    private func setChrome(visible: Bool) {
        chrome.visible = visible
        guard !chrome.isFullScreen, let titlebar = window?.standardWindowButton(.closeButton)?.superview else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            titlebar.animator().alphaValue = visible ? 1 : 0
        }
    }

    override func mouseExited(with event: NSEvent) {
        guard !chrome.isFullScreen, player.state == .playing, !chrome.hovering else { return }
        hideTimer?.invalidate()
        setChrome(visible: false)
    }

    // MARK: Keyboard

    /// Plain-key shortcuts for the video window only, so they never reach text fields or
    /// sliders in other windows.
    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard let window, event.window === window, !(window.firstResponder is NSText) else { return event }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.function, .numericPad, .capsLock])
        guard modifiers.isEmpty else { return event }
        switch event.keyCode {
        case 53: // Escape
            guard chrome.isFullScreen else { return event }
            window.toggleFullScreen(nil)
        case 126: // Up arrow
            player.nudgeVolume(0.1)
            revealControls()
        case 125: // Down arrow
            player.nudgeVolume(-0.1)
            revealControls()
        default:
            guard event.charactersIgnoringModifiers?.lowercased() == "m" else { return event }
            player.toggleMute()
            revealControls()
        }
        return nil
    }

    // MARK: NSWindowDelegate

    func windowWillEnterFullScreen(_ notification: Notification) {
        window?.standardWindowButton(.closeButton)?.superview?.alphaValue = 1
        chrome.isFullScreen = true
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        revealControls()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        chrome.isFullScreen = false
        NSCursor.setHiddenUntilMouseMoves(false)
        lastAspect = nil
        updateAspect()
        revealControls()
    }

    func windowWillClose(_ notification: Notification) {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors = []
        hideTimer?.invalidate()
    }
}
