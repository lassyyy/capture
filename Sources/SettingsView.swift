import AppKit
import SwiftUI

struct SettingsView: View {
    var body: some View {
        TabView {
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
            VideoSettings()
                .tabItem { Label("Video", systemImage: "play.rectangle") }
            AudioSettings()
                .tabItem { Label("Audio", systemImage: "speaker.wave.2") }
            AdvancedSettings()
                .tabItem { Label("Advanced", systemImage: "gearshape.2") }
        }
        .frame(width: 500)
    }
}

private struct GeneralSettings: View {
    @EnvironmentObject private var player: Player
    @AppStorage("openInFullScreen") private var openInFullScreen = false
    @AppStorage("rememberWindowFrame") private var rememberFrame = true

    var body: some View {
        Form {
            LabeledContent("Window:") {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Open in full screen", isOn: $openInFullScreen)
                    Toggle("Keep window on top", isOn: $player.keepOnTop)
                    Toggle("Remember window size and position", isOn: $rememberFrame)
                    Note("Changes to this take effect the next time you open Capture.")
                }
            }
            LabeledContent("Display:") {
                Toggle("Prevent display sleep while video is playing", isOn: $player.preventSleep)
            }
            LabeledContent("Devices:") {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Automatically connect to previous device", isOn: $player.autoConnect)
                    Note("When this is off, choose an input each time you open Capture.")
                }
            }
        }
        .formStyle(.columns)
        .padding(20)
    }
}

private struct VideoSettings: View {
    @EnvironmentObject private var player: Player

    private var resolution: Binding<String> {
        Binding(
            get: { player.isAutomaticMode ? "auto" : (player.activeMode?.resolutionName ?? "auto") },
            set: { name in
                if let m = player.resolutions.first(where: { $0.resolutionName == name }) {
                    player.chooseResolution(width: m.width, height: m.height)
                } else {
                    player.setMode(nil)
                }
            })
    }

    var body: some View {
        Form {
            Picker("Video input:", selection: Binding(
                get: { player.videoDevice?.uniqueID ?? "" },
                set: { player.selectVideo(id: $0) })
            ) {
                if player.videoDevice == nil { Text("None").tag("") }
                ForEach(player.videoDevices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
            }
            .disabled(player.videoDevices.isEmpty)

            if let mode = player.activeMode {
                Picker("Resolution:", selection: resolution) {
                    Text("Automatic").tag("auto")
                    Divider()
                    ForEach(player.resolutions, id: \.resolutionName) { Text($0.resolutionName).tag($0.resolutionName) }
                }

                Picker("Frame rate:", selection: Binding(
                    get: { mode.fps },
                    set: { player.chooseRate($0) })
                ) {
                    ForEach(player.rates(width: mode.width, height: mode.height), id: \.self) {
                        Text("\(CaptureMode.rateName($0)) fps").tag($0)
                    }
                }

                let formats = player.formats(width: mode.width, height: mode.height, fps: mode.fps)
                if formats.count > 1 {
                    Picker("Capture format:", selection: Binding(
                        get: { mode },
                        set: { player.setMode($0) })
                    ) {
                        ForEach(formats, id: \.self) { Text($0.formatName).tag($0) }
                    }
                } else {
                    LabeledContent("Capture format:", value: mode.formatName)
                }

                if player.isAutomaticMode {
                    LabeledContent("") {
                        Note("Automatic picks 1080p at 60 fps when your device offers it.")
                    }
                }
            }

            Picker("Scaling:", selection: $player.fillWindow) {
                Text("Fit to window").tag(false)
                Text("Fill window").tag(true)
            }
        }
        .formStyle(.columns)
        .padding(20)
    }
}

private struct AudioSettings: View {
    @EnvironmentObject private var player: Player

    var body: some View {
        Form {
            Picker("Audio input:", selection: Binding(
                get: { player.audioDevice?.uniqueID ?? "" },
                set: { player.selectAudio(id: $0) })
            ) {
                Text("None").tag("")
                ForEach(player.audioDevices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
            }

            Picker("Audio output:", selection: Binding(
                get: { player.outputUID ?? "" },
                set: { player.outputUID = $0.isEmpty ? nil : $0 })
            ) {
                Text("Use system default").tag("")
                Divider()
                ForEach(player.outputs) { Text($0.name).tag($0.uid) }
            }

            LabeledContent("Volume:") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                        Slider(value: $player.volume, in: 0...1)
                        Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                    }
                    .imageScale(.small)
                    .frame(width: 220)
                    .disabled(player.muted)
                    Toggle("Mute", isOn: $player.muted)
                }
            }

            if player.audioDenied {
                LabeledContent("") {
                    VStack(alignment: .leading, spacing: 6) {
                        Note("Capture needs microphone access to play audio from your capture device.")
                        Button("Open Privacy Settings") { player.openPrivacySettings(microphone: true) }
                    }
                }
            }

            if player.currentOutput?.isBluetooth == true {
                LabeledContent("") {
                    Note("Bluetooth headphones add a noticeable audio delay. For games, wired headphones or speakers keep sound in sync with the picture.")
                }
            }
        }
        .formStyle(.columns)
        .padding(20)
    }
}

private struct AdvancedSettings: View {
    @EnvironmentObject private var player: Player
    @State private var confirmReset = false
    @State private var copied = false

    var body: some View {
        Form {
            LabeledContent("Statistics:") {
                Toggle("Show statistics over video", isOn: $player.showStats)
            }

            Divider()

            DeviceInfoRows(player: player)

            Divider()

            LabeledContent("Troubleshooting:") {
                HStack(spacing: 8) {
                    Button("Copy troubleshooting information") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(player.troubleshootingReport, forType: .string)
                        copied = true
                    }
                    if copied {
                        Text("Copied").foregroundStyle(.secondary)
                    }
                }
            }
            LabeledContent("") {
                Button("Reset all settings…") { confirmReset = true }
            }
        }
        .formStyle(.columns)
        .padding(20)
        .confirmationDialog("Reset all settings?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { player.resetSettings() }
        } message: {
            Text("Capture will forget your devices, formats and preferences.")
        }
    }
}

struct DeviceInfoRows: View {
    @ObservedObject var player: Player

    var body: some View {
        ForEach(player.deviceInfo) { row in
            LabeledContent("\(row.label):") {
                Text(row.value).textSelection(.enabled)
            }
        }
    }
}

/// The Device Info window (⌘I).
struct DeviceInfoView: View {
    @EnvironmentObject private var player: Player

    var body: some View {
        Form {
            DeviceInfoRows(player: player)
        }
        .formStyle(.columns)
        .padding(20)
        .frame(minWidth: 380)
    }
}

private struct Note: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 300, alignment: .leading)
    }
}
