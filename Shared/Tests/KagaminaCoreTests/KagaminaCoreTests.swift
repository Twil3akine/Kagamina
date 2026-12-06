import Foundation
import Testing
import Network
@testable import KagaminaCore

@Test func wireFrameHeaderRoundTrip() {
    let payload = Data([0xDE, 0xAD, 0xBE, 0xEF])
    let header = WireFrameHeader(
        type: .videoFrame,
        flags: VideoFrameFlags([.keyframe, .isHEVC]).rawValue,
        sequence: 42,
        timestampMs: 123_456,
        payloadLength: UInt32(payload.count)
    )
    let serialized = WireFrame(header: header, payload: payload).serialize()
    #expect(serialized.count == WireFrameHeader.byteSize + payload.count)

    let decoded = WireFrameHeader.decode(from: serialized)
    #expect(decoded != nil)
    #expect(decoded?.type == .videoFrame)
    #expect(decoded?.flags == header.flags)
    #expect(decoded?.sequence == 42)
    #expect(decoded?.timestampMs == 123_456)
    #expect(decoded?.payloadLength == 4)
}

@Test func binaryInputPacketRoundTrip() {
    let move = BinaryInputPacket.mouseMoveRelative(dx: -12.5, dy: 34.25)
    let decodedMove = BinaryInputPacket.decode(from: move.encode())
    #expect(decodedMove?.opcode == .mouseMoveRelative)
    #expect(decodedMove?.val1 == -12.5)
    #expect(decodedMove?.val2 == 34.25)

    let scroll = BinaryInputPacket.scroll(dx: 1.5, dy: -8.0, phase: .changed, momentum: .continued)
    let decodedScroll = BinaryInputPacket.decode(from: scroll.encode())
    #expect(decodedScroll?.opcode == .scroll)
    #expect(decodedScroll?.arg1 == BinaryInputPacket.ScrollPhase.changed.rawValue)
    #expect(decodedScroll?.arg2 == BinaryInputPacket.MomentumPhase.continued.rawValue)
    #expect(decodedScroll?.val1 == 1.5)
    #expect(decodedScroll?.val2 == -8.0)
}

@Test func videoAndAudioPacketRoundTrip() {
    let vp = VideoPacket(parameterSets: [Data([1, 2, 3]), Data([4, 5])], sampleData: Data([9, 8, 7, 6]))
    let decodedVP = VideoPacket.decode(from: vp.encode())
    #expect(decodedVP?.parameterSets.count == 2)
    #expect(decodedVP?.parameterSets[0] == Data([1, 2, 3]))
    #expect(decodedVP?.sampleData == Data([9, 8, 7, 6]))

    let ap = AudioPacket(sampleRate: 48_000, channels: 2, bitsPerSample: 16, codec: .pcmInt16, pcmData: Data([0, 1, 2, 3]))
    let decodedAP = AudioPacket.decode(from: ap.encode())
    #expect(decodedAP?.sampleRate == 48_000)
    #expect(decodedAP?.channels == 2)
    #expect(decodedAP?.codec == .pcmInt16)
    #expect(decodedAP?.pcmData == Data([0, 1, 2, 3]))

    let aac = AudioPacket(sampleRate: 48_000, channels: 2, bitsPerSample: 16, codec: .aacLC, pcmData: Data([0x21, 0x10, 0x04]))
    let decodedAAC = AudioPacket.decode(from: aac.encode())
    #expect(decodedAAC?.codec == .aacLC)
    #expect(decodedAAC?.pcmData == Data([0x21, 0x10, 0x04]))

    #expect(QualityPreset.powerSaver.fps == 30)
    #expect(QualityPreset.powerSaver.width == 1920)
    #expect(QualityPreset.powerSaver.targetBitrateBps == 4_500_000)

    #expect(QualityPreset.retina.fps == 60)
    #expect(QualityPreset.retina.width == 3072)
    #expect(QualityPreset.retina.targetBitrateBps == 24_000_000)
}

