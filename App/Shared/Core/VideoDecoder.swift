import AVFoundation
import CoreMedia
import VideoToolbox

/// chiaki 送来的每帧是 Annex B（起始码分隔的 NAL）。这里取出参数集建格式描述，
/// 其余 NAL 转成长度前缀格式送 VTDecompressionSession 硬件解码，解出的图像交给显示层。
final class VideoDecoder: @unchecked Sendable {   // 只在 chiaki 视频线程上解码；统计由 lock 保护
    enum Codec { case h264, hevc }

    struct Stats {
        var width = 0
        var height = 0
        var decodedFrames = 0      // 本统计窗口内
        var decodeTimeTotal = 0.0  // 秒，本窗口累计
        var framesLost = 0         // chiaki 报告的丢帧，本窗口累计
        var decodeErrors = 0
    }

    private let codec: Codec
    private let renderer: AVSampleBufferVideoRenderer
    private var formatDescription: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var parameterSets: [Data] = []
    private var statsLock = os_unfair_lock()
    private var stats = Stats()
    private var keyframeHandler: (() -> Void)?        // 由 statsLock 保护
    private var lastKeyframeRequest = 0.0
    private var lastRebuildAttempt = 0.0
    private var consecutiveErrors = 0                 // 由 statsLock 保护
    private var framesWithoutParams = 0
    private var firstFrameShown = false

    /// 解码器失效（例如 App 进过后台，iOS 回收了硬件解码器）后，请主机发关键帧
    var onNeedKeyframe: (() -> Void)? {
        get { os_unfair_lock_lock(&statsLock); defer { os_unfair_lock_unlock(&statsLock) }; return keyframeHandler }
        set { os_unfair_lock_lock(&statsLock); keyframeHandler = newValue; os_unfair_lock_unlock(&statsLock) }
    }

