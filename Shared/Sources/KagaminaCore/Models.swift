import Foundation

public enum VideoCodecType: UInt8, Codable, Sendable, CaseIterable, Identifiable {
    case hevc = 1
    case h264 = 2

    public var id: UInt8 { rawValue }

    public var displayName: String {
        switch self {
        case .hevc: return "HEVC (H.265)"
        case .h264: return "H.264"
        }
    }
}

public enum QualityPreset: String, Codable, Sendable, CaseIterable, Identifiable {
    case ultraLowLatency = "ultra_low_latency"
    case balanced = "balanced"
    case crispText = "crisp_text"
    case retina = "retina"
    case powerSaver = "power_saver"
    case cellular = "cellular"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ultraLowLatency: return "超低遅延 (1080p / 60fps)"
        case .balanced: return "バランス (1080p / 60fps)"
        case .crispText: return "文字くっきり (1440p / 60fps)"
        case .retina: return "Retina 最高画質 (3K / 60fps)"
        case .powerSaver: return "省電力 (1080p / 30fps)"
        case .cellular: return "モバイル回線 (720p / 30fps)"
        }
    }

    public var width: Int {
        switch self {
        case .ultraLowLatency: return 1920
        case .balanced: return 1920
        case .crispText: return 2560
        case .retina: return 3072
        case .powerSaver: return 1920
        case .cellular: return 1280
        }
    }

    public var height: Int {
        switch self {
        case .ultraLowLatency: return 1080
        case .balanced: return 1080
        case .crispText: return 1440
        case .retina: return 1920
        case .powerSaver: return 1080
        case .cellular: return 720
        }
    }

    public var fps: Int {
        switch self {
        case .ultraLowLatency: return 60
        case .balanced: return 60
        case .crispText: return 60
        case .retina: return 60
        case .powerSaver: return 30
        case .cellular: return 30
        }
    }

    public var targetBitrateBps: Int {
        switch self {
        case .ultraLowLatency: return 8_000_000
        case .balanced: return 12_000_000
        case .crispText: return 18_000_000
        case .retina: return 24_000_000
        case .powerSaver: return 4_500_000
        case .cellular: return 3_500_000
        }
    }

    public var minBitrateBps: Int {
        switch self {
        case .ultraLowLatency: return 2_000_000
        case .balanced: return 2_500_000
        case .crispText: return 4_000_000
        case .retina: return 6_000_000
        case .powerSaver: return 1_200_000
        case .cellular: return 1_000_000
        }
    }
}

public struct DisplayInfo: Codable, Sendable, Identifiable, Hashable {
    public var id: UInt32
    public var name: String
    public var width: Int
    public var height: Int
    public var isMain: Bool

    public init(id: UInt32, name: String, width: Int, height: Int, isMain: Bool) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.isMain = isMain
    }
}

public struct StreamConfigMessage: Codable, Sendable {
    public var width: Int
    public var height: Int
    public var fps: Int
    public var bitrateBps: Int
    public var minBitrateBps: Int
    public var codec: VideoCodecType
    public var enableAudio: Bool
    public var useVirtualDisplay: Bool
    public var adaptiveBitrate: Bool
    public var displayID: UInt32?

    public init(
        width: Int,
        height: Int,
        fps: Int,
        bitrateBps: Int,
        minBitrateBps: Int = 1_500_000,
        codec: VideoCodecType = .hevc,
        enableAudio: Bool = true,
        useVirtualDisplay: Bool = false,
        adaptiveBitrate: Bool = true,
        displayID: UInt32? = nil
    ) {
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrateBps = bitrateBps
        self.minBitrateBps = minBitrateBps
        self.codec = codec
        self.enableAudio = enableAudio
        self.useVirtualDisplay = useVirtualDisplay
        self.adaptiveBitrate = adaptiveBitrate
        self.displayID = displayID
    }

    public static func from(
        preset: QualityPreset,
        codec: VideoCodecType = .hevc,
        enableAudio: Bool = true,
        useVirtualDisplay: Bool = false,
        adaptiveBitrate: Bool = true,
        displayID: UInt32? = nil
    ) -> StreamConfigMessage {
        StreamConfigMessage(
            width: preset.width,
            height: preset.height,
            fps: preset.fps,
            bitrateBps: preset.targetBitrateBps,
            minBitrateBps: preset.minBitrateBps,
            codec: codec,
            enableAudio: enableAudio,
            useVirtualDisplay: useVirtualDisplay,
            adaptiveBitrate: adaptiveBitrate,
            displayID: displayID
        )
    }
}

