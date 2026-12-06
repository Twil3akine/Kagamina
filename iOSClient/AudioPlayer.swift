import Foundation
import AVFoundation
import KagaminaCore

final class AudioPlayer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let lock = NSLock()
    private var isStarted = false
    private var currentFormat: AVAudioFormat?
    private var queuedBuffers = 0
    private let maxQueuedBuffers = 6

    func start(sampleRate: Double = 48_000, channels: AVAudioChannelCount = 2) {
        lock.lock()
        defer { lock.unlock() }
        if isStarted { return }

        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setPreferredIOBufferDuration(0.01)
        try? session.setActive(true)

        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels) else { return }
        currentFormat = format

        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: format)

        do {
            try engine.start()
            playerNode.play()
            isStarted = true
        } catch {
            isStarted = false
        }
    }

    func enqueue(packet: AudioPacket) {
        lock.lock()
        if !isStarted {
            lock.unlock()
            start(sampleRate: Double(packet.sampleRate), channels: AVAudioChannelCount(max(1, packet.channels)))
            lock.lock()
        }
        guard isStarted, let format = currentFormat else {
            lock.unlock()
            return
        }
        if queuedBuffers >= maxQueuedBuffers {
            // Drop oldest overflow to keep audio tightly synced to video
            lock.unlock()
            return
        }
        queuedBuffers += 1
        lock.unlock()

        let channels = Int(max(1, packet.channels))
        let frameCount = packet.pcmData.count / (MemoryLayout<Int16>.size * channels)
        guard frameCount > 0,
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else {
            decrementQueued()
            return
        }
        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)

        guard let channelData = pcmBuffer.floatChannelData else {
            decrementQueued()
            return
        }

        packet.pcmData.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            let outChannels = Int(format.channelCount)
            for i in 0..<frameCount {
                for ch in 0..<min(channels, outChannels) {
                    channelData[ch][i] = Float(samples[i * channels + ch]) / 32768.0
                }
            }
        }

        playerNode.scheduleBuffer(pcmBuffer) { [weak self] in
            self?.decrementQueued()
        }
    }

    private func decrementQueued() {
        lock.lock()
        queuedBuffers = max(0, queuedBuffers - 1)
        lock.unlock()
    }

    func stop() {
        lock.lock()
        let wasStarted = isStarted
        isStarted = false
        queuedBuffers = 0
        lock.unlock()

        if wasStarted {
            playerNode.stop()
            engine.stop()
            engine.detach(playerNode)
        }
    }
}
