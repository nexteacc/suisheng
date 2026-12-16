import Foundation

/// 豆包流式语音识别 WebSocket 客户端
final class DoubaoClient: NSObject, URLSessionWebSocketDelegate {
    var onConnected: (() -> Void)?
    /// 原子返回（本次新定稿的句子列表, 当前未定稿预览文本）
    var onTranscriptUpdate: (([String], String) -> Void)?
    var onSessionFinished: (() -> Void)?
    var onError: ((String) -> Void)?

    private var urlSession: URLSession?
    private var webSocketTask: URLSessionWebSocketTask?
    private let tracker = UtteranceTracker()
    private let queue = DispatchQueue(label: "com.sheng.suisheng.doubao", qos: .userInitiated)
    private var isConnected = false
    private var isClosing = false
    private var pendingAudioChunks: [Data] = []

    func connect(using config: AppConfig = .shared) {
        queue.async { [weak self] in
            guard let self else { return }
            self.disconnectLocked()

            guard config.hasCredentials else {
                self.onError?("尚未配置豆包 API Key")
                return
            }

            guard let url = URL(string: config.effectiveEndpoint) else {
                self.onError?("豆包接口地址无效：\(config.effectiveEndpoint)")
                return
            }

            self.tracker.reset()
            self.isClosing = false
            self.isConnected = false
            self.pendingAudioChunks.removeAll()

            var request = URLRequest(url: url)
            request.timeoutInterval = 15

            request.setValue(config.effectiveAPIKey, forHTTPHeaderField: "X-Api-Key")

            let reqUUID = UUID().uuidString
            request.setValue(config.effectiveResourceID, forHTTPHeaderField: "X-Api-Resource-Id")
            request.setValue(reqUUID, forHTTPHeaderField: "X-Api-Connect-Id")
            request.setValue(reqUUID, forHTTPHeaderField: "X-Api-Request-Id")

            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            let task = session.webSocketTask(with: request)
            self.urlSession = session
            self.webSocketTask = task
            AppLog.shared.info("Doubao", "connecting endpoint=\(config.effectiveEndpoint) resource=\(config.effectiveResourceID)")
            task.resume()
        }
    }

    func sendAudio(_ pcmData: Data) {
        guard !pcmData.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, !self.isClosing else { return }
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
                self.disconnectLocked()
                self.onSessionFinished?()
            }
        }
    }

    func disconnect() {
        queue.async { [weak self] in
            self?.disconnectLocked()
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
            client.disconnect()
            DispatchQueue.main.async { completion(result) }
        }

        client.onConnected = {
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
            guard let self, self.webSocketTask === webSocketTask else { return }
            let config = AppConfig.shared
            do {
                let initPacket = try DoubaoProtocol.encodeFullClientRequest(
                    enablePunc: config.autoPolish,
                    enableDDC: config.autoPolish
                )
                webSocketTask.send(.data(initPacket)) { [weak self] error in
                    guard let self else { return }
                    if let error {
                        self.queue.async {
                            guard self.webSocketTask === webSocketTask, !self.isClosing else { return }
                            self.onError?("发送配置包失败：\(error.localizedDescription)")
                            self.disconnectLocked()
                        }
                        return
                    }
                    self.queue.async {
                        guard self.webSocketTask === webSocketTask, !self.isClosing else { return }
                        self.isConnected = true
                        AppLog.shared.info("Doubao", "connected, flushing \(self.pendingAudioChunks.count) queued chunks")
                        self.onConnected?()
                        for chunk in self.pendingAudioChunks {
                            self.sendAudioPacketLocked(chunk, isLast: false)
                        }
                        self.pendingAudioChunks.removeAll()
                        self.receiveLoopLocked()
                    }
                }
            } catch {
                self.onError?("构建配置包失败：\(error.localizedDescription)")
                self.disconnectLocked()
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        queue.async { [weak self] in
            guard let self, self.webSocketTask === webSocketTask else { return }
            self.isConnected = false
            if self.isClosing {
                self.onSessionFinished?()
            } else {
                let reasonStr = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                self.onError?("连接已关闭（code \(closeCode.rawValue)\(reasonStr.isEmpty ? "" : ": \(reasonStr)")）")
            }
            self.disconnectLocked()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        queue.async { [weak self] in
            guard let self, self.webSocketTask === task else { return }
            if !self.isClosing {
                self.onError?("连接错误：\(error.localizedDescription)")
            }
            self.disconnectLocked()
        }
    }

    // MARK: - Internal

    private func sendAudioPacketLocked(_ pcm: Data, isLast: Bool) {
        guard let task = webSocketTask else { return }
        let packet = DoubaoProtocol.encodeAudioPacket(pcm, isLast: isLast)
        task.send(.data(packet)) { [weak self] error in
            guard let self, let error else { return }
            self.queue.async {
                guard self.webSocketTask === task, !self.isClosing else { return }
                self.onError?("发送音频失败：\(error.localizedDescription)")
                self.disconnectLocked()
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
                        self.onError?("接收失败：\(error.localizedDescription)")
                    } else {
                        self.onSessionFinished?()
                    }
                    self.disconnectLocked()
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
        do {
            let decoded = try DoubaoProtocol.decodeServerPacket(data)
            switch decoded {
            case .error(let code, let message):
                AppLog.shared.error("Doubao", "server error code=\(code) msg=\(message)")
                onError?("豆包返回错误（\(code)）：\(message)")
                disconnectLocked()
            case .response(_, let isLast, let payload):
                if let code = payload.code, code != 0, code != 20000000 {
                    AppLog.shared.error("Doubao", "payload error code=\(code) msg=\(payload.message ?? "")")
                    onError?("豆包返回异常（\(code)）：\(payload.message ?? "")")
                    disconnectLocked()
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
                    disconnectLocked()
                    onSessionFinished?()
                }
            }
        } catch {
            onError?(error.localizedDescription)
        }
    }

    private func disconnectLocked() {
        isClosing = true
        isConnected = false
        pendingAudioChunks.removeAll()
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
    }
}
