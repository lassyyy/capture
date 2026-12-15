import AVFoundation
import CoreAudio
import os

let logger = Logger(subsystem: "local.Capture", category: "capture")

/// One selectable capture configuration: a resolution, a pixel/codec format and a frame rate
/// that the device itself advertises. Nothing here is synthesized.
struct CaptureMode: Hashable {
    let width: Int32
    let height: Int32
    let subtype: FourCharCode
    let fps: Double

    init(width: Int32, height: Int32, subtype: FourCharCode, fps: Double) {
        self.width = width
        self.height = height
        self.subtype = subtype
        self.fps = fps
    }

    init?(plist: Any?) {
        guard let d = plist as? [String: Any],
              let w = d["w"] as? Int, let h = d["h"] as? Int,
              let s = d["s"] as? Int, let f = d["f"] as? Double else { return nil }
        self.init(width: Int32(w), height: Int32(h), subtype: FourCharCode(truncatingIfNeeded: s), fps: f)
    }

    var plist: [String: Any] { ["w": Int(width), "h": Int(height), "s": Int(subtype), "f": fps] }

    var resolutionName: String { "\(width) × \(height)" }
    var rateName: String { Self.rateName(fps) }
    var formatName: String { Self.formatName(subtype) }
    var isCompressed: Bool { !Self.passthroughFormats.contains(subtype) }

    /// Compact indicator such as "1080p60" or "4K30".
    var shortName: String {
        let res = height == 2160 ? "4K" : "\(height)p"
        return "\(res)\(Int(fps.rounded()))"
    }

    static func rateName(_ fps: Double) -> String {
        abs(fps - fps.rounded()) < 0.01 ? "\(Int(fps.rounded()))" : String(format: "%.2f", fps)
    }

    /// Formats the display layer can present directly, with no conversion.
    static let passthroughFormats: Set<FourCharCode> = [
        kCVPixelFormatType_422YpCbCr8,
        kCVPixelFormatType_422YpCbCr8_yuvs,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_32BGRA,
    ]

    static func formatName(_ code: FourCharCode) -> String {
        switch code {
        case kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_422YpCbCr8_yuvs: return "YUV 4:2:2"
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: return "YUV 4:2:0"
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: return "YUV 4:2:0 (full range)"
        case kCVPixelFormatType_422YpCbCr10, kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange: return "YUV 4:2:2 10-bit"
        case kCVPixelFormatType_32BGRA: return "BGRA"
        case kCMVideoCodecType_JPEG, kCMVideoCodecType_JPEG_OpenDML: return "Motion JPEG"
        case kCMVideoCodecType_H264: return "H.264"
        case kCMVideoCodecType_HEVC: return "HEVC"
        default: return fourCC(code)
        }
    }

    static func fourCC(_ code: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        let s = String(bytes: bytes, encoding: .ascii) ?? "?"
        return s.trimmingCharacters(in: .whitespaces)
    }
}

struct ResolvedMode {
    let format: AVCaptureDevice.Format
    let range: AVFrameRateRange
}

struct AudioOutput: Hashable, Identifiable {
    let uid: String
    let name: String
    let transport: UInt32
    var id: String { uid }
    var isBluetooth: Bool {
        transport == UInt32(kAudioDeviceTransportTypeBluetooth) || transport == UInt32(kAudioDeviceTransportTypeBluetoothLE)
    }
}

enum DeviceCatalog {
    // MARK: Capture devices

