import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import AVFoundation
import KagaminaCore

final class ScreenCaptureEngine: NSObject, @unchecked Sendable, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let videoQueue = DispatchQueue(label: "org.kagamina.sc.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "org.kagamina.sc.audio", qos: .userInteractive)

    // Audio AAC-LC encoder & silence suppression (DTX) state (accessed only on audioQueue)
    private var aacConverter: AVAudioConverter?
    private var aacInputFormat: AVAudioFormat?
    private var aacOutputFormat: AVAudioFormat?
    private var aacSampleRate: Double = 0
    private var aacChannels: Int = 0
    private var pendingChannelSamples: [[Float]] = []
    private var silenceHangoverPackets: Int = 0
    private let silenceThreshold: Float = 0.0005 // ~ -66 dBFS
    private let silenceHangoverMax: Int = 25     // ~ 0.5s at 48kHz / 1024 frames

    private var activeStreamConfig: SCStreamConfiguration?
    private var audioOutputAttached: Bool = false
    private let statsLock = NSLock()
    private var _deliveredVideoFrames: UInt64 = 0
    private var _skippedNonCompleteFrames: UInt64 = 0

    var onVideoFrame: (@Sendable (CVPixelBuffer, CMTime, CMTime, UInt32) -> Void)?
    var onAudioPacket: (@Sendable (AudioPacket) -> Void)?
    var onStreamError: (@Sendable (Error) -> Void)?

    private(set) var captureWidth: Int = 0
    private(set) var captureHeight: Int = 0

    func start(
        preferredDisplayID: CGDirectDisplayID?,
        targetWidth: Int,
        targetHeight: Int,
        fps: Int,
        enableAudio: Bool
    ) async throws -> (width: Int, height: Int, displayID: CGDirectDisplayID) {
        await stop()

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !content.displays.isEmpty else {
            throw NSError(domain: "ScreenCaptureEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "利用可能なディスプレイが見つかりません。画面収録権限を確認してください。"])
        }

        let targetDisplay: SCDisplay
        if let preferredDisplayID,
           let matched = content.displays.first(where: { $0.displayID == preferredDisplayID }) {
            targetDisplay = matched
        } else {
            targetDisplay = content.displays.first!
        }

        let filter = SCContentFilter(display: targetDisplay, excludingWindows: [])
        let config = SCStreamConfiguration()

        // Use native physical Retina pixel dimensions (not logical points) so 1440p / 3K presets capture full detail
        let mode = CGDisplayCopyDisplayMode(targetDisplay.displayID)
        let physW = Double(mode?.pixelWidth ?? targetDisplay.width)
        let physH = Double(mode?.pixelHeight ?? targetDisplay.height)
        let scale = min(Double(targetWidth) / max(physW, 1), Double(targetHeight) / max(physH, 1), 1.0)
        let outW = max(320, (Int(physW * scale) / 2) * 2)
        let outH = max(240, (Int(physH * scale) / 2) * 2)

        config.width = outW
        config.height = outH
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(fps, 15)))
        config.queueDepth = 3
        config.showsCursor = true
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        config.colorSpaceName = CGColorSpace.sRGB
        config.capturesAudio = enableAudio
        if enableAudio {
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
        }

        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if enableAudio {
            try newStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        }

        try await newStream.startCapture()
        self.stream = newStream
        self.activeStreamConfig = config
        self.audioOutputAttached = enableAudio
        self.captureWidth = outW
        self.captureHeight = outH
        return (outW, outH, targetDisplay.displayID)
    }

    /// Updates FPS, audio capture, or cursor visibility live without tearing down SCStream.
    func updateLive(fps: Int, enableAudio: Bool, showsCursor: Bool = true) async throws {
        guard let existing = stream, let config = activeStreamConfig else { return }
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(fps, 15)))
        config.showsCursor = showsCursor
        config.capturesAudio = enableAudio
        if enableAudio {
            config.excludesCurrentProcessAudio = true
            config.sampleRate = 48_000
            config.channelCount = 2
        }
        if enableAudio && !audioOutputAttached {
            try existing.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            audioOutputAttached = true
        } else if !enableAudio && audioOutputAttached {
            try? existing.removeStreamOutput(self, type: .audio)
            audioOutputAttached = false
            audioQueue.async { [weak self] in
                self?.resetAudioEncoder()
            }
        }
        try await existing.updateConfiguration(config)
    }

    func stop() async {
        guard let existing = stream else { return }
        stream = nil
        activeStreamConfig = nil
        audioOutputAttached = false
        try? await existing.stopCapture()
        audioQueue.async { [weak self] in
            self?.resetAudioEncoder()
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }

        switch type {
        case .screen:
            // Inspect SCStreamFrameInfo.status so idle/blank/suspended frames never hit VideoToolbox.
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let info = attachments.first,
               let rawStatus = info[.status] as? Int,
               let frameStatus = SCFrameStatus(rawValue: rawStatus),
               frameStatus != .complete {
                statsLock.lock()
                _skippedNonCompleteFrames &+= 1
                statsLock.unlock()
                return
            }
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            statsLock.lock()
            _deliveredVideoFrames &+= 1
            statsLock.unlock()
            let captureMs = FramedConnection.monotonicMs()
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let dur = CMSampleBufferGetDuration(sampleBuffer)
            onVideoFrame?(pixelBuffer, pts, dur.isValid ? dur : CMTime(value: 1, timescale: 60), captureMs)

        case .audio:
            processAudioSampleBuffer(sampleBuffer)

        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamError?(error)
    }

    // MARK: - Audio Silence Suppression (DTX) & AAC-LC Encoding (128 kbps)

    private func resetAudioEncoder() {
        aacConverter = nil
        aacInputFormat = nil
        aacOutputFormat = nil
        aacSampleRate = 0
        aacChannels = 0
        pendingChannelSamples.removeAll(keepingCapacity: false)
        silenceHangoverPackets = 0
    }

    private func ensureAACEncoder(sampleRate: Double, channels: Int) -> Bool {
        if aacConverter != nil && aacSampleRate == sampleRate && aacChannels == channels {
            return true
        }
        resetAudioEncoder()

        guard let inFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) else {
            return false
        }

        var outDesc = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let outFmt = AVAudioFormat(streamDescription: &outDesc),
              let converter = AVAudioConverter(from: inFmt, to: outFmt) else {
            return false
        }

        converter.bitRate = 128_000
        self.aacInputFormat = inFmt
        self.aacOutputFormat = outFmt
        self.aacConverter = converter
        self.aacSampleRate = sampleRate
        self.aacChannels = channels
        self.pendingChannelSamples = Array(repeating: [], count: channels)
        return true
    }

    private func processAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return
        }

        let asbd = asbdPtr.pointee
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        let channels = Int(asbd.mChannelsPerFrame)
        guard frameCount > 0, channels > 0 else { return }

        var blockBuffer: CMBlockBuffer?
        let audioBufferListSize = MemoryLayout<AudioBufferList>.size + max(0, channels - 1) * MemoryLayout<AudioBuffer>.size
        let rawABL = UnsafeMutableRawPointer.allocate(byteCount: audioBufferListSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawABL.deallocate() }
        let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: audioBufferListSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        guard isFloat else { return }

        // 1. Silence Detection (DTX): skip encoding & transmission during silence to save power and bandwidth
        var peak: Float = 0
        if isNonInterleaved {
            for ch in 0..<min(channels, buffers.count) {
                guard let data = buffers[ch].mData else { continue }
                let floats = data.assumingMemoryBound(to: Float.self)
                for i in 0..<frameCount {
                    let v = abs(floats[i])
                    if v > peak { peak = v }
                }
            }
        } else if let data = buffers.first?.mData {
            let floats = data.assumingMemoryBound(to: Float.self)
            let total = frameCount * channels
            for i in 0..<total {
                let v = abs(floats[i])
                if v > peak { peak = v }
            }
        }

        if peak >= silenceThreshold {
            silenceHangoverPackets = silenceHangoverMax
        } else if silenceHangoverPackets > 0 {
            silenceHangoverPackets -= 1
        } else {
            // Pure silence beyond hangover window -> drop completely
            for ch in 0..<pendingChannelSamples.count {
                pendingChannelSamples[ch].removeAll(keepingCapacity: true)
            }
            return
        }

        // 2. Encode to AAC-LC (128 kbps, 1024-sample frames) for ~12x lower bandwidth & power
        if ensureAACEncoder(sampleRate: asbd.mSampleRate, channels: channels),
           let converter = aacConverter,
           let inFmt = aacInputFormat,
           let outFmt = aacOutputFormat {
            if isNonInterleaved {
                for ch in 0..<min(channels, buffers.count) {
                    guard let data = buffers[ch].mData else { continue }
                    let floats = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: frameCount)
                    pendingChannelSamples[ch].append(contentsOf: floats)
                }
            } else if let data = buffers.first?.mData {
                let floats = data.assumingMemoryBound(to: Float.self)
                for ch in 0..<channels {
                    pendingChannelSamples[ch].reserveCapacity(pendingChannelSamples[ch].count + frameCount)
                }
                for i in 0..<frameCount {
                    for ch in 0..<channels {
                        pendingChannelSamples[ch].append(floats[i * channels + ch])
                    }
                }
            }

            let aacFrameSize = 1024
            while pendingChannelSamples.first?.count ?? 0 >= aacFrameSize {
                guard let pcmBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(aacFrameSize)),
                      let chData = pcmBuf.floatChannelData else { break }
                pcmBuf.frameLength = AVAudioFrameCount(aacFrameSize)

                for ch in 0..<channels {
                    pendingChannelSamples[ch].withUnsafeBufferPointer { src in
                        if let base = src.baseAddress {
                            chData[ch].update(from: base, count: aacFrameSize)
                        }
                    }
                    pendingChannelSamples[ch].removeFirst(aacFrameSize)
                }

                let maxPacketBytes = max(Int(converter.maximumOutputPacketSize), 2048)
                let compressed = AVAudioCompressedBuffer(
                    format: outFmt,
                    packetCapacity: 1,
                    maximumPacketSize: maxPacketBytes
                )

                var convError: NSError?
                var supplied = false
                let convStatus = converter.convert(to: compressed, error: &convError) { _, outStatus in
                    if supplied {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    supplied = true
                    outStatus.pointee = .haveData
                    return pcmBuf
                }

                if (convStatus == .haveData || convStatus == .inputRanDry),
                   compressed.byteLength > 0 {
                    let aacData = Data(bytes: compressed.data, count: Int(compressed.byteLength))
                    let packet = AudioPacket(
                        sampleRate: UInt32(asbd.mSampleRate),
                        channels: UInt8(channels),
                        bitsPerSample: 16,
                        codec: .aacLC,
                        pcmData: aacData
                    )
                    onAudioPacket?(packet)
                }
            }
            return
        }

        // 3. Fallback: raw Int16 interleaved PCM
        let totalSamples = frameCount * channels
        var pcmData = Data(count: totalSamples * MemoryLayout<Int16>.size)
        pcmData.withUnsafeMutableBytes { rawOut in
            let outPtr = rawOut.bindMemory(to: Int16.self)
            if isNonInterleaved {
                for ch in 0..<min(channels, buffers.count) {
                    guard let data = buffers[ch].mData else { continue }
                    let floats = data.assumingMemoryBound(to: Float.self)
                    for i in 0..<frameCount {
                        let clamped = max(-1.0, min(1.0, floats[i]))
                        outPtr[i * channels + ch] = Int16(clamped * 32767.0)
                    }
                }
            } else if let data = buffers.first?.mData {
                let floats = data.assumingMemoryBound(to: Float.self)
                for i in 0..<totalSamples {
                    let clamped = max(-1.0, min(1.0, floats[i]))
                    outPtr[i] = Int16(clamped * 32767.0)
                }
            }
        }

        onAudioPacket?(AudioPacket(
            sampleRate: UInt32(asbd.mSampleRate),
            channels: UInt8(channels),
            bitsPerSample: 16,
            codec: .pcmInt16,
            pcmData: pcmData
        ))
    }
}
