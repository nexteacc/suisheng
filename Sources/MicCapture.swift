import Foundation
import AVFoundation
import CoreAudio

/// 麦克风设备信息
struct AudioInputDevice: Identifiable, Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

/// 麦克风采集器：AVAudioEngine 持续收音，转为 16 kHz / 单声道 / 16-bit PCM，带 300ms 环形缓存
final class MicCapture {
    /// 20ms 帧回调（640 字节，16kHz 16-bit mono）
    var onPCMFrame: ((Data) -> Void)?
    var onError: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private let audioQueue = DispatchQueue(label: "com.sheng.suisheng.mic", qos: .userInteractive)
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat!
    private var pcmAccumulator = Data()
    private var preRollBuffer = Data()
    private var loggedFirstFrame = false
    private var startRequestedAt: Date?
    private var activeDeviceUID: String = ""
    private(set) var isRunning = false

    /// 300ms @ 16kHz * 2 bytes = 9600 bytes
    private let maxPreRollBytes = 9600
    /// 20ms @ 16kHz * 2 bytes = 640 bytes
    private let frameBytes = 640

    init() {
        targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16000,
            channels: 1,
            interleaved: true
        )!
    }

    static func authorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    static func requestPermission(completion: @escaping (Bool) -> Void) {
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }

    /// 列出系统所有音频输入设备
    static func listInputDevices() -> [AudioInputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return []
        }

        var results: [AudioInputDevice] = []
        for devID in deviceIDs {
            // 检查是否有输入声道
            var streamAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(devID, &streamAddress, 0, nil, &streamSize) == noErr,
                  streamSize > 0 else { continue }

            let bufferListPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(streamSize), alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { bufferListPtr.deallocate() }
            guard AudioObjectGetPropertyData(devID, &streamAddress, 0, nil, &streamSize, bufferListPtr) == noErr else { continue }
            let bufferList = UnsafeMutableAudioBufferListPointer(bufferListPtr.assumingMemoryBound(to: AudioBufferList.self))
            let inputChannels = bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
            guard inputChannels > 0 else { continue }

            let name = getStringProperty(deviceID: devID, selector: kAudioObjectPropertyName) ?? "未知麦克风"
            let uid = getStringProperty(deviceID: devID, selector: kAudioDevicePropertyDeviceUID) ?? "\(devID)"
            results.append(AudioInputDevice(id: devID, uid: uid, name: name))
        }
        return results
    }

    static func defaultInputDeviceName() -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devID) == noErr else {
            return "系统默认麦克风"
        }
        return getStringProperty(deviceID: devID, selector: kAudioObjectPropertyName) ?? "系统默认麦克风"
    }

    private static func getStringProperty(deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfStr) == noErr,
              let value = cfStr?.takeRetainedValue() else { return nil }
        return value as String
    }

    /// 在音频串行队列内幂等确保麦克风已启动（解决主线程读旧 isRunning 导致的开关错位竞态）
    func ensureRunning(preferredDeviceUID: String = "", forceRestart: Bool = false) {
        audioQueue.async { [weak self] in
            guard let self else { return }
            if self.isRunning && !forceRestart && self.activeDeviceUID == preferredDeviceUID {
                return
            }
            self.startLocked(preferredDeviceUID: preferredDeviceUID)
        }
    }

    func start(preferredDeviceUID: String = "") {
        ensureRunning(preferredDeviceUID: preferredDeviceUID, forceRestart: true)
    }

    private func startLocked(preferredDeviceUID: String) {
        self.startRequestedAt = Date()
        self.stopLocked()

        guard Self.authorizationStatus() == .authorized else {
            self.onError?("尚未获得麦克风权限")
            return
        }

        let inputNode = self.engine.inputNode
        self.activeDeviceUID = preferredDeviceUID

        // 如果用户指定了特定麦克风，尝试绑定到 inputNode 的 AudioUnit
        if !preferredDeviceUID.isEmpty,
           let device = Self.listInputDevices().first(where: { $0.uid == preferredDeviceUID }),
           let audioUnit = inputNode.audioUnit {
            var devID = device.id
            AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
        }

            // 注：在部分 Intel Mac 上无播放节点直接开 setVoiceProcessingEnabled(true) 会导致回调全 0 静音，
            // 因此采用最稳定的原生 AVAudioEngine 采集路径，确保任何机型都能稳定拿到真实语音。
            let hwFormat = inputNode.outputFormat(forBus: 0)
            guard hwFormat.sampleRate > 0 && hwFormat.channelCount > 0 else {
                AppLog.shared.error("Mic", "invalid hwFormat: rate=\(hwFormat.sampleRate) ch=\(hwFormat.channelCount)")
                self.onError?("当前麦克风不可用")
                return
            }

            guard let conv = AVAudioConverter(from: hwFormat, to: self.targetFormat) else {
                AppLog.shared.error("Mic", "failed to create AVAudioConverter")
                self.onError?("无法初始化音频采样率转换器")
                return
            }
            self.converter = conv
            self.pcmAccumulator.removeAll()
            self.preRollBuffer.removeAll()
            self.loggedFirstFrame = false

            inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
                self?.handleTapBuffer(buffer)
            }

            do {
                self.engine.prepare()
                try self.engine.start()
                self.isRunning = true
                let openMs = self.startRequestedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
                AppLog.shared.info("Mic", "started openMs=\(openMs)ms rate=\(Int(hwFormat.sampleRate)) ch=\(hwFormat.channelCount) prefUID=\(preferredDeviceUID.isEmpty ? "default" : preferredDeviceUID)")
            } catch {
                inputNode.removeTap(onBus: 0)
                AppLog.shared.error("Mic", "start failed: \(error.localizedDescription)")
                self.onError?("启动麦克风失败：\(error.localizedDescription)")
            }
    }

    func stop() {
        audioQueue.async { [weak self] in
            self?.stopLocked()
        }
    }

    /// 取出最近 300ms 缓存（开口触发时一次性补发，避免丢第一个字）
    func consumePreRoll() -> Data {
        audioQueue.sync {
            let data = preRollBuffer
            preRollBuffer.removeAll(keepingCapacity: true)
            return data
        }
    }

    private func stopLocked() {
        if isRunning {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            engine.reset()
            isRunning = false
            AppLog.shared.info("Mic", "stopped")
        }
        converter = nil
        pcmAccumulator.removeAll()
        preRollBuffer.removeAll()
    }

    private func handleTapBuffer(_ inputBuffer: AVAudioPCMBuffer) {
        audioQueue.async { [weak self] in
            guard let self, let converter = self.converter, self.isRunning else { return }

            let ratio = self.targetFormat.sampleRate / inputBuffer.format.sampleRate
            let outCapacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 32
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: self.targetFormat, frameCapacity: outCapacity) else { return }

            var error: NSError?
            var provided = false
            let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
                if provided {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                provided = true
                outStatus.pointee = .haveData
                return inputBuffer
            }

            guard status != .error, error == nil, outBuffer.frameLength > 0,
                  let chData = outBuffer.int16ChannelData else { return }

            if !self.loggedFirstFrame {
                self.loggedFirstFrame = true
                var peak: Int16 = 0
                for i in 0..<Int(outBuffer.frameLength) {
                    let v = chData[0][i]
                    let a = v == Int16.min ? Int16.max : abs(v)
                    if a > peak { peak = a }
                }
                let firstFrameMs = self.startRequestedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
                AppLog.shared.info("Mic", "first converted buffer totalMs=\(firstFrameMs)ms frames=\(outBuffer.frameLength) peak=\(peak)")
            }

            let byteCount = Int(outBuffer.frameLength) * MemoryLayout<Int16>.size
            let chunk = Data(bytes: chData[0], count: byteCount)

            self.pcmAccumulator.append(chunk)
            while self.pcmAccumulator.count >= self.frameBytes {
                let frame = self.pcmAccumulator.prefix(self.frameBytes)
                self.pcmAccumulator.removeFirst(self.frameBytes)
                let frameData = Data(frame)

                // 更新 300ms 预录缓冲
                self.preRollBuffer.append(frameData)
                if self.preRollBuffer.count > self.maxPreRollBytes {
                    self.preRollBuffer.removeFirst(self.preRollBuffer.count - self.maxPreRollBytes)
                }

                self.onPCMFrame?(frameData)
            }
        }
    }
}
