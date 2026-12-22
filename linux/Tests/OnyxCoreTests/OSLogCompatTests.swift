import XCTest
@testable import OnyxCore
#if canImport(OSLog)
import OSLog
#endif

final class OSLogCompatTests: XCTestCase {
    func testLogLineIsJSONWithEscapes() throws {
        let line = StderrLogLine.json(
            date: Date(timeIntervalSince1970: 0),
            level: "info",
            category: "Cat",
            message: "a \"q\" \\ \n\t\u{01} ü"
        )
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: String])
        XCTAssertEqual(object["level"], "info")
        XCTAssertEqual(object["cat"], "Cat")
        XCTAssertEqual(object["msg"], "a \"q\" \\ \n\t\u{01} ü")
        XCTAssertEqual(object["ts"], "1970-01-01T00:00:00.000Z")
        XCTAssertFalse(line.contains("\n"))
    }

    #if !canImport(OSLog)
    func testLoggerWritesOneJSONLinePerMessage() throws {
        let captured = Captured()
        LogSink.shared.setHandler { captured.append($0) }
        defer { LogSink.shared.setHandler(nil) }

        let logger = Logger(subsystem: "com.onyx.launcher", category: "Test")
        let port = 25565
        logger.info("listening on \(port)")
        logger.error("failed: \("boom", privacy: .public)")
        logger.warning("secret \("hunter2", privacy: .private)")
        logger.debug("plain literal")

        let lines = captured.lines
        XCTAssertEqual(lines.count, 4)
        let decoded = try lines.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String])
        }
        XCTAssertEqual(decoded.map { $0["level"] }, ["info", "error", "warning", "debug"])
        XCTAssertEqual(decoded.map { $0["msg"] }, ["listening on 25565", "failed: boom", "secret <private>", "plain literal"])
        XCTAssertTrue(decoded.allSatisfy { $0["cat"] == "Test" })
    }

    func testInterpolationAcceptsErrorsAndOptionals() {
        let captured = Captured()
        LogSink.shared.setHandler { captured.append($0) }
        defer { LogSink.shared.setHandler(nil) }

        struct Boom: Error {}
        let logger = Logger(subsystem: "s", category: "c")
        let error: Error = Boom()
        let value: Int? = nil
        logger.error("e=\(error) v=\(String(describing: value))")
        XCTAssertTrue(captured.lines.first?.contains("e=Boom() v=nil") == true)
    }
    #endif
}

#if !canImport(OSLog)
private final class Captured: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ line: String) {
        lock.lock()
        storage.append(line)
        lock.unlock()
    }

    var lines: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
#endif
