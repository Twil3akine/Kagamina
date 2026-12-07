import Foundation
import Network
import AppKit
import CoreGraphics
import CoreMedia
import ApplicationServices
import ServiceManagement
import IOKit.pwr_mgt
import KagaminaCore

@MainActor
@Observable
final class HostEngine {
    var isListening = false
    var port: UInt16 = FramedConnection.defaultPort
    var passcode: String
    var tailscaleIP: String = "検出中..."
    var hasScreenRecordingPermission = false
    var hasAccessibilityPermission = false

    var connectedClientName: String?
    var statusText: String = "待機中"
    var lastError: String?

    var captureWidth: Int = 0
    var captureHeight: Int = 0
    var currentBitrateBps: Int = 0
    var encodedFps: Double = 0
    var activeCodec: VideoCodecType = .hevc
    var virtualDisplayActive: Bool = false
    var audioActive: Bool = false
    var launchAtLogin: Bool = false
    var availableDisplays: [DisplayInfo] = []
    var activeDisplayID: UInt32 = CGMainDisplayID()

    private var listener: NWListener?
    private let listenerQueue = DispatchQueue(label: "org.kagamina.listener", qos: .userInteractive)

    private var activeConnection: FramedConnection?
    private var isAuthenticated = false
    private var currentConfig: StreamConfigMessage?

    private final class FastHostState: @unchecked Sendable {
        struct PendingCapture {
            let pixelBuffer: CVPixelBuffer
            let pts: CMTime
            let dur: CMTime
            let captureMs: UInt32
        }

        private let lock = NSLock()
        private var authenticated = false
        private var encodedFrames = 0
        private var latestPendingCapture: PendingCapture?

        var isAuthenticated: Bool {
            get { lock.lock(); defer { lock.unlock() }; return authenticated }
            set { lock.lock(); authenticated = newValue; lock.unlock() }
        }

        func incrementFrames() {
            lock.lock()
            encodedFrames += 1
            lock.unlock()
        }

        func takeFrames() -> Int {
            lock.lock()
            let v = encodedFrames
            encodedFrames = 0
            lock.unlock()
            return v
        }

        func storePendingCapture(_ cap: PendingCapture) {
            lock.lock()
            latestPendingCapture = cap
            lock.unlock()
        }

        func takePendingCapture() -> PendingCapture? {
            lock.lock()
            let v = latestPendingCapture
            latestPendingCapture = nil
            lock.unlock()
            return v
        }

        func clearPendingCapture() {
            lock.lock()
            latestPendingCapture = nil
            lock.unlock()
        }
    }

    private let fastState = FastHostState()
    private let captureEngine = ScreenCaptureEngine()
    private let inputInjector = InputInjector()
    private let virtualDisplayManager = VirtualDisplayManager()
    private var videoEncoder: VideoEncoder?

    private var lastStatsDate = Date()
    private var lastCongestionDate = Date.distantPast
    private var statusTimer: Timer?
    private var clipboardTimer: Timer?
    private var lastPasteboardChangeCount: Int = NSPasteboard.general.changeCount
    private var lastSyncedClipboardText: String?
    private var sleepAssertionID: IOPMAssertionID = 0
    private var isHoldingSleepAssertion = false

    private static let passcodeKey = "Kagamina.HostPasscode"

    init() {
        if let saved = UserDefaults.standard.string(forKey: Self.passcodeKey), saved.count >= 4 {
            self.passcode = saved
        } else {
            let generated = String(format: "%06d", Int.random(in: 100000...999999))
            UserDefaults.standard.set(generated, forKey: Self.passcodeKey)
            self.passcode = generated
        }
        refreshPermissions()
        refreshTailscaleIP()
        refreshLaunchAtLogin()
        refreshDisplays()
        startListening()
    }