    init(codec: Codec, renderer: AVSampleBufferVideoRenderer) {
        self.codec = codec
        self.renderer = renderer
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    /// 取出并清零统计窗口
    func takeStats() -> Stats {
        os_unfair_lock_lock(&statsLock)
        defer { os_unfair_lock_unlock(&statsLock) }
        let s = stats
        stats.decodedFrames = 0
        stats.decodeTimeTotal = 0
        stats.framesLost = 0
        stats.decodeErrors = 0
        return s
    }

    private func updateStats(_ body: (inout Stats) -> Void) {
        os_unfair_lock_lock(&statsLock)
        body(&stats)
        os_unfair_lock_unlock(&statsLock)
    }

    /// 在 chiaki 的视频线程上调用
    func decode(_ data: UnsafeBufferPointer<UInt8>, framesLost: Int32) {
        if framesLost > 0 { updateStats { $0.framesLost += Int(framesLost) } }

        var params: [Data] = []
        var frame = Data()
        for nal in Self.splitAnnexB(data) {
            guard let first = nal.first else { continue }
            if isParameterSet(first) {
                params.append(Data(nal))
            } else {
                var length = UInt32(nal.count).bigEndian
                withUnsafeBytes(of: &length) { frame.append(contentsOf: $0) }
                frame.append(contentsOf: nal)
            }
        }

        if !params.isEmpty, params != parameterSets {
            parameterSets = params
            rebuildSession()
        } else if session == nil, !parameterSets.isEmpty {
            // 上次重建失败（App 在后台时建不了硬件解码器），回到前台后重试，并要一个关键帧
            let now = CACurrentMediaTime()
            if now - lastRebuildAttempt > 0.5 {
                lastRebuildAttempt = now
                rebuildSession()
                if session != nil { requestKeyframe(force: true) }
            }
        }
        if parameterSets.isEmpty, !frame.isEmpty {
            // 开头的关键帧（带参数集）丢了：只有 P 帧解不出来，主机不会主动再发关键帧，画面会一直黑
            framesWithoutParams += 1
            if framesWithoutParams % 10 == 1 {
                #if DEBUG
                debugTrace("video: \(framesWithoutParams) frames without parameter sets, requesting keyframe")
                #endif
                requestKeyframe(force: false)
            }
        }
        guard !frame.isEmpty, let session, let formatDescription else { return }
        guard let sample = makeSampleBuffer(frame, format: formatDescription) else { return }

        let start = CACurrentMediaTime()
        let status = VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression],
            infoFlagsOut: nil
        ) { [weak self] status, _, imageBuffer, _, _ in
            guard let self else { return }
            guard status == noErr, let imageBuffer else {
                var errors = 0
                self.updateStats { $0.decodeErrors += 1; self.consecutiveErrors += 1; errors = self.consecutiveErrors }
                if errors >= 3 { self.requestKeyframe(force: false) }   // 参考帧丢了，等不到关键帧就一直解不出来
                return
            }
            let elapsed = CACurrentMediaTime() - start
            self.updateStats {
                self.consecutiveErrors = 0
                $0.decodedFrames += 1
                $0.decodeTimeTotal += elapsed
                $0.width = CVPixelBufferGetWidth(imageBuffer)
                $0.height = CVPixelBufferGetHeight(imageBuffer)
            }
            self.display(imageBuffer)
            #if DEBUG
            if !self.firstFrameShown { self.firstFrameShown = true; debugTrace("video: first frame decoded") }
            #endif
        }
        if status != noErr {
            Log.core.error("decode frame failed: \(status)")
            updateStats { $0.decodeErrors += 1 }
            if status == kVTInvalidSessionErr {
                rebuildSession()
                requestKeyframe(force: true)
            }
        }
    }

    /// 最多每秒请求一次
    private func requestKeyframe(force: Bool) {
        var handler: (() -> Void)?
        os_unfair_lock_lock(&statsLock)
        let now = CACurrentMediaTime()
        if force || now - lastKeyframeRequest > 1.0 {
            lastKeyframeRequest = now
            handler = keyframeHandler
        }
        os_unfair_lock_unlock(&statsLock)
        if let handler {
            Log.core.info("requesting keyframe")
            handler()
        }
    }

    private func isParameterSet(_ header: UInt8) -> Bool {
        switch codec {
        case .h264:
            let type = header & 0x1F
            return type == 7 || type == 8                    // SPS / PPS
        case .hevc:
            let type = (header >> 1) & 0x3F
            return type == 32 || type == 33 || type == 34    // VPS / SPS / PPS
        }
    }

    private func rebuildSession() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        formatDescription = nil

        var format: CMFormatDescription?
        let status: OSStatus = parameterSets.withUnsafeParameterSetPointers { pointers, sizes in
            switch codec {
            case .h264:
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, formatDescriptionOut: &format)
            case .hevc:
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                    parameterSetPointers: pointers, parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
            }
        }
        guard status == noErr, let format else {
            Log.core.error("format description failed: \(status)")
            return
        }

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        var newSession: VTDecompressionSession?
        let created = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format,
            decoderSpecification: nil, imageBufferAttributes: attrs as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &newSession)
        guard created == noErr, let newSession else {
            Log.core.error("VTDecompressionSessionCreate failed: \(created)")
            return
        }
        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = newSession
        formatDescription = format
        let dims = CMVideoFormatDescriptionGetDimensions(format)
        Log.core.info("decoder ready \(dims.width)x\(dims.height)")
        #if DEBUG
        debugTrace("video: decoder ready \(dims.width)x\(dims.height) \(codec)")
        #endif
    }

    private func makeSampleBuffer(_ frame: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: frame.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: frame.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        ) == noErr, let block else { return nil }
        let copied = frame.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: frame.count)
        }
        guard copied == noErr else { return nil }

        var sample: CMSampleBuffer?
        var size = frame.count
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample
        ) == noErr else { return nil }
        return sample
    }

    private func display(_ imageBuffer: CVImageBuffer) {
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: imageBuffer, formatDescriptionOut: &format
        ) == noErr, let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: imageBuffer, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample
        ) == noErr, let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        // App 回到前台后显示层可能要求先 flush 才能继续显示
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        renderer.enqueue(sample)
    }

    /// 按 00 00 01 / 00 00 00 01 起始码切分
    static func splitAnnexB(_ data: UnsafeBufferPointer<UInt8>) -> [UnsafeBufferPointer<UInt8>] {
        var result: [UnsafeBufferPointer<UInt8>] = []
        let n = data.count
        var i = 0
        var nalStart = -1
        while i + 2 < n {
            if data[i] == 0, data[i + 1] == 0, data[i + 2] == 1 {
                if nalStart >= 0 {
                    var end = i
                    if end > nalStart, data[end - 1] == 0 { end -= 1 }  // 4 字节起始码的前导 0
                    result.append(UnsafeBufferPointer(rebasing: data[nalStart..<end]))
                }
                i += 3
                nalStart = i
            } else {
                i += 1
            }
        }
        if nalStart >= 0, nalStart < n {
            result.append(UnsafeBufferPointer(rebasing: data[nalStart..<n]))
        }
        return result
    }
}

private extension Array where Element == Data {
    func withUnsafeParameterSetPointers<R>(_ body: ([UnsafePointer<UInt8>], [Int]) -> R) -> R {
        // 把每个 Data 拷到连续的持久缓冲区里，保证指针在调用期间有效
        let buffers = map { data -> UnsafeMutableBufferPointer<UInt8> in
            let buf = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: data.count)
            _ = buf.initialize(from: data)
            return buf
        }
        defer { buffers.forEach { $0.deallocate() } }
        return body(buffers.map { UnsafePointer($0.baseAddress!) }, map(\.count))
    }
}
