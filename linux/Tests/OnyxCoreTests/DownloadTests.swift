import XCTest
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import OnyxCore

/// Runs against a small HTTP server on the loopback interface. Two tests are skipped unless asked for:
/// - `ONYX_SLOW_TESTS=1`: a slow download of `ONYX_THROTTLE_MB` (default 48) at `ONYX_THROTTLE_MBPS` (default 3).
/// - `ONYX_NETWORK_TESTS=1`: all assets of the latest Minecraft release from Mojang, two times.
@MainActor
final class DownloadTests: XCTestCase {
    // "hello onyx"
    private static let helloSHA1 = "9d5278d2f2ac09efbdc4293fcaaa09589d3114fc"

    private func makeSandbox() throws -> (server: LoopbackHTTPServer, dir: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("onyx-download-test-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (try LoopbackHTTPServer(), dir)
    }

    private func cleanup(_ sandbox: (server: LoopbackHTTPServer, dir: URL)) {
        sandbox.server.stop()
        do {
            try FileManager.default.removeItem(at: sandbox.dir)
        } catch {
            XCTFail("could not remove \(sandbox.dir.path): \(error)")
        }
    }

    private func item(_ server: LoopbackHTTPServer, _ path: String, to dir: URL, sha1: String? = nil, size: Int? = nil) -> DownloadItem {
        DownloadItem(url: server.url(path), destination: dir.appendingPathComponent("out" + path), expectedSHA1: sha1, expectedSize: size, label: path)
    }

    // MARK: - duplicates

    func testItemsWithTheSameDestinationAreDownloadedOnce() throws {
        let source = try XCTUnwrap(URL(string: "https://example.invalid/lib.jar"))
        let jar = URL(fileURLWithPath: "/tmp/libs/com/mojang/text2speech/1.11.3/text2speech-1.11.3.jar")
        let natives = URL(fileURLWithPath: "/tmp/libs/com/mojang/text2speech/1.11.3/text2speech-1.11.3-natives-linux.jar")
        func item(_ destination: URL, _ label: String) -> DownloadItem {
            DownloadItem(url: source, destination: destination,
                         expectedSHA1: nil, expectedSize: nil, label: label)
        }
        let unique = DownloadManager.uniqueByDestination([
            item(jar, "a"), item(natives, "b"), item(URL(fileURLWithPath: "/tmp/libs/com/../com/mojang/text2speech/1.11.3/text2speech-1.11.3.jar"), "c"),
        ])
        XCTAssertEqual(unique.map(\.label), ["a", "b"])
    }

    // MARK: - timeout

    func testRequestTimeoutScalesWithTheExpectedSize() {
        XCTAssertEqual(DownloadManager.requestTimeout(forExpectedSize: nil), 30)
        XCTAssertEqual(DownloadManager.requestTimeout(forExpectedSize: 0), 30)
        XCTAssertEqual(DownloadManager.requestTimeout(forExpectedSize: 65_536), 21)
        // 25 MB, about the size of a client jar, take 400 seconds at 64 KB/s
        XCTAssertGreaterThan(DownloadManager.requestTimeout(forExpectedSize: 25 * 1024 * 1024), 300)
        // 300 MB take 80 minutes at 64 KB/s
        XCTAssertGreaterThan(DownloadManager.requestTimeout(forExpectedSize: 300 * 1024 * 1024), 4_000)
    }

    // MARK: - URLSessionCompat

    func testCompatDownloadWritesTheBodyToAFileThatSurvives() async throws {
        let sandbox = try makeSandbox()
        defer { cleanup(sandbox) }
        let size = 3 * 1024 * 1024 + 17
        sandbox.server.add("/blob", .pattern(totalBytes: size, bytesPerSecond: nil))

        let session = URLSession(configuration: .ephemeral)
        let (file, response) = try await URLSessionCompat.download(session: session, request: URLRequest(url: sandbox.server.url("/blob")))
        defer {
            do { try FileManager.default.removeItem(at: file) } catch { XCTFail("\(error)") }
        }

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let data = try Data(contentsOf: file)
        XCTAssertEqual(data.count, size)
        XCTAssertEqual(data.first, 0)
        XCTAssertEqual(data[250], 250)
        XCTAssertEqual(data[251], 0)
    }

    func testCompatDownloadFailsOnAnUnreachableHost() async throws {
        let sandbox = try makeSandbox()
        let url = sandbox.server.url("/gone")
        cleanup(sandbox)  // nothing listens on that port any more
        let session = URLSession(configuration: .ephemeral)
        do {
            _ = try await URLSessionCompat.download(session: session, request: URLRequest(url: url))
            XCTFail("expected an error")
        } catch {
            XCTAssertNotNil(error as? URLError, "\(error)")
        }
    }

    func testCompatDownloadCanBeCancelled() async throws {
        let sandbox = try makeSandbox()
        defer { cleanup(sandbox) }
        sandbox.server.add("/stall", .stall(declaredLength: 1_000_000))
        let url = sandbox.server.url("/stall")

        let task = Task {
            try await URLSessionCompat.download(session: URLSession(configuration: .ephemeral), request: URLRequest(url: url))
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        let started = Date()
        let result = await task.result
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "cancellation must not wait for the server")
        switch result {
        case .success: XCTFail("a cancelled download must not succeed")
        case .failure(let error):
            let urlError = error as? URLError
            XCTAssertTrue(error is CancellationError || urlError?.code == .cancelled, "\(error)")
        }
    }

    // MARK: - DownloadManager

    func testDownloadManagerVerifiesChecksSizesAndSkipsOnTheSecondRun() async throws {
        let sandbox = try makeSandbox()
        defer { cleanup(sandbox) }
        let hello = Data("hello onyx".utf8)
        sandbox.server.add("/a/hello.txt", .data(hello))
        sandbox.server.add("/b/hello2.txt", .data(hello))
        sandbox.server.add("/bad.txt", .data(hello))
        sandbox.server.add("/missing.txt", .notFound)

        let good = [
            item(sandbox.server, "/a/hello.txt", to: sandbox.dir, sha1: Self.helloSHA1, size: hello.count),
            item(sandbox.server, "/b/hello2.txt", to: sandbox.dir, sha1: Self.helloSHA1, size: hello.count),
        ]
        let bad = item(sandbox.server, "/bad.txt", to: sandbox.dir, sha1: String(repeating: "0", count: 40), size: hello.count)
        let missing = item(sandbox.server, "/missing.txt", to: sandbox.dir)

        let manager = DownloadManager()
        await manager.download(items: good + [bad, missing])
        XCTAssertEqual(manager.progress.completedFiles, 2)
        XCTAssertEqual(manager.progress.failedFiles, 2)
        XCTAssertEqual(manager.progress.downloadedBytes, Int64(hello.count * 2))
        XCTAssertTrue(manager.errors.contains { $0.contains("SHA1 mismatch") }, "\(manager.errors)")
        XCTAssertTrue(manager.errors.contains { $0.contains("HTTP 404") }, "\(manager.errors)")
        for done in good {
            XCTAssertEqual(try Data(contentsOf: done.destination), hello)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: bad.destination.path), "a file failing its SHA1 must not be installed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.destination.path))

        // No staging files may be left behind
        let leftovers = try FileManager.default.subpathsOfDirectory(atPath: sandbox.dir.path).filter { $0.hasSuffix(".part") }
        XCTAssertEqual(leftovers, [])

        // The server only answers with 404 now, so this passes only if nothing is requested
        sandbox.server.add("/a/hello.txt", .notFound)
        sandbox.server.add("/b/hello2.txt", .notFound)
        await manager.download(items: good)
        XCTAssertEqual(manager.progress.skippedFiles, 2)
        XCTAssertEqual(manager.progress.completedFiles, 0)
        XCTAssertEqual(manager.progress.failedFiles, 0)
    }

    func testDownloadManagerReplacesAnExistingFileOfTheWrongSize() async throws {
        let sandbox = try makeSandbox()
        defer { cleanup(sandbox) }
        let hello = Data("hello onyx".utf8)
        sandbox.server.add("/f.txt", .data(hello))
        let target = item(sandbox.server, "/f.txt", to: sandbox.dir, sha1: Self.helloSHA1, size: hello.count)
        try FileManager.default.createDirectory(at: target.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("stale".utf8).write(to: target.destination)

        let manager = DownloadManager()
        await manager.download(items: [target])
        XCTAssertEqual(manager.progress.completedFiles, 1)
        XCTAssertEqual(try Data(contentsOf: target.destination), hello)
    }

    // MARK: - Files named after a version id (verifyExistingSHA1)

    /// Mojang sometimes republishes an asset index under the same name with the same size.
    func testAStaleSameSizeFileIsReplacedWhenItsSHA1IsChecked() async throws {
        let sandbox = try makeSandbox()
        defer { cleanup(sandbox) }
        let hello = Data("hello onyx".utf8)
        sandbox.server.add("/34.json", .data(hello))
        let plain = item(sandbox.server, "/34.json", to: sandbox.dir, sha1: Self.helloSHA1, size: hello.count)
        let checked = DownloadItem(url: plain.url, destination: plain.destination, expectedSHA1: plain.expectedSHA1,
                                   expectedSize: plain.expectedSize, label: plain.label, verifyExistingSHA1: true)
        try FileManager.default.createDirectory(at: plain.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("hello onyX".utf8).write(to: plain.destination)

        let skipping = DownloadManager()
        await skipping.download(items: [plain])
        XCTAssertEqual(skipping.progress.skippedFiles, 1, "a size match is enough by default")
        XCTAssertEqual(try Data(contentsOf: plain.destination), Data("hello onyX".utf8))

        let verifying = DownloadManager()
        await verifying.download(items: [checked])
        XCTAssertEqual(verifying.progress.completedFiles, 1)
        XCTAssertEqual(try Data(contentsOf: checked.destination), hello)
    }

    func testExistingFileIsValid() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("onyx-existing-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: dir) } catch { XCTFail("could not remove \(dir.path): \(error)") }
        }
        let destination = dir.appendingPathComponent("34.json")
        let expected = Data("hello onyx".utf8)
        func item(verify: Bool, size: Int? = 10) -> DownloadItem {
            DownloadItem(url: URL(fileURLWithPath: "/dev/null"), destination: destination, expectedSHA1: Self.helloSHA1,
                         expectedSize: size, label: "Asset Index 34", verifyExistingSHA1: verify)
        }

        XCTAssertFalse(DownloadManager.existingFileIsValid(item(verify: true)), "a missing file")
        try Data("hello onyX".utf8).write(to: destination)
        XCTAssertTrue(DownloadManager.existingFileIsValid(item(verify: false)), "same size, not checked")
        XCTAssertFalse(DownloadManager.existingFileIsValid(item(verify: true)), "same size, wrong SHA1")
        try expected.write(to: destination)
        XCTAssertTrue(DownloadManager.existingFileIsValid(item(verify: true)), "the right file")
        XCTAssertFalse(DownloadManager.existingFileIsValid(item(verify: false, size: 1)), "a size mismatch")
        XCTAssertTrue(DownloadManager.existingFileIsValid(item(verify: false, size: nil)), "no size: the SHA1 decides")
    }

    // MARK: - Opt-in

    func testThrottledDownloadOutlivesTheRequestTimeout() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ONYX_SLOW_TESTS"] == "1")
        let env = ProcessInfo.processInfo.environment
        let megabytes = Int(env["ONYX_THROTTLE_MB"] ?? "") ?? 48
        let rate = (Int(env["ONYX_THROTTLE_MBPS"] ?? "") ?? 3) * 1024 * 1024
        let size = megabytes * 1024 * 1024

        let sandbox = try makeSandbox()
        defer { cleanup(sandbox) }
        sandbox.server.add("/big.bin", .pattern(totalBytes: size, bytesPerSecond: rate))
        let big = item(sandbox.server, "/big.bin", to: sandbox.dir, size: size)

        let manager = DownloadManager()
        let started = Date()
        await manager.download(items: [big])
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertEqual(manager.errors, [])
        XCTAssertEqual(manager.progress.completedFiles, 1)
        XCTAssertGreaterThan(elapsed, 15, "the transfer must outlast the request timeout, otherwise this proves nothing")
        let attributes = try FileManager.default.attributesOfItem(atPath: big.destination.path)
        XCTAssertEqual((attributes[.size] as? NSNumber)?.intValue, size)
        print("[DownloadTests] \(megabytes) MB at \(rate / 1024 / 1024) MB/s took \(Int(elapsed)) s")
    }

    func testLatestReleaseAssetsDownloadTwice() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ONYX_NETWORK_TESTS"] == "1")
        func json(_ url: String) async throws -> [String: Any] {
            let (data, _) = try await URLSession.onyxSession.data(from: try XCTUnwrap(URL(string: url)))
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let manifest = try await json("https://piston-meta.mojang.com/mc/game/version_manifest_v2.json")
        let latest = try XCTUnwrap((manifest["latest"] as? [String: Any])?["release"] as? String)
        let versions = try XCTUnwrap(manifest["versions"] as? [[String: Any]])
        let versionURL = try XCTUnwrap(versions.first { $0["id"] as? String == latest }?["url"] as? String)
        let detail = try await json(versionURL)
        let indexURL = try XCTUnwrap((detail["assetIndex"] as? [String: Any])?["url"] as? String)
        let index = try await json(indexURL)
        let objects = try XCTUnwrap(index["objects"] as? [String: [String: Any]])

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("onyx-assets-test-\(UUID().uuidString.prefix(8))")
        defer {
            do { try FileManager.default.removeItem(at: dir) } catch { XCTFail("\(error)") }
        }
        let items: [DownloadItem] = try objects.values.map { object in
            let hash = try XCTUnwrap(object["hash"] as? String)
            let prefix = String(hash.prefix(2))
            return DownloadItem(
                url: try XCTUnwrap(URL(string: "https://resources.download.minecraft.net/\(prefix)/\(hash)")),
                destination: dir.appendingPathComponent("objects/\(prefix)/\(hash)"),
                expectedSHA1: hash,
                expectedSize: object["size"] as? Int,
                label: hash
            )
        }
        print("[DownloadTests] \(latest): \(items.count) asset files")

        let manager = DownloadManager()
        var started = Date()
        await manager.download(items: items)
        print("[DownloadTests] first run: \(manager.progress.completedFiles) downloaded, \(manager.progress.skippedFiles) skipped, \(manager.progress.failedFiles) failed in \(Int(Date().timeIntervalSince(started))) s")
        XCTAssertEqual(manager.errors, [])
        XCTAssertEqual(manager.progress.failedFiles, 0)
        XCTAssertEqual(manager.progress.completedFiles + manager.progress.skippedFiles, items.count)

        started = Date()
        await manager.download(items: items)
        print("[DownloadTests] second run: \(manager.progress.completedFiles) downloaded, \(manager.progress.skippedFiles) skipped, \(manager.progress.failedFiles) failed in \(Int(Date().timeIntervalSince(started))) s")
        XCTAssertEqual(manager.progress.skippedFiles, items.count)
        XCTAssertEqual(manager.progress.completedFiles, 0)
        XCTAssertEqual(manager.progress.failedFiles, 0)
    }
}

// MARK: - Loopback server

/// A minimal HTTP server on the loopback interface, with one thread per connection.
final class LoopbackHTTPServer: @unchecked Sendable {
    enum Route: Sendable {
        case data(Data)
        /// `totalBytes` of a repeating 0...250 pattern, optionally throttled to `bytesPerSecond`.
        case pattern(totalBytes: Int, bytesPerSecond: Int?)
        /// Sends the headers for `declaredLength` bytes and then nothing.
        case stall(declaredLength: Int)
        case redirect(location: String)
        case notFound
    }