    /// External video devices only. The built-in camera, Continuity Camera and Desk View
    /// are different device types and are never listed, so they can't be activated by accident.
    static func videoDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified)
            .devices.filter(\.isConnected)
    }

    static func audioDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
            .devices.filter(\.isConnected)
    }

    static func isBuiltIn(_ device: AVCaptureDevice) -> Bool {
        UInt32(bitPattern: device.transportType) == UInt32(kAudioDeviceTransportTypeBuiltIn)
    }

    /// Finds the audio half of a capture card. USB capture cards usually expose a separate
    /// USB audio device on the same port, so match on the USB location ID first, then on name.
    /// Never returns a built-in microphone.
    static func pairedAudio(for video: AVCaptureDevice, in audio: [AVCaptureDevice]) -> AVCaptureDevice? {
        let candidates = audio.filter { !isBuiltIn($0) && !$0.localizedName.isEmpty }
        if let location = usbLocation(video.uniqueID) {
            if let match = candidates.first(where: { $0.uniqueID.lowercased().contains(location) }) { return match }
        }
        let name = video.localizedName.lowercased()
        return candidates.first { a in
            let other = a.localizedName.lowercased()
            return other == name || other.contains(name) || name.contains(other)
        }
    }

    /// UVC unique IDs look like "0x14200000534d2109": an 8-digit location ID then vendor and product IDs.
    private static func usbLocation(_ uniqueID: String) -> String? {
        let id = uniqueID.lowercased()
        guard id.hasPrefix("0x"), id.count >= 10 else { return nil }
        let location = String(id.dropFirst(2).prefix(8))
        return location.allSatisfy(\.isHexDigit) && location != "00000000" ? location : nil
    }

    // MARK: Formats

    static func modes(for device: AVCaptureDevice) -> [CaptureMode] {
        var seen = Set<CaptureMode>()
        var result: [CaptureMode] = []
        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let subtype = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            for range in format.videoSupportedFrameRateRanges {
                let mode = CaptureMode(width: dims.width, height: dims.height, subtype: subtype, fps: range.maxFrameRate)
                if seen.insert(mode).inserted { result.append(mode) }
            }
        }
        return result.sorted { ($0.height, $0.width, $0.fps) > ($1.height, $1.width, $1.fps) }
    }

    static func resolve(_ mode: CaptureMode, on device: AVCaptureDevice) -> ResolvedMode? {
        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width == mode.width, dims.height == mode.height,
                  CMFormatDescriptionGetMediaSubType(format.formatDescription) == mode.subtype else { continue }
            if let range = format.videoSupportedFrameRateRanges.first(where: { $0.maxFrameRate == mode.fps }) {
                return ResolvedMode(format: format, range: range)
            }
        }
        return nil
    }

    /// Automatic choice, tuned for games: smooth motion first (≥ 59 fps), then 1080p or below,
    /// then the most pixels, then a format that needs no decoding, then the rate closest to 60.
    static func preferredMode(_ modes: [CaptureMode]) -> CaptureMode? {
        modes.max { rank($0) < rank($1) }
    }

    private static func rank(_ m: CaptureMode) -> (Int, Int, Int, Int, Double) {
        (m.fps >= 59 ? 1 : 0,
         m.height <= 1080 ? 1 : 0,
         Int(m.width) * Int(m.height),
         m.isCompressed ? 0 : 1,
         -abs(m.fps - 60))
    }

    static func transportName(_ transport: Int32) -> String {
        transportName(UInt32(bitPattern: transport))
    }

    static func transportName(_ t: UInt32) -> String {
        switch t {
        case UInt32(kAudioDeviceTransportTypeUSB): return "USB"
        case UInt32(kAudioDeviceTransportTypeBuiltIn): return "Built-in"
        case UInt32(kAudioDeviceTransportTypeThunderbolt): return "Thunderbolt"
        case UInt32(kAudioDeviceTransportTypePCIExpress): return "PCI Express"
        case UInt32(kAudioDeviceTransportTypeBluetooth), UInt32(kAudioDeviceTransportTypeBluetoothLE): return "Bluetooth"
        case UInt32(kAudioDeviceTransportTypeHDMI): return "HDMI"
        case UInt32(kAudioDeviceTransportTypeDisplayPort): return "DisplayPort"
        case UInt32(kAudioDeviceTransportTypeAirPlay): return "AirPlay"
        case UInt32(kAudioDeviceTransportTypeVirtual): return "Virtual"
        default: return "Other"
        }
    }

    // MARK: Audio outputs (Core Audio)

    static func audioOutputs() -> [AudioOutput] {
        var addr = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard hasOutputStreams(id),
                  let uid = string(id, kAudioDevicePropertyDeviceUID),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            return AudioOutput(uid: uid, name: name, transport: uint32(id, kAudioDevicePropertyTransportType))
        }
    }

    static func defaultOutputUID() -> String? {
        let id = uint32(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
        return id == 0 ? nil : string(id, kAudioDevicePropertyDeviceUID)
    }

    /// Calls `handler` on the main queue whenever outputs are added, removed or the default changes.
    static func observeOutputs(_ handler: @escaping () -> Void) {
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice] {
            var addr = address(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main) { _, _ in handler() }
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func hasOutputStreams(_ id: AudioObjectID) -> Bool {
        var addr = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr && size > 0
    }

    private static func uint32(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var addr = address(selector)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr ? value : 0
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var addr = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
