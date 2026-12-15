import Foundation
import zlib

/// 豆包大模型流式语音识别 V3 二进制协议编解码 + 分句状态追踪
enum DoubaoProtocol {
    enum MessageType: UInt8 {
        case fullClientRequest = 0x1
        case audioOnlyRequest = 0x2
        case fullServerResponse = 0x9
        case serverErrorResponse = 0xF
    }

    enum MessageFlags: UInt8 {
        case none = 0x0
        case posSequence = 0x1
        case negNoSequence = 0x2
        case negWithSequence = 0x3
    }

    enum Serialization: UInt8 {
        case none = 0x0
        case json = 0x1
    }

    enum Compression: UInt8 {
        case none = 0x0
        case gzip = 0x1
    }

    struct Utterance: Codable, Equatable {
        let text: String
        let definite: Bool?
        let startTime: Int?
        let endTime: Int?

        enum CodingKeys: String, CodingKey {
            case text
            case definite
            case startTime = "start_time"
            case endTime = "end_time"
        }
    }

    struct ASRResult: Codable, Equatable {
        let text: String?
        let utterances: [Utterance]?
    }

    struct ServerPayload: Codable, Equatable {
        let result: ASRResult?
        let code: Int?
        let message: String?
    }

    enum DecodedPacket: Equatable {
        case response(sequence: Int32?, isLast: Bool, payload: ServerPayload)
        case error(code: UInt32, message: String)
    }

    enum ProtocolError: Error, LocalizedError {
        case packetTooShort
        case unknownMessageType(UInt8)
        case decompressionFailed
        case invalidJSON(String)

        var errorDescription: String? {
            switch self {
            case .packetTooShort: return "服务端数据包长度不足"
            case .unknownMessageType(let t): return "未知的协议消息类型: \(t)"
            case .decompressionFailed: return "Gzip 解压失败"
            case .invalidJSON(let detail): return "JSON 解析失败: \(detail)"
            }
        }
    }

    // MARK: - 编码

    /// 构建 4 字节协议头
    static func makeHeader(
        type: MessageType,
        flags: MessageFlags,
        serialization: Serialization,
        compression: Compression
    ) -> Data {
        var header = Data(count: 4)
        header[0] = (0x1 << 4) | 0x1 // protocol v1, header size = 1 (4 bytes)
        header[1] = (type.rawValue << 4) | (flags.rawValue & 0x0F)
        header[2] = (serialization.rawValue << 4) | (compression.rawValue & 0x0F)
        header[3] = 0x00
        return header
    }

    /// 编码首包：Full Client Request（JSON）
    /// 与豆包 2.0 最佳实践对齐：不传 language（自动中英混合），不传短 end_window_size（交给语义自然断句）
    static func encodeFullClientRequest(
        uid: String = "suisheng-mac",
        enableITN: Bool = true,
        enablePunc: Bool = true,
        enableDDC: Bool = true,
        enableNonstream: Bool = true
    ) throws -> Data {
        let requestDict: [String: Any] = [
            "model_name": "bigmodel",
            "enable_itn": enableITN,
            "enable_punc": enablePunc,
            "enable_ddc": enableDDC,
            "enable_nonstream": enableNonstream,
            "show_utterances": true,
            "result_type": "full"
        ]

        let body: [String: Any] = [
            "user": ["uid": uid],
            "audio": [
                "format": "pcm",
                "codec": "raw",
                "rate": 16000,
                "bits": 16,
                "channel": 1
            ],
            "request": requestDict
        ]

        let jsonData = try JSONSerialization.data(withJSONObject: body, options: [])
        var packet = makeHeader(
            type: .fullClientRequest,
            flags: .none,
            serialization: .json,
            compression: .none
        )
        appendBigEndian(UInt32(jsonData.count), to: &packet)
        packet.append(jsonData)
        return packet
    }

    /// 编码音频数据包：Audio-Only Request（Raw PCM，不压缩）
    static func encodeAudioPacket(_ pcm: Data, isLast: Bool = false) -> Data {
        var packet = makeHeader(
            type: .audioOnlyRequest,
            flags: isLast ? .negNoSequence : .none,
            serialization: .none,
            compression: .none
        )
        appendBigEndian(UInt32(pcm.count), to: &packet)
        packet.append(pcm)
        return packet
    }

    // MARK: - 解码