public struct AuthHelloMessage: Codable, Sendable {
    public var passcode: String
    public var clientName: String
    public var protocolVersion: Int

    public init(passcode: String, clientName: String, protocolVersion: Int = 1) {
        self.passcode = passcode
        self.clientName = clientName
        self.protocolVersion = protocolVersion
    }
}

public struct AuthResultMessage: Codable, Sendable {
    public var accepted: Bool
    public var reason: String?
    public var hostName: String
    public var displayWidth: Int
    public var displayHeight: Int
    public var displays: [DisplayInfo]

    public init(
        accepted: Bool,
        reason: String? = nil,
        hostName: String,
        displayWidth: Int = 0,
        displayHeight: Int = 0,
        displays: [DisplayInfo] = []
    ) {
        self.accepted = accepted
        self.reason = reason
        self.hostName = hostName
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.displays = displays
    }
}

public struct HostStatusMessage: Codable, Sendable {
    public var captureWidth: Int
    public var captureHeight: Int
    public var currentBitrateBps: Int
    public var encodedFps: Double
    public var codec: VideoCodecType
    public var virtualDisplayActive: Bool
    public var audioActive: Bool
    public var activeDisplayID: UInt32
    public var displays: [DisplayInfo]

    public init(
        captureWidth: Int,
        captureHeight: Int,
        currentBitrateBps: Int,
        encodedFps: Double,
        codec: VideoCodecType,
        virtualDisplayActive: Bool,
        audioActive: Bool,
        activeDisplayID: UInt32 = 0,
        displays: [DisplayInfo] = []
    ) {
        self.captureWidth = captureWidth
        self.captureHeight = captureHeight
        self.currentBitrateBps = currentBitrateBps
        self.encodedFps = encodedFps
        self.codec = codec
        self.virtualDisplayActive = virtualDisplayActive
        self.audioActive = audioActive
        self.activeDisplayID = activeDisplayID
        self.displays = displays
    }
}

public enum MouseButtonType: String, Codable, Sendable {
    case left
    case right
    case middle
}

public enum SystemActionType: String, Codable, Sendable {
    case spaceLeft
    case spaceRight
    case missionControl
    case appExpose
    case spotlight
    case appSwitcher
    case showDesktop
    case copy
    case paste
    case undo
    case redo
    case selectAll
    case escape
    case tab
    case enter
    case backspace
    case ctrlC
    case arrowUp
    case arrowDown
    case arrowLeft
    case arrowRight
    case volumeUp
    case volumeDown
    case playPause
}

public struct KeyModifierMask: OptionSet, Codable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let command = KeyModifierMask(rawValue: 1 << 0)
    public static let shift   = KeyModifierMask(rawValue: 1 << 1)
    public static let option  = KeyModifierMask(rawValue: 1 << 2)
    public static let control = KeyModifierMask(rawValue: 1 << 3)
}

public enum RemoteInputEvent: Codable, Sendable {
    case mouseMoveRelative(dx: Double, dy: Double)
    case mouseMoveAbsolute(nx: Double, ny: Double)
    case mouseButton(button: MouseButtonType, isDown: Bool)
    case mouseClick(button: MouseButtonType, clickCount: Int)
    case scroll(dx: Double, dy: Double)
    case keyPress(keyCode: UInt16, modifiers: KeyModifierMask, isDown: Bool)
    case commitText(text: String, pressEnterAfter: Bool)
    case systemAction(SystemActionType)
}

public struct ClipboardSyncMessage: Codable, Sendable {
    public var text: String
    public var timestampMs: UInt64

    public init(text: String, timestampMs: UInt64 = UInt64(Date().timeIntervalSince1970 * 1000)) {
        self.text = text
        self.timestampMs = timestampMs
    }
}

public struct PingMessage: Codable, Sendable {
    public var sentAtMs: UInt64
    public var clientDecodedFps: Double

    public init(sentAtMs: UInt64, clientDecodedFps: Double = 0) {
        self.sentAtMs = sentAtMs
        self.clientDecodedFps = clientDecodedFps
    }
}
