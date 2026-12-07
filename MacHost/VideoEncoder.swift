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
    private let prioritizeSpeed: Bool
    private var forceKeyframeNext = true
    private var lastPixelBuffer: CVPixelBuffer?
    private var lastPTS: CMTime = .zero
    private var lastDuration: CMTime = CMTime(value: 1, timescale: 60)
    private var lastCaptureMs: UInt32 = 0
    private(set) var usingHardwareEncoder: Bool = false
    private(set) var rejectedProperties: [String] = []

    var onEncodedPacket: (@Sendable (_ packet: VideoPacket, _ isKeyframe: Bool, _ codec: VideoCodecType, _ timestampMs: UInt32) -> Void)?

    init(width: Int, height: Int, fps: Int, bitrateBps: Int, codec: VideoCodecType, prioritizeSpeed: Bool = false) throws {
        self.width = Int32(max(width, 320))
        self.height = Int32(max(height, 240))
        self.fps = max(fps, 15)
        self.bitrateBps = max(bitrateBps, 500_000)
        self.codec = codec
        self.prioritizeSpeed = prioritizeSpeed
        try createSession()
    }

    deinit {
        invalidate()
    }

    private func tryCreateSession(codecType: CMVideoCodecType, requireHW: Bool, lowLatencyRC: Bool) -> (OSStatus, VTCompressionSession?) {
        var spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]
        if requireHW {
            spec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = true
        }
        if lowLatencyRC {
            spec[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true
        }
        var created: VTCompressionSession?
        let st = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: width,
            height: height,
            codecType: codecType,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        return (st, created)
    }

    private func createSession() throws {
        // Prefer required hardware acceleration; for HEVC, try without low-latency RC before abandoning HEVC.
        let candidates: [(VideoCodecType, CMVideoCodecType, Bool, Bool)] = codec == .hevc
            ? [
                (.hevc, kCMVideoCodecType_HEVC, true, true),
                (.hevc, kCMVideoCodecType_HEVC, true, false),
                (.h264, kCMVideoCodecType_H264, true, true),
                (.h264, kCMVideoCodecType_H264, false, true),
            ]
            : [
                (.h264, kCMVideoCodecType_H264, true, true),
                (.h264, kCMVideoCodecType_H264, true, false),
                (.h264, kCMVideoCodecType_H264, false, true),
            ]

        var lastStatus: OSStatus = noErr
        for (candCodec, cmCodec, requireHW, lowLatencyRC) in candidates {
            let (st, created) = tryCreateSession(codecType: cmCodec, requireHW: requireHW, lowLatencyRC: lowLatencyRC)
            if st == noErr, let s = created {
                self.codec = candCodec
                self.session = s
                break
            }
            lastStatus = st
        }

        guard let s = session else {
            throw NSError(domain: "VideoEncoder", code: Int(lastStatus), userInfo: [NSLocalizedDescriptionKey: "Failed to create VideoToolbox session (\(lastStatus))"])
        }

        var hwRef: Unmanaged<CFBoolean>?
        let hwStatus = withUnsafeMutablePointer(to: &hwRef) { ptr in
            VTSessionCopyProperty(s, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, allocator: kCFAllocatorDefault, valueOut: ptr)
        }
        if hwStatus == noErr, let hwUnmanaged = hwRef {
            self.usingHardwareEncoder = CFBooleanGetValue(hwUnmanaged.takeRetainedValue())
        }

        configureSessionProperties()
        _ = VTCompressionSessionPrepareToEncodeFrames(s)
    }

    private func setProp(_ s: VTCompressionSession, key: CFString, value: CFTypeRef) {
        let st = VTSessionSetProperty(s, key: key, value: value)
        if st != noErr {
            rejectedProperties.append("\(key as String):\(st)")
        }
    }

    private func configureSessionProperties() {
        guard let s = session else { return }

        setProp(s, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        setProp(s, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        setProp(s, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
        setProp(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (fps * 3) as CFNumber)
        setProp(s, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 3.0 as CFNumber)
        setProp(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        if prioritizeSpeed {
            setProp(s, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
        }
        setProp(s, key: kVTCompressionPropertyKey_ColorPrimaries, value: kCVImageBufferColorPrimaries_ITU_R_709_2)
        setProp(s, key: kVTCompressionPropertyKey_TransferFunction, value: kCVImageBufferTransferFunction_ITU_R_709_2)
        setProp(s, key: kVTCompressionPropertyKey_YCbCrMatrix, value: kCVImageBufferYCbCrMatrix_ITU_R_709_2)

        if codec == .hevc {
            setProp(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            setProp(s, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_High_AutoLevel)
        }

        applyBitrate(bitrateBps, to: s)
    }

    private func applyBitrate(_ bps: Int, to s: VTCompressionSession) {
        setProp(s, key: kVTCompressionPropertyKey_AverageBitRate, value: bps as CFNumber)
        let bytesPerSecond = max(bps / 8, 128_000)
        // Keep burst headroom at 1.5x to limit TCP bufferbloat over Tailscale/WAN while preserving scroll clarity
        let limits: [NSNumber] = [NSNumber(value: Int(Double(bytesPerSecond) * 1.5)), NSNumber(value: 1.0)]
        setProp(s, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray)
    }

    func updateExpectedFrameRate(_ newFps: Int) {
        lock.lock()
        defer { lock.unlock() }
        let clamped = max(15, min(newFps, 120))
        guard clamped != fps, let s = session else { return }
        fps = clamped
        setProp(s, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: clamped as CFNumber)
        setProp(s, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (clamped * 3) as CFNumber)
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
        let capMs = FramedConnection.monotonicMs()
        lock.unlock()

        if let pb {
            encode(pixelBuffer: pb, presentationTimeStamp: pts, duration: dur, captureMs: capMs)
        }
    }

    var activeCodec: VideoCodecType {
        lock.lock()
        defer { lock.unlock() }
        return codec
    }

    func encode(pixelBuffer: CVPixelBuffer, presentationTimeStamp: CMTime, duration: CMTime, captureMs: UInt32 = FramedConnection.monotonicMs()) {
        lock.lock()
        guard let s = session else {
            lock.unlock()
            return
        }
        // Keep PTS strictly monotonic even when recovery re-encodes interleave with live capture
        let effectivePTS = CMTimeCompare(presentationTimeStamp, lastPTS) > 0
            ? presentationTimeStamp
            : CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 600))
        lastPixelBuffer = pixelBuffer
        lastPTS = effectivePTS
        lastDuration = duration
        lastCaptureMs = captureMs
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
            presentationTimeStamp: effectivePTS,
            duration: duration,
            frameProperties: frameProps as CFDictionary?,
            infoFlagsOut: nil
        ) { [weak self] status, _, sampleBuffer in
            guard let self, status == noErr, let sampleBuffer else { return }
            self.handleEncodedSampleBuffer(sampleBuffer, codec: currentCodec, captureMs: captureMs)
        }
    }

    private func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer, codec: VideoCodecType, captureMs: UInt32) {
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
        onEncodedPacket?(packet, isKeyframe, codec, captureMs)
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
