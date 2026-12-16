import Foundation
import AVFoundation
import CoreAudio

/// 麦克风设备信息
struct AudioInputDevice: Identifiable, Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

/// 固定容量 O(1) 字节环形缓冲区（用于 300ms 预录音频，消除每 20ms 一次的 O(N) 内存搬移）
struct PCMByteRingBuffer {
    private var storage: [UInt8]
    private var writeIndex: Int = 0
    private(set) var count: Int = 0
    let capacity: Int

    init(capacity: Int) {
        self.capacity = max(1, capacity)
        self.storage = [UInt8](repeating: 0, count: self.capacity)
    }

    mutating func append(_ data: Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let src = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let n = data.count
            if n >= capacity {
                let startOffset = n - capacity
                storage.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress!.update(from: src.advanced(by: startOffset), count: capacity)
                }
                writeIndex = 0
                count = capacity
                return
            }

            let firstPart = min(n, capacity - writeIndex)
            storage.withUnsafeMutableBufferPointer { dst in
                dst.baseAddress!.advanced(by: writeIndex).update(from: src, count: firstPart)
                let secondPart = n - firstPart
                if secondPart > 0 {
                    dst.baseAddress!.update(from: src.advanced(by: firstPart), count: secondPart)
                }
            }
            writeIndex = (writeIndex + n) % capacity
            count = min(capacity, count + n)
        }
    }

    mutating func consumeAll() -> Data {
        guard count > 0 else { return Data() }
        var out = Data(count: count)
        let readIndex = (writeIndex - count + capacity) % capacity
        let firstPart = min(count, capacity - readIndex)
        let secondPart = count - firstPart

        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: UInt8.self).baseAddress!
            storage.withUnsafeBufferPointer { src in
                dst.update(from: src.baseAddress!.advanced(by: readIndex), count: firstPart)
                if secondPart > 0 {
                    dst.advanced(by: firstPart).update(from: src.baseAddress!, count: secondPart)
                }
            }
        }
        clear()
        return out
    }

    mutating func clear() {
        writeIndex = 0
        count = 0
    }
}

/// 麦克风采集器：AVAudioEngine 持续收音，转为 16 kHz / 单声道 / 16-bit PCM，带 O(1) 300ms 环形缓存
/// 支持快速启停（暂停时仅停流灭橙灯、不销毁硬件图，恢复开麦大幅提速）
final class MicCapture {
    /// 20ms 帧回调（640 字节，16kHz 16-bit mono）
    var onPCMFrame: ((Data) -> Void)?
    /// 可选帧级音频前处理（如回声消除 AEC）：在写入预录缓存和 VAD 之前执行
    var framePreprocessor: ((Data) -> Data)?
    var onError: ((String) -> Void)?

    private let engine = AVAudioEngine()
    private let audioQueue = DispatchQueue(label: "com.sheng.suisheng.mic", qos: .userInteractive)
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat!
    private var pcmAccumulator = Data()
    private var accumulatorReadOffset: Int = 0
    private var preRollRing = PCMByteRingBuffer(capacity: 9600) // 300ms @ 16kHz * 2B
    private var loggedFirstFrame = false
    private var startRequestedAt: Date?
    private var activeDeviceUID: String = ""
    private var graphPrepared = false
    private var configChangeObserver: NSObjectProtocol?
    private(set) var isRunning = false

    /// 20ms @ 16kHz * 2 bytes = 640 bytes
    private let frameBytes = 640

    init() {
        targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16000,
            channels: 1,
            interleaved: true
        )!
        pcmAccumulator.reserveCapacity(4096)

