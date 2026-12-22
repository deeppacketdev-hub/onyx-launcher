import XCTest
@testable import OnyxCore

/// These run against the real libsecret and are skipped unless one of the variables is set:
///
/// * `ONYX_TEST_SECRET_SERVICE=1` inside `dbus-run-session` with an unlocked `gnome-keyring-daemon`
/// * `ONYX_TEST_NO_SECRET_SERVICE=1` with no session bus at all
final class LinuxKeyringSecretServiceTests: XCTestCase {
    #if os(Linux)
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("onyx-keyring-ss-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testStoresInTheSecretServiceAndNotInTheFile() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ONYX_TEST_SECRET_SERVICE"] == "1")
        let keyring = LinuxKeyring(directory: directory)
        let service = "com.onyx.launcher.test.\(UUID().uuidString)"
        let payload = Data(#"{"accessToken":"abc","refreshToken":"def"}"#.utf8)

        let missing = try await keyring.get(service: service, account: "acct")
        XCTAssertNil(missing)
        try await keyring.set(payload, service: service, account: "acct")
        let stored = try await keyring.get(service: service, account: "acct")
        XCTAssertEqual(stored, payload)

        try await keyring.set(Data("v2".utf8), service: service, account: "acct")
        let replaced = try await keyring.get(service: service, account: "acct")
        XCTAssertEqual(replaced, Data("v2".utf8))

        try await keyring.delete(service: service, account: "acct")
        let deleted = try await keyring.get(service: service, account: "acct")
        XCTAssertNil(deleted)
        try await keyring.delete(service: service, account: "acct")

        XCTAssertFalse(keyring.isUsingFallback)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "nothing may reach the file store")
    }

    func testBinaryValueRoundTrips() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ONYX_TEST_SECRET_SERVICE"] == "1")
        let keyring = LinuxKeyring(directory: directory)
        let service = "com.onyx.launcher.test.\(UUID().uuidString)"
        let bytes = Data((0...255).map { UInt8($0) })
        try await keyring.set(bytes, service: service, account: "bin")
        let stored = try await keyring.get(service: service, account: "bin")
        XCTAssertEqual(stored, bytes)
        try await keyring.delete(service: service, account: "bin")
    }

    func testWithoutSecretServiceTheFileStoreTakesOver() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ONYX_TEST_NO_SECRET_SERVICE"] == "1")
        let keyring = LinuxKeyring(directory: directory)
        XCTAssertFalse(keyring.isUsingFallback, "the Secret Service is only found missing on first use")

        try await keyring.set(Data("t".utf8), service: "svc", account: "acc")
        XCTAssertTrue(keyring.isUsingFallback)
        let value = try await keyring.get(service: "svc", account: "acc")
        XCTAssertEqual(value, Data("t".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("secrets.bin").path))
    }
    #endif
}