    static func decodeServerPacket(_ data: Data) throws -> DecodedPacket {
        guard data.count >= 4 else { throw ProtocolError.packetTooShort }

        let headerSize = Int(data[0] & 0x0F) * 4
        guard data.count >= headerSize else { throw ProtocolError.packetTooShort }

        let messageTypeRaw = data[1] >> 4
        let flags = data[1] & 0x0F
        let compressionRaw = data[2] & 0x0F

        var offset = headerSize

        if messageTypeRaw == MessageType.serverErrorResponse.rawValue {
            guard data.count >= offset + 8 else { throw ProtocolError.packetTooShort }
            let errorCode = readBigEndianUInt32(data, at: offset)
            offset += 4
            let msgSize = Int(readBigEndianUInt32(data, at: offset))
            offset += 4
            let msgData = data.subdata(in: offset..<min(data.count, offset + msgSize))
            let message = String(data: msgData, encoding: .utf8) ?? "错误码 \(errorCode)"
            return .error(code: errorCode, message: message)
        }

        guard messageTypeRaw == MessageType.fullServerResponse.rawValue else {
            throw ProtocolError.unknownMessageType(messageTypeRaw)
        }

        var sequence: Int32? = nil
        let hasSequence = (flags & 0x01) != 0
        let isLast = (flags & 0x02) != 0

        if hasSequence {
            guard data.count >= offset + 4 else { throw ProtocolError.packetTooShort }
            sequence = Int32(bitPattern: readBigEndianUInt32(data, at: offset))
            offset += 4
        }

        guard data.count >= offset + 4 else { throw ProtocolError.packetTooShort }
        let payloadSize = Int(readBigEndianUInt32(data, at: offset))
        offset += 4
        guard data.count >= offset + payloadSize else { throw ProtocolError.packetTooShort }

        var payloadData = data.subdata(in: offset..<(offset + payloadSize))
        if compressionRaw == Compression.gzip.rawValue && !payloadData.isEmpty {
            payloadData = try gunzip(payloadData)
        }

        do {
            let payload = try JSONDecoder().decode(ServerPayload.self, from: payloadData)
            return .response(sequence: sequence, isLast: isLast, payload: payload)
        } catch {
            let preview = String(data: payloadData, encoding: .utf8) ?? "<binary>"
            throw ProtocolError.invalidJSON("\(error.localizedDescription) | \(preview)")
        }
    }

    // MARK: - Gzip 压缩/解压（zlib）

    static func gzip(_ input: Data) throws -> Data {
        guard !input.isEmpty else { return Data() }
        var stream = z_stream()
        let status = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            MAX_WBITS + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else { throw ProtocolError.decompressionFailed }
        defer { deflateEnd(&stream) }

        var output = Data(count: max(64, input.count + 64))
        var totalOut = 0

        try input.withUnsafeBytes { (srcPtr: UnsafeRawBufferPointer) in
            guard let base = srcPtr.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(input.count)

            while true {
                if totalOut >= output.count {
                    output.count += max(256, input.count)
                }
                let ret: Int32 = output.withUnsafeMutableBytes { dstPtr in
                    let dstBase = dstPtr.bindMemory(to: Bytef.self).baseAddress!
                    stream.next_out = dstBase.advanced(by: totalOut)
                    stream.avail_out = uInt(dstPtr.count - totalOut)
                    return deflate(&stream, Z_FINISH)
                }
                totalOut = Int(stream.total_out)
                if ret == Z_STREAM_END { break }
                if ret != Z_OK && ret != Z_BUF_ERROR {
                    throw ProtocolError.decompressionFailed
                }
            }
        }
        output.count = totalOut
        return output
    }

    static func gunzip(_ input: Data) throws -> Data {
        guard !input.isEmpty else { return Data() }
        var stream = z_stream()
        let status = inflateInit2_(
            &stream,
            MAX_WBITS + 32,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else { throw ProtocolError.decompressionFailed }
        defer { inflateEnd(&stream) }

        var output = Data(count: max(256, input.count * 4))
        var totalOut = 0

        try input.withUnsafeBytes { (srcPtr: UnsafeRawBufferPointer) in
            guard let base = srcPtr.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(input.count)

            while true {
                if totalOut >= output.count {
                    output.count *= 2
                }
                let ret: Int32 = output.withUnsafeMutableBytes { dstPtr in
                    let dstBase = dstPtr.bindMemory(to: Bytef.self).baseAddress!
                    stream.next_out = dstBase.advanced(by: totalOut)
                    stream.avail_out = uInt(dstPtr.count - totalOut)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                totalOut = Int(stream.total_out)
                if ret == Z_STREAM_END { break }
                if ret != Z_OK && ret != Z_BUF_ERROR {
                    throw ProtocolError.decompressionFailed
                }
            }
        }
        output.count = totalOut
        return output
    }

    // MARK: - Helpers

    private static func appendBigEndian(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func readBigEndianUInt32(_ data: Data, at offset: Int) -> UInt32 {
        let b0 = UInt32(data[offset]) << 24
        let b1 = UInt32(data[offset + 1]) << 16
        let b2 = UInt32(data[offset + 2]) << 8
        let b3 = UInt32(data[offset + 3])
        return b0 | b1 | b2 | b3
    }
}

/// 追踪一次 WebSocket 会话中已定稿与未定稿的分句，避免重复写入
final class UtteranceTracker {
    private(set) var committedCount: Int = 0

    struct Diff: Equatable {
        /// 新定稿的文本（应调用 insertText 正式写入）
        let newlyDefinite: [String]
        /// 当前仍在识别中的文本（应调用 setMarkedText 显示）
        let partial: String
    }

    func reset() {
        committedCount = 0
    }

    func apply(_ result: DoubaoProtocol.ASRResult) -> Diff {
        if let utterances = result.utterances, !utterances.isEmpty {
            var newlyDefinite: [String] = []
            var idx = committedCount

            while idx < utterances.count && utterances[idx].definite == true {
                let text = utterances[idx].text
                if !text.isEmpty {
                    newlyDefinite.append(text)
                }
                idx += 1
            }
            committedCount = idx

            var partialParts: [String] = []
            if idx < utterances.count {
                for j in idx..<utterances.count {
                    let text = utterances[j].text
                    if !text.isEmpty {
                        partialParts.append(text)
                    }
                }
            }
            return Diff(newlyDefinite: newlyDefinite, partial: partialParts.joined())
        } else {
            return Diff(newlyDefinite: [], partial: result.text ?? "")
        }
    }
}