        // 若耳机/蓝牙麦克风热插拔导致音频硬件配置变化，下次开麦自动重建图
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.audioQueue.async {
                guard let self else { return }
                let wasRunning = self.isRunning
                let uid = self.activeDeviceUID
                self.stopLocked(resetGraph: true)
                if wasRunning {
                    self.startLocked(preferredDeviceUID: uid, forceRebuild: true)
                }
            }
        }
    }

    deinit {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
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
            self.startLocked(preferredDeviceUID: preferredDeviceUID, forceRebuild: forceRestart)
        }
    }

    func start(preferredDeviceUID: String = "") {
        ensureRunning(preferredDeviceUID: preferredDeviceUID, forceRestart: true)
    }

    /// 停止麦克风采集（橙色麦克风指示灯立即熄灭）。
    /// resetGraph = false 时保留已编译的音频图，下次按 Fn 开麦大幅提速。
    func stop(resetGraph: Bool = false) {
        audioQueue.async { [weak self] in
            self?.stopLocked(resetGraph: resetGraph)
        }
    }

    /// 取出最近 300ms 缓存（开口触发时一次性补发，避免丢第一个字）
    func consumePreRoll() -> Data {
        audioQueue.sync {
            preRollRing.consumeAll()
        }
    }

    // MARK: - Internal (audioQueue)

    private func startLocked(preferredDeviceUID: String, forceRebuild: Bool) {
        self.startRequestedAt = Date()

        guard Self.authorizationStatus() == .authorized else {
            self.onError?("尚未获得麦克风权限")
            return
        }

        // 快速路径：音频图与转换器已就绪且未切换设备 -> 直接 engine.start()，跳过硬件图重建
        if !forceRebuild && graphPrepared && converter != nil && activeDeviceUID == preferredDeviceUID {
            pcmAccumulator.removeAll(keepingCapacity: true)
            accumulatorReadOffset = 0
            preRollRing.clear()
            loggedFirstFrame = false
            do {
                try engine.start()
                isRunning = true
                let openMs = startRequestedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
                AppLog.shared.info("Mic", "started(fast) openMs=\(openMs)ms prefUID=\(preferredDeviceUID.isEmpty ? "default" : preferredDeviceUID)")
                return
            } catch {
                AppLog.shared.warn("Mic", "fast start failed (\(error.localizedDescription)) -> rebuilding graph")
            }
        }

        // 完整重建路径
        stopLocked(resetGraph: true)

        let inputNode = self.engine.inputNode
        self.activeDeviceUID = preferredDeviceUID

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
        self.pcmAccumulator.removeAll(keepingCapacity: true)
        self.accumulatorReadOffset = 0
        self.preRollRing.clear()
        self.loggedFirstFrame = false

        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            self?.handleTapBuffer(buffer)
        }

        do {
            self.engine.prepare()
            try self.engine.start()
            self.graphPrepared = true
            self.isRunning = true
            let openMs = self.startRequestedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
            AppLog.shared.info("Mic", "started openMs=\(openMs)ms rate=\(Int(hwFormat.sampleRate)) ch=\(hwFormat.channelCount) prefUID=\(preferredDeviceUID.isEmpty ? "default" : preferredDeviceUID)")
        } catch {
            inputNode.removeTap(onBus: 0)
            self.graphPrepared = false
            AppLog.shared.error("Mic", "start failed: \(error.localizedDescription)")
            self.onError?("启动麦克风失败：\(error.localizedDescription)")
        }
    }

    private func stopLocked(resetGraph: Bool) {
        if isRunning {
            engine.stop()
            isRunning = false
            AppLog.shared.info("Mic", "stopped\(resetGraph ? "(reset)" : "(fast)")")
        }
        if resetGraph {
            if graphPrepared {
                engine.inputNode.removeTap(onBus: 0)
            }
            engine.reset()
            graphPrepared = false
            converter = nil
        }
        pcmAccumulator.removeAll(keepingCapacity: true)
        accumulatorReadOffset = 0
        preRollRing.clear()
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
            self.pcmAccumulator.append(UnsafeBufferPointer(start: chData[0], count: Int(outBuffer.frameLength)))

            while self.pcmAccumulator.count - self.accumulatorReadOffset >= self.frameBytes {
                let start = self.accumulatorReadOffset
                let end = start + self.frameBytes
                let rawFrame = self.pcmAccumulator.subdata(in: start..<end)
                self.accumulatorReadOffset = end

                let processedFrame = self.framePreprocessor?(rawFrame) ?? rawFrame

                // O(1) 写入 300ms 环形预录缓冲（已消除外放回声）
                self.preRollRing.append(processedFrame)
                self.onPCMFrame?(processedFrame)
            }

            // 惰性回收已读前缀，避免每帧 O(N) 搬运
            if self.accumulatorReadOffset == self.pcmAccumulator.count {
                self.pcmAccumulator.removeAll(keepingCapacity: true)
                self.accumulatorReadOffset = 0
            } else if self.accumulatorReadOffset >= 4096 {
                self.pcmAccumulator.removeSubrange(0..<self.accumulatorReadOffset)
                self.accumulatorReadOffset = 0
            }
            _ = byteCount
        }
    }
}
