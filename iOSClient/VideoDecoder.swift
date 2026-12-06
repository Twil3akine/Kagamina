import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import KagaminaCore

final class VideoDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var activeCodec: VideoCodecType = .hevc
    private var needsKeyframe = true
    private var lastKeyframeRequestNs: UInt64 = 0

    var onDecodedFrame: (@Sendable (CVPixelBuffer) -> Void)?
    var onRequestKeyframe: (@Sendable () -> Void)?

    private func requestKeyframeThrottled() {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        let shouldSend = (now - lastKeyframeRequestNs) >= 500_000_000
        if shouldSend {
            lastKeyframeRequestNs = now
        }
        lock.unlock()
        if shouldSend {
            onRequestKeyframe?()
        }
    }

    deinit {
        reset()
    }

    func reset() {
        lock.lock()
        let oldSession = session
        session = nil
        formatDescription = nil
        needsKeyframe = true
        lock.unlock()

        if let oldSession {
            VTDecompressionSessionInvalidate(oldSession)
        }
    }

    func decode(packet: VideoPacket, isKeyframe: Bool, codec: VideoCodecType) {
        lock.lock()
        if isKeyframe && !packet.parameterSets.isEmpty {
            if let newDesc = makeFormatDescription(parameterSets: packet.parameterSets, codec: codec) {
                let changed = (formatDescription == nil)
                    || (activeCodec != codec)
                    || !CMFormatDescriptionEqual(formatDescription, otherFormatDescription: newDesc)
                if changed {
                    if let old = session {
                        VTDecompressionSessionInvalidate(old)
                        session = nil
                    }
                    formatDescription = newDesc
                    activeCodec = codec
                    session = makeDecompressionSession(formatDescription: newDesc)
                }
                needsKeyframe = false
            }
        }

        guard !needsKeyframe, let s = session, let fmt = formatDescription else {
            lock.unlock()
            requestKeyframeThrottled()
            return
        }
        lock.unlock()

        guard !packet.sampleData.isEmpty else { return }

        var blockBuffer: CMBlockBuffer?
        let length = packet.sampleData.count
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: length,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: length,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return }

        let copyStatus = packet.sampleData.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: length
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = length
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: fmt,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else { return }

        let decodeFlags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression]
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            s,
            sampleBuffer: sampleBuffer,
            flags: decodeFlags,
            infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard let self else { return }
            if status == noErr, let pixelBuffer = imageBuffer {
                self.onDecodedFrame?(pixelBuffer)
            } else if status != noErr {
                self.lock.lock()
                self.needsKeyframe = true
                self.lock.unlock()
                self.requestKeyframeThrottled()
            }
        }

        if decodeStatus != noErr {
            lock.lock()
            needsKeyframe = true
            lock.unlock()
            requestKeyframeThrottled()
        }
    }

    private func makeFormatDescription(parameterSets: [Data], codec: VideoCodecType) -> CMVideoFormatDescription? {
        var formatDesc: CMVideoFormatDescription?
        let count = parameterSets.count

        if codec == .hevc {
            guard count >= 3 else { return nil }
            let sizes = parameterSets.map { $0.count }
            var pointers: [UnsafePointer<UInt8>] = []
            pointers.reserveCapacity(count)

            let status: OSStatus = parameterSets[0].withUnsafeBytes { p0 in
                parameterSets[1].withUnsafeBytes { p1 in
                    parameterSets[2].withUnsafeBytes { p2 in
                        guard let b0 = p0.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let b1 = p1.baseAddress?.assumingMemoryBound(to: UInt8.self),
                              let b2 = p2.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                            return -1
                        }
                        let ptrArray = [b0, b1, b2]
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 3,
                            parameterSetPointers: ptrArray,
                            parameterSetSizes: Array(sizes.prefix(3)),
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &formatDesc
                        )
                    }
                }
            }
            return status == noErr ? formatDesc : nil
        } else {
            guard count >= 2 else { return nil }
            let sizes = parameterSets.map { $0.count }
            let status: OSStatus = parameterSets[0].withUnsafeBytes { p0 in
                parameterSets[1].withUnsafeBytes { p1 in
                    guard let b0 = p0.baseAddress?.assumingMemoryBound(to: UInt8.self),
                          let b1 = p1.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                        return -1
                    }
                    let ptrArray = [b0, b1]
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 2,
                        parameterSetPointers: ptrArray,
                        parameterSetSizes: Array(sizes.prefix(2)),
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &formatDesc
                    )
                }
            }
            return status == noErr ? formatDesc : nil
        }
    }

    private func makeDecompressionSession(formatDescription: CMVideoFormatDescription) -> VTDecompressionSession? {
        let destAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var sessionOut: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: destAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &sessionOut
        )
        guard status == noErr, let s = sessionOut else { return nil }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        return s
    }
}
