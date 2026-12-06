import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import KagaminaCore

final class VideoEncoder: @unchecked Sendable {
    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var codec: VideoCodecType
    private var width: Int32
    private var height: Int32
    private var fps: Int
    private var bitrateBps: Int
    private var forceKeyframeNext = true
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastPTS: CMTime = .zero
    private var lastDuration: CMTime = CMTime(value: 1, timescale: 60)

    var onEncodedPacket: (@Sendable (_ packet: VideoPacket, _ isKeyframe: Bool, _ codec: VideoCodecType, _ timestampMs: UInt32) -> Void)?

    init(width: Int, height: Int, fps: Int, bitrateBps: Int, codec: VideoCodecType) throws {
        self.width = Int32(max(width, 320))
        self.height = Int32(max(height, 240))
        self.fps = max(fps, 15)
        self.bitrateBps = max(bitrateBps, 500_000)
        self.codec = codec
        try createSession()
    }

    deinit {
        invalidate()
    }

    private func createSession() throws {
        let cmCodec: CMVideoCodecType = (codec == .hevc) ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264

        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true
        ]

        var createdSession: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: cmCodec,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &createdSession
        )

        if status != noErr, codec == .hevc {
            // Fallback to H.264 if HEVC session creation fails
            self.codec = .h264
            let fallbackStatus = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: width,
                height: height,
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: encoderSpec as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &createdSession
            )
            guard fallbackStatus == noErr, let s = createdSession else {
                throw NSError(domain: "VideoEncoder", code: Int(fallbackStatus), userInfo: [NSLocalizedDescriptionKey: "Failed to create VideoToolbox session (\(fallbackStatus))"])
            }
            self.session = s
        } else {
            guard status == noErr, let s = createdSession else {
                throw NSError(domain: "VideoEncoder", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Failed to create VideoToolbox session (\(status))"])
            }
            self.session = s
        }

        configureSessionProperties()
        if let s = session {
            VTCompressionSessionPrepareToEncodeFrames(s)
        }
    }

    private func configureSessionProperties() {
        guard let s = session else { return }

        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (fps * 2) as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 2.0 as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)

        if codec == .hevc {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            VTSessionSetProperty(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }

        applyBitrate(bitrateBps, to: s)
    }

    private func applyBitrate(_ bps: Int, to s: VTCompressionSession) {
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFNumber)
        let bytesPerSecond = max(bps / 8, 128_000)
        // Allow up to 2.0x burst headroom so sudden scrolls and Space switches stay crisp without macroblocking
        let limits: [NSNumber] = [NSNumber(value: Int(Double(bytesPerSecond) * 2.0)), NSNumber(value: 1.0)]
        VTSessionSetProperty(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    func updateBitrate(_ newBitrateBps: Int) {
        lock.lock()
        defer { lock.unlock() }
        let clamped = max(500_000, min(newBitrateBps, 50_000_000))
        guard clamped != bitrateBps, let s = session else { return }
        bitrateBps = clamped
        applyBitrate(clamped, to: s)
    }

    func requestKeyframe() {
        lock.lock()
        forceKeyframeNext = true
        lock.unlock()
    }

    /// Forces a keyframe and immediately re-encodes the last captured frame if the screen is idle,
    /// ensuring the client never gets stuck waiting for a new frame after Space switches or packet loss.
    func requestKeyframeAndReencode() {
        lock.lock()
        forceKeyframeNext = true
        let pb = lastPixelBuffer
        let pts = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 600))
        let dur = lastDuration
        lock.unlock()

        if let pb {
            encode(pixelBuffer: pb, presentationTimeStamp: pts, duration: dur)
        }
    }

    var activeCodec: VideoCodecType {
        lock.lock()
        defer { lock.unlock() }
        return codec
    }

    func encode(pixelBuffer: CVPixelBuffer, presentationTimeStamp: CMTime, duration: CMTime) {
        lock.lock()
        guard let s = session else {
            lock.unlock()
            return
        }
        lastPixelBuffer = pixelBuffer
        lastPTS = presentationTimeStamp
        lastDuration = duration
        let shouldForceKey = forceKeyframeNext
        forceKeyframeNext = false
        let currentCodec = codec
        lock.unlock()

        var frameProps: [CFString: Any]? = nil
        if shouldForceKey {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue]
        }

        VTCompressionSessionEncodeFrame(
            s,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTimeStamp,
            duration: duration,
            frameProperties: frameProps as CFDictionary?,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard let self, status == noErr, let sampleBuffer else { return }
            self.handleEncodedSampleBuffer(sampleBuffer, codec: currentCodec)
        }
    }

    private func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer, codec: VideoCodecType) {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return
        }

        var isKeyframe = false
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let first = attachments.first {
            let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
            isKeyframe = !notSync
        }

        var paramSets: [Data] = []
        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            paramSets = extractParameterSets(from: formatDesc, codec: codec)
        }

        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let blockStatus = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard blockStatus == kCMBlockBufferNoErr, totalLength > 0, let dataPointer else { return }

        let sampleData = Data(bytes: dataPointer, count: totalLength)
        let packet = VideoPacket(parameterSets: paramSets, sampleData: sampleData)
        let tsMs = FramedConnection.monotonicMs()
        onEncodedPacket?(packet, isKeyframe, codec, tsMs)
    }

    private func extractParameterSets(from formatDesc: CMFormatDescription, codec: VideoCodecType) -> [Data] {
        var result: [Data] = []
        var count = 0

        if codec == .hevc {
            guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            ) == noErr else { return [] }

            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                ) == noErr, let ptr, size > 0 {
                    result.append(Data(bytes: ptr, count: size))
                }
            }
        } else {
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            ) == noErr else { return [] }

            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                ) == noErr, let ptr, size > 0 {
                    result.append(Data(bytes: ptr, count: size))
                }
            }
        }

        return result
    }

    func invalidate() {
        lock.lock()
        let s = session
        session = nil
        lock.unlock()
        if let s {
            VTCompressionSessionInvalidate(s)
        }
    }
}
