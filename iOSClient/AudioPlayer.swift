import Foundation
import AVFoundation
import KagaminaCore

final class AudioPlayer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let lock = NSLock()
    private let decodeQueue = DispatchQueue(label: "org.kagamina.ios.audio.decode", qos: .userInteractive)
    private let idleQueue = DispatchQueue(label: "org.kagamina.ios.audio.idle", qos: .utility)
    private var pendingDecodePackets = 0
    private let maxPendingDecodePackets = 4

    private var isStarted = false
    private var isEnginePaused = false
    private var currentFormat: AVAudioFormat?
    private var queuedBuffers = 0
    private let maxQueuedBuffers = 6

    // AAC-LC decoder state
    private var aacDecoder: AVAudioConverter?
    private var aacInputFormat: AVAudioFormat?
    private var aacSampleRate: Double = 0
    private var aacChannels: AVAudioChannelCount = 0

    // Auto-pause audio hardware when host DTX suppresses silence
    private var idlePauseWorkItem: DispatchWorkItem?
    private let idlePauseDelay: TimeInterval = 2.0

    func start(sampleRate: Double = 48_000, channels: AVAudioChannelCount = 2) {
        lock.lock()
        defer { lock.unlock() }
        if isStarted { return }

        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setPreferredIOBufferDuration(0.01)
        try? session.setActive(true)
        #endif

        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels) else { return }
        currentFormat = format

        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)

        do {
            try engine.start()
            playerNode.play()
            isStarted = true
            isEnginePaused = false
        } catch {
            isStarted = false
        }
    }

    func enqueue(packet: AudioPacket) {
        guard !packet.pcmData.isEmpty else { return }
        lock.lock()
        if pendingDecodePackets >= maxPendingDecodePackets {
            lock.unlock()
            return
        }
        pendingDecodePackets += 1
        lock.unlock()

        decodeQueue.async { [weak self] in
            self?.enqueueOnDecodeQueue(packet: packet)
        }
    }

    private func enqueueOnDecodeQueue(packet: AudioPacket) {
        lock.lock()
        pendingDecodePackets = max(0, pendingDecodePackets - 1)
        if !isStarted {
            lock.unlock()
            start(sampleRate: Double(packet.sampleRate), channels: AVAudioChannelCount(max(1, packet.channels)))
            lock.lock()
        }
        guard isStarted, let format = currentFormat else {
            lock.unlock()
            return
        }

        // Wake audio engine immediately if it was auto-paused during silence
        if isEnginePaused {
            do {
                try engine.start()
                playerNode.play()
                isEnginePaused = false
            } catch {
                lock.unlock()
                return
            }
        }

        if queuedBuffers >= maxQueuedBuffers {
            // Drop overflow to keep audio tightly synced to video
            lock.unlock()
            return
        }
        queuedBuffers += 1
        scheduleIdlePauseLocked()
        lock.unlock()

        let pcmBuffer: AVAudioPCMBuffer?
        switch packet.codec {
        case .aacLC:
            pcmBuffer = decodeAACPacket(packet, outputFormat: format)
        case .pcmInt16:
            pcmBuffer = decodePCMPacket(packet, outputFormat: format)
        }

        guard let pcmBuffer, pcmBuffer.frameLength > 0 else {
            decrementQueued()
            return
        }

        playerNode.scheduleBuffer(pcmBuffer) { [weak self] in
            self?.decrementQueued()
        }
    }

    private func decodeAACPacket(_ packet: AudioPacket, outputFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        let sr = Double(packet.sampleRate)
        let ch = AVAudioChannelCount(max(1, packet.channels))

        lock.lock()
        if aacDecoder == nil || aacSampleRate != sr || aacChannels != ch {
            var inDesc = AudioStreamBasicDescription(
                mSampleRate: sr,
                mFormatID: kAudioFormatMPEG4AAC,
                mFormatFlags: 0,
                mBytesPerPacket: 0,
                mFramesPerPacket: 1024,
                mBytesPerFrame: 0,
                mChannelsPerFrame: ch,
                mBitsPerChannel: 0,
                mReserved: 0
            )
            if let inFmt = AVAudioFormat(streamDescription: &inDesc),
               let dec = AVAudioConverter(from: inFmt, to: outputFormat) {
                aacInputFormat = inFmt
                aacDecoder = dec
                aacSampleRate = sr
                aacChannels = ch
            }
        }
        let decoder = aacDecoder
        let inFormat = aacInputFormat
        lock.unlock()

        guard let decoder, let inFormat else { return nil }

        let byteCount = packet.pcmData.count
        let compressed = AVAudioCompressedBuffer(
            format: inFormat,
            packetCapacity: 1,
            maximumPacketSize: byteCount
        )
        packet.pcmData.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                memcpy(compressed.data, base, byteCount)
            }
        }
        compressed.byteLength = UInt32(byteCount)
        compressed.packetCount = 1
        compressed.packetDescriptions?[0] = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 0,
            mDataByteSize: UInt32(byteCount)
        )

        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 1024) else {
            return nil
        }

        var convError: NSError?
        var supplied = false
        let status = decoder.convert(to: outBuf, error: &convError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return compressed
        }

        guard (status == .haveData || status == .inputRanDry), outBuf.frameLength > 0 else {
            return nil
        }
        return outBuf
    }

    private func decodePCMPacket(_ packet: AudioPacket, outputFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        let channels = Int(max(1, packet.channels))
        let frameCount = packet.pcmData.count / (MemoryLayout<Int16>.size * channels)
        guard frameCount > 0,
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(frameCount)),
              let channelData = pcmBuffer.floatChannelData else {
            return nil
        }
        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)

        packet.pcmData.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            let outChannels = Int(outputFormat.channelCount)
            for i in 0..<frameCount {
                for ch in 0..<min(channels, outChannels) {
                    channelData[ch][i] = Float(samples[i * channels + ch]) / 32768.0
                }
            }
        }
        return pcmBuffer
    }

    private func scheduleIdlePauseLocked() {
        idlePauseWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.pauseIfIdle()
        }
        idlePauseWorkItem = item
        idleQueue.asyncAfter(deadline: .now() + idlePauseDelay, execute: item)
    }

    private func pauseIfIdle() {
        lock.lock()
        guard isStarted, !isEnginePaused, queuedBuffers == 0 else {
            lock.unlock()
            return
        }
        playerNode.pause()
        engine.pause()
        isEnginePaused = true
        lock.unlock()
    }

    private func decrementQueued() {
        lock.lock()
        queuedBuffers = max(0, queuedBuffers - 1)
        lock.unlock()
    }

    func stop() {
        lock.lock()
        idlePauseWorkItem?.cancel()
        idlePauseWorkItem = nil
        let wasStarted = isStarted
        isStarted = false
        isEnginePaused = false
        queuedBuffers = 0
        aacDecoder = nil
        aacInputFormat = nil
        lock.unlock()

        if wasStarted {
            playerNode.stop()
            engine.stop()
            engine.detach(playerNode)
        }
    }
}
