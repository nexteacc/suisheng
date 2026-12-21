import Foundation

/// 内置自检（通过 `./SuiSheng --self-test` 运行），验证协议、解压、配置、分句追踪和 VAD 逻辑
enum SelfTestRunner {
    private static var failures: [String] = []

    private static func expect(_ condition: Bool, _ name: String) {
        if condition {
            print("  [PASS] \(name)")
        } else {
            print("  [FAIL] \(name)")
            failures.append(name)
        }
    }

    static func runAll() -> Int32 {
        failures.removeAll()
        print("== 随声 自检开始 ==")

        testEnvParsing()
        testProtocolEncodeFullClientRequest()
        testProtocolEncodeAudioPacket()
        testProtocolDecodeServerResponsePlainAndGzip()
        testProtocolDecodeErrorPacket()
        testUtteranceTracker()
        testSilentUtterance()
        testWarmupTiming()
        var startup = StartupAudio()
        let small = Data(repeating: 1, count: 1920)
        for _ in 0..<40 { startup.append(small) }
        expect(startup.chunks.count == 40 && startup.droppedBytes == 0, "慢握手保留超过 30 个小包")
        let large = Data(repeating: 2, count: 6400)
        for _ in 0..<19 { startup.append(large) }
        expect(startup.byteCount == 192000 && startup.droppedBytes == 6400, "混合包按六秒音频封顶")
        expect(startup.chunks.first == small && startup.chunks.last == large, "缓存顺序与重放顺序一致")
        testVADSilenceAndSpeech()
        testAutoFocusCandidateRanking()
        testCoordinatorStateMachineNoRecursion()
        testDirectDiffEngineStreamingAndCorrections()
        testHotKeyShortcutFormatting()
        testPCMRingBufferWraparound()
        testAcousticEchoCancellerConvergence()

        if failures.isEmpty {
            print("== 全部通过 ==")
            return 0
        } else {
            print("== 失败 \(failures.count) 项：\(failures.joined(separator: ", ")) ==")
            return 1
        }
    }

    private static func testEnvParsing() {
        let sample = """
        # comment line
        DOUBAO_API_KEY="key_abc_xyz"
        EMPTY_KEY=
        SINGLE_QUOTED='volc.seedasr.sauc.duration'
        """
        let parsed = AppConfig.parseEnvContent(sample)
        expect(parsed["DOUBAO_API_KEY"] == "key_abc_xyz", "env 解析并去除双引号")
        expect(parsed["EMPTY_KEY"] == "", "env 保留空值")
        expect(parsed["SINGLE_QUOTED"] == "volc.seedasr.sauc.duration", "env 去除单引号")
    }

