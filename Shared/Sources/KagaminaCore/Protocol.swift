import Foundation

public enum FrameType: UInt8, Sendable {
    case authHello       = 0x01
    case authResult      = 0x02
    case streamConfig    = 0x03
    case videoFrame      = 0x04
    case audioFrame      = 0x05
    case inputEvent      = 0x06
    case clipboardSync   = 0x07
    case ping            = 0x08
    case pong            = 0x09
    case requestKeyframe = 0x0A
    case hostStatus      = 0x0B
    case inputBinary     = 0x0C
}

public struct VideoFrameFlags: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let keyframe = VideoFrameFlags(rawValue: 1 << 0)
    public static let isHEVC   = VideoFrameFlags(rawValue: 1 << 1)
}

/// 12-byte big-endian binary header:
/// [0]: FrameType (UInt8)
/// [1]: Flags (UInt8)
/// [2..3]: Sequence (UInt16)
/// [4..7]: TimestampMs (UInt32, relative monotonic ms)
/// [8..11]: PayloadLength (UInt32)
public struct WireFrameHeader: Sendable {
    public static let byteSize = 12
    public static let maxPayloadBytes: UInt32 = 16 * 1024 * 1024

    public let type: FrameType
    public let flags: UInt8
    public let sequence: UInt16
    public let timestampMs: UInt32
    public let payloadLength: UInt32

    public init(
        type: FrameType,
        flags: UInt8 = 0,
        sequence: UInt16 = 0,
        timestampMs: UInt32 = 0,
        payloadLength: UInt32
    ) {
        self.type = type
        self.flags = flags
        self.sequence = sequence
        self.timestampMs = timestampMs
        self.payloadLength = payloadLength
    }

    public func encode() -> Data {
        var data = Data(capacity: Self.byteSize)
        data.append(type.rawValue)
        data.append(flags)
        var seqBE = sequence.bigEndian
        var tsBE = timestampMs.bigEndian
        var lenBE = payloadLength.bigEndian
        withUnsafeBytes(of: &seqBE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &tsBE) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: &lenBE) { data.append(contentsOf: $0) }
        return data
    }

    public static func decode(from data: Data) -> WireFrameHeader? {
        guard data.count >= byteSize else { return nil }
        return data.withUnsafeBytes { raw -> WireFrameHeader? in
            let bytes = raw.bindMemory(to: UInt8.self)
            guard let type = FrameType(rawValue: bytes[0]) else { return nil }
            let flags = bytes[1]
            let seq = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
            let ts = (UInt32(bytes[4]) << 24)
                | (UInt32(bytes[5]) << 16)
                | (UInt32(bytes[6]) << 8)
                | UInt32(bytes[7])
            let len = (UInt32(bytes[8]) << 24)
                | (UInt32(bytes[9]) << 16)
                | (UInt32(bytes[10]) << 8)
                | UInt32(bytes[11])
            guard len <= maxPayloadBytes else { return nil }
            return WireFrameHeader(
                type: type,
                flags: flags,
                sequence: seq,
                timestampMs: ts,
                payloadLength: len
            )
        }
    }
}

public struct WireFrame: Sendable {
    public let header: WireFrameHeader
    public let payload: Data

    public init(header: WireFrameHeader, payload: Data) {
        self.header = header
        self.payload = payload
    }

    public func serialize() -> Data {
        var out = Data(capacity: WireFrameHeader.byteSize + payload.count)
        out.append(header.type.rawValue)
        out.append(header.flags)
        var seqBE = header.sequence.bigEndian
        var tsBE = header.timestampMs.bigEndian
        var lenBE = header.payloadLength.bigEndian
        withUnsafeBytes(of: &seqBE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &tsBE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }
}

/// Video payload envelope:
/// [0]: parameterSetCount (UInt8) — 0 for non-keyframes, 2 (SPS+PPS) for H264 keyframe, 3 (VPS+SPS+PPS) for HEVC keyframe
/// For each paramSet: [length: UInt16 BE][bytes]
/// Remaining bytes: AVCC/HVCC 4-byte length-prefixed NALU stream (directly consumable by VideoToolbox)
public struct VideoPacket: Sendable {
    public let parameterSets: [Data]
    public let sampleData: Data

