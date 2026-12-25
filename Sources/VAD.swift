import Foundation
import Accelerate

/// 轻量本地近场人声检测（Accelerate vDSP SIMD 向量化 + 自适应底噪 + 近场门控 + SNR + 过零率）
/// 期望输入：16 kHz、单声道、16-bit 有符号 PCM，每帧 20ms（320 采样 / 640 字节）
final class VoiceActivityDetector {
    /// 灵敏度 0.0（严格近场，抗杂音）~ 1.0（轻声也能触发）
    var sensitivity: Double = 0.65

    private(set) var frameRMS = 0.0
    private(set) var triggerRMS = 0.0
    private(set) var triggerSNR = 0.0
    private var noiseFloorRMS: Double = 0.003
    private var consecutiveSpeechFrames: Int = 0
    var hasVoiceFrame: Bool { consecutiveSpeechFrames > 0 }
    var sustainedVoice: Bool { consecutiveSpeechFrames >= 13 }
    private var consecutiveSilenceFrames: Int = 0
    private var floatScratch: [Float] = [Float](repeating: 0, count: 320)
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

        if floatScratch.count < sampleCount {
            floatScratch = [Float](repeating: 0, count: sampleCount)
        }

        var rmsFloat: Float = 0
        var zeroCrossings: Int = 0

        pcm16.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: Int16.self).baseAddress else { return }

            // SIMD 向量化：Int16 -> Float 并直接计算 RMS，免去标量平方累加循环
            vDSP_vflt16(base, 1, &floatScratch, 1, vDSP_Length(sampleCount))
            vDSP_rmsqv(floatScratch, 1, &rmsFloat, vDSP_Length(sampleCount))

            var prevSign = base[0] >= 0
            for i in 1..<sampleCount {
                let sign = base[i] >= 0
                if sign != prevSign {
                    zeroCrossings += 1
                    prevSign = sign
                }
            }
        }

        let rms = Double(rmsFloat) / 32768.0
        frameRMS = rms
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
            if consecutiveSpeechFrames >= speechTriggerFrames && !isSpeaking {
                triggerRMS = rms
                triggerSNR = snrDB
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
