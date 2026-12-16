import Foundation

/// 豆包流式语音识别 WebSocket 客户端（支持 URLSession 连接复用与短时热备预连）
final class DoubaoClient: NSObject, URLSessionWebSocketDelegate {
    /// 建连成功回调：参数为 (是否命中热备连接, 建连耗时 ms)
    var onConnected: ((Bool, Int) -> Void)?
    /// 热备连接因 TTL 或服务端空闲超时被清理时回调（供协调器在用户活跃时无缝补热备）
    var onPrewarmExpired: (() -> Void)?
    /// 原子返回（本次新定稿的句子列表, 当前未定稿预览文本）
    var onTranscriptUpdate: (([String], String) -> Void)?
    var onSessionFinished: (() -> Void)?
    var onError: ((String) -> Void)?

    private var urlSession: URLSession?
    private var webSocketTask: URLSessionWebSocketTask?
    private var warmTask: URLSessionWebSocketTask?
    private var warmTaskReady = false
    private var warmStartedAt: Date?
    private var warmExpireWork: DispatchWorkItem?
    private var lastPrewarmAt: Date = .distantPast

    private let tracker = UtteranceTracker()
    private let queue = DispatchQueue(label: "com.sheng.suisheng.doubao", qos: .userInitiated)
    private var isConnected = false
    private var isClosing = false
    private var connectStartedAt: Date = Date()
    private var activeUsedPrewarm = false
    private var hasReceivedServerPacket = false
    private var hasRetriedAfterPrewarm = false
    private var activeEndpoint: String = ""
    private var activeResourceID: String = ""
    private var activeAPIKey: String = ""
    private var activeEnablePunc = true
    private var activeEnableDDC = true
    private var pendingAudioChunks: [Data] = []
    private var replayAudioChunks: [Data] = []

    /// 热备连接最长存活时间（秒）：超时自动静默关闭，不占资源
    private let prewarmTTL: TimeInterval = 8.0

    deinit {
        urlSession?.invalidateAndCancel()
    }

    /// 预热下一条 WebSocket（仅握手建连，不发业务包、不发音频，8 秒不用自动安静关闭）
    func prewarm(using config: AppConfig = .shared, reason: String = "") {
        let hasCreds = config.hasCredentials
        let endpoint = config.effectiveEndpoint
        let apiKey = config.effectiveAPIKey
        let resourceID = config.effectiveResourceID
        queue.async { [weak self] in
            guard let self else { return }
            guard hasCreds, self.webSocketTask == nil else { return }
            guard let url = URL(string: endpoint) else { return }

            // 已有热备连接时只刷新存活计时，不重复建连
            if self.warmTask != nil {
                self.scheduleWarmExpiryLocked()
                return
            }

            let now = Date()
            guard now.timeIntervalSince(self.lastPrewarmAt) >= 1.2 else { return }
            self.lastPrewarmAt = now

            let session = self.ensureURLSessionLocked()
            let request = self.makeWebSocketRequest(url: url, apiKey: apiKey, resourceID: resourceID)
            let task = session.webSocketTask(with: request)
            self.warmTask = task
            self.warmTaskReady = false
            self.warmStartedAt = now
            self.scheduleWarmExpiryLocked()
            AppLog.shared.info("Doubao", "prewarm start reason=\(reason)")
            task.resume()
        }
    }

    func cancelPrewarm() {
        queue.async { [weak self] in
            self?.clearWarmTaskLocked(reason: "cancel")
        }
    }

    func connect(using config: AppConfig = .shared) {
        let hasCreds = config.hasCredentials
        let endpoint = config.effectiveEndpoint
        let apiKey = config.effectiveAPIKey
        let resourceID = config.effectiveResourceID
        let autoPolish = config.autoPolish

        queue.async { [weak self] in
            guard let self else { return }
            self.disconnectActiveLocked()

            guard hasCreds else {
                self.onError?("尚未配置豆包 API Key")
                return
            }

            guard let url = URL(string: endpoint) else {
                self.onError?("豆包接口地址无效：\(endpoint)")
                return
            }

            self.tracker.reset()
            self.isClosing = false
            self.isConnected = false
            self.connectStartedAt = Date()
            self.hasReceivedServerPacket = false
            self.hasRetriedAfterPrewarm = false
            self.activeEndpoint = endpoint
            self.activeResourceID = resourceID
            self.activeAPIKey = apiKey
            self.activeEnablePunc = autoPolish
            self.activeEnableDDC = autoPolish
            self.pendingAudioChunks.removeAll()
            self.replayAudioChunks.removeAll()

            // 优先接管热备连接（已完成握手 -> 0ms 建连；正在握手 -> 复用剩余耗时）
            if let existingWarm = self.warmTask {
                let alreadyReady = self.warmTaskReady
                self.warmExpireWork?.cancel()
                self.warmExpireWork = nil
                self.warmTask = nil
                self.warmTaskReady = false
                self.warmStartedAt = nil
                self.webSocketTask = existingWarm
                self.activeUsedPrewarm = true

                if alreadyReady {
                    AppLog.shared.info("Doubao", "promoted ready prewarm socket (0ms handshake)")
                    self.sendFullClientRequestAndStartLocked(existingWarm)
                } else {
                    AppLog.shared.info("Doubao", "promoted in-flight prewarm socket")
                }
                return
            }

            self.activeUsedPrewarm = false
            self.startFreshWebSocketTaskLocked(url: url, apiKey: apiKey, resourceID: resourceID)
        }
    }

