import Foundation
import Network
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
import CoreVideo
import KagaminaCore

protocol VideoFrameSink: AnyObject, Sendable {
    func updateFrame(_ pixelBuffer: CVPixelBuffer)
}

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
    var autoReconnect: Bool {
        didSet { UserDefaults.standard.set(autoReconnect, forKey: "Kagamina.AutoReconnect") }
    }

    struct SavedHostProfile: Codable, Identifiable, Equatable {
        var id: String
        var name: String
        var hostAddress: String
        var port: String
        var passcode: String
        var lastConnectedAt: Date
    }

    var savedProfiles: [SavedHostProfile] = []
    var isReconnecting: Bool = false
    var reconnectAttempt: Int = 0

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
        private weak var renderer: (any VideoFrameSink)?

        func set(_ renderer: any VideoFrameSink) {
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
    private var shouldAutoReconnect = false
    private var lastConnectedHostName: String?
    private var lastConnectedBonjourHost: DiscoveredHost?
    private var reconnectTask: Task<Void, Never>?
    private var connectTimeoutTask: Task<Void, Never>?

    private static let savedProfilesKey = "Kagamina.SavedProfiles"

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
        self.autoReconnect = defaults.object(forKey: "Kagamina.AutoReconnect") as? Bool ?? true
        if let data = defaults.data(forKey: Self.savedProfilesKey),
           let decoded = try? JSONDecoder().decode([SavedHostProfile].self, from: data) {
            self.savedProfiles = decoded
        }

        setupDecoderCallbacks()
    }

    func attachRenderer(_ renderer: any VideoFrameSink) {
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
        cancelReconnectLoop()
        cleanup()
        let trimmedPasscode = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPasscode.isEmpty else {
            state = .failed("Mac 側メニューバーに表示されている6桁パスコードを入力してください。")
            return
        }
        lastConnectedBonjourHost = host
        let nwConn = NWConnection(
            to: host.endpoint,
            using: FramedConnection.makeLowLatencyParameters(passcode: trimmedPasscode)
        )
        startConnection(nwConn)
    }

    func connect(to profile: SavedHostProfile) {
        hostAddress = profile.hostAddress
        portString = profile.port
        passcode = profile.passcode
        connect()
    }

    @discardableResult
    func applyPairingURL(_ url: URL) -> Bool {
        guard url.scheme == "kagamina",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems else {
            return false
        }
        let dict = Dictionary(uniqueKeysWithValues: items.compactMap { item -> (String, String)? in
            guard let v = item.value else { return nil }
            return (item.name, v)
        })
        guard let host = dict["host"], !host.isEmpty,
              let code = dict["passcode"], !code.isEmpty else {
            return false
        }
        hostAddress = host
        portString = dict["port"] ?? "\(FramedConnection.defaultPort)"
        passcode = code
        connect()
        return true
    }

    func deleteSavedProfiles(at offsets: IndexSet) {
        for idx in offsets.sorted(by: >) {
            if savedProfiles.indices.contains(idx) {
                savedProfiles.remove(at: idx)
            }
        }
        persistSavedProfiles()
    }

    func connect() {
        cancelReconnectLoop()
        cleanup()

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

        lastConnectedBonjourHost = nil
        let nwConn = NWConnection(
            host: NWEndpoint.Host(trimmedHost),
            port: nwPort,
            using: FramedConnection.makeLowLatencyParameters(passcode: trimmedPasscode)
        )
        startConnection(nwConn)
    }

    func handleSceneDidBecomeActive() {
        if case .connected = state {
            if connection == nil || isReconnecting {
                triggerImmediateReconnect()
            } else {
                connection?.sendRaw(type: .requestKeyframe, payload: Data())
            }
        } else if shouldAutoReconnect && autoReconnect {
            triggerImmediateReconnect()
        }
    }

    private func startConnection(_ nwConn: NWConnection) {
        if !isReconnecting {
            state = .connecting
        }
        let framed = FramedConnection(connection: nwConn, queueLabel: "org.kagamina.ios.conn")
        self.connection = framed

        connectTimeoutTask?.cancel()
        connectTimeoutTask = Task { @MainActor [weak self, weak framed] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self, let framed, self.connection === framed, !Task.isCancelled else { return }
            if self.state == .connecting || self.state == .authenticating {
                self.handleUnexpectedDrop(errorText: "接続がタイムアウトしました。ローカルネットワーク権限・パスコードを確認するか、Tailscale IP を直接入力して接続してください。")
            }
        }

        framed.onStateChange = { [weak self] nwState in
            Task { @MainActor in
                guard let self, self.connection === framed else { return }
                switch nwState {
                case .ready:
                    if !self.isReconnecting {
                        self.state = .authenticating
                    }
                    #if os(iOS)
                    let deviceName = UIDevice.current.name
                    #elseif os(macOS)
                    let deviceName = Host.current().localizedName ?? "Mac"
                    #endif
                    let hello = AuthHelloMessage(
                        passcode: self.passcode.trimmingCharacters(in: .whitespacesAndNewlines),
                        clientName: deviceName
                    )
                    framed.sendJSON(hello, type: .authHello)
                case .failed(let err):
                    self.handleUnexpectedDrop(errorText: "接続失敗: \(err.localizedDescription)")
                case .waiting(let err):
                    self.handleUnexpectedDrop(errorText: "接続失敗（IP・パスコードを確認してください）: \(err.localizedDescription)")
                case .cancelled:
                    if case .failed = self.state { return }
                    if self.isReconnecting { return }
                    self.handleUnexpectedDrop(errorText: nil)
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
        shouldAutoReconnect = false
        cancelReconnectLoop()
        cleanup()
        state = .disconnected
    }

    private func cancelReconnectLoop() {
        reconnectTask?.cancel()
        reconnectTask = nil
        isReconnecting = false
        reconnectAttempt = 0
    }

    private func handleUnexpectedDrop(errorText: String?) {
        cleanup()
        if shouldAutoReconnect && autoReconnect {
            scheduleReconnect(lastError: errorText)
            return
        }
        if let errorText {
            state = .failed(errorText)
        } else {
            state = .disconnected
        }
    }

    private func scheduleReconnect(lastError: String?) {
        let maxAttempts = 5
        guard reconnectAttempt < maxAttempts else {
            shouldAutoReconnect = false
            cancelReconnectLoop()
            state = .failed(lastError ?? "再接続に失敗しました。")
            return
        }

        isReconnecting = true
        reconnectAttempt += 1
        let delays: [Double] = [0.6, 1.5, 3.0, 5.0, 5.0]
        let delaySec = delays[min(reconnectAttempt - 1, delays.count - 1)]

        if case .connected = state {
            // Keep session view visible while reconnecting
        } else if let name = lastConnectedHostName {
            state = .connected(hostName: name)
        }

        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySec * 1_000_000_000))
            guard let self, !Task.isCancelled, self.shouldAutoReconnect else { return }
            self.attemptReconnectNow()
        }
    }

    private func triggerImmediateReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
        isReconnecting = true
        attemptReconnectNow()
    }

    private func attemptReconnectNow() {
        cleanup()
        let trimmedPasscode = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPasscode.isEmpty else {
            shouldAutoReconnect = false
            cancelReconnectLoop()
            state = .disconnected
            return
        }
        if let bonjour = lastConnectedBonjourHost {
            let nwConn = NWConnection(
                to: bonjour.endpoint,
                using: FramedConnection.makeLowLatencyParameters(passcode: trimmedPasscode)
            )
            startConnection(nwConn)
            return
        }
        let trimmedHost = hostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty,
              let portNum = UInt16(portString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let nwPort = NWEndpoint.Port(rawValue: portNum) else {
            shouldAutoReconnect = false
            cancelReconnectLoop()
            state = .disconnected
            return
        }
        let nwConn = NWConnection(
            host: NWEndpoint.Host(trimmedHost),
            port: nwPort,
            using: FramedConnection.makeLowLatencyParameters(passcode: trimmedPasscode)
        )
        startConnection(nwConn)
    }

    private func saveCurrentProfile(hostName: String) {
        let trimmedHost = hostAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPort = portString.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPasscode = passcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, !trimmedPasscode.isEmpty else { return }

        let profileID = "\(trimmedHost):\(trimmedPort)"
        let profile = SavedHostProfile(
            id: profileID,
            name: hostName,
            hostAddress: trimmedHost,
            port: trimmedPort.isEmpty ? "\(FramedConnection.defaultPort)" : trimmedPort,
            passcode: trimmedPasscode,
            lastConnectedAt: Date()
        )
        savedProfiles.removeAll { $0.id == profileID }
        savedProfiles.insert(profile, at: 0)
        if savedProfiles.count > 8 {
            savedProfiles = Array(savedProfiles.prefix(8))
        }
        persistSavedProfiles()
    }

    private func persistSavedProfiles() {
        if let data = try? JSONEncoder().encode(savedProfiles) {
            UserDefaults.standard.set(data, forKey: Self.savedProfilesKey)
        }
    }

    private func cleanup() {
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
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
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = false
        #endif
    }

    private func handleControlFrame(_ frame: WireFrame) {
        switch frame.header.type {
        case .authResult:
            guard let res = try? JSONDecoder().decode(AuthResultMessage.self, from: frame.payload) else { return }
            if res.accepted {
                connectTimeoutTask?.cancel()
                connectTimeoutTask = nil
                cancelReconnectLoop()
                shouldAutoReconnect = true
                lastConnectedHostName = res.hostName
                availableDisplays = res.displays
                if selectedDisplayID == nil, let main = res.displays.first(where: { $0.isMain }) ?? res.displays.first {
                    selectedDisplayID = main.id
                }
                state = .connected(hostName: res.hostName)
                #if os(iOS)
                UIApplication.shared.isIdleTimerDisabled = true
                #endif
                saveCurrentProfile(hostName: res.hostName)
                sendCurrentStreamConfig()
                startPingTimer()
            } else {
                shouldAutoReconnect = false
                cancelReconnectLoop()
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
                #if os(iOS)
                UIPasteboard.general.string = clip.text
                #elseif os(macOS)
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(clip.text, forType: .string)
                #endif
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
        #if os(iOS)
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        #elseif os(macOS)
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        #endif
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