    /// `path` includes the query.
    struct Request: Sendable, Equatable {
        let method: String
        let path: String
        let body: Data
    }

    private let lock = NSLock()
    private var routes: [String: Route] = [:]
    private var received: [Request] = []
    private var stopped = false
    private let listener: Int32
    let port: UInt16

    init() throws {
        signal(SIGPIPE, SIG_IGN)
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: UInt32(0x7f00_0001).bigEndian)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 64) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            close(fd)
            throw POSIXError(code)
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        listener = fd
        port = UInt16(bigEndian: address.sin_port)

        let thread = Thread { [self] in acceptLoop() }
        thread.start()
    }

    func url(_ path: String) -> URL {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(port)
        components.path = path
        return components.url ?? URL(fileURLWithPath: path)
    }

    /// All requests so far, oldest first.
    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    func add(_ path: String, _ route: Route) {
        lock.lock()
        routes[path] = route
        lock.unlock()
    }

    func stop() {
        lock.lock()
        let wasStopped = stopped
        stopped = true
        lock.unlock()
        if !wasStopped {
            // The accept loop checks `stopped` every 100 ms and then closes the listener
            usleep(150_000)
        }
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func route(for path: String) -> Route {
        lock.lock()
        defer { lock.unlock() }
        return routes[path] ?? .notFound
    }

    private func acceptLoop() {
        while !isStopped {
            var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 100) > 0 else { continue }
            let connection = accept(listener, nil, nil)
            if connection < 0 { continue }
            let thread = Thread { [self] in serve(connection) }
            thread.start()
        }
        close(listener)
    }

    private func serve(_ connection: Int32) {
        defer { close(connection) }
        var request = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while request.range(of: Data("\r\n\r\n".utf8)) == nil {
            let count = read(connection, &buffer, buffer.count)
            if count <= 0 { return }
            request.append(contentsOf: buffer[..<count])
            if request.count > 64 * 1024 { return }
        }
        let firstLine = String(decoding: request, as: UTF8.self).split(separator: "\r\n", maxSplits: 1).first ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        record(method: String(parts[0]), path: String(parts[1]), head: request, connection: connection)

        switch route(for: String(parts[1])) {
        case .notFound:
            _ = send(connection, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
        case .data(let body):
            _ = send(connection, header(length: body.count))
            _ = send(connection, body)
        case .pattern(let total, let rate):
            guard send(connection, header(length: total)) else { return }
            let chunkSize = 64 * 1024
            var sent = 0
            while sent < total {
                if isStopped { return }
                let count = min(chunkSize, total - sent)
                let chunk = Data((sent..<(sent + count)).map { UInt8($0 % 251) })
                guard send(connection, chunk) else { return }
                sent += count
                if let rate { usleep(UInt32(Double(count) / Double(rate) * 1_000_000)) }
            }
        case .redirect(let location):
            _ = send(connection, Data("HTTP/1.1 302 Found\r\nLocation: \(location)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
        case .stall(let declared):
            guard send(connection, header(length: declared)) else { return }
            while !isStopped { usleep(50_000) }
        }
    }

    /// Also reads the rest of the body, up to its `Content-Length`.
    private func record(method: String, path: String, head: Data, connection: Int32) {
        let separator = Data("\r\n\r\n".utf8)
        var body = Data()
        if let end = head.range(of: separator) {
            body = head[end.upperBound...]
            let text = String(decoding: head[..<end.lowerBound], as: UTF8.self).lowercased()
            let declared = text.split(separator: "\r\n")
                .first(where: { $0.hasPrefix("content-length:") })
                .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
            var buffer = [UInt8](repeating: 0, count: 4096)
            while body.count < declared {
                let count = read(connection, &buffer, buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer[..<count])
            }
        }
        lock.lock()
        received.append(Request(method: method, path: path, body: body))
        lock.unlock()
    }

    private func header(length: Int) -> Data {
        Data("HTTP/1.1 200 OK\r\nContent-Length: \(length)\r\nContent-Type: application/octet-stream\r\nConnection: close\r\n\r\n".utf8)
    }

    @discardableResult
    private func send(_ connection: Int32, _ data: Data) -> Bool {
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return write(connection, base.advanced(by: offset), data.count - offset)
            }
            if written <= 0 { return false }
            offset += written
        }
        return true
    }
}