    public init(parameterSets: [Data], sampleData: Data) {
        self.parameterSets = parameterSets
        self.sampleData = sampleData
    }

    public func encode() -> Data {
        var total = 1 + sampleData.count
        for ps in parameterSets { total += 2 + ps.count }
        var out = Data(capacity: total)
        out.append(UInt8(min(parameterSets.count, 255)))
        for ps in parameterSets.prefix(255) {
            var lenBE = UInt16(ps.count).bigEndian
            withUnsafeBytes(of: &lenBE) { out.append(contentsOf: $0) }
            out.append(ps)
        }
        out.append(sampleData)
        return out
    }

    public static func decode(from data: Data) -> VideoPacket? {
        guard !data.isEmpty else { return nil }
        var offset = 0
        let count = Int(data[offset])
        offset += 1

        var sets: [Data] = []
        sets.reserveCapacity(count)
        for _ in 0..<count {
            guard offset + 2 <= data.count else { return nil }
            let len = (Int(data[offset]) << 8) | Int(data[offset + 1])
            offset += 2
            guard offset + len <= data.count else { return nil }
            sets.append(data.subdata(in: offset..<(offset + len)))
            offset += len
        }
        let sample = data.subdata(in: offset..<data.count)
        return VideoPacket(parameterSets: sets, sampleData: sample)
    }
}

public enum AudioCodecType: UInt8, Sendable {
    case pcmInt16 = 0
    case aacLC    = 1
}

/// Audio packet header (8 bytes):
/// [0..3]: sampleRate (UInt32 BE)
/// [4]: channels (UInt8)
/// [5]: bitsPerSample (UInt8, 16 for Int16 PCM / AAC-LC)
/// [6]: codec (UInt8, 0 = pcmInt16, 1 = aacLC)
/// [7]: reserved (UInt8)
/// Remaining bytes: interleaved Int16 PCM samples or single raw AAC-LC access unit
public struct AudioPacket: Sendable {
    public static let headerSize = 8

    public let sampleRate: UInt32
    public let channels: UInt8
    public let bitsPerSample: UInt8
    public let codec: AudioCodecType
    public let pcmData: Data

    public init(
        sampleRate: UInt32 = 48_000,
        channels: UInt8 = 2,
        bitsPerSample: UInt8 = 16,
        codec: AudioCodecType = .pcmInt16,
        pcmData: Data
    ) {
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitsPerSample = bitsPerSample
        self.codec = codec
        self.pcmData = pcmData
    }

    public func encode() -> Data {
        var out = Data(capacity: Self.headerSize + pcmData.count)
        var srBE = sampleRate.bigEndian
        withUnsafeBytes(of: &srBE) { out.append(contentsOf: $0) }
        out.append(channels)
        out.append(bitsPerSample)
        out.append(codec.rawValue)
        out.append(0)
        out.append(pcmData)
        return out
    }

    public static func decode(from data: Data) -> AudioPacket? {
        guard data.count >= headerSize else { return nil }
        let sr = (UInt32(data[0]) << 24)
            | (UInt32(data[1]) << 16)
            | (UInt32(data[2]) << 8)
            | UInt32(data[3])
        let ch = data[4]
        let bps = data[5]
        let codec = AudioCodecType(rawValue: data[6]) ?? .pcmInt16
        let pcm = data.subdata(in: headerSize..<data.count)
        return AudioPacket(sampleRate: sr, channels: ch, bitsPerSample: bps, codec: codec, pcmData: pcm)
    }
}

/// Ultra-low-latency 12-byte fixed binary packet for high-frequency pointer & scroll events.
/// Eliminates JSON allocation/parsing on the 120Hz touch/scroll path.
/// Layout (12 bytes):
/// [0]: opcode (1=moveRel, 2=moveAbs, 3=mouseButton, 4=mouseClick, 5=scroll)
/// [1]: arg1 (button or scrollPhase: 0=none, 1=began, 2=changed, 3=ended)
/// [2]: arg2 (isDown/clickCount or momentumPhase: 0=none, 1=began, 2=continue, 3=ended)
/// [3]: reserved
/// [4..7]: val1 (Float32 bitPattern BE)
/// [8..11]: val2 (Float32 bitPattern BE)
public struct BinaryInputPacket: Sendable {
    public static let byteSize = 12

