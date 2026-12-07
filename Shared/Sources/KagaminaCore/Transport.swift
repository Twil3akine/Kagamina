import Foundation
import Network
import Security
import CryptoKit

public final class FramedConnection: @unchecked Sendable {
    public static let defaultPort: UInt16 = 48100
    public static let bonjourServiceType = "_kagamina._tcp"

    private let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()

    private var seqCounter: UInt16 = 0
    private var inFlightVideoFrames: Int = 0
    private var inFlightVideoBytes: Int = 0
    private var isClosed: Bool = false

    public var onFrame: (@Sendable (WireFrame) -> Void)?
    public var onStateChange: (@Sendable (NWConnection.State) -> Void)?
    public var onVideoBackpressure: (@Sendable (Int) -> Void)?
    public var onVideoSendCompleted: (@Sendable () -> Void)?

    public init(connection: NWConnection, queueLabel: String = "org.kagamina.conn") {
        self.connection = connection
        self.queue = DispatchQueue(label: queueLabel, qos: .userInteractive)
    }

    public static func makeLowLatencyParameters(passcode: String? = nil) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableFastOpen = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 2
        tcp.keepaliveCount = 3

        let tlsOptions: NWProtocolTLS.Options?
        if let passcode, !passcode.isEmpty {
            let tls = NWProtocolTLS.Options()
            let sec = tls.securityProtocolOptions
            sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
            sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)
            // RFC 5487 PSK AES-GCM suites (TLS_PSK_WITH_AES_256_GCM_SHA384 / AES_128_GCM_SHA256)
            if let aes256 = tls_ciphersuite_t(rawValue: 0x00A9) {
                sec_protocol_options_append_tls_ciphersuite(sec, aes256)
            }
            if let aes128 = tls_ciphersuite_t(rawValue: 0x00A8) {
                sec_protocol_options_append_tls_ciphersuite(sec, aes128)
            }

            let keyMaterial = Data("kagamina-tls-psk-v1:\(passcode)".utf8)
            let digest = SHA256.hash(data: keyMaterial)
            let keyBytes = Data(digest)
            let identityBytes = Data("kagamina-client-v1".utf8)

            let keyDispatch = keyBytes.withUnsafeBytes { DispatchData(bytes: $0) }
            let idDispatch = identityBytes.withUnsafeBytes { DispatchData(bytes: $0) }
            sec_protocol_options_add_pre_shared_key(sec, keyDispatch as __DispatchData, idDispatch as __DispatchData)
            tlsOptions = tls
        } else {
            tlsOptions = nil
        }

        let params = NWParameters(tls: tlsOptions, tcp: tcp)
        params.serviceClass = .interactiveVideo
        params.includePeerToPeer = true
        return params
    }

    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            self.onStateChange?(state)
            if case .ready = state {
                self.readNextHeader()
            }
        }
        connection.start(queue: queue)
    }

    public func cancel() {
        lock.lock()
        let already = isClosed
        isClosed = true
        lock.unlock()
        if !already {
            connection.cancel()
        }
    }

    public var pendingVideoFrames: Int {
        lock.lock()
        defer { lock.unlock() }
        return inFlightVideoFrames
    }

    public var pendingVideoBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return inFlightVideoBytes
    }

    public func sendJSON<T: Encodable>(_ value: T, type: FrameType, flags: UInt8 = 0) {
        guard let payload = try? JSONEncoder().encode(value) else { return }
        sendRaw(type: type, flags: flags, payload: payload)
    }

    public func sendRaw(
        type: FrameType,
        flags: UInt8 = 0,
        timestampMs: UInt32 = FramedConnection.monotonicMs(),
        payload: Data,
        dropIfCongested: Bool = false,
        maxInFlightVideo: Int = 3
    ) {
        lock.lock()
        if isClosed {
            lock.unlock()
            return
        }
        let payloadBytes = payload.count
        if type == .videoFrame {
            if dropIfCongested && inFlightVideoFrames >= maxInFlightVideo {
                let current = inFlightVideoFrames
                lock.unlock()
                onVideoBackpressure?(current)
                return
            }
            inFlightVideoFrames += 1
            inFlightVideoBytes += payloadBytes
        }
        seqCounter &+= 1
        let seq = seqCounter
        lock.unlock()

        let header = WireFrameHeader(
            type: type,
            flags: flags,
            sequence: seq,
            timestampMs: timestampMs,
            payloadLength: UInt32(payload.count)
        )
        let bytes = WireFrame(header: header, payload: payload).serialize()

        connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if type == .videoFrame {
                self.lock.lock()
                self.inFlightVideoFrames = max(0, self.inFlightVideoFrames - 1)
                self.inFlightVideoBytes = max(0, self.inFlightVideoBytes - payloadBytes)
                let completedCallback = self.onVideoSendCompleted
                self.lock.unlock()
                completedCallback?()
            }
            if error != nil {
                self.cancel()
            }
        })
    }

    private func readNextHeader() {
        connection.receive(minimumIncompleteLength: WireFrameHeader.byteSize, maximumLength: WireFrameHeader.byteSize) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil || isComplete {
                self.cancel()
                return
            }
            guard let data, let header = WireFrameHeader.decode(from: data) else {
                self.cancel()
                return
            }
            if header.payloadLength == 0 {
                self.onFrame?(WireFrame(header: header, payload: Data()))
                self.readNextHeader()
            } else {
                self.readPayload(for: header)
            }
        }
    }

    private func readPayload(for header: WireFrameHeader) {
        let len = Int(header.payloadLength)
        connection.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if error != nil || isComplete {
                self.cancel()
                return
            }
            guard let data, data.count == len else {
                self.cancel()
                return
            }
            self.onFrame?(WireFrame(header: header, payload: data))
            self.readNextHeader()
        }
    }

    public static func monotonicMs() -> UInt32 {
        let ns = DispatchTime.now().uptimeNanoseconds
        return UInt32(truncatingIfNeeded: ns / 1_000_000)
    }
}
