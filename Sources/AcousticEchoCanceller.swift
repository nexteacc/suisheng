import Foundation
import Accelerate

/// 固定容量 Int16 采样 FIFO（用于对齐扬声器参考流与麦克风采集流，防止跨时钟漂移）
final class Int16SampleFIFO {
    private let lock = NSLock()
    private var buffer: [Int16] = []
    private var readIndex: Int = 0
    private let maxCapacitySamples: Int
    private let trimTargetSamples: Int

    /// - Parameters:
    ///   - maxCapacitySamples: 超过此积压量（默认 150ms = 2400 samples @ 16kHz）时丢弃最旧样本防延迟漂移
    ///   - trimTargetSamples: 裁剪后保留的缓冲量（默认 30ms = 480 samples @ 16kHz）
    init(maxCapacitySamples: Int = 2400, trimTargetSamples: Int = 480) {
        self.maxCapacitySamples = maxCapacitySamples
        self.trimTargetSamples = trimTargetSamples
        self.buffer.reserveCapacity(maxCapacitySamples + 1024)
    }

    func push(_ samples: UnsafeBufferPointer<Int16>) {
        guard !samples.isEmpty else { return }
        lock.lock()
        buffer.append(contentsOf: samples)
        let available = buffer.count - readIndex
        if available > maxCapacitySamples {
            readIndex = buffer.count - trimTargetSamples
        }
        compactIfNeededLocked()
        lock.unlock()
    }

    func push(_ samples: [Int16]) {
        samples.withUnsafeBufferPointer { push($0) }
    }

    /// 弹出恰好 count 个样本；若参考流不足则尾部补零（绝不阻塞音频采集线程）
    func pop(count: Int, into dst: inout [Int16]) -> Bool {
        if dst.count < count {
            dst = [Int16](repeating: 0, count: count)
        }
        lock.lock()
        let available = buffer.count - readIndex
        if available >= count {
            for i in 0..<count {
                dst[i] = buffer[readIndex + i]
            }
            readIndex += count
            compactIfNeededLocked()
            lock.unlock()
            return true
        } else if available > 0 {
            for i in 0..<available {
                dst[i] = buffer[readIndex + i]
            }
            for i in available..<count {
                dst[i] = 0
            }
            buffer.removeAll(keepingCapacity: true)
            readIndex = 0
            lock.unlock()
            return true
        } else {
            for i in 0..<count {
                dst[i] = 0
            }
            lock.unlock()
            return false
        }
    }

    func clear() {
        lock.lock()
        buffer.removeAll(keepingCapacity: true)
        readIndex = 0
        lock.unlock()
    }

    private func compactIfNeededLocked() {
        if readIndex == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readIndex = 0
        } else if readIndex >= 2048 {
            buffer.removeFirst(readIndex)
            readIndex = 0
        }
    }
}

/// 工业级回声消除器（SpeexDSP 1.2.1 MDF 频域多延迟自适应滤波 + 耦合残余回声抑制）
/// 期望输入输出均为 16 kHz / 单声道 / 16-bit PCM；无外放声音时 100% 原始透传零损耗。
final class AcousticEchoCanceller {
    /// SpeexDSP 最佳子帧长：10ms @ 16kHz = 160 samples
    private let subFrameSize: Int32 = 160
    /// 滤波尾长：200ms @ 16kHz = 3200 samples（覆盖 MacBook 机身声学反射 + CoreAudio 缓冲抖动）
    private let filterLength: Int32 = 3200
    private let sampleRate: Int32 = 16000

    private var echoState: OpaquePointer?
    private var preprocessState: OpaquePointer?
    private let refFIFO = Int16SampleFIFO()

    private var refSubFrame: [Int16] = [Int16](repeating: 0, count: 160)
    private var micSubFrame: [Int16] = [Int16](repeating: 0, count: 160)
    private var outSubFrame: [Int16] = [Int16](repeating: 0, count: 160)
    private var floatScratch: [Float] = [Float](repeating: 0, count: 320)

    /// 参考流活跃保持帧数（500ms = 25 帧 @ 20ms），外放刚停时平滑收敛后再切回直通
    private var refActiveHoldFrames: Int = 0
    private var lastTelemetryTime: Date = .distantPast
    private(set) var isPlaybackActive: Bool = false

    init() {
        setupSpeex()
    }

    deinit {
        if let pp = preprocessState {
            speex_preprocess_state_destroy(pp)
        }
        if let echo = echoState {
            speex_echo_state_destroy(echo)
        }
    }

