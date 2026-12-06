import Foundation
import Network
import UIKit
import CoreVideo
import KagaminaCore

@MainActor
@Observable
final class RemoteClientEngine {
    enum ConnectionState: Equatable {
        case disconnected
        case connecting
        case authenticating
        case connected(hostName: String)
        case failed(String)
    }

    var hostAddress: String {
        didSet { UserDefaults.standard.set(hostAddress, forKey: "Kagamina.HostAddress") }
    }
    var portString: String {
        didSet { UserDefaults.standard.set(portString, forKey: "Kagamina.Port") }
    }
    var passcode: String {
        didSet { UserDefaults.standard.set(passcode, forKey: "Kagamina.Passcode") }
    }
    var selectedPreset: QualityPreset {
        didSet { UserDefaults.standard.set(selectedPreset.rawValue, forKey: "Kagamina.Preset") }
    }
    var selectedCodec: VideoCodecType {
        didSet { UserDefaults.standard.set(Int(selectedCodec.rawValue), forKey: "Kagamina.Codec") }
    }
    var enableAudio: Bool {
        didSet { UserDefaults.standard.set(enableAudio, forKey: "Kagamina.EnableAudio") }
    }
    var useVirtualDisplay: Bool {
        didSet { UserDefaults.standard.set(useVirtualDisplay, forKey: "Kagamina.VirtualDisplay") }
    }
    var adaptiveBitrate: Bool {
        didSet { UserDefaults.standard.set(adaptiveBitrate, forKey: "Kagamina.ABR") }
    }

    struct DiscoveredHost: Identifiable, Hashable {
        let id: String
        let name: String
        let endpoint: NWEndpoint

        static func == (lhs: DiscoveredHost, rhs: DiscoveredHost) -> Bool {
            lhs.id == rhs.id
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(id)
        }
    }

    var state: ConnectionState = .disconnected
    var rttMs: Int = 0
    var decodedFps: Double = 0
    var hostStatus: HostStatusMessage?
    var lastClipboardSynced: String?
    var discoveredHosts: [DiscoveredHost] = []
    var availableDisplays: [DisplayInfo] = []
    var selectedDisplayID: UInt32? = nil

    private final class RendererBox: @unchecked Sendable {
        private let lock = NSLock()
        private weak var renderer: MetalVideoRenderer?

        func set(_ renderer: MetalVideoRenderer) {
            lock.lock()
            self.renderer = renderer
            lock.unlock()
        }

        func updateFrame(_ pixelBuffer: CVPixelBuffer) {
            lock.lock()
            let current = renderer
            lock.unlock()
            current?.updateFrame(pixelBuffer)
        }
    }

    private final class AtomicFrameCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        func increment() {
            lock.lock()
            count += 1
            lock.unlock()
        }