@Test func tlsPSKLoopbackRoundTrip() async throws {
    let passcode = "849201"
    let serverParams = FramedConnection.makeLowLatencyParameters(passcode: passcode)
    let listener = try NWListener(using: serverParams, on: .any)
    let queue = DispatchQueue(label: "org.kagamina.test.tls")

    let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { cont in
        final class Box: @unchecked Sendable { var resumed = false }
        let box = Box()
        listener.stateUpdateHandler = { state in
            guard !box.resumed else { return }
            switch state {
            case .ready:
                if let p = listener.port {
                    box.resumed = true
                    cont.resume(returning: p)
                }
            case .failed(let err):
                box.resumed = true
                cont.resume(throwing: err)
            default:
                break
            }
        }
        listener.newConnectionHandler = { nwConn in
            let serverConn = FramedConnection(connection: nwConn, queueLabel: "org.kagamina.test.server")
            serverConn.onFrame = { frame in
                if frame.header.type == .ping {
                    serverConn.sendRaw(type: .pong, payload: frame.payload)
                }
            }
            serverConn.start()
        }
        listener.start(queue: queue)
    }

    defer { listener.cancel() }

    let clientParams = FramedConnection.makeLowLatencyParameters(passcode: passcode)
    let nwClient = NWConnection(host: "127.0.0.1", port: port, using: clientParams)
    let client = FramedConnection(connection: nwClient, queueLabel: "org.kagamina.test.client")
    defer { client.cancel() }

    let expectedPayload = Data("hello-tls-psk".utf8)
    let received: Data = try await withCheckedThrowingContinuation { cont in
        final class Box: @unchecked Sendable { var resumed = false }
        let box = Box()

        client.onStateChange = { state in
            switch state {
            case .ready:
                client.sendRaw(type: .ping, payload: expectedPayload)
            case .failed(let err):
                if !box.resumed {
                    box.resumed = true
                    cont.resume(throwing: err)
                }
            default:
                break
            }
        }
        client.onFrame = { frame in
            if frame.header.type == .pong && !box.resumed {
                box.resumed = true
                cont.resume(returning: frame.payload)
            }
        }
        client.start()
    }

    #expect(received == expectedPayload)
}

@Test func tlsPSKWrongPasscodeRejected() async throws {
    let serverParams = FramedConnection.makeLowLatencyParameters(passcode: "111111")
    let listener = try NWListener(using: serverParams, on: .any)
    let queue = DispatchQueue(label: "org.kagamina.test.tls.reject")

    let port: NWEndpoint.Port = try await withCheckedThrowingContinuation { cont in
        final class Box: @unchecked Sendable { var resumed = false }
        let box = Box()
        listener.stateUpdateHandler = { state in
            guard !box.resumed else { return }
            switch state {
            case .ready:
                if let p = listener.port {
                    box.resumed = true
                    cont.resume(returning: p)
                }
            case .failed(let err):
                box.resumed = true
                cont.resume(throwing: err)
            default:
                break
            }
        }
        listener.newConnectionHandler = { nwConn in
            let serverConn = FramedConnection(connection: nwConn, queueLabel: "org.kagamina.test.reject.server")
            serverConn.start()
        }
        listener.start(queue: queue)
    }

    defer { listener.cancel() }

    let wrongClientParams = FramedConnection.makeLowLatencyParameters(passcode: "999999")
    let nwClient = NWConnection(host: "127.0.0.1", port: port, using: wrongClientParams)
    let client = FramedConnection(connection: nwClient, queueLabel: "org.kagamina.test.reject.client")
    defer { client.cancel() }

    let handshakeRejected: Bool = await withCheckedContinuation { cont in
        final class Box: @unchecked Sendable { var resumed = false }
        let box = Box()
        client.onStateChange = { state in
            guard !box.resumed else { return }
            switch state {
            case .ready:
                box.resumed = true
                cont.resume(returning: false)
            case .failed, .cancelled, .waiting:
                box.resumed = true
                cont.resume(returning: true)
            default:
                break
            }
        }
        client.start()
    }

    #expect(handshakeRejected == true)
}
