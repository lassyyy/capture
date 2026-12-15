import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var player: Player
    @EnvironmentObject private var chrome: Chrome
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            VideoSurface(layer: player.displayLayer, fill: player.fillWindow, onDoubleClick: chrome.toggleFullScreen)

            PlaceholderView(player: player)

            if player.showStats, player.state == .playing {
                StatsView(player: player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.top, chrome.isFullScreen ? 16 : 40)
                    .padding(.leading, 16)
            }

            if player.videoDevice != nil {
                ControlBar(player: player, chrome: chrome)
                    .opacity(chrome.visible ? 1 : 0)
                    .allowsHitTesting(chrome.visible)
                    .animation(.easeInOut(duration: reduceMotion ? 0.15 : 0.25), value: chrome.visible)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 24)
            }
        }
        .background(Color.black)
        .ignoresSafeArea()
        .contextMenu {
            InputMenuItems(player: player)
            Divider()
            OptionsMenuItems(player: player, chrome: chrome)
        }
        // The viewing surface is always black, so overlays use the dark appearance,
        // as QuickTime's do. Settings and menus still follow the system appearance.
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - Control bar

struct ControlBar: View {
    @ObservedObject var player: Player
    @ObservedObject var chrome: Chrome

    var body: some View {
        HStack(spacing: 18) {
            HStack(spacing: 8) {
                Button { player.toggleMute() } label: {
                    Image(systemName: player.volumeSymbol)
                        .frame(width: 20, alignment: .leading)
                }
                .help(player.muted ? "Unmute (M)" : "Mute (M)")

                Slider(value: $player.volume, in: 0...1)
                    .controlSize(.mini)
                    .frame(width: 80)
                    .help("Volume")
            }

            if let label = player.formatLabel {
                Text(label)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .help(player.activeMode.map { "\($0.resolutionName) at \($0.rateName) fps" } ?? "")
            }

            Menu {
                InputMenuItems(player: player)
            } label: {
                Image(systemName: "rectangle.on.rectangle")
            }
            .help("Input")

            Menu {
                OptionsMenuItems(player: player, chrome: chrome)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .help("Options")

            Button(action: chrome.toggleFullScreen) {
                Image(systemName: chrome.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .help(chrome.isFullScreen ? "Exit Full Screen" : "Enter Full Screen")
        }
        .buttonStyle(.plain)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .font(.system(size: 14))
        .imageScale(.medium)
        .fixedSize()
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .modifier(BarBackground())
        .onHover { chrome.hovering = $0 }
    }
}

/// Liquid Glass on macOS 26 and later, the standard HUD material before that.
struct BarBackground: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: Capsule())
        } else {
            legacy(content)
        }
        #else
        legacy(content)
        #endif
    }

    private func legacy(_ content: Content) -> some View {
        content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Menus (shared by the control bar, context menu and menu bar)

struct InputMenuItems: View {
    @ObservedObject var player: Player

    var body: some View {
        VideoInputPicker(player: player)
        AudioInputPicker(player: player)
        AudioOutputPicker(player: player)
    }
}

struct VideoInputPicker: View {
    @ObservedObject var player: Player

    var body: some View {
        if player.videoDevices.isEmpty {
            Text("No video inputs")
        } else {
            Picker("Video Input", selection: Binding(
                get: { player.videoDevice?.uniqueID ?? "" },
                set: { player.selectVideo(id: $0) })
            ) {
                // A selection with no matching tag shows every item in the "mixed" state.
                if player.videoDevice == nil { Text("None").tag("") }
                ForEach(player.videoDevices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
            }
            .pickerStyle(.inline)
        }
    }
}

struct AudioInputPicker: View {
    @ObservedObject var player: Player

    var body: some View {
        Picker("Audio Input", selection: Binding(
            get: { player.audioDevice?.uniqueID ?? "" },
            set: { player.selectAudio(id: $0) })
        ) {
            Text("None").tag("")
            ForEach(player.audioDevices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
        }
        .pickerStyle(.inline)
    }
}

struct AudioOutputPicker: View {
    @ObservedObject var player: Player

    var body: some View {
        Picker("Audio Output", selection: Binding(
            get: { player.outputUID ?? "" },
            set: { player.outputUID = $0.isEmpty ? nil : $0 })
        ) {
            Text("System Default").tag("")
            ForEach(player.outputs) { Text($0.name).tag($0.uid) }
        }
        .pickerStyle(.inline)
    }
}

struct ScalingPicker: View {
    @ObservedObject var player: Player

    var body: some View {
        Picker("Scaling", selection: $player.fillWindow) {
            Text("Fit to Window").tag(false)
            Text("Fill Window").tag(true)
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }
}

struct OptionsMenuItems: View {
    @ObservedObject var player: Player
    @ObservedObject var chrome: Chrome

    var body: some View {
        ScalingPicker(player: player)
        Button("Actual Size", action: chrome.actualSize)
            .disabled(player.videoSize == nil || chrome.isFullScreen)
        Divider()
        Toggle("Float on Top", isOn: $player.keepOnTop)
        Toggle("Show Statistics", isOn: $player.showStats)
        Divider()
        SettingsLink { Text("Settingsâ€¦") }
    }
}

// MARK: - Empty and error states

struct PlaceholderView: View {
    @ObservedObject var player: Player

    var body: some View {
        switch player.state {
        case .noDevice:
            Message(symbol: "cable.connector", title: "Connect a capture device", detail: "Your video will appear here.")
        case .chooseDevice:
            Message(symbol: "rectangle.on.rectangle", title: "Choose a video input") {
                Menu("Video input") { VideoInputPicker(player: player) }
                    .fixedSize()
            }
        case .cameraDenied:
            Message(symbol: "video.slash", title: "Camera access is off",
                    detail: "Capture needs camera access to display video from your capture device.") {
                Button("Open Privacy Settings") { player.openPrivacySettings(microphone: false) }
            }
        case .waiting:
            Message(title: "Waiting for videoâ€¦")
        case .noSignal:
            Message(symbol: "display", title: "No signal",
                    detail: "Make sure the source is on and its HDMI cable is connected. PlayStation consoles also need HDCP turned off in Settings › System › HDMI.")
        case .unavailable(let name):
            Message(symbol: "video.slash", title: "Canâ€™t open \(name)",
                    detail: "It may be in use by another app.") {
                Button("Try again") { player.retry() }
            }
        case .starting, .playing:
            EmptyView()
        }
    }
}

private struct Message<Accessory: View>: View {
    var symbol: String?
    let title: String
    var detail: String?
    @ViewBuilder var accessory: Accessory

    var body: some View {
        VStack(spacing: 0) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.tertiary)
                    .padding(.bottom, 14)
            }
            Text(title)
                .font(.title3.weight(.medium))
                .foregroundStyle(.secondary)
            if let detail {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 4)
            }
            accessory
                .padding(.top, 16)
        }
        .frame(maxWidth: 360)
        .padding(24)
    }
}

