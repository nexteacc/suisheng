import Foundation

/// 轻量诊断日志（写入 ~/Library/Logs/SuiSheng/suisheng.log，最大 512KB 自动轮转）
/// 隐私保证：绝不记录 API Key，绝不记录用户说出的文字内容，仅记录状态流转、音量统计与错误码。
final class AppLog {
    static let shared = AppLog()

    static var logDirectory: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Logs/SuiSheng", isDirectory: true)
    }

    static var logFileURL: URL {
        logDirectory.appendingPathComponent("suisheng.log")
    }

    private let queue = DispatchQueue(label: "com.sheng.suisheng.log", qos: .utility)
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
    private let maxBytes: UInt64 = 512 * 1024

    private init() {
        try? FileManager.default.createDirectory(at: Self.logDirectory, withIntermediateDirectories: true)
    }

    func info(_ tag: String, _ message: String) {
        write(level: "INFO", tag: tag, message: message)
    }

    func warn(_ tag: String, _ message: String) {
        write(level: "WARN", tag: tag, message: message)
    }

    func error(_ tag: String, _ message: String) {
        write(level: "ERR ", tag: tag, message: message)
    }

    private func write(level: String, tag: String, message: String) {
        let ts = formatter.string(from: Date())
        let pid = ProcessInfo.processInfo.processIdentifier
        let line = "[\(ts)] [p\(pid)] [\(level)] [\(tag)] \(message)\n"
        queue.async {
            let url = Self.logFileURL
            let fm = FileManager.default
            if !fm.fileExists(atPath: url.path) {
                try? fm.createDirectory(at: Self.logDirectory, withIntermediateDirectories: true)
                fm.createFile(atPath: url.path, contents: nil)
            } else if let attrs = try? fm.attributesOfItem(atPath: url.path),
                      let size = attrs[.size] as? UInt64,
                      size > self.maxBytes {
                // 超过 512KB 时截断重新开始
                try? Data().write(to: url)
            }
            if let data = line.data(using: .utf8),
               let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            }
        }
    }
}