    public enum Opcode: UInt8, Sendable {
        case mouseMoveRelative = 1
        case mouseMoveAbsolute = 2
        case mouseButton       = 3
        case mouseClick        = 4
        case scroll            = 5
    }

    public enum ScrollPhase: UInt8, Sendable {
        case none     = 0
        case began    = 1
        case changed  = 2
        case ended    = 3
    }

    public enum MomentumPhase: UInt8, Sendable {
        case none      = 0
        case began     = 1
        case continued = 2
        case ended     = 3
    }

    public let opcode: Opcode
    public let arg1: UInt8
    public let arg2: UInt8
    public let val1: Float
    public let val2: Float

    public init(opcode: Opcode, arg1: UInt8 = 0, arg2: UInt8 = 0, val1: Float = 0, val2: Float = 0) {
        self.opcode = opcode
        self.arg1 = arg1
        self.arg2 = arg2
        self.val1 = val1
        self.val2 = val2
    }

    public static func mouseMoveRelative(dx: Float, dy: Float) -> BinaryInputPacket {
        BinaryInputPacket(opcode: .mouseMoveRelative, val1: dx, val2: dy)
    }

    public static func mouseMoveAbsolute(nx: Float, ny: Float) -> BinaryInputPacket {
        BinaryInputPacket(opcode: .mouseMoveAbsolute, val1: nx, val2: ny)
    }

    public static func mouseButton(_ button: MouseButtonType, isDown: Bool) -> BinaryInputPacket {
        BinaryInputPacket(opcode: .mouseButton, arg1: button.binaryCode, arg2: isDown ? 1 : 0)
    }

    public static func mouseClick(_ button: MouseButtonType, clickCount: Int) -> BinaryInputPacket {
        BinaryInputPacket(opcode: .mouseClick, arg1: button.binaryCode, arg2: UInt8(max(1, min(clickCount, 3))))
    }

    public static func scroll(dx: Float, dy: Float, phase: ScrollPhase = .changed, momentum: MomentumPhase = .none) -> BinaryInputPacket {
        BinaryInputPacket(opcode: .scroll, arg1: phase.rawValue, arg2: momentum.rawValue, val1: dx, val2: dy)
    }

    public func encode() -> Data {
        var out = Data(capacity: Self.byteSize)
        out.append(opcode.rawValue)
        out.append(arg1)
        out.append(arg2)
        out.append(0)
        var v1 = val1.bitPattern.bigEndian
        var v2 = val2.bitPattern.bigEndian
        withUnsafeBytes(of: &v1) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &v2) { out.append(contentsOf: $0) }
        return out
    }

    public static func decode(from data: Data) -> BinaryInputPacket? {
        guard data.count >= byteSize else { return nil }
        return data.withUnsafeBytes { raw -> BinaryInputPacket? in
            let b = raw.bindMemory(to: UInt8.self)
            guard let op = Opcode(rawValue: b[0]) else { return nil }
            let bits1 = (UInt32(b[4]) << 24) | (UInt32(b[5]) << 16) | (UInt32(b[6]) << 8) | UInt32(b[7])
            let bits2 = (UInt32(b[8]) << 24) | (UInt32(b[9]) << 16) | (UInt32(b[10]) << 8) | UInt32(b[11])
            return BinaryInputPacket(
                opcode: op,
                arg1: b[1],
                arg2: b[2],
                val1: Float(bitPattern: bits1),
                val2: Float(bitPattern: bits2)
            )
        }
    }
}

public extension MouseButtonType {
    var binaryCode: UInt8 {
        switch self {
        case .left: return 0
        case .right: return 1
        case .middle: return 2
        }
    }

    static func fromBinaryCode(_ code: UInt8) -> MouseButtonType {
        switch code {
        case 1: return .right
        case 2: return .middle
        default: return .left
        }
    }
}
