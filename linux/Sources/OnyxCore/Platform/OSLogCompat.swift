import Foundation

// Linux has no OSLog, so this covers the part of it that the launcher needs. Every message is one line of JSON
// on stderr, because stdout belongs to the program that uses this library.

// File-scope so `LogSink.write(_:)` does not shadow the libc call.
private func rawWrite(_ fd: Int32, _ buffer: UnsafeRawPointer?, _ count: Int) -> Int {
    write(fd, buffer, count)
}

/// Serialises log lines and lets tests capture them.
final class LogSink: @unchecked Sendable {
    static let shared = LogSink()

    private let lock = NSLock()
    private var handler: (@Sendable (String) -> Void)?

    /// For tests. `nil` sends the lines to stderr again.
    func setHandler(_ newHandler: (@Sendable (String) -> Void)?) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    func write(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        if let handler {
            handler(line)
            return
        }
        var bytes = Array((line + "\n").utf8)[...]
        while !bytes.isEmpty {
            let written = bytes.withUnsafeBytes { rawWrite(STDERR_FILENO, $0.baseAddress, $0.count) }
            if written > 0 {
                bytes = bytes.dropFirst(written)
            } else if written < 0 && errno == EINTR {
                continue
            } else {
                // stderr is closed, and there is nowhere else to report that
                return
            }
        }
    }
}

enum StderrLogLine {
    /// `{"ts":"...","level":"info","cat":"X","msg":"..."}`, without a newline at the end.
    static func json(date: Date, level: String, category: String, message: String) -> String {
        let ts = date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        return "{\"ts\":\"\(escape(ts))\",\"level\":\"\(escape(level))\",\"cat\":\"\(escape(category))\",\"msg\":\"\(escape(message))\"}"
    }

    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }
}

#if !canImport(OSLog)

public enum OSLogType: String, Sendable {
    case debug, info, notice, warning, error, critical, fault, trace

    var levelName: String { rawValue }
}

public struct OSLogPrivacy: Sendable, Equatable {
    enum Kind: Sendable { case auto, `public`, `private`, sensitive }
    let kind: Kind

    public static let auto = OSLogPrivacy(kind: .auto)
    public static let `public` = OSLogPrivacy(kind: .public)
    public static let `private` = OSLogPrivacy(kind: .private)
    public static let sensitive = OSLogPrivacy(kind: .sensitive)

    var redacts: Bool { kind == .private || kind == .sensitive }
}

public struct OSLogMessage: ExpressibleByStringInterpolation, ExpressibleByStringLiteral, Sendable {
    let text: String

    public init(stringLiteral value: String) { text = value }
    public init(stringInterpolation: Interpolation) { text = stringInterpolation.text }

    public struct Interpolation: StringInterpolationProtocol {
        var text = ""

        public init(literalCapacity: Int, interpolationCount: Int) {
            text.reserveCapacity(literalCapacity + interpolationCount * 8)
        }

        public mutating func appendLiteral(_ literal: String) { text += literal }

        // OSLog hides strings with `.auto`, here they are printed in full. So never pass a token to a logger
        public mutating func appendInterpolation<T>(_ value: @autoclosure () -> T, privacy: OSLogPrivacy = .auto) {
            text += privacy.redacts ? "<private>" : String(describing: value())
        }
    }
}

public struct Logger: Sendable {
    private let category: String

    public init(subsystem: String, category: String) {
        self.category = category
    }

    public init() {
        self.category = ""
    }

    public func log(level: OSLogType, _ message: OSLogMessage) {
        let line = StderrLogLine.json(date: Date(), level: level.levelName, category: category, message: message.text)
        LogSink.shared.write(line)
    }

    public func log(_ message: OSLogMessage) { log(level: .notice, message) }
    public func trace(_ message: OSLogMessage) { log(level: .trace, message) }
    public func debug(_ message: OSLogMessage) { log(level: .debug, message) }
    public func info(_ message: OSLogMessage) { log(level: .info, message) }
    public func notice(_ message: OSLogMessage) { log(level: .notice, message) }
    public func warning(_ message: OSLogMessage) { log(level: .warning, message) }
    public func error(_ message: OSLogMessage) { log(level: .error, message) }
    public func critical(_ message: OSLogMessage) { log(level: .critical, message) }
    public func fault(_ message: OSLogMessage) { log(level: .fault, message) }
}

#endif