extension Message where Accessory == EmptyView {
    init(symbol: String? = nil, title: String, detail: String? = nil) {
        self.init(symbol: symbol, title: title, detail: detail) { EmptyView() }
    }
}

// MARK: - Statistics

struct StatsView: View {
    @ObservedObject var player: Player

    private var rows: [InfoRow] {
        let s = player.stats
        var rows = [
            InfoRow(label: "Source", value: s.width > 0 ? "\(s.width) Ã— \(s.height)" : "â€”"),
            InfoRow(label: "Pixel format", value: s.pixelFormat != 0 ? CaptureMode.formatName(s.pixelFormat) : "â€”"),
            InfoRow(label: "Device rate", value: player.activeMode.map { "\($0.rateName) fps" } ?? "â€”"),
            InfoRow(label: "Sent to display", value: String(format: "%.1f fps", s.captureFPS)),
            InfoRow(label: "Dropped", value: "\(s.droppedTotal)"),
            InfoRow(label: "Capture to app", value: s.deliveryMs.map { String(format: "%.1f ms", $0) } ?? "â€”"),
            InfoRow(label: "App processing", value: s.processingMs.map { String(format: "%.2f ms", $0) } ?? "â€”"),
        ]
        if let rate = player.audioSampleRate {
            rows.append(InfoRow(label: "Audio", value: String(format: "%g kHz", rate / 1000)))
        }
        return rows
    }

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
            ForEach(rows) { row in
                GridRow {
                    Text(row.label).foregroundStyle(.secondary)
                    Text(row.value)
                }
            }
        }
        .font(.system(size: 11).monospacedDigit())
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .help("Measured in Capture. Times start at each frameâ€™s capture timestamp, so they donâ€™t include the capture cardâ€™s or the displayâ€™s own latency.")
    }
}
