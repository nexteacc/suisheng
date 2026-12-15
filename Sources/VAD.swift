import Foundation

/// 轻量本地近场人声检测（纯规则：自适应底噪 + 近场能量底线 + 信噪比 SNR + 过零率，无 AI 模型，不联网）
/// 期望输入：16 kHz、单声道、16-bit 有符号 PCM，每帧 20ms（320 采样 / 640 字节）
final class VoiceActivityDetector {
    /// 灵敏度 0.0（严格近场，抗杂音）~ 1.0（轻声也能触发）
    var sensitivity: Double = 0.65

    private var noiseFloorRMS: Double = 0.003
    private var consecutiveSpeechFrames: Int = 0
    private var consecutiveSilenceFrames: Int = 0
    private(set) var isSpeaking: Bool = false

    private let speechTriggerFrames = 3      // 连续 60ms 判为开始说话
    private let silenceReleaseFrames = 15    // 连续 300ms 判为停顿

    func reset() {
        noiseFloorRMS = 0.003
        consecutiveSpeechFrames = 0
        consecutiveSilenceFrames = 0
        isSpeaking = false
    }

    /// 处理一帧 16-bit PCM，返回当前是否处于近场人声状态
    @discardableResult
    func process(pcm16: Data) -> Bool {
        let sampleCount = pcm16.count / 2
        guard sampleCount > 0 else { return isSpeaking }

        var sumSquares: Double = 0
        var zeroCrossings: Int = 0
        var prevSign: Bool = false

        pcm16.withUnsafeBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                let s = Double(samples[i]) / 32768.0
                sumSquares += s * s
                let sign = samples[i] >= 0
                if i > 0 && sign != prevSign {
                    zeroCrossings += 1
                }
                prevSign = sign
            }
        }

        let rms = sqrt(sumSquares / Double(sampleCount))
        let zcr = Double(zeroCrossings) / Double(sampleCount)

        // 近场门控（平衡灵敏度与抗远场杂音）：
        // sensitivity = 1.0 -> minRMS 0.005, minSNR 3.5 dB
        // sensitivity = 0.65 -> minRMS 0.010, minSNR 6 dB
        // sensitivity = 0.0 -> minRMS 0.028, minSNR 13 dB
        let clamped = max(0.0, min(1.0, sensitivity))
        let minRMS = 0.028 - clamped * 0.023
        let minSNRdB = 13.0 - clamped * 9.5

        let effectiveNoise = max(0.001, noiseFloorRMS)
        let snrDB = 20.0 * log10(max(rms, 1e-6) / effectiveNoise)

        // 过零率过滤（人声通常 0.005~0.42，极高过零率多为键盘敲击/摩擦白噪）
        let zcrLikelySpeech = zcr >= 0.004 && zcr <= 0.42

        let frameIsSpeech = (rms >= minRMS) && (snrDB >= minSNRdB) && zcrLikelySpeech

        if frameIsSpeech {
            consecutiveSpeechFrames += 1
            consecutiveSilenceFrames = 0
            if consecutiveSpeechFrames >= speechTriggerFrames {
                isSpeaking = true
            }
        } else {
            // 仅在安静帧慢速更新环境底噪估计
            noiseFloorRMS = noiseFloorRMS * 0.96 + min(rms, 0.04) * 0.04
            noiseFloorRMS = max(0.001, min(0.025, noiseFloorRMS))
            consecutiveSpeechFrames = 0
            consecutiveSilenceFrames += 1
            if consecutiveSilenceFrames >= silenceReleaseFrames {
                isSpeaking = false
            }
        }

        return isSpeaking
    }
}
