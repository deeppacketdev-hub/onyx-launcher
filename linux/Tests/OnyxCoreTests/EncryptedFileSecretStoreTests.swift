import XCTest
@testable import OnyxCore

final class EncryptedFileSecretStoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("onyx-secrets-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func permissions(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testMissingItemIsNilAndNothingIsCreated() throws {
        let store = EncryptedFileSecretStore(directory: directory)
        XCTAssertNil(try store.get(service: "s", account: "a"))
        try store.delete(service: "s", account: "a")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testRoundTripReplaceAndDelete() throws {
        let store = EncryptedFileSecretStore(directory: directory)
        try store.set(Data("one".utf8), service: "com.example.first", account: "A")
        try store.set(Data("two".utf8), service: "com.example.first", account: "B")
        try store.set(Data("three".utf8), service: "com.example.second", account: "token")
        XCTAssertEqual(try store.get(service: "com.example.first", account: "A"), Data("one".utf8))

        try store.set(Data("one-v2".utf8), service: "com.example.first", account: "A")
        XCTAssertEqual(try store.get(service: "com.example.first", account: "A"), Data("one-v2".utf8))
        XCTAssertEqual(try store.get(service: "com.example.first", account: "B"), Data("two".utf8))

        try store.delete(service: "com.example.first", account: "A")
        XCTAssertNil(try store.get(service: "com.example.first", account: "A"))
        XCTAssertEqual(try store.get(service: "com.example.second", account: "token"), Data("three".utf8))
    }

    func testServiceAndAccountAreBothPartOfTheKey() throws {
        let store = EncryptedFileSecretStore(directory: directory)
        try store.set(Data("x".utf8), service: "a", account: "b")
        XCTAssertNil(try store.get(service: "b", account: "a"))
        XCTAssertNil(try store.get(service: "a", account: "c"))
    }

    func testBinaryAndEmptyValues() throws {
        let store = EncryptedFileSecretStore(directory: directory)
        let bytes = Data((0...255).map { UInt8($0) })
        try store.set(bytes, service: "s", account: "bin")
        try store.set(Data(), service: "s", account: "empty")
        XCTAssertEqual(try store.get(service: "s", account: "bin"), bytes)
        XCTAssertEqual(try store.get(service: "s", account: "empty"), Data())
    }

    func testPersistsAcrossInstances() throws {
        try EncryptedFileSecretStore(directory: directory).set(Data("kept".utf8), service: "s", account: "a")
        XCTAssertEqual(try EncryptedFileSecretStore(directory: directory).get(service: "s", account: "a"), Data("kept".utf8))
    }

    func testFilesArePrivateAndContainNoPlaintext() throws {
        let store = EncryptedFileSecretStore(directory: directory)
        try store.set(Data("super-secret-token".utf8), service: "svc-name", account: "acct-name")

        XCTAssertEqual(try permissions(directory), 0o700)
        XCTAssertEqual(try permissions(store.dataURL), 0o600)
        XCTAssertEqual(try permissions(store.keyURL), 0o600)
        XCTAssertEqual(try Data(contentsOf: store.keyURL).count, 32)

        let blob = try Data(contentsOf: store.dataURL)
        XCTAssertEqual(blob.prefix(8), Data("ONYXSEC1".utf8))
        for needle in ["super-secret-token", "svc-name", "acct-name", "c3VwZXItc2VjcmV0"] {
            XCTAssertNil(blob.range(of: Data(needle.utf8)), "\(needle) leaked into secrets.bin")
        }
        // No temp file is left behind
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        XCTAssertEqual(names, ["secrets.bin", "secrets.key"])
    }

    func testEveryWriteUsesAFreshNonce() throws {
        let store = EncryptedFileSecretStore(directory: directory)
        try store.set(Data("v".utf8), service: "s", account: "a")
        let first = try Data(contentsOf: store.dataURL)
        try store.set(Data("v".utf8), service: "s", account: "a")
        XCTAssertNotEqual(first, try Data(contentsOf: store.dataURL))
    }

    func testTamperedFileIsRejectedAndNotOverwritten() throws {
        let store = EncryptedFileSecretStore(directory: directory)
        try store.set(Data("v".utf8), service: "s", account: "a")
        var blob = try Data(contentsOf: store.dataURL)
        blob[blob.count - 1] ^= 0x01
        try blob.write(to: store.dataURL)

        XCTAssertThrowsError(try store.get(service: "s", account: "a")) { error in
            guard case KeyringError.corruptStore = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try store.set(Data("w".utf8), service: "s", account: "b"))
        XCTAssertEqual(try Data(contentsOf: store.dataURL), blob, "a corrupt file must be left for the user to inspect")
    }

    func testGarbageHeaderAndWrongKeyAreCorruptStore() throws {
        let store = EncryptedFileSecretStore(directory: directory)
        try store.set(Data("v".utf8), service: "s", account: "a")

        try Data(secureRandomBytes(count: 32)).write(to: store.keyURL)
        XCTAssertThrowsError(try store.get(service: "s", account: "a")) { error in
            guard case KeyringError.corruptStore = error else { return XCTFail("\(error)") }
        }

        try Data("not a secrets file at all".utf8).write(to: store.dataURL)
        XCTAssertThrowsError(try store.get(service: "s", account: "a")) { error in
            guard case KeyringError.corruptStore = error else { return XCTFail("\(error)") }
        }
    }

    func testMissingKeyForExistingDataIsNotRegenerated() throws {
        let store = EncryptedFileSecretStore(directory: directory)
        try store.set(Data("v".utf8), service: "s", account: "a")
        try FileManager.default.removeItem(at: store.keyURL)
        XCTAssertThrowsError(try store.set(Data("w".utf8), service: "s", account: "b")) { error in
            guard case KeyringError.corruptStore = error else { return XCTFail("\(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.keyURL.path))
    }

    func testWrongKeyLengthIsCorruptStore() throws {
        let store = EncryptedFileSecretStore(directory: directory)
        try store.set(Data("v".utf8), service: "s", account: "a")
        try Data([1, 2, 3]).write(to: store.keyURL)
        XCTAssertThrowsError(try store.get(service: "s", account: "a")) { error in
            guard case KeyringError.corruptStore = error else { return XCTFail("\(error)") }
        }
    }

    func testConcurrentWritersDoNotLoseEntries() async throws {
        let store = EncryptedFileSecretStore(directory: directory)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                group.addTask {
                    try store.set(Data("v\(index)".utf8), service: "s", account: "a\(index)")
                }
            }
            try await group.waitForAll()
        }
        for index in 0..<20 {
            XCTAssertEqual(try store.get(service: "s", account: "a\(index)"), Data("v\(index)".utf8))
        }
    }
}
