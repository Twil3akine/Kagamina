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

    var onVideoFrame: (@Sendable (CVPixelBuffer, CMTime, CMTime) -> Void)?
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

        // Preserve display aspect ratio within target bounds, rounding to even dimensions for video codecs
        let dispW = Double(targetDisplay.width)
        let dispH = Double(targetDisplay.height)
        let scale = min(Double(targetWidth) / max(dispW, 1), Double(targetHeight) / max(dispH, 1), 1.0)
        let outW = max(320, (Int(dispW * scale) / 2) * 2)
        let outH = max(240, (Int(dispH * scale) / 2) * 2)

        config.width = outW
        config.height = outH
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(fps, 15)))
        config.queueDepth = 3
        config.showsCursor = true
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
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
        self.captureWidth = outW
        self.captureHeight = outH
        return (outW, outH, targetDisplay.displayID)
    }

    func stop() async {
        guard let existing = stream else { return }
        stream = nil
        try? await existing.stopCapture()
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }

        switch type {
        case .screen:
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let dur = CMSampleBufferGetDuration(sampleBuffer)
            onVideoFrame?(pixelBuffer, pts, dur.isValid ? dur : CMTime(value: 1, timescale: 60))

        case .audio:
            if let audioPacket = convertAudioSampleBufferToPCM(sampleBuffer) {
                onAudioPacket?(audioPacket)
            }

        default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStreamError?(error)
    }

    // MARK: - Audio conversion (Float32 planar/interleaved -> Int16 interleaved PCM)

    private func convertAudioSampleBufferToPCM(_ sampleBuffer: CMSampleBuffer) -> AudioPacket? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }

        let asbd = asbdPtr.pointee
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        let channels = Int(asbd.mChannelsPerFrame)
        guard frameCount > 0, channels > 0 else { return nil }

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
        guard status == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        guard isFloat else { return nil }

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

        return AudioPacket(
            sampleRate: UInt32(asbd.mSampleRate),
            channels: UInt8(channels),
            bitsPerSample: 16,
            pcmData: pcmData
        )
    }
}
