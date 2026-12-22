import XCTest
@testable import OnyxCore

/// Stands in for the Secret Service and counts the calls that reach it.
private final class FakePrimary: SecretStore, @unchecked Sendable {
    enum Behaviour: Sendable {
        case works
        case unavailable
        case refuses
        case blocks(seconds: Double)
    }

    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var _calls = 0
    private var behaviour: Behaviour

    init(_ behaviour: Behaviour) { self.behaviour = behaviour }

    var calls: Int { lock.withLock { _calls } }
    func setBehaviour(_ value: Behaviour) { lock.withLock { behaviour = value } }

    private func enter() throws {
        let current = lock.withLock { () -> Behaviour in
            _calls += 1
            return behaviour
        }
        switch current {
        case .works: return
        case .unavailable: throw SecretStoreUnavailable(reason: "no bus")
        case .refuses: throw KeyringError.backend("collection is locked")
        case .blocks(let seconds): Thread.sleep(forTimeInterval: seconds)
        }
    }

    func set(_ data: Data, service: String, account: String) throws {
        try enter()
        lock.withLock { items["\(service)|\(account)"] = data }
    }

    func get(service: String, account: String) throws -> Data? {
        try enter()
        return lock.withLock { items["\(service)|\(account)"] }
    }

    func delete(service: String, account: String) throws {
        try enter()
        lock.withLock { _ = items.removeValue(forKey: "\(service)|\(account)") }
    }
}

final class LinuxKeyringTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("onyx-keyring-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeFallback() -> EncryptedFileSecretStore {
        EncryptedFileSecretStore(directory: directory)
    }

    func testASecretInTheFileStoreIsFoundWhenTheSecretServiceIsBackAndDeleteRemovesBothCopies() async throws {
        let primary = FakePrimary(.unavailable)
        let first = LinuxKeyring(primary: primary, fallback: makeFallback())
        try await first.set(Data("from-file".utf8), service: "svc", account: "acc")
        XCTAssertTrue(first.isUsingFallback)

        // next start: the Secret Service answers again but does not know the item
        primary.setBehaviour(.works)
        let second = LinuxKeyring(primary: primary, fallback: makeFallback())
        let found = try await second.get(service: "svc", account: "acc")
        XCTAssertEqual(found, Data("from-file".utf8))
        XCTAssertFalse(second.isUsingFallback)

        try await second.delete(service: "svc", account: "acc")
        let gone = try await second.get(service: "svc", account: "acc")
        XCTAssertNil(gone)
    }

    func testPrimaryIsUsedWhenItWorks() async throws {
        let primary = FakePrimary(.works)
        let keyring = LinuxKeyring(primary: primary, fallback: makeFallback())

        try await keyring.set(Data("t".utf8), service: "svc", account: "acc")
        let value = try await keyring.get(service: "svc", account: "acc")
        XCTAssertEqual(value, Data("t".utf8))
        try await keyring.delete(service: "svc", account: "acc")
        let afterDelete = try await keyring.get(service: "svc", account: "acc")
        XCTAssertNil(afterDelete)

        XCTAssertFalse(keyring.isUsingFallback)
        XCTAssertEqual(primary.calls, 4)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "the file store must stay untouched")
    }

    func testUnavailablePrimarySwitchesToFileStoreAndRetriesTheSameCall() async throws {
        let primary = FakePrimary(.unavailable)
        let keyring = LinuxKeyring(primary: primary, fallback: makeFallback())
        XCTAssertFalse(keyring.isUsingFallback)

        try await keyring.set(Data("t".utf8), service: "svc", account: "acc")
        XCTAssertTrue(keyring.isUsingFallback)
        let value = try await keyring.get(service: "svc", account: "acc")
        XCTAssertEqual(value, Data("t".utf8))
        XCTAssertEqual(primary.calls, 1, "after the switch the primary is not asked again")

        // The data is in the encrypted file, so a new keyring finds it
        let reopened = LinuxKeyring(primary: nil, fallback: makeFallback())
        let reopenedValue = try await reopened.get(service: "svc", account: "acc")
        XCTAssertEqual(reopenedValue, Data("t".utf8))
    }

    func testFallbackIsStickyEvenIfThePrimaryRecovers() async throws {
        let primary = FakePrimary(.unavailable)
        let keyring = LinuxKeyring(primary: primary, fallback: makeFallback())
        try await keyring.set(Data("a".utf8), service: "s", account: "a")

        primary.setBehaviour(.works)
        try await keyring.set(Data("b".utf8), service: "s", account: "b")
        let a = try await keyring.get(service: "s", account: "a")
        let b = try await keyring.get(service: "s", account: "b")
        XCTAssertEqual(a, Data("a".utf8))
        XCTAssertEqual(b, Data("b".utf8))
        XCTAssertEqual(primary.calls, 1)
    }

    func testRefusalIsReportedWithoutFallingBack() async throws {
        let primary = FakePrimary(.refuses)
        let keyring = LinuxKeyring(primary: primary, fallback: makeFallback())

        do {
            try await keyring.set(Data("t".utf8), service: "s", account: "a")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? KeyringError, .backend("collection is locked"))
        }
        XCTAssertFalse(keyring.isUsingFallback)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testNoPrimaryUsesTheFileStoreFromTheStart() async throws {
        let keyring = LinuxKeyring(primary: nil, fallback: makeFallback())
        XCTAssertTrue(keyring.isUsingFallback)
        try await keyring.set(Data("t".utf8), service: "s", account: "a")
        let value = try await keyring.get(service: "s", account: "a")
        XCTAssertEqual(value, Data("t".utf8))
    }

    func testBlockedPrimaryTimesOutWithoutFallingBack() async throws {
        let primary = FakePrimary(.blocks(seconds: 1.5))
        let keyring = LinuxKeyring(primary: primary, fallback: makeFallback(), timeout: .milliseconds(200))

        let started = Date()
        do {
            _ = try await keyring.get(service: "s", account: "a")
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? KeyringError, .timedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.2, "the caller must not wait for the blocked call")
        XCTAssertFalse(keyring.isUsingFallback)
    }

    func testTimeoutDoesNotBlockTheCooperativePool() async throws {
        // If blocked calls held the threads of the pool, the timeout tasks could not run
        let primary = FakePrimary(.blocks(seconds: 1.0))
        let keyring = LinuxKeyring(primary: primary, fallback: makeFallback(), timeout: .milliseconds(100))
        async let one: Void = { _ = try? await keyring.get(service: "s", account: "1") }()
        async let two: Void = { _ = try? await keyring.get(service: "s", account: "2") }()
        async let three: Void = { _ = try? await keyring.get(service: "s", account: "3") }()
        async let four: Void = { _ = try? await keyring.get(service: "s", account: "4") }()
        let started = Date()
        _ = await (one, two, three, four)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.9)
    }

    func testFastCallsFinishBeforeTheTimeout() async throws {
        let keyring = LinuxKeyring(primary: FakePrimary(.works), fallback: makeFallback(), timeout: .seconds(5))
        let started = Date()
        try await keyring.set(Data("t".utf8), service: "s", account: "a")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testPublicInitializerHonoursTheFileOverride() async throws {
        let keyring = LinuxKeyring(directory: directory, environment: ["ONYX_KEYRING": "file"])
        XCTAssertTrue(keyring.isUsingFallback)
        try await keyring.set(Data("t".utf8), service: "s", account: "a")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("secrets.bin").path))
    }
}
