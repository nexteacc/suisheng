import Foundation
import CoreAudio
import AudioToolbox
import AVFoundation

/// 本机系统外放音频参考流采集器（基于 macOS 14.2+ 原生 CoreAudio Process Tap，无需虚拟声卡）
/// 仅用于向 AcousticEchoCanceller 提供扬声器参考信号，绝不静音外放、绝不保存录音。
final class SystemAudioTap {
    /// 回调：16 kHz / 单声道 / 16-bit PCM 参考样本
    var onReferenceSamples: ((UnsafeBufferPointer<Int16>) -> Void)?

    private let queue = DispatchQueue(label: "com.sheng.suisheng.systap", qos: .userInteractive)
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?
    private let targetFormat: AVAudioFormat
    private var loggedFirstRef = false
    private var loggedFirstNonZeroRef = false
    private var ioCallbackCount = 0
    private(set) var isRunning = false
    private(set) var lastError: String?

    init() {
        self.targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16000,
            channels: 1,
            interleaved: true
        )!
    }

    deinit {
        stop()
    }

    /// 当前系统默认输出设备是否是「耳机/蓝牙设备」（戴耳机时声音不漏进机身麦克风，无需跑 AEC）
    static func isUsingHeadphonesOrBluetoothOutput() -> Bool {
        guard let devID = defaultOutputDeviceID() else { return false }

        // 1. 蓝牙音频（AirPods / 蓝牙耳机）
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(devID, &transportAddr, 0, nil, &size, &transport) == noErr {
            if transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE {
                return true
            }
        }

        // 2. 有线 3.5mm 耳机孔（'hdpn' = 0x6864706e）
        var dataSource: UInt32 = 0
        var dsSize = UInt32(MemoryLayout<UInt32>.size)
        var dsAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        if AudioObjectGetPropertyData(devID, &dsAddr, 0, nil, &dsSize, &dataSource) == noErr {
            let headphonesFourCC: UInt32 = 0x6864706E // 'hdpn'
            if dataSource == headphonesFourCC {
                return true
            }
        }
        return false
    }

    func start() {
        queue.async { [weak self] in
            self?.startLocked()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    // MARK: - Internal (queue)

    private func startLocked() {
        if isRunning { return }

        guard #available(macOS 14.2, *) else {
            lastError = "系统版本低于 macOS 14.2"
            AppLog.shared.warn("AEC", "SystemAudioTap requires macOS 14.2+")
            return
        }

        if Self.isUsingHeadphonesOrBluetoothOutput() {
            AppLog.shared.info("AEC", "output is headphones/bluetooth -> bypass SystemAudioTap")
            return
        }

        guard let outputUID = Self.defaultOutputDeviceUID() else {
            lastError = "未找到默认音频输出设备"
            AppLog.shared.warn("AEC", "no default output device UID")
            return
        }

        // 1. 创建全局单声道混音 Process Tap（不静音外放、仅当前进程私有可见）
        let tapDesc = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        tapDesc.name = "SuiSheng AEC Reference Tap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .unmuted

        var newTapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &newTapID)
        guard tapStatus == noErr, newTapID != AudioObjectID(kAudioObjectUnknown) else {
            lastError = "创建系统音频参考流失败（status=\(tapStatus)，请在系统设置 → 隐私与安全性 → 录屏与系统录音中允许随声）"
            AppLog.shared.warn("AEC", "AudioHardwareCreateProcessTap failed status=\(tapStatus)")
            return
        }
        self.tapID = newTapID

        // 2. 读取官方 Tap UID 与实际流格式
        let tapUID = Self.tapUID(for: newTapID) ?? tapDesc.uuid.uuidString
        var asbd = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtStatus = AudioObjectGetPropertyData(newTapID, &fmtAddr, 0, nil, &asbdSize, &asbd)
        guard fmtStatus == noErr, asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0,
              let srcFmt = AVAudioFormat(streamDescription: &asbd),
              let conv = AVAudioConverter(from: srcFmt, to: targetFormat) else {
            AppLog.shared.warn("AEC", "failed to inspect tap format status=\(fmtStatus) rate=\(asbd.mSampleRate)")
            stopLocked()
            return
        }
        self.sourceFormat = srcFmt
        self.converter = conv

        // 3. 用私有聚合设备包装 Tap（以默认扬声器为主时钟，保持采样同步）
        let aggUID = "com.sheng.suisheng.aec.agg.\(UUID().uuidString)"
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "SuiSheng AEC Reference",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: tapUID
                ]
            ]
        ]

        var newAggID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID)
        guard aggStatus == noErr, newAggID != AudioObjectID(kAudioObjectUnknown) else {
            lastError = "创建 AEC 聚合设备失败（status=\(aggStatus)）"
            AppLog.shared.warn("AEC", "AudioHardwareCreateAggregateDevice failed status=\(aggStatus)")
            stopLocked()
            return
        }
        self.aggregateDeviceID = newAggID

        // 4. 注册 IOProc 回调，把系统外放音频转为 16kHz Int16 单声道参考流
        var newIOProcID: AudioDeviceIOProcID?
        let ioStatus = AudioDeviceCreateIOProcIDWithBlock(&newIOProcID, newAggID, queue) { [weak self] _, inInputData, _, _, _ in
            self?.handleIOInput(inInputData)
        }
        guard ioStatus == noErr, let procID = newIOProcID else {
            lastError = "创建参考音频回调失败（status=\(ioStatus)）"
            AppLog.shared.warn("AEC", "AudioDeviceCreateIOProcIDWithBlock failed status=\(ioStatus)")
            stopLocked()
            return
        }
        self.ioProcID = procID

        let startStatus = AudioDeviceStart(newAggID, procID)
        guard startStatus == noErr else {
            lastError = "启动参考音频采集失败（status=\(startStatus)）"
            AppLog.shared.warn("AEC", "AudioDeviceStart failed status=\(startStatus)")
            stopLocked()
            return
        }

        self.loggedFirstRef = false
        self.loggedFirstNonZeroRef = false
        self.ioCallbackCount = 0
        self.lastError = nil
        self.isRunning = true
        AppLog.shared.info("AEC", "SystemAudioTap started rate=\(Int(asbd.mSampleRate)) ch=\(asbd.mChannelsPerFrame) fmtFlags=\(asbd.mFormatFlags) tapUID=\(tapUID) outputUID=\(outputUID)")
    }

    private func stopLocked() {
        if let procID = ioProcID, aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            AudioDeviceStop(aggregateDeviceID, procID)
            AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
            ioProcID = nil
        }
        if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }
        if #available(macOS 14.2, *), tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
        converter = nil
        sourceFormat = nil
        if isRunning {
            isRunning = false
            AppLog.shared.info("AEC", "SystemAudioTap stopped")
        }
    }

    private func handleIOInput(_ inputListPtr: UnsafePointer<AudioBufferList>) {
        guard isRunning, let srcFmt = sourceFormat, let conv = converter else { return }

        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inputListPtr))
        guard let firstBuf = abl.first, firstBuf.mData != nil, firstBuf.mDataByteSize > 0 else { return }

        let bytesPerFrame = max(1, Int(srcFmt.streamDescription.pointee.mBytesPerFrame))
        let frameCount = AVAudioFrameCount(Int(firstBuf.mDataByteSize) / bytesPerFrame)
        guard frameCount > 0,
              let inBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: frameCount) else { return }
        inBuf.frameLength = frameCount

        // 把 CoreAudio AudioBufferList 拷入 AVAudioPCMBuffer
        let dstList = UnsafeMutableAudioBufferListPointer(inBuf.mutableAudioBufferList)
        let copyCount = min(abl.count, dstList.count)
        for i in 0..<copyCount {
            if let s = abl[i].mData, let d = dstList[i].mData {
                let n = min(Int(abl[i].mDataByteSize), Int(dstList[i].mDataByteSize))
                memcpy(d, s, n)
                dstList[i].mDataByteSize = UInt32(n)
            }
        }

        let ratio = targetFormat.sampleRate / srcFmt.sampleRate
        let outCap = AVAudioFrameCount(ceil(Double(frameCount) * ratio)) + 32
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { return }

        var err: NSError?
        var provided = false
        let status = conv.convert(to: outBuf, error: &err) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return inBuf
        }

        guard status != .error, err == nil, outBuf.frameLength > 0,
              let ch = outBuf.int16ChannelData else { return }

        let sampleCount = Int(outBuf.frameLength)
        ioCallbackCount += 1
        var peak: Int16 = 0
        for i in 0..<sampleCount {
            let v = ch[0][i]
            let a = v == Int16.min ? Int16.max : abs(v)
            if a > peak { peak = a }
        }
        if !loggedFirstRef {
            loggedFirstRef = true
            AppLog.shared.info("AEC", "SystemAudioTap first chunk bufs=\(abl.count) inBytes=\(firstBuf.mDataByteSize) outSamples=\(sampleCount) peak=\(peak)")
        }
        if !loggedFirstNonZeroRef && peak > 10 {
            loggedFirstNonZeroRef = true
            AppLog.shared.info("AEC", "SystemAudioTap first NON-ZERO reference audio! peak=\(peak) cbCount=\(ioCallbackCount)")
        }
        onReferenceSamples?(UnsafeBufferPointer(start: ch[0], count: sampleCount))
    }

    // MARK: - CoreAudio Output Device Helpers

    private static func tapUID(for tapID: AudioObjectID) -> String? {
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &cfStr) == noErr,
              let uid = cfStr?.takeRetainedValue() else {
            return nil
        }
        return uid as String
    }

    private static func defaultOutputDeviceID() -> AudioDeviceID? {
        var devID: AudioDeviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID) == noErr,
              devID != AudioObjectID(kAudioObjectUnknown) else {
            return nil
        }
        return devID
    }

    private static func defaultOutputDeviceUID() -> String? {
        guard let devID = defaultOutputDeviceID() else { return nil }
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(devID, &addr, 0, nil, &size, &cfStr) == noErr,
              let uid = cfStr?.takeRetainedValue() else {
            return nil
        }
        return uid as String
    }
}