    func sendAudio(_ pcmData: Data) {
        guard !pcmData.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, !self.isClosing else { return }
            // 在收到服务端首个响应前保留少量初始音频，万一热备连接刚失效可无缝重放不丢字
            if self.activeUsedPrewarm && !self.hasReceivedServerPacket && self.replayAudioChunks.count < 25 {
                self.replayAudioChunks.append(pcmData)
            }
            if !self.isConnected {
                // 建连期间先缓存，最多留 3 秒（~96KB）
                if self.pendingAudioChunks.count < 30 {
                    self.pendingAudioChunks.append(pcmData)
                }
                return
            }
            self.sendAudioPacketLocked(pcmData, isLast: false)
        }
    }

    /// 发送结束包，告知服务端本段音频结束
    func finishAudio() {
        queue.async { [weak self] in
            guard let self, !self.isClosing else { return }
            self.isClosing = true
            if self.isConnected {
                self.sendAudioPacketLocked(Data(), isLast: true)
            } else {
                self.disconnectActiveLocked()
                self.onSessionFinished?()
            }
        }
    }

    func disconnect() {
        queue.async { [weak self] in
            self?.disconnectActiveLocked()
        }
    }

    /// 彻底释放底层 URLSession（用于临时测试连接或应用退出，避免 delegate 循环引用）
    func shutdown() {
        queue.async { [weak self] in
            guard let self else { return }
            self.clearWarmTaskLocked(reason: "shutdown")
            self.disconnectActiveLocked()
            self.urlSession?.invalidateAndCancel()
            self.urlSession = nil
        }
    }

    // MARK: - 凭证测试

    static func testConnection(config: AppConfig = .shared, completion: @escaping (Result<String, Error>) -> Void) {
        guard config.hasCredentials else {
            completion(.failure(NSError(domain: "SuiSheng", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "请先填写 API Key"
            ])))
            return
        }

        let client = DoubaoClient()
        var finished = false
        let finishOnce: (Result<String, Error>) -> Void = { result in
            guard !finished else { return }
            finished = true
            client.shutdown()
            DispatchQueue.main.async { completion(result) }
        }

        client.onConnected = { _, _ in
            // 发送一小段静音包 + 结束包，等待服务端返回或确认握手成功
            let silentPCM = Data(count: 3200) // 100ms 16kHz 16-bit mono
            client.sendAudio(silentPCM)
            client.finishAudio()
        }
        client.onSessionFinished = {
            finishOnce(.success("连接成功"))
        }
        client.onError = { msg in
            finishOnce(.failure(NSError(domain: "SuiSheng", code: 2, userInfo: [
                NSLocalizedDescriptionKey: msg
            ])))
        }

        client.connect(using: config)

        DispatchQueue.global().asyncAfter(deadline: .now() + 8.0) {
            finishOnce(.failure(NSError(domain: "SuiSheng", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "连接超时"
            ])))
        }
    }

    // MARK: - URLSessionWebSocketDelegate

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        queue.async { [weak self] in
            guard let self else { return }

            // 1. 热备连接握手完成，静静待命等待开口接管
            if self.warmTask === webSocketTask {
                self.warmTaskReady = true
                let ms = self.warmStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
                AppLog.shared.info("Doubao", "prewarm ready in \(ms)ms")
                return
            }

            // 2. 当前活跃会话连接握手完成
            guard self.webSocketTask === webSocketTask, !self.isClosing else { return }
            self.sendFullClientRequestAndStartLocked(webSocketTask)
        }
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            if self.warmTask === webSocketTask {
                self.clearWarmTaskLocked(reason: "serverClose(\(closeCode.rawValue))", notifyExpired: true)
                return
            }
            guard self.webSocketTask === webSocketTask else { return }
            self.isConnected = false
            if self.isClosing {
                self.onSessionFinished?()
                self.disconnectActiveLocked()
                return
            }
            if self.tryFallbackFromStalePrewarmLocked(reason: "close \(closeCode.rawValue)") {
                return
            }
            let reasonStr = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            self.onError?("连接已关闭（code \(closeCode.rawValue)\(reasonStr.isEmpty ? "" : ": \(reasonStr)")）")
            self.disconnectActiveLocked()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        queue.async { [weak self] in
            guard let self else { return }
            if self.warmTask === task {
                self.clearWarmTaskLocked(reason: "error", notifyExpired: true)
                return
            }
            guard self.webSocketTask === task else { return }
            if self.isClosing {
                self.disconnectActiveLocked()
                return
            }
            if self.tryFallbackFromStalePrewarmLocked(reason: error.localizedDescription) {
                return
            }
            self.onError?("连接错误：\(error.localizedDescription)")
            self.disconnectActiveLocked()
        }
    }

    // MARK: - Internal

    private func ensureURLSessionLocked() -> URLSession {
        if let existing = urlSession {
            return existing
        }
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 4
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        urlSession = session
        return session
    }

    private func makeWebSocketRequest(url: URL, apiKey: String, resourceID: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue(apiKey, forHTTPHeaderField: "X-Api-Key")
        let reqUUID = UUID().uuidString
        request.setValue(resourceID, forHTTPHeaderField: "X-Api-Resource-Id")
        request.setValue(reqUUID, forHTTPHeaderField: "X-Api-Connect-Id")
        request.setValue(reqUUID, forHTTPHeaderField: "X-Api-Request-Id")
        return request
    }

    private func startFreshWebSocketTaskLocked(url: URL, apiKey: String, resourceID: String) {
        let session = ensureURLSessionLocked()
        let request = makeWebSocketRequest(url: url, apiKey: apiKey, resourceID: resourceID)
        let task = session.webSocketTask(with: request)
        self.webSocketTask = task
        AppLog.shared.info("Doubao", "connecting endpoint=\(url.absoluteString) resource=\(resourceID)")
        task.resume()
    }

    private func sendFullClientRequestAndStartLocked(_ task: URLSessionWebSocketTask) {
        do {
            let initPacket = try DoubaoProtocol.encodeFullClientRequest(
                enablePunc: activeEnablePunc,
                enableDDC: activeEnableDDC
            )
            // 流水线发送：FullClientRequest 与首批预录音频直接按 FIFO 连续入队，不再干等 initPacket 回调
            task.send(.data(initPacket)) { [weak self] error in
                guard let self, let error else { return }
                self.queue.async {
                    guard self.webSocketTask === task, !self.isClosing else { return }
                    if self.tryFallbackFromStalePrewarmLocked(reason: "initSendFailed: \(error.localizedDescription)") {
                        return
                    }
                    self.onError?("发送配置包失败：\(error.localizedDescription)")
                    self.disconnectActiveLocked()
                }
            }
            self.isConnected = true
            let connectMs = Int(Date().timeIntervalSince(self.connectStartedAt) * 1000)
            AppLog.shared.info("Doubao", "connected in \(connectMs)ms prewarm=\(self.activeUsedPrewarm ? "hit" : "miss") flushing=\(self.pendingAudioChunks.count)")
            self.onConnected?(self.activeUsedPrewarm, connectMs)
            for chunk in self.pendingAudioChunks {
                self.sendAudioPacketLocked(chunk, isLast: false)
            }
            self.pendingAudioChunks.removeAll()
            self.receiveLoopLocked()
        } catch {
            self.onError?("构建配置包失败：\(error.localizedDescription)")
            self.disconnectActiveLocked()
        }
    }

    /// 如果接管的热备连接刚好在开口瞬间被服务端过期关闭，无缝回退重建一次并重放已录音频，确保不报错、不丢字
    private func tryFallbackFromStalePrewarmLocked(reason: String) -> Bool {
        guard activeUsedPrewarm, !hasReceivedServerPacket, !hasRetriedAfterPrewarm, !isClosing,
              let url = URL(string: activeEndpoint) else {
            return false
        }
        hasRetriedAfterPrewarm = true
        activeUsedPrewarm = false
        isConnected = false
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        pendingAudioChunks = replayAudioChunks
        replayAudioChunks.removeAll()
        AppLog.shared.warn("Doubao", "prewarm socket stale (\(reason)) -> seamless reconnect replaying \(pendingAudioChunks.count) chunks")
        startFreshWebSocketTaskLocked(url: url, apiKey: activeAPIKey, resourceID: activeResourceID)
        return true
    }

    private func scheduleWarmExpiryLocked() {
        warmExpireWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.clearWarmTaskLocked(reason: "ttl", notifyExpired: true)
        }
        warmExpireWork = work
        queue.asyncAfter(deadline: .now() + prewarmTTL, execute: work)
    }

    private func clearWarmTaskLocked(reason: String, notifyExpired: Bool = false) {
        warmExpireWork?.cancel()
        warmExpireWork = nil
        if let task = warmTask {
            warmTask = nil
            warmTaskReady = false
            warmStartedAt = nil
            task.cancel(with: .normalClosure, reason: nil)
            AppLog.shared.info("Doubao", "prewarm cleared reason=\(reason)")
            if notifyExpired && webSocketTask == nil {
                onPrewarmExpired?()
            }
        }
    }

    private func sendAudioPacketLocked(_ pcm: Data, isLast: Bool) {
        guard let task = webSocketTask else { return }
        let packet = DoubaoProtocol.encodeAudioPacket(pcm, isLast: isLast)
        task.send(.data(packet)) { [weak self] error in
            guard let self, let error else { return }
            self.queue.async {
                guard self.webSocketTask === task, !self.isClosing else { return }
                if self.tryFallbackFromStalePrewarmLocked(reason: "audioSendFailed") {
                    return
                }
                self.onError?("发送音频失败：\(error.localizedDescription)")
                self.disconnectActiveLocked()
            }
        }
    }

    private func receiveLoopLocked() {
        guard let task = webSocketTask else { return }
        task.receive { [weak self] result in
            guard let self else { return }
            self.queue.async {
                guard self.webSocketTask === task else { return }
                switch result {
                case .failure(let error):
                    if !self.isClosing {
                        if self.tryFallbackFromStalePrewarmLocked(reason: "rxFailed") {
                            return
                        }
                        self.onError?("接收失败：\(error.localizedDescription)")
                    } else {
                        self.onSessionFinished?()
                    }
                    self.disconnectActiveLocked()
                case .success(let message):
                    switch message {
                    case .data(let data):
                        self.handleServerDataLocked(data)
                    case .string(let str):
                        if let data = str.data(using: .utf8) {
                            self.handleServerDataLocked(data)
                        }
                    @unknown default:
                        break
                    }
                    if self.webSocketTask != nil {
                        self.receiveLoopLocked()
                    }
                }
            }
        }
    }

    private func handleServerDataLocked(_ data: Data) {
        hasReceivedServerPacket = true
        replayAudioChunks.removeAll()
        do {
            let decoded = try DoubaoProtocol.decodeServerPacket(data)
            switch decoded {
            case .error(let code, let message):
                AppLog.shared.error("Doubao", "server error code=\(code) msg=\(message)")
                onError?("豆包返回错误（\(code)）：\(message)")
                disconnectActiveLocked()
            case .response(_, let isLast, let payload):
                if let code = payload.code, code != 0, code != 20000000 {
                    AppLog.shared.error("Doubao", "payload error code=\(code) msg=\(payload.message ?? "")")
                    onError?("豆包返回异常（\(code)）：\(payload.message ?? "")")
                    disconnectActiveLocked()
                    return
                }
                if let asrResult = payload.result {
                    let diff = tracker.apply(asrResult)
                    if !diff.newlyDefinite.isEmpty || !diff.partial.isEmpty {
                        AppLog.shared.info("Doubao", "rx definiteCount=\(diff.newlyDefinite.count) partialLen=\(diff.partial.count) isLast=\(isLast)")
                    }
                    onTranscriptUpdate?(diff.newlyDefinite, diff.partial)
                }
                if isLast {
                    disconnectActiveLocked()
                    onSessionFinished?()
                }
            }
        } catch {
            onError?(error.localizedDescription)
        }
    }

    /// 仅断开当前活跃会话，保留复用的 URLSession（避免下次重复 DNS+TLS 全量握手）
    private func disconnectActiveLocked() {
        isClosing = true
        isConnected = false
        pendingAudioChunks.removeAll()
        replayAudioChunks.removeAll()
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
    }
}
