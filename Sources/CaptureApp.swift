import AppKit
import SwiftUI

@main
struct CaptureApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var app

    var body: some Scene {
        Settings {
            SettingsView().environmentObject(app.player)
        }
        .commands { CaptureCommands(app: app) }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) lazy var player = Player()
    private var windowController: PlayerWindowController?
    private var infoWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = PlayerWindowController(player: player)
        windowController = controller
        controller.showWindow(nil)
        player.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        player.shutdown()
        if !(UserDefaults.standard.object(forKey: "rememberWindowFrame") as? Bool ?? true) {
            NSWindow.removeFrame(usingName: "CaptureMainWindow")
        }
    }

    func actualSize() { windowController?.actualSize() }

    func showDeviceInfo() {
        if infoWindow == nil {
            let controller = NSHostingController(rootView: DeviceInfoView().environmentObject(player))
            controller.sizingOptions = [.preferredContentSize]
            let window = NSWindow(contentViewController: controller)
            window.title = "Device Info"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("CaptureDeviceInfo")
            infoWindow = window
        }
        infoWindow?.makeKeyAndOrderFront(nil)
    }
}

struct CaptureCommands: Commands {
    let app: AppDelegate

    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandGroup(replacing: .help) {}

        CommandGroup(before: .toolbar) {
            ViewMenuItems(player: app.player, actualSize: { app.actualSize() })
        }

        CommandMenu("Audio") {
            AudioMenuItems(player: app.player)
        }

        CommandGroup(before: .windowList) {
            Button("Device Info") { app.showDeviceInfo() }
                .keyboardShortcut("i")
            Divider()
        }
    }
}

private struct ViewMenuItems: View {
    @ObservedObject var player: Player
    let actualSize: () -> Void

    var body: some View {
        ScalingPicker(player: player)
        Button("Actual Size", action: actualSize)
            .keyboardShortcut("1")
            .disabled(player.videoSize == nil)
        Divider()
        Menu("Video Input") { VideoInputPicker(player: player) }
        Divider()
        Toggle("Float on Top", isOn: $player.keepOnTop)
        Toggle("Show Statistics", isOn: $player.showStats)
        Divider()
    }
}

/// M and the arrow keys work in the video window (see PlayerWindowController.handleKey).
/// They aren't menu key equivalents, which would steal those keys from Settings controls.
private struct AudioMenuItems: View {
    @ObservedObject var player: Player

    var body: some View {
        Button(player.muted ? "Unmute" : "Mute") { player.toggleMute() }
        Button("Increase Volume") { player.nudgeVolume(0.1) }
            .disabled(!player.muted && player.volume >= 1)
        Button("Decrease Volume") { player.nudgeVolume(-0.1) }
            .disabled(player.muted || player.volume <= 0)
        Divider()
        Menu("Audio Input") { AudioInputPicker(player: player) }
        Menu("Audio Output") { AudioOutputPicker(player: player) }
    }
}