    private func setupSpeex() {
        guard let echo = speex_echo_state_init(subFrameSize, filterLength) else { return }
        var sr = sampleRate
        speex_echo_ctl(echo, SPEEX_ECHO_SET_SAMPLING_RATE, &sr)
        self.echoState = echo

        if let pp = speex_preprocess_state_init(subFrameSize, sampleRate) {
            // SPEEX_PREPROCESS_SET_ECHO_STATE 的第三个参数直接接收 SpeexEchoState*（不是二级指针）
            speex_preprocess_ctl(pp, SPEEX_PREPROCESS_SET_ECHO_STATE, UnsafeMutableRawPointer(echo))

            // 强力抑制非双讲时的残余音乐回声（-45 dB），同时在用户说话双讲时适度抑制（-25 dB）保留人声清晰度
            var echoSuppress: Int32 = -45
            var echoSuppressActive: Int32 = -25
            var denoise: Int32 = 1
            var noiseSuppress: Int32 = -15
            speex_preprocess_ctl(pp, SPEEX_PREPROCESS_SET_ECHO_SUPPRESS, &echoSuppress)
            speex_preprocess_ctl(pp, SPEEX_PREPROCESS_SET_ECHO_SUPPRESS_ACTIVE, &echoSuppressActive)
            speex_preprocess_ctl(pp, SPEEX_PREPROCESS_SET_DENOISE, &denoise)
            speex_preprocess_ctl(pp, SPEEX_PREPROCESS_SET_NOISE_SUPPRESS, &noiseSuppress)
            self.preprocessState = pp
        }
    }

    /// 喂入本机外放参考音频（16kHz Int16 单声道）
    func feedPlaybackReference(_ samples: UnsafeBufferPointer<Int16>) {
        refFIFO.push(samples)
    }

    func feedPlaybackReference(_ samples: [Int16]) {
        refFIFO.push(samples)
    }

    func reset() {
        refFIFO.clear()
        refActiveHoldFrames = 0
        isPlaybackActive = false
        if let echo = echoState {
            speex_echo_state_reset(echo)
        }
    }

    /// 处理一帧 20ms 麦克风 PCM（640 字节 / 320 采样），返回消除外放回声后的 20ms PCM。
    /// 当本机没有外放声音时，原样零损耗返回输入帧。
    func processMicFrame(_ micPCM: Data) -> Data {
        let totalSamples = micPCM.count / 2
        let subCount = Int(subFrameSize)
        guard totalSamples > 0, totalSamples % subCount == 0,
              let echo = echoState else {
            return micPCM
        }

        var fullRef = [Int16](repeating: 0, count: totalSamples)
        let hasRef = refFIFO.pop(count: totalSamples, into: &fullRef)
        let refRMS = hasRef ? computeRMS(fullRef) : 0.0

        if refRMS > 0.0018 {
            refActiveHoldFrames = 25 // 500ms hold
        } else if refActiveHoldFrames > 0 {
            refActiveHoldFrames -= 1
        }
        isPlaybackActive = (refActiveHoldFrames > 0)

        // 本机无外放声音 -> 100% 原始透传，零音质损耗、零额外计算
        guard isPlaybackActive else {
            return micPCM
        }

        var outSamples = [Int16](repeating: 0, count: totalSamples)
        var inRMS: Double = 0

        micPCM.withUnsafeBytes { raw in
            guard let micBase = raw.bindMemory(to: Int16.self).baseAddress else { return }
            inRMS = computeRMS(UnsafeBufferPointer(start: micBase, count: totalSamples))

            let chunks = totalSamples / subCount
            for c in 0..<chunks {
                let offset = c * subCount
                for i in 0..<subCount {
                    micSubFrame[i] = micBase[offset + i]
                    refSubFrame[i] = fullRef[offset + i]
                }

                speex_echo_cancellation(echo, &micSubFrame, &refSubFrame, &outSubFrame)
                if let pp = preprocessState {
                    speex_preprocess_run(pp, &outSubFrame)
                }

                for i in 0..<subCount {
                    outSamples[offset + i] = outSubFrame[i]
                }
            }
        }

        let now = Date()
        if now.timeIntervalSince(lastTelemetryTime) >= 3.0 {
            lastTelemetryTime = now
            let outRMS = computeRMS(outSamples)
            let attenDB = 20.0 * log10(max(inRMS, 1e-6) / max(outRMS, 1e-6))
            AppLog.shared.info(
                "AEC",
                String(format: "active refRMS=%.4f inRMS=%.4f outRMS=%.4f reduction=%.1fdB", refRMS, inRMS, outRMS, attenDB)
            )
        }

        return outSamples.withUnsafeBytes { Data($0) }
    }

    private func computeRMS(_ samples: [Int16]) -> Double {
        samples.withUnsafeBufferPointer { computeRMS($0) }
    }

    private func computeRMS(_ samples: UnsafeBufferPointer<Int16>) -> Double {
        guard let base = samples.baseAddress, !samples.isEmpty else { return 0 }
        let n = samples.count
        if floatScratch.count < n {
            floatScratch = [Float](repeating: 0, count: n)
        }
        var rms: Float = 0
        vDSP_vflt16(base, 1, &floatScratch, 1, vDSP_Length(n))
        vDSP_rmsqv(floatScratch, 1, &rms, vDSP_Length(n))
        return Double(rms) / 32768.0
    }
}
