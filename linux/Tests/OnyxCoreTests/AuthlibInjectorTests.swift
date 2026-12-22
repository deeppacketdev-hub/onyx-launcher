import XCTest
@testable import OnyxCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@MainActor
final class AuthlibInjectorTests: XCTestCase {

    private var tempDir: URL?
    private var previousKeyring: String?
    private var appDataManager: AppDataManager?

    override func setUp() async throws {
        // No `super.setUp()`: in swift-corelibs-xctest it is empty and not @MainActor, so calling it from this class is
        // an error in Swift 6. The same goes for `super.tearDown()`
        let createdDir = FileManager.default.temporaryDirectory.appendingPathComponent("OnyxAuthlibTests_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: createdDir, withIntermediateDirectories: true)
        self.tempDir = createdDir
        setenv("ONYX_DIR_NAME", createdDir.lastPathComponent, 1)
        // Keeps the test away from the real keyring of the person who runs it
        previousKeyring = ProcessInfo.processInfo.environment["ONYX_KEYRING"]
        setenv("ONYX_KEYRING", "file", 1)
        self.appDataManager = AppDataManager()
    }

    override func tearDown() async throws {
        // ONYX_DIR_NAME is a folder in the real data directory of the user, not in the temp directory
        if let appDataDirectory = appDataManager?.baseDirectory {
            do {
                try FileManager.default.removeItem(at: appDataDirectory)
            } catch CocoaError.fileNoSuchFile {
                // nothing was created
            } catch {
                XCTFail("could not remove \(appDataDirectory.path): \(error)")
            }
        }
        unsetenv("ONYX_DIR_NAME")
        if let previousKeyring { setenv("ONYX_KEYRING", previousKeyring, 1) } else { unsetenv("ONYX_KEYRING") }
        if let dir = tempDir, FileManager.default.fileExists(atPath: dir.path(percentEncoded: false)) {
            do {
                try FileManager.default.removeItem(at: dir)
            } catch {
                // a leftover temp directory does no harm
            }
        }
        appDataManager = nil
        tempDir = nil
    }

    func testAccountTypeElySerialization() throws {
        let account = Account(
            type: .ely,
            username: "ElyTestPlayer",
            uuid: "12345678-1234-1234-1234-123456789abc",
            accessToken: "secret_access_token_should_not_leak",
            refreshToken: "secret_refresh_token_should_not_leak"
        )

        let encoder = JSONEncoder()
        let data = try encoder.encode(account)
        let jsonString = String(data: data, encoding: .utf8) ?? ""

        XCTAssertFalse(jsonString.contains("secret_access_token_should_not_leak"), "Sensitive accessToken must not be in JSON")
        XCTAssertFalse(jsonString.contains("secret_refresh_token_should_not_leak"), "Sensitive refreshToken must not be in JSON")
        XCTAssertTrue(jsonString.contains("\"type\":\"ely\""), "JSON should contain type: ely")

        let decoder = JSONDecoder()
        let decoded = try decoder.decode(Account.self, from: data)
        XCTAssertEqual(decoded.type, .ely)
        XCTAssertEqual(decoded.username, "ElyTestPlayer")
        XCTAssertEqual(decoded.uuid, "12345678-1234-1234-1234-123456789abc")
        XCTAssertEqual(decoded.accessToken, "0", "Decoded account should have default accessToken")
        XCTAssertNil(decoded.refreshToken, "Decoded account should have nil refreshToken")
    }

    func testAuthlibInjectorDirectory() {
        guard let appDataManager else {
            XCTFail("appDataManager should be initialized")
            return
        }

        XCTAssertEqual(appDataManager.authlibInjectorDirectory.lastPathComponent, "authlib-injector")
        
        appDataManager.initializeDirectories()
        let exists = FileManager.default.fileExists(atPath: appDataManager.authlibInjectorDirectory.path(percentEncoded: false))
        XCTAssertTrue(exists, "authlibInjectorDirectory should be created by initializeDirectories()")
    }

    func testInjectorManagerPathsAndInitialState() {
        guard let appDataManager else {
            XCTFail("appDataManager should be initialized")
            return
        }

        let manager = AuthlibInjectorManager(appData: appDataManager)
        XCTAssertEqual(manager.injectorPath.lastPathComponent, "authlib-injector.jar")
        XCTAssertFalse(manager.isInstalled, "Should not be installed when jar does not exist")
        XCTAssertNil(manager.installedVersion)
    }

    func testInjectorManagerValidation() throws {
        guard let appDataManager else {
            XCTFail("appDataManager should be initialized")
            return
        }

        let manager = AuthlibInjectorManager(appData: appDataManager)
        appDataManager.initializeDirectories()

        let jarPath = manager.injectorPath

        let smallData = Data([0x50, 0x4B, 0x03, 0x04])
        try smallData.write(to: jarPath)
        XCTAssertFalse(manager.isInstalled, "File smaller than 50KB must not be marked as installed")

        let invalidData = Data(repeating: 0x00, count: 60_000)
        try invalidData.write(to: jarPath)
        XCTAssertFalse(manager.isInstalled, "File without ZIP PK magic header must not be marked as installed")

        var validData = Data([0x50, 0x4B, 0x03, 0x04])
        validData.append(Data(repeating: 0x20, count: 60_000))
        try validData.write(to: jarPath)
        XCTAssertTrue(manager.isInstalled, "Valid JAR file must be marked as installed")

        let versionFile = appDataManager.authlibInjectorDirectory.appendingPathComponent("version.txt")
        try "v1.2.8\n".write(to: versionFile, atomically: true, encoding: .utf8)

        let reloadedManager = AuthlibInjectorManager(appData: appDataManager)
        XCTAssertEqual(reloadedManager.installedVersion, "v1.2.8", "Installed version should be read from version.txt")
    }

    func testOnlyThePinnedBuildCountsAsInstalled() throws {
        guard let appDataManager else {
            XCTFail("appDataManager should be initialized")
            return
        }
        appDataManager.initializeDirectories()
        let manager = AuthlibInjectorManager(appData: appDataManager)

        // Looks like a jar, and version.txt names the pinned version, but the contents differ
        var otherJar = Data([0x50, 0x4B, 0x03, 0x04])
        otherJar.append(Data(repeating: 0x20, count: 60_000))
        try otherJar.write(to: manager.injectorPath)
        let versionFile = appDataManager.authlibInjectorDirectory.appendingPathComponent("version.txt")
        try AuthlibInjectorManager.pinnedVersion.write(to: versionFile, atomically: true, encoding: .utf8)

        let reloaded = AuthlibInjectorManager(appData: appDataManager)
        XCTAssertTrue(reloaded.isInstalled, "format check alone passes")
        XCTAssertFalse(reloaded.isPinnedBuildInstalled, "a jar with another SHA-256 must be downloaded again")
    }

    func testPinIsConsistent() {
        XCTAssertEqual(AuthlibInjectorManager.pinnedSHA256.count, 64)
        XCTAssertTrue(AuthlibInjectorManager.pinnedSHA256.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        XCTAssertTrue(AuthlibInjectorManager.pinnedVersion.hasPrefix("v"))
        XCTAssertEqual(
            AuthlibInjectorManager.sha256Hex(of: Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }
}