    func refreshLaunchAtLogin() {
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            refreshLaunchAtLogin()
            lastError = nil
        } catch {
            refreshLaunchAtLogin()
            lastError = "ログイン時起動の設定に失敗: \(error.localizedDescription)"
        }
    }

    func refreshDisplays() {
        let mainID = CGMainDisplayID()
        var list: [DisplayInfo] = []
        for (idx, screen) in NSScreen.screens.enumerated() {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
                continue
            }
            let name = screen.localizedName.isEmpty ? "Display \(idx + 1)" : screen.localizedName
            let w = Int(CGDisplayPixelsWide(id))
            let h = Int(CGDisplayPixelsHigh(id))
            list.append(DisplayInfo(id: id, name: name, width: w, height: h, isMain: id == mainID))
        }
        availableDisplays = list
    }

    func switchDisplay(to displayID: UInt32) {
        guard isAuthenticated, let conn = activeConnection, var config = currentConfig else { return }
        config.useVirtualDisplay = false
        config.displayID = displayID
        startStreaming(with: config, on: conn)
    }

    func regeneratePasscode() {
        let generated = String(format: "%06d", Int.random(in: 100000...999999))
        passcode = generated
        UserDefaults.standard.set(generated, forKey: Self.passcodeKey)
        if isListening {
            stopListening()
            startListening()
        }
    }

    func refreshPermissions() {
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
        hasAccessibilityPermission = AXIsProcessTrusted()
    }

    func requestScreenRecordingPermission() {
        _ = CGRequestScreenCaptureAccess()
        refreshPermissions()
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func refreshTailscaleIP() {
        var address = "未検出 (LAN IP を確認)"
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            defer { freeifaddrs(ifaddr) }
            var ptr: UnsafeMutablePointer<ifaddrs>? = first
            while let current = ptr {
                defer { ptr = current.pointee.ifa_next }
                guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostname)
                    // Tailscale CGNAT range 100.64.0.0/10
                    if ip.hasPrefix("100.") {
                        address = ip
                        break
                    } else if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") {
                        if address.hasPrefix("未検出") {
                            address = ip
                        }
                    }
                }
            }
        }
        tailscaleIP = address
    }

    func startListening() {
        guard !isListening else { return }
        lastError = nil
        refreshPermissions()
        refreshTailscaleIP()

        do {
            let params = FramedConnection.makeLowLatencyParameters(passcode: passcode)
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
            let newListener = try NWListener(using: params, on: nwPort)
            let serviceName = Host.current().localizedName ?? "Mac"
            newListener.service = NWListener.Service(name: serviceName, type: FramedConnection.bonjourServiceType)

            newListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isListening = true
                        self.statusText = "接続待機中 (:\(self.port))"
                    case .failed(let err):
                        self.isListening = false
                        self.lastError = "リスナーエラー: \(err.localizedDescription)"
                        self.statusText = "停止中"
                    case .cancelled:
                        self.isListening = false
                        self.statusText = "停止中"
                    default:
                        break
                    }
                }
            }

            newListener.newConnectionHandler = { [weak self] nwConn in
                Task { @MainActor in
                    self?.acceptConnection(nwConn)
                }
            }

            newListener.start(queue: listenerQueue)
            self.listener = newListener
        } catch {
            lastError = "起動失敗: \(error.localizedDescription)"
        }
    }

    func stopListening() {
        disconnectClient()
        listener?.cancel()
        listener = nil
        isListening = false
        statusText = "停止中"
    }

    func disconnectClient() {
        releaseSleepAssertion()
        statusTimer?.invalidate()
        statusTimer = nil
        clipboardTimer?.invalidate()
        clipboardTimer = nil

        activeConnection?.cancel()
        activeConnection = nil
        isAuthenticated = false
        fastState.isAuthenticated = false
        connectedClientName = nil
        currentConfig = nil

        videoEncoder?.invalidate()
        videoEncoder = nil

        let engine = captureEngine
        Task {
            await engine.stop()
        }

        virtualDisplayManager.destroyDisplay()
        virtualDisplayActive = false
        audioActive = false
        encodedFps = 0
        currentBitrateBps = 0
        captureWidth = 0
        captureHeight = 0

        if isListening {
            statusText = "接続待機中 (:\(port))"
        }
    }

    private func acceptConnection(_ nwConn: NWConnection) {
        // Single-owner dedicated host: replace existing client cleanly
        disconnectClient()

        let framed = FramedConnection(connection: nwConn, queueLabel: "org.kagamina.host.client")
        self.activeConnection = framed
        self.isAuthenticated = false
        self.fastState.isAuthenticated = false
        self.statusText = "ハンドシェイク中..."

        framed.onStateChange = { [weak self] state in
            Task { @MainActor in
                guard let self, self.activeConnection === framed else { return }
                switch state {
                case .failed(let err):
                    self.lastError = "切断: \(err.localizedDescription)"
                    self.disconnectClient()
                case .cancelled:
                    self.disconnectClient()
                default:
                    break
                }
            }
        }

        framed.onVideoBackpressure = { [weak self] _ in
            Task { @MainActor in
                self?.handleCongestion()
            }
        }

        let injector = self.inputInjector
        let stateBox = self.fastState
        framed.onFrame = { [weak self, weak framed] frame in
            guard let framed else { return }
            // Fast-path high-frequency input & ping directly on the userInteractive network queue
            switch frame.header.type {
            case .inputBinary:
                if stateBox.isAuthenticated, let pkt = BinaryInputPacket.decode(from: frame.payload) {
                    injector.handleBinary(pkt)
                }
                return
            case .inputEvent:
                if stateBox.isAuthenticated, let input = try? JSONDecoder().decode(RemoteInputEvent.self, from: frame.payload) {
                    injector.handle(input)
                }
                return
            case .ping:
                if stateBox.isAuthenticated {
                    framed.sendRaw(type: .pong, flags: frame.header.flags, timestampMs: frame.header.timestampMs, payload: frame.payload)
                }
                return
            default:
                break
            }

            Task { @MainActor in
                guard let self, self.activeConnection === framed else { return }
                self.handleFrame(frame, from: framed)
            }
        }

        framed.start()
    }

    private func handleFrame(_ frame: WireFrame, from conn: FramedConnection) {
        switch frame.header.type {
        case .authHello:
            guard let hello = try? JSONDecoder().decode(AuthHelloMessage.self, from: frame.payload) else {
                conn.cancel()
                return
            }
            if hello.passcode == passcode {
                isAuthenticated = true
                fastState.isAuthenticated = true
                connectedClientName = hello.clientName
                statusText = "\(hello.clientName) と接続中"
                lastError = nil
                acquireSleepAssertion()

                refreshDisplays()
                let mainBounds = CGDisplayBounds(CGMainDisplayID())
                let result = AuthResultMessage(
                    accepted: true,
                    hostName: Host.current().localizedName ?? "Mac",
                    displayWidth: Int(mainBounds.width),
                    displayHeight: Int(mainBounds.height),
                    displays: availableDisplays
                )
                conn.sendJSON(result, type: .authResult)
                startTimers()
            } else {
                let result = AuthResultMessage(
                    accepted: false,
                    reason: "パスコードが一致しません。",
                    hostName: Host.current().localizedName ?? "Mac"
                )
                conn.sendJSON(result, type: .authResult)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                    conn.cancel()
                }
            }

        case .streamConfig:
            guard isAuthenticated,
                  let config = try? JSONDecoder().decode(StreamConfigMessage.self, from: frame.payload) else {
                return
            }
            startStreaming(with: config, on: conn)

        case .inputEvent:
            guard isAuthenticated,
                  let input = try? JSONDecoder().decode(RemoteInputEvent.self, from: frame.payload) else {
                return
            }
            inputInjector.handle(input)

        case .clipboardSync:
            guard isAuthenticated,
                  let clip = try? JSONDecoder().decode(ClipboardSyncMessage.self, from: frame.payload) else {
                return
            }
            applyIncomingClipboard(clip.text)

        case .ping:
            guard isAuthenticated else { return }
            conn.sendRaw(type: .pong, flags: frame.header.flags, timestampMs: frame.header.timestampMs, payload: frame.payload)

        case .requestKeyframe:
            guard isAuthenticated else { return }
            videoEncoder?.requestKeyframeAndReencode()

        default:
            break
        }
    }

    private func startStreaming(with config: StreamConfigMessage, on conn: FramedConnection) {
        // Live in-place update when display, resolution, and codec are unchanged (avoids restarting SCStream/VT).
        if let prev = self.currentConfig,
           let encoder = self.videoEncoder,
           prev.width == config.width,
           prev.height == config.height,
           prev.codec == config.codec,
           prev.useVirtualDisplay == config.useVirtualDisplay,
           prev.displayID == config.displayID {
            self.currentConfig = config
            self.currentBitrateBps = config.bitrateBps
            self.audioActive = config.enableAudio
            encoder.updateBitrate(config.bitrateBps)
            encoder.updateExpectedFrameRate(config.fps)
            let engine = captureEngine
            Task {
                try? await engine.updateLive(fps: config.fps, enableAudio: config.enableAudio)
                await MainActor.run {
                    self.sendHostStatus()
                }
            }
            return
        }

        self.currentConfig = config
        self.currentBitrateBps = config.bitrateBps
        self.lastError = nil
        self.fastState.clearPendingCapture()

        var preferredDisplayID: CGDirectDisplayID? = nil
        var createdNewVirtualDisplay = false
        if config.useVirtualDisplay {
            // Create logical HiDPI virtual display matching requested aspect ratio
            let logicalW = max(960, config.width / 2)
            let logicalH = max(540, config.height / 2)
            if let vID = virtualDisplayManager.createDisplay(width: logicalW, height: logicalH, hiDPI: true) {
                preferredDisplayID = vID
                virtualDisplayActive = true
                createdNewVirtualDisplay = true
            } else {
                virtualDisplayActive = false
            }
        } else {
            virtualDisplayManager.destroyDisplay()
            virtualDisplayActive = false
            if let reqID = config.displayID, reqID != 0 {
                preferredDisplayID = CGDirectDisplayID(reqID)
            }
        }

        let engine = captureEngine
        Task {
            do {
                if createdNewVirtualDisplay {
                    // Brief settle delay only when a brand-new virtual display was registered with WindowServer
                    try? await Task.sleep(nanoseconds: 350_000_000)
                }

                let started = try await engine.start(
                    preferredDisplayID: preferredDisplayID,
                    targetWidth: config.width,
                    targetHeight: config.height,
                    fps: config.fps,
                    enableAudio: config.enableAudio
                )

                await MainActor.run {
                    self.captureWidth = started.width
                    self.captureHeight = started.height
                    self.audioActive = config.enableAudio
                    self.activeDisplayID = started.displayID
                    self.refreshDisplays()
                    self.inputInjector.setTargetDisplay(started.displayID)

                    do {
                        self.videoEncoder?.invalidate()
                        let prioritizeSpeed = config.fps <= 30 || config.bitrateBps <= 6_000_000
                        let encoder = try VideoEncoder(
                            width: started.width,
                            height: started.height,
                            fps: config.fps,
                            bitrateBps: config.bitrateBps,
                            codec: config.codec,
                            prioritizeSpeed: prioritizeSpeed
                        )
                        self.activeCodec = encoder.activeCodec

                        let stateBox = self.fastState
                        encoder.onEncodedPacket = { [weak conn] packet, isKeyframe, codec, tsMs in
                            guard let conn else { return }
                            var flags: VideoFrameFlags = []
                            if isKeyframe { flags.insert(.keyframe) }
                            if codec == .hevc { flags.insert(.isHEVC) }
                            let payload = packet.encode()
                            // Never drop already-encoded P-frames over TCP, otherwise the decoder loses its reference chain.
                            conn.sendRaw(
                                type: .videoFrame,
                                flags: flags.rawValue,
                                timestampMs: tsMs,
                                payload: payload,
                                dropIfCongested: false
                            )
                            stateBox.incrementFrames()
                        }

                        self.videoEncoder = encoder

                        let maxPendingBytes = max(config.bitrateBps / 4, 512_000)
                        conn.onVideoSendCompleted = { [weak encoder, weak conn] in
                            guard let encoder, let conn else { return }
                            if conn.pendingVideoFrames < 3 && conn.pendingVideoBytes < maxPendingBytes,
                               let pending = stateBox.takePendingCapture() {
                                encoder.encode(
                                    pixelBuffer: pending.pixelBuffer,
                                    presentationTimeStamp: pending.pts,
                                    duration: pending.dur,
                                    captureMs: pending.captureMs
                                )
                            }
                        }

                        engine.onVideoFrame = { [weak self, weak encoder, weak conn] pixelBuffer, pts, dur, captureMs in
                            guard let encoder, let conn else { return }
                            // Replaceable latest-frame slot: never permanently drop the final update during congestion.
                            if conn.pendingVideoFrames >= 3 || conn.pendingVideoBytes >= maxPendingBytes {
                                stateBox.storePendingCapture(.init(pixelBuffer: pixelBuffer, pts: pts, dur: dur, captureMs: captureMs))
                                Task { @MainActor in
                                    self?.handleCongestion()
                                }
                                return
                            }
                            stateBox.clearPendingCapture()
                            encoder.encode(pixelBuffer: pixelBuffer, presentationTimeStamp: pts, duration: dur, captureMs: captureMs)
                        }

                        engine.onAudioPacket = { [weak conn] audioPacket in
                            conn?.sendRaw(type: .audioFrame, payload: audioPacket.encode())
                        }

                        engine.onStreamError = { [weak self] err in
                            Task { @MainActor in
                                self?.lastError = "キャプチャ停止: \(err.localizedDescription)"
                            }
                        }

                        self.sendHostStatus()
                    } catch {
                        self.lastError = "エンコーダー初期化エラー: \(error.localizedDescription)"
                    }
                }
            } catch {
                await MainActor.run {
                    self.lastError = "画面キャプチャ開始失敗: \(error.localizedDescription)"
                    self.refreshPermissions()
                }
            }
        }
    }

    // MARK: - Adaptive Bitrate Control (ABR)

    private func handleCongestion() {
        guard let config = currentConfig, config.adaptiveBitrate else { return }
        let now = Date()
        guard now.timeIntervalSince(lastCongestionDate) >= 1.2 else { return }
        lastCongestionDate = now

        let reduced = max(config.minBitrateBps, Int(Double(currentBitrateBps) * 0.75))
        if reduced != currentBitrateBps {
            currentBitrateBps = reduced
            videoEncoder?.updateBitrate(reduced)
            sendHostStatus()
        }
    }

    private func maybeRecoverBitrate() {
        guard let config = currentConfig, config.adaptiveBitrate else { return }
        guard Date().timeIntervalSince(lastCongestionDate) >= 4.0 else { return }
        guard (activeConnection?.pendingVideoFrames ?? 0) <= 1 else { return }
        guard currentBitrateBps < config.bitrateBps else { return }

        let stepped = min(config.bitrateBps, Int(Double(currentBitrateBps) * 1.15))
        if stepped != currentBitrateBps {
            currentBitrateBps = stepped
            videoEncoder?.updateBitrate(stepped)
        }
    }

    // MARK: - Timers & Clipboard

    private func startTimers() {
        lastStatsDate = Date()
        _ = fastState.takeFrames()

        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let now = Date()
                let elapsed = max(now.timeIntervalSince(self.lastStatsDate), 0.1)
                self.encodedFps = Double(self.fastState.takeFrames()) / elapsed
                self.lastStatsDate = now
                self.maybeRecoverBitrate()
                self.sendHostStatus()
            }
        }

        lastPasteboardChangeCount = NSPasteboard.general.changeCount
        clipboardTimer?.invalidate()
        clipboardTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollMacClipboard()
            }
        }
    }

    private func sendHostStatus() {
        guard isAuthenticated, let conn = activeConnection else { return }
        let status = HostStatusMessage(
            captureWidth: captureWidth,
            captureHeight: captureHeight,
            currentBitrateBps: currentBitrateBps,
            encodedFps: encodedFps,
            codec: activeCodec,
            virtualDisplayActive: virtualDisplayActive,
            audioActive: audioActive,
            activeDisplayID: activeDisplayID,
            displays: availableDisplays
        )
        conn.sendJSON(status, type: .hostStatus)
    }

    private func pollMacClipboard() {
        guard isAuthenticated, let conn = activeConnection else { return }
        let pb = NSPasteboard.general
        guard pb.changeCount != lastPasteboardChangeCount else { return }
        lastPasteboardChangeCount = pb.changeCount
        guard let text = pb.string(forType: .string), !text.isEmpty, text != lastSyncedClipboardText else { return }
        lastSyncedClipboardText = text
        conn.sendJSON(ClipboardSyncMessage(text: text), type: .clipboardSync)
    }

    private func applyIncomingClipboard(_ text: String) {
        lastSyncedClipboardText = text
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        lastPasteboardChangeCount = pb.changeCount
    }

    // MARK: - Sleep Prevention (IOPMAssertion)

    private func acquireSleepAssertion() {
        guard !isHoldingSleepAssertion else { return }
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Kagamina active remote desktop session" as CFString,
            &id
        )
        if result == kIOReturnSuccess {
            sleepAssertionID = id
            isHoldingSleepAssertion = true
        }
    }

    private func releaseSleepAssertion() {
        guard isHoldingSleepAssertion else { return }
        IOPMAssertionRelease(sleepAssertionID)
        sleepAssertionID = 0
        isHoldingSleepAssertion = false
    }

    var pairingURLString: String? {
        guard !tailscaleIP.isEmpty, !tailscaleIP.hasPrefix("未検出"), !tailscaleIP.hasPrefix("検出中") else {
            return nil
        }
        var components = URLComponents()
        components.scheme = "kagamina"
        components.host = "connect"
        components.queryItems = [
            URLQueryItem(name: "host", value: tailscaleIP),
            URLQueryItem(name: "port", value: "\(port)"),
            URLQueryItem(name: "passcode", value: passcode),
            URLQueryItem(name: "name", value: Host.current().localizedName ?? "Mac")
        ]
        return components.string
    }
}