    private static func testProtocolEncodeFullClientRequest() {
        do {
            let packet = try DoubaoProtocol.encodeFullClientRequest(
                enablePunc: true,
                enableDDC: true
            )
            expect(packet.count > 8, "FullClientRequest 长度正确")
            expect(packet[0] == 0x11, "FullClientRequest Header[0] == 0x11")
            expect(packet[1] == 0x10, "FullClientRequest Header[1] == 0x10")
            expect(packet[2] == 0x10, "FullClientRequest Header[2] == 0x10 (JSON, no gzip)")
            expect(packet[3] == 0x00, "FullClientRequest Header[3] == 0x00")
            let jsonData = packet.subdata(in: 8..<packet.count)
            let obj = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any]
            let req = obj?["request"] as? [String: Any]
            expect(req?["model_name"] as? String == "bigmodel", "FullClientRequest model_name == bigmodel")
            expect(req?["show_utterances"] as? Bool == true, "FullClientRequest show_utterances == true")
            expect(req?["language"] == nil, "FullClientRequest 自动语言不传 language")
            expect(req?["end_window_size"] == nil, "FullClientRequest 不传强制短 end_window_size")
        } catch {
            expect(false, "FullClientRequest 编码异常: \(error)")
        }
    }

    private static func testProtocolEncodeAudioPacket() {
        let pcm = Data(repeating: 0x2A, count: 640)
        let normal = DoubaoProtocol.encodeAudioPacket(pcm, isLast: false)
        expect(normal[0] == 0x11 && normal[1] == 0x20 && normal[2] == 0x00, "普通音频包头正确")
        expect(normal.count == 8 + 640, "普通音频包总长正确")

        let last = DoubaoProtocol.encodeAudioPacket(Data(), isLast: true)
        expect(last[1] == 0x22, "结束音频包标志 == 0x22")
    }

    private static func testProtocolDecodeServerResponsePlainAndGzip() {
        let jsonStr = """
        {"result":{"text":"今天货物已经发出了","utterances":[{"text":"今天货物已经发出了","definite":true}]}}
        """
        let jsonData = jsonStr.data(using: .utf8)!

        // 明文响应（含正序号）
        var plainPkt = DoubaoProtocol.makeHeader(
            type: .fullServerResponse,
            flags: .posSequence,
            serialization: .json,
            compression: .none
        )
        var seq: UInt32 = UInt32(1).bigEndian
        withUnsafeBytes(of: &seq) { plainPkt.append(contentsOf: $0) }
        var len: UInt32 = UInt32(jsonData.count).bigEndian
        withUnsafeBytes(of: &len) { plainPkt.append(contentsOf: $0) }
        plainPkt.append(jsonData)

        do {
            let decoded = try DoubaoProtocol.decodeServerPacket(plainPkt)
            if case .response(let s, let isLast, let payload) = decoded {
                expect(s == 1 && !isLast, "明文响应序号与尾包标志")
                expect(payload.result?.utterances?.first?.text == "今天货物已经发出了", "明文响应文本解码")
            } else {
                expect(false, "明文响应类型不匹配")
            }
        } catch {
            expect(false, "明文响应解码异常: \(error)")
        }

        // Gzip 压缩尾包响应
        do {
            let gz = try DoubaoProtocol.gzip(jsonData)
            var gzPkt = DoubaoProtocol.makeHeader(
                type: .fullServerResponse,
                flags: .negWithSequence,
                serialization: .json,
                compression: .gzip
            )
            var negSeq: UInt32 = UInt32(bitPattern: Int32(-2)).bigEndian
            withUnsafeBytes(of: &negSeq) { gzPkt.append(contentsOf: $0) }
            var gzLen: UInt32 = UInt32(gz.count).bigEndian
            withUnsafeBytes(of: &gzLen) { gzPkt.append(contentsOf: $0) }
            gzPkt.append(gz)

            let decoded = try DoubaoProtocol.decodeServerPacket(gzPkt)
            if case .response(let s, let isLast, let payload) = decoded {
                expect(s == -2 && isLast, "Gzip 尾包序号与 isLast")
                expect(payload.result?.text == "今天货物已经发出了", "Gzip 解压与 JSON 解码")
            } else {
                expect(false, "Gzip 响应类型不匹配")
            }
        } catch {
            expect(false, "Gzip 响应解码异常: \(error)")
        }
    }

    private static func testProtocolDecodeErrorPacket() {
        let msgData = "invalid token".data(using: .utf8)!
        var pkt = DoubaoProtocol.makeHeader(
            type: .serverErrorResponse,
            flags: .none,
            serialization: .none,
            compression: .none
        )
        var code: UInt32 = UInt32(45000001).bigEndian
        withUnsafeBytes(of: &code) { pkt.append(contentsOf: $0) }
        var len: UInt32 = UInt32(msgData.count).bigEndian
        withUnsafeBytes(of: &len) { pkt.append(contentsOf: $0) }
        pkt.append(msgData)

        do {
            let decoded = try DoubaoProtocol.decodeServerPacket(pkt)
            expect(decoded == .error(code: 45000001, message: "invalid token"), "错误包解码")
        } catch {
            expect(false, "错误包解码异常: \(error)")
        }
    }

    private static func testUtteranceTracker() {
        let tracker = UtteranceTracker()

        // 第 1 次返回：第一句还在识别中
        let d1 = tracker.apply(.init(text: "今天或无", utterances: [
            .init(text: "今天或无", definite: false, startTime: 0, endTime: 500)
        ]))
        expect(d1.newlyDefinite.isEmpty && d1.partial == "今天或无", "Tracker 阶段 1：中间结果")

        // 第 2 次返回：第一句被纠错并定稿，第二句开始
        let d2 = tracker.apply(.init(text: "今天货物已经发出，预计", utterances: [
            .init(text: "今天货物已经发出，", definite: true, startTime: 0, endTime: 1200),
            .init(text: "预计", definite: false, startTime: 1200, endTime: 1500)
        ]))
        expect(d2.newlyDefinite == ["今天货物已经发出，"] && d2.partial == "预计", "Tracker 阶段 2：首句定稿 + 次句预览")

        // 第 3 次返回：第二句继续增长，首句不会重复提交
        let d3 = tracker.apply(.init(text: "今天货物已经发出，预计周五到。", utterances: [
            .init(text: "今天货物已经发出，", definite: true, startTime: 0, endTime: 1200),
            .init(text: "预计周五到。", definite: true, startTime: 1200, endTime: 2100)
        ]))
        expect(d3.newlyDefinite == ["预计周五到。"] && d3.partial == "", "Tracker 阶段 3：次句定稿且首句不重复")
    }

    private static func testWarmupTiming() {
        var timing = WarmupTiming()
        expect(timing.leadMs == 1500, "未测速时提前 1.5 秒预热")
        for ms in [572, 1062, 1757, 1014, 781] { timing.record(milliseconds: ms) }
        expect(timing.leadMs == 1312, "使用实际握手耗时 P80 加余量")
        for _ in 0..<8 { timing.record(milliseconds: 4200) }
        expect(timing.leadMs == 3000, "慢网络预热提前量上限")
        for _ in 0..<8 { timing.record(milliseconds: 400) }
        expect(timing.leadMs == 1000, "网络恢复后淘汰旧样本")
    }

    private static func testSilentUtterance() {
        let tracker = UtteranceTracker()
        let packets = [
            #"{"result":{"utterances":[{"text":"第一句","definite":true},{"definite":true,"start_time":1200,"end_time":2300}]}}"#,
            #"{"result":{"utterances":[{"text":"第一句","definite":true},{"text":null},{"text":"第二","definite":false}]}}"#,
            #"{"result":{"utterances":[{"text":"第一句","definite":true},{"text":"第二句","definite":true}]}}"#
        ]
        do {
            let diffs = try packets.map { json in
                let payload = try JSONDecoder().decode(DoubaoProtocol.ServerPayload.self, from: Data(json.utf8))
                return tracker.apply(payload.result!)
            }
            expect(diffs[0].newlyDefinite == ["第一句"], "缺少文字的静音片段不打断定稿")
            expect(diffs[1].newlyDefinite.isEmpty && diffs[1].partial == "第二", "静音后恢复预览")
            expect(diffs[2].newlyDefinite == ["第二句"], "静音占位消失后不漏字、不重复")
        } catch {
            expect(false, "静音片段解码失败")
        }
    }

    private static func testVADSilenceAndSpeech() {
        let vad = VoiceActivityDetector()
        vad.sensitivity = 0.65

        // 1. 静音帧（10 帧 = 200ms）不应触发
        let silenceFrame = Data(count: 640)
        var triggeredOnSilence = false
        for _ in 0..<10 {
            if vad.process(pcm16: silenceFrame) { triggeredOnSilence = true }
        }
        expect(!triggeredOnSilence, "VAD 静音不误触发")

        // 2. 远处极弱人声（幅度 350，类似 2 米外说话）不应触发近场门控
        var farSamples = [Int16](repeating: 0, count: 320)
        for i in 0..<320 {
            let t = Double(i) / 16000.0
            farSamples[i] = Int16(sin(2.0 * Double.pi * 440.0 * t) * 350.0)
        }
        let farFrame = farSamples.withUnsafeBytes { Data($0) }
        var triggeredOnFar = false
        for _ in 0..<6 {
            if vad.process(pcm16: farFrame) { triggeredOnFar = true }
        }
        expect(!triggeredOnFar, "VAD 远处弱声不误触发（近场门控）")

        // 3. 合成 440Hz 近场人声正弦波（幅度 6000），连续 5 帧应触发
        var speechSamples = [Int16](repeating: 0, count: 320)
        for i in 0..<320 {
            let t = Double(i) / 16000.0
            speechSamples[i] = Int16(sin(2.0 * Double.pi * 440.0 * t) * 6000.0)
        }
        let speechFrame = speechSamples.withUnsafeBytes { Data($0) }
        var triggeredOnSpeech = false
        for _ in 0..<5 {
            if vad.process(pcm16: speechFrame) { triggeredOnSpeech = true }
        }
        expect(triggeredOnSpeech, "VAD 近场人声正确触发")

        // 4. 回到静音 20 帧后应释放
        for _ in 0..<20 {
            vad.process(pcm16: silenceFrame)
        }
        expect(!vad.isSpeaking, "VAD 静音后自动释放")
    }

    private static func testAutoFocusCandidateRanking() {
        let searchBox = AutoFocusManager.InputCandidate(
            role: "AXTextField",
            subrole: "AXSearchField",
            frame: CGRect(x: 20, y: 60, width: 200, height: 28),
            isSearch: true
        )
        let chatBox = AutoFocusManager.InputCandidate(
            role: "AXTextArea",
            subrole: "",
            frame: CGRect(x: 260, y: 520, width: 480, height: 110),
            isSearch: false
        )
        let topField = AutoFocusManager.InputCandidate(
            role: "AXTextField",
            subrole: "",
            frame: CGRect(x: 260, y: 120, width: 300, height: 28),
            isSearch: false
        )

        // 鼠标在联系人列表上（远离两个输入框）=> 优先选底部聊天框，不选顶部搜索框
        let pick1 = AutoFocusManager.pickBestCandidateIndex([searchBox, chatBox], mouseLocation: CGPoint(x: 100, y: 260))
        expect(pick1 == 1, "AutoFocus 优先选聊天框而非搜索框")

        // 鼠标停在上方普通输入框附近 => 优先选鼠标附近的那个
        let pick2 = AutoFocusManager.pickBestCandidateIndex([topField, chatBox], mouseLocation: CGPoint(x: 320, y: 130))
        expect(pick2 == 0, "AutoFocus 鼠标悬停就近优先")
    }

    private static func testCoordinatorStateMachineNoRecursion() {
        let coord = SessionCoordinator.shared
        // 验证未启动/暂停/恢复与手动中断流转绝不发生递归崩溃，也不改变输入法
        coord.refreshListeningState()
        coord.userPressedReturn()
        coord.userEditedText()
        coord.userCanceledUtterance()
        coord.userStartedManualTyping()
        coord.togglePause()
        expect(coord.state == .paused, "StateMachine 暂停状态正确")
        coord.togglePause()
        expect(coord.state != .paused, "StateMachine 恢复状态正确且无递归")
    }

    private static func testDirectDiffEngineStreamingAndCorrections() {
        let engine = DirectDiffEngine()
        var screen: [Character] = []

        func exec(_ op: DirectDiffEngine.WriteOp) {
            if op.backspaces > 0 {
                screen.removeLast(min(op.backspaces, screen.count))
            }
            screen.append(contentsOf: op.textToInsert)
        }

        // 1. 首次出字
        exec(engine.apply(newlyDefinite: [], partial: "今天或无"))
        expect(String(screen) == "今天或无", "DirectDiff 阶段 1：首段预览写入")

        // 2. 动态纠错（回删“或无”2字，改写为“货物已经”）
        let op2 = engine.apply(newlyDefinite: [], partial: "今天货物已经")
        expect(op2.backspaces == 2 && op2.textToInsert == "货物已经", "DirectDiff 阶段 2：最小退格差分")
        exec(op2)
        expect(String(screen) == "今天货物已经", "DirectDiff 阶段 2：屏幕结果准确")

        // 3. 首句定稿 + 第二句同时出现预览（不重不漏）
        exec(engine.apply(newlyDefinite: ["今天货物已经发出了，"], partial: "预计"))
        expect(String(screen) == "今天货物已经发出了，预计", "DirectDiff 阶段 3：定稿与新预览无缝衔接")

        // 4. 二遍识别改写句首（“预计” -> “Minh 预计周五到👍”）
        exec(engine.apply(newlyDefinite: ["Minh 预计周五到👍。"], partial: ""))
        expect(String(screen) == "今天货物已经发出了，Minh 预计周五到👍。", "DirectDiff 阶段 4：二遍识别全句改写与 Emoji")

        // 5. 用户中途按回车固化后，后续语音不再误删前文
        exec(engine.apply(newlyDefinite: [], partial: "收到"))
        engine.commitInPlace()
        let op5 = engine.apply(newlyDefinite: [], partial: "谢谢")
        expect(op5.backspaces == 0, "DirectDiff 阶段 5：commitInPlace 后不回删用户已发送文本")
        exec(op5)
        expect(String(screen) == "今天货物已经发出了，Minh 预计周五到👍。收到谢谢", "DirectDiff 阶段 5：追加准确")
    }

    private static func testHotKeyShortcutFormatting() {
        expect(HotKeyShortcut.defaultShortcut.displayString == "Fn", "默认快捷键为 Fn")
        expect(HotKeyShortcut.defaultShortcut.kind == .singleModifier, "默认快捷键为单按修饰键模式")
        expect(HotKeyShortcut.singleModifier(58).displayString == "左 ⌥", "支持单按左 Option")
        expect(HotKeyShortcut.singleModifier(61).displayString == "右 ⌥", "支持单按右 Option")
        expect(HotKeyShortcut.isFunctionKey(122), "F1 识别为功能键")
        expect(!HotKeyShortcut.isFunctionKey(49), "Space 不是功能键")
        let optSpace = HotKeyShortcut.fromKeyDown(keyCode: 49, cocoaMods: [.option], fnPhysicalHeld: false)
        expect(optSpace?.displayString == "⌥ Space", "自定义 ⌥ Space 组合快捷键格式化正确")
        let shiftSpace = HotKeyShortcut.fromKeyDown(keyCode: 49, cocoaMods: [.shift], fnPhysicalHeld: false)
        expect(shiftSpace?.displayString == "⇧ Space", "自定义 ⇧ Space 组合快捷键支持正确")
        let fnSpace = HotKeyShortcut.fromKeyDown(keyCode: 49, cocoaMods: [], fnPhysicalHeld: true)
        expect(fnSpace?.displayString == "Fn Space", "Fn 组合快捷键格式化正确")
        let bareLetter = HotKeyShortcut.fromKeyDown(keyCode: 0, cocoaMods: [], fnPhysicalHeld: false)
        expect(bareLetter == nil, "裸普通字母键被安全拒绝")
    }

    private static func testPCMRingBufferWraparound() {
        var ring = PCMByteRingBuffer(capacity: 8)
        ring.append(Data([1, 2, 3, 4, 5]))
        expect(ring.count == 5, "RingBuffer 未满计数正确")
        ring.append(Data([6, 7, 8, 9, 10]))
        expect(ring.count == 8, "RingBuffer 溢出后截断容量正确")
        let out = ring.consumeAll()
        expect(Array(out) == [3, 4, 5, 6, 7, 8, 9, 10], "RingBuffer 环形回绕顺序准确")
        expect(ring.count == 0, "RingBuffer consumeAll 后清空")
        ring.append(Data([10, 11, 12, 13, 14, 15, 16, 17, 18, 19]))
        expect(Array(ring.consumeAll()) == [12, 13, 14, 15, 16, 17, 18, 19], "RingBuffer 单次超容量写入保留尾部")
    }

    private static func testAcousticEchoCancellerConvergence() {
        let aec = AcousticEchoCanceller()
        let sampleRate = 16000.0
        let frameSamples = 320 // 20ms
        let totalFrames = 150  // 3.0s 足够 MDF 滤波器完全收敛
        let delaySamples = 480 // 模拟 MacBook 扬声器到麦克风 30ms 延迟

        // 1. 生成宽带合成音乐参考信号（多频谐波 + 伪随机调制）
        var refAll = [Int16](repeating: 0, count: totalFrames * frameSamples + delaySamples)
        var rng: UInt64 = 0x1234_5678_9ABC_DEF0
        for i in 0..<refAll.count {
            rng = rng &* 6364136223846793005 &+ 1
            let noise = Double(Int64(bitPattern: rng) >> 48) / 32768.0
            let t = Double(i) / sampleRate
            let music = 0.35 * sin(2.0 * .pi * 220.0 * t)
                + 0.25 * sin(2.0 * .pi * 554.37 * t)
                + 0.20 * sin(2.0 * .pi * 880.0 * t)
                + 0.20 * noise
            let clamped = max(-1.0, min(1.0, music * 0.5))
            refAll[i] = Int16(clamped * 32000.0)
        }

        // 2. 模拟麦克风录到的扬声器回声（30ms 延迟 + 房间次反射）
        var inEnergyTail: Double = 0
        var outEnergyTail: Double = 0

        for f in 0..<totalFrames {
            let start = f * frameSamples
            let refSlice = Array(refAll[(start + delaySamples)..<(start + delaySamples + frameSamples)])
            // 麦克风收到延迟 30ms 的回声 + 32ms 弱反射
            var micSlice = [Int16](repeating: 0, count: frameSamples)
            for i in 0..<frameSamples {
                let idx = start + delaySamples + i
                let direct = Double(refAll[idx - delaySamples]) * 0.65
                let refl = idx >= delaySamples + 32 ? Double(refAll[idx - delaySamples - 32]) * 0.20 : 0.0
                micSlice[i] = Int16(max(-32760.0, min(32760.0, direct + refl)))
            }

            aec.feedPlaybackReference(refSlice)
            let micData = micSlice.withUnsafeBytes { Data($0) }
            let outData = aec.processMicFrame(micData)

            // 统计最后 1 秒收敛后的回声能量衰减
            if f >= 100 {
                for s in micSlice { inEnergyTail += Double(s) * Double(s) }
                outData.withUnsafeBytes { raw in
                    let outPtr = raw.bindMemory(to: Int16.self)
                    for i in 0..<outPtr.count {
                        let v = Double(outPtr[i])
                        outEnergyTail += v * v
                    }
                }
            }
        }

        let reductionDB = 10.0 * log10(max(inEnergyTail, 1.0) / max(outEnergyTail, 1.0))
        expect(reductionDB >= 15.0, String(format: "AEC 频域回声消除收敛有效（实测衰减 %.1f dB >= 15 dB）", reductionDB))

        // 3. 验证无外放时 100% 原始透传
        aec.reset()
        let sampleVoice = [Int16](repeating: 4000, count: frameSamples)
        let rawVoice = sampleVoice.withUnsafeBytes { Data($0) }
        let passthrough = aec.processMicFrame(rawVoice)
        expect(passthrough == rawVoice, "AEC 无外放时 100% 零损耗直通")
    }
}