        func take() -> Int {
            lock.lock()
            let v = count
            count = 0
            lock.unlock()
            return v
        }
    }

    private var connection: FramedConnection?
    private var bonjourBrowser: NWBrowser?
    private let browserQueue = DispatchQueue(label: "org.kagamina.ios.bonjour", qos: .utility)
    private let videoDecoder = VideoDecoder()
    private let audioPlayer = AudioPlayer()
    private let rendererBox = RendererBox()
    private let frameCounter = AtomicFrameCounter()

    private var lastFpsDate = Date()
    private var pingTimer: Timer?

    init() {
        let defaults = UserDefaults.standard
        self.hostAddress = defaults.string(forKey: "Kagamina.HostAddress") ?? ""
        self.portString = defaults.string(forKey: "Kagamina.Port") ?? "\(FramedConnection.defaultPort)"
        self.passcode = defaults.string(forKey: "Kagamina.Passcode") ?? ""
        self.selectedPreset = QualityPreset(rawValue: defaults.string(forKey: "Kagamina.Preset") ?? "") ?? .balanced
        let codecRaw = UInt8(defaults.integer(forKey: "Kagamina.Codec"))
        self.selectedCodec = VideoCodecType(rawValue: codecRaw) ?? .hevc
        self.enableAudio = defaults.object(forKey: "Kagamina.EnableAudio") as? Bool ?? true
        self.useVirtualDisplay = defaults.object(forKey: "Kagamina.VirtualDisplay") as? Bool ?? false
        self.adaptiveBitrate = defaults.object(forKey: "Kagamina.ABR") as? Bool ?? true

        setupDecoderCallbacks()
    }

    func attachRenderer(_ renderer: MetalVideoRenderer) {
        rendererBox.set(renderer)
    }

    private func setupDecoderCallbacks() {
        let box = rendererBox
        let counter = frameCounter
        videoDecoder.onDecodedFrame = { pixelBuffer in
            box.updateFrame(pixelBuffer)
            counter.increment()
        }

        videoDecoder.onRequestKeyframe = { [weak self] in
            Task { @MainActor in
                self?.connection?.sendRaw(type: .requestKeyframe, payload: Data())
            }
        }
    }

    func startBrowsing() {
        guard bonjourBrowser == nil else { return }
        let descriptor = NWBrowser.Descriptor.bonjour(type: FramedConnection.bonjourServiceType, domain: "local.")
        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: descriptor, using: params)

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            var hosts: [DiscoveredHost] = []
            for result in results {
                if case .service(let name, _, _, _) = result.endpoint {
                    hosts.append(DiscoveredHost(id: name, name: name, endpoint: result.endpoint))
                }
            }
            hosts.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            Task { @MainActor in
                self?.discoveredHosts = hosts
            }
        }

        browser.start(queue: browserQueue)
        bonjourBrowser = browser
    }

    func stopBrowsing() {
        bonjourBrowser?.cancel()
        bonjourBrowser = nil
    }

    func connect(to host: DiscoveredHost) {
        disconnect()
        let trimmedPasscode = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPasscode.isEmpty else {
            state = .failed("Mac 側メニューバーに表示されている6桁パスコードを入力してください。")
            return
        }
        let nwConn = NWConnection(
            to: host.endpoint,
            using: FramedConnection.makeLowLatencyParameters(passcode: trimmedPasscode)
        )
        startConnection(nwConn)
    }

    func connect() {
        disconnect()

        let trimmedHost = hostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            state = .failed("ホスト IP アドレスを入力してください。")
            return
        }
        guard let portNum = UInt16(portString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let nwPort = NWEndpoint.Port(rawValue: portNum) else {
            state = .failed("ポート番号が不正です。")
            return
        }
        let trimmedPasscode = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPasscode.isEmpty else {
            state = .failed("Mac 側メニューバーに表示されている6桁パスコードを入力してください。")
            return
        }

        let nwConn = NWConnection(
            host: NWEndpoint.Host(trimmedHost),
            port: nwPort,
            using: FramedConnection.makeLowLatencyParameters(passcode: trimmedPasscode)
        )
        startConnection(nwConn)
    }

    private func startConnection(_ nwConn: NWConnection) {
        state = .connecting
        let framed = FramedConnection(connection: nwConn, queueLabel: "org.kagamina.ios.conn")
        self.connection = framed

        framed.onStateChange = { [weak self] nwState in
            Task { @MainActor in
                guard let self, self.connection === framed else { return }
                switch nwState {
                case .ready:
                    self.state = .authenticating
                    let hello = AuthHelloMessage(
                        passcode: self.passcode.trimmingCharacters(in: .whitespacesAndNewlines),
                        clientName: UIDevice.current.name
                    )
                    framed.sendJSON(hello, type: .authHello)
                case .failed(let err):
                    self.cleanup()
                    self.state = .failed("接続失敗: \(err.localizedDescription)")
                case .waiting(let err):
                    self.cleanup()
                    self.state = .failed("接続失敗（IP・パスコードを確認してください）: \(err.localizedDescription)")
                case .cancelled:
                    if case .failed = self.state { return }
                    self.cleanup()
                    self.state = .disconnected
                default:
                    break
                }
            }
        }

        framed.onFrame = { [weak self] frame in
            guard let self else { return }
            // Decode video & audio directly on the receive queue for minimum latency
            switch frame.header.type {
            case .videoFrame:
                let flags = VideoFrameFlags(rawValue: frame.header.flags)
                let codec: VideoCodecType = flags.contains(.isHEVC) ? .hevc : .h264
                if let packet = VideoPacket.decode(from: frame.payload) {
                    self.videoDecoder.decode(packet: packet, isKeyframe: flags.contains(.keyframe), codec: codec)
                }
            case .audioFrame:
                if let packet = AudioPacket.decode(from: frame.payload) {
                    self.audioPlayer.enqueue(packet: packet)
                }
            default:
                Task { @MainActor in
                    self.handleControlFrame(frame)
                }
            }
        }

        framed.start()
    }

    func disconnect() {
        cleanup()
        state = .disconnected
    }

    private func cleanup() {
        pingTimer?.invalidate()
        pingTimer = nil
        connection?.cancel()
        connection = nil
        videoDecoder.reset()
        audioPlayer.stop()
        hostStatus = nil
        availableDisplays = []
        selectedDisplayID = nil
        decodedFps = 0
        rttMs = 0
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func handleControlFrame(_ frame: WireFrame) {
        switch frame.header.type {
        case .authResult:
            guard let res = try? JSONDecoder().decode(AuthResultMessage.self, from: frame.payload) else { return }
            if res.accepted {
                availableDisplays = res.displays
                if selectedDisplayID == nil, let main = res.displays.first(where: { $0.isMain }) ?? res.displays.first {
                    selectedDisplayID = main.id
                }
                state = .connected(hostName: res.hostName)
                UIApplication.shared.isIdleTimerDisabled = true
                sendCurrentStreamConfig()
                startPingTimer()
            } else {
                cleanup()
                state = .failed(res.reason ?? "認証が拒否されました。")
            }

        case .hostStatus:
            if let status = try? JSONDecoder().decode(HostStatusMessage.self, from: frame.payload) {
                hostStatus = status
                if !status.displays.isEmpty {
                    availableDisplays = status.displays
                }
                if !status.virtualDisplayActive && status.activeDisplayID != 0 {
                    selectedDisplayID = status.activeDisplayID
                }
            }

        case .clipboardSync:
            if let clip = try? JSONDecoder().decode(ClipboardSyncMessage.self, from: frame.payload) {
                UIPasteboard.general.string = clip.text
                lastClipboardSynced = clip.text
            }

        case .pong:
            if let ping = try? JSONDecoder().decode(PingMessage.self, from: frame.payload) {
                let nowMs = UInt64(Date().timeIntervalSince1970 * 1000)
                if nowMs >= ping.sentAtMs {
                    rttMs = Int(nowMs - ping.sentAtMs)
                }
            }

        default:
            break
        }
    }

    func sendCurrentStreamConfig() {
        guard let conn = connection else { return }
        let config = StreamConfigMessage.from(
            preset: selectedPreset,
            codec: selectedCodec,
            enableAudio: enableAudio,
            useVirtualDisplay: useVirtualDisplay,
            adaptiveBitrate: adaptiveBitrate,
            displayID: useVirtualDisplay ? nil : selectedDisplayID
        )
        conn.sendJSON(config, type: .streamConfig)
    }

    func sendInput(_ event: RemoteInputEvent) {
        connection?.sendJSON(event, type: .inputEvent)
    }

    func sendBinaryInput(_ packet: BinaryInputPacket) {
        connection?.sendRaw(type: .inputBinary, payload: packet.encode())
    }

    func pushClipboardToMac() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        connection?.sendJSON(ClipboardSyncMessage(text: text), type: .clipboardSync)
        lastClipboardSynced = text
    }

    private func startPingTimer() {
        lastFpsDate = Date()
        _ = frameCounter.take()
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let conn = self.connection else { return }
                let now = Date()
                let elapsed = max(now.timeIntervalSince(self.lastFpsDate), 0.1)
                self.decodedFps = Double(self.frameCounter.take()) / elapsed
                self.lastFpsDate = now

                let msg = PingMessage(sentAtMs: UInt64(now.timeIntervalSince1970 * 1000), clientDecodedFps: self.decodedFps)
                conn.sendJSON(msg, type: .ping)
            }
        }
    }
}
