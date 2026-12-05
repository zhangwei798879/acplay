import AVFoundation

/// chiaki 解出的 Opus PCM（Int16 交错）→ 环形缓冲 → AVAudioSourceNode 拉取播放。
/// 缓冲只留约 100ms，积压超出就丢最旧的数据，避免声音越拖越晚。
final class AudioPlayer: @unchecked Sendable {   // 状态由 lock 保护
    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var channels = 2
    private var ring: [Float] = []
    private var readIndex = 0
    private var count = 0
    private var lock = os_unfair_lock()
    private var maxBuffered = 0

    /// chiaki 线程上调用：收到音频参数后建立音频链
    func configure(channels: Int, rate: Double) {
        stop()
        self.channels = max(1, channels)
        os_unfair_lock_lock(&lock)
        maxBuffered = Int(rate * 0.1) * self.channels
        ring = [Float](repeating: 0, count: maxBuffered * 2)
        readIndex = 0
        count = 0
        os_unfair_lock_unlock(&lock)

        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate,
                                         channels: AVAudioChannelCount(self.channels), interleaved: false) else { return }
        let node = AVAudioSourceNode(format: format) { [weak self] _, _, frameCount, bufferList in
            self?.render(frameCount: Int(frameCount), bufferList: bufferList)
            return noErr
        }
        sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        do {
            try Platform.activatePlaybackAudio()
            try engine.start()
            Log.core.info("audio started \(self.channels)ch \(rate)Hz")
        } catch {
            Log.core.error("audio start failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stop() {
        engine.stop()
        if let sourceNode { engine.detach(sourceNode) }
        sourceNode = nil
    }

    /// chiaki 线程上调用
    func push(_ pcm: UnsafePointer<Int16>, frames: Int) {
        let samples = frames * channels
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let capacity = ring.count
        guard capacity > 0 else { return }
        for i in 0..<samples {
            let writeIndex = (readIndex + count) % capacity
            ring[writeIndex] = Float(pcm[i]) / 32768.0
            if count < capacity { count += 1 } else { readIndex = (readIndex + 1) % capacity }
        }
        // 积压超过上限时丢最旧的，保持低延迟（按整帧丢，声道不错位）
        if count > maxBuffered {
            let drop = (count - maxBuffered) / channels * channels
            readIndex = (readIndex + drop) % capacity
            count -= drop
        }
    }

    private func render(frameCount: Int, bufferList: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let capacity = ring.count
        for frame in 0..<frameCount {
            let available = count >= channels
            for ch in 0..<min(channels, buffers.count) {
                let out = buffers[ch].mData!.assumingMemoryBound(to: Float.self)
                out[frame] = available ? ring[(readIndex + ch) % capacity] : 0
            }
            if available {
                readIndex = (readIndex + channels) % capacity
                count -= channels
            }
        }
    }
}
